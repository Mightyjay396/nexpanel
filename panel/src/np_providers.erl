-module(np_providers).
-export([check/1, check_all/0, categories/2, items/3, import/4, relink/2, row/1, search/1, pick/1, series_episodes/1,
         sync_all/0, sync_stream/1, link_stream/1, live_link/1]).

%% Xtream accounts of upstream providers: account check, browse, manual import, link rewrite after credential change.
%% Provider requests go through the local Go engine (/fetch) so the provider proxy / user agent apply.

row(Id) -> np_db:row("SELECT p.*, coalesce(x.url, '') AS proxy_url FROM providers p LEFT JOIN source_proxies x ON x.id = p.proxy_id AND x.enabled WHERE p.id = $1", [Id]).

base(#{<<"url">> := U}) -> string:trim(U, trailing, "/").

api(#{<<"kind">> := <<"flussonic">>} = P, Params) -> np_fluss:api(P, Params);
api(P, Params) ->
    Q = uri_string:compose_query([{<<"username">>, maps:get(<<"username">>, P)}, {<<"password">>, maps:get(<<"password">>, P)} | Params]),
    Url = <<(base(P))/binary, "/player_api.php?", (iolist_to_binary(Q))/binary>>,
    case np_cluster:node_call(1, "/fetch", #{<<"url">> => Url, <<"proxy">> => maps:get(<<"proxy_url">>, P, <<>>), <<"ua">> => maps:get(<<"user_agent">>, P, <<>>)}, 130000) of
        {200, B} -> try json:decode(B) catch _:_ -> throw(<<"The provider did not answer with Xtream data">>) end;
        {Code, B} when is_integer(Code) ->
            throw(try maps:get(<<"error">>, json:decode(B)) catch _:_ -> <<"Provider error ", (integer_to_binary(Code))/binary>> end);
        {error, _} -> throw(<<"Streaming engine unreachable">>)
    end.

check_all() -> [catch check(Id) || #{<<"id">> := Id} <- np_db:rows("SELECT id FROM providers WHERE enabled", [])], ok.

check(Id) ->
    P = row(Id),
    try api(P, []) of
        #{<<"user_info">> := UI = #{<<"auth">> := A}} when A =:= 1; A =:= <<"1">> ->
            Exp = case maps:get(<<"exp_date">>, UI, null) of null -> null; <<>> -> null; E -> np_util:int(E, 0) end,
            np_db:q("UPDATE providers SET status = $2, max_connections = $3, active_cons = $4, expires_at = CASE WHEN $5::bigint > 0 THEN to_timestamp($5::bigint) END, "
                    "last_check = now() WHERE id = $1",
                    [Id, maps:get(<<"status">>, UI, <<"Active">>), np_util:int(maps:get(<<"max_connections">>, UI, 0), 0),
                     np_util:int(maps:get(<<"active_cons">>, UI, 0), 0), case Exp of null -> 0; _ -> Exp end]),
            {ok, row(Id)};
        _ -> fail(Id, <<"Login refused (wrong username or password)">>)
    catch throw:M -> fail(Id, M)
    end.

fail(Id, M) ->
    np_db:q("UPDATE providers SET status = $2, last_check = now() WHERE id = $1", [Id, <<"Error: ", M/binary>>]),
    {error, M}.

act(<<"live">>) -> {<<"get_live_categories">>, <<"get_live_streams">>, <<"stream_id">>};
act(<<"movie">>) -> {<<"get_vod_categories">>, <<"get_vod_streams">>, <<"stream_id">>};
act(<<"series">>) -> {<<"get_series_categories">>, <<"get_series">>, <<"series_id">>}.

categories(Id, Kind) ->
    {CA, _, _} = act(Kind),
    [#{<<"id">> => np_util:bin(maps:get(<<"category_id">>, C)), <<"name">> => maps:get(<<"category_name">>, C, <<>>)} || C <- list(api(row(Id), [{<<"action">>, CA}]))].

list(L) when is_list(L) -> L;
list(_) -> [].

table(<<"live">>) -> "streams";
table(<<"movie">>) -> "movies";
table(<<"series">>) -> "series".

%% provider items of one category (or all), with "imported" flag
items(Id, Kind, Cat) ->
    {_, SA, Key} = act(Kind),
    Ps = [{<<"action">>, SA}] ++ case Cat of <<>> -> []; undefined -> []; _ -> [{<<"category_id">>, Cat}] end,
    Rs = list(api(row(Id), Ps)),
    Have = sets:from_list([R || #{<<"provider_ref">> := R} <- np_db:rows(["SELECT provider_ref FROM ", table(Kind), " WHERE provider_id = $1"], [Id])], [{version, 2}]),
    [#{<<"id">> => Ref, <<"name">> => maps:get(<<"name">>, R, <<>>), <<"icon">> => icon(R), <<"category_id">> => np_util:bin(maps:get(<<"category_id">>, R, <<>>)),
       <<"epg_channel_id">> => nb(maps:get(<<"epg_channel_id">>, R, <<>>)), <<"container">> => nb(maps:get(<<"container_extension">>, R, <<>>)),
       <<"imported">> => sets:is_element(Ref, Have), <<"alive">> => maps:get(<<"alive">>, R, null)}
     || R <- Rs, Ref <- [np_util:bin(maps:get(Key, R, <<>>))]].

nb(null) -> <<>>;
nb(V) -> np_util:bin(V).

icon(R) -> nb(maps:get(<<"stream_icon">>, R, maps:get(<<"cover">>, R, <<>>))).

%% Opts: category_id (or 0 = provider category names), bouquet_ids, server_ids, always_on
import(Id, Kind, Refs0, Opts) ->
    P = row(Id),
    Refs = sets:from_list([np_util:bin(R) || R <- Refs0], [{version, 2}]),
    {CA, SA, Key} = act(Kind),
    Rs = [R || R <- list(api(P, [{<<"action">>, SA}])), sets:is_element(np_util:bin(maps:get(Key, R, <<>>)), Refs)],
    Have = sets:from_list([R || #{<<"provider_ref">> := R} <- np_db:rows(["SELECT provider_ref FROM ", table(Kind), " WHERE provider_id = $1"], [Id])], [{version, 2}]),
    Todo = [R || R <- Rs, not sets:is_element(np_util:bin(maps:get(Key, R)), Have)],
    Fixed = np_util:int(maps:get(<<"category_id">>, Opts, 0), 0),
    CatMap = case Fixed of
                 0 -> maps:from_list([{np_util:bin(maps:get(<<"category_id">>, C)), maps:get(<<"category_name">>, C, <<>>)} || C <- list(api(P, [{<<"action">>, CA}]))]);
                 _ -> #{}
             end,
    CatId = fun(R) ->
        case Fixed of
            0 -> local_cat(Kind, maps:get(np_util:bin(maps:get(<<"category_id">>, R, <<>>)), CatMap, null));
            _ -> Fixed
        end
    end,
    Bqs = [np_util:int(B) || B <- maps:get(<<"bouquet_ids">>, Opts, [])],
    Ids = [I || R <- Todo, I <- [catch insert(Kind, P, R, CatId(R), Opts)], is_integer(I)],
    Col = case Kind of <<"live">> -> <<"live_ids">>; <<"movie">> -> <<"movie_ids">>; <<"series">> -> <<"series_ids">> end,
    _ = Bqs =/= [] andalso Ids =/= [] andalso
        np_db:q(["UPDATE bouquets SET ", Col, " = (SELECT array_agg(DISTINCT x) FROM unnest(", Col, " || $1::bigint[]) x) WHERE id = ANY($2::bigint[])"], [Ids, Bqs]) =/= x,
    case Kind of
        <<"live">> -> [np_admin:stream_reload(I) || I <- Ids], np_epgmatch:match_streams(Ids);
        _ -> ok
    end,
    np_cache:bump(),
    #{<<"added">> => length(Ids), <<"skipped">> => sets:size(Refs) - length(Ids)}.

local_cat(_, null) -> null;
local_cat(Kind, Name) ->
    case np_db:val("SELECT id FROM categories WHERE kind = $1 AND lower(name) = lower($2) ORDER BY id LIMIT 1", [Kind, Name]) of
        I when is_integer(I) -> I;
        _ -> {ok, 1, _, [{I}]} = np_db:q("INSERT INTO categories(kind, name) VALUES ($1, $2) RETURNING id", [Kind, Name]), I
    end.

auth(P) -> <<(maps:get(<<"username">>, P))/binary, "/", (maps:get(<<"password">>, P))/binary, "/">>.

live_url(#{<<"kind">> := <<"flussonic">>} = P, Ref) -> np_fluss:live_url(P, Ref);
live_url(P, Ref) -> <<(base(P))/binary, "/live/", (auth(P))/binary, Ref/binary, ".", (maps:get(<<"output">>, P))/binary>>.

%% Live streams > Sources: a provider channel added to a channel as one more source (a backup): its link
live_link(B) ->
    Ref = np_util:bin(maps:get(<<"ref">>, B, <<>>)),
    P = case row(np_util:int(maps:get(<<"provider_id">>, B, 0), 0)) of undefined -> throw(<<"Provider not found">>); P0 -> P0 end,
    %% an Xtream channel number, or a Flussonic stream name ("sport/ch1")
    Re = case maps:get(<<"kind">>, P, <<"xtream">>) of <<"flussonic">> -> "^[A-Za-z0-9_][A-Za-z0-9_.-]*(/[A-Za-z0-9_][A-Za-z0-9_.-]*)*$"; _ -> "^[0-9]+$" end,
    re:run(Ref, Re) =/= nomatch orelse throw(<<"Choose a provider channel">>),
    #{<<"source">> => live_url(P, Ref), <<"provider_id">> => maps:get(<<"id">>, P), <<"provider_name">> => maps:get(<<"name">>, P), <<"ref">> => Ref}.

insert(<<"live">>, P, R, Cat, Opts) ->
    Ref = np_util:bin(maps:get(<<"stream_id">>, R)),
    Url = live_url(P, Ref),
    Srv = case maps:get(<<"server_ids">>, Opts, []) of [] -> [1]; S -> [np_util:int(X) || X <- S] end,
    {ok, 1, _, [{Id}]} = np_db:q(
        "INSERT INTO streams(name, category_id, sources, proxy_id, user_agent, epg_channel_id, logo, provider_id, provider_ref, server_ids, always_on) "
        "VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11) RETURNING id",
        [maps:get(<<"name">>, R, Ref), Cat, [Url], maps:get(<<"proxy_id">>, P), maps:get(<<"user_agent">>, P), nb(maps:get(<<"epg_channel_id">>, R, <<>>)),
         icon(R), maps:get(<<"id">>, P), Ref, Srv, maps:get(<<"always_on">>, Opts, true) =/= false]),
    Id;
insert(<<"movie">>, P, R, Cat, _Opts) ->
    Ref = np_util:bin(maps:get(<<"stream_id">>, R)),
    Ext = case nb(maps:get(<<"container_extension">>, R, <<>>)) of <<>> -> <<"mp4">>; E -> E end,
    Url = <<(base(P))/binary, "/movie/", (auth(P))/binary, Ref/binary, ".", Ext/binary>>,
    {ok, 1, _, [{Id}]} = np_db:q(
        "INSERT INTO movies(name, category_id, source, container, proxy_id, user_agent, poster, rating, year, tmdb_id, provider_id, provider_ref) "
        "VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12) RETURNING id",
        [maps:get(<<"name">>, R, Ref), Cat, Url, Ext, maps:get(<<"proxy_id">>, P), maps:get(<<"user_agent">>, P), icon(R),
         num(maps:get(<<"rating">>, R, null)), year(R), int_or_null(maps:get(<<"tmdb">>, R, null)), maps:get(<<"id">>, P), Ref]),
    Id;
insert(<<"series">>, P, R, Cat, _Opts) ->
    Ref = np_util:bin(maps:get(<<"series_id">>, R)),
    Info = api(P, [{<<"action">>, <<"get_series_info">>}, {<<"series_id">>, Ref}]),
    I = case maps:get(<<"info">>, Info, #{}) of M when is_map(M) -> M; _ -> #{} end,
    {ok, 1, _, [{Id}]} = np_db:q(
        "INSERT INTO series(name, category_id, poster, plot, year, rating, genre, provider_id, provider_ref) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9) RETURNING id",
        [maps:get(<<"name">>, R, Ref), Cat, icon(R), nb(maps:get(<<"plot">>, I, maps:get(<<"plot">>, R, <<>>))), year(R),
         num(maps:get(<<"rating">>, R, null)), nb(maps:get(<<"genre">>, R, <<>>)), maps:get(<<"id">>, P), Ref]),
    Eps = case maps:get(<<"episodes">>, Info, #{}) of E when is_map(E) -> lists:append(maps:values(E)); E when is_list(E) -> lists:append(E); _ -> [] end,
    [catch episode(P, Id, E) || E <- Eps, is_map(E)],
    Id.

episode(P, Sid, E) ->
    Ref = np_util:bin(maps:get(<<"id">>, E)),
    Ext = case nb(maps:get(<<"container_extension">>, E, <<>>)) of <<>> -> <<"mp4">>; X -> X end,
    I = case maps:get(<<"info">>, E, #{}) of M when is_map(M) -> M; _ -> #{} end,
    Dur = case np_util:int(maps:get(<<"duration_secs">>, I, 0), 0) of 0 -> null; S -> S div 60 end,
    np_db:q("INSERT INTO episodes(series_id, season, episode, title, source, container, proxy_id, plot, duration_min) "
            "VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9) ON CONFLICT DO NOTHING",
            [Sid, np_util:int(maps:get(<<"season">>, E, 1), 1), np_util:int(maps:get(<<"episode_num">>, E, 1), 1), nb(maps:get(<<"title">>, E, <<>>)),
             <<(base(P))/binary, "/series/", (auth(P))/binary, Ref/binary, ".", Ext/binary>>, Ext, maps:get(<<"proxy_id">>, P), nb(maps:get(<<"plot">>, I, <<>>)), Dur]).

num(null) -> null;
num(<<>>) -> null;
num(V) when is_number(V) -> V;
num(V) -> try binary_to_float(V) catch _:_ -> try float(binary_to_integer(V)) catch _:_ -> null end end.

int_or_null(V) -> case np_util:int(V, 0) of 0 -> null; I -> I end.

year(R) ->
    Y = np_util:int(maps:get(<<"year">>, R, 0), 0),
    case Y > 1900 of
        true -> Y;
        false ->
            D = nb(maps:get(<<"releaseDate">>, R, maps:get(<<"release_date">>, R, <<>>))),
            case re:run(<<D/binary, " ", (nb(maps:get(<<"name">>, R, <<>>)))/binary>>, "((?:19|20)\\d{2})", [{capture, all_but_first, binary}]) of
                {match, [X]} -> binary_to_integer(X);
                _ -> null
            end
    end.

%% credentials or URL changed: rewrite the sources of everything imported from this provider
relink(Old, New) ->
    case {base(Old), auth(Old)} =:= {base(New), auth(New)} of
        true -> ok;
        false ->
            Id = maps:get(<<"id">>, New),
            [begin
                 O = <<(base(Old))/binary, "/", K/binary, "/", (auth(Old))/binary>>,
                 N = <<(base(New))/binary, "/", K/binary, "/", (auth(New))/binary>>,
                 case K of
                     <<"live">> -> np_db:q("UPDATE streams SET sources = ARRAY(SELECT replace(x, $2, $3) FROM unnest(sources) x) WHERE provider_id = $1", [Id, O, N]);
                     <<"movie">> -> np_db:q("UPDATE movies SET source = replace(source, $2, $3) WHERE provider_id = $1", [Id, O, N]);
                     <<"series">> -> np_db:q("UPDATE episodes SET source = replace(source, $2, $3) WHERE series_id IN (SELECT id FROM series WHERE provider_id = $1)", [Id, O, N])
                 end
             end || K <- [<<"live">>, <<"movie">>, <<"series">>]],
            np_util:ctrl("/control", #{<<"action">> => <<"reload_all">>, <<"id">> => 0}),
            np_cluster:broadcast("/control", #{<<"action">> => <<"reload_all">>, <<"id">> => 0}),
            np_cache:bump(),
            ok
    end.

%% ---- Add movie / Add series / Add episode: pick from a provider (XC VM provider search) ---------------------------

%% the provider catalog (get_vod_streams / get_series), kept 10 minutes so searches do not download it again
catalog(Id, Kind) ->
    K = {np_prov_catalog, Id, Kind},
    Now = erlang:system_time(second),
    case np_cache:lget(K) of
        {T, L} when Now - T < 600 -> L;
        _ ->
            {_, SA, _} = act(Kind),
            np_cache:lput(K, {Now, list(api(row(Id), [{<<"action">>, SA}]))}),
            element(2, np_cache:lget(K))
    end.

%% #{provider_id (0 = every provider, the disabled ones too: imported ones start disabled), kind: movie | series | live,
%% q (name, or the provider's id)} -> 100 best matches; the providers are read at the same time
search(B) ->
    Kind = case maps:get(<<"kind">>, B, <<"movie">>) of <<"series">> -> <<"series">>; <<"live">> -> <<"live">>; _ -> <<"movie">> end,
    Q = string:lowercase(string:trim(np_util:bin(maps:get(<<"q">>, B, <<>>)))),
    byte_size(Q) >= 2 orelse throw(<<"Type at least 2 letters">>),
    Ps = case np_util:int(maps:get(<<"provider_id">>, B, 0), 0) of
             0 -> np_db:rows("SELECT id, name FROM providers ORDER BY enabled DESC, id", []);
             P -> np_db:rows("SELECT id, name FROM providers WHERE id = $1", [P])
         end,
    Ps =:= [] andalso throw(<<"No provider yet (Providers page)">>),
    {_, _, Key} = act(Kind),
    Cats = catalogs(Ps, Kind),
    Hits = lists:append([[#{<<"provider_id">> => Pid, <<"provider_name">> => PN, <<"ref">> => np_util:bin(maps:get(Key, R, <<>>)),
                            <<"name">> => N, <<"poster">> => icon(R), <<"year">> => year(R), <<"container">> => nb(maps:get(<<"container_extension">>, R, <<>>))}
                          || R <- L, is_map(R), N <- [nb(maps:get(<<"name">>, R, <<>>))],
                             binary:match(string:lowercase(N), Q) =/= nomatch orelse np_util:bin(maps:get(Key, R, <<>>)) =:= Q]
                         || {#{<<"id">> := Pid, <<"name">> := PN}, {ok, L}} <- Cats]),
    Failed = [<<PN/binary, " (", E/binary, ")">> || {#{<<"name">> := PN}, {error, E}} <- Cats],
    Hits =:= [] andalso Failed =/= [] andalso
        throw(iolist_to_binary(["Nothing found. Could not read: ", lists:join(<<", ">>, Failed)])),
    %% names starting with the search first, then the shortest
    Sorted = lists:sort(fun(A, C) -> rank(A, Q) =< rank(C, Q) end, Hits),
    lists:sublist(Sorted, 100).

%% every provider's catalog at once -> [{Provider, {ok, List} | {error, Why}}]
catalogs(Ps, Kind) ->
    Deadline = erlang:monotonic_time(millisecond) + 140000,
    Jobs = [{P, spawn_monitor(fun() -> exit({cat, try {ok, catalog(Id, Kind)} catch throw:E when is_binary(E) -> {error, E}; _:_ -> {error, <<"no answer">>} end}) end)}
            || P = #{<<"id">> := Id} <- Ps],
    [{P, receive
             {'DOWN', Ref, process, Pid, {cat, R}} -> R;
             {'DOWN', Ref, process, Pid, _} -> {error, <<"no answer">>}
         after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
             exit(Pid, kill), erlang:demonitor(Ref, [flush]), {error, <<"no answer">>}
         end} || {P, {Pid, Ref}} <- Jobs].

rank(#{<<"name">> := N}, Q) -> {case string:prefix(string:lowercase(N), Q) of nomatch -> 1; _ -> 0 end, byte_size(N)}.

%% what the form needs: movie -> its link; series -> its info + episodes (for Add episode: the episodes to choose from)
pick(B) ->
    Id = np_util:int(maps:get(<<"provider_id">>, B, 0), 0),
    Ref = np_util:bin(maps:get(<<"ref">>, B, <<>>)),
    P = case row(Id) of undefined -> throw(<<"Provider not found">>); P0 -> P0 end,
    case maps:get(<<"kind">>, B, <<"movie">>) of
        <<"series">> ->
            Info = api(P, [{<<"action">>, <<"get_series_info">>}, {<<"series_id">>, Ref}]),
            I = case maps:get(<<"info">>, Info, #{}) of M when is_map(M) -> M; _ -> #{} end,
            Eps = case maps:get(<<"episodes">>, Info, #{}) of E when is_map(E) -> lists:append(maps:values(E)); E when is_list(E) -> lists:append(E); _ -> [] end,
            #{<<"provider_id">> => Id, <<"provider_ref">> => Ref, <<"name">> => nb(maps:get(<<"name">>, I, <<>>)), <<"poster">> => nb(maps:get(<<"cover">>, I, <<>>)),
              <<"plot">> => nb(maps:get(<<"plot">>, I, <<>>)), <<"genre">> => nb(maps:get(<<"genre">>, I, <<>>)), <<"year">> => year(I),
              <<"rating">> => num(maps:get(<<"rating">>, I, null)),
              <<"episodes">> => lists:sort(fun(#{<<"season">> := S1, <<"episode">> := E1}, #{<<"season">> := S2, <<"episode">> := E2}) -> {S1, E1} =< {S2, E2} end,
                                           [ep_link(P, E) || E <- Eps, is_map(E)])};
        _ ->
            R = case [X || X <- catalog(Id, <<"movie">>), np_util:bin(maps:get(<<"stream_id">>, X, <<>>)) =:= Ref] of [X1 | _] -> X1; [] -> throw(<<"Movie not found at the provider">>) end,
            Ext = case nb(maps:get(<<"container_extension">>, R, <<>>)) of <<>> -> <<"mp4">>; X2 -> X2 end,
            #{<<"provider_id">> => Id, <<"provider_ref">> => Ref, <<"name">> => nb(maps:get(<<"name">>, R, <<>>)), <<"poster">> => icon(R),
              <<"source">> => <<(base(P))/binary, "/movie/", (auth(P))/binary, Ref/binary, ".", Ext/binary>>, <<"container">> => Ext,
              <<"year">> => year(R), <<"rating">> => num(maps:get(<<"rating">>, R, null)), <<"tmdb_id">> => int_or_null(maps:get(<<"tmdb">>, R, null))}
    end.

ep_link(P, E) ->
    Ref = np_util:bin(maps:get(<<"id">>, E)),
    Ext = case nb(maps:get(<<"container_extension">>, E, <<>>)) of <<>> -> <<"mp4">>; X -> X end,
    I = case maps:get(<<"info">>, E, #{}) of M when is_map(M) -> M; _ -> #{} end,
    #{<<"season">> => np_util:int(maps:get(<<"season">>, E, 1), 1), <<"episode">> => np_util:int(maps:get(<<"episode_num">>, E, 1), 1),
      <<"title">> => nb(maps:get(<<"title">>, E, <<>>)), <<"container">> => Ext, <<"plot">> => nb(maps:get(<<"plot">>, I, <<>>)),
      <<"image">> => nb(maps:get(<<"movie_image">>, I, <<>>)),
      <<"source">> => <<(base(P))/binary, "/series/", (auth(P))/binary, Ref/binary, ".", Ext/binary>>}.

%% a series created from a provider in the form: its episodes are added from that provider
series_episodes(Sid) ->
    case np_db:row("SELECT provider_id, provider_ref FROM series WHERE id = $1", [Sid]) of
        #{<<"provider_id">> := Pid, <<"provider_ref">> := Ref} when is_integer(Pid), Ref =/= <<>> ->
            P = row(Pid),
            Info = api(P, [{<<"action">>, <<"get_series_info">>}, {<<"series_id">>, Ref}]),
            Eps = case maps:get(<<"episodes">>, Info, #{}) of E when is_map(E) -> lists:append(maps:values(E)); E when is_list(E) -> lists:append(E); _ -> [] end,
            Before = np_db:val("SELECT count(*) FROM episodes WHERE series_id = $1", [Sid]),
            [catch episode(P, Sid, E) || E <- Eps, is_map(E)],
            np_cache:bump(),
            #{<<"added">> => np_db:val("SELECT count(*) FROM episodes WHERE series_id = $1", [Sid]) - Before};
        _ -> throw(<<"This series does not come from a provider">>)
    end.

%% ---- Name / logo sync with the provider (XC VM / XUI "Sync Title") -------------------------------------------------
%% A channel with Sync name / Sync logo follows its provider channel (provider_id + provider_ref), checked every 15 minutes
%% (np_watch) and right after it is saved. A channel not linked yet is linked from its source address:
%% .../[live/]USERNAME/PASSWORD/ID[.ext] of one of the provider accounts (same address first).

link_stream(Id) ->
    case np_db:row("SELECT sources, provider_id, provider_ref FROM streams WHERE id = $1", [Id]) of
        #{<<"provider_id">> := P, <<"provider_ref">> := R} when is_integer(P), R =/= <<>> -> {P, R};
        #{<<"sources">> := Ss} when is_list(Ss) ->
            Ps = np_db:rows("SELECT id, url, username, password FROM providers ORDER BY enabled DESC, id", []),
            case lists:sort([{Rank, Pid, Ref} || S <- Ss, is_binary(S), P = #{<<"id">> := Pid} <- Ps, {Rank, Ref} <- ref_in(S, P)]) of
                [{_, Pid, Ref} | _] ->
                    np_db:q("UPDATE streams SET provider_id = $2, provider_ref = $3 WHERE id = $1", [Id, Pid, Ref]),
                    {Pid, Ref};
                [] -> none
            end;
        _ -> none
    end.

ref_in(S, #{<<"url">> := Url, <<"username">> := U, <<"password">> := Pw}) when U =/= <<>>, Pw =/= <<>> ->
    Re = ["/(?:live/)?\\Q", U, "\\E/\\Q", Pw, "\\E/([0-9]+)(?:\\.[A-Za-z0-9]+)?(?:[?#].*)?$"],
    case catch re:run(S, iolist_to_binary(Re), [{capture, all_but_first, binary}]) of
        {match, [R]} -> [{case host(S) =:= host(Url) of true -> 0; false -> 1 end, R}];
        _ -> []
    end;
ref_in(_, _) -> [].

host(U) -> case uri_string:parse(U) of #{host := H} -> {string:lowercase(H), maps:get(port, uri_string:parse(U), 0)}; _ -> U end.

%% every channel to sync, provider by provider (one catalog download each); the number of channels changed
sync_all() ->
    [catch link_stream(Id) || #{<<"id">> := Id} <- np_db:rows("SELECT id FROM streams WHERE (sync_name OR sync_logo) AND (provider_id IS NULL OR provider_ref = '')", [])],
    Ps = np_db:rows("SELECT DISTINCT s.provider_id FROM streams s JOIN providers p ON p.id = s.provider_id AND p.enabled "
                    "WHERE (s.sync_name OR s.sync_logo) AND s.provider_ref <> ''", []),
    N = lists:sum([try sync_provider(P, all) catch _:_ -> 0 end || #{<<"provider_id">> := P} <- Ps]),
    _ = N > 0 andalso np_cache:bump() =:= ok,
    N.

%% one channel, now (Sync now, or after it is saved): #{linked, provider, ref, name, logo, changed}
sync_stream(Id) ->
    case link_stream(Id) of
        none -> throw(<<"Not linked to a provider channel: its source is not a provider link. Choose the provider channel.">>);
        {Pid, Ref} ->
            row(Pid) =:= undefined andalso throw(<<"Provider not found">>),
            N = sync_provider(Pid, Id),
            _ = N > 0 andalso np_cache:bump() =:= ok,
            S = np_db:row("SELECT name, logo FROM streams WHERE id = $1", [Id]),
            #{<<"linked">> => true, <<"provider_id">> => Pid, <<"provider_name">> => np_db:val("SELECT name FROM providers WHERE id = $1", [Pid]),
              <<"provider_ref">> => Ref, <<"name">> => maps:get(<<"name">>, S), <<"logo">> => maps:get(<<"logo">>, S), <<"changed">> => N > 0}
    end.

sync_provider(Pid, Only) ->
    L = list(api(row(Pid), [{<<"action">>, <<"get_live_streams">>}])),
    np_cache:lput({np_prov_catalog, Pid, <<"live">>}, {erlang:system_time(second), L}),
    M = maps:from_list([{np_util:bin(maps:get(<<"stream_id">>, R, <<>>)), R} || R <- L, is_map(R)]),
    Rows = case Only of
               all -> np_db:rows("SELECT id, name, logo, sync_name, sync_logo, provider_ref FROM streams WHERE provider_id = $1 AND (sync_name OR sync_logo)", [Pid]);
               Id -> np_db:rows("SELECT id, name, logo, sync_name, sync_logo, provider_ref FROM streams WHERE id = $1 AND (sync_name OR sync_logo)", [Id])
           end,
    length([I || Row = #{<<"id">> := I} <- Rows, apply_sync(Row, M)]).

apply_sync(#{<<"id">> := Id, <<"name">> := Name, <<"logo">> := Logo, <<"sync_name">> := SN, <<"sync_logo">> := SL, <<"provider_ref">> := Ref}, M) ->
    case maps:get(Ref, M, undefined) of
        undefined -> false;
        R ->
            N = string:trim(nb(maps:get(<<"name">>, R, <<>>))),
            I = string:trim(icon(R)),
            Name2 = case SN =:= true andalso N =/= <<>> of true -> N; false -> Name end,
            Logo2 = case SL =:= true andalso I =/= <<>> of true -> I; false -> Logo end,
            case Name2 =:= Name andalso Logo2 =:= nb(Logo) of
                true -> false;
                false ->
                    np_db:q("UPDATE streams SET name = $2, logo = $3, synced_at = now() WHERE id = $1", [Id, Name2, Logo2]),
                    np_log:act(undefined, <<>>, <<"provider_sync">>, <<"stream">>, Id,
                               maps:merge(case Name2 =/= Name of true -> #{<<"old_name">> => Name, <<"name">> => Name2}; false -> #{} end,
                                          case Logo2 =/= nb(Logo) of true -> #{<<"logo">> => Logo2}; false -> #{} end)),
                    true
            end
    end.
