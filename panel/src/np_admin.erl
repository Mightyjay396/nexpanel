-module(np_admin).
-export([logs/3, logs_meta/1, handle/4, stream_reload/1, ctrl_all/2, ctrl_ids/2, ctrl_ids/3, restart_mode/1, live_scope_qs/2]).

%% settings that hold a secret: shown as ******** (kept when saved unchanged)
-define(SECRET_SETTINGS, [<<"tmdb_api_key">>, <<"reminders_webhook">>]).
-define(RANK, <<"You cannot give or manage more rights than your own">>).
-define(MODREF, <<"Only an admin with the Modules permission can take a channel or a guide from a module">>).

-define(RES, [<<"categories">>, <<"streams">>, <<"movies">>, <<"series">>, <<"episodes">>, <<"bouquets">>, <<"packages">>,
              <<"lines">>, <<"resellers">>, <<"proxies">>, <<"epg_sources">>, <<"providers">>, <<"watch_folders">>, <<"watch_logs">>,
              <<"groups">>, <<"access_codes">>, <<"admins">>, <<"recordings">>, <<"proxy_regions">>, <<"proxy_relays">>, <<"api_codes">>, <<"proxy_groups">>]).
-define(CATALOG, [<<"categories">>, <<"streams">>, <<"movies">>, <<"series">>, <<"episodes">>, <<"bouquets">>]).

ctrl_all(Path, Body) -> np_cluster:broadcast(Path, Body), np_util:ctrl(Path, Body).

stream_reload(Id) -> ctrl_all("/control", #{<<"action">> => <<"reload">>, <<"id">> => Id}).

%% one message per server for many channels
ctrl_ids(_, []) -> ok;
ctrl_ids(Act, Ids) -> ctrl_ids(Act, Ids, #{}).
%% "Restart on edit" (like XUI): on, a saved channel restarts where it plays; off, it keeps playing and the change
%% applies at its next restart; not sent (API, other screens), it restarts only when its source settings change
restart_mode(true) -> #{<<"restart">> => <<"always">>};
restart_mode(false) -> #{<<"restart">> => <<"never">>};
restart_mode(_) -> #{}.
ctrl_ids(_, [], _) -> ok;
ctrl_ids(Act, Ids, Extra) -> ctrl_all("/control", Extra#{<<"action">> => Act, <<"ids">> => Ids}).

%% Servers > Server tools (like XUI): main server through the root helper, load balancers / proxies over SSH
server_action(I, Act, U, Ip) ->
    Role = case [R || #{<<"id">> := X, <<"role">> := R} <- np_cluster:servers(), X =:= I] of [R0] -> R0; [] -> undefined end,
    Out = case {Role, Act} of
              {undefined, _} -> {error, <<"Unknown server">>};
              {_, <<"restart_streams">>} ->
                  case np_cluster:node_call(I, "/control", #{<<"action">> => <<"restart_where">>, <<"which">> => <<"all">>}, 15000) of
                      {200, J} -> {ok, iolist_to_binary(["Restarted ", np_util:bin(maps:get(<<"count">>, json:decode(J), 0)), " running channel(s)"])};
                      _ -> {error, <<"The server is not reachable">>}
                  end;
              {_, <<"kill_connections">>} ->
                  Cs = [C || #{<<"conn_id">> := C} = M <- np_lines:connections(all), np_util:int(maps:get(<<"node">>, M, 1), 1) =:= I],
                  [catch np_lines:kill(C) || C <- Cs],
                  {ok, iolist_to_binary([integer_to_list(length(Cs)), " connection(s) closed"])};
              {<<"main">>, <<"update_binaries">>} -> {error, <<"The main server gets its binaries with NexPanel updates (Updates page)">>};
              {<<"main">>, <<"reinstall">>} ->
                  case np_db:rows("SELECT id FROM update_jobs WHERE status = 'running'", []) of
                      [] -> main_tool(Act);
                      _ -> {error, <<"An update is running: wait for it to finish">>}
                  end;
              {<<"main">>, A} when A =:= <<"restart_services">>; A =:= <<"reboot">> -> main_tool(A);
              {_, <<"update_binaries">>} -> started(np_cluster:update(I), <<"Engine update started">>);
              {_, A} when A =:= <<"restart_services">>; A =:= <<"reboot">> -> started(np_cluster:action(I, A), <<"Started, see the server log">>);
              _ -> {error, <<"Unknown action">>}
          end,
    case Out of
        {ok, _} -> np_log:act(U, Ip, <<"server_", Act/binary>>, <<"servers">>, I, #{});
        _ -> ok
    end,
    Out.

started(ok, M) -> {ok, M};
started(E, _) -> E.

main_tool(A) ->
    case np_cluster:main_action(A) of
        ok -> {ok, case A of <<"reboot">> -> <<"The main server reboots in a few seconds: the panel is back in about a minute">>;
                             <<"restart_services">> -> <<"Services are restarting: the panel is back in a few seconds">>;
                             _ -> <<"Reinstall started">> end};
        E -> E
    end.

pcall(Req, F) ->
    try np_util:ok(Req, F())
    catch throw:M when is_binary(M) -> np_util:err(Req, 400, M);
          error:{badmatch, undefined} -> np_util:err(Req, 404, <<"Not found">>)
    end.

servers_json() ->
    {ok, J} = np_db:json("SELECT coalesce(json_agg(to_jsonb(s) - 'api_key' - 'install_log' || jsonb_build_object('domains', "
                         "ARRAY(SELECT d.address FROM domains d WHERE d.server_id = s.id ORDER BY d.position, d.id), 'domain_certs', "
                         "(SELECT coalesce(jsonb_agg(jsonb_build_object('address', d.address, 'status', d.ssl_status, 'expires', d.ssl_expires) ORDER BY d.position, d.id), '[]') "
                         "FROM domains d WHERE d.server_id = s.id AND d.ssl_status <> '')) ORDER BY id), '[]') FROM servers s", []),
    [R#{<<"health">> => np_lbwatch:state(I),
        <<"live">> => case np_cluster:node_stats(I) of
                          undefined -> null;
                          St -> (maps:without([<<"streams">>], St))#{<<"release">> => np_update:release(I, St)}
                      end,
        <<"streams_assigned">> => np_db:val("SELECT count(*) FROM streams WHERE $1::bigint = ANY(server_ids)", [I])}
     || R = #{<<"id">> := I} <- json:decode(J)].

server_row(Id) ->
    {ok, J} = np_db:json("SELECT to_jsonb(s) - 'api_key' FROM servers s WHERE id = $1", [Id]),
    J.

join_reply(R, Id) ->
    {Cmd, Exp} = np_cluster:join_new(Id),
    np_util:ok(R, #{<<"id">> => Id, <<"join_command">> => Cmd, <<"join_expires">> => Exp}).

domains_reply(R, I, ok) -> res(R, np_domains:server_list(I, R));
domains_reply(R, _, {error, C, M}) -> np_util:err(R, C, M);
domains_reply(R, _, E) -> np_api:db_error(R, E).

handle(M, [<<"update">> | Rest], Req, U) -> np_update:handle(M, Rest, Req, U);
handle(M, [<<"telegram">> | Rest], Req, U) -> np_telegram:handle(M, Rest, Req, U);
handle(<<"GET">>, [<<"dashboard">>], Req, U) -> np_util:ok(Req, dash_for(U, np_stats:dashboard()));
handle(<<"GET">>, [<<"stream_status">>], Req, _U) -> np_util:ok(Req, np_stats:streams());
%% logo library of the transcode (stream editor > Transcode)
handle(<<"GET">>, [<<"transcode_logos">>], Req, _U) -> np_util:ok(Req, np_logos:list());
handle(<<"POST">>, [<<"transcode_logos">>], Req0, U) ->
    {B, Req} = np_util:body(Req0),
    pcall(Req, fun() ->
                       R = np_logos:add(maps:get(<<"name">>, B, <<>>), maps:get(<<"data">>, B, undefined)),
                       np_log:act(U, np_util:ip(Req), <<"upload_logo">>, <<"transcode_logo">>, maps:get(<<"id">>, R), #{<<"name">> => maps:get(<<"name">>, R)}),
                       R
               end);
handle(<<"DELETE">>, [<<"transcode_logos">>, Id], Req, U) ->
    pcall(Req, fun() ->
                       I = np_util:int(Id, 0),
                       np_logos:delete(I),
                       np_log:act(U, np_util:ip(Req), <<"delete_logo">>, <<"transcode_logo">>, I, #{}),
                       #{<<"ok">> => true}
               end);
%% ?t=live|movie|episode|series&id=N: who watches that channel / movie / episode / series now (like XUI)
handle(<<"GET">>, [<<"connections">>], Req, _U) ->
    Qs = np_util:qs(Req),
    All = np_lines:connections(all),
    Id = np_util:int(maps:get(<<"id">>, Qs, 0), 0),
    Of = fun(Ty, Ids) -> [M || M = #{<<"type">> := T, <<"content_id">> := C} <- All, T =:= Ty, lists:member(np_util:int(C, 0), Ids)] end,
    np_util:ok(Req, case maps:get(<<"t">>, Qs, <<>>) of
        <<"live">> -> Of(<<"live">>, [Id]);
        <<"movie">> -> Of(<<"movie">>, [Id]);
        <<"episode">> -> Of(<<"series">>, [Id]);
        <<"series">> -> Of(<<"series">>, [E || #{<<"id">> := E} <- np_db:rows("SELECT id FROM episodes WHERE series_id = $1", [Id])]);
        %% Servers: who is connected to this server now
        <<"server">> -> [M || M <- All, np_util:int(maps:get(<<"node">>, M, 1), 1) =:= Id];
        _ -> All
    end);
handle(<<"DELETE">>, [<<"connections">>, Cid], Req, U) ->
    np_lines:kill(Cid),
    np_log:act(U, np_util:ip(Req), <<"kill_connection">>, <<"connection">>, null, #{<<"conn">> => Cid}),
    np_util:ok(Req, #{<<"ok">> => true});
%% Announcement cards: a picture for a few seconds to chosen viewers (np_cards); renewal cards (np_rcards): the
%% resellers' (approval, turn off) and the admin's own (owner 0, for the lines without a reseller)
handle(<<"GET">>, [<<"cards">>, <<"renewal">>], Req, _U) -> np_util:ok(Req, np_rcards:admin_list());
handle(<<"GET">>, [<<"cards">>, <<"renewal">>, <<"options">>], Req, _U) -> np_util:ok(Req, np_rcards:options());
handle(<<"PUT">>, [<<"cards">>, <<"renewal">>, <<"options">>], Req, U) ->
    {B, R} = np_util:body(Req),
    {ok, M} = np_rcards:set_options(B, U, np_util:ip(R)),
    np_util:ok(R, M);
handle(<<"GET">>, [<<"cards">>, <<"renewal">>, <<"mine">>], Req, _U) -> np_util:ok(Req, np_rcards:card(0));
handle(<<"PUT">>, [<<"cards">>, <<"renewal">>, <<"mine">>], Req, U) ->
    {B, R} = np_util:body(Req),
    case np_rcards:save(0, B, {U, np_util:ip(R)}) of {ok, M} -> np_util:ok(R, M); {error, E} -> np_util:err(R, 400, E) end;
handle(<<"PUT">>, [<<"cards">>, <<"renewal">>, <<"mine">>, <<"logo">>], Req, U) ->
    {B, R} = np_util:body(Req),
    case np_rcards:logo(0, B, {U, np_util:ip(R)}) of {ok, M} -> np_util:ok(R, M); {error, E} -> np_util:err(R, 400, E) end;
handle(<<"POST">>, [<<"cards">>, <<"renewal">>, <<"mine">>, <<"preview">>], Req, _U) ->
    {B, R} = np_util:body(Req),
    case np_rcards:render(0, B) of {ok, P} -> np_util:reply(R, 200, P, <<"image/png">>); {error, E} -> np_util:err(R, 400, E) end;
handle(<<"POST">>, [<<"cards">>, <<"renewal">>, Id, <<"approve">>], Req, U) ->
    {_, R} = np_util:body(Req),
    case np_rcards:approve(np_util:int(Id, 0), U, np_util:ip(R)) of ok -> np_util:ok(R, #{<<"ok">> => true}); {error, E} -> np_util:err(R, 409, E) end;
handle(<<"POST">>, [<<"cards">>, <<"renewal">>, Id, <<"reject">>], Req, U) ->
    {B, R} = np_util:body(Req),
    case np_rcards:reject(np_util:int(Id, 0), maps:get(<<"reason">>, B, <<>>), U, np_util:ip(R)) of
        ok -> np_util:ok(R, #{<<"ok">> => true});
        {error, E = <<"The reason", _/binary>>} -> np_util:err(R, 400, E);
        {error, E} -> np_util:err(R, 409, E)
    end;
handle(<<"PUT">>, [<<"cards">>, <<"renewal">>, Id], Req, U) ->
    {B, R} = np_util:body(Req),
    case np_rcards:admin_off(np_util:int(Id, 0), maps:get(<<"admin_off">>, B, false) =:= true, U, np_util:ip(R)) of
        ok -> np_util:ok(R, #{<<"ok">> => true});
        {error, E} -> np_util:err(R, 404, E)
    end;
handle(<<"GET">>, [<<"cards">>, <<"renewal">>, Id, <<"image">>], Req, _U) ->
    Which = proplists:get_value(<<"which">>, cowboy_req:parse_qs(Req), <<"approved">>),
    case np_rcards:admin_image(np_util:int(Id, 0), Which) of {ok, P} -> np_util:reply(Req, 200, P, <<"image/png">>); {error, _} -> np_util:err(Req, 404, <<"Not found">>) end;
handle(<<"GET">>, [<<"cards">>], Req, _U) -> np_util:ok(Req, np_cards:list());
handle(<<"GET">>, [<<"cards">>, <<"options">>], Req, _U) -> np_util:ok(Req, np_cards:options());
handle(<<"PUT">>, [<<"cards">>, <<"options">>], Req, U) ->
    {B, R} = np_util:body(Req),
    case np_cards:save_options(B, U, np_util:ip(R)) of {ok, M} -> np_util:ok(R, M); {error, E} -> np_util:err(R, 400, E) end;
handle(<<"POST">>, [<<"cards">>, <<"render">>], Req, _U) ->
    {B, R} = np_util:body(Req),
    case np_cards:render(B) of {ok, P} -> np_util:reply(R, 200, P, <<"image/png">>); {error, E} -> np_util:err(R, 502, E) end;
handle(<<"POST">>, [<<"cards">>, <<"preview">>], Req, _U) ->
    {B, R} = np_util:body(Req),
    case np_cards:preview(B) of {ok, M} -> np_util:ok(R, M); {error, E} -> np_util:err(R, 400, E) end;
handle(<<"POST">>, [<<"cards">>], Req, U) ->
    {B, R} = np_util:body(Req),
    case np_cards:send(B, U, np_util:ip(R)) of {ok, M} -> np_util:ok(R, M); {error, E} -> np_util:err(R, 400, E) end;
handle(<<"GET">>, [<<"cards">>, Id, <<"status">>], Req, _U) ->
    case np_cards:status(np_util:int(Id)) of {ok, M} -> np_util:ok(Req, M); {error, _} -> np_util:err(Req, 404, <<"Not found">>) end;
handle(<<"GET">>, [<<"cards">>, Id, <<"image">>], Req, _U) ->
    case np_cards:image(np_util:int(Id)) of {ok, P} -> np_util:reply(Req, 200, P, <<"image/png">>); {error, _} -> np_util:err(Req, 404, <<"Not found">>) end;
handle(<<"GET">>, [<<"servers">>], Req, _U) -> np_util:ok(Req, servers_json());
handle(<<"GET">>, [<<"anti_block_status">>], Req, _U) -> np_util:ok(Req, np_cluster:anti_block_status());
handle(<<"GET">>, [<<"servers">>, Id], Req, _U) -> np_util:ok(Req, server_row(np_util:int(Id)));
%% Edit server > Domains, like XC VM's "Domains & IPs": the ordered list (main: first = playlists; LB: first = viewers)
handle(<<"GET">>, [<<"servers">>, Id, <<"domains">>], Req, _U) -> res(Req, np_domains:server_list(np_util:int(Id, 0), Req));
handle(<<"PUT">>, [<<"servers">>, Id, <<"domains">>], Req, U) ->
    {B, R} = np_util:body(Req),
    I = np_util:int(Id, 0),
    domains_reply(R, I, np_domains:save(I, maps:get(<<"domains">>, B, null), U, np_util:ip(R)));
handle(<<"POST">>, [<<"servers">>, Id, <<"domains">>, Did, <<"check">>], Req, _U) ->
    I = np_util:int(Id, 0),
    domains_reply(Req, I, np_domains:recheck(I, np_util:int(Did, 0)));
%% Edit server > Domains & IPs > Get certificate: a Let's Encrypt certificate of that domain's own (main server)
handle(<<"POST">>, [<<"servers">>, Id, <<"domains">>, Did, <<"ssl">>], Req, U) ->
    I = np_util:int(Id, 0),
    Res = np_domains:cert(I, np_util:int(Did, 0), U, np_util:ip(Req)),
    _ = Res =:= ok andalso ssl_on(1, false),
    domains_reply(Req, I, Res);
handle(<<"POST">>, [<<"servers">>], Req, U) ->
    {B, R} = np_util:body(Req),
    Ip = string:trim(maps:get(<<"ip">>, B, <<>>)),
    Pass = maps:get(<<"ssh_password">>, B, <<>>),
    %% "command": no password, the panel shows a one-line command to run on the new server instead
    Cmd = maps:get(<<"install_method">>, B, <<>>) =:= <<"command">>,
    Role = case maps:get(<<"role">>, B, <<"lb">>) of <<"proxy">> -> <<"proxy">>; _ -> <<"lb">> end,
    Parents = case maps:get(<<"parent_ids">>, B, []) of Ps when is_list(Ps) -> [np_util:int(X) || X <- Ps]; _ -> [] end,
    case {inet:parse_address(binary_to_list(Ip)), Cmd orelse (is_binary(Pass) andalso Pass =/= <<>>)} of
        {{error, _}, _} -> np_util:err(R, 400, <<"Enter a valid IP address">>);
        {_, false} -> np_util:err(R, 400, <<"The root SSH password is required for the installation">>);
        _ ->
            Port = np_util:int(maps:get(<<"http_port">>, B, 80), undefined),
            Tls = np_util:int(maps:get(<<"https_port">>, B, 443), undefined),
            Ssh = np_util:int(maps:get(<<"ssh_port">>, B, 22), 22),
            case np_cluster:check_ports(Port, Tls, Ssh) of
                {error, PM} -> np_util:err(R, 400, PM);
                ok ->
            case np_db:q("INSERT INTO servers(name, role, ip, ssh_port, http_port, https_port, max_clients, notes, api_key, status, parent_ids) "
                         "VALUES ($1, $8, $2, $3, $4, $10, $5, $6, $7, $11, ARRAY(SELECT id FROM servers WHERE id = ANY($9::bigint[]) AND role <> 'proxy' ORDER BY id)) RETURNING id",
                         [case maps:get(<<"name">>, B, <<>>) of <<>> when Role =:= <<"proxy">> -> <<"Proxy ", Ip/binary>>; <<>> -> <<"LB ", Ip/binary>>; N -> N end, Ip, Ssh, Port,
                          np_util:int(maps:get(<<"max_clients">>, B, 0), 0), maps:get(<<"notes">>, B, <<>>), np_util:rand_str(48), Role, Parents, Tls,
                          case Cmd of true -> <<"waiting">>; false -> <<"installing">> end]) of
                {ok, 1, _, [{Id}]} ->
                    np_cluster:push_proxies(),
                    np_log:act(U, np_util:ip(R), <<"create">>, <<"servers">>, Id, #{<<"ip">> => Ip}),
                    case Cmd of
                        true -> join_reply(R, Id);
                        false ->
                            np_cluster:install(Id, maps:get(<<"ssh_user">>, B, <<"root">>), Pass, Ssh),
                            np_util:ok(R, server_row(Id))
                    end;
                {error, _} = E -> np_api:db_error(R, E)
            end
            end
    end;
%% a new one-line install command for a server (the first one expired, or a reinstall without the root password)
handle(<<"POST">>, [<<"servers">>, Id, <<"join">>], Req, U) ->
    {B, R} = np_util:body(Req),
    I = np_util:int(Id),
    case np_db:val("SELECT status FROM servers WHERE id = $1 AND role <> 'main'", [I]) of
        St when is_binary(St) ->
            maps:is_key(<<"ssh_port">>, B) andalso
                np_db:q("UPDATE servers SET ssh_port = $2 WHERE id = $1", [I, np_util:int(maps:get(<<"ssh_port">>, B), 22)]),
            St =:= <<"failed">> andalso np_db:q("UPDATE servers SET status = 'waiting' WHERE id = $1", [I]),
            np_log:act(U, np_util:ip(R), <<"install_command">>, <<"servers">>, I, #{}),
            join_reply(R, I);
        _ -> np_util:err(R, 404, <<"Unknown server">>)
    end;
handle(<<"PUT">>, [<<"servers">>, Id], Req, U) ->
    {B, R} = np_util:body(Req),
    I = np_util:int(Id),
    case {server_ports(I, B), lb_fields(B)} of
        {{error, PM}, _} -> np_util:err(R, 400, PM);
        {_, {error, LM}} -> np_util:err(R, 400, LM);
        {Ports, ok} ->
            case port_lists(I, B, Ports) of
                {error, XM} -> np_util:err(R, 400, XM);
                Lists -> update_server(I, B, Ports, Lists, R, U)
            end
    end;
handle(<<"POST">>, [<<"servers">>, Id, <<"install">>], Req, U) ->
    {B, R} = np_util:body(Req),
    I = np_util:int(Id),
    case maps:get(<<"ssh_password">>, B, <<>>) of
        P when is_binary(P), P =/= <<>>, I =/= 1 ->
            case np_cluster:install(I, maps:get(<<"ssh_user">>, B, <<"root">>), P, np_util:int(maps:get(<<"ssh_port">>, B, 22), 22)) of
                ok ->
                    np_db:q("UPDATE servers SET ssh_port = $2 WHERE id = $1", [I, np_util:int(maps:get(<<"ssh_port">>, B, 22), 22)]),
                    np_log:act(U, np_util:ip(R), <<"reinstall">>, <<"servers">>, I, #{}),
                    np_util:ok(R, #{<<"ok">> => true});
                {error, M} -> np_util:err(R, 409, M)
            end;
        _ -> np_util:err(R, 400, <<"The root SSH password is required">>)
    end;
handle(<<"POST">>, [<<"servers">>, Id, <<"update">>], Req, U) ->
    I = np_util:int(Id),
    case np_cluster:update(I) of
        ok ->
            np_log:act(U, np_util:ip(Req), <<"update_engine">>, <<"servers">>, I, #{}),
            np_util:ok(Req, #{<<"ok">> => true, <<"message">> => <<"Update started">>});
        {error, M} -> np_util:err(Req, 409, M)
    end;
handle(<<"POST">>, [<<"servers">>, <<"all">>, <<"action">>], Req, U) ->
    %% Update all binaries / Restart all services: every load balancer and proxy (and the main server for a restart)
    {B, R} = np_util:body(Req),
    Act = maps:get(<<"action">>, B, <<>>),
    case lists:member(Act, [<<"update_binaries">>, <<"restart_services">>]) of
        false -> np_util:err(R, 400, <<"Unknown action">>);
        true ->
            Waiting = [W || #{<<"id">> := W} <- np_db:rows("SELECT id FROM servers WHERE status = 'waiting'", [])],
            Ids = [I || #{<<"id">> := I, <<"role">> := Ro} <- np_cluster:servers(), Ro =/= <<"main">>, not lists:member(I, Waiting)],
            [server_action(I, Act, U, np_util:ip(R)) || I <- Ids],
            Main = case Act of <<"restart_services">> -> server_action(1, Act, U, np_util:ip(R)); _ -> skip end,
            np_util:ok(R, #{<<"servers">> => length(Ids), <<"main">> => case Main of {error, M} -> M; skip -> null; _ -> <<"ok">> end})
    end;
handle(<<"GET">>, [<<"servers">>, <<"1">>, <<"action">>], Req, _U) -> np_util:ok(Req, np_cluster:main_action_status());
handle(<<"POST">>, [<<"servers">>, Id, <<"action">>], Req, U) ->
    {B, R} = np_util:body(Req),
    case server_action(np_util:int(Id), maps:get(<<"action">>, B, <<>>), U, np_util:ip(R)) of
        {ok, M} -> np_util:ok(R, #{<<"ok">> => true, <<"message">> => M});
        {error, M} -> np_util:err(R, 400, np_util:bin(M))
    end;
handle(<<"POST">>, [<<"quick_tools">>, Key], Req, U) -> res(Req, np_tools:run(Key, U, np_util:ip(Req)));
handle(<<"GET">>, [<<"mass">>, Res, <<"undo">>], Req, U) ->
    case np_perm:has(U, np_mass:page(Res)) of
        false -> np_util:err(Req, 403, <<"Your group cannot edit this content">>);
        true -> {ok, J} = np_mass:last_undo(Res), np_util:ok(Req, J)
    end;
handle(<<"POST">>, [<<"mass">>, Res, <<"undo">>, Id], Req, U) ->
    case np_perm:has(U, np_mass:page(Res)) of
        false -> np_util:err(Req, 403, <<"Your group cannot edit this content">>);
        true ->
            case np_mass:undo(Res, np_util:int(Id), U, np_util:ip(Req)) of
                {ok, X} -> np_util:ok(Req, X);
                {error, M} when is_binary(M) -> np_util:err(Req, 400, M);
                E -> np_api:db_error(Req, E)
            end
    end;
handle(<<"GET">>, [<<"lines">>, Id, <<"extend">>], Req, _U) ->
    res(Req, np_renew:admin_quote(np_util:int(Id), np_util:int(maps:get(<<"package_id">>, np_util:qs(Req), 0), 0)));
handle(<<"POST">>, [<<"lines">>, Id, <<"extend">>], Req, U) ->
    {B, R} = np_util:body(Req),
    Pid = np_util:int(maps:get(<<"package_id">>, B, 0), 0),
    case np_renew:admin_extend(np_util:int(Id), Pid) of
        {ok, L} ->
            np_log:act(U, np_util:ip(R), <<"extend">>, <<"lines">>, np_util:int(Id), #{<<"package_id">> => Pid}),
            np_util:ok(R, L);
        E -> res(R, E)
    end;
handle(<<"POST">>, [<<"mass">>, Res], Req, U) ->
    {B, R} = np_util:body(Req),
    case np_perm:has(U, np_mass:page(Res)) of
        false -> np_util:err(R, 403, <<"Your group cannot edit this content">>);
        true ->
            case np_mass:apply(Res, B, U, np_util:ip(R)) of
                {ok, X} -> np_util:ok(R, X);
                {error, M} when is_binary(M) -> np_util:err(R, 400, M);
                E -> np_api:db_error(R, E)
            end
    end;
handle(<<"POST">>, [<<"servers">>, <<"1">>, <<"ssl">>], Req, U) ->
    {B, R} = np_util:body(Req),
    D = string:lowercase(string:trim(maps:get(<<"domain">>, B, <<>>))),
    case np_cluster:ssl_issue(D, maps:get(<<"test">>, B, false) =:= true, maps:get(<<"use_in_playlists">>, B, true) =:= true) of
        ok ->
            ssl_on(1, maps:get(<<"test">>, B, false) =:= true),
            np_log:act(U, np_util:ip(R), <<"ssl_issue">>, <<"servers">>, 1, #{<<"domain">> => D}),
            np_util:ok(R, #{<<"ok">> => true});
        {error, M} -> np_util:err(R, 400, M)
    end;
handle(<<"POST">>, [<<"servers">>, Id, <<"ssl">>], Req, U) ->
    {B, R} = np_util:body(Req),
    I = np_util:int(Id),
    case np_cluster:lb_ssl(I, maps:get(<<"mode">>, B, <<"sslip">>), maps:get(<<"domain">>, B, <<>>), maps:get(<<"test">>, B, false) =:= true) of
        {ok, D} ->
            ssl_on(I, maps:get(<<"test">>, B, false) =:= true),
            np_log:act(U, np_util:ip(R), <<"ssl_issue">>, <<"servers">>, I, #{<<"domain">> => D}),
            np_util:ok(R, #{<<"ok">> => true, <<"domain">> => D});
        {error, M} -> np_util:err(R, 400, M)
    end;
handle(<<"DELETE">>, [<<"servers">>, <<"1">>], Req, _U) -> np_util:err(Req, 400, <<"The main server cannot be removed">>);
handle(<<"DELETE">>, [<<"servers">>, Id], Req, U) ->
    I = np_util:int(Id),
    case np_cluster:uninstall(I, np_util:qv(Req, <<"force">>) =:= <<"1">>) of
        ok ->
            np_db:q("UPDATE streams SET server_ids = array_remove(server_ids, $1::bigint)", [I]),
            np_db:q("UPDATE servers SET parent_ids = array_remove(parent_ids, $1::bigint)", [I]),
            np_cluster:push_proxies(),
            np_cache:bump(),
            np_log:act(U, np_util:ip(Req), <<"delete">>, <<"servers">>, I, #{}),
            np_util:ok(Req, #{<<"deleted">> => 1});
        {error, M} -> np_util:err(Req, 409, M)
    end;
handle(<<"POST">>, [<<"watch_logs">>, <<"clear">>], Req, U) ->
    {B, R} = np_util:body(Req),
    {ok, N} = case np_util:int(maps:get(<<"folder_id">>, B, 0), 0) of
                  %% items deleted in the panel stay remembered (their file must not be added again)
                  0 -> np_db:q("DELETE FROM watch_logs WHERE status <> 'removed'", []);
                  F -> np_db:q("DELETE FROM watch_logs WHERE folder_id = $1 AND status <> 'removed'", [F])
              end,
    np_log:act(U, np_util:ip(R), <<"clear">>, <<"watch_logs">>, null, #{<<"deleted">> => N}),
    np_util:ok(R, #{<<"deleted">> => N});
handle(M, [<<"watch_logs">> | Rest], Req, _U) when (M =:= <<"POST">> andalso Rest =/= [<<"bulk">>]) orelse M =:= <<"PUT">> ->
    np_util:err(Req, 405, <<"Method not allowed">>);
%% Movies / Series > Audio languages (np_audio) and the Viewers column
handle(<<"GET">>, [<<"vod_audio">>], Req, _U) -> np_util:ok(Req, np_audio:status());
handle(<<"PUT">>, [<<"vod_audio">>], Req, U) ->
    {B, R} = np_util:body(Req),
    Rules = np_audio:set_rules(B),
    np_log:act(U, np_util:ip(R), <<"audio_rules">>, <<"movies">>, null, Rules),
    np_util:ok(R, Rules);
%% Quick tools > Link language categories
handle(<<"GET">>, [<<"vod_audio">>, <<"import">>], Req, _U) -> np_util:ok(Req, np_audio:import_preview());
handle(<<"POST">>, [<<"vod_audio">>, <<"import">>], Req, U) ->
    {B, R} = np_util:body(Req),
    try np_audio:import_apply(maps:get(<<"items">>, B, [])) of
        Res -> np_log:act(U, np_util:ip(R), <<"audio_import">>, <<"categories">>, null, Res), np_util:ok(R, Res)
    catch throw:M -> np_util:err(R, 400, M)
    end;
handle(<<"POST">>, [<<"vod_audio">>, A], Req, U) when A =:= <<"scan">>; A =:= <<"apply">> ->
    {B, R} = np_util:body(Req),
    Re = maps:get(<<"rescan">>, B, false) =:= true,
    case case A of <<"scan">> -> np_audio:scan(#{rescan => Re, apply => false}); _ -> np_audio:apply_now() end of
        ok -> np_log:act(U, np_util:ip(R), <<"audio_", A/binary>>, <<"movies">>, null, #{<<"rescan">> => Re}), np_util:ok(R, #{<<"ok">> => true});
        {error, M} -> np_util:err(R, 409, M)
    end;
handle(<<"GET">>, [<<"vod_viewers">>], Req, _U) -> np_util:ok(Req, np_audio:viewers());
%% watch folder form: the libraries of a Plex server, and a Plex account's token (its password is never kept)
handle(<<"POST">>, [<<"plex">>, <<"sections">>], Req, _U) ->
    {B, R} = np_util:body(Req),
    Tok = case maps:get(<<"token">>, B, <<>>) of
              T when is_binary(T), T =/= <<>> -> T;
              _ -> case np_util:int(maps:get(<<"folder_id">>, B, 0), 0) of 0 -> <<>>; Fid -> np_util:bin(np_db:val("SELECT plex_token FROM watch_folders WHERE id = $1", [Fid])) end
          end,
    case np_plex:sections(np_util:bin(maps:get(<<"url">>, B, <<>>)), Tok) of
        {ok, L} -> np_util:ok(R, #{<<"sections">> => L});
        {error, E} -> np_util:err(R, 400, E)
    end;
handle(<<"POST">>, [<<"plex">>, <<"token">>], Req, _U) ->
    {B, R} = np_util:body(Req),
    case np_plex:sign_in(np_util:bin(maps:get(<<"username">>, B, <<>>)), np_util:bin(maps:get(<<"password">>, B, <<>>))) of
        {ok, T} -> np_util:ok(R, #{<<"token">> => T});
        {error, E} -> np_util:err(R, 400, E)
    end;
handle(<<"POST">>, [<<"watch_folders">>, Id, <<"scan">>], Req, U) ->
    np_watch:scan_now(np_util:int(Id)),
    np_log:act(U, np_util:ip(Req), <<"scan">>, <<"watch_folders">>, np_util:int(Id), #{}),
    np_util:ok(Req, #{<<"ok">> => true});
handle(<<"GET">>, [<<"genre_map">>], Req, _U) -> np_util:ok(Req, genre_map(kind(np_util:qv(Req, <<"kind">>, <<"movie">>))));
handle(<<"PUT">>, [<<"genre_map">>], Req, U) ->
    {B, R} = np_util:body(Req),
    K = kind(maps:get(<<"kind">>, B, <<>>)),
    Cat = case maps:get(<<"category_id">>, B, null) of null -> null; C -> np_util:int(C) end,
    Bqs = [np_util:int(X) || X <- case maps:get(<<"bouquet_ids">>, B, []) of L when is_list(L) -> L; _ -> [] end],
    case Cat =/= null andalso np_db:val("SELECT kind FROM categories WHERE id = $1", [Cat]) =/= K of
        true -> np_util:err(R, 400, <<"Choose a ", (kind_word(K))/binary, " category">>);
        false ->
            np_db:q("UPDATE genre_map SET category_id = $3, bouquet_ids = $4::bigint[] WHERE kind = $1 AND genre_id = $2",
                    [K, np_util:int(maps:get(<<"genre_id">>, B, 0)), Cat, Bqs]),
            np_log:act(U, np_util:ip(R), <<"genre_map">>, <<"watch_folders">>, null, maps:with([<<"kind">>, <<"genre_id">>, <<"category_id">>], B)),
            np_util:ok(R, genre_map(K))
    end;
handle(<<"POST">>, [<<"genre_map">>, <<"auto">>], Req, U) ->
    %% genres without a category: link the existing category of the same name, and (create) make the missing ones
    {B, R} = np_util:body(Req),
    K = kind(maps:get(<<"kind">>, B, <<>>)),
    {ok, Linked} = np_db:q("UPDATE genre_map SET category_id = np_genre_cat(kind, names) WHERE kind = $1 AND category_id IS NULL AND np_genre_cat(kind, names) IS NOT NULL", [K]),
    Prefix = np_util:bin(maps:get(<<"prefix">>, B, <<>>)),
    Fr = maps:get(<<"lang">>, B, <<"en">>) =:= <<"fr">>,
    Made = case maps:get(<<"create">>, B, false) of
               true ->
                   [begin
                        Name = <<Prefix/binary, (case Fr andalso length(Ns) > 1 of true -> lists:nth(2, Ns); false -> hd(Ns) end)/binary>>,
                        {ok, 1, _, [{Cid}]} = np_db:q("INSERT INTO categories(kind, name, sort) VALUES ($1, $2, (SELECT coalesce(max(sort), 0) + 1 FROM categories WHERE kind = $1)) RETURNING id", [K, Name]),
                        np_db:q("UPDATE genre_map SET category_id = $3 WHERE kind = $1 AND genre_id = $2", [K, G, Cid]),
                        Name
                    end || #{<<"genre_id">> := G, <<"names">> := Ns} <- np_db:rows("SELECT genre_id, names FROM genre_map WHERE kind = $1 AND category_id IS NULL ORDER BY names[1]", [K])];
               false -> []
           end,
    _ = (Linked > 0 orelse Made =/= []) andalso np_cache:bump() =:= ok,
    np_log:act(U, np_util:ip(R), <<"genre_map_auto">>, <<"watch_folders">>, null, #{<<"kind">> => K, <<"linked">> => Linked, <<"created">> => length(Made)}),
    np_util:ok(R, #{<<"linked">> => Linked, <<"created">> => length(Made), <<"rows">> => json:decode(genre_map(K))});
handle(<<"POST">>, [<<"providers">>, Id, <<"check">>], Req, _U) ->
    case np_providers:check(np_util:int(Id)) of
        {ok, _} -> {ok, J} = np_crud:get(np_crud:spec(<<"providers">>), np_util:int(Id), []), np_util:ok(Req, J);
        {error, M} -> np_util:err(Req, 400, M)
    end;
handle(<<"GET">>, [<<"providers">>, Id, <<"categories">>], Req, _U) ->
    pcall(Req, fun() -> np_providers:categories(np_util:int(Id), np_util:qv(Req, <<"kind">>, <<"live">>)) end);
handle(<<"GET">>, [<<"providers">>, Id, <<"items">>], Req, _U) ->
    pcall(Req, fun() -> np_providers:items(np_util:int(Id), np_util:qv(Req, <<"kind">>, <<"live">>), np_util:qv(Req, <<"category_id">>, <<>>)) end);
handle(<<"POST">>, [<<"providers">>, Id, <<"import">>], Req, U) ->
    {B, R} = np_util:body(Req),
    Kind = maps:get(<<"kind">>, B, <<"live">>),
    case lists:member(Kind, [<<"live">>, <<"movie">>, <<"series">>]) of
        false -> np_util:err(R, 400, <<"Unknown kind">>);
        true ->
            pcall(R, fun() ->
                Res = np_providers:import(np_util:int(Id), Kind, maps:get(<<"ids">>, B, []), B),
                np_log:act(U, np_util:ip(R), <<"import">>, <<"providers">>, np_util:int(Id), Res#{<<"kind">> => Kind}),
                Res
            end)
    end;
handle(<<"POST">>, [<<"epg">>, <<"automatch">>], Req, U) ->
    Res = np_epgmatch:match_all(),
    np_cache:bump(),
    np_log:act(U, np_util:ip(Req), <<"epg_automatch">>, <<"epg">>, null, Res),
    np_util:ok(Req, Res);
handle(<<"GET">>, [<<"epg">>, <<"unmatched">>], Req, _U) -> np_util:ok(Req, np_epgmatch:unmatched());
handle(<<"GET">>, [<<"epg">>, <<"programmes">>, Sid], Req, _U) -> np_util:ok(Req, np_recordings:programmes(np_util:int(Sid, 0)));
%% test a source from a server: what it carries (codecs, resolution, fps, audio), first byte time and bitrate
handle(<<"POST">>, [<<"import">>, <<"analyze">>], Req, _U) ->
    {B, R} = np_util:body(Req),
    case np_import:analyze(B) of
        {ok, M} -> np_util:ok(R, M);
        {error, E} -> np_util:err(R, 400, E)
    end;
handle(<<"GET">>, [<<"import">>, <<"local">>], Req, _U) -> np_util:ok(Req, np_import:local_counts());
handle(<<"POST">>, [<<"import">>, <<"start">>], Req, U) ->
    {B, R} = np_util:body(Req),
    case np_import:start(B, U) of
        {ok, Id} ->
            np_log:act(U, np_util:ip(R), <<"import_start">>, <<"import">>, Id, maps:with([<<"host">>, <<"port">>, <<"user">>, <<"db">>, <<"backup">>, <<"kinds">>, <<"mode">>], B)),
            np_util:ok(R, #{<<"id">> => Id});
        {error, E} -> np_util:err(R, 400, E)
    end;
handle(<<"GET">>, [<<"backups">>], Req, _U) ->
    np_util:ok(Req, #{<<"items">> => np_dbbackup:list(), <<"hour">> => np_util:si(<<"backup_hour">>, 4), <<"keep_days">> => np_util:si(<<"backup_keep_days">>, 7),
                      <<"per_day">> => length(np_dbbackup:hours()), <<"hours">> => np_dbbackup:hours(), <<"copy">> => np_dbbackup:copies()});
handle(<<"POST">>, [<<"backups">>, <<"copy">>], Req, U) ->
    case np_dbbackup:copy_now() of
        ok -> np_log:act(U, np_util:ip(Req), <<"backup_copy">>, <<"backups">>, 0, #{}), np_util:ok(Req, #{<<"ok">> => true});
        {error, E} -> np_util:err(Req, 400, E)
    end;
%% an admin who lost their phone: a full admin turns their two-step login off
handle(<<"POST">>, [<<"admins">>, Id, <<"2fa_reset">>], Req, U) ->
    N = np_util:int(Id, 0),
    case np_db:val("SELECT username FROM users WHERE id = $1 AND role = 'admin'", [N]) of
        Name when is_binary(Name) ->
            np_totp:reset(N),
            np_log:act(U, np_util:ip(Req), <<"two_step_reset">>, <<"user">>, N, #{username => Name}),
            np_util:ok(Req, #{<<"ok">> => true});
        _ -> np_util:err(Req, 404, <<"No such admin">>)
    end;
handle(<<"POST">>, [<<"backups">>], Req, U) ->
    case np_dbbackup:create() of
        {ok, N} -> np_log:act(U, np_util:ip(Req), <<"backup">>, <<"backups">>, 0, #{name => N}), np_util:ok(Req, #{<<"name">> => N});
        {error, E} -> np_util:err(Req, 500, E)
    end;
handle(<<"GET">>, [<<"backups">>, Name, <<"download">>], Req, _U) ->
    case np_dbbackup:file(Name) of
        {ok, P} -> cowboy_req:reply(200, #{<<"content-type">> => <<"application/octet-stream">>,
                                           <<"content-disposition">> => <<"attachment; filename=\"", Name/binary, "\"">>},
                                    {sendfile, 0, filelib:file_size(P), P}, Req);
        {error, E} -> np_util:err(Req, 404, E)
    end;
handle(<<"GET">>, [<<"backups">>, <<"upload">>], Req, _U) -> np_util:ok(Req, #{<<"size">> => np_dbbackup:upsize()});
handle(<<"POST">>, [<<"backups">>, <<"upload">>], Req, _U) ->
    Qs = cowboy_req:parse_qs(Req),
    case np_util:raw_body(Req) of
        {too_big, R} -> np_util:err(R, 413, <<"Upload chunk too big">>);
        {Data, R} ->
            case np_dbbackup:upload(np_util:int(proplists:get_value(<<"offset">>, Qs, <<>>), -1), Data) of
                {ok, Size} -> np_util:ok(R, #{<<"size">> => Size});
                {error, offset} -> np_util:err(R, 409, <<"The upload was interrupted">>);
                {error, E} -> np_util:err(R, 400, E)
            end
    end;
handle(<<"POST">>, [<<"backups">>, <<"upload">>, <<"done">>], Req, U) ->
    {B, R} = np_util:body(Req),
    case np_dbbackup:uploaded(np_util:bin(maps:get(<<"name">>, B, <<>>))) of
        {ok, N} -> np_log:act(U, np_util:ip(R), <<"backup_upload">>, <<"backups">>, 0, #{name => N}), np_util:ok(R, #{<<"name">> => N});
        {error, E} -> np_util:err(R, 400, E)
    end;
handle(<<"POST">>, [<<"backups">>, Name, <<"restore">>], Req, U) ->
    case np_dbbackup:restore(Name) of
        ok -> np_log:act(U, np_util:ip(Req), <<"restore">>, <<"backups">>, 0, #{name => Name}), np_util:ok(Req, #{<<"ok">> => true});
        {error, E} -> np_util:err(Req, 400, E)
    end;
handle(<<"DELETE">>, [<<"backups">>, Name], Req, _U) ->
    case np_dbbackup:delete(Name) of
        ok -> np_util:ok(Req, #{<<"ok">> => true});
        {error, E} when is_binary(E) -> np_util:err(Req, 404, E);
        _ -> np_util:err(Req, 400, <<"Could not delete">>)
    end;
handle(<<"GET">>, [<<"import">>, <<"backup">>], Req, _U) -> np_util:ok(Req, np_backup:state());
handle(<<"POST">>, [<<"import">>, <<"backup">>, <<"upload">>], Req, _U) ->
    Qs = cowboy_req:parse_qs(Req),
    Name = case proplists:get_value(<<"name">>, Qs) of N when is_binary(N), N =/= <<>> -> binary:part(N, 0, min(200, byte_size(N))); _ -> <<"backup.sql">> end,
    case np_util:raw_body(Req) of
        {too_big, R} -> np_util:err(R, 413, <<"Upload chunk too big">>);
        {Data, R} ->
            case np_backup:upload(np_util:int(proplists:get_value(<<"offset">>, Qs, <<>>), -1), Name, Data) of
                {ok, Size} -> np_util:ok(R, #{<<"size">> => Size});
                {error, offset} -> np_util:err(R, 409, <<"The upload was interrupted">>);
                {error, E} -> np_util:err(R, 400, E)
            end
    end;
handle(<<"POST">>, [<<"import">>, <<"backup">>, <<"open">>], Req, U) ->
    case np_backup:open() of
        ok ->
            St = np_backup:state(),
            np_log:act(U, np_util:ip(Req), <<"import_backup">>, <<"import">>, 0, maps:with([name, size], St)),
            np_util:ok(Req, St);
        {error, E} -> np_util:err(Req, 400, E)
    end;
handle(<<"DELETE">>, [<<"import">>, <<"backup">>], Req, _U) ->
    case np_backup:close() of
        ok -> np_util:ok(Req, #{<<"ok">> => true});
        {error, E} -> np_util:err(Req, 400, E)
    end;
handle(<<"GET">>, [<<"import">>, <<"jobs">>], Req, _U) -> {ok, J} = np_import:jobs(), np_util:ok(Req, J);
handle(<<"GET">>, [<<"import">>, <<"jobs">>, Id], Req, _U) ->
    case np_import:job(np_util:int(Id)) of
        {ok, <<"null">>} -> np_util:err(Req, 404, <<"not found">>);
        {ok, J} -> np_util:ok(Req, J)
    end;
%% the last test of each source of a saved channel, shown under it in the editor (Sources tab)
handle(<<"GET">>, [<<"source_tests">>, Id], Req, _U) ->
    {ok, J} = np_db:json("SELECT coalesce(json_agg(json_build_object('source', source, 'at', extract(epoch FROM at)::bigint, 'result', result)), '[]') "
                         "FROM stream_source_tests WHERE stream_id = $1", [np_util:int(Id, 0)]),
    np_util:ok(Req, J);
handle(<<"POST">>, [What], Req, U) when What =:= <<"probe">>; What =:= <<"tracks">> ->
    {B, R} = np_util:body(Req),
    Sid = np_util:int(maps:get(<<"stream_id">>, B, 0), 0),
    S = case Sid of 0 -> #{}; _ -> case np_db:row("SELECT sources, user_agent, headers, drm_keys, proxy_id, server_ids, tracks::text AS tracks, source_proxy FROM streams WHERE id = $1", [Sid]) of undefined -> #{}; Row -> Row end end,
    %% a typed source is tested alone; otherwise the form's (or the saved channel's) sources are tried in order like the engine does
    Clean = fun(L) when is_list(L) -> [Y || Y <- L, is_binary(Y), string:trim(Y) =/= <<>>]; (_) -> [] end,
    Srcs = case {maps:get(<<"source">>, B, <<>>), Clean(maps:get(<<"sources">>, B, []))} of
               {X, _} when is_binary(X), X =/= <<>> -> [X];
               {_, [_ | _] = L} -> L;
               _ -> Clean(maps:get(<<"sources">>, S, []))
           end,
    Pick = fun(K, D) -> case maps:get(K, B, undefined) of V when V =/= undefined, V =/= null -> V; _ -> maps:get(K, S, D) end end,
    Proxy = case Pick(<<"proxy_id">>, null) of
                null -> <<>>;
                P -> case np_db:val("SELECT url FROM source_proxies WHERE id = $1 AND enabled", [P]) of V when is_binary(V) -> V; _ -> <<>> end
            end,
    Keys = case maps:get(<<"drm_keys">>, B, <<>>) of K when is_binary(K), K =/= <<>> -> K; _ -> maps:get(<<"drm_keys">>, S, <<>>) end,
    %% each tested source with its own proxy setting (Edit stream > Sources), from the form or the saved channel
    {All, Modes} = case maps:get(<<"sources">>, B, undefined) of
                       L0 when is_list(L0), L0 =/= [] -> {L0, maps:get(<<"source_proxy">>, B, [])};
                       _ -> {maps:get(<<"sources">>, S, []), maps:get(<<"source_proxy">>, S, [])}
                   end,
    Ms = case Modes of M0 when is_list(M0) -> M0; _ -> [] end,
    Pairs = lists:zip(All, lists:sublist(Ms ++ lists:duplicate(length(All), <<>>), length(All))),
    ModeOf = fun(X) -> case [M || {Y, M} <- Pairs, is_binary(Y), string:trim(Y) =:= X, is_binary(M)] of [M | _] -> M; _ -> <<>> end end,
    Paths = case np_db:val("SELECT np_src_paths($1, $2::text[])::text", [Sid, [ModeOf(X) || X <- Srcs]]) of PJ when is_binary(PJ) -> json:decode(PJ); _ -> [] end,
    Srv = case np_util:int(maps:get(<<"server_id">>, B, 0), 0) of
              0 -> case maps:get(<<"server_ids">>, S, []) of [F | _] -> F; _ -> 1 end;
              N -> N
          end,
    case Srcs of
        [] -> np_util:err(R, 400, <<"Enter a source address">>);
        _ ->
            np_log:act(U, np_util:ip(R), What, <<"streams">>, case Sid of 0 -> null; _ -> Sid end, #{<<"server">> => Srv}),
            Body = #{<<"sources">> => Srcs, <<"proxy">> => Proxy, <<"user_agent">> => Pick(<<"user_agent">>, <<>>), <<"headers">> => Pick(<<"headers">>, <<>>),
                     <<"drm_keys">> => Keys, <<"tracks">> => np_lines:tracks(Pick(<<"tracks">>, #{})), <<"seconds">> => 12, <<"source_paths">> => Paths},
            case np_cluster:node_call(Srv, "/" ++ binary_to_list(What), Body, 45000) of
                {200, J} -> save_test(What, Sid, maps:get(<<"source">>, B, <<>>), J), np_util:ok(R, J);
                {error, _} -> np_util:err(R, 502, <<"The server is not reachable">>);
                {_, J} -> np_util:err(R, 502, J)
            end
    end;
handle(<<"POST">>, [<<"epg">>, <<"assign">>], Req, U) ->
    {B, R} = np_util:body(Req),
    Sid = np_util:int(maps:get(<<"stream_id">>, B, 0)),
    np_epgmatch:assign(Sid, case maps:get(<<"channel_id">>, B, <<>>) of null -> <<>>; C -> C end, np_util:int(maps:get(<<"source_id">>, B, 0), 0)),
    np_log:act(U, np_util:ip(R), <<"epg_assign">>, <<"streams">>, Sid, B),
    np_util:ok(R, #{<<"ok">> => true});
handle(<<"POST">>, [<<"reminders">>, <<"run">>], Req, U) ->
    R = np_remind:run_now(),
    np_log:act(U, np_util:ip(Req), <<"send_reminders">>, <<"settings">>, null, R),
    np_util:ok(Req, R);
handle(<<"POST">>, [<<"cache">>, <<"flush">>], Req, U) ->
    np_cache:bump(),
    np_cache:ldel(settings),
    np_log:act(U, np_util:ip(Req), <<"cache_flush">>, <<"cache">>, null, #{}),
    np_util:ok(Req, #{<<"ok">> => true});
handle(<<"GET">>, [<<"bans">>], Req, _U) -> np_util:ok(Req, np_lines:bans());
handle(<<"DELETE">>, [<<"bans">>, Ip], Req, U) ->
    np_lines:unban(Ip),
    np_log:act(U, np_util:ip(Req), <<"unban">>, <<"ip">>, null, #{<<"ip">> => Ip}),
    np_util:ok(Req, #{<<"ok">> => true});
handle(<<"GET">>, [<<"tmdb">>, Act], Req, _U) ->
    T = np_util:qv(Req, <<"type">>, <<"movie">>),
    try
        R = case Act of
                <<"search">> -> np_tmdb:search(T, np_util:qv(Req, <<"q">>, <<>>), np_util:qv(Req, <<"year">>, <<>>), np_util:qv(Req, <<"lang">>, <<>>));
                %% one season's episodes (episode form: TMDB per episode)
                <<"season">> ->
                    {_, Eps} = np_tmdb:season_full(np_util:int(np_util:qv(Req, <<"id">>, <<"0">>)), np_util:int(np_util:qv(Req, <<"season">>, <<"1">>)), np_util:qv(Req, <<"lang">>, <<>>)),
                    Eps =:= #{} andalso throw(<<"TMDB has no episode for this season">>),
                    [E#{<<"episode">> => N} || {N, E} <- lists:sort(maps:to_list(Eps))];
                _ -> np_tmdb:details(T, np_util:qv(Req, <<"id">>, <<"0">>), np_util:qv(Req, <<"lang">>, <<>>))
            end,
        np_util:ok(Req, R)
    catch throw:M -> np_util:err(Req, 400, M)
    end;
%% Content > Import list: live channels, movies and series of an M3U list, each kind only with its permission
%% a list of hundreds of MB: sent as it is (?raw=1, no JSON), the connection waits for it as long as it takes; the items
%% stay on the panel (token) and are imported by parts of the ones ticked
handle(<<"POST">>, [<<"list_import">>, Step], Req, U) when Step =:= <<"preview">>; Step =:= <<"import">> ->
    cowboy_req:cast({set_options, #{idle_timeout => 1800000}}, Req),
    {B, R} = case Step =:= <<"preview">> andalso np_util:qv(Req, <<"raw">>, <<>>) =:= <<"1">> of
                 true -> case np_util:raw_body(Req, 512000000) of {too_big, R0} -> {too_big, R0}; {T, R0} -> {#{<<"text">> => T, <<"slim">> => true}, R0} end;
                 false -> np_util:body(Req)
             end,
    Kinds = [K || {K, P} <- [{<<"live">>, <<"streams">>}, {<<"movie">>, <<"movies">>}, {<<"episode">>, <<"series">>}], np_perm:has(U, P)],
    Who = maps:get(<<"id">>, U, 0),
    try
        B =:= too_big andalso throw({vod, <<"This list is over 512 MB">>}),
        np_util:ok(R, case Step of <<"preview">> -> np_vodadd:list_preview(B, Kinds, Who); _ -> np_vodadd:list_import(B, Kinds, U, np_util:ip(R)) end)
    catch throw:{vod, M} -> np_util:err(R, 400, M)
    end;
%% M3U list of movies / series: preview, then import of the chosen items
handle(<<"POST">>, [<<"vod_m3u">>, Step], Req, U) when Step =:= <<"preview">>; Step =:= <<"import">> ->
    {B, R} = np_util:body(Req),
    try
        np_util:ok(R, case Step of <<"preview">> -> np_vodadd:m3u_preview(B); _ -> np_vodadd:m3u_import(B, U, np_util:ip(R)) end)
    catch throw:{vod, M} -> np_util:err(R, 400, M)
    end;
%% container of a file / link, read now (movie and episode forms, "Auto")
handle(<<"POST">>, [<<"vod_container">>], Req, _U) ->
    {B, R} = np_util:body(Req),
    try np_util:ok(R, np_vodadd:detect(B))
    catch throw:{vod, M} -> np_util:err(R, 400, M)
    end;
%% XC VM forms: server file browser, sources already added, folder import, provider movies / series
handle(<<"POST">>, [<<"preview">>], Req, U) ->
    {B, R} = np_util:body(Req),
    res(R, np_lines:preview_url(maps:get(<<"kind">>, B, <<>>), np_util:int(maps:get(<<"id">>, B, 0), 0), maps:get(<<"id">>, U), np_util:public_base(R)));
handle(<<"POST">>, [<<"vod_browse">>], Req, _U) -> vod(Req, fun np_vodadd:browse/1);
handle(<<"POST">>, [<<"playlist_folder">>], Req, _U) -> vod(Req, fun np_vodadd:folder_items/1);
handle(<<"POST">>, [<<"vod_exists">>], Req, _U) -> vod(Req, fun np_vodadd:exists/1);
handle(<<"POST">>, [<<"vod_folder_import">>], Req, U) -> vod(Req, fun(B) -> np_vodadd:folder_import(B, U) end);
handle(<<"POST">>, [<<"vod_folder_preview">>], Req, _U) -> vod(Req, fun np_vodadd:folder_preview/1);
handle(<<"POST">>, [<<"vod_provider">>, <<"search">>], Req, _U) -> vod(Req, fun np_providers:search/1);
%% Live streams > Advanced > Provider sync: the provider's channels (name or id) and Sync now
handle(<<"POST">>, [<<"stream_provider">>, <<"search">>], Req, _U) -> vod(Req, fun(B) -> np_providers:search(B#{<<"kind">> => <<"live">>}) end);
handle(<<"POST">>, [<<"stream_provider">>, <<"link">>], Req, _U) -> vod(Req, fun np_providers:live_link/1);
handle(<<"POST">>, [<<"streams">>, Id, <<"sync_provider">>], Req, _U) -> vod(Req, fun(_) -> np_providers:sync_stream(np_util:int(Id)) end);
handle(<<"POST">>, [<<"vod_provider">>, <<"pick">>], Req, _U) -> vod(Req, fun np_providers:pick/1);
handle(<<"POST">>, [<<"series">>, Id, <<"provider_episodes">>], Req, _U) -> vod(Req, fun(_) -> np_providers:series_episodes(np_util:int(Id)) end);
%% video files of a server folder (a whole season at once)
handle(<<"POST">>, [<<"vod_files">>], Req, _U) ->
    {B, R} = np_util:body(Req),
    try np_util:ok(R, np_vodadd:files(B))
    catch throw:{vod, M} -> np_util:err(R, 400, M)
    end;
handle(<<"POST">>, [<<"series">>, Id, <<"episodes">>], Req, U) ->
    {B, R} = np_util:body(Req),
    try np_util:ok(R, np_vodadd:season_bulk(np_util:int(Id), B, U))
    catch throw:{vod, M} -> np_util:err(R, 400, M)
    end;
%% bouquets of a channel / movie / series, from its form
handle(<<"GET">>, [Res, Id, <<"bouquets">>], Req, _U) when Res =:= <<"streams">>; Res =:= <<"movies">>; Res =:= <<"series">> ->
    np_util:ok(Req, np_vodadd:bouquets(Res, np_util:int(Id)));
handle(<<"PUT">>, [Res, Id, <<"bouquets">>], Req, U) when Res =:= <<"streams">>; Res =:= <<"movies">>; Res =:= <<"series">> ->
    {B, R} = np_util:body(Req),
    case np_perm:has(U, <<"bouquets">>) orelse np_perm:has(U, Res) of
        false -> np_util:err(R, 403, <<"Your group cannot change bouquets">>);
        true -> np_util:ok(R, np_vodadd:set_bouquets(Res, np_util:int(Id), maps:get(<<"ids">>, B, [])))
    end;
%% series info, seasons and episodes from TMDB (refresh = TMDB values replace the ones already set)
handle(<<"POST">>, [<<"series">>, Id, <<"tmdb">>], Req, U) ->
    {B, R} = np_util:body(Req),
    try
        Res = np_tmdb:fill_series(np_util:int(Id), maps:get(<<"refresh">>, B, false) =:= true),
        np_log:act(U, np_util:ip(R), <<"tmdb">>, <<"series">>, np_util:int(Id), Res),
        np_util:ok(R, Res)
    catch throw:M -> np_util:err(R, 400, M)
    end;
%% ---- Modules (like XC VM, with their own tables): install from a .zip or GitHub, settings, logs, program pages
handle(<<"GET">>, [<<"modules">>], Req, _U) -> np_util:ok(Req, #{<<"rows">> => np_modules:list()});
handle(<<"GET">>, [<<"modules">>, <<"market">>], Req, _U) -> np_util:ok(Req, #{<<"rows">> => np_modules:market()});
handle(<<"GET">>, [<<"modules">>, <<"menu">>], Req, _U) -> np_util:ok(Req, np_modules:menu());
handle(<<"GET">>, [<<"modules">>, <<"ui">>], Req, _U) -> np_util:ok(Req, np_modules:ui());
handle(<<"GET">>, [<<"modules">>, <<"panel_ui">>], Req, _U) -> np_util:ok(Req, np_modules:panel_ui(<<"admin">>));
%% the example module shipped with the panel (for developers): its details, its .zip, or checked then installed like any .zip
handle(<<"GET">>, [<<"modules">>, <<"example">>], Req, _U) -> np_util:ok(Req, np_modules:example());
handle(<<"GET">>, [<<"modules">>, <<"example">>, <<"zip">>], Req, _U) ->
    case np_modules:example_zip() of
        {ok, Bin} -> cowboy_req:reply(200, #{<<"content-type">> => <<"application/zip">>,
                                             <<"content-disposition">> => <<"attachment; filename=\"nexpanel-module-example-notes.zip\"">>}, Bin, Req);
        none -> np_util:err(Req, 404, <<"The example module is not in this panel">>)
    end;
handle(<<"POST">>, [<<"modules">>, <<"example">>, <<"review">>], Req, U) -> mod_reply(Req, np_modules:review_example(U, np_util:ip(Req)));
%% install / update in two steps: the module is checked (report), then installed when the admin confirms
handle(<<"POST">>, [<<"modules">>, <<"upload">>], Req, U) ->
    case np_util:raw_body(Req) of
        {too_big, R} -> np_util:err(R, 413, <<"The .zip is bigger than 30 MB">>);
        {Bin, R} -> mod_reply(R, np_modules:review_zip(Bin, U, np_util:ip(R)))
    end;
handle(<<"POST">>, [<<"modules">>, <<"github">>], Req, U) ->
    {B, R} = np_util:body(Req),
    mod_reply(R, np_modules:review_github(maps:get(<<"url">>, B, <<>>), U, np_util:ip(R)));
handle(<<"POST">>, [<<"modules">>, <<"install">>], Req, U) ->
    {B, R} = np_util:body(Req),
    mod_reply(R, np_modules:confirm(maps:get(<<"token">>, B, <<>>), maps:get(<<"accept">>, B, false) =:= true, maps:get(<<"confirm">>, B, <<>>),
                                    maps:get(<<"password">>, B, <<>>), {U, np_util:ip(R)}));
handle(<<"POST">>, [<<"modules">>, <<"discard">>], Req, _U) ->
    {B, R} = np_util:body(Req),
    mod_reply(R, np_modules:discard(maps:get(<<"token">>, B, <<>>)));
handle(<<"GET">>, [<<"modules">>, <<"jobs">>, Tok], Req, _U) ->
    case np_modules:job(Tok) of
        undefined -> np_util:err(Req, 404, <<"Unknown job">>);
        J -> np_util:ok(Req, J)
    end;
handle(<<"POST">>, [<<"modules">>, <<"check">>], Req, _U) -> np_modules:check_updates(), np_util:ok(Req, #{<<"rows">> => np_modules:list()});
handle(<<"POST">>, [<<"modules">>, Id, <<"update">>], Req, U) -> mod_reply(Req, np_modules:review_update(Id, U, np_util:ip(Req)));
handle(<<"POST">>, [<<"modules">>, Id, <<"rollback">>], Req, U) ->
    {B, R} = np_util:body(Req),
    mod_reply(R, np_modules:rollback(Id, maps:get(<<"password">>, B, <<>>), {U, np_util:ip(R)}));
handle(<<"POST">>, [<<"modules">>, Id, <<"libraries">>], Req, U) ->
    {B, R} = np_util:body(Req),
    mod_reply(R, np_modules:libraries(Id, maps:get(<<"password">>, B, <<>>), {U, np_util:ip(R)}));
handle(<<"POST">>, [<<"modules">>, Id, <<"enable">>], Req, U) ->
    {B, R} = np_util:body(Req),
    mod_reply(R, np_modules:enable(Id, maps:get(<<"enabled">>, B, true) =:= true, maps:get(<<"password">>, B, <<>>), {U, np_util:ip(R)}));
handle(<<"PUT">>, [<<"modules">>, Id, <<"settings">>], Req, U) ->
    {B, R} = np_util:body(Req),
    mod_reply(R, np_modules:save_settings(Id, maps:get(<<"settings">>, B, #{}), {U, np_util:ip(R)}));
handle(<<"GET">>, [<<"modules">>, Id, <<"logs">>], Req, _U) -> np_util:ok(Req, #{<<"lines">> => np_modules:logs(Id)});
handle(<<"DELETE">>, [<<"modules">>, Id], Req, U) ->
    Keep = np_util:qv(Req, <<"keep_data">>) =:= <<"1">>,
    mod_reply(Req, np_modules:uninstall(Id, Keep, {U, np_util:ip(Req)}));
handle(<<"GET">>, [<<"modules">>, Id, <<"frame">>], Req, _U) -> np_util:ok(Req, #{<<"ticket">> => np_modules:frame_ticket(Id)});
handle(_, [<<"modules">>, Id, <<"api">> | _], Req, U) -> np_modules:proxy(Id, Req, U);
handle(<<"GET">>, [<<"lookups">>], Req, U) ->
    {ok, J} = np_db:json(
        "SELECT json_build_object("
        "'categories', coalesce((SELECT json_agg(json_build_object('id', id, 'kind', kind, 'name', name) ORDER BY kind, sort, name) FROM categories), '[]'),"
        "'bouquets', coalesce((SELECT json_agg(json_build_object('id', id, 'name', name) ORDER BY id) FROM bouquets), '[]'),"
        "'proxies', coalesce((SELECT json_agg(json_build_object('id', id, 'name', name, 'group_id', group_id) ORDER BY id) FROM source_proxies), '[]'),"
        "'proxy_groups', coalesce((SELECT json_agg(json_build_object('id', id, 'name', name) ORDER BY lower(name)) FROM proxy_groups), '[]'),"
        "'packages', coalesce((SELECT json_agg(json_build_object('id', id, 'name', name, 'is_trial', is_trial, 'credit_cost', credit_cost, 'enabled', enabled, "
        "'duration_months', duration_months, 'duration_days', duration_days, 'trial_hours', trial_hours, 'max_connections', max_connections, 'bouquet_ids', bouquet_ids, 'default_bouquet_ids', default_bouquet_ids, 'forced_country', forced_country) ORDER BY id) FROM packages), '[]'),"
        "'resellers', coalesce((SELECT json_agg(json_build_object('id', id, 'name', username, 'parent_id', parent_id) ORDER BY username) FROM users WHERE role = 'reseller'), '[]'),"
        "'groups', coalesce((SELECT json_agg(json_build_object('id', id, 'name', name, 'is_admin', is_admin) ORDER BY is_admin DESC, id) FROM member_groups), '[]'),"
        "'servers', coalesce((SELECT json_agg(json_build_object('id', id, 'name', name, 'role', role) ORDER BY id) FROM servers WHERE role <> 'proxy'), '[]'),"
        "'providers', coalesce((SELECT json_agg(json_build_object('id', id, 'name', name) ORDER BY name) FROM providers), '[]'),"
        "'epg_sources', coalesce((SELECT json_agg(json_build_object('id', id, 'name', name) ORDER BY name) FROM epg_sources), '[]'))", []),
    %% each admin only gets the lists its pages use (domains: the addresses offered when copying a line's links)
    L = (json:decode(J))#{<<"domains">> => np_domains:links(Req)},
    np_util:ok(Req, maps:filter(fun(K, _) -> lists:any(fun(P) -> np_perm:has(U, P) end, lookup_pages(K)) end, L));
handle(<<"GET">>, [<<"content">>, Kind], Req, _U) ->
    %% compact id/name list for bouquet editor (more = extra categories: the item is listed under them too)
    Sql = case Kind of
              <<"live">> -> "SELECT coalesce(json_agg(json_build_object('id', s.id, 'name', s.name, 'category', c.name, 'cat', s.category_id, 'more', CASE WHEN cardinality(s.category_ids) > 0 THEN (SELECT json_agg(json_build_object('id', x.id, 'name', x.name)) FROM categories x WHERE x.id = ANY(s.category_ids) AND x.id IS DISTINCT FROM s.category_id) END) ORDER BY c.sort, c.name, s.sort, s.id), '[]') FROM streams s LEFT JOIN categories c ON c.id = s.category_id";
              <<"movie">> -> "SELECT coalesce(json_agg(json_build_object('id', s.id, 'name', s.name, 'category', c.name, 'cat', s.category_id, 'more', CASE WHEN cardinality(s.category_ids) > 0 THEN (SELECT json_agg(json_build_object('id', x.id, 'name', x.name)) FROM categories x WHERE x.id = ANY(s.category_ids) AND x.id IS DISTINCT FROM s.category_id) END) ORDER BY c.name, s.name), '[]') FROM movies s LEFT JOIN categories c ON c.id = s.category_id";
              _ -> "SELECT coalesce(json_agg(json_build_object('id', s.id, 'name', s.name, 'category', c.name, 'cat', s.category_id, 'more', CASE WHEN cardinality(s.category_ids) > 0 THEN (SELECT json_agg(json_build_object('id', x.id, 'name', x.name)) FROM categories x WHERE x.id = ANY(s.category_ids) AND x.id IS DISTINCT FROM s.category_id) END) ORDER BY c.name, s.name), '[]') FROM series s LEFT JOIN categories c ON c.id = s.category_id"
          end,
    {ok, J} = np_db:json(Sql, []),
    np_util:ok(Req, J);
handle(<<"GET">>, [<<"settings">>], Req, _U) ->
    np_util:ok(Req, masked_settings());
%% Settings > Integrations > Trusted proxies > Check: this page's request as the server saw it
handle(<<"GET">>, [<<"settings">>, <<"realip">>], Req, _U) ->
    Engine = element(1, cowboy_req:peer(Req)) =:= {127, 0, 0, 1},
    H = fun(K) -> case Engine of true -> cowboy_req:header(K, Req, <<>>); false -> <<>> end end,
    Ip = np_util:ip(Req),
    Sender = case H(<<"x-np-sender">>) of <<>> -> Ip; S -> S end,
    Fwd = [F || F <- binary:split(H(<<"x-np-fwd">>), <<", ">>, [global, trim_all])],
    np_util:ok(Req, #{<<"ip">> => Ip, <<"sender">> => Sender, <<"headers">> => Fwd,
                      <<"trusted">> => np_util:ip_in(Sender, np_util:ss(<<"trusted_proxies">>))});
%% Resellers > Edit > Their own domain > Test (the server domains are in Edit server > Domains)
handle(<<"POST">>, [<<"domains">>, <<"check">>], Req, _U) ->
    {B, R} = np_util:body(Req),
    case np_domains:parse(maps:get(<<"address">>, B, <<>>)) of
        {ok, A} -> np_util:ok(R, np_domains:check(A));
        error -> np_util:err(R, 400, <<"Enter a domain or IP, e.g. tv.example.com or https://tv.example.com">>)
    end;
%% API page (full administrators): keys shown to the page, never emptied, turned off instead
handle(<<"GET">>, [<<"api_keys">>], Req, _U) -> np_util:ok(Req, np_apikeys:info());
handle(<<"PUT">>, [<<"api_keys">>], Req, U) ->
    {B, R} = np_util:body(Req),
    case np_apikeys:save(B, np_util:ip(R), U) of {ok, M} -> np_util:ok(R, M); {error, E} -> np_util:err(R, 400, E) end;
handle(<<"GET">>, [<<"resellers">>, Id, <<"api_key">>], Req, _U) ->
    case np_apikeys:reseller(np_util:int(Id)) of {ok, M} -> np_util:ok(Req, M); {error, E} -> np_util:err(Req, 404, E) end;
handle(<<"PUT">>, [<<"resellers">>, Id, <<"api_key">>], Req, U) ->
    {B, R} = np_util:body(Req),
    case np_apikeys:save_reseller(np_util:int(Id), B, np_util:ip(R), U) of {ok, M} -> np_util:ok(R, M); {error, E} -> np_util:err(R, 400, E) end;
handle(<<"PUT">>, [<<"settings">>], Req, U) ->
    {B0, R} = np_util:body(Req),
    B = maps:filter(fun(K, V) -> not (lists:member(K, ?SECRET_SETTINGS) andalso V =:= <<"********">>) end,
                    maps:without([<<"status_video_ver">> | np_apikeys:keys()], B0)),
    case np_setcheck:check(B, np_db:settings(), np_util:ip(R)) of
        {error, K, Why} ->
            Msg = case K of null -> Why; _ -> <<K/binary, ": ", Why/binary>> end,
            np_util:reply(R, 400, np_util:enc(#{<<"error">> => Msg, <<"key">> => K, <<"reason">> => Why}));
        ok -> save_settings(B, R, U)
    end;
handle(<<"GET">>, [<<"security">>], Req, _U) -> np_util:ok(Req, np_security:summary());
handle(<<"GET">>, [<<"security">>, <<"audit">>], Req, _U) -> np_util:ok(Req, np_secaudit:get(false));
handle(<<"POST">>, [<<"security">>, <<"audit">>], Req, _U) -> np_util:ok(Req, np_secaudit:get(true));
handle(<<"GET">>, [<<"security">>, <<"events">>], Req, _U) ->
    case np_crud:list(np_crud:spec(<<"security_events">>), Req, []) of {ok, J} -> np_util:ok(Req, J); E -> np_api:db_error(Req, E) end;
handle(<<"POST">>, [<<"security">>, <<"ban">>], Req, U) ->
    {B, R} = np_util:body(Req),
    res(R, np_security:manual(B, U, np_util:ip(R)));
handle(<<"PUT">>, [<<"security">>, <<"settings">>], Req, U) ->
    {B0, R} = np_util:body(Req),
    B = maps:with(np_security:settings_keys(), B0),
    case np_security:check(B) of
        {error, K, Why} -> np_util:reply(R, 400, np_util:enc(#{<<"error">> => <<K/binary, ": ", Why/binary>>, <<"key">> => K, <<"reason">> => Why}));
        ok -> store_settings(B, R, U), np_util:ok(R, maps:with(np_security:settings_keys(), np_db:settings()))
    end;
handle(<<"GET">>, [<<"logs">>, <<"meta">>], Req, _U) -> np_util:ok(Req, logs_meta(none));
handle(<<"GET">>, [<<"logs">>, Kind], Req, _U) -> logs(Kind, Req);
handle(<<"POST">>, [<<"logs">>, <<"clients">>, <<"clear">>], Req, U) -> clear_client_logs(Req, U);
%% Map for many channels: same quality / audio / subtitle choice (rules like "*:aac:" fit every channel); only the parts sent change
handle(<<"POST">>, [<<"streams">>, <<"map">>], Req, U) ->
    {B, R} = np_util:body(Req),
    Ids = [I || I <- case maps:get(<<"ids">>, B, []) of L when is_list(L) -> L; _ -> [] end, is_integer(I)],
    Cat = case maps:get(<<"category_id">>, B, null) of C when is_integer(C) -> C; _ -> null end,
    Set = case maps:get(<<"set">>, B, #{}) of M when is_map(M) -> M; _ -> #{} end,
    Patch = maps:with([K || K <- [<<"video">>, <<"audio">>, <<"subs">>, <<"adaptive">>, <<"rs_all">>, <<"app_all">>], maps:is_key(K, Set)], np_lines:tracks(Set)),
    case {Ids, Cat, map_size(Patch)} of
        {_, _, 0} -> np_util:err(R, 400, <<"Choose what to change">>);
        {[], null, _} -> np_util:err(R, 400, <<"Select channels or a category">>);
        _ ->
            Done = [I || #{<<"id">> := I} <- np_db:rows("UPDATE streams SET tracks = tracks || $1::jsonb WHERE stream_type = 'live' "
                                                         "AND (id = ANY($2::bigint[]) OR category_id = $3::bigint) RETURNING id", [np_util:enc(Patch), Ids, Cat])],
            np_cache:bump(),
            spawn(fun() -> [catch stream_reload(I) || I <- Done] end),
            np_log:act(U, np_util:ip(R), <<"map">>, <<"streams">>, null, #{<<"count">> => length(Done), <<"category_id">> => Cat, <<"set">> => Patch}),
            np_util:ok(R, #{<<"updated">> => length(Done)})
    end;
%% Live streams > Restarts: what happened to the channel in the window, per server, with the latest events
handle(<<"GET">>, [<<"streams">>, Id, <<"restarts">>], Req, _U) ->
    Win = np_crud:restart_win(np_util:qs(Req)),
    Sid = np_util:int(Id, 0),
    From = [" FROM stream_log l LEFT JOIN servers sv ON sv.id = l.node_id WHERE l.stream_id = $1 AND l.kind <> '' AND l.created_at > now() - interval '", Win, "'"],
    By = ["SELECT coalesce(sv.name, 'Server ' || l.node_id) AS server, count(*) FILTER (WHERE l.kind = 'restart') AS restarts, "
          "count(*) FILTER (WHERE l.kind = 'fail') AS failures, count(*) FILTER (WHERE l.kind = 'switch') AS switches, "
          "max(l.created_at) FILTER (WHERE l.kind = 'restart') AS last_restart", From, " GROUP BY 1 ORDER BY 2 DESC, 3 DESC"],
    Ev = ["SELECT l.created_at, l.kind, l.message, coalesce(sv.name, 'Server ' || l.node_id) AS server", From, " ORDER BY l.created_at DESC LIMIT 200"],
    {ok, J} = np_db:json(iolist_to_binary(["SELECT json_build_object('window', '", Win, "', 'servers', coalesce((SELECT json_agg(b) FROM (", By, ") b), '[]'::json), "
                                                 "'events', coalesce((SELECT json_agg(e) FROM (", Ev, ") e), '[]'::json))"]), [Sid]),
    np_util:ok(Req, J);
handle(<<"POST">>, [<<"streams">>, Id, <<"control">>], Req, U) ->
    {B, R} = np_util:body(Req),
    Act = maps:get(<<"action">>, B, <<"restart">>),
    Sid = np_util:int(Id),
    case Act of
        %% stop never disables: on demand goes back to idle (next viewer starts it), 24/7 stays stopped until Start
        <<"stop">> -> np_db:q("UPDATE streams SET stopped = always_on WHERE id = $1", [Sid]);
        <<"start">> -> np_db:q("UPDATE streams SET enabled = true, stopped = false WHERE id = $1", [Sid]);
        <<"restart">> -> np_db:q("UPDATE streams SET stopped = false WHERE id = $1", [Sid]);
        _ -> ok
    end,
    Res = ctrl_all("/control", #{<<"action">> => Act, <<"id">> => Sid}),
    np_cache:bump(),
    np_log:act(U, np_util:ip(R), <<"stream_", Act/binary>>, <<"stream">>, Sid, #{}),
    case Res of
        {ok, _} -> np_util:ok(R, #{<<"ok">> => true});
        _ -> np_util:err(R, 502, <<"Streaming engine not reachable">>)
    end;
handle(<<"POST">>, [<<"resellers">>, Id, <<"credits">>], Req, U) ->
    {B, R} = np_util:body(Req),
    Amt = case maps:get(<<"amount">>, B, 0) of A when is_number(A) -> A; A -> np_util:int(A) end,
    Reason = maps:get(<<"reason">>, B, <<"Admin adjustment">>),
    case np_db:q("SELECT np_credit($1, $2::numeric, $3, $4, NULL)::float8", [np_util:int(Id), Amt, Reason, maps:get(<<"id">>, U)]) of
        {ok, _, [{Bal}]} ->
            np_log:act(U, np_util:ip(R), <<"credits">>, <<"reseller">>, np_util:int(Id), #{<<"amount">> => Amt, <<"reason">> => Reason}),
            np_util:ok(R, #{<<"credits">> => Bal});
        E -> np_api:db_error(R, E)
    end;
handle(<<"POST">>, [<<"epg_sources">>, Id, <<"import">>], Req, U) ->
    np_epg:import(np_util:int(Id)),
    np_log:act(U, np_util:ip(Req), <<"epg_import">>, <<"epg_source">>, np_util:int(Id), #{}),
    np_util:ok(Req, #{<<"ok">> => true, <<"message">> => <<"Import started">>});
handle(<<"POST">>, [<<"epg_sources">>, <<"import_all">>], Req, U) ->
    N = np_epg:import_all(),
    np_log:act(U, np_util:ip(Req), <<"epg_import_all">>, <<"epg_source">>, null, #{<<"queued">> => N}),
    np_util:ok(Req, #{<<"queued">> => N});
handle(<<"GET">>, [<<"epg">>, <<"langs">>], Req, _U) ->
    np_util:ok(Req, np_epgmatch:langs(np_util:int(np_util:qv(Req, <<"source">>, <<"0">>), 0), np_util:qv(Req, <<"channel">>, <<>>)));
handle(<<"GET">>, [<<"epg">>, <<"channels">>], Req, _U) ->
    np_util:ok(Req, np_epgmatch:search(np_util:int(np_util:qv(Req, <<"source">>, <<"0">>), 0), np_util:qv(Req, <<"q">>, <<>>)));
handle(<<"GET">>, [<<"categories">>, Id, <<"channels">>], Req, _U) ->
    %% Categories > edit > Channel order: its channels in the order apps, playlists, MAG and Enigma2 show them
    {ok, J} = np_db:json("SELECT coalesce(json_agg(json_build_object('id', s.id, 'name', s.name, 'logo', s.logo, 'enabled', s.enabled) "
                         "ORDER BY s.sort, s.id), '[]') FROM streams s WHERE s.category_id = $1 OR $1 = ANY(s.category_ids)", [np_util:int(Id, 0)]),
    np_util:ok(Req, J);
handle(<<"POST">>, [<<"categories">>, Id, <<"channel_order">>], Req, U) ->
    %% the list order becomes the Sort order of its channels; the ones not in the list (added meanwhile) go after
    {B, R} = np_util:body(Req),
    Cat = np_util:int(Id, 0),
    Ids = [I || I <- [np_util:int(X, 0) || X <- maps:get(<<"ids">>, B, [])], I > 0],
    case Ids of
        [] -> np_util:err(R, 400, <<"Nothing to reorder">>);
        _ ->
            {ok, N} = np_db:q(<<"WITH o AS (SELECT id, min(n) AS n FROM unnest($1::bigint[]) WITH ORDINALITY u(id, n) GROUP BY id), "
                                "c AS (SELECT s.id, s.sort FROM streams s WHERE s.category_id = $2 OR $2 = ANY(s.category_ids)), "
                                "p AS (SELECT c.id, coalesce(o.n, (SELECT max(n) FROM o) + row_number() OVER (PARTITION BY o.n IS NULL ORDER BY c.sort, c.id)) AS n "
                                "FROM c LEFT JOIN o ON o.id = c.id) "
                                "UPDATE streams s SET sort = p.n FROM p WHERE s.id = p.id AND s.sort IS DISTINCT FROM p.n::int">>, [Ids, Cat]),
            np_cache:bump(),
            np_log:act(U, np_util:ip(R), <<"channel_order">>, <<"categories">>, Cat, #{<<"channels">> => length(Ids)}),
            np_util:ok(R, #{<<"affected">> => N})
    end;
handle(<<"POST">>, [<<"categories">>, <<"order">>], Req, U) ->
    %% Categories > Reorder (drag and drop, like XC VM): the list order becomes the sort order of that type
    {B, R} = np_util:body(Req),
    Kind = maps:get(<<"kind">>, B, <<>>),
    Ids = [I || I <- [np_util:int(X, 0) || X <- maps:get(<<"ids">>, B, [])], I > 0],
    case lists:member(Kind, [<<"live">>, <<"movie">>, <<"series">>]) andalso Ids =/= [] of
        false -> np_util:err(R, 400, <<"Nothing to reorder">>);
        true ->
            {ok, N} = np_db:q(<<"UPDATE categories c SET sort = o.n FROM unnest($1::bigint[]) WITH ORDINALITY o(id, n) "
                                "WHERE c.id = o.id AND c.kind = $2 AND c.sort IS DISTINCT FROM o.n::int">>, [Ids, Kind]),
            np_cache:bump(),
            np_log:act(U, np_util:ip(R), <<"category_order">>, <<"categories">>, null, #{<<"kind">> => Kind, <<"ids">> => Ids}),
            np_util:ok(R, #{<<"affected">> => N})
    end;
handle(<<"POST">>, [<<"bouquets">>, <<"items">>], Req, U) ->
    %% add/remove content to several bouquets at once (bulk action of the content lists)
    {B, R} = np_util:body(Req),
    Ids = [np_util:int(I) || I <- maps:get(<<"ids">>, B, [])],
    Bq = [np_util:int(I) || I <- maps:get(<<"bouquet_ids">>, B, [])],
    Col = maps:get(maps:get(<<"kind">>, B, <<>>), #{<<"live">> => "live_ids", <<"movie">> => "movie_ids", <<"series">> => "series_ids"}, none),
    Act = maps:get(<<"action">>, B, <<"add">>),
    case Col =:= none orelse Ids =:= [] orelse Bq =:= [] of
        true -> np_util:err(R, 400, <<"Pick some content and at least one bouquet">>);
        false ->
            Set = case Act of
                      <<"remove">> -> [Col, " = ARRAY(SELECT x FROM unnest(", Col, ") WITH ORDINALITY u(x, i) WHERE NOT x = ANY($1::bigint[]) ORDER BY i)"];
                      _ -> [Col, " = ", Col, " || ARRAY(SELECT x FROM unnest($1::bigint[]) WITH ORDINALITY u(x, i) WHERE NOT x = ANY(", Col, ") ORDER BY i)"]
                  end,
            {ok, N} = np_db:q(iolist_to_binary(["UPDATE bouquets SET ", Set, " WHERE id = ANY($2::bigint[])"]), [Ids, Bq]),
            np_cache:bump(),
            np_log:act(U, np_util:ip(R), <<"bouquet_", Act/binary>>, <<"bouquets">>, null, #{<<"ids">> => Ids, <<"bouquet_ids">> => Bq}),
            np_util:ok(R, #{<<"affected">> => N})
    end;
handle(<<"POST">>, [Res, <<"bulk">>], Req, U) ->
    case lists:member(Res, ?RES) andalso not lists:member(Res, [<<"groups">>, <<"admins">>, <<"access_codes">>, <<"api_codes">>]) of
        true -> bulk(Res, Req, U);
        false -> np_util:err(Req, 404, <<"Not found">>)
    end;
handle(<<"GET">>, [<<"blocks">>], Req, _U) -> res(Req, np_blocks:list());
handle(<<"POST">>, [<<"blocks">>], Req, _U) ->
    {B, R} = np_util:body(Req),
    res(R, np_blocks:add(maps:get(<<"kind">>, B, <<>>), maps:get(<<"values">>, B, <<>>), maps:get(<<"note">>, B, <<>>)));
handle(<<"DELETE">>, [<<"blocks">>, Id], Req, _U) -> res(Req, np_blocks:delete(np_util:int(Id)));
handle(<<"GET">>, [<<"alerts">>], Req, _U) -> res(Req, np_resale:list(maps:get(<<"status">>, np_util:qs(Req), <<"open">>)));
handle(<<"POST">>, [<<"alerts">>, Id, <<"handled">>], Req, _U) -> np_resale:handle(np_util:int(Id)), res(Req, ok);
handle(<<"GET">>, [<<"tickets">>], Req, _U) ->
    Q = np_util:qs(Req), res(Req, np_tickets:list(admin, maps:get(<<"status">>, Q, <<"all">>), maps:get(<<"q">>, Q, <<>>)));
handle(<<"GET">>, [<<"tickets">>, <<"unread">>], Req, _U) -> res(Req, np_tickets:inbox(admin));
handle(<<"GET">>, [<<"tickets">>, Id], Req, _U) -> res(Req, np_tickets:get(admin, np_util:int(Id)));
handle(<<"POST">>, [<<"tickets">>, Id, <<"reply">>], Req, U) ->
    {B, R} = np_util:body(Req), res(R, np_tickets:reply(admin, np_util:int(Id), U, maps:get(<<"body">>, B, <<>>)));
handle(<<"POST">>, [<<"tickets">>, Id, <<"close">>], Req, _U) -> res(Req, np_tickets:close(admin, np_util:int(Id)));
handle(<<"GET">>, [<<"devices">>], Req, _U) ->
    res(Req, np_devices:list(admin, np_util:qs(Req)));
handle(<<"POST">>, [<<"devices">>], Req, _U) ->
    {B, R} = np_util:body(Req), res(R, np_devices:create(admin, B, np_util:ip(R)));
handle(<<"PUT">>, [<<"devices">>, Id], Req, _U) ->
    {B, R} = np_util:body(Req), res(R, np_devices:update(admin, np_util:int(Id), B));
handle(<<"DELETE">>, [<<"devices">>, Id], Req, _U) -> res(Req, np_devices:delete(admin, np_util:int(Id)));
handle(<<"GET">>, [<<"videos">>], Req, _U) -> res(Req, np_videos:list());
handle(<<"POST">>, [<<"videos">>, K], Req, _U) ->
    Q = np_util:qs(Req),
    {Data, R} = np_util:raw_body(Req),
    Done = maps:get(<<"done">>, Q, <<"0">>) =:= <<"1">>,
    case np_videos:upload(K, np_util:int(maps:get(<<"offset">>, Q, <<"0">>), 0), Data, Done) of
        {error, offset} -> np_util:err(R, 409, <<"Upload offset mismatch">>);
        Res -> Done andalso ctrl_all("/reload_settings", #{}), res(R, Res)
    end;
handle(<<"DELETE">>, [<<"videos">>, K], Req, _U) -> R = np_videos:delete(K), ctrl_all("/reload_settings", #{}), res(Req, R);
handle(<<"GET">>, [<<"lines">>, Id, <<"refund">>], Req, _U) -> res(Req, np_refund:quote(np_util:int(Id), null));
handle(<<"POST">>, [<<"lines">>, Id, <<"refund">>], Req, U) -> res(Req, np_refund:refund(np_util:int(Id), null, maps:get(<<"id">>, U)));
handle(<<"DELETE">>, [<<"api_codes">> | _], Req, _U) -> np_util:err(Req, 400, <<"An API address is turned off, not deleted">>);
handle(M, [Res | Rest], Req, U) ->
    case lists:member(Res, ?RES) of
        true -> crud(M, Res, Rest, Req, U);
        false -> np_util:err(Req, 404, <<"Not found">>)
    end;
handle(_, _, Req, _) -> np_util:err(Req, 404, <<"Not found">>).

lookup_pages(<<"categories">>) -> [<<"cards">>, <<"mass_edit">>, <<"streams">>, <<"movies">>, <<"series">>, <<"categories">>, <<"providers">>, <<"watch_folders">>, <<"epg">>, <<"recordings">>];
lookup_pages(<<"bouquets">>) -> [<<"mass_edit">>, <<"bouquets">>, <<"lines">>, <<"packages">>, <<"providers">>, <<"watch_folders">>, <<"recordings">>];
lookup_pages(<<"proxies">>) -> [<<"mass_edit">>, <<"streams">>, <<"movies">>, <<"series">>, <<"providers">>, <<"proxies">>];
lookup_pages(<<"proxy_groups">>) -> [<<"proxies">>, <<"streams">>];
lookup_pages(<<"packages">>) -> [<<"mass_edit">>, <<"packages">>, <<"lines">>, <<"groups">>, <<"resellers">>];
lookup_pages(<<"resellers">>) -> [<<"cards">>, <<"mass_edit">>, <<"lines">>, <<"resellers">>];
lookup_pages(<<"groups">>) -> [<<"groups">>, <<"admins">>, <<"access_codes">>, <<"resellers">>];
lookup_pages(<<"servers">>) -> [<<"mass_edit">>, <<"lines">>, <<"servers">>, <<"connections">>, <<"streams">>, <<"movies">>, <<"series">>, <<"providers">>, <<"watch_folders">>, <<"recordings">>];
lookup_pages(<<"providers">>) -> [<<"providers">>, <<"streams">>, <<"movies">>, <<"series">>];
lookup_pages(<<"epg_sources">>) -> [<<"mass_edit">>, <<"epg">>, <<"streams">>];
lookup_pages(<<"domains">>) -> [<<"lines">>, <<"resellers">>];
lookup_pages(_) -> [].

crud(<<"GET">>, Res, [], Req, U) ->
    case np_crud:list(read_spec(Res, U), Req, live_scope(Res, Req) ++ np_lines:box_scope(Res, Req)) of
        {ok, J} when Res =:= <<"lines">> -> np_util:ok(Req, np_lines:with_active(J, true));
        {ok, J} -> np_util:ok(Req, J);
        E -> np_api:db_error(Req, E)
    end;
crud(<<"GET">>, Res, [Id], Req, U) ->
    case np_crud:get(read_spec(Res, U), np_util:int(Id), []) of
        {ok, <<"null">>} -> np_util:err(Req, 404, <<"Not found">>);
        {ok, J} when Res =:= <<"lines">> -> np_util:ok(Req, np_lines:dns(json:decode(J)));
        {ok, J} -> np_util:ok(Req, J);
        E -> np_api:db_error(Req, E)
    end;
crud(<<"POST">>, Res, [], Req, U) ->
    {B00, R} = np_util:body(Req),
    case module_ref_ok(Res, undefined, B00, U) andalso rank_ok(Res, undefined, B00, U) andalso validate(Res, B00, undefined) of
        false -> np_util:err(R, 403, case module_ref_ok(Res, undefined, B00, U) of true -> ?RANK; false -> ?MODREF end);
        {error, Msg} -> np_util:err(R, 400, Msg);
        {ok, B0} -> create_res(Res, B0, R, U)
    end;
crud(<<"PUT">>, Res, [Id], Req, U) ->
    {B00, R} = np_util:body(Req),
    case rank_ok(Res, np_util:int(Id), B00, U) of
        false -> np_util:err(R, 403, ?RANK);
        true ->
            case module_ref_ok(Res, np_util:int(Id), B00, U) andalso self_guard(Res, np_util:int(Id), B00, U) andalso validate(Res, B00, np_util:int(Id)) of
                false ->
                    case module_ref_ok(Res, np_util:int(Id), B00, U) of
                        true -> np_util:err(R, 400, <<"You cannot disable your own account or change your own group">>);
                        false -> np_util:err(R, 403, ?MODREF)
                    end;
                {error, Msg} -> np_util:err(R, 400, Msg);
                {ok, B0} -> update_res(Res, Id, B0, R, U)
            end
    end;
crud(<<"DELETE">>, <<"admins">>, [Id], Req, U = #{<<"id">> := Me}) ->
    case np_util:int(Id) of
        Me -> np_util:err(Req, 400, <<"You cannot delete your own account">>);
        _ -> rank_delete(<<"admins">>, Id, Req, U)
    end;
crud(<<"DELETE">>, <<"groups">>, [<<"1">>], Req, _U) -> np_util:err(Req, 400, <<"The Administrators group cannot be removed">>);
crud(<<"DELETE">>, Res, [Id], Req, U) -> rank_delete(Res, Id, Req, U);
crud(_, _, _, Req, _) -> np_util:err(Req, 405, <<"Method not allowed">>).

%% XUI stream filters that need the engines' live state: Online / Down / Starting / Stopped, resolution, video and audio codec
live_scope(Res, Req) -> live_scope_qs(Res, np_util:qs(Req)).

live_scope_qs(<<"streams">>, Qs) ->
    St = np_stats:streams(),
    Norm = fun(S) -> << <<C>> || <<C>> <= string:lowercase(np_util:bin(S)), (C >= $a andalso C =< $z) orelse (C >= $0 andalso C =< $9) >> end,
    Info = fun(V) -> case maps:get(<<"info">>, V, null) of M when is_map(M) -> M; _ -> #{} end end,
    Has = fun(Key, Text) -> fun(V) -> binary:match(Norm(Text(Info(V))), Norm(Key)) =/= nomatch end end,
    Res = fun(I) -> W = np_util:int(maps:get(<<"width">>, I, 0)), H = np_util:int(maps:get(<<"height">>, I, 0)),
                    case H of 0 -> <<>>; _ -> iolist_to_binary([integer_to_list(W), "x", integer_to_list(H), " ", integer_to_list(H), "p"]) end end,
    Vid = fun(I) -> maps:get(<<"video">>, I, <<>>) end,
    Aud = fun(I) -> iolist_to_binary(lists:join(" ", [np_util:bin(maps:get(<<"codec">>, A, <<>>)) || A <- case maps:get(<<"audio">>, I, []) of L when is_list(L) -> L; _ -> [] end, is_map(A)])) end,
    Tests = [T || {K, Mk} <- [{<<"resolution">>, Res}, {<<"video">>, Vid}, {<<"audio">>, Aud}], V <- [maps:get(K, Qs, <<>>)], is_binary(V), Norm(V) =/= <<>>, T <- [Has(V, Mk)]]
         ++ [fun(V) -> maps:get(<<"status">>, V, <<>>) =:= S end || S <- case maps:get(<<"state">>, Qs, <<>>) of
                                                                        <<"online">> -> [<<"online">>]; <<"down">> -> [<<"down">>]; <<"starting">> -> [<<"connecting">>]; _ -> [] end],
    Ids = fun(F) -> [np_util:int(K) || {K, V} <- maps:to_list(St), is_map(V), F(V)] end,
    case {Tests, maps:get(<<"state">>, Qs, <<>>)} of
        {[], <<"stopped">>} -> [{"NOT (t.id = ANY(?::bigint[]))", Ids(fun(_) -> true end)}];
        {[], _} -> [];
        {_, <<"stopped">>} -> [{"FALSE", none}];
        _ -> [{"t.id = ANY(?::bigint[])", Ids(fun(V) -> lists:all(fun(T) -> T(V) end, Tests) end)}]
    end;
live_scope_qs(_, _) -> [].

%% ClearKey keys belong to the Administrators group: shown to them, write-only for other staff
read_spec(<<"streams">>, #{<<"group_id">> := 1}) -> (np_crud:spec(<<"streams">>))#{hide => []};
read_spec(Res, _U) -> np_crud:spec(Res).

crud_delete(Res, Id, Req, U) ->
    I = np_util:int(Id),
    before_delete(Res, [I]),
    case np_crud:delete(np_crud:spec(Res), [I], []) of
        {ok, N} ->
            _ = Res =:= <<"access_codes">> andalso np_access:invalidate(),
            _ = (Res =:= <<"proxy_regions">> orelse Res =:= <<"proxy_relays">> orelse Res =:= <<"proxies">>) andalso np_cluster:push_proxies(),
            _ = (Res =:= <<"proxies">> orelse Res =:= <<"proxy_groups">>) andalso proxy_alts_changed(),
            np_log:act(U, np_util:ip(Req), <<"delete">>, Res, I, #{}),
            np_util:ok(Req, #{<<"deleted">> => N});
        E -> np_api:db_error(Req, E)
    end.

create_res(Res, B00, R, U) ->
    B0 = auto_container(Res, null, B00),
    {B, Extra} = prep(Res, create, B0),
    case np_crud_create(Res, B, Extra) of
        {ok, J} ->
            Obj = json:decode(J),
            after_write(Res, create, Obj),
            np_log:act(U, np_util:ip(R), <<"create">>, Res, maps:get(<<"id">>, Obj, null), maps:without([<<"password">>, <<"drm_keys">>, <<"code">>], B0)),
            np_util:ok(R, fresh(Res, maps:get(<<"id">>, Obj, null), J));
        {error, no_fields} -> np_util:err(R, 400, <<"No fields">>);
        E -> np_api:db_error(R, E)
    end.

update_res(Res, Id, B00, R, U) ->
    B0 = case Res of
             <<"streams">> -> put(np_restart_on_edit, maps:get(<<"restart_on_edit">>, B00, undefined)), maps:remove(<<"restart_on_edit">>, B00);
             _ -> B00
         end,
    _ = Res =:= <<"providers">> andalso put(np_old_provider, np_providers:row(np_util:int(Id))) =/= x,
    _ = Res =:= <<"epg_sources">> andalso put(np_old_epg, np_db:row("SELECT url, offset_min FROM epg_sources WHERE id = $1", [np_util:int(Id)])) =/= x,
    {B, Extra} = prep(Res, update, auto_container(Res, Id, trial_renew(Res, Id, B0))),
    case np_crud_update(Res, np_util:int(Id), B, Extra) of
        {ok, <<"null">>} -> np_util:err(R, 404, <<"Not found">>);
        {ok, J} ->
            after_write(Res, update, json:decode(J)),
            _ = lists:member(password_hash, Extra) andalso np_auth:drop_sessions(np_util:int(Id), R) =:= ok,
            np_log:act(U, np_util:ip(R), <<"update">>, Res, np_util:int(Id), maps:without([<<"password">>, <<"drm_keys">>, <<"code">>], B0)),
            np_util:ok(R, fresh(Res, np_util:int(Id), J));
        E -> np_api:db_error(R, E)
    end.

vod(Req, F) ->
    {B, R} = np_util:body(Req),
    try np_util:ok(R, F(B))
    catch throw:{vod, M} -> np_util:err(R, 400, M);
          throw:M when is_binary(M) -> np_util:err(R, 400, M)
    end.

%% movie / episode container "auto": read from the file on its server or from the link (np_vodadd)
auto_container(Res, Id, B = #{<<"container">> := C}) when (Res =:= <<"movies">> orelse Res =:= <<"episodes">>),
                                                          (C =:= <<"auto">> orelse C =:= <<>> orelse C =:= null) ->
    Old = case Id =/= null andalso np_db:row(["SELECT source, server_id FROM ", Res, " WHERE id = $1"], [np_util:int(Id)]) of
              Row when is_map(Row) -> Row;
              _ -> #{}
          end,
    Src = string:trim(np_util:bin(maps:get(<<"source">>, B, maps:get(<<"source">>, Old, <<>>)))),
    Srv = case maps:get(<<"server_id">>, B, undefined) of undefined -> maps:get(<<"server_id">>, Old, null); 0 -> null; S -> S end,
    {Cont, _} = np_vodadd:container(Src, Srv),
    B#{<<"container">> => Cont};
auto_container(_, _, B) -> B.

%% the saved row with the same computed fields as the list (key counts, names)
fresh(Res, Id, J) when is_integer(Id) ->
    case np_crud:get(np_crud:spec(Res), Id, []) of {ok, J2} when J2 =/= <<"null">> -> J2; _ -> J end;
fresh(_, _, J) -> J.

%% origin addresses only for staff who may open the servers, provider names for those who may open providers
dash_for(U, D = #{<<"server_list">> := Ss, <<"providers">> := Ps}) ->
    D#{<<"server_list">> := case np_perm:has(U, <<"servers">>) of
                                true -> Ss;
                                false -> [maps:without([<<"ip">>, <<"domain">>, <<"http_port">>], S) || S <- Ss]
                            end,
       <<"providers">> := case np_perm:has(U, <<"providers">>) of true -> Ps; false -> [] end};
dash_for(_, D) -> D.

rank_delete(Res, Id, Req, U) ->
    case rank_ok(Res, np_util:int(Id), #{}, U) of
        true -> crud_delete(Res, Id, Req, U);
        false -> np_util:err(Req, 403, ?RANK)
    end.

%% a limited admin never reaches rights he lacks: not his own group, no stronger admin or group, no grant beyond his pages
rank_ok(Res, Id, B, U) when Res =:= <<"groups">>; Res =:= <<"admins">> -> np_perm:has(U, <<"*">>) orelse rank_ok1(Res, Id, B, U);
rank_ok(_, _, _, _) -> true.

rank_ok1(<<"groups">>, Id, B, U) ->
    Cur = group_rights(Id),
    Adm = maps:get(<<"is_admin">>, B, maps:get(adm, Cur)) =:= true,
    New = case maps:get(<<"permissions">>, B, undefined) of L when is_list(L) -> L; _ -> maps:get(perms, Cur) end,
    Id =/= maps:get(<<"group_id">>, U) andalso covers(U, rights(Cur)) andalso (not Adm orelse covers(U, New));
rank_ok1(<<"admins">>, Id, B, U) ->
    Target = case Id of undefined -> []; _ -> rights(group_rights(np_db:val("SELECT group_id FROM users WHERE id = $1 AND role = 'admin'", [Id]))) end,
    New = case maps:get(<<"group_id">>, B, undefined) of undefined -> []; G -> rights(group_rights(np_util:int(G, 0))) end,
    covers(U, Target) andalso covers(U, New).

group_rights(G) when is_integer(G) ->
    case np_db:row("SELECT is_admin, coalesce(permissions, '{}') AS permissions FROM member_groups WHERE id = $1", [G]) of
        #{<<"is_admin">> := A, <<"permissions">> := P} when is_list(P) -> #{adm => A =:= true, perms => P};
        _ -> #{adm => false, perms => []}
    end;
group_rights(_) -> #{adm => false, perms => []}.

rights(#{adm := true, perms := P}) -> P;
rights(_) -> [].

covers(U, Ps) -> lists:all(fun(K) -> K =/= <<"*">> andalso np_perm:has(U, K) end, Ps).

%% an admin cannot lock himself out
self_guard(<<"admins">>, Id, B, #{<<"id">> := Id, <<"group_id">> := G}) ->
    maps:get(<<"enabled">>, B, true) =/= false andalso np_util:int(maps:get(<<"group_id">>, B, G), G) =:= G;
self_guard(_, _, _, _) -> true.

group_is_admin(G) -> np_db:val("SELECT is_admin FROM member_groups WHERE id = $1", [np_util:int(G, 0)]).

%% stream servers: tree without loops, parents among the channel's servers; timeshift needs a duration and a recording server
%% a channel or a guide taken from a module (module://, module-source://, its local address): set only by an admin who may
%% open the modules (else he could read what the module gives); a saved one stays as it is when someone else edits the item
module_ref_ok(Res, Id, B, U) when Res =:= <<"streams">>; Res =:= <<"epg_sources">> ->
    {New, Old} = case Res of
                     <<"streams">> ->
                         {case maps:get(<<"sources">>, B, []) of L when is_list(L) -> L; _ -> [] end,
                          case Id of undefined -> []; _ -> case np_db:val("SELECT sources FROM streams WHERE id = $1", [Id]) of S when is_list(S) -> S; _ -> [] end end};
                     _ ->
                         {[maps:get(<<"url">>, B, <<>>)], case Id of undefined -> []; _ -> [np_db:val("SELECT url FROM epg_sources WHERE id = $1", [Id])] end}
                 end,
    np_perm:has(U, <<"modules">>) orelse not lists:any(fun(S) -> np_lines:module_ref(S) andalso not lists:member(S, Old) end, New);
module_ref_ok(_, _, _, _) -> true.

validate(<<"streams">>, B, Id) ->
    Cur = case Id of
              undefined -> #{};
              _ -> case np_db:json("SELECT to_jsonb(s) FROM streams s WHERE id = $1", [Id]) of {ok, <<"null">>} -> #{}; {ok, J} -> json:decode(J) end
          end,
    G = fun(K, D) -> case maps:get(K, B, maps:get(K, Cur, D)) of null -> D; V -> V end end,
    Sids = case G(<<"server_ids">>, []) of [] -> [1]; L -> [np_util:int(X) || X <- L] end,
    Tree0 = case G(<<"server_tree">>, #{}) of T when is_map(T) -> T; _ -> #{} end,
    Tree = maps:from_list([{K, np_util:int(V, 0)} || {K, V} <- maps:to_list(Tree0), lists:member(np_util:int(K, -1), Sids), np_util:int(V, 0) =/= 0]),
    BadParent = [K || {K, V} <- maps:to_list(Tree), not lists:member(V, Sids) orelse V =:= np_util:int(K)],
    Loop = [K || K <- maps:keys(Tree), not reaches_source(K, Tree, length(Sids) + 1)],
    Arc = G(<<"tv_archive">>, false) =:= true,
    Days = np_util:int(G(<<"tv_archive_days">>, 0), 0),
    ArcSrv = G(<<"archive_server_id">>, null),
    BadKeys = [L || L <- binary:split(case G(<<"drm_keys">>, <<>>) of K when is_binary(K) -> K; _ -> <<>> end, [<<"\n">>, <<",">>, <<";">>, <<" ">>], [global, trim_all]),
                    re:run(binary:replace(L, <<"-">>, <<>>, [global]), "^([0-9a-fA-F]{32}:)?[0-9a-fA-F]{32}$") =:= nomatch],
    Kind = G(<<"stream_type">>, <<"live">>),
    Items = case G(<<"playlist">>, []) of Lp when is_list(Lp) -> Lp; _ -> [] end,
    BadItems = [I || I <- Items, not is_map(I) orelse not lists:member(maps:get(<<"type">>, I, <<>>), [<<"movie">>, <<"episode">>, <<"series">>, <<"file">>, <<"folder">>])
                         orelse (maps:get(<<"type">>, I) =:= <<"folder">> andalso not abs_path(maps:get(<<"path">>, I, <<>>)))],
    Srcs = [S || S <- case G(<<"sources">>, []) of Sl when is_list(Sl) -> Sl; _ -> [] end, is_binary(S), string:trim(S) =/= <<>>],
    {ArErr, B1} = case maps:find(<<"auto_restart">>, B) of
                      error -> {none, B};
                      {ok, Ar0} -> case np_autorestart:valid(Ar0) of {ok, Ar} -> {none, B#{<<"auto_restart">> => Ar}}; {error, Me} -> {Me, B} end
                  end,
    if
        ArErr =/= none -> {error, ArErr};
        not (Kind =:= <<"live">> orelse Kind =:= <<"radio">> orelse Kind =:= <<"created">>) -> {error, <<"Unknown channel type">>};
        Kind =:= <<"created">>, Items =:= [] -> {error, <<"A created channel needs at least one movie, episode, series, file or folder">>};
        BadItems =/= [] -> {error, <<"The created channel has an item that is not a movie, episode, series, file or folder (a folder is a full path, like /home/vod/Series)">>};
        Kind =/= <<"created">>, Srcs =:= [] -> {error, <<"Add at least one source">>};
        BadKeys =/= [] -> {error, <<"ClearKey: write each key as KID:KEY in hexadecimal (32 characters each), one per line">>};
        BadParent =/= [] -> {error, <<"A server can only take the channel from the source or from another server of this channel">>};
        Loop =/= [] -> {error, <<"The server tree has a loop: every server must lead back to the source">>};
        Arc andalso (Days < 1 orelse Days > 365) -> {error, <<"Timeshift: choose how many days to keep (1 to 365)">>};
        Arc andalso not is_integer(ArcSrv) -> {error, <<"Timeshift: choose the server that records the channel">>};
        Arc -> case lists:member(ArcSrv, Sids) of
                   true -> {ok, B1#{<<"server_tree">> => Tree}};
                   false -> {error, <<"Timeshift: the recording server must be one of the channel's servers">>}
               end;
        true -> {ok, case maps:is_key(<<"server_tree">>, B1) orelse maps:is_key(<<"server_ids">>, B1) of true -> B1#{<<"server_tree">> => Tree}; false -> B1 end}
    end;
validate(<<"groups">>, B, Id) ->
    Cur = case Id of
              undefined -> #{};
              _ -> case np_db:row("SELECT is_admin, (SELECT count(*) FROM users WHERE group_id = $1) AS n FROM member_groups WHERE id = $1", [Id]) of
                       undefined -> #{<<"is_admin">> => false, <<"n">> => 0};
                       Row -> Row
                   end
          end,
    Adm = maps:get(<<"is_admin">>, B, maps:get(<<"is_admin">>, Cur, false)) =:= true,
    Perms = case maps:get(<<"permissions">>, B, undefined) of L when is_list(L) -> np_perm:valid_keys(Adm, L); _ -> undefined end,
    B1 = case Perms of undefined -> B; _ -> B#{<<"permissions">> => Perms} end,
    if
        Id =:= 1 -> {ok, maps:without([<<"is_admin">>, <<"permissions">>], B1)};
        Id =/= undefined, Adm =/= (map_get(<<"is_admin">>, Cur) =:= true), map_get(<<"n">>, Cur) > 0 ->
            {error, <<"This group has members: it cannot switch between admin and reseller">>};
        true -> {ok, B1}
    end;
validate(<<"access_codes">>, B, _) ->
    case {np_access:validate(B), np_apicodes:used_by_api(maps:get(<<"code">>, B, undefined))} of
        {ok, false} -> {ok, B};
        {ok, true} -> {error, <<"This code is an API address (API page)">>};
        {E, _} -> E
    end;
validate(<<"api_codes">>, B, Id) ->
    case np_apicodes:validate(B, Id) of ok -> {ok, B}; E -> E end;
validate(<<"admins">>, B, Id) ->
    Pw = maps:get(<<"password">>, B, <<>>),
    G = maps:get(<<"group_id">>, B, undefined),
    if
        Id =:= undefined, not (is_binary(Pw) andalso byte_size(Pw) >= 8) -> {error, <<"The password needs at least 8 characters">>};
        Id =:= undefined, G =:= undefined -> {error, <<"Choose an admin group">>};
        G =/= undefined -> case group_is_admin(G) of true -> {ok, B}; _ -> {error, <<"Choose an admin group">>} end;
        true -> {ok, B}
    end;
validate(<<"resellers">>, B, Id) ->
    G = maps:get(<<"group_id">>, B, case Id of undefined -> 2; _ -> undefined end),
    Par = np_util:int(maps:get(<<"parent_id">>, B, 0), 0),
    BadGroup = G =/= undefined andalso group_is_admin(G) =/= false,
    BadParent = Par =/= 0 andalso (np_db:val("SELECT role FROM users WHERE id = $1", [Par]) =/= <<"reseller">>
                                   orelse (Id =/= undefined andalso np_db:val("SELECT count(*) FROM np_tree($1) WHERE id = $2", [Id, Par]) > 0)),
    if
        BadGroup -> {error, <<"Choose a reseller group">>};
        BadParent -> {error, <<"The owner must be another reseller that is not below this one">>};
        G =:= undefined -> {ok, B};
        true -> {ok, B#{<<"group_id">> => G}}
    end;
validate(<<"recordings">>, B, Id) -> np_recordings:validate(B, Id);
%% anti-block region: 2-letter countries, VPS proxies and HTTP(S) relays that exist (several regions may share them)
validate(<<"proxy_regions">>, B, _) ->
    Ids = fun(K, Sql) -> case maps:get(K, B, null) of
                             null -> ok;
                             L when is_list(L) -> Is = lists:usort([np_util:int(X, 0) || X <- L]),
                                                  case np_db:val(Sql, [Is]) =:= length(Is) of true -> {ok, Is}; false -> bad end;
                             _ -> bad
                         end end,
    Cs = case maps:get(<<"countries">>, B, null) of
             null -> ok;
             L when is_list(L) -> case lists:all(fun(C) -> is_binary(C) andalso re:run(string:trim(C), "^[A-Za-z]{2}$") =/= nomatch end, L) of
                                      true -> {ok, lists:usort([string:uppercase(string:trim(C)) || C <- L])};
                                      false -> bad
                                  end;
             _ -> bad
         end,
    Px = Ids(<<"proxy_ids">>, "SELECT count(*) FROM servers WHERE id = ANY($1::bigint[]) AND role = 'proxy'"),
    Rl = Ids(<<"relay_ids">>, "SELECT count(*) FROM proxy_relays WHERE id = ANY($1::bigint[])"),
    Put = fun(K, {ok, V}, M) -> M#{K => V}; (_, ok, M) -> M end,
    if
        Cs =:= bad -> {error, <<"Countries: 2-letter country codes separated by commas (e.g. GB, ES, IT)">>};
        Px =:= bad -> {error, <<"VPS proxies: choose proxies from the list">>};
        Rl =:= bad -> {error, <<"HTTP(S) relays: choose relays from the list">>};
        true -> {ok, Put(<<"relay_ids">>, Rl, Put(<<"proxy_ids">>, Px, Put(<<"countries">>, Cs, B)))}
    end;
%% anti-block relay, no server to choose: a SOCKS5 proxy or an HTTP(S) proxy (IP, port, login), tested from each load balancer
%% before it is saved (they open it for their viewers, never the main): kept only if it can deliver to viewers (incoming
%% connections on its port). Nginx / CDN relays added before 1.2.144 keep working, no new ones
validate(<<"proxy_relays">>, B0, _) ->
    B = maps:without([<<"server_id">>, <<"check_msg">>, <<"kind">>], B0),
    Bad = {error, <<"A relay is a VPS (Proxies > Add > Anti-block relay > VPS), an HTTPS proxy http(s)://user:password@host:port or a SOCKS5 proxy socks5://user:password@host:port">>},
    case maps:get(<<"url">>, B, null) of
        null -> {ok, B};
        U0 when is_binary(U0) ->
            Url = string:trim(string:trim(U0), trailing, "/"),
            Host = "([^:@/\\s]+(:[^@/\\s]*)?@)?[A-Za-z0-9.-]+:[0-9]{1,5}$",
            Kind = case {re:run(Url, "^socks5h?://" ++ Host), re:run(Url, "^https?://" ++ Host)} of
                       {{match, _}, _} -> {<<"socks5">>, <<"SOCKS5">>};
                       {_, {match, _}} -> {<<"http">>, <<"HTTPS">>};
                       _ -> bad
                   end,
            case Kind of
                bad -> Bad;
                {K, Label} ->
                    Lbs = [I || #{<<"id">> := I, <<"enabled">> := true, <<"role">> := <<"lb">>} <- np_cluster:servers()],
                    Me = self(),
                    [spawn(fun() -> Me ! {relay_test, I, catch np_cluster:node_call(I, "/socks_test", #{<<"url">> => Url}, 30000)} end) || I <- Lbs],
                    Rs = [receive {relay_test, I, R} -> {I, R} after 35000 -> {I, timeout} end || I <- Lbs],
                    Ok = [I || {I, {200, R}} <- Rs, maps:get(<<"ok">>, json:decode(R), false) =:= true],
                    Why = case [M || {_, {200, R}} <- Rs, #{<<"msg">> := M} <- [json:decode(R)]] of [M1 | _] -> M1; [] -> <<"no load balancer could test it (engines running and up to date?)">> end,
                    if
                        Lbs =:= [] -> {error, <<"A ", Label/binary, " relay is opened by the load balancers: add a load balancer first">>};
                        Ok =:= [] -> {error, <<"This ", Label/binary, " proxy cannot deliver to viewers: ", Why/binary>>};
                        true -> {ok, B#{<<"url">> => Url, <<"kind">> => K,
                                         <<"check_msg">> => iolist_to_binary(["Delivers to viewers from ", integer_to_binary(length(Ok)), "/", integer_to_binary(length(Lbs)), " load balancer(s)"])}}
                    end
            end;
        _ -> Bad
    end;
validate(<<"epg_sources">>, B, _) ->
    Days = np_util:int(maps:get(<<"days_keep">>, B, 7), -1),
    Off = np_util:int(maps:get(<<"offset_min">>, B, 0), 99999),
    if
        Days < 0; Days > 365 -> {error, <<"Days to keep: 0 (forever) to 365">>};
        Off < -1440; Off > 1440 -> {error, <<"Minute offset: -1440 to 1440">>};
        true -> {ok, B}
    end;
validate(<<"watch_folders">>, B, Id) ->
    Cur = case Id of undefined -> #{}; _ -> case np_db:row("SELECT kind FROM watch_folders WHERE id = $1", [Id]) of undefined -> #{}; Row -> Row end end,
    K = kind(maps:get(<<"kind">>, B, maps:get(<<"kind">>, Cur, <<"movie">>))),
    Lang = case maps:get(<<"language">>, B, <<>>) of null -> <<>>; L -> np_util:bin(L) end,
    Exts = case maps:get(<<"extensions">>, B, undefined) of
               undefined -> ok;
               null -> [];
               EL when is_list(EL) ->
                   Ns = lists:usort([string:lowercase(string:trim(np_util:bin(E), both, ". ")) || E <- EL]),
                   case [E || E <- Ns, re:run(E, "^[a-z0-9]{1,8}$") =:= nomatch] of [] -> Ns; _ -> bad end;
               _ -> bad
           end,
    BadCat = [C || F <- [<<"category_id">>, <<"fb_category_id">>], C <- [maps:get(F, B, null)], C =/= null,
                   np_db:val("SELECT kind FROM categories WHERE id = $1", [np_util:int(C)]) =/= K],
    B1 = plex_fields(case Exts of ok -> B; bad -> B; _ -> B#{<<"extensions">> => Exts} end, Id),
    Mode = maps:get(<<"plex_mode">>, B1, <<>>),
    PUrl = np_util:bin(maps:get(<<"plex_url">>, B1, <<>>)),
    PUrlBad = re:run(PUrl, "^https?://[^/\\s]+/?$") =:= nomatch,
    if
        Exts =:= bad -> {error, <<"Extensions: letters and digits only, e.g. mkv, mp4">>};
        Mode =/= <<>>, Mode =/= null, Mode =/= <<"stream">>, Mode =/= <<"path">> -> {error, <<"Plex: play through Plex or from the file">>};
        is_map_key(<<"plex_url">>, B1), PUrl =/= <<>>, PUrlBad ->
            {error, <<"Plex address: http://IP:32400">>};
        BadCat =/= [] -> {error, <<"Choose ", (kind_word(K))/binary, " categories for this folder">>};
        Lang =/= <<>> -> case re:run(Lang, "^[a-z]{2}(-[A-Z]{2})?$") of nomatch -> {error, <<"Unknown TMDB language">>}; _ -> {ok, B1#{<<"language">> => Lang}} end;
        true -> {ok, case maps:is_key(<<"language">>, B1) of true -> B1#{<<"language">> => <<>>}; false -> B1 end}
    end;
validate(_, B, _) -> {ok, B}.

%% a Plex token left empty in the form keeps the saved one; a Plex library needs no folder path of its own
plex_fields(B, Id) ->
    B1 = case maps:get(<<"plex_token">>, B, undefined) of T when T =:= <<>>; T =:= null, Id =/= undefined -> maps:remove(<<"plex_token">>, B); _ -> B end,
    case maps:get(<<"plex_mode">>, B1, <<>>) of
        M when M =:= <<"stream">>; M =:= <<"path">> ->
            P = maps:get(<<"path">>, B1, <<>>),
            B1#{<<"path">> => case P of X when is_binary(X), X =/= <<>> -> X; _ -> <<"plex">> end};
        null -> B1#{<<"plex_mode">> => <<>>};
        _ -> B1
    end.

kind(<<"series">>) -> <<"series">>;
kind(_) -> <<"movie">>.
kind_word(<<"series">>) -> <<"series">>;
kind_word(_) -> <<"movie">>.

%% TMDB genres of a type with their category / bouquets and the existing category of the same name (suggest_id)
genre_map(K) ->
    {ok, J} = np_db:json(
        "SELECT coalesce(json_agg(json_build_object('genre_id', g.genre_id, 'name', g.names[1], 'names', g.names, 'category_id', g.category_id, "
        "'category_name', c.name, 'bouquet_ids', g.bouquet_ids, 'suggest_id', CASE WHEN g.category_id IS NULL THEN np_genre_cat(g.kind, g.names) END) "
        "ORDER BY g.names[1]), '[]') FROM genre_map g LEFT JOIN categories c ON c.id = g.category_id WHERE g.kind = $1", [K]),
    J.

%% a full path on a server (created channel folders)
abs_path(<<"/", _/binary>>) -> true;
abs_path(_) -> false.

reaches_source(_, _, 0) -> false;
reaches_source(K, Tree, N) ->
    case maps:get(K, Tree, 0) of
        0 -> true;
        P -> reaches_source(integer_to_binary(P), Tree, N - 1)
    end.

np_crud_create(Res, B, Extra) -> create_x(Res, B, Extra).
create_x(Res, B, []) -> np_crud:create(np_crud:spec(Res), B);
create_x(Res, B, Extra) -> np_crud:create(np_crud:spec(Res), B, Extra).
np_crud_update(Res, Id, B, []) -> np_crud:update(np_crud:spec(Res), Id, B, []);
np_crud_update(Res, Id, B, Extra) -> np_crud:update(np_crud:spec(Res), Id, B, [], Extra).

%% per-resource preparation of the body (returns body + extra columns to write)
prep(<<"resellers">>, Op, B) ->
    case maps:get(<<"password">>, B, <<>>) of
        P when is_binary(P), byte_size(P) >= 6 ->
            Extra = case Op of create -> [password_hash, role]; update -> [password_hash] end,
            {B#{<<"password_hash">> => np_util:hash_pw(P), <<"role">> => <<"reseller">>}, Extra};
        _ when Op =:= create -> {B#{<<"password_hash">> => np_util:hash_pw(np_util:rand_str(16)), <<"role">> => <<"reseller">>}, [password_hash, role]};
        _ -> {B, []}
    end;
prep(<<"admins">>, Op, B) ->
    case maps:get(<<"password">>, B, <<>>) of
        P when is_binary(P), byte_size(P) >= 8 ->
            Extra = case Op of create -> [password_hash, role]; update -> [password_hash] end,
            {B#{<<"password_hash">> => np_util:hash_pw(P), <<"role">> => <<"admin">>}, Extra};
        _ -> {B, []}
    end;
prep(<<"streams">>, Op, B000) ->
    B00 = src_proxy(B000),
    B01 = case B00 of #{<<"tracks">> := T} -> B00#{<<"tracks">> => np_lines:tracks(T)}; _ -> B00 end,
    B0 = case B01 of
             #{<<"overlay">> := O} -> B01#{<<"overlay">> => case np_logos:resolve(np_lines:overlay(O)) of #{<<"on">> := false} -> #{}; N -> N end};
             _ -> B01
         end,
    case drm_prep(Op, B0) of
        B = #{<<"epg_channel_id">> := E} when is_binary(E) -> {B#{<<"epg_auto">> => case E of <<>> -> <<>>; _ -> <<"manual">> end}, [epg_auto]};
        B -> {B, []}
    end;
prep(<<"providers">>, update, B = #{<<"password">> := P}) when P =:= <<>>; P =:= null ->
    {maps:remove(<<"password">>, B), []};
prep(<<"lines">>, create, B) ->
    B1 = maps:merge(#{<<"password">> => np_util:rand_str(10),
                      <<"max_connections">> => np_util:int(np_db:setting(<<"new_line_max_connections">>), 1),
                      <<"allowed_formats">> => np_db:setting(<<"new_line_formats">>)}, maps:filter(fun(_, V) -> V =/= <<>> end, B)),
    B2 = case maps:get(<<"username">>, B1, <<>>) of <<>> -> B1#{<<"username">> => np_util:rand_str(10)}; _ -> B1 end,
    {B2#{<<"admin_locked">> => maps:get(<<"enabled">>, B2, true) =:= false}, [admin_locked]};
%% an emptied username / password gets a new one (like a new line); a line disabled by an admin can only be enabled
%% again by an admin
prep(<<"lines">>, update, B0) ->
    B = maps:map(fun(K, V) when (K =:= <<"username">> orelse K =:= <<"password">>) andalso (V =:= <<>> orelse V =:= null) -> np_util:rand_str(10);
                    (_, V) -> V end, B0),
    case B of
        #{<<"enabled">> := E} when is_boolean(E) -> {B#{<<"admin_locked">> => not E}, [admin_locked]};
        _ -> {B, []}
    end;
%% XC VM server tree: the ticked servers deliver it (least loaded); a file keeps the server it was picked on among them,
%% a link has no holder. Nothing ticked: the file's server, or the main server for a link.
prep(Res, _, B) when Res =:= <<"movies">>; Res =:= <<"episodes">> ->
    B1 = case maps:find(<<"server_ids">>, B) of
             {ok, L} when is_list(L) -> B#{<<"server_ids">> => lists:usort([I || I <- [np_util:int(X, 0) || X <- L], I > 0])};
             {ok, _} -> B#{<<"server_ids">> => []};
             error -> B
         end,
    B2 = case maps:find(<<"server_id">>, B1) of {ok, S} when S =:= 0; S =:= <<>> -> B1#{<<"server_id">> => null}; _ -> B1 end,
    Holder = fun(Bx) -> case maps:get(<<"server_ids">>, Bx, undefined) of
                            [F | _] = Ls -> case lists:member(maps:get(<<"server_id">>, Bx, null), Ls) of true -> Bx; false -> Bx#{<<"server_id">> => F} end;
                            _ -> Bx
                        end end,
    {case maps:get(<<"source">>, B2, undefined) of
         <<"/", _/binary>> -> Holder(B2);
         <<"file://", _/binary>> -> Holder(B2);
         Src when is_binary(Src) -> B2#{<<"server_id">> => null};
         _ -> B2
     end, []};
prep(<<"proxy_groups">>, _, B) -> put(np_group_proxies, maps:get(<<"proxy_ids">>, B, undefined)), {B, []};
prep(_, _, B) -> {B, []}.

%% Edit stream > Sources: each source's proxy ('' channel's, direct, p:<id>, g:<id>), as many as the sources, nothing when all
%% follow the channel
src_proxy(B = #{<<"source_proxy">> := L}) when is_list(L) ->
    N = case maps:get(<<"sources">>, B, undefined) of S when is_list(S) -> length(S); _ -> length(L) end,
    Ok = fun(<<"direct">>) -> true; (<<"p:", I/binary>>) -> I =/= <<>> andalso np_util:int(I, 0) > 0; (<<"g:", I/binary>>) -> I =/= <<>> andalso np_util:int(I, 0) > 0; (_) -> false end,
    C = [case is_binary(M) andalso Ok(M) of true -> M; false -> <<>> end || M <- lists:sublist(L, N)],
    B#{<<"source_proxy">> => case lists:all(fun(M) -> M =:= <<>> end, C) of true -> []; false -> C end};
src_proxy(B = #{<<"source_proxy">> := _}) -> B#{<<"source_proxy">> => []};
src_proxy(B) -> B.

%% the channels playing get the new backups of their proxy (proxy_alts) without a restart
proxy_alts_changed() -> ctrl_all("/control", #{<<"action">> => <<"reload_all">>, <<"id">> => 0}).

%% ClearKey keys are write-only: empty on edit keeps them, drm_keys_clear removes them
drm_prep(update, B = #{<<"drm_keys_clear">> := C}) when C =:= true; C =:= <<"true">>; C =:= 1 -> (maps:remove(<<"drm_keys_clear">>, B))#{<<"drm_keys">> => <<>>};
drm_prep(update, B = #{<<"drm_keys">> := K}) when K =:= <<>>; K =:= null -> maps:without([<<"drm_keys">>, <<"drm_keys_clear">>], B);
drm_prep(_, B) -> maps:remove(<<"drm_keys_clear">>, B).

%% a trial line given a paid package (not the one it has) becomes a paid line, like a renewal
trial_renew(<<"lines">>, Id, B = #{<<"package_id">> := P}) when is_integer(P) ->
    case np_db:val("SELECT NOT p.is_trial AND l.package_id IS DISTINCT FROM p.id FROM packages p, lines l WHERE p.id = $1 AND l.id = $2", [P, np_util:int(Id)]) of
        true -> B#{<<"is_trial">> => false};
        _ -> B
    end;
trial_renew(_, _, B) -> B.

after_write(Res, Op, Obj) ->
    _ = lists:member(Res, ?CATALOG) andalso np_cache:bump() =:= ok,
    after_write1(Res, Op, Obj).

after_write1(<<"streams">>, Op, Obj = #{<<"id">> := Id}) ->
    spawn(fun() -> catch np_epgmatch:match_streams([Id]) end),
    _ = (maps:get(<<"sync_name">>, Obj, false) =:= true orelse maps:get(<<"sync_logo">>, Obj, false) =:= true) andalso
        spawn(fun() -> catch np_providers:sync_stream(Id) end) =/= x,
    case Op of
        update -> restart_on_edit(Id, erase(np_restart_on_edit));
        _ -> ctrl_all("/control", #{<<"action">> => <<"reload">>, <<"id">> => Id})
    end;
after_write1(<<"categories">>, _, #{<<"id">> := Id, <<"epg_source_id">> := S}) when is_integer(S) ->
    spawn(fun() -> catch np_epgmatch:match_category(Id), np_cache:bump() end);
%% a new guide (or a new address / offset) is loaded right away
after_write1(<<"epg_sources">>, create, #{<<"id">> := Id}) -> np_epg:import(Id);
after_write1(<<"epg_sources">>, update, #{<<"id">> := Id, <<"url">> := Url, <<"offset_min">> := Off}) ->
    case get(np_old_epg) of
        #{<<"url">> := Url, <<"offset_min">> := Off} -> ok;
        _ -> np_epg:import(Id)
    end;
after_write1(<<"providers">>, Op, #{<<"id">> := Id}) ->
    Old = erase(np_old_provider),
    _ = Op =:= update andalso is_map(Old) andalso catch np_providers:relink(Old, np_providers:row(Id)),
    spawn(fun() -> catch np_providers:check(Id) end);
after_write1(<<"lines">>, _, #{<<"id">> := Id, <<"enabled">> := false}) -> np_lines:kill_line(Id);
after_write1(<<"access_codes">>, _, _) -> np_access:invalidate();
after_write1(<<"proxy_relays">>, _, _) -> np_cluster:push_proxies(), np_lbwatch:check_now();
after_write1(<<"proxy_regions">>, _, _) -> np_cluster:push_proxies();
after_write1(<<"proxies">>, _, _) -> np_cluster:push_proxies(), proxy_alts_changed();
%% the proxies ticked in a group's form join it (leaving their other group); the others leave it
after_write1(<<"proxy_groups">>, _, #{<<"id">> := G}) ->
    case erase(np_group_proxies) of
        L when is_list(L) ->
            Ids = [I || I <- L, is_integer(I)],
            np_db:q("UPDATE source_proxies SET group_id = NULL WHERE group_id = $1 AND NOT (id = ANY($2::bigint[]))", [G, Ids]),
            np_db:q("UPDATE source_proxies SET group_id = $1 WHERE id = ANY($2::bigint[]) AND group_id IS DISTINCT FROM $1", [G, Ids]);
        _ -> ok
    end,
    proxy_alts_changed();
%% a new reseller gets its own random API key (shown in its form, turned off there when not wanted)
after_write1(<<"api_codes">>, _, _) -> np_apicodes:invalidate();
after_write1(<<"resellers">>, create, #{<<"id">> := Id}) ->
    np_db:q("UPDATE users SET api_key = $1 WHERE id = $2 AND api_key = ''", [np_apikeys:new_key(), Id]);
after_write1(_, _, _) -> ok.

%% Restart on edit ticked (XUI): the new settings, then like the Restart button: a stopped channel starts again and a
%% channel not playing on its servers is started (an on demand one closes when nobody comes)
restart_on_edit(Id, true) ->
    np_db:q("UPDATE streams SET stopped = false WHERE id = $1 AND stopped", [Id]),
    ctrl_all("/control", #{<<"action">> => <<"reload">>, <<"id">> => Id, <<"restart">> => <<"never">>}),
    ctrl_all("/control", #{<<"action">> => <<"restart">>, <<"id">> => Id});
restart_on_edit(Id, R) -> ctrl_all("/control", (restart_mode(R))#{<<"action">> => <<"reload">>, <<"id">> => Id}).

before_delete(Res, Ids) ->
    _ = lists:member(Res, ?CATALOG) andalso np_cache:bump() =:= ok,
    before_delete1(Res, Ids).

before_delete1(<<"streams">>, Ids) -> ctrl_ids(<<"stop">>, Ids);
before_delete1(<<"lines">>, Ids) -> [np_lines:kill_line(I) || I <- Ids];
%% movies / series / episodes: only removed from the panel, their files are never deleted (a watch folder does not add them again)
before_delete1(Res, Ids) when Res =:= <<"movies">>; Res =:= <<"series">>; Res =:= <<"episodes">> -> np_watch:forget(Res, Ids);
before_delete1(_, _) -> ok.

bulk(Res, Req, U) ->
    {B, R} = np_util:body(Req),
    Ids = [np_util:int(I) || I <- maps:get(<<"ids">>, B, [])],
    Act = maps:get(<<"action">>, B, <<>>),
    Spec = np_crud:spec(Res),
    Out = case Act of
              <<"delete">> -> before_delete(Res, Ids), np_crud:delete(Spec, Ids, []);
              <<"enable">> -> np_crud:bulk_set(Spec, Ids, case Res of <<"lines">> -> "enabled = true, admin_locked = false"; _ -> "enabled = true" end, []);
              <<"disable">> ->
                  case Res of <<"lines">> -> [np_lines:kill_line(I) || I <- Ids]; _ -> ok end,
                  np_crud:bulk_set(Spec, Ids, case Res of <<"lines">> -> "enabled = false, admin_locked = true"; _ -> "enabled = false" end, []);
              <<"extend">> when Res =:= <<"lines">> ->
                  Days = np_util:int(maps:get(<<"days">>, B, 30)),
                  np_crud:bulk_set(Spec, Ids, "expires_at = greatest(now(), coalesce(t.expires_at, now())) + make_interval(days => "
                                   ++ integer_to_list(Days) ++ ")", []);
              _ -> {error, {biz, <<"Unknown action">>}}
          end,
    case Out of
        {ok, N} ->
            _ = lists:member(Res, ?CATALOG) andalso np_cache:bump() =:= ok,
            _ = Res =:= <<"streams">> andalso Act =/= <<"delete">> andalso ctrl_ids(<<"reload">>, Ids) =:= ok,
            _ = (Res =:= <<"proxies">> orelse Res =:= <<"proxy_groups">>) andalso proxy_alts_changed(),
            np_log:act(U, np_util:ip(R), <<"bulk_", Act/binary>>, Res, null, #{<<"ids">> => Ids}),
            np_util:ok(R, #{<<"affected">> => N});
        {error, {biz, M}} -> np_util:err(R, 400, M);
        E -> np_api:db_error(R, E)
    end.

%% logs with XUI filters: dates (from / to, YYYY-MM-DD), user, line, stream, server, action; Scope = reseller branch
logs(Kind, Req) -> logs(Kind, Req, none).
logs(Kind, Req, Scope) ->
    Per = min(max(np_util:int(np_util:qv(Req, <<"per_page">>), 100), 1), 500),
    Off = (max(np_util:int(np_util:qv(Req, <<"page">>), 1), 1) - 1) * Per,
    {From, Cols, W, P} = logs_where(Kind, np_util:qs(Req), Scope),
    N = length(P),
    %% any column sorts (sort=column&dir=asc|desc), the newest first by default
    {Order, SP} = case np_util:qv(Req, <<"sort">>) of
                      S when is_binary(S), S =/= <<>> ->
                          D = case np_util:qv(Req, <<"dir">>) of <<"desc">> -> " DESC"; _ -> " ASC" end,
                          {["to_jsonb(z) -> $", integer_to_list(N + 3), D, " NULLS LAST, z.id DESC"], [S]};
                      _ -> {"z.id DESC", []}
                  end,
    Sql = ["SELECT json_build_object('total', (SELECT count(*) FROM ", From, " WHERE ", W, "), 'rows', coalesce((SELECT json_agg(y) FROM (SELECT * FROM (SELECT ", Cols, " FROM ", From,
           " WHERE ", W, ") z ORDER BY ", Order, " LIMIT $", integer_to_list(N + 1), " OFFSET $", integer_to_list(N + 2), ") y), '[]'))"],
    {ok, J} = np_db:json(iolist_to_binary(Sql), P ++ [Per, Off] ++ SP),
    np_util:ok(Req, J).

%% Logs > Client logs > Clear (GitHub #17): the entries the search and filters show, every entry without any
clear_client_logs(Req, U) ->
    {B, R} = np_util:body(Req),
    Qs = maps:from_list([{K, np_util:bin(V)} || {K, V} <- maps:to_list(B), is_binary(V) orelse is_integer(V), V =/= <<>>]),
    {_, _, W, P} = logs_where(<<"clients">>, Qs, none),
    {ok, N} = np_db:q(iolist_to_binary(["DELETE FROM client_logs x WHERE ", W]), P),
    np_log:act(U, np_util:ip(R), <<"clear">>, <<"client_logs">>, null, #{<<"deleted">> => N, <<"filters">> => Qs}),
    np_util:ok(R, #{<<"deleted">> => N}).

logs_where(Kind, Qs, Scope) ->
    G = fun(K) -> case maps:get(K, Qs, <<>>) of V when is_binary(V) -> V; _ -> <<>> end end,
    Date = fun(V) -> case re:run(V, "^\\d{4}-\\d{2}-\\d{2}$") of {match, _} -> V; _ -> <<>> end end,
    Like = <<"%", (G(<<"q">>))/binary, "%">>,
    {From, Cols, Time, Search, Fs} =
        case Kind of
            <<"activity">> -> {"activity_log x", "x.id, x.actor_id, x.actor_name, x.role, x.action, x.target_type, x.target_id, x.ip, x.created_at, x.details - 'drm_keys' - 'password' - 'ssh_password' AS details", "x.created_at",
                               "(x.actor_name ILIKE ? OR x.action ILIKE ? OR x.target_type ILIKE ? OR x.ip ILIKE ? OR x.details::text ILIKE ?)",
                               [{<<"actor">>, "x.actor_name = ?"}, {<<"action">>, "x.action = ?"}]};
            <<"streams">> -> {"stream_log x LEFT JOIN streams s ON s.id = x.stream_id", "x.*, s.name AS stream_name, (SELECT name FROM servers WHERE id = x.node_id) AS server_name",
                              "x.created_at", "(x.message ILIKE ? OR s.name ILIKE ?)",
                              [{<<"stream_id">>, "x.stream_id = ?::text::bigint"}, {<<"server_id">>, "coalesce(x.node_id, 1) = ?::text::bigint"}, {<<"level">>, "x.level = ?"}]};
            <<"connections">> -> {"connection_log x LEFT JOIN lines l ON l.id = x.line_id LEFT JOIN servers sv ON sv.id = x.node_id",
                                  "x.*, l.username, sv.name AS server_name, extract(epoch FROM x.ended_at - x.started_at)::bigint AS duration_s", "x.ended_at",
                                  "(l.username ILIKE ? OR x.ip ILIKE ? OR x.content_name ILIKE ? OR x.ua ILIKE ?)",
                                  [{<<"line_id">>, "x.line_id = ?::text::bigint"}, {<<"stream_id">>, "x.kind = 'live' AND x.content_id = ?::text::bigint"}, {<<"server_id">>, "x.node_id = ?::text::bigint"}]};
            <<"clients">> -> {"client_logs x LEFT JOIN servers sv ON sv.id = x.server_id",
                              "x.*, sv.name AS server_name, CASE WHEN x.kind IN ('live', 'timeshift') THEN (SELECT name FROM streams WHERE id = x.content_id) "
                              "WHEN x.kind = 'movie' THEN (SELECT name FROM movies WHERE id = x.content_id) END AS content_name", "x.last_at",
                              "(x.username ILIKE ? OR x.ip ILIKE ? OR x.url ILIKE ? OR x.ua ILIKE ? OR x.message ILIKE ?)",
                              [{<<"reason">>, "x.reason = ?"}, {<<"kind">>, "x.kind = ?"}, {<<"line_id">>, "x.line_id = ?::text::bigint"},
                               {<<"server_id">>, "x.server_id = ?::text::bigint"}, {<<"ip">>, "x.ip = ?"}]};
            <<"panel">> -> {"panel_log x", "x.*", "x.created_at", "(x.message ILIKE ? OR x.source ILIKE ?)",
                            [{<<"level">>, "x.level = ?"}]};
            %% credits like XC VM's Credit Logs: who spent or got them, on which line, by whom
            _ -> {"credit_ledger x JOIN users u ON u.id = x.reseller_id LEFT JOIN lines l ON l.id = x.line_id LEFT JOIN users a ON a.id = x.actor_id",
                  %% a reseller sees "Admin", not an administrator's username
                  ["x.*, u.username AS reseller, l.username AS line_username, ",
                   case Scope of none -> "a.username"; _ -> "CASE WHEN a.role = 'reseller' THEN a.username WHEN a.id IS NOT NULL THEN 'Admin' END" end, " AS actor"],
                  "x.created_at",
                  "(u.username ILIKE ? OR x.reason ILIKE ? OR x.delta::text ILIKE ? OR l.username ILIKE ?)",
                  [{<<"reseller_id">>, "x.reseller_id = ?::text::bigint"}, {<<"spent">>, "(x.delta < 0) = (? = 'spent')"}]}
        end,
    Acc0 = case Scope of none -> {[], []}; {Sf, Sv} -> np_crud:add(Sf, Sv, {[], []}) end,
    Acc1 = case G(<<"q">>) of <<>> -> Acc0; _ -> np_crud:add(Search, Like, Acc0) end,
    Num = fun(V) -> re:run(V, "^[0-9]+$") =/= nomatch end,
    Acc2 = lists:foldl(fun({K, F}, A) ->
                case G(K) of
                    <<>> -> A;
                    V -> case string:find(F, "bigint") =/= nomatch andalso not Num(V) of true -> A; false -> np_crud:add(F, V, A) end
                end end, Acc1, Fs),
    Acc3 = case Date(G(<<"from">>)) of <<>> -> Acc2; Fr -> np_crud:add(Time ++ " >= ?::text::date", Fr, Acc2) end,
    Acc4 = case Date(G(<<"to">>)) of <<>> -> Acc3; To -> np_crud:add(Time ++ " < ?::text::date + 1", To, Acc3) end,
    {W, P} = np_crud:where_sql(Acc4),
    {From, Cols, W, P}.

%% choices for the log filters
logs_meta(Scope) ->
    {Wa, Pa} = case Scope of none -> {"TRUE", []}; {_, Uid} -> {"actor_id IN (SELECT id FROM np_tree($1))", [Uid]} end,
    {ok, J} = np_db:json(iolist_to_binary(["SELECT json_build_object('actions', coalesce((SELECT json_agg(a ORDER BY a) FROM (SELECT DISTINCT action AS a FROM activity_log WHERE ", Wa, ") z), '[]'), "
                                           "'actors', coalesce((SELECT json_agg(a ORDER BY a) FROM (SELECT DISTINCT actor_name AS a FROM activity_log WHERE actor_name IS NOT NULL AND ", Wa, ") z), '[]'))"]), Pa),
    J.

res(Req, ok) -> np_util:ok(Req, #{<<"ok">> => true});
res(Req, {ok, X}) -> np_util:ok(Req, X);
res(Req, {ok, _, _}) -> np_util:ok(Req, #{<<"ok">> => true});
res(Req, {error, C, M}) when is_integer(C) -> np_util:err(Req, C, M);
res(Req, {error, M}) when is_binary(M) -> np_util:err(Req, 400, M);
res(Req, {error, _}) -> np_util:err(Req, 400, <<"Request failed">>);
res(Req, undefined) -> np_util:err(Req, 404, <<"Not found">>);
res(Req, X) -> np_util:ok(Req, X).

%% Edit server ports (like XC_VM): {Http, Https} changed, same (none), or an error
server_ports(I, B) ->
    case {maps:get(<<"http_port">>, B, null), maps:get(<<"https_port">>, B, null)} of
        {null, null} -> none;
        {H0, S0} ->
            case np_db:rows("SELECT http_port, https_port, ssh_port FROM servers WHERE id = $1", [I]) of
                [#{<<"http_port">> := OH, <<"https_port">> := OS, <<"ssh_port">> := Ssh}] ->
                    H = case H0 of null -> OH; _ -> np_util:int(H0, undefined) end,
                    S = case S0 of null -> OS; _ -> np_util:int(S0, undefined) end,
                    case np_cluster:check_ports(H, S, case I of 1 -> 22; _ -> Ssh end) of
                        ok when {H, S} =:= {OH, OS} -> none;
                        ok -> {H, S};
                        E -> E
                    end;
                _ -> none
            end
    end.

%% Edit server > Extra HTTP / HTTPS ports and Panel ports (GitHub #15), checked against the main ports as saved by this edit
port_lists(I, B, Ports) ->
    [Row = #{<<"role">> := Role, <<"http_port">> := OH, <<"https_port">> := OS, <<"ssh_port">> := Ssh0}] =
        np_db:rows("SELECT role, http_port, https_port, ssh_port, extra_http_ports, extra_https_ports, panel_ports FROM servers WHERE id = $1", [I]),
    {H, S} = case Ports of none -> {OH, OS}; P -> P end,
    Ssh = case I of 1 -> 22; _ -> Ssh0 end,
    Get = fun(K) -> case maps:get(K, B, null) of null -> maps:get(K, Row); V -> V end end,
    {XH, XS, PP} = {Get(<<"extra_http_ports">>), Get(<<"extra_https_ports">>), Get(<<"panel_ports">>)},
    Ints = fun(L) -> is_list(L) andalso lists:all(fun(X) -> is_integer(X) andalso X >= 1 andalso X =< 65535 end, L) end,
    case Ints(XH) andalso Ints(XS) andalso Ints(PP) of
        false -> {error, <<"Extra and panel ports: numbers from 1 to 65535, separated by commas">>};
        true -> port_lists(I, Role, H, S, Ssh, XH, XS, PP, Row)
    end.

port_lists(I, Role, H, S, Ssh, XH, XS, PP, Row) ->
    Mine = [H, S | XH ++ XS],
    Dup = [X || X <- lists:usort(Mine), length([Y || Y <- Mine, Y =:= X]) > 1],
    Bad = [X || X <- XH ++ XS, X =:= Ssh orelse lists:member(X, [5432, 6390, 25500, 25501, 25599])],
    Out = [X || X <- PP, not lists:member(X, Mine)],
    T = fun(X) -> integer_to_binary(X) end,
    Checks = [{Role =:= <<"proxy">> andalso XH ++ XS =/= [], <<"A proxy has one port: no extra port">>},
              {length(XH) > 10 orelse length(XS) > 10, <<"Extra ports: 10 HTTP and 10 HTTPS ports at most">>},
              {Dup =/= [], fun() -> <<"Port ", (T(hd(Dup)))/binary, " is given twice (each port is either HTTP or HTTPS, main or extra)">> end},
              {Bad =/= [] andalso hd(Bad) =:= Ssh, fun() -> <<"Port ", (T(hd(Bad)))/binary, " is the server's SSH port">> end},
              {Bad =/= [], fun() -> <<"Port ", (T(hd(Bad)))/binary, " is used by NexPanel itself">> end},
              {I =/= 1 andalso PP =/= [], <<"Panel ports are set on the main server only (load balancers send the panel to it)">>},
              {Out =/= [], fun() -> <<"Panel ports: ", (T(hd(Out)))/binary, " is not one of this server's ports">> end}],
    case [M || {true, M} <- Checks] of
        [M | _] when is_function(M) -> {error, M()};
        [M | _] -> {error, M};
        [] -> {lists:usort(XH), lists:usort(XS), lists:usort(PP),
               lists:usort(XH ++ XS) =/= lists:usort(maps:get(<<"extra_http_ports">>, Row) ++ maps:get(<<"extra_https_ports">>, Row))}
    end.

update_server(I, B, Ports, {XH, XS, PP, XChanged}, R, U) ->
    Parents = case maps:get(<<"parent_ids">>, B, null) of Ps when is_list(Ps) -> [np_util:int(X) || X <- Ps]; _ -> null end,
    {Http, Https} = case Ports of none -> {null, null}; P -> P end,
    Res = np_db:q("UPDATE servers SET name = coalesce($2, name), max_clients = coalesce($3, max_clients), enabled = CASE WHEN id = 1 THEN true ELSE coalesce($4, enabled) END, "
            "notes = coalesce($5, notes), ip = CASE WHEN id = 1 THEN coalesce($6, ip) ELSE ip END, "
            "enable_proxy = CASE WHEN role = 'proxy' THEN false ELSE coalesce($7, enable_proxy) END, "
            "parent_ids = CASE WHEN role = 'proxy' AND $8::bigint[] IS NOT NULL THEN ARRAY(SELECT x.id FROM servers x WHERE x.id = ANY($8::bigint[]) AND x.role <> 'proxy' ORDER BY x.id) ELSE parent_ids END, "
            "http_port = coalesce($9, http_port), https_port = coalesce($10, https_port), "
            "ssl_enabled = CASE WHEN role = 'proxy' THEN false ELSE coalesce($11, ssl_enabled) END, net_speed_mbps = coalesce($12, net_speed_mbps), "
            "timeshift_only = CASE WHEN role = 'proxy' THEN false ELSE coalesce($13, timeshift_only) END, geoip_enabled = coalesce($14, geoip_enabled), "
            "geoip_countries = coalesce($15::text[], geoip_countries), geoip_mode = coalesce($16, geoip_mode), "
            "private_ip = CASE WHEN role = 'proxy' THEN '' ELSE coalesce($17, private_ip) END, "
            "exit_proxy_id = CASE WHEN role <> 'proxy' THEN NULL WHEN $18::bigint IS NULL THEN exit_proxy_id ELSE nullif($18::bigint, 0) END, "
            "extra_http_ports = $19::int[], extra_https_ports = $20::int[], panel_ports = CASE WHEN id = 1 THEN $21::int[] ELSE '{}' END "
            "WHERE id = $1",
            [I, maps:get(<<"name">>, B, null), case maps:get(<<"max_clients">>, B, null) of null -> null; M -> np_util:int(M, 0) end,
             maps:get(<<"enabled">>, B, null), maps:get(<<"notes">>, B, null), maps:get(<<"ip">>, B, null), maps:get(<<"enable_proxy">>, B, null), Parents, Http, Https,
             maps:get(<<"ssl_enabled">>, B, null), maps:get(<<"net_speed_mbps">>, B, null), maps:get(<<"timeshift_only">>, B, null),
             maps:get(<<"geoip_enabled">>, B, null), case maps:get(<<"geoip_countries">>, B, null) of Cs when is_list(Cs) -> [string:uppercase(C) || C <- Cs]; _ -> null end,
             maps:get(<<"geoip_mode">>, B, null), case maps:get(<<"private_ip">>, B, null) of Pi when is_binary(Pi) -> string:trim(Pi); _ -> null end,
             case maps:get(<<"exit_proxy_id">>, B, null) of null -> null; X -> np_util:int(X, 0) end, XH, XS, PP]),
    case Res of
        {error, _} = E -> np_api:db_error(R, E);
        _ ->
            ports_changed(I, Ports),
            _ = I =/= 1 andalso Ports =:= none andalso XChanged andalso np_cluster:open_ports(I),
            np_cluster:invalidate(),
            maps:is_key(<<"ssl_enabled">>, B) andalso ctrl_all("/reload_settings", #{}),
            np_cluster:push_proxies(),
            np_log:act(U, np_util:ip(R), <<"update">>, <<"servers">>, I, B),
            np_util:ok(R, server_row(I))
    end.

%% Edit server > Load balancing and Domain & SSL, like XC VM: guaranteed network speed, timeshift only, GeoIP countries + priority
lb_fields(B) ->
    G = fun(K) -> maps:get(K, B, null) end,
    Bool = fun is_boolean/1,
    Checks = [{G(<<"net_speed_mbps">>), fun(V) -> is_integer(V) andalso V >= 0 andalso V =< 1000000 end, <<"Network speed: a number of Mb/s from 0 to 1000000 (0 = not set)">>},
              {G(<<"geoip_mode">>), fun(V) -> lists:member(V, [<<"high_priority">>, <<"low_priority">>, <<"strict">>]) end, <<"GeoIP priority: high priority, low priority or strict">>},
              {G(<<"geoip_countries">>), fun(V) -> is_list(V) andalso lists:all(fun(C) -> is_binary(C) andalso re:run(C, "^[A-Za-z]{2}$") =/= nomatch end, V) end,
               <<"GeoIP countries: 2-letter country codes separated by commas (e.g. CA, US, FR)">>},
              {G(<<"ssl_enabled">>), Bool, <<"SSL must be on or off">>}, {G(<<"timeshift_only">>), Bool, <<"Timeshift only must be on or off">>},
              {G(<<"geoip_enabled">>), Bool, <<"GeoIP load balancing must be on or off">>},
              {G(<<"exit_proxy_id">>), fun(V) -> V =:= 0 orelse (is_integer(V) andalso np_db:val("SELECT count(*) FROM source_proxies WHERE id = $1", [V]) =:= 1) end,
               <<"Goes out through: choose a SOCKS5 / HTTP proxy of the list, or none">>},
              {G(<<"private_ip">>), fun(V) -> is_binary(V) andalso (string:trim(V) =:= <<>> orelse inet:parse_strict_address(binary_to_list(string:trim(V))) =/= {error, einval}) end,
               <<"Private IP: an IP address of the internal network (e.g. 10.0.0.2), or empty">>}],
    case [M || {V, F, M} <- Checks, V =/= null, not F(V)] of
        [M | _] -> {error, M};
        [] when map_get(<<"geoip_enabled">>, B) =:= true, map_get(<<"geoip_countries">>, B) =:= [] -> {error, <<"GeoIP load balancing: add at least one country">>};
        [] -> ok
    end.

%% "Get certificate" turns SSL on for that server (a check of the domain does not)
ssl_on(_, true) -> ok;
ssl_on(I, false) ->
    np_db:q("UPDATE servers SET ssl_enabled = true WHERE id = $1 AND NOT ssl_enabled", [I]),
    np_cluster:invalidate(),
    ctrl_all("/reload_settings", #{}).

%% main server: playlists and the Xtream API give out its ports (settings); other servers: open the firewall
ports_changed(_, none) -> ok;
ports_changed(1, {H, S}) ->
    [np_db:q("INSERT INTO settings(key, value) VALUES ($1, $2::jsonb) ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value", [K, np_util:enc(V)])
     || {K, V} <- [{<<"edge_port">>, H}, {<<"https_port">>, S}]],
    np_cache:ldel(settings),
    np_cache:bump();
ports_changed(I, _) -> np_cluster:open_ports(I).

%% only the settings that changed go to the activity log, keys and passwords hidden
save_settings(B, R, U) ->
    store_settings(B, R, U),
    np_util:ok(R, masked_settings()).

masked_settings() ->
    S = maps:without(np_apikeys:keys(), np_db:settings()),
    maps:merge(S, maps:from_list([{K, <<"********">>} || K <- ?SECRET_SETTINGS, maps:get(K, S, <<>>) =/= <<>>])).

store_settings(B, R, U) ->
    Old = np_db:settings(),
    OldRedis = np_live:redis(),
    [np_db:q("INSERT INTO settings(key, value) VALUES ($1, $2::jsonb) ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value",
             [K, np_util:enc(V)]) || {K, V} <- maps:to_list(B)],
    np_cache:ldel(settings),
    np_live:migrate(OldRedis, np_live:redis()),
    np_cache:bump(),
    ctrl_all("/reload_settings", #{}),
    Changed = maps:filter(fun(K, V) -> maps:get(K, Old, undefined) =/= V end, B),
    Hidden = maps:map(fun(K, V) ->
                          case binary:match(K, [<<"key">>, <<"pass">>, <<"token">>, <<"secret">>]) of nomatch -> V; _ -> <<"(hidden)">> end
                      end, Changed),
    np_log:act(U, np_util:ip(R), <<"update_settings">>, <<"settings">>, null, Hidden).

mod_reply(R, ok) -> np_util:ok(R, #{<<"ok">> => true});
mod_reply(R, {ok, M}) -> np_util:ok(R, M);
mod_reply(R, {error, E}) -> np_util:err(R, 400, E).

%% a source of a saved channel tested alone: its result is kept (the next opening of the editor shows it under the
%% source); tests of addresses that left the channel go after a week
save_test(<<"probe">>, Sid, Src, J) when Sid > 0, is_binary(Src), Src =/= <<>> ->
    Js = case J of B when is_binary(B) -> B; _ -> np_util:enc(J) end,
    np_db:q("INSERT INTO stream_source_tests(stream_id, source, result) SELECT id, $2, $3::jsonb FROM streams WHERE id = $1 "
            "ON CONFLICT (stream_id, source) DO UPDATE SET result = EXCLUDED.result, at = now()", [Sid, Src, Js]),
    np_db:q("DELETE FROM stream_source_tests t USING streams s WHERE t.stream_id = $1 AND s.id = $1 AND t.source <> ALL(s.sources) "
            "AND t.at < now() - interval '7 days'", [Sid]),
    ok;
save_test(_, _, _, _) -> ok.
