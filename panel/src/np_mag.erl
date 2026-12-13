-module(np_mag).
-export([portal/1, site/4]).

%% MAG / Ministra (Stalker) portal, like XUI: the box loads /c/ (STB pages) and talks to /c/portal.php.
%% A MAG box is a line bound to a MAC address (devices table). Streams use the line's normal links.

-define(DIR, "/opt/nexpanel/ministra/").
-define(THEMES, [<<"default">>, <<"emerald">>, <<"cappuccino">>, <<"digital">>, <<"ocean_blue">>]).
-define(PAGE, 14).
-define(FLAGS, [<<"censored">>, <<"lock">>, <<"locked">>, <<"fav">>, <<"archive">>, <<"pvr">>, <<"hd">>, <<"open">>, <<"enable_tv_archive">>,
                <<"allow_pvr">>, <<"allow_local_pvr">>, <<"allow_remote_pvr">>, <<"use_load_balancing">>]).
-define(ADULT, "coalesce(c.is_adult, false)").

portal(Req0) ->
    {P, Req} = np_xtream:params(Req0),
    T = maps:get(<<"type">>, P, <<>>),
    A = maps:get(<<"action">>, P, <<>>),
    case np_util:sb(<<"disable_ministra">>) of
        true -> cowboy_req:reply(404, #{}, <<>>, Req);
        false ->
            case stub(T, A) of
                none -> main(T, A, P, Req);
                V -> js(Req, V)
            end
    end.

%% access code "MAG portal" (like XC VM): the same pages and portal at http://host:port/<code>/
site(Code, [], P, Req) ->
    case binary:last(P) of
        $/ -> asset(Req, [<<"index.html">>]);
        _ -> moved(<<"/", Code/binary, "/">>, Req)
    end;
site(_, [<<"portal.php">>], _, Req) -> portal(Req);
site(_, [<<"server">>, <<"load.php">>], _, Req) -> portal(Req);
site(_, Segs, _, Req) -> asset(Req, Segs).

asset(Req, Segs) ->
    F = case filelib:safe_relative_path(filename:join(Segs), ?DIR) of
            unsafe -> undefined;
            R -> filename:join(?DIR, R)
        end,
    case F =/= undefined andalso filelib:is_regular(F) of
        true ->
            {A, B, _} = cow_mimetypes:all(iolist_to_binary(F)),
            Cache = case Segs of [<<"index.html">>] -> <<"no-cache">>; _ -> <<"max-age=3600">> end,
            cowboy_req:reply(200, #{<<"content-type">> => <<A/binary, "/", B/binary>>, <<"cache-control">> => Cache},
                             {sendfile, 0, filelib:file_size(F), F}, Req);
        false -> cowboy_req:reply(404, #{<<"content-type">> => <<"text/plain">>}, <<"404 Not Found">>, Req)
    end.

moved(To, Req) ->
    Loc = case cowboy_req:qs(Req) of <<>> -> To; Q -> <<To/binary, "?", Q/binary>> end,
    cowboy_req:reply(301, #{<<"location">> => Loc}, <<>>, Req).

%% Settings > MAG & Enigma2 > Portal theme
theme() ->
    T = np_util:ss(<<"ministra_theme">>),
    case lists:member(T, ?THEMES) of true -> T; false -> <<"default">> end.

js(Req, V) -> out(Req, #{<<"js">> => V}).
out(Req, M) ->
    cowboy_req:reply(200, #{<<"content-type">> => <<"text/javascript; charset=utf-8">>, <<"cache-control">> => <<"no-store">>}, np_logos:imgs(base(Req), np_util:enc(M)), Req).

%% answers that need no box
stub(<<"stb">>, A) when A =:= <<"get_ad">>; A =:= <<"get_storages">>; A =:= <<"get_countries">>; A =:= <<"get_timezones">>;
                        A =:= <<"get_cities">>; A =:= <<"search_cities">> -> [];
stub(<<"stb">>, <<"log">>) -> true;
stub(<<"remote_pvr">>, <<"get_active_recordings">>) -> [];
stub(<<"remote_pvr">>, _) -> true;
stub(<<"media_favorites">>, _) -> <<>>;
stub(<<"tvreminder">>, _) -> [];
stub(T, A) when (T =:= <<"vod">> orelse T =:= <<"series">>) andalso (A =:= <<"set_not_ended">> orelse A =:= <<"del_link">>) -> true;
stub(T, <<"log">>) when T =:= <<"vod">>; T =:= <<"series">> -> 1;
stub(<<"downloads">>, _) -> true;
stub(<<"account_info">>, A) when A =/= <<"get_main_info">> -> true;
stub(<<"tv_archive">>, A) when A =:= <<"set_played_timeshift">>; A =:= <<"set_played">>; A =:= <<"update_played_timeshift_end_time">> -> true;
stub(<<"itv">>, <<"set_fav_status">>) -> [];
stub(<<"itv">>, <<"set_played">>) -> true;
stub(_, _) -> none.

data(K) ->
    case persistent_term:get({?MODULE, K}, undefined) of
        undefined ->
            {ok, B} = file:read_file(?DIR ++ K ++ ".json"),
            V = json:decode(B),
            persistent_term:put({?MODULE, K}, V),
            V;
        V -> V
    end.

mac(P, Req) ->
    V = case maps:get(<<"mac">>, P, <<>>) of
            <<>> -> case lists:keyfind(<<"mac">>, 1, cowboy_req:parse_cookies(Req)) of {_, C} -> uri_string:percent_decode(C); _ -> <<>> end;
            M -> M
        end,
    np_devices:mac(V).

token(P, Req) ->
    case cowboy_req:header(<<"authorization">>, Req) of
        <<"Bearer ", T/binary>> -> string:trim(T);
        <<"bearer ", T/binary>> -> string:trim(T);
        _ -> maps:get(<<"token">>, P, <<>>)
    end.

%% handshake token: 16 random hex + 16 hex of HMAC(box id, random, 10-minute period); kept once get_profile verifies the box
hs(Id, Rand, Ago) ->
    Period = erlang:system_time(second) div 600 - Ago,
    D = np_core:mag_mac([integer_to_binary(Id), $|, Rand, $|, integer_to_binary(Period)]),
    <<Rand/binary, (binary:part(binary:encode_hex(D), 0, 16))/binary>>.

hs_ok(Id, <<Rand:16/binary, _:16/binary>> = T) -> T =:= hs(Id, Rand, 0) orelse T =:= hs(Id, Rand, 1);
hs_ok(_, _) -> false.

main(<<"stb">>, <<"handshake">>, P, Req) ->
    Ip = np_util:ip(Req),
    Rand = binary:encode_hex(crypto:strong_rand_bytes(8)),
    case {np_lines:banned(Ip), mac(P, Req)} of
        {true, _} -> cowboy_req:reply(403, #{}, <<>>, Req);
        {_, bad} -> cowboy_req:reply(503, #{}, <<>>, Req);
        {_, Mac} ->
            Tok = case np_devices:line_device(<<"mag">>, Mac) of
                      undefined -> bad_box(Req, Ip, Mac), binary:encode_hex(crypto:strong_rand_bytes(16));
                      #{<<"id">> := Id} -> hs(Id, Rand, 0)
                  end,
            js(Req, #{<<"token">> => Tok})
    end;
main(T, A, P, Req) ->
    Ip = np_util:ip(Req),
    Tok = token(P, Req),
    put(np_mag_token, Tok),
    D0 = case mac(P, Req) of bad -> undefined; Mac -> np_devices:line_device(<<"mag">>, Mac) end,
    D = case D0 of
            undefined -> undefined;
            #{<<"token">> := Tok} when Tok =/= <<>> -> D0;
            #{<<"id">> := Id} when T =:= <<"stb">>, A =:= <<"get_profile">> ->
                case hs_ok(Id, Tok) andalso stb_ok(P) andalso bind(D0, P, Ip, np_util:ua(Req)) of
                    true -> D0#{<<"token">> => Tok};
                    false -> undefined
                end;
            _ -> undefined
        end,
    public(T, A, P, D, Ip, Req).

%% get_profile: the box must be the one bound to this MAC (serial, and device ids when locked)
bind(D = #{<<"id">> := Id}, P, Ip, Ua) ->
    G = fun(K) -> case maps:get(K, P, <<>>) of V when is_binary(V) -> V; _ -> <<>> end end,
    Sn = G(<<"sn">>),
    Ok = Sn =/= <<>> andalso (maps:get(<<"sn">>, D) =:= <<>> orelse maps:get(<<"sn">>, D) =:= Sn)
        andalso (not maps:get(<<"lock_device">>, D) orelse
                 lists:all(fun(K) -> maps:get(K, D) =:= <<>> orelse maps:get(K, D) =:= G(K) end, [<<"device_id">>, <<"device_id2">>, <<"hw_version">>])),
    _ = Ok andalso np_db:q("UPDATE devices SET token = $2, ip = $3, ua = $4, sn = CASE WHEN sn = '' THEN $5 ELSE sn END, device_id = $6, device_id2 = $7, "
                           "hw_version = $8, info = info || $9::jsonb, last_seen = now() WHERE id = $1",
                           [Id, token_of(P), Ip, Ua, Sn, G(<<"device_id">>), G(<<"device_id2">>), G(<<"hw_version">>),
                            np_util:enc(#{<<"stb_type">> => G(<<"stb_type">>), <<"image_version">> => G(<<"image_version">>), <<"version">> => G(<<"ver">>)})]),
    Ok.

token_of(P) -> maps:get(np_mag_token, P, get(np_mag_token)).

%% unknown MAC: failed-login counter, and Settings > Security > "MAC brute force" (many MACs tried from one IP)
bad_box(Req, Ip, Mac) ->
    np_lines:auth_fail(Ip, case is_binary(Mac) of true -> Mac; false -> <<>> end),
    np_clientlog:api(Req, <<"mag">>, <<"invalid credentials">>, Mac, <<>>),
    _ = is_binary(Mac) andalso np_lines:brute(Ip, <<"bruteforce_mac_attempts">>, <<"m:", Ip/binary>>, Mac),
    ok.

%% Settings > MAG & Enigma2 > Allowed box models (empty = every model)
stb_types(K) -> [string:uppercase(X) || X <- binary:split(np_util:ss(K), [<<",">>, <<" ">>, <<";">>, <<"\n">>], [global, trim_all])].
stb_ok(P) ->
    case stb_types(<<"allowed_stb_types">>) of
        [] -> true;
        L -> lists:member(string:uppercase(maps:get(<<"stb_type">>, P, <<>>)), L)
    end.

%% Settings > MAG & Enigma2 portal options
on(K) -> np_db:setting(K) =/= false.
live_ext() -> case np_util:ss(<<"mag_container">>) of <<"m3u8">> -> "m3u8"; _ -> "ts" end.
all_cat(L) -> case on(<<"show_all_category_mag">>) of true -> L; false -> tl(L) end.

public(<<"stb">>, <<"get_profile">>, P, D, Ip, Req) ->
    _ = D =:= undefined andalso bad_box(Req, Ip, case mac(P, Req) of bad -> undefined; M -> M end),
    Base = data("profile"),
    Limit = np_util:si(<<"playback_limit">>, 0),
    Prof = case D of
               undefined -> Base#{<<"id">> => 0, <<"name">> => 0};
               #{<<"id">> := Id} ->
                   Info = jdec(maps:get(<<"info">>, D)),
                   Base#{<<"id">> => Id, <<"name">> => Id, <<"ip">> => Ip, <<"stb_type">> => maps:get(<<"stb_type">>, P, <<>>),
                         <<"image_version">> => maps:get(<<"image_version">>, P, maps:get(<<"image_version">>, Info, <<>>)),
                         <<"hw_version">> => maps:get(<<"hw_version">>, P, <<>>), <<"last_itv_id">> => maps:get(<<"last_itv">>, D)}
           end,
    Aspect = case np_util:ss(<<"tv_channel_default_aspect">>) of <<>> -> <<"fit">>; As -> As end,
    js(Req, Prof#{<<"mac">> => maps:get(<<"mac">>, P, null), <<"locale">> => <<"en_GB.utf8">>,
                  <<"always_enabled_subtitles">> => case np_util:sb(<<"always_enabled_subtitles">>) of true -> <<"1">>; false -> <<>> end,
                  <<"status">> => case D of undefined -> 1; _ -> 0 end, <<"update_url">> => <<>>, <<"test_download_url">> => np_util:ss(<<"test_download_url">>),
                  <<"default_timezone">> => tz(), <<"default_locale">> => <<"en_GB.utf8">>,
                  <<"allowed_stb_types">> => [string:lowercase(X) || X <- stb_types(<<"allowed_stb_types">>)],
                  <<"allowed_stb_types_for_local_recording">> => [string:lowercase(X) || X <- stb_types(<<"allowed_stb_types_for_local_recording">>)],
                  <<"storages">> => [], <<"tv_channel_default_aspect">> => Aspect,
                  <<"playback_limit">> => case Limit > 0 of true -> Limit; false -> false end, <<"enable_playback_limit">> => Limit > 0,
                  <<"show_tv_channel_logo">> => on(<<"show_tv_channel_logo">>), <<"show_channel_logo_in_preview">> => on(<<"show_channel_logo_in_preview">>),
                  <<"enable_connection_problem_indication">> => on(<<"enable_connection_problem_indication">>), <<"hls_fast_start">> => <<"1">>,
                  <<"check_ssl_certificate">> => 0, <<"enable_buffering_indication">> => 1, <<"watchdog_timeout">> => 80 + rand:uniform(40)});
public(<<"stb">>, <<"get_localization">>, _P, _D, _Ip, Req) -> js(Req, data("lang"));
public(<<"stb">>, <<"get_types_list">>, _P, _D, _Ip, Req) ->
    js(Req, #{<<"allowed_stb_types">> => [string:lowercase(X) || X <- stb_types(<<"allowed_stb_types">>)], <<"strict_stb_type_check">> => <<>>});
public(<<"stb">>, <<"get_modules">>, _P, _D, _Ip, Req) ->
    js(Req, #{<<"all_modules">> => [<<"media_browser">>, <<"vclub">>, <<"tv">>, <<"sclub">>, <<"radio">>, <<"dvb">>, <<"tv_archive">>, <<"time_shift">>,
                                    <<"time_shift_local">>, <<"epg.reminder">>, <<"epg.recorder">>, <<"epg">>, <<"epg.simple">>, <<"downloads_dialog">>,
                                    <<"downloads">>, <<"records">>, <<"pvr_local">>, <<"settings.parent">>, <<"settings.localization">>, <<"settings.update">>,
                                    <<"settings.playback">>, <<"settings.common">>, <<"settings.network_status">>, <<"settings">>, <<"account">>,
                                    <<"internet">>, <<"logout">>, <<"account_menu">>],
              <<"switchable_modules">> => [<<"sclub">>, <<"vlub">>],
              <<"disabled_modules">> => [<<"records">>, <<"downloads">>, <<"settings.update">>, <<"settings.common">>, <<"pvr_local">>, <<"media_browser">>],
              <<"restricted_modules">> => [], <<"template">> => theme(), <<"launcher_url">> => <<>>, <<"launcher_profile_url">> => <<>>});
public(_, _, _, D, _, Req) when D =:= undefined; map_get(<<"enabled">>, D) =:= false ->
    cowboy_req:reply(200, #{<<"content-type">> => <<"text/javascript">>}, <<"Authorization failed.">>, Req);
public(T, A, P, D, _Ip, Req) -> authed(T, A, P, D, Req).

jdec(B) when is_binary(B) -> try json:decode(B) catch _:_ -> #{} end;
jdec(M) when is_map(M) -> M;
jdec(_) -> #{}.

tz() -> case np_db:setting(<<"timezone">>) of T when is_binary(T), T =/= <<>> -> T; _ -> <<"UTC">> end.
bq(D) -> case maps:get(<<"bouquet_ids">>, D) of null -> []; B -> B end.
player() -> case np_db:setting(<<"mag_player">>) of V when is_binary(V), V =/= <<>> -> <<(string:trim(V, both, "'\" "))/binary, " ">>; _ -> <<"ffmpeg ">> end.
base(Req) -> np_util:public_base(Req, case np_util:sb(<<"mag_disable_ssl">>) of true -> http; false -> auto end).
url(Req, D, Kind, Id, Ext) ->
    iolist_to_binary([base(Req), "/", Kind, "/", maps:get(<<"username">>, D), "/", maps:get(<<"password">>, D), "/", integer_to_binary(Id), ".", Ext]).
page(P) -> max(0, np_util:int(maps:get(<<"p">>, P, <<"0">>), 0)).
genre(P, K) -> case np_util:int(maps:get(K, P, <<>>), 0) of 0 -> null; G -> G end.
fav(D) -> jdec(maps:get(<<"fav">>, D)).
fav(D, K) -> [X || X <- maps:get(K, fav(D), []), is_integer(X)].
set_fav(D, K, L) -> np_db:q("UPDATE devices SET fav = fav || jsonb_build_object($2::text, $3::jsonb) WHERE id = $1", [maps:get(<<"id">>, D), K, np_util:enc(L)]).
str(V) when is_integer(V) -> integer_to_binary(V);
str(null) -> <<>>;
str(V) -> V.
%% ids, numbers and statuses as strings for the C firmware, the 0/1 flags as integers for the portal pages
strs(M) -> maps:map(fun(K, V) when is_integer(V) -> case lists:member(K, ?FLAGS) of true -> V; false -> integer_to_binary(V) end; (_, V) -> V end, M).

%% ---------- authenticated ----------
authed(<<"stb">>, A, P, D, Req) -> stb(A, P, D, Req);
authed(<<"watchdog">>, A, _P, D, Req) ->
    Id = maps:get(<<"id">>, D),
    np_db:q("UPDATE devices SET last_seen = now() WHERE id = $1", [Id]),
    K = <<"np:magmsg:", (integer_to_binary(Id))/binary>>,
    case A of
        <<"confirm_event">> -> np_kv:q(["DEL", K]), js(Req, #{<<"data">> => <<"ok">>});
        _ ->
            %% a message waiting for this box (expiry reminder): shown until the viewer confirms it
            case np_kv:q(["GET", K]) of
                M when is_binary(M), M =/= <<>> ->
                    js(Req, #{<<"data">> => #{<<"msgs">> => 1, <<"id">> => <<"1">>, <<"event">> => <<"send_msg">>, <<"need_confirm">> => 1,
                                              <<"msg">> => M, <<"reboot_after_ok">> => 0, <<"auto_hide_timeout">> => 0,
                                              <<"send_time">> => list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}])),
                                              <<"additional_services_on">> => 1, <<"updated">> => #{<<"anec">> => 0, <<"vclub">> => 0}}});
                _ -> js(Req, #{<<"data">> => #{<<"msgs">> => 0, <<"additional_services_on">> => 1}})
            end
    end;
authed(<<"account_info">>, _A, P, D, Req) ->
    Exp = case maps:get(<<"exp">>, D) of
              null -> <<"Unlimited">>;
              E -> list_to_binary(calendar:system_time_to_rfc3339(E, [{unit, second}, {offset, "Z"}]))
          end,
    Msg = case np_db:setting(<<"mag_message">>) of M when is_binary(M) -> binary:replace(M, <<"\n">>, <<"<br/>">>, [global]); _ -> <<>> end,
    js(Req, #{<<"mac">> => maps:get(<<"mac">>, P, maps:get(<<"mac">>, D)), <<"phone">> => Exp, <<"message">> => Msg});
authed(<<"itv">>, A, P, D, Req) -> itv(A, P, D, Req);
authed(<<"radio">>, A, P, D, Req) -> radio(A, P, D, Req);
authed(T, A, P, D, Req) when T =:= <<"vod">>; T =:= <<"series">> -> vod(T, A, P, D, Req);
authed(<<"tv_archive">>, A, P, D, Req) -> archive(A, P, D, Req);
authed(<<"epg">>, A, P, D, Req) -> epg(A, P, D, Req);
authed(<<"audioclub">>, _, _, _, Req) -> js(Req, []);
authed(_, _, _, _, Req) -> js(Req, []).

stb(<<"get_preload_images">>, _P, _D, Req) -> js(Req, []);
stb(<<"get_settings_profile">>, _P, _D, Req) ->
    js(Req, #{<<"modules">> => [#{<<"name">> => N} || N <- [<<"lock">>, <<"lang">>, <<"video">>, <<"audio">>, <<"advanced">>, <<"dev_info">>, <<"reload">>, <<"reboot">>]],
              <<"parent_password">> => <<"0000">>, <<"update_url">> => <<>>, <<"test_download_url">> => <<>>, <<"playback_buffer_size">> => <<"0">>,
              <<"screensaver_delay">> => <<"10">>, <<"plasma_saving">> => <<"0">>, <<"spdif_mode">> => <<"1">>, <<"ts_enabled">> => <<"0">>,
              <<"ts_enable_icon">> => <<"1">>, <<"ts_path">> => <<>>, <<"ts_max_length">> => <<"3600">>, <<"ts_buffer_use">> => <<"cyclic">>,
              <<"ts_action_on_exit">> => <<"no_save">>, <<"ts_delay">> => <<"on_pause">>, <<"hdmi_event_reaction">> => <<"1">>,
              <<"pri_audio_lang">> => <<>>, <<"sec_audio_lang">> => <<>>, <<"pri_subtitle_lang">> => <<>>, <<"sec_subtitle_lang">> => <<>>,
              <<"show_after_loading">> => <<>>});
stb(<<"get_locales">>, _P, _D, Req) -> js(Req, [#{<<"label">> => <<"English">>, <<"value">> => <<"en_GB.utf8">>, <<"selected">> => 1}]);
stb(<<"get_tv_aspects">>, _P, _D, Req) -> js(Req, null);
stb(A, _P, _D, Req) when A =:= <<"set_modern">>; A =:= <<"set_legacy">>; A =:= <<"set_volume">> -> out(Req, #{<<"data">> => true});
stb(<<"set_locale">>, _P, _D, Req) -> js(Req, []);
stb(_, _P, _D, Req) -> js(Req, true).

%% ---------- live TV ----------
cats(Kind, D) ->
    {Tbl, Col, Extra, In} = case Kind of
                                <<"live">> -> {"streams", "live_ids", " AND x.stream_type <> 'radio'", "c.id = ANY(x.category_id || x.category_ids)"};
                                <<"movie">> -> {"movies", "movie_ids", "", "x.category_id = c.id"};
                                _ -> {"series", "series_ids", "", "x.category_id = c.id"}
                            end,
    np_db:rows(["SELECT c.id, c.name, ", ?ADULT, " AS adult FROM categories c WHERE c.kind = $2 AND EXISTS (SELECT 1 FROM ", Tbl, " x WHERE ", In, " AND x.enabled",
                Extra, " AND x.id IN (SELECT unnest(", Col, ") FROM bouquets WHERE id = ANY($1::bigint[]))) ORDER BY c.sort, c.name"], [bq(D), Kind]).

itv(<<"get_genres">>, _P, D, Req) ->
    Cs = cats(<<"live">>, D),
    js(Req, all_cat([#{<<"id">> => <<"*">>, <<"title">> => <<"All">>, <<"alias">> => <<"All">>, <<"active_sub">> => true, <<"censored">> => 0}
             | [#{<<"id">> => integer_to_binary(Id), <<"title">> => N, <<"modified">> => <<>>, <<"number">> => integer_to_binary(I),
                  <<"alias">> => case Ad of true -> <<"for adults">>; false -> string:lowercase(N) end, <<"censored">> => b(Ad)}
                || {I, #{<<"id">> := Id, <<"name">> := N, <<"adult">> := Ad}} <- lists:zip(lists:seq(1, length(Cs)), Cs)]]));
itv(<<"get_all_channels">>, P, D, Req) -> js(Req, channels(P, D, Req, genre(P, <<"genre">>), all, false));
itv(<<"get_all_fav_channels">>, P, D, Req) -> js(Req, channels(P, D, Req, genre(P, <<"genre">>), all, true));
itv(<<"get_ordered_list">>, P, D, Req) -> js(Req, channels(P, D, Req, genre(P, <<"genre">>), page, maps:get(<<"fav">>, P, <<>>) =/= <<>> andalso maps:get(<<"fav">>, P) =/= <<"0">>));
itv(<<"create_link">>, P, D, Req) ->
    Cmd = maps:get(<<"cmd">>, P, <<>>),
    {Id, Url} = case binary:split(Cmd, <<"/ch/">>) of
                    [_, Rest] -> I = np_util:int(hd(binary:split(Rest, <<"_">>)), 0), {I, <<(player())/binary, (url(Req, D, "live", I, live_ext()))/binary>>};
                    _ -> {id_of(Cmd), case binary:match(Cmd, <<" ">>) of nomatch -> <<(player())/binary, Cmd/binary>>; _ -> Cmd end}
                end,
    out(Req, #{<<"js">> => #{<<"id">> => Id, <<"cmd">> => Url}, <<"streamer_id">> => 0, <<"link_id">> => 0, <<"load">> => 0, <<"error">> => <<>>});
itv(<<"set_fav">>, P, D, Req) ->
    L = [I || X <- binary:split(maps:get(<<"fav_ch">>, P, <<>>), <<",">>, [global]), (I = np_util:int(X, 0)) > 0],
    set_fav(D, <<"live">>, L),
    js(Req, true);
itv(<<"get_fav_ids">>, _P, D, Req) -> js(Req, [integer_to_binary(I) || I <- fav(D, <<"live">>)]);
itv(<<"set_last_id">>, P, D, Req) ->
    _ = np_util:int(maps:get(<<"id">>, P, <<"0">>), 0) > 0 andalso
        np_db:q("UPDATE devices SET last_itv = $2 WHERE id = $1", [maps:get(<<"id">>, D), np_util:int(maps:get(<<"id">>, P))]),
    js(Req, true);
itv(<<"get_epg_info">>, _P, _D, Req) -> js(Req, #{<<"data">> => []});
itv(<<"get_short_epg">>, P, D, Req) ->
    Ch = np_util:int(maps:get(<<"ch_id">>, P, <<"0">>), 0),
    Size = max(1, np_util:int(maps:get(<<"size">>, P, <<"4">>), 4)),
    js(Req, [prog(Ch, R, false) || R <- progs(Ch, D, "p.stop_at > now()", [], Size)]);
itv(_, _P, _D, Req) -> js(Req, true).

b(true) -> 1;
b(_) -> 0.

id_of(Cmd) ->
    case re:run(Cmd, "/(\\d+)\\.[a-z0-9]+$", [{capture, all_but_first, binary}]) of {match, [I]} -> binary_to_integer(I); _ -> 0 end.

%% Mode: page (14 per page) | all; Fav: only the box's favourites
channels(P, D, Req, Genre, Mode, Fav) ->
    Favs = fav(D, <<"live">>),
    Search = maps:get(<<"search">>, P, <<>>),
    Sort = case maps:get(<<"sortby">>, P, <<>>) of <<"name">> -> "name, num"; _ -> "num" end,
    Filter = "($2::bigint IS NULL OR $2 = ANY(cats)) AND (NOT $3 OR id = ANY($4::bigint[])) AND ($5 = '' OR name ILIKE '%' || $5 || '%')",
    Base = ["WITH a AS (SELECT s.id, s.name, s.logo, s.category_id, s.category_id || s.category_ids AS cats, s.epg_channel_id, s.epg_source_id, s.epg_lang, s.tv_archive, s.tv_archive_days, ", ?ADULT, " AS adult, "
            "row_number() OVER (ORDER BY ", np_xtream:live_order(), ") AS num FROM streams s LEFT JOIN categories c ON c.id = s.category_id "
            "WHERE s.enabled AND s.stream_type <> 'radio' AND s.id IN (SELECT unnest(live_ids) FROM bouquets WHERE id = ANY($1::bigint[]))) "],
    Args = [bq(D), Genre, Fav, Favs, Search],
    Total = np_db:val([Base, "SELECT count(*) FROM a WHERE ", Filter], Args),
    {Pg, Sel} = case {Mode, page(P), maps:get(<<"last_itv">>, D)} of
                    {all, _, _} -> {0, 0};
                    {page, 0, Last} when Last > 0 ->
                        case np_db:val([Base, "SELECT pos FROM (SELECT id, row_number() OVER (ORDER BY ", Sort, ") AS pos FROM a WHERE ", Filter, ") z WHERE id = $6"], Args ++ [Last]) of
                            Pos when is_integer(Pos) -> {(Pos - 1) div ?PAGE + 1, Pos - ((Pos - 1) div ?PAGE) * ?PAGE};
                            _ -> {1, 0}
                        end;
                    {page, 0, _} -> {1, 0};
                    {page, Pn, _} -> {Pn, 0}
                end,
    Limit = case Mode of all -> "ALL"; page -> integer_to_list(?PAGE) end,
    Off = case Mode of all -> 0; page -> (max(1, Pg) - 1) * ?PAGE end,
    Rows = np_db:rows([Base, "SELECT a.*, (SELECT to_char(e.start_at AT TIME ZONE $7, 'HH24:MI') || ' - ' || to_char(e.stop_at AT TIME ZONE $7, 'HH24:MI') || ': ' || e.title "
                       "FROM epg_programmes e WHERE e.channel_id = a.epg_channel_id AND a.epg_channel_id <> ''"
                       " AND (a.epg_source_id IS NULL OR e.source_id = a.epg_source_id) AND (a.epg_lang = '' OR e.lang IN (a.epg_lang, '') OR NOT EXISTS (SELECT 1 FROM epg_programmes lq WHERE lq.channel_id = e.channel_id AND lq.start_at = e.start_at AND lq.lang = a.epg_lang)) AND now() BETWEEN e.start_at AND e.stop_at LIMIT 1) AS now "
                       "FROM a WHERE ", Filter, " ORDER BY ", Sort, " LIMIT ", Limit, " OFFSET $6"], Args ++ [Off, tz()]),
    Pl = player(),
    #{<<"total_items">> => Total, <<"max_page_items">> => ?PAGE, <<"selected_item">> => Sel,
      <<"cur_page">> => case {Mode, page(P)} of {page, 0} -> Pg; _ -> 0 end,
      <<"data">> => [channel(R, Pl, url(Req, D, "live", maps:get(<<"id">>, R), live_ext()), Favs) || R <- Rows]}.

channel(R = #{<<"id">> := Id}, Pl, Url, Favs) ->
    Arc = maps:get(<<"tv_archive">>, R) =:= true,
    Days = case maps:get(<<"tv_archive_days">>, R) of N when is_integer(N) -> N; _ -> 0 end,
    Ad = b(maps:get(<<"adult">>, R)),
    Cmd = <<Pl/binary, Url/binary>>,
    strs(#{<<"id">> => Id, <<"name">> => maps:get(<<"name">>, R), <<"number">> => maps:get(<<"num">>, R), <<"snumber">> => maps:get(<<"num">>, R),
           <<"censored">> => Ad, <<"cmd">> => Cmd, <<"cost">> => <<"0">>, <<"count">> => <<"0">>, <<"status">> => 1,
           <<"tv_genre_id">> => str(maps:get(<<"category_id">>, R)), <<"base_ch">> => <<"1">>, <<"hd">> => 0, <<"xmltv_id">> => str(maps:get(<<"epg_channel_id">>, R)),
           <<"service_id">> => <<>>, <<"bonus_ch">> => <<"0">>, <<"volume_correction">> => <<"0">>, <<"use_http_tmp_link">> => 0, <<"mc_cmd">> => <<>>,
           <<"enable_tv_archive">> => b(Arc), <<"wowza_tmp_link">> => <<"0">>, <<"wowza_dvr">> => <<"0">>, <<"monitoring_status">> => <<"1">>,
           <<"enable_monitoring">> => <<"0">>, <<"enable_wowza_load_balancing">> => <<"0">>, <<"cmd_1">> => <<>>, <<"cmd_2">> => <<>>, <<"cmd_3">> => <<>>,
           <<"logo">> => str(np_logos:mark(maps:get(<<"logo">>, R))), <<"correct_time">> => <<"0">>, <<"nimble_dvr">> => <<"0">>, <<"allow_pvr">> => 0, <<"allow_local_pvr">> => 0,
           <<"allow_remote_pvr">> => 0, <<"modified">> => <<>>, <<"allow_local_timeshift">> => <<"1">>, <<"nginx_secure_link">> => 0,
           <<"tv_archive_duration">> => case Arc of true -> Days * 24; false -> 0 end, <<"locked">> => 0, <<"lock">> => Ad,
           <<"fav">> => b(lists:member(Id, Favs)), <<"archive">> => b(Arc), <<"genres_str">> => <<>>,
           <<"cur_playing">> => case maps:get(<<"now">>, R) of null -> <<"No channel information is available...">>; Np -> Np end,
           <<"epg">> => [], <<"open">> => 1, <<"use_load_balancing">> => 0, <<"pvr">> => 0,
           <<"cmds">> => [strs(#{<<"id">> => Id, <<"ch_id">> => Id, <<"priority">> => <<"0">>, <<"url">> => Cmd, <<"status">> => <<"1">>, <<"use_http_tmp_link">> => 0,
                                 <<"wowza_tmp_link">> => <<"0">>, <<"user_agent_filter">> => <<>>, <<"use_load_balancing">> => <<"0">>, <<"changed">> => <<>>,
                                 <<"enable_monitoring">> => <<"0">>, <<"enable_balancer_monitoring">> => <<"0">>, <<"nginx_secure_link">> => 0,
                                 <<"flussonic_tmp_link">> => <<"0">>})]}).

%% programmes of a channel the line may watch
progs(Ch, D, Where, Extra, Limit) ->
    np_db:rows(["SELECT extract(epoch FROM p.start_at)::bigint AS start, extract(epoch FROM p.stop_at)::bigint AS stop, p.title, p.descr, "
                "to_char(p.start_at AT TIME ZONE $3, 'YYYY-MM-DD HH24:MI:SS') AS t1, to_char(p.stop_at AT TIME ZONE $3, 'YYYY-MM-DD HH24:MI:SS') AS t2, "
                "to_char(p.start_at AT TIME ZONE $3, 'HH24:MI') AS h1, to_char(p.stop_at AT TIME ZONE $3, 'HH24:MI') AS h2, "
                "s.tv_archive AND p.stop_at <= now() AND p.start_at >= now() - make_interval(days => s.tv_archive_days) AS arc "
                "FROM streams s JOIN epg_programmes p ON p.channel_id = s.epg_channel_id AND s.epg_channel_id <> ''"
                " AND (s.epg_source_id IS NULL OR p.source_id = s.epg_source_id) AND (s.epg_lang = '' OR p.lang IN (s.epg_lang, '') OR NOT EXISTS (SELECT 1 FROM epg_programmes lq WHERE lq.channel_id = p.channel_id AND lq.start_at = p.start_at AND lq.lang = s.epg_lang)) "
                "WHERE s.id = $1 AND s.id IN (SELECT unnest(live_ids) FROM bouquets WHERE id = ANY($2::bigint[])) AND ", Where,
                " ORDER BY p.start_at LIMIT ", integer_to_list(Limit)], [Ch, bq(D), tz() | Extra]).

prog(Ch, R = #{<<"start">> := S, <<"stop">> := E}, Full) ->
    C = integer_to_binary(Ch),
    M = #{<<"id">> => <<(integer_to_binary(S))/binary, "_", C/binary>>, <<"ch_id">> => C, <<"correct">> => maps:get(<<"t1">>, R), <<"time">> => maps:get(<<"t1">>, R),
          <<"time_to">> => maps:get(<<"t2">>, R), <<"duration">> => E - S, <<"name">> => maps:get(<<"title">>, R), <<"descr">> => str(maps:get(<<"descr">>, R)),
          <<"real_id">> => <<C/binary, "_", (integer_to_binary(S))/binary>>, <<"category">> => <<>>, <<"director">> => <<>>, <<"actor">> => <<>>,
          <<"start_timestamp">> => S, <<"stop_timestamp">> => E, <<"t_time">> => maps:get(<<"h1">>, R), <<"t_time_to">> => maps:get(<<"h2">>, R),
          <<"mark_memo">> => 0, <<"mark_archive">> => b(maps:get(<<"arc">>, R))},
    case Full of
        true -> M#{<<"open">> => b(E >= erlang:system_time(second)), <<"mark_rec">> => 0};
        false -> M
    end.

%% ---------- radio ----------
radio(A, P, D, Req) when A =:= <<"get_ordered_list">>; A =:= <<"get_all_fav_radio">> ->
    Favs = fav(D, <<"radio">>),
    OnlyFav = A =:= <<"get_all_fav_radio">> orelse (maps:get(<<"fav">>, P, <<>>) =/= <<>> andalso maps:get(<<"fav">>, P) =/= <<"0">>),
    Rows = np_db:rows("SELECT s.id, s.name FROM streams s WHERE s.enabled AND s.stream_type = 'radio' "
                      "AND s.id IN (SELECT unnest(live_ids) FROM bouquets WHERE id = ANY($1::bigint[])) AND (NOT $2 OR s.id = ANY($3::bigint[])) ORDER BY s.sort, s.name",
                      [bq(D), OnlyFav, Favs]),
    Pg = max(1, page(P)),
    Slice = case A of <<"get_all_fav_radio">> -> Rows; _ -> lists:sublist(Rows, (Pg - 1) * ?PAGE + 1, ?PAGE) end,
    Pl = player(),
    js(Req, #{<<"total_items">> => length(Rows), <<"max_page_items">> => ?PAGE, <<"selected_item">> => 0,
              <<"cur_page">> => case page(P) of 0 -> 1; _ -> 0 end,
              <<"data">> => [#{<<"id">> => Id, <<"name">> => N, <<"number">> => I, <<"cmd">> => <<Pl/binary, (url(Req, D, "live", Id, live_ext()))/binary>>,
                               <<"count">> => 0, <<"open">> => 1, <<"status">> => 1, <<"volume_correction">> => 0, <<"use_http_tmp_link">> => <<"0">>,
                               <<"fav">> => b(lists:member(Id, Favs))}
                             || {I, #{<<"id">> := Id, <<"name">> := N}} <- lists:zip(lists:seq((Pg - 1) * ?PAGE + 1, (Pg - 1) * ?PAGE + length(Slice)), Slice)]});
radio(<<"set_fav">>, P, D, Req) ->
    set_fav(D, <<"radio">>, [I || X <- binary:split(maps:get(<<"fav_radio">>, P, <<>>), <<",">>, [global]), (I = np_util:int(X, 0)) > 0]),
    js(Req, true);
radio(<<"get_fav_ids">>, _P, D, Req) -> js(Req, [integer_to_binary(I) || I <- fav(D, <<"radio">>)]);
radio(_, _P, _D, Req) -> js(Req, true).

%% ---------- movies and series ----------
vod(T, <<"get_categories">>, _P, D, Req) ->
    js(Req, all_cat([#{<<"id">> => <<"*">>, <<"title">> => <<"All">>, <<"alias">> => <<"*">>, <<"censored">> => 0}
             | [#{<<"id">> => integer_to_binary(Id), <<"title">> => N, <<"alias">> => N, <<"censored">> => b(Ad)}
                || #{<<"id">> := Id, <<"name">> := N, <<"adult">> := Ad} <- cats(kind(T), D)]]));
vod(T, <<"get_genres_by_category_alias">>, _P, D, Req) ->
    js(Req, [#{<<"id">> => <<"*">>, <<"title">> => <<"*">>} | [#{<<"id">> => integer_to_binary(Id), <<"title">> => N} || #{<<"id">> := Id, <<"name">> := N} <- cats(kind(T), D)]]);
vod(_, <<"get_years">>, _P, _D, Req) ->
    {{Y, _, _}, _} = calendar:local_time(),
    js(Req, [#{<<"id">> => <<"*">>, <<"title">> => <<"*">>} | [#{<<"id">> => I, <<"title">> => I} || I <- lists:seq(Y, 1900, -1)]]);
vod(_, <<"get_abc">>, _P, _D, Req) ->
    js(Req, [#{<<"id">> => <<"*">>, <<"title">> => <<"*">>} | [#{<<"id">> => <<C>>, <<"title">> => <<C>>} || C <- lists:seq($A, $Z)]]);
vod(<<"vod">>, <<"get_ordered_list">>, P, D, Req) -> js(Req, movies(P, D));
vod(<<"series">>, <<"get_ordered_list">>, P, D, Req) ->
    case np_util:int(maps:get(<<"movie_id">>, P, <<"0">>), 0) of
        0 -> js(Req, series(P, D));
        Sid -> js(Req, seasons(Sid, P, D))
    end;
vod(T, <<"set_fav">>, P, D, Req) ->
    K = kind(T),
    Id = np_util:int(maps:get(<<"video_id">>, P, <<"0">>), 0),
    _ = Id > 0 andalso set_fav(D, K, lists:usort([Id | fav(D, K)])),
    js(Req, true);
vod(T, <<"del_fav">>, P, D, Req) ->
    K = kind(T),
    set_fav(D, K, fav(D, K) -- [np_util:int(maps:get(<<"video_id">>, P, <<"0">>), 0)]),
    js(Req, true);
vod(_, <<"create_link">>, P, D, Req) ->
    Cmd = try json:decode(base64:decode(maps:get(<<"cmd">>, P, <<>>))) catch _:_ -> #{} end,
    Ep = np_util:int(maps:get(<<"series">>, P, <<"0">>), 0),
    Pl = player(),
    R = case Cmd of
            #{<<"type">> := <<"series">>, <<"series_id">> := S, <<"season_num">> := N} when Ep > 0 ->
                case np_db:row("SELECT e.id, e.container FROM episodes e JOIN series s ON s.id = e.series_id WHERE e.series_id = $1 AND e.season = $2 AND e.enabled "
                               "AND s.id IN (SELECT unnest(series_ids) FROM bouquets WHERE id = ANY($4::bigint[])) ORDER BY e.episode OFFSET $3 LIMIT 1",
                               [np_util:int(S, 0), np_util:int(N, 0), Ep - 1, bq(D)]) of
                    #{<<"id">> := Id, <<"container">> := C} -> {Id, url(Req, D, "series", Id, C), <<>>};
                    _ -> {0, <<>>, <<"player_file_missing">>}
                end;
            #{<<"stream_id">> := Sid} ->
                case np_db:row("SELECT id, container FROM movies WHERE id = $1 AND enabled AND id IN (SELECT unnest(movie_ids) FROM bouquets WHERE id = ANY($2::bigint[]))",
                               [np_util:int(Sid, 0), bq(D)]) of
                    #{<<"id">> := Id, <<"container">> := C} -> {Id, url(Req, D, "movie", Id, C), <<>>};
                    _ -> {0, <<>>, <<"player_file_missing">>}
                end;
            _ -> {0, <<>>, <<"player_file_missing">>}
        end,
    {Id2, U, Err} = R,
    js(Req, #{<<"id">> => Id2, <<"cmd">> => <<Pl/binary, U/binary>>, <<"load">> => <<>>, <<"subtitles">> => [], <<"error">> => Err});
vod(_, _, _P, _D, Req) -> js(Req, true).

kind(<<"vod">>) -> <<"movie">>;
kind(_) -> <<"series">>.

pick(P) ->
    Cat = case maps:get(<<"category">>, P, <<>>) of C when C =:= <<>>; C =:= <<"*">> -> genre(P, <<"genre">>); C -> np_util:int(C, 0) end,
    Abc = case maps:get(<<"abc">>, P, <<"*">>) of <<"*">> -> <<>>; <<>> -> <<>>; L -> binary:part(L, 0, 1) end,
    Year = case maps:get(<<"years">>, P, <<"*">>) of <<"*">> -> 0; Yv -> np_util:int(Yv, 0) end,
    {case Cat of 0 -> null; _ -> Cat end, Abc, Year, maps:get(<<"search">>, P, <<>>)}.

added(T) when is_integer(T) ->
    Today = erlang:system_time(second) - (erlang:system_time(second) rem 86400),
    if T >= Today -> {<<"today">>, <<"Today">>};
       T >= Today - 86400 -> {<<"yesterday">>, <<"Yesterday">>};
       true -> {<<"week_and_more">>, list_to_binary(calendar:system_time_to_rfc3339(T, [{unit, second}, {offset, "Z"}]))}
    end;
added(_) -> {<<"week_and_more">>, <<"Unknown">>}.

na(V) when V =:= null; V =:= <<>> -> <<"N/A">>;
na(V) when is_number(V) -> np_util:bin(V);
na(V) -> V.

listing(Rows, Total, P, Fun) ->
    #{<<"total_items">> => Total, <<"max_page_items">> => ?PAGE, <<"selected_item">> => 0, <<"cur_page">> => case page(P) of 0 -> 1; _ -> 0 end,
      <<"data">> => [Fun(R) || R <- Rows]}.

movies(P, D) ->
    {Cat, Abc, Year, Search} = pick(P),
    Favs = fav(D, <<"movie">>),
    Fav = maps:get(<<"fav">>, P, <<>>) =/= <<>> andalso maps:get(<<"fav">>, P) =/= <<"0">>,
    Sort = case maps:get(<<"sortby">>, P, <<"added">>) of <<"name">> -> "m.name"; <<"top">> -> "m.rating DESC NULLS LAST, m.id DESC"; _ -> "m.id DESC" end,
    W = "m.enabled AND m.id IN (SELECT unnest(movie_ids) FROM bouquets WHERE id = ANY($1::bigint[])) AND ($2::bigint IS NULL OR m.category_id = $2) "
        "AND ($3 = '' OR upper(left(m.name, 1)) = $3) AND ($4 = 0 OR m.year = $4) AND ($5 = '' OR m.name ILIKE '%' || $5 || '%') AND (NOT $6 OR m.id = ANY($7::bigint[]))",
    Args = [bq(D), Cat, Abc, Year, Search, Fav, Favs],
    Total = np_db:val(["SELECT count(*) FROM movies m WHERE ", W], Args),
    Rows = np_db:rows(["SELECT m.id, ", np_xtream:vname("m."), " AS name, m.plot, m.year, m.rating, m.duration_min, m.poster, m.category_id, m.container, extract(epoch FROM m.created_at)::bigint AS added, "
                       "coalesce(", ?ADULT, ", false) AS adult FROM movies m LEFT JOIN categories c ON c.id = m.category_id WHERE ", W, " ORDER BY ", Sort,
                       " LIMIT ", integer_to_list(?PAGE), " OFFSET $8"], Args ++ [(max(1, page(P)) - 1) * ?PAGE]),
    listing(Rows, Total, P, fun(R = #{<<"id">> := Id}) ->
        {Ak, Av} = added(maps:get(<<"added">>, R)),
        Ad = b(maps:get(<<"adult">>, R)),
        (vitem(R, maps:get(<<"name">>, R)))#{<<"time">> => case maps:get(<<"duration_min">>, R) of N when is_integer(N) -> N; _ -> 0 end,
                                             <<"censored">> => Ad, <<"lock">> => Ad, <<"is_series">> => 0, <<"series">> => [], <<"year">> => str(maps:get(<<"year">>, R)),
                                             <<"fav">> => b(lists:member(Id, Favs)), <<"has_files">> => 0, Ak => Av,
                                             <<"cmd">> => base64:encode(np_util:enc(#{<<"type">> => <<"movie">>, <<"stream_id">> => Id,
                                                                                       <<"target_container">> => maps:get(<<"container">>, R)}))}
    end).

series(P, D) ->
    {Cat, Abc, Year, Search} = pick(P),
    Favs = fav(D, <<"series">>),
    Fav = maps:get(<<"fav">>, P, <<>>) =/= <<>> andalso maps:get(<<"fav">>, P) =/= <<"0">>,
    Sort = case maps:get(<<"sortby">>, P, <<"added">>) of <<"name">> -> "m.name"; <<"top">> -> "m.rating DESC NULLS LAST, m.id DESC"; _ -> "m.id DESC" end,
    W = "m.enabled AND m.id IN (SELECT unnest(series_ids) FROM bouquets WHERE id = ANY($1::bigint[])) AND ($2::bigint IS NULL OR m.category_id = $2) "
        "AND ($3 = '' OR upper(left(m.name, 1)) = $3) AND ($4 = 0 OR m.year = $4) AND ($5 = '' OR m.name ILIKE '%' || $5 || '%') AND (NOT $6 OR m.id = ANY($7::bigint[]))",
    Args = [bq(D), Cat, Abc, Year, Search, Fav, Favs],
    Total = np_db:val(["SELECT count(*) FROM series m WHERE ", W], Args),
    Rows = np_db:rows(["SELECT m.id, ", np_xtream:vname("m."), " AS name, m.plot, m.year, m.rating, m.poster, m.genre, m.category_id, extract(epoch FROM m.created_at)::bigint AS added, "
                       "coalesce(", ?ADULT, ", false) AS adult FROM series m LEFT JOIN categories c ON c.id = m.category_id WHERE ", W, " ORDER BY ", Sort,
                       " LIMIT ", integer_to_list(?PAGE), " OFFSET $8"], Args ++ [(max(1, page(P)) - 1) * ?PAGE]),
    listing(Rows, Total, P, fun(R = #{<<"id">> := Id}) ->
        {Ak, Av} = added(maps:get(<<"added">>, R)),
        Ad = b(maps:get(<<"adult">>, R)),
        (vitem(R, maps:get(<<"name">>, R)))#{<<"time">> => <<"N/a">>, <<"censored">> => Ad, <<"lock">> => Ad, <<"is_series">> => 1, <<"series">> => [],
                                             <<"year">> => na(maps:get(<<"year">>, R)), <<"genres_str">> => na(maps:get(<<"genre">>, R)),
                                             <<"fav">> => b(lists:member(Id, Favs)), <<"has_files">> => 1, <<"cmd">> => <<>>, Ak => Av}
    end).

seasons(Sid, P, D) ->
    Rows = np_db:rows("SELECT e.season, count(*) AS n, max(extract(epoch FROM e.created_at))::bigint AS added, s.id, s.name, s.plot, s.year, s.rating, s.poster, s.genre, s.category_id "
                      "FROM episodes e JOIN series s ON s.id = e.series_id WHERE e.series_id = $1 AND e.enabled AND s.enabled "
                      "AND s.id IN (SELECT unnest(series_ids) FROM bouquets WHERE id = ANY($2::bigint[])) GROUP BY e.season, s.id ORDER BY e.season", [Sid, bq(D)]),
    Pg = max(1, page(P)),
    listing(lists:sublist(Rows, (Pg - 1) * ?PAGE + 1, ?PAGE), length(Rows), P, fun(R = #{<<"season">> := S, <<"n">> := N}) ->
        {Ak, Av} = added(maps:get(<<"added">>, R)),
        Title = case S of 0 -> <<"Specials">>; _ -> <<"Season ", (integer_to_binary(S))/binary>> end,
        (vitem(R, Title))#{<<"time">> => <<"N/a">>, <<"censored">> => 0, <<"lock">> => 0, <<"is_series">> => 1, <<"series">> => lists:seq(1, N),
                           <<"year">> => na(maps:get(<<"year">>, R)), <<"genres_str">> => na(maps:get(<<"genre">>, R)), <<"fav">> => 0, <<"has_files">> => 0,
                           <<"cmd">> => base64:encode(np_util:enc(#{<<"series_id">> => Sid, <<"season_num">> => S, <<"type">> => <<"series">>})), Ak => Av}
    end).

vitem(R, Name) ->
    #{<<"id">> => maps:get(<<"id">>, R), <<"owner">> => <<>>, <<"name">> => Name, <<"tmdb_id">> => null, <<"old_name">> => <<>>, <<"o_name">> => Name,
      <<"fname">> => <<>>, <<"description">> => na(maps:get(<<"plot">>, R)), <<"pic">> => <<>>, <<"cost">> => 0, <<"file">> => <<>>,
      <<"path">> => binary:replace(Name, <<" ">>, <<"_">>, [global]), <<"protocol">> => <<>>, <<"rtsp_url">> => <<>>, <<"volume_correction">> => 0,
      <<"category_id">> => str(maps:get(<<"category_id">>, R)), <<"genre_id">> => 0, <<"genre_id_1">> => 0, <<"genre_id_2">> => 0, <<"genre_id_3">> => 0,
      <<"genre_id_4">> => 0, <<"hd">> => 1, <<"cat_genre_id_1">> => str(maps:get(<<"category_id">>, R)), <<"cat_genre_id_2">> => 0, <<"cat_genre_id_3">> => 0,
      <<"cat_genre_id_4">> => 0, <<"director">> => <<"N/A">>, <<"actors">> => <<"N/A">>, <<"accessed">> => 1, <<"status">> => 1, <<"disable_for_hd_devices">> => 0,
      <<"added">> => <<>>, <<"count">> => 0, <<"count_first_0_5">> => 0, <<"count_second_0_5">> => 0, <<"vote_sound_good">> => 0, <<"vote_sound_bad">> => 0,
      <<"vote_video_good">> => 0, <<"vote_video_bad">> => 0, <<"rate">> => <<>>, <<"last_rate_update">> => <<>>, <<"last_played">> => <<>>, <<"for_sd_stb">> => 0,
      <<"rating_im">> => na(maps:get(<<"rating">>, R)), <<"rating_count_im">> => <<>>, <<"rating_last_update">> => <<"0000-00-00 00:00:00">>, <<"age">> => <<"12+">>,
      <<"high_quality">> => 0, <<"rating_kinopoisk">> => na(maps:get(<<"rating">>, R)), <<"comments">> => <<>>, <<"low_quality">> => 0, <<"year_end">> => 0,
      <<"autocomplete_provider">> => <<"im">>, <<"screenshots">> => <<>>, <<"is_movie">> => 1, <<"for_rent">> => 0,
      <<"screenshot_uri">> => str(np_logos:mark(maps:get(<<"poster">>, R))), <<"genres_str">> => <<"N/A">>}.

%% ---------- catch-up (timeshift) ----------
ts_url(Req, D, Ch, Start, Min) ->
    iolist_to_binary([base(Req), "/timeshift/", maps:get(<<"username">>, D), "/", maps:get(<<"password">>, D), "/", integer_to_binary(max(1, Min)), "/",
                      integer_to_binary(Start), "/", integer_to_binary(Ch), ".ts"]).

archive(<<"create_link">>, P, D, Req) ->
    Name = filename:rootname(filename:basename(maps:get(<<"cmd">>, P, <<>>))),
    case [np_util:int(X, 0) || X <- binary:split(Name, <<"_">>)] of
        [Start, Ch] when Start > 0, Ch > 0 ->
            case progs(Ch, D, "p.start_at = to_timestamp($4)", [Start], 1) of
                [#{<<"start">> := S, <<"stop">> := E}] ->
                    U = ts_url(Req, D, Ch, S, (E - S) div 60),
                    js(Req, #{<<"id">> => 0, <<"cmd">> => <<(player())/binary, U/binary>>, <<"storage_id">> => <<>>, <<"load">> => 0, <<"error">> => <<>>,
                              <<"download_cmd">> => U, <<"to_file">> => <<>>});
                _ -> js(Req, #{<<"id">> => 0, <<"cmd">> => <<>>, <<"error">> => <<"player_file_missing">>})
            end;
        _ -> js(Req, #{<<"id">> => 0, <<"cmd">> => <<>>, <<"error">> => <<"player_file_missing">>})
    end;
archive(<<"get_next_part_url">>, P, D, Req) ->
    case [np_util:int(X, 0) || X <- binary:split(maps:get(<<"id">>, P, <<>>), <<"_">>)] of
        [Ch, Start] when Ch > 0 ->
            case progs(Ch, D, "p.start_at > to_timestamp($4)", [Start], 1) of
                [#{<<"start">> := S, <<"stop">> := E, <<"title">> := T}] ->
                    js(Req, iolist_to_binary([player(), ts_url(Req, D, Ch, S, (E - S) div 60), "?&osd_title=", uri_string:quote(T),
                                              "&real_id=", integer_to_binary(Ch), "_", integer_to_binary(S)]));
                _ -> js(Req, false)
            end;
        _ -> js(Req, false)
    end;
archive(<<"get_link_for_channel">>, P, D, Req) ->
    Ch = np_util:int(maps:get(<<"ch_id">>, P, <<"0">>), 0),
    Now = erlang:system_time(second),
    Hour = Now - Now rem 3600,
    js(Req, #{<<"id">> => 0, <<"cmd">> => iolist_to_binary([player(), ts_url(Req, D, Ch, Hour, 60), " position:", integer_to_binary(Now - Hour),
                                                             " media_len:", integer_to_binary(Now rem 86400)]),
              <<"storage_id">> => <<>>, <<"load">> => 0, <<"error">> => <<>>});
archive(_, _P, _D, Req) -> js(Req, true).

%% ---------- TV guide ----------
epg(<<"get_week">>, _P, _D, Req) ->
    Today = erlang:system_time(second) div 86400,
    js(Req, [begin
                 {{Y, M, Dd}, _} = calendar:gregorian_seconds_to_datetime((Today + K) * 86400 + 62167219200),
                 Day = element(calendar:day_of_the_week(Y, M, Dd), {<<"Mon">>, <<"Tue">>, <<"Wed">>, <<"Thu">>, <<"Fri">>, <<"Sat">>, <<"Sun">>}),
                 Mon = element(M, {<<"January">>, <<"February">>, <<"March">>, <<"April">>, <<"May">>, <<"June">>, <<"July">>, <<"August">>,
                                   <<"September">>, <<"October">>, <<"November">>, <<"December">>}),
                 #{<<"f_human">> => iolist_to_binary([Day, " ", pad(Dd), " ", Mon]),
                   <<"f_mysql">> => iolist_to_binary([integer_to_binary(Y), "-", pad(M), "-", pad(Dd)]), <<"today">> => b(K =:= 0)}
             end || K <- lists:seq(-16, 9)]);
epg(<<"get_simple_data_table">>, P, D, Req) ->
    Ch = np_util:int(maps:get(<<"ch_id">>, P, <<"0">>), 0),
    Date = maps:get(<<"date">>, P, <<>>),
    Rows = progs(Ch, D, "(p.start_at AT TIME ZONE $3)::date = $4::date", [Date], 500),
    Now = erlang:system_time(second),
    Cur = length(lists:takewhile(fun(#{<<"stop">> := E}) -> E < Now end, Rows)) + 1,
    Items = 10,
    {Pg, Sel, CurPg} = case page(P) of
                           0 -> Pd = max(1, (min(Cur, length(Rows)) - 1) div Items + 1),
                                {Pd, min(Cur, length(Rows)) - (Pd - 1) * Items, Pd};
                           N -> {N, 0, 0}
                       end,
    js(Req, #{<<"cur_page">> => CurPg, <<"selected_item">> => max(0, Sel), <<"total_items">> => length(Rows), <<"max_page_items">> => Items,
              <<"data">> => [prog(Ch, R, true) || R <- lists:sublist(Rows, (Pg - 1) * Items + 1, Items)]});
epg(<<"get_all_program_for_ch">>, P, D, Req) ->
    Ch = np_util:int(maps:get(<<"ch_id">>, P, <<"0">>), 0),
    js(Req, [#{<<"start_timestamp">> => S, <<"stop_timestamp">> => E, <<"name">> => T}
             || #{<<"start">> := S, <<"stop">> := E, <<"title">> := T} <- progs(Ch, D, "p.start_at >= date_trunc('day', now())", [], 500)]);
epg(_, _P, _D, Req) -> js(Req, []).

pad(N) when N < 10 -> <<"0", (integer_to_binary(N))/binary>>;
pad(N) -> integer_to_binary(N).
