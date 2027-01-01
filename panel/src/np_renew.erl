-module(np_renew).
-export([exp_sql/3, bq_sql/1, quote/3, update/4, admin_pkg/1, admin_quote/2, admin_extend/2, label/2]).

%% Renew a line with a package (admin, resellers, mass edit). The days left are carried over only when the package
%% keeps the line's connection count: going from 1 to 2 connections (or back) starts the new period today.

%% where the new period starts; t = the line before the change, M = package connections
base_sql(M) ->
    ["CASE WHEN t.max_connections IS DISTINCT FROM ", M, "::int THEN now() ELSE greatest(now(), coalesce(t.expires_at, now())) END"].

%% new expiry: Mo calendar months (the same day next month: 28 to 31 days, np_add_months) then D days
exp_sql(M, Mo, D) ->
    ["(np_add_months(", base_sql(M), ", ", Mo, "::int) + make_interval(days => ", D, "::int))"].

%% "1 month", "3 months", "30 days"
label(Mo, D) ->
    N = fun(X, W) -> <<(integer_to_binary(X))/binary, " ", W/binary, (case X of 1 -> <<>>; _ -> <<"s">> end)/binary>> end,
    case {Mo, D} of
        {0, _} -> N(D, <<"day">>);
        {_, 0} -> N(Mo, <<"month">>);
        _ -> <<(N(Mo, <<"month">>))/binary, " + ", (N(D, <<"day">>))/binary>>
    end.

%% the line keeps the bouquets it had that are in the new package (in its own order); none of them: the package's
bq_sql(Bq) ->
    ["coalesce((SELECT array_agg(x ORDER BY o) FROM unnest(t.bouquet_ids) WITH ORDINALITY AS u(x, o) WHERE x = ANY(", Bq, "::bigint[])), ",
     Bq, "::bigint[])"].

scope(all, _) -> {"", []};
scope({tree, Uid}, N) -> {[" AND t.owner_id IN (SELECT id FROM np_tree($", integer_to_list(N), "))"], [Uid]}.

%% what a renewal would do, before paying for it (added_days: the real days the months give from where it starts)
quote(Id, Scope, {Months, Days, MaxC}) ->
    {W, P} = scope(Scope, 5),
    {ok, J} = np_db:json(["SELECT json_build_object('username', t.username, 'package_id', t.package_id, 'current_expires_at', t.expires_at, "
                          "'conn_from', t.max_connections, 'conn_to', $2::int, 'months', $4::int, 'days', $3::int, 'new_expires_at', ", exp_sql("$2", "$4", "$3"), ", "
                          "'added_days', round(extract(epoch FROM ", exp_sql("$2", "$4", "$3"), " - (", base_sql("$2"), ")) / 86400)::int, "
                          "'days_left', CASE WHEN t.expires_at > now() THEN floor(extract(epoch FROM t.expires_at - now()) / 86400)::int ELSE 0 END, "
                          "'hours_left', CASE WHEN t.expires_at > now() THEN floor(extract(epoch FROM t.expires_at - now()) / 3600)::int ELSE 0 END) "
                          "FROM lines t WHERE t.id = $1", W], [Id, MaxC, Days, Months | P]),
    case json:decode(J) of
        null -> {error, 404, <<"Line not found">>};
        #{<<"conn_from">> := From, <<"days_left">> := L} = Q ->
            Same = From =:= MaxC,
            {ok, Q#{<<"carried">> => Same, <<"lost_days">> => case Same of true -> 0; false -> L end}}
    end.

%% inside a transaction
update(C, Id, Scope, {Pid, Months, Days, MaxC, Bq, Fmts}) ->
    {W, P} = scope(Scope, 8),
    np_db:cq(C, ["UPDATE lines t SET expires_at = ", exp_sql("$3", "$7", "$2"), ", package_id = $4, max_connections = $3, bouquet_ids = ", bq_sql("$5"),
                 ", allowed_formats = $6, is_trial = false, "
                 "forced_country = coalesce(nullif((SELECT p.forced_country FROM packages p WHERE p.id = $4), ''), t.forced_country) WHERE t.id = $1", W, " RETURNING t.username, to_jsonb(t.*)"],
             [Id, Days, MaxC, Pid, Bq, Fmts, Months | P]).

admin_pkg(Pid) ->
    case np_db:row("SELECT id, name, is_trial, duration_months, duration_days, max_connections, bouquet_ids, allowed_formats FROM packages WHERE id = $1 AND enabled", [Pid]) of
        undefined -> {error, <<"Please choose a valid package">>};
        #{<<"is_trial">> := true} -> {error, <<"A trial package cannot be used to extend">>};
        P -> {ok, P}
    end.

admin_quote(Id, Pid) ->
    case admin_pkg(Pid) of
        {ok, #{<<"duration_months">> := Mo, <<"duration_days">> := D, <<"max_connections">> := M, <<"name">> := N}} ->
            case quote(Id, all, {Mo, D, M}) of
                {ok, Q} -> {ok, Q#{<<"package_name">> => N}};
                E -> E
            end;
        E -> E
    end.

%% admin renewal: no credits involved
admin_extend(Id, Pid) ->
    case admin_pkg(Pid) of
        {ok, #{<<"duration_months">> := Mo, <<"duration_days">> := D, <<"max_connections">> := M, <<"bouquet_ids">> := Bq, <<"allowed_formats">> := F}} ->
            case np_db:tx(fun(C) -> update(C, Id, all, {Pid, Mo, D, M, Bq, F}) end) of
                {ok, 1, _, [{_, J}]} -> {ok, json:decode(J)};
                {error, _} = E -> E;
                _ -> {error, 404, <<"Line not found">>}
            end;
        E -> E
    end.
