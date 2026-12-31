-module(np_update).
-behaviour(gen_server).
-export([start_link/0, handle/4, newer/2, check/0, release/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

%% one-click updates from the GitHub releases: the main server first (root updater started by systemd),
%% then the load balancers and proxy servers one at a time, each one back online before the next starts
-define(REQ_DIR, "/var/lib/nexpanel/update").
-define(STATUS_DIR, "/var/lib/nexpanel-update").
-define(UPDATER, "/usr/local/sbin/nexpanel-update").
-define(K_LATEST, <<"np:update:latest">>).
-define(K_LATER, <<"np:update:later">>).
-define(CHECK_MS, 30 * 60 * 1000).
-define(STALE_S, 900).
-define(MAIN_MAX_S, 1800).
-define(START_MAX_S, 90).
-define(ENGINE_WAIT_S, 150).
-define(LATER_S, 86400).
-define(STOP, ". The update stopped here: the next servers were not touched. Fix the problem, then click Update again.").

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    erlang:send_after(15000, self(), check),
    self() ! resume,
    {ok, undefined}.

handle_call({start, By}, _From, undefined) ->
    case catch prepare(By) of
        {ok, Id} -> {reply, {ok, Id}, runner(Id)};
        {error, M} -> {reply, {error, M}, undefined};
        Other ->
            logger:error("update start: ~p", [Other]),
            {reply, {error, <<"The update could not start (see the panel log)">>}, undefined}
    end;
handle_call({start, _}, _From, R) -> {reply, {error, <<"An update is already running">>}, R}.

handle_cast(_, S) -> {noreply, S}.

handle_info(check, S) ->
    spawn(fun() -> catch check() end),
    erlang:send_after(?CHECK_MS, self(), check),
    {noreply, S};
handle_info(resume, undefined) ->
    case np_db:rows("SELECT id FROM update_jobs WHERE status = 'running'", []) of
        [#{<<"id">> := Id} | _] -> {noreply, runner(Id)};
        [] -> {noreply, undefined}
    end;
handle_info({'DOWN', Ref, process, _, Why}, {_, Ref, Id}) ->
    Why =:= normal orelse begin
        logger:error("update ~p runner: ~p", [Id, Why]),
        fail(Id, <<"The update stopped unexpectedly (see the panel log)">>)
    end,
    {noreply, undefined};
handle_info(_, S) -> {noreply, S}.

runner(Id) ->
    {Pid, Ref} = spawn_monitor(fun() -> run(Id) end),
    {Pid, Ref, Id}.

%% ---- API (admin, Updates permission) ----
handle(<<"GET">>, [], Req, _U) -> np_util:ok(Req, info());
handle(<<"POST">>, [<<"check">>], Req, _U) -> check(), np_util:ok(Req, info());
handle(<<"POST">>, [<<"later">>], Req, U) ->
    T = maps:get(<<"tag">>, latest(), undefined),
    case T =/= undefined andalso newer(T, np_api:version()) of
        false -> np_util:err(Req, 400, <<"No newer version to put off">>);
        true ->
            np_kv:q(["SET", ?K_LATER, np_util:enc(#{<<"tag">> => T, <<"until">> => np_util:now() + ?LATER_S})]),
            np_log:act(U, np_util:ip(Req), <<"update_later">>, <<"update">>, null, #{<<"version">> => T}),
            np_util:ok(Req, info())
    end;
handle(<<"POST">>, [<<"start">>], Req, U) ->
    case gen_server:call(?MODULE, {start, maps:get(<<"username">>, U, <<>>)}, 30000) of
        {ok, Id} ->
            np_log:act(U, np_util:ip(Req), <<"update_start">>, <<"update">>, Id, #{}),
            np_util:ok(Req, info());
        {error, M} -> np_util:err(Req, 400, M)
    end;
handle(_, _, Req, _U) -> np_util:err(Req, 404, <<"Not found">>).

info() ->
    Cur = np_api:version(),
    L = latest(),
    fresh(L),
    Tag = maps:get(<<"tag">>, L, undefined),
    Job = last_job(),
    %% while an update runs, the panel restarts on the new version before its engine switched: not "did not finish"
    New = case is_map(Job) andalso maps:get(<<"status">>, Job, null) =:= <<"running">> of
              true -> Tag =/= undefined andalso newer(Tag, Cur);
              false -> main_new(Tag, Cur)
          end,
    Srv = [server(S, Cur) || S <- np_db:rows("SELECT id, name, role FROM servers ORDER BY id <> 1, role = 'proxy', id", [])],
    Later = later(),
    #{<<"current">> => Cur,
      <<"latest">> => case Tag of undefined -> null; _ -> maps:without([<<"error">>, <<"checked_at">>, <<"repo">>], L) end,
      <<"error">> => maps:get(<<"error">>, L, null),
      <<"checked_at">> => maps:get(<<"checked_at">>, L, null),
      <<"configured">> => repo() =/= false,
      <<"repo">> => case repo() of false -> null; R -> list_to_binary(R) end,
      <<"updater">> => filelib:is_regular(?UPDATER),
      <<"update_available">> => New,
      <<"servers_behind">> => length([S || #{<<"outdated">> := true} = S <- Srv]),
      <<"main_behind">> => New andalso not newer(Tag, Cur),
      <<"snoozed">> => New andalso maps:get(<<"tag">>, Later, undefined) =:= Tag andalso maps:get(<<"until">>, Later, 0) > np_util:now(),
      <<"servers">> => Srv,
      <<"job">> => Job,
      <<"main_log">> => main_log(Job)}.

server(#{<<"id">> := I, <<"name">> := N, <<"role">> := R}, Cur) ->
    St = np_cluster:node_stats(I),
    V = case St of #{<<"version">> := X} -> X; _ -> null end,
    #{<<"id">> => I, <<"name">> => N, <<"role">> => case I of 1 -> <<"main">>; _ -> R end, <<"online">> => V =/= null,
      <<"version">> => release(I, St, Cur), <<"engine">> => V,
      <<"outdated">> => I =/= 1 andalso V =/= null andalso not same_engine(St, Cur)}.

%% the NexPanel version a server runs: the main's when it has the main's engine (an update that leaves the engine
%% alone still brings the server to that version), else its engine's own version
release(I, St) -> release(I, St, np_api:version()).

release(I, #{<<"version">> := V} = St, Cur) ->
    case I =:= 1 orelse same_engine(St, Cur) of
        true -> Cur;
        false -> V
    end;
release(_, _, _) -> null.

%% the engine installed on the main server (hash of its sources, written by the installer)
expected_build() ->
    case file:read_file("/opt/nexpanel/bin/nexstream.build") of
        {ok, B} -> case string:trim(B) of <<>> -> undefined; T -> T end;
        _ -> undefined
    end.

%% this engine runs the main server's engine build (the engine keeps its own version: an update that does not change
%% it leaves it running); engines without a build id: version at least V
same_engine(#{<<"build">> := B} = S, V) when is_binary(B), B =/= <<"dev">> ->
    case expected_build() of
        undefined -> version_ok(S, V);
        Exp -> B =:= Exp
    end;
same_engine(S, V) -> version_ok(S, V).

version_ok(#{<<"version">> := Sv}, V) when is_binary(Sv) -> not newer(V, Sv);
version_ok(_, _) -> false.

last_job() ->
    case np_db:json("SELECT row_to_json(j) FROM (SELECT id, tag, version, status, stage, servers, log, created_by, created_at, finished_at "
                    "FROM update_jobs ORDER BY id DESC LIMIT 1) j", []) of
        {ok, <<"null">>} -> null;
        {ok, B} -> json:decode(B);
        _ -> null
    end.

%% the root updater's output, shown while the main server updates (and after a failure)
main_log(#{<<"id">> := Id}) ->
    case status_file() of
        #{<<"job">> := Id} ->
            case file:read_file(?STATUS_DIR ++ "/log") of
                {ok, B} when byte_size(B) > 8000 -> binary:part(B, byte_size(B) - 8000, 8000);
                {ok, B} -> B;
                _ -> <<>>
            end;
        _ -> <<>>
    end;
main_log(_) -> <<>>.

%% an admin has the panel open: ask GitHub again when the last answer is older than 15 min (at most once per 10 min)
fresh(L) ->
    case np_util:now() - maps:get(<<"checked_at">>, L, 0) > ?STALE_S andalso np_kv:q(["SET", <<"np:update:checking">>, <<"1">>, "NX", "EX", 600]) =:= <<"OK">> of
        true -> spawn(fun() -> catch check() end);
        false -> ok
    end.

%% ---- GitHub releases ----
repo() ->
    case os:getenv("NP_UPDATE_REPO") of
        R when is_list(R) ->
            case re:run(R, "^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$") of {match, _} -> R; _ -> false end;
        _ -> false
    end.

check() ->
    case repo() of
        false -> #{};
        Repo ->
            Url = "https://api.github.com/repos/" ++ Repo ++ "/releases/latest",
            Hdr = [{"user-agent", "NexPanel/" ++ binary_to_list(np_api:version())}, {"accept", "application/vnd.github+json"}],
            New = case httpc:request(get, {Url, Hdr}, [{timeout, 10000}, {connect_timeout, 5000}], [{body_format, binary}]) of
                      {ok, {{_, 200, _}, _, Body}} -> release(json:decode(Body));
                      {ok, {{_, 404, _}, _, _}} -> #{<<"error">> => <<"No release has been published yet">>};
                      {ok, {{_, C, _}, _, _}} when C =:= 403; C =:= 429 -> #{<<"error">> => <<"GitHub limit reached, try again in an hour">>};
                      {ok, {{_, C, _}, _, _}} -> #{<<"error">> => <<"GitHub answered HTTP ", (integer_to_binary(C))/binary>>};
                      {error, _} -> #{<<"error">> => <<"GitHub could not be reached from this server">>}
                  end,
            L = case New of
                    #{<<"tag">> := _} -> New;
                    _ -> maps:merge(maps:without([<<"error">>], latest()), New)
                end,
            L2 = L#{<<"checked_at">> => np_util:now(), <<"repo">> => list_to_binary(Repo)},
            np_kv:q(["SET", ?K_LATEST, np_util:enc(L2)]),
            case L2 of
                #{<<"tag">> := T} -> newer(T, np_api:version()) andalso np_alerts:update_available(T, np_api:version());
                _ -> ok
            end,
            L2
    end.

release(#{<<"tag_name">> := T} = M) when is_binary(T) ->
    case re:run(T, "^v?[0-9]+\\.[0-9]+\\.[0-9]+$") of
        {match, _} ->
            Assets = [N || #{<<"name">> := N} <- maps:get(<<"assets">>, M, [])],
            #{<<"tag">> => T, <<"version">> => vsn(T), <<"name">> => str(maps:get(<<"name">>, M, null), T),
              <<"notes">> => trim(str(maps:get(<<"body">>, M, null), <<>>)), <<"published_at">> => maps:get(<<"published_at">>, M, null),
              <<"url">> => maps:get(<<"html_url">>, M, null),
              <<"has_files">> => lists:member(<<"nexpanel-linux-amd64.tar.gz">>, Assets) andalso lists:member(<<"install.sh">>, Assets)};
        _ -> #{<<"error">> => <<"The latest release (", T/binary, ") is not a version number">>}
    end;
release(_) -> #{<<"error">> => <<"Unexpected answer from GitHub">>}.

str(V, _) when is_binary(V), V =/= <<>> -> V;
str(_, D) -> D.

trim(B) when byte_size(B) > 20000 -> <<(binary:part(B, 0, 20000))/binary, "...">>;
trim(B) -> B.

%% last known release of the configured repository
latest() ->
    M = kv_map(?K_LATEST),
    case {repo(), maps:get(<<"repo">>, M, undefined)} of
        {R, B} when is_list(R), is_binary(B) -> case list_to_binary(R) of B -> M; _ -> #{} end;
        _ -> #{}
    end.
later() -> kv_map(?K_LATER).

kv_map(K) ->
    case np_kv:q(["GET", K]) of
        B when is_binary(B) -> try json:decode(B) catch _:_ -> #{} end;
        _ -> #{}
    end.

vsn(<<"v", R/binary>>) -> R;
vsn(T) -> T.

newer(A, B) -> parts(A) > parts(B).

parts(V) ->
    [case re:run(P, "^[0-9]+", [{capture, first, binary}]) of {match, [N]} -> binary_to_integer(N); _ -> 0 end
     || P <- binary:split(vsn(np_util:bin(V)), <<".">>, [global])].

%% ---- job ----
prepare(By) ->
    Cur = np_api:version(),
    L = latest(),
    Tag = maps:get(<<"tag">>, L, undefined),
    MainNew = main_new(Tag, Cur),
    MainNew andalso maps:get(<<"has_files">>, L, false) =/= true andalso
        throw({error, <<"This release has no NexPanel files yet: try again in a few minutes">>}),
    MainNew andalso not filelib:is_regular(?UPDATER) andalso
        throw({error, <<"One-click update is not set up on this server yet: run the installer once (see the Updates page)">>}),
    Target = case MainNew of true -> vsn(Tag); false -> Cur end,
    %% Settings > Load balancing > "Update load balancers with the main server" (XC VM: auto update LBs)
    Srv = case MainNew andalso np_db:setting(<<"auto_update_lbs">>) =:= false of
              true -> [];
              false -> [S#{<<"state">> => <<"pending">>, <<"msg">> => <<>>} || S <- outdated(Target)]
          end,
    MainNew orelse Srv =/= [] orelse throw({error, <<"Everything is already up to date">>}),
    MainNew orelse lists:any(fun(#{<<"id">> := I}) -> np_cluster:node_stats(I) =/= undefined end, Srv) orelse
        throw({error, <<"Every online server is up to date. Offline servers can be updated once they are back online">>}),
    {Stage, JobTag} = case MainNew of true -> {<<"main">>, Tag}; false -> {<<"servers">>, <<"v", Cur/binary>>} end,
    Id = np_db:val("INSERT INTO update_jobs(tag, version, stage, servers, created_by) VALUES ($1, $2, $3, $4::jsonb, $5) RETURNING id",
                   [JobTag, Target, Stage, np_util:enc(Srv), By]),
    is_integer(Id) orelse throw({error, <<"An update is already running">>}),
    case MainNew of
        true ->
            newer(Tag, Cur) orelse jlog(Id, ["The last update of the main server to ", Target, " did not finish: it is run again first"]),
            jlog(Id, ["Update to ", Target, " started by ", By, ": main server first, then ", integer_to_binary(length(Srv)), " server(s) one by one"]),
            request(Id, Tag);
        false ->
            jlog(Id, ["Main server already on ", Cur, ": updating ", integer_to_binary(length(Srv)), " server(s) one by one (started by ", By, ")"])
    end,
    {ok, Id}.

%% the main server is updated: a newer release, or the same one when its last update stopped half way
main_new(undefined, _) -> false;
main_new(Tag, Cur) -> newer(Tag, Cur) orelse (vsn(Tag) =:= Cur andalso main_behind()).

%% the installer writes VERSION once the panel AND its streaming engine run it: older than the running panel = the
%% last update stopped (e.g. the engine did not switch) and the main's engine file may still be the previous one
main_behind() ->
    case file:read_file("/opt/nexpanel/VERSION") of
        {ok, B} ->
            F = string:trim(B),
            re:run(F, "^[0-9]+\\.[0-9]+\\.[0-9]+$", [{capture, none}]) =:= match andalso newer(np_api:version(), F);
        _ -> false
    end.

%% load balancers first, then proxy servers; servers already on the target version are left alone
outdated(Target) ->
    [#{<<"id">> => I, <<"name">> => N, <<"role">> => R}
     || #{<<"id">> := I, <<"name">> := N, <<"role">> := R} <- np_db:rows("SELECT id, name, role FROM servers WHERE role IN ('lb', 'proxy') "
                                                                          "AND status NOT IN ('installing', 'waiting') ORDER BY role = 'proxy', id", []),
        case np_cluster:node_stats(I) of
            #{<<"version">> := V} -> newer(Target, V);
            _ -> true
        end].

%% read by the root updater (nexpanel-update.path watches this file)
request(Id, Tag) ->
    ok = filelib:ensure_dir(?REQ_DIR ++ "/x"),
    Tmp = ?REQ_DIR ++ "/request.tmp",
    ok = file:write_file(Tmp, [integer_to_binary(Id), " ", Tag, "\n"]),
    ok = file:rename(Tmp, ?REQ_DIR ++ "/request").

run(Id) ->
    case job(Id) of
        #{<<"status">> := <<"running">>, <<"stage">> := <<"main">>} = J -> main(J), run(Id);
        #{<<"status">> := <<"running">>, <<"stage">> := <<"servers">>} = J -> servers(J), run(Id);
        _ -> ok
    end.

job(Id) ->
    case np_db:rows("SELECT id, tag, version, status, stage, servers::text AS servers, "
                    "EXTRACT(EPOCH FROM now() - created_at)::int AS age FROM update_jobs WHERE id = $1", [Id]) of
        [#{<<"servers">> := S} = J] -> J#{<<"servers">> := json:decode(S)};
        [] -> #{}
    end.

%% the installer restarts the panel: the new panel resumes here and waits for the updater to finish
main(#{<<"id">> := Id, <<"version">> := V, <<"age">> := Age}) ->
    Cur = np_api:version(),
    case status_file() of
        #{<<"job">> := Id, <<"state">> := <<"done">>} ->
            case newer(V, Cur) of
                false ->
                    case wait_version(1, V, 20) of
                        ok ->
                            jlog(Id, ["Main server updated to ", Cur]),
                            engine_note(Id),
                            stage(Id, <<"servers">>);
                        no -> fail(Id, ["The streaming engine of the main server did not come back on ", V])
                    end;
                true -> fail(Id, ["The main server still runs ", Cur, " after the update"])
            end;
        #{<<"job">> := Id, <<"state">> := <<"failed">>} = S ->
            fail(Id, ["Main server update failed: ", np_util:bin(maps:get(<<"error">>, S, <<"see the log">>)), ". Nothing else was changed."]);
        #{<<"job">> := Id} when Age > ?MAIN_MAX_S -> fail(Id, <<"The main server update did not finish within 30 minutes">>);
        #{<<"job">> := Id} -> timer:sleep(3000);
        _ when Age > ?START_MAX_S ->
            file:delete(?REQ_DIR ++ "/request"),
            fail(Id, <<"The updater did not start on the main server (systemctl status nexpanel-update.path)">>);
        _ -> timer:sleep(3000)
    end.

status_file() ->
    case file:read_file(?STATUS_DIR ++ "/status") of
        {ok, B} -> try json:decode(B) catch _:_ -> #{} end;
        _ -> #{}
    end.

servers(#{<<"id">> := Id, <<"version">> := V, <<"servers">> := L}) ->
    case [S || #{<<"state">> := St} = S <- L, St =:= <<"pending">> orelse St =:= <<"updating">>] of
        [] -> finish(Id, L);
        [S | _] ->
            %% never the engine of a main server whose own update stopped: it may still be the previous one
            case main_behind() of
                true -> fail(Id, ["The update of the main server to ", V, " did not finish (its streaming engine did not switch): "
                                  "the other servers were not touched. Click Update to finish it first"]);
                false -> one(Id, V, S)
            end
    end.

one(Id, V, #{<<"id">> := Sid, <<"name">> := Name}) ->
    case np_cluster:node_stats(Sid) of
        undefined ->
            set_srv(Id, Sid, <<"skipped">>, <<"Offline: not updated">>),
            jlog(Id, [Name, ": offline, skipped"]);
        #{<<"version">> := Sv} = St when is_binary(Sv) ->
            case same_engine(St, V) of
                true ->
                    set_srv(Id, Sid, <<"done">>, <<"Same engine (", Sv/binary, "): not touched">>),
                    jlog(Id, [Name, ": same streaming engine (", Sv, "), not touched: its channels stay connected"]);
                false -> push(Id, V, Sid, Name)
            end;
        _ -> push(Id, V, Sid, Name)
    end.

push(Id, V, Sid, Name) ->
    set_srv(Id, Sid, <<"updating">>, <<"Installing the new streaming engine">>),
    jlog(Id, [Name, ": updating the streaming engine (new viewers go to the other servers meanwhile)"]),
    SidB = integer_to_binary(Sid),
    np_kv:q(["SET", <<"np:updating:", SidB/binary>>, <<"1">>, "EX", 300]),
    R = np_cluster:update_sync(Sid),
    np_kv:q(["DEL", <<"np:updating:", SidB/binary>>]),
    R =:= {ok, seamless} andalso jlog(Id, [Name, ": engine switched without cutting the viewers"]),
    R =:= {ok, same} andalso jlog(Id, [Name, ": same streaming engine, nothing restarted"]),
    case case R of {ok, _} -> ok; _ -> R end of
        ok ->
            case wait_version(Sid, V, ?ENGINE_WAIT_S div 3) of
                ok ->
                    set_srv(Id, Sid, <<"done">>, <<"Updated to ", V/binary>>),
                    jlog(Id, [Name, ": back online on ", V]);
                no ->
                    M = <<"did not come back online on ", V/binary, " within ", (integer_to_binary(?ENGINE_WAIT_S))/binary, " s">>,
                    set_srv(Id, Sid, <<"failed">>, M),
                    fail(Id, [Name, ": ", M, ?STOP])
            end;
        {error, M} ->
            set_srv(Id, Sid, <<"failed">>, M),
            fail(Id, [Name, ": ", M, ?STOP])
    end.

wait_version(_, _, 0) -> no;
wait_version(Sid, V, N) ->
    timer:sleep(3000),
    case same_engine(np_cluster:node_stats(Sid), V) of
        true -> ok;
        false -> wait_version(Sid, V, N - 1)
    end.

%% tell whether this update replaced the main server's engine (the installer leaves an unchanged engine running)
engine_note(Id) ->
    case np_cluster:node_stats(1) of
        #{<<"version">> := Ev} when is_binary(Ev) -> jlog(Id, ["Streaming engine of the main server: ", Ev]);
        _ -> ok
    end.

finish(Id, L) ->
    Msg = case length([x || #{<<"state">> := <<"skipped">>} <- L]) of
              0 -> "Update complete";
              N -> ["Update complete. ", integer_to_binary(N), " offline server(s) were not updated: click Update again once they are online"]
          end,
    jlog(Id, Msg),
    np_db:q("UPDATE update_jobs SET status = 'done', stage = 'done', finished_at = now() WHERE id = $1 AND status = 'running'", [Id]),
    np_alerts:update_result(done, Id, Msg).

fail(Id, Msg) ->
    jlog(Id, Msg),
    np_db:q("UPDATE update_jobs SET status = 'failed', finished_at = now() WHERE id = $1 AND status = 'running'", [Id]),
    np_alerts:update_result(failed, Id, Msg).

stage(Id, S) -> np_db:q("UPDATE update_jobs SET stage = $2 WHERE id = $1", [Id, S]).

set_srv(Id, Sid, St, Msg) ->
    np_db:q("UPDATE update_jobs SET servers = (SELECT jsonb_agg(CASE WHEN (e->>'id')::bigint = $2 THEN e || jsonb_build_object('state', $3::text, 'msg', $4::text) "
            "ELSE e END ORDER BY o) FROM jsonb_array_elements(servers) WITH ORDINALITY AS t(e, o)) WHERE id = $1", [Id, Sid, St, Msg]).

jlog(Id, Msg) ->
    Line = iolist_to_binary([calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}]), "  ", Msg, "\n"]),
    np_db:q("UPDATE update_jobs SET log = right(log || $2, 50000) WHERE id = $1", [Id, Line]).
