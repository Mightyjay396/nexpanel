-module(np_modules).
-behaviour(gen_server).
%% Modules (like XC VM, plus their own tables): a .zip or a GitHub repository with module.json, SQL migrations,
%% pages (web/) and an optional program run by the panel. Full database access, accepted by the admin at install.
%% Each install / update: the module is checked first (np_modscan), the admin reads the report and confirms, a copy of the
%% database is made, then it is installed; "Go back" restores that copy and the previous files.
-export([start_link/0, init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-export([list/0, market/0, menu/0, review_zip/3, review_github/3, review_update/3, confirm/5, discard/1, job/1, rollback/3, libraries/3, check_updates/0,
         example/0, example_zip/0, review_example/2, viewer_source/2,
         enable/4, uninstall/3, save_settings/3, logs/1, proxy/3, frame_ticket/1, static/2, sdk/3, event/2,
         wants/1, connect_ok/1, ui/0, panel_ui/1, reseller_menu/0, reseller_frame/1, reseller_proxy/3, app/3]).

-define(PORT0, 26100).
%% module API: what module.json, the SDK, the hooks and the events offer (examples/modules/README.md). Kept working in every
%% later version; a change that would break modules gets a new number, the old one still served
-define(API, 4).
-define(EVENTS, [<<"activity">>, <<"stream">>, <<"viewer">>, <<"line">>, <<"content">>, <<"server">>, <<"security">>]).
-define(MAX_ZIP, 30000000).
-define(MAX_FILES, 200000000).

dir() -> os:getenv("NP_MODULES_DIR", "/var/lib/nexpanel/modules").
gh_api() -> os:getenv("NP_GITHUB_API", "https://api.github.com").

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    process_flag(trap_exit, true),
    self() ! boot,
    rm(filename:join(dir(), ".staging")),
    {ok, #{run => #{}, staged => #{}, jobs => #{}}}.

%% ---------------------------------------------------------------- admin API

list() ->
    Run = gen_server:call(?MODULE, running),
    [M#{<<"running">> => maps:is_key(Id, Run), <<"update_available">> => newer(maps:get(<<"latest">>, M), maps:get(<<"version">>, M)),
        <<"manifest">> => jd(maps:get(<<"manifest">>, M)), <<"scan">> => jd(maps:get(<<"scan">>, M)), <<"libraries">> => jd(maps:get(<<"libraries">>, M)),
        <<"settings">> => hide_secrets(jd(maps:get(<<"manifest">>, M)), jd(maps:get(<<"settings">>, M))),
        <<"secrets_set">> => [K || K <- secret_keys(jd(maps:get(<<"manifest">>, M))), maps:get(K, jd(maps:get(<<"settings">>, M)), <<>>) =/= <<>>],
        <<"rollback">> => case rollback_info(Id) of undefined -> null; I -> I end}
     || M = #{<<"id">> := Id} <- np_db:rows("SELECT id, name, version, description, author, author_url, source, repo, latest, enabled, manifest, settings, "
                                           "scan, libraries, status, installed_at::text, updated_at::text FROM modules ORDER BY name", [])].

menu() ->
    [#{<<"id">> => Id, <<"module">> => N, <<"label">> => maps:get(<<"label">>, E, N), <<"path">> => maps:get(<<"path">>, E, <<"/">>)}
     || #{<<"id">> := Id, <<"name">> := N, <<"manifest">> := Mf0} <- np_db:rows("SELECT id, name, manifest FROM modules WHERE enabled ORDER BY name", []),
        Mf <- [jd(Mf0)],
        E <- case maps:get(<<"menu">>, Mf, []) of L when is_list(L) -> [X || X <- L, is_map(X)]; _ -> [] end].

%% step 1: unpack and check the module, nothing is installed yet; the admin reads the report, then confirms (step 2)
review_zip(Bin, U, Ip) when byte_size(Bin) > ?MAX_ZIP -> install_err(U, Ip, <<"The .zip is bigger than 30 MB">>);
review_zip(Bin, U, Ip) -> stage(Bin, #{<<"source">> => <<"zip">>, <<"repo">> => <<>>, <<"latest">> => <<>>}, U, Ip).

review_github(Url, U, Ip) ->
    case repo(Url) of
        error -> {error, <<"Give a GitHub repository: https://github.com/owner/name or owner/name">>};
        {ok, Repo} ->
            case fetch(Repo) of
                {ok, Bin, Tag} -> stage(Bin, #{<<"source">> => <<"github">>, <<"repo">> => Repo, <<"latest">> => Tag}, U, Ip);
                {error, E} -> {error, E}
            end
    end.

%% the example module shipped with the panel (priv/examples/notes), for developers: installed only when the admin asks,
%% through the same check as any .zip
example_dir() ->
    case code:priv_dir(nexpanel) of
        {error, _} -> none;
        P -> D = filename:join([P, "examples", "notes"]), case filelib:is_regular(filename:join(D, "module.json")) of true -> D; false -> none end
    end.

example() ->
    case example_dir() of
        none -> #{<<"available">> => false};
        D ->
            {ok, J} = file:read_file(filename:join(D, "module.json")),
            Mf = json:decode(J),
            Id = maps:get(<<"id">>, Mf),
            #{<<"available">> => true, <<"id">> => Id, <<"name">> => maps:get(<<"name">>, Mf), <<"version">> => maps:get(<<"version">>, Mf, <<"0">>),
              <<"description">> => maps:get(<<"description">>, Mf, <<>>),
              <<"installed">> => case np_db:row("SELECT version FROM modules WHERE id = $1", [Id]) of #{<<"version">> := V} -> V; _ -> null end}
    end.

%% the example as a .zip with one top folder (notes/...), like a module a developer would send
example_zip() ->
    case example_dir() of
        none -> none;
        D ->
            Fs = [filename:join("notes", F) || F <- lists:sort(filelib:wildcard("**", D)), filelib:is_regular(filename:join(D, F))],
            {ok, {_, Bin}} = zip:create("notes.zip", Fs, [memory, {cwd, filename:dirname(D)}]),
            {ok, Bin}
    end.

review_example(U, Ip) ->
    case example_zip() of
        {ok, Bin} -> review_zip(Bin, U, Ip);
        none -> {error, <<"The example module is not in this panel">>}
    end.

%% GitHub update: the new version is checked again, with what changed since the installed one
review_update(Id, U, Ip) ->
    case np_db:row("SELECT source, repo FROM modules WHERE id = $1", [Id]) of
        #{<<"source">> := <<"github">>, <<"repo">> := Repo} -> review_github(Repo, U, Ip);
        undefined -> {error, <<"Unknown module">>};
        _ -> {error, <<"This module was sent as a .zip: send the new .zip to update it">>}
    end.

%% module market: a list kept in the NexPanel repository (market/modules.json), read online so a new module or a new
%% version shows without a panel update; the list shipped with the panel when GitHub cannot be read
market_url() -> os:getenv("NP_MARKET_URL", "https://raw.githubusercontent.com/Mightyjay396/nexpanel/main/market/modules.json").

market() ->
    Inst = np_db:rows("SELECT id, version, latest, repo, source FROM modules", []),
    ById = maps:from_list([{I, M} || M = #{<<"id">> := I} <- Inst]),
    ByRepo = maps:from_list([{string:lowercase(R), M} || M = #{<<"repo">> := R} <- Inst, R =/= <<>>]),
    Es = catalog(),
    Vers = pmap(fun(#{<<"repo">> := R} = E) -> remote_version(R, maps:get(<<"version">>, E, <<>>)) end, Es),
    [begin
         M = maps:get(Id, ById, maps:get(string:lowercase(R), ByRepo, undefined)),
         Cur = case M of undefined -> null; #{<<"version">> := V0} -> V0 end,
         E#{<<"version">> => V, <<"installed">> => Cur, <<"module_id">> => case M of undefined -> null; #{<<"id">> := Mi} -> Mi end,
            <<"update_available">> => Cur =/= null andalso newer(V, Cur)}
     end || {#{<<"id">> := Id, <<"repo">> := R} = E, V} <- lists:zip(Es, Vers)].

catalog() ->
    Now = erlang:monotonic_time(second),
    case persistent_term:get(np_market, undefined) of
        {T, L} when Now - T < 3600 -> L;
        _ ->
            L = case read_catalog(market_url()) of {ok, X} -> X; _ -> case shipped_catalog() of {ok, Y} -> Y; _ -> [] end end,
            persistent_term:put(np_market, {Now, L}),
            L
    end.

read_catalog("/" ++ _ = Path) -> case file:read_file(Path) of {ok, B} -> parse_catalog(B); E -> E end;
read_catalog(Url) -> case http_get(Url) of {ok, B} -> parse_catalog(B); E -> E end.

shipped_catalog() ->
    case code:priv_dir(nexpanel) of
        {error, _} -> {error, none};
        P -> read_catalog(filename:join(P, "market.json"))
    end.

parse_catalog(B) ->
    try json:decode(B) of
        #{<<"modules">> := L} when is_list(L) ->
            {ok, [maps:with([<<"id">>, <<"name">>, <<"repo">>, <<"author">>, <<"author_url">>, <<"version">>, <<"category">>, <<"description">>], E#{<<"repo">> => Repo})
                  || #{<<"id">> := Id, <<"name">> := N, <<"repo">> := R0} = E <- L, is_binary(Id), is_binary(N), {ok, Repo} <- [repo(R0)]]};
        _ -> {error, bad_list}
    catch _:_ -> {error, bad_list}
    end.

%% the version the creator published (release tag, else module.json of the main branch), kept 1 hour
remote_version(Repo, Default) ->
    Now = erlang:monotonic_time(second),
    case persistent_term:get({np_market_ver, Repo}, undefined) of
        {T, V} when Now - T < 3600 -> V;
        _ ->
            V = case catch latest(Repo) of {ok, X} when is_binary(X), X =/= <<>> -> X; _ -> str(Default) end,
            persistent_term:put({np_market_ver, Repo}, {Now, V}),
            V
    end.

pmap(F, L) ->
    Me = self(),
    Rs = [{spawn(fun() -> Me ! {self(), catch F(X)} end), X} || X <- L],
    [receive {P, R} -> R after 20000 -> str(maps:get(<<"version">>, X, <<>>)) end || {P, X} <- Rs].

%% newest version of the GitHub modules (Modules page, a few minutes after start, then every 6 hours)
check_updates() ->
    [persistent_term:erase(K) || {K, _} <- persistent_term:get(), K =:= np_market orelse (is_tuple(K) andalso tuple_size(K) =:= 2 andalso element(1, K) =:= np_market_ver)],
    lists:foreach(fun(#{<<"id">> := Id, <<"repo">> := Repo}) ->
                      case latest(Repo) of
                          {ok, V} -> np_db:q("UPDATE modules SET latest = $2 WHERE id = $1", [Id, V]);
                          _ -> ok
                      end
                  end, np_db:rows("SELECT id, repo FROM modules WHERE source = 'github' AND repo <> ''", [])).

%% a live channel made by a module for each viewer: module://ID/path, or the module's port on this server
%% (http://127.0.0.1:PORT/path, the port a module keeps from one start / update to the next)
viewer_source(Port, Path) when is_integer(Port) ->
    case gen_server:call(?MODULE, {id_of_port, Port}) of
        undefined -> error;
        Id -> viewer_source(Id, Path)
    end;
viewer_source(Id, Path) ->
    case gen_server:call(?MODULE, {port_of, Id}) of
        {P, Sc} when is_integer(P) -> {ok, iolist_to_binary(["http://127.0.0.1:", integer_to_list(P), Path]), Sc};
        _ -> error
    end.

%% installing, updating, turning a module on and Go back ask the admin's password again (a session left open is not enough)
pw_ok(U, Pw) ->
    H = np_db:val("SELECT password_hash FROM users WHERE id = $1 AND role = 'admin' AND enabled", [maps:get(<<"id">>, U, 0)]),
    is_binary(Pw) andalso Pw =/= <<>> andalso is_binary(H) andalso np_util:check_pw(Pw, H).

unlock(U, Ip, Pw) ->
    case pw_ok(U, Pw) of
        true -> ok;
        false ->
            np_log:act(U, Ip, <<"module_wrong_password">>, <<"modules">>, null, #{}),
            timer:sleep(1000),
            {error, <<"Wrong password">>}
    end.

enable(Id, false, _Pw, UI) -> enable1(Id, false, UI);
enable(Id, true, Pw, {U, Ip} = UI) ->
    case unlock(U, Ip, Pw) of
        ok -> enable1(Id, true, UI);
        E -> E
    end.

enable1(Id, On, {U, Ip}) ->
    case np_db:q("UPDATE modules SET enabled = $2, updated_at = now() WHERE id = $1", [Id, On]) of
        {ok, 1} ->
            gen_server:call(?MODULE, {restart, Id}, 30000),
            np_log:act(U, Ip, case On of true -> <<"module_enable">>; false -> <<"module_disable">> end, <<"modules">>, null, #{<<"id">> => Id}),
            ok;
        _ -> {error, <<"Unknown module">>}
    end.

save_settings(Id, Vals, {U, Ip}) when is_map(Vals) ->
    case np_db:row("SELECT manifest, settings FROM modules WHERE id = $1", [Id]) of
        undefined -> {error, <<"Unknown module">>};
        #{<<"manifest">> := Mf0, <<"settings">> := Old0} ->
            Mf = jd(Mf0), Old = jd(Old0),
            Keys = [K || #{<<"key">> := K} <- setting_defs(Mf)],
            %% a password setting left empty keeps its saved value (the panel never sends it back to the browser)
            Given = maps:filter(fun(K, V) -> not (lists:member(K, secret_keys(Mf)) andalso V =:= <<>>) end, maps:with(Keys, Vals)),
            New = maps:merge(Old, Given),
            np_db:q("UPDATE modules SET settings = $2::jsonb, updated_at = now() WHERE id = $1", [Id, np_util:enc(New)]),
            gen_server:call(?MODULE, {restart, Id}, 30000),
            np_log:act(U, Ip, <<"module_settings">>, <<"modules">>, null, #{<<"id">> => Id, <<"keys">> => maps:keys(maps:with(Keys, Vals))}),
            ok
    end;
save_settings(_, _, _) -> {error, <<"Invalid settings">>}.

uninstall(Id, KeepData, {U, Ip}) ->
    case np_db:row("SELECT id FROM modules WHERE id = $1", [Id]) of
        undefined -> {error, <<"Unknown module">>};
        _ ->
            gen_server:call(?MODULE, {stop, Id}, 30000),
            Dir = filename:join(dir(), binary_to_list(Id)),
            R = case {KeepData, file:read_file(filename:join(Dir, "uninstall.sql"))} of
                    {false, {ok, Sql}} -> run_sql(Sql);
                    _ -> ok
                end,
            case R of
                ok ->
                    np_db:q("DELETE FROM modules WHERE id = $1", [Id]),
                    rm(Dir),
                    rm(prev(Id)),
                    file:delete(prev(Id) ++ ".json"),
                    np_log:act(U, Ip, <<"module_uninstall">>, <<"modules">>, null, #{<<"id">> => Id, <<"keep_data">> => KeepData}),
                    ok;
                {error, E} -> {error, <<"uninstall.sql failed: ", E/binary>>}
            end
    end.

logs(Id) -> gen_server:call(?MODULE, {logs, Id}).

%% ---------------------------------------------------------------- install

stage(Bin, Src, U, Ip) ->
    Tok = token(),
    Tmp = filename:join([dir(), ".staging", binary_to_list(Tok)]),
    try
        ok = filelib:ensure_dir(filename:join(Tmp, "x")),
        Root = case unpack(Bin, Tmp) of {ok, R} -> R; {error, E1} -> throw(E1) end,
        {Id, Name, Ver, Mf} = manifest(Root),
        case maps:get(<<"requires">>, Mf, #{}) of
            #{<<"api">> := Need} when is_integer(Need), Need > ?API ->
                throw(<<"This module needs a newer NexPanel (module API ", (integer_to_binary(Need))/binary, ", this panel has ", (integer_to_binary(?API))/binary, ")">>);
            _ -> ok
        end,
        Old = np_db:row("SELECT version, manifest FROM modules WHERE id = $1", [Id]),
        {Diff, Opts} = case Old of
                           undefined -> {null, #{}};
                           #{<<"version">> := OV, <<"manifest">> := OMf} ->
                               {A, Rm, Ch} = diff(mdir(Id), Root),
                               Cut = fun(L) -> lists:sublist(L, 100) end,
                               {#{<<"from_version">> => OV, <<"added">> => Cut(A), <<"removed">> => Cut(Rm), <<"changed">> => Cut(Ch),
                                  <<"counts">> => #{<<"added">> => length(A), <<"removed">> => length(Rm), <<"changed">> => length(Ch)}},
                                #{changed => sets:from_list(A ++ Ch), old_mf => jd(OMf)}}
                       end,
        Report = np_moddeps:add(np_modscan:scan(Root, Id, Mf, Opts), np_moddeps:plan(Root, Mf)),
        Done = [N || #{<<"name">> := N} <- np_db:rows("SELECT name FROM module_migrations WHERE module_id = $1", [Id])],
        Migs = [M || F <- lists:sort(filelib:wildcard(filename:join([Root, "migrations", "*.sql"]))), M <- [list_to_binary(filename:basename(F))],
                     not lists:member(M, Done)],
        {Nick, Url} = author(Mf),
        Review = #{<<"token">> => Tok,
                   <<"module">> => #{<<"id">> => Id, <<"name">> => Name, <<"version">> => Ver, <<"description">> => str(maps:get(<<"description">>, Mf, <<>>)),
                                     <<"author">> => Nick, <<"author_url">> => Url, <<"source">> => maps:get(<<"source">>, Src), <<"repo">> => maps:get(<<"repo">>, Src)},
                   <<"installed">> => case Old of undefined -> null; #{<<"version">> := V} -> V end,
                   <<"report">> => Report, <<"diff">> => Diff, <<"migrations">> => Migs,
                   <<"needs_name">> => maps:get(<<"level">>, Report) =:= <<"critical">>},
        ok = gen_server:call(?MODULE, {stage, Tok, #{tmp => Tmp, root => Root, src => Src, id => Id, mf => Mf, review => Review}}),
        np_log:act(U, Ip, <<"module_check">>, <<"modules">>, null, #{<<"id">> => Id, <<"version">> => Ver, <<"level">> => maps:get(<<"level">>, Report)}),
        {ok, Review}
    catch
        throw:Msg when is_binary(Msg) -> rm(Tmp), install_err(U, Ip, Msg);
        C:Er:St -> rm(Tmp), logger:error("module check ~p:~p ~p", [C, Er, St]), install_err(U, Ip, <<"The module could not be checked (see the panel log)">>)
    end.

manifest(Root) ->
    Mf = case file:read_file(filename:join(Root, "module.json")) of
             {ok, J} -> try json:decode(J) catch _:_ -> throw(<<"module.json is not valid JSON">>) end;
             _ -> throw(<<"module.json is missing">>)
         end,
    is_map(Mf) orelse throw(<<"module.json is not valid JSON">>),
    Id = case maps:get(<<"id">>, Mf, <<>>) of
             I when is_binary(I) -> case re:run(I, "^[a-z][a-z0-9_]{1,39}$") of {match, _} -> I; _ -> throw(<<"module.json: id must be 2-40 lowercase letters, digits or _">>) end;
             _ -> throw(<<"module.json: id is missing">>)
         end,
    Name = case maps:get(<<"name">>, Mf, <<>>) of N when is_binary(N), N =/= <<>> -> N; _ -> throw(<<"module.json: name is missing">>) end,
    {Id, Name, str(maps:get(<<"version">>, Mf, <<"0">>)), Mf}.

%% files added, removed, changed since the installed version
diff(Dir, Root) ->
    Old = case filelib:is_dir(Dir) of true -> np_modscan:hashes(Dir); false -> #{} end,
    New = np_modscan:hashes(Root),
    {lists:sort([F || F <- maps:keys(New), not maps:is_key(F, Old)]),
     lists:sort([F || F <- maps:keys(Old), not maps:is_key(F, New)]),
     lists:sort([F || {F, H} <- maps:to_list(New), maps:is_key(F, Old), maps:get(F, Old) =/= H])}.

%% module.json "author": "Nick" or {"nickname": "Nick", "name": "...", "url": "https://..."}
author(Mf) ->
    case maps:get(<<"author">>, Mf, <<>>) of
        A when is_binary(A) -> {clip(A, 60), <<>>};
        #{} = A ->
            N = case [X || K <- [<<"nickname">>, <<"name">>], X <- [maps:get(K, A, <<>>)], is_binary(X), string:trim(X) =/= <<>>] of [F | _] -> F; [] -> <<>> end,
            U = case maps:get(<<"url">>, A, <<>>) of
                    Url when is_binary(Url) -> case re:run(Url, "^https?://[^\\s\"'<>]+$") of {match, _} -> clip(Url, 300); _ -> <<>> end;
                    _ -> <<>>
                end,
            {clip(N, 60), U};
        _ -> {<<>>, <<>>}
    end.

clip(B, N) ->
    T = string:trim(B),
    case string:length(T) > N of true -> unicode:characters_to_binary(string:slice(T, 0, N)); false -> T end.

%% step 2: install what was checked (box ticked; serious risks: the module name typed; the admin's password)
confirm(Tok, Accept, Typed, Pw, {U, Ip} = UI) ->
    case gen_server:call(?MODULE, {staged, Tok}) of
        undefined -> {error, <<"This check has expired: check the module again">>};
        #{id := Id, review := #{<<"needs_name">> := NeedName, <<"module">> := #{<<"name">> := Name}}} = St ->
            case {Accept, NeedName andalso not name_ok(Typed, Id, Name)} of
                {false, _} -> {error, <<"Tick the box: you are responsible for what this module does">>};
                {true, true} -> {error, <<"Serious risks found: type the module name to install it anyway">>};
                {true, false} ->
                    case unlock(U, Ip, Pw) of
                        ok ->
                            case gen_server:call(?MODULE, {job_start, Tok, Id}) of
                                busy -> {error, <<"This module is already being installed or restored">>};
                                ok -> spawn(fun() -> run_install(Tok, St, UI) end), {ok, #{<<"job">> => Tok}}
                            end;
                        E -> E
                    end
            end
    end.

name_ok(T0, Id, Name) when is_binary(T0) ->
    T = string:lowercase(string:trim(T0)),
    T =/= <<>> andalso (T =:= Id orelse T =:= string:lowercase(string:trim(Name)));
name_ok(_, _, _) -> false.

discard(Tok) -> gen_server:call(?MODULE, {discard, Tok}).

job(Tok) -> gen_server:call(?MODULE, {job, Tok}).

run_install(Tok, #{tmp := Tmp, root := Root, src := Src, id := Id, mf := Mf, review := Rv}, {U, Ip}) ->
    Step = fun(S) -> gen_server:cast(?MODULE, {job, Tok, #{<<"step">> => S}}) end,
    Res = try
              Step(<<"backup">>),
              Backup = case catch np_dbbackup:create(<<"mod-", Id/binary>>) of
                           {ok, B} -> B;
                           {error, E} when is_binary(E) -> throw(<<"The copy of the database failed, nothing was changed. ", E/binary>>);
                           _ -> throw(<<"The copy of the database failed, nothing was changed">>)
                       end,
              apply_install(Root, Src, Id, Mf, Backup, maps:get(<<"report">>, Rv), U, Ip, Step)
          catch
              throw:Msg when is_binary(Msg) -> install_err(U, Ip, Msg);
              C:Er:St -> logger:error("module install ~p:~p ~p", [C, Er, St]), install_err(U, Ip, <<"The module could not be installed (see the panel log)">>)
          after
              rm(Tmp)
          end,
    gen_server:cast(?MODULE, {job, Tok, case Res of
                                           {ok, M} -> #{<<"done">> => true, <<"result">> => M};
                                           {error, E2} -> #{<<"done">> => true, <<"error">> => E2}
                                       end}).

apply_install(Root, Src, Id, Mf, Backup, Report, U, Ip, Step) ->
    Name = maps:get(<<"name">>, Mf),
    Ver = str(maps:get(<<"version">>, Mf, <<"0">>)),
    Old = np_db:row("SELECT version, settings FROM modules WHERE id = $1", [Id]),
    Step(<<"files">>),
    gen_server:call(?MODULE, {stop, Id}, 30000),
    Dir = mdir(Id),
    Prev = prev(Id),
    rm(Prev),
    %% the files of the installed version are kept for "Go back"
    case Old =/= undefined andalso filelib:is_dir(Dir) of
        true -> ok = filelib:ensure_dir(Prev), ok = file:rename(Dir, Prev);
        false -> rm(Dir)
    end,
    ok = file:rename(Root, Dir),
    ok = filelib:ensure_dir(Prev),
    ok = file:write_file(Prev ++ ".json", np_util:enc(#{<<"backup">> => Backup, <<"at">> => now_iso(), <<"to">> => Ver,
                                                        <<"from">> => case Old of undefined -> null; #{<<"version">> := V} -> V end})),
    Step(<<"database">>),
    Defaults = maps:from_list([{K, maps:get(<<"default">>, D, null)} || D = #{<<"key">> := K} <- setting_defs(Mf)]),
    Settings = maps:merge(Defaults, case Old of #{<<"settings">> := S} -> case jd(S) of SM when is_map(SM) -> SM; _ -> #{} end; _ -> #{} end),
    {Nick, Url} = author(Mf),
    {ok, _} = np_db:q("INSERT INTO modules(id, name, version, description, author, author_url, source, repo, latest, manifest, settings, scan, status) "
                      "VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10::jsonb,$11::jsonb,$12::jsonb,'') ON CONFLICT (id) DO UPDATE SET name = EXCLUDED.name, "
                      "version = EXCLUDED.version, description = EXCLUDED.description, author = EXCLUDED.author, author_url = EXCLUDED.author_url, "
                      "source = EXCLUDED.source, repo = EXCLUDED.repo, latest = EXCLUDED.latest, manifest = EXCLUDED.manifest, settings = EXCLUDED.settings, "
                      "scan = EXCLUDED.scan, updated_at = now()",
                      [Id, Name, Ver, str(maps:get(<<"description">>, Mf, <<>>)), Nick, Url, maps:get(<<"source">>, Src), maps:get(<<"repo">>, Src),
                       maps:get(<<"latest">>, Src), np_util:enc(Mf), np_util:enc(Settings), np_util:enc(Report)]),
    case migrate(Id, Dir) of
        ok -> ok;
        {error, E2} -> np_db:q("UPDATE modules SET enabled = false, status = $2 WHERE id = $1", [Id, <<"migration failed: ", E2/binary>>]),
                       throw(<<"Migration failed: ", E2/binary, ". The module is off; Go back restores the database copy made just before.">>)
    end,
    Step(<<"libraries">>),
    Libs = install_libs(Id, Dir, Mf),
    Step(<<"start">>),
    exec_bit(Dir, Mf),
    np_cache:bump(),
    gen_server:call(?MODULE, {restart, Id}, 30000),
    np_log:act(U, Ip, case Old of undefined -> <<"module_install">>; _ -> <<"module_update">> end, <<"modules">>, null,
               #{<<"id">> => Id, <<"version">> => Ver, <<"source">> => maps:get(<<"source">>, Src), <<"repo">> => maps:get(<<"repo">>, Src),
                 <<"check">> => maps:get(<<"level">>, Report), <<"backup">> => Backup}),
    {ok, #{<<"id">> => Id, <<"name">> => Name, <<"version">> => Ver, <<"updated">> => Old =/= undefined, <<"backup">> => Backup, <<"libraries">> => Libs}}.

%% the libraries it needs (np_moddeps), before its program starts; their output goes to its program log
install_libs(Id, Dir, Mf) ->
    Res = np_moddeps:install(Dir, Mf, fun(L) -> gen_server:cast(?MODULE, {log, Id, L}) end),
    np_db:q("UPDATE modules SET libraries = $2::jsonb WHERE id = $1", [Id, np_util:enc(Res)]),
    Res.

%% "Install again" on the module row: its libraries only, then its program restarts
libraries(Id, Pw, {U, Ip}) ->
    case {np_db:row("SELECT manifest FROM modules WHERE id = $1", [Id]), unlock(U, Ip, Pw)} of
        {undefined, _} -> {error, <<"Unknown module">>};
        {_, {error, _} = E} -> E;
        {#{<<"manifest">> := Mf}, ok} ->
            Tok = token(),
            case gen_server:call(?MODULE, {job_start, Tok, Id}) of
                busy -> {error, <<"This module is already being installed or restored">>};
                ok -> spawn(fun() -> run_libraries(Tok, Id, jd(Mf), U, Ip) end), {ok, #{<<"job">> => Tok}}
            end
    end.

run_libraries(Tok, Id, Mf, U, Ip) ->
    Step = fun(S) -> gen_server:cast(?MODULE, {job, Tok, #{<<"step">> => S}}) end,
    Res = try
              Step(<<"libraries">>),
              Libs = install_libs(Id, mdir(Id), Mf),
              Step(<<"start">>),
              gen_server:call(?MODULE, {restart, Id}, 30000),
              np_log:act(U, Ip, <<"module_libraries">>, <<"modules">>, null, #{<<"id">> => Id, <<"ok">> => maps:get(<<"ok">>, Libs, true)}),
              #{<<"done">> => true, <<"result">> => #{<<"id">> => Id, <<"libraries">> => Libs}}
          catch C:Er:St -> logger:error("module libraries ~p:~p ~p", [C, Er, St]),
                           #{<<"done">> => true, <<"error">> => <<"The libraries could not be installed (see the panel log)">>}
          end,
    gen_server:cast(?MODULE, {job, Tok, Res}).

%% ---------------------------------------------------------------- Go back (database copy + previous files)

rollback_info(Id) ->
    try
        {ok, J} = file:read_file(prev(Id) ++ ".json"),
        I = #{<<"backup">> := B} = json:decode(J),
        {ok, _} = np_dbbackup:file(B),
        I
    catch _:_ -> undefined
    end.

rollback(Id, Pw, {U, Ip} = UI) ->
    case {rollback_info(Id), unlock(U, Ip, Pw)} of
        {undefined, _} -> {error, <<"No database copy to go back to for this module">>};
        {_, {error, _} = E} -> E;
        {Info, ok} ->
            Tok = token(),
            case gen_server:call(?MODULE, {job_start, Tok, Id}) of
                busy -> {error, <<"This module is already being installed or restored">>};
                ok -> spawn(fun() -> run_rollback(Tok, Id, Info, UI) end), {ok, #{<<"job">> => Tok}}
            end
    end.

run_rollback(Tok, Id, #{<<"backup">> := B}, {U, Ip}) ->
    Step = fun(S) -> gen_server:cast(?MODULE, {job, Tok, #{<<"step">> => S}}) end,
    Res = try
              Step(<<"stop">>),
              gen_server:call(?MODULE, {stop, Id}, 30000),
              Dir = mdir(Id),
              Prev = prev(Id),
              Toc = case np_dbbackup:toc(B) of <<>> -> throw(<<"The database copy cannot be read">>); T -> T end,
              Step(<<"restore">>),
              %% its schema and its tables made after the copy would block the restore: removed first (the copy brings back what it had)
              clear_module(Id, np_modscan:own_tables(Dir), Toc),
              case catch np_dbbackup:restore(B) of
                  ok ->
                      Step(<<"files">>),
                      rm(Dir),
                      case filelib:is_dir(Prev) of true -> ok = file:rename(Prev, Dir); false -> ok end,
                      file:delete(Prev ++ ".json"),
                      np_cache:bump(),
                      Step(<<"start">>),
                      gen_server:call(?MODULE, resync, 60000),
                      np_log:act(U, Ip, <<"module_rollback">>, <<"modules">>, null, #{<<"id">> => Id, <<"backup">> => B}),
                      {ok, #{<<"id">> => Id, <<"backup">> => B, <<"removed">> => np_db:row("SELECT id FROM modules WHERE id = $1", [Id]) =:= undefined}};
                  {error, E} when is_binary(E) -> {error, <<E/binary, " The copy is still there: try Go back again.">>};
                  Other -> logger:error("module rollback restore ~p", [Other]), {error, <<"The restore failed (see the panel log). The copy is still there: try Go back again.">>}
              end
          catch
              throw:Msg when is_binary(Msg) -> gen_server:call(?MODULE, {restart, Id}, 30000), {error, Msg};
              C:Er:St -> logger:error("module rollback ~p:~p ~p", [C, Er, St]), {error, <<"Go back failed (see the panel log)">>}
          end,
    gen_server:cast(?MODULE, {job, Tok, case Res of
                                           {ok, M} -> #{<<"done">> => true, <<"result">> => M};
                                           {error, E2} -> #{<<"done">> => true, <<"error">> => E2}
                                       end}).

clear_module(Id, Own, Toc) ->
    Sql = [<<"DROP SCHEMA IF EXISTS \"mod_", Id/binary, "\" CASCADE">> |
           [<<"DROP TABLE IF EXISTS public.\"", T/binary, "\" CASCADE">> || T <- Own, re:run(T, "^[a-z_][a-z0-9_]*$") =/= nomatch,
                                                                         re:run(Toc, <<"^\\d+; \\d+ \\d+ TABLE public ", T/binary, " ">>, [multiline]) =:= nomatch]],
    [case np_db:q(Q, []) of {error, E} -> logger:error("module rollback ~s: ~p", [Q, E]); _ -> ok end || Q <- Sql],
    ok.

token() -> base64:encode(crypto:strong_rand_bytes(18), #{mode => urlsafe, padding => false}).

mdir(Id) -> filename:join(dir(), binary_to_list(Id)).
prev(Id) -> filename:join([dir(), ".prev", binary_to_list(Id)]).

now_iso() -> np_util:bin(calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}])).

install_err(U, Ip, Msg) ->
    np_log:act(U, Ip, <<"module_install_failed">>, <<"modules">>, null, #{<<"error">> => Msg}),
    {error, Msg}.

%% safe unpack: no absolute path, no "..", limited size; the module may sit in one top folder (GitHub archives)
unpack(Bin, Tmp) ->
    case zip:list_dir(Bin) of
        {ok, [_ | Entries]} ->
            Files = [{F, S} || {zip_file, F, {file_info, S, _, _, _, _, _, _, _, _, _, _, _, _}, _, _, _} <- Entries],
            Bad = [F || {F, _} <- Files, filename:pathtype(F) =/= relative orelse lists:member("..", filename:split(F))],
            Total = lists:sum([S || {_, S} <- Files, is_integer(S)]),
            if
                Bad =/= [] -> {error, <<"The .zip contains unsafe paths">>};
                Total > ?MAX_FILES -> {error, <<"The module is bigger than 200 MB unpacked">>};
                true ->
                    case zip:extract(Bin, [{cwd, Tmp}]) of
                        {ok, _} ->
                            case {filelib:is_regular(filename:join(Tmp, "module.json")), filelib:wildcard(filename:join(Tmp, "*/module.json"))} of
                                {true, _} -> {ok, Tmp};
                                {false, [One]} -> {ok, filename:dirname(One)};
                                _ -> {error, <<"module.json is missing">>}
                            end;
                        _ -> {error, <<"The .zip cannot be read">>}
                    end
            end;
        _ -> {error, <<"This is not a .zip file">>}
    end.

exec_bit(Dir, Mf) ->
    case cmd(Mf) of
        [Exe | _] -> case binary:match(Exe, <<"/">>) of nomatch -> ok; _ -> file:change_mode(filename:join(Dir, Exe), 8#755) end;
        _ -> ok
    end.

%% migrations/*.sql, by name, once each, each in its own transaction
migrate(Id, Dir) ->
    Done = [N || #{<<"name">> := N} <- np_db:rows("SELECT name FROM module_migrations WHERE module_id = $1", [Id])],
    Todo = [F || F <- lists:sort(filelib:wildcard(filename:join([Dir, "migrations", "*.sql"]))), not lists:member(list_to_binary(filename:basename(F)), Done)],
    lists:foldl(fun(_, {error, _} = E) -> E;
                   (F, ok) ->
                        {ok, Sql} = file:read_file(F),
                        Name = list_to_binary(filename:basename(F)),
                        case np_db:tx(fun(C) -> squery(C, Sql), np_db:cq(C, "INSERT INTO module_migrations(module_id, name) VALUES ($1, $2)", [Id, Name]), ok end) of
                            ok -> ok;
                            {error, E} -> {error, <<Name/binary, ": ", (db_msg(E))/binary>>}
                        end
                end, ok, Todo).

run_sql(Sql) ->
    case np_db:tx(fun(C) -> squery(C, Sql), ok end) of
        ok -> ok;
        {error, E} -> {error, db_msg(E)}
    end.

squery(C, Sql) ->
    Rs = case epgsql:squery(C, Sql) of L when is_list(L) -> L; R -> [R] end,
    case [E || {error, E} <- Rs] of [] -> ok; [E | _] -> throw({db, E}) end.

db_msg({error, _, _, _, Msg, _}) -> np_util:bin(Msg);
db_msg(E) -> np_util:bin(io_lib:format("~p", [E])).

%% ---------------------------------------------------------------- GitHub

%% owner/name, or a module in a folder of a repository: owner/name/folder (github.com/owner/name/tree/BRANCH/folder: the
%% default branch is read)
repo(Url) ->
    U = string:trim(np_util:bin(Url)),
    case re:run(U, "^(?:https?://(?:www\\.)?github\\.com/)?([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+?)(?:\\.git)?(?:/tree/[A-Za-z0-9_.-]+)?((?:/[A-Za-z0-9_.-]+)*)/?$",
                [{capture, all_but_first, binary}]) of
        {match, [O, R, P]} ->
            case lists:member(<<"..">>, binary:split(P, <<"/">>, [global])) of
                true -> error;
                false -> {ok, <<O/binary, "/", R/binary, P/binary>>}
            end;
        _ -> error
    end.

%% "owner/name/folder" -> {"owner/name", <<"folder">>}
split_repo(Repo) ->
    case binary:split(Repo, <<"/">>, [global]) of
        [O, R | P] -> {binary_to_list(<<O/binary, "/", R/binary>>), iolist_to_binary(lists:join(<<"/">>, P))};
        _ -> {binary_to_list(Repo), <<>>}
    end.

gh(Path) -> http_get(gh_api() ++ Path).

http_get(Url) ->
    Hdr = [{"user-agent", "NexPanel"}, {"accept", "application/vnd.github+json"}],
    case httpc:request(get, {Url, Hdr}, [{timeout, 60000}, {connect_timeout, 10000}, {autoredirect, true}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, B}} -> {ok, B};
        {ok, {{_, 404, _}, _, _}} -> {error, not_found};
        {ok, {{_, C, _}, _, _}} -> {error, np_util:bin(io_lib:format("GitHub answered ~p", [C]))};
        {error, E} -> {error, np_util:bin(io_lib:format("GitHub cannot be reached (~p)", [E]))}
    end.

%% latest release (its .zip asset, else its source archive); without releases, the default branch
fetch(Repo) ->
    case split_repo(Repo) of
        {R, <<>>} -> fetch_repo(R);
        {R, Path} -> fetch_dir(R, Path)
    end.

fetch_repo(R) ->
    case gh("/repos/" ++ R ++ "/releases/latest") of
        {ok, J} ->
            Rel = json:decode(J),
            Tag = vtag(maps:get(<<"tag_name">>, Rel, <<>>)),
            Assets = [A || A = #{<<"name">> := N} <- maps:get(<<"assets">>, Rel, []), binary:longest_common_suffix([N, <<".zip">>]) =:= 4],
            Url = case Assets of [#{<<"browser_download_url">> := D} | _] -> D; [] -> maps:get(<<"zipball_url">>, Rel) end,
            case http_get(binary_to_list(Url)) of {ok, Bin} -> {ok, Bin, Tag}; E -> E end;
        {error, not_found} ->
            case gh("/repos/" ++ R) of
                {ok, J2} ->
                    Br = binary_to_list(maps:get(<<"default_branch">>, json:decode(J2), <<"main">>)),
                    case gh("/repos/" ++ R ++ "/zipball/" ++ Br) of
                        {ok, Bin} -> {ok, Bin, branch_version(R, Br)};
                        {error, not_found} -> {error, <<"Repository not found">>};
                        E -> E
                    end;
                {error, not_found} -> {error, <<"Repository not found (it must be public)">>};
                E -> E
            end;
        E -> E
    end.

latest(Repo) ->
    case split_repo(Repo) of
        {R, <<>>} -> latest_repo(R);
        {R, Path} ->
            case gh("/repos/" ++ R) of
                {ok, J} -> {ok, branch_version(R, binary_to_list(maps:get(<<"default_branch">>, json:decode(J), <<"main">>)), Path)};
                E -> E
            end
    end.

latest_repo(R) ->
    case gh("/repos/" ++ R ++ "/releases/latest") of
        {ok, J} -> {ok, vtag(maps:get(<<"tag_name">>, json:decode(J), <<>>))};
        {error, not_found} ->
            case gh("/repos/" ++ R) of
                {ok, J2} -> {ok, branch_version(R, binary_to_list(maps:get(<<"default_branch">>, json:decode(J2), <<"main">>)))};
                E -> E
            end;
        E -> E
    end.

branch_version(R, Br) -> branch_version(R, Br, <<>>).

branch_version(R, Br, Path) ->
    case gh("/repos/" ++ R ++ "/contents/" ++ in_dir(Path, "module.json") ++ "?ref=" ++ Br) of
        {ok, J} ->
            try str(maps:get(<<"version">>, json:decode(base64:decode(binary:replace(maps:get(<<"content">>, json:decode(J)), <<"\n">>, <<>>, [global]))), <<>>))
            catch _:_ -> <<>> end;
        _ -> <<>>
    end.

in_dir(<<>>, F) -> F;
in_dir(Path, F) -> binary_to_list(Path) ++ "/" ++ F.

%% a module in a folder of a repository: the files of that folder on the default branch, as a .zip with one top folder
fetch_dir(R, Path) ->
    try
        Br = case gh("/repos/" ++ R) of
                 {ok, J} -> binary_to_list(maps:get(<<"default_branch">>, json:decode(J), <<"main">>));
                 {error, not_found} -> throw(<<"Repository not found (it must be public)">>);
                 {error, E1} -> throw(E1)
             end,
        Tree = case gh("/repos/" ++ R ++ "/git/trees/" ++ Br ++ "?recursive=1") of
                   {ok, T} -> maps:get(<<"tree">>, json:decode(T), []);
                   {error, E2} -> throw(E2)
               end,
        Pre = <<Path/binary, "/">>,
        N = byte_size(Pre),
        Fs = [P || #{<<"type">> := <<"blob">>, <<"path">> := P} <- Tree, byte_size(P) > N, binary:part(P, 0, N) =:= Pre],
        Fs =/= [] orelse throw(<<"No module in this folder of the repository">>),
        length(Fs) =< 300 orelse throw(<<"Too many files in this folder (more than 300)">>),
        Files = [{binary_to_list(<<"module/", (binary:part(P, N, byte_size(P) - N))/binary>>), content(R, P, Br)} || P <- Fs],
        {ok, {_, Zip}} = zip:create("module.zip", Files, [memory]),
        {ok, Zip, branch_version(R, Br, Path)}
    catch throw:Msg -> {error, Msg}
    end.

content(R, P, Br) ->
    case gh("/repos/" ++ R ++ "/contents/" ++ binary_to_list(P) ++ "?ref=" ++ Br) of
        {ok, J} ->
            M = json:decode(J),
            case maps:get(<<"content">>, M, <<>>) of
                C when is_binary(C), C =/= <<>> -> base64:decode(binary:replace(C, <<"\n">>, <<>>, [global]));
                _ -> case http_get(binary_to_list(maps:get(<<"download_url">>, M))) of {ok, B} -> B; {error, E} -> throw(E) end
            end;
        {error, E} -> throw(E)
    end.

vtag(<<"v", T/binary>>) -> T;
vtag(T) -> T.

newer(<<>>, _) -> false;
newer(L, C) -> vparts(L) > vparts(C).
vparts(V) -> [case string:to_integer(P) of {I, _} when is_integer(I) -> I; _ -> 0 end || P <- string:lexemes(binary_to_list(V), ".-")].

%% ---------------------------------------------------------------- HTTP: proxy, public, pages, SDK

%% /api/admin/modules/ID/api/... (logged-in admin with the Modules permission) -> the module's program
proxy(Id, Req, U) ->
    User = np_util:enc(maps:with([<<"id">>, <<"username">>, <<"role">>], U)),
    forward(Id, Req, <<"/api/admin/modules/", Id/binary, "/api">>, <<>>, [{"x-np-user", binary_to_list(User)}], "user").

%% modules are reached only through the panel: their pages need a ticket given to a logged-in admin (Modules permission)
%% when the panel opens the page; it is kept 4 h in a cookie limited to /modules/ID/ for the page's own files
frame_ticket(Id) ->
    Exp = integer_to_binary(erlang:system_time(second) + 4 * 3600),
    <<Exp/binary, ".", (frame_sig(Id, Exp))/binary>>.

frame_sig(Id, Exp) -> base64:encode(crypto:mac(hmac, sha256, frame_key(), [Id, ".", Exp]), #{mode => urlsafe, padding => false}).

frame_key() ->
    case persistent_term:get({?MODULE, frame_key}, undefined) of
        undefined -> K = crypto:strong_rand_bytes(32), persistent_term:put({?MODULE, frame_key}, K), K;
        K -> K
    end.

ticket_ok(Id, T) ->
    case binary:split(T, <<".">>) of
        [Exp, S] ->
            Live = try binary_to_integer(Exp) > erlang:system_time(second) catch _:_ -> false end,
            Live andalso byte_size(S) =:= byte_size(frame_sig(Id, Exp)) andalso crypto:hash_equals(S, frame_sig(Id, Exp));
        _ -> false
    end.

%% Under: where the request lands in the program ("" for admins, "/reseller" for resellers: a reseller never reaches the
%% admin paths of a module). No "..", "." or encoded / . \ in the path: the program's own router cannot be led elsewhere
forward(Id, Req0, Prefix, Under, Extra, For) ->
    Path = cowboy_req:path(Req0),
    Rest = case binary:part(Path, byte_size(Prefix), byte_size(Path) - byte_size(Prefix)) of <<>> -> <<"/">>; X -> X end,
    Prog = case For of "app" -> maps:get(Id, maps:get(apps, live(), #{}), undefined); _ -> gen_server:call(?MODULE, {port_of, Id}) end,
    case {safe_path(Rest), Prog} of
        {false, _} -> np_util:err(Req0, 400, <<"Bad path">>);
        {_, undefined} -> np_util:err(Req0, 503, <<"This module is not running">>);
        {true, {Port, Secret}} ->
            Url = lists:flatten(["http://127.0.0.1:", integer_to_list(Port), binary_to_list(Under), binary_to_list(Rest),
                                 case cowboy_req:qs(Req0) of <<>> -> ""; Q -> ["?", binary_to_list(Q)] end]),
            {Body, Req} = case cowboy_req:has_body(Req0) of true -> np_util:raw_body(Req0); false -> {<<>>, Req0} end,
            case Body of
                too_big -> np_util:err(Req, 413, <<"Too big">>);
                _ ->
                    M = list_to_atom(string:lowercase(binary_to_list(cowboy_req:method(Req)))),
                    Hdr = [{"x-np-module-secret", binary_to_list(Secret)}, {"x-np-for", For}, {"x-real-ip", binary_to_list(np_util:ip(Req))} | Extra],
                    Ct = binary_to_list(cowboy_req:header(<<"content-type">>, Req, <<"application/octet-stream">>)),
                    R = case lists:member(M, [post, put, patch, delete]) of
                            true -> {Url, Hdr, Ct, Body};
                            false -> {Url, Hdr}
                        end,
                    Tmo = case For of "app" -> 10000; _ -> 60000 end,
                    case httpc:request(M, R, [{timeout, Tmo}, {connect_timeout, 5000}, {autoredirect, false}], [{body_format, binary}]) of
                        {ok, {{_, Code, _}, RH, RB}} ->
                            Keep = maps:from_list([{list_to_binary(K), list_to_binary(V)} || {K, V} <- RH, lists:member(K, ["content-type", "location", "cache-control", "content-disposition"])]),
                            %% an answer is data for the module's page, never a page of the panel's site (no script runs from it)
                            cowboy_req:reply(Code, Keep#{<<"x-content-type-options">> => <<"nosniff">>,
                                                         <<"content-security-policy">> => <<"sandbox; default-src 'none'">>}, RB, Req);
                        {error, _} -> np_util:err(Req, 502, <<"The module did not answer">>)
                    end
            end
    end.

safe_path(P) ->
    Segs = binary:split(P, <<"/">>, [global]),
    not lists:any(fun(S) -> S =:= <<"..">> orelse S =:= <<".">> end, Segs) andalso
        re:run(P, "%(2e|2f|5c|00)|\\\\|\\x00", [caseless]) =:= nomatch.

%% /modules/ID/... the module's pages (web/), /modules/sdk.js the helper they load
static(<<"sdk.js">>, Req) -> cowboy_req:reply(200, #{<<"content-type">> => <<"application/javascript">>, <<"cache-control">> => <<"no-cache">>}, sdk_js(), Req);
static(Rest, Req) ->
    Parts = [P || P <- binary:split(Rest, <<"/">>, [global]), P =/= <<>>],
    case Parts of
        [Id | Fs] ->
            case re:run(Id, "^[a-z][a-z0-9_]{1,39}$") of
                {match, _} -> static(Id, Fs, Req);
                nomatch -> cowboy_req:reply(404, #{<<"content-type">> => <<"text/plain">>}, <<"404 Not Found">>, Req)
            end;
        _ -> cowboy_req:reply(404, #{<<"content-type">> => <<"text/plain">>}, <<"404 Not Found">>, Req)
    end.

%% the module's panel script (module API 3, "panel_ui") loads in the panel's own pages: served without a ticket
static(Id, Fs, Req) ->
    F = iolist_to_binary(lists:join(<<"/">>, Fs)),
    Script = case F =/= <<>> andalso np_db:row("SELECT manifest FROM modules WHERE id = $1 AND enabled", [Id]) of
                 #{<<"manifest">> := M} -> panel_script(jd(M)) =:= F;
                 _ -> false
             end,
    case Script andalso file:read_file(filename:join([dir(), Id, "web", F])) of
        {ok, B} -> cowboy_req:reply(200, #{<<"content-type">> => <<"application/javascript; charset=utf-8">>, <<"cache-control">> => <<"no-cache">>,
                                           <<"x-content-type-options">> => <<"nosniff">>}, B, Req);
        _ -> static_page(Id, Fs, Req)
    end.

static_page(Id, Fs, Req) ->
    Cookie = <<"np_mod_", Id/binary>>,
    Qt = try proplists:get_value(<<"np_ticket">>, cowboy_req:parse_qs(Req), <<>>) catch _:_ -> <<>> end,
    Ct = try proplists:get_value(Cookie, cowboy_req:parse_cookies(Req), <<>>) catch _:_ -> <<>> end,
    {Ok, Set} = case is_binary(Qt) andalso ticket_ok(Id, Qt) of
                    true -> {true, Qt};
                    false -> {is_binary(Ct) andalso ticket_ok(Id, Ct), none}
                end,
    Bad = lists:any(fun(P) -> P =:= <<"..">> orelse P =:= <<".">> orelse binary:match(P, <<"\\">>) =/= nomatch end, Fs),
    F = filename:join([dir(), Id, "web" | case Fs of [] -> ["index.html"]; _ -> Fs end]),
    case {Ok, Bad, file:read_file(F)} of
        {false, _, _} -> cowboy_req:reply(401, #{<<"content-type">> => <<"text/plain">>}, <<"Open this module from the panel">>, Req);
        {true, false, {ok, B}} ->
            {T, S, _} = cow_mimetypes:all(iolist_to_binary(F)),
            Req1 = case Set of
                       none -> Req;
                       _ ->
                           Sec = cowboy_req:header(<<"x-forwarded-proto">>, Req) =:= <<"https">>,
                           cowboy_req:set_resp_cookie(Cookie, Set, Req, #{path => <<"/modules/", Id/binary, "/">>, http_only => true,
                                                                           same_site => strict, max_age => 4 * 3600, secure => Sec})
                   end,
            cowboy_req:reply(200, #{<<"content-type">> => <<T/binary, "/", S/binary>>, <<"cache-control">> => <<"no-cache, private">>}, B, Req1);
        _ -> cowboy_req:reply(404, #{<<"content-type">> => <<"text/plain">>}, <<"404 Not Found">>, Req)
    end.

%% /api/module_sdk/ID/...: the module's program (its secret) -> SQL on the whole database, cache refresh, activity log.
%% Only from the server itself: the program calls the panel directly; anything from the internet comes through the
%% streaming engine, which always adds x-real-ip
sdk(Id, Rest, Req0) ->
    Secret = cowboy_req:header(<<"x-np-module-secret">>, Req0, <<>>),
    Local = cowboy_req:header(<<"x-real-ip">>, Req0) =:= undefined andalso element(1, cowboy_req:peer(Req0)) =:= {127, 0, 0, 1},
    case Local andalso gen_server:call(?MODULE, {port_of, Id}) of
        {_, S} when byte_size(Secret) =:= byte_size(S) ->
            case crypto:hash_equals(Secret, S) of
                true ->
                    case Rest of
                        [<<"panel">> | P] -> panel_call(Id, P, Req0);
                        _ -> {B, Req} = np_util:body(Req0), sdk_call(Id, Rest, B, Req)
                    end;
                false -> np_util:err(Req0, 403, <<"Forbidden">>)
            end;
        _ -> np_util:err(Req0, 403, <<"Forbidden">>)
    end.

sdk_call(_Id, [<<"sql">>], B, Req) ->
    Sql = maps:get(<<"sql">>, B, <<>>),
    P = case maps:get(<<"params">>, B, []) of L when is_list(L) -> [case V of null -> null; _ -> V end || V <- L]; _ -> [] end,
    Rows = re:run(Sql, "^\\s*(select|with)\\b|\\breturning\\b", [caseless]) =/= nomatch,
    case Rows of
        true ->
            case np_db:q(["WITH np_x AS (", Sql, ") SELECT coalesce(json_agg(np_x), '[]'::json)::text FROM np_x"], P) of
                {ok, _, [{J}]} -> np_util:ok(Req, <<"{\"rows\":", J/binary, "}">>);
                {error, E} -> np_util:err(Req, 400, db_msg(E))
            end;
        false ->
            case np_db:q(Sql, P) of
                {ok, N} -> np_util:ok(Req, #{<<"affected">> => N});
                {ok, _, _} -> np_util:ok(Req, #{<<"affected">> => 0});
                {ok, N, _, _} -> np_util:ok(Req, #{<<"affected">> => N});
                {error, E} -> np_util:err(Req, 400, db_msg(E))
            end
    end;
sdk_call(_Id, [<<"cache_bump">>], _B, Req) -> np_cache:bump(), np_util:ok(Req, #{<<"ok">> => true});
sdk_call(Id, [<<"log">>], B, Req) ->
    np_log:act(undefined, <<"127.0.0.1">>, <<"module:", Id/binary>>, str(maps:get(<<"type">>, B, <<"module">>)), null, maps:get(<<"details">>, B, #{})),
    np_util:ok(Req, #{<<"ok">> => true});
sdk_call(Id, [<<"settings">>], _B, Req) ->
    np_util:ok(Req, jd(maps:get(<<"settings">>, np_db:row("SELECT settings FROM modules WHERE id = $1", [Id]), <<"{}">>)));
sdk_call(Id, [<<"info">>], _B, Req) ->
    {ok, V} = application:get_key(nexpanel, vsn),
    Mf = case np_db:row("SELECT manifest FROM modules WHERE id = $1", [Id]) of #{<<"manifest">> := M} -> jd(M); _ -> #{} end,
    np_util:ok(Req, #{<<"api">> => ?API, <<"panel_version">> => list_to_binary(V), <<"module">> => Id, <<"events">> => ?EVENTS,
                      <<"subscribed">> => events_of(Mf), <<"permissions">> => perms_of(Mf)});
sdk_call(_, _, _, Req) -> np_util:err(Req, 404, <<"Not found">>).

%% the program acts in the panel like an admin limited to the pages listed in "permissions" ("*" = all, never the Modules
%% page): /api/module_sdk/ID/panel/lines... = /api/admin/lines... Each action is in the activity log as module:ID
panel_call(Id, P, Req) ->
    Perms = case np_db:row("SELECT manifest FROM modules WHERE id = $1 AND enabled", [Id]) of
                #{<<"manifest">> := M} -> perms_of(jd(M));
                _ -> []
            end,
    U = #{<<"id">> => null, <<"username">> => <<"module:", Id/binary>>, <<"role">> => <<"admin">>, <<"permissions">> => Perms, <<"module">> => Id},
    case P of
        [<<"modules">> | _] -> np_util:err(Req, 403, <<"A module cannot manage modules">>);
        _ ->
            case Perms =/= [] andalso np_perm:admin_allowed(U, P) of
                true -> np_admin:handle(cowboy_req:method(Req), P, Req, U);
                false -> np_util:err(Req, 403, <<"This module has no permission for this page (\"permissions\" in module.json)">>)
            end
    end.

%% panel events to the modules that asked for them ("events": true = activity + stream, or a list of kinds)
event(Type, Data) ->
    case wants(Type) of
        true -> gen_server:cast(?MODULE, {event, Type, Data});
        false -> ok
    end.

%% ---------------------------------------------------------------- module API 2: what a module.json may ask for

%% "events": true (admin actions + channel events) or a list of kinds (?EVENTS)
events_of(Mf) ->
    case maps:get(<<"events">>, Mf, false) of
        true -> [<<"activity">>, <<"stream">>];
        L when is_list(L) -> [E || E <- ?EVENTS, lists:member(E, L)];
        _ -> []
    end.

%% "permissions": admin pages whose actions the program may do (panel_call)
perms_of(Mf) ->
    case maps:get(<<"permissions">>, Mf, []) of
        L when is_list(L) -> [K || K <- np_perm:valid_keys(true, [X || X <- L, is_binary(X)]), K =/= <<"modules">>];
        _ -> []
    end.

hook(Mf, K) ->
    case maps:get(<<"hooks">>, Mf, #{}) of
        #{K := P} when is_binary(P), P =/= <<>> -> rel(P);
        _ -> undefined
    end.

rel(<<"/", _/binary>> = P) -> P;
rel(P) when is_binary(P) -> <<"/", P/binary>>;
rel(_) -> <<"/">>.

items(Mf, K) -> case maps:get(K, Mf, []) of L when is_list(L) -> [X || X <- L, is_map(X)]; _ -> [] end.
ui_items(Mf, K) -> case maps:get(<<"ui">>, Mf, #{}) of #{K := L} when is_list(L) -> [ui_item(X) || X <- L, is_map(X)]; _ -> [] end.

ui_item(X) ->
    Txt = fun(K, D) -> case maps:get(K, X, D) of V when is_binary(V), V =/= <<>> -> np_util:bin(string:slice(V, 0, 60)); _ -> D end end,
    #{<<"label">> => Txt(<<"label">>, <<"Module">>), <<"path">> => rel(maps:get(<<"path">>, X, <<"/">>)), <<"on">> => Txt(<<"on">>, <<>>),
      <<"bulk">> => maps:get(<<"bulk">>, X, false) =:= true, <<"wide">> => maps:get(<<"wide">>, X, false) =:= true,
      <<"height">> => min(900, max(80, np_util:int(maps:get(<<"height">>, X, 220), 220)))}.

%% what the enabled, running modules add to the admin pages: dashboard widgets, buttons on the rows of a list (also for the
%% ticked rows), tabs in an edit window
ui() ->
    Run = gen_server:call(?MODULE, running),
    [#{<<"id">> => Id, <<"module">> => N, <<"widgets">> => ui_items(Mf, <<"widgets">>), <<"buttons">> => ui_items(Mf, <<"buttons">>),
       <<"tabs">> => ui_items(Mf, <<"tabs">>)}
     || #{<<"id">> := Id, <<"name">> := N, <<"manifest">> := Mf0} <- np_db:rows("SELECT id, name, manifest FROM modules WHERE enabled ORDER BY name", []),
        maps:is_key(Id, Run), Mf <- [jd(Mf0)], maps:is_key(<<"ui">>, Mf)].

%% module API 3, "panel_ui": {"script": "web/panel-ui.js", "for": ["admin", "reseller"]}: a script the panel loads in its own pages
%% after sign-in, to replace its frame (menu + header) or the Live Streams Status cell (window.NexPanel: web/src/panelHooks.js).
%% Turned off or removed: the panel's own frame and Status cell are back at once
panel_script(Mf) ->
    case maps:get(<<"panel_ui">>, Mf, #{}) of
        #{<<"script">> := <<"web/", F/binary>>} ->
            case re:run(F, "^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*\\.js$") of {match, _} -> F; nomatch -> undefined end;
        _ -> undefined
    end.

panel_for(Mf) ->
    case maps:get(<<"panel_ui">>, Mf, #{}) of
        #{<<"for">> := L} when is_list(L) -> [R || R <- [<<"admin">>, <<"reseller">>], lists:member(R, L)];
        _ -> [<<"admin">>]
    end.

panel_ui(Role) ->
    [#{<<"id">> => Id, <<"module">> => N, <<"src">> => <<"/modules/", Id/binary, "/", F/binary, "?v=", (url_part(V))/binary, "-", (integer_to_binary(erlang:phash2(Up)))/binary>>}
     || #{<<"id">> := Id, <<"name">> := N, <<"version">> := V, <<"manifest">> := Mf0, <<"up">> := Up}
            <- np_db:rows("SELECT id, name, version, manifest, updated_at::text AS up FROM modules WHERE enabled ORDER BY name", []),
        Mf <- [jd(Mf0)], F <- [panel_script(Mf)], F =/= undefined, lists:member(Role, panel_for(Mf)),
        filelib:is_regular(filename:join([dir(), Id, "web", F]))].

url_part(V) -> re:replace(str(V), "[^A-Za-z0-9._-]", "", [global, {return, binary}]).

%% pages a module gives to resellers ("reseller_menu"), only when the module provides them
reseller_menu() ->
    [#{<<"id">> => Id, <<"module">> => N, <<"label">> => maps:get(<<"label">>, E, N), <<"path">> => rel(maps:get(<<"path">>, E, <<"/">>))}
     || #{<<"id">> := Id, <<"name">> := N, <<"manifest">> := Mf0} <- np_db:rows("SELECT id, name, manifest FROM modules WHERE enabled ORDER BY name", []),
        E <- items(jd(Mf0), <<"reseller_menu">>)].

for_resellers(Id) ->
    case np_db:row("SELECT manifest FROM modules WHERE id = $1 AND enabled", [Id]) of
        #{<<"manifest">> := M} -> items(jd(M), <<"reseller_menu">>) =/= [];
        _ -> false
    end.

reseller_frame(Id) ->
    case for_resellers(Id) of
        true -> {ok, #{<<"ticket">> => frame_ticket(Id)}};
        false -> {error, 404, <<"Not found">>}
    end.

%% /api/reseller/modules/ID/api/X -> the program's /reseller/X only, with x-np-user role "reseller": the program shows a
%% reseller only what belongs to him (his lines: owner_id IN (SELECT id FROM np_tree(ID)))
reseller_proxy(Id, Req, U) ->
    case for_resellers(Id) of
        true ->
            User = np_util:enc(maps:with([<<"id">>, <<"username">>, <<"role">>], U)),
            forward(Id, Req, <<"/api/reseller/modules/", Id/binary, "/api">>, <<"/reseller">>, [{"x-np-user", binary_to_list(User)}], "user");
        false -> np_util:err(Req, 404, <<"Not found">>)
    end.

%% module API 4, "app": true: /internal/module_app/ID/X from a server's engine (an app's /module_api/ID/X) -> the program's
%% /app/X with x-np-for "app" and x-np-viewer (the line, never its password). The engine of a load balancer checked the
%% line on its copy (x-np-viewer: its id), the main one sends the login (x-np-login) checked here
app(Id, Req, Node) ->
    case maps:is_key(Id, maps:get(apps, live(), #{})) andalso app_viewer(Req, Node) of
        false -> np_util:err(Req, 404, <<"Not found">>);
        {ok, V} -> forward(Id, Req, <<"/internal/module_app/", Id/binary>>, <<"/app">>, [{"x-np-viewer", binary_to_list(np_util:enc(V))}], "app");
        {error, Code, Msg} -> np_util:err(Req, Code, Msg)
    end.

app_viewer(Req, Node) ->
    V = b64json(cowboy_req:header(<<"x-np-viewer">>, Req)),
    Ip = np_util:bin(maps:get(<<"ip">>, V, <<>>)),
    Row = case b64json(cowboy_req:header(<<"x-np-login">>, Req)) of
              #{<<"u">> := U, <<"p">> := P} when is_binary(U), is_binary(P), U =/= <<>> ->
                  case np_db:row(np_lines:line_sql(), [U]) of
                      #{<<"password">> := Pw} = L when is_binary(Pw), byte_size(Pw) =:= byte_size(P) ->
                          case crypto:hash_equals(Pw, P) of true -> L; false -> np_lines:auth_fail(Ip, U, P), bad end;
                      _ -> np_lines:auth_fail(Ip, U, P), bad
                  end;
              _ ->
                  np_db:row("SELECT id, username, enabled, owner_id, (expires_at IS NULL OR expires_at > now()) AS valid, is_restreamer, is_trial "
                            "FROM lines WHERE id = $1", [np_util:int(maps:get(<<"line_id">>, V, 0), 0)])
          end,
    case Row of
        _ when Ip =/= <<>> andalso is_map(Row) -> app_viewer(Row, Ip, V, Node);
        _ -> {error, 401, <<"invalid credentials">>}
    end.

app_viewer(L, Ip, V, Node) ->
    case {np_lines:banned(Ip), maps:get(<<"enabled">>, L), maps:get(<<"valid">>, L)} of
        {true, _, _} -> {error, 403, <<"ip blocked">>};
        {_, false, _} -> {error, 403, <<"line disabled">>};
        {_, _, false} -> {error, 403, <<"line expired">>};
        _ ->
            {ok, (maps:with([<<"username">>, <<"owner_id">>, <<"is_trial">>, <<"is_restreamer">>], L))#{
                <<"line_id">> => maps:get(<<"id">>, L), <<"ip">> => Ip, <<"country">> => np_util:bin(maps:get(<<"country">>, V, <<>>)), <<"server_id">> => Node}}
    end.

b64json(B) when is_binary(B) ->
    try json:decode(base64:decode(B, #{mode => urlsafe, padding => false})) of M when is_map(M) -> M; _ -> #{} catch _:_ -> #{} end;
b64json(_) -> #{}.

%% what the busy paths (each connection, each event) read without asking this process
pub(S = #{run := Run}) ->
    V = #{wants => lists:usort(lists:append([maps:get(events, M, []) || M <- maps:values(Run)])),
          connect => lists:sort([{Id, P, Sc, H} || {Id, #{tcp := P, secret := Sc} = M} <- maps:to_list(Run), H <- [maps:get(connect, M, undefined)], H =/= undefined]),
          apps => maps:from_list([{Id, {P, Sc}} || {Id, #{tcp := P, secret := Sc, app := true}} <- maps:to_list(Run)])},
    case persistent_term:get({?MODULE, live}, undefined) of
        V -> ok;
        _ -> persistent_term:put({?MODULE, live}, V)
    end,
    S.

live() -> persistent_term:get({?MODULE, live}, #{}).

wants(Type) -> lists:member(Type, maps:get(wants, live(), [])).

dispatch(Type, Data, #{run := Run}) ->
    Body = np_util:enc(#{<<"type">> => Type, <<"data">> => Data, <<"at">> => erlang:system_time(second)}),
    maps:foreach(fun(_, #{tcp := P, secret := Sc} = M) ->
                         case lists:member(Type, maps:get(events, M, [])) of
                             true -> post(P, Sc, "/events", Body);
                             false -> ok
                         end
                 end, Run).

%% every 2 s: line changes and new content written by the database (module_events), expired lines, servers down / back
pump(S) ->
    W = maps:get(wants, live(), []),
    Rows = np_db:rows("DELETE FROM module_events WHERE id IN (SELECT id FROM module_events ORDER BY id LIMIT 500) RETURNING id, type, data", []),
    [dispatch(T, jd(D), S) || #{<<"type">> := T, <<"data">> := D} <- lists:sort(fun(A, B) -> maps:get(<<"id">>, A) =< maps:get(<<"id">>, B) end, Rows)],
    S1 = case lists:member(<<"line">>, W) of true -> expired(S); false -> maps:remove(exp_at, S) end,
    case lists:member(<<"server">>, W) of true -> servers(S1); false -> maps:remove(srv, S1) end.

expired(S) ->
    Now = erlang:system_time(second),
    Last = case maps:get(exp_at, S, undefined) of
               undefined ->
                   case catch binary_to_integer(np_kv:q(["GET", <<"np:mod:exp_at">>])) of
                       X when is_integer(X) -> max(X, Now - 86400);
                       _ -> Now
                   end;
               X -> X
           end,
    case Now - Last >= 30 of
        false -> S#{exp_at => Last};
        true ->
            [dispatch(<<"line">>, #{<<"action">> => <<"expired">>, <<"line_id">> => I, <<"username">> => Un, <<"owner_id">> => O, <<"expires_at">> => E}, S)
             || #{<<"id">> := I, <<"username">> := Un, <<"owner_id">> := O, <<"expires_at">> := E}
                    <- np_db:rows("SELECT id, username, owner_id, to_jsonb(expires_at) #>> '{}' AS expires_at FROM lines "
                                  "WHERE expires_at > to_timestamp($1) AND expires_at <= to_timestamp($2) ORDER BY expires_at", [Last, Now])],
            catch np_kv:q(["SET", <<"np:mod:exp_at">>, integer_to_binary(Now)]),
            S#{exp_at => Now}
    end.

servers(S) ->
    Now = erlang:monotonic_time(second),
    case Now - maps:get(srv_at, S, Now - 100) >= 10 of
        false -> S;
        true ->
            Cur = maps:from_list([{I, {N, up(I)}} || #{<<"id">> := I, <<"name">> := N} <- np_db:rows("SELECT id, name FROM servers WHERE id <> 1 AND enabled", [])]),
            case maps:get(srv, S, undefined) of
                undefined -> ok;
                Prev ->
                    [dispatch(<<"server">>, #{<<"action">> => case Up of true -> <<"online">>; false -> <<"offline">> end, <<"server_id">> => I, <<"name">> => N}, S)
                     || {I, {N, Up}} <- lists:sort(maps:to_list(Cur)), case Prev of #{I := {_, Was}} -> Was =/= Up; _ -> false end]
            end,
            S#{srv => Cur, srv_at => Now}
    end.

up(I) -> try np_cluster:node_stats(I) =/= undefined catch _:_ -> false end.

%% "hooks": {"connect": "/path"}: asked before each new connection (live, film, episode, catch-up). The program answers
%% {"allow": false, "message": "..."} to refuse; no answer within 400 ms, an error or any other answer lets the viewer in
connect_ok(Info) ->
    case maps:get(connect, live(), []) of
        [] -> ok;
        Hs -> ask(Hs, np_util:enc(Info))
    end.

ask([], _) -> ok;
ask([{Id, P, Sc, Path} | T], Body) ->
    R = httpc:request(post, {"http://127.0.0.1:" ++ integer_to_list(P) ++ binary_to_list(Path), [{"x-np-module-secret", binary_to_list(Sc)}, {"x-np-for", "connect"}],
                             "application/json", Body},
                      [{timeout, 400}, {connect_timeout, 200}, {autoredirect, false}], [{body_format, binary}]),
    case R of
        {ok, {{_, 200, _}, _, RB}} ->
            case catch json:decode(RB) of
                #{<<"allow">> := false} = A ->
                    {deny, case maps:get(<<"message">>, A, <<>>) of
                               M when is_binary(M), M =/= <<>> -> np_util:bin(string:slice(M, 0, 200));
                               _ -> <<"Refused by the module ", Id/binary>>
                           end};
                _ -> ask(T, Body)
            end;
        _ -> ask(T, Body)
    end.

%% channels whose source is the module (module-source://ID/path) take its new port / secret after a start
reload_sources(Id) ->
    timer:sleep(1500),
    [catch np_admin:stream_reload(S) || #{<<"id">> := S} <- np_db:rows("SELECT id FROM streams WHERE starts_with(sources[1], $1)", [<<"module-source://", Id/binary, "/">>])].

%% ---------------------------------------------------------------- program supervision

handle_call(running, _, S = #{run := Run}) -> {reply, maps:map(fun(_, _) -> true end, Run), S};
handle_call({port_of, Id}, _, S = #{run := Run}) ->
    {reply, case maps:find(Id, Run) of {ok, #{tcp := P, secret := Sc}} -> {P, Sc}; error -> undefined end, S};
handle_call({id_of_port, P}, _, S = #{run := Run}) ->
    {reply, case [Id || {Id, #{tcp := T}} <- maps:to_list(Run), T =:= P] of [Id | _] -> Id; [] -> undefined end, S};
handle_call({logs, Id}, _, S) -> {reply, lists:reverse(maps:get(Id, maps:get(logs, S, #{}), [])), S};
handle_call({stop, Id}, _, S) -> {reply, ok, stop_mod(Id, S, <<"stopped">>)};
handle_call({restart, Id}, _, S0) ->
    S = stop_mod(Id, S0, <<"stopped">>),
    {reply, ok, start_mod(Id, S)};
%% after a database restore: the programs follow the modules table
handle_call(resync, _, S0 = #{run := Run}) ->
    En = try [I || #{<<"id">> := I} <- np_db:rows("SELECT id FROM modules WHERE enabled", [])] catch _:_ -> [] end,
    S1 = lists:foldl(fun(I, A) -> stop_mod(I, A, <<"stopped">>) end, S0, [I || I <- maps:keys(Run), not lists:member(I, En)]),
    {reply, ok, lists:foldl(fun start_mod/2, S1, [I || I <- En, not maps:is_key(I, maps:get(run, S1))])};
%% checked modules waiting for the admin (1 hour)
handle_call({stage, Tok, M}, _, S = #{staged := St0}) ->
    Now = erlang:system_time(second),
    {Old, Keep} = maps:fold(fun(K, V = #{at := A}, {O, Kp}) -> case Now - A > 3600 of true -> {[V | O], Kp}; false -> {O, Kp#{K => V}} end end, {[], #{}}, St0),
    [rm(T) || #{tmp := T} <- Old],
    {reply, ok, S#{staged := Keep#{Tok => M#{at => Now}}}};
handle_call({staged, Tok}, _, S = #{staged := St}) -> {reply, maps:get(Tok, St, undefined), S};
handle_call({discard, Tok}, _, S = #{staged := St}) ->
    case maps:take(Tok, St) of
        {#{tmp := T}, St2} -> rm(T), {reply, ok, S#{staged := St2}};
        error -> {reply, ok, S}
    end;
handle_call({job_start, Tok, Id}, _, S = #{staged := St, jobs := Jobs}) ->
    case [x || #{id := I, done := false} <- maps:values(Jobs), I =:= Id] of
        [_ | _] -> {reply, busy, S};
        [] ->
            Now = erlang:system_time(second),
            J2 = maps:filter(fun(_, #{done := D, at := A}) -> not D orelse Now - A < 900 end, Jobs),
            {reply, ok, S#{staged := maps:remove(Tok, St), jobs := J2#{Tok => #{id => Id, done => false, at => Now, info => #{<<"step">> => <<"queued">>}}}}}
    end;
handle_call({job, Tok}, _, S = #{jobs := Jobs}) ->
    {reply, case maps:find(Tok, Jobs) of {ok, #{id := Id, info := I, done := D}} -> I#{<<"done">> => D, <<"id">> => Id}; error -> undefined end, S};
handle_call(_, _, S) -> {reply, ok, S}.

handle_cast({job, Tok, Upd}, S = #{jobs := Jobs}) ->
    case maps:find(Tok, Jobs) of
        {ok, J = #{info := I}} ->
            {noreply, S#{jobs := Jobs#{Tok := J#{done := maps:get(<<"done">>, Upd, false), at := erlang:system_time(second),
                                                  info := maps:merge(I, maps:remove(<<"done">>, Upd))}}}};
        error -> {noreply, S}
    end;
handle_cast({event, Type, Data}, S) -> dispatch(Type, Data, S), {noreply, S};
handle_cast({log, Id, Line}, S) -> {noreply, log(Id, Line, S)};
handle_cast(_, S) -> {noreply, S}.

handle_info(boot, S) ->
    erlang:send_after(120000, self(), daily),
    erlang:send_after(10000, self(), listen_check),
    erlang:send_after(2000, self(), pump),
    Ids = try [I || #{<<"id">> := I} <- np_db:rows("SELECT id FROM modules WHERE enabled", [])] catch _:_ -> [] end,
    {noreply, lists:foldl(fun start_mod/2, S, Ids)};
handle_info(daily, S) ->
    erlang:send_after(21600000, self(), daily),
    spawn(fun() -> catch check_updates() end),
    {noreply, S};
handle_info({Port, {data, {_, Line}}}, S) when is_port(Port) ->
    case owner(Port, S) of
        undefined -> {noreply, S};
        Id -> {noreply, log(Id, Line, S)}
    end;
handle_info({Port, {exit_status, Code}}, S = #{run := Run}) when is_port(Port) ->
    case owner(Port, S) of
        undefined -> {noreply, S};
        Id ->
            Back = maps:get(backoff, maps:get(Id, Run)),
            set_status(Id, <<"crashed (exit ", (integer_to_binary(Code))/binary, "), restarting in ", (integer_to_binary(Back))/binary, " s">>),
            erlang:send_after(Back * 1000, self(), {retry, Id, min(Back * 2, 60)}),
            {noreply, pub(log(Id, <<"[panel] the program stopped (exit ", (integer_to_binary(Code))/binary, ")">>, S#{run := maps:remove(Id, Run)}))}
    end;
%% modules are reached only through the panel: a program (or a process it started) listening on anything but the server
%% itself (127.0.0.1, ::1) is stopped and the module turned off
handle_info(listen_check, S = #{run := Run}) ->
    erlang:send_after(10000, self(), listen_check),
    Open = case maps:size(Run) of 0 -> []; _ -> try exposed(Run) catch _:_ -> [] end end,
    {noreply, lists:foldl(fun({Id, Addr}, A) -> block(Id, Addr, A) end, S, Open)};
handle_info({retry, Id, Back}, S = #{run := Run}) ->
    case maps:is_key(Id, Run) of
        true -> {noreply, S};
        false -> {noreply, start_mod(Id, S, Back)}
    end;
handle_info(pump, S) ->
    erlang:send_after(2000, self(), pump),
    {noreply, try pump(S) catch C:E:St -> logger:warning("module events ~p:~p ~p", [C, E, St]), S end};
handle_info({cron, Id, Gen, Every, Path}, S = #{run := Run}) ->
    case maps:find(Id, Run) of
        {ok, #{gen := Gen, tcp := P, secret := Sc}} ->
            post(P, Sc, Path, <<"{}">>),
            erlang:send_after(Every * 1000, self(), {cron, Id, Gen, Every, Path});
        _ -> ok
    end,
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

terminate(_, #{run := Run}) -> maps:foreach(fun(_, M) -> kill(M) end, Run).

start_mod(Id, S) -> start_mod(Id, S, 5).
start_mod(Id, S, Back) ->
    pub(try start_mod1(Id, S, Back)
        catch C:E:St -> logger:error("module ~s start ~p:~p ~p", [Id, C, E, St]), catch set_status(Id, <<"error: cannot start (see the panel log)">>), S
        end).
start_mod1(Id, S = #{run := Run}, Back) ->
    case np_db:row("SELECT enabled, manifest, settings FROM modules WHERE id = $1", [Id]) of
        #{<<"enabled">> := true, <<"manifest">> := Mf0, <<"settings">> := Set0} ->
            Mf = jd(Mf0), Set = jd(Set0),
            case cmd(Mf) of
                [] -> set_status(Id, <<"no program (pages and tables only)">>), S;
                [Exe0 | Args] ->
                    Dir = filename:join(dir(), binary_to_list(Id)),
                    Exe = case binary:match(Exe0, <<"/">>) of
                              nomatch -> np_moddeps:exe(Dir, Exe0);
                              _ -> filename:join(Dir, Exe0)
                          end,
                    case Exe of
                        false -> set_status(Id, <<"error: ", Exe0/binary, " is not installed on this server">>), S;
                        _ ->
                            Tcp = keep_port(Id, [P || #{tcp := P} <- maps:values(Run)]),
                            Secret = base64:encode(crypto:strong_rand_bytes(24), #{mode => urlsafe, padding => false}),
                            Env = [{"NP_MODULE_ID", binary_to_list(Id)}, {"NP_MODULE_PORT", integer_to_list(Tcp)}, {"NP_MODULE_DIR", Dir},
                                   {"NP_MODULE_SECRET", binary_to_list(Secret)}, {"NP_MODULE_SETTINGS", binary_to_list(np_util:enc(Set))}, {"NP_MODULE_API", integer_to_list(?API)},
                                   {"NP_PANEL_URL", "http://127.0.0.1:" ++ np_util:env("NP_HTTP_PORT")}, {"DATABASE_URL", db_url()}
                                   | [{K, os:getenv(K, "")} || K <- ["NP_DB_HOST", "NP_DB_PORT", "NP_DB_NAME", "NP_DB_USER", "NP_DB_PASS"]]] ++ np_moddeps:env(Dir),
                            try open_port({spawn_executable, Exe}, [{args, [binary_to_list(A) || A <- Args]}, {cd, Dir}, {env, Env}, exit_status, stderr_to_stdout, {line, 2000}, binary]) of
                                Port ->
                                    Gen = erlang:unique_integer([positive]),
                                    [erlang:send_after(max(np_util:int(maps:get(<<"every">>, C, 60), 60), 10) * 1000, self(),
                                                       {cron, Id, Gen, max(np_util:int(maps:get(<<"every">>, C, 60), 60), 10), binary_to_list(maps:get(<<"path">>, C, <<"/cron">>))})
                                     || C <- case maps:get(<<"cron">>, Mf, []) of L when is_list(L) -> [X || X <- L, is_map(X)]; _ -> [] end],
                                    set_status(Id, <<"running">>),
                                    S2 = log(Id, <<"[panel] started on port ", (integer_to_binary(Tcp))/binary>>, S),
                                    spawn(fun() -> reload_sources(Id) end),
                                    S2#{run := Run#{Id => #{port => Port, tcp => Tcp, secret => Secret, gen => Gen, backoff => Back,
                                                            events => events_of(Mf), connect => hook(Mf, <<"connect">>),
                                                            app => maps:get(<<"app">>, Mf, false) =:= true}}}
                            catch _:E -> set_status(Id, np_util:bin(io_lib:format("error: cannot start (~p)", [E]))), S
                            end
                    end
            end;
        _ -> S
    end.

stop_mod(Id, S = #{run := Run}, Status) ->
    case maps:take(Id, Run) of
        {M, Run2} -> kill(M), catch set_status(Id, Status), pub(S#{run := Run2});
        error -> S
    end.

%% [{Id, "0.0.0.0:8080"}]: the modules whose processes listen outside the server
exposed(Run) ->
    Parent = maps:from_list([{P, PP} || F <- filelib:wildcard("/proc/[0-9]*/stat"), {P, PP} <- [ppid(F)], P =/= 0]),
    Kids = maps:fold(fun(P, PP, A) -> maps:update_with(PP, fun(L) -> [P | L] end, [P], A) end, #{}, Parent),
    Owner = maps:from_list([{P, Id} || {Id, #{port := Port}} <- maps:to_list(Run), {os_pid, Root} <- [erlang:port_info(Port, os_pid)], P <- tree([Root], Kids, [])]),
    Lines = string:split(os:cmd("ss -Hltnup 2>/dev/null"), "\n", all),
    lists:usort([{Id, list_to_binary(Addr)} || L <- Lines, [_, _, _, _, Addr | _] <- [string:lexemes(L, " ")], not loopback(Addr),
                                               {match, Ps} <- [re:run(L, "pid=(\\d+)", [global, {capture, all_but_first, list}])],
                                               [P] <- Ps, Id <- [maps:get(list_to_integer(P), Owner, undefined)], Id =/= undefined]).

ppid(F) ->
    case file:read_file(F) of
        {ok, B} ->
            [Pid | _] = binary:split(B, <<" ">>),
            [_, Rest] = string:split(B, <<")">>, trailing),
            [_, PP | _] = string:lexemes(Rest, " "),
            {binary_to_integer(Pid), binary_to_integer(PP)};
        _ -> {0, 0}
    end.

tree([], _, Acc) -> Acc;
tree([P | T], Kids, Acc) -> tree(maps:get(P, Kids, []) ++ T, Kids, [P | Acc]).

loopback(Addr) ->
    lists:any(fun(Pre) -> lists:prefix(Pre, Addr) end, ["127.", "[::1]", "::1", "[::ffff:127.", "localhost"]) orelse string:find(Addr, "%lo") =/= nomatch.

block(Id, Addr, S) ->
    logger:warning("module ~s listened on ~s: stopped and turned off", [Id, Addr]),
    np_db:q("UPDATE modules SET enabled = false, updated_at = now() WHERE id = $1", [Id]),
    S2 = stop_mod(Id, S, <<"turned off: its program listened on the internet (", Addr/binary, "). A module is reached only through the panel">>),
    np_log:act(undefined, <<"127.0.0.1">>, <<"module_blocked">>, <<"modules">>, null, #{<<"id">> => Id, <<"address">> => Addr}),
    log(Id, <<"[panel] turned off: the program listened on ", Addr/binary, " (only 127.0.0.1 is allowed)">>, S2).

kill(#{port := Port}) ->
    case erlang:port_info(Port, os_pid) of
        {os_pid, P} -> os:cmd("kill -TERM " ++ integer_to_list(P));
        _ -> ok
    end,
    catch port_close(Port).

owner(Port, #{run := Run}) ->
    case [Id || {Id, #{port := P}} <- maps:to_list(Run), P =:= Port] of [Id | _] -> Id; [] -> undefined end.

log(Id, Line, S) ->
    L = maps:get(logs, S, #{}),
    Old = maps:get(Id, L, []),
    S#{logs => L#{Id => lists:sublist([<<(np_util:bin(calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}])))/binary, "  ", Line/binary>> | Old], 300)}}.

set_status(Id, St) -> np_db:q("UPDATE modules SET status = $2 WHERE id = $1", [Id, St]).

post(Port, Secret, Path, Body) ->
    spawn(fun() ->
              For = case Path of "/events" -> "events"; _ -> "cron" end,
              httpc:request(post, {"http://127.0.0.1:" ++ integer_to_list(Port) ++ Path, [{"x-np-module-secret", binary_to_list(Secret)}, {"x-np-for", For}], "application/json", Body},
                            [{timeout, 10000}, {connect_timeout, 3000}], [])
          end).

%% a module keeps its port from one start / update to the next (channels may point to it); other modules' ports are not taken
keep_port(Id, Running) ->
    Mine = np_db:val("SELECT port FROM modules WHERE id = $1", [Id]),
    Used = Running ++ [P || #{<<"port">> := P} <- np_db:rows("SELECT port FROM modules WHERE id <> $1 AND port IS NOT NULL", [Id])],
    case is_integer(Mine) andalso free_port(Mine, Used) =:= Mine of
        true -> Mine;
        false ->
            P = free_port(?PORT0, Used),
            np_db:q("UPDATE modules SET port = $2 WHERE id = $1", [Id, P]),
            P
    end.

free_port(P, Used) ->
    case lists:member(P, Used) of
        true -> free_port(P + 1, Used);
        false ->
            case gen_tcp:listen(P, [{ip, {127, 0, 0, 1}}, {reuseaddr, true}]) of
                {ok, L} -> gen_tcp:close(L), P;
                _ -> free_port(P + 1, Used)
            end
    end.

db_url() ->
    E = fun(K) -> uri_string:quote(os:getenv(K, "")) end,
    lists:flatten(["postgres://", E("NP_DB_USER"), ":", E("NP_DB_PASS"), "@", os:getenv("NP_DB_HOST", "127.0.0.1"), ":", os:getenv("NP_DB_PORT", "5432"), "/", E("NP_DB_NAME")]).

cmd(Mf) ->
    case maps:get(<<"service">>, Mf, #{}) of
        #{<<"command">> := [_ | _] = C} -> [str(X) || X <- C];
        #{<<"command">> := C} when is_binary(C), C =/= <<>> -> string:lexemes(C, " ");
        _ -> []
    end.

setting_defs(Mf) -> case maps:get(<<"settings">>, Mf, []) of L when is_list(L) -> [D || D = #{<<"key">> := K} <- L, is_binary(K)]; _ -> [] end.

secret_keys(Mf) -> [K || #{<<"key">> := K, <<"type">> := <<"password">>} <- setting_defs(Mf)].

hide_secrets(Mf, Set) when is_map(Set) -> maps:map(fun(K, V) -> case lists:member(K, secret_keys(Mf)) of true -> <<>>; false -> V end end, Set);
hide_secrets(_, Set) -> Set.

str(V) when is_binary(V) -> V;
str(V) when is_integer(V) -> integer_to_binary(V);
str(V) when is_float(V) -> float_to_binary(V, [short]);
str(_) -> <<>>.

jd(V) when is_binary(V) -> json:decode(V);
jd(V) -> V.

rm(Dir) -> os:cmd("rm -rf '" ++ binary_to_list(iolist_to_binary(Dir)) ++ "'"), ok.

sdk_js() -> <<"(function(){\n"
  "  var s = document.currentScript, id = (s && s.dataset.module) || location.pathname.split('/')[2];\n"
  "  function token(){ return localStorage.getItem('np_token') || ''; }\n"
  "  var k = 'np_area_' + id, area = new URLSearchParams(location.search).get('np_area') || sessionStorage.getItem(k) || 'admin';\n"
  "  if (area !== 'reseller') area = 'admin'; sessionStorage.setItem(k, area);\n"
  "  function params(){ var h = location.hash, i = h.indexOf('?'); return Object.fromEntries(new URLSearchParams(i < 0 ? '' : h.slice(i + 1))); }\n"
  "  async function call(url, o){ o = o || {}; var h = { Authorization: 'Bearer ' + token() };\n"
  "    if (o.body !== undefined) h['Content-Type'] = 'application/json';\n"
  "    var r = await fetch(url, { method: o.method || 'GET', headers: h, body: o.body !== undefined ? JSON.stringify(o.body) : undefined });\n"
  "    var t = await r.text(), d; try { d = JSON.parse(t); } catch (e) { d = t; }\n"
  "    if (!r.ok) throw new Error((d && d.error) || ('HTTP ' + r.status)); return d; }\n"
  "  window.NexPanel = { id: id, token: token, area: area, params: params,\n"
  "    api: function(p, o){ return call('/api/' + area + '/modules/' + id + '/api' + p, o); },\n"
  "    panel: function(p, o){ return call('/api/' + area + p, o); } };\n"
  "  var st = document.createElement('style'); st.textContent = ':root{color-scheme:dark}body{margin:0;padding:24px;background:#0b0f17;color:#e2e8f0;"
  "font:13px/1.5 system-ui,sans-serif}a{color:#93c5fd}input,select,textarea{background:#0f1520;color:#e2e8f0;border:1px solid #ffffff1f;border-radius:6px;padding:6px 8px}"
  "button{background:#2563eb;color:#fff;border:0;border-radius:6px;padding:6px 12px;cursor:pointer}table{border-collapse:collapse;width:100%}"
  "td,th{border-bottom:1px solid #ffffff14;padding:6px;text-align:left}';\n"
  "  document.head.appendChild(st);\n"
  "})();\n">>.
