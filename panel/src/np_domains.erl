-module(np_domains).
-export([parse/1, host/1, base/3, default/0, lookup/1, changed/0, list/1, links/1, server_list/2, save/4, recheck/2, check/1,
         make_first/1, lb_urls/2, probe/1, cert/4]).

%% Servers > Edit server > Domains, like XC VM's "Domains & IPs": an ordered list per server (main and load balancers) of
%% the addresses viewers use, pointed to it, behind Cloudflare or behind a reverse proxy. Main server: the first one goes
%% in playlists and apps; a request that comes in on another listed domain (or on a reseller's domain) keeps that domain
%% in the links it gets back. Load balancer: the first one is the address its viewers are sent to. A domain is written
%% "tv.example.com" (the server's ports) or as a full address ("https://tv.example.com", "http://tv.example.com:8080")
%% when a proxy in front uses other ports.

-define(BAD, <<"enter a domain or IP, e.g. tv.example.com, https://tv.example.com or http://tv.example.com:8080">>).
-define(ROLES, <<"Domains are set on the main server and the load balancers">>).

parse(A0) when is_binary(A0) ->
    A = string:lowercase(string:trim(string:trim(A0), trailing, "/")),
    case re:run(A, "^(https?://)?(([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}|\\d{1,3}(\\.\\d{1,3}){3})(:\\d{1,5})?$", [{capture, none}]) of
        match -> {ok, A};
        nomatch -> error
    end;
parse(_) -> error.

%% the host name alone (no scheme, port or path), lower case
host(A) ->
    R = case binary:split(A, <<"://">>) of [_, X] -> X; [X] -> X end,
    string:lowercase(hd(binary:split(hd(binary:split(R, <<"/">>)), <<":">>))).

%% the address written in links: a full address as it is, a host alone with this server's ports
base(A, Req, Mode) ->
    case binary:split(A, <<"://">>) of
        [<<"https">>, R] when Mode =:= http -> <<"http://", (host(R))/binary>>;
        [_, _] -> A;
        [_] -> case binary:match(A, <<":">>) of
                   nomatch -> np_util:host_base(A, Req, Mode);
                   _ -> <<"http://", A/binary>>
               end
    end.

%% where the viewers of a load balancer are sent when A is its first domain: {HTTP address, HTTPS address}
%% (a full https address is used for both; otherwise HTTPS stays the address of its certificate)
lb_urls(A, S) ->
    case binary:split(A, <<"://">>) of
        [<<"https">>, _] -> {A, A};
        [_, _] -> {A, np_cluster:tls_url(S)};
        [_] -> {case binary:match(A, <<":">>) of
                    nomatch -> <<"http://", A/binary, ":", (integer_to_binary(np_cluster:live_port(S, <<"http">>, <<"http_port">>)))/binary>>;
                    _ -> <<"http://", A/binary>>
                end, np_cluster:tls_url(S)}
    end.

%% the domain a request came in on, when it is one of the main server's or a reseller's: {admin | reseller, Address}
lookup(Host) -> maps:get(Host, element(1, index()), undefined).

%% the first domain of the main server ("" = none: links keep the address the app connected with)
default() -> element(2, index()).

index() ->
    Now = erlang:system_time(second),
    case np_cache:lget(domains) of
        {Ts, Ix} when Ts + 30 > Now -> Ix;
        _ ->
            %% a database not migrated yet must never break playlists: no listed domain then
            Ix = try
                     Res = [{host(D), {reseller, D}} || #{<<"dns">> := D} <- np_db:rows("SELECT dns FROM users WHERE role = 'reseller' AND dns <> ''", [])],
                     Main = [A || #{<<"address">> := A} <- rows(1)],
                     %% two entries on one host: the higher one in the list wins
                     {maps:from_list(Res ++ [{host(A), {admin, A}} || A <- lists:reverse(Main)]), case Main of [F | _] -> F; [] -> <<>> end}
                 catch _:_ -> {#{}, <<>>}
                 end,
            np_cache:lput(domains, {Now, Ix}),
            Ix
    end.

changed() -> np_cache:ldel(domains), np_cluster:invalidate(), np_cache:bump().

-define(ISO(C), "to_char(" C " AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"')").

rows(Sid) ->
    np_db:rows("SELECT id, address, playlist, ssl_status, " ?ISO("ssl_expires") " AS ssl_expires, check_status, check_detail, "
               "extract(epoch FROM checked_at)::bigint AS checked_at FROM domains WHERE server_id = $1 ORDER BY position, id", [Sid]).

server(Sid) -> case [S || S = #{<<"id">> := I} <- np_cluster:servers(), I =:= Sid] of [S | _] -> S; [] -> undefined end.

main_ssl() ->
    hd(np_db:rows("SELECT ip, domain, ssl_status, ssl_enabled, " ?ISO("ssl_expires") " AS ssl_expires FROM servers WHERE id = 1", [])).

%% the main server's domains (lookups, a line's playlist, Edit server): the first one is the default and is always
%% offered for playlists; each one says how a playlist can reach it (http / https: its own certificate, the server's
%% certificate when it is the same name, or a full https address with a proxy in front)
list(Req) ->
    M = main_ssl(),
    Rows = [offer(cover(R#{<<"base">> => base(A, Req, auto), <<"default">> => N =:= 1, <<"playlist">> => N =:= 1 orelse P}, M), M)
            || {N, R = #{<<"address">> := A, <<"playlist">> := P}} <- lists:enumerate(rows(1))],
    #{<<"default">> => case Rows of [#{<<"address">> := F} | _] -> F; [] -> <<>> end, <<"rows">> => Rows}.

%% the server's certificate (Edit server > SSL certificate) covers the domain of the same name
cover(R = #{<<"address">> := A}, #{<<"domain">> := D, <<"ssl_status">> := <<"active">>, <<"ssl_expires">> := E}) when D =/= <<>> ->
    case host(A) =:= D of
        true -> R#{<<"ssl_status">> => <<"active">>, <<"ssl_expires">> => E, <<"ssl_main">> => true};
        false -> R#{<<"ssl_main">> => false}
    end;
cover(R, _) -> R#{<<"ssl_main">> => false}.

offer(R = #{<<"address">> := A, <<"ssl_status">> := St}, #{<<"ssl_enabled">> := On}) ->
    {Http, Https} = case binary:split(A, <<"://">>) of
                        [<<"https">>, _] -> {null, A};
                        [_, _] -> {A, null};
                        [H] -> {base(H, none, http),
                                case On =:= true andalso St =:= <<"active">> andalso binary:match(H, <<":">>) =:= nomatch of
                                    true -> <<"https://", H/binary, ":", (integer_to_binary(np_util:si(<<"https_port">>, 25463)))/binary>>;
                                    false -> null
                                end}
                    end,
    R#{<<"http">> => Http, <<"https">> => Https}.

links(Req) -> [maps:with([<<"address">>, <<"base">>, <<"default">>, <<"playlist">>, <<"http">>, <<"https">>], R) || R <- maps:get(<<"rows">>, list(Req))].

%% Edit server > Domains
server_list(Sid, Req) ->
    case server(Sid) of
        #{<<"role">> := <<"main">>} -> {ok, list(Req)};
        S = #{<<"role">> := <<"lb">>} -> {ok, #{<<"rows">> => [R#{<<"base">> => element(1, lb_urls(A, S))} || R = #{<<"address">> := A} <- rows(Sid)]}};
        undefined -> {error, 404, <<"Server not found">>};
        _ -> {error, 400, ?ROLES}
    end.

%% the whole ordered list of a server at once (Save in Edit server); new ones are checked in the background
save(Sid, L, U, Ip) when is_list(L) ->
    case server(Sid) of
        #{<<"role">> := R} when R =:= <<"main">>; R =:= <<"lb">> -> save1(Sid, L, U, Ip);
        undefined -> {error, 404, <<"Server not found">>};
        _ -> {error, 400, ?ROLES}
    end;
save(_, _, _, _) -> {error, 400, <<"domains: a list of addresses">>}.

%% a domain of the list: "tv.example.com" or {"address": ..., "playlist": offered when a playlist is downloaded}
item(#{<<"address">> := X} = M) -> {X, maps:get(<<"playlist">>, M, true) =/= false};
item(X) -> {X, true}.

save1(Sid, L, U, Ip) ->
    P = [{X, Pl, parse(X)} || {X, Pl} <- [item(I) || I <- L]],
    case [X || {X, _, error} <- P] of
        [Bad | _] -> {error, 400, iolist_to_binary([case is_binary(Bad) of true -> Bad; false -> <<"?">> end, ": ", ?BAD])};
        [] ->
            Items = dedup([{A, Pl} || {_, Pl, {ok, A}} <- P], []),
            Addrs = [A || {A, _} <- Items],
            case np_db:rows("SELECT d.address, s.name FROM domains d JOIN servers s ON s.id = d.server_id "
                            "WHERE d.server_id <> $1 AND d.address = ANY($2::text[]) LIMIT 1", [Sid, Addrs]) of
                [#{<<"address">> := A, <<"name">> := N}] -> {error, 400, <<A/binary, " is already a domain of ", N/binary>>};
                [] ->
                    Old = rows(Sid),
                    Before = [A || #{<<"address">> := A} <- Old],
                    case np_db:tx(fun(C) ->
                                          np_db:cq(C, "DELETE FROM domains WHERE server_id = $1 AND NOT (address = ANY($2::text[]))", [Sid, Addrs]),
                                          [np_db:cq(C, "INSERT INTO domains(address, server_id, position, playlist) VALUES ($1, $2, $3, $4) ON CONFLICT (address) "
                                                       "DO UPDATE SET position = EXCLUDED.position, playlist = EXCLUDED.playlist WHERE domains.server_id = EXCLUDED.server_id",
                                                    [A, Sid, N, N =:= 0 orelse Pl])
                                           || {N, {A, Pl}} <- lists:enumerate(0, Items)],
                                          ok
                                  end) of
                        ok ->
                            changed(),
                            np_log:act(U, Ip, <<"update">>, <<"domains">>, Sid, #{<<"server_id">> => Sid, <<"domains">> => Addrs}),
                            New = [I || #{<<"id">> := I, <<"address">> := A} <- rows(Sid), not lists:member(A, Before)],
                            _ = New =/= [] andalso spawn(fun() -> [recheck(Sid, I) || I <- New] end),
                            %% a removed domain's own certificate goes too (no renewal attempts for a name that may not point here anymore)
                            Kept = [host(A) || A <- Addrs],
                            Gone = lists:usort([host(A) || #{<<"address">> := A, <<"ssl_status">> := S} <- Old, S =/= <<>>, not lists:member(A, Addrs)]) -- Kept,
                            _ = Gone =/= [] andalso spawn(fun() -> [np_certwatch:cmd(["drop", binary_to_list(H)]) || H <- Gone] end),
                            ok;
                        E -> E
                    end
            end
    end.

dedup([], Acc) -> lists:reverse(Acc);
dedup([X = {A, _} | T], Acc) -> case lists:keymember(A, 1, Acc) of true -> dedup(T, Acc); false -> dedup(T, [X | Acc]) end.

%% Edit server > Domains & IPs > Get certificate (main server): a Let's Encrypt certificate of the domain's own, served
%% by name next to the server's certificate and renewed with it 30 days before it expires (np_certwatch + daily timer)
cert(1, Id, U, Ip) ->
    case np_db:rows("SELECT address, ssl_status FROM domains WHERE id = $1 AND server_id = 1", [Id]) of
        [#{<<"ssl_status">> := <<"issuing">>}] -> {error, 409, <<"A certificate request is already running for this domain">>};
        [#{<<"address">> := A}] ->
            H = host(A),
            case cert_check(H) of
                ok ->
                    np_db:q("UPDATE domains SET ssl_status = 'issuing' WHERE id = $1", [Id]),
                    np_log:act(U, Ip, <<"ssl_issue">>, <<"domains">>, Id, #{<<"domain">> => H}),
                    spawn(fun() -> run_cert(Id, H) end),
                    ok;
                E -> E
            end;
        [] -> {error, 404, <<"Unknown domain">>}
    end;
cert(_, _, _, _) -> {error, 400, <<"A load balancer gets its certificate in its SSL certificate tab">>}.

cert_check(H) ->
    #{<<"ip">> := Ip, <<"domain">> := D, <<"ssl_status">> := St} = main_ssl(),
    case re:run(H, "^([a-z0-9-]{1,63}\\.)+[a-z]{2,63}$", [{capture, none}]) of
        nomatch -> {error, 400, <<"Let's Encrypt gives certificates to domain names only, not to IP addresses">>};
        match when H =:= D, St =:= <<"active">> -> {error, 400, <<H/binary, " already has the server's certificate (tab SSL certificate)">>};
        match ->
            %% port 80 must reach this server: pointed to it, or a proxied record (Cloudflare...) that forwards port 80
            case lists:member(Ip, resolve(H)) orelse probe(<<"http://", H/binary>>) =/= none of
                true -> ok;
                false -> {error, 400, <<H/binary, " does not reach this server on port 80 yet. Point it to ", Ip/binary,
                                        " (or use a proxied record that forwards port 80 to it) and wait a few minutes.">>}
            end
    end.

run_cert(Id, H) ->
    {Code, Out} = np_certwatch:cmd(["domain", binary_to_list(H)]),
    case {Code, re:run(Out, "EXPIRES=(\\S+)", [{capture, all_but_first, binary}])} of
        {0, {match, [E]}} -> np_db:q("UPDATE domains SET ssl_status = 'active', ssl_expires = $2::text::timestamptz WHERE id = $1", [Id, E]);
        _ ->
            Last = lists:last([<<"the certificate request stopped">> | [L || L <- binary:split(string:trim(Out), <<"\n">>, [global]), L =/= <<>>]]),
            np_db:q("UPDATE domains SET ssl_status = $2 WHERE id = $1", [Id, <<"failed: ", (binary:part(Last, 0, min(300, byte_size(Last))))/binary>>])
    end,
    changed().

%% Servers > Domain & SSL > "Use this domain in playlists": that domain goes first in the main server's list
make_first(D) ->
    case parse(D) of
        {ok, A} ->
            np_db:q("INSERT INTO domains(address, server_id, position) VALUES ($1, 1, -1) ON CONFLICT (address) "
                    "DO UPDATE SET position = -1 WHERE domains.server_id = 1", [A]),
            np_db:q("UPDATE domains d SET position = r.n FROM (SELECT id, row_number() OVER (ORDER BY position, id) - 1 AS n "
                    "FROM domains WHERE server_id = 1) r WHERE r.id = d.id", []),
            changed();
        error -> ok
    end.

recheck(Sid, Id) ->
    case {server(Sid), np_db:val("SELECT address FROM domains WHERE id = $1 AND server_id = $2", [Id, Sid])} of
        {S = #{}, A} when is_binary(A) ->
            #{<<"status">> := St, <<"detail">> := Dt} = case Sid of 1 -> check(A); _ -> check_lb(A, S) end,
            np_db:q("UPDATE domains SET check_status = $2, check_detail = $3, checked_at = now() WHERE id = $1", [Id, St, Dt]),
            ok;
        _ -> {error, 404, <<"Unknown domain">>}
    end.

private(Ip) ->
    case inet:parse_address(binary_to_list(Ip)) of
        {ok, {A, B, _, _}} -> A =:= 10 orelse A =:= 127 orelse A =:= 0 orelse (A =:= 172 andalso B >= 16 andalso B =< 31) orelse
                                  (A =:= 192 andalso B =:= 168) orelse (A =:= 169 andalso B =:= 254) orelse (A =:= 100 andalso B >= 64 andalso B =< 127);
        _ -> true
    end.

resolve(H) -> case inet:getaddrs(binary_to_list(H), inet) of {ok, L} -> [list_to_binary(inet:ntoa(I)) || I <- L]; _ -> [] end.

%% indicative only, the domain is kept whatever the answer: does it reach this panel at the address of the links?
check(A) ->
    Base = base(A, none, auto),
    H = host(A),
    Ips = resolve(H),
    Ours = [Ip || #{<<"ip">> := Ip} <- np_db:rows("SELECT ip FROM servers", [])],
    Points = lists:any(fun(I) -> lists:member(I, Ours) end, Ips),
    %% never a request to a private / local address (resellers check their own domains): only public ones are probed
    Via = case Ips =/= [] andalso not lists:any(fun private/1, Ips) andalso np_util:safe_url(Base) =:= ok of true -> probe(Base); false -> none end,
    {St, Dt} = case {Via, Points} of
        {cloudflare, _} -> {<<"cloudflare">>, ["Reaches this server through Cloudflare at ", Base]};
        {proxy, true} -> {<<"direct">>, ["Points to this server and answers at ", Base]};
        {proxy, false} -> {<<"proxy">>, ["Reaches this server through a proxy at ", Base]};
        {none, true} -> {<<"port_closed">>, ["Points to this server, but nothing answers at ", Base,
                                             ": open that port, or write the address with the port your proxy uses"]};
        {none, false} when Ips =:= [] -> {<<"no_dns">>, ["No DNS record found for ", H, " yet"]};
        {none, false} -> {<<"unreachable">>, ["No answer from this server at ", Base,
                                              ": check the DNS record or the proxy (it can take a few minutes after a change)"]}
    end,
    #{<<"address">> => A, <<"base">> => Base, <<"status">> => St, <<"detail">> => iolist_to_binary(Dt)}.

%% a load balancer's domain: points to its IP, and something answers at the address its viewers are sent to
check_lb(A, S = #{<<"ip">> := LbIp}) ->
    {Base, _} = lb_urls(A, S),
    H = host(A),
    Ips = resolve(H),
    Points = lists:member(LbIp, Ips),
    Via = case Ips =/= [] andalso np_util:safe_url(Base) =:= ok of true -> answers(Base); false -> none end,
    To = [LbIp, ":", integer_to_binary(np_cluster:live_port(S, <<"http">>, <<"http_port">>))],
    {St, Dt} = case {Via, Points} of
        {cloudflare, _} -> {<<"cloudflare">>, ["Answers through Cloudflare at ", Base, ": Cloudflare must reach ", To]};
        {proxy, true} -> {<<"direct">>, ["Points to this load balancer and answers at ", Base]};
        {proxy, false} -> {<<"proxy">>, ["Answers through a proxy at ", Base, ": the proxy must forward to ", To]};
        {none, true} -> {<<"port_closed">>, ["Points to this load balancer, but nothing answers at ", Base]};
        {none, false} when Ips =:= [] -> {<<"no_dns">>, ["No DNS record found for ", H, " yet"]};
        {none, false} -> {<<"unreachable">>, ["No answer at ", Base, ": point it to ", LbIp,
                                              " or to a proxy that forwards to ", To, " (it can take a few minutes after a change)"]}
    end,
    #{<<"address">> => A, <<"base">> => Base, <<"status">> => St, <<"detail">> => iolist_to_binary(Dt)}.

ssl_opts() ->
    [{ssl, [{verify, verify_peer}, {cacerts, public_key:cacerts_get()},
            {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}]}].

%% any HTTP answer at Base: cloudflare | proxy | none
answers(Base) ->
    case catch httpc:request(get, {binary_to_list(<<Base/binary, "/">>), [{"user-agent", "NexPanel-domain-check"}]},
                             [{timeout, 8000}, {connect_timeout, 5000}, {autoredirect, false} | ssl_opts()], [{body_format, binary}]) of
        {ok, {{_, _, _}, Hs, _}} -> case lists:keymember("cf-ray", 1, Hs) of true -> cloudflare; false -> proxy end;
        _ -> none
    end.

%% the panel answers a one-time code at Base/api/ssl_probe/<code>: cloudflare | proxy (direct or any proxy) | none
probe(Base) ->
    Code = binary:encode_hex(crypto:strong_rand_bytes(12)),
    np_cache:lput({ssl_probe, Code}, erlang:monotonic_time(second) + 60),
    Url = binary_to_list(iolist_to_binary([Base, "/api/ssl_probe/", Code])),
    Get = fun(U) -> catch httpc:request(get, {U, [{"user-agent", "NexPanel-domain-check"}]},
                                         [{timeout, 10000}, {connect_timeout, 6000}, {autoredirect, false} | ssl_opts()], [{body_format, binary}]) end,
    %% one redirect, only to the https address of the same host (http -> https at a proxy)
    R = case Get(Url) of
            {ok, {{_, C, _}, H0, _}} = R0 when C >= 301, C =< 308 ->
                case {Url, proplists:get_value("location", H0)} of
                    {"http://" ++ Rest, "https://" ++ Rest} -> Get("https://" ++ Rest);
                    _ -> R0
                end;
            R0 -> R0
        end,
    np_cache:ldel({ssl_probe, Code}),
    case R of
        {ok, {{_, 200, _}, Hs, Body}} when Body =:= <<"np-", Code/binary>> ->
            case lists:keymember("cf-ray", 1, Hs) of true -> cloudflare; false -> proxy end;
        _ -> none
    end.
