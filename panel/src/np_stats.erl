-module(np_stats).
-behaviour(gen_server).
-export([start_link/0, dashboard/0, streams/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    self() ! tick,
    {ok, #{cpu => undefined, net => undefined, hist => []}}.

handle_info(tick, S) ->
    erlang:send_after(2000, self(), tick),
    {Cpu, CpuS} = cpu(maps:get(cpu, S)),
    {NetIn, NetOut, NetS} = net(maps:get(net, S)),
    Go = case np_util:ctrl("/stats", undefined) of
             {ok, B} -> try json:decode(B) catch _:_ -> #{} end;
             _ -> #{}
         end,
    Conns = np_live:total(),
    _ = np_live:redis() orelse (np_kvpg:cleanup() =:= ok andalso np_cache:purge() =:= ok),
    {MemT, MemU} = mem(),
    Sys = #{<<"cpu">> => Cpu, <<"mem_total">> => MemT, <<"mem_used">> => MemU, <<"net_in_mbps">> => NetIn, <<"net_out_mbps">> => NetOut,
            <<"load">> => load(), <<"cores">> => erlang:system_info(logical_processors_available),
            <<"engine_up">> => map_size(Go) > 0, <<"engine_out_mbps">> => maps:get(<<"out_mbps">>, Go, 0),
            <<"connections">> => Conns},
    %% bandwidth of every server: this one + the load balancers' heartbeats
    {AllIn, AllOut} = lists:foldl(fun(#{<<"id">> := I, <<"role">> := <<"lb">>}, {Ai, Ao}) ->
                                          case np_cluster:node_stats(I) of
                                              #{} = M -> {Ai + num(maps:get(<<"net_in_mbps">>, M, 0)), Ao + num(maps:get(<<"net_out_mbps">>, M, 0))};
                                              _ -> {Ai, Ao}
                                          end;
                                     (_, Acc) -> Acc
                                  end, {num(NetIn), num(NetOut)}, np_cluster:servers()),
    np_cache:lput(np_sys, Sys#{<<"all_in_mbps">> => AllIn, <<"all_out_mbps">> => AllOut}),
    np_cache:lput(np_go, merge_nodes(maps:get(<<"streams">>, Go, #{}))),
    Hist = lists:sublist([#{<<"t">> => np_util:now(), <<"out">> => NetOut, <<"in">> => NetIn, <<"all_out">> => AllOut, <<"all_in">> => AllIn, <<"conns">> => Conns, <<"cpu">> => Cpu} | maps:get(hist, S)], 150),
    np_cache:lput(np_hist, lists:reverse(Hist)),
    {noreply, S#{cpu := CpuS, net := NetS, hist := Hist}};
handle_info(_, S) -> {noreply, S}.

num(V) when is_number(V) -> V;
num(_) -> 0.

handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.

cpu(Prev) ->
    {ok, B} = file:read_file("/proc/stat"),
    [L | _] = binary:split(B, <<"\n">>),
    All = [binary_to_integer(X) || X <- tl(binary:split(L, <<" ">>, [global, trim_all]))],
    Total = lists:sum(All),
    Idle = lists:nth(4, All) + lists:nth(5, All),
    Pct = case Prev of
              {T0, I0} when Total > T0 -> round(1000 * (1 - (Idle - I0) / (Total - T0))) / 10;
              _ -> 0.0
          end,
    {Pct, {Total, Idle}}.

net(Prev) ->
    {ok, B} = file:read_file("/proc/net/dev"),
    {Rx, Tx} = lists:foldl(fun(L, {R, T}) ->
        case binary:split(L, <<":">>) of
            [If, Rest] ->
                Name = string:trim(If),
                case Name =:= <<"lo">> orelse binary:match(Name, [<<"docker">>, <<"veth">>, <<"br-">>]) =/= nomatch of
                    true -> {R, T};
                    false ->
                        F = binary:split(Rest, <<" ">>, [global, trim_all]),
                        {R + binary_to_integer(lists:nth(1, F)), T + binary_to_integer(lists:nth(9, F))}
                end;
            _ -> {R, T}
        end
    end, {0, 0}, tl(tl(binary:split(B, <<"\n">>, [global, trim_all])))),
    Now = erlang:monotonic_time(millisecond),
    case Prev of
        {R0, T0, N0} when Now > N0 ->
            Sec = (Now - N0) / 1000,
            {round((Rx - R0) * 8 / Sec / 10000) / 100, round((Tx - T0) * 8 / Sec / 10000) / 100, {Rx, Tx, Now}};
        _ -> {0, 0, {Rx, Tx, Now}}
    end.

mem() ->
    {ok, B} = file:read_file("/proc/meminfo"),
    M = maps:from_list([{K, binary_to_integer(hd(binary:split(string:trim(V), <<" ">>)))} ||
                           L <- binary:split(B, <<"\n">>, [global, trim_all]), [K, V] <- [binary:split(L, <<":">>)]]),
    T = maps:get(<<"MemTotal">>, M, 0),
    {T * 1024, (T - maps:get(<<"MemAvailable">>, M, 0)) * 1024}.

load() ->
    {ok, B} = file:read_file("/proc/loadavg"),
    [L1 | _] = binary:split(B, <<" ">>),
    binary_to_float(L1).

streams() -> case np_cache:lget(np_go) of undefined -> #{}; M -> M end.

%% add the load balancers' stream states (from their heartbeats) to the main engine's
merge_nodes(Local) ->
    L0 = maps:map(fun(_, V) -> V#{<<"nodes">> => [node_state(1, V)]} end, Local),
    Lbs = [{I, S} || #{<<"id">> := I, <<"role">> := <<"lb">>} <- np_cluster:servers(), S = #{<<"streams">> := _} <- [np_cluster:node_stats(I)]],
    lists:foldl(fun({I, #{<<"streams">> := Ss}}, Acc) ->
        maps:fold(fun(Sid, V, A) ->
            N = node_state(I, V),
            case maps:get(Sid, A, undefined) of
                undefined -> A#{Sid => V#{<<"nodes">> => [N]}};
                Cur ->
                    %% the bitrate, uptime and source shown are those of a server where it plays, from its own source rather
                    %% than through another server (server tree); a created channel's Now playing (4/63) from where it plays its files
                    {Base, Other} = case {maps:get(<<"status">>, Cur, <<>>), maps:get(<<"status">>, V, <<>>)} of
                                        {<<"online">>, <<"online">>} -> own_source(Cur, V);
                                        {<<"online">>, _} -> {Cur, V}; {_, <<"online">>} -> {V, Cur}; _ -> {Cur, V}
                                    end,
                    A#{Sid => (now_playing(worst_speed(Base, Other), Other))#{<<"viewers">> => np_util:int(maps:get(<<"viewers">>, Cur, 0)) + np_util:int(maps:get(<<"viewers">>, V, 0)),
                                    <<"nodes">> => maps:get(<<"nodes">>, Cur, []) ++ [N]}}
            end
        end, Acc, Ss)
    end, L0, Lbs).

own_source(Cur, V) ->
    case {maps:get(<<"via">>, Cur, <<>>), maps:get(<<"via">>, V, <<>>)} of
        {<<"parent">>, X} when X =/= <<"parent">> -> {V, Cur};
        _ -> {Cur, V}
    end.

now_playing(B, O) ->
    case {maps:get(<<"now">>, B, null), maps:get(<<"now">>, O, null)} of
        {N, M} when not is_map(N), is_map(M) -> B#{<<"now">> => M};
        _ -> B
    end.

node_state(I, V) ->
    N0 = #{<<"id">> => I, <<"status">> => maps:get(<<"status">>, V, <<>>), <<"viewers">> => maps:get(<<"viewers">>, V, 0)},
    %% RAM and CPU of the channel on that server (like XC VM per stream), the source it plays (backup_s: on a backup since)
    N = maps:merge(N0, maps:with([<<"mem">>, <<"cpu">>, <<"source">>, <<"sources">>, <<"backup_s">>, <<"ts_errors">>], V)),
    case maps:get(<<"speed">>, V, undefined) of S when is_number(S) -> N#{<<"speed">> => S}; _ -> N end.

%% a channel on several servers shows its slowest speed (XC VM's ffmpeg speed, per server in "nodes")
worst_speed(Cur, V) ->
    case {maps:get(<<"speed">>, Cur, undefined), maps:get(<<"speed">>, V, undefined)} of
        {A, B} when is_number(A), is_number(B) -> Cur#{<<"speed">> => min(A, B)};
        {_, B} when is_number(B) -> Cur#{<<"speed">> => B};
        _ -> Cur
    end.

dashboard() ->
    {ok, J} = np_db:json(
        "SELECT json_build_object('streams', (SELECT count(*) FROM streams), 'streams_enabled', (SELECT count(*) FROM streams WHERE enabled), "
        "'movies', (SELECT count(*) FROM movies), 'series', (SELECT count(*) FROM series), 'episodes', (SELECT count(*) FROM episodes), "
        "'lines', (SELECT count(*) FROM lines), 'lines_active', (SELECT count(*) FROM lines WHERE enabled AND (expires_at IS NULL OR expires_at > now())), "
        "'lines_expired', (SELECT count(*) FROM lines WHERE expires_at <= now()), 'lines_trial', (SELECT count(*) FROM lines WHERE is_trial AND (expires_at IS NULL OR expires_at > now())), "
        "'resellers', (SELECT count(*) FROM users WHERE role = 'reseller'), 'credits_total', (SELECT coalesce(sum(credits), 0) FROM users WHERE role = 'reseller'), "
        "'top', coalesce((SELECT json_agg(x) FROM (SELECT w.kind, w.content_id, sum(w.views) AS views, "
        "  coalesce(CASE w.kind WHEN 'live' THEN (SELECT name FROM streams WHERE id = w.content_id) WHEN 'movie' THEN (SELECT name FROM movies WHERE id = w.content_id) "
        "  ELSE (SELECT se.name FROM episodes e JOIN series se ON se.id = e.series_id WHERE e.id = w.content_id) END, '#' || w.content_id) AS name "
        "  FROM watch_stats w WHERE w.day > current_date - 7 GROUP BY w.kind, w.content_id ORDER BY views DESC LIMIT 8) x), '[]'))", []),
    Counts = json:decode(J),
    Go = streams(),
    %% only channels that still exist (an engine can still report one deleted while it was offline): same count as Live Streams > Down
    {ok, _, Ids} = np_db:q("SELECT id::text FROM streams", []),
    Known = sets:from_list([I || {I} <- Ids], [{version, 2}]),
    St = [maps:get(<<"status">>, V, <<>>) || {K, V} <- maps:to_list(Go), sets:is_element(K, Known)],
    Viewers = lists:foldl(fun(V, A) -> A + np_util:int(maps:get(<<"viewers">>, V, 0)) end, 0, maps:values(Go)),
    Online = online(),
    Lb = [S || S = #{<<"role">> := <<"lb">>} <- np_cluster:servers()],
    LbUp = length([x || #{<<"id">> := I} <- Lb, np_cluster:node_stats(I) =/= undefined]),
    {ok, Extra} = np_db:json(
        "SELECT json_build_object('servers', coalesce((SELECT json_agg(json_build_object('id', s.id, 'name', s.name, 'role', s.role, 'ip', s.ip, "
        "  'http_port', s.http_port, 'status', s.status, 'enabled', s.enabled, 'max_clients', s.max_clients, 'domain', s.domain, 'ssl_status', s.ssl_status, "
        "  'last_seen', s.last_seen, 'assigned', (SELECT count(*) FROM streams WHERE s.id = ANY(server_ids))) ORDER BY s.id) FROM servers s), '[]'), "
        "'providers', coalesce((SELECT json_agg(json_build_object('id', id, 'name', name, 'status', status, 'active_cons', active_cons, "
        "  'max_connections', max_connections, 'expires_at', expires_at, 'channels', (SELECT count(*) FROM streams WHERE provider_id = p.id)) ORDER BY name) "
        "  FROM providers p WHERE enabled), '[]'), "
        "'epg', json_build_object('with_guide', (SELECT count(*) FROM streams WHERE epg_channel_id <> ''), 'total', (SELECT count(*) FROM streams), "
        "  'review', (SELECT count(*) FROM streams WHERE epg_auto = 'review' AND epg_channel_id = '')))", []),
    #{<<"servers">> := Srvs} = Ex = json:decode(Extra),
    Detail = [S#{<<"live">> => case np_cluster:node_stats(I) of
                                   undefined -> null;
                                   N -> (maps:without([<<"streams">>], N))#{<<"release">> => np_update:release(I, N)}
                               end} || S = #{<<"id">> := I} <- Srvs],
    #{<<"system">> => case np_cache:lget(np_sys) of undefined -> #{}; Sy -> Sy end, <<"counts">> => Counts,
      <<"servers">> => #{<<"lb_total">> => length(Lb), <<"lb_online">> => LbUp},
      <<"server_list">> => Detail, <<"providers">> => maps:get(<<"providers">>, Ex), <<"epg">> => maps:get(<<"epg">>, Ex),
      <<"streams_online">> => length([x || <<"online">> <- St]), <<"streams_down">> => length([x || <<"down">> <- St]),
      <<"streams_connecting">> => length([x || <<"connecting">> <- St]), <<"live_viewers">> => maps:get(<<"live">>, Online), <<"engine_viewers">> => Viewers,
      <<"online">> => Online,
      <<"history">> => case np_cache:lget(np_hist) of undefined -> []; H -> H end}.

%% Dashboard > Active connections, like XUI: the lines online now (clients / restreamers) and their live / VOD
%% connections. The viewers the engines count also hold the pulls of child servers (Server Tree), not clients.
online() ->
    All = np_live:all(),
    Ids = lists:usort([np_util:int(maps:get(<<"line_id">>, M, 0), 0) || M <- All]),
    Rs = case Ids of
             [] -> 0;
             _ -> np_util:int(np_db:val("SELECT count(*) FROM lines WHERE id = ANY($1::bigint[]) AND is_restreamer", [Ids]), 0)
         end,
    Live = length([x || #{<<"type">> := <<"live">>} <- All]),
    #{<<"lines">> => length(Ids), <<"restreamers">> => Rs, <<"clients">> => length(Ids) - Rs, <<"live">> => Live, <<"vod">> => length(All) - Live}.
