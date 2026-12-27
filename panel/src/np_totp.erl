-module(np_totp).
-export([new_secret/0, uri/2, valid/3, status/1, setup/1, enable/2, disable/2, reset/1]).

%% Two-step login for admins (RFC 6238: 6 digits, 30 s, SHA-1, as Google Authenticator / Authy / 1Password / Aegis)

new_secret() -> b32(crypto:strong_rand_bytes(20)).

uri(User, Secret) ->
    Iss = uri_string:quote(case np_db:setting(<<"service_name">>) of S when is_binary(S), S =/= <<>> -> S; _ -> <<"NexPanel">> end),
    iolist_to_binary(["otpauth://totp/", Iss, ":", uri_string:quote(User), "?secret=", Secret, "&issuer=", Iss, "&digits=6&period=30"]).

%% the code of this 30 s step or the one before / after (phone clock a little off); a code is used only once
valid(Id, Secret, Code0) ->
    Code = << <<C>> || <<C>> <= np_util:bin(Code0), C >= $0, C =< $9 >>,
    Now = erlang:system_time(second) div 30,
    Key = ["np:totp:last:", integer_to_list(Id)],
    Last = np_util:int(np_kv:q(["GET", Key]), 0),
    case byte_size(Code) =:= 6 andalso [S || S <- [Now - 1, Now, Now + 1], S > Last, eq(code(Secret, S), Code)] of
        [S | _] -> np_kv:q(["SET", Key, integer_to_list(S), "EX", 300]), true;
        _ -> false
    end.

status(Id) -> np_db:val("SELECT totp_secret IS NOT NULL FROM users WHERE id = $1", [Id]) =:= true.

%% a new secret, waiting (10 min) for its first code before it is turned on
setup(#{<<"id">> := Id, <<"username">> := U}) ->
    S = new_secret(),
    np_kv:q(["SET", ["np:totp:pending:", integer_to_list(Id)], S, "EX", 600]),
    np_kv:q(["DEL", ["np:totp:last:", integer_to_list(Id)]]),
    #{<<"secret">> => S, <<"uri">> => uri(U, S)}.

enable(#{<<"id">> := Id}, Code) ->
    case np_kv:q(["GET", ["np:totp:pending:", integer_to_list(Id)]]) of
        S when is_binary(S) ->
            case valid(Id, S, Code) of
                true ->
                    np_db:q("UPDATE users SET totp_secret = $2 WHERE id = $1", [Id, S]),
                    np_kv:q(["DEL", ["np:totp:pending:", integer_to_list(Id)]]),
                    ok;
                false -> {error, <<"Wrong code: check the time of your phone and type the code shown now">>}
            end;
        _ -> {error, <<"The setup expired: start again">>}
    end.

disable(#{<<"id">> := Id}, Code) ->
    case np_db:val("SELECT totp_secret FROM users WHERE id = $1", [Id]) of
        S when is_binary(S) ->
            case valid(Id, S, Code) of
                true -> reset(Id);
                false -> {error, <<"Wrong code">>}
            end;
        _ -> ok
    end.

reset(Id) -> np_db:q("UPDATE users SET totp_secret = NULL WHERE id = $1", [Id]), ok.

code(Secret, Step) ->
    H = crypto:mac(hmac, sha, unb32(Secret), <<Step:64>>),
    O = binary:last(H) band 15,
    <<_:O/binary, P:32, _/binary>> = H,
    list_to_binary(io_lib:format("~6..0B", [(P band 16#7fffffff) rem 1000000])).

eq(A, B) when byte_size(A) =:= byte_size(B) -> crypto:hash_equals(A, B);
eq(_, _) -> false.

-define(A, "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567").
b32(Bin) -> << <<(lists:nth(N + 1, ?A))>> || <<N:5>> <= Bin >>.
unb32(S) ->
    Bits = << <<(string:chr(?A, C) - 1):5>> || <<C>> <= string:uppercase(S), C =/= $=, C =/= $\s >>,
    N = bit_size(Bits) div 8 * 8,
    <<B:N/bits, _/bits>> = Bits,
    B.
