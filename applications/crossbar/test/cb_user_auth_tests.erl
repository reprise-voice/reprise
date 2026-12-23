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
