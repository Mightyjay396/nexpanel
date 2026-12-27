-module(np_fluss).
-export([api/2, live_url/2]).

%% A Flussonic Media Server as a provider: its streams read with its API (v3, else the older /flussonic/api/media) and
%% answered like an Xtream provider, so Providers > Import, channel sync and checks work the same.
%% Category: the stream's "category" label, else the provider's name. Flussonic has no VOD here: no movies / series.

api(P, Params) ->
    case proplists:get_value(<<"action">>, Params) of
        undefined -> user_info(P);
        <<"get_live_categories">> -> [#{<<"category_id">> => C, <<"category_name">> => C} || C <- lists:usort([cat(P, S) || S <- streams(P)])];
        <<"get_live_streams">> ->
            Cat = proplists:get_value(<<"category_id">>, Params),
            [#{<<"stream_id">> => N, <<"name">> => title(S), <<"category_id">> => cat(P, S), <<"stream_icon">> => <<>>, <<"epg_channel_id">> => <<>>,
               <<"alive">> => alive(S), <<"clients">> => clients(S)}
             || S = #{<<"name">> := N} <- streams(P), Cat =:= undefined orelse Cat =:= cat(P, S)];
        _ -> []
    end.

user_info(P) ->
    Ss = streams(P),
    Up = length([S || S <- Ss, alive(S)]),
    #{<<"user_info">> => #{<<"auth">> => 1, <<"status">> => iolist_to_binary([<<"Flussonic · "/utf8>>, integer_to_list(Up), "/", integer_to_list(length(Ss)), " streams online"]),
                           <<"active_cons">> => lists:sum([clients(S) || S <- Ss]), <<"max_connections">> => 0, <<"exp_date">> => null}}.

%% a channel plays the Flussonic stream itself: HLS or MPEG-TS (the provider's output)
live_url(P, Name) ->
    Base = string:trim(maps:get(<<"url">>, P), trailing, "/"),
    case maps:get(<<"output">>, P) of
        <<"m3u8">> -> <<Base/binary, "/", Name/binary, "/index.m3u8">>;
        _ -> <<Base/binary, "/", Name/binary, "/mpegts">>
    end.

streams(P) ->
    case get({np_fluss, maps:get(<<"id">>, P, 0)}) of
        undefined -> L = fetch(P), put({np_fluss, maps:get(<<"id">>, P, 0)}, L), L;
        L -> L
    end.

fetch(P) ->
    case page(P, "/streamer/api/v3/streams?limit=1000", []) of
        {ok, L} -> L;
        {error, 404} ->
            case get_json(P, "/flussonic/api/media") of
                {ok, L} when is_list(L) -> [V#{<<"name">> => maps:get(<<"name">>, V, <<>>)} || #{<<"entry">> := <<"stream">>, <<"value">> := V} <- L];
                {error, E} -> throw(msg(E))
            end;
        {error, E} -> throw(msg(E))
    end.

page(P, Path, Acc) ->
    case get_json(P, Path) of
        {ok, #{<<"streams">> := Ss} = M} ->
            case maps:get(<<"next">>, M, null) of
                N when is_binary(N), N =/= <<>>, Ss =/= [] -> page(P, ["/streamer/api/v3/streams?limit=1000&cursor=", uri_string:quote(N)], Acc ++ Ss);
                _ -> {ok, Acc ++ Ss}
            end;
        {ok, _} -> {error, other};
        E -> E
    end.

get_json(P, Path) ->
    Url = binary_to_list(iolist_to_binary([string:trim(maps:get(<<"url">>, P), trailing, "/"), Path])),
    Auth = base64:encode(iolist_to_binary([maps:get(<<"username">>, P), ":", maps:get(<<"password">>, P)])),
    case catch httpc:request(get, {Url, [{"authorization", "Basic " ++ binary_to_list(Auth)}, {"accept", "application/json"}]},
                             [{timeout, 30000}, {connect_timeout, 8000}, {autoredirect, false}, {ssl, [{verify, verify_none}]}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, B}} -> case catch json:decode(B) of {'EXIT', _} -> {error, other}; J -> {ok, J} end;
        {ok, {{_, C, _}, _, _}} -> {error, C};
        _ -> {error, down}
    end.

msg(C) when C =:= 401; C =:= 403 -> <<"Flussonic refused the login (its API user and password)">>;
msg(down) -> <<"Flussonic unreachable: check its address and port">>;
msg(other) -> <<"Flussonic answered something else">>;
msg(C) -> iolist_to_binary(["Flussonic answered ", integer_to_list(C)]).

title(S = #{<<"name">> := N}) ->
    case maps:get(<<"title">>, S, null) of T when is_binary(T), T =/= <<>> -> T; _ -> N end.
cat(P, S) ->
    case maps:get(<<"labels">>, S, #{}) of
        #{<<"category">> := C} when is_binary(C), C =/= <<>> -> C;
        _ -> maps:get(<<"name">>, P, <<"Flussonic">>)
    end.
alive(S) -> case maps:get(<<"stats">>, S, #{}) of #{<<"alive">> := true} -> true; #{<<"status">> := <<"running">>} -> true; _ -> maps:get(<<"alive">>, S, false) =:= true end.
clients(S) -> case maps:get(<<"stats">>, S, #{}) of #{<<"online_clients">> := N} when is_integer(N) -> N; _ -> 0 end.
