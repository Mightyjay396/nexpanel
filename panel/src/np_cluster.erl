-module(np_cluster).
-export([lb_why/1, ports_sh/2, lb_ports/4, card_call/3, card_error/1, tls_url/1, redirect/1, redirect/2, via_proxy/2, anti_block_on/1, relay_base/1, gw_token/4, regions/0, relays/0, anti_block_status/0, role/1, proxy_msg/1, push_proxies/0, lb_ssl/4, sslip/1, relay/3, node_call/4, servers/0, invalidate/0, node_by_key/2, pick/1, pick/2, live_port/3, node_stats/1, node_put/3, all_node_stats/0, broadcast/2,
         install/4, join_new/1, join_http/2, update/1, update_sync/1, uninstall/2, ssl_issue/3, ensure_main/0, ensure_key/0, pubkey/0, check_ports/3, open_ports/1, panel_port_ok/1,
         action/2, main_action/1, main_action_status/0, backup_servers/0, backup_copy/3]).

-define(KEYDIR, "/var/lib/nexpanel/ssh").
-define(LB_CTRL, "127.0.0.1:25599").

%% ---- server registry (cached 10 s) ----
servers() ->
    case np_cache:lget(np_servers) of
        {Exp, L} -> case erlang:system_time(second) < Exp of true -> L; false -> load() end;
        _ -> load()
    end.

load() ->
    L = np_db:rows("SELECT id, name, role, ip, http_port, https_port, domain, ssl_status, ssl_enabled, enabled, max_clients, api_key, enable_proxy, parent_ids, "
                    "net_speed_mbps, timeshift_only, geoip_enabled, geoip_countries, geoip_mode, private_ip, link_fp, link_since, exit_proxy_id, "
                    "extra_http_ports, extra_https_ports, panel_ports, "
                    "ARRAY(SELECT d.address FROM domains d WHERE d.server_id = servers.id ORDER BY d.position, d.id) AS domains "
                    "FROM servers ORDER BY id", []),
    np_cache:lput(np_servers, {erlang:system_time(second) + 10, L}),
    L.

invalidate() -> np_cache:ldel(np_servers), np_cache:ldel(np_regions), np_cache:ldel(np_relays).

node_by_key(Key, Ip) ->
    case [I || #{<<"id">> := I, <<"role">> := R, <<"enabled">> := true, <<"api_key">> := K, <<"ip">> := SIp} <- servers(),
               R =:= <<"lb">> orelse R =:= <<"proxy">>, K =/= <<>>, crypto:hash_equals(crypto:hash(sha256, K), crypto:hash(sha256, Key)), SIp =:= Ip] of
        [I | _] -> I;
        [] -> undefined
    end.

%% last heartbeat of a server, decoded once and kept in local memory until "Mark a server offline after"
%% (Valkey holds a copy for after a panel restart)
%% undefined (unknown) in the first moments of a panel start, before the cache exists
node_stats(Id) -> try ets:lookup_element(np_cache, node_key(Id), 3) catch error:badarg -> undefined end.

%% {Clients, OutMbps, #{StreamId => Status}} without copying the whole heartbeat
node_brief(Id) -> try ets:lookup_element(np_cache, node_key(Id), 4) catch error:badarg -> undefined end.

node_put(Id, St, Exp) ->
    Br = case St of
             #{} -> {case St of #{<<"clients">> := N} when is_number(N) -> N; _ -> 0 end, mbps(St),
                     maps:map(fun(_, #{<<"status">> := X}) when is_binary(X) -> X; (_, _) -> <<>> end,
                              case St of #{<<"streams">> := M} when is_map(M) -> M; _ -> #{} end)};
             _ -> undefined
         end,
    ets:insert(np_cache, {{node, Id}, Exp, St, Br}).

node_key(Id) ->
    K = {node, Id},
    Now = erlang:monotonic_time(millisecond),
    case ets:lookup_element(np_cache, K, 2, none) of
        Exp when is_integer(Exp), Exp > Now -> K;
        _ ->
            St = case np_kv:q(["GET", <<"np:node:", (integer_to_binary(Id))/binary>>]) of
                     B when is_binary(B) -> try json:decode(B) catch _:_ -> undefined end;
                     _ -> undefined
                 end,
            node_put(Id, St, Now + 1000),
            K
    end.

all_node_stats() -> maps:from_list([{I, node_stats(I)} || #{<<"id">> := I} <- servers()]).

%% like XC VM (StreamRedirector): among the channel's servers that are enabled, online (fresh heartbeat, engine link up and viewer
%% port answering the main: np_lbwatch), not full and not "timeshift only". A server where the channel is down only gets viewers
%% when no other server can take them. Then GeoIP load balancing of each server (viewer's country: high / low priority, strict),
%% the servers already playing the channel unless "Treat on-demand servers equal" is on, and the least loaded one
%% (Settings > Load balancing): fewest connections, lowest % of max clients or of the guaranteed network speed, least bandwidth.
pick(Sids) -> pick(Sids, #{}).

pick(Sids0, Ctx) ->
    Sids = case Sids0 of [] -> [1]; null -> [1]; _ -> Sids0 end,
    By = np_db:setting(<<"split_by">>),
    Equal = np_db:setting(<<"ondemand_balance_equal">>) =/= false,
    Cc = case maps:get(cc, Ctx, <<>>) of C when is_binary(C) -> string:uppercase(C); _ -> <<>> end,
    Srv = maps:from_list([{I, S} || S = #{<<"id">> := I} <- servers()]),
    C0 = fun(Strict) -> lists:filtermap(fun(I) -> cand(maps:get(I, Srv, undefined), I, By, maps:get(id, Ctx, undefined), Strict) end, Sids) end,
    %% viewers move only between the servers of the channel: with a single one, a doubt about it (link / port check)
    %% does not refuse its viewers
    Cands = case C0(true) of [] -> C0(false); Cs -> Cs end,
    Playable = case [X || X = {_, _, _, St} <- Cands, St =/= <<"down">>] of [] -> Cands; P -> P end,
    Free = case [X || X = {_, I, _, _} <- Playable, np_kv:q(["EXISTS", <<"np:updating:", (integer_to_binary(I))/binary>>]) =/= <<"1">>] of
               [] -> Playable;
               F -> F
           end,
    %% equal load: picked at random, so the viewers arriving between two heartbeats are spread
    Ranked = [{G + idle_rank(Equal, St), Load, rand:uniform(), I, S} || {Load, I, S, St} <- Free, G <- [geo_rank(S, Cc)], G =/= drop],
    case lists:sort(Ranked) of
        [{_, _, _, I, S} | _] -> {ok, I, S};
        [] -> none
    end.

cand(#{<<"enabled">> := true, <<"max_clients">> := Max} = S, I, By, Sid, Strict) ->
    Br = node_brief(I),
    {C, Mb, Chs} = case Br of {_, _, _} -> Br; _ -> {0, 0, #{}} end,
    Up = I =:= 1 orelse (Br =/= undefined andalso (not Strict orelse np_lbwatch:healthy(I))),
    case Up andalso (Max =< 0 orelse C < Max) andalso maps:get(<<"timeshift_only">>, S, false) =/= true of
        true -> {true, {load(By, S, Mb, C, Max), I, S, chan_status(Chs, Sid)}};
        false -> false
    end;
cand(_, _, _, _, _) -> false.

load(<<"maxclients">>, _, _, C, Max) when Max > 0 -> C / Max;
load(<<"maxclients">>, _, _, C, _) -> C / 1000;
load(<<"band">>, _, Mb, _, _) -> Mb;
load(<<"guar_band">>, S, Mb, _, _) ->
    Mb / case maps:get(<<"net_speed_mbps">>, S, 0) of G when is_integer(G), G > 0 -> G; _ -> 1000 end;
load(_, _, _, C, _) -> C.

mbps(#{<<"out_mbps">> := Mb}) when is_number(Mb) -> Mb;
mbps(_) -> 0.

%% the channel on that server: online, connecting, down (every source failed) or not running (<<>>)
chan_status(Chs, Sid) when is_integer(Sid) -> maps:get(integer_to_binary(Sid), Chs, <<>>);
chan_status(_, _) -> <<>>.

idle_rank(true, _) -> 0;
idle_rank(false, <<"online">>) -> 0;
idle_rank(false, _) -> 1.

geo_rank(#{<<"geoip_enabled">> := true, <<"geoip_countries">> := Cs, <<"geoip_mode">> := M}, Cc) when is_list(Cs) ->
    case Cc =/= <<>> andalso lists:member(Cc, Cs) of
        true -> -10;
        false when M =:= <<"strict">> -> drop;
        false when M =:= <<"low_priority">> -> 1;
        false -> 0
    end;
geo_rank(_, _) -> 0.

%% {URL, Pin} a child server uses to pull a channel from its parent server (signed with the parent's key); when both have a
%% private IP (Edit server, like XC VM), through the internal network; when both have the encrypted link, through it
%% (Pin = the parent's certificate)
relay(Parent, Id, Child) ->
    Srv = servers(),
    case [S || S = #{<<"id">> := I, <<"enabled">> := true} <- Srv, I =:= Parent] of
        [S] ->
            Key = case Parent of 1 -> <<>>; _ -> maps:get(<<"api_key">>, S) end,
            Tok = np_core:mac_hex(Key, iolist_to_binary(io_lib:format("relay:~b:~b", [Id, Child]))),
            Priv = [C || C = #{<<"id">> := I, <<"private_ip">> := P} <- Srv, I =:= Child, P =/= <<>>] =/= [],
            Base = case S of
                       #{<<"private_ip">> := P} when Priv, P =/= <<>> -> url(S#{<<"ip">> := P});
                       _ -> url(S)
                   end,
            %% over the encrypted link when the child has a certificate (the main server always has one)
            Linked = Child =:= 1 orelse [F || #{<<"id">> := I, <<"link_fp">> := F} <- Srv, I =:= Child, F =/= <<>>] =/= [],
            Pin = case {Linked, S} of
                      {false, _} -> <<>>;
                      {_, #{<<"id">> := 1}} -> try np_link:main_fp() catch _:_ -> <<>> end;
                      {_, #{<<"link_fp">> := PF}} -> PF
                  end,
            B = case Pin of <<>> -> Base; _ -> <<"https", (binary:part(Base, 4, byte_size(Base) - 4))/binary>> end,
            {iolist_to_binary([B, "/relay/", integer_to_binary(Id), "/", integer_to_binary(Child), "/", Tok, ".ts"]), Pin};
        [] -> {<<>>, <<>>}
    end.

url(S = #{<<"ip">> := Ip}) -> <<"http://", Ip/binary, ":", (integer_to_binary(live_port(S, <<"http">>, <<"http_port">>)))/binary>>.

%% the address the panel calls a server's engine at: its HTTP port, over the encrypted link once it has one
link_url(S = #{<<"link_fp">> := Fp}) when Fp =/= <<>> -> <<"https", (binary:part(url(S), 4, byte_size(url(S)) - 4))/binary>>;
link_url(S) -> url(S).

%% the port the server's engine really opened (a port chosen in Edit server that failed to open is never handed out)
live_port(S = #{<<"id">> := I}, K, Col) ->
    case node_stats(I) of
        #{<<"ports">> := #{K := P}} when is_integer(P), P > 0 -> P;
        _ -> maps:get(Col, S)
    end.

%% ports a server can use (Edit server / Add load balancer, like XC_VM): not the SSH port, not NexPanel's own internal ports
check_ports(Http, Https, Ssh) ->
    Own = [5432, 6390, 25500, 25501, 25599],
    Bad = fun(P) -> not is_integer(P) orelse P < 1 orelse P > 65535 end,
    if
        Http =:= undefined; Https =:= undefined -> {error, <<"Ports must be numbers from 1 to 65535">>};
        true ->
            case {Bad(Http), Bad(Https)} of
                {false, false} when Http =:= Https -> {error, <<"The HTTP and HTTPS ports must be different">>};
                {false, false} ->
                    case [P || P <- [Http, Https], P =:= Ssh orelse lists:member(P, Own)] of
                        [] -> ok;
                        [P | _] when P =:= Ssh -> {error, <<"Port ", (integer_to_binary(P))/binary, " is the server's SSH port">>};
                        [P | _] -> {error, <<"Port ", (integer_to_binary(P))/binary, " is used by NexPanel itself">>}
                    end;
                _ -> {error, <<"Ports must be numbers from 1 to 65535">>}
            end
    end.

%% HTTPS address of a server, only once it has a certificate (main: certbot, LB: reported by its engine)
%% and only while SSL is turned on for that server (Servers > Domain & SSL; off by default, like XC VM's "Enable HTTPS")
tls_url(S = #{<<"id">> := 1, <<"domain">> := D, <<"ssl_status">> := <<"active">>, <<"ssl_enabled">> := true}) when D =/= <<>> ->
    <<"https://", D/binary, ":", (integer_to_binary(live_port(S, <<"https">>, <<"https_port">>)))/binary>>;
tls_url(S = #{<<"id">> := I, <<"ssl_enabled">> := true}) when I =/= 1 ->
    case node_stats(I) of
        #{<<"ssl">> := #{<<"status">> := <<"active">>, <<"domain">> := D}} when D =/= <<>> ->
            <<"https://", D/binary, ":", (integer_to_binary(live_port(S, <<"https">>, <<"https_port">>)))/binary>>;
        _ -> <<>>
    end;
tls_url(_) -> <<>>.

%% like XUI / XC_VM: a server with "enable proxy" is never handed out; its viewers go to one of its online proxies, under a
%% secret path segment that tells the proxy which server to forward to. Anti-block regions (like Xtream Masters, Proxies >
%% Regions): viewers from the countries of a region turned on go through its online proxies, shared out equally: VPS
%% proxies (they reach every server) and HTTP(S) relays of the server (Nginx / CDN, under a signed /np-r/ token that gives
%% the viewer's address). None online: straight to the server (or one of its own proxies with enable proxy). A line with
%% "Force proxy" goes through its region's proxies even when turned off, else any proxy; none online: straight to the server.
%% Ctx: #{cc => viewer's country, force => the line's Force proxy, ip => viewer's address}
redirect(S) -> redirect(S, #{}).
redirect(S, Ctx) ->
    case via_proxy(S, Ctx) of
        direct -> view_urls(S);
        R -> R
    end.

%% a load balancer with domains (Edit server > Domains, like XC VM): its viewers are sent to the first one
view_urls(S = #{<<"role">> := <<"lb">>, <<"domains">> := [A | _]}) ->
    {H, T} = np_domains:lb_urls(A, S),
    #{<<"redirect">> => H, <<"redirect_tls">> => T};
view_urls(S) -> #{<<"redirect">> => url(S), <<"redirect_tls">> => tls_url(S)}.

via_proxy(S = #{<<"id">> := Sid}, Ctx) ->
    Cc = maps:get(cc, Ctx, <<>>),
    Rs = [R || R = #{<<"countries">> := Cs} <- regions(), Cc =/= <<>>, is_list(Cs), lists:member(Cc, Cs)],
    Legacy = maps:get(<<"enable_proxy">>, S, false) =:= true,
    Mine = [{vps, P} || P = #{<<"role">> := <<"proxy">>, <<"enabled">> := true, <<"parent_ids">> := Par, <<"id">> := I} <- servers(),
                        is_list(Par), lists:member(Sid, Par), up(I)],
    case members([R || R = #{<<"enabled">> := true} <- Rs], Sid) of
        [_ | _] = Ms -> hand(Ms, S, Ctx);
        [] when Legacy, Mine =/= [] -> hand(Mine, S, Ctx);
        [] when Legacy -> {error, no_proxy};
        [] ->
            case maps:get(force, Ctx, false) =:= true andalso forced_members(Rs, Sid, Mine) of
                [_ | _] = Ms -> hand(Ms, S, Ctx);
                _ -> direct
            end
    end.

forced_members(Rs, Sid, Mine) ->
    case members(Rs, Sid) of
        [] -> lists:usort(members(regions(), Sid) ++ Mine);
        Ms -> Ms
    end.

%% the online proxies of these regions that can take a viewer of server Sid
members(Rs, Sid) ->
    Pids = lists:usort(lists:append([P || #{<<"proxy_ids">> := P} <- Rs, is_list(P)])),
    Rids = lists:usort(lists:append([X || #{<<"relay_ids">> := X} <- Rs, is_list(X)])),
    [{vps, P} || P = #{<<"id">> := I, <<"role">> := <<"proxy">>, <<"enabled">> := true} <- servers(), lists:member(I, Pids), up(I)] ++
    [{relay, X} || X = #{<<"id">> := I, <<"enabled">> := true, <<"kind">> := K} <- relays(), lists:member(I, Rids), relay_for(K, I, Sid)].

%% a relay takes the viewers of the servers it was seen reaching; SOCKS5 / HTTPS proxies (opened by the load balancer for its
%% viewers) never the main's
relay_for(K, _, 1) when K =:= <<"socks5">>; K =:= <<"http">> -> false;
relay_for(_, I, Sid) -> np_lbwatch:relay_reaches(I, Sid).

%% where viewers are sent: the proxy's address without its user / password
relay_base(U) -> re:replace(U, "^(\\w+://)[^@/]*@", "\\1", [{return, binary}]).

%% the viewer is handed to the anti-block proxies (direct-source movies then go through the servers too)
anti_block_on(Ctx) ->
    Cc = maps:get(cc, Ctx, <<>>),
    maps:get(force, Ctx, false) =:= true orelse
        (Cc =/= <<>> andalso lists:any(fun(#{<<"enabled">> := E, <<"countries">> := Cs}) -> E =:= true andalso is_list(Cs) andalso lists:member(Cc, Cs) end, regions())).

up(I) -> node_stats(I) =/= undefined andalso np_lbwatch:healthy(I).

%% equal shares: each new viewer goes to the next proxy of the list (a SOCKS5 proxy that fails to open a port: the next one)
hand(Ms, S = #{<<"id">> := Sid}, Ctx) ->
    Key = {Sid, [{T, maps:get(<<"id">>, M)} || {T, M} <- Ms]},
    {A, B} = lists:split(rr(Key, length(Ms)) - 1, Ms),
    hand1(two_choices(B ++ A), S, Ctx).

%% of the next two (round robin), the one with less load: an even split while loads are equal, no herd on one gateway
two_choices([X, Y | T]) -> case load(X) =< load(Y) of true -> [X, Y | T]; false -> [Y, X | T] end;
two_choices(L) -> L.

load({vps, P = #{<<"id">> := I}}) ->
    case catch node_brief(I) of
        {C, Mbps, _} ->
            Cap = case maps:get(<<"max_clients">>, P, 0) of M when is_integer(M), M > 0 -> C / M; _ -> C / 1000 end,
            Bw = case maps:get(<<"net_speed_mbps">>, P, 0) of N when is_integer(N), N > 0 -> Mbps / N; _ -> 0 end,
            max(Cap, Bw);
        _ -> 0
    end;
load(_) -> 0.

%% signed by the main only (Ed25519 key derived from the internal key, inside the closed core); the gateway checks it with the public key
gw_token(Gw, Lb, Line, Ttl) ->
    P = iolist_to_binary(io_lib:format("v1|~b|~b|~b|~b", [Gw, Lb, Line, erlang:system_time(second) + Ttl])),
    E = fun(X) -> base64:encode(X, #{mode => urlsafe, padding => false}) end,
    <<(E(P))/binary, ".", (E(np_core:gw_sign(P)))/binary>>.

hand1([], _, _) -> direct;
hand1([{vps, P = #{<<"id">> := Pid}} | _], #{<<"id">> := Sid}, Ctx) ->
    Seg = <<"/t/", (gw_token(Pid, Sid, maps:get(line, Ctx, 0), 6 * 3600))/binary>>,
    #{<<"redirect">> => <<(url(P))/binary, Seg/binary>>, <<"redirect_tls">> => case tls_url(P) of <<>> -> <<>>; T -> <<T/binary, Seg/binary>> end};
hand1([{relay, #{<<"kind">> := K, <<"id">> := Rid, <<"url">> := U}} | Rest], S = #{<<"id">> := Sid}, Ctx) when K =:= <<"socks5">>; K =:= <<"http">> ->
    case node_call(Sid, "/socks_bind", #{<<"url">> => U, <<"ip">> => maps:get(ip, Ctx, <<>>), <<"relay">> => Rid}, 9000) of
        {200, B} ->
            #{<<"host">> := H, <<"port">> := P} = json:decode(B),
            Host = case binary:match(H, <<":">>) of nomatch -> H; _ -> <<"[", H/binary, "]">> end,
            #{<<"redirect">> => <<"http://", Host/binary, ":", (integer_to_binary(P))/binary>>, <<"redirect_tls">> => <<>>, <<"no_cache">> => true};
        Other ->
            logger:warning("~s relay ~p could not open a port for a viewer of server ~p: ~p", [K, Rid, Sid, Other]),
            hand1(Rest, S, Ctx)
    end;
hand1([{relay, #{<<"id">> := Rid, <<"url">> := U0}} | _], S = #{<<"id">> := Sid}, Ctx) ->
    U = relay_base(U0),
    L = <<U/binary, "/np-r/", (integer_to_binary(Sid))/binary, "/", (relay_token(S, Rid, maps:get(ip, Ctx, <<>>)))/binary>>,
    #{<<"redirect">> => L, <<"redirect_tls">> => case U of <<"https://", _/binary>> -> L; _ -> <<>> end}.

rr(Key, N) ->
    A = case persistent_term:get(np_rr, undefined) of
            undefined -> R = atomics:new(512, []), persistent_term:put(np_rr, R), R;
            R -> R
        end,
    atomics:add_get(A, erlang:phash2(Key, 512) + 1, 1) rem N + 1.

%% /np-r/<base64url(expiry|relay|viewer ip)>.<hmac>: signed with the key of the server behind the relay, valid a day
relay_token(#{<<"id">> := Sid} = S, Rid, Ip) ->
    P = base64:encode(iolist_to_binary(io_lib:format("~b|~b|~s", [erlang:system_time(second) + 86400, Rid, Ip])), #{mode => urlsafe, padding => false}),
    K = case Sid of 1 -> <<>>; _ -> np_util:bin(maps:get(<<"api_key">>, S, <<>>)) end,
    Mac = np_core:mac_hex32(K, <<"np relay:", P/binary>>),
    <<P/binary, ".", Mac/binary>>.

regions() -> cached(np_regions, "SELECT id, name, countries, enabled, proxy_ids, relay_ids FROM proxy_regions ORDER BY id").
relays() -> cached(np_relays, "SELECT id, name, url, kind, enabled FROM proxy_relays ORDER BY id").

cached(K, Sql) ->
    case np_cache:lget(K) of
        {Exp, L} -> case erlang:system_time(second) < Exp of true -> L; false -> cache_load(K, Sql) end;
        _ -> cache_load(K, Sql)
    end.

cache_load(K, Sql) ->
    L = case np_db:rows(Sql, []) of Rows when is_list(Rows) -> Rows; _ -> [] end,
    np_cache:lput(K, {erlang:system_time(second) + 10, L}),
    L.

%% Proxies > Regions: which relays answer through their address
anti_block_status() ->
    Names = maps:from_list([{I, N} || #{<<"id">> := I, <<"name">> := N, <<"role">> := R} <- servers(), R =/= <<"proxy">>]),
    #{<<"relays">> => [#{<<"id">> => I, <<"ok">> => np_lbwatch:relay_state(I), <<"kind">> => K, <<"msg">> => np_lbwatch:relay_msg(I),
                         <<"reaches">> => [#{<<"id">> => Sid, <<"name">> => N} || {Sid, N} <- lists:sort(maps:to_list(Names)), K =:= <<"https">>, np_lbwatch:relay_reaches(I, Sid)]}
                       || #{<<"id">> := I, <<"kind">> := K} <- relays()]}.

segment(Proxy, Parent) ->
    np_core:mac_hex32(<<>>, iolist_to_binary(io_lib:format("proxy route:~b:~b", [Proxy, Parent]))).

role(Id) ->
    case [R || #{<<"id">> := I, <<"role">> := R} <- servers(), I =:= Id] of
        [R] -> R;
        _ -> undefined
    end.

%% what each engine must know: the proxies (trusted for the viewer's IP), whether it hides behind proxies, and for a proxy its routes
proxy_msg(N) ->
    All = servers(),
    Me = case [S || S = #{<<"id">> := I} <- All, I =:= N] of [S] -> S; _ -> #{} end,
    %% a proxy of an anti-block region reaches every server, besides the ones it protects
    Regs = regions(),
    InRegion = lists:usort(lists:append([P || #{<<"proxy_ids">> := P} <- Regs, is_list(P)])),
    Servable = [I || #{<<"id">> := I, <<"enabled">> := true, <<"role">> := R} <- All, R =/= <<"proxy">>],
    Eff = fun(I, Par0) -> Par = case Par0 of L when is_list(L) -> L; _ -> [] end,
                          case lists:member(I, InRegion) of true -> lists:usort(Par ++ Servable); false -> Par end end,
    List = [#{<<"id">> => I, <<"ip">> => Ip, <<"parents">> => Eff(I, Par), <<"fp">> => Fp}
            || #{<<"id">> := I, <<"role">> := <<"proxy">>, <<"enabled">> := true, <<"ip">> := Ip, <<"parent_ids">> := Par, <<"link_fp">> := Fp} <- All],
    Routes = case Me of
                 #{<<"role">> := <<"proxy">>, <<"parent_ids">> := Par0} ->
                     Par = Eff(N, Par0),
                     [#{<<"seg">> => segment(N, I), <<"url">> => url(S), <<"id">> => I,
                        <<"pin">> => case I of 1 -> try np_link:main_fp() catch _:_ -> <<>> end; _ -> maps:get(<<"link_fp">>, S, <<>>) end}
                      || S = #{<<"id">> := I, <<"enabled">> := true, <<"role">> := R} <- All, R =/= <<"proxy">>, lists:member(I, Par)];
                 _ -> []
             end,
    %% its own ports (Edit server) and, for a load balancer / proxy, the main server's address (follows the main's port)
    Ports = case Me of
                #{<<"http_port">> := H, <<"https_port">> := Hs, <<"extra_http_ports">> := XH, <<"extra_https_ports">> := XS} ->
                    #{http => H, https => Hs, extra_http => XH, extra_https => XS};
                _ -> null
            end,
    Panel = case [S || S = #{<<"id">> := 1} <- All] of
                [#{<<"ip">> := MIp, <<"http_port">> := MP}] when N =/= 1, is_binary(MIp), MIp =/= <<>> -> <<"http://", MIp/binary, ":", (integer_to_binary(MP))/binary>>;
                _ -> <<>>
            end,
    %% anti-block: the countries of the regions turned on that have a proxy for it, so a load balancer serves the others
    %% itself; lines with Force proxy are always asked to the panel
    Px = [I || #{<<"id">> := I, <<"role">> := <<"proxy">>, <<"enabled">> := true} <- All],
    Rl = [I || #{<<"id">> := I, <<"enabled">> := true} <- relays()],
    HideCc = lists:usort(lists:append([Cs || #{<<"enabled">> := true, <<"countries">> := Cs, <<"proxy_ids">> := P, <<"relay_ids">> := X} <- Regs, is_list(Cs),
                                             lists:any(fun(I) -> lists:member(I, Px) end, P) orelse lists:any(fun(I) -> lists:member(I, Rl) end, X)])),
    %% a VPS proxy may reach the servers through one of the SOCKS5 / HTTP proxies of the list
    Exit = case Me of
               #{<<"role">> := <<"proxy">>, <<"exit_proxy_id">> := X} when is_integer(X) ->
                   case np_db:val("SELECT url FROM source_proxies WHERE id = $1 AND enabled", [X]) of U when is_binary(U) -> U; _ -> <<>> end;
               _ -> <<>>
           end,
    %% a load balancer behind gateways (Enable proxy, with a gateway for it): its edge ports only for the cluster
    Fw = case Me of
             #{<<"role">> := <<"lb">>, <<"enable_proxy">> := true} when N =/= 1 ->
                 case [I || #{<<"id">> := I, <<"parents">> := Pa} <- List, lists:member(N, Pa)] of
                     [] -> [];
                     _ -> lists:usort([X || S <- All, K <- [<<"ip">>, <<"private_ip">>], X <- [maps:get(K, S, <<>>)], is_binary(X), X =/= <<>>])
                 end;
             _ -> []
         end,
    %% the main passes /np-r/<server>/... on to that server, for relays that forward everything to the main (CDN)
    Hubs = case N of
               1 -> [#{<<"id">> => I, <<"url">> => url(S)} || S = #{<<"id">> := I, <<"enabled">> := true, <<"role">> := R, <<"ip">> := Ip} <- All,
                                                           I =/= 1, R =/= <<"proxy">>, is_binary(Ip), Ip =/= <<>>];
               _ -> []
           end,
    #{t => proxies, v => #{list => List, hide => maps:get(<<"enable_proxy">>, Me, false) =:= true, hide_cc => HideCc,
                           routes => Routes, ports => Ports, panel => Panel, exit => Exit, hubs => Hubs,
                           gw_pub => base64:encode(np_core:gw_pub(), #{mode => urlsafe, padding => false}), fw => Fw}}.

push_proxies() ->
    invalidate(),
    [Pid ! {push, proxy_msg(N)} || #{<<"id">> := N} <- servers(), Pid <- pg:get_members(np_links, {node, N})],
    ok.

sslip(Ip) -> <<(binary:replace(Ip, <<".">>, <<"-">>, [global]))/binary, ".sslip.io">>.

%% ---- SSL for a load balancer: its engine gets the certificate itself (HTTP validation on port 80) ----
lb_ssl(Id, Mode, Domain0, Test) ->
    case np_db:rows("SELECT ip, https_port FROM servers WHERE id = $1 AND role = 'lb'", [Id]) of
        [#{<<"ip">> := Ip, <<"https_port">> := Port}] ->
            Domain = case Mode of <<"sslip">> -> sslip(Ip); _ -> string:lowercase(string:trim(Domain0)) end,
            Ok = re:run(Domain, "^([a-z0-9-]{1,63}\\.)+[a-z]{2,63}$") =/= nomatch,
            Resolves = Mode =:= <<"sslip">> orelse case inet:getaddrs(binary_to_list(Domain), inet) of
                                                     {ok, As} -> lists:member(binary_to_list(Ip), [inet:ntoa(A) || A <- As]);
                                                     _ -> false
                                                 end,
            if
                not Ok -> {error, <<"Invalid domain name">>};
                not Resolves -> {error, <<"This domain does not point to ", Ip/binary, " yet. Create an A record and wait a few minutes.">>};
                true ->
                    case node_call(Id, "/ssl", #{<<"domain">> => Domain, <<"port">> => Port, <<"test">> => Test}, 15000) of
                        {200, _} ->
                            np_db:q("UPDATE servers SET domain = $2, ssl_status = $3 WHERE id = $1", [Id, Domain, case Test of true -> <<"testing">>; false -> <<"issuing">> end]),
                            invalidate(),
                            {ok, Domain};
                        {Code, B} when is_integer(Code) ->
                            {error, try maps:get(<<"error">>, json:decode(B)) catch _:_ -> <<"The load balancer refused the request">> end};
                        _ -> {error, <<"The load balancer is offline or runs an old engine (update it first)">>}
                    end
            end;
        _ -> {error, <<"Load balancer not found">>}
    end.

%% call one server's engine (main = local control port, LB = /ctrl over its port) -> {HttpCode, Body} | {error, E}
node_call(Id, Path, Body, Timeout) ->
    {Url, Key, Ssl} = case Id of
                          1 -> {np_util:env("NP_CTRL_URL") ++ Path, np_util:internal_key(), []};
                          _ ->
                              case [S || S = #{<<"id">> := I} <- servers(), I =:= Id] of
                                  [S] -> {binary_to_list(link_url(S)) ++ "/ctrl" ++ Path, binary_to_list(maps:get(<<"api_key">>, S)), np_link:http_opts(S, [])};
                                  [] -> {undefined, undefined, []}
                              end
                      end,
    case Url of
        undefined -> {error, no_server};
        _ ->
            Req = fun() -> httpc:request(post, {Url, [{"x-np-key", Key}], "application/json", np_util:enc(Body)},
                                         [{timeout, Timeout}, {connect_timeout, 5000} | Ssl], [{body_format, binary}]) end,
            %% a kept-alive connection the engine closed meanwhile: once more on a new one
            case case Req() of {error, socket_closed_remotely} -> Req(); R0 -> R0 end of
                {ok, {{_, Code, _}, _, RB}} -> {Code, RB};
                {error, E} -> {error, E}
            end
    end.

%% the cards' pictures (np_cards, np_rcards) are drawn by a load balancer that reports, the least busy first: never by
%% the main of a cluster (a server without load balancer draws them itself)
card_call(Path, Body, Timeout) ->
    Lbs = lists:sort([{C, I} || #{<<"id">> := I, <<"role">> := <<"lb">>, <<"enabled">> := true} <- servers(), {C, _, _} <- [node_brief(I)]]),
    Any = [I || #{<<"id">> := I, <<"role">> := <<"lb">>} <- servers()],
    case {Lbs, Any} of
        {[], []} -> node_call(1, Path, Body, Timeout);
        {[], _} -> {error, no_lb};
        _ -> card_try([I || {_, I} <- Lbs], Path, Body, Timeout, [])
    end.

card_try([I | T], Path, Body, Timeout, Fails) ->
    case node_call(I, Path, Body, Timeout) of
        {C, _} = R when C =:= 200; C =:= 400 -> R;
        R -> card_try(T, Path, Body, Timeout, [{I, R} | Fails])
    end;
card_try([], _, _, _, Fails) -> {error, {lbs, lists:reverse(Fails)}}.

%% why no load balancer drew the card, by server (an engine older than the main's has no card drawing: update it)
card_error(Fails) ->
    Name = fun(I) -> case [N || #{<<"id">> := X, <<"name">> := N} <- servers(), X =:= I] of [N] -> N; _ -> <<"server ", (integer_to_binary(I))/binary>> end end,
    Why = fun({404, _}) -> <<"its engine is older than the main's: update it (Updates page)">>;
             ({C, _}) when is_integer(C) -> <<"it answered HTTP ", (integer_to_binary(C))/binary>>;
             (_) -> <<"the main server cannot reach it">> end,
    iolist_to_binary([<<"No load balancer could draw the card: ">>, lists:join(<<"; ">>, [[Name(I), <<": ">>, Why(R)] || {I, R} <- Fails])]).

%% send a control command to every load balancer currently reporting
broadcast(Path, Body) ->
    [spawn(fun() ->
        httpc:request(post, {binary_to_list(link_url(S)) ++ "/ctrl" ++ Path, [{"x-np-key", binary_to_list(K)}], "application/json", np_util:enc(Body)},
                      np_link:http_opts(S, [{timeout, 5000}, {connect_timeout, 3000}]), [{body_format, binary}])
     end) || S = #{<<"id">> := I, <<"role">> := <<"lb">>, <<"enabled">> := true, <<"api_key">> := K} <- servers(), node_stats(I) =/= undefined],
    ok.

%% ---- boot helpers ----
ensure_main() ->
    Ip = list_to_binary(os:getenv("NP_PUBLIC_IP", "")),
    np_db:q("INSERT INTO servers(id, name, role, ip, http_port, https_port, status) VALUES (1, 'Main server', 'main', $1, $2, $3, 'online') ON CONFLICT (id) DO NOTHING",
            [Ip, np_util:int(np_db:setting(<<"edge_port">>), 25461), np_util:int(np_db:setting(<<"https_port">>), 25463)]),
    np_db:q("SELECT setval('servers_id_seq', greatest(1, (SELECT max(id) FROM servers)))", []),
    invalidate().

ensure_key() ->
    F = ?KEYDIR ++ "/id_ed25519",
    case filelib:is_regular(F) of
        true -> ok;
        false ->
            filelib:ensure_dir(F),
            os:cmd("ssh-keygen -q -t ed25519 -N '' -C nexpanel -f " ++ F)
    end.

pubkey() ->
    case file:read_file(?KEYDIR ++ "/id_ed25519.pub") of
        {ok, B} -> string:trim(B);
        _ -> <<>>
    end.

%% ---- installer (SSH, like XUI: root password used once, then the panel key) ----
log(Id, Msg) ->
    Line = iolist_to_binary([calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}]), "  ", Msg, "\n"]),
    np_db:q("UPDATE servers SET install_log = right(install_log || $2, 20000) WHERE id = $1", [Id, Line]).

status(Id, St) -> np_db:q("UPDATE servers SET status = $2 WHERE id = $1", [Id, St]), invalidate().

connect(Id, Ip, Port, User, Pass) ->
    Base = [{user, binary_to_list(User)}, {user_dir, ?KEYDIR}, {connect_timeout, 15000}, {user_interaction, false}, {save_accepted_host, false}, {quiet_mode, true},
            {silently_accept_hosts, {sha256, fun(_Peer, Fp) ->
                np_db:q("UPDATE servers SET ssh_hostkey = $2 WHERE id = $1", [Id, list_to_binary(Fp)]), true end}}],
    Opts = case Pass of
               undefined -> [{auth_methods, "publickey"} | Base];
               _ -> [{auth_methods, "publickey,password"}, {password, binary_to_list(Pass)} | Base]
           end,
    ssh:connect(binary_to_list(Ip), Port, Opts, 20000).

%% an SSH connection that failed, said so the admin knows what to fix (the address, the likely cause, what to do)
ssh_why(Ip, Port, Why) ->
    Addr = [Ip, ":", integer_to_binary(Port)],
    Main = case np_db:val("SELECT ip FROM servers WHERE id = 1", []) of M when is_binary(M), M =/= <<>> -> M; _ -> <<"the main server">> end,
    iolist_to_binary(case Why of
        T when T =:= timeout; T =:= etimedout ->
            ["no answer from ", Addr, " within 15 s. A firewall drops SSH coming from the main server (", Main, "): the hosting provider's ",
             "firewall, ufw / iptables / nftables on that server, or an SSH protection (fail2ban, CSF...) that banned it. Allow ", Main,
             " on TCP port ", integer_to_binary(Port), " of that server (its streaming keeps working meanwhile)"];
        econnrefused ->
            [Addr, " refused the connection: nothing listens for SSH on port ", integer_to_binary(Port),
             " (sshd stopped, or SSH moved to another port: install the server again with its new port) or a firewall rejects it"];
        U when U =:= ehostunreach; U =:= enetunreach ->
            [Ip, " cannot be reached from the main server (", Main, "): network route, or the server is down"];
        nxdomain -> [Ip, ": unknown address"];
        _ ->
            case np_util:bin(Why) of
                <<"Unable to connect using the available authentication methods", _/binary>> ->
                    ["root@", Addr, " refused the main server's SSH key (removed from /root/.ssh/authorized_keys, or root login disabled): ",
                     "install the server again with its root password (Servers > Install) to add the key back"];
                B -> B
            end
    end).

run(Conn, Cmd, T) ->
    {ok, Ch} = ssh_connection:session_channel(Conn, 15000),
    success = ssh_connection:exec(Conn, Ch, Cmd, 15000),
    collect(Conn, Ch, <<>>, undefined, T).

%% streamed over one channel (SFTP writes one small block per round trip: minutes for the engine on a distant server)
put(Conn, Path, Bin) ->
    {ok, Ch} = ssh_connection:session_channel(Conn, 15000),
    success = ssh_connection:exec(Conn, Ch, "cat > " ++ Path, 15000),
    ok = ssh_connection:send(Conn, Ch, Bin, 300000),
    ok = ssh_connection:send_eof(Conn, Ch),
    case collect(Conn, Ch, <<>>, undefined, 300000) of
        {0, _} -> ok;
        {St, Out} -> throw(iolist_to_binary(["upload of ", Path, " failed (", np_util:bin(St), "): ", Out]))
    end.

collect(Conn, Ch, Acc, St, T) ->
    receive
        {ssh_cm, Conn, {data, Ch, _, D}} -> collect(Conn, Ch, <<Acc/binary, D/binary>>, St, T);
        {ssh_cm, Conn, {exit_status, Ch, S}} -> collect(Conn, Ch, Acc, S, T);
        {ssh_cm, Conn, {eof, Ch}} -> collect(Conn, Ch, Acc, St, T);
        {ssh_cm, Conn, {closed, Ch}} -> {St, Acc}
    after T -> {timeout, Acc}
    end.

lb_env(Id, Key, Port, Tls, Role) ->
    [#{<<"ip">> := MainIp, <<"http_port">> := MainPort}] = np_db:rows("SELECT ip, http_port FROM servers WHERE id = 1", []),
    iolist_to_binary(["NP_ROLE=", Role, "\nNP_NODE_ID=", integer_to_binary(Id), "\nNP_PANEL_URL=http://", MainIp, ":", integer_to_binary(MainPort),
                      "\nNP_INTERNAL_KEY=", Key, "\nNP_EDGE_PORT=", integer_to_binary(Port), "\nNP_TLS_PORT=", integer_to_binary(Tls), "\nNP_CTRL_ADDR=", ?LB_CTRL, "\nNP_MEMLIMIT_MB=auto\nNP_ARCHIVE_DIR=/var/lib/nexlb/archive\n",
                      "NP_TLS_CERT=/var/lib/nexlb/tls/cert.pem\nNP_TLS_KEY=/var/lib/nexlb/tls/key.pem\n"]).

unit() ->
    <<"[Unit]\nDescription=NexPanel load balancer (Go)\nAfter=network-online.target\nWants=network-online.target\n[Service]\nUser=nexlb\nGroup=nexlb\n"
      "EnvironmentFile=/etc/nexlb.env\nExecStart=/opt/nexlb/bin/nexstream\nRestart=always\nRestartSec=1\nLimitNOFILE=1000000\n"
      "NotifyAccess=all\nExecReload=/bin/kill -USR2 $MAINPID\nRuntimeDirectory=nexlb-stream\n"
      "AmbientCapabilities=CAP_NET_BIND_SERVICE\n[Install]\nWantedBy=multi-user.target\n">>.

%% SSH guard (Security center): a root copy of the engine reading the SSH logins, blocking brute force in its own
%% firewall table (fail2ban, ufw and the XC_VM rules are left alone); stopping it removes the table
guard_unit() ->
    <<"[Unit]\nDescription=NexPanel SSH guard (Security center: SSH brute force)\nAfter=network-online.target nexlb-stream.service\n[Service]\n"
      "EnvironmentFile=/etc/nexlb.env\nExecStart=/opt/nexlb/bin/nexguard\nRestart=always\nRestartSec=5\n"
      "ExecStopPost=-/usr/sbin/nft delete table inet nexpanel_guard\nNoNewPrivileges=yes\nProtectHome=read-only\nPrivateTmp=yes\n"
      "[Install]\nWantedBy=multi-user.target\n">>.

%% installs / refreshes the SSH guard from the engine in place (only after the new engine is running)
-define(GUARD_FN, "np_guard() { B=/opt/nexlb/bin/nexstream; G=/opt/nexlb/bin/nexguard; GU=/etc/systemd/system/nexlb-sshguard.service; C=0; "
        "cmp -s $B $G || { install -m 755 $B $G.new && mv -f $G.new $G; C=1; }; "
        "if [ -f /tmp/np_nexlb_guard.service ]; then cmp -s /tmp/np_nexlb_guard.service $GU || { install -m 644 /tmp/np_nexlb_guard.service $GU; systemctl daemon-reload; C=1; }; rm -f /tmp/np_nexlb_guard.service; fi; "
        "[ -f $GU ] || return 0; systemctl enable nexlb-sshguard >/dev/null 2>&1 || true; "
        "if [ $C = 1 ] || ! systemctl is-active -q nexlb-sshguard; then systemctl restart nexlb-sshguard || true; fi; }; ").

%% a port already used on the new server (XC_VM, nginx...) is replaced by the first free one from 25461 / 25463 up; the
%% script prints the ports used ("PORTS http https"), kept in Servers (lb_ports/4) and editable there. A reinstall over a
%% running engine keeps its ports.
ports_sh(Port, Tls) ->
    ["H=", integer_to_binary(Port), "; S=", integer_to_binary(Tls), "\n",
     "np_free() { ! ss -Hltn \"sport = :$1\" 2>/dev/null | grep -q . && [ \"$1\" != \"$2\" ] && [ \"$1\" != ", lb_ctrl_port(), " ]; }\n",
     "np_pick() { p=$1; np_free $p $3 && { echo $p; return; }; p=$2; until np_free $p $3 || [ $p -ge 65535 ]; do p=$((p + 1)); done; echo $p; }\n",
     "if ! systemctl is-active -q nexlb-stream 2>/dev/null; then H=$(np_pick $H 25461 x); S=$(np_pick $S 25463 $H); "
     "sed -i \"s/^NP_EDGE_PORT=.*/NP_EDGE_PORT=$H/; s/^NP_TLS_PORT=.*/NP_TLS_PORT=$S/\" /tmp/np_nexlb.env; fi\n",
     "echo \"PORTS $H $S\"\n"].

%% the ports the install script used: a busy one replaced by a free one is saved in Servers and told in the install log
lb_ports(Id, Port, Tls, Out) ->
    case re:run(Out, "^PORTS ([0-9]+) ([0-9]+)$", [multiline, {capture, all_but_first, binary}]) of
        {match, [H0, S0]} ->
            {H, S} = {binary_to_integer(H0), binary_to_integer(S0)},
            [log(Id, ["Port ", integer_to_binary(Old), " is already used on this server (another web server or XC_VM?): NexPanel uses port ",
                      integer_to_binary(New), " for ", What, " instead (change it in Servers > Edit server)"])
             || {Old, New, What} <- [{Port, H, "HTTP"}, {Tls, S, "HTTPS"}], Old =/= New],
            case {H, S} =:= {Port, Tls} of
                true -> ok;
                false -> np_db:q("UPDATE servers SET http_port = $2, https_port = $3 WHERE id = $1", [Id, H, S]), invalidate()
            end,
            {H, S};
        _ -> {Port, Tls}
    end.

script(Port, Tls, Tmp, Sum) ->
    Pub = pubkey(),
    iolist_to_binary([
        "set -e\n",
        "echo '", Sum, "  ", Tmp, "' | sha256sum -c --status || { rm -f ", Tmp, "; echo 'BAD_UPLOAD'; exit 6; }\n",
        "[ \"$(id -u)\" = 0 ] || { echo 'NOT_ROOT'; exit 3; }\n",
        "command -v systemctl >/dev/null || { echo 'NO_SYSTEMD'; exit 4; }\n",
        ports_sh(Port, Tls),
        "id nexlb >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin -d /opt/nexlb nexlb\n",
        "mkdir -p /opt/nexlb/bin\n",
        "install -d -m 750 -o nexlb -g nexlb /var/lib/nexlb /var/lib/nexlb/archive /var/lib/nexlb/tls\n",
        "if grep -qs certbot-webroot /home/xc_vm/bin/nginx/conf/nginx.conf; then install -d -m 755 -o nexlb -g nexlb /home/xc_vm/certbot-webroot "
        "/home/xc_vm/certbot-webroot/.well-known /home/xc_vm/certbot-webroot/.well-known/acme-challenge; fi\n",
        "install -m 755 ", Tmp, " /opt/nexlb/bin/nexstream && rm -f ", Tmp, "\n",
        "install -m 640 -o root -g nexlb /tmp/np_nexlb.env /etc/nexlb.env && rm -f /tmp/np_nexlb.env\n",
        "install -m 644 /tmp/np_nexlb.service /etc/systemd/system/nexlb-stream.service && rm -f /tmp/np_nexlb.service\n",
        "printf 'net.core.somaxconn=65535\\nnet.core.rmem_max=16777216\\nnet.core.wmem_max=16777216\\nnet.ipv4.tcp_rmem=4096 87380 16777216\\n"
        "net.ipv4.tcp_wmem=4096 65536 16777216\\nfs.file-max=2097152\\n' > /etc/sysctl.d/90-nexlb.conf\n",
        "sysctl -p /etc/sysctl.d/90-nexlb.conf >/dev/null 2>&1 || true\n",
        "mkdir -p /root/.ssh && chmod 700 /root/.ssh && touch /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys\n",
        "grep -qF '", Pub, "' /root/.ssh/authorized_keys || echo '", Pub, "' >> /root/.ssh/authorized_keys\n",
        "if command -v ufw >/dev/null && ufw status | grep -q 'Status: active'; then ufw allow $H/tcp >/dev/null; ufw allow $S/tcp >/dev/null; echo UFW_OPENED; fi\n",
        "systemctl daemon-reload\nsystemctl enable nexlb-stream >/dev/null 2>&1\nsystemctl restart nexlb-stream\nsleep 2\n",
        ?GUARD_FN, "\nnp_guard\n",
        "systemctl is-active nexlb-stream\n"]).

install(Id, User, Pass, SshPort) -> job(Id, fun() -> install_run(Id, User, Pass, SshPort) end).

install_run(Id, User, Pass, SshPort) ->
    try do_install(Id, User, Pass, SshPort)
    catch C:E:St ->
        logger:error("install ~p ~p:~p ~p", [Id, C, E, St]),
        log(Id, io_lib:format("Installation failed: ~p", [E])),
        status(Id, <<"failed">>)
    end.

%% ---- one-line install command (a VM whose root password login is off, or no password at hand) ----
%% The command shown in the panel carries no secret: it adds the panel's public SSH key to root on the new server
%% (allowing root key login if it was turned off), then calls the main server back with a token valid 30 minutes.
%% The main server then runs the usual SSH install with its key and streams the log back into the terminal.
-define(JOIN_TTL, 1800).

join_new(Id) ->
    join_drop(Id),
    Tok = np_util:rand_str(32),
    Exp = erlang:system_time(second) + ?JOIN_TTL,
    H = crypto:hash(sha256, Tok),
    np_cache:lput({lb_join, H}, {Id, Exp}),
    np_cache:lput({lb_join_of, Id}, H),
    {join_command(Tok), Exp}.

join_drop(Id) ->
    case np_cache:lget({lb_join_of, Id}) of
        undefined -> ok;
        H -> np_cache:ldel({lb_join, H}), np_cache:ldel({lb_join_of, Id})
    end.

join_command(Tok) ->
    [#{<<"ip">> := Ip, <<"http_port">> := P}] = np_db:rows("SELECT ip, http_port FROM servers WHERE id = 1", []),
    Url = ["http://", Ip, ":", integer_to_binary(P), "/lb-join/", Tok],
    Pub = pubkey(),
    iolist_to_binary([
        "S=; [ \"$(id -u)\" = 0 ] || S=sudo; $S sh -c '",
        "mkdir -p /root/.ssh && chmod 700 /root/.ssh && touch /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys; ",
        "grep -qF \"", Pub, "\" /root/.ssh/authorized_keys || echo \"", Pub, "\" >> /root/.ssh/authorized_keys; ",
        "if sshd -T 2>/dev/null | grep -qi \"^permitrootlogin no\"; then mkdir -p /etc/ssh/sshd_config.d; ",
        "echo \"PermitRootLogin prohibit-password\" > /etc/ssh/sshd_config.d/00-nexpanel.conf; ",
        "systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true; fi; ",
        "if command -v curl >/dev/null; then curl -sSN -X POST ", Url, "; else wget -qO- --content-on-error --post-data= ", Url, "; fi'"]).

%% POST /lb-join/<token>: called by the command on the new server once its root accepts the panel key
join_http(Tok, Req) ->
    H = crypto:hash(sha256, Tok),
    Now = erlang:system_time(second),
    case {cowboy_req:method(Req), np_cache:lget({lb_join, H})} of
        {<<"POST">>, {Id, Exp}} when Exp > Now -> join_run(Id, Req);
        {<<"POST">>, {Id, _}} ->
            join_drop(Id),
            join_text(Req, 410, "This install command has expired: create a new one in the panel (Servers > Install > One-line command).");
        _ -> join_text(Req, 404, "Unknown install command: copy it again from the panel (Servers > Install > One-line command).")
    end.

join_text(Req, Code, Msg) -> cowboy_req:reply(Code, #{<<"content-type">> => <<"text/plain; charset=utf-8">>}, [Msg, "\n"], Req).

join_run(Id, Req0) ->
    case np_db:rows("SELECT ssh_port, name FROM servers WHERE id = $1", [Id]) of
        [#{<<"ssh_port">> := P, <<"name">> := N}] -> join_run(Id, P, N, Req0);
        _ -> join_drop(Id), join_text(Req0, 404, "This server was deleted from the panel: add it again.")
    end.

join_run(Id, P, N, Req0) ->
    Req = cowboy_req:stream_reply(200, #{<<"content-type">> => <<"text/plain; charset=utf-8">>, <<"cache-control">> => <<"no-store">>}, Req0),
    cowboy_req:stream_body(["NexPanel: the main server installs ", N, " now...\n"], nofin, Req),
    case job(Id, fun() -> np_db:q("UPDATE servers SET install_log = '' WHERE id = $1", [Id]), install_run(Id, <<"root">>, undefined, P) end) of
        ok -> status(Id, <<"installing">>), join_follow(Id, Req, 0, erlang:monotonic_time(second) + 420);
        {error, M} -> cowboy_req:stream_body([M, "\n"], fin, Req)
    end,
    Req.

%% the install log, streamed to the terminal as it grows, until the server is online, offline or failed
join_follow(Id, Req, Sent, End) ->
    timer:sleep(1000),
    [#{<<"install_log">> := L, <<"status">> := St}] = np_db:rows("SELECT install_log, status FROM servers WHERE id = $1", [Id]),
    From = min(Sent, byte_size(L)),
    New = binary:part(L, From, byte_size(L) - From),
    Late = erlang:monotonic_time(second) > End,
    case St =:= <<"installing">> andalso not Late of
        true ->
            New =/= <<>> andalso cowboy_req:stream_body(New, nofin, Req),
            join_follow(Id, Req, byte_size(L), End);
        false ->
            St =:= <<"online">> andalso join_drop(Id),
            cowboy_req:stream_body([New, "\n", join_end(St, Late)], fin, Req)
    end.

join_end(_, true) -> "Still installing: follow it in the panel (Servers > Installation log).\n";
join_end(<<"online">>, _) -> "Done: this server is online in the panel.\n";
join_end(<<"offline">>, _) -> "Installed, but no heartbeat yet: this server must reach the main server on its HTTP port, and its own ports must be open.\n";
join_end(_, _) -> "The installation failed: fix the error above, then run the same command again (it works for 30 minutes).\n".

%% why an install could not log in over SSH, with what to do (the root password, or the panel key of the command)
install_why(Ip, Port, Pass, Why) ->
    Addr = ["root@", Ip, ":", integer_to_binary(Port)],
    case {Pass, np_util:bin(Why)} of
        {undefined, <<"Unable to connect using the available authentication methods", _/binary>>} ->
            iolist_to_binary([Addr, " refuses the main server's SSH key: run the command shown in the panel on that server first ",
                              "(it adds the key). If you did, its SSH settings block root (AllowUsers, PermitRootLogin, a Match block): ",
                              "allow root key login, then run the command again"]);
        {_, <<"Unable to connect using the available authentication methods", _/binary>>} ->
            iolist_to_binary([Addr, " refused the password: wrong password, or password login is turned off on that server ",
                              "(Ubuntu cloud images do this). Use Install > One-line command instead: no password needed"]);
        _ -> ssh_why(Ip, Port, Why)
    end.

%% one SSH job (install / update / server tool) at a time per server: two clicks on Update used to upload
%% the engine twice into the same file at once, and the load balancer got a damaged engine
-define(BUSY, <<"Another operation is already running on this server: wait for it to finish">>).

locked(Id, Fun) ->
    case global:trans({{np_srv_job, Id}, self()}, Fun, [node()], 0) of
        aborted -> log(Id, ?BUSY), {error, ?BUSY};
        R -> R
    end.

%% runs Fun in the background; ok once it holds the lock, {error, busy message} when another job runs
job(Id, Fun) ->
    Self = self(), Ref = make_ref(),
    spawn(fun() ->
        case locked(Id, fun() -> Self ! {Ref, ok}, Fun() end) of
            {error, ?BUSY} = E -> Self ! {Ref, E};
            _ -> ok
        end
    end),
    receive {Ref, R} -> R after 5000 -> ok end.

%% upload the engine under a unique name, with its SHA-256 checked on the server before anything is installed
put_engine(Conn, Bin) ->
    Tmp = "/tmp/np_nexstream." ++ binary_to_list(np_util:rand_str(12)),
    ok = put(Conn, Tmp, Bin),
    {Tmp, binary_to_list(binary:encode_hex(crypto:hash(sha256, Bin), lowercase))}.

do_install(Id, User, Pass, SshPort) ->
    [#{<<"ip">> := Ip, <<"http_port">> := Port, <<"https_port">> := Tls, <<"api_key">> := Key, <<"role">> := Role}] =
        np_db:rows("SELECT ip, http_port, https_port, api_key, role FROM servers WHERE id = $1", [Id]),
    status(Id, <<"installing">>),
    log(Id, ["Connecting to ", Ip, ":", integer_to_binary(SshPort), " as ", User, "..."]),
    case connect(Id, Ip, SshPort, User, Pass) of
        {error, Why} ->
            log(Id, ["SSH connection failed: ", install_why(Ip, SshPort, Pass, Why)]),
            status(Id, <<"failed">>);
        {ok, Conn} ->
            try
                {_, Info} = run(Conn, "uname -m; . /etc/os-release 2>/dev/null; echo \"$PRETTY_NAME\"; nproc; free -g | awk '/Mem:/{print $2\" GB RAM\"}'", 20000),
                log(Id, ["Connected. System: ", binary:replace(string:trim(Info), <<"\n">>, <<" | ">>, [global])]),
                binary:match(Info, <<"x86_64">>) =:= nomatch andalso throw(<<"Only x86_64 servers are supported">>),
                {ok, Bin} = file:read_file("/opt/nexpanel/bin/nexstream"),
                log(Id, "Uploading streaming engine..."),
                {Tmp, Sum} = put_engine(Conn, Bin),
                ok = put(Conn, "/tmp/np_nexlb.env", lb_env(Id, Key, Port, Tls, Role)),
                ok = put(Conn, "/tmp/np_nexlb.service", unit()),
                ok = put(Conn, "/tmp/np_nexlb_guard.service", guard_unit()),
                gpu_push(Id, Conn),
                log(Id, "Installing service, tuning network and adding the panel key..."),
                case run(Conn, binary_to_list(script(Port, Tls, Tmp, Sum)), 120000) of
                    {0, Out} ->
                        {H, S} = lb_ports(Id, Port, Tls, Out),
                        binary:match(Out, <<"UFW_OPENED">>) =/= nomatch andalso log(Id, ["Firewall: ports ", integer_to_binary(H), " and ", integer_to_binary(S), " opened"]),
                        (Role =:= <<"lb">> orelse Role =:= <<"proxy">>) andalso link_activate(Id, link_prepare(Id, Conn)),
                        log(Id, "Service started. Waiting for the first heartbeat (up to 3 minutes)..."),
                        wait_online(Id, Conn, 90);
                    {St, Out} ->
                        Msg = case Out of
                                  <<"NOT_ROOT", _/binary>> -> <<"The SSH user must be root">>;
                                  <<"NO_SYSTEMD", _/binary>> -> <<"systemd is required">>;
                                  <<"BAD_UPLOAD", _/binary>> -> <<"The streaming engine arrived damaged (checksum mismatch): nothing was installed, try again">>;
                                  _ -> string:trim(Out)
                              end,
                        log(Id, ["Install script failed (", np_util:bin(St), "): ", Msg]),
                        status(Id, <<"failed">>)
                end
            catch throw:M ->
                log(Id, ["Installation stopped: ", M]),
                status(Id, <<"failed">>)
            after
                ssh:close(Conn)
            end
    end.

%% up to 3 minutes: the engine sends its first heartbeat after its interval, once its link to the main server is up
%% (a late heartbeat still turns the server online by itself, np_lines)
wait_online(Id, Conn, 0) ->
    log(Id, ["No heartbeat received after 3 minutes. ", lb_diagnose(Conn)]),
    status(Id, <<"offline">>);
wait_online(Id, Conn, N) ->
    case node_stats(Id) of
        undefined -> timer:sleep(2000), wait_online(Id, Conn, N - 1);
        _ -> log(Id, "Server is online."), status(Id, <<"online">>)
    end.

%% why a new server stays silent, tested from that server itself over the install's SSH session
lb_diagnose(Conn) ->
    Cmd = "U=$(sed -n 's/^NP_PANEL_URL=//p' /etc/nexlb.env); echo \"URL=$U\"; "
          "echo \"CODE=$(curl -s -o /dev/null -m 8 -w '%{http_code}' \"$U/api/info\" 2>/dev/null)\"; "
          "echo \"ACTIVE=$(systemctl is-active nexlb-stream 2>/dev/null)\"; "
          "echo LOG; journalctl -u nexlb-stream -n 4 --no-pager -o cat 2>/dev/null | cut -c1-200",
    try run(Conn, Cmd, 30000) of
        {_, Out} -> lb_why(Out)
    catch _:_ -> <<"Check that the server can reach the main server on its HTTP port and that its own ports are open.">>
    end.

lb_why(Out) ->
    Get = fun(K) ->
              case re:run(Out, ["^", K, "=(.*)$"], [multiline, {capture, all_but_first, binary}]) of
                  {match, [V]} -> string:trim(V);
                  _ -> <<>>
              end
          end,
    Url = Get("URL"), Code = Get("CODE"), Active = Get("ACTIVE"),
    Log = case binary:split(Out, <<"LOG\n">>) of [_, L] -> string:trim(L); _ -> <<>> end,
    Why = if
              Active =/= <<"active">> ->
                  ["The engine is not running on this server (", Active, "): see its log below, then Reinstall."];
              Code =:= <<"000">>; Code =:= <<>> ->
                  ["This server cannot reach the main server at ", Url, ": allow this server on that port in the main server's "
                   "firewall / provider security group, or fix the main server's IP and HTTP port in Servers > Edit server "
                   "(Main server), then Reinstall."];
              true ->
                  ["This server reaches the main server at ", Url, " (HTTP ", Code, ") but the engine has not reported yet: "
                   "it turns online by itself if it does in the next minutes, otherwise see its log below."]
          end,
    iolist_to_binary([Why, case Log of <<>> -> []; _ -> ["\nEngine log:\n", Log] end]).

update(Id) -> job(Id, fun() -> do_update(Id) end).

%% Server tools on a load balancer / proxy (panel key over SSH); the reboot is delayed so the SSH session ends first
action(Id, Act) -> job(Id, fun() -> action_sync(Id, Act) end).

action_sync(Id, Act) ->
    [#{<<"ip">> := Ip, <<"ssh_port">> := P}] = np_db:rows("SELECT ip, ssh_port FROM servers WHERE id = $1", [Id]),
    {Msg, Cmd, Done} = case Act of
                           <<"restart_services">> -> {"Restarting services...", "systemctl restart nexlb-stream && sleep 2 && systemctl is-active nexlb-stream",
                                                      "Services restarted"};
                           <<"reboot">> -> {"Rebooting the server...", "systemd-run --on-active=3 /bin/systemctl reboot >/dev/null 2>&1 || "
                                                                     "(nohup sh -c 'sleep 3; systemctl reboot' >/dev/null 2>&1 &)",
                                            "Reboot started: the server is back in about a minute"}
                       end,
    log(Id, Msg),
    R = case connect(Id, Ip, P, <<"root">>, undefined) of
            {ok, Conn} -> try run(Conn, Cmd, 60000) catch _:E -> {error, E} after ssh:close(Conn) end;
            {error, Why} -> {error, ssh_why(Ip, P, Why)}
        end,
    log(Id, case R of
                {0, _} -> Done;
                {error, W} -> ["Failed, SSH: ", np_util:bin(W)];
                {St, Out} -> ["Failed (", np_util:bin(St), "): ", string:trim(Out)]
            end).

%% Server tools on the main server: the root helper (nexpanel-action.path) does it, like the updater
-define(ACT_DIR, "/var/lib/nexpanel/action").
-define(ACT_STATUS, "/var/lib/nexpanel-action").

main_action(Act) ->
    case filelib:is_dir(?ACT_DIR) of
        false -> {error, <<"Install NexPanel 1.2.86 or newer on the main server first (Updates page): it adds this tool">>};
        true ->
            Tmp = ?ACT_DIR ++ "/request.tmp",
            ok = file:write_file(Tmp, [integer_to_binary(erlang:system_time(second)), " ", Act, "\n"]),
            ok = file:rename(Tmp, ?ACT_DIR ++ "/request"),
            log(1, ["Server tool requested: ", Act]),
            ok
    end.

main_action_status() ->
    St = case file:read_file(?ACT_STATUS ++ "/status") of {ok, B} -> try json:decode(B) catch _:_ -> null end; _ -> null end,
    Log = case file:read_file(?ACT_STATUS ++ "/log") of {ok, L} -> binary:part(L, max(0, byte_size(L) - 20000), min(byte_size(L), 20000)); _ -> <<>> end,
    #{<<"status">> => St, <<"log">> => Log, <<"pending">> => filelib:is_regular(?ACT_DIR ++ "/request")}.

%% push the current engine binary using the panel key
update_sync(Id) -> locked(Id, fun() -> do_update(Id) end).

do_update(Id) ->
    [#{<<"ip">> := Ip, <<"ssh_port">> := P, <<"role">> := Role}] = np_db:rows("SELECT ip, ssh_port, role FROM servers WHERE id = $1", [Id]),
    log(Id, "Updating streaming engine..."),
    R = case connect(Id, Ip, P, <<"root">>, undefined) of
            {ok, Conn} ->
                try
                    Link = case Role of <<"lb">> -> link_prepare(Id, Conn); <<"proxy">> -> link_prepare(Id, Conn); _ -> undefined end,
                    {ok, Bin} = file:read_file("/opt/nexpanel/bin/nexstream"),
                    {Tmp, Sum} = put_engine(Conn, Bin),
                    ok = put(Conn, "/tmp/np_nexlb.service", unit()),
                    ok = put(Conn, "/tmp/np_nexlb_guard.service", guard_unit()),
                    gpu_push(Id, Conn),
                    case run(Conn, update_cmd(Tmp, Sum), 180000) of
                        {0, Out0} ->
                            O = iolist_to_binary(Out0),
                            link_activate(Id, Link),
                            case {binary:match(O, <<"NP_SEAMLESS">>), binary:match(O, <<"NP_SAME">>)} of
                                {_, {_, _}} -> {ok, same};
                                {nomatch, _} -> ok;
                                _ -> {ok, seamless}
                            end;
                        {7, _} -> {error, <<"the new engine did not take over: the previous one keeps serving every viewer">>};
                        {8, _} -> {error, <<"the engine file arrived damaged (checksum mismatch): nothing was changed, try again">>};
                        {9, _} -> {error, <<"the new engine did not start: the previous engine was put back and restarted">>};
                        {St, Out} -> {error, iolist_to_binary(["install failed (", np_util:bin(St), "): ", string:trim(Out)])}
                    end
                catch throw:M -> {error, np_util:bin(M)};
                      _:E -> {error, np_util:bin(E)}
                after ssh:close(Conn)
                end;
            {error, Why} -> {error, <<"SSH: ", (ssh_why(Ip, P, Why))/binary>>}
        end,
    log(Id, case R of ok -> "Update done"; {ok, seamless} -> "Update done without cutting viewers";
                     {ok, same} -> "Same streaming engine as the main server: nothing changed, nothing restarted"; {error, M2} -> ["Update failed, ", M2] end),
    R.

%% GPU transcoder (beta): a server with a GPU device also gets nexstream-gpu (before its engine starts, which tests it),
%% a server without one does not keep it; never stops an install or update
-define(GPU_BIN, "/opt/nexlb/bin/nexstream-gpu").
gpu_push(Id, Conn) ->
    try
        {_, Dev} = run(Conn, "ls /dev/nvidia0 /dev/dri/renderD* 2>/dev/null | head -1", 20000),
        case {string:trim(Dev), file:read_file("/opt/nexpanel/bin/nexstream-gpu")} of
            {<<>>, _} -> run(Conn, "rm -f " ?GPU_BIN, 20000);
            {_, {ok, B}} ->
                {Tmp, Sum} = put_engine(Conn, B),
                {0, Out} = run(Conn, "if echo '" ++ Sum ++ "  " ++ Tmp ++ "' | sha256sum -c --status; then install -D -m 755 " ++ Tmp ++ " " ?GPU_BIN ".new && "
                                     "mv -f " ?GPU_BIN ".new " ?GPU_BIN " && echo NP_GPU_OK; fi; rm -f " ++ Tmp ++ "; "
                                     "for g in render video; do getent group $g >/dev/null 2>&1 && usermod -aG $g nexlb 2>/dev/null; done; true", 60000),
                case binary:match(iolist_to_binary(Out), <<"NP_GPU_OK">>) of
                    nomatch -> log(Id, "GPU found, but the GPU transcoder arrived damaged: transcodes use the CPU");
                    _ -> log(Id, "GPU found: GPU transcoder installed (used once the engine's own test passes)")
                end;
            _ -> ok
        end
    catch _:_ -> log(Id, "GPU found, but the GPU transcoder could not be installed: transcodes use the CPU")
    end.

%% the running engine hands its viewers to the new binary when it can (marker = its MainPID), else a restart;
%% a failed handover puts the previous binary back (the previous engine kept serving); after a plain restart the
%% engine must be running and listening within 30 s, else the previous binary is put back
update_cmd(Tmp, Sum) ->
    "set -e; " ?GUARD_FN "U=/etc/systemd/system/nexlb-stream.service; B=/opt/nexlb/bin/nexstream; T=" ++ Tmp ++ "; "
    "np_up() { for i in $(seq 1 30); do sleep 1; systemctl is-active -q nexlb-stream && ss -Hltn 'sport = :" ++ lb_ctrl_port() ++ "' | grep -q . && return 0; done; return 1; }; "
    "echo '" ++ Sum ++ "  '$T | sha256sum -c --status || { rm -f $T; echo NP_BAD_UPLOAD; exit 8; }; "
    "if cmp -s $T $B && cmp -s /tmp/np_nexlb.service $U && systemctl is-active -q nexlb-stream; then rm -f $T /tmp/np_nexlb.service; np_guard; echo NP_SAME; exit 0; fi; "
    "install -m 755 $T $B.new && rm -f $T; "
    "if ! cmp -s /tmp/np_nexlb.service $U; then install -m 644 /tmp/np_nexlb.service $U; systemctl daemon-reload; fi; rm -f /tmp/np_nexlb.service; "
    "MP=$(systemctl show -p MainPID --value nexlb-stream); "
    "if systemctl is-active -q nexlb-stream && [ \"$MP\" != 0 ] && [ \"$(cat /run/nexlb-stream/handover.pid 2>/dev/null)\" = \"$MP\" ]; then "
    "cp -p $B $B.prev; mv -f $B.new $B; systemctl reload nexlb-stream; "
    "for i in $(seq 1 90); do sleep 1; N=$(systemctl show -p MainPID --value nexlb-stream); "
    "if [ \"$N\" != \"$MP\" ] && [ \"$N\" != 0 ] && [ \"$(cat /run/nexlb-stream/handover.pid 2>/dev/null)\" = \"$N\" ]; then "
    "sleep 5; if systemctl is-active -q nexlb-stream; then np_guard; echo NP_SEAMLESS; exit 0; fi; fi; done; "
    "cp -p $B.prev $B.new && mv -f $B.new $B; echo NP_HANDOVER_FAILED; exit 7; "
    "else if [ -f $B ]; then cp -p $B $B.prev; fi; mv -f $B.new $B; systemctl restart nexlb-stream; "
    "if np_up; then np_guard; echo NP_RESTARTED; else "
    "if [ -f $B.prev ]; then cp -p $B.prev $B.new && mv -f $B.new $B; systemctl restart nexlb-stream; fi; echo NP_START_FAILED; exit 9; fi; fi".

lb_ctrl_port() -> lists:last(string:split(?LB_CTRL, ":", trailing)).

%% ---- Backups > Keep a copy on every server: the panel backups sent to each other server (root only), so a backup is
%% not lost with the main server. Old copies are removed there like here (Keep days), only after the new ones are sent:
%% a server keeps its last copies while the main server is down. Never touches the engine or its files. ----
-define(BK_DIR, "/var/backups/nexpanel").
-define(BK_MARGIN, 2147483648).

backup_servers() -> np_db:rows("SELECT id, name, ip, ssh_port FROM servers WHERE id <> 1 AND enabled ORDER BY id", []).

%% Files = [{Name, Path, Size, Mtime}] newest first -> #{ok, error, copies, sent, free_gb}
backup_copy(#{<<"id">> := Id, <<"ip">> := Ip, <<"ssh_port">> := P} = S, Files, Keep) ->
    case connect(Id, Ip, P, <<"root">>, undefined) of
        {error, Why} -> bk_res(false, <<"SSH: ", (ssh_why(Ip, P, Why))/binary>>, [], 0, null);
        {ok, Conn} ->
            try bk_sync(Conn, S, Files, Keep)
            catch throw:M -> bk_res(false, np_util:bin(M), [], 0, null);
                  _:E -> bk_res(false, np_util:bin(E), [], 0, null)
            after ssh:close(Conn)
            end
    end.

bk_res(Ok, Err, Copies, Sent, Free) ->
    #{<<"ok">> => Ok, <<"error">> => Err, <<"copies">> => Copies, <<"sent">> => Sent, <<"free_gb">> => Free}.

%% old copies are removed only once the newest backup is there
bk_sync(Conn, S, Files, Keep) ->
    {Have, Free} = bk_list(Conn, ""),
    {Sent, Err} = bk_send_all([F || F = {N, _, _, _} <- Files, not lists:member(list_to_binary(N), Have)], Conn, S, Free, []),
    Newest = Files =:= [] orelse lists:member(list_to_binary(element(1, hd(Files))), Have ++ Sent),
    Prune = case Newest of
                true -> ["find . -maxdepth 1 -type f -name 'nexpanel-*.dump' -mmin +", integer_to_list(Keep * 1440), " -delete; "];
                false -> ""
            end,
    {Left, Free2} = bk_list(Conn, Prune),
    bk_res(Err =:= <<>>, Err, Left, length(Sent), round(Free2 / 1048576 * 10) / 10).

%% the copies there (newest first) and its free space in KB; a copy cut off before (.part) is removed
bk_list(Conn, Before) ->
    Cmd = lists:flatten(["umask 077; mkdir -p " ?BK_DIR " && chmod 700 " ?BK_DIR " && cd " ?BK_DIR " && rm -f .*.part && ", Before,
                         "ls -1; df -Pk . | awk 'NR==2{print \"FREE \" $4}'"]),
    case run(Conn, Cmd, 60000) of
        {0, Out} ->
            Ls = binary:split(Out, <<"\n">>, [global, trim_all]),
            Free = hd([binary_to_integer(K) || <<"FREE ", K/binary>> <- Ls] ++ [0]),
            {lists:reverse(lists:sort([L || L <- Ls, re:run(L, "^nexpanel-[0-9]{8}-[0-9]{6}(-mod-[a-z][a-z0-9_]{1,39})?\\.dump$") =/= nomatch])), Free};
        {St, Out} -> throw(iolist_to_binary(["cannot use " ?BK_DIR " (", np_util:bin(St), "): ", string:trim(Out)]))
    end.

%% -> {names sent, <<>> | what went wrong}; a backup damaged twice is left for next time, the others still go
bk_send_all(Fs, Conn, S, FreeKb, Acc) -> bk_send_all(Fs, Conn, S, FreeKb, Acc, <<>>).

bk_send_all([], _, _, _, Acc, Err) -> {Acc, Err};
bk_send_all([{Name, _, Size, _} | _], _, _, FreeKb, Acc, _) when FreeKb * 1024 < Size + ?BK_MARGIN ->
    {Acc, iolist_to_binary(["not enough disk space for ", Name, " (", io_lib:format("~.1f", [FreeKb / 1048576]), " GB free, 2 GB are always left free)"])};
bk_send_all([{Name, Path, Size, Mtime} | T], Conn, S, FreeKb, Acc, Err) ->
    try bk_put(Conn, S, Name, Path, Mtime, 2) of
        ok -> bk_send_all(T, Conn, S, FreeKb - Size div 1024, [list_to_binary(Name) | Acc], Err)
    catch throw:{damaged, M} -> bk_send_all(T, Conn, S, FreeKb, Acc, case Err of <<>> -> M; _ -> Err end);
          throw:E -> {Acc, np_util:bin(E)};
          _:E -> {Acc, np_util:bin(E)}
    end.

%% sent with the ssh command (the panel's own SSH client lost data now and then on a distant server), its SHA-256
%% checked there, then given the time it was made here (Keep days counts from it); a damaged copy is sent once more
bk_put(Conn, S, Name, Path, Mtime, Tries) ->
    Part = "." ++ Name ++ ".part",
    bk_ssh_cat(S, Part, Path),
    case run(Conn, "cd " ?BK_DIR " && if echo '" ++ file_sha(Path) ++ "  " ++ Part ++ "' | sha256sum -c --status; then touch -d @" ++
                   integer_to_list(Mtime) ++ " " ++ Part ++ " && mv -f " ++ Part ++ " " ++ Name ++ "; else rm -f " ++ Part ++ "; exit 8; fi", 300000) of
        {0, _} -> ok;
        {8, _} when Tries > 1 -> bk_put(Conn, S, Name, Path, Mtime, Tries - 1);
        {8, _} -> throw({damaged, iolist_to_binary([Name, " arrived damaged twice (checksum mismatch): it is sent again next time"])});
        {St, Out} -> throw(iolist_to_binary(["saving ", Name, " failed (", np_util:bin(St), "): ", string:trim(Out)]))
    end.

bk_ssh_cat(#{<<"ip">> := Ip, <<"ssh_port">> := P}, Part, Path) ->
    Ssh = case os:find_executable("ssh") of
              false -> throw(<<"the ssh command is missing on the main server: apt install openssh-client">>);
              X -> X
          end,
    Args = [Ssh, "-i", ?KEYDIR ++ "/id_ed25519", "-p", integer_to_list(P), "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes",
            "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-o", "LogLevel=ERROR", "-o", "ConnectTimeout=15",
            "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=8", "root@" ++ binary_to_list(Ip), "umask 077; cat > " ?BK_DIR "/" ++ Part],
    Port = open_port({spawn_executable, "/bin/sh"}, [{args, ["-c", "exec \"$@\" < \"$NP_BK_FILE\"", "sh" | Args]}, {env, [{"NP_BK_FILE", Path}]},
                                                    exit_status, stderr_to_stdout, binary]),
    case bk_port_out(Port, <<>>) of
        {0, _} -> ok;
        {St, Out} -> throw(iolist_to_binary(["sending ", Part, " failed (ssh ", integer_to_binary(St), "): ", string:trim(binary:part(Out, 0, min(300, byte_size(Out))))]))
    end.

%% no time limit: a slow link keeps going, a dead one ends ssh in 2 min (ServerAlive)
bk_port_out(Port, Acc) ->
    receive
        {Port, {data, D}} -> bk_port_out(Port, <<Acc/binary, D/binary>>);
        {Port, {exit_status, St}} -> {St, Acc}
    end.

file_sha(Path) ->
    {ok, F} = file:open(Path, [read, raw, binary]),
    try binary_to_list(binary:encode_hex(sha_loop(F, crypto:hash_init(sha256)), lowercase)) after file:close(F) end.

sha_loop(F, H) ->
    case file:read(F, 4194304) of
        {ok, D} -> sha_loop(F, crypto:hash_update(H, D));
        eof -> crypto:hash_final(H)
    end.


%% ---- encrypted link (np_link): the load balancer gets the main server's fingerprint and keeps its own certificate
%% (made here once, then kept on every update); -> its fingerprint, or undefined (the link stays as it was) ----
-define(LINK_DIR, "/var/lib/nexlb/link").

link_prepare(Id, Conn) ->
    try
        {0, Have} = run(Conn, "id nexlb >/dev/null 2>&1 || exit 3; install -d -m 700 -o nexlb -g nexlb " ?LINK_DIR "; "
                              "if [ -s " ?LINK_DIR "/cert.pem ] && [ -s " ?LINK_DIR "/key.pem ]; then cat " ?LINK_DIR "/cert.pem; fi", 20000),
        Fp = case string:trim(Have) of
                 <<>> ->
                     {CP, KP, F} = np_link:new_pair(),
                     ok = put(Conn, ?LINK_DIR "/key.pem.new", KP),
                     ok = put(Conn, ?LINK_DIR "/cert.pem.new", CP),
                     F;
                 Pem -> np_link:pem_fp(Pem)
             end,
        ok = put(Conn, ?LINK_DIR "/main.pin.new", np_link:main_fp()),
        {0, _} = run(Conn, "cd " ?LINK_DIR " && for f in key.pem cert.pem main.pin; do [ -f $f.new ] || continue; chown nexlb:nexlb $f.new; "
                           "chmod 600 $f.new; mv -f $f.new $f; done", 20000),
        Fp
    catch _:E ->
        log(Id, ["Encrypted link not set up (", np_util:bin(E), "): the panel keeps the previous link"]),
        undefined
    end.

link_activate(_, undefined) -> ok;
link_activate(Id, Fp) ->
    np_db:q("UPDATE servers SET link_since = CASE WHEN link_fp = $2 THEN link_since ELSE extract(epoch FROM now())::bigint END, link_fp = $2 WHERE id = $1",
            [Id, Fp]),
    invalidate(),
    %% once the new certificate is pinned, every engine takes it (a relay from this server then needs the link)
    _ = timer:apply_after((np_link:pin_delay() + 5) * 1000, np_admin, ctrl_all, ["/reload_settings", #{}]),
    log(Id, "Encrypted link with the main server: on").

%% after a port change in Edit server: open the new ports (extra ones too) in the server's firewall (ufw, when active), over the panel key
open_ports(Id) ->
    spawn(fun() ->
        case np_db:rows("SELECT ip, ssh_port, http_port, https_port, extra_http_ports, extra_https_ports FROM servers WHERE id = $1 AND role IN ('lb', 'proxy')", [Id]) of
            [#{<<"ip">> := Ip, <<"ssh_port">> := Ssh, <<"http_port">> := H, <<"https_port">> := S, <<"extra_http_ports">> := XH, <<"extra_https_ports">> := XS}] ->
                Ps = [integer_to_binary(P) || P <- [H, S | XH ++ XS]],
                case connect(Id, Ip, Ssh, <<"root">>, undefined) of
                    {ok, Conn} ->
                        {_, Out} = run(Conn, binary_to_list(iolist_to_binary(["if command -v ufw >/dev/null && ufw status | grep -q 'Status: active'; then ",
                                       [["ufw allow ", P, "/tcp >/dev/null; "] || P <- Ps], "echo UFW_OPENED; fi"])), 30000),
                        ssh:close(Conn),
                        binary:match(Out, <<"UFW_OPENED">>) =/= nomatch andalso
                            log(Id, ["Firewall: ports ", lists:join(", ", Ps), " opened"]);
                    {error, Why} -> log(Id, ["Firewall not updated (SSH: ", ssh_why(Ip, Ssh, Why), ")"])
                end;
            _ -> ok
        end
    end),
    ok.

uninstall(Id, Force) ->
    case np_db:rows("SELECT ip, ssh_port FROM servers WHERE id = $1 AND role IN ('lb', 'proxy')", [Id]) of
        [] -> {error, <<"Server not found">>};
        [#{<<"ip">> := Ip, <<"ssh_port">> := P}] -> uninstall(Id, Ip, P, Force)
    end.

uninstall(Id, Ip, P, Force) ->
    Pub = pubkey(),
    Res = Force orelse case connect(Id, Ip, P, <<"root">>, undefined) of
              {ok, Conn} ->
                  R = run(Conn, binary_to_list(iolist_to_binary([
                      "systemctl disable --now nexlb-sshguard nexlb-stream >/dev/null 2>&1; nft delete table inet nexpanel_guard >/dev/null 2>&1; "
                      "rm -f /etc/systemd/system/nexlb-stream.service /etc/systemd/system/nexlb-sshguard.service /etc/nexlb.env /etc/sysctl.d/90-nexlb.conf; "
                      "rm -rf /opt/nexlb; userdel nexlb >/dev/null 2>&1; systemctl daemon-reload; "
                      "grep -vF '", Pub, "' /root/.ssh/authorized_keys > /root/.ssh/ak.tmp; cat /root/.ssh/ak.tmp > /root/.ssh/authorized_keys; rm -f /root/.ssh/ak.tmp; echo REMOVED"])), 60000),
                  ssh:close(Conn),
                  case R of {_, Out} -> binary:match(Out, <<"REMOVED">>) =/= nomatch end;
              _ -> false
          end,
    case Res orelse Force of
        true -> np_db:q("DELETE FROM servers WHERE id = $1 AND role IN ('lb', 'proxy')", [Id]), invalidate(), ok;
        false -> {error, <<"Could not reach the server over SSH to uninstall it. Use force delete to remove it from the panel only.">>}
    end.

%% ---- SSL for the main domain (Let's Encrypt, webroot served by the existing port-80 web server) ----
ssl_issue(Domain, Test, UseInPlaylists) ->
    [#{<<"ip">> := Ip}] = np_db:rows("SELECT ip FROM servers WHERE id = 1", []),
    Ok = re:run(Domain, "^([a-zA-Z0-9-]{1,63}\\.)+[a-zA-Z]{2,63}$") =/= nomatch,
    Resolves = case inet:getaddrs(binary_to_list(Domain), inet) of
                   {ok, As} -> lists:member(binary_to_list(Ip), [inet:ntoa(A) || A <- As]);
                   _ -> false
               end,
    %% a proxied domain (Cloudflare orange cloud...) does not resolve to this server but still reaches it on port 80
    Via = case Ok andalso not Resolves of true -> np_domains:probe(<<"http://", Domain/binary>>); false -> direct end,
    if
        not Ok -> {error, <<"Invalid domain name">>};
        Via =:= none -> {error, <<"This domain does not reach this server yet. Create an A record to ", Ip/binary,
                                  " (or a proxied record, e.g. Cloudflare, that forwards port 80 to it) and wait a few minutes.">>};
        true ->
            %% behind Cloudflare the viewers' real address is in CF-Connecting-IP (trusted from Cloudflare's ranges only)
            Via =:= cloudflare andalso cloudflare_on(),
            %% a test never touches an active certificate (its domain and status stay)
            np_db:q("UPDATE servers SET domain = $1, ssl_status = $2 WHERE id = 1 AND NOT ($3 AND ssl_status = 'active')",
                    [Domain, case Test of true -> <<"testing">>; false -> <<"issuing">> end, Test]),
            spawn(fun() -> run_cert(Domain, Test, UseInPlaylists) end),
            ok
    end.

cloudflare_on() ->
    np_db:q("INSERT INTO settings(key, value) VALUES ('cloudflare', 'true') ON CONFLICT (key) DO UPDATE SET value = 'true'", []),
    np_cache:ldel(settings),
    np_cache:bump().

run_cert(Domain, Test, UseInPlaylists) ->
    Args = ["-n", "/usr/local/sbin/np-cert.sh", "issue", binary_to_list(Domain)] ++ case Test of true -> ["test"]; false -> [] end,
    P = open_port({spawn_executable, "/usr/bin/sudo"}, [{args, Args}, exit_status, stderr_to_stdout, binary]),
    {Code, Out} = port_out(P, <<>>),
    Last = lists:last([<<>> | [L || L <- binary:split(string:trim(Out), <<"\n">>, [global]), L =/= <<>>]]),
    case {Code, Test} of
        {0, true} -> np_db:q("UPDATE servers SET ssl_status = 'Validation OK - ready to issue' WHERE id = 1 AND ssl_status <> 'active'", []);
        {0, false} ->
            Exp = case re:run(Out, "EXPIRES=(.+)", [{capture, all_but_first, binary}]) of {match, [E]} -> string:trim(E); _ -> <<>> end,
            np_db:q("UPDATE servers SET ssl_status = 'active', ssl_expires = NULLIF($1, '')::timestamptz WHERE id = 1", [Exp]),
            _ = UseInPlaylists andalso np_domains:make_first(Domain),
            np_cache:ldel(settings), np_cache:bump();
        _ -> np_db:q("UPDATE servers SET ssl_status = $1 WHERE id = 1 AND NOT ($2 AND ssl_status = 'active')",
                     [<<"failed: ", (binary:part(Last, 0, min(300, byte_size(Last))))/binary>>, Test])
    end.

port_out(P, Acc) ->
    receive
        {P, {data, D}} -> port_out(P, <<Acc/binary, D/binary>>);
        {P, {exit_status, C}} -> {C, Acc}
    after 240000 -> catch port_close(P), {timeout, Acc}
    end.

%% Edit server > Panel ports (GitHub #15): the admin & reseller panel answers only on these ports of the main server, its
%% other ports serve the viewers. While none of them is open, every port does (the panel never locks its admins out)
panel_port_ok(Req) ->
    case {cowboy_req:header(<<"x-np-port">>, Req), cowboy_req:header(<<"x-np-from">>, Req, <<"1">>)} of
        {P, <<"1">>} when is_binary(P) ->
            case [Ps || #{<<"id">> := 1, <<"panel_ports">> := Ps} <- servers()] of
                [[_ | _] = Ps] -> lists:member(np_util:int(P, 0), Ps) orelse not lists:any(fun(X) -> lists:member(X, listening(1)) end, Ps);
                _ -> true
            end;
        _ -> true
    end.

%% ports a server's engine really has open (main and extra ones)
listening(I) ->
    case node_stats(I) of
        #{<<"ports">> := M} when is_map(M) ->
            [X || K <- [<<"http">>, <<"https">>], X <- [maps:get(K, M, 0)], is_integer(X), X > 0]
            ++ [X || K <- [<<"extra_http">>, <<"extra_https">>], L <- [maps:get(K, M, [])], is_list(L), X <- L, is_integer(X)];
        _ -> []
    end.
