%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(crossbar_auth_tests).

-include_lib("eunit/include/eunit.hrl").
-include("crossbar.hrl").

-define(METHOD, <<"cb_conference_auth">>).

%% system_config is absent, so the system defaults apply: an hour for a
%% method with no setting of its own, a year at most.
token_auth_expiry_test_() ->
    {'setup'
    ,fun setup/0
    ,fun cleanup/1
    ,fun(_) ->
             [{"a method configured with infinity gets the maximum lifetime"
              ,?_test(assert_lifetime(?SECONDS_IN_YEAR, expiry(<<"infinity">>)))
              }
             ,{"a positive setting is the lifetime"
              ,?_test(assert_lifetime(600, expiry(600)))
              }
             ,{"zero gets the maximum lifetime"
              ,?_test(assert_lifetime(?SECONDS_IN_YEAR, expiry(0)))
              }
             ,{"a setting above the maximum is capped"
              ,?_test(assert_lifetime(?SECONDS_IN_YEAR, expiry(2 * ?SECONDS_IN_YEAR)))
              }
             ,{"a method with no setting gets the system default"
              ,?_test(assert_lifetime(?SECONDS_IN_HOUR, crossbar_auth:token_auth_expiry(?METHOD, [], kz_json:new())))
              }
             ,{"an expiration in the token options is used as given"
              ,?_assertEqual(1234567890, crossbar_auth:token_auth_expiry(?METHOD, [{'expiration', 1234567890}], kz_json:new()))
              }
             ]
     end
    }.

%% A method minted by another application, with no crossbar module behind
%% it, is known to the default configuration only once crossbar.auth's
%% external_auth_methods lists it.
-define(EXTERNAL_METHOD, <<"cb_example_auth">>).

external_auth_method_test_() ->
    Config = crossbar_auth:default_auth_config([?EXTERNAL_METHOD]),
    Plain = crossbar_auth:default_auth_config([]),
    [{"an external method is enabled with an hour's expiry"
     ,?_assertEqual(?SECONDS_IN_HOUR
                   ,kz_json:get_integer_value([?EXTERNAL_METHOD, <<"token_auth_expiry_s">>], Config)
                   )
     }
    ,{"an external method is enabled by default"
     ,?_assert(kz_json:is_true([?EXTERNAL_METHOD, <<"enabled">>], Config))
     }
    ,{"no external method is known unless listed"
     ,?_assertEqual('undefined', kz_json:get_value(?EXTERNAL_METHOD, Plain))
     }
    ,{"listing a crossbar module does not replace its defaults"
     ,?_assertEqual(kz_json:get_value(?METHOD, Plain)
                   ,kz_json:get_value(?METHOD, crossbar_auth:default_auth_config([?METHOD]))
                   )
     }
    ,{"the external methods are read from crossbar.auth, empty by default"
     ,external_methods_setting('undefined', [])
     }
    ,{"a single external method set as a string is a list of one"
     ,external_methods_setting(?EXTERNAL_METHOD, [?EXTERNAL_METHOD])
     }
    ,{"a list of external methods is read as it is"
     ,external_methods_setting([?EXTERNAL_METHOD, ?METHOD], [?EXTERNAL_METHOD, ?METHOD])
     }
    ].

%% kapps_config:get_ne_binaries/3 answers with the default when the key is
%% unset, a binary for a string, and a list for a list.
external_methods_setting(Setting, Expected) ->
    {'setup'
    ,fun() ->
             _ = meck:new('kapps_config', []),
             meck:expect('kapps_config', 'get_ne_binaries'
                        ,fun(<<"crossbar.auth">>, <<"external_auth_methods">>, Default) ->
                                 case Setting of
                                     'undefined' -> Default;
                                     _ -> Setting
                                 end
                         end
                        )
     end
    ,fun cleanup/1
    ,?_assertEqual(Expected, crossbar_auth:external_auth_methods())
    }.

%% A renewal asks what a login asks: are the account and the user enabled.
-define(ACCOUNT_ID, <<"account0000000000000000000000001">>).
-define(USER_ID, <<"user0000000000000000000000000001">>).
-define(ADMIN_ACCOUNT_ID, <<"account0000000000000000000000002">>).
-define(ADMIN_ID, <<"user0000000000000000000000000002">>).

renewal_test_() ->
    Disabled = kz_json:from_list([{<<"enabled">>, 'false'}]),
    Off = kz_json:from_list([{<<"pvt_enabled">>, 'false'}]),
    Deleted = kz_json:from_list([{<<"pvt_deleted">>, 'true'}]),
    User = [{<<"owner_id">>, ?USER_ID}],
    Impersonating = [{<<"original_account_id">>, ?ADMIN_ACCOUNT_ID}
                    ,{<<"original_owner_id">>, ?ADMIN_ID}
                     | User
                    ],
    [{"an enabled user in an enabled account may renew"
     ,renewal('allowed', User, [])
     }
    ,{"a disabled user may not"
     ,renewal(401, User, [{?USER_ID, {'ok', Disabled}}])
     }
    ,{"a user that was deleted may not"
     ,renewal(401, User, [{?USER_ID, {'error', 'not_found'}}])
     }
    ,{"nor may one whose document is only marked as deleted, as in the cache of the node that did it"
     ,renewal(401, User, [{?USER_ID, {'ok', Deleted}}])
     }
    ,{"nobody in a disabled account may"
     ,renewal(401, User, [{?ACCOUNT_ID, {'ok', Off}}])
     }
    ,{"nor in a deleted one"
     ,renewal(401, User, [{?ACCOUNT_ID, {'ok', Deleted}}])
     }
    ,{"a token that names no user goes by its account"
     ,renewal('allowed', [], [])
     }
    ,{"a disabled account stops that one too"
     ,renewal(401, [], [{?ACCOUNT_ID, {'ok', Off}}])
     }
    ,{"an admin may renew the token of the user they impersonate"
     ,renewal('allowed', Impersonating, [])
     }
    ,{"a disabled admin may not"
     ,renewal(401, Impersonating, [{?ADMIN_ID, {'ok', Disabled}}])
     }
    ,{"a database that does not answer is not a refusal"
     ,renewal(503, User, [{?USER_ID, {'error', 'db_not_reachable'}}])
     }
    ,{"renewal that is off stays off"
     ,renewal(405, User, [], 'false')
     }
    ].

renewal(Expected, Claims, Docs) ->
    renewal(Expected, Claims, Docs, 'true').

%% `Docs' are the documents that are not plain enabled ones
renewal(Expected, Claims, Docs, Renew) ->
    {'setup'
    ,fun() -> renewal_setup(Docs, Renew) end
    ,fun cleanup/1
    ,fun(_) ->
             AuthDoc = kz_json:from_list([{<<"account_id">>, ?ACCOUNT_ID}
                                         ,{<<"method">>, <<"cb_user_auth">>}
                                          | Claims
                                         ]),
             Context = cb_context:set_auth_doc(cb_context:set_auth_account_id(cb_context:new(), ?ACCOUNT_ID), AuthDoc),
             Result = crossbar_auth:validate_refresh_token(Context),
             ?_assertEqual(Expected, renewal_result(Result, AuthDoc))
     end
    }.

renewal_result(Context, AuthDoc) ->
    case cb_context:resp_status(Context) of
        'success' ->
            ?assertEqual(AuthDoc, kz_json:get_json_value(<<"Claims">>, cb_context:doc(Context))),
            'allowed';
        'error' -> cb_context:resp_error_code(Context)
    end.

renewal_setup(Docs, Renew) ->
    Config = kz_json:from_list_recursive([{<<"cb_user_auth">>, [{<<"renew">>, Renew}]}]),
    _ = meck:new('kapps_config', []),
    meck:expect('kapps_config', 'get_ne_binaries', fun(_, _, Default) -> Default end),
    _ = meck:new('kapps_account_config', []),
    meck:expect('kapps_account_config', 'get_hierarchy', fun(?ACCOUNT_ID, _, _, _) -> Config; (?ADMIN_ACCOUNT_ID, _, _, _) -> Config end),
    _ = meck:new('kzd_accounts', ['passthrough']),
    meck:expect('kzd_accounts', 'fetch', fun(AccountId) -> renewal_doc(AccountId, Docs) end),
    _ = meck:new('kzd_users', ['passthrough']),
    meck:expect('kzd_users', 'fetch', fun(_AccountId, UserId) -> renewal_doc(UserId, Docs) end).

renewal_doc(Id, Docs) ->
    props:get_value(Id, Docs, {'ok', kz_json:from_list([{<<"_id">>, Id}])}).

%% Where a second factor is enabled there is no token without it, also when the
%% provider cannot check it.
-define(PROVIDER_ID, <<"provider000000000000000000000001">>).

second_factor_test_() ->
    Duo = duo_provider(<<"DIXXXXXXXXXXXXXXXXXX">>),
    Answer = [{<<"multi_factor_response">>, <<"the answer">>}],
    OldToken = [{<<"mfa_resp">>, <<"an old answer">>}],
    {'setup'
    ,fun second_factor_setup/0
    ,fun cleanup/1
    ,[{"a provider with invalid settings refuses the login"
      ,?_assertEqual({401, 'no_token'}, second_factor_login(duo_provider(<<"too short">>), ?USER_ID, [], []))
      }
     ,{"so does one that does not exist"
      ,?_assertEqual({401, 'no_token'}, second_factor_login({'error', 'not_found'}, ?USER_ID, [], []))
      }
     ,{"and one that cannot be read"
      ,?_assertEqual({401, 'no_token'}, second_factor_login({'error', 'timeout'}, ?USER_ID, [], []))
      }
     ,{"a login without a user has nobody to challenge"
      ,?_assertEqual({401, 'no_token'}, second_factor_login(Duo, 'undefined', [], []))
      }
     ,{"a user who did not answer is challenged"
      ,fun() ->
               ?assertEqual({401, 'no_token'}, second_factor_login(Duo, ?USER_ID, [], [])),
               ?assertNotEqual('undefined', kz_json:get_json_value(<<"multi_factor_request">>, cb_context:resp_data(get('answer'))))
       end
      }
     ,{"the provider gets the answer, and the token does not"
      ,fun() ->
               {'success', Claims} = second_factor_login('accepts', ?USER_ID, Answer, []),
               ?assertEqual(<<"the answer">>, get('mfa_resp')),
               ?assertEqual(?USER_ID, props:get_value(<<"owner_id">>, Claims)),
               ?assertEqual('undefined', props:get_value(<<"mfa_resp">>, Claims)),
               ?assertEqual('undefined', kz_json:get_value(<<"mfa_resp">>, cb_context:auth_doc(get('answer'))))
       end
      }
     ,{"nor does it use or keep the one in an older token"
      ,fun() ->
               {'success', Claims} = second_factor_login('accepts', ?USER_ID, [], OldToken),
               ?assertEqual('undefined', get('mfa_resp')),
               ?assertEqual('undefined', props:get_value(<<"mfa_resp">>, Claims))
       end
      }
     ]
    }.

duo_provider(IntegrationKey) ->
    Settings = [{<<"integration_key">>, IntegrationKey}
               ,{<<"secret_key">>, <<"deadbeefdeadbeefdeadbeefdeadbeefdeadbeef">>}
               ,{<<"application_secret_key">>, <<"useacustomerprovidedapplicationsecretkey">>}
               ,{<<"api_hostname">>, <<"api.example.com">>}
               ],
    {'ok', kz_json:from_list_recursive([{<<"_id">>, ?PROVIDER_ID}
                                       ,{<<"enabled">>, 'true'}
                                       ,{<<"provider_name">>, <<"duo">>}
                                       ,{<<"settings">>, Settings}
                                       ])}.

%% The status or error code, and the claims of the token if one was made.
second_factor_login(Provider, UserId, ReqData, OldClaims) ->
    put('provider', Provider),
    _ = [erase(Key) || Key <- ['claims', 'mfa_resp']],
    Doc = kz_json:from_list(props:filter_undefined([{<<"account_id">>, ?ACCOUNT_ID}
                                                   ,{<<"owner_id">>, UserId}
                                                   ,{<<"Claims">>, kz_json:from_list(OldClaims)}
                                                   ])),
    Context = cb_context:setters(cb_context:new()
                                ,[{fun cb_context:set_doc/2, Doc}
                                 ,{fun cb_context:set_req_data/2, kz_json:from_list(ReqData)}
                                 ]),
    Result = crossbar_auth:create_auth_token(Context, 'cb_user_auth'),
    put('answer', Result),
    case {cb_context:resp_status(Result), get('claims')} of
        {'success', Claims} -> {'success', Claims};
        {'error', 'undefined'} -> {cb_context:resp_error_code(Result), 'no_token'};
        {'error', Claims} -> {cb_context:resp_error_code(Result), Claims}
    end.

second_factor_setup() ->
    MultiFactor = [{<<"enabled">>, 'true'}
                  ,{<<"account_id">>, ?ACCOUNT_ID}
                  ,{<<"configuration_id">>, ?PROVIDER_ID}
                  ],
    Config = kz_json:from_list_recursive([{<<"cb_user_auth">>, [{<<"enabled">>, 'true'}, {<<"multi_factor">>, MultiFactor}]}]),
    meck:new(['kapps_config', 'kapps_account_config', 'kz_datamgr'], []),
    meck:new(['kapps_util', 'kz_auth', 'kz_mfa_auth', 'crossbar_util'], ['passthrough']),
    meck:expect('kapps_config', 'get_ne_binaries', fun(_, _, Default) -> Default end),
    meck:expect('kapps_config', 'get_integer', fun(_, _, Default) -> Default end),
    meck:expect('kapps_account_config', 'get_hierarchy', fun(?ACCOUNT_ID, _, _, _) -> Config end),
    meck:expect('kapps_util', 'get_master_account_id', fun() -> {'error', 'not_found'} end),
    meck:expect('kz_datamgr', 'open_cache_doc', fun(_, ?PROVIDER_ID) -> get('provider') end),
    meck:expect('kz_mfa_auth', 'authenticate'
               ,fun(Claims) ->
                        put('mfa_resp', props:get_value(<<"mfa_resp">>, Claims)),
                        case get('provider') of
                            'accepts' -> {'ok', 'authenticated'};
                            _Provider -> meck:passthrough([Claims])
                        end
                end
               ),
    meck:expect('kz_auth', 'create_token', fun(Claims) -> put('claims', Claims), {'ok', <<"a token">>} end),
    meck:expect('crossbar_util', 'response_auth', fun(JObj, _, _) -> JObj end).

setup() ->
    _ = meck:new('kz_datamgr', []),
    meck:expect('kz_datamgr', 'open_doc', fun(_, _) -> {'error', 'not_found'} end).

cleanup(_) ->
    meck:unload().

expiry(Setting) ->
    AuthConfig = kz_json:set_value([?METHOD, <<"token_auth_expiry_s">>], Setting, kz_json:new()),
    crossbar_auth:token_auth_expiry(?METHOD, [], AuthConfig).

assert_lifetime(Expected, Expiration) ->
    Lifetime = Expiration - kz_time:current_unix_tstamp(),
    ?assert(is_integer(Expiration)),
    ?assert(Lifetime >= Expected - 5 andalso Lifetime =< Expected).
