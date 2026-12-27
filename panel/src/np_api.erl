-module(np_api).
-export([handle/3, db_error/2, user_ip/1, version/0]).

handle(<<"POST">>, [<<"api">>, <<"auth">>, <<"login">>], Req) ->
    {B, R} = np_util:body(Req),
    np_auth:login(R, B);
handle(<<"POST">>, [<<"api">>, <<"auth">>, <<"logout">>], Req) -> np_auth:logout(Req);
%% SSL of the main domain: only the one-time code this panel just generated is answered (the domain reaches this server, directly or through a proxy)
handle(<<"GET">>, [<<"api">>, <<"ssl_probe">>, Code], Req) ->
    case np_cache:lget({ssl_probe, Code}) of
        Exp when is_integer(Exp) ->
            case erlang:monotonic_time(second) < Exp of
                true -> cowboy_req:reply(200, #{<<"content-type">> => <<"text/plain">>, <<"cache-control">> => <<"no-store">>}, <<"np-", Code/binary>>, Req);
                false -> np_util:err(Req, 404, <<"Not found">>)
            end;
        _ -> np_util:err(Req, 404, <<"Not found">>)
    end;
%% a module's own program (its secret): SQL, cache refresh, activity log, its settings
handle(_, [<<"api">>, <<"module_sdk">>, Id | Rest], Req) -> np_modules:sdk(Id, Rest, Req);
%% a logo of the transcode library, by its SHA-256 (thumbnails in the panel, the engines of every server)
handle(<<"GET">>, [<<"api">>, <<"logo_lib">>, Sha], Req) -> np_logos:image(Sha, Req);
handle(<<"GET">>, [<<"api">>, <<"info">>], Req) ->
    np_util:ok(Req, #{<<"service_name">> => np_db:setting(<<"service_name">>), <<"public_url">> => np_util:public_base(Req), <<"version">> => version()});
handle(M, [<<"api">>, Area | Rest], Req) ->
    case np_auth:user(Req) of
        undefined -> np_util:err(Req, 401, <<"Not logged in">>);
        U ->
            case {Area, maps:get(<<"role">>, U), Rest} of
                {<<"auth">>, _, [<<"me">>]} ->
                    np_util:ok(Req, case U of #{<<"role">> := <<"reseller">>} -> U#{<<"public_url">> => np_reseller:own_base(U, Req)}; _ -> U end);
                {<<"auth">>, _, [<<"password">>]} when M =:= <<"POST">> -> np_auth:change_pw(Req, U);
                {<<"auth">>, <<"admin">>, [<<"2fa">>]} when M =:= <<"GET">> -> np_util:ok(Req, #{<<"enabled">> => np_totp:status(maps:get(<<"id">>, U))});
                {<<"auth">>, <<"admin">>, [<<"2fa">>, <<"setup">>]} when M =:= <<"POST">> -> np_util:ok(Req, np_totp:setup(U));
                {<<"auth">>, <<"admin">>, [<<"2fa">>, A]} when M =:= <<"POST">>, A =:= <<"enable">> orelse A =:= <<"disable">> ->
                    {B, R} = np_util:body(Req),
                    case np_totp:(binary_to_atom(A))(U, maps:get(<<"code">>, B, <<>>)) of
                        ok -> np_log:act(U, np_util:ip(R), <<"two_step_", A/binary>>, <<"user">>, maps:get(<<"id">>, U), #{}),
                              np_util:ok(R, #{<<"enabled">> => A =:= <<"enable">>});
                        {error, E} -> np_util:err(R, 400, E)
                    end;
                {<<"admin">>, <<"admin">>, _} ->
                    case {np_auth:admin_ip_ok(Req), np_perm:admin_allowed(U, Rest)} of
                        {false, _} ->
                            np_security:note(np_util:ip(Req), <<"admin_ip">>, <<"blocked">>, #{detail => <<"admin session used from an IP not allowed">>, path => cowboy_req:path(Req)}),
                            np_util:err(Req, 403, <<"Your IP address is not allowed to use the admin panel">>);
                        {_, false} -> np_util:err(Req, 403, <<"Your group does not give access to this page">>);
                        _ -> np_admin:handle(M, Rest, Req, U)
                    end;
                {<<"reseller">>, <<"reseller">>, _} ->
                    case np_auth:maint_on() of
                        true -> np_util:err(Req, 503, np_auth:maint_msg());
                        false -> np_reseller:handle(M, Rest, Req, U)
                    end;
                _ ->
                    np_security:note(np_util:ip(Req), <<"forbidden_area">>, <<"blocked">>,
                                     #{detail => <<(maps:get(<<"role">>, U))/binary, " ", (maps:get(<<"username">>, U, <<>>))/binary, " tried the ", Area/binary, " API">>,
                                       path => cowboy_req:path(Req)}),
                    np_util:err(Req, 403, <<"Forbidden">>)
            end
    end;
handle(_, _, Req) -> np_util:err(Req, 404, <<"Not found">>).

user_ip(Req) -> np_util:ip(Req).

version() ->
    {ok, V} = application:get_key(nexpanel, vsn),
    list_to_binary(V).

db_error(Req, E) ->
    {Code, Msg} = np_db:err(E),
    Txt = case Code of
              unique_violation -> <<"This name/username already exists">>;
              foreign_key_violation -> <<"Linked item does not exist or is still in use">>;
              not_null_violation -> <<"A required field is missing">>;
              invalid_text_representation -> <<"Invalid value">>;
              string_data_right_truncation -> <<"A value is too long">>;
              numeric_value_out_of_range -> <<"A number is out of range">>;
              check_violation -> <<"A value is not allowed">>;
              biz -> Msg;
              raise_exception when Msg =:= <<"insufficient_credits">> -> <<"Not enough credits">>;
              raise_exception when Msg =:= <<"category_kind_in_use">> ->
                  <<"This category still has titles or language versions: move them to another category before changing its type">>;
              %% the database's own text (tables, columns, SQL) stays in the server log
              _ -> logger:warning("db error ~p: ~ts", [Code, np_util:bin(Msg)]), <<"The database refused this request">>
          end,
    np_util:err(Req, 400, Txt).
