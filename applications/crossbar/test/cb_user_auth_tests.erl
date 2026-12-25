%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(cb_user_auth_tests).

-include_lib("eunit/include/eunit.hrl").

%% An impersonation token names the one who logged in, however many users
%% they went through to get it.
original_auth_test_() ->
    LoggedIn = [{<<"account_id">>, <<"admin_account">>}
               ,{<<"owner_id">>, <<"admin">>}
               ],
    Impersonating = [{<<"account_id">>, <<"sub_account">>}
                    ,{<<"owner_id">>, <<"sub_admin">>}
                    ,{<<"original_account_id">>, <<"admin_account">>}
                    ,{<<"original_owner_id">>, <<"admin">>}
                    ],
    ByApiKey = [{<<"account_id">>, <<"sub_account">>}
               ,{<<"owner_id">>, <<"sub_admin">>}
               ,{<<"original_account_id">>, <<"admin_account">>}
               ],
    [{"a login stands for itself"
     ,?_assertEqual({<<"admin_account">>, <<"admin">>}, original_auth(LoggedIn))
     }
    ,{"a second impersonation still names the one who logged in"
     ,?_assertEqual({<<"admin_account">>, <<"admin">>}, original_auth(Impersonating))
     }
    ,{"an account that came in with its API key has no user to name, and gets nobody else's"
     ,?_assertEqual({<<"admin_account">>, 'undefined'}, original_auth(ByApiKey))
     }
    ].

original_auth(Claims) ->
    AuthDoc = kz_json:from_list(Claims),
    AccountId = kz_json:get_ne_binary_value(<<"account_id">>, AuthDoc),
    cb_user_auth:original_auth(cb_context:set_auth_doc(cb_context:set_auth_account_id(cb_context:new(), AccountId), AuthDoc)).

-define(ACCOUNT_ID, <<"c959c8f96db9891f99e6f655d1aeb503">>).
-define(USER_ID, <<"0f3b1e3c0a5d4d0f8d1c2b3a49586776">>).

%% A password reset ends in a cb_user_auth token, so a user another application
%% signs in gets none.
reset_test_() ->
    Elsewhere = [{<<"ui_metadata">>, kz_json:from_list([{<<"origin">>, <<"example">>}])}],
    OtherOrigin = [{<<"ui_metadata">>, kz_json:from_list([{<<"origin">>, <<"voip">>}])}],
    [{"a user gets a reset", ?_assertEqual({'found', 'found'}, reset([], [<<"cb_example_auth">>]))}
    ,{"one another application signs in does not", ?_assertEqual({'not_found', 'not_found'}, reset(Elsewhere, [<<"cb_example_auth">>]))}
    ,{"an origin that signs nobody in does not matter", ?_assertEqual({'found', 'found'}, reset(OtherOrigin, [<<"cb_example_auth">>]))}
    ,{"nor does one whose method is not listed", ?_assertEqual({'found', 'found'}, reset(Elsewhere, []))}
    ].

%% Asks for a reset, then uses one that was sent.
reset(UserProps, Methods) ->
    User = kz_json:from_list([{<<"_id">>, ?USER_ID}
                             ,{<<"pvt_type">>, <<"user">>}
                             ,{<<"username">>, <<"ann">>}
                              | UserProps
                             ]),
    meck:new(['kz_datamgr', 'kazoo_modb', 'crossbar_auth', 'kapps_config'], ['passthrough']),
    meck:expect('kapps_config', 'get_integer', fun(_, _, Default) -> Default end),
    meck:expect('crossbar_auth', 'external_auth_methods', fun() -> Methods end),
    meck:expect('crossbar_auth', 'log_failed_auth', fun(_, _, _, _) -> 'ok' end),
    meck:expect('crossbar_auth', 'log_failed_auth', fun(_, _, _, _, _) -> 'ok' end),
    meck:expect('kz_datamgr', 'get_results', fun(_, _, _) -> {'ok', [kz_json:from_list([{<<"doc">>, User}])]} end),
    meck:expect('kz_datamgr', 'open_cache_doc', fun(_, _) -> {'ok', User} end),
    meck:expect('kz_datamgr', 'open_cache_doc', fun(_, _, _) -> {'ok', User} end),
    meck:expect('kazoo_modb', 'open_doc'
               ,fun(_, _) -> {'ok', kz_json:from_list([{<<"pvt_userid">>, ?USER_ID}, {<<"pvt_created">>, kz_time:now_s()}])} end
               ),
    try {asked(), used()}
    after meck:unload()
    end.

asked() ->
    Req = kz_json:from_list([{<<"username">>, <<"ann">>}]),
    Context = cb_user_auth:maybe_load_user_doc_by_username(?ACCOUNT_ID, cb_context:set_doc(cb_context:new(), Req)),
    'success' = cb_context:resp_status(Context),
    %% without a database no email is sent, and the response does not say so
    case cb_context:db_name(Context) of
        'undefined' -> 'not_found';
        ?ACCOUNT_ID -> 'found'
    end.

used() ->
    ResetId = cb_user_auth:reset_id(kazoo_modb:get_modb(?ACCOUNT_ID, 2026, 12)),
    Context = cb_context:setters(cb_context:new()
                                ,[{fun cb_context:set_req_nouns/2, [{<<"user_auth">>, [<<"recovery">>]}]}
                                 ,{fun cb_context:set_req_data/2, kz_json:from_list([{<<"reset_id">>, ResetId}])}
                                 ,{fun cb_context:set_resp_status/2, 'success'}
                                 ]
                                ),
    case cb_context:resp_status(cb_user_auth:maybe_load_user_doc_via_reset_id(Context)) of
        'success' -> 'found';
        'error' -> 'not_found'
    end.
