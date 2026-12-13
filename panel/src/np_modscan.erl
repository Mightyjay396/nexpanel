-module(np_modscan).
%% Safety check of a module before it is installed or updated: SQL that deletes or changes the panel tables, system commands,
%% downloaded or hidden code, compiled programs, outside addresses. It shows the obvious risks; it cannot prove a module is safe.
-export([scan/4, files/1, hashes/1, own_tables/1]).

-define(MAX_TEXT, 6000000).
-define(MAX_RISKS, 300).
-define(TR, "((?:\"?[A-Za-z_][A-Za-z0-9_]*\"?\\.)?\"?[A-Za-z_][A-Za-z0-9_]*\"?)").

-define(CODE_EXT, [".py", ".js", ".mjs", ".cjs", ".ts", ".tsx", ".jsx", ".sh", ".bash", ".zsh", ".php", ".rb", ".pl", ".pm", ".go", ".lua",
                   ".ps1", ".bat", ".cmd", ".html", ".htm", ".vue", ".svelte", ".conf", ".cfg", ".service", ".rs", ".java", ".c", ".cpp", ".h"]).
-define(DOC_EXT, [".md", ".txt", ".rst", ".json", ".css", ".scss", ".less", ".map", ".svg", ".yml", ".yaml", ".toml", ".ini", ".csv", ".lock", ".xml",
                  ".license", ".gitignore", ".gitattributes", ".editorconfig", ".npmignore"]).
-define(MEDIA_EXT, [".png", ".jpg", ".jpeg", ".gif", ".webp", ".ico", ".bmp", ".avif", ".woff", ".woff2", ".ttf", ".otf", ".eot", ".mp3", ".mp4",
                    ".webm", ".ogg", ".wav", ".pdf"]).
-define(BIN_EXT, [".so", ".dll", ".exe", ".pyc", ".pyo", ".class", ".jar", ".wasm", ".node", ".dylib", ".bin", ".out", ".beam"]).
-define(ARC_EXT, [".zip", ".tar", ".gz", ".tgz", ".bz2", ".xz", ".7z", ".rar", ".deb", ".rpm", ".whl", ".egg"]).
-define(QUIET_HOSTS, ["localhost", "w3.org", "schema.org", "json-schema.org", "example.com", "example.org", "example.net", "reactjs.org", "react.dev",
                      "fb.me", "mozilla.org", "mdn.io", "tailwindcss.com", "vuejs.org", "svelte.dev", "nodejs.org", "python.org", "npmjs.com",
                      "npms.io", "jquery.com", "getbootstrap.com", "fontawesome.com", "lodash.com", "momentjs.com", "github.com", "githubusercontent.com"]).

%% Root: the unpacked module; Opts: changed => files new or changed since the installed version, old_mf => its module.json
scan(Root, Id, Mf, Opts) ->
    Files = files(Root),
    Own = own_tables(Root),
    Panel = sets:from_list([T || #{<<"t">> := T} <- np_db:rows("SELECT tablename::text AS t FROM pg_tables WHERE schemaname = 'public'", []),
                                 not lists:member(T, Own)]),
    Ctx = #{id => Id, panel => Panel, rules => rules(), exe => exe(Mf)},
    {Risks0, Hosts} = lists:foldl(fun(F, Acc) -> file_risks(Root, F, Ctx, Acc) end, {[], #{}}, Files),
    Changed = maps:get(changed, Opts, undefined),
    New = fun(F) -> Changed =/= undefined andalso sets:is_element(F, Changed) end,
    FileRisks = [R#{<<"new">> => New(maps:get(<<"file">>, R))} || R <- group(Risks0)],
    MfRisks = manifest_risks(Mf, maps:get(old_mf, Opts, undefined)),
    All = lists:sublist(lists:sort(fun(A, B) -> rank(A) =< rank(B) end, MfRisks ++ FileRisks), ?MAX_RISKS),
    Count = fun(L) -> length([x || #{<<"level">> := X} <- MfRisks ++ FileRisks, X =:= L]) end,
    Level = case {Count(<<"critical">>), Count(<<"warning">>)} of {C, _} when C > 0 -> <<"critical">>; {_, W} when W > 0 -> <<"warning">>; _ -> <<"ok">> end,
    #{<<"level">> => Level, <<"critical">> => Count(<<"critical">>), <<"warnings">> => Count(<<"warning">>), <<"risks">> => All,
      <<"hosts">> => lists:sort(maps:keys(Hosts)), <<"files">> => length(Files), <<"own_tables">> => Own,
      <<"scanned_at">> => np_util:bin(calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}]))}.

%% every file of the module, relative to its folder
files(Root) ->
    R = case Root of B when is_binary(B) -> binary_to_list(B); L -> L end,
    lists:sort(filelib:fold_files(R, ".*", true, fun(F, A) -> [rel(string:prefix(F, R ++ "/")) | A] end, [])).

rel(F) -> case unicode:characters_to_binary(F) of B when is_binary(B) -> B; _ -> list_to_binary([C band 255 || C <- F]) end.

%% (not the libraries installed with it: .venv, node_modules)
hashes(Root0) ->
    Root = case Root0 of B0 when is_binary(B0) -> binary_to_list(B0); L0 -> L0 end,
    maps:from_list([{rel(F), crypto:hash(sha256, case file:read_file(filename:join(Root, F)) of {ok, B} -> B; _ -> <<>> end)} || F <- walk(Root, "")]).

walk(Root, Rel) ->
    case file:list_dir(filename:join(Root, Rel)) of
        {ok, Ns} ->
            lists:append([case filelib:is_dir(filename:join(Root, P)) of true -> walk(Root, P); false -> [P] end
                          || N <- lists:sort(Ns), N =/= ".venv", N =/= "node_modules", P <- [case Rel of "" -> N; _ -> filename:join(Rel, N) end]]);
        _ -> []
    end.

rank(#{<<"level">> := L, <<"file">> := F}) -> {case L of <<"critical">> -> 0; <<"warning">> -> 1; _ -> 2 end, F}.

%% ---------------------------------------------------------------- module.json

manifest_risks(Mf, OldMf) ->
    Changed = fun(K) -> OldMf =/= undefined andalso maps:get(K, Mf, undefined) =/= maps:get(K, OldMf, undefined) end,
    R = fun(L, Code, Title, K) -> #{<<"level">> => L, <<"code">> => Code, <<"title">> => Title, <<"file">> => <<"module.json">>, <<"line">> => 0,
                                    <<"excerpt">> => <<>>, <<"count">> => 1, <<"new">> => Changed(K)} end,
    Cmd = cmd(Mf),
    Prog = case Cmd of
               [] -> [];
               [E | _] ->
                   Line = iolist_to_binary(lists:join(<<" ">>, Cmd)),
                   [R(<<"info">>, <<"program">>, <<"Runs its own program on the main server: ", Line/binary>>, <<"service">>) |
                    [R(<<"warning">>, <<"shell_program">>, <<"Its program is started through a shell command line">>, <<"service">>)
                     || lists:member(filename:basename(E), [<<"sh">>, <<"bash">>, <<"zsh">>, <<"dash">>]), lists:member(<<"-c">>, Cmd)] ++
                    [R(<<"warning">>, <<"outside_program">>, <<"Its program is outside its own folder: ", E/binary>>, <<"service">>)
                     || binary:first(E) =:= $/]]
           end,
    Prog ++
        [R(<<"info">>, <<"public">>, <<"Asks for a public address: not given, a module is reached only through the panel">>, <<"public">>)
         || maps:get(<<"public">>, Mf, false) =:= true] ++
        [R(<<"info">>, <<"events">>, <<"Receives the admin actions and the channel events">>, <<"events">>) || maps:get(<<"events">>, Mf, false) =:= true] ++
        [R(<<"info">>, <<"events">>, <<"Receives events: ", (join([E || E <- Ev, is_binary(E)]))/binary>>, <<"events">>) || Ev <- [maps:get(<<"events">>, Mf, false)], is_list(Ev), Ev =/= []] ++
        perm_risks(maps:get(<<"permissions">>, Mf, []), R) ++
        [R(<<"warning">>, <<"connect_hook">>, <<"Can refuse viewers' connections (it is asked before each new connection)">>, <<"hooks">>)
         || is_map(maps:get(<<"hooks">>, Mf, #{})), maps:is_key(<<"connect">>, maps:get(<<"hooks">>, Mf, #{}))] ++
        [R(<<"info">>, <<"app_api">>, <<"The apps of the lines reach its program (/app/...) through the servers, with the viewer's line (never its password)">>, <<"app">>)
         || maps:get(<<"app">>, Mf, false) =:= true] ++
        [R(<<"warning">>, <<"reseller_pages">>, <<"Resellers see its pages: ", (join([maps:get(<<"label">>, E, <<"?">>) || E <- RM, is_map(E)]))/binary>>, <<"reseller_menu">>)
         || RM <- [maps:get(<<"reseller_menu">>, Mf, [])], is_list(RM), RM =/= []] ++
        [R(<<"warning">>, <<"panel_script">>, <<"Runs its own code in the panel's pages (", (join(Who))/binary,
                "): it sees and can do what they can. Turned off, the panel is back as before">>, <<"panel_ui">>)
         || Pu <- [maps:get(<<"panel_ui">>, Mf, #{})], is_map(Pu), is_binary(maps:get(<<"script">>, Pu, null)),
            Who <- [case maps:get(<<"for">>, Pu, [<<"admin">>]) of L when is_list(L) -> [<<X/binary, "s">> || X <- L, is_binary(X)]; _ -> [<<"admins">>] end]] ++
        [R(<<"info">>, <<"panel_ui">>, <<"Adds to the panel: ", (join([K || K <- [<<"widgets">>, <<"buttons">>, <<"tabs">>], is_list(maps:get(K, Ui, null))]))/binary>>, <<"ui">>)
         || Ui <- [maps:get(<<"ui">>, Mf, #{})], is_map(Ui), map_size(Ui) > 0].

%% "permissions": what the program may do in the panel like an admin
perm_risks(L, R) when is_list(L), L =/= [] ->
    case lists:member(<<"*">>, L) of
        true -> [R(<<"critical">>, <<"panel_all">>, <<"Acts in the panel with every right of a full administrator (except managing modules)">>, <<"permissions">>)];
        false -> [R(<<"warning">>, <<"panel_actions">>, <<"Acts in the panel like an admin on: ", (join([P || P <- L, is_binary(P)]))/binary>>, <<"permissions">>)]
    end;
perm_risks(_, _) -> [].

join(L) -> iolist_to_binary(lists:join(<<", ">>, [X || X <- L, is_binary(X)])).

cmd(Mf) ->
    case maps:get(<<"service">>, Mf, #{}) of
        #{<<"command">> := [_ | _] = C} -> [X || X <- C, is_binary(X), X =/= <<>>];
        #{<<"command">> := C} when is_binary(C), C =/= <<>> -> string:lexemes(C, " ");
        _ -> []
    end.

exe(Mf) -> case cmd(Mf) of [E | _] -> E; [] -> undefined end.

%% ---------------------------------------------------------------- files

kind(F, Head) ->
    Ext = string:lowercase(filename:extension(F)),
    Base = string:lowercase(filename:basename(F)),
    Magic = magic(Head),
    if
        Magic -> compiled;
        Base =:= <<"module.json">> -> skip;
        Ext =:= <<".sql">> -> sql;
        true ->
            case {lists:member(binary_to_list(Ext), ?MEDIA_EXT), lists:member(binary_to_list(Ext), ?BIN_EXT), lists:member(binary_to_list(Ext), ?ARC_EXT),
                  lists:member(binary_to_list(Ext), ?DOC_EXT), lists:member(binary_to_list(Ext), ?CODE_EXT)} of
                {true, _, _, _, _} -> skip;
                {_, true, _, _, _} -> compiled;
                {_, _, true, _, _} -> archive;
                {_, _, _, true, _} -> skip;
                {_, _, _, _, true} -> code;
                _ -> case binary:match(Head, <<0>>) of nomatch -> code; _ -> binary end
            end
    end.

magic(<<16#7f, "ELF", _/binary>>) -> true;
magic(<<"MZ", _/binary>>) -> true;
magic(<<16#fe, 16#ed, 16#fa, X, _/binary>>) when X =:= 16#ce; X =:= 16#cf -> true;
magic(<<X, 16#fa, 16#ed, 16#fe, _/binary>>) when X =:= 16#ce; X =:= 16#cf -> true;
magic(<<16#ca, 16#fe, 16#ba, 16#be, _/binary>>) -> true;
magic(<<0, "asm", _/binary>>) -> true;
magic(_) -> false.

file_risks(Root, F, Ctx, {Acc, Hosts}) ->
    P = filename:join(Root, F),
    Size = filelib:file_size(P),
    Head = case file:open(P, [read, binary, raw]) of
               {ok, Fd} -> H = case file:read(Fd, 8192) of {ok, B} -> B; _ -> <<>> end, file:close(Fd), H;
               _ -> <<>>
           end,
    IsExe = maps:get(exe, Ctx) =:= F,
    Risk = fun(L, Code, Title) -> [risk(L, Code, Title, F, 0, <<>>)] end,
    case kind(F, Head) of
        skip -> {Acc, Hosts};
        compiled ->
            T = case IsExe of
                    true -> <<"Its program is a compiled file: what it does cannot be checked">>;
                    false -> <<"Compiled program: what it does cannot be checked">>
                end,
            {Risk(<<"warning">>, <<"compiled">>, T) ++ Acc, Hosts};
        archive -> {Risk(<<"warning">>, <<"archive">>, <<"Archive inside the module: its content is not checked">>) ++ Acc, Hosts};
        binary -> {Risk(<<"info">>, <<"binary">>, <<"Binary data file">>) ++ Acc, Hosts};
        _ when Size > ?MAX_TEXT -> {Risk(<<"warning">>, <<"too_big">>, <<"File too big to be checked">>) ++ Acc, Hosts};
        K ->
            {ok, Bin} = file:read_file(P),
            Text = case K of sql -> strip_sql_comments(Bin); _ -> Bin end,
            {lines(K, Text, F, Ctx) ++ whole_file(K, Bin, F) ++ Acc, hosts(K, Bin, Hosts)}
    end.

risk(L, Code, Title, F, Line, Ex) ->
    #{<<"level">> => L, <<"code">> => Code, <<"title">> => Title, <<"file">> => F, <<"line">> => Line, <<"excerpt">> => safe(Ex), <<"count">> => 1}.

%% one entry per kind of risk and file (first line, number of places)
group(Rs) ->
    {Order, M} = lists:foldl(fun(R = #{<<"code">> := C, <<"file">> := F, <<"title">> := T}, {O, A}) ->
                                    K = {C, F, T},
                                    case maps:find(K, A) of
                                        {ok, X = #{<<"count">> := N}} -> {O, A#{K := X#{<<"count">> := N + 1}}};
                                        error -> {[K | O], A#{K => R}}
                                    end
                            end, {[], #{}}, lists:reverse(Rs)),
    [maps:get(K, M) || K <- lists:reverse(Order)].

%% ---------------------------------------------------------------- line rules

%% code: line by line; SQL files: statement by statement (reported at the line where it starts)
lines(sql, Text, F, Ctx) -> lists:append([line_risks(sql, St, N, F, Ctx) || {N, St} <- statements(Text)]);
lines(K, Text, F, Ctx) ->
    Ls = binary:split(Text, <<"\n">>, [global]),
    {_, Out} = lists:foldl(fun(L, {N, A}) -> {N + 1, line_risks(K, L, N, F, Ctx) ++ A} end, {1, []}, Ls),
    Out.

statements(Text) ->
    {_, Out} = lists:foldl(fun(Part, {Line, A}) ->
                               Lead = case re:run(Part, "^\\s*", [{capture, first, binary}]) of {match, [W]} -> W; _ -> <<>> end,
                               Start = Line + nl(Lead),
                               St = binary:replace(Part, [<<"\r">>, <<"\n">>, <<"\t">>], <<" ">>, [global]),
                               {Line + nl(Part), case string:trim(St) of <<>> -> A; T -> [{Start, T} | A] end}
                           end, {1, []}, binary:split(Text, <<";">>, [global])),
    lists:reverse(Out).

nl(B) -> length(binary:matches(B, <<"\n">>)).

line_risks(K, L, N, F, Ctx = #{rules := #{sql := SqlRules, code := CodeRules}}) ->
    Sql = [R || R <- [sql_rule(Rule, K, L, N, F, Ctx) || Rule <- SqlRules], R =/= none],
    Code = case K of
               sql -> [];
               _ -> [risk(Lv, C, T, F, N, excerpt(L, Pos)) || {Lv, C, Re, T} <- CodeRules, {match, [Pos | _]} <- [re:run(L, Re, [{capture, first, index}])]]
           end,
    Sql ++ Code.

sql_rule({Lv, C, Re, T, Cond}, K, L, N, F, #{panel := Panel}) ->
    case re:run(L, Re, [{capture, all, index}]) of
        {match, [Pos | Groups]} ->
            Table = case Groups of [{S, Len} | _] when S >= 0 -> norm(binary:part(L, S, Len)); _ -> undefined end,
            Hit = case {Cond, Table} of
                      {none, _} -> {yes, Lv};
                      {_, undefined} -> no;
                      {{named, Ns}, {Sc, Nm}} -> case panel(Sc, Nm, Panel) andalso lists:member(Nm, Ns) of true -> {yes, Lv}; false -> no end;
                      {panel, {Sc, Nm}} -> case panel(Sc, Nm, Panel) of true -> {yes, Lv}; false -> no end;
                      %% DELETE / UPDATE: every row when there is no WHERE (in code: when the SQL string ends on this line)
                      {all_rows, {Sc, Nm}} ->
                          case panel(Sc, Nm, Panel) of
                              false -> no;
                              true ->
                                  Where = re:run(L, "\\bwhere\\b", [caseless]) =/= nomatch,
                                  {PS, PL} = Pos,
                                  Rest = binary:part(L, PS + PL, byte_size(L) - PS - PL),
                                  %% in code the SQL string must end on this line ("...table" followed by ) , or ;)
                                  Closed = K =:= sql orelse re:run(Rest, "^[^\"'`]*[\"'`]\\s*[),;]") =/= nomatch,
                                  case {Where, Closed} of
                                      {true, _} -> {yes, <<"warning">>, where};
                                      {false, true} -> {yes, Lv};
                                      {false, false} -> {yes, <<"warning">>, unsure}
                                  end
                          end
                  end,
            Name = case Table of {_, Nm2} -> Nm2; _ -> <<>> end,
            case Hit of
                no -> none;
                {yes, Level} -> risk(Level, C, fmt(T, Name), F, N, excerpt(L, Pos));
                {yes, Level, where} -> risk(Level, <<C/binary, "_where">>, fmt(alt(C), Name), F, N, excerpt(L, Pos));
                {yes, Level, unsure} -> risk(Level, <<C/binary, "_unsure">>, <<(fmt(T, Name))/binary, " (no condition seen on this line)">>, F, N, excerpt(L, Pos))
            end;
        nomatch -> none
    end.

alt(<<"delete_all">>) -> <<"Deletes rows of the panel table ~s">>;
alt(<<"update_all">>) -> <<"Changes rows of the panel table ~s">>.

fmt(T, Name) -> iolist_to_binary(string:replace(T, "~s", Name)).

norm(Raw) ->
    Clean = string:lowercase(binary:replace(Raw, <<"\"">>, <<>>, [global])),
    case binary:split(Clean, <<".">>) of
        [S, N] -> {S, N};
        [N] -> {none, N}
    end.

panel(Sc, Nm, Panel) -> (Sc =:= none orelse Sc =:= <<"public">>) andalso sets:is_element(Nm, Panel).

rules() ->
    C = fun(Re) -> {ok, X} = re:compile(Re, [caseless]), X end,
    #{sql => [{L, Code, C(Re), T, Cond} || {L, Code, Re, T, Cond} <- sql_rules()],
      code => [{L, Code, C(Re), T} || {L, Code, Re, T} <- code_rules()]}.

sql_rules() ->
    Crit = <<"critical">>, Warn = <<"warning">>,
    [{Crit, <<"drop_table">>, "\\bdrop\\s+(?:table|view|materialized\\s+view)\\s+(?:if\\s+exists\\s+)?" ?TR, <<"Deletes the panel table ~s">>, panel},
     {Crit, <<"truncate">>, "\\btruncate\\s+(?:table\\s+)?(?:only\\s+)?" ?TR, <<"Empties the panel table ~s">>, panel},
     {Crit, <<"alter_structure">>, "\\balter\\s+table\\s+(?:if\\s+exists\\s+)?(?:only\\s+)?" ?TR "\\s+(?:drop|rename|alter\\s+(?:column\\s+)?\\S+\\s+(?:set\\s+data\\s+)?type)",
      <<"Removes, renames or changes columns of the panel table ~s: the panel may stop working">>, panel},
     {Warn, <<"alter_add">>, "\\balter\\s+table\\s+(?:if\\s+exists\\s+)?(?:only\\s+)?" ?TR "\\s+add\\b", <<"Adds a column or a rule to the panel table ~s">>, panel},
     {Crit, <<"delete_all">>, "\\bdelete\\s+from\\s+(?:only\\s+)?" ?TR, <<"Deletes every row of the panel table ~s">>, all_rows},
     {Crit, <<"update_all">>, "\\bupdate\\s+(?:only\\s+)?" ?TR "(?:\\s+(?:as\\s+)?[a-z_]+)?\\s+set\\b", <<"Changes every row of the panel table ~s">>, all_rows},
     {Warn, <<"insert">>, "\\binsert\\s+into\\s+" ?TR, <<"Adds rows to the panel table ~s">>, panel},
     {Warn, <<"trigger">>, "\\bcreate\\s+(?:or\\s+replace\\s+)?(?:constraint\\s+)?trigger\\b.*?\\bon\\s+" ?TR, <<"Runs its own code at each change of the panel table ~s">>, panel},
     {Warn, <<"settings_read">>, "\\b(?:from|join)\\s+" ?TR, <<"Reads the panel settings, where your API keys and tokens are">>, {named, [<<"settings">>]}},
     {Crit, <<"drop_database">>, "\\bdrop\\s+(?:schema\\s+(?:if\\s+exists\\s+)?\"?public\"?|database|owned)\\b", <<"Deletes the whole database or its main schema">>, none},
     {Crit, <<"copy_program">>, "\\bcopy\\b.*\\b(?:to|from)\\s+program\\b", <<"Runs a command on the server through the database (COPY PROGRAM)">>, none},
     {Crit, <<"roles">>, "\\b(?:create|alter|drop)\\s+(?:role|user)\\b", <<"Creates or changes database accounts">>, none},
     {Crit, <<"server_files">>, "\\b(?:pg_read_file|pg_read_binary_file|pg_ls_dir|pg_stat_file|lo_import|lo_export|dblink\\w*|pg_execute_server_program)\\b",
      <<"Reads or writes server files, or reaches another database, through the database">>, none},
     {Crit, <<"unsafe_language">>, "\\blanguage\\s+'?(?:plpython3?u|plperlu|pltclu|c)'?(?:\\s|;|$)", <<"Database function in a language that can run anything on the server">>, none},
     {Crit, <<"drop_extension">>, "\\bdrop\\s+extension\\b", <<"Removes a database extension the panel may need">>, none},
     {Warn, <<"grant">>, "\\bgrant\\s+\\w+.*\\bto\\b", <<"Gives database rights to another account">>, none},
     {Warn, <<"security_definer">>, "\\bsecurity\\s+definer\\b", <<"Database function that runs with the rights of its owner">>, none},
     {Warn, <<"create_extension">>, "\\bcreate\\s+extension\\b", <<"Adds a database extension">>, none},
     {Warn, <<"password_hash">>, "\\bpassword_hash\\b", <<"Reads the password hashes of the admins and resellers">>, none},
     {Warn, <<"drm_keys">>, "\\bdrm_keys\\b", <<"Reads the DRM keys of the channels">>, none}].

code_rules() ->
    Crit = <<"critical">>, Warn = <<"warning">>,
    [{Crit, <<"download_run">>, "\\b(?:curl|wget)\\b[^|\\n]*\\|\\s*(?:sudo\\s+)?(?:ba|z|da|k)?sh\\b", <<"Downloads a script from the internet and runs it">>},
     {Crit, <<"download_run">>, "\\b(?:exec|eval)\\s*\\(\\s*(?:await\\s+)?(?:urllib|requests|urlopen|fetch|https?\\b)", <<"Downloads code from the internet and runs it">>},
     {Crit, <<"remote_shell">>, "/dev/tcp/|\\bnc(?:at)?\\s+(?:-\\w*e\\b|.*\\s-e\\s)|\\bbash\\s+-i\\s*>&|\\bpty\\.spawn\\b|\\bmkfifo\\b|\\bsocat\\b.*\\bexec",
      <<"Opens a remote shell: someone outside could control the server">>},
     {Crit, <<"ssh_keys">>, "authorized_keys|\\.ssh/", <<"Touches SSH keys (access to the server)">>},
     {Crit, <<"system_files">>, "/etc/(?:passwd|shadow|sudoers|crontab|cron\\.|systemd/|rc\\.local|ld\\.so|profile)", <<"Touches system files (accounts, startup, scheduled tasks)">>},
     {Crit, <<"system_change">>, "\\b(?:crontab\\s+-|systemctl\\s+(?:enable|disable|stop|mask|daemon-reload)|useradd|usermod|userdel|chpasswd|iptables|ip6tables|"
                                  "nft\\s+(?:add|flush|delete)|ufw\\s+(?:allow|deny|disable)|chattr\\s|setenforce|insmod|modprobe)\\b",
      <<"Changes the system (scheduled tasks, services, users, firewall)">>},
     {Crit, <<"delete_system">>, "\\brm\\s+-[a-z]*r[a-z]*\\s+(?:--no-preserve-root\\s+)?/(?:\\s|\\*|$|etc|usr|var|opt|home|root|boot|bin|lib)",
      <<"Deletes system folders">>},
     {Crit, <<"panel_secrets">>, "/etc/nexpanel|NP_INTERNAL_KEY|NP_KV_PASS|/var/lib/nexpanel/(?:ssh|backups)",
      <<"Reads private files or keys of the panel (server SSH keys, database copies, internal keys)">>},
     {Crit, <<"miner">>, "\\b(?:xmrig|stratum\\+(?:tcp|ssl)|cryptonight|minerd|coinhive|nicehash)\\b", <<"Contains a crypto-currency miner">>},
     {Warn, <<"system_commands">>, "\\bchild_process\\b|\\bexecSync\\b|\\bspawnSync\\b|\\bos\\.system\\b|\\bsubprocess\\b|\\bos\\.popen\\b|\\bpopen\\s*\\(|Runtime\\.getRuntime|"
                                   "\\bshell_exec\\b|\\bproc_open\\b|\\bpassthru\\b|\\bexec\\.Command\\b|\"os/exec\"", <<"Runs system commands">>},
     {Warn, <<"dynamic_code">>, "\\beval\\s*\\(|\\bnew\\s+Function\\s*\\(|\\bexec\\s*\\(\\s*compile|__import__\\s*\\(|\\bmarshal\\.loads\\b|\\bpickle\\.loads\\b|\\bcreate_function\\b",
      <<"Builds and runs code while running (often used to hide what it does)">>},
     {Warn, <<"decode">>, "\\bb64decode\\b|\\batob\\s*\\(|base64\\s+(?:-d|--decode)|Buffer\\.from\\([^)]*['\"]base64['\"]|\\bbase64_decode\\b|\\bcodecs\\.decode\\b",
      <<"Decodes hidden (encoded) content">>},
     {Warn, <<"outside_files">>, "(?:^|[\"'\\s=(])/(?:root|home|usr/s?bin|var/lib/nexpanel|opt/nexpanel|boot)/", <<"Uses files outside its own folder">>},
     {Warn, <<"listen_all">>, "0\\.0\\.0\\.0|\\bINADDR_ANY\\b|['\"]::['\"]|\\.listen\\(\\s*(?:\\d+|port|PORT)\\s*\\)|ListenAndServe\\(\\s*['\"]:|\\(\\s*\\(\\s*['\"]['\"]\\s*,\\s*(?:\\d+|port|PORT)\\b",
      <<"Listens on every address: the panel turns the module off, its program must listen on 127.0.0.1 only">>},
     {Warn, <<"raw_ip">>, "\\b(?:https?|tcp|udp|wss?)://(?!127\\.|0\\.0\\.0\\.0|10\\.|192\\.168\\.)(?:\\d{1,3}\\.){3}\\d{1,3}\\b", <<"Contacts a server by its raw IP address">>}].

%% ---------------------------------------------------------------- whole file: hidden code

whole_file(sql, _, _) -> [];
whole_file(_, Bin, F) ->
    Obf = case re:run(Bin, "_0x[0-9a-f]{4,}", [global, caseless, {capture, first, index}]) of {match, Ms} -> length(Ms) >= 10; nomatch -> false end,
    Hex = case re:run(Bin, "(?:\\\\x[0-9a-f]{2}){40,}", [caseless, {capture, first, index}]) of {match, [P1]} -> {true, P1}; nomatch -> false end,
    Blob = case re:run(Bin, "(?<![A-Za-z0-9+/]|base64,)[A-Za-z0-9+/]{1500,}={0,2}", [{capture, first, index}]) of {match, [P2]} -> {true, P2}; nomatch -> false end,
    [risk(<<"warning">>, <<"obfuscated">>, <<"Hidden code: written to be unreadable on purpose">>, F, 0, <<>>) || Obf] ++
        [risk(<<"warning">>, <<"hex_blob">>, <<"Long block of encoded characters (hidden content)">>, F, line_of(Bin, P), excerpt(Bin, P)) || {true, P} <- [Hex]] ++
        [risk(<<"warning">>, <<"encoded_blob">>, <<"Large block of encoded data (hidden content)">>, F, line_of(Bin, P), excerpt(Bin, P)) || {true, P} <- [Blob]].

line_of(Bin, {S, _}) -> length(binary:matches(binary:part(Bin, 0, S), <<"\n">>)) + 1.

%% ---------------------------------------------------------------- outside addresses

hosts(sql, _, H) -> H;
hosts(_, Bin, H) ->
    case re:run(Bin, "\\b(?:https?|wss?)://([A-Za-z0-9.-]+\\.[A-Za-z]{2,}|(?:\\d{1,3}\\.){3}\\d{1,3})", [global, {capture, all_but_first, binary}]) of
        {match, L} -> lists:foldl(fun([X], A) -> Hn = string:lowercase(X), case quiet(Hn) of true -> A; false -> A#{Hn => true} end end, H, L);
        nomatch -> H
    end.

quiet(H) ->
    lists:any(fun(Q) -> Qb = list_to_binary(Q), H =:= Qb orelse binary:longest_common_suffix([H, <<".", Qb/binary>>]) =:= byte_size(Qb) + 1 end, ?QUIET_HOSTS)
        orelse re:run(H, "^(?:127\\.|0\\.0\\.0\\.0$|10\\.|192\\.168\\.)") =/= nomatch.

%% ---------------------------------------------------------------- tables of the module

%% its schema mod_ID, and the tables its migrations create
own_tables(Root) ->
    Sqls = [B || F <- filelib:wildcard(filename:join([Root, "migrations", "*.sql"])), {ok, B} <- [file:read_file(F)]],
    Made = lists:usort([N || B <- Sqls,
                             {match, L} <- [re:run(B, "\\bcreate\\s+(?:unlogged\\s+|temp(?:orary)?\\s+)?table\\s+(?:if\\s+not\\s+exists\\s+)?" ?TR,
                                                   [global, caseless, {capture, all_but_first, binary}])],
                             [Raw] <- L, {Sc, N} <- [norm(Raw)], Sc =:= none orelse Sc =:= <<"public">>]),
    Made.

%% comments become spaces (the line numbers stay right)
strip_sql_comments(B) ->
    case re:run(B, "/\\*.*?\\*/|--[^\\n]*", [dotall, global, {capture, first, index}]) of
        {match, Ms} -> blank(B, [P || [P] <- Ms], 0, []);
        nomatch -> B
    end.

blank(B, [{S, L} | T], At, Acc) ->
    Sp = << <<(case C of $\n -> $\n; _ -> $\s end)>> || <<C>> <= binary:part(B, S, L) >>,
    blank(B, T, S + L, [Sp, binary:part(B, At, S - At) | Acc]);
blank(B, [], At, Acc) -> iolist_to_binary(lists:reverse([binary:part(B, At, byte_size(B) - At) | Acc])).

%% ---------------------------------------------------------------- text

excerpt(L, {S, Len}) ->
    From = max(0, S - 60),
    To = min(byte_size(L), S + Len + 100),
    Pre = case From > 0 of true -> <<"…">>; false -> <<>> end,
    Post = case To < byte_size(L) of true -> <<"…">>; false -> <<>> end,
    iolist_to_binary([Pre, string:trim(safe(binary:part(L, From, To - From))), Post]).

%% printable UTF-8 only (JSON)
safe(B) ->
    Good = case unicode:characters_to_binary(B, utf8, utf8) of
               X when is_binary(X) -> X;
               {_, X, _} -> X
           end,
    re:replace(Good, "[\\x00-\\x08\\x0b-\\x1f\\x7f]", "", [global, unicode, {return, binary}]).
