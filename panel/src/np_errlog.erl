-module(np_errlog).
%% Logs > Panel errors (GitHub #19): the panel's own warnings and errors (logger) also go to panel_log, so an admin sees
%% them in the panel, not only in journalctl. At most 20 a second, written by a separate process (a database problem
%% never blocks or loops the logger; 200 a minute), passwords and keys masked, nothing from the protected core.
-export([install/0, log/2, adding_handler/1, mask/1]).

-define(RATE, 20).
-define(MINUTE, 200).

install() ->
    _ = logger:remove_handler(?MODULE),
    logger:add_handler(?MODULE, ?MODULE, #{level => warning}).

adding_handler(Config) -> {ok, Config}.

log(#{level := Level, msg := Msg, meta := Meta}, _Config) ->
    try
        Text = text(Msg),
        case get(?MODULE) =:= true orelse skip(Meta, Text) orelse not allow() of
            true -> ok;
            false ->
                Where = case Meta of #{mfa := {M, F, A}} -> iolist_to_binary(io_lib:format("~s:~s/~b", [M, F, A])); _ -> <<>> end,
                spawn(fun() ->
                    put(?MODULE, true),
                    catch np_db:q("INSERT INTO panel_log(level, source, message) VALUES ($1, $2, $3)", [atom_to_binary(Level), Where, mask(Text)])
                end),
                ok
        end
    catch _:_ -> ok
    end;
log(_, _) -> ok.

%% the protected core stays out of the database; so do the database driver's own errors (they cannot be written anyway)
skip(Meta, Text) ->
    Mod = case Meta of #{mfa := {M, _, _}} -> atom_to_binary(M); _ -> <<>> end,
    lists:any(fun(P) -> binary:match(Mod, P) =:= {0, byte_size(P)} end, [<<"np_core">>, <<"epgsql">>])
        orelse binary:match(Text, <<"np_core">>) =/= nomatch.

%% ?RATE a second and ?MINUTE a minute at most (a crash loop must not fill the database); approximate, one key
allow() ->
    S = erlang:system_time(second),
    Mi = S div 60,
    {N, M} = case np_cache:lget(np_errlog_rate) of
                 {S, C, Mi, D} -> {C + 1, D + 1};
                 {_, _, Mi, D} -> {1, D + 1};
                 _ -> {1, 1}
             end,
    np_cache:lput(np_errlog_rate, {S, N, Mi, M}),
    N =< ?RATE andalso M =< ?MINUTE.

text({string, S}) -> cut(unicode:characters_to_binary(S));
text({report, R}) -> cut(iolist_to_binary(io_lib:format("~0p", [R])));
text({F, A}) -> cut(try iolist_to_binary(io_lib:format(F, A)) catch _:_ -> iolist_to_binary(io_lib:format("~0p", [{F, A}])) end);
text(X) -> cut(iolist_to_binary(io_lib:format("~0p", [X]))).

cut(B) when byte_size(B) > 4000 -> <<(binary:part(B, 0, 4000))/binary, "…"/utf8>>;
cut(B) -> B.

%% a password, key or token in a report or a message (password => <<"x">>, "password":"x", pass=x, Authorization: Basic x,
%% NP_..._KEY=x) and any long random-looking string become ***
mask(B) ->
    Rules = [{"(?i)((?:pass(?:word|wd)?|secret|token|api_?key|internal_key|key|authorization|cookie|pw)[\"']?\\s*(?:=>|=|:|,)\\s*)"
              "(<<\"[^\"]*\">>|\"[^\"]*\"|'[^']*'|(?:basic|bearer)\\s+\\S+|[^\\s,}\\]&\"']+)", "\\1***"},
             {"(?i)\\b(basic|bearer)\\s+[A-Za-z0-9+/=._-]{8,}", "\\1 ***"},
             {"[A-Za-z0-9+_-]{32,}={0,2}", "***"}],
    lists:foldl(fun({Re, To}, Acc) -> re:replace(Acc, Re, To, [global, unicode, {return, binary}]) end, B, Rules).
