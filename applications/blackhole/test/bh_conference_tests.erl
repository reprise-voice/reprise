%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2027, Vonix LLC
%%% @doc Who may subscribe to a conference.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(bh_conference_tests).

-include_lib("eunit/include/eunit.hrl").

-define(ACCOUNT, <<"6f3b2a1c9d8e7f6a5b4c3d2e1f0a9b8c">>).
-define(MASTER, <<"0a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d">>).
-define(CONFERENCE, <<"c0nf3r3nc3">>).

authorize_test_() ->
    {'setup'
    ,fun() ->
             meck:new('kzd_accounts', ['passthrough']),
             meck:expect('kzd_accounts', 'is_superduper_admin', fun(AccountId) -> AccountId =:= ?MASTER end)
     end
    ,fun(_) -> meck:unload() end
    ,fun(_) ->
             [{"a command does not say whose conference it is for"
              ,[?_assertNot(authorized(?ACCOUNT, [<<"command">>, Id])) || Id <- [?CONFERENCE, <<"*">>, <<"#">>]]
              }
             ,[?_assert(authorized(?MASTER, [<<"command">>, Id])) || Id <- [?CONFERENCE, <<"*">>, <<"#">>]]
             ,?_assert(authorized(?ACCOUNT, [<<"event">>, <<"add-member">>, ?CONFERENCE, <<"*">>]))
             ,{"nor does an event for all conferences of an account"
              ,[?_assertNot(authorized(?ACCOUNT, [<<"event">>, <<"add-member">>, Id, <<"*">>]))
                || Id <- [<<"*">>, <<"#">>]
               ]
              }
             ,[?_assert(authorized(?MASTER, [<<"event">>, <<"add-member">>, Id, <<"*">>]))
               || Id <- [<<"*">>, <<"#">>]
              ]
             ]
     end
    }.

authorized(AuthAccountId, Keys) ->
    Context = bh_context:set_auth_account_id(bh_context:new(), AuthAccountId),
    bh_context:success(bh_conference:authorize(Context, #{account_id => AuthAccountId, keys => Keys})).
