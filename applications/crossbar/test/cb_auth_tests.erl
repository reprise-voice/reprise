%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc PUT /auth/authorize exchanges a token for a new one. It needs no other
%%% login, so it has to ask what a renewal asks.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(cb_auth_tests).

-include_lib("eunit/include/eunit.hrl").
-include("crossbar.hrl").

-define(ACCOUNT_ID, <<"account0000000000000000000000001">>).
-define(USER_ID, <<"user0000000000000000000000000001">>).
-define(SYSTEM_KEY, <<"test-system-key">>).
-define(METHOD, <<"cb_user_auth">>).
-define(PROXY, <<"192.0.2.1">>).
-define(LIFETIME, 600).

exchange_test_() ->
    Disabled = [{<<"enabled">>, 'false'}],
    Off = [{<<"pvt_enabled">>, 'false'}],
    Proxies = [{<<"allowed_proxy_ips">>, [?PROXY]}],
    FromProxy = [{<<"should_check_originating_proxy">>, 'true'}],
    [{"a token is exchanged where its method may renew", exchange('renewed', [])}
    ,{"nobody in a disabled account gets a new one", exchange(401, [{'account', Off}])}
    ,{"nor does a disabled user", exchange(401, [{'user', Disabled}])}
    ,{"nor anybody when renew is off", exchange(405, [{'renew', 'false'}])}
    ,{"renew on for another method does not count", exchange(405, [{'method', <<"cb_api_auth">>}])}
    ,{"a token without a method is not renewed", exchange(412, [{'method', 'undefined'}])}
    ,{"an expired token is refused", exchange(401, [{'lifetime', -1}])}
    ,{"a token that is not one is refused", exchange(401, [{'token', <<"0123456789abcdef">>}])}
    ,{"a missing token is a validation error", exchange(400, [{'token', 'undefined'}])}
    ,{"a token bound to a proxy is refused elsewhere"
     ,exchange(403, [{'user', Proxies}, {'claims', FromProxy}, {'proxies', [<<"192.0.2.2">>]}])
     }
    ,{"and exchanged through that proxy"
     ,exchange('renewed', [{'user', Proxies}, {'claims', FromProxy}, {'proxies', [?PROXY]}])
     }
    ].

exchange(Expected, Options) ->
    {'setup'
    ,fun() -> setup(Options) end
    ,fun cleanup/1
    ,fun(Token) ->
             Context = cb_auth:validate(context(Token, Options), <<"authorize">>),
             result(Expected, Token, Context)
     end
    }.

result('renewed', Token, Context) ->
    Renewed = cb_auth:put(Context, <<"authorize">>),
    NewToken = cb_context:auth_token(Renewed),
    {'ok', Old} = kz_auth:validate_token(Token),
    {'ok', New} = kz_auth:validate_token(NewToken),
    [?_assertEqual('success', cb_context:resp_status(Renewed))
    ,?_assertNotEqual(Token, NewToken)
    ,?_assert(kz_json:get_value(<<"exp">>, New) > kz_json:get_value(<<"exp">>, Old))
    ,?_assertEqual(?METHOD, kz_json:get_value(<<"method">>, New))
    ,?_assert(kz_json:are_equal(kz_json:delete_key(<<"exp">>, Old), kz_json:delete_key(<<"exp">>, New)))
    ];
result(400, _Token, Context) ->
    Errors = cb_context:validation_errors(Context),
    [?_assert(cb_context:has_errors(Context))
    ,?_assertNotEqual('undefined', kz_json:get_value([<<"token">>, <<"required">>], Errors))
    ];
result(Code, _Token, Context) ->
    [?_assertEqual('error', cb_context:resp_status(Context))
    ,?_assertEqual(Code, cb_context:resp_error_code(Context))
    ].

context(Token, Options) ->
    Data = kz_json:from_list(props:filter_undefined([{<<"token">>, Token}])),
    cb_context:setters(cb_context:new()
                      ,[{fun cb_context:set_req_data/2, Data}
                       ,{fun cb_context:set_req_verb/2, ?HTTP_PUT}
                       ,{fun cb_context:set_proxy_ips/2, props:get_value('proxies', Options, [])}
                       ]).

token(Options) ->
    Claims = [{<<"account_id">>, ?ACCOUNT_ID}
             ,{<<"owner_id">>, ?USER_ID}
             ,{<<"method">>, props:get_value('method', Options, ?METHOD)}
             ,{<<"exp">>, kz_time:current_unix_tstamp() + props:get_value('lifetime', Options, ?LIFETIME)}
              | props:get_value('claims', Options, [])
             ],
    {'ok', Token} = kz_auth:create_token(props:filter_undefined(Claims)),
    Token.

%% makes the token, with the documents and the settings of `Options' in place
setup(Options) ->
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
    meck:expect('kz_datamgr', 'open_cache_doc', fun(_, Id) -> document(Id, Options) end),
    meck:expect('kz_datamgr', 'open_cache_doc', fun(_, Id, _) -> document(Id, Options) end),
    _ = meck:new('kz_cache', []),
    meck:expect('kz_cache', 'fetch_local'
               ,fun(_, {'private', ?SYSTEM_KEY}) -> {'ok', Key};
                   (_, _) -> {'error', 'not_found'}
                end
               ),
    meck:expect('kz_cache', 'peek_local', fun(_, _) -> {'error', 'not_found'} end),
    meck:expect('kz_cache', 'store_local', fun(_, _, _) -> 'ok' end),
    meck:expect('kz_cache', 'store_local', fun(_, _, _, _) -> 'ok' end),
    _ = meck:new('kapps_util', ['passthrough']),
    meck:expect('kapps_util', 'get_master_account_id', fun() -> {'error', 'not_found'} end),
    _ = meck:new('kapps_account_config', ['passthrough']),
    meck:expect('kapps_account_config', 'get_hierarchy', fun(?ACCOUNT_ID, _, _, _) -> auth_modules(Options) end),
    _ = meck:new('crossbar_util', ['passthrough']),
    meck:expect('crossbar_util', 'response_auth', fun(JObj, _, _) -> JObj end),
    props:get_value('token', Options, token(Options)).

auth_modules(Options) ->
    Expiry = {<<"token_auth_expiry_s">>, 2 * ?LIFETIME},
    kz_json:from_list_recursive([{?METHOD, [{<<"enabled">>, 'true'}
                                           ,{<<"renew">>, props:get_value('renew', Options, 'true')}
                                           ,Expiry
                                           ]}
                                ,{<<"cb_api_auth">>, [{<<"enabled">>, 'true'}, Expiry]}
                                ,{<<"cb_auth">>, [{<<"enabled">>, 'true'}, Expiry]}
                                ]).

document(?ACCOUNT_ID, Options) -> document(?ACCOUNT_ID, 'account', Options);
document(?USER_ID, Options) -> document(?USER_ID, 'user', Options);
document(_, _) -> {'error', 'not_found'}.

document(Id, Type, Options) ->
    {'ok', kz_json:from_list([{<<"_id">>, Id}
                             ,{<<"pvt_signature_secret">>, <<"secret">>}
                              | props:get_value(Type, Options, [])
                             ])}.

cleanup(_) ->
    meck:unload().
