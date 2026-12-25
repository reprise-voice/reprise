%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, 2600Hz
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(cb_service_plans_tests).

-include_lib("eunit/include/eunit.hrl").

-define(VENDOR_ID, <<"vendor">>).

summarize_test_() ->
    [{"a row has what a list needs and no prices"
     ,?_assertEqual([{<<"entitlements">>, {[{<<"attendant">>, {[{<<"enabled">>, 'true'}]}}]}}
                    ,{<<"id">>, <<"plan">>}
                    ,{<<"name">>, <<"Business">>}
                    ]
                   ,row([{<<"_id">>, <<"plan">>}
                        ,{<<"name">>, <<"Business">>}
                        ,{<<"entitlements">>, kz_json:from_list_recursive([{<<"attendant">>, [{<<"enabled">>, 'true'}]}])}
                        ,{<<"plan">>, kz_json:from_list([{<<"users">>, kz_json:new()}])}
                        ])
                   )
     }
    ,{"a plan that turns on nothing is told apart from one that does not say"
     ,[?_assertEqual({[]}, props:get_value(<<"entitlements">>, row([{<<"entitlements">>, kz_json:new()}])))
      ,?_assertEqual('undefined', props:get_value(<<"entitlements">>, row([{<<"name">>, <<"Fax">>}])))
      ]
     }
    ].

assigned_accounts_test_() ->
    Rows = [assignment(<<"ours">>, ?VENDOR_ID)
           ,assignment(<<"theirs">>, <<"other_vendor">>)
           ,assignment(<<"unsaid">>, 'undefined')
           ],
    [{"another reseller's plan with the same id is not ours, and one with no vendor is counted"
     ,?_assertEqual([<<"ours">>, <<"unsaid">>], cb_service_plans:assigned_accounts(Rows, ?VENDOR_ID))
     }
    ].

has_object_on_plan_test_() ->
    On = fun(Plans) -> cb_service_plans:has_object_on_plan([kz_json:from_list_recursive([{<<"value">>, Plans}])], <<"plan">>, ?VENDOR_ID) end,
    [{"a device on the plan holds it back, whether or not it names the vendor"
     ,[?_assert(On([{<<"plan">>, [{<<"vendor_id">>, ?VENDOR_ID}]}]))
      ,?_assert(On([{<<"plan">>, [{<<"overrides">>, [{<<"a">>, 1}]}]}]))
      ]
     }
    ,{"a device on another plan, or on another vendor's, does not"
     ,[?_assertNot(On([{<<"other">>, [{<<"vendor_id">>, ?VENDOR_ID}]}]))
      ,?_assertNot(On([{<<"plan">>, [{<<"vendor_id">>, <<"other_vendor">>}]}]))
      ,?_assertNot(cb_service_plans:has_object_on_plan([], <<"plan">>, ?VENDOR_ID))
      ]
     }
    ].

only_superduper_admins_test_() ->
    [{"a reseller does not reach the plans in its own account"
     ,?_assertNot(cb_service_plans:is_allowed(request(?VENDOR_ID, 'false')))
     }
    ,{"a superduper admin has to name an account"
     ,?_assertNot(cb_service_plans:is_allowed(request('undefined', 'true')))
     }
    ].

request(AccountId, IsSuperDuper) ->
    cb_context:setters(cb_context:new()
                      ,[{fun cb_context:set_account_id/2, AccountId}
                       ,{fun cb_context:set_auth_account_id/2, ?VENDOR_ID}
                       ,{fun cb_context:set_is_superduper_admin/2, IsSuperDuper}
                       ]).

row(Props) ->
    [Row] = cb_service_plans:summarize(kz_json:from_list([{<<"doc">>, kz_json:from_list(Props)}]), []),
    lists:sort(kz_json:to_proplist(Row)).

assignment(AccountId, VendorId) ->
    Value = kz_json:from_list(props:filter_undefined([{<<"vendor_id">>, VendorId}])),
    kz_json:from_list([{<<"id">>, AccountId}, {<<"value">>, Value}]).
