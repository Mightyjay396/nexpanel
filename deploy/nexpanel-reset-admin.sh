#!/bin/bash
# nexpanel-reset-admin: a new password for the main admin (or the admin named), typed on the server itself.
# Only root can run it, on the server's own shell (SSH / console). The panel has no way to start it: it is not a route,
# not in sudoers, and the panel runs as the "nexpanel" user. It also turns two-step login off for that admin (lost
# phone), switches the account back on, lifts its login lock and signs out its open sessions.
#   nexpanel-reset-admin                 the main admin, the new password typed twice
#   nexpanel-reset-admin NAME            that admin
#   nexpanel-reset-admin NAME --generate a random password, shown once
#   --keep-2fa                           keep two-step login on
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "Run it as root on the panel server: sudo nexpanel-reset-admin" >&2; exit 1; }
ENV_FILE=${NP_ENV_FILE:-/etc/nexpanel/nexpanel.env}
REL=${NP_REL:-/opt/nexpanel/panel}
[ -r "$ENV_FILE" ] || { echo "No $ENV_FILE: run it on the main panel server" >&2; exit 1; }
ERL=$(ls -d $REL/erts-*/bin/erl 2>/dev/null | sort -V | tail -1)
[ -x "$ERL" ] || { echo "NexPanel is not installed in $REL" >&2; exit 1; }
NPR_USER=""; GEN=0; NPR_KEEP2FA=0
for a in "$@"; do
  case "$a" in
    --generate) GEN=1 ;;
    --keep-2fa) NPR_KEEP2FA=1 ;;
    -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "Unknown option $a" >&2; exit 1 ;;
    *) NPR_USER=$a ;;
  esac
done
if [ $GEN = 1 ]; then
  NPR_PASS=$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 20)
else
  [ -t 0 ] || { echo "Type the password on a terminal, or use --generate" >&2; exit 1; }
  read -r -s -p "New password (10 characters or more): " NPR_PASS; echo
  read -r -s -p "Same password again: " P2; echo
  [ "$NPR_PASS" = "$P2" ] || { echo "The two passwords differ: nothing changed" >&2; exit 1; }
  [ ${#NPR_PASS} -ge 10 ] || { echo "Too short (10 characters or more): nothing changed" >&2; exit 1; }
fi
set -a; . "$ENV_FILE"; set +a
export NPR_USER NPR_PASS NPR_KEEP2FA
PA=$(for d in $REL/lib/*/ebin; do printf -- '-pa %s ' "$d"; done)
BOOT=$(ls $REL/releases/*/start_clean.boot 2>/dev/null | sort -V | tail -1 || true); BOOT=${BOOT%.boot}; BOOT=${BOOT:-start_clean}
# shellcheck disable=SC2086
OUT=$(HOME=/root "$ERL" -noshell -boot "$BOOT" $PA -eval '
E = fun(K) -> os:getenv(K) end,
{ok, _} = application:ensure_all_started(crypto),
{ok, _} = application:ensure_all_started(ssl),
{ok, C} = epgsql:connect(#{host => E("NP_DB_HOST"), port => list_to_integer(E("NP_DB_PORT")), username => E("NP_DB_USER"),
                           password => E("NP_DB_PASS"), database => E("NP_DB_NAME"), timeout => 10000}),
U = list_to_binary(E("NPR_USER")),
case epgsql:equery(C, "SELECT u.id, u.username FROM users u LEFT JOIN member_groups g ON g.id = u.group_id WHERE u.role = $$admin$$ "
                      "AND ($1 = $$$$ OR lower(u.username) = lower($1)) ORDER BY (g.permissions @> ARRAY[$$*$$]) DESC NULLS LAST, u.id LIMIT 1", [U]) of
    {ok, _, [{Id, Name}]} ->
        Salt = crypto:strong_rand_bytes(16),
        H = crypto:pbkdf2_hmac(sha256, unicode:characters_to_binary(E("NPR_PASS")), Salt, 210000, 32),
        Hash = iolist_to_binary(["pbkdf2$210000$", base64:encode(Salt), "$", base64:encode(H)]),
        Off = E("NPR_KEEP2FA") =/= "1",
        {ok, 1} = epgsql:equery(C, "UPDATE users SET password_hash = $2, enabled = true, totp_secret = CASE WHEN $3 THEN NULL ELSE totp_secret END WHERE id = $1", [Id, Hash, Off]),
        epgsql:equery(C, "INSERT INTO activity_log(actor_id, actor_name, role, action, target_type, target_id, details, ip) VALUES ($1, $2, $$admin$$, $$password_reset_console$$, $$user$$, $1, $3::jsonb, $$server console$$)",
                      [Id, Name, iolist_to_binary(["{\"two_step_off\":", atom_to_list(Off), "}"])]),
        Acct = <<"np:rl:acct:", (binary:encode_hex(crypto:hash(sha256, string:lowercase(Name)), lowercase))/binary>>,
        Mine = fun(V) -> case catch json:decode(V) of #{<<"id">> := Id} -> true; _ -> false end end,
        %% sessions and login lock: in Valkey, or in the database when Valkey is off in Settings
        Kv = case eredis:start_link([{host, E("NP_KV_HOST")}, {port, list_to_integer(E("NP_KV_PORT"))}, {password, E("NP_KV_PASS")}]) of
                 {ok, R} ->
                     Scan = fun Scan(Cur, N) ->
                                case eredis:q(R, ["SCAN", Cur, "MATCH", "np:sess:*", "COUNT", 500]) of
                                    {ok, [Next, Ks]} ->
                                        N2 = N + length([K || K <- Ks, {ok, V} <- [eredis:q(R, ["GET", K])], is_binary(V), Mine(V), eredis:q(R, ["DEL", K]) =/= x]),
                                        case Next of <<"0">> -> N2; _ -> Scan(Next, N2) end;
                                    _ -> N
                                end
                            end,
                     S = Scan(<<"0">>, 0),
                     eredis:q(R, ["DEL", Acct, ["np:totp:last:", integer_to_list(Id)]]),
                     S;
                 _ -> 0
             end,
        Pg = case epgsql:equery(C, "SELECT k, v FROM kv_store WHERE k LIKE $$np:sess:%$$", []) of
                 {ok, _, Rows} ->
                     Ks = [K || {K, V} <- Rows, Mine(V)],
                     epgsql:equery(C, "DELETE FROM kv_store WHERE k = ANY($1::text[]) OR k = $2", [Ks, Acct]),
                     length(Ks);
                 _ -> 0
             end,
        io:format("OK ~s ~b~n", [Name, Kv + Pg]);
    _ -> io:format("NOADMIN~n")
end,
halt(0).' 2>&1) || { echo "Could not reach the panel database: $OUT" >&2; exit 1; }
case "$OUT" in
  *NOADMIN*) echo "No admin named \"$NPR_USER\": nothing changed" >&2; exit 1 ;;
  *"OK "*)
    set -- $(printf '%s\n' "$OUT" | grep '^OK ' | tail -1)
    echo "New password set for admin \"$2\" ($3 open sessions signed out)."
    [ $NPR_KEEP2FA = 1 ] || echo "Two-step login is off for this admin: turn it back on in My Account."
    [ $GEN = 1 ] && echo "Password: $NPR_PASS   (shown once, change it in My Account)"
    exit 0 ;;
  *) echo "Failed: $OUT" >&2; exit 1 ;;
esac
