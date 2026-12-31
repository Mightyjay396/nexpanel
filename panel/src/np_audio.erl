-module(np_audio).
-behaviour(gen_server).
-export([start_link/0, status/0, rules/0, set_rules/1, scan/1, apply_now/0, viewers/0, new_title/2, migrate/0,
         import_preview/0, import_apply/1, detect/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

%% Movies / Series > Audio languages: the engine of the server holding each file reads its audio tracks (no FFmpeg);
%% the rules (languages ticked, their category name and title tag) put each title in the category of each of its
%% languages, one entry per language (np_audio_apply in schema.sql). Every 6 hours, with "New titles too": the titles
%% not read yet are read and the rules applied again.

-define(TICK_MS, 6 * 3600 * 1000).
-define(BATCH, 200).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    erlang:send_after(10 * 60 * 1000, self(), tick),
    {ok, #{}}.

handle_call(_, _, S) -> {reply, ok, S}.
%% a title a watch folder just added: read and put in its language categories ~20 s later (several at once)
handle_cast({new, T, Id}, S) ->
    P = maps:get(pending, S, []),
    P == [] andalso erlang:send_after(20000, self(), new_titles),
    {noreply, S#{pending => [{T, Id} | P]}};
handle_cast(_, S) -> {noreply, S}.
handle_info(tick, S) ->
    erlang:send_after(?TICK_MS, self(), tick),
    case rules() of
        #{<<"auto">> := true, <<"langs">> := [_ | _]} -> scan(#{rescan => false, auto => true});
        _ -> ok
    end,
    {noreply, S};
handle_info(new_titles, S) ->
    case running() of
        true -> erlang:send_after(60000, self(), new_titles), {noreply, S};
        false ->
            P = lists:usort(maps:get(pending, S, [])),
            spawn(fun() -> try new_titles(P) catch C:E:St -> logger:error("vod audio new titles ~p:~p ~p", [C, E, St]) end end),
            {noreply, S#{pending => []}}
    end;
handle_info(_, S) -> {noreply, S}.

new_title(T, Id) when T =:= movies; T =:= episodes -> gen_server:cast(?MODULE, {new, T, Id}).

new_titles(P) ->
    R = rules(),
    case R of
        #{<<"auto">> := true, <<"langs">> := [_ | _]} ->
            Ser = maps:get(<<"series">>, R, true),
            Ms = [I || {movies, I} <- P], Es = [I || {episodes, I} <- P, Ser],
            Items = np_db:rows("SELECT 'movies' AS t, id, source, coalesce(server_id, server_ids[1], 1) AS srv FROM movies WHERE id = ANY($1::bigint[]) AND audio_of IS NULL "
                               "AND (source LIKE '/%' OR source LIKE 'file://%') UNION ALL SELECT 'episodes', id, source, coalesce(server_id, server_ids[1], 1) FROM episodes "
                               "WHERE id = ANY($2::bigint[]) AND audio_of IS NULL AND (source LIKE '/%' OR source LIKE 'file://%')", [Ms, Es]),
            BySrv = lists:foldl(fun(I = #{<<"srv">> := Sv}, M) -> maps:update_with(Sv, fun(L) -> [I | L] end, [I], M) end, #{}, Items),
            maps:foreach(fun(Sv, L) -> batch(Sv, L) end, BySrv),
            Sids = [Sid || #{<<"series_id">> := Sid} <- np_db:rows("SELECT DISTINCT series_id FROM episodes WHERE id = ANY($1::bigint[])", [Es])],
            Rj = np_util:enc(R),
            Tm = lists:append([[{Tbl, X} || X <- maps:get(<<"tmdb">>, json:decode(np_db:val("SELECT np_audio_apply($1, $2::jsonb, $3, $3)::text", [K, Rj, Id])), [])]
                               || {K, Tbl, Ids} <- [{<<"movie">>, "movies", Ms}, {<<"series">>, "series", Sids}], Id <- Ids]),
            np_cache:bump(),
            Tm =/= [] andalso np_tmdb:enabled() andalso localize(Tm, R);
        _ -> ok
    end.

%% Quick tools > Split movies by audio language: the titles not read yet are read, the rules applied to every title
migrate() ->
    R = rules(),
    maps:get(<<"langs">>, R, []) =:= [] andalso throw(<<"Choose the languages first: Movies > Audio languages">>),
    N = np_util:int(np_db:val("SELECT (SELECT count(*) FROM movies WHERE audio_of IS NULL) + CASE WHEN $1 THEN (SELECT count(*) FROM series WHERE audio_of IS NULL) ELSE 0 END",
                              [maps:get(<<"series">>, R, true)]), 0),
    case scan(#{rescan => false}) of
        ok -> N;
        {error, E} -> throw(E)
    end.

rules() ->
    case np_db:val("SELECT value::text FROM settings WHERE key = 'vod_audio'", []) of
        V when is_binary(V) -> maps:merge(#{<<"langs">> => [], <<"single">> => true, <<"auto">> => true, <<"series">> => true}, json:decode(V));
        _ -> #{<<"langs">> => [], <<"single">> => true, <<"auto">> => true, <<"series">> => true}
    end.

set_rules(B) ->
    Langs = [#{<<"code">> => C, <<"label">> => str(maps:get(<<"label">>, L, C), C), <<"tag">> => str(maps:get(<<"tag">>, L, <<>>), string:uppercase(C))}
             || L <- case maps:get(<<"langs">>, B, []) of X when is_list(X) -> X; _ -> [] end, is_map(L),
                C <- [two(string:lowercase(str(maps:get(<<"code">>, L, <<>>), <<>>)))], re:run(C, "^[a-z]{2,3}$", [{capture, none}]) =:= match],
    R = #{<<"langs">> => Langs, <<"single">> => maps:get(<<"single">>, B, true) =/= false, <<"auto">> => maps:get(<<"auto">>, B, true) =/= false,
          <<"series">> => maps:get(<<"series">>, B, true) =/= false,
          %% a series gets another language's version only when every episode has that language
          <<"series_full">> => maps:get(<<"series_full">>, B, false) =:= true,
          <<"keep">> => code(maps:get(<<"keep">>, B, <<>>)),
          %% a track without a language (or an unreadable one) counts as this language ("" = none)
          <<"untagged">> => code(maps:get(<<"untagged">>, B, <<>>)),
          %% the language of the categories the titles are in now: they become that language's ("Action" -> "Action [FR]")
          <<"base">> => code(maps:get(<<"base">>, B, <<>>))},
    np_db:q("INSERT INTO settings(key, value) VALUES ('vod_audio', $1::jsonb) ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value", [np_util:enc(R)]),
    R.

code(V) -> case two(string:lowercase(str(V, <<>>))) of K when byte_size(K) =:= 2 -> K; _ -> <<>> end.

%% the 2-letter code the engine gives the tracks (vodLang in vodaudio.go): "spa" and "es" are the same language
two(C) ->
    M = #{<<"fre">> => <<"fr">>, <<"fra">> => <<"fr">>, <<"eng">> => <<"en">>, <<"spa">> => <<"es">>, <<"ita">> => <<"it">>, <<"ger">> => <<"de">>,
          <<"deu">> => <<"de">>, <<"por">> => <<"pt">>, <<"dut">> => <<"nl">>, <<"nld">> => <<"nl">>, <<"rus">> => <<"ru">>, <<"ara">> => <<"ar">>,
          <<"chi">> => <<"zh">>, <<"zho">> => <<"zh">>, <<"jpn">> => <<"ja">>, <<"kor">> => <<"ko">>, <<"hin">> => <<"hi">>, <<"tur">> => <<"tr">>,
          <<"pol">> => <<"pl">>, <<"swe">> => <<"sv">>, <<"nor">> => <<"no">>, <<"nob">> => <<"no">>, <<"dan">> => <<"da">>, <<"fin">> => <<"fi">>,
          <<"gre">> => <<"el">>, <<"ell">> => <<"el">>, <<"heb">> => <<"he">>, <<"hun">> => <<"hu">>, <<"cze">> => <<"cs">>, <<"ces">> => <<"cs">>,
          <<"rum">> => <<"ro">>, <<"ron">> => <<"ro">>, <<"ukr">> => <<"uk">>, <<"per">> => <<"fa">>, <<"fas">> => <<"fa">>, <<"vie">> => <<"vi">>,
          <<"tha">> => <<"th">>, <<"ind">> => <<"id">>, <<"tam">> => <<"ta">>, <<"tel">> => <<"te">>, <<"pan">> => <<"pa">>, <<"urd">> => <<"ur">>,
          <<"ben">> => <<"bn">>, <<"cat">> => <<"ca">>, <<"bul">> => <<"bg">>, <<"hrv">> => <<"hr">>, <<"srp">> => <<"sr">>, <<"tgl">> => <<"tl">>, <<"fil">> => <<"tl">>},
    maps:get(C, M, C).

str(V, Def) when is_binary(V) -> case string:trim(V) of <<>> -> Def; T -> binary:part(T, 0, min(byte_size(T), 40)) end;
str(_, Def) -> Def.

status() ->
    S = case np_cache:lget(np_audio_status) of M when is_map(M) -> M; _ -> #{<<"state">> => <<"idle">>} end,
    Langs = np_db:rows("SELECT l AS code, count(*) FILTER (WHERE k = 'm') AS movies, count(*) FILTER (WHERE k = 'e') AS episodes FROM ("
                       "SELECT DISTINCT 'm' AS k, m.id, x->>'lang' AS l FROM movies m, jsonb_array_elements(m.audio_tracks) x WHERE m.audio_of IS NULL AND jsonb_typeof(m.audio_tracks) = 'array' "
                       "UNION ALL SELECT DISTINCT 'e', e.id, x->>'lang' FROM episodes e, jsonb_array_elements(e.audio_tracks) x WHERE e.audio_of IS NULL AND jsonb_typeof(e.audio_tracks) = 'array') z "
                       "WHERE l <> '' GROUP BY l ORDER BY count(*) DESC LIMIT 40", []),
    Counts = np_db:row("SELECT (SELECT count(*) FROM movies WHERE audio_of IS NULL AND audio_tracks IS NOT NULL) AS movies_read, "
                       "(SELECT count(*) FROM movies WHERE audio_of IS NULL AND (source LIKE '/%' OR source LIKE 'file://%')) AS movies_files, "
                       "(SELECT count(*) FROM movies WHERE audio_of IS NULL AND jsonb_array_length(CASE WHEN jsonb_typeof(audio_tracks) = 'array' THEN audio_tracks ELSE '[]' END) > 1) AS movies_multi, "
                       "(SELECT count(*) FROM episodes WHERE audio_of IS NULL AND audio_tracks IS NOT NULL) AS episodes_read, "
                       "(SELECT count(*) FROM episodes WHERE audio_of IS NULL AND (source LIKE '/%' OR source LIKE 'file://%')) AS episodes_files, "
                       "(SELECT count(*) FROM movies WHERE audio_of IS NOT NULL) AS movie_copies, (SELECT count(*) FROM series WHERE audio_of IS NOT NULL) AS series_copies, "
                       "(SELECT count(*) FROM categories WHERE audio_lang <> '') AS categories", []),
    #{<<"rules">> => rules(), <<"job">> => S, <<"found">> => Langs, <<"counts">> => Counts}.

put_status(M) -> np_cache:lput(np_audio_status, M).

running() -> case np_cache:lget(np_audio_status) of #{<<"state">> := St} when St =:= <<"scanning">>; St =:= <<"applying">> -> true; _ -> false end.

%% read the audio tracks (rescan: every file again, else the ones not read yet), then apply the rules (not when the
%% admin only reads the files: nothing changes until he presses Apply)
scan(Opts) ->
    case running() of
        true -> {error, <<"A scan is already running">>};
        false ->
            put_status(#{<<"state">> => <<"scanning">>, <<"done">> => 0, <<"total">> => 0, <<"started">> => np_util:now()}),
            spawn(fun() ->
                try job(Opts)
                catch C:E:St ->
                    logger:error("vod audio scan ~p:~p ~p", [C, E, St]),
                    put_status(#{<<"state">> => <<"failed">>, <<"error">> => iolist_to_binary(io_lib:format("~p", [E])), <<"finished">> => np_util:now()})
                end
            end),
            ok
    end.

apply_now() ->
    case running() of
        true -> {error, <<"A scan is already running">>};
        false ->
            put_status(#{<<"state">> => <<"applying">>, <<"started">> => np_util:now()}),
            spawn(fun() -> try finish(#{}, 0, 0) catch C:E:St -> logger:error("vod audio apply ~p:~p ~p", [C, E, St]),
                put_status(#{<<"state">> => <<"failed">>, <<"error">> => iolist_to_binary(io_lib:format("~p", [E]))}) end end),
            ok
    end.

job(Opts) ->
    Re = maps:get(rescan, Opts, false),
    Ser = maps:get(<<"series">>, rules(), true),
    Items = np_db:rows("SELECT 'movies' AS t, id, source, coalesce(server_id, server_ids[1], 1) AS srv FROM movies "
                       "WHERE audio_of IS NULL AND (source LIKE '/%' OR source LIKE 'file://%') AND ($1 OR audio_tracks IS NULL) "
                       "UNION ALL SELECT 'episodes', id, source, coalesce(server_id, server_ids[1], 1) FROM episodes "
                       "WHERE $2 AND audio_of IS NULL AND (source LIKE '/%' OR source LIKE 'file://%') AND ($1 OR audio_tracks IS NULL) ORDER BY 4, 1, 2", [Re, Ser]),
    Total = length(Items),
    BySrv = lists:foldl(fun(I = #{<<"srv">> := S}, M) -> maps:update_with(S, fun(L) -> [I | L] end, [I], M) end, #{}, Items),
    {Done, Errs} = maps:fold(fun(Srv, L, {D, E}) ->
        lists:foldl(fun(B, {D1, E1}) ->
            E2 = E1 + batch(Srv, B),
            put_status(#{<<"state">> => <<"scanning">>, <<"done">> => D1 + length(B), <<"total">> => Total, <<"errors">> => E2,
                         <<"started">> => maps:get(<<"started">>, np_cache:lget(np_audio_status), np_util:now())}),
            {D1 + length(B), E2}
        end, {D, E}, chunks(lists:reverse(L), ?BATCH))
    end, {0, 0}, BySrv),
    case maps:get(apply, Opts, true) of
        true -> finish(Opts, Done, Errs);
        false -> put_status(#{<<"state">> => <<"done">>, <<"done">> => Done, <<"total">> => Done, <<"errors">> => Errs, <<"finished">> => np_util:now(),
                              <<"started">> => maps:get(<<"started">>, np_cache:lget(np_audio_status), np_util:now()), <<"result">> => #{<<"read">> => Done - Errs}})
    end.

%% one call to the server's engine; a file it cannot read is kept as read (no track), a server that does not answer: later
batch(Srv, Items) ->
    Paths = lists:usort([P || #{<<"source">> := P} <- Items]),
    case np_cluster:node_call(Srv, "/audio_tracks", #{<<"paths">> => Paths}, 180000) of
        {200, Body} ->
            Files = maps:get(<<"files">>, json:decode(Body), #{}),
            Rows = [#{<<"t">> => T, <<"id">> => Id, <<"a">> => maps:get(<<"tracks">>, maps:get(P, Files, #{}), [])}
                    || #{<<"t">> := T, <<"id">> := Id, <<"source">> := P} <- Items, maps:is_key(P, Files)],
            [np_db:q(["UPDATE ", T, " x SET audio_tracks = y.a FROM jsonb_to_recordset($1::jsonb) y(id bigint, a jsonb) WHERE x.id = y.id "
                      "AND x.audio_tracks IS DISTINCT FROM y.a"], [np_util:enc([R || R = #{<<"t">> := T1} <- Rows, T1 =:= T])])
             || T <- [<<"movies">>, <<"episodes">>], lists:any(fun(#{<<"t">> := T1}) -> T1 =:= T end, Rows)],
            length(Items) - length(Rows);
        Other ->
            logger:warning("vod audio: server ~p did not read ~b files: ~p", [Srv, length(Items), Other]),
            length(Items)
    end.

%% the rules, by ranges of ids (each call stays short), then the empty language categories go
finish(Opts, Done, Errs) ->
    R = rules(),
    St = maps:get(<<"started">>, np_cache:lget(np_audio_status), np_util:now()),
    put_status(#{<<"state">> => <<"applying">>, <<"done">> => Done, <<"total">> => Done, <<"errors">> => Errs, <<"started">> => St}),
    Rj = np_util:enc(R),
    %% series off: their language versions go back to the original
    Rs = case maps:get(<<"series">>, R, true) of true -> Rj; false -> np_util:enc(R#{<<"langs">> => []}) end,
    {Sum, Tm} = lists:foldl(fun({K, Tbl, Step}, Acc0) ->
        Max = np_util:int(np_db:val(["SELECT coalesce(max(id), 0) FROM ", Tbl], []), 0),
        lists:foldl(fun(Lo, {A, T}) ->
            Res = json:decode(np_db:val("SELECT np_audio_apply($1, $2::jsonb, $3, $4)::text", [K, case K of <<"series">> -> Rs; _ -> Rj end, Lo, Lo + Step - 1])),
            {maps:fold(fun(Kk, V, M) -> maps:update_with(Kk, fun(X) -> X + V end, V, M) end, A, maps:remove(<<"tmdb">>, Res)),
             [{Tbl, Id} || Id <- maps:get(<<"tmdb">>, Res, [])] ++ T}
        end, Acc0, lists:seq(0, Max, Step))
    end, {#{}, []}, [{<<"movie">>, "movies", 2000}, {<<"series">>, "series", 200}]),
    Tm =/= [] andalso np_tmdb:enabled() andalso spawn(fun() -> localize(lists:reverse(Tm), R) end),
    Clean = json:decode(np_db:val("SELECT np_audio_apply('cleanup', '{}'::jsonb, 0, 0)::text", [])),
    np_cache:bump(),
    case maps:get(<<"updated">>, Sum, 0) + maps:get(<<"added">>, Sum, 0) + maps:get(<<"removed">>, Sum, 0) > 0 andalso maps:get(auto, Opts, false) of
        true -> np_log:act(system, null, <<"audio_apply">>, <<"movies">>, null, Sum);
        false -> ok
    end,
    put_status(#{<<"state">> => <<"done">>, <<"done">> => Done, <<"total">> => Done, <<"errors">> => Errs, <<"started">> => St,
                 <<"finished">> => np_util:now(), <<"result">> => maps:merge(Sum, Clean)}).

%% a language version's TMDB info (title, plot, poster, episodes) in its own language, its title keeping its tag
localize(Items, R) ->
    Tags = maps:from_list([{maps:get(<<"code">>, L), maps:get(<<"tag">>, L, <<>>)} || L <- maps:get(<<"langs">>, R, [])]),
    lists:foreach(fun({Tbl, Id}) ->
        try localize(Tbl, Id, Tags) catch C:E:St -> logger:warning("audio TMDB ~s ~p: ~p:~p ~p", [Tbl, Id, C, E, lists:sublist(St, 3)]) end,
        timer:sleep(250)
    end, Items),
    np_cache:bump().

localize(Tbl, Id, Tags) ->
    Row = np_db:row(["SELECT tmdb_id, tmdb_language, audio_lang FROM ", Tbl, " WHERE id = $1"], [Id]),
    #{<<"tmdb_id">> := Tid, <<"tmdb_language">> := Lang, <<"audio_lang">> := Al} = Row,
    Name = case Tbl of
               "series" -> maps:get(<<"name">>, np_tmdb:fill_series(Id, true));
               _ -> D = np_tmdb:details(<<"movie">>, Tid, Lang), np_tmdb:save("movies", Id, D, true), maps:get(<<"name">>, D)
           end,
    Tag = case maps:get(Al, Tags, <<>>) of <<>> -> string:uppercase(Al); T -> T end,
    is_binary(Name) andalso Name =/= <<>> andalso
        np_db:q(["UPDATE ", Tbl, " SET name = $2 WHERE id = $1"], [Id, <<Name/binary, " [", Tag/binary, "]">>]).

chunks([], _) -> [];
chunks(L, N) when length(L) =< N -> [L];
chunks(L, N) -> {A, B} = lists:split(N, L), [A | chunks(B, N)].

%% who watches which movie / episode now (Movies / Series: Viewers column, like XC VM)
viewers() ->
    Now = np_util:now(),
    case np_cache:lget(np_vod_viewers) of
        {T, V} when T + 5 > Now -> V;
        _ ->
            %% like Manage Lines: a connection not seen for 45 s (lb_orphan_conn_ttl_s) is not counted
            Min = Now - min(3600, max(30, np_util:si(<<"lb_orphan_conn_ttl_s">>, 45))),
            Cs = [{Ty, np_util:int(C, 0)} || M = #{<<"type">> := Ty, <<"content_id">> := C} <- np_live:all(), Ty =:= <<"movie">> orelse Ty =:= <<"series">>,
                                              np_util:int(maps:get(<<"last_seen">>, M, Now), Now) >= Min],
            Count = fun(Ty) -> lists:foldl(fun({T1, I}, M) when T1 =:= Ty -> maps:update_with(I, fun(X) -> X + 1 end, 1, M); (_, M) -> M end, #{}, Cs) end,
            Eps = Count(<<"series">>),
            Ser = case maps:keys(Eps) of
                      [] -> #{};
                      Ids -> lists:foldl(fun(#{<<"id">> := E, <<"series_id">> := S}, M) -> maps:update_with(S, fun(X) -> X + maps:get(E, Eps) end, maps:get(E, Eps), M) end, #{},
                                         np_db:rows("SELECT id, series_id FROM episodes WHERE id = ANY($1::bigint[])", [Ids]))
                  end,
            Key = fun(M) -> maps:from_list([{integer_to_binary(K), N} || {K, N} <- maps:to_list(M)]) end,
            V = #{<<"movies">> => Key(Count(<<"movie">>)), <<"episodes">> => Key(Eps), <<"series">> => Key(Ser)},
            np_cache:lput(np_vod_viewers, {Now, V}),
            V
    end.

%% Quick tools > Link language categories (panels whose categories already hold one language): the movie / series
%% categories not linked yet, the language their name holds ("Action FR", "EN | Action", "VF - Action",
%% "Action (English)") and their name without it; the admin corrects them, then np_audio_import (schema.sql) links them
import_preview() ->
    R = rules(),
    Cats = np_db:rows("SELECT c.id, c.kind, c.name, c.audio_lang AS linked, np_audio_bname(c.name, c.audio_lang) AS bname, "
                      "(SELECT count(*) FROM movies m WHERE m.category_id = c.id AND m.audio_of IS NULL) "
                      "+ (SELECT count(*) FROM series s WHERE s.category_id = c.id AND s.audio_of IS NULL) AS titles "
                      "FROM categories c WHERE c.kind IN ('movie', 'series') ORDER BY c.kind, c.sort, c.id", []),
    Linked = np_db:rows("SELECT id, kind, name, audio_lang AS lang, np_norm(np_audio_bname(name, audio_lang)) AS norm FROM categories "
                        "WHERE kind IN ('movie', 'series') AND audio_of IS NULL AND audio_lang <> '' ORDER BY sort, id", []),
    %% every category: a linked one with its language (another one or another name links it again)
    Rows = [begin {L, B} = case Lk of <<>> -> detect(N); _ -> {Lk, Bn} end, maps:remove(<<"bname">>, C#{<<"lang">> => L, <<"base">> => B, <<"norm">> => norm(B)}) end
            || C = #{<<"name">> := N, <<"linked">> := Lk, <<"bname">> := Bn} <- Cats],
    #{<<"categories">> => Rows, <<"linked">> => Linked, <<"langs">> => maps:get(<<"langs">>, R, []), <<"base">> => maps:get(<<"base">>, R, <<>>)}.

import_apply(Items) when is_list(Items) ->
    L = [#{<<"id">> => np_util:int(maps:get(<<"id">>, I, 0), 0), <<"lang">> => code(maps:get(<<"lang">>, I, <<>>)),
           <<"base">> => case maps:get(<<"base">>, I, <<>>) of B when is_binary(B) -> string:trim(B); _ -> <<>> end} || I <- Items, is_map(I)],
    case [X || X = #{<<"lang">> := C, <<"id">> := Id} <- L, C =/= <<>>, Id > 0] of
        [] -> throw(<<"Give a language to at least one category">>);
        Ok ->
            Res = json:decode(np_db:val("SELECT np_audio_import($1::jsonb, $2::jsonb)::text", [np_util:enc(Ok), np_util:enc(rules())])),
            np_cache:bump(),
            Res
    end;
import_apply(_) -> throw(<<"Give a language to at least one category">>).

%% the language a category name holds and the name without it; a short code (FR, EN, VF, US...) only in capitals
%% ("Films de guerre" is not German)
detect(N) ->
    Toks = case re:run(N, "\\p{L}+", [global, unicode, ucp, {capture, first, index}]) of {match, M} -> [P || [P] <- M]; _ -> [] end,
    case [{L, P} || P = {S, Len} <- Toks, L <- [lang_word(binary:part(N, S, Len))], L =/= <<>>] of
        [{L, {S, Len}} | _] -> {L, clean(<<(binary:part(N, 0, S))/binary, " ", (binary:part(N, S + Len, byte_size(N) - S - Len))/binary>>, N)};
        [] -> {<<>>, N}
    end.

lang_word(T) ->
    case string:length(T) =< 3 andalso T =/= string:uppercase(T) of
        true -> <<>>;
        false -> maps:get(string:lowercase(T), lang_words(), <<>>)
    end.

lang_words() ->
    W = [{<<"fr">>, ["truefrench", "french", "francais", "français", "francophone", "vff", "vfq", "vfi", "vf", "vq", "quebec", "québec", "qc", "fra", "fre", "fr"]},
         {<<"en">>, ["english", "anglais", "eng", "en", "us", "usa", "uk"]},
         {<<"es">>, ["spanish", "espanol", "español", "espagnol", "castellano", "latino", "lat", "esp", "spa", "es"]},
         {<<"de">>, ["german", "deutsch", "allemand", "ger", "deu", "de"]},
         {<<"it">>, ["italian", "italiano", "italien", "ita", "it"]},
         {<<"pt">>, ["portuguese", "portugues", "português", "portugais", "brasil", "brazil", "por", "pt", "br"]},
         {<<"ar">>, ["arabic", "arabe", "ara", "ar"]},
         {<<"tr">>, ["turkish", "turc", "turk", "türk", "tur", "tr"]},
         {<<"nl">>, ["dutch", "nederlands", "neerlandais", "néerlandais", "nl"]},
         {<<"ru">>, ["russian", "russe", "rus", "ru"]},
         {<<"pl">>, ["polish", "polski", "polonais", "pl"]},
         {<<"hi">>, ["hindi"]},
         {<<"ko">>, ["korean", "coreen", "coréen", "kr"]},
         {<<"ja">>, ["japanese", "japonais", "jp"]},
         {<<"zh">>, ["chinese", "chinois", "cn"]}],
    maps:from_list([{unicode:characters_to_binary(X), C} || {C, Xs} <- W, X <- Xs]).

clean(B, N) ->
    Sep = "|:/•\\-–—",
    F = fun(S, P, To) -> re:replace(S, P, To, [global, unicode, {return, binary}]) end,
    S1 = F(B, "\\(\\s*\\)|\\[\\s*\\]|\\{\\s*\\}", " "),
    S2 = F(S1, "([" ++ Sep ++ "])\\s*(?=[" ++ Sep ++ "])", ""),
    S3 = F(S2, "\\s+", " "),
    case F(S3, "^[\\s._*" ++ Sep ++ "]+|[\\s._*" ++ Sep ++ "]+$", "") of <<>> -> N; S4 -> S4 end.

norm(B) -> re:replace(unicode:characters_to_nfd_binary(string:lowercase(B)), "[^a-z0-9]+", "", [global, unicode, {return, binary}]).
