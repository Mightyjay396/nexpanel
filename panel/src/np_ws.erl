-module(np_ws).
%% One WebSocket per streaming engine (the main one and each load balancer): instant kills, bans and settings from the panel;
%% heartbeats, new local connections and bans from the engine; the load balancer's local copy (snapshot, then deltas).
-export([init/2, websocket_init/1, websocket_handle/2, websocket_info/2, terminate/3]).

init(Req, _) ->
    case np_internal:engine_node(Req) of
        undefined -> {ok, cowboy_req:reply(403, #{}, <<"forbidden">>, Req), undefined};
        Node -> {cowboy_websocket, Req, #{node => Node, replica => false, seq => 0, checked => 0},
                 #{compress => true, idle_timeout => 12000, max_frame_size => 16000000}}
    end.

websocket_init(S = #{node := N}) ->
    ok = pg:join(np_links, nodes, self()),
    ok = pg:join(np_links, {node, N}, self()),
    logger:info("engine ~p linked (websocket)", [N]),
    N =/= 1 andalso np_lbwatch:link_up(N),
    erlang:send_after(3000, self(), np_ping),
    {[], S}.

%% the panel pings every 3 s: an engine that stops answering for 12 s (server down, network cut) is unlinked at once
terminate(_, _, #{node := N}) when N =/= 1 ->
    case [P || P <- pg:get_members(np_links, {node, N}), P =/= self()] of
        [] -> np_lbwatch:link_down(N);
        _ -> ok
    end;
terminate(_, _, _) -> ok.

websocket_handle({text, D}, S) ->
    case catch json:decode(D) of
        M when is_map(M) -> msg(maps:get(<<"t">>, M, <<>>), M, S);
        _ -> {[], S}
    end;
websocket_handle(_, S) -> {[], S}.

msg(<<"hello">>, M, S = #{node := N}) ->
    Base = [text(#{t => settings, v => np_sync:settings()}), text(#{t => bans, v => np_lines:bans()}), text(#{t => blocks, v => np_blocks:engine()}),
            text(np_cluster:proxy_msg(N))],
    case maps:get(<<"replica">>, M, false) =:= true andalso np_cluster:role(N) =/= <<"proxy">> of
        true ->
            {F, Seq} = np_sync:catch_up(np_util:int(maps:get(<<"since">>, M, 0), 0), N),
            {Base ++ [{text, B} || B <- F], S#{replica := true, seq := Seq}};
        _ -> {Base, S}
    end;
msg(<<"hb">>, M, S = #{node := N}) ->
    #{<<"kill">> := K} = np_lines:heartbeat(M, N),
    {[text(#{t => kill, ids => K}) || K =/= []], S};
msg(<<"open">>, M, S = #{node := N}) -> np_cluster:role(N) =/= <<"proxy">> andalso np_lines:opened(M, N), {[], S};
msg(<<"left">>, M, S = #{node := N}) -> np_lines:left(M, N), {[], S};
msg(<<"resync">>, _, S = #{replica := true, node := N}) ->
    logger:warning("engine ~p: local copy differs from the panel, sending a full copy", [N]),
    {F, Seq} = np_sync:catch_up(0, N),
    {[{text, B} || B <- F], S#{seq := Seq, checked := 0}};
msg(<<"ban">>, M, S) -> np_lines:remote_ban(maps:get(<<"ip">>, M, <<>>)), {[], S};
msg(_, _, S) -> {[], S}.

websocket_info({np_sync, Prev, Cur, Has}, S = #{replica := true, seq := Seq, node := N}) when Cur > Seq ->
    case Has orelse Seq < Prev of
        true -> {F, Seq2} = np_sync:catch_up(Seq, N), {[{text, B} || B <- F], verify(S#{seq := Seq2})};
        false -> {[], verify(S#{seq := Cur})}
    end;
websocket_info(np_ping, S) -> erlang:send_after(3000, self(), np_ping), {[ping], S};
websocket_info({push, M}, S) -> {[text(M)], S};
websocket_info({frames, F}, S) when is_list(F) -> {[{text, B} || B <- F], S};
websocket_info(_, S) -> {[], S}.

text(M) -> {text, np_util:enc(M)}.

%% every 5 minutes, once caught up: fingerprint check (self() ! so the frames go out after the delta)
verify(S = #{checked := T, seq := Seq, node := N}) ->
    Now = erlang:system_time(second),
    case Now - T >= 300 of
        true -> self() ! {frames, catch np_sync:check(Seq, N)}, S#{checked := Now};
        false -> S
    end.
