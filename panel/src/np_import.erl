-module(np_import).
%% Import the database of another panel (XC_VM / XUI.one) over SSH, or from one of its backups opened by np_backup.
%% Read-only on the source (SELECT only), nothing is started here: channels come in on demand with timeshift off,
%% EPG sources and providers disabled. Every imported row keeps an import_ref, so running it again updates instead of duplicating.
-export([analyze/1, start/2, job/1, jobs/0, kinds/0, inspect_local/0, local_counts/0, strip_drm/1]).

-define(BATCH, 500).
-define(DETECT_SQL, "SELECT JSON_OBJECT('db', table_schema) FROM information_schema.tables WHERE table_name IN ('streams', 'streams_categories', 'lines') "
                    "GROUP BY table_schema HAVING COUNT(*) = 3 ORDER BY FIELD(table_schema, 'xtream_iptvpro', 'xui', 'xc_vm') DESC, table_schema LIMIT 1").
-define(KINDS, [<<"proxies">>, <<"epg">>, <<"providers">>, <<"categories">>, <<"live">>, <<"movies">>, <<"series">>, <<"episodes">>,
                <<"created">>, <<"bouquets">>, <<"watch">>, <<"packages">>, <<"groups">>, <<"resellers">>, <<"lines">>]).

kinds() -> ?KINDS.

%% ---------- public ----------
analyze(B0) ->
    with_conn(B0, fun(C) ->
        maybe
            {ok, B, Who} ?= resolve(C, B0),
            Cmd = cmd(B),
            {ok, Ts} ?= tables(C, Cmd),
            {ok, M} ?= analysis(C, Cmd, Ts),
            {ok, M#{<<"db">> => db(B), <<"access">> => Who}}
        end
    end).

%% the backup restored in the private MariaDB: its panel database, main server address (same import refs as an SSH import), analysis
inspect_local() ->
    maybe
        {ok, [#{<<"db">> := Db} | _]} ?= query(local, {local, <<"information_schema">>}, ?DETECT_SQL, fun(R, A) -> A ++ R end, []),
        Cmd = {local, Db},
        {ok, Ts} ?= tables(local, Cmd),
        {ok, M} ?= analysis(local, Cmd, Ts),
        Ident = case lists:member(<<"servers">>, Ts) andalso
                     query(local, Cmd, "SELECT JSON_OBJECT('ip', server_ip) FROM servers WHERE is_main = 1 ORDER BY id LIMIT 1", fun(R, A) -> A ++ R end, []) of
                    {ok, [#{<<"ip">> := Ip} | _]} when is_binary(Ip), Ip =/= <<>> -> Ip;
                    _ -> <<"backup">>
                end,
        {ok, Db, Ident, M#{<<"db">> => Db}}
    else
        {ok, []} -> {error, <<"This file is not an XC_VM / XUI.one database backup">>};
        E -> E
    end.

analysis(C, Cmd, Ts) ->
    case lists:member(<<"streams">>, Ts) andalso lists:member(<<"streams_categories">>, Ts) of
        false -> {error, <<"This database does not look like an XC_VM / XUI.one panel (no streams tables)">>};
        true ->
            case query(C, Cmd, count_sql(Ts), fun(R, A) -> A ++ R end, []) of
                {ok, [M]} -> {ok, M#{<<"kinds">> => [K || K <- ?KINDS, available(K, Ts)]}};
                {ok, _} -> {error, <<"The source gave no answer">>};
                E -> E
            end
    end.

start(B, U) ->
    Mode = maps:get(<<"mode">>, B, <<"merge">>),
    case {whereis(np_import), Mode, maps:get(<<"confirm">>, B, <<>>)} of
        {undefined, <<"replace">>, C} when C =/= <<"REPLACE">> ->
            {error, <<"Type REPLACE to confirm: the current content and customers of this panel are deleted">>};
        {undefined, M, _} when M =:= <<"merge">>; M =:= <<"replace">> ->
            Kinds = [K || K <- maps:get(<<"kinds">>, B, ?KINDS), lists:member(K, ?KINDS)],
            Me = self(), Ref = make_ref(),
            {Pid, Mon} = spawn_monitor(fun() -> boot(Me, Ref, B, Kinds, U) end),
            receive
                {Ref, R} -> erlang:demonitor(Mon, [flush]), R;
                {'DOWN', Mon, _, _, _} -> {error, <<"The import could not start (source unreachable or not an XC_VM database)">>}
            after 40000 -> exit(Pid, kill), {error, <<"The source did not answer in time">>}
            end;
        {undefined, _, _} -> {error, <<"Unknown import mode">>};
        _ -> {error, <<"An import is already running">>}
    end.

-define(LOCAL_SQL,
        "SELECT json_build_object('lines', (SELECT count(*) FROM lines), 'resellers', (SELECT count(*) FROM users WHERE role = 'reseller'), "
        "'devices', (SELECT count(*) FROM devices), 'live', (SELECT count(*) FROM streams), 'movies', (SELECT count(*) FROM movies), "
        "'series', (SELECT count(*) FROM series), 'episodes', (SELECT count(*) FROM episodes), 'bouquets', (SELECT count(*) FROM bouquets), "
        "'packages', (SELECT count(*) FROM packages), 'categories', (SELECT count(*) FROM categories), "
        "'epg', (SELECT count(*) FROM epg_sources), 'providers', (SELECT count(*) FROM providers))").

%% what this panel already holds (the import page offers "differences only" or "replace" when it is not empty)
local_counts() ->
    {ok, J} = np_db:json(?LOCAL_SQL, []),
    json:decode(J).

%% "replace": a full backup first (nothing is deleted if it fails), customers disconnected, channels stopped, then every
%% content and customer row goes; admins, servers and settings stay. Recording files stay on disk (the backup brings their
%% movies back). Engines follow through sync_log.
replace(Id) ->
    stage(Id, <<"backup">>),
    case np_dbbackup:create() of
        {ok, Name} -> logl(Id, ["backup ", Name, " saved before replacing (Backups page: restore it to go back)"]);
        {error, E} -> throw({source, iolist_to_binary(["the backup before replacing failed, nothing was deleted: ", E])})
    end,
    stage(Id, <<"wipe">>),
    Before = local_counts(),
    _ = [catch np_lines:kill_line(L) || L <- lists:usort([np_util:int(maps:get(<<"line_id">>, C, 0)) || C <- np_live:all()]), L > 0],
    _ = [catch np_admin:ctrl_all("/control", #{<<"action">> => <<"stop">>, <<"id">> => np_util:int(S)}) || S <- maps:keys(np_stats:streams())],
    case np_db:q("DO $$ BEGIN DELETE FROM lines; DELETE FROM devices; DELETE FROM users WHERE role = 'reseller'; "
                 "DELETE FROM member_groups g WHERE g.import_ref IS NOT NULL AND NOT g.is_admin AND NOT EXISTS (SELECT 1 FROM users u WHERE u.group_id = g.id); "
                 "DELETE FROM packages; DELETE FROM bouquets; DELETE FROM episodes; DELETE FROM series; DELETE FROM movies; DELETE FROM streams; "
                 "DELETE FROM categories; DELETE FROM epg_sources; DELETE FROM providers; DELETE FROM source_proxies; END $$", []) of
        {error, _} = Err -> throw({db, Err});
        _ -> ok
    end,
    np_cache:bump(),
    logl(Id, ["deleted before the import: ", lists:join(", ", [[integer_to_binary(N), " ", K] || {K, N} <- lists:sort(maps:to_list(Before)), N > 0])]).

job(Id) -> settle(), np_db:json("SELECT to_jsonb(j) FROM import_jobs j WHERE id = $1", [Id]).
jobs() -> settle(), np_db:json("SELECT coalesce(json_agg(j ORDER BY j.id DESC), '[]') FROM (SELECT id, source, kinds, mode, status, stage, counts, created_at, finished_at FROM import_jobs ORDER BY id DESC LIMIT 20) j", []).

%% a job left "running" with no import process (panel restarted, or a backup taken during an import was restored)
settle() ->
    _ = whereis(np_import) =:= undefined andalso
        np_db:q("UPDATE import_jobs SET status = 'failed', stage = '', finished_at = now(), "
                "log = right(log || to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"') || '  stopped: the panel restarted or a backup was restored' || chr(10), 30000) "
                "WHERE status = 'running'", []),
    ok.

%% ---------- job ----------
boot(Parent, Ref, B0 = #{<<"backup">> := true}, Kinds, U) ->
    case np_backup:source() of
        {error, E} -> Parent ! {Ref, {error, E}};
        {ok, Db, Ident, Name} ->
            Cmd = {local, Db},
            case tables(local, Cmd) of
                {error, E} -> Parent ! {Ref, {error, E}};
                {ok, Ts} -> launch(Parent, Ref, {local, Cmd, Ts}, iolist_to_binary(["backup ", Name, " / ", Db]),
                                   prefix(#{<<"host">> => Ident, <<"db">> => Db}), Kinds, U, mode(B0))
            end
    end;
boot(Parent, Ref, B0, Kinds, U) ->
    case conn(B0) of
        {error, E} -> Parent ! {Ref, {error, E}};
        {ok, C} ->
            {B, Cmd} = case resolve(C, B0) of {ok, B1, _} -> {B1, cmd(B1)}; Err -> {B0, Err} end,
            case case Cmd of {error, _} -> Cmd; _ -> tables(C, Cmd) end of
                {error, E} -> ssh:close(C), Parent ! {Ref, {error, E}};
                {ok, Ts} -> launch(Parent, Ref, {C, Cmd, Ts}, iolist_to_binary([maps:get(<<"host">>, B), " / ", db(B)]), prefix(B), Kinds, U, mode(B0))
            end
    end.

mode(B) -> maps:get(<<"mode">>, B, <<"merge">>).

launch(Parent, Ref, {C, Cmd, Ts}, Src, Prefix, Kinds, U, Mode) ->
    try register(np_import, self()) of
        true ->
            {ok, _, _, [{Id}]} = np_db:q("INSERT INTO import_jobs(source, kinds, started_by, mode) VALUES ($1, $2, $3, $4) RETURNING id",
                                         [Src, Kinds, maps:get(<<"id">>, U, null), Mode]),
            Parent ! {Ref, {ok, Id}},
            run(Id, #{conn => C, cmd => Cmd, tables => Ts, prefix => Prefix, job => Id, mode => Mode}, Kinds)
    catch error:badarg -> close(C), Parent ! {Ref, {error, <<"An import is already running">>}}
    end.

close(local) -> ok;
close(C) -> ssh:close(C).

run(Id, Ctx, Kinds) ->
    try
        _ = maps:get(mode, Ctx) =:= <<"replace">> andalso replace(Id) =:= ok,
        lists:foreach(fun(K) ->
            case available(K, maps:get(tables, Ctx)) of
                true -> stage(Id, K), step(K, Ctx);
                false -> logl(Id, [K, ": not in this database, skipped"])
            end
        end, [K || K <- ?KINDS, lists:member(K, Kinds)]),
        np_cache:bump(),
        np_db:q("UPDATE import_jobs SET status = 'done', stage = '', finished_at = now() WHERE id = $1", [Id])
    catch Class:Why:St ->
        logger:error("import ~p failed: ~p:~p ~p", [Id, Class, Why, St]),
        logl(Id, ["stopped: ", why(Why)]),
        np_db:q("UPDATE import_jobs SET status = 'failed', finished_at = now() WHERE id = $1", [Id])
    after
        close(maps:get(conn, Ctx))
    end.

why({source, M}) -> M;
why({db, {error, {error, _, _, _, M, _}}}) -> M;
why(_) -> <<"internal error (see the panel log)">>.

stage(Id, K) -> np_db:q("UPDATE import_jobs SET stage = $2 WHERE id = $1", [Id, K]).
logl(Id, Msg) ->
    L = iolist_to_binary([calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}]), "  ", Msg, "\n"]),
    np_db:q("UPDATE import_jobs SET log = right(log || $2, 30000) WHERE id = $1", [Id, L]).

count(Id, K, Read, New, Skip) ->
    np_db:q("UPDATE import_jobs SET counts = counts || jsonb_build_object($2::text, jsonb_build_object('read', $3::int, 'new', $4::int, 'skipped', $5::int)) WHERE id = $1",
            [Id, K, Read, New, Skip]).

%% XC VM / XUI watch folders (movies / series, same server, categories, bouquets and options) and their genre -> category map;
%% a folder already watched here (same server and path) is left as it is, a genre already mapped here keeps its category
step(<<"watch">>, #{conn := C, cmd := Cmd, prefix := P, job := Id}) ->
    Cols = src_cols(C, Cmd, "watch_folders"),
    Srv = server_map(C, Cmd),
    O = fun(K, Col) -> [", '", K, "', ", opt(Cols, Col)] end,
    Sql = ["SELECT JSON_OBJECT('id', id, 'type', type, 'dir', directory, 'srv', server_id", O("cat", "category_id"), O("bq", "bouquets"), O("on", "active"),
           O("del", "delete_missing"), O("notmdb", "disable_tmdb"), O("inm", "ignore_no_match"), O("subs", "auto_subtitles"), O("fbq", "fb_bouquets"),
           O("fbc", "fb_category_id"), O("ext", "allowed_extensions"), O("lang", "language"), O("up", "auto_upgrade"), O("fbt", "fallback_title"),
           O("dup", "duplicate_tmdb"), ") FROM watch_folders WHERE type IN ('movie', 'series') ORDER BY id"],
    Refs = fun(V) -> [ref(P, I) || I <- ids(V), I =/= <<"0">>] end,
    One = fun(V) -> case Refs(V) of [R | _] -> R; [] -> null end end,
    Tr = fun(R) ->
             Kind = s(R, <<"type">>),
             Dir = string:trim(s(R, <<"dir">>), trailing, "/"),
             case maps:get(s(R, <<"srv">>), Srv, null) of
                 Sv when Sv =/= null, Dir =/= <<>> ->
                     #{<<"ref">> => ref(P, g(R, <<"id">>)), <<"kind">> => Kind, <<"srv">> => Sv, <<"path">> => Dir,
                       <<"name">> => iolist_to_binary([case Kind of <<"movie">> -> "Movies: "; _ -> "Series: " end, filename:basename(Dir)]),
                       <<"cat">> => One(g(R, <<"cat">>)), <<"bq">> => Refs(g(R, <<"bq">>)), <<"fbc">> => One(g(R, <<"fbc">>)), <<"fbq">> => Refs(g(R, <<"fbq">>)),
                       <<"lang">> => s(R, <<"lang">>), <<"tmdb">> => int(g(R, <<"notmdb">>), 0) =/= 1, <<"on">> => int(g(R, <<"on">>), 1) =:= 1,
                       <<"del">> => int(g(R, <<"del">>), 0) =:= 1, <<"inm">> => int(g(R, <<"inm">>), 0) =:= 1, <<"subs">> => int(g(R, <<"subs">>), 1) =:= 1,
                       <<"up">> => int(g(R, <<"up">>), 1) =:= 1, <<"fbt">> => int(g(R, <<"fbt">>), 1) =:= 1, <<"dup">> => int(g(R, <<"dup">>), 0) =:= 1,
                       <<"ext">> => lists:usort([string:lowercase(E) || E <- strings(g(R, <<"ext">>)), E =/= <<>>])};
                 _ -> skip
             end
         end,
    Pg = "WITH x AS (SELECT * FROM jsonb_to_recordset($1::text::jsonb) AS x(ref text, kind text, srv bigint, path text, name text, cat text, bq text[], "
         "fbc text, fbq text[], lang text, tmdb boolean, \"on\" boolean, del boolean, inm boolean, subs boolean, up boolean, fbt boolean, dup boolean, ext text[])), "
         "y AS (SELECT x.*, (SELECT id FROM categories c WHERE c.import_ref = x.cat) AS cid, (SELECT id FROM categories c WHERE c.import_ref = x.fbc) AS fcid, "
         "  ARRAY(SELECT b.id FROM unnest(x.bq) v JOIN bouquets b ON b.import_ref = v) AS bids, "
         "  ARRAY(SELECT b.id FROM unnest(x.fbq) v JOIN bouquets b ON b.import_ref = v) AS fbids FROM x), "
         "u AS (UPDATE watch_folders w SET category_id = y.cid, bouquet_ids = y.bids, fb_category_id = y.fcid, fb_bouquet_ids = y.fbids, language = y.lang, "
         "  use_tmdb = y.tmdb, delete_missing = y.del, ignore_no_match = y.inm, auto_subtitles = y.subs, auto_upgrade = y.up, fallback_title = y.fbt, "
         "  duplicate_tmdb = y.dup, extensions = y.ext FROM y WHERE w.import_ref = y.ref RETURNING w.id) "
         "INSERT INTO watch_folders(name, server_id, path, kind, category_id, bouquet_ids, fb_category_id, fb_bouquet_ids, language, use_tmdb, enabled, "
         "  delete_missing, ignore_no_match, auto_subtitles, auto_upgrade, fallback_title, duplicate_tmdb, extensions, import_ref) "
         "SELECT y.name, y.srv, y.path, y.kind, y.cid, y.bids, y.fcid, y.fbids, y.lang, y.tmdb, y.\"on\", y.del, y.inm, y.subs, y.up, y.fbt, y.dup, y.ext, y.ref FROM y "
         "WHERE NOT EXISTS (SELECT 1 FROM watch_folders w WHERE w.import_ref = y.ref OR (w.server_id = y.srv AND rtrim(w.path, '/') = y.path))",
    case query(C, Cmd, Sql, fun(Rows, A) -> A ++ Rows end, []) of
        {ok, Rows} ->
            Clean = [X || Row <- Rows, X <- [try Tr(Row) catch _:_ -> skip end], X =/= skip],
            N = case Clean of [] -> 0; _ -> case np_db:q(Pg, [np_util:enc(Clean)]) of {ok, N0} -> N0; {ok, N0, _, _} -> N0; E -> error({db, E}) end end,
            G = watch_genres(C, Cmd, P),
            count(Id, <<"watch">>, length(Rows), N, length(Rows) - length(Clean)),
            logl(Id, ["watch folders: ", integer_to_binary(length(Rows)), " read, ", integer_to_binary(N), " new, ",
                      integer_to_binary(length(Rows) - length(Clean)), " skipped (server not in NexPanel); genres mapped: ", integer_to_binary(G)]);
        {error, E} -> throw({source, iolist_to_binary(["watch folders: ", E])})
    end;
%% lines, then their boxes: MAG (mag_devices) and Enigma2 (enigma2_devices) go to MAG / Enigma2 devices, on their line
step(<<"lines">>, Ctx = #{tables := Ts}) ->
    rows(<<"lines">>, Ctx),
    _ = [rows(K, Ctx) || {K, T} <- [{<<"mag">>, <<"mag_devices">>}, {<<"enigma2">>, <<"enigma2_devices">>}], lists:member(T, Ts)],
    ok;
step(K, Ctx) -> rows(K, Ctx).

%% one kind: stream the source rows, transform, upsert by batch
rows(K, Ctx = #{conn := C, cmd := Cmd, prefix := P, job := Id}) ->
    {Sql, Tr, Pg, Table} = spec(K, Ctx),
    F = fun(Rows, {R0, N0, S0, All}) ->
            Clean = [X || Row <- Rows, X <- [safe_tr(Tr, Row, P)], X =/= skip],
            {N, S} = case Clean of [] -> {0, 0}; _ -> upsert(Table, Pg, Clean) end,
            Acc = {R0 + length(Rows), N0 + N, S0 + S + length(Rows) - length(Clean), keep(K, Clean, All)},
            {R1, N1, S1, _} = Acc,
            count(Id, K, R1, N1, S1),
            Acc
        end,
    case query(C, Cmd, Sql, F, {0, 0, 0, []}) of
        {ok, {R, N, S, All}} ->
            after_step(K, All, P),
            count(Id, K, R, N, S),
            logl(Id, [K, ": ", integer_to_binary(R), " read, ", integer_to_binary(N), " new, ", integer_to_binary(S), " skipped", why_skip(K, S)]);
        {error, E} -> throw({source, iolist_to_binary([K, ": ", E])})
    end.

why_skip(_, 0) -> <<>>;
why_skip(<<"episodes">>, _) -> <<" (same season and episode twice in the series, or series missing)">>;
why_skip(<<"groups">>, _) -> <<" (administrator groups are not imported)">>;
why_skip(K, _) when K =:= <<"lines">>; K =:= <<"resellers">> -> <<" (username already used in NexPanel)">>;
why_skip(K, _) when K =:= <<"mag">>; K =:= <<"enigma2">> -> <<" (line not imported, MAC address not valid, or already used in NexPanel)">>;
why_skip(_, _) -> <<" (incomplete in the source)">>.

safe_tr(Tr, Row, P) -> try Tr(Row, P) catch _:_ -> skip end.

box_mac(V) ->
    case np_devices:mac(V) of
        bad -> try np_devices:mac(base64:decode(V)) catch _:_ -> bad end;
        M -> M
    end.

%% small kinds keep their rows for a second pass (parents, sub-groups)
keep(K, Clean, All) when K =:= <<"groups">>; K =:= <<"resellers">> -> All ++ Clean;
keep(<<"series">>, Clean, All) -> All ++ [maps:with([<<"ref">>, <<"seasons">>], X) || X <- Clean, maps:get(<<"seasons">>, X, []) =/= []];
keep(_, _, All) -> All.

upsert(Table, Pg, Rows) ->
    J = np_util:enc(Rows),
    New = case np_db:q(Pg, [J]) of
              {ok, N} -> N;
              {ok, N, _, _} -> N;
              E -> error({db, E})
          end,
    Missing = np_db:val(["SELECT count(*)::int FROM jsonb_array_elements($1::text::jsonb) r WHERE NOT EXISTS (SELECT 1 FROM ", Table,
                         " t WHERE t.import_ref = r->>'ref')"], [J]),
    {New, Missing}.

after_step(<<"groups">>, Rows, _) when Rows =/= [] ->
    np_db:q("UPDATE member_groups g SET subgroup_ids = ARRAY(SELECT s.id FROM unnest(x.subs) e(v) JOIN member_groups s ON s.import_ref = e.v) "
            "FROM jsonb_to_recordset($1::text::jsonb) AS x(ref text, subs text[]) WHERE g.import_ref = x.ref", [np_util:enc(Rows)]);
after_step(<<"resellers">>, Rows, _) when Rows =/= [] ->
    np_db:q("UPDATE users u SET parent_id = p.id FROM jsonb_to_recordset($1::text::jsonb) AS x(ref text, oref text) "
            "JOIN users p ON p.import_ref = x.oref WHERE u.import_ref = x.ref AND p.id <> u.id", [np_util:enc(Rows)]),
    np_apikeys:fill_reseller_keys();
after_step(<<"series">>, Rows, _) when Rows =/= [] ->
    np_db:q("INSERT INTO seasons(series_id, season, name, overview, poster, air_date) "
            "SELECT z.id, x2.season, coalesce(x2.name, ''), coalesce(x2.overview, ''), coalesce(x2.poster, ''), coalesce(x2.air_date, '') "
            "FROM jsonb_to_recordset($1::text::jsonb) AS x(ref text, seasons jsonb) JOIN series z ON z.import_ref = x.ref "
            "CROSS JOIN LATERAL jsonb_to_recordset(x.seasons) AS x2(season int, name text, overview text, poster text, air_date text) "
            "ON CONFLICT (series_id, season) DO UPDATE SET name = EXCLUDED.name, overview = EXCLUDED.overview, poster = EXCLUDED.poster, air_date = EXCLUDED.air_date",
            [np_util:enc(Rows)]);
after_step(_, _, _) -> ok.

%% ---------- kinds: source SELECT (one JSON object per line), transform, Postgres upsert ----------
-define(OPT(Key), "(SELECT o.value FROM streams_options o JOIN streams_arguments a ON a.id = o.argument_id WHERE o.stream_id = s.id AND a.argument_key = '" Key "' LIMIT 1)").
-define(JV(Path), "JSON_VALUE(IF(JSON_VALID(movie_properties), movie_properties, '{}'), '$." Path "')").
-define(JE(Path), "JSON_EXTRACT(IF(JSON_VALID(movie_properties), movie_properties, '{}'), '$." Path "')").
%% movie / episode extras: all categories, added date, direct source / proxy, subtitles, server of a file without "s:N:" in its source
-define(VOD_EXTRA(Cols), ["'cats', category_id, 'added', ", opt(Cols, "added"), ", 'ds', ", opt(Cols, "direct_source"), ", 'dp', ", opt(Cols, "direct_proxy"),
                          ", 'subs', ", opt(Cols, "movie_subtitles"), ", 'ss', (SELECT server_id FROM streams_servers WHERE stream_id = streams.id ORDER BY server_id LIMIT 1)"]).

spec(<<"proxies">>, _) ->
    {"SELECT JSON_OBJECT('id', id, 'name', name, 'type', type, 'host', host, 'port', port, 'user', username, 'pass', password, 'en', enabled) FROM source_proxies ORDER BY id",
     fun(R, P) -> #{<<"ref">> => ref(P, g(R, <<"id">>)), <<"name">> => s(R, <<"name">>), <<"url">> => proxy_url(R), <<"enabled">> => g(R, <<"en">>) =:= 1} end,
     up("source_proxies", "ref text, name text, url text, enabled boolean", "name = x.name, url = x.url",
        "name, url, enabled", "x.name, x.url, x.enabled"), "source_proxies"};

spec(<<"epg">>, _) ->
    {"SELECT JSON_OBJECT('id', id, 'name', epg_name, 'url', epg_file) FROM epg ORDER BY id",
     fun(R, P) -> #{<<"ref">> => ref(P, g(R, <<"id">>)), <<"name">> => s(R, <<"name">>), <<"url">> => s(R, <<"url">>)} end,
     up("epg_sources", "ref text, name text, url text", "name = x.name, url = x.url", "name, url, enabled", "x.name, x.url, true"), "epg_sources"};

spec(<<"providers">>, _) ->
    {"SELECT JSON_OBJECT('id', id, 'name', name, 'ip', ip, 'port', port, 'user', username, 'pass', password, 'ssl', `ssl`, 'hls', hls) FROM providers ORDER BY id",
     fun(R, P) ->
         Url = iolist_to_binary([case g(R, <<"ssl">>) of 1 -> "https://"; _ -> "http://" end, s(R, <<"ip">>), ":", integer_to_binary(int(g(R, <<"port">>), 80))]),
         #{<<"ref">> => ref(P, g(R, <<"id">>)), <<"name">> => s(R, <<"name">>), <<"url">> => Url, <<"username">> => s(R, <<"user">>),
           <<"password">> => s(R, <<"pass">>), <<"output">> => case g(R, <<"hls">>) of 1 -> <<"m3u8">>; _ -> <<"ts">> end}
     end,
     up("providers", "ref text, name text, url text, username text, password text, output text",
        "name = x.name, url = x.url, username = x.username, password = x.password", "name, url, username, password, output, enabled",
        "x.name, x.url, x.username, x.password, x.output, false"), "providers"};

%% XC VM / XUI "adult content" comes along; a re-import only turns it on
%% XUI / XC VM number the radio categories apart (1, 2...): here they are live categories, placed after the live ones like in the apps
spec(<<"categories">>, #{conn := C, cmd := Cmd}) ->
    {["SELECT JSON_OBJECT('id', id, 'type', category_type, 'name', category_name, 'sort', CASE WHEN category_type = 'radio' THEN cat_order + "
      "(SELECT COALESCE(MAX(l.cat_order), 0) FROM streams_categories l WHERE l.category_type = 'live') ELSE cat_order END, 'adult', ",
      opt(src_cols(C, Cmd, "streams_categories"), "is_adult"), ") FROM streams_categories ORDER BY id"],
     fun(R, P) ->
         Kind = case s(R, <<"type">>) of <<"movie">> -> <<"movie">>; <<"series">> -> <<"series">>; _ -> <<"live">> end,
         #{<<"ref">> => ref(P, g(R, <<"id">>)), <<"kind">> => Kind, <<"name">> => s(R, <<"name">>), <<"sort">> => int(g(R, <<"sort">>), 0),
           <<"adult">> => int(g(R, <<"adult">>), 0) =:= 1}
     end,
     up("categories", "ref text, kind text, name text, sort int, adult boolean", "kind = x.kind, name = x.name, sort = x.sort, is_adult = t.is_adult OR x.adult",
        "kind, name, sort, is_adult", "x.kind, x.name, x.sort, x.adult"),
     "categories"};

spec(<<"live">>, #{conn := Cn, cmd := Cmd}) ->
    Srv = server_map(Cn, Cmd),
    {["SELECT JSON_OBJECT('id', s.id, 't', s.type, 'n', s.stream_display_name, 'cat', s.category_id, 'src', s.stream_source, 'logo', s.stream_icon, "
      "'epg', s.channel_id, 'esrc', s.epg_id, 'elang', s.epg_lang, 'ord', s.`order`, 'notes', s.notes, 'arch', s.tv_archive_duration, 'arsv', s.tv_archive_server_id, 'arst', s.auto_restart, 'ua', ", ?OPT("user_agent"), ", 'px', ", ?OPT("proxy"),
      ", 'pid', ", ?OPT("proxy_id"), ", 'hd', ", ?OPT("headers"), ", 'srv', (SELECT COUNT(*) FROM streams_servers ss WHERE ss.stream_id = s.id)) "
      "FROM streams s WHERE s.type IN (1, 4) ORDER BY s.id"],
     fun(R, P) -> live_row(R, P, Srv) end,
     "WITH x AS (SELECT * FROM jsonb_to_recordset($1::text::jsonb) AS x(ref text, name text, type text, cat text, sources text[], keys text, ua text, "
     "headers text, pref text, purl text, epg text, esrc text, elang text, logo text, sort int, notes text, arch int, arsv bigint, arst jsonb, enabled boolean)), "
     "px AS (INSERT INTO source_proxies(name, url, import_ref) SELECT DISTINCT ON (x.pref) 'Imported proxy', x.purl, x.pref FROM x "
     "  WHERE x.purl <> '' AND NOT EXISTS (SELECT 1 FROM source_proxies p WHERE p.import_ref = x.pref) ON CONFLICT DO NOTHING RETURNING id, import_ref), "
     "y AS (SELECT x.*, (SELECT id FROM categories c WHERE c.import_ref = x.cat) AS cid, (SELECT id FROM epg_sources e WHERE e.import_ref = x.esrc) AS eid, "
     "  coalesce((SELECT id FROM source_proxies p WHERE p.import_ref = x.pref), (SELECT id FROM px WHERE px.import_ref = x.pref)) AS pid FROM x), "
     "u AS (UPDATE streams s SET name = y.name, stream_type = y.type, category_id = y.cid, sources = y.sources, drm_keys = y.keys, user_agent = y.ua, "
     "  headers = y.headers, proxy_id = y.pid, epg_channel_id = y.epg, epg_source_id = y.eid, epg_lang = coalesce(y.elang, ''), "
     "  epg_auto = CASE WHEN y.eid IS NOT NULL AND coalesce(y.epg, '') <> '' THEN 'manual' ELSE s.epg_auto END, "
     "  logo = y.logo, sort = y.sort, notes = y.notes, auto_restart = coalesce(y.arst, s.auto_restart), "
     %% XC VM timeshift (duration + recording server) is turned on here too; never turned off by a new import
     "  tv_archive = s.tv_archive OR (y.arch > 0 AND y.arsv IS NOT NULL), "
     "  tv_archive_days = CASE WHEN y.arch > 0 THEN y.arch ELSE s.tv_archive_days END, "
     "  archive_server_id = CASE WHEN y.arch > 0 AND y.arsv IS NOT NULL THEN y.arsv ELSE s.archive_server_id END FROM y WHERE s.import_ref = y.ref RETURNING s.id) "
     "INSERT INTO streams(name, stream_type, category_id, sources, drm_keys, user_agent, headers, proxy_id, epg_channel_id, epg_source_id, epg_lang, epg_auto, logo, sort, notes, "
     "  always_on, enabled, tv_archive, tv_archive_days, archive_server_id, auto_restart, import_ref) "
     "SELECT y.name, y.type, y.cid, y.sources, y.keys, y.ua, y.headers, y.pid, y.epg, y.eid, coalesce(y.elang, ''), "
     "  CASE WHEN y.eid IS NOT NULL AND coalesce(y.epg, '') <> '' THEN 'manual' ELSE '' END, y.logo, y.sort, y.notes, false, y.enabled, "
     "  y.arch > 0 AND y.arsv IS NOT NULL, y.arch, y.arsv, coalesce(y.arst, '{}'), y.ref FROM y "
     "WHERE NOT EXISTS (SELECT 1 FROM streams s WHERE s.import_ref = y.ref) ON CONFLICT DO NOTHING", "streams"};

spec(<<"movies">>, #{conn := C, cmd := Cmd}) ->
    tmdb_settings(C, Cmd),
    Cols = src_cols(C, Cmd, "streams"),
    Srv = server_map(C, Cmd),
    {["SELECT JSON_OBJECT('id', id, 'n', stream_display_name, 'cat', category_id, 'src', stream_source, 'c', target_container, 'year', ", opt(Cols, "year"),
      ", 'rating', ", opt(Cols, "rating"), ", 'tmdb', ", opt(Cols, "tmdb_id"), ", 'img', ", ?JV("movie_image"), ", 'cover', ", ?JV("cover_big"), ", 'plot', ", ?JV("plot"),
      ", 'desc', ", ?JV("description"), ", 'genre', ", ?JV("genre"), ", 'dur', ", ?JV("duration_secs"), ", 'rd', ", ?JV("release_date"), ", ", ?VOD_EXTRA(Cols),
      ", 'on', ", ?JV("o_name"), ", 'bd', ", ?JE("backdrop_path"), ", 'yt', ", ?JV("youtube_trailer"), ", 'dir', ", ?JV("director"), ", 'cast', ", ?JV("cast"),
      ", 'act', ", ?JV("actors"), ", 'cty', ", ?JV("country"), ", 'age', ", ?JV("age"), ", 'mpaa', ", ?JV("mpaa_rating"), ", 'tl', ", opt(Cols, "tmdb_language"),
      ") FROM streams WHERE type = 2 ORDER BY id"],
     fun(R, P) -> movie_row(R, P, Srv) end,
     "WITH x AS (SELECT * FROM jsonb_to_recordset($1::text::jsonb) AS x(ref text, name text, cat text, source text, container text, poster text, "
     "plot text, year int, rating numeric, dur int, genre text, tmdb int, cats text[], added bigint, direct boolean, subs jsonb, srv bigint, "
     "oname text, backdrop text, trailer text, director text, cast_names text, country text, age text, lang text, release_date text)), "
     "y AS (SELECT x.*, (SELECT id FROM categories c WHERE c.import_ref = x.cat) AS cid, "
     "  ARRAY(SELECT c.id FROM unnest(x.cats) v JOIN categories c ON c.import_ref = v) AS cids FROM x), "
     "u AS (UPDATE movies m SET name = y.name, category_id = y.cid, source = y.source, container = y.container, poster = y.poster, plot = y.plot, "
     "  year = y.year, rating = y.rating, duration_min = y.dur, genre = y.genre, tmdb_id = y.tmdb, category_ids = y.cids, "
     "  created_at = CASE WHEN y.added > 0 THEN to_timestamp(y.added) ELSE m.created_at END, direct_source = y.direct, "
     "  subtitles = CASE WHEN jsonb_array_length(y.subs) > 0 THEN y.subs ELSE m.subtitles END, server_id = coalesce(y.srv, m.server_id), "
     "  original_name = y.oname, backdrop = y.backdrop, trailer = y.trailer, director = y.director, cast_names = y.cast_names, country = y.country, "
     "  age_rating = y.age, tmdb_language = y.lang, release_date = coalesce(y.release_date, '') FROM y WHERE m.import_ref = y.ref RETURNING m.id) "
     "INSERT INTO movies(name, category_id, source, container, poster, plot, year, rating, duration_min, genre, tmdb_id, enabled, import_ref, category_ids, "
     "  created_at, direct_source, subtitles, server_id, original_name, backdrop, trailer, director, cast_names, country, age_rating, tmdb_language, release_date) "
     "SELECT y.name, y.cid, y.source, y.container, y.poster, y.plot, y.year, y.rating, y.dur, y.genre, y.tmdb, true, y.ref, y.cids, "
     "  CASE WHEN y.added > 0 THEN to_timestamp(y.added) ELSE now() END, y.direct, y.subs, y.srv, y.oname, y.backdrop, y.trailer, y.director, y.cast_names, "
     "  y.country, y.age, y.lang, coalesce(y.release_date, '') FROM y "
     "WHERE NOT EXISTS (SELECT 1 FROM movies m WHERE m.import_ref = y.ref) ON CONFLICT DO NOTHING", "movies"};

spec(<<"created">>, _) ->
    {"SELECT JSON_OBJECT('id', id, 'n', stream_display_name, 'cat', category_id, 'src', stream_source, 'logo', stream_icon, 'epg', channel_id) FROM streams WHERE type = 3 ORDER BY id",
     fun(R, P) ->
         Items = [ref(P, Id) || <<"vod:", Id/binary>> <- strings(g(R, <<"src">>))],
         #{<<"ref">> => ref(P, g(R, <<"id">>)), <<"name">> => s(R, <<"n">>), <<"cat">> => first_ref(g(R, <<"cat">>), P), <<"items">> => Items,
           <<"logo">> => s(R, <<"logo">>), <<"epg">> => s(R, <<"epg">>)}
     end,
     "WITH x AS (SELECT * FROM jsonb_to_recordset($1::text::jsonb) AS x(ref text, name text, cat text, items text[], logo text, epg text)), "
     "y AS (SELECT x.*, (SELECT id FROM categories c WHERE c.import_ref = x.cat) AS cid, "
     "  (SELECT coalesce(jsonb_agg(q.it ORDER BY q.o), '[]'::jsonb) FROM (SELECT e.o, coalesce("
     "     (SELECT jsonb_build_object('type', 'movie', 'id', m.id, 'name', m.name) FROM movies m WHERE m.import_ref = e.v), "
     "     (SELECT jsonb_build_object('type', 'episode', 'id', ep.id, 'name', ep.title) FROM episodes ep WHERE ep.import_ref = e.v)) AS it "
     "   FROM unnest(x.items) WITH ORDINALITY e(v, o)) q WHERE q.it IS NOT NULL) AS pl FROM x), "
     "u AS (UPDATE streams s SET name = y.name, category_id = y.cid, playlist = y.pl, logo = y.logo, epg_channel_id = y.epg, "
     "  enabled = CASE WHEN jsonb_array_length(s.playlist) = 0 THEN jsonb_array_length(y.pl) > 0 ELSE s.enabled END FROM y WHERE s.import_ref = y.ref RETURNING s.id) "
     "INSERT INTO streams(name, stream_type, category_id, sources, playlist, logo, epg_channel_id, always_on, enabled, import_ref) "
     "SELECT y.name, 'created', y.cid, '{}', y.pl, y.logo, y.epg, false, jsonb_array_length(y.pl) > 0, y.ref FROM y "
     "WHERE NOT EXISTS (SELECT 1 FROM streams s WHERE s.import_ref = y.ref) ON CONFLICT DO NOTHING", "streams"};

spec(<<"series">>, #{conn := C, cmd := Cmd}) ->
    tmdb_settings(C, Cmd),
    Cols = src_cols(C, Cmd, "streams_series"),
    {["SELECT JSON_OBJECT('id', id, 'n', title, 'cat', category_id, 'cover', cover, 'plot', plot, 'genre', genre, 'rating', rating, "
      "'rd', release_date, 'year', ", opt(Cols, "year"), ", 'tmdb', ", opt(Cols, "tmdb_id"), ", 'cb', ", opt(Cols, "cover_big"), ", 'cast', ", opt(Cols, "cast"),
      ", 'dir', ", opt(Cols, "director"), ", 'ert', ", opt(Cols, "episode_run_time"), ", 'bd', ", opt(Cols, "backdrop_path"), ", 'yt', ", opt(Cols, "youtube_trailer"),
      ", 'tl', ", opt(Cols, "tmdb_language"), ", 'seasons', ", opt(Cols, "seasons"), ", 'lm', ", opt(Cols, "last_modified"), ") FROM streams_series ORDER BY id"],
     fun(R, P) ->
         #{<<"ref">> => ref(P, g(R, <<"id">>)), <<"name">> => s(R, <<"n">>), <<"cat">> => first_ref(g(R, <<"cat">>), P), <<"cats">> => more_refs(g(R, <<"cat">>), P),
           <<"poster">> => case s(R, <<"cover">>) of <<>> -> s(R, <<"cb">>); Cv -> Cv end,
           <<"plot">> => s(R, <<"plot">>), <<"genre">> => s(R, <<"genre">>), <<"rating">> => rating(g(R, <<"rating">>)),
           <<"year">> => year(g(R, <<"year">>), g(R, <<"rd">>)), <<"tmdb">> => int_or_null(g(R, <<"tmdb">>)), <<"cast_names">> => s(R, <<"cast">>),
           <<"director">> => s(R, <<"dir">>), <<"release_date">> => date(g(R, <<"rd">>)), <<"ert">> => int_or_null(g(R, <<"ert">>)),
           <<"backdrop">> => first_str(g(R, <<"bd">>)), <<"trailer">> => s(R, <<"yt">>), <<"lang">> => s(R, <<"tl">>), <<"added">> => int(g(R, <<"lm">>), 0),
           <<"seasons">> => seasons(g(R, <<"seasons">>))}
     end,
     "WITH x AS (SELECT * FROM jsonb_to_recordset($1::text::jsonb) AS x(ref text, name text, cat text, poster text, plot text, genre text, rating numeric, year int, tmdb int, "
     "cats text[], cast_names text, director text, release_date text, ert int, backdrop text, trailer text, lang text, added bigint)), "
     "y AS (SELECT x.*, (SELECT id FROM categories c WHERE c.import_ref = x.cat) AS cid, "
     "  ARRAY(SELECT c.id FROM unnest(x.cats) v JOIN categories c ON c.import_ref = v) AS cids FROM x), "
     "u AS (UPDATE series z SET name = y.name, category_id = y.cid, poster = y.poster, plot = y.plot, genre = y.genre, rating = y.rating, year = y.year, "
     "  tmdb_id = y.tmdb, category_ids = y.cids, cast_names = y.cast_names, director = y.director, release_date = y.release_date, episode_run_time = y.ert, "
     "  backdrop = y.backdrop, trailer = y.trailer, tmdb_language = y.lang, created_at = CASE WHEN y.added > 0 THEN to_timestamp(y.added) ELSE z.created_at END "
     "  FROM y WHERE z.import_ref = y.ref RETURNING z.id) "
     "INSERT INTO series(name, category_id, poster, plot, genre, rating, year, tmdb_id, enabled, import_ref, category_ids, cast_names, director, release_date, "
     "  episode_run_time, backdrop, trailer, tmdb_language, created_at) "
     "SELECT y.name, y.cid, y.poster, y.plot, y.genre, y.rating, y.year, y.tmdb, true, y.ref, y.cids, y.cast_names, y.director, y.release_date, y.ert, "
     "  y.backdrop, y.trailer, y.lang, CASE WHEN y.added > 0 THEN to_timestamp(y.added) ELSE now() END FROM y "
     "WHERE NOT EXISTS (SELECT 1 FROM series z WHERE z.import_ref = y.ref) ON CONFLICT DO NOTHING", "series"};

spec(<<"episodes">>, #{conn := C, cmd := Cmd}) ->
    Cols = src_cols(C, Cmd, "streams"),
    Srv = server_map(C, Cmd),
    {["SELECT JSON_OBJECT('id', streams.id, 'sid', e.series_id, 'se', e.season_num, 'ep', e.episode_num, 'n', stream_display_name, 'src', stream_source, "
      "'c', target_container, 'plot', ", ?JV("plot"), ", 'dur', ", ?JV("duration_secs"), ", 'img', ", ?JV("movie_image"), ", 'rd', ", ?JV("release_date"),
      ", 'rd2', ", ?JV("releasedate"), ", 'rt', ", ?JV("rating"), ", ", ?VOD_EXTRA(Cols), ") "
      "FROM streams_episodes e JOIN streams ON streams.id = e.stream_id ORDER BY streams.id"],
     fun(R, P) ->
         {Src, Sv} = vod_source(g(R, <<"src">>)),
         maps:merge(vod_extra(R, P, Src, Sv, Srv),
                    #{<<"ref">> => ref(P, g(R, <<"id">>)), <<"sref">> => ref(P, g(R, <<"sid">>)), <<"season">> => int(g(R, <<"se">>), 1),
                      <<"episode">> => int(g(R, <<"ep">>), 0), <<"title">> => s(R, <<"n">>), <<"source">> => Src, <<"container">> => container(g(R, <<"c">>), Src),
                      <<"plot">> => s(R, <<"plot">>), <<"dur">> => minutes(g(R, <<"dur">>)), <<"image">> => s(R, <<"img">>),
                      <<"release_date">> => date(case s(R, <<"rd">>) of <<>> -> g(R, <<"rd2">>); Rd -> Rd end),
                      <<"rating">> => case rating(g(R, <<"rt">>)) of Z when Z == 0 -> null; Rt -> Rt end})
     end,
     "WITH x AS (SELECT * FROM jsonb_to_recordset($1::text::jsonb) AS x(ref text, sref text, season int, episode int, title text, source text, "
     "container text, plot text, dur int, image text, release_date text, rating numeric, added bigint, direct boolean, subs jsonb, srv bigint)), "
     "y AS (SELECT x.*, z.id AS sid FROM x JOIN series z ON z.import_ref = x.sref), "
     "u AS (UPDATE episodes e SET title = y.title, source = y.source, container = y.container, plot = y.plot, duration_min = y.dur, image = y.image, "
     "  release_date = y.release_date, rating = y.rating, direct_source = y.direct, server_id = coalesce(y.srv, e.server_id), "
     "  subtitles = CASE WHEN jsonb_array_length(y.subs) > 0 THEN y.subs ELSE e.subtitles END, "
     "  created_at = CASE WHEN y.added > 0 THEN to_timestamp(y.added) ELSE e.created_at END FROM y WHERE e.import_ref = y.ref RETURNING e.id) "
     "INSERT INTO episodes(series_id, season, episode, title, source, container, plot, duration_min, enabled, import_ref, image, release_date, rating, "
     "  direct_source, server_id, subtitles, created_at) "
     "SELECT y.sid, y.season, y.episode, y.title, y.source, y.container, y.plot, y.dur, true, y.ref, y.image, y.release_date, y.rating, y.direct, y.srv, y.subs, "
     "  CASE WHEN y.added > 0 THEN to_timestamp(y.added) ELSE now() END FROM y "
     "WHERE NOT EXISTS (SELECT 1 FROM episodes e WHERE e.import_ref = y.ref) ON CONFLICT DO NOTHING", "episodes"};

spec(<<"bouquets">>, #{conn := C, cmd := Cmd}) ->
    channel_order(C, Cmd),
    {"SELECT JSON_OBJECT('id', id, 'n', bouquet_name, 'ch', bouquet_channels, 'rd', bouquet_radios, 'mv', bouquet_movies, 'se', bouquet_series) FROM bouquets ORDER BY bouquet_order, id",
     fun(R, P) ->
         Refs = fun(K) -> [ref(P, I) || I <- ids(g(R, K))] end,
         #{<<"ref">> => ref(P, g(R, <<"id">>)), <<"name">> => s(R, <<"n">>), <<"live">> => Refs(<<"ch">>) ++ Refs(<<"rd">>),
           <<"movies">> => Refs(<<"mv">>), <<"series">> => Refs(<<"se">>)}
     end,
     "WITH x AS (SELECT * FROM jsonb_to_recordset($1::text::jsonb) AS x(ref text, name text, live text[], movies text[], series text[])), "
     "y AS (SELECT x.ref, x.name, "
     "  ARRAY(SELECT s.id FROM unnest(x.live) WITH ORDINALITY e(v, o) JOIN streams s ON s.import_ref = e.v ORDER BY e.o) AS l, "
     "  ARRAY(SELECT m.id FROM unnest(x.movies) WITH ORDINALITY e(v, o) JOIN movies m ON m.import_ref = e.v ORDER BY e.o) AS m, "
     "  ARRAY(SELECT z.id FROM unnest(x.series) WITH ORDINALITY e(v, o) JOIN series z ON z.import_ref = e.v ORDER BY e.o) AS se FROM x), "
     "u AS (UPDATE bouquets b SET name = y.name, live_ids = y.l, movie_ids = y.m, series_ids = y.se FROM y WHERE b.import_ref = y.ref RETURNING b.id) "
     "INSERT INTO bouquets(name, live_ids, movie_ids, series_ids, import_ref) SELECT y.name, y.l, y.m, y.se, y.ref FROM y "
     "WHERE NOT EXISTS (SELECT 1 FROM bouquets b WHERE b.import_ref = y.ref) ON CONFLICT DO NOTHING", "bouquets"};

spec(<<"packages">>, #{conn := C, cmd := Cmd}) ->
    {["SELECT JSON_OBJECT('id', id, 'n', package_name, 'trial', is_trial, 'official', is_official, 'od', official_duration, 'odi', official_duration_in, "
      "'td', trial_duration, 'tdi', trial_duration_in, 'mc', max_connections, 'fmt', output_formats, 'bq', bouquets, 'oc', official_credits, 'tc', trial_credits, "
      "'fc', ", opt(src_cols(C, Cmd, "users_packages"), "forced_country"), ") FROM users_packages ORDER BY id"],
     fun(R, P) ->
         Trial = g(R, <<"official">>) =/= 1 andalso g(R, <<"trial">>) =:= 1,
         #{<<"ref">> => ref(P, g(R, <<"id">>)), <<"name">> => s(R, <<"n">>), <<"trial">> => Trial,
           <<"months">> => case Trial of true -> 0; false -> months(int(g(R, <<"od">>), 0), s(R, <<"odi">>)) end,
           <<"days">> => case Trial of true -> 0; false -> case months(1, s(R, <<"odi">>)) of 0 -> days(int(g(R, <<"od">>), 0), s(R, <<"odi">>)); _ -> 0 end end,
           <<"hours">> => case Trial of true -> hours(int(g(R, <<"td">>), 0), s(R, <<"tdi">>)); false -> 0 end,
           <<"mc">> => max(1, int(g(R, <<"mc">>), 1)), <<"bq">> => [ref(P, I) || I <- ids(g(R, <<"bq">>))], <<"fmts">> => formats(g(R, <<"fmt">>)),
           <<"cost">> => num(case Trial of true -> g(R, <<"tc">>); false -> g(R, <<"oc">>) end), <<"fc">> => fc(g(R, <<"fc">>))}
     end,
     "WITH x AS (SELECT * FROM jsonb_to_recordset($1::text::jsonb) AS x(ref text, name text, trial boolean, months int, days int, hours int, mc int, bq text[], fmts text[], cost numeric, fc text)), "
     "y AS (SELECT x.*, ARRAY(SELECT b.id FROM unnest(x.bq) WITH ORDINALITY e(v, o) JOIN bouquets b ON b.import_ref = e.v ORDER BY e.o) AS bids FROM x), "
     "u AS (UPDATE packages p SET name = y.name, is_trial = y.trial, duration_months = coalesce(y.months, 0), duration_days = y.days, trial_hours = y.hours, max_connections = y.mc, "
     "  bouquet_ids = y.bids, allowed_formats = y.fmts, credit_cost = y.cost, forced_country = coalesce(y.fc, '') FROM y WHERE p.import_ref = y.ref RETURNING p.id) "
     "INSERT INTO packages(name, is_trial, duration_months, duration_days, trial_hours, max_connections, bouquet_ids, allowed_formats, credit_cost, enabled, forced_country, import_ref) "
     "SELECT y.name, y.trial, coalesce(y.months, 0), y.days, y.hours, y.mc, y.bids, y.fmts, y.cost, true, coalesce(y.fc, ''), y.ref FROM y "
     "WHERE NOT EXISTS (SELECT 1 FROM packages p WHERE p.import_ref = y.ref) ON CONFLICT DO NOTHING", "packages"};

spec(<<"groups">>, #{conn := C, cmd := Cmd, prefix := P0}) ->
    %% packages a group may sell: users_packages.groups lists the group ids
    {ok, PkgRows} = query(C, Cmd, "SELECT JSON_OBJECT('id', id, 'g', `groups`) FROM users_packages", fun(R, A) -> A ++ R end, []),
    Pkgs = fun(G) -> [ref(P0, g(R, <<"id">>)) || R <- PkgRows, lists:member(G, ids(g(R, <<"g">>)))] end,
    {"SELECT JSON_OBJECT('id', group_id, 'n', group_name, 'admin', is_admin, 'res', is_reseller, 'trials', total_allowed_gen_trials, 'tin', total_allowed_gen_in, "
     "'del', delete_users, 'csr', create_sub_resellers, 'csrp', create_sub_resellers_price, 'logs', reseller_client_connection_logs, 'vod', can_view_vod, "
     "'mintc', minimum_trial_credits, 'restr', allow_restrictions, 'cu', allow_change_username, 'cp', allow_change_password, 'minu', minimum_username_length, "
     "'minp', minimum_password_length, 'cb', allow_change_bouquets, 'notice', notice_html, 'subs', subresellers) FROM users_groups ORDER BY group_id",
     fun(R, P) ->
         case g(R, <<"res">>) =:= 1 andalso g(R, <<"admin">>) =/= 1 of
             false -> skip;
             true ->
                 Perm = [K || {F, K} <- [{<<"csr">>, <<"create_subresellers">>}, {<<"del">>, <<"delete_lines">>}, {<<"logs">>, <<"view_connections">>}, {<<"logs">>, <<"view_history">>},
                                         {<<"vod">>, <<"view_content">>}, {<<"cu">>, <<"change_usernames">>}, {<<"cp">>, <<"change_passwords">>},
                                         {<<"restr">>, <<"line_restrictions">>}, {<<"cb">>, <<"edit_bouquets">>}], g(R, F) =:= 1],
                 Gid = ids([g(R, <<"id">>)]),
                 #{<<"ref">> => ref(P, g(R, <<"id">>)), <<"name">> => s(R, <<"n">>), <<"perms">> => Perm, <<"pkgs">> => Pkgs(hd(Gid)),
                   <<"subs">> => [ref(P, I) || I <- ids(g(R, <<"subs">>))], <<"trials">> => int(g(R, <<"trials">>), 0),
                   <<"tperiod">> => case s(R, <<"tin">>) of T = <<"week">> -> T; T = <<"month">> -> T; _ -> <<"day">> end,
                   <<"mintc">> => num(g(R, <<"mintc">>)), <<"subprice">> => num(g(R, <<"csrp">>)), <<"minu">> => min(32, max(4, int(g(R, <<"minu">>), 6))),
                   <<"minp">> => min(32, max(4, int(g(R, <<"minp">>), 6))), <<"notice">> => html_text(s(R, <<"notice">>))}
         end
     end,
     "WITH x AS (SELECT * FROM jsonb_to_recordset($1::text::jsonb) AS x(ref text, name text, perms text[], pkgs text[], trials int, tperiod text, "
     "mintc numeric, subprice numeric, minu int, minp int, notice text)), "
     "y AS (SELECT x.*, ARRAY(SELECT p.id FROM unnest(x.pkgs) e(v) JOIN packages p ON p.import_ref = e.v) AS pids FROM x), "
     "u AS (UPDATE member_groups g SET permissions = y.perms, package_ids = y.pids, trials_allowed = y.trials, trials_period = y.tperiod, "
     "  min_trial_credits = y.mintc, subreseller_price = y.subprice, min_username_length = y.minu, min_password_length = y.minp, notice = y.notice "
     "  FROM y WHERE g.import_ref = y.ref RETURNING g.id) "
     "INSERT INTO member_groups(name, is_admin, permissions, package_ids, trials_allowed, trials_period, min_trial_credits, subreseller_price, "
     "  min_username_length, min_password_length, notice, import_ref) "
     "SELECT CASE WHEN EXISTS (SELECT 1 FROM member_groups g WHERE g.name = y.name) THEN y.name || ' (import)' ELSE y.name END, false, y.perms, y.pids, "
     "  y.trials, y.tperiod, y.mintc, y.subprice, y.minu, y.minp, y.notice, y.ref FROM y "
     "WHERE NOT EXISTS (SELECT 1 FROM member_groups g WHERE g.import_ref = y.ref) ON CONFLICT DO NOTHING", "member_groups"};

spec(<<"resellers">>, #{conn := C, cmd := Cmd}) ->
    UCols = src_cols(C, Cmd, "users"),
    Fc = case opt(UCols, "can_set_forced_country") of "NULL" -> "NULL"; _ -> "u.can_set_forced_country" end,
    {["SELECT JSON_OBJECT('id', u.id, 'u', u.username, 'pw', u.password, 'email', u.email, 'cr', u.credits, 'notes', u.notes, 'st', u.status, "
      "'grp', u.member_group_id, 'owner', u.owner_id, 'dns', u.reseller_dns, 'fc', ", Fc, ") FROM users u JOIN users_groups g ON g.group_id = u.member_group_id "
      "WHERE g.is_reseller = 1 AND g.is_admin = 0 ORDER BY u.id"],
     fun(R, P) ->
         Pw = s(R, <<"pw">>),
         #{<<"ref">> => ref(P, g(R, <<"id">>)), <<"username">> => s(R, <<"u">>),
           <<"hash">> => case Pw of <<"$6$", _/binary>> -> Pw; _ -> np_util:hash_pw(crypto:strong_rand_bytes(18)) end,
           <<"credits">> => num(g(R, <<"cr">>)), <<"email">> => s(R, <<"email">>), <<"notes">> => s(R, <<"notes">>),
           <<"enabled">> => g(R, <<"st">>) =:= 1, <<"gref">> => ref(P, g(R, <<"grp">>)), <<"dns">> => s(R, <<"dns">>),
           <<"oref">> => case int(g(R, <<"owner">>), 0) of 0 -> null; O -> ref(P, O) end, <<"fc">> => int(g(R, <<"fc">>), 0) =:= 1,
           %% never the XC VM key (often 32 hexadecimal characters): a new random key, given only to a reseller without one
           <<"key">> => np_apikeys:new_key()}
     end,
     "WITH x AS (SELECT * FROM jsonb_to_recordset($1::text::jsonb) AS x(ref text, username text, hash text, credits numeric, email text, notes text, "
     "enabled boolean, gref text, dns text, fc boolean, key text)), "
     "y AS (SELECT x.*, (SELECT id FROM member_groups g WHERE g.import_ref = x.gref) AS gid, "
     "  CASE WHEN x.key <> '' AND count(*) OVER (PARTITION BY x.key) = 1 THEN x.key ELSE '' END AS k FROM x), "
     "u AS (UPDATE users z SET password_hash = y.hash, credits = y.credits, email = y.email, notes = y.notes, enabled = y.enabled, group_id = y.gid, "
     "  dns = coalesce(y.dns, ''), can_set_forced_country = coalesce(y.fc, false), "
     "  api_key = CASE WHEN z.api_key = '' AND y.k <> '' AND NOT EXISTS (SELECT 1 FROM users o WHERE o.api_key = y.k) THEN y.k ELSE z.api_key END "
     "  FROM y WHERE z.import_ref = y.ref RETURNING z.id) "
     "INSERT INTO users(username, password_hash, role, credits, email, notes, enabled, group_id, dns, can_set_forced_country, api_key, import_ref) "
     "SELECT y.username, y.hash, 'reseller', y.credits, y.email, y.notes, y.enabled, y.gid, coalesce(y.dns, ''), coalesce(y.fc, false), "
     "  CASE WHEN y.k <> '' AND NOT EXISTS (SELECT 1 FROM users o WHERE o.api_key = y.k) THEN y.k ELSE '' END, y.ref FROM y "
     "WHERE NOT EXISTS (SELECT 1 FROM users z WHERE z.import_ref = y.ref OR z.username = y.username) ON CONFLICT DO NOTHING", "users"};

spec(<<"lines">>, #{conn := C, cmd := Cmd}) ->
    country_setting(C, Cmd),
    {["SELECT JSON_OBJECT('id', id, 'u', username, 'p', password, 'owner', member_id, 'pkg', package_id, 'exp', exp_date, 'mc', max_connections, "
      "'bq', bouquet, 'fmt', allowed_outputs, 'trial', is_trial, 'en', enabled, 'aen', admin_enabled, 'ips', allowed_ips, 'uas', allowed_ua, "
      "'an', admin_notes, 'rn', reseller_notes, 'created', created_at, 'lastip', last_ip, 'rs', is_restreamer, 'isp', is_isplock, "
      "'fc', ", opt(src_cols(C, Cmd, "lines"), "forced_country"), ") FROM `lines` ORDER BY id"],
     fun(R, P) ->
         #{<<"ref">> => ref(P, g(R, <<"id">>)), <<"username">> => s(R, <<"u">>), <<"password">> => s(R, <<"p">>),
           <<"oref">> => ref(P, g(R, <<"owner">>)), <<"pref">> => ref(P, g(R, <<"pkg">>)), <<"exp">> => int(g(R, <<"exp">>), 0),
           <<"mc">> => max(1, int(g(R, <<"mc">>), 1)), <<"bq">> => [ref(P, I) || I <- ids(g(R, <<"bq">>))], <<"fmts">> => formats(g(R, <<"fmt">>)),
           <<"trial">> => g(R, <<"trial">>) =:= 1, <<"enabled">> => g(R, <<"en">>) =:= 1 andalso g(R, <<"aen">>) =/= 0, <<"locked">> => g(R, <<"aen">>) =:= 0,
           <<"ip">> => iolist_to_binary(lists:join(<<",">>, strings(g(R, <<"ips">>)))), <<"ua">> => first_str(g(R, <<"uas">>)),
           <<"notes">> => s(R, <<"rn">>), <<"anotes">> => s(R, <<"an">>), <<"rs">> => g(R, <<"rs">>) =:= 1, <<"isp">> => g(R, <<"isp">>) =:= 1,
           <<"lastip">> => s(R, <<"lastip">>), <<"created">> => int(g(R, <<"created">>), 0), <<"fc">> => fc(g(R, <<"fc">>))}
     end,
     "WITH x AS (SELECT * FROM jsonb_to_recordset($1::text::jsonb) AS x(ref text, username text, password text, oref text, pref text, exp bigint, mc int, "
     "bq text[], fmts text[], trial boolean, enabled boolean, locked boolean, ip text, ua text, notes text, anotes text, rs boolean, isp boolean, lastip text, created bigint, fc text)), "
     "y AS (SELECT x.*, (SELECT id FROM users u WHERE u.import_ref = x.oref) AS oid, (SELECT id FROM packages p WHERE p.import_ref = x.pref) AS pid, "
     "  ARRAY(SELECT b.id FROM unnest(x.bq) WITH ORDINALITY e(v, o) JOIN bouquets b ON b.import_ref = e.v ORDER BY e.o) AS bids FROM x), "
     "u AS (UPDATE lines l SET password = y.password, owner_id = y.oid, package_id = y.pid, expires_at = CASE WHEN y.exp > 0 THEN to_timestamp(y.exp) END, "
     "  max_connections = y.mc, bouquet_ids = y.bids, allowed_formats = y.fmts, is_trial = y.trial, enabled = y.enabled, admin_locked = coalesce(y.locked, false), lock_ip = y.ip, lock_ua = y.ua, "
     "  notes = y.notes, admin_notes = coalesce(y.anotes, ''), is_restreamer = coalesce(y.rs, false), isp_lock = coalesce(y.isp, false), "
     "  forced_country = coalesce(y.fc, '') FROM y WHERE l.import_ref = y.ref RETURNING l.id) "
     "INSERT INTO lines(username, password, owner_id, package_id, expires_at, max_connections, bouquet_ids, allowed_formats, is_trial, enabled, admin_locked, "
     "  lock_ip, lock_ua, notes, admin_notes, is_restreamer, isp_lock, last_ip, created_at, forced_country, import_ref) "
     "SELECT y.username, y.password, y.oid, y.pid, CASE WHEN y.exp > 0 THEN to_timestamp(y.exp) END, y.mc, y.bids, y.fmts, y.trial, y.enabled, coalesce(y.locked, false), "
     "  y.ip, y.ua, y.notes, coalesce(y.anotes, ''), coalesce(y.rs, false), coalesce(y.isp, false), y.lastip, CASE WHEN y.created > 0 THEN to_timestamp(y.created) ELSE now() END, coalesce(y.fc, ''), y.ref FROM y "
     "WHERE NOT EXISTS (SELECT 1 FROM lines l WHERE l.import_ref = y.ref OR l.username = y.username) ON CONFLICT DO NOTHING", "lines"};

%% the boxes of the lines: MAG MAC addresses are base64 in XC VM / XUI, Enigma2 ones plain; the serial and device ids
%% only when the box is locked (an unlocked box may be replaced, as there)
spec(K, #{conn := C, cmd := Cmd}) when K =:= <<"mag">>; K =:= <<"enigma2">> ->
    T = case K of <<"mag">> -> "mag_devices"; _ -> "enigma2_devices" end,
    Cols = src_cols(C, Cmd, T),
    O = fun(Key, Col) -> [", '", Key, "', ", opt(Cols, Col)] end,
    Extra = case K of
                <<"mag">> -> [O("sn", "sn"), O("did", "device_id"), O("did2", "device_id2"), O("hw", "hw_version"), O("ip", "ip"),
                              O("stb", "stb_type"), O("img", "image_version"), O("ver", "ver")];
                _ -> [O("ip", "public_ip")]
            end,
    {["SELECT JSON_OBJECT('uid', user_id, 'mac', mac", O("lock", "lock_device"), O("mm", "modem_mac"), Extra, ") FROM ", T, " ORDER BY user_id"],
     fun(R, P) ->
         Mac = box_mac(s(R, <<"mac">>)),
         Mac =:= bad andalso throw(skip),
         Lock = int(g(R, <<"lock">>), 0) =:= 1,
         L = fun(F) -> case Lock of true -> s(R, F); false -> <<>> end end,
         #{<<"ref">> => ref(P, <<K/binary, ":", Mac/binary>>), <<"kind">> => K, <<"lref">> => ref(P, g(R, <<"uid">>)), <<"mac">> => Mac, <<"lock">> => Lock,
           <<"sn">> => L(<<"sn">>), <<"did">> => L(<<"did">>), <<"did2">> => L(<<"did2">>), <<"hw">> => L(<<"hw">>), <<"mm">> => s(R, <<"mm">>),
           <<"ip">> => s(R, <<"ip">>),
           <<"info">> => maps:filter(fun(_, V) -> V =/= <<>> end, #{<<"stb_type">> => s(R, <<"stb">>), <<"image_version">> => s(R, <<"img">>), <<"version">> => s(R, <<"ver">>)})}
     end,
     "WITH x AS (SELECT * FROM jsonb_to_recordset($1::text::jsonb) AS x(ref text, kind text, lref text, mac text, lock boolean, sn text, did text, did2 text, "
     "  hw text, mm text, ip text, info jsonb)), "
     "y AS (SELECT x.*, l.id AS lid FROM x JOIN lines l ON l.import_ref = x.lref), "
     "u AS (UPDATE devices d SET lock_device = y.lock FROM y WHERE d.import_ref = y.ref RETURNING d.id) "
     "INSERT INTO devices(kind, line_id, mac, lock_device, sn, device_id, device_id2, hw_version, modem_mac, ip, info, import_ref) "
     "SELECT y.kind, y.lid, y.mac, y.lock, coalesce(y.sn, ''), coalesce(y.did, ''), coalesce(y.did2, ''), coalesce(y.hw, ''), coalesce(y.mm, ''), "
     "  coalesce(y.ip, ''), coalesce(y.info, '{}'), y.ref FROM y "
     "WHERE NOT EXISTS (SELECT 1 FROM devices d WHERE d.import_ref = y.ref OR (d.kind = y.kind AND d.mac = y.mac) OR d.line_id = y.lid) ON CONFLICT DO NOTHING", "devices"}.

%% generic "update what was imported before, insert the rest" for flat tables
up(Table, Cols, Set, InsCols, InsVals) ->
    ["WITH x AS (SELECT * FROM jsonb_to_recordset($1::text::jsonb) AS x(", Cols, ")), "
     "u AS (UPDATE ", Table, " t SET ", Set, " FROM x WHERE t.import_ref = x.ref RETURNING t.id) "
     "INSERT INTO ", Table, "(", InsCols, ", import_ref) SELECT ", InsVals, ", x.ref FROM x "
     "WHERE NOT EXISTS (SELECT 1 FROM ", Table, " t WHERE t.import_ref = x.ref) ON CONFLICT DO NOTHING"].

%% XC VM watch_categories (type 1 movie / 2 series, TMDB genre -> category and bouquets) into the genres not mapped here yet
watch_genres(C, Cmd, P) ->
    case query(C, Cmd, "SELECT JSON_OBJECT('t', type, 'g', genre_id, 'cat', category_id, 'bq', bouquets) FROM watch_categories WHERE category_id > 0",
               fun(Rows, A) -> A ++ Rows end, []) of
        {ok, Rows} ->
            J = [#{<<"kind">> => case int(g(R, <<"t">>), 1) of 2 -> <<"series">>; _ -> <<"movie">> end, <<"genre">> => int(g(R, <<"g">>), 0),
                   <<"cat">> => ref(P, g(R, <<"cat">>)), <<"bq">> => [ref(P, I) || I <- ids(g(R, <<"bq">>))]} || R <- Rows],
            case np_db:q("UPDATE genre_map m SET category_id = c.id, bouquet_ids = ARRAY(SELECT b.id FROM unnest(x.bq) v JOIN bouquets b ON b.import_ref = v) "
                         "FROM jsonb_to_recordset($1::text::jsonb) AS x(kind text, genre int, cat text, bq text[]) JOIN categories c ON c.import_ref = x.cat "
                         "WHERE m.kind = x.kind AND m.genre_id = x.genre AND m.category_id IS NULL", [np_util:enc(J)]) of
                {ok, N} -> N;
                _ -> 0
            end;
        _ -> 0
    end.

%% which kinds this database can give
available(K, Ts) ->
    Need = case K of
               <<"proxies">> -> [<<"source_proxies">>];
               <<"epg">> -> [<<"epg">>];
               <<"providers">> -> [<<"providers">>];
               <<"categories">> -> [<<"streams_categories">>];
               <<"live">> -> [<<"streams">>, <<"streams_options">>, <<"streams_arguments">>, <<"streams_servers">>];
               <<"movies">> -> [<<"streams">>];
               <<"created">> -> [<<"streams">>];
               <<"series">> -> [<<"streams_series">>];
               <<"episodes">> -> [<<"streams_episodes">>];
               <<"bouquets">> -> [<<"bouquets">>];
               <<"watch">> -> [<<"watch_folders">>];
               <<"packages">> -> [<<"users_packages">>];
               <<"groups">> -> [<<"users_groups">>, <<"users_packages">>];
               <<"resellers">> -> [<<"users">>, <<"users_groups">>];
               <<"lines">> -> [<<"lines">>]
           end,
    lists:all(fun(T) -> lists:member(T, Ts) end, Need).

count_sql(Ts) ->
    Has = fun(T) -> lists:member(T, Ts) end,
    C = [{"categories", "streams_categories", "SELECT COUNT(*) FROM streams_categories"},
         {"live", "streams", "SELECT COUNT(*) FROM streams WHERE type = 1"},
         {"radio", "streams", "SELECT COUNT(*) FROM streams WHERE type = 4"},
         {"created", "streams", "SELECT COUNT(*) FROM streams WHERE type = 3"},
         {"movies", "streams", "SELECT COUNT(*) FROM streams WHERE type = 2"},
         {"series", "streams_series", "SELECT COUNT(*) FROM streams_series"},
         {"episodes", "streams_episodes", "SELECT COUNT(*) FROM streams_episodes"},
         {"bouquets", "bouquets", "SELECT COUNT(*) FROM bouquets"},
         {"watch", "watch_folders", "SELECT COUNT(*) FROM watch_folders WHERE type IN ('movie', 'series')"},
         {"packages", "users_packages", "SELECT COUNT(*) FROM users_packages"},
         {"groups", "users_groups", "SELECT COUNT(*) FROM users_groups WHERE is_reseller = 1 AND is_admin = 0"},
         {"resellers", "users_groups", "SELECT COUNT(*) FROM users u JOIN users_groups g ON g.group_id = u.member_group_id WHERE g.is_reseller = 1 AND g.is_admin = 0"},
         {"admins", "users_groups", "SELECT COUNT(*) FROM users u JOIN users_groups g ON g.group_id = u.member_group_id WHERE g.is_admin = 1"},
         {"lines", "lines", "SELECT COUNT(*) FROM `lines`"},
         {"proxies", "source_proxies", "SELECT COUNT(*) FROM source_proxies"},
         {"epg", "epg", "SELECT COUNT(*) FROM epg"},
         {"providers", "providers", "SELECT COUNT(*) FROM providers"},
         {"local_live", "streams", "SELECT COUNT(*) FROM streams WHERE type IN (1, 4) AND (stream_source LIKE '%127.0.0.1%' OR stream_source LIKE '%localhost%')"},
         {"local_vod", "streams", "SELECT COUNT(*) FROM streams WHERE type IN (2, 5) AND stream_source LIKE '[\"s:%'"},
         {"clearkey", "streams", "SELECT COUNT(*) FROM streams WHERE type IN (1, 4) AND stream_source REGEXP '(decryption_key|drmkey|clearkey|license_key)='"},
         {"mag", "lines", "SELECT COUNT(*) FROM `lines` WHERE is_mag = 1"},
         {"enigma2", "lines", "SELECT COUNT(*) FROM `lines` WHERE is_e2 = 1"}],
    Pairs = [["'", K, "', (", S, ")"] || {K, T, S} <- C, Has(list_to_binary(T))],
    ["SELECT JSON_OBJECT(", lists:join(", ", Pairs ++ [["'version', VERSION()"]]), ")"].

%% ---------- row transforms ----------
live_row(R, P, Srv) ->
    {Srcs, Keys} = lists:foldr(fun(U, {Us, Ks}) -> {C, K} = strip_drm(U), {[C | Us], K ++ Ks} end, {[], []}, strings(g(R, <<"src">>))),
    Pid = int(g(R, <<"pid">>), 0),
    Purl = case s(R, <<"px">>) of <<>> -> <<>>; X -> X end,
    {Pref, Purl2} = if Pid > 0 -> {ref(P, Pid), <<>>};
                       Purl =/= <<>> -> {iolist_to_binary([P, "u", binary:part(hex(crypto:hash(sha256, Purl)), 0, 12)]), Purl};
                       true -> {null, <<>>}
                    end,
    #{<<"ref">> => ref(P, g(R, <<"id">>)), <<"name">> => s(R, <<"n">>), <<"type">> => case g(R, <<"t">>) of 4 -> <<"radio">>; _ -> <<"live">> end,
      <<"cat">> => first_ref(g(R, <<"cat">>), P), <<"sources">> => [U || U <- Srcs, U =/= <<>>],
      <<"keys">> => iolist_to_binary(lists:join(<<"\n">>, lists:usort(Keys))), <<"ua">> => s(R, <<"ua">>),
      <<"headers">> => binary:replace(s(R, <<"hd">>), <<"\\n">>, <<"\n">>, [global]), <<"pref">> => Pref, <<"purl">> => Purl2,
      <<"epg">> => s(R, <<"epg">>), <<"esrc">> => case int(g(R, <<"esrc">>), 0) of 0 -> null; Es -> ref(P, Es) end, <<"elang">> => s(R, <<"elang">>),
      <<"logo">> => s(R, <<"logo">>), <<"sort">> => int(g(R, <<"ord">>), 0), <<"notes">> => s(R, <<"notes">>),
      <<"arch">> => max(0, min(365, int(g(R, <<"arch">>), 0))), <<"arsv">> => maps:get(s(R, <<"arsv">>), Srv, null),
      <<"arst">> => restart_sched(s(R, <<"arst">>)), <<"enabled">> => int(g(R, <<"srv">>), 0) > 0}.

%% the channel's scheduled restart in XUI (null = none there: the panel's own stays)
restart_sched(J) ->
    try np_autorestart:valid(json:decode(J)) of {ok, M} when map_size(M) > 0 -> M; _ -> null catch _:_ -> null end.

movie_row(R, P, SrvMap) ->
    {Src, Sv} = vod_source(g(R, <<"src">>)),
    maps:merge(vod_extra(R, P, Src, Sv, SrvMap), #{
      <<"ref">> => ref(P, g(R, <<"id">>)), <<"name">> => s(R, <<"n">>), <<"cat">> => first_ref(g(R, <<"cat">>), P), <<"source">> => Src,
      <<"container">> => container(g(R, <<"c">>), Src), <<"poster">> => case s(R, <<"img">>) of <<>> -> s(R, <<"cover">>); I -> I end,
      <<"plot">> => case s(R, <<"plot">>) of <<>> -> s(R, <<"desc">>); Pl -> Pl end, <<"year">> => year(g(R, <<"year">>), g(R, <<"rd">>)),
      <<"rating">> => rating(g(R, <<"rating">>)), <<"dur">> => minutes(g(R, <<"dur">>)), <<"genre">> => s(R, <<"genre">>),
      <<"tmdb">> => int_or_null(g(R, <<"tmdb">>)), <<"oname">> => s(R, <<"on">>), <<"backdrop">> => first_str(g(R, <<"bd">>)),
      <<"trailer">> => s(R, <<"yt">>), <<"director">> => s(R, <<"dir">>), <<"cast_names">> => case s(R, <<"cast">>) of <<>> -> s(R, <<"act">>); Ca -> Ca end,
      <<"country">> => s(R, <<"cty">>), <<"age">> => case s(R, <<"age">>) of <<>> -> s(R, <<"mpaa">>); Ag -> Ag end, <<"lang">> => s(R, <<"tl">>),
      <<"release_date">> => date(g(R, <<"rd">>))}).

vod_extra(R, P, Src, Sv, SrvMap) ->
    #{<<"cats">> => more_refs(g(R, <<"cats">>), P), <<"added">> => int(g(R, <<"added">>), 0),
      <<"direct">> => int(g(R, <<"ds">>), 0) =:= 1 orelse int(g(R, <<"dp">>), 0) =:= 1, <<"subs">> => subs(g(R, <<"subs">>)),
      %% a file on an XC server ("s:4:/path", or a plain path served by that server) stays linked to the same server here
      <<"srv">> => case {Sv, Src} of
                       {null, <<"/", _/binary>>} -> maps:get(s(R, <<"ss">>), SrvMap, null);
                       {null, _} -> null;
                       _ -> maps:get(Sv, SrvMap, null)
                   end}.

%% XC VM / XUI subtitles {"files": ["s:1:/x.srt"], "names": ["English"]} -> [{lang, label, path}]
subs(V) ->
    case dec(V) of
        #{<<"files">> := Fs} = M when is_list(Fs) ->
            Ns = case maps:get(<<"names">>, M, []) of L when is_list(L) -> L; _ -> [] end,
            [#{<<"lang">> => sub_lang(N), <<"label">> => N, <<"path">> => re:replace(F, "^s:\\d+:", "", [{return, binary}])}
             || {I, F} <- lists:zip(lists:seq(1, length(Fs)), Fs), is_binary(F), F =/= <<>>,
                N <- [case lists:nth(min(I, max(1, length(Ns))), Ns ++ [<<"Subtitles">>]) of Nb when is_binary(Nb), Nb =/= <<>> -> Nb; _ -> <<"Subtitles">> end]];
        _ -> []
    end.

sub_lang(N) ->
    case re:run(N, "^[A-Za-z]{2,3}$") of {match, _} -> string:lowercase(N); nomatch -> <<"und">> end.

%% XC VM / XUI seasons (TMDB format) -> [{season, name, overview, poster, air_date}], one per season
seasons(V) ->
    case dec(V) of
        L when is_list(L) ->
            %% the first entry of a season wins (from_list keeps the last one)
            maps:values(maps:from_list(lists:reverse([{N, #{<<"season">> => N, <<"name">> => s(S, <<"name">>), <<"overview">> => s(S, <<"overview">>),
                                              <<"poster">> => case s(S, <<"cover_big">>) of <<>> -> s(S, <<"cover">>); Cb -> Cb end,
                                              <<"air_date">> => date(g(S, <<"air_date">>))}}
                                        || S <- L, is_map(S), N <- [int(g(S, <<"season_number">>), 0)], N > 0])));
        _ -> []
    end.

%% "2019-05-01 ..." -> "2019-05-01" (anything else is dropped)
date(V) ->
    case s(#{d => V}, d) of
        <<D:10/binary, _/binary>> = B -> case re:run(B, "^\\d{4}-\\d{2}-\\d{2}") of {match, _} -> D; nomatch -> <<>> end;
        _ -> <<>>
    end.

more_refs(V, P) -> case ids(V) of [_ | T] -> [ref(P, I) || I <- T]; [] -> [] end.

%% XC VM / XUI TMDB key and language come along with the movies / series, unless this panel already has a key
tmdb_settings(C, Cmd) ->
    case np_db:row("SELECT 1 AS x FROM settings WHERE key = 'tmdb_api_key' AND coalesce(value #>> '{}', '') <> ''", []) =/= undefined of
        true -> ok;
        false ->
            case query(C, Cmd, "SELECT JSON_OBJECT('k', tmdb_api_key, 'l', tmdb_language) FROM settings LIMIT 1", fun(R, A) -> A ++ R end, []) of
                {ok, [R | _]} ->
                    case string:trim(s(R, <<"k">>)) of
                        <<>> -> ok;
                        K ->
                            Put = "INSERT INTO settings(key, value) VALUES ($1, $2::text::jsonb) ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value",
                            np_db:q(Put, [<<"tmdb_api_key">>, np_util:enc(K)]),
                            case string:trim(s(R, <<"l">>)) of <<>> -> ok; L -> np_db:q(Put, [<<"tmdb_language">>, np_util:enc(L)]) end,
                            np_cache:ldel(settings)
                    end;
                _ -> ok
            end
    end.

%% XUI / XC VM "Channel numbering": bouquet (their default: order inside the line's bouquets) or manual (Channel order page),
%% so the apps keep the same channel order
channel_order(C, Cmd) ->
    case query(C, Cmd, "SELECT JSON_OBJECT('t', channel_number_type) FROM settings LIMIT 1", fun(R, A) -> A ++ R end, []) of
        {ok, [R | _]} ->
            V = case s(R, <<"t">>) of <<"manual">> -> <<"manual">>; _ -> <<"bouquet">> end,
            np_db:q("INSERT INTO settings(key, value) VALUES ('channel_order', $1::text::jsonb) ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value", [np_util:enc(V)]),
            np_cache:ldel(settings);
        _ -> ok
    end.

%% XC VM group notices are HTML, kept escaped (&lt;p&gt;...): plain text here; "<p><br></p>" (an empty editor) = none
html_text(B0) ->
    Ent = [{<<"&lt;">>, <<"<">>}, {<<"&gt;">>, <<">">>}, {<<"&quot;">>, <<"\"">>}, {<<"&#039;">>, <<"'">>}, {<<"&#39;">>, <<"'">>}, {<<"&nbsp;">>, <<" ">>},
           {<<"&amp;">>, <<"&">>}],
    Dec = fun(X) -> lists:foldl(fun({F, T}, A) -> binary:replace(A, F, T, [global]) end, X, Ent) end,
    B2 = re:replace(Dec(B0), "<br\\s*/?>|</p>|</div>|</li>", "\n", [global, caseless, {return, binary}]),
    B3 = Dec(re:replace(B2, "<[^>]*>", "", [global, {return, binary}])),
    string:trim(re:replace(B3, "\n\\s*\n(\\s*\n)+", "\n\n", [global, {return, binary}])).

%% XC VM forced country (line / package): a country code, ALL, or nothing
fc(V) ->
    C = string:uppercase(string:trim(s(#{v => V}, v))),
    case re:run(C, "^([A-Z0-9]{2}|ALL)$") of {match, _} -> C; nomatch -> <<>> end.

%% XC VM Settings > "Override country with first connection"
country_setting(C, Cmd) ->
    case src_cols(C, Cmd, "settings") of
        Cols when is_list(Cols) ->
            case lists:member(<<"county_override_1st">>, Cols) andalso
                 query(C, Cmd, "SELECT JSON_OBJECT('v', county_override_1st) FROM settings LIMIT 1", fun(R, A) -> A ++ R end, []) of
                {ok, [R | _]} ->
                    np_db:q("INSERT INTO settings(key, value) VALUES ('county_override_1st', $1::text::jsonb) ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value",
                            [np_util:enc(int(g(R, <<"v">>), 0) =:= 1)]),
                    np_cache:ldel(settings);
                _ -> ok
            end;
        _ -> ok
    end.

%% columns of a source table (older XC / XUI versions do not have all of them)
src_cols(C, Cmd, T) ->
    case query(C, Cmd, ["SELECT JSON_OBJECT('c', column_name) FROM information_schema.columns WHERE table_schema = DATABASE() AND table_name = '", T, "'"],
               fun(R, A) -> A ++ R end, []) of
        {ok, Rows} -> [s(R, <<"c">>) || R <- Rows];
        _ -> []
    end.

opt(Cols, C) -> case lists:member(list_to_binary(C), Cols) of true -> ["`", C, "`"]; false -> "NULL" end.

%% XC server id -> NexPanel server: same IP, else same name, the main server for the XC main
server_map(C, Cmd) ->
    Ns = np_db:rows("SELECT id, ip, lower(name) AS n, role FROM servers", []),
    case query(C, Cmd, "SELECT JSON_OBJECT('id', id, 'ip', server_ip, 'n', server_name, 'main', is_main) FROM servers", fun(R, A) -> A ++ R end, []) of
        {ok, Xs} ->
            maps:from_list([{s(X, <<"id">>), Id} || X <- Xs,
                            Id <- [case [I || #{<<"id">> := I, <<"ip">> := Ip} <- Ns, Ip =/= <<>>, Ip =:= s(X, <<"ip">>)]
                                        ++ [I || #{<<"id">> := I, <<"n">> := N} <- Ns, N =:= string:lowercase(s(X, <<"n">>))]
                                        ++ [I || int(g(X, <<"main">>), 0) =:= 1, #{<<"id">> := I, <<"role">> := <<"main">>} <- Ns] of
                                       [I | _] -> I;
                                       [] -> null
                                   end], Id =/= null]);
        _ -> #{}
    end.

%% XC_VM keeps ClearKey in the source address: ?decryption_key=KID:KEY (or drmkey= / clearkey= / license_key=, several separated by commas)
strip_drm(U) ->
    case re:run(U, "([?&|#])(?:decryption_key|drmkey|clearkey|license_key)=((?:(?:[0-9a-fA-F]{32}:)?[0-9a-fA-F]{32})(?:,(?:[0-9a-fA-F]{32}:)?[0-9a-fA-F]{32})*)(?=$|[&#|])",
                [{capture, all, index}]) of
        {match, [{S, L}, {Ls, _}, {Ks, Kl}]} ->
            Lead = binary:part(U, Ls, 1),
            Before = binary:part(U, 0, S),
            After = binary:part(U, S + L, byte_size(U) - S - L),
            Clean = case {Lead, After} of
                        {<<"?">>, <<"&", Rest/binary>>} -> <<Before/binary, "?", Rest/binary>>;
                        _ -> <<Before/binary, After/binary>>
                    end,
            {Clean, binary:split(binary:part(U, Ks, Kl), <<",">>, [global])};
        nomatch -> {U, []}
    end.

%% "s:4:/path" (file on an XC_VM server) -> "/path"
vod_source(V) ->
    case strings(V) of
        [U | _] ->
            case re:run(U, "^s:(\\d+):(.*)$", [{capture, all_but_first, binary}, dotall]) of
                {match, [Srv, Path]} -> {Path, Srv};
                nomatch -> {element(1, strip_drm(U)), null}
            end;
        [] -> {<<>>, null}
    end.

proxy_url(R) ->
    T = case s(R, <<"type">>) of <<>> -> <<"http">>; X -> X end,
    Auth = case s(R, <<"user">>) of
               <<>> -> <<>>;
               Us -> iolist_to_binary([uri_string:quote(Us), ":", uri_string:quote(s(R, <<"pass">>)), "@"])
           end,
    iolist_to_binary([T, "://", Auth, s(R, <<"host">>), ":", integer_to_binary(int(g(R, <<"port">>), 8080))]).

%% ---------- value helpers ----------
g(R, K) -> maps:get(K, R, null).
s(R, K) -> case g(R, K) of B when is_binary(B) -> B; I when is_integer(I) -> integer_to_binary(I); _ -> <<>> end.
ref(_, null) -> null;
ref(P, I) when is_integer(I) -> <<P/binary, (integer_to_binary(I))/binary>>;
ref(P, B) when is_binary(B) -> <<P/binary, B/binary>>.
int(I, _) when is_integer(I) -> I;
int(F, _) when is_float(F) -> round(F);
int(B, D) when is_binary(B) -> try binary_to_integer(string:trim(B)) catch _:_ -> try round(binary_to_float(B)) catch _:_ -> D end end;
int(_, D) -> D.
int_or_null(V) -> case int(V, 0) of 0 -> null; I -> I end.
num(V) when is_number(V) -> V;
num(B) when is_binary(B) -> try binary_to_float(B) catch _:_ -> int(B, 0) end;
num(_) -> 0.
rating(V) -> R = num(V), max(0.0, min(10.0, round(R * 10) / 10)).
minutes(V) -> case int(V, 0) of S when S > 0 -> max(1, S div 60); _ -> null end.
year(Y, Rd) ->
    case int(Y, 0) of
        I when I > 1800 -> I;
        _ -> case s(#{d => Rd}, d) of <<D:4/binary, _/binary>> -> int_or_null(D); _ -> null end
    end.
container(C, Src) ->
    case C of
        B when is_binary(B), B =/= <<>> -> B;
        _ -> case filename:extension(Src) of <<".", E/binary>> when byte_size(E) =< 4 -> E; _ -> <<"mp4">> end
    end.
%% XUI months and years are calendar months in NexPanel
months(N, <<"months">>) -> N;
months(N, <<"years">>) -> N * 12;
months(_, _) -> 0.
days(N, <<"months">>) -> N * 30;
days(N, <<"years">>) -> N * 365;
days(N, <<"hours">>) -> max(1, (N + 23) div 24);
days(N, _) -> N.
hours(N, <<"days">>) -> N * 24;
hours(N, <<"months">>) -> N * 720;
hours(N, _) -> N.
formats(V) ->
    lists:usort([F || I <- ids(V), F <- [case I of <<"1">> -> <<"m3u8">>; <<"2">> -> <<"ts">>; _ -> none end], F =/= none]).

%% a JSON array (as text or decoded) -> list of binary ids / strings
dec(B) when is_binary(B) -> try json:decode(B) catch _:_ -> B end;
dec(V) -> V.
ids(V) ->
    case dec(V) of
        L when is_list(L) -> [X || E <- L, X <- [case E of I when is_integer(I) -> integer_to_binary(I); Bs when is_binary(Bs), Bs =/= <<>> -> Bs; _ -> none end], X =/= none];
        I when is_integer(I) -> [integer_to_binary(I)];
        _ -> []
    end.
strings(V) ->
    case dec(V) of
        L when is_list(L) -> [string:trim(E) || E <- L, is_binary(E)];
        B when is_binary(B), B =/= <<>> -> [string:trim(B)];
        _ -> []
    end.
first_ref(V, P) -> case ids(V) of [I | _] -> ref(P, I); [] -> null end.
first_str(V) -> case strings(V) of [S | _] -> S; [] -> <<>> end.
hex(B) -> << <<(integer_to_binary(N, 16))/binary>> || <<N:4>> <= B >>.

%% ---------- source access over SSH ----------
db(B) -> str(B, <<"db">>).
str(B, K) -> case maps:get(K, B, <<>>) of V when is_binary(V) -> string:trim(binary:replace(V, [<<"\n">>, <<"\r">>], <<>>, [global])); _ -> <<>> end.

prefix(B) ->
    H = hex(crypto:hash(sha256, iolist_to_binary([string:lowercase(maps:get(<<"host">>, B, <<>>)), "/", db(B)]))),
    <<"xc", (binary:part(H, 0, 8))/binary, ":">>.

with_conn(B, F) ->
    case conn(B) of
        {ok, C} -> try F(C) after ssh:close(C) end;
        E -> E
    end.

conn(B) ->
    case maps:get(<<"host">>, B, <<>>) of
        <<>> -> {error, <<"Enter the server address">>};
        Host ->
            Pass = maps:get(<<"password">>, B, <<>>),
            Opts = [{user, binary_to_list(case maps:get(<<"user">>, B, <<>>) of <<>> -> <<"root">>; Us -> Us end)},
                    {user_dir, "/var/lib/nexpanel/ssh"}, {connect_timeout, 15000}, {user_interaction, false}, {save_accepted_host, false},
                    {quiet_mode, true}, {silently_accept_hosts, true}]
                   ++ case Pass of
                          <<>> -> [{auth_methods, "publickey"}];
                          _ -> [{auth_methods, "publickey,password"}, {password, binary_to_list(Pass)}]
                      end,
            case catch ssh:connect(binary_to_list(Host), np_util:int(maps:get(<<"port">>, B, 22), 22), Opts, 20000) of
                {ok, C} -> {ok, C};
                {error, econnrefused} -> {error, <<"The SSH port is closed on this server">>};
                {error, timeout} -> {error, <<"The server did not answer (address or port wrong, or a firewall)">>};
                {error, nxdomain} -> {error, <<"Unknown server address">>};
                {error, E} when is_list(E) ->
                    case string:find(string:lowercase(E), "authentication") of
                        nomatch -> {error, iolist_to_binary(["SSH connection failed: ", unicode:characters_to_binary(E)])};
                        _ -> {error, <<"SSH login refused (user or password wrong)">>}
                    end;
                _ -> {error, <<"Cannot connect to this server over SSH">>}
            end
    end.

%% the panel database found and opened on the source (detected database, its access account)
resolve(C, B) ->
    case query(C, cmd(B), "SELECT JSON_OBJECT('db', DATABASE(), 'who', CURRENT_USER())", fun(R, A) -> A ++ R end, []) of
        {ok, [#{<<"db">> := Db} = M | _]} when is_binary(Db) -> {ok, B#{<<"db">> => Db}, maps:get(<<"who">>, M, <<>>)};
        {ok, _} -> {error, <<"The source gave no answer">>};
        E -> E
    end.

%% runs as root (directly or with password-less sudo); database name / user / password come as the first 3 stdin lines
cmd(B) ->
    Q = q(src_sh()),
    Run = ["if [ \"$(id -u)\" -eq 0 ]; then sh -c ", Q, "; elif sudo -n true 2>/dev/null; then sudo -n sh -c ", Q, "; else sh -c ", Q, "; fi"],
    {binary_to_list(iolist_to_binary(Run)), [db(B), "\n", str(B, <<"db_user">>), "\n", str(B, <<"db_password">>), "\n"]}.

%% the server's own database access is used: socket / ~/.my.cnf, debian.cnf, then the panel config file
src_sh() ->
    ~"""
    IFS= read -r D; IFS= read -r U; IFS= read -r P
    M=$(command -v mariadb || command -v mysql) || exit 127
    t() { "$M" "$@" -N -B -e 'SELECT 1' </dev/null >/dev/null 2>&1; }
    ini() { sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$2" 2>/dev/null | head -n 1 | tr -d "\"'\r" | sed 's/[[:space:]]*$//'; }
    set --
    if [ -n "$U" ]; then MYSQL_PWD=$P; export MYSQL_PWD; set -- -u "$U" -h 127.0.0.1
    elif t; then :
    elif [ -r /etc/mysql/debian.cnf ] && t --defaults-file=/etc/mysql/debian.cnf; then set -- --defaults-file=/etc/mysql/debian.cnf
    else
      for f in /home/xui/config/config.ini /home/xc_vm/config/config.ini; do
        U=$(ini username "$f"); [ -n "$U" ] || continue
        MYSQL_PWD=$(ini password "$f"); export MYSQL_PWD; PT=$(ini port "$f")
        if t -u "$U" -h 127.0.0.1 -P "${PT:-3306}"; then set -- -u "$U" -h 127.0.0.1 -P "${PT:-3306}"; break; fi
        U=
      done
      [ -n "$U" ] || exit 4
    fi
    if [ -z "$D" ]; then
      D=$("$M" "$@" -N -B -e "SELECT table_schema FROM information_schema.tables WHERE table_name IN ('streams', 'streams_categories', 'lines') GROUP BY table_schema HAVING COUNT(*) = 3 ORDER BY FIELD(table_schema, 'xtream_iptvpro', 'xui', 'xc_vm') DESC, table_schema LIMIT 1" </dev/null 2>/dev/null)
      [ -n "$D" ] || exit 3
    fi
    exec "$M" "$@" --default-character-set=utf8mb4 -N -B --raw "$D"
    """.

q(S) -> ["'", binary:replace(S, <<"'">>, <<"'\\''">>, [global]), "'"].

tables(C, Cmd) ->
    case query(C, Cmd, "SELECT JSON_OBJECT('t', table_name) FROM information_schema.tables WHERE table_schema = DATABASE()",
               fun(R, A) -> A ++ [T || #{<<"t">> := T} <- R] end, []) of
        {ok, []} -> {error, <<"Database not found or empty">>};
        Other -> Other
    end.

%% run one SELECT, decode each output line (one JSON object), hand rows to F by batches
query(local, {local, Db}, Sql, F, Acc0) ->
    Err = np_backup:tmp("q"),
    P = open_port({spawn_executable, "/bin/sh"},
                  [{args, ["-c", "exec \"$0\" --no-defaults --socket=\"$1\" -uroot --default-character-set=utf8mb4 -N -B --raw -e \"$2\" \"$3\" 2>\"$4\"",
                           np_backup:client(), np_backup:sock(), iolist_to_binary(Sql), Db, Err]}, binary, exit_status]),
    R = ploop(P, <<>>, [], F, Acc0),
    Msg = case file:read_file(Err) of {ok, E} -> E; _ -> <<>> end,
    file:delete(Err),
    case R of
        {0, Acc} -> {ok, Acc};
        {timeout, _} -> {error, <<"The backup reader stopped answering">>};
        _ -> {error, src_err(Msg)}
    end;
query(C, {Cmd, Hdr}, Sql, F, Acc0) ->
    case ssh_connection:session_channel(C, 15000) of
        {ok, Ch} ->
            case ssh_connection:exec(C, Ch, Cmd, 15000) of
                success ->
                    ssh_connection:send(C, Ch, [Hdr, Sql, ";\n"]),
                    ssh_connection:send_eof(C, Ch),
                    loop(C, Ch, <<>>, [], <<>>, undefined, F, Acc0);
                _ -> ssh_connection:close(C, Ch), {error, <<"This server refuses to run commands over SSH">>}
            end;
        _ -> {error, <<"This server refuses to open an SSH session (too many open sessions?)">>}
    end.

ploop(P, Buf, Rows, F, Acc) ->
    receive
        {P, {data, D}} -> {Buf2, Rows2, Acc2} = feed(Buf, D, Rows, F, Acc), ploop(P, Buf2, Rows2, F, Acc2);
        {P, {exit_status, S}} -> {S, flush(Buf, Rows, F, Acc)}
    after 600000 -> catch port_close(P), {timeout, Acc}
    end.

%% complete lines -> rows, handed to F every ?BATCH rows
feed(Buf, D, Rows, F, Acc) ->
    Parts = binary:split(<<Buf/binary, D/binary>>, <<"\n">>, [global]),
    {Lines, [Rest]} = lists:split(length(Parts) - 1, Parts),
    Rows2 = lists:foldl(fun(<<>>, A) -> A; (L, A) -> [L | A] end, Rows, Lines),
    case length(Rows2) >= ?BATCH of
        true -> {Rest, [], F(decode(lists:reverse(Rows2)), Acc)};
        false -> {Rest, Rows2, Acc}
    end.

flush(Buf, Rows, F, Acc) ->
    case case Buf of <<>> -> Rows; _ -> [Buf | Rows] end of
        [] -> Acc;
        All -> F(decode(lists:reverse(All)), Acc)
    end.

loop(C, Ch, Buf, Rows, Err, St, F, Acc) ->
    receive
        {ssh_cm, C, {data, Ch, 0, D}} ->
            ssh_connection:adjust_window(C, Ch, byte_size(D)),
            {Rest, Rows2, Acc2} = feed(Buf, D, Rows, F, Acc),
            loop(C, Ch, Rest, Rows2, Err, St, F, Acc2);
        {ssh_cm, C, {data, Ch, 1, D}} ->
            ssh_connection:adjust_window(C, Ch, byte_size(D)),
            loop(C, Ch, Buf, Rows, binary:part(<<Err/binary, D/binary>>, 0, min(2000, byte_size(Err) + byte_size(D))), St, F, Acc);
        {ssh_cm, C, {exit_status, Ch, S}} -> loop(C, Ch, Buf, Rows, Err, S, F, Acc);
        {ssh_cm, C, {eof, Ch}} -> loop(C, Ch, Buf, Rows, Err, St, F, Acc);
        {ssh_cm, C, {closed, Ch}} ->
            Acc2 = flush(Buf, Rows, F, Acc),
            case St of
                0 -> {ok, Acc2};
                127 -> {error, <<"No MariaDB / MySQL client on this server">>};
                3 -> {error, <<"No XC_VM / XUI.one database was found on this server">>};
                4 -> {error, <<"The database could not be opened automatically: sign in as root (or a user with sudo), or enter the database access under Advanced">>};
                _ -> {error, src_err(Err)}
            end
    after 180000 ->
        ssh_connection:close(C, Ch),
        {error, <<"The source stopped answering">>}
    end.

decode(Lines) -> [M || L <- Lines, M <- [try json:decode(L) catch _:_ -> bad end], is_map(M)].

src_err(Err) ->
    case binary:match(Err, <<"password is required">>) of
        nomatch ->
            case string:trim(hd(binary:split(Err, <<"\n">>)) ) of
                <<>> -> <<"The database query failed">>;
                L -> binary:part(L, 0, min(300, byte_size(L)))
            end;
        _ -> <<"sudo asks for a password: use root, or a user with password-less sudo">>
    end.
