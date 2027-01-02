-module(np_http).
-export([init/2]).

init(Req0, St) ->
    Path = merge_slashes(cowboy_req:path(Req0)),
    Req = try case app_off(Path) of
                  true -> cowboy_req:reply(503, #{<<"content-type">> => <<"text/plain; charset=utf-8">>}, np_auth:maint_msg(), Req0);
                  false -> route(Path, Req0)
              end
          catch Cl:Er:Stk ->
              logger:error("http ~s ~p:~p ~p", [Path, Cl, Er, Stk]),
              np_util:err(Req0, 500, <<"internal_error">>)
          end,
    {ok, Req, St}.

%% like nginx (merge_slashes on, XUI): an app given "http://host/" asks for //player_api.php
merge_slashes(P) ->
    case binary:match(P, <<"//">>) of
        nomatch -> P;
        _ -> merge_slashes(binary:replace(P, <<"//">>, <<"/">>, [global]))
    end.

%% Settings > General > Maintenance > "Apps too": player API, playlists, guide, Enigma2 and MAG portal answer the message
-define(APPS, [<<"/player_api.php">>, <<"/panel_api.php">>, <<"/get.php">>, <<"/xmltv.php">>, <<"/enigma2.php">>, <<"/enigma2">>, <<"/xplugin.php">>,
               <<"/xplugin">>, <<"/portal.php">>, <<"/c/portal.php">>, <<"/server/load.php">>, <<"/stalker_portal/server/load.php">>,
               <<"/stalker_portal/c/portal.php">>]).
app_off(Path) -> (lists:member(Path, ?APPS) orelse xc_path(Path) =/= none orelse portal_api(Path)) andalso np_util:sb(<<"maintenance_apps">>) andalso np_auth:maint_on().

%% the MAG portal of an access code (/<code>/portal.php)
portal_api(P) -> lists:any(fun(S) -> binary:longest_common_suffix([P, S]) =:= byte_size(S) end, [<<"/portal.php">>, <<"/server/load.php">>]).

%% XC VM / XUI addresses with the account in the path
xc_path(<<"/playlist/", _/binary>>) -> playlist;
xc_path(<<"/player_api/", _/binary>>) -> player_api;
xc_path(<<"/epg/", _/binary>>) -> epg;
xc_path(_) -> none.

%% XAccel Engine API v1 (/api/v1/streams/...): the XAccel-compatible API, never the panel's own API
route(<<"/api/v1/", _/binary>>, Req) -> np_xaapi:handle(Req);
route(<<"/api/", R/binary>> = P, Req) ->
    case np_o11api:is_route(R) of
        true -> np_o11api:handle(Req);
        false ->
            case lists:member(hd(binary:split(R, <<"/">>)), [<<"auth">>, <<"admin">>, <<"reseller">>]) andalso not np_cluster:panel_port_ok(Req) of
                true -> np_util:err(Req, 404, <<"Not found">>);
                false -> np_api:handle(cowboy_req:method(Req), split(P), Req)
            end
    end;
route(<<"/internal/", _/binary>> = P, Req) -> np_internal:handle(split(P), Req);
route(<<"/player_api.php">>, Req) -> np_xtream:player_api(Req);
route(<<"/panel_api.php">>, Req) -> np_xtream:player_api(Req);
route(<<"/get.php">>, Req) -> np_xtream:m3u(Req);
route(<<"/xmltv.php">>, Req) -> np_xtream:xmltv(Req);
route(<<"/playlist/", _/binary>> = P, Req) -> np_xtream:path(xc_path(P), Req);
route(<<"/player_api/", _/binary>> = P, Req) -> np_xtream:path(xc_path(P), Req);
route(<<"/epg/", _/binary>> = P, Req) -> np_xtream:path(xc_path(P), Req);
route(<<"/images/", Rest/binary>>, Req) -> np_logos:local(Rest, Req);
route(<<"/enigma2.php">>, Req) -> np_enigma2:menu(Req);
route(<<"/enigma2">>, Req) -> np_enigma2:menu(Req);
route(<<"/xplugin.php">>, Req) -> np_enigma2:xplugin(Req);
route(<<"/xplugin">>, Req) -> np_enigma2:xplugin(Req);
route(<<"/portal.php">>, Req) -> np_mag:portal(Req);
route(<<"/c/portal.php">>, Req) -> np_mag:portal(Req);
%% the portal's page; without the trailing slash the box is sent to it (its files are loaded relative to it)
route(P = <<"/c", _/binary>>, Req) when P =:= <<"/c">>; P =:= <<"/c/">> -> np_mag:site(<<"c">>, [], P, Req);
route(P = <<"/stalker_portal/c", _/binary>>, Req) when P =:= <<"/stalker_portal/c">>; P =:= <<"/stalker_portal/c/">> ->
    np_mag:site(<<"stalker_portal/c">>, [], P, Req);
route(<<"/server/load.php">>, Req) -> np_mag:portal(Req);
route(<<"/stalker_portal/server/load.php">>, Req) -> np_mag:portal(Req);
route(<<"/stalker_portal/c/portal.php">>, Req) -> np_mag:portal(Req);
%% XC VM-compatible APIs, same addresses: trial API, line API, XAccel-compatible stream API
route(P, Req) when P =:= <<"/trial_api">>; P =:= <<"/trial_api.php">> -> np_xcapi:trial(Req);
route(P, Req) when P =:= <<"/line_api">>; P =:= <<"/line_api.php">> -> np_xcapi:line(Req);
route(<<"/xaapi/", _/binary>>, Req) -> np_xaapi:handle(Req);
route(<<"/modules/", Rest/binary>>, Req) -> np_modules:static(Rest, Req);
%% the one-line install command of a new load balancer / proxy calls back here (token, see np_cluster:join_new/1)
route(<<"/lb-join/", Tok/binary>>, Req) -> np_cluster:join_http(Tok, Req);
%% no public module address: modules are reached only through the panel
route(<<"/mod/", _/binary>>, Req) -> cowboy_req:reply(404, #{<<"content-type">> => <<"text/plain">>}, <<"404 Not Found">>, Req);
route(<<"/favicon.svg">>, Req) -> file(Req, "favicon.svg", <<"image/svg+xml">>);
%% logos and posters saved on this server (np_logos), like XC VM / XUI /images/
route(<<"/images/", Rest/binary>>, Req) -> np_logos:local(Rest, Req);
route(P, Req) ->
    case np_apicodes:route(P, Req) of
        skip -> panel(P, Req);
        R -> R
    end.

%% an access code of type "MAG portal" (like XC VM): the MAG portal at http://host:port/<code>/, on every port
panel(P, Req) ->
    case split(P) of
        [Code | Rest] ->
            case np_access:mag(Code, Req) of
                {ok, true} -> np_mag:site(Code, Rest, P, Req);
                {ok, false} -> not_found(Req);
                no -> panel1(P, Req)
            end;
        [] -> panel1(P, Req)
    end.

%% the panel's page: not on the main server's viewer-only ports (Edit server > Panel ports)
panel1(P, Req) ->
    case {np_cluster:panel_port_ok(Req), np_access:enforced()} of
        {false, _} -> not_found(Req);
        {true, false} -> index(Req, <<>>);
        {true, true} ->
            %% like XC_VM: without a valid access code the panel does not exist
            case split(P) of
                [Code | _] ->
                    case np_access:find(Code) of
                        undefined -> not_found(Req);
                        _ -> index(Req, Code)
                    end;
                [] -> not_found(Req)
            end
    end.

not_found(Req) -> cowboy_req:reply(404, #{<<"content-type">> => <<"text/plain">>}, <<"404 Not Found">>, Req).

%% the SPA learns its base path (and the code sent at login) from the tag added by np_core:stamp/2, which also
%% keeps "Powered by NexPanel" on the page. np_core is the native closed core: the panel serves no page without it.
index(Req, Code) ->
    case file:read_file(filename:join(np_util:env("NP_WEB_DIR"), "index.html")) of
        {ok, B} ->
            Html = np_core:stamp(B, Code),
            %% the closed core checks its own notice is present (fail-open); if it was stripped, lock the UI
            %% reversibly (no data touched, streaming untouched) — restoring the notice unlocks on the next load
            Body = case np_core:branding_ok(Html) of true -> Html; false -> np_core:locked_page() end,
            cowboy_req:reply(200, #{<<"content-type">> => <<"text/html; charset=utf-8">>, <<"cache-control">> => <<"no-store">>},
                             Body, Req);
        _ -> not_found(Req)
    end.

file(Req, Name, Ct) ->
    case file:read_file(filename:join(np_util:env("NP_WEB_DIR"), Name)) of
        {ok, B} -> cowboy_req:reply(200, #{<<"content-type">> => Ct}, B, Req);
        _ -> cowboy_req:reply(404, #{}, <<"not found">>, Req)
    end.

split(P) -> [S || S <- binary:split(P, <<"/">>, [global]), S =/= <<>>].
