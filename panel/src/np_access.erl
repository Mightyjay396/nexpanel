-module(np_access).
-export([enforced/0, find/1, mag/2, login_ok/3, session_ok/2, invalidate/0, reserved/1, validate/1]).

%% access codes (like XC_VM): once an admin or reseller code exists, the panel only opens at http://host:port/<code>/;
%% a "mag" code is the MAG / Ministra portal at http://host:port/<code>/ (it never opens the panel)
-define(RESERVED, [<<"api">>, <<"internal">>, <<"assets">>, <<"live">>, <<"movie">>, <<"series">>, <<"timeshift">>, <<"streaming">>,
                   <<"hls">>, <<"hlsd">>, <<"tsarc">>, <<"relay">>, <<"favicon">>, <<"play">>, <<"vod">>, <<"server">>, <<"images">>,
                   <<"modules">>, <<"enigma2">>, <<"xplugin">>, <<"subtitle">>, <<"nexvideo">>, <<"nexstatus">>]).
-define(KINDS, [<<"admin">>, <<"reseller">>, <<"mag">>]).

codes() ->
    case np_cache:lget(access_codes) of
        undefined -> np_cache:lput(access_codes, np_db:rows("SELECT id, code, kind, group_ids, whitelist FROM access_codes WHERE enabled", []));
        L -> L
    end.

invalidate() -> np_cache:ldel(access_codes).

panel_codes() -> [C || C = #{<<"kind">> := K} <- codes(), K =/= <<"mag">>].

enforced() -> panel_codes() =/= [].

find(Code) when is_binary(Code) ->
    case [C || C = #{<<"code">> := X} <- panel_codes(), X =:= Code] of [C] -> C; _ -> undefined end;
find(_) -> undefined.

%% a MAG portal code: {ok, allowed from this IP} | no
mag(Code, Req) ->
    case [C || C = #{<<"code">> := X, <<"kind">> := <<"mag">>} <- codes(), X =:= Code] of
        [C] -> {ok, ip_ok(C, Req)};
        _ -> no
    end.

reserved(Code) -> lists:member(string:lowercase(Code), ?RESERVED).

validate(B = #{<<"code">> := C}) when is_binary(C) ->
    case {re:run(C, "^[A-Za-z0-9]{4,32}$") =/= nomatch, reserved(C)} of
        {false, _} -> {error, <<"The code must be 4 to 32 letters or digits">>};
        {_, true} -> {error, <<"This word is used by the panel, choose another code">>};
        _ -> validate(maps:remove(<<"code">>, B))
    end;
validate(#{<<"kind">> := K}) ->
    case lists:member(K, ?KINDS) of true -> ok; false -> {error, <<"Unknown access code type">>} end;
validate(_) -> ok.

%% may this user sign in through this code (kind, groups, IP whitelist)?
login_ok(undefined, _User, _Req) -> not enforced();
login_ok(C, User, Req) ->
    Kind = maps:get(<<"role">>, User),
    G = maps:get(<<"group_id">>, User, null),
    maps:get(<<"kind">>, C) =:= Kind
        andalso (maps:get(<<"group_ids">>, C) =:= [] orelse lists:member(G, maps:get(<<"group_ids">>, C)))
        andalso ip_ok(C, Req).

%% a session opened through a code stays valid only while the code exists and the IP is allowed
session_ok(null, _Req) -> true;
session_ok(Id, Req) ->
    case [C || C = #{<<"id">> := X} <- codes(), X =:= Id] of
        [C] -> ip_ok(C, Req);
        _ -> false
    end.

ip_ok(C, Req) ->
    case maps:get(<<"whitelist">>, C) of
        <<>> -> true;
        W -> np_util:ip_in(np_util:ip(Req), W)
    end.
