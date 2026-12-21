-module(np_internal).
-export([handle/2, engine_node/1, engine_keys/0, engine_settings/0]).

-define(ENGINE_KEYS, [<<"idle_timeout_s">>, <<"reconnect_delay_s">>, <<"reconnect_attempts">>, <<"stall_timeout_s">>, <<"default_user_agent">>, <<"dash_buffer_s">>,
                      <<"hls_segment_s">>, <<"hls_list_size">>, <<"on_demand_wait_s">>, <<"client_prebuffer_s">>, <<"priority_backup">>,
                      <<"user_auto_kick_hours">>, <<"cloudflare">>, <<"trusted_proxies">>, <<"real_ip_header">>, <<"flood_limit">>, <<"flood_seconds">>, <<"flood_ips_exclude">>,
                      <<"timezone">>, <<"archive_stop_disk_pct">>, <<"down_retry_s">>, <<"fast_reconnect">>, <<"primary_check_s">>, <<"backup_stay_watched">>, <<"dash_hedge_clearkey">>,
                      %% NexStream phase 2: latency profile, buffer health, memory manager
                      <<"latency_profile">>, <<"dash_buffer_health">>, <<"stream_mem_limit_mb">>, <<"mem_adaptive">>, <<"dash_proxy_switch">>, <<"dash_proxy_failover">>,
                      %% used by the load balancers' local authorization
                      <<"case_sensitive_line">>, <<"disallow_empty_user_agents">>, <<"disable_ts">>, <<"disable_hls">>, <<"disallow_2nd_ip_con">>,
                      <<"auth_flood_limit">>, <<"auth_flood_seconds">>, <<"ban_minutes">>,
                      %% security center (attack blocking on every server)
                      <<"waf_enabled">>, <<"waf_mode">>, <<"waf_ban_minutes">>, <<"waf_sqli">>, <<"waf_xss">>, <<"waf_traversal">>, <<"waf_cmd">>,
                      <<"waf_scanners">>, <<"waf_probes">>, <<"waf_404_limit">>, <<"waf_denied_limit">>, <<"waf_perm_attacks">>, <<"waf_perm_logins">>,
                      <<"waf_ssh">>, <<"ssh_bf_users">>, <<"ssh_bf_fails">>, <<"ssh_bf_fast">>, <<"ssh_bf_window">>, <<"ssh_perm_tries">>,
                      <<"status_videos">>, <<"status_video_ver">>, <<"status_cards">>, <<"service_name">>,
                      %% restreamer lines
                      <<"restreamer_multi_ip">>, <<"restreamer_no_flood">>, <<"restreamer_no_kick">>, <<"restreamer_own_prebuffer">>,
                      <<"restreamer_prebuffer_s">>, <<"disable_ts_allow_restream">>, <<"disable_hls_allow_restream">>,
                      <<"expiring_video_days">>, <<"max_vod_conns">>, <<"renewal_card_ver">>,
                      %% 1.2.97: one IP per line by subnet / up to N connections, ISP lock switch, allowed countries, hosting / VPN blocking
                      <<"ip_subnet_match">>, <<"disallow_2nd_ip_max">>, <<"enable_isp_lock">>, <<"allow_countries">>, <<"county_override_1st">>,
                      <<"block_streaming_servers">>, <<"block_proxies">>,
                      %% 1.2.100: Settings > Load balancing (XC VM cluster settings)
                      <<"lb_heartbeat_s">>, <<"lb_offline_admission">>, <<"lb_partition_tolerance_h">>,
                      %% 1.2.163: logo on the picture, CPU guards
                      <<"logo_max_cores">>, <<"logo_max_height">>, <<"logo_cpu_stop_pct">>,
                      %% 1.6.4: Logs > Client logs (0: the servers send no refused attempts)
                      <<"keep_client_logs_days">>,
                      %% 1.6.5: the apps (user agent) getting every quality of the channels giving apps every quality
                      <<"abr_apps">>,
                      %% 1.6.25: HLS sources read at the pace they play, like XC VM's read native for HLS
                      <<"hls_read_native">>]).

engine_keys() -> ?ENGINE_KEYS.

%% + the servers whose SSL is turned off: their engine sends HTTPS requests to its HTTP address (like XC VM)
engine_settings() ->
    (maps:with(?ENGINE_KEYS, np_db:settings()))#{<<"ssl_off_nodes">> =>
        [I || #{<<"id">> := I, <<"role">> := R, <<"ssl_enabled">> := E} <- np_cluster:servers(), R =/= <<"proxy">>, E =/= true],
                                                         <<"link_pins">> => np_link:pins(), <<"waf_trusted">> => np_security:trusted(),
                                                         <<"waf_soft">> => np_security:admin_ips(), <<"renewal_card_ver">> => np_rcards:vers(),
                                                         <<"proxy_names">> => proxy_names(),
                                                         %% engines before 1.6.3 (load balancers not updated yet): their Too many connections card
                                                         <<"conn_card">> => case np_db:setting(<<"status_cards">>) of #{<<"connections">> := C} -> C; _ -> #{} end}.

%% the proxies' names for the outage lines of the channels' logs, by a hash of their address (no address or password sent)
proxy_names() ->
    {ok, J} = np_db:json("SELECT coalesce(jsonb_object_agg(left(encode(sha256(convert_to(url, 'UTF8')), 'hex'), 16), name), '{}') FROM source_proxies", []),
    json:decode(J).

%% API for the streaming engines: the local one (node 1) and the load balancers (own key + registered IP)
handle(Path, Req) ->
    case engine_node(Req) of
        undefined -> np_util:err(Req, 403, <<"forbidden">>);
        N ->
            %% a proxy server only reads the settings and reports its load
            case lists:member(Path, [[<<"internal">>, <<"settings">>], [<<"internal">>, <<"heartbeat">>], [<<"internal">>, <<"security">>]]) orelse np_cluster:role(N) =/= <<"proxy">> of
                true -> route(Path, Req, N);
                false -> np_util:err(Req, 403, <<"forbidden">>)
            end
    end.

engine_node(Req) ->
    {Peer, _} = cowboy_req:peer(Req),
    Key = cowboy_req:header(<<"x-np-key">>, Req),
    IsLocal = np_core:key_equals(Key),
    case {Peer, cowboy_req:header(<<"x-real-ip">>, Req)} of
        {{127, 0, 0, 1}, undefined} when IsLocal -> 1;
        {{127, 0, 0, 1}, Ip} when is_binary(Ip), is_binary(Key), byte_size(Key) >= 20 ->
            %% a load balancer with the encrypted link: only through it (its certificate, given by the local engine)
            case np_cluster:node_by_key(Key, Ip) of
                undefined -> undefined;
                N ->
                    case np_link:allowed(N, cowboy_req:header(<<"x-np-link-fp">>, Req)) of
                        true -> N;
                        false -> logger:warning("engine ~p refused: not over its encrypted link (from ~s)", [N, Ip]), undefined
                    end
            end;
        _ -> undefined
    end.

route([<<"internal">>, <<"authorize">>], Req, Node) ->
    {B, R} = np_util:body(Req),
    case np_lines:authorize(B#{<<"node">> => Node}) of
        {ok, M} -> np_util:ok(R, M);
        {error, Code, Msg} -> np_util:err(R, Code, Msg);
        {error, Code, Msg, X} -> np_util:reply(R, Code, np_util:enc(X#{<<"error">> => Msg}))
    end;
route([<<"internal">>, <<"client_logs">>], Req, Node) ->
    {B, R} = np_util:body(Req),
    Evs = maps:get(<<"events">>, B, []),
    spawn(fun() -> np_clientlog:batch(Evs, Node) end),
    np_util:ok(R, #{ok => true});
route([<<"internal">>, <<"login_ok">>], Req, _Node) ->
    {B, R} = np_util:body(Req),
    np_util:ok(R, #{ok => np_lines:login_ok(B)});
route([<<"internal">>, <<"heartbeat">>], Req, Node) ->
    {B, R} = np_util:body(Req),
    Node =/= 1 andalso np_lbwatch:link_up(Node),
    np_util:ok(R, np_lines:heartbeat(B, Node));
route([<<"internal">>, <<"stream">>, Id], Req, Node) ->
    {ok, J} = np_db:json("SELECT to_jsonb(x) FROM (SELECT s.id, s.name, s.sources, s.user_agent, s.headers, s.enabled, s.always_on, s.stopped, s.server_ids, "
                         "s.server_tree, s.tree_fallback, s.tv_archive, s.tv_archive_days, s.archive_server_id, s.drm_keys, s.stream_type AS type, s.playlist, s.tracks, s.overlay, "
                         "coalesce(p.url, '') AS proxy, np_src_paths(s.id, s.source_proxy) AS source_paths, "
                         %% the other proxies of its group (Proxies > Proxy groups): they take over when its proxy fails
                         "coalesce((SELECT array_agg(q.url ORDER BY q.id) FROM source_proxies q WHERE q.enabled AND q.id <> p.id AND q.group_id = p.group_id), '{}') AS proxy_alts "
                         "FROM streams s LEFT JOIN source_proxies p ON p.id = s.proxy_id AND p.enabled WHERE s.id = $1) x",
                         [np_util:int(Id)]),
    case J of
        <<"null">> -> np_util:ok(Req, J);
        _ -> np_util:ok(Req, np_lines:node_content(json:decode(J), Node))
    end;
route([<<"internal">>, <<"always_on">>], Req, Node) ->
    %% a channel made by a module for each viewer never runs on its own
    {ok, J} = np_db:json(["SELECT coalesce(json_agg(id), '[]') FROM streams WHERE enabled AND NOT stopped AND (always_on OR (tv_archive AND archive_server_id = $1)) "
                         "AND ($1::bigint = ANY(server_ids) OR (cardinality(server_ids) = 0 AND $1::bigint = 1)) AND NOT ", np_lines:module_sql()], [Node]),
    np_util:ok(Req, J);
route([<<"internal">>, <<"video">>, Kind], Req, _Node) ->
    case np_videos:file(Kind) of
        {ok, P} -> cowboy_req:reply(200, #{<<"content-type">> => <<"video/mp2t">>}, {sendfile, 0, filelib:file_size(P), P}, Req);
        _ -> np_util:err(Req, 404, <<"No video">>)
    end;
route([<<"internal">>, <<"settings">>], Req, _Node) -> np_util:ok(Req, engine_settings());
%% the modules' app API (module.json "app"): an app's /module_api/ID/X, checked by the engine
route([<<"internal">>, <<"module_app">>, Id | _], Req, Node) -> np_modules:app(Id, Req, Node);
%% where the main server sends the apps' /module_api/...: a load balancer online (picked like a viewer's), none: {}
route([<<"internal">>, <<"module_app_lb">>], Req, 1) ->
    Cc = string:uppercase(np_util:bin(proplists:get_value(<<"cc">>, cowboy_req:parse_qs(Req), <<>>))),
    Lbs = [I || #{<<"id">> := I, <<"role">> := <<"lb">>, <<"enabled">> := true} <- np_cluster:servers()],
    R = case Lbs =/= [] andalso np_cluster:pick(Lbs, #{cc => Cc}) of
            {ok, I, S} when I =/= 1 ->
                case np_cluster:redirect(S, #{cc => Cc}) of M when is_map(M) -> maps:with([<<"redirect">>, <<"redirect_tls">>], M); _ -> #{} end;
            _ -> #{}
        end,
    np_util:ok(Req, R);
%% a reseller's renewal card (the engine draws it: renewal.go)
route([<<"internal">>, <<"renewal_card">>, Owner], Req, _Node) ->
    case np_rcards:def(np_util:int(Owner, 0)) of
        {ok, M} -> np_util:ok(Req, M);
        _ -> np_util:err(Req, 404, <<"No card">>)
    end;
%% a viewer had his renewal card on his screen: not again today (np_lines:expiring/3)
route([<<"internal">>, <<"renewal_seen">>], Req, _Node) ->
    {B, R} = np_util:body(Req),
    np_lines:renewal_seen(maps:get(<<"line">>, B, 0)),
    np_util:ok(R, #{<<"ok">> => true});
route([<<"internal">>, <<"security">>], Req, Node) ->
    {B, R} = np_util:body(Req),
    np_security:report(Node, maps:get(<<"events">>, B, [])),
    np_util:ok(R, #{<<"ok">> => true});
route([<<"internal">>, <<"stream_event">>], Req, Node) ->
    {B, R} = np_util:body(Req),
    Msg = case Node of 1 -> maps:get(<<"message">>, B, <<>>); _ -> <<"[server ", (integer_to_binary(Node))/binary, "] ", (maps:get(<<"message">>, B, <<>>))/binary>> end,
    np_log:stream(np_util:int(maps:get(<<"id">>, B, 0)), maps:get(<<"level">>, B, <<"error">>), Msg, Node),
    np_util:ok(R, #{<<"ok">> => true});
%% recordings this server must run now (or within 2 minutes)
route([<<"internal">>, <<"recordings">>], Req, Node) ->
    np_db:q("UPDATE recordings SET status = 'recording' WHERE status = 'scheduled' AND start_at <= now() AND end_at > now() AND coalesce(server_id, 1) = $1", [Node]),
    np_db:q("UPDATE recordings SET status = 'failed', error = CASE status WHEN 'scheduled' THEN 'the server did not start it' ELSE 'the server did not finish it' END "
            "WHERE coalesce(server_id, 1) = $1 AND ((status = 'scheduled' AND end_at < now()) OR (status = 'recording' AND end_at < now() - interval '10 minutes'))", [Node]),
    %% a running recording stays listed a few minutes after its end so the engine closes it as finished (not cancelled)
    {ok, J} = np_db:json("SELECT coalesce(json_agg(json_build_object('id', id, 'stream_id', stream_id, 'start', extract(epoch FROM start_at)::bigint, "
                         "'end', extract(epoch FROM end_at)::bigint)), '[]') FROM recordings WHERE coalesce(server_id, 1) = $1 AND start_at < now() + interval '2 minutes' "
                         "AND ((status = 'scheduled' AND end_at > now()) OR (status = 'recording' AND end_at > now() - interval '10 minutes'))", [Node]),
    np_util:ok(Req, J);
route([<<"internal">>, <<"recording_done">>], Req, Node) ->
    {B, R} = np_util:body(Req),
    np_recordings:done(B, Node),
    np_util:ok(R, #{<<"ok">> => true});
route(_, Req, _) -> np_util:err(Req, 404, <<"not found">>).
