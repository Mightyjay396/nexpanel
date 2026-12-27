-module(np_watch).
-behaviour(gen_server).
-export([start_link/0, scan_now/1, init/1, handle_call/3, handle_cast/2, handle_info/2, parse/3, forget/2, se/2]).

%% Watch folders, like XC_VM: every minute, folders whose interval is due are scanned on their server (Go /scan).
%% New files settled for 30 s are read by the engine (Go /sniff: real container, complete or not) and become movies or
%% episodes matched on TMDB (file name, [tmdbid-N] tag, folder name as fallback). The last result of every file is kept
%% in watch_logs (Results tab). Also checks provider accounts every 10 min.

-define(RETRY_S, 21600).
-define(EP_ONLY, ["(?i)^(.*?)[ \\-\\[\\(]*\\b(?:e|ep|episode|\\x{e9}pisode) ?(\\d{1,4})(?:v\\d)?(?=$|[ \\-\\[\\]\\(\\)])",
                  "^(.*?) - (\\d{1,4})(?:v\\d)?(?=$|[ \\[\\(])",
                  "^(.*?) x (\\d{1,3})(?=$| )",
                  "^()(\\d{1,4})(?=$| |-)"]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

scan_now(Id) -> gen_server:cast(?MODULE, {scan, Id}).

init([]) ->
    erlang:send_after(30000, self(), tick),
    {ok, #{running => #{}, prov => 0}}.

handle_call(_, _, S) -> {reply, ok, S}.

handle_cast({scan, Id}, S = #{running := R}) ->
    case maps:is_key(Id, R) of
        true -> {noreply, S};
        false ->
            {Pid, _} = spawn_monitor(fun() -> scan(Id) end),
            {noreply, S#{running := R#{Id => Pid}}}
    end.

handle_info(tick, S = #{prov := P}) ->
    erlang:send_after(60000, self(), tick),
    Due = catch np_db:rows("SELECT id FROM watch_folders WHERE enabled AND (last_scan IS NULL OR last_scan < now() - make_interval(mins => greatest(scan_minutes, 5)))", []),
    _ = is_list(Due) andalso [scan_now(Id) || #{<<"id">> := Id} <- Due] =/= x,
    Now = erlang:system_time(second),
    P2 = case Now - P > 600 of
             true -> spawn(fun() -> catch np_providers:check_all() end), Now;
             false -> P
         end,
    %% channels following their provider's name / logo: every 15 minutes
    Ns = maps:get(nsync, S, 0),
    Ns2 = case Now - Ns >= 900 of
              true -> spawn(fun() -> catch np_providers:sync_all() end), Now;
              false -> Ns
          end,
    {noreply, S#{prov := P2, nsync => Ns2}};
handle_info({'DOWN', _, process, Pid, Why}, S = #{running := R}) ->
    Why =/= normal andalso logger:error("watch folder scan crashed: ~p", [Why]),
    {noreply, S#{running := maps:filter(fun(_, P) -> P =/= Pid end, R)}};
handle_info(_, S) -> {noreply, S}.

status(Id, Msg) -> np_db:q("UPDATE watch_folders SET last_status = $2 WHERE id = $1", [Id, Msg]).

%% "import once" folders switch themselves off after their scan
scan(Id) ->
    R = scan1(Id),
    np_db:q("UPDATE watch_folders SET enabled = false WHERE id = $1 AND once", [Id]),
    R.

scan1(Id) ->
    F = own_kind(np_db:row("SELECT * FROM watch_folders WHERE id = $1", [Id])),
    #{<<"server_id">> := Srv, <<"path">> := Root} = F,
    status(Id, <<"scanning">>),
    case maps:get(<<"plex_mode">>, F, <<>>) of
        <<>> -> scan_files(F, Id, Srv, Root);
        _ ->
            %% a Plex library: its items come from Plex, not from a folder of the server
            case np_plex:list(F) of
                {ok, PRoot, Files, Extra} -> scanned(F#{<<"path">> => PRoot}, #{<<"files">> => Files}, Extra);
                {error, E} -> np_db:q("UPDATE watch_folders SET last_scan = now(), last_status = $2 WHERE id = $1", [Id, <<"Error: ", E/binary>>])
            end
    end.

scan_files(F, Id, Srv, Root) ->
    case np_cluster:node_call(Srv, "/scan", #{<<"path">> => Root, <<"exts">> => nz(maps:get(<<"extensions">>, F)),
                                              <<"flat">> => maps:get(<<"recursive">>, F, true) =:= false}, 180000) of
        {200, B} -> scanned(F, json:decode(B));
        {error, E} ->
            np_db:q("UPDATE watch_folders SET last_scan = now(), last_status = $2 WHERE id = $1",
                    [Id, iolist_to_binary(["Error: server unreachable (", io_lib:format("~0p", [E]), ")"])]);
        {_, B} ->
            Err = try maps:get(<<"error">>, json:decode(B)) catch _:_ -> <<"scan failed">> end,
            np_db:q("UPDATE watch_folders SET last_scan = now(), last_status = $2 WHERE id = $1", [Id, <<"Error: ", Err/binary>>])
    end.

%% a movie folder never puts a movie in a series category, nor a series folder a show in a movie category
%% (its type changed after its categories were chosen): those categories count as not set
own_kind(F = #{<<"kind">> := K}) ->
    Cs = [C || C <- [maps:get(<<"category_id">>, F), maps:get(<<"fb_category_id">>, F)], is_integer(C)],
    Ok = [I || #{<<"id">> := I} <- np_db:rows("SELECT id FROM categories WHERE kind = $1 AND id = ANY($2::bigint[])", [K, Cs])],
    maps:map(fun(Key, V) when Key =:= <<"category_id">>; Key =:= <<"fb_category_id">> -> case lists:member(V, Ok) of true -> V; false -> null end;
                (_, V) -> V end, F).

scanned(F, Dec) -> scanned(F, Dec, #{}).

scanned(F = #{<<"id">> := Id, <<"server_id">> := Srv}, Dec, Extra) ->
    Stream = maps:get(<<"plex_mode">>, F, <<>>) =:= <<"stream">>,
    Files = maps:get(<<"files">>, Dec, []),
    Sizes = maps:from_list([{P, S} || #{<<"path">> := P, <<"size">> := S} <- Files]),
    Known = sets:from_list([S || #{<<"source">> := S} <- np_db:rows(
        "SELECT source FROM movies WHERE server_id = $1 UNION ALL SELECT source FROM episodes WHERE server_id = $1", [Srv])], [{version, 2}]),
    Logs = maps:from_list([{P, L} || L = #{<<"path">> := P} <- np_db:rows(
        "SELECT path, status, size, extract(epoch FROM now() - updated_at)::int AS age FROM watch_logs WHERE folder_id = $1", [Id])]),
    Fresh = [Fi || Fi = #{<<"path">> := P} <- Files, not sets:is_element(P, Known)],
    {Writing, Ready} = lists:partition(fun(Fi) -> maps:get(<<"writing">>, Fi, false) =:= true end, Fresh),
    [log(F, P, {<<"writing">>, <<>>, null, <<"Still being copied, added once it stops changing">>}, #{size => S}) || #{<<"path">> := P, <<"size">> := S} <- Writing],
    Due = [P || #{<<"path">> := P, <<"size">> := S} <- Ready, retry(maps:get(P, Logs, undefined), S)],
    New = case np_util:int(np_db:setting(<<"watch_max_items">>), 0) of M when M > 0 -> lists:sublist(Due, M); _ -> Due end,
    %% items added before this check (or by an older version): their container is read once from the file
    Verify = lists:sublist([S || #{<<"source">> := S} <- np_db:rows(
        "SELECT source FROM movies WHERE watch_folder_id = $1 UNION ALL SELECT source FROM episodes WHERE watch_folder_id = $1", [Id]),
        maps:is_key(S, Sizes), not maps:is_key(S, Logs)], 2000),
    %% files read through Plex: the engine cannot open them on the disk
    Sniff = case Stream of true -> #{}; false -> sniff(Srv, New ++ Verify) end,
    Tmdb = maps:get(<<"use_tmdb">>, F) andalso np_tmdb:enabled(),
    Ctx = maps:merge(Extra, #{tmdb => Tmdb, lang => maps:get(<<"language">>, F), genres => genre_map(maps:get(<<"kind">>, F)), sizes => Sizes, sniff => Sniff}),
    Counts = lists:foldl(fun(P, Acc) ->
        R = case catch add_file(F, P, Ctx) of
                T = {St, _, _, _} when is_binary(St) -> T;
                E -> logger:error("watch folder ~p: ~s ~p", [Id, P, E]), {<<"failed">>, <<>>, null, <<"Could not be added (see the panel log)">>}
            end,
        log(F, P, R, #{size => maps:get(P, Sizes, 0), container => container(P, Sniff)}),
        maps:update_with(element(1, R), fun(N) -> N + 1 end, 1, Acc)
    end, #{}, New),
    Fixed = case Stream of true -> 0; false -> verify(F, Verify, Sniff, Sizes) end,
    Gone = case maps:get(<<"delete_missing">>, F) andalso Files =/= [] of true -> delete_missing(F, Sizes); false -> 0 end,
    _ = Files =/= [] andalso prune(Id, Logs, Sizes),
    _ = maps:get(<<"auto_subtitles">>, F) andalso not Stream andalso attach_subs(Srv, Files, maps:get(<<"subtitles">>, Dec, [])) =:= ok,
    _ = maps:get(<<"imported">>, Counts, 0) + maps:get(<<"upgraded">>, Counts, 0) + maps:get(<<"linked">>, Counts, 0) + Fixed + Gone > 0 andalso np_cache:bump() =:= ok,
    Added = maps:get(<<"imported">>, Counts, 0),
    Parts = [io_lib:format("~b ~s", [N, label(K)]) || K <- [<<"linked">>, <<"upgraded">>, <<"duplicate">>, <<"no_match">>, <<"no_category">>, <<"incomplete">>, <<"broken">>, <<"failed">>],
                                                      (N = maps:get(K, Counts, 0)) > 0]
            ++ [io_lib:format("~b still copying", [length(Writing)]) || Writing =/= []]
            ++ [io_lib:format("~b removed", [Gone]) || Gone > 0]
            ++ [io_lib:format("~b waiting (limit per scan)", [length(Due) - length(New)]) || length(Due) > length(New)],
    Msg = unicode:characters_to_binary([io_lib:format("OK: ~b new", [Added]), [[", ", P] || P <- Parts],
                            io_lib:format(" · ~b files~s", [length(Files), case Tmdb of true -> ""; false -> " (no TMDB)" end])]),
    np_db:q("UPDATE watch_folders SET last_scan = now(), last_status = $2, files_added = files_added + $3 WHERE id = $1", [Id, Msg, Added]).

%% results of files that are gone (renamed or replaced by Sonarr / Radarr, deleted) and were never added: no longer shown
%% as "still being copied" or as a problem for ever
prune(Id, Logs, Sizes) ->
    Gone = [P || {P, #{<<"status">> := St}} <- maps:to_list(Logs), not maps:is_key(P, Sizes),
                 lists:member(St, [<<"writing">>, <<"incomplete">>, <<"broken">>, <<"no_match">>, <<"no_category">>, <<"duplicate">>, <<"failed">>])],
    Gone =/= [] andalso np_db:q("DELETE FROM watch_logs WHERE folder_id = $1 AND path = ANY($2::text[])", [Id, Gone]).

label(<<"no_match">>) -> "no TMDB match";
label(<<"no_category">>) -> "without category";
label(<<"duplicate">>) -> "already in the panel";
label(<<"linked">>) -> "linked to existing items";
label(K) -> K.

%% a file that gave nothing last time is tried again when it changed, else every 6 h (TMDB is not asked at every scan)
retry(undefined, _) -> true;
retry(#{<<"status">> := <<"removed">>}, _) -> false;
retry(#{<<"status">> := St, <<"size">> := S0, <<"age">> := Age}, S) ->
    case lists:member(St, [<<"no_match">>, <<"no_category">>, <<"duplicate">>, <<"failed">>]) of
        true -> S =/= S0 orelse Age > ?RETRY_S;
        false -> true
    end.

%% engine read of the files' headers, by batches (an engine without /sniff answers nothing: names are trusted)
sniff(_, []) -> #{};
sniff(Srv, Paths) ->
    lists:foldl(fun(Batch, Acc) ->
        case np_cluster:node_call(Srv, "/sniff", #{<<"paths">> => Batch}, 120000) of
            {200, B} -> maps:merge(Acc, maps:get(<<"files">>, json:decode(B), #{}));
            _ -> Acc
        end
    end, #{}, chunks(Paths, 300)).

chunks([], _) -> [];
chunks(L, N) when length(L) =< N -> [L];
chunks(L, N) -> {A, B} = lists:split(N, L), [A | chunks(B, N)].

container(P, Sniff) ->
    case maps:get(P, Sniff, #{}) of
        #{<<"container">> := C} when is_binary(C), C =/= <<>> -> C;
        _ -> ext(P)
    end.

add_file(F, P, Ctx = #{sniff := Sniff, sizes := Sizes}) ->
    S = maps:get(P, Sniff, #{}),
    case {maps:get(<<"check_files">>, F), maps:get(<<"state">>, S, <<"ok">>), maps:get(<<"error">>, S, <<>>)} of
        {_, <<"unreadable">>, <<"denied">>} ->
            {<<"broken">>, <<>>, null, <<"The server cannot open this file: no read permission for NexPanel (give read access to all, "
                                         "e.g. chmod 644). Added at the next scan once readable">>};
        {true, <<"incomplete">>, _} -> {<<"incomplete">>, <<>>, null, <<"Incomplete file (still downloading or cut): added once it is complete">>};
        {true, <<"unreadable">>, _} -> {<<"broken">>, <<>>, null, <<"Not a readable video file">>};
        _ when map_get(<<"kind">>, F) =:= <<"movie">> ->
            %% a series episode ("Show S01E02") in a movie folder is never added as a movie
            case re:run(filename:basename(P), "(?i)(?:^|[ ._\\-\\[\\(])s\\d{1,4} ?e\\d{1,4}(?![0-9])", [unicode]) of
                {match, _} -> {<<"no_match">>, filename:basename(P), null, <<"A series episode (S01E02 in its name): it is added by a series watch folder, never as a movie">>};
                nomatch -> add(F, P, Ctx#{container => container(P, Sniff), size => maps:get(P, Sizes, 0)})
            end;
        _ -> add(F, P, Ctx#{container => container(P, Sniff), size => maps:get(P, Sizes, 0)})
    end.

add(F = #{<<"kind">> := <<"movie">>}, Path, Ctx = #{tmdb := Tmdb, lang := Lang, container := Cont}) ->
    {movie, Title, Year} = case plex(Path, Ctx) of
                               #{title := PT, year := PY} when is_binary(PT), PT =/= <<>> -> {movie, PT, PY};
                               _ -> parse(movie, maps:get(<<"path">>, F), Path)
                           end,
    D = case Tmdb of true -> movie_match(F, tagged(Path, Ctx), Title, Year, Lang); false -> undefined end,
    G = fun(K, Def) -> case D of #{K := V} when V =/= null, V =/= <<>> -> V; _ -> Def end end,
    Name = G(<<"name">>, Title),
    Dup = case {G(<<"tmdb_id">>, null), maps:get(<<"duplicate_tmdb">>, F)} of
              {null, _} -> undefined;
              {_, true} -> undefined;
              %% the same movie in this folder's language (its audio language, else the panel's for tracks with none): one
              %% file per language, whatever the folder; in another language it is added (np_audio: no copy in a language
              %% a file already has)
              {Tm, false} -> np_db:row("SELECT id, source, server_id FROM movies WHERE tmdb_id = $1 AND audio_of IS NULL "
                                       "AND ($2 = '' OR audio_lang IN ('', $2)) ORDER BY (audio_lang = $2) DESC, id LIMIT 1", [Tm, folder_lang(F)])
          end,
    {Cat, Bqs} = placement(F, D, Ctx),
    if
        Tmdb, D =:= undefined, not map_get(<<"ignore_no_match">>, F) ->
            {<<"no_match">>, Title, null, no_match_msg(Title, Year)};
        Dup =/= undefined ->
            replace_or_keep(<<"movies">>, F, Dup, Path, Ctx, Name);
        Cat =:= null ->
            {<<"no_category">>, Name, null, <<"No category: map its genres or set a fallback category">>};
        true ->
            case np_db:q("INSERT INTO movies(name, category_id, source, container, poster, plot, year, rating, duration_min, genre, tmdb_id, server_id, watch_folder_id) "
                         "VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13) ON CONFLICT DO NOTHING RETURNING id",
                         [Name, Cat, Path, Cont, G(<<"poster">>, <<>>), G(<<"plot">>, <<>>),
                          G(<<"year">>, Year), G(<<"rating">>, null), G(<<"duration_min">>, null), G(<<"genre">>, <<>>), G(<<"tmdb_id">>, null),
                          maps:get(<<"server_id">>, F), maps:get(<<"id">>, F)]) of
                {ok, 1, _, [{Mid}]} ->
                    is_map(D) andalso catch np_tmdb:save("movies", Mid, D, false),
                    bouquets(<<"movie_ids">>, Mid, Bqs), np_audio:new_title(movies, Mid), {<<"imported">>, Name, Mid, <<>>};
                _ -> {<<"failed">>, Name, null, <<"Could not be added">>}
            end
    end;
add(F, Path, Ctx) ->
    case case plex(Path, Ctx) of
             #{show := Sh, season := Sn, episode := En} when is_binary(Sh), Sh =/= <<>>, En > 0 -> {episode, Sh, Sn, En};
             _ -> parse(series, maps:get(<<"path">>, F), Path)
         end of
        {episode, Name, Season, Ep} -> episode(F, Path, Ctx, Name, Season, Ep);
        %% "Show - 1106", "Show E082", "02 Title": placed like Sonarr (absolute number of its "[tvdbid-N]" show)
        {number, Name, FSeason, N} -> {Season, Ep} = np_tmdb:tvdb_number(Path, FSeason, N), episode(F, Path, Ctx, Name, Season, Ep);
        _ -> {<<"no_match">>, filename:basename(Path), null, <<"No season / episode number in the file name (Show S01E02, 1x02 or an episode number)">>}
    end.

episode(F, Path, Ctx = #{lang := Lang, container := Cont}, Name, Season, Ep) ->
            Label = iolist_to_binary([Name, " ", se(Season, Ep)]),
            case series_id(F, Name, Path, Ctx) of
                no_match -> {<<"no_match">>, Label, null, no_match_msg(Name, null)};
                no_category -> {<<"no_category">>, Label, null, <<"No category: map its genres or set a fallback category">>};
                {Sid, TvId, SName} ->
                    Label2 = iolist_to_binary([SName, " ", se(Season, Ep)]),
                    case np_db:row("SELECT id, source, server_id FROM episodes WHERE series_id = $1 AND season = $2 AND episode = $3", [Sid, Season, Ep]) of
                        undefined ->
                            Info = case TvId of
                                       null -> #{};
                                       _ ->
                                           K = {np_season, TvId, Season},
                                           case get(K) of undefined -> put(K, np_tmdb:season(TvId, Season, Lang)), get(K); M -> M end
                                   end,
                            E = titles(F, Path, TvId, Season, Ep, maps:get(Ep, Info, #{})),
                            case np_db:q("INSERT INTO episodes(series_id, season, episode, title, source, container, plot, duration_min, server_id, watch_folder_id, image, rating, release_date) "
                                         "VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13) ON CONFLICT DO NOTHING RETURNING id",
                                         [Sid, Season, Ep, maps:get(<<"title">>, E, <<>>), Path, Cont, maps:get(<<"plot">>, E, <<>>),
                                          maps:get(<<"duration_min">>, E, null), maps:get(<<"server_id">>, F), maps:get(<<"id">>, F),
                                          maps:get(<<"image">>, E, <<>>), maps:get(<<"rating">>, E, null), maps:get(<<"release_date">>, E, <<>>)]) of
                                {ok, 1, _, [{EId}]} -> np_audio:new_title(episodes, EId), {<<"imported">>, Label2, EId, <<>>};
                                _ -> {<<"failed">>, Label2, null, <<"Could not be added">>}
                            end;
                        Old -> replace_or_keep(<<"episodes">>, F, Old, Path, Ctx, Label2)
                    end
            end.

%% TVDB-only series: "<series folder [tvdbid-N]>/.titles.json" {"S02E05": "Title"} names the episodes TVDB leaves untitled (XC VM)
titles(F, Path, TvId, Season, Ep, E) ->
    case np_tmdb:tvdb_only(TvId) andalso maps:get(<<"title">>, E, <<>>) =:= <<>> andalso
         re:run(Path, "(?i)^(.*\\[tvdb(?:id)?-\\d+\\])/", [{capture, all_but_first, binary}, unicode]) of
        {match, [Dir]} ->
            K = {np_titles, Dir},
            T = case get(K) of
                    undefined ->
                        T0 = case np_cluster:node_call(maps:get(<<"server_id">>, F), "/titles", #{<<"dir">> => Dir}, 15000) of
                                 {200, B} -> case catch json:decode(B) of #{<<"titles">> := M} when is_map(M) -> M; _ -> #{} end;
                                 _ -> #{}
                             end,
                        put(K, T0), T0;
                    T1 -> T1
                end,
            case maps:get(iolist_to_binary(se(Season, Ep)), T, <<>>) of
                Ti when is_binary(Ti), Ti =/= <<>> -> E#{<<"title">> => Ti};
                _ -> E
            end;
        _ -> E
    end.

%% what Plex said of this file, and its path with Plex's TMDB / TVDB id ("[tmdbid-603]") for the TMDB match
plex(Path, Ctx) -> maps:get(Path, maps:get(plex, Ctx, #{}), #{}).
tagged(Path, Ctx) ->
    case plex(Path, Ctx) of
        #{tag := T} when is_binary(T), T =/= <<>> -> <<Path/binary, " ", T/binary>>;
        _ -> Path
    end.

%% "S01E05", "S2026E05", "S22E1106" (never cut)
se(S, E) -> ["S", pad2(S), "E", pad2(E)].
pad2(N) when N < 10 -> [$0 | integer_to_list(N)];
pad2(N) -> integer_to_list(N).

no_match_msg(Title, null) -> <<"TMDB found nothing for \"", Title/binary, "\"">>;
no_match_msg(Title, Y) -> iolist_to_binary(["TMDB found nothing for \"", Title, "\" (", integer_to_binary(Y), ")"]).

%% XC_VM auto upgrade: the same TMDB movie (or the same episode) again in a bigger file of the same server replaces the old file
folder_lang(F) ->
    case maps:get(<<"audio_lang">>, F, <<>>) of
        L when is_binary(L), L =/= <<>> -> L;
        _ -> case maps:get(<<"untagged">>, np_audio:rules(), <<>>) of U when is_binary(U) -> U; _ -> <<>> end
    end.

%% an item imported without a file on any NexPanel server (e.g. from XC_VM, file on its own server) is linked to this file
replace_or_keep(Tab, F, #{<<"id">> := Id, <<"source">> := Old, <<"server_id">> := OSrv}, Path, #{sizes := Sizes, size := Size, container := Cont}, Name) ->
    Srv = maps:get(<<"server_id">>, F),
    Bigger = case maps:get(Old, Sizes, undefined) of undefined -> true; OS -> Size > OS end,
    Orphan = OSrv =:= null andalso not maps:is_key(Old, Sizes) andalso binary:first(<<Old/binary, "x">>) =:= $/,
    %% both files still there, in two different folders (two shows / movies TMDB mixes up): never swapped, the item keeps its file
    Elsewhere = OSrv =:= Srv andalso maps:is_key(Old, Sizes) andalso filename:dirname(Old) =/= filename:dirname(Path),
    Take = fun() -> R = np_db:q(["UPDATE ", Tab, " SET source = $2, container = $3, server_id = $4, watch_folder_id = $5, audio_tracks = NULL WHERE id = $1"],
                                [Id, Path, Cont, Srv, maps:get(<<"id">>, F)]),
                    %% the new file's audio tracks (np_audio: its language versions follow it)
                    np_audio:new_title(binary_to_atom(Tab), Id), R end,
    if
        Orphan ->
            Take(), {<<"linked">>, Name, Id, <<"Existing item now played from this file">>};
        OSrv =:= Srv, Bigger, not Elsewhere ->
            case maps:get(<<"auto_upgrade">>, F) of
                true -> Take(), {<<"upgraded">>, Name, Id, <<"Bigger file: replaces ", (filename:basename(Old))/binary>>};
                false -> {<<"duplicate">>, Name, Id, <<"Already in the panel as #", (integer_to_binary(Id))/binary>>}
            end;
        true ->
            Why = if OSrv =/= Srv -> <<" (on another server)">>;
                     Elsewhere -> <<" (its file is in another folder: ", (filename:basename(filename:dirname(Old)))/binary, ")">>;
                     true -> <<" (this file is not bigger)">> end,
            {<<"duplicate">>, Name, Id, <<"Already in the panel as #", (integer_to_binary(Id))/binary, Why/binary>>}
    end.

%% a TMDB / TVDB id in the path (Radarr / Sonarr names, like XC VM) first, then the title (and year), then the folder name
movie_match(F, Path, Title, Year, Lang) ->
    case np_tmdb:by_ids(<<"movie">>, Path, Lang) of
        undefined ->
            case np_tmdb:best(<<"movie">>, Title, Year, Lang) of
                undefined ->
                    Dir = filename:dirname(Path),
                    case maps:get(<<"fallback_title">>, F) andalso string:trim(Dir, trailing, "/") =/= string:trim(maps:get(<<"path">>, F), trailing, "/") of
                        true ->
                            {T2, Y2} = title_year(filename:basename(Dir)),
                            case {T2, Y2} =:= {Title, Year} orelse T2 =:= <<>> of true -> undefined; false -> np_tmdb:best(<<"movie">>, T2, Y2, Lang) end;
                        false -> undefined
                    end;
                D -> D
            end;
        D -> D
    end.

%% series of this folder (by folder / file name); else, like XC_VM, the series that already has this TMDB show (or this
%% name, when its TMDB show is not known); else created. One answer per show and scan (TMDB asked once).
series_id(F, Name, Path, Ctx) ->
    K = {np_series, string:lowercase(Name)},
    case get(K) of
        undefined -> R = series_id0(F, Name, Path, Ctx), put(K, R), R;
        R -> R
    end.

series_id0(F, Name, Path, Ctx = #{tmdb := Tmdb, lang := Lang}) ->
    case np_db:row("SELECT id, tmdb_id, name FROM series WHERE watch_folder_id = $1 AND lower(folder_name) = lower($2) LIMIT 1", [maps:get(<<"id">>, F), Name]) of
        #{<<"id">> := Id, <<"tmdb_id">> := T, <<"name">> := N} -> {Id, T, N};
        undefined ->
            Dt = case Tmdb of
                    true ->
                        case np_tmdb:by_ids(<<"tv">>, tagged(Path, Ctx), Lang) of
                            undefined ->
                                case np_tmdb:best(<<"tv">>, Name, null, Lang) of
                                    %% fallback title: the show name written in the file name ("Alertes.S06E13" in a folder "Alerts")
                                    undefined -> case maps:get(<<"fallback_title">>, F) andalso file_show(Path) of
                                                     Alt when is_binary(Alt), Alt =/= <<>>, Alt =/= Name -> np_tmdb:best(<<"tv">>, Alt, null, Lang);
                                                     _ -> undefined
                                                 end;
                                    D1 -> D1
                                end;
                            D0 -> D0
                        end;
                    false -> undefined
                end,
            D = case Dt =:= undefined andalso Tmdb andalso maps:get(<<"tvdb_fallback">>, F, true) of
                    true -> np_tmdb:tvdb(Path);
                    false -> Dt
                end,
            G = fun(K, Def) -> case D of #{K := V} when V =/= null, V =/= <<>> -> V; _ -> Def end end,
            Same = case {G(<<"tmdb_id">>, null), maps:get(<<"duplicate_tmdb">>, F)} of
                       {_, true} -> undefined;
                       {Tm, false} ->
                           ByTmdb = case Tm of null -> undefined; _ -> np_db:row("SELECT id, tmdb_id, name FROM series WHERE tmdb_id = $1 AND audio_of IS NULL ORDER BY id LIMIT 1", [Tm]) end,
                           case ByTmdb of
                               undefined -> np_db:row("SELECT id, tmdb_id, name FROM series WHERE audio_of IS NULL AND lower(CASE WHEN audio_lang <> '' THEN regexp_replace(name, ' \\[[^]]{1,12}\\]$', '') ELSE name END) IN (lower($1), lower($2)) AND ($3::int IS NULL OR tmdb_id IS NULL OR tmdb_id = $3) "
                                                      "ORDER BY (tmdb_id IS NOT NULL) DESC, id LIMIT 1", [Name, G(<<"name">>, Name), Tm]);
                               Row -> Row
                           end
                   end,
            {Cat, Bqs} = placement(F, D, Ctx),
            if
                Same =/= undefined -> #{<<"id">> := Sid, <<"tmdb_id">> := St, <<"name">> := Sn} = Same, {Sid, St, Sn};
                Tmdb, D =:= undefined, not map_get(<<"ignore_no_match">>, F) -> no_match;
                Cat =:= null -> no_category;
                true ->
                    SName = G(<<"name">>, Name),
                    {ok, 1, _, [{Id}]} = np_db:q("INSERT INTO series(name, category_id, poster, plot, year, rating, genre, tmdb_id, watch_folder_id, folder_name) "
                                                 "VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10) RETURNING id",
                                                 [SName, Cat, G(<<"poster">>, <<>>), G(<<"plot">>, <<>>), G(<<"year">>, null),
                                                  G(<<"rating">>, null), G(<<"genre">>, <<>>), G(<<"tmdb_id">>, null), maps:get(<<"id">>, F), Name]),
                    is_map(D) andalso catch np_tmdb:save("series", Id, D, false),
                    bouquets(<<"series_ids">>, Id, Bqs),
                    {Id, G(<<"tmdb_id">>, null), SName}
            end
    end.

%% the real container of items added before (their file is read once); logged as added
verify(_, [], _, _) -> 0;
verify(F, Paths, Sniff, Sizes) ->
    Srv = maps:get(<<"server_id">>, F),
    lists:foldl(fun(P, N) ->
        C = container(P, Sniff),
        {ok, M} = np_db:q("UPDATE movies SET container = $3 WHERE server_id = $1 AND source = $2 AND container <> $3", [Srv, P, C]),
        {ok, E} = np_db:q("UPDATE episodes SET container = $3 WHERE server_id = $1 AND source = $2 AND container <> $3", [Srv, P, C]),
        Item = np_db:row("SELECT id, name AS title FROM movies WHERE server_id = $1 AND source = $2 "
                         "UNION ALL SELECT e.id, s.name || ' S' || lpad(e.season::text, greatest(2, length(e.season::text)), '0') || 'E' || lpad(e.episode::text, greatest(2, length(e.episode::text)), '0') FROM episodes e "
                         "JOIN series s ON s.id = e.series_id WHERE e.server_id = $1 AND e.source = $2 LIMIT 1", [Srv, P]),
        {Id, T} = case Item of #{<<"id">> := I, <<"title">> := Ti} -> {I, Ti}; _ -> {null, <<>>} end,
        log(F, P, {<<"imported">>, T, Id, case M + E of 0 -> <<>>; _ -> <<"Container corrected to ", C/binary>> end},
            #{size => maps:get(P, Sizes, 0), container => C}),
        N + M + E
    end, 0, Paths).

%% XC_VM delete_missing: items of this folder whose file is gone are removed (never when the folder looks empty: unmounted disk)
delete_missing(F = #{<<"id">> := Id}, Sizes) ->
    Gone = fun(Tab) ->
        Rows = [R || R = #{<<"source">> := S} <- np_db:rows(["SELECT id, source FROM ", Tab, " WHERE watch_folder_id = $1"], [Id]), not maps:is_key(S, Sizes)],
        Ids = [I || #{<<"id">> := I} <- Rows],
        _ = Ids =/= [] andalso np_db:q(["DELETE FROM ", Tab, " WHERE id = ANY($1::bigint[])"], [Ids]) =/= x,
        [log(F, S, {<<"deleted">>, <<>>, null, <<"File gone: removed from the panel">>}, #{}) || #{<<"source">> := S} <- Rows],
        length(Rows)
    end,
    N = Gone("movies") + Gone("episodes"),
    np_db:q("DELETE FROM series s WHERE watch_folder_id = $1 AND NOT EXISTS (SELECT 1 FROM episodes e WHERE e.series_id = s.id)", [Id]),
    N.

%% deleted in the panel (movies, series, episodes): the file stays on its server and the watch folder does not add it again
%% (Results > Add again)
forget(Res, Ids) ->
    Ep = "SELECT e.server_id, e.source, s.name || ' S' || lpad(e.season::text, greatest(2, length(e.season::text)), '0') || 'E' || lpad(e.episode::text, greatest(2, length(e.episode::text)), '0') AS title "
         "FROM episodes e JOIN series s ON s.id = e.series_id WHERE ",
    Sql = case Res of
              <<"movies">> -> "SELECT server_id, source, name AS title FROM movies WHERE id = ANY($1::bigint[])";
              <<"episodes">> -> [Ep, "e.id = ANY($1::bigint[])"];
              <<"series">> -> [Ep, "e.series_id = ANY($1::bigint[])"]
          end,
    np_db:q(["INSERT INTO watch_logs(folder_id, kind, path, status, title, detail) SELECT f.id, f.kind, x.source, 'removed', x.title, "
             "'Deleted in the panel, the file is kept: not added again' FROM (", Sql, ") x JOIN watch_folders f ON f.server_id = x.server_id "
             "AND starts_with(x.source, rtrim(f.path, '/') || '/') ON CONFLICT (folder_id, path) DO UPDATE SET status = 'removed', "
             "title = EXCLUDED.title, detail = EXCLUDED.detail, item_id = NULL, updated_at = now()"], [Ids]),
    ok.

log(F, Path, {St, Title, Item, Detail}, Extra) ->
    np_db:q("INSERT INTO watch_logs(folder_id, kind, path, status, title, detail, item_id, container, size) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9) "
            "ON CONFLICT (folder_id, path) DO UPDATE SET status = $4, title = CASE WHEN $5 = '' THEN watch_logs.title ELSE $5 END, detail = $6, "
            "item_id = coalesce($7, CASE WHEN $4 IN ('imported', 'upgraded', 'linked', 'duplicate') THEN watch_logs.item_id END), "
            "container = CASE WHEN $8 = '' THEN watch_logs.container ELSE $8 END, size = CASE WHEN $9 = 0 THEN watch_logs.size ELSE $9 END, updated_at = now()",
            [maps:get(<<"id">>, F), maps:get(<<"kind">>, F), Path, St, Title, Detail, Item, maps:get(container, Extra, <<>>), maps:get(size, Extra, 0)]).

genre_map(Kind) ->
    maps:from_list([{G, {C, B}} || #{<<"genre_id">> := G, <<"category_id">> := C, <<"bouquet_ids">> := B}
                                   <- np_db:rows("SELECT genre_id, category_id, bouquet_ids FROM genre_map WHERE kind = $1", [Kind])]).

%% like XC_VM: forced category, else the first TMDB genre that has a category, else the fallback;
%% bouquets = the folder's + those of the genres, else the fallback bouquets
placement(F, D, #{genres := GM}) ->
    Gs = case D of #{<<"genre_ids">> := L} -> [maps:get(G, GM) || G <- L, maps:is_key(G, GM)]; _ -> [] end,
    Cat = case maps:get(<<"category_id">>, F) of
              null -> case [C || {C, _} <- Gs, C =/= null] of [C1 | _] -> C1; [] -> maps:get(<<"fb_category_id">>, F) end;
              C0 -> C0
          end,
    Bqs = lists:usort(nz(maps:get(<<"bouquet_ids">>, F)) ++ lists:append([nz(B) || {_, B} <- Gs])),
    {Cat, case Bqs of [] -> nz(maps:get(<<"fb_bouquet_ids">>, F)); _ -> Bqs end}.

nz(L) when is_list(L) -> L;
nz(_) -> [].

bouquets(_, _, []) -> ok;
bouquets(_, _, null) -> ok;
bouquets(Col, Id, Bqs) ->
    np_db:q(["UPDATE bouquets SET ", Col, " = array_append(", Col, ", $1) WHERE id = ANY($2::bigint[]) AND NOT ($1 = ANY(", Col, "))"], [Id, Bqs]).

ext(Path) -> string:lowercase(case filename:extension(Path) of <<".", E/binary>> -> E; _ -> <<"mp4">> end).

-define(JUNK, "(?i)[ \\[\\(]*\\b(2160p|1080p|720p|480p|4k|uhd|hdr|hdr10|bluray|blu-ray|brrip|bdrip|web-?dl|webrip|web|hdtv|dvdrip|x264|x265|h\\.?264|h\\.?265|hevc|avc|aac|ac3|dts|ddp?5\\.1|atmos|remux|proper|repack|multi|truefrench|french|vff|vfq|vostfr|subbed|dubbed)\\b.*$").

clean(B) ->
    S0 = re:replace(B, "[._]+", " ", [global, {return, binary}, unicode]),
    S1 = re:replace(S0, ?JUNK, "", [{return, binary}, unicode]),
    S2 = re:replace(S1, "\\s*[\\[\\(][^\\]\\)]*[\\]\\)]\\s*$", "", [{return, binary}, unicode]),
    string:trim(re:replace(S2, "\\s+", " ", [global, {return, binary}, unicode]), both, " -").

%% "Title (2021) 1080p" -> {Title, 2021}
title_year(Base) ->
    B0 = re:replace(Base, "[._]+", " ", [global, {return, binary}, unicode]),
    case re:run(B0, "^(.*?)[ \\(\\[-]*((?:19|20)\\d{2})(?:[ \\)\\]]|$)", [{capture, all_but_first, binary}, unicode]) of
        {match, [T, Y]} when T =/= <<>> -> {clean(T), binary_to_integer(Y)};
        _ -> {clean(Base), null}
    end.

%% movie: "Title (2021) 1080p.mkv" -> {movie, Title, 2021}; series: "Show/Season 1/Show S01E02.mkv" -> {episode, Show, 1, 2}
parse(movie, _Root, Path) ->
    {T, Y} = title_year(filename:rootname(filename:basename(Path))),
    {movie, T, Y};
parse(series, Root, Path) ->
    Base = filename:rootname(filename:basename(Path)),
    B0 = re:replace(Base, "[._]+", " ", [global, {return, binary}, unicode]),
    Rel = case string:prefix(Path, <<(string:trim(Root, trailing, "/"))/binary, "/">>) of nomatch -> filename:basename(Path); R -> R end,
    Dirs = lists:droplast(filename:split(Rel)),
    Show = fun(Pre) -> case [D || D <- Dirs, season_dir(D) =:= undefined] of [Top | _] -> clean(Top); [] -> clean(Pre) end end,
    case re:run(B0, "(?i)^(.*?)[ \\-\\[\\(]*(?:s(\\d{1,4})[ \\-]?ep? ?(\\d{1,4})|(\\d{1,2})x(\\d{2,3}))", [{capture, all_but_first, binary}, unicode]) of
        {match, Groups} ->
            {Pre, Se, Ep} = case Groups of
                                [P, S, E] -> {P, S, E};
                                [P, S, E, <<>>, <<>>] -> {P, S, E};
                                [P, <<>>, <<>>, S, E] -> {P, S, E}
                            end,
            case Show(Pre) of <<>> -> skip; Name -> {episode, Name, binary_to_integer(Se), binary_to_integer(Ep)} end;
        _ ->
            case number_only(B0, ?EP_ONLY) of
                {Pre, N} ->
                    FSeason = lists:last([undefined | [S || D <- Dirs, (S = season_dir(D)) =/= undefined]]),
                    case Show(Pre) of <<>> -> skip; Name -> {number, Name, FSeason, N} end;
                undefined -> skip
            end
    end.

%% "Season 2", "Saison 02", "S2" -> 2, "Specials" -> 0
season_dir(D) ->
    case re:run(D, "(?i)^(?:season|saison|s)\\s*(\\d+)$", [{capture, all_but_first, binary}]) of
        {match, [S]} -> binary_to_integer(S);
        _ -> case string:lowercase(D) of <<"specials">> -> 0; _ -> undefined end
    end.

%% an episode number without its season: "One Piece E1106", "Leadale - 03 MULTI", "The Order (2019) x 01", "02 Title"
%% (a 19xx / 20xx number is a year)
number_only(_, []) -> undefined;
number_only(B0, [P | Ps]) ->
    case re:run(B0, P, [{capture, all_but_first, binary}, unicode]) of
        {match, [Pre, N]} ->
            case re:run(N, "^(19|20)\\d\\d$") of nomatch -> {Pre, binary_to_integer(N)}; _ -> number_only(B0, Ps) end;
        _ -> number_only(B0, Ps)
    end.

file_show(Path) ->
    B0 = re:replace(filename:rootname(filename:basename(Path)), "[._]+", " ", [global, {return, binary}, unicode]),
    case re:run(B0, "(?i)^(.*?)[ \\-\\[\\(]*(?:s\\d{1,2}[ ]?e\\d{1,3}|\\d{1,2}x\\d{2,3})", [{capture, all_but_first, binary}, unicode]) of
        {match, [P]} -> clean(P);
        _ -> <<>>
    end.

%% Movie.mkv with Movie.srt, Movie.fr.srt or Movie.french.vtt next to it: subtitles of that movie / episode
attach_subs(_, _, []) -> ok;
attach_subs(Srv, Files, Subs) ->
    Vids = maps:from_list([{filename:rootname(P), P} || #{<<"path">> := P} <- Files]),
    Found = lists:foldl(fun(#{<<"path">> := S}, Acc) ->
        Root = filename:rootname(S),
        Hit = case maps:find(Root, Vids) of
                  {ok, V} -> {V, <<"und">>};
                  error ->
                      case maps:find(filename:rootname(Root), Vids) of
                          {ok, V} -> {V, string:lowercase(string:trim(filename:extension(Root), leading, "."))};
                          error -> none
                      end
              end,
        case Hit of
            none -> Acc;
            {Video, Lang0} ->
                Lang = case byte_size(Lang0) of N when N >= 2, N =< 12 -> Lang0; _ -> <<"und">> end,
                maps:update_with(Video, fun(L) -> [#{<<"lang">> => Lang, <<"label">> => Lang, <<"path">> => S} | L] end,
                                 [#{<<"lang">> => Lang, <<"label">> => Lang, <<"path">> => S}], Acc)
        end
    end, #{}, Subs),
    maps:foreach(fun(V, L) ->
        J = np_util:enc(lists:sort(fun(A, B) -> maps:get(<<"lang">>, A) =< maps:get(<<"lang">>, B) end, L)),
        np_db:q("UPDATE movies SET subtitles = $2::jsonb WHERE source = $1 AND server_id = $3 AND subtitles <> $2::jsonb", [V, J, Srv]),
        np_db:q("UPDATE episodes SET subtitles = $2::jsonb WHERE source = $1 AND server_id = $3 AND subtitles <> $2::jsonb", [V, J, Srv])
    end, Found).
