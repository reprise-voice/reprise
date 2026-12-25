%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(cb_token_auth_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").
-include("crossbar.hrl").

-define(ACCOUNT_ID, <<"account0000000000000000000000001">>).
-define(DELETED_USER_ID, <<"user0000000000000000000000000001">>).
-define(SYSTEM_KEY, <<"test-system-key">>).

%% The two steps api_resource takes, with the real token check bound to them.
%% `accounts' needs a token. `user_auth' is a login, which does not.
authenticate_test_() ->
    {'setup'
    ,fun setup/0
    ,fun cleanup/1
    ,fun(_) ->
             Bad = [{"a short token", <<"0123456789abcdef">>, 'invalid_jwt'}
                   ,{"three parts of garbage", <<"not.a.token">>, 'invalid_jwt'}
                   ,{"an expired token", token(-60), 'token_expired'}
                   ,{"a token with another signature", forged(), 'invalid_jwt_signature'}
                   ,{"a token of a deleted user", deleted_user_token(), {401, 'invalid_identity'}}
                   ],
             [{"a valid token is accepted"
              ,?_assertEqual({'authenticated', ?ACCOUNT_ID}, request('x-auth-token', token(60), <<"accounts">>))
              }
             ,{"a valid token is accepted at a login too"
              ,?_assertEqual({'authenticated', ?ACCOUNT_ID}, request('x-auth-token', token(60), <<"user_auth">>))
              }
             ,{"an unknown bearer token is refused"
              ,?_assertEqual({'refused', 401}, request('bearer', <<"0123456789abcdef">>, <<"accounts">>))
              }
             ,{"an unknown bearer token does not crash the check"
              ,?_assertEqual('false', cb_token_auth:early_authenticate(context('bearer', <<"0123456789abcdef">>, <<"accounts">>)))
              }
              | lists:flatmap(fun refused/1, Bad)
             ]
     end
    }.

refused({Title, Token, Error}) ->
    Context = context('x-auth-token', Token, <<"accounts">>),
    [{Title ++ " is an error"
     ,?_assertEqual({'error', Error}, crossbar_auth:validate_auth_token(Token))
     }
    ,{Title ++ " does not crash the early check"
     ,?_assertMatch({'false', _}, cb_token_auth:early_authenticate(Context))
     }
    ,{Title ++ " does not crash the check"
     ,?_assertMatch({'false', _}, cb_token_auth:authenticate(Context))
     }
    ,{Title ++ " is refused"
     ,?_assertEqual({'refused', 401}, request('x-auth-token', Token, <<"accounts">>))
     }
    ,{Title ++ " does not get in the way of a login"
     ,?_assertEqual('anonymous', request('x-auth-token', Token, <<"user_auth">>))
     }
    ,{Title ++ " is refused by tokeninfo"
     ,?_assertEqual(401, cb_context:resp_error_code(token_info(Token)))
     }
    ].

request(Type, Token, Noun) ->
    {'true', _, Context} = api_util:is_early_authentic(#{}, context(Type, Token, Noun)),
    case api_util:is_authentic(#{}, Context) of
        {'stop', _, Stopped} -> {'refused', cb_context:resp_error_code(Stopped)};
        {'true', _, Passed} ->
            case cb_context:auth_account_id(Passed) of
                'undefined' -> 'anonymous';
                AccountId -> {'authenticated', AccountId}
            end
    end.

token_info(Token) ->
    Data = kz_json:from_list([{<<"token">>, Token}]),
    Context = cb_context:setters(cb_context:new()
                                ,[{fun cb_context:set_req_data/2, Data}
                                 ,{fun cb_context:set_req_verb/2, ?HTTP_POST}
                                 ]),
    cb_auth:validate(Context, <<"tokeninfo">>).

context(Type, Token, Noun) ->
    cb_context:setters(cb_context:new()
                      ,[{fun cb_context:set_auth_token/2, Token}
                       ,{fun cb_context:set_auth_token_type/2, Type}
                       ,{fun cb_context:set_req_nouns/2, [{Noun, []}]}
                       ,{fun cb_context:set_req_verb/2, ?HTTP_PUT}
                       ]).

token(Lifetime) ->
    token(Lifetime, []).

token(Lifetime, Claims) ->
    {'ok', Token} = kz_auth:create_token([{<<"account_id">>, ?ACCOUNT_ID}
                                         ,{<<"exp">>, kz_time:current_unix_tstamp() + Lifetime}
                                          | Claims
                                         ]),
    Token.

%% the user is there when the token is made, and gone when it is used
deleted_user_token() ->
    documents([?ACCOUNT_ID, ?DELETED_USER_ID]),
    Token = token(60, [{<<"owner_id">>, ?DELETED_USER_ID}]),
    documents([?ACCOUNT_ID]),
    Token.

%% the header and claims of one token with the signature of another
forged() ->
    [Header, Payload, _] = binary:split(token(60), <<".">>, ['global']),
    [_, _, Signature] = binary:split(token(120), <<".">>, ['global']),
    kz_binary:join([Header, Payload, Signature], <<".">>).

setup() ->
    Key = public_key:generate_key({'rsa', 2048, 65537}),
    AuthConfig = kz_json:from_list_recursive([{<<"_id">>, <<"auth">>}
                                             ,{<<"default">>
                                              ,[{<<"secret_for_user_signature">>, <<"test-signature-secret">>}
                                               ,{<<"system_key">>, ?SYSTEM_KEY}
                                               ]
                                              }
                                             ]),
    _ = meck:new('kz_datamgr', []),
    meck:expect('kz_datamgr', 'open_doc'
               ,fun(?KZ_CONFIG_DB, <<"auth">>) -> {'ok', AuthConfig};
                   (_, _) -> {'error', 'not_found'}
                end
               ),
    documents([?ACCOUNT_ID]),
    meck:expect('kz_datamgr', 'open_cache_doc', fun(_, _, _) -> {'error', 'not_found'} end),
    meck:expect('kz_datamgr', 'get_single_result', fun(_, _, _) -> {'error', 'not_found'} end),
    _ = meck:new('kz_cache', []),
    meck:expect('kz_cache', 'fetch_local'
               ,fun(_, {'private', ?SYSTEM_KEY}) -> {'ok', Key};
                   (_, _) -> {'error', 'not_found'}
                end
               ),
    meck:expect('kz_cache', 'peek_local', fun(_, _) -> {'error', 'not_found'} end),
    meck:expect('kz_cache', 'store_local', fun(_, _, _) -> 'ok' end),
    meck:expect('kz_cache', 'store_local', fun(_, _, _, _) -> 'ok' end),
    _ = meck:new('kzd_accounts', ['passthrough']),
    meck:expect('kzd_accounts', 'is_expired', fun(_) -> 'false' end),
    meck:expect('kzd_accounts', 'is_superduper_admin', fun(_) -> 'false' end),
    _ = meck:new('cb_modules_util', ['passthrough']),
    meck:expect('cb_modules_util', 'bucket_name', fun(_) -> <<"bucket">> end),
    meck:expect('cb_modules_util', 'token_cost', fun(_) -> 1 end),
    meck:expect('cb_modules_util', 'consume_tokens', fun(Context, _, _) -> {'true', Context} end),
    _ = meck:new('crossbar_bindings', ['passthrough']),
    meck:expect('crossbar_bindings', 'pmap', fun pmap/2),
    _ = meck:new('api_util', ['passthrough']),
    meck:expect('api_util', 'stop', fun(Req, Context) -> {'stop', Req, Context} end).

%% the documents of the account, each with a secret to sign its identity with
documents(Ids) ->
    AccountDb = kzs_util:format_account_db(?ACCOUNT_ID),
    meck:expect('kz_datamgr', 'open_cache_doc'
               ,fun(Db, Id) ->
                        case Db =:= AccountDb
                            andalso lists:member(Id, Ids)
                        of
                            'true' ->
                                {'ok', kz_json:from_list([{<<"_id">>, Id}
                                                         ,{<<"pvt_signature_secret">>, <<"secret">>}
                                                         ])};
                            'false' -> {'error', 'not_found'}
                        end
                end
               ).

cleanup(_) ->
    meck:unload().

%% kazoo_bindings makes an 'EXIT' of a crash, which counts as a failure to
%% authenticate. Here a crash fails the test.
pmap(Event, Payload) ->
    case lists:last(binary:split(Event, <<"_resource.">>)) of
        <<"early_authenticate">> -> [cb_token_auth:early_authenticate(Payload)];
        <<"authenticate">> -> [cb_token_auth:authenticate(Payload)];
        <<"authenticate.user_auth">> -> ['true'];
        <<"authenticate.accounts">> -> []
    end.
