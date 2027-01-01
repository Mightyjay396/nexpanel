-module(np_devices).
-export([list/2, create/3, update/3, delete/2, mac/1, line_device/2]).

%% MAG and Enigma2 boxes, like XUI: a box is a line bound to a MAC address.
%% Who = admin | reseller user map (works only inside its branch).

-define(COLS, "d.id, d.kind, d.mac, d.lock_device, d.line_id, d.ip, d.last_seen, d.created_at, d.info->>'stb_type' AS stb_type, "
              "d.info->>'image_version' AS image_version, d.info->>'version' AS version, d.sn <> '' AS bound, "
              "l.username, l.expires_at, l.enabled, l.is_trial, l.max_connections, l.package_id, l.owner_id, u.username AS owner_name, l.notes").

rid(admin) -> null;
rid(U) -> maps:get(<<"id">>, U).

%% XUI filters: search (MAC, line, model, notes), reseller ("none" = Admin), status of the line; paged
list(Who, Qs) ->
    G = fun(K) -> case maps:get(K, Qs, <<>>) of V when is_binary(V) -> V; _ -> <<>> end end,
    Per = min(max(np_util:int(G(<<"per_page">>), 50), 1), 1000),
    Off = (max(np_util:int(G(<<"page">>), 1), 1) - 1) * Per,
    Kind = case G(<<"kind">>) of <<>> -> <<"mag">>; K -> K end,
    A0 = np_crud:add("d.kind = ?", Kind, {[], []}),
    A1 = case rid(Who) of null -> A0; R -> np_crud:add("l.owner_id IN (SELECT id FROM np_tree(?))", R, A0) end,
    A2 = case G(<<"q">>) of
             <<>> -> A1;
             Q -> np_crud:add("(d.mac ILIKE ? OR l.username ILIKE ? OR coalesce(d.info->>'stb_type', '') ILIKE ? OR l.notes ILIKE ? OR d.ip ILIKE ?)", <<"%", Q/binary, "%">>, A1)
         end,
    A3 = case G(<<"owner_id">>) of <<>> -> A2; <<"none">> -> np_crud:add("l.owner_id IS NULL", none, A2); O -> np_crud:add("l.owner_id = ?::text::bigint", O, A2) end,
    A4 = case np_crud:status_sql("l", G(<<"status">>)) of none -> A3; S -> np_crud:add(S, none, A3) end,
    {W, P} = np_crud:where_sql(A4),
    N = length(P),
    From = " FROM devices d JOIN lines l ON l.id = d.line_id LEFT JOIN users u ON u.id = l.owner_id WHERE ",
    %% the admin note stays private to the administrators
    Cols = case Who of admin -> [?COLS, ", l.admin_notes"]; _ -> ?COLS end,
    %% any column sorts (sort=column&dir=asc|desc), the newest first by default
    {Ord, SP} = case G(<<"sort">>) of
                    <<>> -> {"z.id DESC", []};
                    Sk -> {["to_jsonb(z) -> $", integer_to_list(N + 3), case G(<<"dir">>) of <<"desc">> -> " DESC"; _ -> " ASC" end, " NULLS LAST, z.id DESC"], [Sk]}
                end,
    {ok, J} = np_db:json(iolist_to_binary(["SELECT json_build_object('total', (SELECT count(*)", From, W, "), 'rows', coalesce((SELECT json_agg(x) FROM (SELECT * FROM (SELECT ", Cols, From, W,
                                           ") z ORDER BY ", Ord, " LIMIT $", integer_to_list(N + 1), " OFFSET $", integer_to_list(N + 2), ") x), '[]'))"]), P ++ [Per, Off] ++ SP),
    online(J).

%% online now (connections of the box's line), for the green / red dot like Manage Lines
online(J) ->
    M = json:decode(J),
    Rows = maps:get(<<"rows">>, M, []),
    Counts = np_live:counts([maps:get(<<"line_id">>, R) || R <- Rows]),
    np_util:enc(M#{<<"rows">> => [R#{<<"active_cons">> => C} || {R, C} <- lists:zip(Rows, Counts)]}).

%% 00:1A:79:AA:BB:CC (separators ':' '-' or none)
mac(V) when is_binary(V) ->
    H = << <<C>> || <<C>> <= string:uppercase(V), (C >= $0 andalso C =< $9) orelse (C >= $A andalso C =< $F) >>,
    Seps = << <<C>> || <<C>> <= V, C =:= $: orelse C =:= $- >>,
    case byte_size(H) =:= 12 andalso byte_size(V) =:= 12 + byte_size(Seps) of
        true -> iolist_to_binary(lists:join(<<":">>, [binary:part(H, I, 2) || I <- lists:seq(0, 10, 2)]));
        false -> bad
    end;
mac(_) -> bad.

kind(K) -> lists:member(K, [<<"mag">>, <<"enigma2">>]).

%% B: kind, mac, and either line_id (an existing line) or package_id (a new line; resellers pay its credits)
create(Who, B, Ip) ->
    Kind = maps:get(<<"kind">>, B, <<>>),
    Mac = mac(maps:get(<<"mac">>, B, <<>>)),
    Lid = np_util:int(maps:get(<<"line_id">>, B, 0), 0),
    Pid = np_util:int(maps:get(<<"package_id">>, B, 0), 0),
    Taken = Mac =/= bad andalso np_db:val("SELECT count(*) FROM devices WHERE kind = $1 AND mac = $2", [Kind, Mac]) > 0,
    if
        not is_binary(Kind) -> {error, <<"Choose MAG or Enigma2">>};
        Mac =:= bad -> {error, <<"Enter a valid MAC address (00:1A:79:12:34:56)">>};
        Taken -> {error, <<"This MAC address is already registered">>};
        true ->
            case kind(Kind) of
                false -> {error, <<"Choose MAG or Enigma2">>};
                true -> create2(Who, Kind, Mac, Lid, Pid, B, Ip)
            end
    end.

create2(Who, Kind, Mac, Lid, _Pid, B, _Ip) when Lid > 0 ->
    case line_ok(Who, Lid) of
        false -> {error, <<"Line not found">>};
        true -> insert(Kind, Mac, Lid, B)
    end;
create2(admin, Kind, Mac, _, Pid, B, _Ip) when Pid > 0 ->
    Owner = case np_util:int(maps:get(<<"owner_id">>, B, 0), 0) of 0 -> null; O -> O end,
    case np_db:q("INSERT INTO lines(username, password, owner_id, package_id, expires_at, max_connections, bouquet_ids, allowed_formats, is_trial, notes) "
                 "SELECT $1, $2, $3, id, CASE WHEN is_trial THEN now() + make_interval(hours => trial_hours) ELSE np_add_months(now(), duration_months) + make_interval(days => duration_days) END, "
                 "max_connections, bouquet_ids, allowed_formats, is_trial, $5 FROM packages WHERE id = $4 RETURNING id",
                 [np_util:rand_str(12), np_util:rand_str(12), Owner, Pid, <<(string:uppercase(Kind))/binary, " ", Mac/binary>>]) of
        {ok, 1, _, [{Id}]} -> insert(Kind, Mac, Id, B);
        _ -> {error, <<"Please choose a valid package">>}
    end;
create2(U = #{}, Kind, Mac, _, Pid, B, _Ip) when Pid > 0 ->
    case np_reseller:create_line(U, np_reseller:grp(U), #{<<"package_id">> => Pid, <<"notes">> => <<(string:uppercase(Kind))/binary, " ", Mac/binary>>}) of
        {ok, #{<<"id">> := Id}} -> insert(Kind, Mac, Id, B);
        E -> E
    end;
create2(_, _, _, _, _, _, _) -> {error, <<"Choose a package or an existing line">>}.

insert(Kind, Mac, Lid, B) ->
    case np_db:q("INSERT INTO devices(kind, mac, line_id, lock_device) VALUES ($1, $2, $3, $4) RETURNING id",
                 [Kind, Mac, Lid, maps:get(<<"lock_device">>, B, false) =:= true]) of
        {ok, 1, _, [{Id}]} -> {ok, Id};
        {error, {error, _, _, unique_violation, _, _}} -> {error, <<"This line or MAC address already has a box">>};
        E -> E
    end.

line_ok(admin, Lid) -> np_db:val("SELECT count(*) FROM lines WHERE id = $1", [Lid]) =:= 1;
line_ok(U, Lid) -> np_db:val("SELECT count(*) FROM lines WHERE id = $1 AND owner_id IN (SELECT id FROM np_tree($2))", [Lid, maps:get(<<"id">>, U)]) =:= 1.

mine(Who, Id) ->
    np_db:val("SELECT count(*) FROM devices d JOIN lines l ON l.id = d.line_id WHERE d.id = $1 AND ($2::bigint IS NULL OR l.owner_id IN (SELECT id FROM np_tree($2)))",
              [Id, rid(Who)]) =:= 1.

%% B: mac, lock_device, reset (forget the bound box: serial, device ids, modem MAC)
update(Who, Id, B) ->
    case mine(Who, Id) of
        false -> {error, <<"Box not found">>};
        true ->
            Mac = case maps:get(<<"mac">>, B, undefined) of undefined -> keep; M -> mac(M) end,
            case Mac of
                bad -> {error, <<"Enter a valid MAC address (00:1A:79:12:34:56)">>};
                _ ->
                    _ = Mac =/= keep andalso np_db:q("UPDATE devices SET mac = $2, token = '' WHERE id = $1", [Id, Mac]),
                    case maps:get(<<"lock_device">>, B, undefined) of
                        L when is_boolean(L) -> np_db:q("UPDATE devices SET lock_device = $2 WHERE id = $1", [Id, L]);
                        _ -> ok
                    end,
                    _ = maps:get(<<"reset">>, B, false) =:= true andalso
                        np_db:q("UPDATE devices SET sn = '', device_id = '', device_id2 = '', hw_version = '', modem_mac = '', token = '' WHERE id = $1", [Id]),
                    ok
            end
    end.

%% the box only: its line stays (it may have been paid)
delete(Who, Id) ->
    case mine(Who, Id) of
        false -> {error, <<"Box not found">>};
        true -> np_db:q("DELETE FROM devices WHERE id = $1", [Id]), ok
    end.

%% box + its line, for the portals
line_device(Kind, Mac) ->
    np_db:row("SELECT d.id, d.mac, d.lock_device, d.sn, d.device_id, d.device_id2, d.hw_version, d.modem_mac, d.token, d.ip, d.ua, d.fav::text AS fav, "
              "d.last_itv, extract(epoch FROM d.last_seen)::bigint AS last_seen, d.info::text AS info, l.id AS line_id, l.username, l.password, l.enabled, "
              "(l.expires_at IS NULL OR l.expires_at > now()) AS valid, extract(epoch FROM l.expires_at)::bigint AS exp, l.bouquet_ids, l.max_connections "
              "FROM devices d JOIN lines l ON l.id = d.line_id WHERE d.kind = $1 AND d.mac = $2", [Kind, Mac]).
