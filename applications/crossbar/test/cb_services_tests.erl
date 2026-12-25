%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, 2600Hz
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(cb_services_tests).

-include_lib("eunit/include/eunit.hrl").

available_test_() ->
    Listed = [{<<"id">>, <<"plan">>}, {<<"name">>, <<"Business">>}],
    Entitlements = [{<<"attendant">>, [{<<"enabled">>, 'true'}]}],
    Doc = [{<<"_id">>, <<"plan">>}
          ,{<<"name">>, <<"Business">>}
          ,{<<"entitlements">>, Entitlements}
          ,{<<"plan">>, [{<<"users">>, [{<<"user">>, [{<<"rate">>, 20}]}]}]}
          ],
    [{"a customer sees what a plan turns on and not what it costs"
     ,?_assertEqual(kz_json:from_list_recursive([{<<"entitlements">>, Entitlements} | Listed])
                   ,kz_json:from_list(lists:sort(kz_json:to_proplist(row([{<<"value">>, Listed}, {<<"doc">>, Doc}]))))
                   )
     }
    ,{"without the documents the row is the listing's"
     ,?_assertEqual(kz_json:from_list(Listed), row([{<<"value">>, Listed}]))
     }
    ,{"a customer cannot go around the mapper"
     ,[?_assert(props:is_true(Option, cb_services:available_options('false')))
       || Option <- ['no_filter', 'no_fields', 'unchunkable']
      ]
     }
    ].

row(Props) ->
    [Row] = cb_services:summarize_available_view_results(kz_json:from_list_recursive(Props), []),
    Row.
