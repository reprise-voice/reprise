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
