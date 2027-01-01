-module(np_xcapi).
-export([trial/1, trial/2, line/1, line/2, conf/1, out/3, node_stat/2]).
-include_lib("kernel/include/file.hrl").

%% XC VM compatibility: trial_api.php (trial lines) and line_api.php (paid lines), same requests and answers.
%% Keyed by a user's API key (users.api_key, turned off by users.api_enabled). An administrator's key: from this
%% cluster's servers or the IPs of the API page (np_apikeys). A reseller's key: from any IP, or only from the IPs the
%% reseller set in My account.
%% An admin key works on the admin's own lines (no owner), like XC VM's lines of the admin account.
%% JSON file of /etc/nexpanel, decoded again only when it changes (#{} when missing or invalid)
conf(F) ->
    K = {?MODULE, F},
    case file:read_file_info(F, [{time, posix}]) of
        {ok, #file_info{mtime = M, size = Sz}} ->
            case persistent_term:get(K, none) of
                {{M, Sz}, C} -> C;
                _ ->
                    C = case file:read_file(F) of
                            {ok, B} -> try json:decode(B) of D when is_map(D) -> D; _ -> #{} catch _:_ -> #{} end;
                            _ -> #{}
                        end,
                    persistent_term:put(K, {{M, Sz}, C}),
                    C
            end;
        _ -> #{}
    end.

out(Req, Code, Map) -> np_util:reply(Req, Code, np_util:enc(Map)).

%% state of a channel on one server (from the main engine or the load balancer's heartbeat)
node_stat(1, Sid) ->
    case maps:get(Sid, np_stats:streams(), #{}) of
        #{<<"nodes">> := [#{<<"id">> := 1} | _]} = V -> V;
        _ -> #{}
    end;
node_stat(Srv, Sid) ->
    case np_cluster:node_stats(Srv) of
        #{<<"streams">> := #{Sid := V}} -> V;
        _ -> #{}
    end.

%% ---- request ---------------------------------------------------------------------------------------------------------

%% query string + body (form, multipart form or JSON object), like PHP's $_REQUEST (the body wins)
params(Req) ->
    Q = cowboy_req:parse_qs(Req),
    {B, Req2} = case cowboy_req:has_body(Req) of
                    true -> try body(string:lowercase(cowboy_req:header(<<"content-type">>, Req, <<>>)), Req) catch _:_ -> {[], Req} end;
                    false -> {[], Req}
                end,
    {maps:from_list([{K, case V of true -> <<>>; _ -> V end} || {K, V} <- Q ++ B]), Req2}.

body(CT, Req) ->
    Has = fun(T) -> binary:match(CT, T) =/= nomatch end,
    case {Has(<<"x-www-form-urlencoded">>), Has(<<"multipart/form-data">>), Has(<<"json">>)} of
        {true, _, _} -> {ok, L, R} = cowboy_req:read_urlencoded_body(Req), {L, R};
        {_, true, _} -> parts(Req, []);
        {_, _, true} ->
            {ok, J, R} = cowboy_req:read_body(Req, #{length => 65536}),
            #{} = M = json:decode(J),
            {[{K, case V of null -> <<>>; _ -> np_util:bin(V) end} || {K, V} <- maps:to_list(M), is_binary(V) orelse is_number(V) orelse is_boolean(V) orelse V =:= null], R};
        _ -> {[], Req}
    end.

%% the fields of a multipart form (files skipped)
parts(Req0, Acc) when length(Acc) < 100 ->
    case cowboy_req:read_part(Req0) of
        {ok, H, Req1} ->
            {V, Req2} = part_body(Req1, <<>>),
            case cow_multipart:form_data(H) of
                {data, K} -> parts(Req2, [{K, V} | Acc]);
                _ -> parts(Req2, Acc)
            end;
        {done, Req1} -> {lists:reverse(Acc), Req1}
    end;
parts(Req, Acc) -> {lists:reverse(Acc), Req}.

part_body(Req0, Acc) when byte_size(Acc) < 65536 ->
    case cowboy_req:read_part_body(Req0) of
        {ok, D, Req} -> {<<Acc/binary, D/binary>>, Req};
        {more, D, Req} -> part_body(Req, <<Acc/binary, D/binary>>)
    end.

p(P, K) -> string:trim(maps:get(K, P, <<>>)).

pint(P, K, D) ->
    case p(P, K) of
        <<>> -> D;
        V -> case string:to_integer(V) of {I, _} when is_integer(I) -> I; _ -> 0 end
    end.

allowed_ips() ->
    Srv = [Ip || S <- np_cluster:servers(), K <- [<<"ip">>, <<"private_ip">>], Ip <- [maps:get(K, S, null)], is_binary(Ip), Ip =/= <<>>],
    lists:usort([<<"127.0.0.1">>, <<"::1">> | Srv ++ np_apikeys:xc_ips()]).

%% {ok, User} | {ip, Ip, Checked} | {deny, Code, Error}; Kind: any, or the only role whose keys work (an API address)
auth(Req, P, Kind) ->
    Ip = np_util:ip(Req),
    case p(P, <<"api_key">>) of
        %% a missing or unknown key is said so from any IP (not hidden behind IP_NOT_ALLOWED): only a valid key is checked by IP
        <<>> -> {deny, 401, <<"API_KEY_REQUIRED">>};
        Key ->
            case np_db:row("SELECT u.id, u.username, u.role, u.api_ips, coalesce(g.trials_allowed, 0) AS trials FROM users u "
                           "LEFT JOIN member_groups g ON g.id = u.group_id WHERE u.api_key = $1 AND u.api_key <> '' AND u.enabled AND u.api_enabled", [Key]) of
                undefined -> {deny, 401, <<"INVALID_API_KEY">>};
                #{<<"role">> := R} when Kind =/= any, R =/= Kind -> {deny, 401, <<"INVALID_API_KEY">>};
                #{<<"role">> := <<"reseller">>, <<"api_ips">> := W} = U0 when W =/= <<>> ->
                    case np_util:ip_in(Ip, W) of
                        true -> on(U0);
                        false -> {ip, Ip, length(binary:split(W, <<",">>, [global, trim_all]))}
                    end;
                #{<<"role">> := <<"reseller">>} = U0 -> on(U0);
                U0 -> cluster_ip(Ip, on(U0))
            end
    end.

cluster_ip(Ip, Then) ->
    Ips = allowed_ips(),
    case lists:member(Ip, Ips) of
        true -> Then;
        false -> {ip, Ip, length(Ips)}
    end.

on(#{<<"role">> := R} = U) ->
    case np_apikeys:role_on(R) of
        true -> role_ok(U);
        false -> {deny, 403, <<"API_DISABLED">>}
    end.

role_ok(#{<<"role">> := R} = U) when R =:= <<"admin">>; R =:= <<"reseller">> -> {ok, U#{admin => R =:= <<"admin">>}};
role_ok(_) -> {deny, 403, <<"NO_PERMISSION">>}.

%% owner of the lines made with this key: none for an admin (XC VM's admin lines), the reseller otherwise
owner(#{admin := true}) -> null;
owner(#{<<"id">> := Id}) -> Id.

%% lines this key works on: the admin's own lines / the reseller's and its sub-resellers'
scope_sql(#{admin := true}) -> "(l.owner_id IS NULL OR l.owner_id IN (SELECT id FROM np_tree($1)))";
scope_sql(_) -> "l.owner_id IN (SELECT id FROM np_tree($1))".

log(U, Action, Lid, Details) ->
    np_db:q("INSERT INTO activity_log(actor_id, actor_name, role, action, target_type, target_id, details) VALUES ($1, $2, $3, $4, 'lines', $5, $6::jsonb)",
            [maps:get(<<"id">>, U), maps:get(<<"username">>, U), maps:get(<<"role">>, U), Action, Lid, np_util:enc(Details)]).

new_username() ->
    U = np_util:rand_str(10),
    case np_db:val("SELECT 1 FROM lines WHERE username = $1", [U]) of
        undefined -> U;
        _ -> new_username()
    end.

%% ---- trial_api -------------------------------------------------------------------------------------------------------

trial(Req0) -> trial(Req0, any).

trial(Req0, Kind) ->
    {P, Req} = params(Req0),
    case auth(Req, P, Kind) of
        {ip, Ip, N} -> out(Req, 403, #{<<"error">> => <<"IP_NOT_ALLOWED">>, <<"your_ip">> => Ip, <<"checked">> => N});
        {deny, Code, E} -> out(Req, Code, #{<<"error">> => E});
        {ok, U} -> out(Req, 200, trial(p(P, <<"action">>), P, U))
    end.

trial(<<"create">>, P, #{admin := Adm} = U) ->
    Max = maps:get(<<"trials">>, U),
    case not Adm andalso Max > 0 andalso trials_count(U) >= Max of
        true -> #{<<"result">> => false, <<"error">> => <<"TRIAL_LIMIT_REACHED">>};
        false ->
            Conn = pint(P, <<"max_connections">>, 1),
            Hours = pint(P, <<"duration_hours">>, 24),
            %% bouquets of the trial package, without the restreamers' one (XC VM: all bouquets but that one when no trial package)
            {Pkg, Bq} = case np_db:row("SELECT id, bouquet_ids FROM packages WHERE is_trial AND enabled ORDER BY id LIMIT 1", []) of
                            #{<<"id">> := Pid, <<"bouquet_ids">> := B} when B =/= [] -> {Pid, B};
                            Row -> {case Row of #{<<"id">> := Pid} -> Pid; _ -> null end,
                                    [I || #{<<"id">> := I} <- np_db:rows("SELECT id FROM bouquets ORDER BY id", [])]}
                        end,
            Rs = [I || #{<<"id">> := I} <- np_db:rows("SELECT id FROM bouquets WHERE upper(name) = 'RESTREAMER'", [])],
            User = new_username(),
            Pass = np_util:rand_str(10),
            case np_db:row("INSERT INTO lines(username, password, owner_id, package_id, expires_at, max_connections, bouquet_ids, allowed_formats, "
                           "is_trial, notes) VALUES ($1, $2, $3, $4, now() + make_interval(hours => $5), $6, $7, '{ts,m3u8}', true, $8) "
                           "RETURNING id, " ++ fmt("expires_at", 9) ++ " AS exp",
                           [User, Pass, owner(U), Pkg, Hours, Conn, Bq -- Rs, p(P, <<"email">>), tz()]) of
                #{<<"id">> := Lid, <<"exp">> := Exp} ->
                    log(U, <<"trial_api_create">>, Lid, #{<<"username">> => User, <<"hours">> => Hours}),
                    #{<<"result">> => true, <<"line_id">> => Lid, <<"username">> => User, <<"password">> => Pass, <<"exp_date">> => Exp,
                      <<"max_connections">> => Conn, <<"created_by">> => maps:get(<<"username">>, U)};
                _ -> #{<<"result">> => false, <<"error">> => <<"INSERT_FAILED">>}
            end
    end;
trial(<<"list">>, P, #{admin := Adm} = U) ->
    Lim = max(0, pint(P, <<"limit">>, 100)),
    Sel = fun(N) -> "SELECT l.id, l.username, l.password, " ++ fmt("l.expires_at", N) ++ " AS exp_date, coalesce(l.expires_at < now(), false) "
                    "AS expired, l.max_connections, " ++ fmt("l.created_at", N) ++ " AS created_at, " end,
    Rows = case Adm of
               true -> np_db:rows(Sel(2) ++ "u.username AS created_by FROM lines l LEFT JOIN users u ON u.id = l.owner_id "
                                  "WHERE l.is_trial ORDER BY l.created_at DESC LIMIT $1", [Lim, tz()]);
               false -> np_db:rows(Sel(3) ++ "NULL AS created_by FROM lines l WHERE l.is_trial AND l.owner_id = $1 ORDER BY l.created_at DESC LIMIT $2",
                                   [maps:get(<<"id">>, U), Lim, tz()])
           end,
    #{<<"result">> => true, <<"trials">> => Rows, <<"count">> => length(Rows), <<"user">> => maps:get(<<"username">>, U), <<"is_admin">> => Adm};
trial(<<"delete">>, P, #{admin := Adm} = U) ->
    case pint(P, <<"line_id">>, 0) of
        Lid when Lid =< 0 -> #{<<"result">> => false, <<"error">> => <<"LINE_ID_REQUIRED">>};
        Lid ->
            Found = case Adm of
                        true -> np_db:val("SELECT id FROM lines WHERE id = $1 AND is_trial", [Lid]);
                        false -> np_db:val("SELECT id FROM lines WHERE id = $1 AND is_trial AND owner_id = $2", [Lid, maps:get(<<"id">>, U)])
                    end,
            case Found of
                undefined -> #{<<"result">> => false, <<"error">> => <<"NOT_FOUND_OR_NO_PERMISSION">>};
                _ ->
                    np_lines:kill_line(Lid),
                    Ok = np_db:q("DELETE FROM lines WHERE id = $1", [Lid]) =:= {ok, 1},
                    Ok andalso log(U, <<"trial_api_delete">>, Lid, #{}),
                    #{<<"result">> => Ok, <<"deleted">> => Lid}
            end
    end;
trial(<<"info">>, _, #{admin := Adm} = U) ->
    N = trials_count(U),
    Max = maps:get(<<"trials">>, U),
    #{<<"result">> => true, <<"user">> => maps:get(<<"username">>, U), <<"user_id">> => maps:get(<<"id">>, U), <<"is_admin">> => Adm,
      <<"is_reseller">> => not Adm, <<"trial_limit">> => case Adm of true -> <<"unlimited">>; false -> Max end,
      <<"trials_created">> => N, <<"trials_remaining">> => case Adm of true -> <<"unlimited">>; false -> max(0, Max - N) end};
trial(_, _, _) ->
    #{<<"error">> => <<"INVALID_ACTION">>, <<"available">> => [<<"create">>, <<"list">>, <<"delete">>, <<"info">>]}.

trials_count(#{admin := true}) -> np_db:val("SELECT count(*) FROM lines WHERE is_trial AND owner_id IS NULL", []);
trials_count(#{<<"id">> := Id}) -> np_db:val("SELECT count(*) FROM lines WHERE is_trial AND owner_id = $1", [Id]).

%% 'Y-m-d H:i:s' in the panel's time zone (query parameter N)
tz() -> case np_util:ss(<<"timezone">>) of <<>> -> <<"UTC">>; Z -> Z end.
fmt(Col, N) -> "to_char(" ++ Col ++ " AT TIME ZONE $" ++ integer_to_list(N) ++ "::text, 'YYYY-MM-DD HH24:MI:SS')".

%% ---- line_api --------------------------------------------------------------------------------------------------------

line(Req0) -> line(Req0, any).

line(Req0, Kind) ->
    {P, Req} = params(Req0),
    case auth(Req, P, Kind) of
        {ip, _, _} -> out(Req, 403, #{<<"result">> => false, <<"error">> => <<"IP_NOT_ALLOWED">>});
        {deny, Code, E} -> out(Req, Code, #{<<"result">> => false, <<"error">> => E});
        {ok, U} -> {Code, M} = line(p(P, <<"action">>), P, U), out(Req, Code, M)
    end.

no(E) -> {200, #{<<"result">> => false, <<"error">> => E}}.

-define(LCOLS, "l.id, l.username, l.max_connections, l.is_trial, extract(epoch FROM l.expires_at)::bigint AS exp_date, "
               "CASE WHEN l.admin_locked THEN 'banned' WHEN NOT l.enabled THEN 'disabled' WHEN l.expires_at < now() THEN 'expired' "
               "ELSE 'active' END AS status").

account(L) -> maps:with([<<"username">>, <<"exp_date">>, <<"status">>, <<"max_connections">>, <<"is_trial">>], L).

find_line(_, <<>>) -> undefined;
find_line(U, Name) ->
    np_db:row("SELECT " ?LCOLS " FROM lines l WHERE l.username = $2 AND " ++ scope_sql(U) ++ " LIMIT 1", [maps:get(<<"id">>, U), Name]).

%% packages of N calendar months (or N x 30 days) and N connections
package(Months, Conn) ->
    np_db:row("SELECT id, name, bouquet_ids, allowed_formats, credit_cost::float8 AS cost FROM packages WHERE NOT is_trial AND enabled "
              "AND (duration_months = $1 AND duration_days = 0 OR duration_months = 0 AND duration_days = $1 * 30) AND max_connections = $2 "
              "ORDER BY duration_months DESC, id LIMIT 1", [Months, Conn]).

email(E) -> re:run(E, "^[^@\\s]+@[^@\\s]+\\.[A-Za-z]{2,}$") =/= nomatch.

%% credits of a reseller key (an admin pays nothing), inside the transaction; false when short
charge(_, #{admin := true}, _, _, _) -> true;
charge(C, #{<<"id">> := Uid}, #{<<"cost">> := Cost, <<"name">> := PName}, Lid, What) when Cost > 0 ->
    {ok, _, [{Cr}]} = np_db:cq(C, "SELECT credits::float8 FROM users WHERE id = $1 FOR UPDATE", [Uid]),
    Cr >= Cost andalso is_tuple(np_db:cq(C, "SELECT np_credit($1, $2::numeric, $3, $1, $4)",
                                         [Uid, -Cost, <<What/binary, " (", PName/binary, ")">>, Lid]));
charge(_, _, _, _, _) -> true.

line(<<"info">>, P, U) ->
    case find_line(U, p(P, <<"username">>)) of
        undefined -> no(<<"NOT_FOUND">>);
        L -> {200, (account(L))#{<<"result">> => true, <<"exists">> => true}}
    end;
line(<<"create">>, P, U) ->
    Conn = pint(P, <<"max_connections">>, 1),
    Email = p(P, <<"email">>),
    Months = pint(P, <<"months">>, 0),
    case {Email =/= <<>> andalso not email(Email), package(Months, Conn)} of
        {true, _} -> no(<<"INVALID_EMAIL">>);
        {_, undefined} -> no(<<"NO_PACKAGE">>);
        {_, #{<<"id">> := Pid} = Pkg} ->
            User = new_username(),
            Pass = np_util:rand_str(10),
            R = np_db:tx(fun(C) ->
                {ok, _, _, [{Lid, Exp}]} = np_db:cq(C,
                    "INSERT INTO lines(username, password, owner_id, package_id, expires_at, max_connections, bouquet_ids, allowed_formats, "
                    "notes, contact) VALUES ($1, $2, $3, $4, np_add_months(now(), $5::int), $6, $7, $8, $9, $9) "
                    "RETURNING id, extract(epoch FROM expires_at)::bigint",
                    [User, Pass, owner(U), Pid, Months, Conn, maps:get(<<"bouquet_ids">>, Pkg), formats(Pkg), Email]),
                case charge(C, U, Pkg, Lid, <<"New line ", User/binary>>) of
                    true -> {Lid, Exp};
                    false -> throw(short)
                end
            end),
            case R of
                {error, short} -> no(<<"INSUFFICIENT_CREDITS">>);
                {Lid, Exp} when is_integer(Lid) ->
                    log(U, <<"line_api_new">>, Lid, #{<<"username">> => User, <<"months">> => Months, <<"package_id">> => Pid}),
                    {200, #{<<"result">> => true, <<"username">> => User, <<"password">> => Pass, <<"exp_date">> => Exp, <<"max_connections">> => Conn}};
                _ -> no(<<"INSERT_FAILED">>)
            end
    end;
line(<<"renew">>, P, U) ->
    Months = pint(P, <<"months">>, 0),
    case find_line(U, p(P, <<"username">>)) of
        undefined -> no(<<"NOT_FOUND">>);
        #{<<"exp_date">> := null} -> no(<<"UNLIMITED_LINE">>);
        #{<<"id">> := Lid, <<"username">> := User, <<"is_trial">> := Trial} = L ->
            Conn = pint(P, <<"max_connections">>, maps:get(<<"max_connections">>, L)),
            case package(Months, Conn) of
                undefined -> no(<<"NO_PACKAGE">>);
                #{<<"id">> := Pid, <<"bouquet_ids">> := PkgBq} = Pkg ->
                    R = np_db:tx(fun(C) ->
                        case charge(C, U, Pkg, Lid, <<"Extend ", User/binary>>) of
                            true -> ok;
                            false -> throw(short)
                        end,
                        {ok, 1, _, [{Exp}]} = np_db:cq(C,
                            ["UPDATE lines t SET expires_at = np_add_months(greatest(t.expires_at, now()), $2::int), max_connections = $3, "
                             "package_id = $4, bouquet_ids = ", np_renew:bq_sql("$5"), ", is_trial = false WHERE t.id = $1 "
                             "RETURNING extract(epoch FROM t.expires_at)::bigint"],
                            [Lid, Months, Conn, Pid, PkgBq]),
                        Exp
                    end),
                    case R of
                        Exp when is_integer(Exp) ->
                            log(U, <<"line_api_extend">>, Lid, #{<<"old_exp">> => maps:get(<<"exp_date">>, L), <<"exp_date">> => Exp,
                                                                 <<"was_trial">> => Trial, <<"package_id">> => Pid}),
                            {200, #{<<"result">> => true, <<"username">> => User, <<"exp_date">> => Exp, <<"was_trial">> => Trial}};
                        {error, short} -> no(<<"INSUFFICIENT_CREDITS">>);
                        _ -> no(<<"INSERT_FAILED">>)
                    end
            end
    end;
line(<<"list_by_email">>, P, U) ->
    Email = string:lowercase(p(P, <<"email">>)),
    case email(Email) of
        false -> no(<<"INVALID_EMAIL">>);
        true ->
            Like = <<"%", (re:replace(Email, "[%_\\\\]", "\\\\&", [global, {return, binary}]))/binary, "%">>,
            Rows = np_db:rows("SELECT " ?LCOLS ", l.contact || ' ' || l.notes || ' ' || l.admin_notes AS text FROM lines l WHERE " ++ scope_sql(U) ++
                              " AND (l.contact ILIKE $2 OR l.notes ILIKE $2 OR l.admin_notes ILIKE $2) ORDER BY l.id", [maps:get(<<"id">>, U), Like]),
            %% the whole address, not a longer one containing it
            Accs = [account(L) || #{<<"text">> := T} = L <- Rows, lists:member(Email, emails(T))],
            case Accs of
                [] -> no(<<"NOT_FOUND">>);
                _ -> {200, #{<<"result">> => true, <<"email">> => Email, <<"count">> => length(Accs), <<"accounts">> => Accs}}
            end
    end;
line(<<"stream_status">>, P, #{admin := true}) ->
    case np_db:row("SELECT id, name FROM categories WHERE kind = 'live' AND name = $1 ORDER BY id LIMIT 1", [p(P, <<"category">>)]) of
        undefined -> no(<<"CATEGORY_NOT_FOUND">>);
        #{<<"id">> := Cid, <<"name">> := CName} ->
            Ss = np_db:rows("SELECT id, name, always_on, server_ids FROM streams WHERE category_id = $1 ORDER BY sort, id", [Cid]),
            Out = [stream_status(S, Srv) || #{<<"server_ids">> := Ids} = S <- Ss, Srv <- case Ids of [] -> [1]; _ -> Ids end],
            {200, #{<<"result">> => true, <<"category">> => CName, <<"count">> => length(Out), <<"checked_at">> => np_util:now(), <<"streams">> => Out}}
    end;
line(<<"stream_status">>, _, _) -> {403, #{<<"result">> => false, <<"error">> => <<"NO_PERMISSION">>}};
line(_, _, _) -> no(<<"INVALID_ACTION">>).

formats(#{<<"allowed_formats">> := [_ | _] = F}) -> F;
formats(_) -> [<<"ts">>, <<"m3u8">>].

emails(T) ->
    case re:run(T, "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}", [global, {capture, all, binary}]) of
        {match, L} -> [string:lowercase(E) || [E] <- L];
        nomatch -> []
    end.

%% XC VM's per-server stream row: stream_status 1 = down, running = being pulled, bitrate in kb/s
stream_status(#{<<"id">> := Id, <<"name">> := Name, <<"always_on">> := On}, Srv) ->
    V = node_stat(Srv, integer_to_binary(Id)),
    St = maps:get(<<"status">>, V, <<>>),
    Info = case maps:get(<<"info">>, V, null) of I when is_map(I) -> I; _ -> #{} end,
    Audio = case maps:get(<<"audio">>, Info, []) of [#{<<"codec">> := Ac} | _] -> Ac; _ -> <<>> end,
    #{<<"stream_id">> => Id, <<"name">> => Name, <<"server_id">> => Srv, <<"stream_status">> => case St of <<"down">> -> 1; _ -> 0 end,
      <<"on_demand">> => case On of true -> 0; false -> 1 end, <<"running">> => St =:= <<"online">> orelse St =:= <<"connecting">>,
      <<"bitrate">> => case St of <<"online">> -> round(num(maps:get(<<"bps">>, V, 0)) / 1000); _ -> 0 end, <<"direct_source">> => 0,
      <<"updated">> => np_util:now(), <<"width">> => maps:get(<<"width">>, Info, 0), <<"height">> => maps:get(<<"height">>, Info, 0),
      <<"fps">> => maps:get(<<"fps">>, Info, 0), <<"video_codec">> => maps:get(<<"video">>, Info, <<>>), <<"audio_codec">> => Audio}.

num(N) when is_number(N) -> N;
num(_) -> 0.
