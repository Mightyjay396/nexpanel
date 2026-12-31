-module(np_lines).
-export([box_scope/2, renewal_seen/1, preview_url/4, rs/2, node_content/2, module_sql/0, module_ref/1, tracks/1, overlay/1, authorize/1, opened/2, left/2, remote_ban/1, heartbeat/2, connections/1, kill/1, kill_line/1, with_active/2, dns/1, banned/1, auth_fail/2, auth_fail/3, login_ok/1, brute/4, api_ok/2, line_sql/0, bans/0, unban/1, ban/3, block_ttl/0]).

-define(STALE, 45).
%% a device of the same address and app changing channel on a full line: how long its old channel has to close
-define(ZAP_WAIT_MS, 5000).


deny(Code, Msg) -> {error, Code, Msg}.

%% blocked IPs (too many failed logins) and the failed-login counter
banned(Ip) -> np_kv:q(["EXISTS", <<"np:ban:", Ip/binary>>]) =:= <<"1">>.

%% wrong logins from one IP (Login = what was tried): different ones count; the same one repeated by an app (an old password,
%% a removed box) only beyond 10x the limit, a real flood -- like XC VM, a retrying app never blocks an IP shared by customers
auth_fail(Ip, Login) ->
    Lim = np_util:si(<<"auth_flood_limit">>, 10),
    case Lim > 0 andalso not np_util:ip_in(Ip, np_util:ss(<<"flood_ips_exclude">>)) of
        false -> ok;
        true ->
            Win = max(10, np_util:si(<<"auth_flood_seconds">>, 60)),
            K = <<"np:af:", Ip/binary>>, D = <<"np:afd:", Ip/binary>>,
            H = binary:encode_hex(crypto:hash(sha, Login), lowercase),
            [N, _] = np_kv:qp([["INCR", K], ["EXPIRE", K, Win, "NX"]]),
            Dn = case np_kv:q(["SET", <<"np:afs:", Ip/binary, ":", H/binary>>, "1", "NX", "EX", Win]) of
                     <<"OK">> -> [X, _] = np_kv:qp([["INCR", D], ["EXPIRE", D, Win, "NX"]]), np_util:int(X);
                     _ -> 0
                 end,
            case Dn >= Lim orelse np_util:int(N) >= 10 * Lim of
                true -> ban(Ip), np_kv:q(["DEL", K, D]),
                        np_security:note(Ip, <<"auth_flood">>, <<"banned">>, #{detail => <<"too many wrong logins on apps and streams">>}), ok;
                false -> ok
            end
    end.

%% a wrong login with the username and password tried (brute force counters too)
auth_fail(Ip, User, Pass) ->
    auth_fail(Ip, <<User/binary, 0, Pass/binary>>),
    brute(Ip, <<"bruteforce_username_attempts">>, <<"u:", Ip/binary>>, User),
    _ = Pass =/= <<>> andalso brute(Ip, <<"bruteforce_username_attempts">>, <<"p:", User/binary>>, Pass),
    ok.

%% Settings > Security > Brute force, like XC VM: an IP trying this many different usernames (or passwords for one username,
%% or MAC addresses on the MAG portal) within the brute force window is blocked
brute(Ip, Setting, Key, Val) when is_binary(Val), Val =/= <<>> ->
    Lim = np_util:si(Setting, 0),
    case Lim > 0 andalso not np_util:ip_in(Ip, np_util:ss(<<"flood_ips_exclude">>)) of
        false -> ok;
        true ->
            Win = max(10, np_util:si(<<"bruteforce_frequency">>, 300)),
            H = binary:encode_hex(crypto:hash(sha, Val), lowercase),
            Cnt = <<"np:bfc:", Key/binary>>,
            case np_kv:q(["SET", <<"np:bf:", Key/binary, ":", H/binary>>, "1", "NX", "EX", Win]) of
                <<"OK">> ->
                    [N, _] = np_kv:qp([["INCR", Cnt], ["EXPIRE", Cnt, Win, "NX"]]),
                    case np_util:int(N) >= Lim of
                        true -> ban(Ip, <<"bruteforce">>, block_ttl()), np_kv:q(["DEL", Cnt]),
                                np_security:note(Ip, <<"bruteforce">>, <<"banned">>, #{detail => <<"too many different usernames, passwords or MAC addresses">>}), ok;
                        false -> ok
                    end;
                _ -> ok
            end
    end;
brute(_, _, _, _) -> ok.

%% blocked on every engine at once (the load balancers check bans locally); never our servers / never-block lists
ban(Ip) -> ban(Ip, <<"auth_flood">>, 60 * max(1, np_util:si(<<"ban_minutes">>, 15))).

%% Security center > first block (an attack or a brute force); kept going while blocked: permanent (until an admin unbans)
block_ttl() -> 60 * max(1, np_util:si(<<"waf_ban_minutes">>, 5)).

ban(Ip, Why, Ttl) ->
    K = <<"np:ban:", Ip/binary>>,
    case np_security:is_trusted(Ip) of
        true -> ok;
        false when Ttl =:= permanent ->
            np_kv:q(["SET", K, Why]),
            np_sync:broadcast(#{t => ban, ip => Ip, ttl => -1, why => Why}),
            np_modules:event(<<"security">>, #{<<"action">> => <<"ban">>, <<"ip">> => Ip, <<"reason">> => Why, <<"seconds">> => null});
        false ->
            %% a temporary ban never shortens a permanent one
            case np_util:int(np_kv:q(["TTL", K])) of
                -1 -> ok;
                _ -> np_kv:q(["SET", K, Why, "EX", Ttl]),
                     np_sync:broadcast(#{t => ban, ip => Ip, ttl => Ttl, why => Why}),
                     np_modules:event(<<"security">>, #{<<"action">> => <<"ban">>, <<"ip">> => Ip, <<"reason">> => Why, <<"seconds">> => Ttl})
            end
    end.

%% a load balancer saw too many failed logins from this IP while the panel was unreachable
remote_ban(Ip) when is_binary(Ip), Ip =/= <<>> ->
    case np_util:ip_in(Ip, np_util:ss(<<"flood_ips_exclude">>)) of
        true -> ok;
        false -> ban(Ip), np_security:note(Ip, <<"auth_flood">>, <<"banned">>, #{detail => <<"too many wrong logins (seen by a load balancer)">>})
    end;
remote_ban(_) -> ok.

bans() ->
    case scan(<<"0">>, []) of
        [] -> [];
        Keys -> ban_rows(Keys, np_kv:qp(lists:append([[["TTL", K], ["GET", K]] || K <- Keys])))
    end.

ban_rows([K | Ks], [T, V | Vs]) ->
    Why = case V of <<"1">> -> <<"auth_flood">>; _ when is_binary(V) -> V; _ -> <<>> end,
    [#{<<"ip">> => binary:part(K, 7, byte_size(K) - 7), <<"ttl">> => np_util:int(T), <<"reason">> => Why} | ban_rows(Ks, Vs)];
ban_rows(_, _) -> [].

scan(Cur, Acc) ->
    case np_kv:q(["SCAN", Cur, "MATCH", "np:ban:*", "COUNT", 500]) of
        [<<"0">>, Ks] -> Acc ++ Ks;
        [Next, Ks] -> scan(Next, Acc ++ Ks);
        _ -> Acc
    end.

unban(Ip) ->
    np_kv:qp([["DEL", <<"np:ban:", Ip/binary>>], ["DEL", <<"np:af:", Ip/binary>>]]), np_sync:broadcast(#{t => unban, ip => Ip}),
    np_modules:event(<<"security">>, #{<<"action">> => <<"unban">>, <<"ip">> => Ip}), ok.

%% Security center: is a login tried from a blocked IP real (a customer's line, a registered box)? Real ones never make
%% the ban permanent (many customers can share one IP)
login_ok(#{<<"kind">> := <<"mac">>, <<"u">> := Mac}) when is_binary(Mac), Mac =/= <<>> ->
    np_db:val("SELECT 1 FROM devices WHERE lower(mac) = lower($1) LIMIT 1", [Mac]) =:= 1;
login_ok(#{<<"u">> := U, <<"p">> := P}) when is_binary(U), is_binary(P), U =/= <<>>, P =/= <<>> ->
    case np_db:row(line_sql(), [U]) of
        #{<<"password">> := Pw} when is_binary(Pw), byte_size(Pw) =:= byte_size(P) -> crypto:hash_equals(Pw, P);
        _ -> false
    end;
login_ok(_) -> false.

line_sql() ->
    W = case np_util:sb(<<"case_sensitive_line">>) of true -> "username = $1"; false -> "lower(username) = lower($1)" end,
    "SELECT id, username, password, enabled, owner_id, (expires_at IS NULL OR expires_at > now()) AS valid, max_connections, "
    "bouquet_ids, allowed_formats, lock_ip, lock_ua, is_restreamer, is_trial, force_server_id, isp_lock, isp_asn, force_proxy, forced_country, "
    "coalesce(extract(epoch FROM expires_at)::bigint, 0) AS exp FROM lines WHERE " ++ W ++ " ORDER BY id LIMIT 1".

%% Body: user, pass, type (live|movie|series), id, ip, ua, fmt, node
authorize(B) ->
    Ip0 = maps:get(<<"ip">>, B, <<>>),
    case banned(Ip0) of
        true -> deny(403, <<"ip blocked">>);
        false -> authorize1(B)
    end.

authorize1(#{<<"user">> := <<"np-preview">>} = B) ->
    Type = maps:get(<<"type">>, B, <<"live">>),
    Id = np_util:int(maps:get(<<"id">>, B, 0)),
    Ip = maps:get(<<"ip">>, B, <<>>),
    put(np_node, np_util:int(maps:get(<<"node">>, B, 1), 1)),
    put(np_via, np_util:int(maps:get(<<"via">>, B, 0), 0)),
    put(np_ip, Ip),
    put(np_cc, maps:get(<<"cc">>, B, <<>>)),
    case preview_ok(maps:get(<<"pass">>, B, <<>>), Type, Id) of
        true -> content(#{<<"id">> => 0, <<"username">> => <<"np-preview">>, <<"owner_id">> => null, <<"bouquet_ids">> => null, <<"preview">> => true,
                          <<"max_connections">> => 1, <<"is_restreamer">> => false, <<"is_trial">> => false, <<"force_proxy">> => false},
                        Type, Id, Ip, maps:get(<<"ua">>, B, <<>>), maps:get(<<"fmt">>, B, <<"ts">>));
        false -> auth_fail(Ip, <<"np-preview">>, <<>>), deny(401, <<"preview link expired">>)
    end;
authorize1(B) ->
    User = maps:get(<<"user">>, B, <<>>),
    Pass = maps:get(<<"pass">>, B, <<>>),
    Type = maps:get(<<"type">>, B, <<"live">>),
    Cid0 = np_util:int(maps:get(<<"id">>, B, 0)),
    Ip = maps:get(<<"ip">>, B, <<>>),
    Ua = maps:get(<<"ua">>, B, <<>>),
    Fmt = maps:get(<<"fmt">>, B, <<"ts">>),
    Node = np_util:int(maps:get(<<"node">>, B, 1), 1),
    put(np_node, Node),
    put(np_via, np_util:int(maps:get(<<"via">>, B, 0), 0)),
    put(np_ip, Ip),
    put(np_cc, maps:get(<<"cc">>, B, <<>>)),
    put(np_asn, np_util:int(maps:get(<<"asn">>, B, 0), 0)),
    put(np_isp, case maps:get(<<"isp">>, B, <<>>) of I when is_binary(I) -> I; _ -> <<>> end),
    put(np_slot, np_util:int(maps:get(<<"slot">>, B, 0), 0)),
    EmptyUa = Ua =:= <<>> andalso np_util:sb(<<"disallow_empty_user_agents">>),
    Row = np_db:row(line_sql(), [User]),
    FmtOff = Type =:= <<"live">> andalso
        ((Fmt =:= <<"ts">> andalso np_util:sb(<<"disable_ts">>) andalso not rs(Row, <<"disable_ts_allow_restream">>)) orelse
         (Fmt =:= <<"m3u8">> andalso np_util:sb(<<"disable_hls">>) andalso not rs(Row, <<"disable_hls_allow_restream">>))),
    IpOk = case Row of #{<<"lock_ip">> := LI} when is_binary(LI), LI =/= <<>> -> np_util:ip_in(Ip, LI); _ -> true end,
    IspOk = isp_ok(Row),
    CcLock = country_ok(Row),
    Net = case maps:get(<<"net">>, B, <<>>) of N when is_binary(N) -> N; _ -> <<>> end,
    PassOk = case Row of #{<<"password">> := P0} -> np_util:same(P0, Pass); _ -> false end,
    case Row of
        undefined -> auth_fail(Ip, User, <<>>), deny(401, <<"invalid credentials">>);
        _ when not PassOk -> auth_fail(Ip, User, Pass), deny(401, <<"invalid credentials">>);
        _ when EmptyUa -> deny(403, <<"empty user agent">>);
        _ when FmtOff -> deny(403, <<"output format disabled">>);
        #{<<"enabled">> := false} -> clip_lb(Row, <<"banned">>, <<"line disabled">>);
        #{<<"valid">> := false} -> clip_lb(Row, <<"expired">>, <<"line expired">>);
        _ when not IpOk -> deny(403, <<"ip locked">>);
        #{<<"lock_ua">> := L} when L =/= <<>>, L =/= Ua -> deny(403, <<"user agent locked">>);
        _ when not IspOk -> deny(403, <<"isp locked">>);
        _ when not CcLock -> deny(403, <<"country locked">>);
        _ -> case place_ok(Row, Net) of
                 {error, _, _} = E -> E;
                 ok -> authorize2(Row, Type, Cid0, Ip, Ua, Fmt)
             end
    end.

%% banned / expired at the main of a cluster: the viewer is sent to a load balancer, which refuses him too and plays the
%% status clip there: the main never sends these videos, like the cards (np_cluster:card_call); no load balancer can
%% take him: the refusal without the clip. A server without load balancers plays it itself. (The other clips come from
%% the server that carries the channel: offline, too many connections, expiring soon.)
clip_lb(L, Kind, Msg) ->
    On = maps:get(Kind, case np_db:setting(<<"status_videos">>) of V when is_map(V) -> V; _ -> #{} end, true) =/= false,
    Lbs = [I || #{<<"id">> := I, <<"role">> := <<"lb">>} <- np_cluster:servers()],
    case get(np_node) =:= 1 andalso On andalso Lbs =/= [] of
        false -> deny(403, Msg);
        true ->
            case np_cluster:pick(Lbs, #{cc => cc()}) of
                {ok, I, S} when I =/= 1 -> redirect(L, S);
                _ -> deny(403, <<Msg/binary, " (no load balancer online for its video)">>)
            end
    end.

%% too many connections (XC VM's "connected" video, or the admin's card, the same for everybody): at the main of a
%% cluster a load balancer shows it (signed address, its own key), the main never sends status videos or cards; no load
%% balancer online: the refusal without them
conn_full(Code, Msg) ->
    On = maps:get(<<"connections">>, case np_db:setting(<<"status_videos">>) of V when is_map(V) -> V; _ -> #{} end, true) =/= false,
    Lbs = [I || #{<<"id">> := I, <<"role">> := <<"lb">>} <- np_cluster:servers()],
    case get(np_node) =:= 1 andalso On andalso Lbs =/= [] of
        false -> {error, Code, Msg};
        true ->
            case np_cluster:pick(Lbs, #{cc => cc()}) of
                {ok, I, S} when I =/= 1 ->
                    case np_cluster:redirect(S) of
                        #{<<"redirect">> := _} = R -> {error, Code, Msg, (maps:with([<<"redirect">>, <<"redirect_tls">>], R))#{<<"status">> => status_token(S)}};
                        _ -> {error, Code, <<Msg/binary, " (no load balancer online for its video)">>}
                    end;
                _ -> {error, Code, <<Msg/binary, " (no load balancer online for its video)">>}
            end
    end.

%% <payload>.<mac>: what the load balancer shows for 15 min, signed with its own key
status_token(S) ->
    P = base64:encode(np_util:enc(#{<<"k">> => <<"connections">>, <<"e">> => np_util:now() + 900}), #{mode => urlsafe, padding => false}),
    Mac = binary:encode_hex(crypto:mac(hmac, sha256, np_util:bin(maps:get(<<"api_key">>, S, <<>>)), P), lowercase),
    <<P/binary, ".", Mac/binary>>.

authorize2(Row, Type, Cid0, Ip, Ua, Fmt) ->
    case Row of
        #{<<"allowed_formats">> := F} = L when Type =:= <<"live">>, F =/= null, F =/= [] ->
            case lists:member(Fmt, F) of
                true -> content(L, Type, Cid0, Ip, Ua, Fmt);
                false -> deny(403, <<"output format not allowed">>)
            end;
        L -> content(L, Type, Cid0, Ip, Ua, Fmt)
    end.

content(L, Type, Id, Ip, Ua, Fmt) ->
    Bq = case maps:get(<<"bouquet_ids">>, L) of null when not is_map_key(<<"preview">>, L) -> []; X -> X end,
    Sql = case Type of
              T when T =:= <<"live">>; T =:= <<"timeshift">> ->
                  "SELECT s.id, s.name, s.sources, s.user_agent, s.headers, s.enabled, s.always_on, s.stopped, s.server_ids, s.feed_ids, s.server_tree::text AS server_tree, s.tree_fallback, "
                  "s.tv_archive, s.tv_archive_days, s.archive_server_id, s.drm_keys, s.stream_type AS type, s.playlist::text AS playlist, s.tracks::text AS tracks, s.overlay::text AS overlay, coalesce(p.url, '') AS proxy, np_src_paths(s.id, s.source_proxy)::text AS source_paths, "
                  "coalesce((SELECT array_agg(q.url ORDER BY q.id) FROM source_proxies q WHERE q.enabled AND q.id <> p.id AND q.group_id = p.group_id), '{}') AS proxy_alts "
                  "FROM streams s LEFT JOIN source_proxies p ON p.id = s.proxy_id AND p.enabled WHERE s.id = $1 "
                  "AND ($2::bigint[] IS NULL OR EXISTS (SELECT 1 FROM bouquets b WHERE b.id = ANY($2::bigint[]) AND s.id = ANY(b.live_ids)))";
              <<"movie">> ->
                  "SELECT s.id, s.name, ARRAY[s.source] AS sources, s.user_agent, s.headers, s.enabled, s.container, s.server_id, s.server_ids, s.direct_source, s.audio_lang AS audio, "
                  "ARRAY(SELECT x->>'path' FROM jsonb_array_elements(s.subtitles) x) AS subtitles, coalesce(p.url, '') AS proxy FROM movies s "
                  "LEFT JOIN source_proxies p ON p.id = s.proxy_id AND p.enabled WHERE s.id = $1 "
                  "AND ($2::bigint[] IS NULL OR EXISTS (SELECT 1 FROM bouquets b WHERE b.id = ANY($2::bigint[]) AND s.id = ANY(b.movie_ids)))";
              _ ->
                  "SELECT e.id, se.name || ' S' || lpad(e.season::text, greatest(2, length(e.season::text)), '0') || 'E' || lpad(e.episode::text, greatest(2, length(e.episode::text)), '0') AS name, ARRAY[e.source] AS sources, "
                  "'' AS user_agent, '' AS headers, e.audio_lang AS audio, e.enabled AND se.enabled AS enabled, e.container, e.server_id, e.server_ids, e.direct_source, ARRAY(SELECT x->>'path' FROM jsonb_array_elements(e.subtitles) x) AS subtitles, coalesce(p.url, '') AS proxy FROM episodes e JOIN series se ON se.id = e.series_id "
                  "LEFT JOIN source_proxies p ON p.id = e.proxy_id AND p.enabled WHERE e.id = $1 "
                  "AND ($2::bigint[] IS NULL OR EXISTS (SELECT 1 FROM bouquets b WHERE b.id = ANY($2::bigint[]) AND e.series_id = ANY(b.series_ids)))"
          end,
    case np_db:row(Sql, [Id, Bq]) of
        undefined -> deny(404, <<"content not available">>);
        #{<<"enabled">> := false} -> deny(404, <<"content disabled">>);
        C when Type =:= <<"live">> -> route(L, C, Type, Id, Ip, Ua, Fmt);
        #{<<"tv_archive">> := false} when Type =:= <<"timeshift">> -> deny(404, <<"timeshift is not enabled for this channel">>);
        C when Type =:= <<"timeshift">> -> archive_route(L, C, Id, Ip, Ua, Fmt);
        C -> vod_route(L, np_plex:resolve(C), Type, Id, Ip, Ua, Fmt)
    end.

%% files from watch folders are delivered by the server that holds them
%% direct source (XC VM / XUI): the player is sent to the source URL itself, no connection through the servers
%% (not for a viewer of an anti-block region: everything he watches goes through its proxies)
vod_route(L, #{<<"direct_source">> := true, <<"sources">> := [<<"http", _/binary>> = Src | _]} = C, Type, Id, Ip, Ua, Fmt) when Fmt =/= <<"sub">> ->
    case via() =:= 0 andalso np_cluster:anti_block_on(anti_block(L)) of
        false -> {ok, #{<<"conn_id">> => <<>>, <<"direct">> => Src}};
        true -> vod_route(L, C#{<<"direct_source">> => false}, Type, Id, Ip, Ua, Fmt)
    end;
vod_route(L, C, Type, Id, Ip, Ua, Fmt) ->
    Node = get(np_node),
    Sids = case maps:get(<<"server_ids">>, C, []) of X when is_list(X) -> X; _ -> [] end,
    Here = lists:member(Node, Sids),
    case maps:get(<<"server_id">>, C, null) of
        %% subtitle files do not take a connection slot
        Sid when (Sid =:= null orelse Sid =:= Node orelse Here) andalso Fmt =:= <<"sub">> ->
            {ok, #{<<"conn_id">> => <<>>, <<"line_id">> => maps:get(<<"id">>, L),
                   <<"content">> => maps:with([<<"id">>, <<"name">>, <<"subtitles">>, <<"user_agent">>, <<"headers">>, <<"proxy">>], C)}};
        %% XC VM server tree: the least loaded of the ticked servers (a file must be at the same path on each)
        _ when Sids =/= [] -> vod_link(L, C, Type, Id, Ip, Ua, Fmt);
        null -> connect(L, C, Type, Id, Ip, Ua, Fmt);
        Node -> connect(L, C, Type, Id, Ip, Ua, Fmt);
        Sid ->
            case [S || S = #{<<"id">> := I, <<"enabled">> := true} <- np_cluster:servers(), I =:= Sid] of
                [S] ->
                    case Sid =:= 1 orelse np_cluster:node_stats(Sid) =/= undefined of
                        true -> redirect(L, S);
                        false -> deny(503, <<"the server holding this file is offline">>)
                    end;
                _ -> deny(503, <<"the server holding this file is not available">>)
            end
    end.

%% servers ticked (XC VM server tree): the least loaded of them delivers it; none up = this server for a link, refused for a file
vod_link(L, C, Type, Id, Ip, Ua, Fmt) ->
    Node = get(np_node),
    case maps:get(<<"server_ids">>, C, []) of
        Sids when is_list(Sids), Sids =/= [] ->
            Forced = forced(L, Sids),
            case (Node =/= 1 orelse via() =/= 0) andalso lists:member(Node, Sids) andalso (Forced =:= none orelse Forced =:= Node) of
                true -> connect(L, C, Type, Id, Ip, Ua, Fmt);
                false ->
                    case pick(Forced, Sids, #{cc => cc()}) of
                        {ok, Node, _} -> connect(L, C, Type, Id, Ip, Ua, Fmt);
                        {ok, _, S} -> redirect(L, S);
                        none ->
                            case maps:get(<<"server_id">>, C, null) =:= null orelse lists:member(Node, Sids) of
                                true -> connect(L, C, Type, Id, Ip, Ua, Fmt);
                                false -> deny(503, <<"the servers holding this file are offline">>)
                            end
                    end
            end;
        _ -> connect(L, C, Type, Id, Ip, Ua, Fmt)
    end.

%% catch-up is served by the server that records the channel
archive_route(L, C, Id, Ip, Ua, Fmt) ->
    Node = get(np_node),
    case maps:get(<<"archive_server_id">>, C) of
        Node -> connect(L, node_content(C, Node), <<"timeshift">>, Id, Ip, Ua, Fmt);
        Sid ->
            case [S || S = #{<<"id">> := I, <<"enabled">> := true} <- np_cluster:servers(), I =:= Sid] of
                [S] when Sid =:= 1 ->
                    redirect(L, S);
                [S] ->
                    case np_cluster:node_stats(Sid) of
                        undefined -> deny(503, <<"the server recording this channel is offline">>);
                        _ -> redirect(L, S)
                    end;
                _ -> deny(503, <<"no server records this channel">>)
            end
    end.

redirect(L, S) -> sent(L, np_cluster:redirect(S, anti_block(L))).

sent(_, {error, no_proxy}) -> deny(503, <<"no proxy online for this server">>);
sent(L, R) -> {ok, R#{<<"conn_id">> => <<>>, <<"line_id">> => maps:get(<<"id">>, L), <<"content">> => #{}}}.

%% anti-block routing: the viewer's country, and whether his line goes through a proxy whatever the country (Force proxy)
anti_block(L) -> #{cc => cc(), force => maps:get(<<"force_proxy">>, L, false) =:= true, line => np_util:int(maps:get(<<"id">>, L, 0), 0), ip => case get(np_ip) of I when is_binary(I) -> I; _ -> <<>> end}.

via() -> case get(np_via) of V when is_integer(V) -> V; _ -> 0 end.

%% the viewer came straight to this server but a proxy of it must take him (enable proxy / anti-block): send him there
hidden(L, Node) ->
    case via() of
        0 ->
            case [S || S = #{<<"id">> := I} <- np_cluster:servers(), I =:= Node] of
                [S] -> case np_cluster:via_proxy(S, anti_block(L)) of direct -> false; R -> {true, R} end;
                _ -> false
            end;
        _ -> false
    end.

%% what one server must pull for a channel: its parent in the server tree (relay) or the source;
%% the timeshift recording runs only on the chosen server (which then keeps the channel running).
%% A channel made by a module for each viewer: nothing to pull, it never runs on its own
node_content(C, Node) ->
    case module_channel(maps:get(<<"sources">>, C, [])) of
        none -> module_source(node_content1(C, Node), Node);
        _ -> (node_content1(C, Node))#{<<"sources">> => [], <<"always_on">> => false, <<"archive_days">> => 0}
    end.

%% a normal channel (the same picture for everyone) whose source is a module's program: module-source://ID/path. Pulled on
%% the main server like any source; the other servers take it from there (Servers tree)
module_source(#{<<"sources">> := [<<"module-source://", Rest/binary>> | _]} = C, Node) ->
    {Mod, Path} = case binary:split(Rest, <<"/">>) of [M, P] -> {M, <<"/", P/binary>>}; [M] -> {M, <<"/">>} end,
    case Node =:= 1 andalso np_modules:viewer_source(Mod, Path) of
        {ok, Url, Key} ->
            H = case maps:get(<<"headers">>, C, <<>>) of B when is_binary(B), B =/= <<>> -> <<B/binary, "\n">>; _ -> <<>> end,
            C#{<<"sources">> => [Url], <<"headers">> => <<H/binary, "x-np-module-secret: ", Key/binary, "\nx-np-for: source">>};
        _ -> C#{<<"sources">> => []}
    end;
module_source(C, _) -> C.

%% a source that is a module (a channel made for each viewer, a module's own source): only admins who may open the modules set it
module_ref(<<"module://", _/binary>>) -> true;
module_ref(<<"module-source://", _/binary>>) -> true;
module_ref(S) when is_binary(S) -> module_channel([S]) =/= none;
module_ref(_) -> false.

%% SQL: the streams made by a module for each viewer (see module_channel/1)
module_sql() ->
    "coalesce(sources[1] LIKE 'module://%' OR (sources[1] ~ '^http://(127\\.0\\.0\\.1|localhost):[0-9]+/' AND sources[1] ~ '\\{(username|line_id)\\}'), false)".

node_content1(C, Node) ->
    Tree = case maps:get(<<"server_tree">>, C, #{}) of
               T when is_map(T) -> T;
               T when is_binary(T) -> try json:decode(T) catch _:_ -> #{} end;
               _ -> #{}
           end,
    Arc = case maps:get(<<"tv_archive">>, C, false) =:= true andalso maps:get(<<"archive_server_id">>, C, null) =:= Node of
              true -> np_util:int(maps:get(<<"tv_archive_days">>, C, 0), 0);
              false -> 0
          end,
    {Relay, RelayPin} = case np_util:int(maps:get(integer_to_binary(Node), Tree, 0), 0) of
                            P when P =:= 0; P =:= Node -> {<<>>, <<>>};
                            P -> np_cluster:relay(P, maps:get(<<"id">>, C), Node)
                        end,
    C0 = case maps:get(<<"type">>, C, <<"live">>) of
             <<"created">> ->
                 Its = playlist_sources(maps:get(<<"playlist">>, C, <<"[]">>), Node),
                 C#{<<"sources">> => [S || {S, _, _} <- Its], <<"titles">> => [T || {_, T, _} <- Its], <<"durations">> => [D || {_, _, D} <- Its]};
             _ -> C
         end,
    C1 = maps:without([<<"server_tree">>, <<"tree_fallback">>, <<"tv_archive">>, <<"tv_archive_days">>, <<"archive_server_id">>, <<"playlist">>, <<"feed_ids">>], C0),
    C1#{<<"relay">> => Relay, <<"relay_pin">> => RelayPin, <<"relay_fallback">> => maps:get(<<"tree_fallback">>, C, false) =:= true, <<"tracks">> => tracks(maps:get(<<"tracks">>, C, #{})),
        <<"archive_days">> => Arc, <<"always_on">> => maps:get(<<"always_on">>, C, false) =:= true orelse Arc > 0, <<"overlay">> => overlay(maps:get(<<"overlay">>, C, #{})),
        <<"source_paths">> => case maps:get(<<"type">>, C, <<"live">>) of <<"created">> -> []; _ -> src_paths(maps:get(<<"source_paths">>, C, [])) end}.

%% each source's own proxy and backups (Edit stream > Sources), null = the channel's; JSON text from the SQL rows
src_paths(L) when is_list(L) -> L;
src_paths(B) when is_binary(B) -> try case json:decode(B) of L when is_list(L) -> L; _ -> [] end catch _:_ -> [] end;
src_paths(_) -> [].

%% transcode in Go (beta) with an optional logo, in the shape the engine expects (off = not "on" and no logo address)
overlay(O) when is_binary(O) -> overlay(try json:decode(O) catch _:_ -> #{} end);
overlay(O) when is_map(O) ->
    Url = case maps:get(<<"url">>, O, <<>>) of
              U0 when is_binary(U0) ->
                  case string:trim(U0) of U = <<"http", _/binary>> when byte_size(U) =< 2048 -> U; _ -> <<>> end;
              _ -> <<>>
          end,
    In = fun(K, D, L) -> V = maps:get(K, O, D), case lists:member(V, L) of true -> V; false -> D end end,
    Num = fun(K, D, Lo, Hi) -> min(Hi, max(Lo, np_util:int(maps:get(K, O, D), D))) end,
    Fps = case np_util:int(maps:get(<<"fps">>, O, 0), 0) of F when F =:= 25; F =:= 30 -> F; _ -> 0 end,
    %% a logo of the library (np_logos): its id, and its SHA-256 for the engines (filled in when the channel is saved)
    LogoId = max(0, np_util:int(maps:get(<<"logo_id">>, O, 0), 0)),
    Sha = case maps:get(<<"logo_sha">>, O, <<>>) of S when is_binary(S), byte_size(S) =:= 64, LogoId > 0 -> S; _ -> <<>> end,
    #{<<"on">> => maps:get(<<"on">>, O, false) =:= true orelse Url =/= <<>> orelse LogoId > 0, <<"url">> => Url,
      <<"logo_id">> => LogoId, <<"logo_sha">> => Sha, <<"hw">> => In(<<"hw">>, <<"auto">>, [<<"auto">>, <<"cpu">>]),
      <<"pos">> => In(<<"pos">>, <<"tr">>, [<<"tl">>, <<"tr">>, <<"bl">>, <<"br">>]),
      <<"size">> => Num(<<"size">>, 10, 3, 30), <<"opacity">> => Num(<<"opacity">>, 85, 10, 100),
      <<"res">> => In(<<"res">>, <<"auto">>, [<<"auto">>, <<"source">>, <<"1080">>, <<"720">>, <<"576">>, <<"480">>, <<"360">>]),
      <<"quality">> => In(<<"quality">>, <<"normal">>, [<<"eco">>, <<"normal">>, <<"high">>]), <<"fps">> => Fps};
overlay(_) -> overlay(#{}).

%% quality / audio / subtitles chosen by the admin, always in the shape the engine expects
tracks(T) when is_binary(T) -> tracks(try json:decode(T) catch _:_ -> #{} end);
tracks(T) when is_map(T) ->
    Strs = fun(K) -> case maps:get(K, T, []) of L when is_list(L) -> [X || X <- L, is_binary(X)]; _ -> [] end end,
    %% adaptive: lower qualities when the buffer runs low (DASH / HLS sources with several qualities, the engine checks);
    %% rs_all: restreamer lines get every quality in HLS (up to the channel's own) to adapt on their side;
    %% app_all: so do the lines of the apps in Settings > Streaming (their user agent), whose player picks the quality
    #{<<"video">> => case maps:get(<<"video">>, T, <<>>) of V when is_binary(V) -> V; _ -> <<>> end, <<"audio">> => Strs(<<"audio">>), <<"subs">> => Strs(<<"subs">>),
      <<"adaptive">> => maps:get(<<"adaptive">>, T, false) =:= true, <<"rs_all">> => maps:get(<<"rs_all">>, T, false) =:= true,
      <<"app_all">> => maps:get(<<"app_all">>, T, false) =:= true};
tracks(_) -> tracks(#{}).

%% the files a created channel plays on this server, in order (series = all their episodes); files kept on another server are skipped;
%% a folder goes as "folder:" + its path: the engine reads it (sub folders included) again at every loop
playlist_sources(P, Node) ->
    Pj = case P of B when is_binary(B) -> B; M -> np_util:enc(M) end,
    Local = "(x.server_id IS NULL OR x.server_id = $2 OR x.source NOT LIKE '/%')",
    %% {source, title, seconds (0 = unknown)}: titles and lengths for Now playing
    [{S, T, D} || #{<<"src">> := S, <<"t">> := T, <<"d">> := D} <- np_db:rows(
        ["WITH it AS (SELECT value AS v, ordinality AS o FROM jsonb_array_elements($1::jsonb) WITH ORDINALITY) "
         "SELECT src, coalesce(t, '') AS t, coalesce(d, 0) * 60 AS d FROM ("
         "SELECT it.o, 0 AS s, 0 AS e, x.source AS src, x.name AS t, x.duration_min AS d FROM it JOIN movies x ON it.v->>'type' = 'movie' AND x.id = (it.v->>'id')::bigint WHERE x.enabled AND ", Local,
         " UNION ALL SELECT it.o, x.season, x.episode, x.source, (SELECT name FROM series WHERE id = x.series_id) || ' S' || lpad(x.season::text, greatest(2, length(x.season::text)), '0') || 'E' || lpad(x.episode::text, greatest(2, length(x.episode::text)), '0'), "
         "x.duration_min FROM it JOIN episodes x ON (it.v->>'type' = 'episode' AND x.id = (it.v->>'id')::bigint) "
         "OR (it.v->>'type' = 'series' AND x.series_id = (it.v->>'id')::bigint) WHERE x.enabled AND ", Local,
         " UNION ALL SELECT it.o, 0, 0, it.v->>'path', regexp_replace(it.v->>'path', '^.*/', ''), NULL FROM it WHERE it.v->>'type' = 'file' AND coalesce(it.v->>'path', '') <> ''"
         " UNION ALL SELECT it.o, 0, 0, 'folder:' || (it.v->>'path'), regexp_replace(rtrim(it.v->>'path', '/'), '^.*/', ''), NULL FROM it "
         "WHERE it.v->>'type' = 'folder' AND coalesce(it.v->>'path', '') LIKE '/%') q ORDER BY o, s, e"],
        [Pj, Node]), S =/= <<>>].

route(L, C, Type, Id, Ip, Ua, Fmt) ->
    case module_channel(maps:get(<<"sources">>, C, [])) of
        none -> route_live(L, C, Type, Id, Ip, Ua, Fmt);
        {Mod, Path} -> route_module(L, C, Mod, fill(Path, L, Id), Type, Id, Ip, Ua, Fmt)
    end.

%% a channel made by a module for each viewer: module://ID/path, or the module's own address on this server
%% (http://127.0.0.1:PORT/...) with {username} / {line_id} in it
module_channel([<<"module://", Rest/binary>> | _]) ->
    case binary:split(Rest, <<"/">>) of [M, P] -> {M, <<"/", P/binary>>}; [M] -> {M, <<"/">>} end;
module_channel([<<"http://", _/binary>> = S | _]) ->
    case re:run(S, "^http://(?:127\\.0\\.0\\.1|localhost):([0-9]{1,5})(/.*)$", [{capture, all_but_first, binary}]) of
        {match, [P, Path]} ->
            case binary:match(Path, [<<"{username}">>, <<"{line_id}">>]) of
                nomatch -> none;
                _ -> {binary_to_integer(P), Path}
            end;
        nomatch -> none
    end;
module_channel(_) -> none.

%% who is watching, in the module's address (never the password)
fill(Path, L, Id) ->
    lists:foldl(fun({K, V}, P) -> binary:replace(P, K, V, [global]) end, Path,
                [{<<"{username}">>, uri_string:quote(maps:get(<<"username">>, L, <<>>))},
                 {<<"{line_id}">>, integer_to_binary(maps:get(<<"id">>, L))},
                 {<<"{channel_id}">>, integer_to_binary(Id)}, {<<"{stream_id}">>, integer_to_binary(Id)}]).

%% always served by the main server, where modules run
route_module(L, C, Mod, Path, Type, Id, Ip, Ua, Fmt) ->
    case get(np_node) of
        1 ->
            case np_modules:viewer_source(Mod, Path) of
                {ok, Url, Key} -> connect(L, (node_content(C, 1))#{<<"sources">> => [], <<"viewer">> => Url, <<"viewer_key">> => Key}, Type, Id, Ip, Ua, Fmt);
                error -> deny(503, <<"the module making this channel is not running">>)
            end;
        _ ->
            case [S || S = #{<<"id">> := 1} <- np_cluster:servers()] of
                [S] -> redirect(L, S);
                _ -> deny(503, <<"no server available for this channel">>)
            end
    end.

%% live: the main server sends each viewer to the least loaded server of the channel; a load balancer serves only its own channels
route_live(L, C, Type, Id, Ip, Ua, Fmt) ->
    Node = get(np_node),
    Sids = viewer_servers(maps:get(<<"server_ids">>, C, []), maps:get(<<"feed_ids">>, C, [])),
    Mine = (Sids =:= [] andalso Node =:= 1) orelse lists:member(Node, Sids),
    Cn = node_content(C, Node),
    Forced = forced(L, Sids),
    case (Node =/= 1 orelse via() =/= 0) andalso Mine andalso (Forced =:= none orelse Forced =:= Node) of
        true -> connect(L, Cn, Type, Id, Ip, Ua, Fmt);
        false ->
            case pick(Forced, Sids, #{id => Id, cc => cc()}) of
                {ok, Node, _} -> connect(L, Cn, Type, Id, Ip, Ua, Fmt);
                {ok, _, S} -> redirect(L, S);
                none when Mine -> connect(L, Cn, Type, Id, Ip, Ua, Fmt);
                none -> deny(503, <<"no server available for this channel">>)
            end
    end.

%% the servers of the channel its viewers go to: not the ones that only feed the others (Servers & tree > No viewers here),
%% unless they all do
viewer_servers(S, F) when is_list(S), S =/= [], is_list(F), F =/= [] ->
    case S -- F of [] -> S; V -> V end;
viewer_servers(S, _) when is_list(S) -> S;
viewer_servers(_, _) -> [].

%% Lines > Edit > Server: this line always plays from that server when it carries the channel and is online
forced(L, Sids) ->
    case maps:get(<<"force_server_id">>, L, null) of
        F when is_integer(F), Sids =:= [], F =:= 1 -> F;
        F when is_integer(F) -> case lists:member(F, Sids) of true -> F; false -> none end;
        _ -> none
    end.

pick(none, Sids, Ctx) -> np_cluster:pick(Sids, Ctx);
pick(F, Sids, Ctx) -> case np_cluster:pick([F], Ctx) of none -> np_cluster:pick(Sids, Ctx); P -> P end.

%% Lines > Edit > Lock to internet provider: the network (AS) of the first connection is kept, others are refused
%% (only while Settings > Security > "Enable ISP lock" is on)
isp_ok(#{<<"isp_lock">> := true, <<"isp_asn">> := A}) when is_integer(A), A > 0 ->
    case get(np_asn) of N when is_integer(N), N > 0 -> N =:= A orelse not isp_on(); _ -> true end;
isp_ok(_) -> true.

isp_on() -> np_db:setting(<<"enable_isp_lock">>) =/= false.

%% Settings > Security > Allowed countries and hosting / VPN blocking (restreamer lines are not affected; like XC VM a line
%% with a forced country does not follow the allowed countries)
place_ok(L, Net) ->
    Rs = is_map(L) andalso maps:get(<<"is_restreamer">>, L, false) =:= true,
    Forced = is_map(L) andalso case maps:get(<<"forced_country">>, L, <<>>) of F when is_binary(F) -> F =/= <<>>; _ -> false end,
    case Rs of
        true -> ok;
        false ->
            case {Forced orelse cc_ok(cc()), Net} of
                {false, _} -> deny(403, <<"country not allowed">>);
                {_, <<"hosting">>} -> case np_util:sb(<<"block_streaming_servers">>) of true -> deny(403, <<"connections from servers are not allowed">>); false -> ok end;
                {_, <<"vpn">>} -> case np_util:sb(<<"block_proxies">>) of true -> deny(403, <<"VPN and proxy connections are not allowed">>); false -> ok end;
                _ -> ok
            end
    end.

cc_ok(<<>>) -> true;
cc_ok(Cc) ->
    case [string:uppercase(X) || X <- binary:split(np_util:ss(<<"allow_countries">>), [<<",">>, <<" ">>, <<";">>, <<"\n">>], [global, trim_all])] of
        [] -> true;
        List -> lists:member(string:uppercase(Cc), List)
    end.

%% Settings > Security > "Restrictions on playlists & API", like XC VM: the line's IP / user agent / ISP locks, the allowed
%% countries and the hosting / VPN blocking also apply to playlists, the guide and the player API
api_ok(L, Req) ->
    not np_util:sb(<<"restrict_playlists">>) orelse begin
        Ip = np_util:ip(Req),
        Ua = np_util:ua(Req),
        put(np_cc, np_util:geo_hdr(Req, <<"x-np-cc">>)),
        put(np_asn, np_util:int(np_util:geo_hdr(Req, <<"x-np-asn">>), 0)),
        (case maps:get(<<"lock_ip">>, L, <<>>) of LI when is_binary(LI), LI =/= <<>> -> np_util:ip_in(Ip, LI); _ -> true end)
            andalso (case maps:get(<<"lock_ua">>, L, <<>>) of LU when is_binary(LU), LU =/= <<>> -> LU =:= Ua; _ -> true end)
            andalso isp_ok(L) andalso country_ok(L) andalso place_ok(L, np_util:geo_hdr(Req, <<"x-np-net">>)) =:= ok
    end.

record_isp(#{<<"isp_lock">> := true, <<"isp_asn">> := null, <<"id">> := Lid}) ->
    case isp_on() andalso get(np_asn) of
        A when is_integer(A), A > 0 ->
            np_db:q("UPDATE lines SET isp_asn = $2, isp_name = $3 WHERE id = $1 AND isp_asn IS NULL",
                    [Lid, A, case get(np_isp) of I when is_binary(I) -> I; _ -> <<>> end]);
        _ -> ok
    end;
record_isp(_) -> ok.

%% Lines > Edit > Forced country, like XC VM: a viewer from another country is refused (country unknown: allowed)
country_ok(#{<<"forced_country">> := Fc}) when is_binary(Fc), Fc =/= <<>>, Fc =/= <<"ALL">> ->
    case cc() of <<>> -> true; Cc -> string:uppercase(Cc) =:= string:uppercase(Fc) end;
country_ok(_) -> true.

%% Settings > Security > "Override country with first connection", like XC VM: a line with 1 connection and no forced
%% country gets the country of its first connection
record_country(#{<<"forced_country">> := <<>>, <<"max_connections">> := 1, <<"id">> := Lid}) ->
    case cc() of
        <<_:2/binary>> = Cc ->
            _ = np_util:sb(<<"county_override_1st">>) andalso
                np_db:q("UPDATE lines SET forced_country = $2 WHERE id = $1 AND forced_country = ''", [Lid, string:uppercase(Cc)]),
            ok;
        _ -> ok
    end;
record_country(_) -> ok.

%% Settings > Movies & series downloads: simultaneous movie/episode connections per line
vod_full(LidB, Cid, Type) ->
    Lim = np_util:si(<<"max_vod_conns">>, 0),
    Vod = fun(T) -> T =:= <<"movie">> orelse T =:= <<"series">> end,
    Lim > 0 andalso Vod(Type) andalso
        length([C || #{<<"conn_id">> := C, <<"type">> := T} <- np_live:details(np_live:line_cids(LidB)), C =/= Cid, Vod(T)]) >= Lim.

%% Status videos > Subscription expiring soon, once a day per line: the reseller's renewal card over the channel (TS and
%% HLS, np_rcards) -> #{owner, days, ver}, else the server's clip on MPEG-TS -> clip
expiring(L, Type, Fmt) ->
    Days = np_util:si(<<"expiring_video_days">>, 7),
    Exp = maps:get(<<"exp">>, L, 0),
    Now = np_util:now(),
    Videos = case np_db:setting(<<"status_videos">>) of V when is_map(V) -> V; _ -> #{} end,
    %% the line's reseller, 0: a line without one (the admin's own card)
    Owner = case maps:get(<<"owner_id">>, L, null) of O when is_integer(O) -> O; _ -> 0 end,
    Ver = maps:get(integer_to_binary(Owner), np_rcards:vers(), 0),
    Card = Ver > 0 andalso (Fmt =:= <<"ts">> orelse Fmt =:= <<"m3u8">>),
    K = <<"np:expv:", (integer_to_binary(maps:get(<<"id">>, L)))/binary>>,
    Due = Type =:= <<"live">> andalso (Fmt =:= <<"ts">> orelse Card) andalso Days > 0 andalso is_integer(Exp) andalso Exp > Now andalso Exp - Now < Days * 86400
        andalso maps:get(<<"is_restreamer">>, L, false) =/= true andalso maps:get(<<"is_trial">>, L, false) =/= true
        andalso maps:get(<<"expiring">>, Videos, true) =/= false,
    %% the card: once a day once its viewer had it on his screen (the engine says so: renewal_seen/1); the clip: once given
    case Due of
        false -> false;
        true when Card ->
            case np_kv:q(["EXISTS", K]) of
                <<"0">> -> #{<<"owner">> => Owner, <<"days">> => (Exp - Now + 86399) div 86400, <<"ver">> => Ver};
                _ -> false
            end;
        true ->
            case np_kv:q(["SET", K, "1", "NX", "EX", 86400]) of
                <<"OK">> -> clip;
                _ -> false
            end
    end.

renewal_seen(Line) when is_integer(Line), Line > 0 ->
    np_kv:q(["SET", <<"np:expv:", (integer_to_binary(Line))/binary>>, "1", "EX", 86400]), ok;
renewal_seen(_) -> ok.

renew({ok, M}, R) when is_map(R) -> {ok, M#{<<"renew">> => R}};
renew(X, _) -> X.

%% like XC VM: the line's oldest connection keeps its IP, another IP is refused (the "connections" status video)
other_ip(LidB, Cid, Ip) ->
    case np_live:first_ip(LidB, Cid) of
        undefined -> false;
        First -> not np_util:same_ip(First, Ip)
    end.

%% Settings > Security > One IP per line: restreamers can be exempt, and lines above "Only for lines up to N connections" too
no2nd(L) ->
    Max = np_util:si(<<"disallow_2nd_ip_max">>, 0),
    np_util:sb(<<"disallow_2nd_ip_con">>) andalso not rs(L, <<"restreamer_multi_ip">>)
        andalso (Max =< 0 orelse np_util:int(maps:get(<<"max_connections">>, L, 0), 0) =< Max).

connect(#{<<"preview">> := true} = L, C, Type, Id, Ip, Ua, Fmt) -> connect_here(L, C, Type, Id, Ip, Ua, Fmt);
connect(L, C, Type, Id, Ip, Ua, Fmt) ->
    case not rs(L, <<"restreamer_bypass_proxy">>) andalso hidden(L, get(np_node)) of
        {true, R} -> sent(L, R);
        false -> connect_here(L, C, Type, Id, Ip, Ua, Fmt)
    end.

%% admin quick preview: not counted as a viewer of any line
connect_here(#{<<"preview">> := true}, C, Type, Id, Ip, _Ua, _Fmt) ->
    Cid = binary:encode_hex(crypto:hash(sha, [<<"preview|">>, Ip, $|, Type, $|, integer_to_binary(Id)]), lowercase),
    {ok, #{<<"conn_id">> => <<"pv", Cid/binary>>, <<"line_id">> => 0, <<"close">> => [], <<"restreamer">> => false, <<"preview">> => true,
           <<"content">> => conn_content(C)}};
connect_here(L, C, Type, Id, Ip, Ua, Fmt) ->
    Lid = maps:get(<<"id">>, L),
    LidB = integer_to_binary(Lid),
    Cid = conn_id(LidB, Ip, Type, Id, Ua),
    case np_kv:q(["EXISTS", <<"np:kill:", Cid/binary>>]) of
        <<"1">> -> deny(403, <<"connection closed by admin">>);
        _ ->
            case np_rsdetect:blocked(L, Ip, Ua) of
                true -> deny(403, <<"restreaming not allowed">>);
                false ->
                    case no2nd(L) andalso other_ip(LidB, Cid, Ip) of
                        true -> conn_full(403, <<"line already in use from another IP">>);
                        false ->
                            case vod_full(LidB, Cid, Type) of
                                true -> deny(429, <<"too many movies at the same time">>);
                                false ->
                                    case expiring(L, Type, Fmt) of
                                        clip -> deny(403, <<"line expiring soon">>);
                                        Rn ->
                                            case module_ok(L, maps:get(<<"name">>, C, null), Type, Id, Ip, Ua) of
                                                ok -> record_isp(L), record_country(L), renew(connect2(L, C, Type, Id, Ip, Ua, Fmt, Lid, LidB, Cid), Rn);
                                                {deny, Msg} -> deny(403, Msg)
                                            end
                                    end
                            end
                    end
            end
    end.

%% one viewer = line + address + app + content, like XC VM (two devices at one address are two screens); a device's
%% second live MPEG-TS stream of the same channel has its slot from its server (as connID in the engine)
conn_id(LidB, Ip, Type, Id, Ua) ->
    S = case get(np_slot) of N when is_integer(N), N > 0 -> [$|, integer_to_binary(N)]; _ -> [] end,
    binary:encode_hex(crypto:hash(sha, [LidB, $|, Ip, $|, Type, $|, integer_to_binary(Id), $|, np_util:bin(Ua) | S]), lowercase).

%% modules that check each new connection ("hooks": {"connect": ...} in module.json)
module_ok(L, Name, Type, Id, Ip, Ua) ->
    np_modules:connect_ok(#{<<"line_id">> => maps:get(<<"id">>, L), <<"username">> => maps:get(<<"username">>, L, null),
                            <<"owner_id">> => maps:get(<<"owner_id">>, L, null), <<"max_connections">> => maps:get(<<"max_connections">>, L, null),
                            <<"is_trial">> => maps:get(<<"is_trial">>, L, false) =:= true, <<"is_restreamer">> => maps:get(<<"is_restreamer">>, L, false) =:= true,
                            <<"kind">> => Type, <<"content_id">> => Id, <<"content_name">> => Name, <<"ip">> => Ip, <<"user_agent">> => Ua,
                            <<"country">> => cc(), <<"server_id">> => get(np_node)}).

%% module events "viewer": someone starts watching (start) and leaves (stop, with why)
viewer(<<"1">>, Cid, L, F) ->
    np_modules:event(<<"viewer">>, (view_data(F))#{<<"action">> => <<"start">>, <<"conn_id">> => Cid, <<"username">> => maps:get(<<"username">>, L, null)});
viewer(_, _, _, _) -> ok.

view_data(M) ->
    I = fun(K) -> case np_util:int(maps:get(K, M, null), 0) of 0 -> null; X -> X end end,
    #{<<"line_id">> => I(<<"line_id">>), <<"owner_id">> => I(<<"owner_id">>), <<"kind">> => maps:get(<<"type">>, M, null), <<"content_id">> => I(<<"content_id">>),
      <<"content_name">> => maps:get(<<"content_name">>, M, null), <<"ip">> => maps:get(<<"ip">>, M, null), <<"user_agent">> => maps:get(<<"ua">>, M, null),
      <<"server_id">> => I(<<"node">>), <<"country">> => maps:get(<<"cc">>, M, null), <<"started">> => I(<<"started">>)}.

viewers_left([], _) -> ok;
viewers_left(Rows, Reason) ->
    Ids = lists:usort([np_util:int(maps:get(<<"line_id">>, M, 0)) || M <- Rows]),
    Names = maps:from_list([{I, N} || #{<<"id">> := I, <<"username">> := N} <- np_db:rows("SELECT id, username FROM lines WHERE id = ANY($1)", [Ids])]),
    Now = np_util:now(),
    [np_modules:event(<<"viewer">>, (view_data(M))#{<<"action">> => <<"stop">>, <<"reason">> => Reason, <<"conn_id">> => maps:get(<<"conn_id">>, M, null),
                                                    <<"username">> => maps:get(np_util:int(maps:get(<<"line_id">>, M, 0)), Names, null),
                                                    <<"seconds">> => Now - np_util:int(maps:get(<<"started">>, M, Now))}) || M <- Rows],
    ok.

connect2(L, C, Type, Id, Ip, Ua, Fmt, Lid, _LidB, Cid) ->
    F = fields(L, Type, Id, maps:get(<<"name">>, C), Ip, Ua, Fmt),
    case admit(L, Cid, F) of
        wait ->
            Node = get(np_node),
            admit_later(L, Cid, F, Node, fun(<<"0">>) -> np_sync:push(Node, #{t => kill, ids => [Cid]});
                                            (R) -> stats(R, L, Ip, Ua, Type, Id, Cid), viewer(R, Cid, L, F) end),
            {ok, #{<<"conn_id">> => Cid, <<"line_id">> => Lid, <<"close">> => [], <<"replace">> => [], <<"restreamer">> => maps:get(<<"is_restreamer">>, L, false) =:= true,
                   <<"content">> => conn_content(C)}};
        {<<"0">>, _} -> conn_full(429, <<"max connections reached">>);
        {R, {Close, Replace}} ->
            stats(R, L, Ip, Ua, Type, Id, Cid),
            viewer(R, Cid, L, F),
            {ok, #{<<"conn_id">> => Cid, <<"line_id">> => Lid, <<"close">> => Close, <<"replace">> => Replace, <<"restreamer">> => maps:get(<<"is_restreamer">>, L, false) =:= true,
                   <<"content">> => conn_content(C)}}
    end.

conn_content(C) ->
    maps:with([<<"id">>, <<"name">>, <<"sources">>, <<"user_agent">>, <<"headers">>, <<"proxy">>, <<"proxy_alts">>, <<"source_paths">>, <<"container">>, <<"server_ids">>, <<"enabled">>,
               <<"always_on">>, <<"stopped">>, <<"relay">>, <<"relay_pin">>, <<"relay_fallback">>, <<"archive_days">>, <<"drm_keys">>, <<"type">>, <<"subtitles">>, <<"tracks">>,
               <<"viewer">>, <<"viewer_key">>, <<"titles">>, <<"durations">>, <<"overlay">>, <<"audio">>], C).

%% quick preview in the panel (like XUI): a signed link valid 2 hours for one channel / movie / episode
preview_url(Kind, Id, Admin, Base) ->
    Q = case Kind of
            <<"live">> -> {<<"live">>, <<"live">>, "SELECT name, 'm3u8' FROM streams WHERE id = $1"};
            <<"movie">> -> {<<"movie">>, <<"movie">>, "SELECT name, coalesce(nullif(container, ''), 'mp4') FROM movies WHERE id = $1"};
            <<"episode">> -> {<<"series">>, <<"series">>, "SELECT se.name || ' S' || lpad(e.season::text, greatest(2, length(e.season::text)), '0') || 'E' || lpad(e.episode::text, greatest(2, length(e.episode::text)), '0'), "
                                                       "coalesce(nullif(e.container, ''), 'mp4') FROM episodes e JOIN series se ON se.id = e.series_id WHERE e.id = $1"};
            _ -> none
        end,
    case Q of
        none -> {error, <<"unknown kind">>};
        {Type, Path, Sql} ->
            case np_db:q(Sql, [Id]) of
                {ok, _, [{Name, Ext}]} ->
                    Exp = np_util:now() + 7200,
                    Tok = <<(integer_to_binary(Exp))/binary, "-", (integer_to_binary(Admin))/binary, "-", (preview_mac(Type, Id, Admin, Exp))/binary>>,
                    IdB = integer_to_binary(Id),
                    {ok, #{<<"url">> => <<Base/binary, "/", Path/binary, "/np-preview/", Tok/binary, "/", IdB/binary, ".", Ext/binary>>,
                           <<"name">> => Name, <<"format">> => Ext, <<"expires">> => Exp}};
                _ -> {error, <<"not found">>}
            end
    end.

preview_mac(Type, Id, Admin, Exp) ->
    np_core:mac_hex32(<<>>, iolist_to_binary(io_lib:format("preview:~s:~b:~b:~b", [Type, Id, Admin, Exp]))).

preview_ok(Tok, Type, Id) when is_binary(Tok) ->
    case binary:split(Tok, <<"-">>, [global]) of
        [ExpB, AdminB, Mac] ->
            try {binary_to_integer(ExpB), binary_to_integer(AdminB)} of
                {Exp, Admin} -> Exp > np_util:now() andalso np_util:same(Mac, preview_mac(Type, Id, Admin, Exp))
            catch _:_ -> false
            end;
        _ -> false
    end;
preview_ok(_, _, _) -> false.

fields(L, Type, Id, Name, Ip, Ua, Fmt) ->
    Owner = case maps:get(<<"owner_id">>, L) of null -> <<>>; O -> integer_to_binary(O) end,
    #{<<"line_id">> => integer_to_binary(maps:get(<<"id">>, L)), <<"owner_id">> => Owner, <<"type">> => Type, <<"content_id">> => integer_to_binary(Id),
      <<"node">> => integer_to_binary(get(np_node)), <<"content_name">> => Name, <<"ip">> => Ip, <<"ua">> => Ua,
      <<"fmt">> => Fmt, <<"started">> => integer_to_binary(np_util:now()), <<"cc">> => cc(), <<"isp">> => isp()}.

cc() -> case get(np_cc) of C when is_binary(C) -> C; _ -> <<>> end.

%% Settings > Logs > "Log viewers' internet provider"
isp() ->
    case np_db:setting(<<"show_isps">>) =/= false andalso get(np_isp) of
        I when is_binary(I) -> I;
        _ -> <<>>
    end.

%% restreamer lines: exempt from what the admin chose in Settings > Restreamers
rs(L, Setting) when is_map(L) -> maps:get(<<"is_restreamer">>, L, false) =:= true andalso np_util:sb(Setting);
rs(_, _) -> false.

stats(<<"1">>, L, Ip, Ua, Type, Id, Cid) ->
    Lid = maps:get(<<"id">>, L),
    rs(L, <<"restreamer_no_resale">>) orelse np_resale:seen(Lid, Ip, cc()),
    _ = Type =:= <<"live">> andalso np_rsdetect:seen(L, Ip, Cid, Ua),
    spawn(fun() ->
        np_db:q("UPDATE lines SET last_seen = now(), last_ip = $2, "
                "last_isp = CASE WHEN $3 <> '' THEN $3 ELSE last_isp END, "
                "last_asn = CASE WHEN $4 > 0 THEN $4 ELSE last_asn END WHERE id = $1",
                [Lid, Ip, isp(), case get(np_asn) of N when is_integer(N) -> N; _ -> 0 end]),
        np_db:q("INSERT INTO watch_stats(kind, content_id) VALUES ($1, $2) ON CONFLICT (kind, content_id, day) "
                "DO UPDATE SET views = watch_stats.views + 1", [Type, Id])
    end), ok;
stats(_, _, _, _, _, _, _) -> ok.

%% a load balancer admitted a viewer by itself (local copy): count it like XC_VM (newest wins) and close what must close
opened(M, Node) ->
    put(np_node, Node),
    G = fun(K) -> case maps:get(K, M, <<>>) of V when is_binary(V) -> V; V -> np_util:bin(V) end end,
    Cid = G(<<"c">>), Ip = G(<<"ip">>), Type = G(<<"type">>), Id = np_util:int(maps:get(<<"id">>, M, 0), 0),
    put(np_cc, G(<<"cc">>)),
    put(np_asn, np_util:int(maps:get(<<"asn">>, M, 0), 0)),
    put(np_isp, G(<<"isp">>)),
    case np_db:row("SELECT id, username, owner_id, max_connections, is_restreamer, isp_lock, isp_asn, forced_country FROM lines WHERE id = $1", [np_util:int(maps:get(<<"l">>, M, 0), 0)]) of
        undefined -> np_sync:push(Node, #{t => kill, ids => [Cid]});
        L ->
            gone(L, M, Node),
            Bad = np_kv:q(["EXISTS", <<"np:kill:", Cid/binary>>]) =:= <<"1">> orelse np_rsdetect:blocked(L, Ip, G(<<"ua">>)) orelse
                  not country_ok(L) orelse place_ok(L, G(<<"net">>)) =/= ok orelse
                  (no2nd(L) andalso other_ip(integer_to_binary(maps:get(<<"id">>, L)), Cid, Ip)) orelse
                  module_ok(L, G(<<"name">>), Type, Id, Ip, G(<<"ua">>)) =/= ok,
            F = started(fields(L, Type, Id, G(<<"name">>), Ip, G(<<"ua">>), G(<<"fmt">>)), M),
            Done = fun(R) -> record_isp(L), record_country(L), stats(R, L, Ip, G(<<"ua">>), Type, Id, Cid), viewer(R, Cid, L, F) end,
            case Bad orelse admit(L, Cid, F) of
                true -> np_sync:push(Node, #{t => kill, ids => [Cid]});
                wait -> admit_later(L, Cid, F, Node, fun(<<"0">>) -> np_sync:push(Node, #{t => kill, ids => [Cid]}); (R) -> Done(R) end);
                {<<"0">>, _} -> np_sync:push(Node, #{t => kill, ids => [Cid]});
                {R, {Close, Replace}} ->
                    _ = Close =/= [] andalso np_sync:push(Node, #{t => kill, ids => Close}),
                    _ = Replace =/= [] andalso np_sync:push(Node, #{t => kill, ids => Replace, why => replaced}),
                    Done(R)
            end
    end,
    ok.

%% a viewer's player left (live MPEG-TS; its server tells it at once): its place is free for the line's other devices,
%% coming back it is announced again
left(M, Node) ->
    case {maps:get(<<"c">>, M, null), maps:get(<<"l">>, M, null)} of
        {C, L} when is_binary(C), is_integer(L) ->
            LidB = integer_to_binary(L),
            NodeB = integer_to_binary(Node),
            case np_live:details([C]) of
                [#{<<"line_id">> := LidB, <<"node">> := NodeB}] -> log_closed([C], <<"closed">>), np_live:remove([{C, LidB}]);
                _ -> ok
            end,
            _ = np_cache:lget({np_pend, C}) =:= waiting andalso np_cache:lput({np_pend, C}, closed),
            ok;
        _ -> ok
    end.

%% the viewers of this line whose player already left, that its server freed for this new one ("gone")
gone(L, M, Node) ->
    case maps:get(<<"gone">>, M, []) of
        G when is_list(G), G =/= [] ->
            LidB = integer_to_binary(maps:get(<<"id">>, L)),
            NodeB = integer_to_binary(Node),
            Mine = [C || #{<<"conn_id">> := C, <<"line_id">> := Li, <<"node">> := Nd} <- np_live:details([X || X <- G, is_binary(X)]), Li =:= LidB, Nd =:= NodeB],
            log_closed(Mine, <<"closed">>),
            np_live:remove([{C, LidB} || C <- Mine]);
        _ -> ok
    end.

%% a device of the same address and app (several TVs with one app, VLC) opens its new channel before closing the old
%% one: up to ?ZAP_WAIT_MS for the old one to be reported closed (its server tells it at once), then the usual order
admit_later(L, Cid, F, Node, Then) ->
    Ctx = [{K, get(K)} || K <- [np_node, np_cc, np_asn, np_isp]],
    np_cache:lput({np_pend, Cid}, waiting),
    spawn(fun() ->
              [put(K, V) || {K, V} <- Ctx],
              R = (catch wait_room(L, Cid, F, Node, erlang:monotonic_time(millisecond) + ?ZAP_WAIT_MS)),
              np_cache:ldel({np_pend, Cid}),
              case R of
                  B when is_binary(B) -> Then(B);
                  gone -> ok;
                  E -> logger:error("admit later ~p", [E])
              end
          end),
    ok.

wait_room(L, Cid, F, Node, Until) ->
    Max = maps:get(<<"max_connections">>, L),
    timer:sleep(250),
    case np_cache:lget({np_pend, Cid}) =:= closed orelse np_kv:q(["EXISTS", <<"np:kill:", Cid/binary>>]) =:= <<"1">> of
        true -> gone; % the new viewer left meanwhile, or was closed by an admin
        false ->
            case np_live:admit(Max, Cid, F) of
                <<"0">> ->
                    case erlang:monotonic_time(millisecond) >= Until of
                        false -> wait_room(L, Cid, F, Node, Until);
                        true ->
                            {Close, Replace} = make_room(L, Max, F),
                            _ = Close =/= [] andalso np_sync:push(Node, #{t => kill, ids => Close}),
                            _ = Replace =/= [] andalso np_sync:push(Node, #{t => kill, ids => Replace, why => replaced}),
                            np_live:admit(Max, Cid, F)
                    end;
                R -> R
            end
    end.

%% when the viewer connected, as its server tells (kept across an engine update and a reconnect to the panel)
started(F, M) ->
    Now = np_util:now(),
    case np_util:int(maps:get(<<"started">>, M, 0), 0) of
        S when S > Now - 30 * 86400, S =< Now + 60 -> F#{<<"started">> => integer_to_binary(min(S, Now)), told => true};
        _ -> F
    end.

%% full line, like XC_VM: the newest connection wins and the oldest close, same device (IP + app) first, then same IP, then any.
%% Returns {admit result, {connections the requesting node must close now, ones it closes after their card}}; other nodes
%% are told at once (and at their next heartbeat). The card: a device closed for another device sees it on its picture
%% first (Settings > Too many connections card), then it is closed; coming back, it is a new connection and wins.
admit(L, Cid, F) ->
    Max = maps:get(<<"max_connections">>, L),
    case np_live:admit(Max, Cid, F) of
        <<"0">> when Max > 0 ->
            case same_device(F) of
                true -> wait;
                false ->
                    Close = make_room(L, Max, F),
                    {np_live:admit(Max, Cid, F), Close}
            end;
        R -> {R, {[], []}}
    end.

%% the line already plays on this device (address and app): most likely it is changing channel
same_device(#{<<"line_id">> := LidB, <<"ip">> := Ip, <<"ua">> := Ua}) ->
    lists:any(fun(M) -> same_dev(M, Ip, Ua) end, np_live:details(np_live:line_cids(LidB))).

make_room(L, Max, #{<<"line_id">> := LidB, <<"ip">> := Ip, <<"ua">> := Ua, <<"node">> := Node}) ->
    Cids = np_live:line_cids(LidB),
    Ds = np_live:details(Cids),
    Orphans = Cids -- [C || #{<<"conn_id">> := C} <- Ds],
    Rank = fun(M) -> {case {maps:get(<<"ip">>, M, <<>>), maps:get(<<"ua">>, M, <<>>)} of {Ip, Ua} -> 0; {Ip, _} -> 1; _ -> 2 end,
                      np_util:int(maps:get(<<"started">>, M, 0)), maps:get(<<"conn_id">>, M)} end,
    Victims = lists:sublist([M || {_, M} <- lists:sort([{Rank(M), M} || M <- Ds])], max(0, length(Ds) - Max + 1)),
    Vids = [C || #{<<"conn_id">> := C} <- Victims],
    log_closed(Vids, <<"replaced">>),
    %% the card: another device (the same one changing channel, a restreamer line: closed at once)
    Card = case maps:get(<<"is_restreamer">>, L, false) of
               true -> [];
               _ -> [C || #{<<"conn_id">> := C} = M <- Victims, not same_dev(M, Ip, Ua)]
           end,
    np_live:remove([{C, LidB} || C <- Orphans ++ Vids]),
    [begin np_live:kill_mark(N, C), np_sync:push(np_util:int(N, 1), kill_msg(C, Card)) end
     || #{<<"conn_id">> := C, <<"node">> := N} <- Victims, N =/= Node],
    Here = [C || #{<<"conn_id">> := C} = M <- Victims, maps:get(<<"node">>, M, Node) =:= Node],
    {Here -- Card, [C || C <- Here, lists:member(C, Card)]}.

%% a device closed for another device: its server shows it the card first (the plain kill at the heartbeat waits for it)
kill_msg(C, Card) ->
    case lists:member(C, Card) of
        true -> #{t => kill, ids => [C], why => replaced};
        false -> #{t => kill, ids => [C]}
    end.

same_dev(M, Ip, Ua) -> maps:get(<<"ip">>, M, <<>>) =:= Ip andalso maps:get(<<"ua">>, M, <<>>) =:= Ua.

%% Go sends alive [{c, l}], closed [{c, l}] and node stats; reply with connections to kill
%% a server opened its new port (Edit server): tell every engine (proxies relay to it, load balancers follow the main)
ports_moved(Node, #{<<"ports">> := #{<<"http">> := H0, <<"https">> := S0}}, #{<<"ports">> := #{<<"http">> := H, <<"https">> := S}})
  when {H0, S0} =/= {H, S} ->
    logger:info("server ~p now listens on ports ~p/~p (was ~p/~p)", [Node, H, S, H0, S0]),
    spawn(fun np_cluster:push_proxies/0);
ports_moved(_, _, _) -> ok.

heartbeat(B, Node) ->
    Now = np_util:now(),
    NodeB = integer_to_binary(Node),
    Alive = case maps:get(<<"alive">>, B, []) of A when is_list(A) -> A; _ -> [] end,
    Closed = case maps:get(<<"closed">>, B, []) of Cl when is_list(Cl) -> Cl; _ -> [] end,
    case maps:get(<<"node_stats">>, B, null) of
        St when is_map(St) ->
            Old = np_cluster:node_stats(Node),
            %% Settings > Load balancing > "Mark a server offline after" (XC VM: Offline After)
            Ttl = min(300, max(10, np_util:si(<<"lb_offline_after_s">>, 30))),
            %% full copy in local memory; Valkey keeps the load figures for after a panel restart (next heartbeat brings the rest)
            np_kv:q(["SET", <<"np:node:", NodeB/binary>>, np_util:enc((maps:without([<<"streams">>], St))#{<<"ts">> => Now}), "EX", Ttl]),
            np_cluster:node_put(Node, St#{<<"ts">> => Now}, erlang:monotonic_time(millisecond) + Ttl * 1000),
            ports_moved(Node, Old, St),
            spawn(fun() -> np_db:q("UPDATE servers SET last_seen = now(), status = 'online', stats = $2::jsonb WHERE id = $1",
                                   [Node, np_util:enc(maps:without([<<"streams">>], St))]) end);
        _ -> ok
    end,
    log_closed([C || #{<<"c">> := C} <- Closed], <<"closed">>),
    [np_cache:lput({np_pend, C}, closed) || #{<<"c">> := C} <- Closed, np_cache:lget({np_pend, C}) =:= waiting],
    quality(Node, Alive, is_map(maps:get(<<"node_stats">>, B, null))),
    Kills = np_live:take_kills(Node),
    np_live:refresh([{C, L} || #{<<"c">> := C, <<"l">> := L} <- Alive, not lists:member(C, Kills)]),
    np_live:remove([{C, L} || #{<<"c">> := C, <<"l">> := L} <- Closed]),
    #{<<"kill">> => Kills}.

%% Live Connections > quality square: each viewer's quality as its server measured it (in memory, one map per server:
%% the full heartbeat replaces it, a draining engine's adds to it)
quality(Node, Alive, Full) ->
    Q = maps:from_list([{C, V} || #{<<"c">> := C, <<"q">> := V} <- Alive, is_integer(V)]),
    Old = case np_cache:lget({np_quality, Node}) of M when is_map(M), not Full -> M; _ -> #{} end,
    np_cache:lput({np_quality, Node}, maps:merge(Old, Q)).

with_quality(Rows) ->
    Q = lists:foldl(fun(N, Acc) -> case np_cache:lget({np_quality, N}) of M when is_map(M) -> maps:merge(Acc, M); _ -> Acc end end,
                    #{}, lists:usort([np_util:int(maps:get(<<"node">>, M, 1), 1) || M <- Rows])),
    [M#{<<"quality">> => maps:get(maps:get(<<"conn_id">>, M, <<>>), Q, null)} || M <- Rows].

%% connection history (before the live keys are removed)
log_closed([], _) -> ok;
log_closed(Cids, Reason) ->
    Save = np_util:sb(<<"save_closed_connections">>),
    Ev = np_modules:wants(<<"viewer">>),
    case Save orelse Ev of
        false -> ok;
        true ->
            Rows = np_live:details(Cids),
            _ = Ev andalso viewers_left(Rows, Reason),
            [np_db:q("INSERT INTO connection_log(line_id, node_id, kind, content_id, content_name, ip, ua, fmt, started_at, reason, cc, isp) "
                     "VALUES ($1, $2, $3, $4, $5, $6, $7, $8, to_timestamp($9), $10, $11, $12)",
                     [np_util:int(maps:get(<<"line_id">>, M, 0)), np_util:int(maps:get(<<"node">>, M, 1)), maps:get(<<"type">>, M, <<>>),
                      np_util:int(maps:get(<<"content_id">>, M, 0)), maps:get(<<"content_name">>, M, <<>>), maps:get(<<"ip">>, M, <<>>),
                      maps:get(<<"ua">>, M, <<>>), maps:get(<<"fmt">>, M, <<>>), np_util:int(maps:get(<<"started">>, M, np_util:now())), Reason,
                      maps:get(<<"cc">>, M, <<>>), maps:get(<<"isp">>, M, <<>>)]) || Save, M <- Rows],
            ok
    end.

connections(Owner) ->
    Now = np_util:now(),
    Live = [M#{<<"duration">> => Now - np_util:int(maps:get(<<"started">>, M, Now))} || M <- np_live:all()],
    Rows = case Owner of
               all -> Live;
               Os when is_list(Os) -> OBs = [integer_to_binary(O) || O <- Os], [M || M = #{<<"owner_id">> := X} <- Live, lists:member(X, OBs)];
               O -> OB = integer_to_binary(O), [M || M = #{<<"owner_id">> := X} <- Live, X =:= OB]
           end,
    Names = names([np_util:int(maps:get(<<"line_id">>, M)) || M <- Rows]),
    lists:sort(fun(A, B) -> maps:get(<<"duration">>, A) =< maps:get(<<"duration">>, B) end,
               with_quality([M#{<<"username">> => U, <<"line_type">> => T, <<"is_restreamer">> => R} || M <- Rows, {U, T, R} <- [maps:get(np_util:int(maps:get(<<"line_id">>, M)), Names, {<<"?">>, <<"direct">>, false})]])).

%% username + XUI connection type of each line: MAG / Enigma2 box, trial, or direct; restreamer line or client
names([]) -> #{};
names(Ids) ->
    maps:from_list([{I, {N, case {D, Tr} of {K, _} when is_binary(K) -> K; {_, true} -> <<"trial">>; _ -> <<"direct">> end, Rs =:= true}}
                    || #{<<"id">> := I, <<"username">> := N, <<"dev">> := D, <<"is_trial">> := Tr, <<"is_restreamer">> := Rs}
                           <- np_db:rows("SELECT id, username, is_trial, is_restreamer, (SELECT kind FROM devices WHERE line_id = lines.id LIMIT 1) AS dev FROM lines WHERE id = ANY($1::bigint[])", [lists:usort(Ids)])]).

kill(Cid) ->
    Node = case np_live:field(Cid, <<"node">>) of N when is_binary(N), N =/= <<>> -> N; _ -> <<"1">> end,
    np_live:kill_mark(Node, Cid),
    np_sync:push(np_util:int(Node, 1), #{t => kill, ids => [Cid], ttl => 15}),
    np_kv:q(["SET", <<"np:kill:", Cid/binary>>, "1", "EX", 15]),
    log_closed([Cid], <<"killed">>),
    np_live:forget(Cid),
    ok.

kill_line(Lid) ->
    [kill(C) || C <- np_live:line_cids(Lid)],
    ok.

%% Manage Lines (?boxes=hide): the lines of MAG boxes are listed on the MAG page only, like XUI
box_scope(<<"lines">>, Req) ->
    case maps:get(<<"boxes">>, np_util:qs(Req), <<>>) of
        <<"hide">> -> [{"NOT EXISTS (SELECT 1 FROM devices d WHERE d.line_id = t.id AND d.kind = 'mag')", none}];
        _ -> []
    end;
box_scope(_, _) -> [].

%% add live connection counts to a lines list response, and (Geo) the IP, country and ISP of each line's newest connection
with_active(J, Geo) ->
    M = json:decode(J),
    Rows = maps:get(<<"rows">>, M, []),
    Ids = [maps:get(<<"id">>, R) || R <- Rows],
    Counts = np_live:counts(Ids),
    {Live, Wa} = case Geo of true -> {np_live:peek(Ids), watching(Ids)}; false -> {[null || _ <- Ids], [[] || _ <- Ids]} end,
    np_util:enc(M#{<<"rows">> => [dns(R#{<<"active_cons">> => C, <<"live">> => L, <<"watching">> => W})
                                  || {R, C, {L, W}} <- lists:zip3(Rows, Counts, lists:zip(Live, Wa))]}).

%% what each line watches now (XUI Manage Lines): channel / movie / episode, server, seconds since it started
watching(Ids) ->
    Ws = np_live:watching(Ids),
    Srv = case lists:append(Ws) of
              [] -> #{};
              _ -> maps:from_list([{I, N} || #{<<"id">> := I, <<"name">> := N} <- np_db:rows("SELECT id, name FROM servers", [])])
          end,
    Now = np_util:now(),
    [[#{<<"type">> => maps:get(<<"type">>, C, <<>>), <<"name">> => maps:get(<<"content_name">>, C, <<>>), <<"fmt">> => maps:get(<<"fmt">>, C, <<>>),
        <<"server">> => maps:get(np_util:int(maps:get(<<"node">>, C, 1), 1), Srv, null),
        <<"secs">> => max(0, Now - np_util:int(maps:get(<<"started">>, C, Now), Now))} || C <- lists:sublist(W, 5)] || W <- Ws].

%% the reseller's own domain as a full address (scheme and port) for its lines' playlist links
dns(#{<<"owner_dns">> := D} = R) when is_binary(D), D =/= <<>> -> R#{<<"owner_dns">> => np_reseller:dns_base(D)};
dns(R) -> R.
