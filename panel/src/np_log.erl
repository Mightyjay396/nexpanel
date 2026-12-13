-module(np_log).
-export([act/6, stream/3, stream/4]).

act(User, Ip, Action, Type, Id, Details) ->
    {Uid, Name, Role} = case User of
                            #{<<"id">> := I, <<"username">> := N, <<"role">> := R} -> {I, N, R};
                            _ -> {null, <<"system">>, <<"system">>}
                        end,
    np_db:q("INSERT INTO activity_log(actor_id, actor_name, role, action, target_type, target_id, details, ip) "
            "VALUES ($1,$2,$3,$4,$5,$6,$7::jsonb,$8)",
            [Uid, Name, Role, Action, Type, Id, np_util:enc(secretless(Details)), Ip]),
    np_modules:event(<<"activity">>, #{<<"user">> => Name, <<"role">> => Role, <<"action">> => Action, <<"type">> => Type, <<"id">> => Id, <<"details">> => secretless(Details)}).

%% secrets never reach the activity log
secretless(D) when is_map(D) -> maps:without([<<"drm_keys">>, <<"password">>, <<"ssh_password">>], D);
secretless(D) -> D.

stream(Id, Level, Msg) -> stream(Id, Level, Msg, 1).
stream(Id, Level, Msg, Node) ->
    np_alerts:stream_event(Id, Level, Msg, Node),
    K = event_kind(Msg),
    R = np_db:q("INSERT INTO stream_log(stream_id, level, message, node_id, kind) VALUES ($1,$2,$3,$4,$5)", [Id, Level, Msg, Node, K]),
    np_modules:event(<<"stream">>, #{<<"stream_id">> => Id, <<"level">> => Level, <<"message">> => Msg, <<"server">> => Node, <<"kind">> => K}),
    R.

%% what the engine reported (Live streams > Restarts): the source dropped or stalled and it reconnects (every
%% reconnect ends with ", reconnecting": dropped after a while, stalled on a channel with backups or a DASH channel
%% without one; the uptime starts again), a connection attempt failed, it moved to another source
event_kind(Msg) when is_binary(Msg) ->
    case {binary:longest_common_suffix([Msg, <<", reconnecting">>]) =:= 14, binary:match(Msg, <<" failed: ">>), binary:match(Msg, <<"switching to ">>)} of
        {true, _, _} -> <<"restart">>;
        {_, {_, _}, _} -> <<"fail">>;
        {_, _, {_, _}} -> <<"switch">>;
        _ -> <<>>
    end;
event_kind(_) -> <<>>.
