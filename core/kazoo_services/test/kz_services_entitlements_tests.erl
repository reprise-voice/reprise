-module(kz_services_entitlements_tests).

-include_lib("eunit/include/eunit.hrl").

-define(CAP, <<"attendant">>).
-define(OTHER, <<"queues">>).

from_plans_test_() ->
    NoOverrides = kz_json:new(),
    [{"no plans leave the account's own enrollments alone"
     ,?_assertEqual('undefined', kz_services_entitlements:from_plans([]))
     }
    ,{"a plan that does not mention entitlements does too"
     ,?_assertEqual('undefined', from_plans([{priced_plan(), NoOverrides}]))
     }
    ,{"overrides do not make a plan without entitlements list any"
     ,?_assertEqual('undefined', from_plans([{priced_plan(), entitlements(?CAP, 'true')}]))
     }
    ,{"a plan with empty entitlements gives nothing"
     ,?_assertEqual([], enrolled([{plan([]), NoOverrides}]))
     }
    ,{"a plan gives what it lists"
     ,?_assertEqual([?CAP], enrolled([{plan([{?CAP, 'true'}, {?OTHER, 'false'}]), NoOverrides}]))
     }
    ,{"two plans give what either gives"
     ,?_assertEqual([?CAP, ?OTHER]
                   ,enrolled([{plan([{?CAP, 'true'}, {?OTHER, 'false'}]), NoOverrides}
                             ,{plan([{?CAP, 'false'}, {?OTHER, 'true'}]), NoOverrides}
                             ])
                   )
     }
    ,{"a priced plan beside one with entitlements takes nothing away"
     ,?_assertEqual([?CAP], enrolled([{plan([{?CAP, 'true'}]), NoOverrides}
                                     ,{priced_plan(), NoOverrides}
                                     ]))
     }
    ,{"an override adds a capability"
     ,?_assertEqual([?CAP], enrolled([{plan([]), entitlements(?CAP, 'true')}]))
     }
    ,{"an override takes a capability away"
     ,?_assertEqual([], enrolled([{plan([{?CAP, 'true'}]), entitlements(?CAP, 'false')}]))
     }
    ].

planned_entitlements_test_() ->
    Own = own_enrollment('true'),
    [{"without a plan the account's own enrollment stands"
     ,?_assert(is_enrolled(Own, 'undefined'))
     }
    ,{"an account cannot enroll itself in what its plan leaves out"
     ,?_assertNot(is_enrolled(Own, kz_json:new()))
     }
    ,{"a plan enrolls an account that turned the capability off itself"
     ,?_assert(is_enrolled(own_enrollment('false'), kz_services_entitlements:from_plans([{plan([{?CAP, 'true'}]), kz_json:new()}])))
     }
    ,{"a reseller's overlay wins over the account's own enrollment"
     ,?_assert(is_enrolled(own_enrollment('false'), Own, 'undefined'))
     }
    ,{"a reseller's overlay does not enroll an account in what its plan leaves out"
     ,?_assertNot(is_enrolled(kz_json:new(), Own, kz_json:new()))
     }
    ,{"a capability the plan leaves out is still one the account could have"
     ,?_assert(kzd_entitlements:is_capable(calculate(Own, kz_json:new()), ?CAP))
     }
    ].

is_enrolled(Own, PlanEnrollments) ->
    is_enrolled(Own, kz_json:new(), PlanEnrollments).

is_enrolled(Own, Overlay, PlanEnrollments) ->
    kzd_entitlements:is_enrolled(calculate(Own, Overlay, PlanEnrollments), ?CAP).

calculate(Own, PlanEnrollments) ->
    calculate(Own, kz_json:new(), PlanEnrollments).

calculate(Own, Overlay, PlanEnrollments) ->
    Capabilities = kz_json:from_list_recursive([{?CAP, [{<<"enabled">>, 'true'}]}]),
    kz_entitlements:calculate_entitlements([kz_entitlements:planned_entitlements(Own, Overlay, PlanEnrollments)], Capabilities).

own_enrollment(Enabled) ->
    kz_json:set_value([<<"enrollments">>, ?CAP, <<"enabled">>], Enabled, kz_json:new()).

from_plans(Plans) ->
    kz_services_entitlements:from_plans(Plans).

enrolled(Plans) ->
    lists:sort([Id || {Id, Enrollment} <- kz_json:to_proplist(from_plans(Plans))
                          ,kz_json:is_true(<<"enabled">>, Enrollment)
               ]).

plan(Entitlements) ->
    lists:foldl(fun({Id, Enabled}, Plan) ->
                        kz_json:set_value([<<"entitlements">>, Id, <<"enabled">>], Enabled, Plan)
                end
               ,kz_json:set_value(<<"entitlements">>, kz_json:new(), kz_json:new())
               ,Entitlements
               ).

priced_plan() ->
    kz_json:set_value([<<"plan">>, <<"devices">>, <<"sip_device">>, <<"rate">>], 1, kz_json:new()).

entitlements(Id, Enabled) ->
    kz_json:set_value([<<"entitlements">>, Id, <<"enabled">>], Enabled, kz_json:new()).
