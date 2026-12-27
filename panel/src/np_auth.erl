-module(np_auth).
-export([login/2, logout/1, user/1, change_pw/2, drop_sessions/2, admin_ip_ok/1, maint_msg/0, maint_on/0]).

%% only an existing account is named: a password typed in the username box is never written down
login_txt(undefined, _) -> <<"wrong panel login (unknown username)">>;
login_txt(_, U) -> <<"wrong panel password for ", (binary:part(U, 0, min(64, byte_size(U))))/binary>>.

admin_ip_ok(Req) ->
    case np_util:ss(<<"allowed_ips_admin">>) of
        <<>> -> true;
        L -> np_util:ip_in(np_util:ip(Req), L)
    end.

%% Settings > General > Maintenance: on until the end date (when one is set)
maint_on() ->
    np_util:sb(<<"maintenance_mode">>) andalso
        case np_util:ss(<<"maintenance_until">>) of
            <<>> -> true;
            Until -> try np_db:val("SELECT now() < $1::text::timestamptz", [Until]) =/= false catch _:_ -> true end
        end.

maint_msg() ->
    case np_util:ss(<<"maintenance_message">>) of <<>> -> <<"The panel is under maintenance, please come back later">>; M -> M end.

-define(TTL, 43200).

%% Valkey keeps only a hash of each session token: its data files never hold a token that opens the panel
skey(Tok) -> <<"np:sess:", (binary:encode_hex(crypto:hash(sha256, Tok), lowercase))/binary>>.

%% brute force guard: Settings > Security > Maximum login attempts (10 by default) failed attempts / 15 min per IP, 0 = unlimited
login(Req, Body) ->
    Ip = np_util:ip(Req),
    RlKey = <<"np:rl:login:", Ip/binary>>,
    Lim = np_util:si(<<"login_flood">>, 10),
    %% the same account tried from many IPs: locked 15 minutes after 3x the attempts allowed to one IP
    AcKey = <<"np:rl:acct:", (binary:encode_hex(crypto:hash(sha256, string:lowercase(np_util:bin(maps:get(<<"username">>, Body, <<>>)))), lowercase))/binary>>,
    case Lim > 0 andalso (np_util:int(np_kv:q(["GET", RlKey])) >= Lim orelse np_util:int(np_kv:q(["GET", AcKey])) >= 3 * Lim) of
        true ->
            np_security:note(Ip, <<"login_flood">>, <<"blocked">>, #{detail => <<"too many wrong panel passwords, login refused for 15 minutes">>, path => <<"/api/auth/login">>}),
            np_util:err(Req, 429, <<"Too many attempts, try again in 15 minutes">>);
        false ->
            put(np_login_acct, AcKey),
            U = maps:get(<<"username">>, Body, <<>>),
            P = maps:get(<<"password">>, Body, <<>>),
            Code = np_access:find(maps:get(<<"access_code">>, Body, null)),
            Row = np_db:row("SELECT id, username, password_hash, totp_secret, role, credits::float8 AS credits, max_trials_per_day, enabled, group_id FROM users WHERE username = $1", [U]),
            case Row =/= undefined andalso maps:get(<<"enabled">>, Row) andalso np_util:check_pw(P, maps:get(<<"password_hash">>, Row)) of
                true ->
                    _ = np_util:legacy_pw(maps:get(<<"password_hash">>, Row)) andalso
                        np_db:q("UPDATE users SET password_hash = $2 WHERE id = $1", [maps:get(<<"id">>, Row), np_util:hash_pw(P)]) =/= x,
                    case np_access:login_ok(Code, Row, Req) of
                        false ->
                            np_kv:qp([["INCR", RlKey], ["EXPIRE", RlKey, 900]]),
                            np_util:err(Req, 403, <<"This account cannot sign in at this address">>);
                        true ->
                            CodeId = case Code of undefined -> null; #{<<"id">> := Ci} -> Ci end,
                            case maps:get(<<"role">>, Row) of
                                <<"admin">> -> second_step(Req, Body, Row, Ip, RlKey, fun() -> admin_login(Req, Row, Ip, RlKey, CodeId) end);
                                _ -> reseller_login(Req, Row, Ip, RlKey, CodeId)
                            end
                    end;
                false ->
                    np_kv:qp([["INCR", RlKey], ["EXPIRE", RlKey, 900], ["INCR", AcKey], ["EXPIRE", AcKey, 900]]),
                    np_security:note(Ip, <<"login_failed">>, <<"logged">>, #{detail => login_txt(Row, U), path => <<"/api/auth/login">>}),
                    np_util:err(Req, 401, <<"Invalid username or password">>)
            end
    end.

%% an admin with two-step login on: the 6-digit code of their authenticator app after the password
second_step(_Req, _Body, #{<<"totp_secret">> := null}, _Ip, _RlKey, Go) -> Go();
second_step(Req, Body, #{<<"id">> := Id, <<"totp_secret">> := S, <<"username">> := U}, Ip, RlKey, Go) ->
    case maps:get(<<"otp">>, Body, null) of
        C when is_binary(C), C =/= <<>> ->
            case np_totp:valid(Id, S, C) of
                true -> Go();
                false ->
                    AcKey = get(np_login_acct),
                    np_kv:qp([["INCR", RlKey], ["EXPIRE", RlKey, 900], ["INCR", AcKey], ["EXPIRE", AcKey, 900]]),
                    np_security:note(Ip, <<"login_failed">>, <<"logged">>, #{detail => <<"wrong two-step code for ", U/binary>>, path => <<"/api/auth/login">>}),
                    np_util:reply(Req, 401, np_util:enc(#{<<"error">> => <<"Wrong code: type the code your app shows now">>, <<"otp_required">> => true}))
            end;
        _ -> np_util:reply(Req, 401, np_util:enc(#{<<"error">> => <<"Enter the 6-digit code of your authenticator app">>, <<"otp_required">> => true}))
    end.

admin_login(Req, Row, Ip, RlKey, CodeId) ->
    case admin_ip_ok(Req) of
        true -> np_security:admin_seen(Ip), session(Req, Row, Ip, RlKey, CodeId);
        false ->
            np_security:note(Ip, <<"admin_ip">>, <<"blocked">>, #{detail => <<"admin login from an IP not in Allowed admin IPs">>, path => <<"/api/auth/login">>}),
            np_util:err(Req, 403, <<"Your IP address is not allowed to use the admin panel">>)
    end.

reseller_login(Req, Row, Ip, RlKey, CodeId) ->
    case maint_on() of
        true -> np_util:err(Req, 503, maint_msg());
        false -> session(Req, Row, Ip, RlKey, CodeId)
    end.

session(Req, Row, Ip, RlKey, CodeId) ->
    np_kv:q(["DEL", RlKey]),
    _ = is_binary(get(np_login_acct)) andalso np_kv:q(["DEL", get(np_login_acct)]) =/= x,
    Tok = np_util:rand_str(40),
    User = maps:without([<<"password_hash">>, <<"totp_secret">>, <<"enabled">>], Row),
    np_kv:q(["SET", skey(Tok), np_util:enc(User#{<<"code_id">> => CodeId, <<"ip">> => Ip}), "EX", ?TTL]),
    np_db:q("UPDATE users SET last_login = now() WHERE id = $1", [maps:get(<<"id">>, Row)]),
    np_log:act(User, Ip, <<"login">>, <<"user">>, maps:get(<<"id">>, Row), #{}),
    np_util:ok(Req, #{<<"token">> => Tok, <<"user">> => load(maps:get(<<"id">>, Row))}).

%% Settings > Security > "Log out on IP change": a session only works from the IP it signed in from
ip_ok(S, Req) ->
    case {np_util:sb(<<"ip_logout">>), maps:get(<<"ip">>, S, null)} of
        {true, Ip} when is_binary(Ip) -> Ip =:= np_util:ip(Req);
        _ -> true
    end.

%% user + group (permissions) as used by every request
load(Id) ->
    np_db:row("SELECT u.id, u.username, u.role, u.credits::float8 AS credits, u.group_id, u.parent_id, g.name AS group_name, u.can_set_forced_country, "
              "coalesce(g.permissions, '{}') AS permissions, EXISTS (SELECT 1 FROM users c WHERE c.parent_id = u.id) AS has_children FROM users u LEFT JOIN member_groups g ON g.id = u.group_id WHERE u.id = $1 AND u.enabled", [Id]).

change_pw(Req, U) ->
    {B, R} = np_util:body(Req),
    Cur = maps:get(<<"current">>, B, <<>>),
    New = maps:get(<<"new">>, B, <<>>),
    Id = maps:get(<<"id">>, U),
    #{<<"password_hash">> := H} = np_db:row("SELECT password_hash FROM users WHERE id = $1", [Id]),
    case {np_util:check_pw(Cur, H), is_binary(New) andalso byte_size(New) >= 8} of
        {false, _} -> np_util:err(R, 400, <<"Current password is incorrect">>);
        {_, false} -> np_util:err(R, 400, <<"New password must be at least 8 characters">>);
        _ ->
            np_db:q("UPDATE users SET password_hash = $2 WHERE id = $1", [Id, np_util:hash_pw(New)]),
            drop_sessions(Id, R),
            np_log:act(U, np_util:ip(R), <<"change_password">>, <<"user">>, Id, #{}),
            np_util:ok(R, #{<<"ok">> => true})
    end.

%% a new password ends every other session of that user (the caller's own session stays)
drop_sessions(Id, Req) ->
    Keep = case token(Req) of undefined -> none; T -> skey(T) end,
    Ks = [K || K <- sess_keys(<<"0">>, []), K =/= Keep],
    Vs = case Ks of [] -> []; _ -> np_kv:q(["MGET" | Ks]) end,
    _ = [np_kv:q(["DEL", K]) || {K, V} <- lists:zip(Ks, Vs), is_binary(V), sess_id(V) =:= Id],
    ok.

sess_id(V) -> case catch json:decode(V) of #{<<"id">> := I} -> I; _ -> undefined end.

sess_keys(Cur, Acc) ->
    case np_kv:q(["SCAN", Cur, "MATCH", "np:sess:*", "COUNT", 500]) of
        [<<"0">>, Ks] -> Acc ++ Ks;
        [Next, Ks] -> sess_keys(Next, Acc ++ Ks);
        _ -> Acc
    end.

logout(Req) ->
    case token(Req) of
        undefined -> ok;
        T -> np_kv:q(["DEL", skey(T)])
    end,
    np_util:ok(Req, #{<<"ok">> => true}).

token(Req) ->
    case cowboy_req:header(<<"authorization">>, Req) of
        <<"Bearer ", T/binary>> -> T;
        _ -> undefined
    end.

%% session user (refreshed from DB so disabled accounts / credit changes apply at once)
user(Req) ->
    case token(Req) of
        undefined -> undefined;
        T ->
            K = skey(T),
            case np_kv:q(["GET", K]) of
                undefined -> undefined;
                J ->
                    S = json:decode(J),
                    case np_access:session_ok(maps:get(<<"code_id">>, S, null), Req) andalso ip_ok(S, Req) andalso load(maps:get(<<"id">>, S)) of
                        U when is_map(U) -> np_kv:q(["EXPIRE", K, ?TTL]), U;
                        _ -> np_kv:q(["DEL", K]), undefined
                    end
            end
    end.
