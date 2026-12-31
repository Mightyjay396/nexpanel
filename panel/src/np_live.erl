-module(np_live).
-export([redis/0, admit/3, first_ip/2, refresh/1, remove/1, details/1, all/0, field/2, line_cids/1, counts/1, peek/1, active/1, total/0,
         kill_mark/2, take_kills/1, forget/1, migrate/2, watching/1, online_lines/0]).

%% Live connection store: Redis/Valkey (default) or PostgreSQL when Redis is disabled in Settings.
-define(LUA, <<"local now=tonumber(ARGV[1]) redis.call('ZREMRANGEBYSCORE', KEYS[1], '-inf', now-tonumber(ARGV[4])) "
               "if redis.call('ZSCORE', KEYS[1], ARGV[2]) then redis.call('ZADD', KEYS[1], now, ARGV[2]) return 2 end "
               "if redis.call('ZCARD', KEYS[1]) >= tonumber(ARGV[3]) then return 0 end "
               "redis.call('ZADD', KEYS[1], now, ARGV[2]) redis.call('EXPIRE', KEYS[1], 3600) return 1">>).
%% heartbeat: a connection still known (its details) counts again; one closed meanwhile (replaced, killed) stays closed
-define(REFRESH, <<"for i = 3, #ARGV, 2 do if redis.call('EXPIRE', 'np:c:' .. ARGV[i + 1], ARGV[2]) == 1 then "
                   "redis.call('ZADD', ARGV[i], ARGV[1], ARGV[i + 1]) end end return 0">>).
-define(FIELDS, [<<"line_id">>, <<"owner_id">>, <<"type">>, <<"content_id">>, <<"node">>, <<"content_name">>, <<"ip">>, <<"ua">>, <<"fmt">>, <<"started">>,
                 <<"cc">>, <<"isp">>]).
-define(PGCOLS, "conn_id, line_id::text, coalesce(owner_id::text, '') AS owner_id, type, content_id::text, node::text, content_name, ip, ua, fmt, started::text, cc, isp").

redis() -> np_db:setting(<<"redis_enabled">>) =/= false.

%% Settings > Load balancing > "Forget the viewers of a silent server after" (XC VM: orphan connection TTL): a connection
%% no heartbeat refreshed for that long no longer counts; its details are kept twice as long
stale() -> min(3600, max(30, np_util:si(<<"lb_orphan_conn_ttl_s">>, 45))).
keep() -> max(90, 2 * stale()).

rq(Cmd) -> np_kv:rq(Cmd).
rqp(Cmds) -> np_kv:rqp(Cmds).
b(V) -> np_util:bin(V).

%% F: map with ?FIELDS (binaries). Returns <<"0">> (limit), <<"1">> (new) or <<"2">> (refresh)
admit(Max, Cid, F) -> admit(redis(), Max, Cid, F).

admit(true, Max, Cid, F) ->
    Lid = maps:get(<<"line_id">>, F),
    case rq(["EVAL", ?LUA, 1, <<"np:lc:", Lid/binary>>, np_util:now(), Cid, Max, stale()]) of
        <<"0">> -> <<"0">>;
        <<"1">> -> store(true, Cid, F), unkill(true, Cid, F), <<"1">>;
        R -> store(true, Cid, F, keep_started), R
    end;
admit(false, Max, Cid, F) ->
    Lid = binary_to_integer(maps:get(<<"line_id">>, F)),
    Now = np_util:now(),
    case np_db:tx(fun(C) ->
        np_db:cq(C, "SELECT pg_advisory_xact_lock(7, $1::int)", [Lid]),
        np_db:cq(C, "DELETE FROM live_conns WHERE line_id = $1 AND last_seen < $2", [Lid, Now - stale()]),
        case np_db:cq(C, "UPDATE live_conns SET last_seen = $2, started = CASE WHEN $4 THEN $3 ELSE started END WHERE conn_id = $1",
                      [Cid, Now, np_util:int(maps:get(<<"started">>, F, Now), Now), maps:get(told, F, false)]) of
            {ok, 1} -> <<"2">>;
            _ ->
                {ok, _, [{N}]} = np_db:cq(C, "SELECT count(*) FROM live_conns WHERE line_id = $1", [Lid]),
                case N >= Max of
                    true -> <<"0">>;
                    false -> insert(C, Cid, F, Now), np_db:cq(C, "DELETE FROM live_kills WHERE conn_id = $1", [Cid]), <<"1">>
                end
        end
    end) of
        R when is_binary(R) -> R;
        E -> logger:error("live admit ~p", [E]), <<"0">>
    end.

insert(C, Cid, F, Now) ->
    G = fun(K) -> maps:get(K, F, <<>>) end,
    I = fun(K) -> np_util:int(G(K), 0) end,
    Owner = case np_util:int(G(<<"owner_id">>), 0) of 0 -> null; O -> O end,
    np_db:cq(C, "INSERT INTO live_conns(conn_id, line_id, owner_id, type, content_id, node, content_name, ip, ua, fmt, started, last_seen, cc, isp) "
                "VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14) ON CONFLICT (conn_id) DO UPDATE SET last_seen = EXCLUDED.last_seen",
             [Cid, I(<<"line_id">>), Owner, G(<<"type">>), I(<<"content_id">>), max(1, I(<<"node">>)), G(<<"content_name">>),
              G(<<"ip">>), G(<<"ua">>), G(<<"fmt">>), np_util:int(G(<<"started">>), Now), Now, G(<<"cc">>), G(<<"isp">>)]).

store(true, Cid, F) ->
    CK = <<"np:c:", Cid/binary>>,
    rqp([["HSET", CK | lists:append([[K, maps:get(K, F, <<>>)] || K <- ?FIELDS])], ["EXPIRE", CK, keep()], ["SADD", "np:conns", Cid]]).

%% a connection told again (its server reconnected to the panel, or its viewer moved to a new engine): the start its
%% server tells (a viewer kicked after N hours who reconnects at once, same connection id, starts again at 0); an
%% older engine tells none: the known start stays
store(true, Cid, F, keep_started) ->
    case maps:get(told, F, false) of
        true -> store(true, Cid, F);
        false ->
            Old = case rq(["HGET", <<"np:c:", Cid/binary>>, <<"started">>]) of V when is_binary(V) -> V; _ -> maps:get(<<"started">>, F) end,
            store(true, Cid, F#{<<"started">> => Old})
    end.

%% a viewer coming back to a channel just replaced must not be closed by the pending kill of the old connection
unkill(true, Cid, F) -> rq(["SREM", <<"np:kills:", (maps:get(<<"node">>, F, <<"1">>))/binary>>, Cid]).

%% the IP of the line's oldest live connection (other than Cid), undefined when none: the one "One IP per line" accepts (XC VM's acceptedIP)
first_ip(Lid, Cid) ->
    LidB = b(Lid),
    case redis() of
        true ->
            Members = case rq(["ZRANGEBYSCORE", <<"np:lc:", LidB/binary>>, np_util:now() - stale(), "+inf"]) of M when is_list(M) -> M -- [Cid]; _ -> [] end,
            Known = case Members of [] -> []; _ -> [{np_util:int(S, 0), C, I} || {C, [I, S]} <- lists:zip(Members, rqp([["HMGET", <<"np:c:", C/binary>>, "ip", "started"] || C <- Members])), is_binary(I)] end,
            case lists:sort(Known) of [{_, _, I} | _] -> I; [] -> undefined end;
        false ->
            case np_db:rows("SELECT ip FROM live_conns WHERE line_id = $1 AND conn_id <> $2 AND last_seen >= $3 ORDER BY started, conn_id LIMIT 1",
                            [np_util:int(LidB), Cid, np_util:now() - stale()]) of
                [#{<<"ip">> := I}] -> I;
                [] -> undefined
            end
    end.

%% heartbeat: [{Cid, Lid}]
refresh([]) -> ok;
refresh(Alive) ->
    Now = np_util:now(),
    case redis() of
        true -> rq(["EVAL", ?REFRESH, 0, Now, keep() | lists:append([[<<"np:lc:", (b(L))/binary>>, C] || {C, L} <- Alive])]);
        false -> np_db:q("UPDATE live_conns SET last_seen = $2 WHERE conn_id = ANY($1::text[])", [[C || {C, _} <- Alive], Now])
    end,
    ok.

remove([]) -> ok;
remove(Closed) -> remove(redis(), Closed).
remove(true, Closed) ->
    rqp(lists:append([[["ZREM", <<"np:lc:", (b(L))/binary>>, C], ["DEL", <<"np:c:", C/binary>>], ["SREM", "np:conns", C]] || {C, L} <- Closed])), ok;
remove(false, Closed) -> np_db:q("DELETE FROM live_conns WHERE conn_id = ANY($1::text[])", [[C || {C, _} <- Closed]]), ok.

forget(Cid) ->
    case field(Cid, <<"line_id">>) of
        undefined -> ok;
        L -> remove([{Cid, L}])
    end.

%% connection details (maps of binaries) for the given ids
details([]) -> [];
details(Cids) -> details(redis(), Cids).
details(true, Cids) ->
    [(kv(H))#{<<"conn_id">> => C} || {C, H} <- lists:zip(Cids, rqp([["HGETALL", <<"np:c:", C/binary>>] || C <- Cids])), is_list(H), H =/= []];
details(false, Cids) -> np_db:rows("SELECT " ?PGCOLS " FROM live_conns WHERE conn_id = ANY($1::text[])", [Cids]).

all() -> all(redis()).
all(true) ->
    Ids = case rq(["SMEMBERS", "np:conns"]) of L when is_list(L) -> L; _ -> [] end,
    Ds = details(true, Ids),
    Gone = Ids -- [C || #{<<"conn_id">> := C} <- Ds],
    _ = Gone =/= [] andalso rq(["SREM", "np:conns" | Gone]) =/= x,
    Ds;
all(false) -> np_db:rows("SELECT " ?PGCOLS " FROM live_conns WHERE last_seen >= $1", [np_util:now() - keep()]).

field(Cid, F) ->
    case redis() of
        true -> rq(["HGET", <<"np:c:", Cid/binary>>, F]);
        false -> case details(false, [Cid]) of [M] -> maps:get(F, M, undefined); [] -> undefined end
    end.

line_cids(Lid) ->
    case redis() of
        true -> case rq(["ZRANGE", <<"np:lc:", (b(Lid))/binary>>, 0, -1]) of L when is_list(L) -> L; _ -> [] end;
        false -> [C || #{<<"conn_id">> := C} <- np_db:rows("SELECT conn_id FROM live_conns WHERE line_id = $1", [np_util:int(Lid)])]
    end.

%% active connection count per line id (same order)
counts([]) -> [];
counts(Lids) ->
    Min = np_util:now() - stale(),
    case redis() of
        true -> [np_util:int(C) || C <- rqp([["ZCOUNT", <<"np:lc:", (b(L))/binary>>, Min, "+inf"] || L <- Lids])];
        false ->
            M = maps:from_list([{L, N} || #{<<"line_id">> := L, <<"n">> := N} <- np_db:rows(
                "SELECT line_id, count(*) AS n FROM live_conns WHERE line_id = ANY($1::bigint[]) AND last_seen >= $2 GROUP BY line_id",
                [[np_util:int(L) || L <- Lids], Min])]),
            [maps:get(np_util:int(L), M, 0) || L <- Lids]
    end.

%% Manage Lines > IP / ISP: the newest live connection of each line (same order) as #{ip, cc, isp}, or null
peek([]) -> [];
peek(Lids) ->
    Min = np_util:now() - stale(),
    G = fun(M) -> maps:with([<<"ip">>, <<"cc">>, <<"isp">>], M) end,
    case redis() of
        true ->
            Cids = [case R of [C | _] -> C; _ -> null end
                    || R <- rqp([["ZREVRANGEBYSCORE", <<"np:lc:", (b(L))/binary>>, "+inf", Min, "LIMIT", 0, 1] || L <- Lids])],
            D = case [C || C <- Cids, C =/= null] of
                    [] -> #{};
                    Live -> maps:from_list([{C, G(M)} || M = #{<<"conn_id">> := C} <- details(true, Live)])
                end,
            [maps:get(C, D, null) || C <- Cids];
        false ->
            M = maps:from_list([{L, G(R)} || R = #{<<"line_id">> := L} <- np_db:rows(
                "SELECT DISTINCT ON (line_id) line_id, ip, cc, isp FROM live_conns WHERE line_id = ANY($1::bigint[]) AND last_seen >= $2 "
                "ORDER BY line_id, last_seen DESC", [[np_util:int(L) || L <- Lids], Min])]),
            [maps:get(np_util:int(L), M, null) || L <- Lids]
    end.

active(Lid) -> hd(counts([Lid])).

%% Manage Lines > Watching now: the live connections of each line (same order), the oldest first
watching([]) -> [];
watching(Lids) ->
    Min = np_util:now() - stale(),
    Rows = case redis() of
               true -> details(true, lists:append([R || R <- rqp([["ZRANGEBYSCORE", <<"np:lc:", (b(L))/binary>>, Min, "+inf"] || L <- Lids]), is_list(R)]));
               false -> np_db:rows("SELECT " ?PGCOLS " FROM live_conns WHERE line_id = ANY($1::bigint[]) AND last_seen >= $2", [[np_util:int(L) || L <- Lids], Min])
           end,
    St = fun(M) -> np_util:int(maps:get(<<"started">>, M, 0), 0) end,
    By = lists:foldl(fun(M, A) -> maps:update_with(np_util:int(maps:get(<<"line_id">>, M, 0), 0), fun(X) -> [M | X] end, [M], A) end, #{}, Rows),
    [lists:sort(fun(A, B) -> St(A) =< St(B) end, maps:get(np_util:int(L), By, [])) || L <- Lids].

%% Manage Lines > Online now: the lines with at least one live connection (the green dot)
online_lines() ->
    Ls = lists:usort([np_util:int(maps:get(<<"line_id">>, M, 0), 0) || M <- all()]) -- [0],
    [L || {L, N} <- lists:zip(Ls, counts(Ls)), N > 0].

total() ->
    case redis() of
        true -> np_util:int(rq(["SCARD", "np:conns"]));
        false -> np_db:val("SELECT count(*) FROM live_conns WHERE last_seen >= $1", [np_util:now() - keep()])
    end.

kill_mark(Node, Cid) ->
    case redis() of
        true -> rq(["SADD", <<"np:kills:", (b(Node))/binary>>, Cid]);
        false -> np_db:q("INSERT INTO live_kills(node, conn_id) VALUES ($1, $2) ON CONFLICT DO NOTHING", [np_util:int(Node, 1), Cid])
    end.

take_kills(Node) ->
    case redis() of
        true ->
            K = <<"np:kills:", (b(Node))/binary>>,
            Ks = case rq(["SMEMBERS", K]) of L when is_list(L) -> L; _ -> [] end,
            _ = Ks =/= [] andalso rq(["SREM", K | Ks]) =/= x,
            Ks;
        false -> [C || #{<<"conn_id">> := C} <- np_db:rows("DELETE FROM live_kills WHERE node = $1 RETURNING conn_id", [np_util:int(Node, 1)])]
    end.

kv([K, V | T]) -> (kv(T))#{K => V};
kv([]) -> #{}.

%% switching Redis on/off: move live connections, kill lists, sessions and counters so nobody is logged out or lost
-define(PREFIXES, [<<"np:sess:">>, <<"np:ban:">>, <<"np:af:">>, <<"np:rl:">>, <<"np:node:">>, <<"np:kill:">>]).

migrate(From, From) -> ok;
migrate(From, To) ->
    Keys = safe(fun() -> move_keys(From, To) end),
    Conns = safe(fun() -> move_conns(From, To) end),
    logger:info("live store migrated (redis ~p -> ~p): ~p connections, ~p keys", [From, To, Conns, Keys]),
    ok.

safe(F) -> try F() catch C:E:St -> logger:error("live migrate ~p:~p ~p", [C, E, St]), 0 end.

move_conns(From, To) ->
    Conns = all(From),
    [safe(fun() -> begin
         F = maps:remove(<<"conn_id">>, M),
         case To of
             true -> store(true, C, F), rq(["ZADD", <<"np:lc:", (maps:get(<<"line_id">>, F))/binary>>, np_util:now(), C]);
             false -> np_db:tx(fun(Cx) -> insert(Cx, C, F, np_util:now()) end)
         end
     end end) || M = #{<<"conn_id">> := C} <- Conns],
    length(Conns).

move_keys(From, To) ->
    Keys = case From of
               true -> lists:append([scan(<<P/binary, "*">>, <<"0">>, []) || P <- ?PREFIXES]);
               false -> [K || #{<<"k">> := K} <- np_db:rows("SELECT k FROM kv_store WHERE expires_at IS NULL OR expires_at > now()", [])]
           end,
    [begin
         {V, T} = case From of
                      true -> {rq(["GET", K]), np_util:int(rq(["TTL", K]))};
                      false -> {np_kvpg:q(["GET", K]), np_util:int(np_kvpg:q(["TTL", K]))}
                  end,
         Ex = case T > 0 of true -> ["EX", T]; false -> [] end,
         case is_binary(V) of
             false -> ok;
             true when To -> rq(["SET", K, V | Ex]);
             true -> np_kvpg:q(["SET", K, V | Ex])
         end
     end || K <- Keys],
    length(Keys).

scan(Pat, Cur, Acc) ->
    case rq(["SCAN", Cur, "MATCH", Pat, "COUNT", 1000]) of
        [<<"0">>, Ks] -> Acc ++ Ks;
        [Next, Ks] -> scan(Pat, Next, Acc ++ Ks);
        _ -> Acc
    end.
