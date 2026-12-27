-module(np_enigma2).
-export([menu/1, xplugin/1]).

%% Enigma2, like XUI: /enigma2 = XML menus for the E2 IPTV plugins (username + password),
%% /xplugin = the box protocol (MAC -> token + the line's username/password, then a watchdog poll).

reply(Req, Code, Body) -> cowboy_req:reply(Code, #{<<"content-type">> => <<"text/plain">>}, Body, Req).

menu(Req0) ->
    {P, Req} = np_xtream:params(Req0),
    case {np_util:sb(<<"disable_enigma2">>), np_xtream:line(P, Req)} of
        {true, _} -> reply(Req, 403, <<"E2_DISABLED">>);
        {_, undefined} -> reply(Req, 401, <<"INVALID_CREDENTIALS">>);
        {_, #{<<"enabled">> := false}} -> menu_refused(Req, P, <<"line disabled">>), reply(Req, 403, <<"BANNED">>);
        {_, #{<<"valid">> := false}} -> menu_refused(Req, P, <<"line expired">>), reply(Req, 403, <<"EXPIRED">>);
        {_, L} ->
            put(np_e2_base, np_util:public_base(Req)),
            Base = <<(get(np_e2_base))/binary, "/">>,
            Auth = <<"username=", (uri_string:quote(maps:get(<<"username">>, L)))/binary, "&password=", (uri_string:quote(maps:get(<<"password">>, L)))/binary>>,
            Body = page(maps:get(<<"type">>, P, <<>>), P, L, Base, Auth),
            cowboy_req:reply(200, #{<<"content-type">> => <<"application/xml; charset=utf-8">>, <<"cache-control">> => <<"no-store">>}, Body, Req)
    end.

bq(L) -> case maps:get(<<"bouquet_ids">>, L) of null -> []; B -> B end.

xml(Name, Items) ->
    [<<"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<items><playlist_name>">>, esc(Name), <<"</playlist_name>">>, Items, <<"</items>">>].

cat(Id, Title) -> [<<"<category><category_id>">>, integer_to_binary(Id), <<"</category_id><category_title>">>, esc(Title), <<"</category_title></category>">>].

%% a menu entry (playlist_url) or a stream (stream_url)
item(Title, Desc, Img, Cat, Tag, Url) ->
    [<<"<channel><title>">>, b64(Title), <<"</title><description>">>, b64(Desc), <<"</description>">>,
     case Img of <<>> -> <<>>; null -> <<>>; _ -> [<<"<desc_image><![CDATA[">>, cdata(np_logos:url(get(np_e2_base), Img)), <<"]]></desc_image>">>] end,
     <<"<category_id>">>, integer_to_binary(Cat), <<"</category_id><">>, Tag, <<"><![CDATA[">>, cdata(Url), <<"]]></">>, Tag, <<"></channel>">>].

b64(V) when is_binary(V) -> base64:encode(V);
b64(_) -> <<>>.
cdata(V) -> binary:replace(V, <<"]]>">>, <<"]]&gt;">>, [global]).
esc(V) when is_binary(V) ->
    lists:foldl(fun({A, B}, Acc) -> binary:replace(Acc, A, B, [global]) end, V, [{<<"&">>, <<"&amp;">>}, {<<"<">>, <<"&lt;">>}, {<<">">>, <<"&gt;">>}]);
esc(_) -> <<>>.

link(Base, Auth, Q) -> iolist_to_binary([Base, "enigma2.php?", Auth, "&", Q]).

page(<<"get_live_categories">>, _P, L, Base, Auth) -> cats(<<"live">>, "streams", "live_ids", <<"get_live_streams">>, <<"Live Streams">>, L, Base, Auth);
page(<<"get_vod_categories">>, _P, L, Base, Auth) -> cats(<<"movie">>, "movies", "movie_ids", <<"get_vod_streams">>, <<"VOD">>, L, Base, Auth);
page(<<"get_series_categories">>, _P, L, Base, Auth) -> cats(<<"series">>, "series", "series_ids", <<"get_series">>, <<"TV Series">>, L, Base, Auth);
page(<<"get_live_streams">>, P, L, Base, Auth) ->
    Cat = np_util:int(maps:get(<<"cat_id">>, P, <<"0">>), 0),
    Rows = np_db:rows("SELECT s.id, s.name, s.logo, coalesce(s.category_id, 0) AS cat, "
                      "(SELECT string_agg('[' || to_char(e.start_at AT TIME ZONE $3, 'HH24:MI') || '] ' || e.title || coalesce(E'\\n(' || nullif(e.descr, '') || ')', ''), E'\\n' ORDER BY e.start_at) "
                      " FROM (SELECT * FROM epg_programmes p WHERE p.channel_id = s.epg_channel_id AND s.epg_channel_id <> '' AND (s.epg_source_id IS NULL OR p.source_id = s.epg_source_id) AND (s.epg_lang = '' OR p.lang IN (s.epg_lang, '') OR NOT EXISTS (SELECT 1 FROM epg_programmes lq WHERE lq.channel_id = p.channel_id AND lq.start_at = p.start_at AND lq.lang = s.epg_lang)) AND p.stop_at > now() ORDER BY p.start_at LIMIT 3) e) AS epg, "
                      "(SELECT p.title FROM epg_programmes p WHERE p.channel_id = s.epg_channel_id AND s.epg_channel_id <> '' AND (s.epg_source_id IS NULL OR p.source_id = s.epg_source_id) AND (s.epg_lang = '' OR p.lang IN (s.epg_lang, '') OR NOT EXISTS (SELECT 1 FROM epg_programmes lq WHERE lq.channel_id = p.channel_id AND lq.start_at = p.start_at AND lq.lang = s.epg_lang)) AND now() BETWEEN p.start_at AND p.stop_at LIMIT 1) AS now "
                      "FROM streams s LEFT JOIN categories c ON c.id = s.category_id WHERE s.enabled "
                      "AND s.id IN (SELECT unnest(live_ids) FROM bouquets WHERE id = ANY($1::bigint[])) AND ($2 = 0 OR $2 = ANY(s.category_id || s.category_ids)) "
                      "ORDER BY c.sort NULLS LAST, c.name, s.sort, s.id", [bq(L), Cat, tz()]),
    xml(<<"Live Streams">>, [item(case N of null -> Name; _ -> <<Name/binary, " ", N/binary>> end, case E of null -> <<>>; _ -> E end, Logo, C, <<"stream_url">>,
                                  iolist_to_binary([Base, "live/", maps:get(<<"username">>, L), "/", maps:get(<<"password">>, L), "/", integer_to_binary(Id), ".ts"]))
                             || #{<<"id">> := Id, <<"name">> := Name, <<"logo">> := Logo, <<"cat">> := C, <<"epg">> := E, <<"now">> := N} <- Rows]);
page(<<"get_vod_streams">>, P, L, Base, Auth) ->
    _ = Auth,
    Cat = np_util:int(maps:get(<<"cat_id">>, P, <<"0">>), 0),
    Rows = np_db:rows(["SELECT m.id, ", np_xtream:vname("m."), " AS name, m.poster, coalesce(m.category_id, 0) AS cat, m.container, "
                      "concat_ws(E'\\n', 'NAME: ' || m.name, 'YEAR: ' || m.year, 'RATING: ' || m.rating, 'DURATION: ' || m.duration_min || ' min', 'PLOT: ' || nullif(m.plot, '')) AS info "
                      "FROM movies m WHERE m.enabled AND m.id IN (SELECT unnest(movie_ids) FROM bouquets WHERE id = ANY($1::bigint[])) AND ($2 = 0 OR m.category_id = $2) "
                      "ORDER BY ", np_xtream:by_year(movie, "m.", "m.name")], [bq(L), Cat]),
    xml(<<"VOD">>, [item(Name, Info, Img, C, <<"stream_url">>, iolist_to_binary([Base, "movie/", maps:get(<<"username">>, L), "/", maps:get(<<"password">>, L), "/",
                                                                                  integer_to_binary(Id), ".", Ext]))
                    || #{<<"id">> := Id, <<"name">> := Name, <<"poster">> := Img, <<"cat">> := C, <<"container">> := Ext, <<"info">> := Info} <- Rows]);
page(<<"get_series">>, P, L, Base, Auth) ->
    Cat = np_util:int(maps:get(<<"cat_id">>, P, maps:get(<<"scat_id">>, P, <<"0">>)), 0),
    Rows = np_db:rows(["SELECT s.id, ", np_xtream:vname("s."), " AS name, s.poster, s.plot, coalesce(s.category_id, 0) AS cat FROM series s WHERE s.enabled "
                      "AND s.id IN (SELECT unnest(series_ids) FROM bouquets WHERE id = ANY($1::bigint[])) AND ($2 = 0 OR s.category_id = $2) ORDER BY ",
                       np_xtream:by_year(series, "s.", "s.name")], [bq(L), Cat]),
    xml(<<"TV Series">>, [item(Name, Plot, Img, C, <<"playlist_url">>, link(Base, Auth, ["type=get_seasons&series_id=", integer_to_binary(Id)]))
                          || #{<<"id">> := Id, <<"name">> := Name, <<"poster">> := Img, <<"plot">> := Plot, <<"cat">> := C} <- Rows]);
page(<<"get_seasons">>, P, L, Base, Auth) ->
    Sid = np_util:int(maps:get(<<"series_id">>, P, <<"0">>), 0),
    Rows = np_db:rows("SELECT e.season, s.poster, coalesce(s.category_id, 0) AS cat FROM episodes e JOIN series s ON s.id = e.series_id WHERE e.series_id = $1 AND e.enabled AND s.enabled "
                      "AND s.id IN (SELECT unnest(series_ids) FROM bouquets WHERE id = ANY($2::bigint[])) GROUP BY e.season, s.poster, s.category_id ORDER BY e.season", [Sid, bq(L)]),
    xml(<<"Seasons">>, [item(<<"Season ", (integer_to_binary(S))/binary>>, <<>>, Img, C, <<"playlist_url">>,
                             link(Base, Auth, ["type=get_series_streams&series_id=", integer_to_binary(Sid), "&season=", integer_to_binary(S)]))
                        || #{<<"season">> := S, <<"poster">> := Img, <<"cat">> := C} <- Rows]);
page(<<"get_series_streams">>, P, L, Base, _Auth) ->
    Sid = np_util:int(maps:get(<<"series_id">>, P, <<"0">>), 0),
    Season = np_util:int(maps:get(<<"season">>, P, <<"0">>), 0),
    Rows = np_db:rows("SELECT e.id, e.episode, e.title, e.plot, e.container, s.poster, coalesce(s.category_id, 0) AS cat FROM episodes e JOIN series s ON s.id = e.series_id "
                      "WHERE e.series_id = $1 AND e.season = $2 AND e.enabled AND s.enabled AND s.id IN (SELECT unnest(series_ids) FROM bouquets WHERE id = ANY($3::bigint[])) "
                      "ORDER BY e.episode", [Sid, Season, bq(L)]),
    xml(<<"Episodes">>, [item(case T of <<>> -> <<"Episode ", (pad(Ep))/binary>>; _ -> <<"Episode ", (pad(Ep))/binary, " - ", T/binary>> end, Plot, Img, C, <<"stream_url">>,
                              iolist_to_binary([Base, "series/", maps:get(<<"username">>, L), "/", maps:get(<<"password">>, L), "/", integer_to_binary(Id), ".", Ext]))
                         || #{<<"id">> := Id, <<"episode">> := Ep, <<"title">> := T, <<"plot">> := Plot, <<"container">> := Ext, <<"poster">> := Img, <<"cat">> := C} <- Rows]);
page(_, _P, _L, Base, Auth) ->
    xml(<<"Main Menu">>, [cat(1, <<"Main Menu">>),
                          item(<<"Live Streams">>, <<"Live Streams Category">>, <<>>, 0, <<"playlist_url">>, link(Base, Auth, "type=get_live_categories")),
                          item(<<"VOD">>, <<"Video On Demand Category">>, <<>>, 1, <<"playlist_url">>, link(Base, Auth, "type=get_vod_categories")),
                          item(<<"TV Series">>, <<"TV Series Category">>, <<>>, 2, <<"playlist_url">>, link(Base, Auth, "type=get_series_categories"))]).

pad(N) when N < 10 -> <<"0", (integer_to_binary(N))/binary>>;
pad(N) -> integer_to_binary(N).

tz() -> case np_db:setting(<<"timezone">>) of T when is_binary(T), T =/= <<>> -> T; _ -> <<"UTC">> end.

cats(Kind, Table, Col, Next, Title, L, Base, Auth) ->
    Rows = np_db:rows(["SELECT c.id, c.name FROM categories c WHERE c.kind = $2 AND EXISTS (SELECT 1 FROM ", Table, " x WHERE ", case Table of "streams" -> "c.id = ANY(x.category_id || x.category_ids)"; _ -> "x.category_id = c.id" end, " AND x.enabled "
                       "AND x.id IN (SELECT unnest(", Col, ") FROM bouquets WHERE id = ANY($1::bigint[]))) ORDER BY c.sort, c.name"], [bq(L), Kind]),
    xml(Title, [cat(1, Title), item(<<"All">>, <<>>, <<>>, 0, <<"playlist_url">>, link(Base, Auth, ["type=", Next, "&cat_id=0"]))
                | [item(N, <<>>, <<>>, Id, <<"playlist_url">>, link(Base, Auth, ["type=", Next, "&cat_id=", integer_to_binary(Id)])) || #{<<"id">> := Id, <<"name">> := N} <- Rows]]).

menu_refused(Req, P, Msg) ->
    np_clientlog:api(Req, <<"enigma2">>, Msg, maps:get(<<"username">>, P, <<>>), maps:get(<<"password">>, P, <<>>)).

%% /xplugin
xplugin(Req0) ->
    {P, Req} = np_xtream:params(Req0),
    Ip = np_util:ip(Req),
    Ua = np_util:ua(Req),
    json(Req, case {np_util:sb(<<"disable_enigma2">>), maps:get(<<"action">>, P, <<>>)} of
                  {true, _} -> {403, <<"E2_DISABLED">>};
                  {_, <<"gen_mac">>} ->
                      <<A, B, C, D, E, F>> = crypto:strong_rand_bytes(6),
                      {200, np_util:enc(iolist_to_binary(lists:join(<<":">>, [binary:encode_hex(<<X>>) || X <- [A, B, C, D, E, F]])))};
                  {_, <<"auth">>} -> e2_refused(Req, P, auth(P, Ip, Ua));
                  _ -> poll(P, Ip, Ua)
              end).

%% a box refused (Logs > Client logs)
e2_refused(Req, P, {C, Msg} = Res) when C >= 400, C < 500 ->
    np_clientlog:api(Req, <<"enigma2">>, Msg, maps:get(<<"mac">>, P, <<>>), <<>>),
    Res;
e2_refused(_, _, Res) -> Res.

json(Req, {200, V}) -> np_util:ok(Req, V);
json(Req, {Code, Err}) -> np_util:err(Req, Code, Err).

auth(P, Ip, Ua) ->
    Mmac = string:uppercase(maps:get(<<"mmac">>, P, <<>>)),
    case np_devices:mac(maps:get(<<"mac">>, P, <<>>)) of
        bad -> {400, <<"INVALID_CREDENTIALS">>};
        Mac ->
            case np_devices:line_device(<<"enigma2">>, Mac) of
                undefined -> np_lines:auth_fail(Ip, Mac), np_lines:brute(Ip, <<"bruteforce_mac_attempts">>, <<"m:", Ip/binary>>, Mac),
                             {401, <<"INVALID_CREDENTIALS">>};
                #{<<"lock_device">> := true, <<"modem_mac">> := M} when M =/= <<>>, M =/= Mmac -> np_lines:auth_fail(Ip, <<Mac/binary, 0, Mmac/binary>>), {403, <<"E2_DEVICE_LOCK_FAILED">>};
                #{<<"enabled">> := false} -> {403, <<"BANNED">>};
                D = #{<<"id">> := Id} ->
                    Token = string:uppercase(binary:encode_hex(crypto:strong_rand_bytes(16))),
                    Wd = 60 + rand:uniform(10),
                    Info = #{<<"enigma_version">> => maps:get(<<"version">>, P, <<>>), <<"cpu">> => maps:get(<<"type">>, P, <<>>),
                             <<"version">> => maps:get(<<"pversion">>, P, <<>>), <<"local_ip">> => maps:get(<<"ip">>, P, <<>>),
                             <<"dns">> => maps:get(<<"dn">>, P, <<"-">>), <<"original_mac">> => maps:get(<<"cmac">>, P, <<>>), <<"watchdog">> => Wd},
                    np_db:q("UPDATE devices SET token = $2, ip = $3, ua = $4, modem_mac = CASE WHEN modem_mac = '' THEN $5 ELSE modem_mac END, "
                            "info = info || $6::jsonb, last_seen = now() WHERE id = $1", [Id, Token, Ip, Ua, Mmac, np_util:enc(Info)]),
                    {200, #{<<"details">> => #{<<"token">> => Token, <<"username">> => maps:get(<<"username">>, D),
                                               <<"password">> => maps:get(<<"password">>, D), <<"watchdog_seconds">> => Wd}}}
            end
    end.

poll(P, Ip, Ua) ->
    case maps:get(<<"token">>, P, <<>>) of
        <<>> -> {401, <<"E2_NO_TOKEN">>};
        T ->
            case np_db:row("SELECT id, extract(epoch FROM now() - last_seen)::int AS ago, coalesce((info->>'watchdog')::int, 70) AS wd FROM devices "
                           "WHERE kind = 'enigma2' AND token = $1 AND ip = $2 AND ua = $3", [T, Ip, Ua]) of
                undefined -> {401, <<"E2_TOKEN_DOESNT_MATCH">>};
                #{<<"ago">> := Ago, <<"wd">> := Wd} when Ago > Wd + 20 -> {401, <<"E2_WATCHDOG_TIMEOUT">>};
                #{<<"id">> := Id} ->
                    np_db:q("UPDATE devices SET last_seen = now() WHERE id = $1", [Id]),
                    {200, #{<<"valid">> => true, <<"data">> => #{}}}
            end
    end.
