%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(cb_phone_numbers_auth_tests).

-include_lib("eunit/include/eunit.hrl").
-include("crossbar.hrl").

%% Only the number search may be used without a token. Every other path under
%% `phone_numbers' needs one, `prefix' included.
without_a_token_test_() ->
    [{"the number search is open"
     ,?_assertEqual({'true', 'true'}, open([]))
     }
     | [{"not open: " ++ binary_to_list(Path)
        ,?_assertEqual({'false', 'false'}, open([Path]))
        }
        || Path <- [<<"prefix">>, <<"locality">>, <<"check">>, <<"+14155550100">>]
       ]
    ].

open(PathTokens) ->
    Context = cb_context:setters(cb_context:new()
                                ,[{fun cb_context:set_req_verb/2, ?HTTP_GET}
                                 ,{fun cb_context:set_req_nouns/2, [{<<"phone_numbers">>, PathTokens}]}
                                 ]),
    {cb_phone_numbers:authenticate(Context), cb_phone_numbers:authorize(Context)}.
