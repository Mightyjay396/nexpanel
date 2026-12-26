-module(np_dbbackup).
-behaviour(gen_server).
%% Scheduled backups of the panel database on the panel server (pg_dump custom format), 1 to 24 a day, kept N days; manual
%% backup, download and restore from the Backups page. Modules: a copy before each install / update (nexpanel-...-mod-ID.dump).
%% A backup downloaded from a NexPanel panel (this one before a reinstall, or another) is sent back by parts, then listed.
%% "Keep a copy on every server": after each backup the ones kept here are sent to every other server (np_cluster).
-export([start_link/0, list/0, create/0, create/1, delete/1, file/1, restore/1, toc/1, hours/0, upload/2, upsize/0, uploaded/1, copies/0, copy_now/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-include_lib("kernel/include/file.hrl").

-define(DIR, "/var/lib/nexpanel/backups").
%% where each server's last copy run is kept (not a backup name: never listed)
-define(COPIES, ?DIR "/copies.json").

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

list() ->
    {ok, Fs} = case file:list_dir(?DIR) of {ok, L} -> {ok, L}; _ -> {ok, []} end,
    lists:reverse(lists:sort([#{name => list_to_binary(F), size => filelib:file_size(filename:join(?DIR, F))} || F <- Fs, valid(F)])).

create() -> gen_server:call(?MODULE, create, 1800000).
create(Tag) -> gen_server:call(?MODULE, {create, Tag}, 1800000).
restore(Name) -> gen_server:call(?MODULE, {restore, Name}, 3600000).
upload(Offset, Data) -> gen_server:call(?MODULE, {upload, Offset, Data}, 60000).
upsize() -> gen_server:call(?MODULE, upsize).
uploaded(Name) -> gen_server:call(?MODULE, {uploaded, Name}, 600000).
copies() ->
    C = load_copies(),
    Ids = [I || #{<<"id">> := I} <- np_cluster:backup_servers()],
    Busy = sending(),
    #{<<"enabled">> => np_util:sb(<<"backup_copy_servers">>), <<"running">> => Busy =/= [],
      <<"servers">> => [(server_view(I, C))#{<<"sending">> => lists:member(I, Busy)} || I <- Ids]}.

%% the servers the running copy run has not finished yet
sending() -> case np_cache:lget(np_bk_copying) of L when is_list(L) -> L; _ -> [] end.
copy_now() ->
    case np_util:sb(<<"backup_copy_servers">>) of
        true -> gen_server:cast(?MODULE, copy);
        false -> {error, <<"Turn on \"Keep a copy on every server\" first">>}
    end.

part() -> filename:join(?DIR, "upload.part").

delete(Name) ->
    case file(Name) of
        {ok, P} -> file:delete(P);
        E -> E
    end.

file(Name) ->
    F = binary_to_list(Name),
    case valid(F) andalso filelib:is_regular(filename:join(?DIR, F)) of
        true -> {ok, filename:join(?DIR, F)};
        false -> {error, <<"No such backup">>}
    end.

%% what a copy contains (pg_restore -l), <<>> if it cannot be read
toc(Name) ->
    case file(Name) of
        {ok, P} -> case run("/usr/bin/pg_restore", ["-l", P], []) of {0, T} -> T; _ -> <<>> end;
        _ -> <<>>
    end.

valid(F) -> re:run(F, "^nexpanel-[0-9]{8}-[0-9]{6}(-mod-[a-z][a-z0-9_]{1,39})?\\.dump$") =/= nomatch.

init([]) ->
    filelib:ensure_dir(?DIR ++ "/"),
    file:change_mode(?DIR, 8#700),
    file:delete(part()),
    erlang:send_after(60000, self(), tick),
    erlang:send_after(120000, self(), copy),
    {ok, #{last => newest_slot(), copying => false, again => false, copies => load_copies()}}.

%% N backups a day spread evenly from the first hour (4 a day from 04:00: 04:00, 10:00, 16:00, 22:00)
hours() ->
    X = np_util:si(<<"backup_per_day">>, 1),
    N = hd([D || D <- [24, 12, 8, 6, 4, 3, 2, 1], D =< max(1, X)]),
    F = np_util:si(<<"backup_hour">>, 4),
    lists:sort([(F + I * (24 div N)) rem 24 || I <- lists:seq(0, N - 1)]).

%% the hour of the newest backup: a panel restart within that hour does not make another one
newest_slot() ->
    case list() of
        [#{name := <<"nexpanel-", Y:4/binary, Mo:2/binary, D:2/binary, "-", H:2/binary, _/binary>>} | _] ->
            {binary_to_integer(Y), binary_to_integer(Mo), binary_to_integer(D), binary_to_integer(H)};
        _ -> none
    end.

handle_call(create, _, S) -> R = dump(""), {reply, R, after_dump(R, S)};
handle_call({create, Tag}, _, S) -> R = dump("-" ++ binary_to_list(Tag)), {reply, R, after_dump(R, S)};
handle_call({restore, Name}, _, S) ->
    R = case file(Name) of
            {ok, P} -> restore_file(P);
            E -> E
        end,
    {reply, R, S};
%% a pg_dump custom file starts with PGDMP (what this page makes); the browser sends it as it is, 8 MB at a time
handle_call({upload, 0, <<"PGDMP", _/binary>> = D}, _, S) ->
    ok = file:write_file(part(), D),
    ok = file:change_mode(part(), 8#600),
    {reply, {ok, byte_size(D)}, S#{up => byte_size(D)}};
handle_call({upload, 0, _}, _, S) ->
    {reply, {error, <<"This is not a NexPanel backup (a .dump file downloaded from the Backups page of a NexPanel panel)">>}, S};
handle_call({upload, Off, D}, _, S = #{up := Off}) ->
    ok = file:write_file(part(), D, [append]),
    {reply, {ok, Off + byte_size(D)}, S#{up := Off + byte_size(D)}};
handle_call({upload, _, _}, _, S = #{up := _}) -> {reply, {error, offset}, S};
handle_call({upload, _, _}, _, S) -> {reply, {error, <<"Send the file again from the start">>}, S};
handle_call(upsize, _, S) -> {reply, maps:get(up, S, 0), S};
handle_call({uploaded, Name}, _, S = #{up := _}) ->
    S1 = maps:remove(up, S),
    case run("/usr/bin/pg_restore", ["-l", part()], [stderr_to_stdout]) of
        {0, _} ->
            N = keep_name(binary_to_list(Name)),
            ok = file:rename(part(), filename:join(?DIR, N)),
            {reply, {ok, list_to_binary(N)}, S1};
        {_, Out} ->
            file:delete(part()),
            {reply, {error, iolist_to_binary(["This backup cannot be read: ", binary:part(Out, 0, min(300, byte_size(Out)))])}, S1}
    end;
handle_call({uploaded, _}, _, S) -> {reply, {error, <<"Send a backup file first">>}, S}.

%% its own name when it is a NexPanel one not here yet, else the time it was sent (the next free second: never over
%% another backup)
keep_name(F) ->
    case valid(F) andalso not filelib:is_file(filename:join(?DIR, F)) of
        true -> F;
        false -> free_name(erlang:system_time(second))
    end.

free_name(T) ->
    {{Y, M, D}, {H, Mi, Se}} = calendar:system_time_to_local_time(T, second),
    N = lists:flatten(io_lib:format("nexpanel-~4..0B~2..0B~2..0B-~2..0B~2..0B~2..0B.dump", [Y, M, D, H, Mi, Se])),
    case filelib:is_file(filename:join(?DIR, N)) of
        true -> free_name(T + 1);
        false -> N
    end.

%% the extensions belong to the database superuser (made by the installer and already there): the panel user may not drop them
restore_file(P) ->
    case run("/usr/bin/pg_restore", ["-l", P], []) of
        {0, Toc} ->
            L = P ++ ".list",
            ok = file:write_file(L, [[X, "\n"] || X <- binary:split(Toc, <<"\n">>, [global]),
                                                  re:run(X, "^[0-9]+; [0-9]+ [0-9]+ (EXTENSION|COMMENT - EXTENSION) ") =:= nomatch]),
            R = pg("/usr/bin/pg_restore", ["--clean", "--if-exists", "--no-owner", "--single-transaction", "-L", L, P]),
            file:delete(L),
            case R of
                {0, _} -> upgrade();
                {_, Out} -> {error, iolist_to_binary(["Restore failed: ", binary:part(Out, 0, min(400, byte_size(Out)))])}
            end;
        {_, Out} -> {error, iolist_to_binary(["Restore failed: unreadable backup ", binary:part(Out, 0, min(200, byte_size(Out)))])}
    end.

%% a backup of an older version gets the tables and columns of this one (the schema each update applies), and the
%% panel reads the restored content at once
upgrade() ->
    R = case [F || F <- ["/opt/nexpanel/db/schema.sql", "/opt/nexpanel/src/db/schema.sql"], filelib:is_regular(F)] of
            [F | _] ->
                case pg("/usr/bin/psql", ["-q", "-v", "ON_ERROR_STOP=1", "-f", F]) of
                    {0, _} -> ok;
                    {_, Out} -> {error, iolist_to_binary(["Restored, but its tables could not be brought to this version: ",
                                                         binary:part(Out, 0, min(300, byte_size(Out)))])}
                end;
            [] -> ok
        end,
    np_cache:bump(),
    R.

handle_cast(copy, S) -> {noreply, start_copy(S)};
handle_cast(_, S) -> {noreply, S}.

%% at each chosen hour of the day (server time), then old backups are removed
handle_info(tick, S = #{last := Last}) ->
    erlang:send_after(60000, self(), tick),
    {{Y, M, D}, {H, _, _}} = calendar:local_time(),
    Slot = {Y, M, D, H},
    case Slot =/= Last andalso lists:member(H, hours()) of
        true ->
            case dump("") of
                {ok, _} -> ok;
                {error, E} -> logger:error("scheduled backup failed: ~s", [E])
            end,
            prune(),
            {noreply, start_copy(S#{last := Slot})};
        false -> {noreply, S}
    end;
handle_info(copy, S) -> {noreply, start_copy(S)};
handle_info({copy_one, Id, R}, S = #{copies := C0}) ->
    C = C0#{Id => R},
    save_copies(C),
    np_cache:lput(np_bk_copying, lists:delete(Id, sending())),
    {noreply, S#{copies := C}};
handle_info({copied, Pid, Res}, S = #{copying := Pid, copies := Old}) ->
    C = maps:merge(Old, Res),
    save_copies(C),
    np_cache:ldel(np_bk_copying),
    S1 = S#{copying := false, copies := C},
    case S of #{again := true} -> {noreply, start_copy(S1)}; _ -> {noreply, S1} end;
handle_info({'DOWN', _, process, Pid, Why}, S = #{copying := Pid}) when Why =/= normal ->
    logger:error("backup copies to the servers stopped: ~p", [Why]),
    np_cache:ldel(np_bk_copying),
    {noreply, S#{copying := false}};
handle_info(_, S) -> {noreply, S}.

after_dump({ok, _}, S) -> start_copy(S);
after_dump(_, S) -> S.

%% one copy run at a time; a backup made meanwhile is sent by the next run, right after
start_copy(S = #{copying := false}) ->
    case np_util:sb(<<"backup_copy_servers">>) of
        false -> S;
        true ->
            Me = self(),
            Keep = max(1, np_util:si(<<"backup_keep_days">>, 7)),
            {Pid, _} = spawn_monitor(fun() -> Me ! {copied, self(), copy_all(Me, local_files(Keep), Keep)} end),
            np_cache:lput(np_bk_copying, [I || #{<<"id">> := I} <- np_cluster:backup_servers()]),
            S#{copying := Pid, again := false}
    end;
start_copy(S) -> S#{again := true}.

%% the backups still kept here (Keep days), newest first
local_files(Keep) ->
    Old = erlang:system_time(second) - Keep * 86400,
    [{N, P, Sz, Mt} || #{name := B, size := Sz} <- list(), N <- [binary_to_list(B)], P <- [filename:join(?DIR, N)],
                       {ok, #file_info{mtime = Mt}} <- [file:read_file_info(P, [{time, posix}])], Mt >= Old].

%% every server at the same time, each one's result told to the page as soon as it is done; -> #{Id => its result}
copy_all(Parent, Files, Keep) ->
    Me = self(), Ref = make_ref(),
    Ss = np_cluster:backup_servers(),
    [spawn(fun() -> Me ! {Ref, Id, catch np_cluster:backup_copy(Sv, Files, Keep)} end) || Sv = #{<<"id">> := Id} <- Ss],
    done(Parent, Ref, [Id || #{<<"id">> := Id} <- Ss], erlang:monotonic_time(millisecond) + 14400000, #{}).

done(_, _, [], _, Acc) -> Acc;
done(Parent, Ref, Ids, Until, Acc) ->
    receive
        {Ref, Id, X} ->
            R = stamp(Id, one_result(X)),
            Parent ! {copy_one, Id, R},
            done(Parent, Ref, lists:delete(Id, Ids), Until, Acc#{Id => R})
    after max(0, Until - erlang:monotonic_time(millisecond)) ->
        maps:merge(Acc, maps:from_list([{I, stamp(I, one_result(timeout))} || I <- Ids]))
    end.

stamp(Id, R) -> R#{<<"id">> => Id, <<"at">> => erlang:system_time(second)}.

one_result(R = #{<<"ok">> := _}) -> R;
one_result(timeout) -> #{<<"ok">> => false, <<"error">> => <<"no answer after 4 hours">>, <<"copies">> => [], <<"sent">> => 0, <<"free_gb">> => null};
one_result(E) -> #{<<"ok">> => false, <<"error">> => np_util:bin(E), <<"copies">> => [], <<"sent">> => 0, <<"free_gb">> => null}.

server_view(I, C) ->
    Name = case [N || #{<<"id">> := X, <<"name">> := N} <- np_cluster:servers(), X =:= I] of [N] -> N; _ -> <<>> end,
    M = maps:merge(#{<<"id">> => I, <<"ok">> => null, <<"error">> => <<>>, <<"copies">> => [], <<"sent">> => 0, <<"free_gb">> => null, <<"at">> => null},
                   maps:get(I, C, #{})),
    M#{<<"name">> => Name}.

load_copies() ->
    try {ok, B} = file:read_file(?COPIES), maps:from_list([{I, R} || R = #{<<"id">> := I} <- json:decode(B)])
    catch _:_ -> #{}
    end.

save_copies(C) ->
    Tmp = ?COPIES ++ ".tmp",
    ok = file:write_file(Tmp, np_util:enc(maps:values(C))),
    ok = file:change_mode(Tmp, 8#600),
    ok = file:rename(Tmp, ?COPIES).

dump(Tag) ->
    {{Y, M, D}, {H, Mi, Se}} = calendar:local_time(),
    Name = lists:flatten(io_lib:format("nexpanel-~4..0B~2..0B~2..0B-~2..0B~2..0B~2..0B~s.dump", [Y, M, D, H, Mi, Se, Tag])),
    Tmp = filename:join(?DIR, Name ++ ".part"),
    %% a table the panel cannot read (made by hand as postgres, e.g. a "bk_..." copy) would fail the whole dump: left out
    Skip = ["--exclude-table=" ++ binary_to_list(T) || #{<<"t">> := T} <- np_db:rows(
        "SELECT quote_ident(schemaname) || '.' || quote_ident(tablename) AS t FROM pg_tables "
        "WHERE schemaname = 'public' AND NOT has_table_privilege(quote_ident(schemaname) || '.' || quote_ident(tablename), 'SELECT')", [])],
    case pg("/usr/bin/pg_dump", ["-Fc", "--exclude-table-data=sync_log"] ++ Skip ++ ["-f", Tmp]) of
        {0, _} -> ok = file:change_mode(Tmp, 8#600), ok = file:rename(Tmp, filename:join(?DIR, Name)), {ok, list_to_binary(Name)};
        {_, Out} -> file:delete(Tmp), {error, iolist_to_binary(["Backup failed: ", binary:part(Out, 0, min(400, byte_size(Out)))])}
    end.

prune() ->
    Keep = max(1, np_util:si(<<"backup_keep_days">>, 7)),
    Old = erlang:system_time(second) - Keep * 86400,
    [file:delete(filename:join(?DIR, binary_to_list(N))) || #{name := N} <- list(),
     filelib:last_modified(filename:join(?DIR, binary_to_list(N))) =/= 0,
     calendar:datetime_to_gregorian_seconds(hd(calendar:local_time_to_universal_time_dst(filelib:last_modified(filename:join(?DIR, binary_to_list(N))))))
         - 62167219200 < Old].

pg(Exe, Args) ->
    E = fun np_util:env/1,
    run(Exe, ["-h", E("NP_DB_HOST"), "-p", E("NP_DB_PORT"), "-U", E("NP_DB_USER"), "-d", E("NP_DB_NAME") | Args], [stderr_to_stdout]).

run(Exe, Args, Opts) ->
    P = open_port({spawn_executable, Exe}, [{args, Args}, {env, [{"PGPASSWORD", np_util:env("NP_DB_PASS")}]}, exit_status, binary | Opts]),
    wait(P, []).

wait(P, Acc) ->
    receive
        {P, {data, D}} -> wait(P, [D | Acc]);
        {P, {exit_status, St}} -> {St, iolist_to_binary(lists:reverse(Acc))}
    after 3600000 -> catch port_close(P), {timeout, <<"timeout">>}
    end.
