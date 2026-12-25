-module(np_sync).
-behaviour(gen_server).
%% Load balancers keep a local copy of what authorizes viewers (lines, bouquets, their channels, VOD), fed by sync_log
%% (Postgres triggers). This process watches the log and wakes the engines' WebSocket processes (np_ws), which build their
%% own snapshot / delta; push/broadcast send instant messages (kills, bans) to the engines.
-export([start_link/0, push/2, broadcast/1, catch_up/2, settings/0, check/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(SCOPE, np_links).
-define(PAGE, 5000).
-define(MAX_DELTA, 20000).
-define(KINDS, [<<"lines">>, <<"bouquets">>, <<"movies">>, <<"episodes">>]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

push(Node, Msg) -> [P ! {push, Msg} || P <- pg:get_members(?SCOPE, {node, Node})], ok.
broadcast(Msg) -> [P ! {push, Msg} || P <- pg:get_members(?SCOPE, nodes)], ok.

settings() -> np_internal:engine_settings().

init([]) ->
    erlang:send_after(1000, self(), tick),
    erlang:send_after(60000, self(), prune),
    {ok, cur()}.

handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.

%% the cursor is the oldest transaction still running: every change below it is final, so nothing committed late is skipped
handle_info(tick, Last) ->
    erlang:send_after(1000, self(), tick),
    case catch cur() of
        Cur when is_integer(Cur), Cur > Last ->
            Has = any(Last, Cur),
            [P ! {np_sync, Last, Cur, Has} || P <- pg:get_members(?SCOPE, nodes)],
            {noreply, Cur};
        _ -> {noreply, Last}
    end;
handle_info(prune, S) ->
    erlang:send_after(3600000, self(), prune),
    catch np_db:q("WITH d AS (DELETE FROM sync_log WHERE at < now() - interval '2 days' RETURNING xid) "
                  "INSERT INTO sync_meta(k, v) SELECT 'pruned', max(xid)::text::bigint + 1 FROM d HAVING count(*) > 0 "
                  "ON CONFLICT (k) DO UPDATE SET v = greatest(sync_meta.v, EXCLUDED.v)", []),
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

cur() -> np_db:val("SELECT pg_snapshot_xmin(pg_current_snapshot())::text::bigint", []).
x(N) -> integer_to_binary(N).
any(From, To) -> np_db:val("SELECT EXISTS (SELECT 1 FROM sync_log WHERE xid >= $1::text::xid8 AND xid < $2::text::xid8)", [x(From), x(To)]).

%% frames bringing a load balancer from Since to now (a full snapshot when it has nothing, asks for one, or missed pruned changes)
catch_up(Since, Node) ->
    Cur = cur(),
    Pruned = np_db:val("SELECT coalesce((SELECT v FROM sync_meta WHERE k = 'pruned'), 0)", []),
    if
        Since =< 0; Since < Pruned; Since > Cur -> {snapshot(Node, Cur), Cur};
        Since =:= Cur -> {[], Cur};
        true -> {delta(Since, Cur, Node), Cur}
    end.

%% fingerprint of what the load balancer must hold, sent only when no change is in flight; the engine compares and asks
%% for a full copy on any difference (protects against anything a delta could have missed)
check(At, Node) ->
    D = np_db:val(["SELECT json_build_object("
        "'lines', (SELECT ", fp("x.id || '|' || x.username || '|' || x.password || '|' || x.enabled::int || '|' || coalesce(extract(epoch FROM x.expires_at)::bigint, 0) "
                              "|| '|' || x.max_connections || '|' || array_to_string(x.bouquet_ids, ',') || '|' || coalesce(x.lock_ip, '') || '|' || coalesce(x.lock_ua, '')"), " FROM lines x), "
        "'bouquets', (SELECT ", fp("x.id || '|' || array_to_string(ARRAY(SELECT unnest(x.live_ids) ORDER BY 1), ',') || '|' || array_to_string(ARRAY(SELECT unnest(x.movie_ids) ORDER BY 1), ',') "
                                 "|| '|' || array_to_string(ARRAY(SELECT unnest(x.series_ids) ORDER BY 1), ',')"), " FROM bouquets x), "
        "'movies', (SELECT ", fp("x.id || '|' || x.enabled::int || '|' || coalesce(x.server_id, 0) || '|' || x.source"), " FROM movies x), "
        "'episodes', (SELECT ", fp("x.id || '|' || (x.enabled AND se.enabled)::int || '|' || coalesce(x.server_id, 0) || '|' || x.source"), " FROM episodes x JOIN series se ON se.id = x.series_id), "
        "'streams', (SELECT ", fp("x.id || '|' || x.enabled::int"), " FROM streams x WHERE $1::bigint = ANY(x.server_ids)))::text"], [Node]),
    case any(At, cur()) of
        false -> [np_util:enc(#{t => check, d => json:decode(D)})];
        true -> []
    end.

fp(Canon) -> ["json_build_array(count(*), coalesce(sum(('x' || substr(md5(", Canon, "), 1, 15))::bit(60)::bigint) % 1152921504606846976, 0)::bigint)"].

snapshot(Node, Seq) ->
    [msg(#{t => snap, seq => Seq})]
    ++ lists:append([pages(K, 0, []) || K <- ?KINDS])
    ++ streams(Node, all)
    ++ [msg(#{t => bans, v => np_lines:bans()}), msg(#{t => settings, v => settings()}), msg(#{t => snap_end, seq => Seq})].

delta(Since, Upto, Node) ->
    Ch = maps:from_list([{T, I} || #{<<"tbl">> := T, <<"ids">> := I} <- np_db:rows(
        "SELECT tbl, array_agg(DISTINCT row_id) AS ids FROM sync_log WHERE xid >= $1::text::xid8 AND xid < $2::text::xid8 GROUP BY tbl", [x(Since), x(Upto)])]),
    G = fun(T) -> maps:get(T, Ch, []) end,
    Px = G(<<"source_proxies">>),
    ByPx = fun(T) -> case Px of [] -> []; _ -> ids(["SELECT coalesce(array_agg(id), '{}') FROM ", T, " WHERE proxy_id = ANY($1::bigint[])"], [Px]) end end,
    Ser = case G(<<"series">>) of [] -> []; S -> ids("SELECT coalesce(array_agg(id), '{}') FROM episodes WHERE series_id = ANY($1::bigint[])", [S]) end,
    Kinds = [{<<"lines">>, G(<<"lines">>)}, {<<"bouquets">>, G(<<"bouquets">>)}, {<<"movies">>, lists:usort(G(<<"movies">>) ++ ByPx("movies"))},
             {<<"episodes">>, lists:usort(G(<<"episodes">>) ++ Ser ++ ByPx("episodes"))}],
    %% a proxy changed (address, on/off, group): the channels of every grouped proxy too, their backups (proxy_alts) may differ
    PxStreams = case Px of
                    [] -> [];
                    _ -> ids("SELECT coalesce(array_agg(id), '{}') FROM streams WHERE proxy_id = ANY($1::bigint[]) "
                             "OR proxy_id IN (SELECT id FROM source_proxies WHERE group_id IS NOT NULL) OR cardinality(source_proxy) > 0", [Px])
                end,
    Streams = case G(<<"servers">>) of [] -> lists:usort(G(<<"streams">>) ++ PxStreams); _ -> all end,
    Total = lists:sum([length(I) || {_, I} <- Kinds]) + case Streams of all -> 0; L -> length(L) end,
    case Total > ?MAX_DELTA of
        true -> snapshot(Node, Upto);
        false ->
            lists:append([changed(K, I) || {K, I} <- Kinds, I =/= []])
            ++ case Streams of [] -> []; _ -> streams(Node, Streams) end
            ++ [msg(#{t => settings, v => settings()}) || G(<<"settings">>) =/= []]
            ++ [msg(#{t => seq, seq => Upto})]
    end.

ids(Sql, P) -> case np_db:val(Sql, P) of L when is_list(L) -> L; _ -> [] end.

%% ---------- rows (JSON built by Postgres) ----------
sel(<<"lines">>) ->
    {"lines x", "json_build_object('id', x.id, 'u', x.username, 'p', x.password, 'o', coalesce(x.owner_id, 0), 'en', x.enabled, "
     "'exp', coalesce(extract(epoch FROM x.expires_at)::bigint, 0), 'max', x.max_connections, 'bq', x.bouquet_ids, 'fm', x.allowed_formats, "
     "'li', x.lock_ip, 'lu', x.lock_ua, 'rs', x.is_restreamer, 'tr', x.is_trial, 'fs', coalesce(x.force_server_id, 0), "
     "'il', x.isp_lock, 'ia', coalesce(x.isp_asn, 0), 'fp', x.force_proxy, 'fc', x.forced_country)"};
sel(<<"bouquets">>) -> {"bouquets x", "json_build_object('id', x.id, 'live', x.live_ids, 'movie', x.movie_ids, 'series', x.series_ids)"};
sel(<<"movies">>) ->
    {"movies x LEFT JOIN source_proxies p ON p.id = x.proxy_id AND p.enabled",
     "json_build_object('id', x.id, 'n', x.name, 'src', x.source, 'ct', x.container, 'en', x.enabled, 'sv', coalesce(x.server_id, 0), "
     "'sub', ARRAY(SELECT s->>'path' FROM jsonb_array_elements(x.subtitles) s), 'ua', x.user_agent, 'hd', x.headers, 'px', coalesce(p.url, ''), 'au', x.audio_lang)"};
sel(<<"episodes">>) ->
    {"episodes x JOIN series se ON se.id = x.series_id LEFT JOIN source_proxies p ON p.id = x.proxy_id AND p.enabled",
     "json_build_object('id', x.id, 's', x.series_id, 'n', se.name || ' S' || lpad(x.season::text, greatest(2, length(x.season::text)), '0') || 'E' || lpad(x.episode::text, greatest(2, length(x.episode::text)), '0'), "
     "'src', x.source, 'ct', x.container, 'en', x.enabled AND se.enabled, 'sv', coalesce(x.server_id, 0), "
     "'sub', ARRAY(SELECT s->>'path' FROM jsonb_array_elements(x.subtitles) s), 'px', coalesce(p.url, ''), 'au', x.audio_lang)"}.

page(K, Where, P) ->
    {From, J} = sel(K),
    {ok, _, [{Json, Last}]} = np_db:q(["SELECT coalesce(json_agg(j ORDER BY id), '[]')::text, coalesce(max(id), 0) FROM (SELECT x.id, ", J,
                                       " AS j FROM ", From, " WHERE ", Where, " ORDER BY x.id LIMIT ", integer_to_list(?PAGE), ") q"], P),
    {Json, Last}.

pages(K, After, Acc) ->
    case page(K, "x.id > $1", [After]) of
        {<<"[]">>, _} -> lists:reverse(Acc);
        {J, Last} -> pages(K, Last, [rows(K, J) | Acc])
    end.

changed(K, Ids) ->
    lists:append([begin
        {J, _} = page(K, "x.id = ANY($1::bigint[])", [Part]),
        Gone = ids(["SELECT coalesce(array_agg(i), '{}') FROM unnest($1::bigint[]) i WHERE NOT EXISTS (SELECT 1 FROM ", K, " t WHERE t.id = i)"], [Part]),
        [rows(K, J) || J =/= <<"[]">>] ++ [msg(#{t => del, k => K, ids => Gone}) || Gone =/= []]
     end || Part <- split(Ids)]).

split(L) when length(L) =< ?PAGE -> [L];
split(L) -> {A, B} = lists:split(?PAGE, L), [A | split(B)].

rows(K, J) -> iolist_to_binary([<<"{\"t\":\"rows\",\"k\":\"">>, K, <<"\",\"rows\":">>, J, <<"}">>]).

%% channels of this load balancer, as it must pull them (relay to its parent server, its own timeshift)
streams(Node, Which) ->
    {Cond, P} = case Which of all -> {"", [Node]}; _ -> {" AND s.id = ANY($2::bigint[])", [Node, Which]} end,
    Rows = np_db:rows(["SELECT s.id, s.name, s.sources, s.user_agent, s.headers, s.enabled, s.always_on, s.stopped, s.server_ids, s.server_tree::text AS server_tree, "
                       "s.tree_fallback, s.tv_archive, s.tv_archive_days, s.archive_server_id, s.drm_keys, s.stream_type AS type, s.playlist::text AS playlist, "
                       "s.tracks::text AS tracks, s.overlay::text AS overlay, coalesce(p.url, '') AS proxy, np_src_paths(s.id, s.source_proxy)::text AS source_paths, "
                       "coalesce((SELECT array_agg(q.url ORDER BY q.id) FROM source_proxies q WHERE q.enabled AND q.id <> p.id AND q.group_id = p.group_id), '{}') AS proxy_alts "
                       "FROM streams s LEFT JOIN source_proxies p ON p.id = s.proxy_id AND p.enabled "
                       "WHERE $1::bigint = ANY(s.server_ids)", Cond], P),
    Cs = [np_lines:node_content(R, Node) || R <- Rows],
    Gone = case Which of all -> []; _ -> Which -- [I || #{<<"id">> := I} <- Rows] end,
    [msg(#{t => reset, k => <<"streams">>}) || Which =:= all]
    ++ [msg(#{t => rows, k => <<"streams">>, rows => Part}) || Part <- split(Cs), Part =/= []]
    ++ [msg(#{t => del, k => <<"streams">>, ids => Gone}) || Gone =/= []].

msg(M) -> np_util:enc(M).
