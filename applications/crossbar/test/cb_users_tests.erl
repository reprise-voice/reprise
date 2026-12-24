%%%-----------------------------------------------------------------------------
%%% @doc Which tokens may change how a user signs in with a PATCH.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(cb_users_tests).

-include_lib("eunit/include/eunit.hrl").
-include("cb_token_restrictions_test.hrl").

-define(USER_ID, <<"0f3b1e3c0a5d4d0f8d1c2b3a49586776">>).

%% PATCH one user, read every user.
-define(SETTINGS_ONLY, [{?ARGS_SINGLE, [?HTTP_GET, ?HTTP_PATCH]}, {?ARGS_ANY, ?HTTP_GET_ONLY}]).

settings_test_() ->
    Settings = [{<<"caller_id">>, kz_json:from_list_recursive([{<<"external">>, [{<<"number">>, <<"+14155550100">>}]}])}
               ,{<<"call_forward">>, kz_json:from_list([{<<"enabled">>, 'true'}, {<<"number">>, <<"+14155550101">>}])}
               ,{<<"do_not_disturb">>, kz_json:from_list([{<<"enabled">>, 'true'}])}
               ,{<<"call_center">>, kz_json:new()}
               ,{<<"presence_id">>, <<"1001">>}
               ],
    [{"a token that may only PATCH changes " ++ binary_to_list(Field)
     ,?_assertEqual('success', status(?SETTINGS_ONLY, [{Field, Value}]))
     }
     || {Field, Value} <- Settings
    ].

sign_in_fields_test_() ->
    Changes = [{<<"credentials">>, <<"5f4dcc3b5aa765d61d8327deb882cf99">>}
              ,{<<"email">>, <<"other@example.com">>}
              ,{<<"enabled">>, 'false'}
              ,{<<"password">>, <<"a-new-password">>}
              ,{<<"priv_level">>, <<"admin">>}
              ,{<<"require_password_update">>, 'true'}
              ,{<<"scope_restrictions">>, [<<"scope">>]}
              ,{<<"username">>, <<"other">>}
              ],
    [[{"a token that may only PATCH is refused " ++ binary_to_list(Field)
      ,?_assertEqual({'error', 403, [Field]}, refusal(?SETTINGS_ONLY, [{Field, Value}]))
      }
     ,{"a token that may also POST changes " ++ binary_to_list(Field)
      ,?_assertEqual('success', status([{?ARGS_SINGLE, [?HTTP_PATCH, ?HTTP_POST]}], [{Field, Value}]))
      }
     ,{"a token without restrictions changes " ++ binary_to_list(Field)
      ,?_assertEqual('success', status('undefined', [{Field, Value}]))
      }
     ]
     || {Field, Value} <- Changes
    ].

%% A client may send back what it read.
unchanged_test_() ->
    [{"the values the user has are no change"
     ,?_assertEqual('success', status(?SETTINGS_ONLY, [{<<"username">>, <<"ann">>}, {<<"email">>, <<"ann@example.com">>}]))
     }
    ,{"removing one is"
     ,?_assertEqual({'error', 403, [<<"email">>]}, refusal(?SETTINGS_ONLY, [{<<"email">>, 'null'}]))
     }
    ,{"a refused field refuses the settings sent with it"
     ,?_assertEqual({'error', 403, [<<"password">>]}
                   ,refusal(?SETTINGS_ONLY, [{<<"presence_id">>, <<"1001">>}, {<<"password">>, <<"a-new-password">>}])
                   )
     }
    ].

%% The merge drops a stored null, which the client did not ask for.
stored_null_test() ->
    Context = context(?SETTINGS_ONLY, [{<<"presence_id">>, <<"1001">>}]),
    User = kz_json:set_value(<<"email">>, 'null', cb_context:doc(Context)),
    Checked = cb_users:check_sign_in_fields(?USER_ID, cb_context:set_doc(Context, User)),
    ?assertEqual('success', cb_context:resp_status(Checked)).

%% The system that manages a user keeps its notes in ui_metadata.
metadata_test_() ->
    Metadata = fun(Props) -> [{<<"ui_metadata">>, kz_json:from_list(Props)}] end,
    Refused = {'error', 403, [<<"ui_metadata">>]},
    [{"a token that may only PATCH says which client it is"
     ,?_assertEqual('success', status(?SETTINGS_ONLY, Metadata([{<<"ui">>, <<"other_client">>}, {<<"version">>, <<"2">>}])))
     }
    ,{"and may send back what is there"
     ,?_assertEqual('success', status(?SETTINGS_ONLY, Metadata([{<<"origin">>, <<"example">>}, {<<"ui">>, <<"other_client">>}])))
     }
    ,{"but does not change a note"
     ,?_assertEqual(Refused, refusal(?SETTINGS_ONLY, Metadata([{<<"origin">>, <<"other">>}])))
     }
    ,{"add one"
     ,?_assertEqual(Refused, refusal(?SETTINGS_ONLY, Metadata([{<<"synced_at">>, <<"2099-01-01T00:00:00Z">>}])))
     }
    ,{"remove one"
     ,?_assertEqual(Refused, refusal(?SETTINGS_ONLY, Metadata([{<<"origin">>, 'null'}])))
     }
    ,{"or remove them all"
     ,?_assertEqual(Refused, refusal(?SETTINGS_ONLY, [{<<"ui_metadata">>, 'null'}]))
     }
    ,{"nor with an empty object, which replaces the one it is merged with"
     ,?_assertEqual(Refused, refusal(?SETTINGS_ONLY, Metadata([])))
     }
    ,{"nor with something that is not an object"
     ,?_assertEqual(Refused, refusal(?SETTINGS_ONLY, [{<<"ui_metadata">>, []}]))
     }
    ,{"removing one that is not there changes nothing"
     ,?_assertEqual('success', status(?SETTINGS_ONLY, Metadata([{<<"synced_at">>, 'null'}])))
     }
    ,{"a token that may also POST changes a note"
     ,?_assertEqual('success', status([{?ARGS_SINGLE, [?HTTP_PATCH, ?HTTP_POST]}], Metadata([{<<"origin">>, 'null'}])))
     }
    ].

%% Signing in again gives the user a token with the same restrictions.
own_password_test_() ->
    Own = [{<<"method">>, <<"cb_user_auth">>}, {<<"owner_id">>, ?USER_ID}],
    Patch = [{<<"password">>, <<"a-new-password">>}, {<<"require_password_update">>, 'false'}],
    [{"users signed in with their password may change it"
     ,?_assertEqual('success', status(?SETTINGS_ONLY, Patch, Own, ?ACCOUNT_ID))
     }
    ,{"but not their level"
     ,?_assertEqual({'error', 403, [<<"priv_level">>]}
                   ,refusal(check(?SETTINGS_ONLY, [{<<"priv_level">>, <<"admin">>} | Patch], Own, ?ACCOUNT_ID))
                   )
     }
    ,{"nor another user's password"
     ,?_assertEqual('error', status(?SETTINGS_ONLY, Patch, props:set_value(<<"owner_id">>, <<"other">>, Own), ?ACCOUNT_ID))
     }
    ,{"nor that of a user with the same id in another account"
     ,?_assertEqual('error', status(?SETTINGS_ONLY, Patch, Own, ?AUTH_ACCOUNT_ID))
     }
    ,{"a token that came from elsewhere does not set its user's password"
     ,?_assertEqual('error', status(?SETTINGS_ONLY, Patch, props:set_value(<<"method">>, <<"cb_other_auth">>, Own), ?ACCOUNT_ID))
     }
    ].

%% Any document of the account can be opened by its id.
not_a_user_test_() ->
    ConfigId = <<"configs_callcenter">>,
    {'setup'
    ,fun() ->
             meck:new('kz_datamgr', ['passthrough']),
             meck:expect('kz_datamgr', 'open_cache_doc'
                        ,fun(_Db, Id) ->
                                 Type = case Id of ?USER_ID -> <<"user">>; _ -> <<"account_config">> end,
                                 {'ok', kz_json:from_list([{<<"_id">>, Id}, {<<"pvt_type">>, Type}])}
                         end
                        ),
             meck:new('kapps_config', ['passthrough']),
             meck:expect('kapps_config', 'get_integer', fun(_, _) -> 'undefined' end),
             meck:expect('kapps_config', 'get_is_true', fun(_, _, Default) -> Default end)
     end
    ,fun(_) -> meck:unload() end
    ,[{"a user is found"
      ,?_assertEqual('success', cb_context:resp_status(cb_users:validate_resource(context('undefined', []), ?USER_ID)))
      }
     ,{"another document is not a user"
      ,?_assertEqual(404, cb_context:resp_error_code(cb_users:validate_resource(context('undefined', []), ConfigId)))
      }
     ,{"and cannot be patched as one, whatever the token"
      ,?_assertEqual(404, cb_context:resp_error_code(cb_users:validate(context('undefined', [{<<"first_name">>, <<"a">>}]), ConfigId)))
      }
     ]
    }.

%% A user that could not be loaded keeps the error that says so.
load_error_test() ->
    Context = cb_context:add_system_error('not_found', context(?SETTINGS_ONLY, [{<<"password">>, <<"p">>}])),
    ?assertEqual(Context, cb_users:check_sign_in_fields(?USER_ID, Context)).

status(Rules, Patch) ->
    cb_context:resp_status(check(Rules, Patch)).

status(Rules, Patch, Claims, AuthAccountId) ->
    cb_context:resp_status(check(Rules, Patch, Claims, AuthAccountId)).

refusal(Rules, Patch) ->
    refusal(check(Rules, Patch)).

refusal(Context) ->
    Fields = kz_json:get_first_defined([[<<"fields">>], [<<"forbidden">>, <<"fields">>]], cb_context:resp_data(Context)),
    {cb_context:resp_status(Context), cb_context:resp_error_code(Context), Fields}.

check(Rules, Patch) ->
    cb_users:check_sign_in_fields(?USER_ID, context(Rules, Patch)).

check(Rules, Patch, Claims, AuthAccountId) ->
    cb_users:check_sign_in_fields(?USER_ID, context(Rules, Patch, Claims, AuthAccountId)).

context(Rules, Patch) ->
    context(Rules, Patch, [], ?AUTH_ACCOUNT_ID).

context(Rules, Patch, Claims, AuthAccountId) ->
    User = kz_json:from_list([{<<"_id">>, ?USER_ID}
                             ,{<<"username">>, <<"ann">>}
                             ,{<<"email">>, <<"ann@example.com">>}
                             ,{<<"enabled">>, 'true'}
                             ,{<<"priv_level">>, <<"user">>}
                             ,{<<"ui_metadata">>, kz_json:from_list([{<<"origin">>, <<"example">>}])}
                             ]),
    AuthDoc = kz_json:from_list([{<<"restrictions">>, restrictions(Rules)} | Claims]),
    cb_context:setters(cb_context:new()
                      ,[{fun cb_context:set_auth_account_id/2, AuthAccountId}
                       ,{fun cb_context:set_account_id/2, ?ACCOUNT_ID}
                       ,{fun cb_context:set_req_verb/2, ?HTTP_PATCH}
                       ,{fun cb_context:set_req_nouns/2, [{<<"users">>, [?USER_ID]}, {<<"accounts">>, [?ACCOUNT_ID]}]}
                       ,{fun cb_context:set_auth_doc/2, AuthDoc}
                       ,{fun cb_context:set_req_data/2, kz_json:from_list(Patch)}
                       ,{fun cb_context:set_doc/2, User}
                       ,{fun cb_context:set_resp_status/2, 'success'}
                       ]
                      ).

restrictions('undefined') -> 'undefined';
restrictions(Rules) ->
    Endpoint = kz_json:from_list([{<<"allowed_accounts">>, ?ACCOUNTS_ANY}
                                 ,{<<"rules">>, kz_json:from_list(Rules)}
                                 ]),
    kz_json:from_list([{<<"users">>, [Endpoint]}]).
