-module(np_boot).
-export([start_link/0]).

%% one-shot: create the admin account given at install if none exists
start_link() ->
    Pid = spawn_link(fun() -> run(20) end),
    {ok, Pid}.

run(0) -> ok;
run(N) ->
    case catch np_db:val("SELECT count(*) FROM users WHERE role = 'admin'", []) of
        C0 when is_integer(C0) -> np_cluster:ensure_main(), np_cluster:ensure_key(), link(), np_cache:bump(), admin(C0), np_apikeys:init();
        _ -> timer:sleep(1000), run(N - 1)
    end.

link() ->
    try np_link:ensure() catch C:E -> logger:error("encrypted link certificate: ~p:~p", [C, E]) end.

admin(C1) ->
    case C1 of
        0 ->
            U = list_to_binary(np_util:env("NP_ADMIN_USER")),
            P = list_to_binary(np_util:env("NP_ADMIN_PASS")),
            %% the first password is wiped from the settings file once someone signed in: never an admin without a password
            byte_size(P) >= 8 orelse error(no_first_admin_password),
            np_db:q("INSERT INTO users(username, password_hash, role, group_id) VALUES ($1, $2, 'admin', 1)", [U, np_util:hash_pw(P)]),
            logger:info("admin account ~s created", [U]);
        _ -> ok
    end.
