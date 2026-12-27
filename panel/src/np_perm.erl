-module(np_perm).
-export([has/2, admin_allowed/2, admin_keys/0, reseller_keys/0, valid_keys/2]).

%% permissions like XC_VM member groups: admin groups get pages, reseller groups get actions ("*" = everything)
-define(ADMIN_KEYS, [<<"dashboard">>, <<"connections">>, <<"streams">>, <<"movies">>, <<"series">>, <<"categories">>, <<"bouquets">>, <<"epg">>,
                     <<"watch_folders">>, <<"providers">>, <<"lines">>, <<"resellers">>, <<"packages">>, <<"groups">>, <<"admins">>,
                     <<"access_codes">>, <<"servers">>, <<"proxies">>, <<"logs">>, <<"settings">>, <<"recordings">>, <<"import">>, <<"backups">>,
                     <<"tickets">>, <<"blocks">>, <<"alerts">>, <<"devices">>, <<"updates">>, <<"quick_tools">>, <<"mass_edit">>, <<"cards">>, <<"telegram">>, <<"security">>, <<"modules">>, <<"api">>]).
-define(RESELLER_KEYS, [<<"create_subresellers">>, <<"delete_lines">>, <<"view_connections">>, <<"view_content">>, <<"change_usernames">>,
                        <<"change_passwords">>, <<"line_restrictions">>, <<"edit_bouquets">>, <<"view_history">>, <<"anti_block">>]).

admin_keys() -> ?ADMIN_KEYS.
reseller_keys() -> ?RESELLER_KEYS.

valid_keys(true, L) -> [K || K <- L, K =:= <<"*">> orelse lists:member(K, ?ADMIN_KEYS)];
valid_keys(false, L) -> [K || K <- L, lists:member(K, ?RESELLER_KEYS)].

has(U, Key) ->
    P = case maps:get(<<"permissions">>, U, []) of L when is_list(L) -> L; _ -> [] end,
    lists:member(<<"*">>, P) orelse lists:member(Key, P).

%% admin API path -> pages that may use it
admin_allowed(U, Path) ->
    case need(Path) of
        any -> true;
        Keys -> lists:any(fun(K) -> has(U, K) end, Keys)
    end.

need([<<"lookups">>]) -> any;
need([<<"dashboard">>]) -> [<<"dashboard">>];
need([<<"stream_status">>]) -> [<<"streams">>, <<"dashboard">>];
need([<<"epg">> | _]) -> [<<"epg">>, <<"streams">>, <<"recordings">>];
need([<<"probe">>]) -> [<<"streams">>];
need([<<"source_tests">> | _]) -> [<<"streams">>];
need([<<"preview">>]) -> [<<"streams">>, <<"movies">>, <<"series">>];
need([<<"tracks">>]) -> [<<"streams">>];
need([<<"epg_sources">> | _]) -> [<<"epg">>];
need([<<"categories">> | _]) -> [<<"categories">>, <<"epg">>];
need([<<"episodes">> | _]) -> [<<"series">>];
need([<<"tmdb">> | _]) -> [<<"movies">>, <<"series">>, <<"watch_folders">>];
need([<<"vod_m3u">> | _]) -> [<<"movies">>, <<"series">>];
need([<<"list_import">> | _]) -> [<<"streams">>, <<"movies">>, <<"series">>];
need([<<"vod_container">> | _]) -> [<<"movies">>, <<"series">>];
need([<<"vod_audio">> | _]) -> [<<"movies">>, <<"series">>];
need([<<"vod_viewers">>]) -> [<<"movies">>, <<"series">>];
need([<<"vod_files">> | _]) -> [<<"movies">>, <<"series">>, <<"watch_folders">>];
need([<<"vod_browse">> | _]) -> [<<"movies">>, <<"series">>, <<"watch_folders">>, <<"streams">>];
need([<<"playlist_folder">> | _]) -> [<<"streams">>];
need([<<"vod_exists">> | _]) -> [<<"movies">>, <<"series">>];
need([<<"vod_folder_import">> | _]) -> [<<"movies">>, <<"series">>];
need([<<"vod_folder_preview">> | _]) -> [<<"movies">>, <<"series">>];
need([<<"vod_provider">> | _]) -> [<<"movies">>, <<"series">>];
need([<<"stream_provider">> | _]) -> [<<"streams">>];
need([<<"genre_map">> | _]) -> [<<"watch_folders">>];
need([<<"watch_logs">> | _]) -> [<<"watch_folders">>];
need([<<"content">> | _]) -> [<<"bouquets">>, <<"streams">>, <<"recordings">>];
need([<<"cache">> | _]) -> [<<"settings">>];
need([<<"bans">> | _]) -> [<<"settings">>, <<"security">>];
need([<<"videos">> | _]) -> [<<"settings">>];
%% the check of a reseller's own domain (Resellers > Edit); the server domains are under servers/:id/domains
need([<<"domains">>, <<"check">>]) -> [<<"servers">>, <<"resellers">>];
need([<<"domains">> | _]) -> [<<"servers">>];
need([<<"update">> | _]) -> [<<"updates">>];
need([<<"quick_tools">> | _]) -> [<<"quick_tools">>];
need([R | _]) when R =:= <<"proxy_regions">>; R =:= <<"proxy_relays">>; R =:= <<"anti_block_status">> -> [<<"proxies">>, <<"servers">>];
need([<<"proxy_groups">> | _]) -> [<<"proxies">>];
need([<<"mass">> | _]) -> [<<"mass_edit">>];
%% API page: keys and addresses of the Trial / Line and XAccel APIs
need([<<"api_keys">> | _]) -> [<<"api">>];
need([<<"api_codes">> | _]) -> [<<"api">>];
%% modules: their pages for the Modules permission; installing, updating, turning on, settings, logs, Go back and uninstall
%% only for full administrators ("*"), since a module gets the whole database and runs a program on the server
need([<<"modules">>]) -> [<<"modules">>];
%% the modules' panel scripts (their frame / Status cell): every admin, the panel looks the same for all
need([<<"modules">>, <<"panel_ui">>]) -> any;
need([<<"modules">>, <<"menu">>]) -> [<<"modules">>];
need([<<"modules">>, <<"market">>]) -> [<<"modules">>];
need([<<"modules">>, <<"ui">>]) -> [<<"modules">>];
need([<<"modules">>, _, <<"frame">>]) -> [<<"modules">>];
need([<<"modules">>, _, <<"api">> | _]) -> [<<"modules">>];
need([<<"modules">> | _]) -> [<<"*">>];
need([<<"plex">> | _]) -> [<<"watch_folders">>];
%% a backup holds every password and key, and a restore replaces the whole database: full admins only
need([<<"backups">>, _, A]) when A =:= <<"download">>; A =:= <<"restore">> -> [<<"*">>];
need([<<"backups">>, <<"upload">> | _]) -> [<<"*">>];
need([<<"admins">>, _, <<"2fa_reset">>]) -> [<<"*">>];
need([<<"transcode_logos">> | _]) -> [<<"streams">>];
need([R | _]) -> [R];
need(_) -> [].
