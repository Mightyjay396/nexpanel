-module(np_reseller).
-export([own_base/2, dns_base/1]).
-export([handle/4, create_line/3, grp/1]).

%% A reseller works only inside its branch (itself + every sub-reseller below it) and only with what its group allows (like XC_VM).
-define(TREE, "t.owner_id IN (SELECT id FROM np_tree(?))").
-define(GCOLS, "id, name, permissions, package_ids, subgroup_ids, trials_allowed, trials_period, min_trial_credits::float8 AS min_trial_credits, "
               "subreseller_price::float8 AS subreseller_price, min_username_length, min_password_length, notice").

uid(U) -> maps:get(<<"id">>, U).
scope(U) -> [{?TREE, uid(U)}].
can(U, K) -> np_perm:has(U, K).
no(Req) -> np_util:err(Req, 403, <<"Your group does not allow this">>).
biz(M) -> throw({db, {biz, M}}).

grp(U) ->
    case np_db:row("SELECT " ?GCOLS " FROM member_groups WHERE id = $1", [maps:get(<<"group_id">>, U, null)]) of
        undefined -> #{<<"name">> => <<>>, <<"permissions">> => [], <<"package_ids">> => [], <<"subgroup_ids">> => [], <<"trials_allowed">> => 0,
                       <<"trials_period">> => <<"day">>, <<"min_trial_credits">> => 0, <<"subreseller_price">> => 0,
                       <<"min_username_length">> => 6, <<"min_password_length">> => 6, <<"notice">> => <<>>};
        G -> G
    end.

period(<<"week">>) -> "7 days";
period(<<"month">>) -> "1 month";
period(_) -> "1 day".

trials_sql(G) ->
    ["SELECT count(*) FROM activity_log WHERE actor_id = $1 AND action = 'create_trial' AND created_at > now() - interval '", period(maps:get(<<"trials_period">>, G)), "'"].

trials_used(Uid, G) -> np_db:val(trials_sql(G), [Uid]).

num(N) when is_float(N) -> float_to_binary(N, [{decimals, 2}, compact]);
num(N) -> np_util:bin(N).

%% what a reseller sees of a line: not the admin's notes or server choice
%% Sub-resellers: any column sorts (sort=column&dir=asc|desc), the newest first by default
sub_order(Req) ->
    D = case {np_util:qv(Req, <<"sort">>), np_util:qv(Req, <<"dir">>)} of {S, <<"asc">>} when is_binary(S), S =/= <<>> -> " ASC"; {S, _} when is_binary(S), S =/= <<>> -> " DESC"; _ -> " DESC" end,
    ["to_jsonb(x) -> $6", D, " NULLS LAST, x.id DESC"].

lspec() -> (np_crud:spec(<<"lines">>))#{hide => [<<"password_hash">>, <<"admin_notes">>, <<"force_server_id">>]}.

%% Resellers > Edit > Their own domain: written in their M3U links instead of the panel's address
own_base(U, Req) ->
    case np_db:val("SELECT dns FROM users WHERE id = $1", [uid(U)]) of
        D when is_binary(D), D =/= <<>> -> dns_base(D);
        _ -> np_util:public_base(Req)
    end.

%% a reseller's domain as typed (tv.example.com) becomes a full address: HTTPS when Settings > Lines & Resellers >
%% "HTTPS for reseller domains" is on, with the server's port unless one is given
dns_base(D0) ->
    D = string:trim(string:trim(D0), trailing, "/"),
    case binary:match(D, <<"://">>) of
        nomatch ->
            Ssl = np_util:sb(<<"reseller_ssl_domain">>),
            {H, Path} = case binary:split(D, <<"/">>) of [H0, P0] -> {H0, <<"/", P0/binary>>}; [H0] -> {H0, <<>>} end,
            HasPort = binary:match(H, <<":">>) =/= nomatch,
            Port = case {HasPort, Ssl} of
                       {true, _} -> <<>>;
                       {_, true} -> <<":", (integer_to_binary(np_util:si(<<"https_port">>, 25463)))/binary>>;
                       {_, false} -> <<":", (integer_to_binary(np_util:si(<<"edge_port">>, 25461)))/binary>>
                   end,
            <<(case Ssl of true -> <<"https://">>; false -> <<"http://">> end)/binary, H/binary, Port/binary, Path/binary>>;
        _ -> D
    end.

own_dns(U) ->
    case np_db:val("SELECT dns FROM users WHERE id = $1", [uid(U)]) of D when is_binary(D) -> D; _ -> <<>> end.

-define(BAD_DNS, <<"Enter a domain or IP, e.g. tv.example.com or https://tv.example.com">>).

%% a reseller's own domain, like XC VM's Reseller DNS (set by the reseller, by the one above him, or by an admin):
%% {ok, ""} = the panel's address; several resellers may share one domain (a sub-reseller often uses his parent's)
dns_in(B) ->
    case maps:get(<<"dns">>, B, <<>>) of
        null -> {ok, <<>>};
        V when is_binary(V) ->
            case string:trim(string:trim(V), trailing, "/") of
                <<>> -> {ok, <<>>};
                D -> np_domains:parse(D)
            end;
        _ -> error
    end.

save_dns(U, D, R) ->
    np_db:q("UPDATE users SET dns = $2 WHERE id = $1", [uid(U), D]),
    np_domains:changed(),
    np_log:act(U, np_util:ip(R), <<"update">>, <<"resellers">>, uid(U), #{<<"dns">> => D}),
    np_util:ok(R, #{<<"dns">> => D, <<"public_url">> => own_base(U, R)}).

branch(U) -> [I || #{<<"id">> := I} <- np_db:rows("SELECT id FROM np_tree($1)", [uid(U)])].

handle(<<"GET">>, [<<"me">>], Req, U) ->
    Uid = uid(U),
    G = grp(U),
    {ok, J} = np_db:json(
        "SELECT json_build_object('lines', count(*), 'active', count(*) FILTER (WHERE enabled AND (expires_at IS NULL OR expires_at > now())), "
        "'expired', count(*) FILTER (WHERE expires_at <= now()), 'expiring_14d', count(*) FILTER (WHERE expires_at > now() AND expires_at <= now() + interval '14 days'), "
        "'subresellers', (SELECT count(*) - 1 FROM np_tree($1))) FROM lines WHERE owner_id IN (SELECT id FROM np_tree($1))", [Uid]),
    Stats = json:decode(J),
    Conns = length(np_lines:connections(branch(U))),
    np_util:ok(Req, U#{<<"stats">> => Stats#{<<"connections">> => Conns, <<"trials_used">> => trials_used(Uid, G)},
                       <<"group">> => maps:without([<<"package_ids">>, <<"subgroup_ids">>], G), <<"public_url">> => own_base(U, Req),
                       <<"motd">> => np_util:ss(<<"message_of_day">>), <<"trials_disabled">> => np_util:sb(<<"disable_trial">>)});
%% My account > API key: the reseller's own key (seen, replaced) and the IPs allowed to use it
handle(<<"GET">>, [<<"api_key">>], Req, U) -> np_util:ok(Req, np_apikeys:own(U));
%% Renewal Card: the reseller's own card for his clients whose subscription ends soon (np_rcards)
handle(<<"GET">>, [<<"renewal_card">>], Req, U) -> np_util:ok(Req, np_rcards:card(uid(U)));
handle(<<"PUT">>, [<<"renewal_card">>], Req, U) ->
    {B, R} = np_util:body(Req),
    res(R, np_rcards:save(uid(U), B, {U, np_util:ip(R)}));
handle(<<"PUT">>, [<<"renewal_card">>, <<"logo">>], Req, U) ->
    {B, R} = np_util:body(Req),
    res(R, np_rcards:logo(uid(U), B, {U, np_util:ip(R)}));
handle(<<"POST">>, [<<"renewal_card">>, <<"preview">>], Req, U) ->
    {B, R} = np_util:body(Req),
    case np_rcards:render(uid(U), B) of {ok, P} -> np_util:reply(R, 200, P, <<"image/png">>); E -> res(R, E) end;
handle(<<"POST">>, [<<"api_key">>, <<"new">>], Req, U) -> np_util:ok(Req, np_apikeys:own_new_key(U, np_util:ip(Req)));
handle(<<"PUT">>, [<<"api_key">>], Req, U) ->
    {B, R} = np_util:body(Req),
    case np_apikeys:own_ips(U, B, np_util:ip(R)) of {ok, M} -> np_util:ok(R, M); {error, E} -> np_util:err(R, 400, E) end;
%% My account > My domain: the reseller sets his own domain (Resellers > Edit > Their own domain), written in his lines' links
handle(<<"GET">>, [<<"dns">>], Req, U) ->
    np_util:ok(Req, #{<<"dns">> => own_dns(U), <<"public_url">> => own_base(U, Req)});
handle(<<"PUT">>, [<<"dns">>], Req, U) ->
    {B, R} = np_util:body(Req),
    case dns_in(B) of
        {ok, D} -> save_dns(U, D, R);
        error -> np_util:err(R, 400, ?BAD_DNS)
    end;
handle(<<"POST">>, [<<"dns">>, <<"check">>], Req, _U) ->
    {B, R} = np_util:body(Req),
    case np_domains:parse(maps:get(<<"address">>, B, <<>>)) of
        {ok, A} -> np_util:ok(R, np_domains:check(A));
        error -> np_util:err(R, 400, ?BAD_DNS)
    end;
handle(<<"GET">>, [<<"packages">>], Req, U) ->
    {ok, J} = np_db:json("SELECT coalesce(json_agg(p ORDER BY p.is_trial DESC, p.credit_cost), '[]') FROM "
                         "(SELECT id, name, is_trial, duration_months, duration_days, trial_hours, max_connections, allowed_formats, default_bouquet_ids, forced_country, "
                         "coalesce((SELECT (package_prices->>k.id::text)::float8 FROM users WHERE id = $2), credit_cost::float8) AS credit_cost, "
                         "(SELECT coalesce(json_agg(json_build_object('id', b.id, 'name', b.name) ORDER BY array_position(k.bouquet_ids, b.id)), '[]') "
                         " FROM bouquets b WHERE b.id = ANY(k.bouquet_ids)) AS bouquets "
                         "FROM packages k WHERE enabled AND id = ANY($1::bigint[])) p", [maps:get(<<"package_ids">>, grp(U)), uid(U)]),
    np_util:ok(Req, J);
handle(<<"GET">>, [<<"connections">>], Req, U) ->
    case can(U, <<"view_connections">>) of
        true -> np_util:ok(Req, np_lines:connections(branch(U)));
        false -> no(Req)
    end;
handle(<<"GET">>, [<<"lines">>], Req, U) ->
    case np_crud:list(lspec(), Req, scope(U) ++ np_lines:box_scope(<<"lines">>, Req)) of
        {ok, J} -> np_util:ok(Req, np_lines:with_active(J, can(U, <<"view_connections">>)));
        E -> np_api:db_error(Req, E)
    end;
handle(<<"GET">>, [<<"tickets">>], Req, U) ->
    Q = np_util:qs(Req), res(Req, np_tickets:list(uid(U), maps:get(<<"status">>, Q, <<"all">>), maps:get(<<"q">>, Q, <<>>)));
handle(<<"GET">>, [<<"tickets">>, <<"unread">>], Req, U) -> res(Req, np_tickets:inbox(uid(U)));
handle(<<"GET">>, [<<"tickets">>, Id], Req, U) -> res(Req, np_tickets:get(uid(U), np_util:int(Id)));
handle(<<"POST">>, [<<"tickets">>], Req, U) ->
    {B, R} = np_util:body(Req), res(R, np_tickets:create(U, maps:get(<<"subject">>, B, <<>>), maps:get(<<"body">>, B, <<>>)));
handle(<<"POST">>, [<<"tickets">>, Id, <<"reply">>], Req, U) ->
    {B, R} = np_util:body(Req), res(R, np_tickets:reply(uid(U), np_util:int(Id), U, maps:get(<<"body">>, B, <<>>)));
handle(<<"POST">>, [<<"tickets">>, Id, <<"close">>], Req, U) -> res(Req, np_tickets:close(uid(U), np_util:int(Id)));
handle(<<"GET">>, [<<"devices">>], Req, U) ->
    res(Req, np_devices:list(U, np_util:qs(Req)));
handle(<<"POST">>, [<<"devices">>], Req, U) ->
    {B, R} = np_util:body(Req), res(R, np_devices:create(U, B, np_util:ip(R)));
handle(<<"PUT">>, [<<"devices">>, Id], Req, U) ->
    {B, R} = np_util:body(Req), res(R, np_devices:update(U, np_util:int(Id), B));
handle(<<"DELETE">>, [<<"devices">>, Id], Req, U) -> res(Req, np_devices:delete(U, np_util:int(Id)));
handle(<<"GET">>, [<<"lines">>, Id, <<"refund">>], Req, U) -> res(Req, np_refund:quote(np_util:int(Id), uid(U)));
handle(<<"GET">>, [<<"lines">>, Id, <<"bouquets">>], Req, U) ->
    case can(U, <<"edit_bouquets">>) of
        true -> np_util:ok(Req, line_bouquets(U, np_util:int(Id)));
        false -> no(Req)
    end;
handle(<<"POST">>, [<<"lines">>, Id, <<"refund">>], Req, U) ->
    case can(U, <<"delete_lines">>) of
        true -> res(Req, np_refund:refund(np_util:int(Id), uid(U), uid(U)));
        false -> np_util:err(Req, 403, <<"Not allowed">>)
    end;
handle(<<"GET">>, [<<"lines">>, Id], Req, U) when Id =/= <<"bulk">> ->
    case np_crud:get(lspec(), np_util:int(Id), scope(U)) of
        {ok, <<"null">>} -> np_util:err(Req, 404, <<"Not found">>);
        {ok, J} -> np_util:ok(Req, np_lines:dns(json:decode(J)));
        E -> np_api:db_error(Req, E)
    end;
handle(<<"POST">>, [<<"lines">>], Req, U) ->
    {B, R} = np_util:body(Req),
    case create_line(U, grp(U), B) of
        {ok, Line} ->
            np_log:act(U, np_util:ip(R), <<"create">>, <<"lines">>, maps:get(<<"id">>, Line), #{<<"username">> => maps:get(<<"username">>, Line)}),
            np_util:ok(R, Line);
        E -> np_api:db_error(R, E)
    end;
handle(<<"POST">>, [<<"lines">>, <<"bulk">>], Req, U) ->
    {B, R} = np_util:body(Req),
    Ids = [np_util:int(I) || I <- maps:get(<<"ids">>, B, [])],
    Spec = lspec(),
    Act = maps:get(<<"action">>, B, <<>>),
    Out = case Act of
              <<"enable">> -> np_crud:bulk_set(Spec, Ids, "enabled = true", scope(U) ++ [{"NOT t.admin_locked", none}]);
              <<"disable">> -> [np_lines:kill_line(I) || I <- owned(U, Ids)], np_crud:bulk_set(Spec, Ids, "enabled = false", scope(U));
              <<"delete">> ->
                  case can(U, <<"delete_lines">>) of
                      true -> [np_lines:kill_line(I) || I <- owned(U, Ids)], np_crud:delete(Spec, Ids, scope(U));
                      false -> {error, {biz, <<"Your group does not allow deleting lines">>}}
                  end;
              _ -> {error, {biz, <<"Unknown action">>}}
          end,
    case Out of
        {ok, N} ->
            np_log:act(U, np_util:ip(R), <<"bulk_", Act/binary>>, <<"lines">>, null, #{<<"ids">> => Ids}),
            np_util:ok(R, #{<<"affected">> => N});
        E -> np_api:db_error(R, E)
    end;
handle(<<"PUT">>, [<<"lines">>, Id], Req, U) ->
    {B0, R} = np_util:body(Req),
    I = np_util:int(Id),
    try line_changes(U, grp(U), I, B0) of
        B ->
            case np_crud:update(lspec(), I, B, scope(U)) of
                {ok, <<"null">>} -> np_util:err(R, 404, <<"Not found">>);
                {ok, J} ->
                    case maps:get(<<"enabled">>, B, true) of false -> np_lines:kill_line(I); _ -> ok end,
                    np_log:act(U, np_util:ip(R), <<"update">>, <<"lines">>, I, maps:without([<<"password">>], B)),
                    np_util:ok(R, J);
                E -> np_api:db_error(R, E)
            end
    catch throw:{db, E} -> np_api:db_error(R, {error, E})
    end;
handle(<<"DELETE">>, [<<"lines">>, Id], Req, U) ->
    I = np_util:int(Id),
    case can(U, <<"delete_lines">>) of
        false -> no(Req);
        true ->
            [np_lines:kill_line(X) || X <- owned(U, [I])],
            case np_crud:delete(lspec(), [I], scope(U)) of
                {ok, N} ->
                    np_log:act(U, np_util:ip(Req), <<"delete">>, <<"lines">>, I, #{}),
                    np_util:ok(Req, #{<<"deleted">> => N});
                E -> np_api:db_error(Req, E)
            end
    end;
handle(<<"GET">>, [<<"lines">>, Id, <<"extend">>], Req, U) ->
    res(Req, quote_line(U, grp(U), np_util:int(Id), np_util:int(maps:get(<<"package_id">>, np_util:qs(Req), 0), 0)));
handle(<<"POST">>, [<<"lines">>, Id, <<"extend">>], Req, U) ->
    {B, R} = np_util:body(Req),
    case extend_line(U, grp(U), np_util:int(Id), np_util:int(maps:get(<<"package_id">>, B, 0))) of
        {ok, Line} ->
            np_log:act(U, np_util:ip(R), <<"extend">>, <<"lines">>, np_util:int(Id), #{<<"package_id">> => maps:get(<<"package_id">>, B, null)}),
            np_util:ok(R, Line);
        E -> np_api:db_error(R, E)
    end;
%% paged logs of the branch with XUI filters (reseller, action, dates)
handle(<<"GET">>, [<<"logs">>, <<"meta">>], Req, U) -> np_util:ok(Req, np_admin:logs_meta({tree, uid(U)}));
handle(<<"GET">>, [<<"logs">>, <<"activity">>], Req, U) -> np_admin:logs(<<"activity">>, Req, {"x.actor_id IN (SELECT id FROM np_tree(?))", uid(U)});
handle(<<"GET">>, [<<"logs">>, <<"connections">>], Req, U) ->
    case can(U, <<"view_history">>) of
        true -> np_admin:logs(<<"connections">>, Req, {"l.owner_id IN (SELECT id FROM np_tree(?))", uid(U)});
        false -> no(Req)
    end;
handle(<<"GET">>, [<<"logs">>, <<"credits">>], Req, U) -> np_admin:logs(<<"credits">>, Req, {"x.reseller_id IN (SELECT id FROM np_tree(?))", uid(U)});
handle(<<"GET">>, [<<"logs">>], Req, U) ->
    {ok, J} = np_db:json(
        "SELECT json_build_object("
        "'activity', coalesce((SELECT json_agg(x) FROM (SELECT id, actor_name, action, target_type, target_id, ip, created_at, details - 'password' AS details "
        "FROM activity_log WHERE actor_id = $1 ORDER BY id DESC LIMIT 200) x), '[]'),"
        "'credits', coalesce((SELECT json_agg(x) FROM (SELECT * FROM credit_ledger WHERE reseller_id = $1 ORDER BY id DESC LIMIT 200) x), '[]'))", [uid(U)]),
    np_util:ok(Req, J);
handle(<<"GET">>, [<<"groups">>], Req, U) ->
    {ok, J} = np_db:json("SELECT coalesce(json_agg(json_build_object('id', id, 'name', name) ORDER BY id), '[]') FROM member_groups "
                         "WHERE NOT is_admin AND id = ANY($1::bigint[])", [maps:get(<<"subgroup_ids">>, grp(U))]),
    np_util:ok(Req, J);
handle(<<"GET">>, [<<"subresellers">>], Req, U) ->
    {ok, J} = np_db:json(iolist_to_binary(
        ["SELECT coalesce(json_agg(x ORDER BY ", sub_order(Req), "), '[]') FROM (SELECT u.id, u.username, u.email, u.notes, u.dns, u.enabled, u.credits::float8 AS credits, "
        "u.group_id, g.name AS group_name, u.parent_id, p.username AS parent_name, u.last_login, u.created_at, "
        "(SELECT count(*) FROM lines WHERE owner_id = u.id) AS line_count, "
        "(SELECT count(*) FROM lines WHERE owner_id = u.id AND enabled AND (expires_at IS NULL OR expires_at > now())) AS active_lines "
        "FROM users u LEFT JOIN member_groups g ON g.id = u.group_id LEFT JOIN users p ON p.id = u.parent_id "
        "WHERE u.id IN (SELECT id FROM np_tree($1)) AND u.id <> $1 AND ($2 = '' OR u.username ILIKE '%' || $2 || '%' OR u.email ILIKE '%' || $2 || '%' OR u.notes ILIKE '%' || $2 || '%' OR u.id::text = $2) "
        "AND ($3 = '' OR u.enabled::text = $3) AND ($4 = '' OR u.group_id::text = $4) AND ($5 = '' OR u.parent_id::text = $5)) x"]),
        [uid(U), np_util:qv(Req, <<"q">>, <<>>), np_util:qv(Req, <<"enabled">>, <<>>), np_util:qv(Req, <<"group_id">>, <<>>), np_util:qv(Req, <<"parent_id">>, <<>>),
         case np_util:qv(Req, <<"sort">>) of S when is_binary(S), S =/= <<>> -> S; _ -> <<"id">> end]),
    All = json:decode(J),
    Per = min(max(np_util:int(np_util:qv(Req, <<"per_page">>), 50), 1), 1000),
    Page = max(np_util:int(np_util:qv(Req, <<"page">>), 1), 1),
    np_util:ok(Req, #{<<"rows">> => lists:sublist(lists:nthtail(min((Page - 1) * Per, length(All)), All), Per), <<"total">> => length(All)});
handle(<<"POST">>, [<<"subresellers">>], Req, U) ->
    {B, R} = np_util:body(Req),
    case can(U, <<"create_subresellers">>) of
        false -> no(R);
        true ->
            %% the group is read before the transaction (a query from inside it may land on its own connection)
            G = grp(U),
            case np_db:tx(fun(C) -> create_sub(C, U, G, B) end) of
                {ok, Id} ->
                    np_domains:changed(),
                    np_log:act(U, np_util:ip(R), <<"create">>, <<"subresellers">>, Id, #{<<"username">> => maps:get(<<"username">>, B, <<>>)}),
                    np_util:ok(R, #{<<"id">> => Id});
                E -> np_api:db_error(R, E)
            end
    end;
handle(<<"PUT">>, [<<"subresellers">>, Id], Req, U) ->
    {B, R} = np_util:body(Req),
    I = np_util:int(Id),
    G = grp(U),
    Pw = maps:get(<<"password">>, B, <<>>),
    Gid = maps:get(<<"group_id">>, B, undefined),
    if
        not is_integer(I) -> np_util:err(R, 404, <<"Not found">>);
        true ->
            case below(U, I) of
                false -> np_util:err(R, 404, <<"Not found">>);
                true when Gid =/= undefined, Gid =/= null ->
                    case lists:member(np_util:int(Gid, 0), maps:get(<<"subgroup_ids">>, G)) of
                        false -> np_util:err(R, 400, <<"Choose one of the groups you can give">>);
                        true -> update_sub(R, U, I, B, Pw)
                    end;
                true -> update_sub(R, U, I, maps:remove(<<"group_id">>, B), Pw)
            end
    end;
handle(<<"POST">>, [<<"subresellers">>, Id, <<"credits">>], Req, U) ->
    {B, R} = np_util:body(Req),
    I = np_util:int(Id),
    Amt = case maps:get(<<"amount">>, B, 0) of A when is_number(A) -> float(A); A -> float(np_util:int(A, 0)) end,
    case below(U, I) andalso Amt /= 0 of
        false -> np_util:err(R, 400, <<"Enter an amount for one of your sub-resellers">>);
        true ->
            Name = np_db:val("SELECT username FROM users WHERE id = $1", [I]),
            Me = maps:get(<<"username">>, U),
            case np_db:tx(fun(C) ->
                    np_db:cq(C, "SELECT np_credit($1, $2::numeric, $3, $1, NULL)", [uid(U), -Amt, <<"Credits for ", Name/binary>>]),
                    {ok, _, [{Bal}]} = np_db:cq(C, "SELECT np_credit($1, $2::numeric, $3, $4, NULL)::float8", [I, Amt, <<"Credits from ", Me/binary>>, uid(U)]),
                    {ok, Bal}
                 end) of
                {ok, Bal} ->
                    np_log:act(U, np_util:ip(R), <<"credits">>, <<"subresellers">>, I, #{<<"amount">> => Amt}),
                    np_util:ok(R, #{<<"credits">> => Bal});
                E -> np_api:db_error(R, E)
            end
    end;
handle(<<"GET">>, [<<"content">>, Kind], Req, U) ->
    case {can(U, <<"view_content">>), Kind} of
        {false, _} -> no(Req);
        {true, K} when K =:= <<"live">>; K =:= <<"movie">>; K =:= <<"series">> ->
            {Tbl, Col} = case K of <<"live">> -> {"streams", "live_ids"}; <<"movie">> -> {"movies", "movie_ids"}; _ -> {"series", "series_ids"} end,
            Logo = case K of <<"live">> -> "x.logo"; _ -> "x.poster" end,
            {ok, J} = np_db:json(["SELECT coalesce(json_agg(json_build_object('id', x.id, 'name', x.name, 'logo', ", Logo, ", 'category', coalesce(c.name, '')) "
                                  "ORDER BY c.sort NULLS LAST, c.name, x.name), '[]') FROM ", Tbl, " x LEFT JOIN categories c ON c.id = x.category_id "
                                  "WHERE x.enabled AND x.id IN (SELECT unnest(b.", Col, ") FROM bouquets b WHERE b.id IN "
                                  "(SELECT unnest(p.bouquet_ids) FROM packages p WHERE p.enabled AND p.id = ANY($1::bigint[])))"],
                                 [maps:get(<<"package_ids">>, grp(U))]),
            np_util:ok(Req, J);
        _ -> np_util:err(Req, 404, <<"Not found">>)
    end;
%% pages a module gives to resellers (module.json "reseller_menu"), only those
handle(<<"GET">>, [<<"modules">>, <<"menu">>], Req, _U) -> res(Req, np_modules:reseller_menu());
handle(<<"GET">>, [<<"modules">>, <<"panel_ui">>], Req, _U) -> res(Req, np_modules:panel_ui(<<"reseller">>));
handle(<<"GET">>, [<<"modules">>, Id, <<"frame">>], Req, _U) -> res(Req, np_modules:reseller_frame(Id));
handle(_, [<<"modules">>, Id, <<"api">> | _], Req, U) -> np_modules:reseller_proxy(Id, Req, U);
handle(_, _, Req, _) -> np_util:err(Req, 404, <<"Not found">>).

below(U, I) -> is_integer(I) andalso I =/= uid(U) andalso np_db:val("SELECT count(*) FROM np_tree($1) WHERE id = $2", [uid(U), I]) =:= 1.

update_sub(R, U, I, B, Pw) ->
    Set0 = maps:with([<<"email">>, <<"notes">>, <<"enabled">>, <<"group_id">>], B),
    Dns = case maps:is_key(<<"dns">>, B) of true -> dns_in(B); false -> keep end,
    Set = case Dns of {ok, D} -> Set0#{<<"dns">> => D}; _ -> Set0 end,
    case Pw of
        _ when Dns =:= error -> np_util:err(R, 400, ?BAD_DNS);
        P when is_binary(P), P =/= <<>>, byte_size(P) < 6 -> np_util:err(R, 400, <<"The password needs at least 6 characters">>);
        _ ->
            Extra = case Pw of P2 when is_binary(P2), P2 =/= <<>> -> [password_hash]; _ -> [] end,
            B2 = case Extra of [] -> Set; _ -> Set#{<<"password_hash">> => np_util:hash_pw(Pw)} end,
            case np_crud:update(np_crud:spec(<<"resellers">>), I, B2, [], Extra) of
                {ok, J} ->
                    _ = Extra =/= [] andalso np_auth:drop_sessions(I, R) =:= ok,
                    _ = Dns =/= keep andalso np_domains:changed() =:= ok,
                    np_log:act(U, np_util:ip(R), <<"update">>, <<"subresellers">>, I, maps:without([<<"password">>], B)),
                    np_util:ok(R, J);
                E -> np_api:db_error(R, E)
            end
    end.

create_sub(C, U, G, B) ->
    Name = maps:get(<<"username">>, B, <<>>),
    Pw = maps:get(<<"password">>, B, <<>>),
    Gid = np_util:int(maps:get(<<"group_id">>, B, 0), 0),
    is_binary(Name) andalso byte_size(Name) >= 4 orelse biz(<<"The username needs at least 4 characters">>),
    is_binary(Pw) andalso byte_size(Pw) >= 6 orelse biz(<<"The password needs at least 6 characters">>),
    lists:member(Gid, maps:get(<<"subgroup_ids">>, G)) orelse biz(<<"Choose one of the groups you can give">>),
    Dns = case dns_in(B) of {ok, D} -> D; error -> biz(?BAD_DNS) end,
    {ok, 1, _, [{Id}]} = np_db:cq(C, "INSERT INTO users(username, password_hash, role, group_id, parent_id, email, notes, api_key, dns) VALUES ($1, $2, 'reseller', $3, $4, $5, $6, $7, $8) RETURNING id",
                                  [Name, np_util:hash_pw(Pw), Gid, uid(U), maps:get(<<"email">>, B, <<>>), maps:get(<<"notes">>, B, <<>>), np_apikeys:new_key(), Dns]),
    Price = float(maps:get(<<"subreseller_price">>, G)),
    _ = Price > 0 andalso is_tuple(np_db:cq(C, "SELECT np_credit($1, $2::numeric, $3, $1, NULL)", [uid(U), -Price, <<"New sub-reseller ", Name/binary>>])),
    {ok, Id}.

admin_locked(U, Id) ->
    np_db:val("SELECT t.admin_locked FROM lines t WHERE t.id = $1 AND t.owner_id IN (SELECT id FROM np_tree($2))", [Id, uid(U)]) =:= true.

owned(U, Ids) ->
    [I || #{<<"id">> := I} <- np_db:rows("SELECT id FROM lines WHERE owner_id IN (SELECT id FROM np_tree($1)) AND id = ANY($2::bigint[])", [uid(U), Ids])].

pkg(C, G, Pid, U) ->
    lists:member(Pid, maps:get(<<"package_ids">>, G)) orelse biz(<<"This package is not available to your group">>),
    case np_db:cq(C, "SELECT coalesce((SELECT (package_prices->>$2)::float8 FROM users WHERE id = $3), credit_cost::float8), is_trial, duration_days, "
                     "trial_hours, max_connections, bouquet_ids, allowed_formats, name, duration_months FROM packages WHERE id = $1 AND enabled",
                  [Pid, integer_to_binary(Pid), uid(U)]) of
        {ok, _, [Row]} -> Row;
        _ -> biz(<<"Please choose a valid package">>)
    end.

%% name/password: own value (group minimum length) or generated
cred(B, K, Min, What) ->
    case maps:get(K, B, <<>>) of
        X when is_binary(X), X =/= <<>> ->
            byte_size(X) >= Min orelse biz(<<What/binary, " needs at least ", (integer_to_binary(Min))/binary, " characters">>),
            X;
        _ -> np_util:rand_str(max(10, Min))
    end.

%% a username / password typed for a new line goes in the playback links (/live/user/pass/...): no space, / ? # & etc.
safe(X, What) ->
    case re:run(X, "^[A-Za-z0-9._@-]+$", [{capture, none}]) of
        match -> X;
        nomatch -> biz(<<What/binary, " can only use letters, digits and . _ - @">>)
    end.

%% bouquets chosen for a line: a subset of the package's, in the reseller's order (needs edit_bouquets)
pick_bouquets(U, B, PkgBq) -> pick_bouquets(U, B, PkgBq, []).
pick_bouquets(U, B, PkgBq, Def) ->
    case can(U, <<"edit_bouquets">>) andalso maps:get(<<"bouquet_ids">>, B, undefined) of
        L when is_list(L) ->
            case lists:uniq([X || X <- [np_util:int(Y, 0) || Y <- L], lists:member(X, PkgBq)]) of [] -> biz(<<"Keep at least one bouquet">>); Sel -> Sel end;
        _ -> case [X || X <- Def, lists:member(X, PkgBq)] of [] -> PkgBq; S -> S end
    end.

create_line(U, G, B) ->
    Uid = uid(U),
    Pid = np_util:int(maps:get(<<"package_id">>, B, 0)),
    NoTrials = np_util:sb(<<"disable_trial">>),
    np_db:tx(fun(C) ->
        {Cost, Trial, Days, Hours, MaxC, Bq, Fmts, PName, Months} = pkg(C, G, Pid, U),
        {DefBq, PkgCc} = case np_db:cq(C, "SELECT default_bouquet_ids, forced_country FROM packages WHERE id = $1", [Pid]) of
                             {ok, _, [{D, Pc}]} -> {case D of _ when is_list(D) -> D; _ -> [] end, Pc};
                             _ -> {[], <<>>}
                         end,
        User = safe(cred(B, <<"username">>, maps:get(<<"min_username_length">>, G), <<"The username">>), <<"The username">>),
        Pass = safe(cred(B, <<"password">>, maps:get(<<"min_password_length">>, G), <<"The password">>), <<"The password">>),
        case Trial of
            true ->
                NoTrials andalso biz(<<"Trials are currently disabled">>),
                {ok, _, [{Cr}]} = np_db:cq(C, "SELECT credits::float8 FROM users WHERE id = $1 FOR UPDATE", [Uid]),
                Cr >= maps:get(<<"min_trial_credits">>, G) orelse
                    biz(<<"You need at least ", (num(maps:get(<<"min_trial_credits">>, G)))/binary, " credits to create trials">>),
                {ok, _, [{Used}]} = np_db:cq(C, trials_sql(G), [Uid]),
                Used >= maps:get(<<"trials_allowed">>, G) andalso biz(<<"Trial limit reached for this period">>);
            false -> ok
        end,
        Restrict = can(U, <<"line_restrictions">>),
        Lock = fun(K) -> case Restrict of true -> maps:get(K, B, <<>>); false -> <<>> end end,
        Len = case Trial of true -> Hours; false -> Days end,
        Fp = can(U, <<"anti_block">>) andalso maps:get(<<"force_proxy">>, B, false) =:= true,
        Cc = case PkgCc of
                 <<>> -> case set_country(U) of true -> country(maps:get(<<"forced_country">>, B, <<>>)); false -> <<>> end;
                 _ -> PkgCc
             end,
        {ok, 1, _, [{Id, J}]} = np_db:cq(C, ["INSERT INTO lines(username, password, owner_id, package_id, expires_at, max_connections, bouquet_ids, allowed_formats, is_trial, notes, lock_ip, lock_ua, force_proxy, forced_country) "
                                             "VALUES ($1, $2, $3, $4, CASE WHEN $9::boolean THEN now() + make_interval(hours => $5::int) ELSE np_add_months(now(), $15::int) + make_interval(days => $5::int) END, "
                                             "$6, $7, $8, $9, $10, $11, $12, $13, $14) RETURNING id, to_jsonb(lines.*)"],
                                         [User, Pass, Uid, Pid, Len, MaxC, pick_bouquets(U, B, Bq, DefBq), Fmts, Trial, maps:get(<<"notes">>, B, <<>>),
                                          Lock(<<"lock_ip">>), Lock(<<"lock_ua">>), Fp, Cc, Months]),
        _ = Trial andalso is_tuple(np_db:cq(C, "INSERT INTO activity_log(actor_id, actor_name, role, action, target_type, target_id) VALUES ($1, $2, 'reseller', 'create_trial', 'lines', $3)",
                                        [Uid, maps:get(<<"username">>, U), Id])),
        case Trial orelse Cost =< 0 of
            true -> ok;
            false -> np_db:cq(C, "SELECT np_credit($1, $2::numeric, $3, $1, $4)", [Uid, -Cost, <<"New line ", User/binary, " (", PName/binary, ")">>, Id])
        end,
        {ok, json:decode(J)}
    end).

%% what a reseller may change on a line depends on its group
line_changes(U, G, Id, B0) ->
    _ = maps:get(<<"enabled">>, B0, undefined) =:= true andalso admin_locked(U, Id)
        andalso biz(<<"This line was disabled by an administrator: only an administrator can enable it again">>),
    Keys = [<<"notes">>, <<"enabled">>]
        ++ [<<"password">> || can(U, <<"change_passwords">>)]
        ++ [<<"username">> || can(U, <<"change_usernames">>)]
        ++ [<<"contact">>]
        ++ [K || can(U, <<"line_restrictions">>), K <- [<<"lock_ip">>, <<"lock_ua">>, <<"isp_lock">>, <<"isp_asn">>]]
        ++ [<<"force_proxy">> || can(U, <<"anti_block">>)],
    %% an emptied username / password gets a new one (group's minimum length), like a new line
    B = maps:map(fun(<<"username">>, _) -> cred(B0, <<"username">>, maps:get(<<"min_username_length">>, G), <<"The username">>);
                    (<<"password">>, _) -> cred(B0, <<"password">>, maps:get(<<"min_password_length">>, G), <<"The password">>);
                    (_, V) -> V end, maps:with(Keys, B0)),
    B1 = case set_country(U) andalso maps:get(<<"forced_country">>, B0, undefined) of
             V when is_binary(V) ->
                 case np_db:val("SELECT p.forced_country FROM lines l JOIN packages p ON p.id = l.package_id WHERE l.id = $1", [Id]) of
                     P when is_binary(P), P =/= <<>> -> B;
                     _ -> B#{<<"forced_country">> => country(V)}
                 end;
             _ -> B
         end,
    case can(U, <<"edit_bouquets">>) andalso maps:get(<<"bouquet_ids">>, B0, undefined) of
        L when is_list(L) ->
            case [I || #{<<"id">> := I} <- line_bouquets(U, Id)] of
                [] -> B1;
                Choice -> B1#{<<"bouquet_ids">> => pick_bouquets(U, B0, Choice)}
            end;
        _ -> B1
    end.

%% the bouquets a reseller may choose on a line of his branch, like XC VM: its package's (in the package's order), else
%% the line's own; bouquets the line already has outside its package stay choosable (never dropped by a save)
line_bouquets(U, Id) ->
    np_db:rows("SELECT b.id, b.name FROM lines l LEFT JOIN packages p ON p.id = l.package_id "
               "CROSS JOIN LATERAL unnest(coalesce(p.bouquet_ids, '{}') || l.bouquet_ids) WITH ORDINALITY x(id, n) JOIN bouquets b ON b.id = x.id "
               "WHERE l.id = $1 AND l.owner_id IN (SELECT id FROM np_tree($2)) GROUP BY b.id, b.name ORDER BY min(x.n)", [Id, uid(U)]).

%% Resellers > Edit > "Can set forced country", like XC VM: the reseller chooses the country of a line when its package
%% does not set one
set_country(U) -> maps:get(<<"can_set_forced_country">>, U, false) =:= true.

country(V) when is_binary(V) ->
    C = string:uppercase(V),
    case re:run(C, "^([A-Z]{2})?$") of nomatch -> biz(<<"Please choose a valid country">>); _ -> C end;
country(_) -> biz(<<"Please choose a valid country">>).

%% what a renewal costs and does (days left carried over only when the connection count stays the same)
quote_line(U, G, Id, Pid) ->
    case np_db:tx(fun(C) -> pkg(C, G, Pid, U) end) of
        {error, {biz, M}} -> {error, M};
        {error, _} = E -> E;
        {_, true, _, _, _, _, _, _, _} -> {error, <<"A trial package cannot be used to extend">>};
        {Cost, false, Days, _H, MaxC, _, _, PName, Months} ->
            case np_renew:quote(Id, {tree, uid(U)}, {Months, Days, MaxC}) of
                {ok, Q} ->
                    Credits = np_db:val("SELECT credits::float8 FROM users WHERE id = $1", [uid(U)]),
                    {ok, Q#{<<"package_name">> => PName, <<"cost">> => Cost, <<"credits">> => Credits, <<"credits_after">> => Credits - Cost}};
                E -> E
            end
    end.

extend_line(U, G, Id, Pid) ->
    Uid = uid(U),
    np_db:tx(fun(C) ->
        {Cost, Trial, Days, _H, MaxC, Bq, Fmts, PName, Months} = pkg(C, G, Pid, U),
        Trial andalso biz(<<"A trial package cannot be used to extend">>),
        case np_renew:update(C, Id, {tree, Uid}, {Pid, Months, Days, MaxC, Bq, Fmts}) of
            {ok, 1, _, [{User, J}]} ->
                _ = Cost > 0 andalso is_tuple(np_db:cq(C, "SELECT np_credit($1, $2::numeric, $3, $1, $4)", [Uid, -Cost, <<"Extend ", User/binary, " (", PName/binary, ")">>, Id])),
                {ok, json:decode(J)};
            _ -> biz(<<"Line not found">>)
        end
    end).

res(Req, ok) -> np_util:ok(Req, #{<<"ok">> => true});
res(Req, {ok, X}) -> np_util:ok(Req, X);
res(Req, {ok, _, _}) -> np_util:ok(Req, #{<<"ok">> => true});
res(Req, {error, C, M}) when is_integer(C) -> np_util:err(Req, C, M);
res(Req, {error, M}) when is_binary(M) -> np_util:err(Req, 400, M);
res(Req, {error, _}) -> np_util:err(Req, 400, <<"Request failed">>);
res(Req, undefined) -> np_util:err(Req, 404, <<"Not found">>);
res(Req, X) -> np_util:ok(Req, X).
