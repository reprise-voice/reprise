%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, 2600Hz
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(bh_object_tests).

-include_lib("eunit/include/eunit.hrl").

-define(ACCOUNT_ID, <<"6f3b2a1c9d8e7f6a5b4c3d2e1f0a9b8c">>).

modb(Year, Month) ->
    kazoo_modb:get_modb(?ACCOUNT_ID, Year, Month).

account_modbs_test_() ->
    MODBs = bh_object:account_modbs(?ACCOUNT_ID, {2026, 12, 2}),
    [?_assertEqual(14, length(MODBs))
    ,?_assert(lists:member(modb(2025, 12), MODBs))
    ,?_assert(lists:member(modb(2026, 11), MODBs))
    ,?_assert(lists:member(modb(2026, 12), MODBs))
    ,?_assert(lists:member(modb(2027, 1), MODBs))
    ,?_assertNot(lists:member(modb(2025, 11), MODBs))
    ,?_assertNot(lists:member(modb(2027, 2), MODBs))
    ].

account_modbs_january_test_() ->
    MODBs = bh_object:account_modbs(?ACCOUNT_ID, {2027, 1, 15}),
    [?_assert(lists:member(modb(2026, 1), MODBs))
    ,?_assert(lists:member(modb(2027, 2), MODBs))
    ,?_assertEqual(14, length(lists:usort(MODBs)))
    ].
