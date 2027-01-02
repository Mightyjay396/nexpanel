-module(np_xtream).
-export([player_api/1, m3u/1, xmltv/1, path/2, params/1, line/2, live_order/0, vname/1, by_year/3]).

%% Xtream Codes compatible API (player_api.php, get.php, xmltv.php)

params(Req) ->
    Qs = try cowboy_req:parse_qs(Req) catch _:_ -> [] end,
    {Form, R} = case cowboy_req:has_body(Req) of
                    true -> try form(Req) catch _:_ -> {[], Req} end;
                    false -> {[], Req}
                end,
    {maps:from_list([{K, V} || {K, V} <- Qs ++ Form, is_binary(V)]), R}.

%% a POST form: urlencoded or multipart/form-data (some apps), both taken like XUI's PHP $_REQUEST
form(Req) ->
    case cowboy_req:parse_header(<<"content-type">>, Req) of
        {<<"multipart">>, <<"form-data">>, _} -> parts(Req, []);
        _ -> {ok, F, R} = cowboy_req:read_urlencoded_body(Req), {F, R}
    end.

parts(Req, Acc) ->
    case cowboy_req:read_part(Req) of
        {done, R} -> {lists:reverse(Acc), R};
        {ok, H, R} ->
            case {cow_multipart:form_data(H), cowboy_req:read_part_body(R, #{length => 65536})} of
                {{data, K}, {ok, V, R2}} -> parts(R2, [{K, V} | Acc]);
                {_, {_, _, R2}} -> parts(R2, Acc)
            end
    end.

%% line lookup with the security settings: blocked IPs, failed-login and brute force counters, case sensitivity,
%% and the line's restrictions when "Restrictions on playlists & API" is on
line(P, Req) ->
    Ip = np_util:ip(Req),
    U = maps:get(<<"username">>, P, <<>>),
    Pass = maps:get(<<"password">>, P, <<>>),
    Refused = fun(Msg) -> np_clientlog:api(Req, api_kind(Req), Msg, U, Pass), undefined end,
    case np_lines:banned(Ip) of
        true -> Refused(<<"ip banned">>);
        false ->
            case np_db:row(np_lines:line_sql(), [U]) of
                #{<<"password">> := Pw} = L ->
                    case np_util:same(Pw, Pass) of
                        true -> case np_lines:api_ok(L, Req) of true -> L; false -> Refused(<<"restrictions on playlists and API">>) end;
                        false -> np_lines:auth_fail(Ip, U, Pass), Refused(<<"invalid credentials">>)
                    end;
                _ -> np_lines:auth_fail(Ip, U, <<>>), Refused(<<"invalid credentials">>)
            end
    end.

%% what the refused request was for (Logs > Client logs)
api_kind(Req) ->
    P = cowboy_req:path(Req),
    case [K || {K, Ps} <- [{<<"enigma2">>, [<<"enigma2">>]}, {<<"xmltv">>, [<<"xmltv">>, <<"/epg/">>]}, {<<"m3u">>, [<<"get.php">>, <<"/playlist/">>]}],
               binary:match(P, Ps) =/= nomatch] of
        [K | _] -> K;
        [] -> <<"api">>
    end.

bq(L) -> case maps:get(<<"bouquet_ids">>, L) of null -> []; B -> B end.

%% cache key part for the line's bouquet set
bqk(L) -> lists:join(<<"-">>, [integer_to_binary(I) || I <- case by_bouquet() of true -> bq(L); false -> lists:usort(bq(L)) end]).

%% channel order: "manual" (category order, then channel order) or "bouquet" (order of the line's bouquets, then order inside each bouquet), like XUI
by_bouquet() -> np_db:setting(<<"channel_order">>) =:= <<"bouquet">>.
live_order() ->
    case by_bouquet() of
        true -> "(SELECT min(array_position($1::bigint[], b.id)::bigint * 1000000 + array_position(b.live_ids, s.id)) FROM bouquets b "
                "WHERE b.id = ANY($1::bigint[]) AND s.id = ANY(b.live_ids)), s.id";
        false -> "c.sort NULLS LAST, c.name, s.sort, s.id"
    end.

%% movies/series in bouquet order: order of the line's bouquets, then order inside each bouquet
bq_order(Col, A) ->
    ["(SELECT min(array_position($1::bigint[], b.id)::bigint * 1000000 + array_position(b.", Col, ", ", A, ".id)) FROM bouquets b "
     "WHERE b.id = ANY($1::bigint[]) AND ", A, ".id = ANY(b.", Col, ")), ", A, ".id"].

player_api(Req0) -> player_api_req(Req0, #{}).

%% XC VM / XUI addresses with the account in the path: /playlist/U/P[/type], /player_api/U/P[/action], /epg/U/P[/gz]
path(Kind, Req) ->
    Seg = [uri_string:percent_decode(S) || S <- binary:split(cowboy_req:path(Req), <<"/">>, [global]), S =/= <<>>],
    case {Kind, tl(Seg)} of
        {playlist, [U, Pw | T]} when length(T) =< 1 -> m3u_req(Req, (acct(U, Pw))#{<<"type">> => case T of [Ty] -> Ty; [] -> <<"m3u_plus">> end});
        {player_api, [U, Pw]} -> player_api_req(Req, acct(U, Pw));
        {player_api, [U, Pw, A]} -> player_api_req(Req, (acct(U, Pw))#{<<"action">> => A});
        {epg, [U, Pw]} -> xmltv_req(Req, acct(U, Pw));
        {epg, [U, Pw, <<"gz">>]} -> xmltv_req(Req, (acct(U, Pw))#{<<"gzip">> => <<"1">>});
        _ -> cowboy_req:reply(404, #{<<"content-type">> => <<"text/plain">>}, <<"404 Not Found">>, Req)
    end.

acct(U, Pw) -> #{<<"username">> => U, <<"password">> => Pw}.

player_api_req(Req0, Extra) ->
    {P0, Req} = params(Req0),
    P = maps:merge(P0, Extra),
    case np_util:sb(<<"disable_player_api">>) of
        true -> np_util:reply(Req, 403, np_util:enc(#{<<"user_info">> => #{<<"auth">> => 0}}));
        false -> player_api(P, Req)
    end.

player_api(P, Req) ->
    case line(P, Req) of
        undefined -> np_util:ok(Req, #{<<"user_info">> => #{<<"auth">> => 0}});
        L ->
            Act = maps:get(<<"action">>, P, <<>>),
            case Act =/= <<>> andalso not (maps:get(<<"enabled">>, L) andalso maps:get(<<"valid">>, L)) of
                true -> np_util:ok(Req, <<"[]">>);
                false -> action(Act, P, L, Req)
            end
    end.

tz() -> case np_db:setting(<<"timezone">>) of T when is_binary(T), T =/= <<>> -> T; _ -> <<"UTC">> end.

j(Req, Sql, Params) ->
    case np_db:json(Sql, Params) of
        {ok, J} -> np_util:ok(Req, J);
        E -> logger:error("xtream sql ~p", [E]), np_util:ok(Req, <<"[]">>)
    end.

%% cached catalogue response (Valkey, invalidated on any content change)
cj(Req, Key, Ttl, Sql, Params) ->
    case np_cache:xt(Key, Ttl, fun() -> case np_db:json(Sql, Params) of {ok, J} -> J; E -> logger:error("xtream sql ~p", [E]), error end end) of
        B when is_binary(B) -> np_util:ok(Req, np_logos:imgs(Req, B));
        _ -> np_util:ok(Req, <<"[]">>)
    end.

catkey(P) -> case cat(P) of null -> <<"all">>; C -> integer_to_binary(C) end.

cat(P) -> case np_util:int(maps:get(<<"category_id">>, P, <<>>), 0) of 0 -> null; C -> C end.

action(<<>>, _P, L, Req) ->
    Lid = maps:get(<<"id">>, L),
    Active = np_live:active(Lid),
    %% a full address of a domain behind a proxy may have no port (https://tv.example.com = 443)
    #{scheme := Scheme, host := Host} = Uri = uri_string:parse(np_util:public_base(Req)),
    PortI = maps:get(port, Uri, case Scheme of <<"https">> -> 443; _ -> 80 end),
    Port = integer_to_binary(PortI),
    Https = case Scheme of <<"https">> -> Port; _ -> integer_to_binary(np_util:si(<<"https_port">>, 25463)) end,
    j(Req, "SELECT json_build_object('user_info', json_build_object('username', username, 'password', password, 'message', CASE WHEN app_message <> '' THEN app_message ELSE $2::text END, 'auth', 1, "
           "'status', CASE WHEN NOT enabled THEN 'Disabled' WHEN expires_at < now() THEN 'Expired' ELSE 'Active' END, "
           "'exp_date', CASE WHEN expires_at IS NULL THEN NULL ELSE extract(epoch FROM expires_at)::bigint::text END, "
           "'is_trial', CASE WHEN is_trial THEN '1' ELSE '0' END, 'active_cons', $3::text, 'created_at', extract(epoch FROM created_at)::bigint::text, "
           "'max_connections', max_connections::text, 'allowed_output_formats', allowed_formats), "
           "'server_info', json_build_object('url', $4::text, 'port', $5::text, 'https_port', $7::text, 'server_protocol', $8::text, 'rtmp_port', '0', "
           "'timezone', $6::text, 'timestamp_now', extract(epoch FROM now())::bigint, 'time_now', to_char(now() AT TIME ZONE $6::text, 'YYYY-MM-DD HH24:MI:SS'), 'process', true)) "
           "FROM lines WHERE id = $1",
      [Lid, api_message(), integer_to_binary(Active), Host, Port, tz(), Https, Scheme]);

action(<<"get_live_categories">>, _P, L, Req) -> cats(Req, <<"live">>, "streams", "live_ids", L);
action(<<"get_vod_categories">>, _P, L, Req) -> cats(Req, <<"movie">>, "movies", "movie_ids", L);
action(<<"get_series_categories">>, _P, L, Req) -> cats(Req, <<"series">>, "series", "series_ids", L);

action(<<"get_live_streams">>, P, L, Req) ->
    cj(Req, ["live:", bqk(L), ":", catkey(P)], 300, ["SELECT coalesce(json_agg(json_build_object('num', rn, 'name', name, 'stream_type', CASE WHEN stream_type = 'radio' THEN 'radio_streams' ELSE 'live' END, 'stream_id', id, 'stream_icon', np_img(logo), "
           "'epg_channel_id', nullif(epg_channel_id, ''), 'added', extract(epoch FROM created_at)::bigint::text, 'category_id', coalesce(cat::text, ''), "
           "'category_ids', to_json(array_remove(category_id || category_ids, NULL)), 'custom_sid', '', 'tv_archive', CASE WHEN tv_archive THEN 1 ELSE 0 END, "
           "'direct_source', '', 'tv_archive_duration', CASE WHEN tv_archive THEN tv_archive_days ELSE 0 END, 'thumbnail', '', 'is_adult', CASE WHEN adult THEN 1 ELSE 0 END) ORDER BY rn), '[]') FROM ("
           "SELECT s.*, k.cat, coalesce(c.is_adult, false) AS adult, row_number() OVER (ORDER BY ", live_order(), ", k.ord) AS rn FROM streams s ", dup_cats("s", P),
           "LEFT JOIN categories c ON c.id = k.cat WHERE s.enabled AND s.id IN (SELECT unnest(live_ids) FROM bouquets WHERE id = ANY($1::bigint[])) AND ($2::bigint IS NULL OR k.cat = $2)) x"],
      [bq(L), cat(P)]);

action(<<"get_vod_streams">>, P, L, Req) ->
    Order = by_year(movie, "m.", case {np_util:sb(<<"vod_sort_newest">>), by_bouquet()} of {true, _} -> "m.id DESC"; {_, true} -> bq_order("movie_ids", "m"); _ -> "m.name, m.id" end),
    cj(Req, ["vod:", bqk(L), ":", catkey(P)], 300, ["SELECT coalesce(json_agg(json_build_object('num', rn, 'name', ", vname(), ", 'title', name, 'year', coalesce(year::text, ''), 'stream_type', 'movie', 'stream_id', id, "
           "'stream_icon', np_img(poster), 'rating', coalesce(rating::text, '0'), 'rating_5based', coalesce(round(rating / 2, 1), 0), "
           "'added', extract(epoch FROM created_at)::bigint::text, "
           "'plot', plot, 'cast', cast_names, 'director', director, 'genre', genre, "
           "'release_date', CASE WHEN release_date <> '' THEN release_date ELSE coalesce(year::text, '') END, 'youtube_trailer', trailer, "
           "'episode_run_time', coalesce(duration_min::text, ''), 'tmdb', coalesce(tmdb_id::text, ''), "
           "'category_id', coalesce(cat::text, ''), 'category_ids', to_json(array_remove(category_id || category_ids, NULL)), "
           "'container_extension', container, 'custom_sid', '', 'direct_source', CASE WHEN direct_source THEN source ELSE '' END, 'is_adult', CASE WHEN adult THEN 1 ELSE 0 END) ORDER BY rn), '[]') FROM ("
           "SELECT m.*, k.cat, ", adult("m"), " AS adult, row_number() OVER (ORDER BY ", Order, ", k.ord) AS rn FROM movies m ", dup_cats("m", P), "WHERE m.enabled "
           "AND m.id IN (SELECT unnest(movie_ids) FROM bouquets WHERE id = ANY($1::bigint[])) AND ($2::bigint IS NULL OR k.cat = $2)) x"],
      [bq(L), cat(P)]);

action(<<"get_vod_info">>, P, L, Req) ->
    Vid = np_util:int(maps:get(<<"vod_id">>, P, <<"0">>), 0),
    B = case np_cache:xt(["vodinfo:", bqk(L), ":", integer_to_binary(Vid)], 600, fun() ->
            case np_db:json(["SELECT json_build_object('info', json_build_object('movie_image', np_img(poster), 'cover_big', np_img(poster), 'name', ", vname(), ", "
           "'o_name', CASE WHEN original_name = '' THEN name ELSE original_name END, 'plot', plot, 'description', plot, "
           "'releasedate', CASE WHEN release_date <> '' THEN release_date ELSE coalesce(year::text, '') END, "
           "'release_date', CASE WHEN release_date <> '' THEN release_date ELSE coalesce(year::text, '') END, 'year', coalesce(year::text, ''), "
           "'kinopoisk_url', CASE WHEN tmdb_id IS NULL THEN '' ELSE 'https://www.themoviedb.org/movie/' || tmdb_id END, 'rating_count_kinopoisk', 0, "
           "'rating', coalesce(rating::text, '0'), 'rating_5based', coalesce(round(rating / 2, 1), 0), "
           "'duration_secs', coalesce(duration_min, 0) * 60, 'duration', to_char(make_interval(mins => coalesce(duration_min, 0)), 'HH24:MI:SS'), "
           "'episode_run_time', coalesce(duration_min::text, ''), 'genre', genre, 'cast', cast_names, 'actors', cast_names, 'director', director, "
           "'country', country, 'age', age_rating, 'mpaa_rating', age_rating, 'tmdb_id', coalesce(tmdb_id::text, ''), "
           "'backdrop_path', CASE WHEN backdrop = '' THEN '[]'::json ELSE json_build_array(np_img(backdrop)) END, 'youtube_trailer', trailer, 'subtitles', '[]'::json), "
           "'movie_data', json_build_object('stream_id', id, 'name', ", vname(), ", 'title', name, 'year', coalesce(year::text, ''), 'added', extract(epoch FROM created_at)::bigint::text, "
           "'category_id', coalesce(category_id::text, ''), 'category_ids', to_json(array_remove(category_id || category_ids, NULL)), "
           "'container_extension', container, 'custom_sid', '', 'direct_source', CASE WHEN direct_source THEN source ELSE '' END)) "
           "FROM movies WHERE id = $2 AND enabled AND id IN (SELECT unnest(movie_ids) FROM bouquets WHERE id = ANY($1::bigint[]))"],
      [bq(L), Vid]) of {ok, J} -> J; _ -> error end end) of
            X when is_binary(X) -> X;
            _ -> <<"[]">>
        end,
    np_util:ok(Req, np_logos:imgs(Req, with_subs(Req, P, <<"movie">>, Vid, jdec(np_db:val("SELECT subtitles::text FROM movies WHERE id = $1", [Vid])), B)));

action(<<"get_series">>, P, L, Req) ->
    %% newest first like XC_VM: the series whose latest episode was added last first (a series getting an episode goes up)
    Order = by_year(series, "s.", case {np_util:sb(<<"vod_sort_newest">>), by_bouquet()} of
                              {true, _} -> "greatest(s.created_at, le.ep_at) DESC, s.id DESC";
                              {_, true} -> bq_order("series_ids", "s");
                              _ -> "s.name, s.id"
                          end),
    cj(Req, ["series:", bqk(L), ":", catkey(P)], 300, ["SELECT coalesce(json_agg(json_build_object('num', rn, 'name', ", vname(), ", 'title', name, 'year', coalesce(year::text, ''), 'stream_type', 'series', 'series_id', id, 'cover', np_img(poster), 'plot', plot, "
           "'cast', cast_names, 'director', director, 'genre', genre, 'releaseDate', CASE WHEN release_date <> '' THEN release_date ELSE coalesce(year::text, '') END, "
           "'release_date', CASE WHEN release_date <> '' THEN release_date ELSE coalesce(year::text, '') END, "
           "'last_modified', extract(epoch FROM greatest(created_at, ep_at))::bigint::text, "
           "'rating', coalesce(rating::text, '0'), 'rating_5based', coalesce(round(rating / 2, 1), 0), "
           "'backdrop_path', CASE WHEN backdrop = '' THEN '[]'::json ELSE json_build_array(np_img(backdrop)) END, 'youtube_trailer', trailer, "
           "'episode_run_time', coalesce(episode_run_time::text, ''), 'category_id', coalesce(cat::text, ''), "
           "'category_ids', to_json(array_remove(category_id || category_ids, NULL)), "
           "'tmdb', coalesce(tmdb_id::text, ''), 'is_adult', CASE WHEN adult THEN 1 ELSE 0 END) ORDER BY rn), '[]') FROM ("
           "SELECT s.*, k.cat, le.ep_at, ", adult("s"), " AS adult, row_number() OVER (ORDER BY ", Order, ", k.ord) AS rn FROM series s ", dup_cats("s", P),
           "LEFT JOIN LATERAL (SELECT max(e.created_at) AS ep_at FROM episodes e WHERE e.series_id = s.id AND e.enabled) le ON true WHERE s.enabled "
           "AND s.id IN (SELECT unnest(series_ids) FROM bouquets WHERE id = ANY($1::bigint[])) AND ($2::bigint IS NULL OR k.cat = $2)) x"],
      [bq(L), cat(P)]);

action(<<"get_series_info">>, P, L, Req) ->
    Sid = np_util:int(maps:get(<<"series_id">>, P, <<"0">>), 0),
    B = case np_cache:xt(["serinfo:", bqk(L), ":", integer_to_binary(Sid)], 600, fun() ->
            case np_db:json(["SELECT json_build_object("
           "'seasons', coalesce((SELECT json_agg(json_build_object('season_number', z.season, 'name', coalesce(nullif(ss.name, ''), 'Season ' || z.season), 'episode_count', z.n, "
           "'cover', np_img(coalesce(nullif(ss.poster, ''), s.poster)), 'cover_big', np_img(coalesce(nullif(ss.poster, ''), s.poster)), 'air_date', coalesce(ss.air_date, ''), "
           "'overview', coalesce(ss.overview, '')) ORDER BY z.season) FROM (SELECT season, count(*) AS n FROM episodes WHERE series_id = s.id AND enabled GROUP BY season) z "
           "LEFT JOIN seasons ss ON ss.series_id = s.id AND ss.season = z.season), '[]'), "
           "'info', json_build_object('name', ", vname("s."), ", 'title', s.name, 'year', coalesce(s.year::text, ''), 'cover', np_img(s.poster), 'plot', s.plot, 'cast', s.cast_names, 'director', s.director, 'genre', s.genre, "
           "'releaseDate', CASE WHEN s.release_date <> '' THEN s.release_date ELSE coalesce(s.year::text, '') END, "
           "'release_date', CASE WHEN s.release_date <> '' THEN s.release_date ELSE coalesce(s.year::text, '') END, "
           "'last_modified', extract(epoch FROM greatest(s.created_at, (SELECT max(created_at) FROM episodes WHERE series_id = s.id AND enabled)))::bigint::text, "
           "'rating', coalesce(s.rating::text, '0'), "
           "'rating_5based', coalesce(round(s.rating / 2, 1), 0), 'backdrop_path', CASE WHEN s.backdrop = '' THEN '[]'::json ELSE json_build_array(np_img(s.backdrop)) END, "
           "'youtube_trailer', s.trailer, 'episode_run_time', coalesce(s.episode_run_time::text, ''), 'category_id', coalesce(s.category_id::text, ''), "
           "'category_ids', to_json(array_remove(s.category_id || s.category_ids, NULL)), 'tmdb', coalesce(s.tmdb_id::text, ''), 'age', s.age_rating, 'country', s.country), "
           "'episodes', coalesce((SELECT json_object_agg(season::text, eps) FROM (SELECT season, json_agg(json_build_object('id', id::text, 'episode_num', episode, "
           "'title', CASE WHEN title = '' THEN s.name || ' S' || lpad(season::text, greatest(2, length(season::text)), '0') || 'E' || lpad(episode::text, greatest(2, length(episode::text)), '0') ELSE title END, "
           "'container_extension', container, 'info', json_build_object('plot', plot, 'duration_secs', coalesce(duration_min, 0) * 60, "
           "'duration', to_char(make_interval(mins => coalesce(duration_min, 0)), 'HH24:MI:SS'), 'movie_image', np_img(coalesce(nullif(image, ''), s.poster)), "
           "'cover_big', np_img(coalesce(nullif(image, ''), s.poster)), 'releasedate', release_date, 'release_date', release_date, 'rating', coalesce(rating::text, ''), 'season', season, 'subtitles', '[]'::json), "
           "'subtitles', '[]'::json, 'custom_sid', '', 'added', extract(epoch FROM created_at)::bigint::text, 'season', season, "
           "'direct_source', CASE WHEN direct_source THEN source ELSE '' END) ORDER BY episode) AS eps "
           "FROM episodes WHERE series_id = s.id AND enabled GROUP BY season) e), '{}'::json)) "
           "FROM series s WHERE s.id = $2 AND s.enabled AND s.id IN (SELECT unnest(series_ids) FROM bouquets WHERE id = ANY($1::bigint[]))"],
      [bq(L), Sid]) of {ok, J} -> J; _ -> error end end) of
            X when is_binary(X) -> X;
            _ -> <<"[]">>
        end,
    np_util:ok(Req, np_logos:imgs(Req, case B of <<"null">> -> B; <<"[]">> -> B; _ -> with_ep_subs(Req, P, Sid, B) end));

action(<<"get_short_epg">>, P, L, Req) -> epg(Req, P, L, short);
action(<<"get_simple_data_table">>, P, L, Req) -> epg(Req, P, L, full);
action(_, _, _, Req) -> np_util:ok(Req, <<"[]">>).

%% subtitles are added to the cached answer with this line's own links: info.subtitles = [{language, label, url}]
with_subs(Req, P, Kind, Id, Subs, B) when is_list(Subs), Subs =/= [], B =/= <<"null">> ->
    Base = np_util:public_base(Req),
    Links = [#{<<"language">> => maps:get(<<"lang">>, S, <<"und">>), <<"label">> => maps:get(<<"label">>, S, maps:get(<<"lang">>, S, <<>>)),
               <<"url">> => iolist_to_binary([Base, "/subtitle/", maps:get(<<"username">>, P, <<>>), "/", maps:get(<<"password">>, P, <<>>), "/", Kind, "/",
                                              integer_to_binary(Id), "/", integer_to_binary(N - 1), ".vtt"])}
             || {N, S} <- lists:zip(lists:seq(1, length(Subs)), Subs), is_map(S)],
    case json:decode(B) of
        M = #{<<"info">> := I} when is_map(I) -> np_util:enc(M#{<<"info">> => I#{<<"subtitles">> => Links}});
        _ -> B
    end;
with_subs(_, _, _, _, _, B) -> B.

jdec(B) when is_binary(B) -> try json:decode(B) catch _:_ -> [] end;
jdec(_) -> [].

%% episodes with subtitles get info.subtitles with this line's links
with_ep_subs(Req, P, Sid, B) ->
    case np_db:rows("SELECT id, subtitles::text AS subs FROM episodes WHERE series_id = $1 AND subtitles <> '[]'::jsonb", [Sid]) of
        [] -> B;
        Rows ->
            Subs = maps:from_list([{integer_to_binary(I), jdec(S)} || #{<<"id">> := I, <<"subs">> := S} <- Rows]),
            case json:decode(B) of
                M = #{<<"episodes">> := Eps} when is_map(Eps) ->
                    Eps2 = maps:map(fun(_, L) when is_list(L) ->
                                            [case maps:get(maps:get(<<"id">>, E, <<>>), Subs, []) of
                                                 [] -> E;
                                                 S -> Id = np_util:int(maps:get(<<"id">>, E)),
                                                      #{<<"info">> := I} = jdec(with_subs(Req, P, <<"series">>, Id, S, np_util:enc(#{<<"info">> => maps:get(<<"info">>, E, #{})}))),
                                                      E#{<<"info">> => I, <<"subtitles">> => maps:get(<<"subtitles">>, I, [])}
                                             end || E <- L];
                                       (_, V) -> V end, Eps),
                    np_util:enc(M#{<<"episodes">> => Eps2});
                _ -> B
            end
    end.

vname() -> vname("").

%% movies / series by year, newest year first; inside a year the last added first (a series by its latest episode)
by_year(Kind, A, Else) ->
    case np_util:sb(<<"vod_sort_year">>) of
        true -> [A, "year DESC NULLS LAST, ", newest(Kind, A), ", ", A, "id DESC"];
        false -> Else
    end.

newest(movie, A) -> [A, "created_at DESC"];
newest(series, A) ->
    ["greatest(", A, "created_at, (SELECT max(e2.created_at) FROM episodes e2 WHERE e2.series_id = ", A, "id AND e2.enabled)) DESC"].

%% a channel / movie / series (alias A) is listed once in each of its categories, like XUI (k.cat; the main one first):
%% players such as XCIPTV file what they get by category_id alone, an extra category would stay empty
cats_of(A) ->
    ["CROSS JOIN LATERAL unnest(CASE WHEN ", A, ".category_id IS NULL AND cardinality(", A, ".category_ids) = 0 THEN ARRAY[NULL::bigint] "
     "ELSE ARRAY(SELECT v FROM (SELECT DISTINCT ON (v) v, o FROM unnest(array_remove(", A, ".category_id || ", A, ".category_ids, NULL)) WITH ORDINALITY u(v, o) ORDER BY v, o) d ORDER BY o) END) "
     "WITH ORDINALITY AS k(cat, ord) "].
live_cats() -> [cats_of("s"), "LEFT JOIN categories c ON c.id = k.cat "].

%% Settings > Player API > "Duplicate streams in legacy apps" (#18, like XC_VM's show_category_duplicates): on, the whole
%% list gives a channel / movie / series once in each of its categories (apps filing it by category_id themselves fill
%% every category, their All / Recently added show it once per category); off, once in its main category. A category
%% asked (category_id) always lists everything in it, extra categories included
dup_cats(A, P) ->
    case cat(P) =:= null andalso np_db:setting(<<"category_duplicates">>) =:= false of
        true -> ["CROSS JOIN LATERAL (SELECT coalesce(", A, ".category_id, ", A, ".category_ids[1]) AS cat, 1::bigint AS ord) k "];
        false -> cats_of(A)
    end.

%% a movie / series is adult content when its category or one of its extra categories is (parental control)
adult(A) -> ["EXISTS (SELECT 1 FROM categories c WHERE c.id = ANY(", A, ".category_id || ", A, ".category_ids) AND c.is_adult)"].
vname(T) ->
    case np_util:sb(<<"movie_year_append">>) of
        true -> lists:flatten(io_lib:format("CASE WHEN ~syear IS NOT NULL AND ~sname NOT LIKE '%(' || ~syear || ')' THEN ~sname || ' (' || ~syear || ')' ELSE ~sname END", [T, T, T, T, T, T]));
        false -> T ++ "name"
    end.

cats(Req, Kind, Table, Col, L) ->
    cj(Req, ["cats:", Kind, ":", bqk(L)], 300, ["SELECT coalesce(json_agg(json_build_object('category_id', c.id::text, 'category_name', c.name, 'parent_id', 0, 'is_adult', CASE WHEN c.is_adult THEN 1 ELSE 0 END) ORDER BY c.sort, c.name), '[]') "
            "FROM categories c WHERE c.kind = $2 AND EXISTS (SELECT 1 FROM ", Table, " x WHERE c.id = ANY(x.category_id || x.category_ids) AND x.enabled "
            "AND x.id IN (SELECT unnest(", Col, ") FROM bouquets WHERE id = ANY($1::bigint[])))"], [bq(L), Kind]).

epg(Req, P, L, Mode) ->
    Sid = np_util:int(maps:get(<<"stream_id">>, P, <<"0">>)),
    Limit = case Mode of short -> np_util:int(maps:get(<<"limit">>, P, <<"4">>), 4); full -> 1000 end,
    From = case Mode of short -> "now()"; full -> "CASE WHEN s.tv_archive THEN now() - make_interval(days => s.tv_archive_days) ELSE date_trunc('day', now()) END" end,
    cj(Req, ["epg:", atom_to_binary(Mode), ":", integer_to_binary(Sid), ":", integer_to_binary(Limit), ":", bqk(L)], 60, ["SELECT json_build_object('epg_listings', coalesce(json_agg(json_build_object('id', md5(e.channel_id || e.start_at::text), 'epg_id', '1', "
            "'title', translate(encode(convert_to(e.title, 'UTF8'), 'base64'), E'\\n', ''), 'lang', e.lang, "
            "'start', to_char(e.start_at AT TIME ZONE $3::text, 'YYYY-MM-DD HH24:MI:SS'), 'end', to_char(e.stop_at AT TIME ZONE $3::text, 'YYYY-MM-DD HH24:MI:SS'), "
            "'description', translate(encode(convert_to(e.descr, 'UTF8'), 'base64'), E'\\n', ''), 'channel_id', e.channel_id, "
            "'start_timestamp', extract(epoch FROM e.start_at)::bigint::text, 'stop_timestamp', extract(epoch FROM e.stop_at)::bigint::text, "
            "'now_playing', CASE WHEN now() BETWEEN e.start_at AND e.stop_at THEN 1 ELSE 0 END, 'has_archive', CASE WHEN e.arc AND e.stop_at <= now() AND e.start_at >= now() - make_interval(days => e.arcd) THEN 1 ELSE 0 END) ORDER BY e.start_at), '[]')) "
            "FROM (SELECT DISTINCT ON (p.start_at) p.*, s.tv_archive AS arc, s.tv_archive_days AS arcd FROM epg_programmes p JOIN streams s ON s.epg_channel_id = p.channel_id AND s.epg_channel_id <> ''"
            " AND (s.epg_source_id IS NULL OR p.source_id = s.epg_source_id) AND (s.epg_lang = '' OR p.lang IN (s.epg_lang, '') OR NOT EXISTS (SELECT 1 FROM epg_programmes lq WHERE lq.channel_id = p.channel_id AND lq.start_at = p.start_at AND lq.lang = s.epg_lang)) WHERE s.id = $1 AND s.id IN (SELECT unnest(live_ids) FROM bouquets WHERE id = ANY($4::bigint[])) AND p.stop_at > ", From,
            " ORDER BY p.start_at LIMIT $2) e"], [Sid, Limit, tz(), bq(L)]).

valid(L) -> L =/= undefined andalso maps:get(<<"enabled">>, L) andalso maps:get(<<"valid">>, L).

forbidden(Req, Msg) -> cowboy_req:reply(403, #{<<"content-type">> => <<"text/plain">>}, Msg, Req).

%% Settings > Playlists & API > Message in apps (empty: the service name, as before)
api_message() ->
    case np_util:ss(<<"api_message">>) of
        <<>> -> np_db:setting(<<"service_name">>);
        M -> M
    end.

%% Settings > Security > Max simultaneous downloads, like XC VM: playlists and guide downloaded at the same time per line
%% (restreamers are not limited); the next ones get 429 Too Many Requests
dl(L, Req, F) ->
    Lim = np_util:si(<<"max_simultaneous_downloads">>, 0),
    case Lim > 0 andalso maps:get(<<"is_restreamer">>, L, false) =/= true of
        false -> F();
        true ->
            Lid = maps:get(<<"id">>, L),
            case ets:update_counter(np_dl, Lid, {2, 1}, {Lid, 0}) > Lim of
                true ->
                    ets:update_counter(np_dl, Lid, {2, -1}),
                    cowboy_req:reply(429, #{<<"content-type">> => <<"text/plain">>}, <<"Too many simultaneous downloads">>, Req);
                false ->
                    try F() after ets:update_counter(np_dl, Lid, {2, -1}) end
            end
    end.

%% Settings > Playlists & API > "No M3U download for MAG lines": lines used by a MAG box
mag_line(L) ->
    np_util:sb(<<"disable_playlist_ministra">>) andalso
        np_db:val("SELECT EXISTS (SELECT 1 FROM devices WHERE line_id = $1 AND kind = 'mag')", [maps:get(<<"id">>, L)]) =:= true.

%% get.php?username=&password=&type=m3u_plus&output=ts|m3u8
m3u(Req0) -> m3u_req(Req0, #{}).

m3u_req(Req0, Extra) ->
    {P0, Req} = params(Req0),
    P = maps:merge(P0, Extra),
    case np_util:sb(<<"disable_playlist">>) of
        true -> forbidden(Req, <<"Playlist download is disabled">>);
        false ->
            L = line(P, Req),
            case valid(L) of
                false -> forbidden(Req, <<"Invalid or expired account">>);
                true ->
                    case {np_lines:rs(L, <<"disable_playlist_restreamer">>), mag_line(L)} of
                        {true, _} -> forbidden(Req, <<"Playlist download is disabled for restreamers">>);
                        {_, true} -> forbidden(Req, <<"Playlist download is disabled for MAG devices">>);
                        _ -> dl(L, Req, fun() -> m3u(P, L, Req) end)
                    end
            end
    end.

m3u(P, L, Req) ->
    U = maps:get(<<"username">>, P), Pw = maps:get(<<"password">>, P),
    Def = case np_util:ss(<<"api_container">>) of <<"m3u8">> -> <<"m3u8">>; _ -> <<"ts">> end,
    Ext = case maps:get(<<"output">>, P, Def) of <<"m3u8">> -> <<"m3u8">>; <<"hls">> -> <<"m3u8">>; <<"ts">> -> <<"ts">>; <<"mpegts">> -> <<"ts">>; _ -> Def end,
    Plus = maps:get(<<"type">>, P, <<"m3u_plus">>) =/= <<"m3u">>,
    Base = np_util:public_base(Req),
    Key = ["m3u:", bqk(L), ":", Ext, ":", atom_to_binary(Plus), ":", Base],
    Tpl = np_cache:xt(Key, 300, fun() -> m3u_body(bq(L), Ext, Plus, Base) end),
    Body = binary:replace(binary:replace(Tpl, <<"{{U}}">>, U, [global]), <<"{{P}}">>, Pw, [global]),
    Name = <<"playlist_", U/binary, ".m3u">>,
    cowboy_req:reply(200, #{<<"content-type">> => <<"audio/x-mpegurl">>, <<"cache-control">> => <<"no-store">>,
                            <<"content-disposition">> => <<"attachment; filename=\"", Name/binary, "\"">>}, Body, Req).

%% playlist template: credentials are filled in per request
m3u_body(B, Ext, Plus, Base) ->
            U = <<"{{U}}">>, Pw = <<"{{P}}">>,
            Live = np_db:rows(["SELECT s.id, s.name, s.logo, s.epg_channel_id, coalesce(c.name, '') AS cat, CASE WHEN s.tv_archive THEN s.tv_archive_days ELSE 0 END AS arc FROM streams s ", live_cats(),
                              "WHERE s.enabled AND s.id IN (SELECT unnest(live_ids) FROM bouquets WHERE id = ANY($1::bigint[])) ORDER BY ", live_order(), ", k.ord"], [B]),
            Mov = np_db:rows(["SELECT m.id, ", vname("m."), " AS name, m.poster AS logo, '' AS epg_channel_id, coalesce(c.name, '') AS cat, m.container FROM movies m LEFT JOIN categories c ON c.id = m.category_id "
                             "WHERE m.enabled AND m.id IN (SELECT unnest(movie_ids) FROM bouquets WHERE id = ANY($1::bigint[])) ORDER BY c.sort NULLS LAST, c.name, ", by_year(movie, "m.", "m.name")], [B]),
            Eps = np_db:rows(["SELECT e.id, (", vname("se."), ") || ' S' || lpad(e.season::text, greatest(2, length(e.season::text)), '0') || 'E' || lpad(e.episode::text, greatest(2, length(e.episode::text)), '0') AS name, se.poster AS logo, "
                             "'' AS epg_channel_id, coalesce(c.name, '') AS cat, e.container FROM episodes e JOIN series se ON se.id = e.series_id "
                             "LEFT JOIN categories c ON c.id = se.category_id WHERE e.enabled AND se.enabled "
                             "AND se.id IN (SELECT unnest(series_ids) FROM bouquets WHERE id = ANY($1::bigint[])) ORDER BY c.sort NULLS LAST, c.name, ", by_year(series, "se.", "se.name"), ", e.season, e.episode"], [B]),
            Auth = <<U/binary, "/", Pw/binary, "/">>,
            %% XC VM m3u_plus: timeshift="days" on channels with catch-up, no tvg-id on movies / episodes
            Item = fun(R, Url) ->
                Name = maps:get(<<"name">>, R),
                Inf = case Plus of
                          true -> ["#EXTINF:-1 ", case maps:get(<<"arc">>, R, 0) of A when is_integer(A), A > 0 -> ["timeshift=\"", integer_to_binary(A), "\" "]; _ -> "" end,
                                   case maps:find(<<"arc">>, R) of {ok, _} -> ["tvg-id=\"", np_util:xml(maps:get(<<"epg_channel_id">>, R)), "\" "]; error -> "" end,
                                   "tvg-name=\"", np_util:xml(Name), "\" tvg-logo=\"", np_util:xml(np_logos:url(Base, maps:get(<<"logo">>, R))), "\" group-title=\"", np_util:xml(maps:get(<<"cat">>, R)), "\",", Name];
                          false -> ["#EXTINF:-1,", Name]
                      end,
                [Inf, "\n", Url, "\n"]
            end,
            Epg = [Base, "/xmltv.php?username=", U, "&password=", Pw],
            iolist_to_binary([
                ["#EXTM3U url-tvg=\"", Epg, "\" x-tvg-url=\"", Epg, "\"\n"],
                [Item(R, [Base, "/live/", Auth, integer_to_binary(maps:get(<<"id">>, R)), ".", Ext]) || R <- Live],
                [Item(R, [Base, "/movie/", Auth, integer_to_binary(maps:get(<<"id">>, R)), ".", maps:get(<<"container">>, R)]) || R <- Mov],
                [Item(R, [Base, "/series/", Auth, integer_to_binary(maps:get(<<"id">>, R)), ".", maps:get(<<"container">>, R)]) || R <- Eps]]).

xmltv(Req0) -> xmltv_req(Req0, #{}).

%% like XC VM: xmltv.php / epg/U/P as epg.xml, gzip=1 / epg/U/P/gz as epg.xml.gz
xmltv_req(Req0, Extra) ->
    {P0, Req} = params(Req0),
    P = maps:merge(P0, Extra),
    Gz = maps:get(<<"gzip">>, P, <<>>) =:= <<"1">>,
    L = case np_util:sb(<<"disable_xmltv">>) of
            true -> undefined;
            false -> X = line(P, Req), case np_lines:rs(X, <<"disable_xmltv_restreamer">>) of true -> undefined; false -> X end
        end,
    case valid(L) of
        false -> forbidden(Req, <<"Invalid or expired account">>);
        true ->
            dl(L, Req, fun() ->
                Base = np_util:public_base(Req),
                Xml = fun() -> np_cache:xt(["xmltv:", bqk(L), ":", Base], 600, fun() -> xmltv_body(bq(L), Base) end) end,
                {Body, Ct, Name} = case Gz of
                                       true -> {np_cache:xt(["xmltvgz:", bqk(L), ":", Base], 600, fun() -> zlib:gzip(Xml()) end), <<"application/octet-stream">>, <<"epg.xml.gz">>};
                                       false -> {Xml(), <<"application/xml; charset=utf-8">>, <<"epg.xml">>}
                                   end,
                cowboy_req:reply(200, #{<<"content-type">> => Ct, <<"cache-control">> => <<"no-store">>,
                                        <<"content-disposition">> => <<"attachment; filename=\"", Name/binary, "\"">>}, Body, Req)
            end)
    end.

xmltv_body(B, Base) ->
            Chans = np_db:rows("SELECT DISTINCT ON (s.epg_channel_id) s.epg_channel_id AS id, s.name, s.logo FROM streams s WHERE s.enabled AND s.epg_channel_id <> '' "
                               "AND s.id IN (SELECT unnest(live_ids) FROM bouquets WHERE id = ANY($1::bigint[]))", [B]),
            Progs = np_db:rows("SELECT DISTINCT ON (p.channel_id, p.start_at) p.channel_id, to_char(p.start_at AT TIME ZONE 'UTC', 'YYYYMMDDHH24MISS') AS s, "
                               "to_char(p.stop_at AT TIME ZONE 'UTC', 'YYYYMMDDHH24MISS') AS e, p.title, p.descr, p.lang FROM epg_programmes p "
                               "JOIN (SELECT DISTINCT epg_channel_id, epg_source_id, epg_lang FROM streams WHERE enabled AND epg_channel_id <> '' "
                               "AND id IN (SELECT unnest(live_ids) FROM bouquets WHERE id = ANY($1::bigint[]))) s ON p.channel_id = s.epg_channel_id"
                               " AND (s.epg_source_id IS NULL OR p.source_id = s.epg_source_id) AND (s.epg_lang = '' OR p.lang IN (s.epg_lang, '') OR NOT EXISTS (SELECT 1 FROM epg_programmes lq WHERE lq.channel_id = p.channel_id AND lq.start_at = p.start_at AND lq.lang = s.epg_lang)) WHERE p.stop_at > now() - interval '1 day' AND p.start_at < now() + interval '7 days' ORDER BY p.channel_id, p.start_at", [B]),
            X = fun np_util:xml/1,
            %% nothing in the files viewers download says which panel made them
            iolist_to_binary([
                "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<tv>\n",
                [["<channel id=\"", X(maps:get(<<"id">>, C)), "\"><display-name>", X(maps:get(<<"name">>, C)), "</display-name>",
                  case maps:get(<<"logo">>, C) of <<>> -> ""; Lg -> ["<icon src=\"", X(np_logos:url(Base, Lg)), "\"/>"] end, "</channel>\n"] || C <- Chans],
                [["<programme start=\"", maps:get(<<"s">>, Pr), " +0000\" stop=\"", maps:get(<<"e">>, Pr), " +0000\" channel=\"", X(maps:get(<<"channel_id">>, Pr)),
                  "\"><title>", X(maps:get(<<"title">>, Pr)), "</title><desc>", X(maps:get(<<"descr">>, Pr)), "</desc></programme>\n"] || Pr <- Progs],
                "</tv>\n"]).
