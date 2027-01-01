-module(np_crud).
-export([restart_win/1, spec/1, list/3, get/3, create/2, create/3, update/4, update/5, delete/3, bulk_set/4, status_sql/2, add/3, where_sql/1, where_qs/3]).

%% resource specs: table, writable cols, search cols, filter cols, default order, extra select, fixed scope
spec(<<"categories">>) ->
    #{t => "categories", cols => [kind, name, sort, epg_source_id, is_adult], search => [id, name], filters => [kind], order => "t.kind, t.sort, t.name",
      extra => ", (SELECT name FROM epg_sources WHERE id = t.epg_source_id) AS epg_source_name, "
               "(SELECT count(*) FROM streams WHERE category_id = t.id AND epg_auto = 'review' AND epg_channel_id = '') AS epg_review, (CASE t.kind WHEN 'live' THEN (SELECT count(*) FROM streams WHERE category_id = t.id OR t.id = ANY(category_ids)) "
               "WHEN 'movie' THEN (SELECT count(*) FROM movies WHERE category_id = t.id OR t.id = ANY(category_ids)) "
               "ELSE (SELECT count(*) FROM series WHERE category_id = t.id OR t.id = ANY(category_ids)) END) AS items"};
spec(<<"streams">>) ->
    #{t => "streams", cols => [name, category_id, sources, proxy_id, user_agent, headers, epg_channel_id, epg_source_id, epg_lang, logo, always_on, enabled, sort, notes, server_ids,
                         server_tree, tree_fallback, tv_archive, tv_archive_days, archive_server_id, drm_keys, stream_type, playlist, tracks, auto_restart, source_proxy,
                         sync_name, sync_logo, provider_id, provider_ref, category_ids, overlay, feed_ids],
      search => [id, name, notes, epg_channel_id, sources], filters => [enabled, provider_id, stream_type], order => "t.sort, t.id", hide => [<<"drm_keys">>],
      extra_qs => fun restart_cols/1, sort_extra => [<<"restarts">>, <<"failures">>, <<"category_name">>], sort_fun => fun stream_sort/3,
      match_fun => fun source_match/2,
      conds => [cat_cond(), problem_cond(), {<<"server_id">>, fun(<<"none">>) -> {"cardinality(t.server_ids) = 0", none}; (V) -> {"?::bigint = ANY(t.server_ids)", np_util:int(V)} end},
                {<<"state">>, fun(<<"on_demand">>) -> {"NOT t.always_on", none}; (<<"timeshift">>) -> {"t.tv_archive", none};
                                 (<<"looping">>) -> {"t.stream_type = 'created'", none}; (<<"has_epg">>) -> {"t.epg_channel_id <> ''", none};
                                 (<<"no_epg">>) -> {"t.epg_channel_id = ''", none}; (_) -> skip end}],
      extra => ", (SELECT name FROM categories WHERE id = t.category_id) AS category_name, (SELECT name FROM source_proxies WHERE id = t.proxy_id) AS proxy_name, "
               %% EPG column, like XC VM: available (programmes now or ahead) | empty (linked, nothing ahead) | none
               "(CASE WHEN t.epg_channel_id = '' THEN 'none' WHEN EXISTS (SELECT 1 FROM epg_programmes p WHERE p.channel_id = t.epg_channel_id "
               "AND (t.epg_source_id IS NULL OR p.source_id = t.epg_source_id) AND p.start_at > now() - interval '1 day' AND p.stop_at > now()) "
               "THEN 'available' ELSE 'empty' END) AS epg_state, "
               "coalesce(cardinality(regexp_split_to_array(nullif(btrim(t.drm_keys), ''), '[[:space:],;]+')), 0) AS drm_key_count, "
               "(SELECT name FROM providers WHERE id = t.provider_id) AS provider_name, (SELECT min(id) FROM recordings WHERE movie_id = t.id) AS recording_id, "
               %% the registered provider of each source (same host, the provider account first)
               "ARRAY(SELECT coalesce((SELECT p.name FROM providers p WHERE lower(substring(x.u FROM '^[A-Za-z]+://([^/?#]+)')) = lower(substring(p.url FROM '^(?:[A-Za-z]+://)?([^/?#]+)')) "
               "ORDER BY (position('/' || nullif(p.username, '') || '/' IN x.u) > 0) IS TRUE DESC, p.id LIMIT 1), '') FROM unnest(t.sources) WITH ORDINALITY x(u, n) ORDER BY x.n) AS source_providers, (t.drm_keys <> '') AS clearkey"};
spec(<<"movies">>) ->
    #{t => "movies", cols => [name, category_id, source, container, proxy_id, user_agent, headers, poster, plot, year, rating, duration_min, genre, enabled, subtitles,
                        tmdb_id, original_name, backdrop, trailer, cast_names, director, release_date, country, age_rating, tmdb_language, category_ids, direct_source,
                        server_id, server_ids, provider_id, provider_ref],
      search => [id, name, source], filters => [enabled, provider_id, watch_folder_id, server_id], order => "t.id DESC", conds => [cat_cond()], sort_fun => vod_sort(<<"movies">>),
      extra => ", (SELECT name FROM categories WHERE id = t.category_id) AS category_name, (SELECT name FROM servers WHERE id = t.server_id) AS server_name, "
               "(SELECT name FROM providers WHERE id = t.provider_id) AS provider_name, jsonb_array_length(CASE WHEN jsonb_typeof(t.audio_tracks) = 'array' THEN t.audio_tracks ELSE '[]' END) AS audio_count, "
               "ARRAY(SELECT x->>'lang' FROM jsonb_array_elements(CASE WHEN jsonb_typeof(t.audio_tracks) = 'array' THEN t.audio_tracks ELSE '[]' END) x) AS audio_langs"};
spec(<<"series">>) ->
    #{t => "series", cols => [name, category_id, poster, plot, year, rating, genre, enabled, tmdb_id, original_name, backdrop, trailer, cast_names, director,
                        release_date, country, age_rating, episode_run_time, tmdb_language, category_ids, provider_id, provider_ref],
      search => [id, name, year], filters => [enabled], order => "t.id DESC", conds => [cat_cond()], sort_fun => vod_sort(<<"series">>),
      extra => ", (SELECT name FROM categories WHERE id = t.category_id) AS category_name, (SELECT count(*) FROM episodes WHERE series_id = t.id) AS episode_count"};
spec(<<"episodes">>) ->
    #{t => "episodes", cols => [series_id, season, episode, title, source, container, proxy_id, plot, duration_min, enabled, subtitles, image, rating, release_date, direct_source, server_id, server_ids],
      search => [id, title, source], filters => [series_id, season, enabled, container], order => "t.season, t.episode", sort_fun => vod_sort(<<"episodes">>),
      conds => [{<<"server">>, fun(<<"none">>) -> {"t.server_id IS NULL AND t.server_ids = '{}'", none};
                                  (V) -> {"?::bigint = ANY(t.server_ids || t.server_id)", np_util:int(V)} end},
                %% Mass edit > Episodes: by the category (main or extra) or the bouquet of their series
                {<<"category_id">>, fun(<<"none">>) -> {"t.series_id IN (SELECT id FROM series WHERE category_id IS NULL)", none};
                                       (V) -> {"t.series_id IN (SELECT id FROM series WHERE ?::bigint = ANY(category_id || category_ids))", np_util:int(V)} end},
                {<<"bouquet_id">>, fun(<<"none">>) -> {"NOT EXISTS (SELECT 1 FROM bouquets b WHERE t.series_id = ANY(b.series_ids))", none};
                                      (V) -> {"t.series_id IN (SELECT unnest(series_ids) FROM bouquets WHERE id = ?::bigint)", np_util:int(V)} end}],
      extra => ", (SELECT name FROM series WHERE id = t.series_id) AS series_name, "
               "ARRAY(SELECT name FROM servers s WHERE s.id = ANY(t.server_ids || t.server_id) ORDER BY s.id) AS server_names"};
spec(<<"recordings">>) ->
    #{t => "recordings", cols => [stream_id, server_id, title, description, start_at, end_at, category_id, bouquet_ids],
      search => [id, title], filters => [status, stream_id], order => "t.start_at DESC",
      extra => ", (SELECT name FROM streams WHERE id = t.stream_id) AS stream_name, (SELECT name FROM servers WHERE id = t.server_id) AS server_name"};
spec(<<"bouquets">>) ->
    #{t => "bouquets", cols => [name, live_ids, movie_ids, series_ids, live_cats, movie_cats, series_cats], search => [id, name], filters => [], order => "t.id",
      extra => ", cardinality(t.live_ids) AS live_count, cardinality(t.movie_ids) AS movie_count, cardinality(t.series_ids) AS series_count"};
spec(<<"packages">>) ->
    #{t => "packages", cols => [name, is_trial, duration_months, duration_days, trial_hours, max_connections, bouquet_ids, default_bouquet_ids, allowed_formats, credit_cost, enabled, forced_country],
      search => [id, name], filters => [is_trial, enabled], order => "t.is_trial DESC, t.credit_cost, t.id", extra => ""};
spec(<<"lines">>) ->
    #{t => "lines", cols => [username, password, owner_id, package_id, expires_at, max_connections, bouquet_ids, allowed_formats, is_trial, enabled, lock_ip, lock_ua, notes, is_restreamer,
                               force_server_id, isp_lock, isp_asn, isp_name, admin_notes, contact, app_message, force_proxy, forced_country],
      search => [id, username, password, notes, contact, max_connections, "to_char(t.expires_at, 'YYYY-MM-DD')"], filters => [owner_id, is_trial, enabled, package_id, is_restreamer], order => "t.id DESC",
      sort_fun => fun line_sort/3,
      extra => ", (SELECT username FROM users WHERE id = t.owner_id) AS owner_name, (SELECT dns FROM users WHERE id = t.owner_id) AS owner_dns, "
               "(SELECT name FROM packages WHERE id = t.package_id) AS package_name"};
spec(<<"resellers">>) ->
    #{t => "users", cols => [username, group_id, parent_id, enabled, email, notes, dns, package_prices, can_set_forced_country], search => [id, username, email, notes, dns], filters => [enabled, group_id, parent_id],
      order => "t.id DESC", scope => [{"t.role = 'reseller'", none}], hide => [<<"password_hash">>, <<"api_key">>, <<"totp_secret">>],
      extra => ", (SELECT count(*) FROM lines WHERE owner_id = t.id) AS line_count, "
               "(SELECT count(*) FROM lines WHERE owner_id = t.id AND enabled AND (expires_at IS NULL OR expires_at > now())) AS active_lines, "
               "(SELECT name FROM member_groups WHERE id = t.group_id) AS group_name, (SELECT username FROM users p WHERE p.id = t.parent_id) AS parent_name, "
               "(SELECT count(*) FROM users c WHERE c.parent_id = t.id) AS sub_count"};
spec(<<"admins">>) ->
    #{t => "users", cols => [username, group_id, enabled, email, notes], search => [id, username, email, notes], filters => [enabled, group_id],
      order => "t.id", scope => [{"t.role = 'admin'", none}], hide => [<<"password_hash">>, <<"api_key">>, <<"totp_secret">>],
      extra => ", (SELECT name FROM member_groups WHERE id = t.group_id) AS group_name, (t.totp_secret IS NOT NULL) AS two_step"};
spec(<<"groups">>) ->
    #{t => "member_groups", cols => [name, is_admin, permissions, package_ids, subgroup_ids, trials_allowed, trials_period, min_trial_credits,
                                    subreseller_price, min_username_length, min_password_length, notice],
      search => [id, name], filters => [is_admin], order => "t.is_admin DESC, t.id",
      extra => ", (SELECT count(*) FROM users WHERE group_id = t.id) AS members"};
spec(<<"access_codes">>) ->
    #{t => "access_codes", cols => [code, kind, group_ids, whitelist, enabled, notes], search => [id, code, notes], filters => [kind, enabled],
      order => "t.kind, t.id", extra => ""};
spec(<<"api_codes">>) ->
    #{t => "api_codes", cols => [code, kind, whitelist, enabled, notes], search => [id, code, notes], filters => [kind, enabled],
      order => "t.kind, t.id", hide => [], extra => ""};
spec(<<"proxies">>) ->
    #{t => "source_proxies", cols => [name, url, enabled, notes, group_id], search => [id, name, url, notes], filters => [enabled, group_id], order => "t.id",
      extra => ", (SELECT name FROM proxy_groups WHERE id = t.group_id) AS group_name"};
spec(<<"proxy_groups">>) ->
    #{t => "proxy_groups", cols => [name, notes], search => [id, name, notes], filters => [], order => "lower(t.name), t.id",
      extra => ", ARRAY(SELECT id FROM source_proxies WHERE group_id = t.id ORDER BY id) AS proxy_ids, "
               "ARRAY(SELECT name FROM source_proxies WHERE group_id = t.id ORDER BY id) AS proxy_names, "
               "(SELECT count(*) FROM source_proxies WHERE group_id = t.id AND enabled) AS enabled_count"};
spec(<<"proxy_regions">>) ->
    #{t => "proxy_regions", cols => [name, countries, enabled, proxy_ids, relay_ids, notes], search => [id, name, notes], filters => [enabled], order => "t.id", extra => ""};
spec(<<"proxy_relays">>) ->
    #{t => "proxy_relays", cols => [name, url, kind, check_msg, enabled, notes], search => [id, name, url, notes], filters => [kind, enabled], order => "t.id", extra => ""};
spec(<<"providers">>) ->
    #{t => "providers", hide => [<<"password_hash">>, <<"password">>], cols => [name, kind, url, username, password, proxy_id, user_agent, output, enabled, notes], search => [name, url, username],
      filters => [enabled], order => "t.id",
      extra => ", (SELECT count(*) FROM streams WHERE provider_id = t.id) AS live_count, (SELECT count(*) FROM movies WHERE provider_id = t.id) AS movie_count, "
               "(SELECT count(*) FROM series WHERE provider_id = t.id) AS series_count, (SELECT name FROM source_proxies WHERE id = t.proxy_id) AS proxy_name"};
spec(<<"watch_folders">>) ->
    #{t => "watch_folders", cols => [name, server_id, path, kind, category_id, fb_category_id, bouquet_ids, fb_bouquet_ids, language, use_tmdb, scan_minutes, enabled,
                                     extensions, check_files, delete_missing, ignore_no_match, fallback_title, duplicate_tmdb, auto_upgrade, auto_subtitles, once, tvdb_fallback, recursive,
                                     audio_lang, audio_split, plex_mode, plex_url, plex_token, plex_section, plex_from, plex_to],
      search => [id, name, path], filters => [server_id, kind, enabled], order => "t.id", hide => [<<"plex_token">>],
      extra => ", (SELECT name FROM servers WHERE id = t.server_id) AS server_name, (SELECT name FROM categories WHERE id = t.category_id) AS category_name, (t.plex_token <> '') AS plex_has_token, "
               "(SELECT name FROM categories WHERE id = t.fb_category_id) AS fb_category_name, "
               "(SELECT count(*) FROM genre_map WHERE kind = t.kind AND category_id IS NOT NULL) AS genres_mapped, "
               "(CASE t.kind WHEN 'movie' THEN (SELECT count(*) FROM movies WHERE watch_folder_id = t.id) ELSE (SELECT count(*) FROM episodes WHERE watch_folder_id = t.id) END) AS item_count, "
               "(SELECT count(*) FROM watch_logs WHERE folder_id = t.id AND status NOT IN ('imported', 'upgraded', 'linked', 'deleted', 'removed')) AS problem_count"};
spec(<<"watch_logs">>) ->
    #{t => "watch_logs", cols => [], search => [path, title, detail], filters => [folder_id, status, kind], order => "t.updated_at DESC, t.id DESC",
      extra => ", (SELECT name FROM watch_folders WHERE id = t.folder_id) AS folder_name"};
spec(<<"epg_sources">>) ->
    #{t => "epg_sources", cols => [name, url, enabled, days_keep, offset_min], search => [id, name, url], filters => [enabled], order => "t.id",
      extra => ", (SELECT count(*) FROM epg_channels WHERE source_id = t.id) AS channel_count"};
spec(<<"security_events">>) ->
    #{t => "security_events", cols => [ip, kind, action, server_id, country, hits, last_at], search => [ip, path, ua, detail, rule],
      filters => [kind, action, server_id], order => "t.last_at DESC", hide => [],
      extra => ", (SELECT name FROM servers WHERE id = t.server_id) AS server_name"};
spec(_) -> undefined.

%% where-builder: fragments use ? placeholders
add(Frag, none, {W, P}) -> {[Frag | W], P};
add(Frag, V, {W, P}) ->
    N = integer_to_list(length(P) + 1),
    {[lists:flatten(string:replace(Frag, "?", "$" ++ N, all)) | W], P ++ [V]}.

search_col(C) when is_atom(C) -> "t." ++ atom_to_list(C) ++ "::text";
search_col(S) -> S.

%% line-like status (lines, or the line of a box): XUI filter names
status_sql(A, <<"active">>) -> A ++ ".enabled AND (" ++ A ++ ".expires_at IS NULL OR " ++ A ++ ".expires_at > now())";
status_sql(A, <<"disabled">>) -> "NOT " ++ A ++ ".enabled";
status_sql(A, <<"expired">>) -> A ++ ".expires_at < now()";
status_sql(A, <<"trial">>) -> A ++ ".is_trial";
status_sql(A, <<"expiring">>) -> A ++ ".expires_at > now() AND " ++ A ++ ".expires_at <= now() + interval '14 days'";
status_sql(A, <<"ministra">>) -> "EXISTS (SELECT 1 FROM devices d WHERE d.line_id = " ++ A ++ ".id AND d.kind = 'mag')";
%% Online now (XUI): at least one live connection
status_sql(A, <<"online">>) ->
    case np_live:online_lines() of
        [] -> "FALSE";
        Ls -> A ++ ".id = ANY('{" ++ string:join([integer_to_list(L) || L <- Ls], ",") ++ "}'::bigint[])"
    end;
status_sql(_, _) -> none.

where_sql({W, P}) -> {case W of [] -> "TRUE"; _ -> string:join(lists:reverse(W), " AND ") end, P}.

where(Spec, Req, Scope) -> where_qs(Spec, np_util:qs(Req), Scope).

%% same filters as the list query, from a map (mass edit "everything that matches")
where_qs(Spec, Qs, Scope) ->
    Acc0 = lists:foldl(fun({F, V}, A) -> add(F, V, A) end, {[], []}, maps:get(scope, Spec, []) ++ Scope),
    Acc1 = case maps:get(<<"q">>, Qs, <<>>) of
               Q when is_binary(Q), Q =/= <<>> ->
                   Ors = string:join([search_col(C) ++ " ILIKE ?" || C <- maps:get(search, Spec)], " OR "),
                   add("(" ++ Ors ++ ")", <<"%", Q/binary, "%">>, Acc0);
               _ -> Acc0
           end,
    %% "none" = not set (No category, Admin as owner, top-level reseller...)
    Acc2 = lists:foldl(fun(F, A) ->
                case maps:get(atom_to_binary(F), Qs, <<>>) of
                    <<"none">> -> add("t." ++ atom_to_list(F) ++ " IS NULL", none, A);
                    V when is_binary(V), V =/= <<>> -> add("t." ++ atom_to_list(F) ++ "::text = ?", V, A);
                    _ -> A
                end
           end, Acc1, maps:get(filters, Spec)),
    Acc3 = case status_sql("t", maps:get(<<"status">>, Qs, <<>>)) of none -> Acc2; S -> add(S, none, Acc2) end,
    Acc4 = lists:foldl(fun({K, Fun}, A) ->
                case maps:get(K, Qs, <<>>) of
                    V when is_binary(V), V =/= <<>> ->
                        R = case erlang:fun_info(Fun, arity) of {arity, 2} -> Fun(V, Qs); _ -> Fun(V) end,
                        case R of skip -> A; {Frag, Pv} -> add(Frag, Pv, A) end;
                    _ -> A
                end
           end, Acc3, maps:get(conds, Spec, [])),
    where_sql(Acc4).

cols_sql(Cols) -> string:join([atom_to_list(C) || C <- Cols], ", ").

hide(Spec) -> [[" - '", H, "'"] || H <- maps:get(hide, Spec, [<<"password_hash">>])].

%% Live streams > Restarts: times the source dropped and the engine reconnected (all servers), failed attempts, over 1 h / 24 h / 7 days
restart_win(Qs) ->
    case maps:get(<<"restarts_window">>, Qs, np_db:setting(<<"restart_window">>)) of
        <<"1h">> -> "1 hour";
        <<"7d">> -> "7 days";
        _ -> "24 hours"
    end.

restart_count(Kind, Qs) ->
    ["(SELECT count(*) FROM stream_log l WHERE l.stream_id = t.id AND l.kind = '", Kind, "' AND l.created_at > now() - interval '", restart_win(Qs), "')"].

restart_warn() -> max(np_util:int(np_db:setting(<<"restart_warn">>), 10), 1).

%% Online in colour: only the restarts / failed attempts of the last hours (Settings > Streaming), not the whole Restarts window
online_hours() -> min(max(np_util:int(np_db:setting(<<"online_colour_hours">>), 3), 1), 48).

recent_count(Kind, H) ->
    ["(SELECT count(*) FROM stream_log l WHERE l.stream_id = t.id AND l.kind = '", Kind, "' AND l.created_at > now() - interval '", H, " hours')"].

restart_cols(Qs) ->
    H = integer_to_list(online_hours()),
    Lv = fun(K, D) -> integer_to_list(max(np_util:int(np_db:setting(K), D), 1)) end,
    [", ", restart_count("restart", Qs), " AS restarts, ", restart_count("fail", Qs), " AS failures, ", integer_to_list(restart_warn()), " AS restart_warn, ",
     recent_count("restart", H), " AS recent_restarts, ", recent_count("fail", H), " AS recent_failures, ", H, " AS online_hours, ",
     Lv(<<"online_yellow">>, 2), " AS online_yellow, ", Lv(<<"online_orange">>, 5), " AS online_orange"].

%% Live streams: every column sorts; viewers / bitrate / uptime / status / source come from the engines (passed as one jsonb)
stream_sort(K, Dir, I) ->
    L = ["($", integer_to_list(I), "::jsonb -> t.id::text)"],
    Num = fun(F) -> {["coalesce((", L, " ->> '", F, "')::numeric, 0)", Dir, ", t.id"], [live_stats()]} end,
    case K of
        <<"viewers">> -> Num("viewers");
        <<"bps">> -> Num("bps");
        <<"uptime">> -> Num("uptime");
        %% the slowest first (ascending), channels without a speed (not playing) last
        <<"speed">> -> {["(", L, " ->> 'speed')::numeric", Dir, " NULLS LAST, t.id"], [live_stats()]};
        <<"source">> -> {["coalesce((", L, " ->> 'source')::int, 0)", Dir, ", cardinality(t.sources)", Dir, ", t.id"], [live_stats()]};
        %% down, connecting, online, idle, stopped, disabled: the channels in trouble first
        <<"status">> -> {["CASE WHEN NOT t.enabled THEN 5 WHEN t.stopped AND t.always_on THEN 4 ELSE CASE ", L, " ->> 'status' WHEN 'down' THEN 0 "
                          "WHEN 'connecting' THEN 1 WHEN 'online' THEN 2 ELSE 3 END END", Dir, ", t.id"], [live_stats()]};
        <<"servers">> -> {["(SELECT string_agg(s.name, ', ' ORDER BY x.n) FROM unnest(t.server_ids) WITH ORDINALITY x(i, n) JOIN servers s ON s.id = x.i)",
                           Dir, " NULLS LAST, t.id"], []};
        <<"mode">> -> {["t.always_on", Dir, ", t.tv_archive", Dir, ", t.id"], []};
        _ -> none
    end.

live_stats() ->
    np_util:enc(maps:map(fun(_, V) -> maps:with([<<"status">>, <<"viewers">>, <<"bps">>, <<"uptime">>, <<"source">>, <<"speed">>], V) end, np_stats:streams())).

%% Live streams searched by a source address (abc.xyz or abc.xyz:8080, XUI's DNS): the channels playing it now first
%% (source_match 0), then the others; source_match N: it is their source N, null: found by something else (the search
%% itself already finds every channel with it in a source)
source_match(Qs, I) ->
    Q = string:lowercase(string:trim(maps:get(<<"q">>, Qs, <<>>))),
    case re:run(Q, "^[a-z0-9-]+(\\.[a-z0-9-]+)+(:[0-9]{1,5})?$") of
        nomatch -> none;
        _ ->
            Now = maps:fold(fun(K, #{<<"status">> := <<"online">>, <<"source">> := S}, A) when is_integer(S), S > 0 -> A#{K => S};
                               (_, _, A) -> A end, #{}, np_stats:streams()),
            Cur = ["coalesce(($", integer_to_list(I), "::jsonb ->> t.id::text)::int, 0)"],
            Pat = ["$", integer_to_list(I + 1), "::text"],
            Playing = ["coalesce(", Cur, " > 0 AND ", authority(["t.sources[", Cur, "]"]), " LIKE ", Pat, ", false)"],
            {[", CASE WHEN ", Playing, " THEN 0 ELSE (SELECT min(x.n) FROM unnest(t.sources) WITH ORDINALITY x(u, n) WHERE ",
              authority("x.u"), " LIKE ", Pat, ") END AS source_match"],
             [Playing, " DESC, "], [np_util:enc(Now), <<"%", Q/binary, "%">>]}
    end.

%% host[:port] of a source URL, lower case, without the user:password@
authority(U) -> ["lower(substring(", U, " FROM '^[A-Za-z][A-Za-z0-9+.-]*://(?:[^/?#@]*@)?([^/?#]+)'))"].

%% "Problem channels": at the warning level of restarts or failed attempts in the window
problem_cond() ->
    {<<"problem">>, fun(_, Qs) ->
        W = integer_to_list(restart_warn()),
        {lists:flatten(io_lib:format("(~s >= ~s OR ~s >= ~s)", [iolist_to_binary(restart_count("restart", Qs)), W, iolist_to_binary(restart_count("fail", Qs)), W])), none}
    end}.

%% a movie / series is in its main category and its extra ones (XC VM / XUI: several categories per title)
cat_cond() ->
    {<<"category_id">>, fun(<<"none">>) -> {"t.category_id IS NULL", none}; (V) -> {"?::bigint = ANY(t.category_id || t.category_ids)", np_util:int(V)} end}.

%% ids_only=1 (bulk bar > Select all): every id the search and filters match, on every page
list(Spec, Req, Scope) ->
    {W, P} = where(Spec, Req, Scope),
    case np_util:qv(Req, <<"ids_only">>) of
        <<"1">> -> np_db:json(iolist_to_binary(["SELECT json_build_object('ids', coalesce((SELECT json_agg(t.id ORDER BY t.id) FROM ", maps:get(t, Spec),
                                                " t WHERE ", W, "), '[]'::json))"]), P);
        _ -> page(Spec, Req, W, P)
    end.

page(Spec, Req, W, P) ->
    Per = min(max(np_util:int(np_util:qv(Req, <<"per_page">>), 50), 1), 5000),
    Page = max(np_util:int(np_util:qv(Req, <<"page">>), 1), 1),
    SortCols = [atom_to_binary(C) || C <- maps:get(cols, Spec)] ++ [<<"id">>, <<"created_at">>, <<"credits">>, <<"last_seen">>],
    Dir = case np_util:qv(Req, <<"dir">>) of <<"desc">> -> " DESC"; _ -> " ASC" end,
    Def = {maps:get(order, Spec), []},
    {Order, SortP} = case np_util:qv(Req, <<"sort">>) of
                         undefined -> Def;
                         S -> case {lists:member(S, SortCols), lists:member(S, maps:get(sort_extra, Spec, []))} of
                                  {true, _} -> {"t." ++ binary_to_list(S) ++ Dir ++ " NULLS LAST", []};
                                  %% computed columns (restart count of the live streams)
                                  {_, true} -> {binary_to_list(S) ++ Dir ++ " NULLS LAST, t.id", []};
                                  _ -> case maps:find(sort_fun, Spec) of
                                           {ok, SF} -> case SF(S, Dir, length(P) + 3) of none -> any_sort(Spec, S, Dir, Def); R -> R end;
                                           error -> any_sort(Spec, S, Dir, Def)
                                       end
                              end
                     end,
    T = maps:get(t, Spec),
    N = length(P),
    {MSel, MOrd, MP} = case maps:find(match_fun, Spec) of
                           {ok, MF} -> case MF(np_util:qs(Req), N + 3 + length(SortP)) of none -> {"", "", []}; M -> M end;
                           error -> {"", "", []}
                       end,
    Extra = [maps:get(extra, Spec), case maps:find(extra_qs, Spec) of {ok, XF} -> XF(np_util:qs(Req)); error -> "" end, MSel],
    Sql = ["SELECT json_build_object('total', (SELECT count(*) FROM ", T, " t WHERE ", W, "), 'rows', coalesce((SELECT json_agg(to_jsonb(y)", hide(Spec), ") FROM (",
           "SELECT t.* ", Extra, " FROM ", T, " t WHERE ", W, " ORDER BY ", MOrd, Order,
           " LIMIT $", integer_to_list(N + 1), " OFFSET $", integer_to_list(N + 2), ") y), '[]'::json))"],
    np_db:json(iolist_to_binary(Sql), P ++ [Per, (Page - 1) * Per] ++ SortP ++ MP).

%% every column of a list sorts: any column of its table (never a hidden one) or any computed column of the list
any_sort(Spec, S, Dir, Def) ->
    Hidden = maps:get(hide, Spec, [<<"password_hash">>]),
    Cols = [C || #{<<"c">> := C} <- np_db:rows("SELECT column_name::text AS c FROM information_schema.columns WHERE table_schema = 'public' AND table_name = $1",
                                                [list_to_binary(maps:get(t, Spec))])],
    Extra = iolist_to_binary(maps:get(extra, Spec, "")),
    Alias = case re:run(Extra, "\\bAS ([a-z_][a-z0-9_]*)\\s*(?=,|$)", [global, {capture, [1], binary}]) of {match, Ms} -> lists:append(Ms); nomatch -> [] end,
    case {lists:member(S, Cols) andalso not lists:member(S, Hidden), lists:member(S, Alias)} of
        {true, _} -> {"t." ++ binary_to_list(S) ++ Dir ++ " NULLS LAST, t.id", []};
        {_, true} -> {binary_to_list(S) ++ Dir ++ " NULLS LAST, t.id", []};
        _ -> Def
    end.

%% Lines: Status (active, trial, expired, disabled) and Conn. (connections now)
line_sort(<<"status">>, Dir, _) ->
    {["CASE WHEN NOT t.enabled THEN 3 WHEN t.expires_at < now() THEN 2 WHEN t.is_trial THEN 1 ELSE 0 END", Dir, ", t.expires_at", Dir, " NULLS LAST, t.id"], []};
line_sort(<<"conns">>, Dir, I) ->
    N = lists:foldl(fun(#{<<"line_id">> := L}, M) -> maps:update_with(np_util:int(L, 0), fun(X) -> X + 1 end, 1, M); (_, M) -> M end, #{}, np_live:all()),
    {["coalesce(($", integer_to_list(I), "::jsonb ->> t.id::text)::int, 0)", Dir, ", t.max_connections", Dir, ", t.id"],
     [np_util:enc(maps:from_list([{integer_to_binary(K), V} || {K, V} <- maps:to_list(N)]))]};
line_sort(_, _, _) -> none.

%% Movies / Series / Episodes: Viewers (who watches now, like XUI)
vod_sort(Kind) ->
    fun(<<"viewers">>, Dir, I) -> {["coalesce(($", integer_to_list(I), "::jsonb ->> t.id::text)::int, 0)", Dir, ", t.id"], [np_util:enc(maps:get(Kind, np_audio:viewers()))]};
       (_, _, _) -> none end.

get(Spec, Id, Scope) ->
    {W, P} = lists:foldl(fun({F, V}, A) -> add(F, V, A) end, {[], []}, maps:get(scope, Spec, []) ++ Scope),
    N = integer_to_list(length(P) + 1),
    Wh = string:join(lists:reverse(W) ++ ["t.id = $" ++ N], " AND "),
    np_db:json(iolist_to_binary(["SELECT to_jsonb(y)", hide(Spec), " FROM (SELECT t.* ", maps:get(extra, Spec, ""), " FROM ", maps:get(t, Spec), " t WHERE ", Wh, ") y"]), P ++ [Id]).

present(Spec, Body) -> [C || C <- maps:get(cols, Spec), maps:is_key(atom_to_binary(C), Body)].

create(Spec, Body) -> create(Spec, Body, []).
create(Spec, Body, Extra) ->
    Cols = present(Spec, Body) ++ Extra,
    T = maps:get(t, Spec),
    case Cols of
        [] -> {error, no_fields};
        _ ->
            C = cols_sql(Cols),
            np_db:json(iolist_to_binary(["INSERT INTO ", T, " (", C, ") SELECT ", C, " FROM jsonb_populate_record(NULL::", T,
                                         ", $1::jsonb) RETURNING to_jsonb(", T, ".*)", hide(Spec)]), [np_util:enc(Body)])
    end.

update(Spec, Id, Body, Scope) -> update(Spec, Id, Body, Scope, []).
update(Spec, Id, Body, Scope, Extra) ->
    Cols = present(Spec, Body) ++ Extra,
    T = maps:get(t, Spec),
    case Cols of
        [] -> get(Spec, Id, Scope);
        _ ->
            Set = string:join([atom_to_list(Cl) ++ " = r." ++ atom_to_list(Cl) || Cl <- Cols], ", "),
            {W, P} = lists:foldl(fun({F, V}, A) -> add(F, V, A) end, {[], [np_util:enc(Body), Id]}, maps:get(scope, Spec, []) ++ Scope),
            Wh = string:join(["t.id = $2" | lists:reverse(W)], " AND "),
            np_db:json(iolist_to_binary(["UPDATE ", T, " t SET ", Set, " FROM jsonb_populate_record(NULL::", T, ", $1::jsonb) r WHERE ", Wh,
                                         " RETURNING to_jsonb(t)", hide(Spec)]), P)
    end.

delete(Spec, Ids, Scope) ->
    {W, P} = lists:foldl(fun({F, V}, A) -> add(F, V, A) end, {[], [Ids]}, maps:get(scope, Spec, []) ++ Scope),
    Wh = string:join(["id = ANY($1::bigint[])" | [lists:flatten(string:replace(X, "t.", "", all)) || X <- lists:reverse(W)]], " AND "),
    case np_db:q(iolist_to_binary(["DELETE FROM ", maps:get(t, Spec), " WHERE ", Wh]), P) of
        {ok, N} -> {ok, N};
        E -> E
    end.

bulk_set(Spec, Ids, SetSql, Scope) ->
    {W, P} = lists:foldl(fun({F, V}, A) -> add(F, V, A) end, {[], [Ids]}, maps:get(scope, Spec, []) ++ Scope),
    Wh = string:join(["t.id = ANY($1::bigint[])" | lists:reverse(W)], " AND "),
    case np_db:q(iolist_to_binary(["UPDATE ", maps:get(t, Spec), " t SET ", SetSql, " WHERE ", Wh]), P) of
        {ok, N} -> {ok, N};
        E -> E
    end.
