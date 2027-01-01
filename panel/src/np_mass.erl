-module(np_mass).
-export([apply/4, page/1, last_undo/1, undo/4]).

%% Mass edit (XUI style): only the chosen changes are written, in one UPDATE for every selected row or every row
%% of the list filters. "preview" runs the same UPDATE on 5 rows inside a transaction that is rolled back (exact
%% before / after) and counts what the change will cause. Each edit keeps the previous values of the columns it
%% changes for 24 h, so it can be undone.

page(<<"episodes">>) -> <<"series">>;
page(R) -> R.

fields(<<"streams">>) ->
    [{category_id, "bigint"}, {enabled, "boolean"}, {always_on, "boolean"}, {proxy_id, "bigint"}, {user_agent, "text"}, {headers, "text"},
     {tv_archive, "boolean"}, {tv_archive_days, "int"}, {archive_server_id, "bigint"}, {tree_fallback, "boolean"}, {epg_source_id, "bigint"},
     {epg_lang, "text"}, {notes, "text"}, {auto_restart, "jsonb"}, {sync_name, "boolean"}, {sync_logo, "boolean"}, {logo, "text"}];
fields(<<"movies">>) ->
    [{category_id, "bigint"}, {enabled, "boolean"}, {proxy_id, "bigint"}, {user_agent, "text"}, {headers, "text"}, {container, "text"},
     {server_id, "bigint"}, {year, "int"}, {genre, "text"}, {direct_source, "boolean"}, {tmdb_language, "text"}, {age_rating, "text"}, {country, "text"}];
fields(<<"series">>) -> [{category_id, "bigint"}, {enabled, "boolean"}, {year, "int"}, {genre, "text"}, {tmdb_language, "text"}, {age_rating, "text"}, {country, "text"}];
%% series_id / season: moves the episodes to another series / season
fields(<<"episodes">>) -> [{enabled, "boolean"}, {container, "text"}, {proxy_id, "bigint"}, {server_id, "bigint"}, {direct_source, "boolean"},
                           {series_id, "bigint"}, {season, "int"}];
fields(<<"lines">>) ->
    [{enabled, "boolean"}, {is_trial, "boolean"}, {max_connections, "int"}, {owner_id, "bigint"}, {package_id, "bigint"},
     {expires_at, "timestamptz"}, {allowed_formats, "text[]"}, {lock_ip, "text"}, {lock_ua, "text"}, {notes, "text"}, {force_proxy, "boolean"},
     {forced_country, "text"}, {force_server_id, "bigint"}, {is_restreamer, "boolean"}, {isp_lock, "boolean"}, {admin_notes, "text"}, {contact, "text"}];
fields(_) -> [].

%% relative changes: numbers go up or down (never below the minimum), notes get one more line
rel(<<"lines">>, <<"max_connections">>) -> {max_connections, {int, 1}};
rel(<<"streams">>, <<"tv_archive_days">>) -> {tv_archive_days, {int, 0}};
rel(R, <<"notes">>) when R =:= <<"lines">>; R =:= <<"streams">> -> {notes, text};
rel(<<"lines">>, <<"admin_notes">>) -> {admin_notes, text};
rel(_, _) -> none.

label(<<"episodes">>) -> title;
label(<<"lines">>) -> username;
label(_) -> name.

bouquet_col(<<"streams">>) -> "live_ids";
bouquet_col(<<"movies">>) -> "movie_ids";
bouquet_col(<<"series">>) -> "series_ids";
bouquet_col(_) -> none.

%% changes that make a channel restart on its servers
playback(C) -> lists:member(C, [enabled, always_on, proxy_id, user_agent, headers, tv_archive, tv_archive_days, archive_server_id, tree_fallback]).

ints(L) when is_list(L) -> [I || I <- [np_util:int(X, 0) || X <- L], I > 0];
ints(_) -> [].

err(M) -> throw({mass, M}).

%% only ids that exist (bouquets, servers that carry channels), in the order given
op(B, K) ->
    case maps:get(K, B, null) of
        #{<<"mode">> := M} = O when M =:= <<"add">>; M =:= <<"remove">>; M =:= <<"replace">> ->
            Ids = ints(maps:get(<<"ids">>, O, [])),
            Sql = case K of <<"servers">> -> "SELECT id FROM servers WHERE id = ANY($1::bigint[]) AND role <> 'proxy'";
                            <<"categories">> -> "SELECT id FROM categories WHERE id = ANY($1::bigint[])";
                            _ -> "SELECT id FROM bouquets WHERE id = ANY($1::bigint[])" end,
            Ok = [I || #{<<"id">> := I} <- np_db:rows(Sql, [Ids])],
            {M, [I || I <- Ids, lists:member(I, Ok)]};
        _ -> none
    end.

deltas(Res, B) ->
    D = case maps:get(<<"delta">>, B, #{}) of M when is_map(M) -> M; _ -> #{} end,
    lists:map(fun({K, O}) ->
        case {rel(Res, K), O} of
            {{C, {int, Min}}, #{<<"op">> := Op, <<"value">> := V}} when (Op =:= <<"add">> orelse Op =:= <<"sub">>), is_integer(V), V >= 0 -> {C, {int, Min}, Op, V};
            {{_, {int, _}}, _} -> err(<<K/binary, " must be a whole number">>);
            {{C, text}, #{<<"op">> := <<"append">>, <<"value">> := V}} when is_binary(V), V =/= <<>> -> {C, text, <<"append">>, V};
            _ -> err(<<"This relative change is not available: ", K/binary>>)
        end
    end, maps:to_list(D)).

renew(<<"lines">>, B) ->
    case np_util:int(maps:get(<<"renew_package_id">>, B, 0), 0) of
        0 -> none;
        Pid -> case np_renew:admin_pkg(Pid) of
                   {ok, P} -> P;
                   {error, M} -> err(M)
               end
    end;
renew(_, _) -> none.

%% the whole request, checked
plan(Res, B) ->
    Fs = fields(Res),
    Fs =:= [] andalso err(<<"Mass edit is not available here">>),
    Set = case maps:get(<<"set">>, B, #{}) of M when is_map(M) -> M; _ -> #{} end,
    Cols = ondemand_arc(Res, [case C of auto_restart -> {C, Cast, restart_sched(maps:get(<<"auto_restart">>, Set))}; _ -> {C, Cast, maps:get(atom_to_binary(C), Set)} end
                              || {C, Cast} <- Fs, maps:is_key(atom_to_binary(C), Set)]),
    [err(<<(atom_to_binary(C))/binary, " must be a whole number">>) || {C, "int", V} <- Cols, not (is_integer(V) orelse V =:= null)],
    [err(<<"Max connections must be at least 1">>) || {max_connections, _, V} <- Cols, not (is_integer(V) andalso V >= 1)],
    Ds = deltas(Res, B),
    [err(<<(atom_to_binary(C))/binary, " is changed twice">>) || {C, _, _, _} <- Ds, lists:keymember(C, 1, Cols)],
    Bq = op(B, <<"bouquets">>),
    Srv = case lists:member(Res, [<<"streams">>, <<"movies">>, <<"episodes">>]) of true -> op(B, <<"servers">>); false -> none end,
    %% extra categories, like the bouquets: add / remove / only these
    Cat = case lists:member(Res, [<<"streams">>, <<"movies">>, <<"series">>]) of true -> op(B, <<"categories">>); false -> none end,
    Trk = tracks_patch(Res, maps:get(<<"tracks">>, B, null)),
    Tree = tree_op(Res, maps:get(<<"tree">>, B, null)),
    Ov = overlay_op(Res, maps:get(<<"overlay">>, B, null)),
    Srv =/= none andalso Res =/= <<"streams">> andalso lists:keymember(server_id, 1, Cols)
        andalso err(<<"Change the servers or the file server, not both at once">>),
    Srv =/= none andalso Tree =/= none andalso err(<<"Change the servers or the relay tree, not both at once">>),
    %% TMDB info, in the background after the edit: fill = only what is empty, replace = TMDB wins
    Tmdb = case {lists:member(Res, [<<"movies">>, <<"series">>, <<"episodes">>]), maps:get(<<"tmdb">>, B, null)} of
               {true, M2} when M2 =:= <<"fill">>; M2 =:= <<"replace">> ->
                   np_tmdb:enabled() orelse err(<<"Add a TMDB API key in Settings > Integrations first">>),
                   M2;
               _ -> none
           end,
    [err(<<"Choose the series to move the episodes to">>) || {series_id, _, V} <- Cols, not is_integer(V)],
    [err(<<"The season must be 0 or more">>) || {season, _, V} <- Cols, not (is_integer(V) andalso V >= 0)],
    Ext = case Res of <<"lines">> -> max(0, np_util:int(maps:get(<<"extend_days">>, B, 0), 0)); _ -> 0 end,
    Rn = renew(Res, B),
    Rn =/= none andalso (Bq =/= none orelse Ext > 0 orelse
                         lists:any(fun(C) -> lists:keymember(C, 1, Cols) orelse lists:keymember(C, 1, Ds) end,
                                   [package_id, max_connections, allowed_formats, expires_at, is_trial]))
        andalso err(<<"Renew with a package already sets the package, connections, formats, bouquets and expiry: remove those changes">>),
    (Cols =:= [] andalso Ds =:= [] andalso Bq =:= none andalso Srv =:= none andalso Ext =:= 0 andalso Rn =:= none
     andalso Cat =:= none andalso Tmdb =:= none andalso Trk =:= none andalso Tree =:= none andalso Ov =:= none)
        andalso err(<<"Choose at least one change">>),
    #{res => Res, cols => Cols, deltas => Ds, bq => Bq, srv => Srv, ext => Ext, renew => Rn, cat => Cat, tmdb => Tmdb,
      trk => Trk, tree => Tree, ov => Ov, restart => maps:get(<<"restart_on_edit">>, B, undefined)}.

%% an on demand channel starts only with its viewers, so it never records timeshift: timeshift on = 24/7, on demand = no timeshift
ondemand_arc(<<"streams">>, Cols) ->
    case {lists:keyfind(tv_archive, 1, Cols), lists:keyfind(always_on, 1, Cols)} of
        {{_, _, true}, {_, _, false}} -> err(<<"An on demand channel cannot record timeshift: choose 24/7, or turn the timeshift off">>);
        {{_, _, true}, false} -> Cols ++ [{always_on, "boolean", true}];
        {false, {_, _, false}} -> Cols ++ [{tv_archive, "boolean", false}];
        _ -> Cols
    end;
ondemand_arc(_, Cols) -> Cols.

%% Map tab (quality, adaptive quality, audio, subtitles): only the parts sent change, in the engine's shape
tracks_patch(<<"streams">>, M) when is_map(M), map_size(M) > 0 ->
    P = maps:with([K || K <- [<<"video">>, <<"audio">>, <<"subs">>, <<"adaptive">>, <<"rs_all">>, <<"app_all">>], maps:is_key(K, M)], np_lines:tracks(M)),
    map_size(P) > 0 orelse err(<<"Choose what to change in the Map">>),
    P;
tracks_patch(_, _) -> none.

%% relay tree: this server takes the channel from that one (0 = from the source)
tree_op(<<"streams">>, #{<<"server_id">> := S, <<"parent_id">> := P}) when is_integer(S), S > 0, is_integer(P), P >= 0, P =/= S ->
    N = np_db:val("SELECT count(*) FROM servers WHERE id = ANY($1::bigint[]) AND role <> 'proxy'", [[S | [P || P > 0]]]),
    N =:= 1 + min(P, 1) orelse err(<<"Unknown server">>),
    {S, P};
tree_op(<<"streams">>, null) -> none;
tree_op(<<"streams">>, _) -> err(<<"Choose the server and where it takes the channel from">>);
tree_op(_, _) -> none.

%% Transcode in Go (beta): the settings of another channel, or off
overlay_op(<<"streams">>, #{<<"mode">> := <<"off">>}) -> off;
overlay_op(<<"streams">>, #{<<"mode">> := <<"copy">>, <<"from">> := F}) when is_integer(F) ->
    np_db:val("SELECT count(*) FROM streams WHERE id = $1 AND stream_type = 'live'", [F]) =:= 1 orelse err(<<"Pick a live channel to copy from">>),
    {copy, F};
overlay_op(<<"streams">>, null) -> none;
overlay_op(<<"streams">>, _) -> err(<<"Pick the channel to copy the transcode settings from">>);
overlay_op(_, _) -> none.

restart_sched(V) -> case np_autorestart:valid(V) of {ok, S} -> S; {error, M} -> err(M) end.

apply(Res, B, U, Ip) ->
    try
        Pl = plan(Res, B),
        {W, P} = case target(Res, B) of {error, M} -> err(M); X -> X end,
        case maps:get(<<"preview">>, B, false) of
            true -> preview(Pl, W, P);
            _ -> run(Pl, W, P, U, Ip)
        end
    catch throw:{mass, Msg} -> {error, Msg}
    end.

%% selected ids, or every row of the list filters ("everything that matches")
target(Res, B) ->
    case {ints(maps:get(<<"ids">>, B, [])), maps:get(<<"all">>, B, false)} of
        {[_ | _] = Ids, _} -> {"t.id = ANY($1::bigint[])", [Ids]};
        {[], true} ->
            Qs = maps:from_list([{K, np_util:bin(V)} || {K, V} <- maps:to_list(case maps:get(<<"filter">>, B, #{}) of F when is_map(F) -> F; _ -> #{} end),
                                                        V =/= null, V =/= <<>>]),
            np_crud:where_qs(np_crud:spec(Res), Qs, np_admin:live_scope_qs(Res, Qs));
        _ -> {error, <<"Select at least one row">>}
    end.

tbl(Res) -> maps:get(t, np_crud:spec(Res)).

%% columns whose previous values are kept (undo) and shown (preview)
snap_cols(#{res := Res, cols := Cols, deltas := Ds, bq := Bq, srv := Srv, ext := Ext, renew := Rn} = Pl) ->
    lists:usort([C || {C, _, _} <- Cols] ++ [C || {C, _, _, _} <- Ds] ++ [category_ids || maps:get(cat, Pl, none) =/= none]
                ++ [bouquet_ids || Res =:= <<"lines">>, Bq =/= none]
                ++ [admin_locked || Res =:= <<"lines">>, lists:keymember(enabled, 1, Cols)]
                ++ lists:append([[server_ids, case Res of <<"streams">> -> server_tree; _ -> server_id end] || Srv =/= none])
                ++ [tracks || maps:get(trk, Pl, none) =/= none] ++ [server_tree || maps:get(tree, Pl, none) =/= none]
                ++ [overlay || maps:get(ov, Pl, none) =/= none]
                ++ [expires_at || Ext > 0]
                ++ lists:append([[package_id, max_connections, allowed_formats, is_trial, bouquet_ids, expires_at] || Rn =/= none])).

snap_sql(T, Cs, W) ->
    ["SELECT coalesce(jsonb_agg(jsonb_build_object('id', t.id", [[", '", atom_to_list(C), "', t.", atom_to_list(C)] || C <- Cs], ") ORDER BY t.id), '[]'::jsonb) "
     "FROM ", T, " t WHERE ", W].

update_sql(Pl, W, N0) ->
    #{res := Res} = Pl,
    T = tbl(Res),
    {Sets, Params} = sets(Pl, N0),
    Lock = [<<"admin_locked = NOT r.enabled">> || Res =:= <<"lines">>, lists:keymember(enabled, 1, maps:get(cols, Pl))],
    {["UPDATE ", T, " t SET ", lists:join(", ", Sets ++ Lock), " FROM jsonb_populate_record(NULL::", T, ", $", integer_to_list(N0 + 1),
      "::jsonb) r WHERE ", W, " RETURNING t.id"], Params}.

has_sets(#{cols := Cols, deltas := Ds, srv := Srv, ext := Ext, renew := Rn, res := Res, bq := Bq} = Pl) ->
    Cols =/= [] orelse Ds =/= [] orelse Srv =/= none orelse Ext > 0 orelse Rn =/= none orelse (Res =:= <<"lines">> andalso Bq =/= none)
        orelse lists:any(fun(K) -> maps:get(K, Pl, none) =/= none end, [cat, trk, tree, ov]).

ph(N) -> "$" ++ integer_to_list(N).

%% $N0+1 = the record of the set values (same typing as a normal save), then one parameter per list / relative change
sets(#{res := Res, cols := Cols, deltas := Ds, bq := Bq, srv := Srv, ext := Ext, renew := Rn} = Pl, N0) ->
    Rec = maps:from_list([{atom_to_binary(C), V} || {C, _, V} <- Cols]),
    S0 = [[atom_to_list(C), " = r.", atom_to_list(C)] || {C, _, _} <- Cols, not (C =:= expires_at andalso Ext > 0)],
    Add = fun(V, {S, P, N}, F) -> {S ++ F(ph(N + 1)), P ++ [V], N + 1} end,
    A0 = {S0, [np_util:enc(Rec)], N0 + 1},
    A1 = lists:foldl(fun({C, Kind, Op, V}, A) -> Add(V, A, fun(Ph) -> [delta_sql(atom_to_list(C), Kind, Op, Ph)] end) end, A0, Ds),
    A2 = case {Res, Bq} of
             {<<"lines">>, {M, Bs}} -> Add(Bs, A1, fun(Ph) -> [array_set("bouquet_ids", M, Ph)] end);
             _ -> A1
         end,
    A3a = case {Res, Srv} of
              {_, none} -> A2;
              {<<"streams">>, {M2, Ss}} -> Add(Ss, A2, fun(Ph) -> [array_set("server_ids", M2, Ph), tree_set(M2, Ph)] end);
              {_, {M2, Ss}} -> Add(Ss, A2, fun(Ph) -> vod_servers(M2, Ph) end)
          end,
    A3 = case maps:get(cat, Pl, none) of
             none -> A3a;
             {M3, Cs} -> Add(Cs, A3a, fun(Ph) -> [array_set("category_ids", M3, Ph)] end)
         end,
    A3b = case maps:get(trk, Pl, none) of
              none -> A3;
              Tk -> Add(np_util:enc(Tk), A3, fun(Ph) -> [["tracks = coalesce(t.tracks, '{}'::jsonb) || ", Ph, "::jsonb"]] end)
          end,
    A3c = case maps:get(tree, Pl, none) of
              none -> A3b;
              {TS, TP} -> {S3, P3, N3} = A3b, {S3 ++ [tree_one(ph(N3 + 1), ph(N3 + 2))], P3 ++ [TS, TP], N3 + 2}
          end,
    A3d = case maps:get(ov, Pl, none) of
              none -> A3c;
              off -> {S4, P4, N4} = A3c, {S4 ++ ["overlay = CASE WHEN t.stream_type = 'live' THEN '{}'::jsonb ELSE t.overlay END"], P4, N4};
              {copy, F} -> Add(F, A3c, fun(Ph) -> [["overlay = CASE WHEN t.stream_type = 'live' THEN coalesce((SELECT s.overlay FROM streams s WHERE s.id = ", Ph,
                                                     "::bigint), '{}'::jsonb) ELSE t.overlay END"]] end)
          end,
    A4 = case Ext > 0 of
             true -> Add(Ext, A3d, fun(Ph) -> ["expires_at = greatest(now(), coalesce(r.expires_at, t.expires_at, now())) + make_interval(days => " ++ Ph ++ "::int)"] end);
             false -> A3d
         end,
    {S5, P5, _} = case Rn of
                      none -> A4;
                      #{<<"id">> := Pid, <<"duration_months">> := Mo, <<"duration_days">> := D, <<"max_connections">> := MC, <<"bouquet_ids">> := RB, <<"allowed_formats">> := RF} ->
                          {S, P, N} = A4,
                          [Pp, Pd, Pm, Pb, Pf, Pmo] = [ph(N + I) || I <- lists:seq(1, 6)],
                          {S ++ [["expires_at = ", np_renew:exp_sql(Pm, Pmo, Pd)], ["package_id = ", Pp, "::bigint"], ["max_connections = ", Pm, "::int"],
                                 ["bouquet_ids = ", np_renew:bq_sql(Pb)], ["allowed_formats = ", Pf, "::text[]"], "is_trial = false"],
                           P ++ [Pid, D, MC, RB, RF, Mo], N + 6}
                  end,
    {S5, P5}.

delta_sql(C, {int, Min}, Op, Ph) ->
    [C, " = greatest(", integer_to_list(Min), ", coalesce(t.", C, ", 0) ", case Op of <<"add">> -> "+"; _ -> "-" end, " ", Ph, "::int)"];
delta_sql(C, text, <<"append">>, Ph) ->
    [C, " = CASE WHEN coalesce(t.", C, ", '') = '' THEN ", Ph, "::text ELSE t.", C, " || E'\\n' || ", Ph, "::text END"].

%% order kept: added ids go at the end, removed ids leave the others in place
array_set(Col, <<"add">>, Ph) ->
    [Col, " = t.", Col, " || ARRAY(SELECT x FROM unnest(", Ph, "::bigint[]) WITH ORDINALITY u(x, i) WHERE NOT x = ANY(t.", Col, ") ORDER BY i)"];
array_set(Col, <<"remove">>, Ph) ->
    [Col, " = ARRAY(SELECT x FROM unnest(t.", Col, ") WITH ORDINALITY u(x, i) WHERE NOT x = ANY(", Ph, "::bigint[]) ORDER BY i)"];
array_set(Col, <<"replace">>, Ph) -> [Col, " = ", Ph, "::bigint[]"].

%% movies / episodes, like their Servers tab: the ticked servers (none: its file server); a file stays on a ticked server
vod_servers(M, Ph) ->
    Base = "(CASE WHEN cardinality(t.server_ids) = 0 AND t.server_id IS NOT NULL THEN ARRAY[t.server_id] ELSE t.server_ids END)",
    E = case M of
            <<"add">> -> [Base, " || ARRAY(SELECT x FROM unnest(", Ph, "::bigint[]) WITH ORDINALITY u(x, i) WHERE NOT x = ANY(", Base, ") ORDER BY i)"];
            <<"remove">> -> ["ARRAY(SELECT x FROM unnest(", Base, ") WITH ORDINALITY u(x, i) WHERE NOT x = ANY(", Ph, "::bigint[]) ORDER BY i)"];
            <<"replace">> -> [Ph, "::bigint[]"]
        end,
    [["server_ids = ", E],
     ["server_id = CASE WHEN t.source ~ '^(/|file://)' AND NOT coalesce(t.server_id = ANY(", E, "), false) THEN (", E, ")[1] ELSE t.server_id END"]].

%% one server of the tree: from the source (0) or from another server of the channel (never each other)
tree_one(S, P) ->
    ["server_tree = CASE WHEN ", S, "::bigint = ANY(t.server_ids) AND (", P, "::bigint = 0 OR (", P, "::bigint = ANY(t.server_ids) AND coalesce(t.server_tree ->> (",
     P, "::bigint)::text, '') <> (", S, "::bigint)::text)) THEN CASE WHEN ", P, "::bigint = 0 THEN coalesce(t.server_tree, '{}'::jsonb) - (", S,
     "::bigint)::text ELSE coalesce(t.server_tree, '{}'::jsonb) || jsonb_build_object((", S, "::bigint)::text, ", P, "::bigint) END ELSE t.server_tree END"].

%% relay tree (server -> parent): a removed server leaves it, with the servers that took the channel from it
tree_set(<<"add">>, _) -> "server_tree = t.server_tree";
tree_set(<<"replace">>, _) -> "server_tree = '{}'::jsonb";
tree_set(<<"remove">>, Ph) ->
    ["server_tree = coalesce((SELECT jsonb_object_agg(k, v) FROM jsonb_each(t.server_tree) e(k, v) WHERE NOT k::bigint = ANY(", Ph,
     "::bigint[]) AND NOT coalesce(nullif(v #>> '{}', ''), '0')::bigint = ANY(", Ph, "::bigint[])), '{}'::jsonb)"].

rows({ok, _, Rows}) -> Rows;
rows({ok, _, _, Rows}) -> Rows;
rows(_) -> [].

one(R) -> case rows(R) of [{V}] -> V; _ -> null end.

%% ---- apply ------------------------------------------------------------------------------------------------------

run(Pl, W, P, U, Ip) ->
    #{res := Res, cols := Cols, deltas := Ds, bq := Bq, srv := Srv, ext := Ext, renew := Rn} = Pl,
    T = tbl(Res),
    Cs = snap_cols(Pl),
    R = np_db:tx(fun(C) ->
        Snap = case Cs of [] -> <<"[]">>; _ -> one(np_db:cq(C, snap_sql(T, Cs, W), P)) end,
        Ids = case has_sets(Pl) of
                  true -> {Sql, Ps} = update_sql(Pl, W, length(P)), [I || {I} <- rows(np_db:cq(C, Sql, P ++ Ps))];
                  false -> [I || {I} <- rows(np_db:cq(C, ["SELECT t.id FROM ", T, " t WHERE ", W], P))]
              end,
        {BqN, BqSnap} = case {bouquet_col(Res), Bq} of
                            {none, _} -> {0, <<"{}">>};
                            {_, none} -> {0, <<"{}">>};
                            {Col, {M, Bs}} -> bouquets(C, Col, M, Ids, Bs)
                        end,
        np_db:cq(C, "DELETE FROM mass_undo WHERE created_at < now() - interval '2 days'", []),
        UndoId = case Ids of
                     [] -> null;
                     _ -> one(np_db:cq(C, "INSERT INTO mass_undo(res, actor_id, actor_name, count, cols, rows, bouquets) "
                                          "VALUES ($1, $2, $3, $4, $5, $6::jsonb, $7::jsonb) RETURNING id",
                                       [Res, maps:get(<<"id">>, U, null), maps:get(<<"username">>, U, <<>>), length(Ids),
                                        [atom_to_binary(X) || X <- Cs], Snap, BqSnap]))
                 end,
        {Ids, BqN, UndoId}
    end),
    case R of
        {error, E} -> {error, friendly(E)};
        {Ids, BqN, UndoId} ->
            after_edit(Res, Ids, Cols, maps:get(restart, Pl)),
            tmdb_after(Res, Ids, maps:get(tmdb, Pl)),
            np_log:act(U, Ip, <<"mass_edit">>, Res, null,
                       #{<<"count">> => length(Ids), <<"fields">> => [atom_to_binary(C) || {C, _, _} <- Cols] ++ [atom_to_binary(C) || {C, _, _, _} <- Ds]
                                                                    ++ [K || {K, X} <- [{<<"tracks">>, trk}, {<<"server_tree">>, tree}, {<<"overlay">>, ov}], maps:get(X, Pl) =/= none],
                         <<"tracks">> => case maps:get(trk, Pl) of none -> null; Tk -> Tk end,
                         <<"bouquets">> => opj(Bq), <<"servers">> => opj(Srv), <<"extend_days">> => Ext,
                         <<"categories">> => opj(maps:get(cat, Pl)), <<"tmdb">> => maps:get(tmdb, Pl),
                         <<"renew_package_id">> => case Rn of none -> null; #{<<"id">> := Pid} -> Pid end}),
            {ok, #{<<"updated">> => length(Ids), <<"bouquets_changed">> => BqN, <<"undo_id">> => UndoId,
                   <<"tmdb_queued">> => case maps:get(tmdb, Pl) of none -> 0; _ -> length(Ids) end}}
    end.

%% an episode moved where the same season / episode number already exists
friendly(E) ->
    case binary:match(np_util:bin(io_lib:format("~p", [E])), <<"episodes_series_id_season_episode_key">>) of
        nomatch -> E;
        _ -> <<"Some of these episodes already exist in that series / season with the same episode number: nothing was changed">>
    end.

tmdb_after(_, _, none) -> ok;
tmdb_after(_, [], _) -> ok;
tmdb_after(Res, Ids, Mode) ->
    W = ["id = ANY('{", lists:join(",", [integer_to_list(I) || I <- Ids]), "}'::bigint[])"],
    Refresh = Mode =:= <<"replace">>,
    _ = case Res of
            <<"movies">> -> np_tools:tmdb(<<"movie">>, "movies", W, Refresh);
            <<"series">> -> np_tools:tmdb(<<"tv">>, "series", W, Refresh);
            %% episodes: their series, its seasons and its episodes
            <<"episodes">> -> np_tools:tmdb(<<"tv">>, "series", ["id IN (SELECT series_id FROM episodes WHERE ", W, ")"], Refresh)
        end,
    ok.

opj(none) -> null;
opj({M, Ids}) -> #{<<"mode">> => M, <<"ids">> => Ids}.

%% the bouquets touched, with their content before the change (undo)
bouquets(_, _, _, [], _) -> {0, <<"{}">>};
bouquets(C, Col, M, Ids, Bs) ->
    Touched = case M of <<"replace">> -> ["id = ANY($2::bigint[]) OR ", Col, " && $1::bigint[]"]; _ -> "id = ANY($2::bigint[]) AND $1::bigint[] IS NOT NULL" end,
    Snap = one(np_db:cq(C, ["SELECT coalesce(jsonb_object_agg(id, to_jsonb(", Col, ")), '{}'::jsonb) FROM bouquets WHERE ", Touched], [Ids, Bs])),
    {bq_update(C, Col, M, Ids, Bs), Snap}.

count({ok, N}) -> N;
count({ok, N, _, _}) -> N;
count(_) -> 0.

bq_update(C, Col, <<"replace">>, Ids, Bs) ->
    A = count(np_db:cq(C, ["UPDATE bouquets SET ", Col, " = ARRAY(SELECT x FROM unnest(", Col, ") WITH ORDINALITY u(x, i) WHERE NOT x = ANY($1::bigint[]) ORDER BY i) "
                           "WHERE NOT id = ANY($2::bigint[]) AND ", Col, " && $1::bigint[]"], [Ids, Bs])),
    A + bq_update(C, Col, <<"add">>, Ids, Bs);
bq_update(_, _, _, _, []) -> 0;
bq_update(C, Col, M, Ids, Bs) ->
    Set = case M of
              <<"remove">> -> [Col, " = ARRAY(SELECT x FROM unnest(", Col, ") WITH ORDINALITY u(x, i) WHERE NOT x = ANY($1::bigint[]) ORDER BY i)"];
              _ -> [Col, " = ", Col, " || ARRAY(SELECT x FROM unnest($1::bigint[]) WITH ORDINALITY u(x, i) WHERE NOT x = ANY(", Col, ") ORDER BY i)"]
          end,
    count(np_db:cq(C, ["UPDATE bouquets SET ", Set, " WHERE id = ANY($2::bigint[])"], [Ids, Bs])).

after_edit(_, [], _, _) -> ok;
after_edit(Res, Ids, Cols, Restart) ->
    _ = lists:member(Res, [<<"streams">>, <<"movies">>, <<"series">>, <<"episodes">>]) andalso np_cache:bump() =:= ok,
    case Res of
        <<"streams">> ->
            _ = [x || {C, _, true} <- Cols, C =:= sync_name orelse C =:= sync_logo] =/= [] andalso spawn(fun() -> catch np_providers:sync_all() end) =/= x,
            spawn(fun() -> np_admin:ctrl_ids(<<"reload">>, Ids, np_admin:restart_mode(Restart)) end);
        <<"lines">> ->
            case lists:keyfind(enabled, 1, Cols) of
                {enabled, _, false} -> spawn(fun() -> [catch np_lines:kill_line(I) || I <- Ids] end);
                _ -> ok
            end;
        _ -> ok
    end,
    ok.

%% ---- preview ----------------------------------------------------------------------------------------------------

preview(Pl, W, P) ->
    #{res := Res} = Pl,
    T = tbl(Res),
    Count = one(np_db:q(["SELECT count(*) FROM ", T, " t WHERE ", W], P)),
    Sample = [I || {I} <- rows(np_db:q(["SELECT t.id FROM ", T, " t WHERE ", W, " ORDER BY t.id LIMIT 5"], P))],
    Cs = lists:usort([label(Res) | snap_cols(Pl)]),
    SW = "t.id = ANY($1::bigint[])",
    Rows = case {Sample, has_sets(Pl)} of
               {[], _} -> [];
               {_, false} -> B0 = json:decode(one(np_db:q(snap_sql(T, Cs, SW), [Sample]))), pair(B0, B0, Res);
               {_, true} ->
                   %% the real UPDATE on the sample, rolled back: exactly what applying will write
                   case np_db:tx(fun(C) ->
                            Before = one(np_db:cq(C, snap_sql(T, Cs, SW), [Sample])),
                            {Sql, Ps} = update_sql(Pl, SW, 1),
                            np_db:cq(C, Sql, [Sample | Ps]),
                            After = one(np_db:cq(C, snap_sql(T, Cs, SW), [Sample])),
                            throw({db, {preview, Before, After}})
                        end) of
                       {error, {preview, B, A}} -> pair(json:decode(B), json:decode(A), Res);
                       {error, E} -> case friendly(E) of M when is_binary(M) -> err(M); _ -> err(np_util:bin(io_lib:format("~p", [E]))) end
                   end
           end,
    {ok, #{<<"count">> => Count, <<"sample">> => Rows, <<"impact">> => impact(Pl, T, W, P, Count)}}.

pair(Before, After, Res) ->
    L = atom_to_binary(label(Res)),
    Am = maps:from_list([{maps:get(<<"id">>, A), A} || A <- After]),
    [#{<<"id">> => Id, <<"label">> => maps:get(L, B, null), <<"before">> => maps:remove(L, B), <<"after">> => maps:remove(L, maps:get(Id, Am, B))}
     || #{<<"id">> := Id} = B <- Before].

%% what the change causes, in plain words (warn = people notice it)
impact(Pl, T, W, P, Count) ->
    #{res := Res, cols := Cols, deltas := Ds, srv := Srv, renew := Rn} = Pl,
    Set = fun(C) -> case lists:keyfind(C, 1, Cols) of {C, _, V} -> {ok, V}; false -> none end end,
    Cnt = fun(Cond) -> one(np_db:q(["SELECT count(*) FROM ", T, " t WHERE (", W, ") AND ", Cond], P)) end,
    N = fun(X) -> integer_to_binary(X) end,
    L1 = [{warn, <<"This changes ", (N(Count))/binary, " items at once">>} || Count >= 1000],
    L2 = case Res of
             <<"streams">> ->
                 Play = lists:any(fun({C, _, _}) -> playback(C) end, Cols) orelse lists:any(fun({C, _, _, _}) -> playback(C) end, Ds) orelse Srv =/= none
                        orelse lists:any(fun(K) -> maps:get(K, Pl) =/= none end, [trk, tree, ov]),
                 Enabled = Cnt("t.enabled"),
                 case maps:get(restart, Pl) of
                     true -> [{warn, <<(N(Enabled))/binary, " enabled channel(s) restart where they are playing (Restart on edit): their viewers reconnect by themselves">>} || Enabled > 0];
                     false -> [{info, <<"Restart on edit is off: the channels playing keep playing, the changes apply at their next restart">>} || Play]
                              ++ [{info, <<"Only the listing changes: no channel restarts">>} || not Play];
                     _ -> [{warn, <<(N(Enabled))/binary, " enabled channel(s) are reloaded: the ones whose source settings change restart and their viewers reconnect by themselves">>} || Play, Enabled > 0]
                          ++ [{info, <<"Only the listing changes: no channel restarts">>} || not Play]
                 end
                 ++ [{warn, <<(N(Cnt("t.enabled")))/binary, " channel(s) stop and leave the playlists">>} || Set(enabled) =:= {ok, false}]
                 ++ [{warn, <<(N(Cnt("t.always_on")))/binary, " channel(s) become on demand: they stop until someone watches">>} || Set(always_on) =:= {ok, false}]
                 ++ [{warn, <<(N(Cnt("t.tv_archive")))/binary, " channel(s) stop recording timeshift: an on demand channel never records it">>}
                     || Set(always_on) =:= {ok, false}, Cnt("t.tv_archive") > 0]
                 ++ [{info, <<(N(Cnt("NOT t.always_on")))/binary, " on demand channel(s) become 24/7: a channel must run to record timeshift">>}
                     || Set(tv_archive) =:= {ok, true}, Cnt("NOT t.always_on") > 0]
                 ++ [{warn, <<"Channels stop on the servers they leave">>} || Srv =/= none, element(1, Srv) =/= <<"add">>]
                 ++ tree_impact(maps:get(tree, Pl), Cnt, N)
                 ++ [{info, <<(N(Cnt("t.stream_type <> 'live'")))/binary, " channel(s) that are not live keep no transcode">>}
                     || maps:get(ov, Pl) =/= none, Cnt("t.stream_type <> 'live'") > 0];
             R when R =:= <<"movies">>; R =:= <<"series">>; R =:= <<"episodes">> ->
                 [{warn, <<(N(Cnt("t.enabled")))/binary, " item(s) are hidden from the apps">>} || Set(enabled) =:= {ok, false}];
             <<"lines">> ->
                 Watching = case Set(enabled) =:= {ok, false} andalso Count =< 20000 of
                                true -> lists:sum(np_live:counts([I || {I} <- rows(np_db:q(["SELECT t.id FROM ", T, " t WHERE (", W, ") AND t.enabled"], P))]));
                                false -> 0
                            end,
                 [{warn, <<(N(Cnt("t.enabled")))/binary, " line(s) can no longer connect">>} || Set(enabled) =:= {ok, false}]
                 ++ [{warn, <<(N(Watching))/binary, " connection(s) watching now are cut">>} || Watching > 0]
                 ++ renew_impact(Rn, T, W, P)
                 ++ case Rn =/= none orelse maps:get(ext, Pl) > 0 of
                        true -> Never = Cnt("t.expires_at IS NULL"),
                                [{warn, <<(N(Never))/binary, " line(s) never expire today: they get a fixed expiry date">>} || Never > 0];
                        false -> []
                    end;
             _ -> []
         end,
    [#{<<"level">> => atom_to_binary(Lv), <<"text">> => Tx} || {Lv, Tx} <- L1 ++ L2].

%% channels that do not carry both servers keep their tree
tree_impact(none, _, _) -> [];
tree_impact({S, P}, Cnt, N) ->
    Si = integer_to_list(S),
    Skip = Cnt(["(NOT (", Si, " = ANY(t.server_ids))", [[" OR NOT (", integer_to_list(P), " = ANY(t.server_ids))"] || P > 0], ")"]),
    [{info, <<(N(Skip))/binary, " channel(s) do not have ", (case P of 0 -> <<"this server">>; _ -> <<"both servers">> end)/binary, ": their tree stays as it is">>} || Skip > 0].

renew_impact(none, _, _, _) -> [];
renew_impact(#{<<"max_connections">> := M, <<"duration_months">> := Mo, <<"duration_days">> := D, <<"name">> := Name}, T, W, P) ->
    K = integer_to_list(length(P) + 1),
    [#{<<"lost">> := Lost, <<"lost_days">> := LD, <<"kept">> := Kept}] =
        np_db:rows(["SELECT count(*) FILTER (WHERE t.max_connections IS DISTINCT FROM $", K, "::int AND t.expires_at > now() + interval '1 day') AS lost, "
                    "coalesce(sum(floor(extract(epoch FROM t.expires_at - now()) / 86400)) FILTER (WHERE t.max_connections IS DISTINCT FROM $", K,
                    "::int AND t.expires_at > now() + interval '1 day'), 0)::int AS lost_days, "
                    "count(*) FILTER (WHERE t.max_connections IS NOT DISTINCT FROM $", K, "::int) AS kept FROM ", T, " t WHERE ", W], P ++ [M]),
    N = fun(X) -> integer_to_binary(X) end,
    [{info, <<"Renewed with ", Name/binary, ": ", (np_renew:label(Mo, D))/binary, ", ", (N(M))/binary, " connection(s)">>}]
    ++ [{info, <<(N(Kept))/binary, " line(s) keep their connection count: their days left are added">>} || Kept > 0]
    ++ [{warn, <<(N(Lost))/binary, " line(s) change connection count: their days left are NOT carried over (", (N(LD))/binary,
                 " days in total), the new period starts today">>} || Lost > 0].

%% ---- undo -------------------------------------------------------------------------------------------------------

%% the latest edit of this list that can still be undone (24 h)
last_undo(Res) ->
    np_db:json("SELECT to_json(x) FROM (SELECT id, res, actor_name, count, cols, created_at FROM mass_undo "
               "WHERE res = $1 AND NOT undone AND created_at > now() - interval '24 hours' ORDER BY id DESC LIMIT 1) x", [Res]).

undo(Res, Id, U, Ip) ->
    T = tbl(Res),
    R = np_db:tx(fun(C) ->
        case rows(np_db:cq(C, "SELECT cols, rows::text, bouquets::text, (id = (SELECT max(id) FROM mass_undo WHERE res = $2 AND NOT undone)), count "
                              "FROM mass_undo WHERE id = $1 AND res = $2 AND NOT undone AND created_at > now() - interval '24 hours' FOR UPDATE", [Id, Res])) of
            [{_, _, _, false, _}] -> throw({db, {biz, <<"Undo the most recent mass edit first">>}});
            [{Cs, Rows, Bqs, true, N}] ->
                Ids = case [binary_to_existing_atom(X) || X <- Cs] of
                          [] -> [];
                          Cols -> [I || {I} <- rows(np_db:cq(C, ["UPDATE ", T, " t SET ", lists:join(", ", [[atom_to_list(X), " = r.", atom_to_list(X)] || X <- Cols]),
                                                                " FROM jsonb_populate_recordset(NULL::", T, ", $1::jsonb) r WHERE t.id = r.id RETURNING t.id"], [Rows]))]
                      end,
                case bouquet_col(Res) of
                    none -> ok;
                    Col -> np_db:cq(C, ["UPDATE bouquets b SET ", Col, " = ARRAY(SELECT jsonb_array_elements_text(v)::bigint) "
                                        "FROM jsonb_each($1::jsonb) e(k, v) WHERE b.id = k::bigint"], [Bqs])
                end,
                np_db:cq(C, "UPDATE mass_undo SET undone = true WHERE id = $1", [Id]),
                {Ids, Cs, Rows, N};
            _ -> throw({db, {biz, <<"This mass edit can no longer be undone">>}})
        end
    end),
    case R of
        {error, {biz, M}} -> {error, M};
        {error, E} -> {error, E};
        {Ids, Cs, Rows, N} ->
            _ = lists:member(Res, [<<"streams">>, <<"movies">>, <<"series">>, <<"episodes">>]) andalso np_cache:bump() =:= ok,
            case Res of
                <<"streams">> -> spawn(fun() -> np_admin:ctrl_ids(<<"reload">>, Ids, np_admin:restart_mode(false)) end);
                <<"lines">> ->
                    lists:member(<<"enabled">>, Cs) andalso
                        spawn(fun() -> [catch np_lines:kill_line(I) || #{<<"id">> := I, <<"enabled">> := false} <- json:decode(Rows)] end);
                _ -> ok
            end,
            np_log:act(U, Ip, <<"mass_undo">>, Res, Id, #{<<"count">> => N}),
            {ok, #{<<"restored">> => N}}
    end.
