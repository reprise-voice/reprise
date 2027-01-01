%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2027, Vonix LLC
%%% @doc Which fax events there are to subscribe to.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(bh_fax_tests).

-include_lib("eunit/include/eunit.hrl").

validate_test_() ->
    [[?_assert(valid([<<"object">>, Action]))
      || Action <- [<<"*">>, <<"doc_created">>, <<"doc_edited">>, <<"doc_deleted">>]
     ]
    ,{"the broker takes it for `doc_created', and its events have that name"
     ,?_assertNot(valid([<<"object">>, <<"created">>]))
     }
    ,?_assert(valid([<<"status">>, <<"f4x">>]))
    ,?_assertNot(valid([<<"status">>]))
    ].

valid(Keys) ->
    bh_context:success(bh_fax:validate(bh_context:new(), #{keys => Keys})).
