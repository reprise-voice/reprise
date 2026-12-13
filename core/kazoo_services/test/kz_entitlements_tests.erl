-module(kz_entitlements_tests).

-include_lib("eunit/include/eunit.hrl").

account_entitlements_test_() ->
    CapabilityId = kz_binary:rand_hex(5),
    SystemEntitlements = system_entitlements(CapabilityId),

    ResellerEntitlements = account_enrollment(CapabilityId, 'true'),

    AccountEntitlements = kz_json:new(),

    AncestryEntitlements = [ResellerEntitlements, AccountEntitlements],

    AcctCalculatedEntitlements = kz_entitlements:calculate_entitlements(AncestryEntitlements
                                                                       ,kzd_entitlements:capabilities(SystemEntitlements)
                                                                       ),
    ResellerCalculatedEntitlements = kz_entitlements:calculate_entitlements([ResellerEntitlements]
                                                                           ,kzd_entitlements:capabilities(SystemEntitlements)
                                                                           ),

    %% account entitlements
    [{"account has capability", ?_assert(kzd_capability:enabled(kzd_entitlements:capability(AcctCalculatedEntitlements, CapabilityId), 'false'))}
    ,{"account has not enrolled", ?_assert(not kzd_enrollment:enabled(kzd_entitlements:enrollment(AcctCalculatedEntitlements, CapabilityId), 'false'))}
    ,{"account capability is provided by system", ?_assertEqual(<<"system">>, kzd_capability:provided_by(kzd_entitlements:capability(AcctCalculatedEntitlements, CapabilityId)))}

    ,{"reseller has capability", ?_assert(kzd_capability:enabled(kzd_entitlements:capability(ResellerCalculatedEntitlements, CapabilityId), 'false'))}
    ,{"reseller has enrollment", ?_assert(kzd_enrollment:enabled(kzd_entitlements:enrollment(ResellerCalculatedEntitlements, CapabilityId), 'false'))}
    ,{"reseller capability is provided by system", ?_assertEqual(<<"system">>, kzd_capability:provided_by(kzd_entitlements:capability(ResellerCalculatedEntitlements, CapabilityId)))}
    ].

disabled_capability_test_() ->
    CapabilityId = kz_binary:rand_hex(5),
    SystemEntitlements = system_entitlements(CapabilityId, 'false'),

    ResellerEntitlements = account_enrollment(CapabilityId, 'true'),

    AccountEntitlements = kz_json:new(),

    AncestryEntitlements = [ResellerEntitlements, AccountEntitlements],

    AcctCalculatedEntitlements = kz_entitlements:calculate_entitlements(AncestryEntitlements
                                                                       ,kzd_entitlements:capabilities(SystemEntitlements)
                                                                       ),

    ResellerCalculatedEntitlements = kz_entitlements:calculate_entitlements([ResellerEntitlements]
                                                                           ,kzd_entitlements:capabilities(SystemEntitlements)
                                                                           ),

    %% account entitlements
    [{"account has no capability", ?_assert(not kzd_capability:enabled(kzd_entitlements:capability(AcctCalculatedEntitlements, CapabilityId), 'false'))}
    ,{"account has no enrollment", ?_assert(not kzd_enrollment:enabled(kzd_entitlements:enrollment(AcctCalculatedEntitlements, CapabilityId), 'false'))}

    ,{"reseller has no capability", ?_assert(not kzd_capability:enabled(kzd_entitlements:capability(ResellerCalculatedEntitlements, CapabilityId), 'false'))}
    ,{"reseller has no enrollment", ?_assert(not kzd_enrollment:enabled(kzd_entitlements:enrollment(ResellerCalculatedEntitlements, CapabilityId), 'false'))}
    ].

reseller_disabled_entitlements_test_() ->
    CapabilityId = kz_binary:rand_hex(5),
    SystemEntitlements = system_entitlements(CapabilityId),

    ResellerEntitlements = account_enrollment(CapabilityId, 'false'),

    AccountEntitlements = kz_json:new(),

    AncestryEntitlements = [ResellerEntitlements, AccountEntitlements],

    AcctCalculatedEntitlements = kz_entitlements:calculate_entitlements(AncestryEntitlements
                                                                       ,kzd_entitlements:capabilities(SystemEntitlements)
                                                                       ),

    ResellerCalculatedEntitlements = kz_entitlements:calculate_entitlements([ResellerEntitlements]
                                                                           ,kzd_entitlements:capabilities(SystemEntitlements)
                                                                           ),
    %% account entitlements
    [{"account has no capability", ?_assert(not kzd_capability:enabled(kzd_entitlements:capability(AcctCalculatedEntitlements, CapabilityId), 'false'))}
    ,{"account has no enrollment", ?_assert(not kzd_enrollment:enabled(kzd_entitlements:enrollment(AcctCalculatedEntitlements, CapabilityId), 'false'))}

    ,{"reseller has capability", ?_assert(kzd_capability:enabled(kzd_entitlements:capability(ResellerCalculatedEntitlements, CapabilityId), 'false'))}
    ,{"reseller has no enrollment", ?_assert(not kzd_enrollment:enabled(kzd_entitlements:enrollment(ResellerCalculatedEntitlements, CapabilityId), 'false'))}
    ].

ancestors_test_() ->
    Master = kz_binary:rand_hex(16),
    Reseller = kz_binary:rand_hex(16),
    [{"the master account has no ancestors", ?_assertEqual([], kz_entitlements:ancestors([]))}
    ,{"a child of the master folds no ancestors", ?_assertEqual([], kz_entitlements:ancestors([Master]))}
    ,{"the master is left out of a deeper tree", ?_assertEqual([Reseller], kz_entitlements:ancestors([Master, Reseller]))}
    ].

master_entitlements_test_() ->
    CapabilityId = kz_binary:rand_hex(5),
    SystemCapabilities = kzd_entitlements:capabilities(system_entitlements(CapabilityId)),

    %% what entitlements/1 folds for the master: its (empty) ancestors,
    %% then its own entitlements
    Enrolled = kz_entitlements:calculate_entitlements(kz_entitlements:ancestors([]) ++ [account_enrollment(CapabilityId, 'true')]
                                                     ,SystemCapabilities
                                                     ),
    NotEnrolled = kz_entitlements:calculate_entitlements(kz_entitlements:ancestors([]) ++ [kz_json:new()]
                                                        ,SystemCapabilities
                                                        ),

    [{"the master has the system's capability", ?_assert(kzd_capability:enabled(kzd_entitlements:capability(Enrolled, CapabilityId), 'false'))}
    ,{"the master's enrollment stands", ?_assert(kzd_enrollment:enabled(kzd_entitlements:enrollment(Enrolled, CapabilityId), 'false'))}
    ,{"a master that has not enrolled still has the capability", ?_assert(kzd_capability:enabled(kzd_entitlements:capability(NotEnrolled, CapabilityId), 'false'))}
    ,{"a master that has not enrolled is not enrolled", ?_assert(not kzd_enrollment:enabled(kzd_entitlements:enrollment(NotEnrolled, CapabilityId), 'false'))}
    ].

system_entitlements(CapabilityId) ->
    system_entitlements(CapabilityId, 'true').

system_entitlements(CapabilityId, Enabled) ->
    kz_json:set_values([{[<<"capabilities">>, CapabilityId, <<"enabled">>], Enabled}
                       ,{[<<"capabilities">>, CapabilityId, <<"provided_by">>], <<"system">>}
                       ]
                      ,kz_json:new()
                      ).

account_enrollment(CapabilityId, Enrolled) ->
    kz_json:set_value([<<"enrollments">>, CapabilityId, <<"enabled">>], Enrolled, kz_json:new()).
