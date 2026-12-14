-module(np_epg).
-behaviour(gen_server).
-export([start_link/0, import/1, import_all/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

%% XMLTV guides are loaded one after another like XC_VM (queue): a manual reload goes first, "update all" queues every
%% guide and turns the daily update on for each one that loads fine. A failed download keeps the previous guide.

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

import(Id) -> gen_server:cast(?MODULE, {first, Id}).

import_all() -> gen_server:call(?MODULE, import_all, 30000).

init([]) ->
    erlang:send_after(60000, self(), tick),
    self() ! resume,
    {ok, #{running => none, queue => []}}.

handle_call(import_all, _, S) ->
    Ids = [Id || #{<<"id">> := Id} <- np_db:rows("SELECT id FROM epg_sources ORDER BY id", [])],
    S1 = enqueue(Ids, true, S),
    {reply, length(maps:get(queue, S1)) - length(maps:get(queue, S)), next(S1)};
handle_call(_, _, S) -> {reply, ok, S}.

handle_cast({first, Id}, S = #{queue := Q}) ->
    En = case lists:keyfind(Id, 1, Q) of {_, E} -> E; false -> false end,
    S1 = enqueue([Id], En, S#{queue := []}),
    {noreply, next(S1#{queue := maps:get(queue, S1) ++ [X || X = {I, _} <- Q, I =/= Id]})}.

handle_info(resume, S) ->
    %% imports cut by a restart start again
    Left = [Id || #{<<"id">> := Id} <- np_db:rows("SELECT id FROM epg_sources WHERE last_status IN ('queued', 'importing') ORDER BY id", [])],
    {noreply, next(enqueue(Left, true, S))};
handle_info(tick, S) ->
    erlang:send_after(600000, self(), tick),
    Hour = np_util:int(np_db:setting(<<"epg_update_hour">>), 4),
    cleanup(),
    Tz = case np_db:setting(<<"timezone">>) of T when is_binary(T), T =/= <<>> -> T; _ -> <<"UTC">> end,
    Due = np_db:rows("SELECT id FROM epg_sources WHERE enabled AND extract(hour FROM now() AT TIME ZONE $1)::int = $2 "
                     "AND (last_import IS NULL OR last_import < now() - interval '20 hours') ORDER BY id", [Tz, Hour]),
    {noreply, next(enqueue([Id || #{<<"id">> := Id} <- Due], false, S))};
handle_info({'DOWN', _, process, Pid, Why}, S = #{running := {Id, Pid}}) ->
    np_cache:bump(),
    Why =/= normal andalso begin
        logger:error("epg import crashed: ~p", [Why]),
        np_db:q("UPDATE epg_sources SET last_status = 'Failed: import crashed (previous guide kept)' WHERE id = $1 AND last_status = 'importing'", [Id])
    end,
    {noreply, next(S#{running := none})};
handle_info(_, S) -> {noreply, S}.

%% add guides not already waiting or loading (marked "queued" in the list)
enqueue(Ids, En, S = #{running := Run, queue := Q}) ->
    Busy = [I || {I, _} <- Q] ++ case Run of {I, _} -> [I]; none -> [] end,
    New = lists:reverse(lists:foldl(fun(I, A) -> case lists:member(I, Busy) orelse lists:member(I, A) of true -> A; false -> [I | A] end end, [], Ids)),
    New =/= [] andalso np_db:q("UPDATE epg_sources SET last_status = 'queued' WHERE id = ANY($1::bigint[])", [New]),
    S#{queue := Q ++ [{I, En} || I <- New]}.

next(S = #{running := none, queue := [{Id, En} | Q]}) ->
    {Pid, _} = spawn_monitor(fun() -> run(Id, En) end),
    S#{running := {Id, Pid}, queue := Q};
next(S) -> S.

run(Id, En) ->
    case np_db:row("SELECT url, offset_min FROM epg_sources WHERE id = $1", [Id]) of
        undefined -> ok;
        #{<<"url">> := Url, <<"offset_min">> := Off} -> run(Id, Url, Off, En)
    end.

run(Id, Url, Off, En) ->
    Tmp = "/tmp/np_epg_" ++ integer_to_list(Id),
    np_db:q("UPDATE epg_sources SET last_status = 'importing' WHERE id = $1", [Id]),
    Result = try
        ok = fetch(unicode:characters_to_list(Url), Tmp, 5),
        {ok, Raw} = file:read_file(Tmp),
        Xml = case Raw of <<31, 139, _/binary>> -> zlib:gunzip(Raw); _ -> Raw end,
        binary:match(Xml, <<"<tv">>) =/= nomatch orelse throw(not_xmltv),
        ok = file:write_file(Tmp ++ ".xml", Xml),
        file:delete(Tmp),
        Now = np_util:now(),
        %% programmes already over stay (catch-up, kept "days to keep"), the rest is replaced
        np_db:q("DELETE FROM epg_programmes WHERE source_id = $1 AND stop_at > to_timestamp($2)", [Id, Now - 86400]),
        St0 = #{id => Id, off => Off, lo => Now - 86400, hi => Now + 8 * 86400, f => undefined, txt => [], ch => #{}, pr => #{},
                chans => [], progs => [], n => 0},
        {ok, St, _} = xmerl_sax_parser:file(Tmp ++ ".xml", [{event_fun, fun ev/3}, {event_state, St0}]),
        file:delete(Tmp ++ ".xml"),
        flush(St),
        Chans = maps:get(chans, St),
        lists:foreach(fun(Batch) ->
            {Ids, Names, Icons} = lists:unzip3(Batch),
            np_db:q("INSERT INTO epg_channels(source_id, channel_id, display_name, icon) SELECT $1, * FROM unnest($2::text[], $3::text[], $4::text[]) "
                    "ON CONFLICT (source_id, channel_id) DO UPDATE SET display_name = EXCLUDED.display_name, icon = EXCLUDED.icon", [Id, Ids, Names, Icons])
        end, chunks(lists:ukeysort(1, Chans), 2000)),
        N = maps:get(n, St) + length(maps:get(progs, St)),
        {ok, <<"OK: ", (integer_to_binary(length(Chans)))/binary, " channels, ", (integer_to_binary(N))/binary, " programmes">>}
    catch C:E ->
        file:delete(Tmp), file:delete(Tmp ++ ".xml"),
        logger:error("epg ~p failed ~p:~p", [Id, C, E]),
        {error, iolist_to_binary(["Failed: ", case E of not_xmltv -> "not an XMLTV file"; {refused, W} -> W; {http, C2} -> ["HTTP ", integer_to_list(C2)]; _ -> io_lib:format("~0p", [E]) end, " (previous guide kept)"])}
    end,
    case Result of
        {ok, Msg} ->
            np_db:q("UPDATE epg_sources SET last_import = now(), last_status = $2, enabled = enabled OR $3, "
                    "programme_count = (SELECT count(*) FROM epg_programmes WHERE source_id = $1) WHERE id = $1", [Id, Msg, En]),
            catch np_epgmatch:match_source(Id);
        {error, Msg2} -> np_db:q("UPDATE epg_sources SET last_status = $2 WHERE id = $1", [Id, binary:part(Msg2, 0, min(300, byte_size(Msg2)))])
    end.

%% a guide made by a module: module://ID/path (its program on this server, nothing else local)
fetch("module://" ++ Rest, Tmp, _) ->
    {Mod, Path} = case string:split(Rest, "/") of [M, P] -> {M, "/" ++ P}; [M] -> {M, "/"} end,
    case np_modules:viewer_source(unicode:characters_to_binary(Mod), unicode:characters_to_binary(Path)) of
        {ok, U, Key} ->
            case httpc:request(get, {binary_to_list(U), [{"x-np-module-secret", binary_to_list(Key)}, {"x-np-for", "epg"}]}, [{timeout, 900000}, {autoredirect, false}], [{stream, Tmp}]) of
                {ok, saved_to_file} -> ok;
                {ok, {{_, C, _}, _, _}} -> throw({http, C});
                {error, E} -> throw(E)
            end;
        error -> throw({refused, <<"the module is not running">>})
    end;
%% redirects followed one by one, every address checked (never a private service of this server)
fetch(Url, Tmp, Hops) ->
    case np_util:safe_url(Url) of
        ok -> ok;
        {error, Why} -> throw({refused, Why})
    end,
    case httpc:request(get, {Url, [{"user-agent", "NexPanel/1.0"}]}, [{timeout, 900000}, {autoredirect, false}], [{stream, Tmp}]) of
        {ok, saved_to_file} -> ok;
        {ok, {{_, C, _}, H, _}} when C >= 301, C =< 308, Hops > 0 ->
            case proplists:get_value("location", H) of
                undefined -> throw({http, C});
                Loc -> fetch(uri_string:resolve(Loc, Url), Tmp, Hops - 1)
            end;
        {ok, {{_, C, _}, _, _}} -> throw({http, C});
        {error, E} -> throw(E)
    end.

chunks([], _) -> [];
chunks(L, N) when length(L) =< N -> [L];
chunks(L, N) -> {A, B} = lists:split(N, L), [A | chunks(B, N)].

attr(Name, Attrs) ->
    case lists:keyfind(Name, 3, Attrs) of {_, _, _, V} -> unicode:characters_to_binary(V); false -> <<>> end.

ev({startElement, _, "channel", _, A}, _, S) -> S#{ch := #{id => attr("id", A), name => <<>>, icon => <<>>}};
ev({startElement, _, "programme", _, A}, _, S) ->
    S#{pr := #{c => attr("channel", A), s => attr("start", A), e => attr("stop", A), t => <<>>, d => <<>>, l => <<>>}};
ev({startElement, _, "icon", _, A}, _, S = #{ch := Ch}) when map_size(Ch) > 0 -> S#{ch := Ch#{icon := attr("src", A)}};
ev({startElement, _, F, _, A}, _, S) when F =:= "display-name"; F =:= "title"; F =:= "desc" ->
    S#{f := F, txt := [], lang => attr("lang", A)};
ev({characters, C}, _, S = #{f := F}) when F =/= undefined -> S#{txt := [C | maps:get(txt, S)]};
ev({endElement, _, F, _}, _, S = #{f := F}) when F =/= undefined ->
    T = unicode:characters_to_binary(lists:reverse(maps:get(txt, S))),
    S1 = S#{f := undefined, txt := []},
    case F of
        "display-name" -> Ch = maps:get(ch, S), case Ch of #{name := <<>>} -> S1#{ch := Ch#{name := T}}; _ -> S1 end;
        "title" -> Pr = maps:get(pr, S), case Pr of #{t := <<>>} -> S1#{pr := Pr#{t := T, l := maps:get(lang, S, <<>>)}}; _ -> S1 end;
        "desc" -> Pr = maps:get(pr, S), case Pr of #{d := <<>>} -> S1#{pr := Pr#{d := T}}; _ -> S1 end
    end;
ev({endElement, _, "channel", _}, _, S = #{ch := #{id := Id, name := N, icon := I}}) ->
    S#{ch := #{}, chans := [{Id, N, I} | maps:get(chans, S)]};
ev({endElement, _, "programme", _}, _, S = #{pr := Pr = #{s := Sb, e := Eb}}) ->
    S1 = S#{pr := #{}},
    case {epoch(Sb), epoch(Eb)} of
        {St, En} when is_integer(St), is_integer(En) ->
            O = maps:get(off, S) * 60,
            case En + O > maps:get(lo, S) andalso St + O < maps:get(hi, S) of
                true ->
                    Progs = [Pr#{s := ts(Sb), e := ts(Eb)} | maps:get(progs, S)],
                    case length(Progs) >= 2000 of
                        true -> flush(S1#{progs := Progs}), S1#{progs := [], n := maps:get(n, S) + length(Progs)};
                        false -> S1#{progs := Progs}
                    end;
                false -> S1
            end;
        _ -> S1
    end;
ev(_, _, S) -> S.

flush(#{progs := []}) -> ok;
flush(#{id := Id, off := Off, progs := Progs}) ->
    Col = fun(K) -> [maps:get(K, P) || P <- Progs] end,
    np_db:q("INSERT INTO epg_programmes(source_id, channel_id, start_at, stop_at, title, descr, lang) "
            "SELECT $1, c, s + make_interval(mins => $8), e + make_interval(mins => $8), t, d, l "
            "FROM unnest($2::text[], $3::text[]::timestamptz[], $4::text[]::timestamptz[], $5::text[], $6::text[], $7::text[]) AS x(c, s, e, t, d, l)",
            [Id, Col(c), Col(s), Col(e), Col(t), Col(d), Col(l), Off]).

%% XMLTV "20250101120000 +0100" -> "2025-01-01 12:00:00 +0100"
ts(<<Y:4/binary, Mo:2/binary, D:2/binary, H:2/binary, Mi:2/binary, Se:2/binary, Rest/binary>>) ->
    Tz = case string:trim(Rest) of <<>> -> <<"+0000">>; T -> T end,
    <<Y/binary, "-", Mo/binary, "-", D/binary, " ", H/binary, ":", Mi/binary, ":", Se/binary, " ", Tz/binary>>;
ts(B) -> B.

epoch(<<Y:4/binary, Mo:2/binary, D:2/binary, H:2/binary, Mi:2/binary, Se:2/binary, Rest/binary>>) ->
    try
        G = calendar:datetime_to_gregorian_seconds({{binary_to_integer(Y), binary_to_integer(Mo), binary_to_integer(D)},
                                                    {binary_to_integer(H), binary_to_integer(Mi), binary_to_integer(Se)}}) - 62167219200,
        Off = case string:trim(Rest) of
                  <<Sign, OH:2/binary, OM:2/binary>> ->
                      V = binary_to_integer(OH) * 3600 + binary_to_integer(OM) * 60,
                      case Sign of $- -> -V; _ -> V end;
                  _ -> 0
              end,
        G - Off
    catch _:_ -> undefined
    end;
epoch(_) -> undefined.

%% log retention (Settings > Logs), at most once every 12 h
cleanup() ->
    Now = erlang:system_time(second),
    case np_cache:lget(log_cleanup) of
        T when is_integer(T), T + 43200 > Now -> ok;
        _ ->
            np_cache:lput(log_cleanup, Now),
            D = fun(K, Def) -> max(1, np_util:si(K, Def)) end,
            np_db:q("DELETE FROM activity_log WHERE created_at < now() - make_interval(days => $1)", [D(<<"keep_activity_days">>, 90)]),
            np_db:q("DELETE FROM stream_log WHERE created_at < now() - make_interval(days => $1)", [D(<<"keep_stream_logs_days">>, 30)]),
            np_db:q("DELETE FROM security_events WHERE last_at < now() - make_interval(days => $1)", [D(<<"keep_security_days">>, 30)]),
            np_db:q("DELETE FROM connection_log WHERE ended_at < now() - make_interval(days => $1)", [D(<<"keep_connections_days">>, 30)]),
            %% 0: client logs off, none kept
            np_db:q("DELETE FROM client_logs WHERE last_at < now() - make_interval(days => $1)", [max(0, np_util:si(<<"keep_client_logs_days">>, 30))]),
            %% Logs > Panel errors: 14 days
            np_db:q("DELETE FROM panel_log WHERE created_at < now() - interval '14 days'", []),
            np_db:q("DELETE FROM epg_programmes p USING epg_sources s WHERE s.id = p.source_id AND s.days_keep > 0 "
                    "AND p.stop_at < now() - make_interval(days => s.days_keep)", []),
            ok
    end.
