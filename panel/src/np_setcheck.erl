-module(np_setcheck).
-export([check/3]).

%% Settings > Save: only known settings, each with the type it already has, numbers in range, valid choices, addresses,
%% country codes, IP lists and dates; the admin's own IP must stay in "Allowed admin IPs".
-define(RANGES, #{
    <<"archive_stop_disk_pct">> => {0, 100}, <<"auth_flood_limit">> => {0, 1000}, <<"auth_flood_seconds">> => {1, 86400},
    <<"ban_minutes">> => {1, 525600}, <<"bruteforce_frequency">> => {10, 86400}, <<"bruteforce_mac_attempts">> => {0, 1000},
    <<"bruteforce_username_attempts">> => {0, 1000}, <<"cache_ttl_s">> => {0, 86400}, <<"client_prebuffer_s">> => {0, 60},
    <<"disallow_2nd_ip_max">> => {0, 1000}, <<"down_retry_s">> => {0, 86400}, <<"edge_port">> => {1, 65535},
    <<"epg_update_hour">> => {0, 23}, <<"expiring_video_days">> => {0, 60}, <<"flood_limit">> => {0, 100000},
    <<"flood_seconds">> => {1, 3600}, <<"hls_list_size">> => {2, 60}, <<"hls_segment_s">> => {1, 30}, <<"https_port">> => {1, 65535},
    <<"idle_timeout_s">> => {0, 86400}, <<"keep_activity_days">> => {1, 3650}, <<"keep_connections_days">> => {1, 3650}, <<"keep_client_logs_days">> => {0, 3650},
    <<"keep_stream_logs_days">> => {1, 3650}, <<"login_flood">> => {0, 1000}, <<"max_simultaneous_downloads">> => {0, 100},
    <<"max_vod_conns">> => {0, 100}, <<"new_line_max_connections">> => {1, 1000}, <<"on_demand_wait_s">> => {1, 120},
    <<"playback_limit">> => {0, 72}, <<"primary_check_s">> => {0, 86400}, <<"reconnect_attempts">> => {0, 100},
    <<"reconnect_delay_s">> => {0, 300}, <<"refund_days">> => {0, 3650}, <<"reminders_hour">> => {0, 23},
    <<"resale_extra_ips">> => {0, 100}, <<"resale_max_countries">> => {1, 50}, <<"resale_window_min">> => {1, 10080},
    <<"restreamer_prebuffer_s">> => {0, 120}, <<"stall_timeout_s">> => {3, 600}, <<"dash_buffer_s">> => {6, 120}, <<"user_auto_kick_hours">> => {0, 720},
    <<"watch_max_items">> => {0, 1000000}, <<"backup_hour">> => {0, 23}, <<"backup_per_day">> => {1, 24}, <<"backup_keep_days">> => {1, 365},
    <<"lb_offline_after_s">> => {10, 300}, <<"lb_heartbeat_s">> => {1, 10}, <<"lb_orphan_conn_ttl_s">> => {30, 3600},
    <<"lb_partition_tolerance_h">> => {0, 720}, <<"restart_warn">> => {1, 100000},
    <<"online_colour_hours">> => {1, 48}, <<"online_yellow">> => {1, 100000}, <<"online_orange">> => {1, 100000},
    <<"stream_mem_limit_mb">> => {0, 1048576}, <<"logo_max_cores">> => {1, 16}, <<"logo_max_height">> => {144, 1080},
    <<"logo_cpu_stop_pct">> => {10, 100}}).

-define(CHOICES, #{<<"split_by">> => [<<"conn">>, <<"maxclients">>, <<"guar_band">>, <<"band">>], <<"mag_container">> => [<<"ts">>, <<"m3u8">>],
                   <<"ministra_theme">> => [<<"default">>, <<"emerald">>, <<"cappuccino">>, <<"digital">>, <<"ocean_blue">>],
                   <<"api_container">> => [<<"ts">>, <<"m3u8">>], <<"channel_order">> => [<<"manual">>, <<"bouquet">>],
                   <<"tv_channel_default_aspect">> => [<<"fit">>, <<"big">>, <<"opt">>, <<"exp">>, <<"cmb">>],
                   <<"lb_offline_admission">> => [<<"local">>, <<"allow">>, <<"deny">>], <<"restart_window">> => [<<"1h">>, <<"24h">>, <<"7d">>],
                   <<"latency_profile">> => [<<"custom">>, <<"stability">>, <<"balanced">>, <<"low">>, <<"auto">>],
                   <<"dash_buffer_health">> => [<<"observe">>, <<"on">>, <<"off">>]}).

-define(URLS, [<<"reminders_webhook">>, <<"test_download_url">>]).
-define(IP_LISTS, [<<"allowed_ips_admin">>, <<"flood_ips_exclude">>, <<"trusted_proxies">>]).
-define(NULLABLE, [<<"maintenance_until">>]).

check(B, Old, Ip) when is_map(B) ->
    try
        maps:foreach(fun(K, V) -> one(K, V, Old) end, B),
        admin_ip(maps:get(<<"allowed_ips_admin">>, B, undefined), Ip),
        ports(maps:merge(Old, B)),
        beats(maps:merge(Old, B)),
        ok
    catch throw:{bad, K, Why} -> {error, K, iolist_to_binary(Why)}
    end;
check(_, _, _) -> {error, null, <<"Send the settings as an object">>}.

bad(K, What) -> throw({bad, K, What}).

one(K, V, Old) ->
    case maps:find(K, Old) of
        error -> throw({bad, null, <<"Unknown setting: ", K/binary>>});
        {ok, Cur} -> typed(K, V, Cur), value(K, V)
    end.

typed(K, null, _) ->
    lists:member(K, ?NULLABLE) orelse bad(K, "needs a value");
typed(K, V, Cur) ->
    Same = (is_boolean(Cur) andalso is_boolean(V)) orelse
           (is_number(Cur) andalso is_number(V)) orelse
           (is_binary(Cur) andalso is_binary(V)) orelse
           (is_map(Cur) andalso is_map(V)) orelse
           (is_list(Cur) andalso is_list(V)) orelse
           (Cur =:= null andalso (is_binary(V) orelse V =:= null)),
    Same orelse bad(K, case Cur of
                           C when is_boolean(C) -> "must be on or off";
                           C when is_number(C) -> "needs a number";
                           C when is_binary(C) -> "needs text";
                           _ -> "has a wrong value"
                       end).

%% Status videos: per status, the card shown instead of the video
value(<<"status_cards">> = K, Cards) ->
    maps:foreach(fun(S, V) ->
        lists:member(S, [<<"offline">>, <<"banned">>, <<"expired">>, <<"expiring">>, <<"connections">>]) orelse bad(K, ["unknown status ", S]),
        is_map(V) orelse bad(K, [S, ": has a wrong value"]),
        is_boolean(maps:get(<<"on">>, V, false)) orelse bad(K, [S, ": on must be on or off"]),
        [is_binary(T) andalso string:length(T) =< Max orelse bad(K, [S, ": ", Why])
         || {F, Max, Why} <- [{<<"title">>, 120, "title: 120 characters at most"}, {<<"body">>, 600, "message: 600 characters at most"}], T <- [maps:get(F, V, <<>>)]],
        lists:member(maps:get(<<"style">>, V, <<"alert">>), [<<"night">>, <<"alert">>, <<"light">>]) orelse bad(K, [S, ": has an unknown style"])
    end, Cards);
value(K, V) when is_number(V) ->
    case maps:find(K, ?RANGES) of
        {ok, {Lo, Hi}} ->
            (V == trunc(V)) orelse bad(K, "needs a whole number"),
            (V >= Lo andalso V =< Hi) orelse bad(K, io_lib:format("must be between ~b and ~b", [Lo, Hi]));
        error -> V >= 0 orelse bad(K, "cannot be negative")
    end;
value(K, V) when is_binary(V) ->
    case maps:find(K, ?CHOICES) of
        {ok, L} -> lists:member(V, L) orelse bad(K, "has an unknown choice");
        error -> text(K, string:trim(V))
    end;
value(_, _) -> ok.

text(_, <<>>) -> ok;
text(K, V) ->
    case K of
        <<"logo_dirs">> ->
            lists:all(fun(<<"/", _/binary>> = D) -> string:trim(D, trailing, "/") =/= <<>> andalso binary:match(D, [<<"..">>, <<"\\">>]) =:= nomatch;
                         (_) -> false
                      end, [D || P <- re:split(V, "[\\n,]", [{return, binary}]), D <- [string:trim(P)], D =/= <<>>])
                orelse bad(K, "needs full folder paths, one per line (e.g. /home/logos), not the whole disk");
        <<"reminders_webhook">> ->
            url(V) orelse bad(K, "must be an address starting with http:// or https://"),
            case np_util:safe_url(V) of ok -> true; {error, Why} -> bad(K, binary_to_list(Why)) end;
        <<"test_download_url">> ->
            url(V) orelse bad(K, "must be an address starting with http:// or https://");
        <<"allow_countries">> ->
            lists:all(fun(C) -> byte_size(C) =:= 2 andalso lists:all(fun(X) -> (X >= $A andalso X =< $Z) orelse (X >= $a andalso X =< $z) end, binary_to_list(C)) end, words(V))
                orelse bad(K, "needs 2-letter country codes separated by commas (e.g. CA, US, FR)");
        _ when K =:= <<"allowed_stb_types">>; K =:= <<"allowed_stb_types_for_local_recording">> ->
            lists:all(fun(C) -> lists:all(fun(X) -> (X >= $A andalso X =< $Z) orelse (X >= $a andalso X =< $z) orelse (X >= $0 andalso X =< $9) orelse X =:= $- end, binary_to_list(C)) end, words(V))
                orelse bad(K, "needs box models separated by commas (e.g. MAG250, MAG322)");
        <<"reminders_days">> ->
            lists:all(fun(C) -> case string:to_integer(C) of {N, <<>>} -> N >= 1 andalso N =< 365; _ -> false end end, words(V))
                orelse bad(K, "needs days between 1 and 365 separated by commas (e.g. 7, 3, 1)");
        <<"maintenance_until">> ->
            (try calendar:rfc3339_to_system_time(binary_to_list(V)), true catch _:_ -> false end) orelse bad(K, "needs a date and time");
        <<"real_ip_header">> ->
            (V =:= <<"auto">> orelse re:run(V, "^[A-Za-z][A-Za-z0-9-]{0,63}$") =/= nomatch) orelse bad(K, "needs a header name (e.g. X-Forwarded-For) or auto");
        <<"trusted_proxies">> ->
            [X || X <- words(V), not ip_ok(X)] =:= [] orelse bad(K, ["has an invalid IP or CIDR: ", hd([X || X <- words(V), not ip_ok(X)])]),
            [X || X <- words(V), lists:last(binary:split(X, <<"/">>)) =:= <<"0">>] =:= []
                orelse bad(K, "cannot trust every address (/0): any viewer could choose its own IP");
        <<"detect_restream_ports">> ->
            lists:all(fun(C) -> case string:to_integer(C) of {N, <<>>} -> N >= 1 andalso N =< 65535; _ -> false end end, words(V))
                orelse bad(K, "needs ports separated by commas (e.g. 80, 8080, 25461)");
        _ ->
            case lists:member(K, ?IP_LISTS) of
                true -> [X || X <- words(V), not ip_ok(X)] =:= [] orelse bad(K, ["has an invalid IP or CIDR: ", hd([X || X <- words(V), not ip_ok(X)])]);
                false -> ok
            end
    end.

words(V) -> binary:split(V, [<<",">>, <<" ">>, <<";">>, <<"\n">>, <<"\r">>, <<"\t">>], [global, trim_all]).

url(V) ->
    case uri_string:parse(V) of
        #{scheme := S, host := H} when (S =:= <<"http">> orelse S =:= <<"https">>), H =/= <<>> -> true;
        _ -> false
    end.

ip_ok(X) ->
    {A, Bits} = case binary:split(X, <<"/">>) of [Ad, B] -> {Ad, B}; [Ad] -> {Ad, none} end,
    case inet:parse_strict_address(binary_to_list(A)) of
        {ok, T} ->
            Max = case tuple_size(T) of 4 -> 32; _ -> 128 end,
            Bits =:= none orelse case string:to_integer(Bits) of {N, <<>>} -> N >= 0 andalso N =< Max; _ -> false end;
        _ -> false
    end.

%% saving a list without your own IP would lock you out of the panel at once
admin_ip(L, Ip) when is_binary(L) ->
    case string:trim(L) of
        <<>> -> ok;
        T -> np_util:ip_in(Ip, T) orelse bad(<<"allowed_ips_admin">>, [<<"must include your own IP (">>, Ip, <<") or you would be locked out">>])
    end;
admin_ip(_, _) -> ok.

%% a server is offline / its viewers forgotten only after several missed heartbeats
beats(M) ->
    Hb = maps:get(<<"lb_heartbeat_s">>, M, 10),
    maps:get(<<"lb_offline_after_s">>, M, 30) >= 2 * Hb orelse
        bad(<<"lb_offline_after_s">>, io_lib:format("must be at least 2 heartbeats (~b s)", [2 * Hb])),
    maps:get(<<"lb_orphan_conn_ttl_s">>, M, 45) >= 3 * Hb orelse
        bad(<<"lb_orphan_conn_ttl_s">>, io_lib:format("must be at least 3 heartbeats (~b s)", [3 * Hb])).

ports(M) ->
    case {maps:get(<<"edge_port">>, M, 0), maps:get(<<"https_port">>, M, 1)} of
        {P, P} -> bad(<<"https_port">>, "must be different from the edge port");
        _ -> ok
    end.
