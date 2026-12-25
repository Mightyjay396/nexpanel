-module(np_tools).
-export([run/3, keys/0, tmdb/4]).

%% Quick tools (XUI style): one-shot maintenance actions on every server. run/3 -> {ok, #{affected, message}} | {error, Msg}

-define(KEYS, [<<"restart_all_streams">>, <<"restart_online_streams">>, <<"restart_down_streams">>, <<"restart_missing_codecs">>,
               <<"start_offline_streams">>, <<"stop_online_streams">>, <<"stop_down_streams">>,
               <<"delete_duplicate_vod">>, <<"replace_movie_years">>, <<"replace_series_years">>, <<"tmdb_add_movies">>, <<"tmdb_refresh_movies">>,
               <<"tmdb_add_series">>, <<"tmdb_refresh_series">>, <<"rescan_watch_folders">>, <<"vod_audio_migrate">>,
               <<"remove_expired_lines">>, <<"remove_trial_lines">>, <<"remove_expired_trial_lines">>, <<"block_trial_lines">>,
               <<"unblock_trial_lines">>, <<"flush_ip_locks">>, <<"flush_ua_locks">>, <<"flush_country_locks">>, <<"kill_all_connections">>,
               <<"remove_expired_devices">>, <<"remove_trial_devices">>, <<"flush_device_locks">>,
               <<"clear_activity_logs">>, <<"clear_stream_logs">>, <<"clear_connection_history">>, <<"clear_watch_logs">>,
               <<"clear_client_logs">>, <<"clear_resale_alerts">>, <<"clear_login_flood">>,
               <<"flush_blocked_ips">>, <<"flush_blocked_uas">>, <<"flush_blocked_asns">>, <<"flush_blocked_countries">>,
               <<"force_epg_update">>, <<"clear_cache">>, <<"push_settings">>, <<"cleanup_database">>,
               <<"anti_block_on">>, <<"anti_block_off">>]).

keys() -> ?KEYS.

run(Key, U, Ip) ->
    case lists:member(Key, ?KEYS) of
        false -> {error, <<"Unknown tool">>};
        true ->
            R = try tool(Key) catch throw:M when is_binary(M) -> {error, M} end,
            case R of
                {ok, #{<<"affected">> := N}} -> np_log:act(U, Ip, <<"quick_tool">>, <<"quick_tools">>, null, #{<<"tool">> => Key, <<"affected">> => N});
                _ -> ok
            end,
            R
    end.

ok(N, Msg) -> {ok, #{<<"affected">> => N, <<"message">> => iolist_to_binary(Msg)}}.
n(N) -> integer_to_list(N).

q(Sql, P) ->
    case np_db:q(iolist_to_binary(Sql), P) of
        {ok, N} when is_integer(N) -> N;
        {ok, N, _, _} when is_integer(N) -> N;
        {ok, _, Rows} -> length(Rows);
        E -> throw(np_util:bin(io_lib:format("~p", [E])))
    end.

ids(Sql, P) -> [I || #{<<"id">> := I} <- np_db:rows(iolist_to_binary(Sql), P)].

%% per server copy of each channel: {stream id, server id, status}
pairs() ->
    [{np_util:int(K), np_util:int(maps:get(<<"id">>, N, 1)), maps:get(<<"status">>, N, <<>>)}
     || {K, V} <- maps:to_list(np_stats:streams()), is_map(V), N <- case maps:get(<<"nodes">>, V, []) of L when is_list(L) -> L; _ -> [] end, is_map(N)].

restart(Which, Count, What) ->
    np_admin:ctrl_all("/control", #{<<"action">> => <<"restart_where">>, <<"which">> => Which}),
    ok(Count, ["Restart sent to every server: ", n(Count), " ", What]).

stop_streams(Ids, What) ->
    _ = Ids =/= [] andalso q("UPDATE streams SET stopped = always_on WHERE id = ANY($1::bigint[])", [Ids]) >= 0,
    np_cache:bump(),
    np_admin:ctrl_ids(<<"stop">>, Ids),
    ok(length(Ids), [n(length(Ids)), " ", What, " stopped (on-demand channels go back to idle and start with their next viewer; "
                     "24/7 channels stay stopped until Start or \"Start every stopped channel\")"]).

delete_lines(Where) ->
    Ids = ids("SELECT id FROM lines l WHERE " ++ Where, []),
    [catch np_lines:kill_line(I) || I <- Ids],
    N = case Ids of [] -> 0; _ -> q("DELETE FROM lines WHERE id = ANY($1::bigint[])", [Ids]) end,
    N.

no_device() -> " AND NOT EXISTS (SELECT 1 FROM devices d WHERE d.line_id = l.id)".
device() -> " AND EXISTS (SELECT 1 FROM devices d WHERE d.line_id = l.id)".

tool(<<"restart_all_streams">>) -> restart(<<"all">>, length(pairs()), "running channel copies");
tool(<<"restart_online_streams">>) -> restart(<<"online">>, length([x || {_, _, <<"online">>} <- pairs()]), "online channel copies");
tool(<<"restart_down_streams">>) -> restart(<<"down">>, length([x || {_, _, S} <- pairs(), S =/= <<"online">>]), "channel copies down or reconnecting");
tool(<<"restart_missing_codecs">>) -> restart(<<"codecs">>, 0, "(each server restarts its online channels with no video or audio track detected)");
tool(<<"start_offline_streams">>) ->
    Ids = ids("UPDATE streams SET enabled = true, stopped = false WHERE NOT enabled OR stopped RETURNING id", []),
    np_cache:bump(),
    np_admin:ctrl_ids(<<"reload">>, Ids),
    ok(length(Ids), [n(length(Ids)), " stopped channel(s) started (on-demand channels start with their first viewer)"]);
tool(<<"stop_online_streams">>) -> stop_streams(lists:usort([I || {I, _, <<"online">>} <- pairs()]), "online channel(s)");
tool(<<"stop_down_streams">>) ->
    Down = [np_util:int(K) || {K, V} <- maps:to_list(np_stats:streams()), is_map(V), maps:get(<<"status">>, V, <<>>) =:= <<"down">>],
    stop_streams(Down, "down channel(s)");

tool(<<"delete_duplicate_vod">>) ->
    %% same source = same file or link: the oldest copy stays (bouquets keep it)
    M = ids("SELECT id FROM (SELECT id, row_number() OVER (PARTITION BY source ORDER BY id) rn FROM movies WHERE btrim(source) <> '' AND audio_of IS NULL) x WHERE rn > 1", []),
    E = ids("SELECT id FROM (SELECT id, row_number() OVER (PARTITION BY series_id, source ORDER BY id) rn FROM episodes WHERE btrim(source) <> '' AND audio_of IS NULL) x WHERE rn > 1", []),
    _ = M =/= [] andalso q("UPDATE bouquets SET movie_ids = ARRAY(SELECT x FROM unnest(movie_ids) WITH ORDINALITY u(x, i) WHERE NOT x = ANY($1::bigint[]) ORDER BY i) "
                           "WHERE movie_ids && $1::bigint[]", [M]) >= 0,
    Nm = case M of [] -> 0; _ -> q("DELETE FROM movies WHERE id = ANY($1::bigint[])", [M]) end,
    Ne = case E of [] -> 0; _ -> q("DELETE FROM episodes WHERE id = ANY($1::bigint[])", [E]) end,
    np_cache:bump(),
    ok(Nm + Ne, [n(Nm), " duplicate movie(s) and ", n(Ne), " duplicate episode(s) deleted"]);
tool(<<"replace_movie_years">>) -> years("movies", "movie(s)");
tool(<<"replace_series_years">>) -> years("series", "series");
tool(<<"tmdb_add_movies">>) -> tmdb(<<"movie">>, "movies", "tmdb_id IS NULL", false);
tool(<<"tmdb_refresh_movies">>) -> tmdb(<<"movie">>, "movies", "tmdb_id IS NOT NULL", true);
tool(<<"tmdb_add_series">>) -> tmdb(<<"tv">>, "series", "tmdb_id IS NULL", false);
tool(<<"tmdb_refresh_series">>) -> tmdb(<<"tv">>, "series", "tmdb_id IS NOT NULL", true);
tool(<<"rescan_watch_folders">>) ->
    Ids = ids("SELECT id FROM watch_folders", []),
    [np_watch:scan_now(I) || I <- Ids],
    ok(length(Ids), [n(length(Ids)), " watch folder(s) are being scanned"]);

tool(<<"vod_audio_migrate">>) ->
    N = np_audio:migrate(),
    ok(N, [n(N), " title(s): the files not read yet are read, then every title goes into its language categories (progress: Movies > Audio languages)"]);

tool(<<"remove_expired_lines">>) -> N = delete_lines("l.expires_at < now()" ++ no_device()), ok(N, [n(N), " expired line(s) deleted"]);
tool(<<"remove_trial_lines">>) -> N = delete_lines("l.is_trial" ++ no_device()), ok(N, [n(N), " trial line(s) deleted"]);
tool(<<"remove_expired_trial_lines">>) -> N = delete_lines("l.is_trial AND l.expires_at < now()" ++ no_device()), ok(N, [n(N), " expired trial line(s) deleted"]);
tool(<<"block_trial_lines">>) ->
    Ids = ids("UPDATE lines SET enabled = false, admin_locked = true WHERE is_trial AND enabled RETURNING id", []),
    [catch np_lines:kill_line(I) || I <- Ids],
    ok(length(Ids), [n(length(Ids)), " trial line(s) disabled"]);
tool(<<"unblock_trial_lines">>) ->
    N = q("UPDATE lines SET enabled = true, admin_locked = false WHERE is_trial AND NOT enabled", []), ok(N, [n(N), " trial line(s) enabled"]);
tool(<<"flush_ip_locks">>) -> N = q("UPDATE lines SET lock_ip = '' WHERE lock_ip <> ''", []), ok(N, [n(N), " IP lock(s) removed"]);
tool(<<"flush_country_locks">>) -> N = q("UPDATE lines SET forced_country = '' WHERE forced_country <> ''", []), ok(N, [n(N), " country lock(s) removed"]);
tool(<<"flush_ua_locks">>) -> N = q("UPDATE lines SET lock_ua = '' WHERE lock_ua <> ''", []), ok(N, [n(N), " app (user agent) lock(s) removed"]);
%% anti-block (match days): the proxies limited to some countries take their viewers again / stop taking them (lines with
%% Force proxy keep using them, viewers already watching are not cut); proxies for every country are not touched
tool(<<"anti_block_on">>) -> anti_block(true, " anti-block region(s) turned on");
tool(<<"anti_block_off">>) -> anti_block(false, " anti-block region(s) turned off");
tool(<<"kill_all_connections">>) ->
    Cs = [C || #{<<"conn_id">> := C} <- np_lines:connections(all)],
    [catch np_lines:kill(C) || C <- Cs],
    ok(length(Cs), [n(length(Cs)), " connection(s) closed (players reconnect by themselves)"]);

tool(<<"remove_expired_devices">>) -> N = delete_lines("l.expires_at < now()" ++ device()), ok(N, [n(N), " expired MAG / Enigma2 device(s) deleted"]);
tool(<<"remove_trial_devices">>) -> N = delete_lines("l.is_trial" ++ device()), ok(N, [n(N), " trial MAG / Enigma2 device(s) deleted"]);
tool(<<"flush_device_locks">>) -> N = q("UPDATE devices SET lock_device = false WHERE lock_device", []), ok(N, [n(N), " device lock(s) removed"]);

tool(<<"clear_activity_logs">>) -> N = q("DELETE FROM activity_log", []), ok(N, [n(N), " activity log entries deleted"]);
tool(<<"clear_stream_logs">>) -> N = q("DELETE FROM stream_log", []), ok(N, [n(N), " stream log entries deleted"]);
tool(<<"clear_connection_history">>) -> N = q("DELETE FROM connection_log", []), ok(N, [n(N), " connection history entries deleted"]);
tool(<<"clear_client_logs">>) -> N = q("DELETE FROM client_logs", []), ok(N, [n(N), " client log entries deleted"]);
tool(<<"clear_watch_logs">>) -> N = q("DELETE FROM watch_logs", []), ok(N, [n(N), " watch folder log entries deleted"]);
tool(<<"clear_resale_alerts">>) -> N = q("DELETE FROM resale_alerts", []), ok(N, [n(N), " resale alert(s) deleted"]);
tool(<<"clear_login_flood">>) ->
    Bans = np_lines:bans(),
    [np_lines:unban(Ip) || #{<<"ip">> := Ip} <- Bans],
    ok(length(Bans), [n(length(Bans)), " blocked IP(s) unblocked (failed logins and flood)"]);

tool(<<"flush_blocked_ips">>) -> flush_blocks(<<"ip">>, "blocked IP(s)");
tool(<<"flush_blocked_uas">>) -> flush_blocks(<<"ua">>, "blocked user agent(s)");
tool(<<"flush_blocked_asns">>) -> flush_blocks(<<"asn">>, "blocked ASN(s) / ISP(s)");
tool(<<"flush_blocked_countries">>) -> flush_blocks(<<"country">>, "blocked countr(y/ies)");
tool(<<"force_epg_update">>) -> N = np_epg:import_all(), ok(N, [n(N), " guide source(s) are being updated"]);
tool(<<"clear_cache">>) -> np_cache:bump(), np_cache:ldel(settings), ok(0, "Catalogue cache cleared");
tool(<<"push_settings">>) -> np_admin:ctrl_all("/reload_settings", #{}), ok(0, "Settings sent again to every server");
tool(<<"cleanup_database">>) ->
    %% ids of deleted content in bouquets, deleted servers in channels, deleted bouquets in lines and packages
    B = q("UPDATE bouquets b SET live_ids = ARRAY(SELECT x FROM unnest(b.live_ids) WITH ORDINALITY u(x, i) WHERE EXISTS (SELECT 1 FROM streams s WHERE s.id = x) ORDER BY i), "
          "movie_ids = ARRAY(SELECT x FROM unnest(b.movie_ids) WITH ORDINALITY u(x, i) WHERE EXISTS (SELECT 1 FROM movies m WHERE m.id = x) ORDER BY i), "
          "series_ids = ARRAY(SELECT x FROM unnest(b.series_ids) WITH ORDINALITY u(x, i) WHERE EXISTS (SELECT 1 FROM series s WHERE s.id = x) ORDER BY i) "
          "WHERE EXISTS (SELECT 1 FROM unnest(b.live_ids) x WHERE NOT EXISTS (SELECT 1 FROM streams s WHERE s.id = x)) "
          "OR EXISTS (SELECT 1 FROM unnest(b.movie_ids) x WHERE NOT EXISTS (SELECT 1 FROM movies m WHERE m.id = x)) "
          "OR EXISTS (SELECT 1 FROM unnest(b.series_ids) x WHERE NOT EXISTS (SELECT 1 FROM series s WHERE s.id = x))", []),
    S = q("UPDATE streams t SET server_ids = ARRAY(SELECT x FROM unnest(t.server_ids) WITH ORDINALITY u(x, i) WHERE EXISTS (SELECT 1 FROM servers v WHERE v.id = x) ORDER BY i) "
          "WHERE EXISTS (SELECT 1 FROM unnest(t.server_ids) x WHERE NOT EXISTS (SELECT 1 FROM servers v WHERE v.id = x))", []),
    L = q("UPDATE lines t SET bouquet_ids = ARRAY(SELECT x FROM unnest(t.bouquet_ids) WITH ORDINALITY u(x, i) WHERE EXISTS (SELECT 1 FROM bouquets b WHERE b.id = x) ORDER BY i) "
          "WHERE EXISTS (SELECT 1 FROM unnest(t.bouquet_ids) x WHERE NOT EXISTS (SELECT 1 FROM bouquets b WHERE b.id = x))", []),
    P = q("UPDATE packages t SET bouquet_ids = ARRAY(SELECT x FROM unnest(t.bouquet_ids) WITH ORDINALITY u(x, i) WHERE EXISTS (SELECT 1 FROM bouquets b WHERE b.id = x) ORDER BY i) "
          "WHERE EXISTS (SELECT 1 FROM unnest(t.bouquet_ids) x WHERE NOT EXISTS (SELECT 1 FROM bouquets b WHERE b.id = x))", []),
    np_cache:bump(),
    ok(B + S + L + P, [n(B), " bouquet(s), ", n(S), " channel(s), ", n(L), " line(s) and ", n(P), " package(s) cleaned"]).

flush_blocks(Kind, What) ->
    N = q("DELETE FROM blocks WHERE kind = $1", [Kind]),
    np_blocks:push(),
    ok(N, [n(N), " ", What, " removed"]).

%% "Dune (2021)" -> name "Dune", year 2021
years(T, What) ->
    N = q(["UPDATE ", T, " SET year = substring(name from '\\(((?:19|20)[0-9]{2})\\)\\s*$')::int, "
           "name = btrim(regexp_replace(name, '\\s*\\(((?:19|20)[0-9]{2})\\)\\s*$', '')) WHERE name ~ '\\(((19|20)[0-9]{2})\\)\\s*$' "
           "AND btrim(regexp_replace(name, '\\s*\\(((?:19|20)[0-9]{2})\\)\\s*$', '')) <> ''"], []),
    np_cache:bump(),
    ok(N, [n(N), " ", What, ": year moved from the name to the year field"]).

%% TMDB info in the background (a few per second): missing info only, or a full refresh of the linked ones
tmdb(Type, T, Where, Refresh) ->
    case np_tmdb:enabled() of
        false -> {error, <<"Add a TMDB API key in Settings > Integrations first">>};
        true ->
            Rows = np_db:rows(iolist_to_binary(["SELECT id, name, year, tmdb_id, tmdb_language FROM ", T, " WHERE ", Where, " ORDER BY id"]), []),
            Lang = np_util:ss(<<"tmdb_language">>),
            spawn(fun() -> tmdb_rows(Type, T, Rows, Refresh, Lang, 0) end),
            ok(length(Rows), [n(length(Rows)), " item(s) are being matched with TMDB in the background (about 4 per second)"])
    end.

tmdb_rows(_, _, [], _, _, Done) -> np_cache:bump(), Done;
tmdb_rows(Type, T, [R | Rest], Refresh, Lang0, Done) ->
    Lang = case maps:get(<<"tmdb_language">>, R, <<>>) of <<>> -> Lang0; RL -> RL end,
    Ok = case T of
             %% a series also gets its seasons and the info of its episodes
             "series" -> case catch np_tmdb:fill_series(maps:get(<<"id">>, R), Refresh) of #{} -> 1; _ -> 0 end;
             _ ->
                 D = case R of
                         #{<<"tmdb_id">> := Id} when is_integer(Id) -> try np_tmdb:details(Type, Id, Lang) catch _:_ -> undefined end;
                         #{<<"name">> := Name} -> np_tmdb:best(Type, Name, maps:get(<<"year">>, R, null), Lang)
                     end,
                 case D of
                     #{<<"tmdb_id">> := _} -> catch np_tmdb:save(T, maps:get(<<"id">>, R), D, Refresh), 1;
                     _ -> 0
                 end
         end,
    timer:sleep(250),
    tmdb_rows(Type, T, Rest, Refresh, Lang0, Done + Ok).

anti_block(On, Msg) ->
    N = q("UPDATE proxy_regions SET enabled = $1 WHERE enabled <> $1", [On]),
    np_cluster:push_proxies(),
    ok(N, [n(N), Msg]).
