-module(np_plex).
-export([sections/2, sign_in/2, list/1, resolve/1]).

%% Plex libraries as watch folders (XC VM Plex module): the library is read from Plex (titles, TMDB / TVDB ids, seasons,
%% files). Played either through the engine, which reads the file from Plex with the token (never shown to players), or
%% from the file itself on a NexPanel server (Plex on the same disk, path mapping).

-define(PAGE, 1000).

req(Url, Token, Path) ->
    U = binary_to_list(iolist_to_binary([string:trim(Url, trailing, "/"), Path])),
    H = [{"accept", "application/json"}, {"x-plex-token", binary_to_list(Token)}, {"x-plex-client-identifier", "nexpanel"},
         {"x-plex-product", "NexPanel"}],
    case catch httpc:request(get, {U, H}, [{timeout, 60000}, {connect_timeout, 8000}, {autoredirect, false}, {ssl, [{verify, verify_none}]}],
                             [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, B}} -> case catch json:decode(B) of #{<<"MediaContainer">> := M} -> {ok, M}; _ -> {error, <<"Plex answered something else">>} end;
        {ok, {{_, 401, _}, _, _}} -> {error, <<"Plex refused the token">>};
        {ok, {{_, C, _}, _, _}} -> {error, iolist_to_binary(["Plex answered ", integer_to_list(C)])};
        _ -> {error, <<"Plex server unreachable: check its address and port (32400)">>}
    end.

%% the server's libraries, for the watch folder form
sections(Url, Token) ->
    case req(Url, Token, "/library/sections") of
        {ok, M} ->
            {ok, [#{<<"key">> => K, <<"title">> => T, <<"type">> => Ty, <<"locations">> => [P || #{<<"path">> := P} <- maps:get(<<"Location">>, D, [])]}
                  || D = #{<<"key">> := K, <<"title">> := T, <<"type">> := Ty} <- maps:get(<<"Directory">>, M, []), Ty =:= <<"movie">> orelse Ty =:= <<"show">>]};
        E -> E
    end.

%% the token of a Plex account (plex.tv); the password is never kept
sign_in(User, Pass) ->
    Body = iolist_to_binary(["user%5Blogin%5D=", uri_string:quote(User), "&user%5Bpassword%5D=", uri_string:quote(Pass)]),
    H = [{"accept", "application/json"}, {"x-plex-client-identifier", "nexpanel"}, {"x-plex-product", "NexPanel"}],
    case catch httpc:request(post, {"https://plex.tv/users/sign_in.json", H, "application/x-www-form-urlencoded", Body}, [{timeout, 20000}], [{body_format, binary}]) of
        {ok, {{_, C, _}, _, B}} when C =:= 200; C =:= 201 ->
            case catch json:decode(B) of #{<<"user">> := #{<<"authToken">> := T}} -> {ok, T}; _ -> {error, <<"plex.tv answered something else">>} end;
        {ok, {{_, 401, _}, _, _}} -> {error, <<"Wrong Plex email / password (two-step: use the token instead)">>};
        _ -> {error, <<"plex.tv unreachable">>}
    end.

all(F, Q) -> all(F, Q, 0, []).
all(F = #{<<"plex_url">> := Url, <<"plex_token">> := Tok, <<"plex_section">> := S}, Q, Start, Acc) ->
    case req(Url, Tok, ["/library/sections/", S, "/all?includeGuids=1", Q, "&X-Plex-Container-Start=", integer_to_list(Start),
                        "&X-Plex-Container-Size=", integer_to_list(?PAGE)]) of
        {ok, M} ->
            Items = maps:get(<<"Metadata">>, M, []),
            case length(Items) < ?PAGE of
                true -> {ok, Acc ++ Items};
                false -> all(F, Q, Start + ?PAGE, Acc ++ Items)
            end;
        E -> E
    end.

guid(Item) ->
    Ids = [I || #{<<"id">> := I} <- maps:get(<<"Guid">>, Item, [])],
    case [N || <<"tmdb://", N/binary>> <- Ids] of
        [Tm | _] -> <<"[tmdbid-", Tm/binary, "]">>;
        [] -> case [N || <<"tvdb://", N/binary>> <- Ids] of [Tv | _] -> <<"[tvdbid-", Tv/binary, "]">>; [] -> <<>> end
    end.

parts(Item) -> [P || #{<<"Part">> := Ps} <- lists:sublist(maps:get(<<"Media">>, Item, []), 1), P = #{<<"key">> := _, <<"file">> := _} <- lists:sublist(Ps, 1)].

%% {ok, Root, Files, Extra}: the files as the watch folder sees them (stream: plex://FOLDER/<file in the library>,
%% path: the file on the NexPanel server) and what Plex knows of each (ids, titles, seasons)
list(F = #{<<"id">> := Id, <<"kind">> := K, <<"plex_mode">> := Mode}) ->
    Items = case K of
                <<"movie">> -> all(F, "");
                _ -> case {all(F, "&type=2"), all(F, "&type=4")} of
                         {{ok, Shows}, {ok, Eps}} ->
                             Tags = maps:from_list([{R, guid(S)} || S = #{<<"ratingKey">> := R} <- Shows]),
                             {ok, [E#{<<"np_tag">> => maps:get(maps:get(<<"grandparentRatingKey">>, E, <<>>), Tags, <<>>)} || E <- Eps]};
                         {{error, _} = Er, _} -> Er;
                         {_, Er} -> Er
                     end
            end,
    case Items of
        {ok, L} ->
            Root = iolist_to_binary(["plex://", integer_to_list(Id)]),
            Rows = [row(F, Root, Mode, K, I, P) || I <- L, P <- parts(I)],
            %% two versions of the same title in Plex: the first one
            {Rows1, _} = lists:foldl(fun(skip, A) -> A;
                                        (R = {P, _, _, _}, {Acc, Seen}) -> case sets:is_element(P, Seen) of true -> {Acc, Seen}; false -> {[R | Acc], sets:add_element(P, Seen)} end
                                     end, {[], sets:new([{version, 2}])}, Rows),
            _ = Mode =:= <<"stream">> andalso Rows1 =/= [] andalso
                np_db:q("INSERT INTO plex_parts(source, folder_id, part) SELECT x->>'s', $1, x->>'p' FROM jsonb_array_elements($2::jsonb) x "
                        "ON CONFLICT (source) DO UPDATE SET folder_id = EXCLUDED.folder_id, part = EXCLUDED.part",
                        [Id, np_util:enc([#{<<"s">> => P, <<"p">> => Pk} || {P, _, _, Pk} <- Rows1])]),
            Extra = #{plex => maps:from_list([{P, X} || {P, _, X, _} <- Rows1])},
            {ok, case Mode of <<"stream">> -> Root; _ -> maps:get(<<"plex_to">>, F, <<>>) end,
             [#{<<"path">> => P, <<"size">> => S} || {P, S, _, _} <- Rows1], Extra};
        E -> E
    end.

row(F, Root, Mode, K, I, #{<<"key">> := Pk, <<"file">> := File} = Part) ->
    Size = case maps:get(<<"size">>, Part, 0) of N when is_integer(N) -> N; _ -> 0 end,
    Ext = filename:extension(File),
    {Path, ok} = case Mode of
                     <<"stream">> ->
                         %% a name the watch folder reads like any file: "Title (Year)/Title (Year).mkv", "Show/Season 1/Show S01E02.mkv"
                         Rel = case K of
                                   <<"movie">> -> T = safe(maps:get(<<"title">>, I, <<"Untitled">>)), Y = year(I), [T, Y, "/", T, Y, Ext];
                                   _ -> Sh = safe(maps:get(<<"grandparentTitle">>, I, <<"Show">>)),
                                        [Sh, "/Season ", integer_to_list(int(<<"parentIndex">>, I)), "/", Sh, " ",
                                         np_watch:se(int(<<"parentIndex">>, I), int(<<"index">>, I)), Ext]
                               end,
                         {iolist_to_binary([Root, "/", Rel]), ok};
                     _ -> {mapped(F, File), ok}
                 end,
    case Path of
        skip -> skip;
        _ ->
            Tag = case K of <<"movie">> -> guid(I); _ -> maps:get(<<"np_tag">>, I, <<>>) end,
            X = case K of
                    <<"movie">> -> #{tag => Tag, title => maps:get(<<"title">>, I, <<>>), year => maps:get(<<"year">>, I, null)};
                    _ -> #{tag => Tag, show => maps:get(<<"grandparentTitle">>, I, <<>>), season => int(<<"parentIndex">>, I), episode => int(<<"index">>, I)}
                end,
            {Path, Size, X, Pk}
    end.

%% path mode: the Plex path of the file on this server (Plex sees /data/media, NexPanel /mnt/media)
mapped(#{<<"plex_from">> := From, <<"plex_to">> := To}, File) ->
    case From of
        <<>> -> File;
        _ -> case string:prefix(File, string:trim(From, trailing, "/")) of
                 nomatch -> skip;
                 Rest -> iolist_to_binary([string:trim(To, trailing, "/"), Rest])
             end
    end.

safe(T) -> re:replace(T, "[/\\\\:*?\"<>|]", " ", [global, {return, binary}, unicode]).
year(#{<<"year">> := Y}) when is_integer(Y) -> [" (", integer_to_list(Y), ")"];
year(_) -> "".
int(K, M) -> case maps:get(K, M, 0) of N when is_integer(N) -> N; _ -> 0 end.

%% at play time: plex://FOLDER/... becomes the file's Plex address, the token goes in a header to Plex only
resolve(C = #{<<"sources">> := [<<"plex://", _/binary>> = S | _]}) ->
    case np_db:row("SELECT p.part, w.plex_url, w.plex_token FROM plex_parts p JOIN watch_folders w ON w.id = p.folder_id WHERE p.source = $1", [S]) of
        #{<<"part">> := Pk, <<"plex_url">> := Url, <<"plex_token">> := Tok} ->
            H = case maps:get(<<"headers">>, C, <<>>) of B when is_binary(B), B =/= <<>> -> <<B/binary, "\n">>; _ -> <<>> end,
            C#{<<"sources">> => [iolist_to_binary([string:trim(Url, trailing, "/"), Pk])], <<"headers">> => <<H/binary, "X-Plex-Token: ", Tok/binary>>,
               <<"direct_source">> => false};
        _ -> C#{<<"sources">> => []}
    end;
resolve(C) -> C.
