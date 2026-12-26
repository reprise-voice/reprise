%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2016-2026, 2600Hz
%%% (C) 2026, Vonix LLC
%%% @doc Tests for the Telnyx API v2 carrier and its providers.
%%%
%%% The request shapes for searches, orders and CNAM are asserted inside the
%%% `-ifdef(TEST)' clauses of {@link knm_telnyx2_util}: reaching a fixture at
%%% all means the module sent the method, path, filters and body that Telnyx
%%% documents. What follows checks the behaviour built on top of that.
%%%
%%% E911 changes a number over several requests, so those tests run against the
%%% small stand-in for Telnyx at the end of this module.
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_telnyx2_tests).

-include_lib("eunit/include/eunit.hrl").
-include("../src/knm.hrl").

-export([db_dependant/0]).

-define(ORDER_ID, <<"12ade33a-21c0-473b-b055-b3c836e1c292">>).
-define(NUMBER_ID, "1293384261075731499").

knm_number_test_() ->
    knm_test_util:start_db(fun db_dependant/0).

db_dependant() ->
    [api()
    ,acquire_number()
    ,cnam()
    ,e911_registered()
    ,e911_changed()
    ,e911_removed()
    ,e911_removed_slowly()
    ,e911_provisioning()
    ,e911_provisioning_failed()
    ,e911_pending_failed()
    ,e911_refused()
    ,e911_suggested()
    ,e911_unclear_reply()
    ,e911_not_carried()
    ,e911_dry_run()
    ,e911_providers()
    ].

api() ->
    Options = [{'account_id', ?RESELLER_ACCOUNT_ID}
              ,{'carriers', [<<"knm_telnyx2">>]}
              ,{'query_id', <<"QID">>}
              ],
    {'setup'
    ,fun () -> {'ok', Pid} = knm_search:start_link(), Pid end
    ,fun gen_server:stop/1
    ,fun (_ReturnOfSetup) ->
             [find_numbers(Options)
             ,find_numbers_by_e164_prefix(Options)
             ,find_international_numbers(Options)
             ]
     end
    }.

find_numbers(Options0) ->
    [[{"Verify found numbers"
      ,?_assertEqual(Limit, length(Results))
      }
     ,{"Verify results match queried prefix"
      ,?_assertEqual('true', lists:all(matcher(<<"+1">>, Prefix), Results))
      }
     ]
     || {Prefix, Limit} <- [{<<"301359">>, 5}
                           ,{<<"800">>, 2}
                           ],
        Options <- [[{'quantity', Limit}
                    ,{'prefix', Prefix}
                     | Options0
                    ]],
        Results <- [knm_search:find(Options)]
    ].

%% Crossbar documents `prefix' as either `800' or `+1800'. Local searches have a
%% fixture of their own, so finding 800 numbers means toll-free was asked for.
find_numbers_by_e164_prefix(Options0) ->
    Prefix = <<"+1800">>,
    Results = knm_search:find([{'quantity', 2}, {'prefix', Prefix} | Options0]),
    [{"Verify found numbers"
     ,?_assertEqual(2, length(Results))
     }
    ,{"Verify results are toll-free"
     ,?_assertEqual('true', lists:all(matcher(<<>>, Prefix), Results))
     }
    ].

find_international_numbers(Options0) ->
    Country = <<"GB">>,
    [[{"Verify found numbers"
      ,?_assertEqual(Limit, length(Results))
      }
      %% unlike v1, v2 returns real E.164 numbers for an international search
      %% rather than bare prefixes needing to be padded out
     ,{"Verify results match queried prefix"
      ,?_assertEqual('true', lists:all(matcher(<<"+44">>, Prefix), Results))
      }
     ]
     || {Prefix, Limit} <- [{<<"1">>, 2}
                           ],
        Options <- [[{'country', Country}
                    ,{'quantity', Limit}
                    ,{'prefix', Prefix}
                     | Options0
                    ]],
        Results <- [knm_search:find(Options)]
    ].

matcher(Dialcode, Prefix) ->
    fun (Result) ->
            Num = <<Dialcode/binary, Prefix/binary>>,
            Size = byte_size(Num),
            case kz_json:get_value(<<"number">>, Result) of
                <<Num:Size/binary, _/binary>> -> 'true';
                _Else -> 'false'
            end
    end.

%%------------------------------------------------------------------------------
%% @doc A v2 order comes back `pending' and has to be polled until it settles.
%% @end
%%------------------------------------------------------------------------------
acquire_number() ->
    Num = ?TEST_TELNYX2_NUM,
    PN = knm_phone_number:from_number(Num),
    Result = knm_telnyx2:acquire_number(PN),
    [{"Verify number is still the one inputed"
     ,?_assertEqual(Num, knm_phone_number:number(Result))
     }
    ,{"Verify the settled order id is kept on the number"
     ,?_assertEqual(?ORDER_ID
                   ,kz_json:get_ne_binary_value(<<"order_id">>, knm_phone_number:carrier_data(Result))
                   )
     }
    ].

%%------------------------------------------------------------------------------
%% @doc Both halves of CNAM go out as one `PATCH …/voice'.
%% @end
%%------------------------------------------------------------------------------
cnam() ->
    CNAM = kz_json:from_list(
             [{?CNAM_INBOUND_LOOKUP, 'true'}
             ,{?CNAM_DISPLAY_NAME, <<"my CNAM">>}
             ]),
    PN1 = knm_telnyx2_cnam:save(in_service(kz_json:from_list([{?FEATURE_CNAM, CNAM}]))),
    PN2 = knm_telnyx2_cnam:save(reset_doc(PN1, kz_json:new())),
    PN3 = knm_telnyx2_cnam:delete(PN1),
    %% Telnyx only accepts alphanumerics and spaces, capped at 15 characters;
    %% knm_telnyx2_util asserts on what actually goes out
    Unruly = <<"Wile E. Coyote, Super-Genius">>,
    Unruly1 = knm_telnyx2_cnam:save(
                in_service(
                  kz_json:from_list(
                    [{?FEATURE_CNAM, kz_json:from_list([{?CNAM_DISPLAY_NAME, Unruly}])}]))),
    [{"Verify inbound CNAM is activated"
     ,?_assertEqual('true', is_cnam_activated(PN1))
     }
    ,{"Verify outbound CNAM is set"
     ,?_assertEqual(<<"my CNAM">>, cnam_name(PN1))
     }
    ,{"Verify inbound CNAM is deactivated once removed from the doc"
     ,?_assertEqual('false', is_cnam_activated(PN2))
     }
    ,{"Verify outbound CNAM is reset once removed from the doc"
     ,?_assertEqual('undefined', cnam_name(PN2))
     }
    ,{"Verify deleting the number clears every CNAM feature"
     ,?_assertEqual([], knm_phone_number:features_list(PN3))
     }
    ,{"Verify the display name Kazoo stores is left as the user typed it"
     ,?_assertEqual(Unruly, cnam_name(Unruly1))
     }
    ].

is_cnam_activated(PN) ->
    kz_json:is_true(?CNAM_INBOUND_LOOKUP, knm_phone_number:feature(PN, ?FEATURE_CNAM_INBOUND)).

cnam_name(PN) ->
    Outbound = knm_phone_number:feature(PN, ?FEATURE_CNAM_OUTBOUND),
    kz_json:get_ne_binary_value(?CNAM_DISPLAY_NAME, Outbound).

%%------------------------------------------------------------------------------
%% @doc E911 is a create-address then arm-the-number pair.
%% @end
%%------------------------------------------------------------------------------
e911_registered() ->
    telnyx(#{}),
    {'ok', PN} = save(in_service(e911_doc(marina()))),
    [_Lookup, {'post', ["addresses"], Address}, Arm] = requests(),

    telnyx(#{}),
    Quebec = kz_json:from_list([{?E911_STREET1, <<"12-34 1/2 rue Sainte-Hélène"/utf8>>}
                               ,{?E911_STREET2, <<" Apt. #5 ">>}
                               ,{?E911_CITY, <<"Montréal"/utf8>>}
                               ,{?E911_STATE, <<"qc">>}
                               ,{?E911_ZIP, <<"H2Y 1C6">>}
                               ,{?E911_COUNTRY, <<"CA">>}
                               ,{?E911_NAME, <<"Chez Reprise">>}
                               ]),
    {'ok', _} = save(in_service(e911_doc(Quebec))),
    [_, {'post', ["addresses"], QuebecAddress}, _] = requests(),

    [{"Verify feature is properly set"
     ,?_assert(kz_json:are_equal(marina(), e911_feature(PN)))
     }
    ,{"Verify we are keeping track of the address"
     ,?_assertEqual(<<"address1">>, address_id(PN))
     }
    ,{"Verify the address is sent the way Telnyx names it"
     ,?_assertEqual([{<<"administrative_area">>, <<"CA">>}
                    ,{<<"business_name">>, ?E911_NAME_DEFAULT}
                    ,{<<"country_code">>, <<"US">>}
                    ,{<<"customer_reference">>, ?TEST_TELNYX2_NUM}
                    ,{<<"locality">>, <<"San Francisco">>}
                    ,{<<"postal_code">>, <<"94123">>}
                    ,{<<"street_address">>, <<"301 Marina Blvd.">>}
                    ]
                   ,lists:sort(kz_json:to_proplist(Address))
                   )
     }
    ,{"Verify the number is armed with it"
     ,?_assertEqual({'arm', <<"address1">>}, Arm)
     }
    ,{"Verify an address is sent as it was entered, in its own country"
     ,?_assertEqual([{<<"administrative_area">>, <<"QC">>}
                    ,{<<"business_name">>, <<"Chez Reprise">>}
                    ,{<<"country_code">>, <<"CA">>}
                    ,{<<"customer_reference">>, ?TEST_TELNYX2_NUM}
                    ,{<<"extended_address">>, <<"Apt. #5">>}
                    ,{<<"locality">>, <<"Montréal"/utf8>>}
                    ,{<<"postal_code">>, <<"H2Y 1C6">>}
                    ,{<<"street_address">>, <<"12-34 1/2 rue Sainte-Hélène"/utf8>>}
                    ]
                   ,lists:sort(kz_json:to_proplist(QuebecAddress))
                   )
     }
    ].

e911_changed() ->
    PN = registered(marina()),
    {'ok', Same} = save(reset_doc(PN, e911_doc(marina()))),
    Notified = kz_json:set_value(<<"notification_contact_emails">>, [<<"desk@example.com">>], marina()),
    {'ok', Notify} = save(reset_doc(PN, e911_doc(Notified))),
    QuietRequests = requests(),
    {'ok', Moved} = save(reset_doc(PN, e911_doc(market()))),

    %% set by another provider, so Telnyx was never told
    telnyx(#{}),
    Foreign = knm_providers:activate_feature(in_service(e911_doc(marina())), {?FEATURE_E911, marina()}),
    {'ok', Adopted} = save(Foreign),

    [{"Verify an unchanged address is left alone"
     ,?_assert(kz_json:are_equal(marina(), e911_feature(Same)))
     }
    ,{"Verify what Telnyx is not told is still saved"
     ,?_assert(kz_json:are_equal(Notified, e911_feature(Notify)))
     }
    ,{"Verify neither of those reached Telnyx"
     ,?_assertEqual([], QuietRequests)
     }
    ,{"Verify moving to a new address updates the feature"
     ,?_assert(kz_json:are_equal(market(), e911_feature(Moved)))
     }
    ,{"Verify moving to a new address repoints the number at the new one"
     ,?_assertEqual(<<"address2">>, address_id(Moved))
     }
    ,{"Verify only the address id is left in the carrier data"
     ,?_assertEqual([<<"address_id">>], kz_json:get_keys(knm_phone_number:carrier_data(Moved)))
     }
    ,{"Verify a feature another provider set is registered at Telnyx"
     ,?_assertEqual(<<"address1">>, address_id(Adopted))
     }
    ].

%%------------------------------------------------------------------------------
%% @doc The address may only be released after the number has been disarmed.
%% @end
%%------------------------------------------------------------------------------
e911_removed() ->
    {'ok', Removed} = save(reset_doc(registered(marina()), kz_json:new())),
    RemoveRequests = writes(),
    {'ok', Deleted} = delete(registered(marina())),
    DeleteRequests = writes(),

    Slow = registered(marina()),
    telnyx_update(#{on_disarm => [<<"deprovisioning">>, <<"deprovisioning">>, <<"disabled">>]}),
    {'ok', _} = delete(Slow),
    SlowAddresses = telnyx_get(addresses),

    Stuck = registered(marina()),
    telnyx_update(#{on_disarm => [<<"deprovisioning">>]}),
    {'ok', StuckPN} = delete(Stuck),
    StuckAddresses = telnyx_get(addresses),

    Unsure = registered(marina()),
    telnyx_update(#{number => {[<<"provisioning-failed">>], 'null'}}),
    {'ok', _} = delete(Unsure),
    UnsureRequests = writes(),

    Gone = registered(marina()),
    telnyx_update(#{number => 'undefined'}),
    {'ok', GonePN} = delete(Gone),
    GoneRequests = writes(),

    Down = registered(marina()),
    telnyx_update(#{disarm => {'ok', 503, [], <<"down">>}}),
    {'error', DownOnDelete} = delete(Down),
    {'error', DownOnSave} = save(reset_doc(Down, kz_json:new())),
    DownAddresses = telnyx_get(addresses),

    [{"Verify removing the address disarms, then deletes the address"
     ,?_assertEqual([{'disarm', <<"address1">>}, {'delete', <<"address1">>}], RemoveRequests)
     }
    ,{"Verify deleting the number does the same"
     ,?_assertEqual(RemoveRequests, DeleteRequests)
     }
    ,[{"Verify the e911 feature is cleared", ?_assertEqual('undefined', e911_feature(PN))}
      || PN <- [Removed, Deleted, StuckPN, GonePN]
     ]
    ,[{"Verify the released address is no longer referenced"
      ,?_assert(kz_json:is_empty(knm_phone_number:carrier_data(PN)))
      }
      || PN <- [Removed, Deleted, GonePN]
     ]
    ,{"Verify the address is deleted once a slow disarm is done"
     ,?_assertEqual([], SlowAddresses)
     }
    ,{"Verify the address is kept while Telnyx still uses it"
     ,?_assertEqual([<<"address1">>], StuckAddresses)
     }
    ,{"Verify our address is named when Telnyx names none"
     ,?_assertEqual(RemoveRequests, UnsureRequests)
     }
    ,{"Verify a number that left Telnyx can be deleted"
     ,?_assertEqual([{'delete', <<"address1">>}], GoneRequests)
     }
    ,{"Verify a failure to disarm is an error, not a crash"
     ,?_assertEqual({500, <<"fault by carrier: server_error">>}, code_and_message(DownOnDelete))
     }
    ,{"Verify the same when the address is removed"
     ,?_assertEqual({500, <<"fault by carrier: server_error">>}, code_and_message(DownOnSave))
     }
    ,{"Verify the address of a number that is still armed is kept"
     ,?_assertEqual([<<"address1">>], DownAddresses)
     }
    ].

%%------------------------------------------------------------------------------
%% @doc If Telnyx is not done disarming when we stop waiting, the number has to
%% remember the address, or nothing would ever delete it.
%% @end
%%------------------------------------------------------------------------------
e911_removed_slowly() ->
    Removing = removing(),
    {'ok', StillRemoving} = save(Removing),
    WaitingWrites = writes(),
    telnyx_update(#{find => {'error', 'timeout'}}),
    {'ok', Unreachable} = save(Removing),
    telnyx_update(#{find => 'undefined'}),
    telnyx_settle(<<"disabled">>),
    {'ok', Done} = save(StillRemoving),
    DoneWrites = writes(),

    Rearmed = removing(),
    telnyx_settle(<<"active">>),
    telnyx_update(#{on_disarm => [<<"disabled">>]}),
    {'ok', DisarmedAgain} = save(Rearmed),
    RearmedWrites = writes(),

    Refusing = removing(),
    telnyx_settle(<<"active">>),
    telnyx_update(#{disarm => {'ok', 503, [], <<"down">>}}),
    {'ok', Refused} = save(Refusing),
    RefusedAddresses = telnyx_get(addresses),

    Elsewhere = removing(),
    telnyx_update(#{number => {[<<"active">>], <<"other">>}}),
    {'ok', _} = save(Elsewhere),
    ElsewhereWrites = writes(),

    Replaced = removing(),
    {'error', Busy} = save(reset_doc(Replaced, e911_doc(market()))),
    telnyx_settle(<<"disabled">>),
    {'ok', Registered} = save(reset_doc(Replaced, e911_doc(market()))),
    RegisteredAddresses = telnyx_get(addresses),

    NotRestored = removing(),
    telnyx_settle(<<"disabled">>),
    telnyx_update(#{on_arm => [<<"provisioning-failed">>]}),
    {'error', Failed} = save(reset_doc(NotRestored, e911_doc(market()))),

    [[{"Verify the address is remembered until it can be deleted"
      ,?_assert(kz_json:are_equal(kz_json:from_list([{<<"replaced_address_ids">>, [<<"address1">>]}])
                                 ,knm_phone_number:carrier_data(PN)
                                 ))
      }
      || PN <- [Removing, StillRemoving, Unreachable, Refused]
     ]
    ,[{"Verify the feature is off all the same", ?_assertEqual('undefined', e911_feature(PN))}
      || PN <- [Removing, StillRemoving, Unreachable, Refused, Done]
     ]
    ,{"Verify nothing is sent while Telnyx is at it"
     ,?_assertEqual([], WaitingWrites)
     }
    ,{"Verify a later save deletes the address"
     ,?_assertEqual([{'delete', <<"address1">>}], DoneWrites)
     }
    ,[{"Verify nothing is left of it then"
      ,?_assert(kz_json:is_empty(knm_phone_number:carrier_data(PN)))
      }
      || PN <- [Done, DisarmedAgain]
     ]
    ,{"Verify a number that is still armed is disarmed again"
     ,?_assertEqual([{'disarm', <<"address1">>}, {'delete', <<"address1">>}], RearmedWrites)
     }
    ,{"Verify the address of a number that stays armed is kept"
     ,?_assertEqual([<<"address1">>], RefusedAddresses)
     }
    ,{"Verify an address somebody else put on the number is left alone"
     ,?_assertEqual([{'delete', <<"address1">>}], ElsewhereWrites)
     }
    ,{"Verify a new address has to wait for the removal"
     ,?_assertMatch({400, <<"Telnyx is still processing an earlier change", _/binary>>}, code_and_message(Busy))
     }
    ,{"Verify it can be registered after that"
     ,?_assert(kz_json:are_equal(market(), e911_feature(Registered)))
     }
    ,{"Verify the removed address is deleted then"
     ,?_assertEqual([address_id(Registered)], RegisteredAddresses)
     }
    ,{"Verify a removed address is never put back"
     ,?_assertEqual({500, <<"fault by carrier: Telnyx could not register the E911 address."
                            " 911 calls from this number may carry no location">>}
                   ,code_and_message(Failed)
                   )
     }
    ].

%% A number whose address was removed, but that Telnyx is still disarming.
removing() ->
    PN = registered(marina()),
    telnyx_update(#{on_disarm => [<<"deprovisioning">>]}),
    {'ok', Removing} = save(reset_doc(PN, kz_json:new())),
    _ = requests(),
    Removing.

%%------------------------------------------------------------------------------
%% @doc Telnyx may accept a change and finish it later.
%% @end
%%------------------------------------------------------------------------------
e911_provisioning() ->
    telnyx(#{on_arm => [<<"provisioning">>, <<"provisioning">>, <<"active">>]}),
    {'ok', Slow} = save(in_service(e911_doc(marina()))),

    PN = registered(marina()),
    telnyx_update(#{on_arm => [<<"provisioning">>]}),
    {'ok', Pending} = save(reset_doc(PN, e911_doc(market()))),
    PendingAddresses = telnyx_get(addresses),
    _ = requests(),
    {'ok', StillPending} = save(Pending),
    {'error', Busy} = save(reset_doc(Pending, e911_doc(marina()))),
    {'error', BusyOnDelete} = delete(Pending),
    PendingWrites = writes(),

    telnyx_settle(<<"active">>),
    {'ok', Confirmed} = save(StillPending),
    ConfirmedWrites = writes(),

    telnyx(#{on_arm => [<<"provisioning">>]}),
    {'ok', Abandoned} = save(in_service(e911_doc(marina()))),
    telnyx_settle(<<"active">>),
    _ = requests(),
    {'ok', Withdrawn} = save(reset_doc(Abandoned, kz_json:new())),
    WithdrawnWrites = writes(),

    [{"Verify we wait for Telnyx to finish"
     ,?_assert(kz_json:are_equal(marina(), e911_feature(Slow)))
     }
    ,{"Verify an address that is not active does not set the feature"
     ,?_assertEqual('undefined', e911_feature(Pending))
     }
    ,{"Verify the address is still on the number"
     ,?_assert(kz_json:are_equal(market(), kz_json:get_value(?FEATURE_E911, knm_phone_number:doc(Pending))))
     }
    ,{"Verify the old address is kept until the new one is active"
     ,?_assertEqual([<<"address1">>, <<"address2">>], PendingAddresses)
     }
    ,{"Verify saving again while Telnyx works changes nothing"
     ,?_assertEqual('undefined', e911_feature(StillPending))
     }
    ,{"Verify another change has to wait"
     ,?_assertMatch({400, <<"Telnyx is still processing an earlier change", _/binary>>}, code_and_message(Busy))
     }
    ,{"Verify so does deleting the number"
     ,?_assertMatch({400, <<"Telnyx is still processing an earlier change", _/binary>>}, code_and_message(BusyOnDelete))
     }
    ,{"Verify nothing was sent meanwhile"
     ,?_assertEqual([], PendingWrites)
     }
    ,{"Verify the next save finds the address active"
     ,?_assert(kz_json:are_equal(market(), e911_feature(Confirmed)))
     }
    ,{"Verify only the old address is deleted then"
     ,?_assertEqual([{'delete', <<"address1">>}], ConfirmedWrites)
     }
    ,{"Verify nothing is left pending"
     ,?_assertEqual([<<"address_id">>], kz_json:get_keys(knm_phone_number:carrier_data(Confirmed)))
     }
    ,{"Verify a pending address can be taken off again"
     ,?_assertEqual([{'disarm', <<"address1">>}, {'delete', <<"address1">>}], WithdrawnWrites)
     }
    ,{"Verify nothing is left of it"
     ,?_assert(kz_json:is_empty(knm_phone_number:carrier_data(Withdrawn)))
     }
    ].

e911_provisioning_failed() ->
    telnyx(#{on_arm => [<<"provisioning">>, <<"provisioning-failed">>]}),
    {'error', First} = save(in_service(e911_doc(marina()))),
    FirstAddresses = telnyx_get(addresses),

    PN = registered(marina()),
    telnyx_update(#{on_arm => fun(<<"address1">>) -> [<<"active">>];
                                 (_) -> [<<"provisioning-failed">>]
                              end
                   }),
    {'error', Change} = save(reset_doc(PN, e911_doc(market()))),
    ChangeAddresses = telnyx_get(addresses),
    Held = telnyx_held(),

    [{"Verify a failed registration is an error"
     ,?_assertEqual({500, <<"fault by carrier: Telnyx could not register the E911 address."
                            " 911 calls from this number may carry no location">>}
                   ,code_and_message(First)
                   )
     }
    ,{"Verify the address is not left behind"
     ,?_assertEqual([], FirstAddresses)
     }
    ,{"Verify a failed change is an error"
     ,?_assertEqual({500, <<"fault by carrier: Telnyx could not register the E911 address."
                            " The previous address is still in use">>}
                   ,code_and_message(Change)
                   )
     }
    ,{"Verify the previous address is put back"
     ,?_assertEqual({<<"active">>, <<"address1">>}, Held)
     }
    ,{"Verify only the new address is deleted"
     ,?_assertEqual([<<"address1">>], ChangeAddresses)
     }
    ].

%%------------------------------------------------------------------------------
%% @doc A change may fail after the save that made it. The number is left
%% without a working address then, so if the next change fails as well, it has to
%% get back the last address that worked.
%% @end
%%------------------------------------------------------------------------------
e911_pending_failed() ->
    OnlyFirstWorks = fun(<<"address1">>) -> [<<"active">>];
                        (_) -> [<<"provisioning-failed">>]
                     end,
    Refusal = errors(422, [[{<<"title">>, <<"Invalid address">>}]]),

    Pending = pending_then_failed(),
    telnyx_update(#{on_arm => OnlyFirstWorks}),
    {'error', Retry} = save(Pending),
    RetryHeld = telnyx_held(),
    RetryAddresses = telnyx_get(addresses),
    telnyx_update(#{on_arm => [<<"active">>]}),
    {'ok', Registered} = save(Pending),
    RegisteredAddresses = telnyx_get(addresses),

    Corrected = reset_doc(pending_then_failed(), e911_doc(marina())),
    telnyx_update(#{create => Refusal, on_arm => OnlyFirstWorks}),
    {'error', Refused} = save(Corrected),
    RefusedHeld = telnyx_held(),

    PendingOnce = pending_then_failed(),
    {'ok', PendingTwice} = save(PendingOnce),
    telnyx_settle(<<"provisioning-failed">>),
    telnyx_update(#{on_arm => OnlyFirstWorks}),
    {'error', _} = save(PendingTwice),
    TwiceHeld = telnyx_held(),

    telnyx(#{on_arm => [<<"provisioning">>]}),
    {'ok', Never} = save(in_service(e911_doc(marina()))),
    telnyx_settle(<<"provisioning-failed">>),
    telnyx_update(#{create => Refusal}),
    {'error', NeverRegistered} = save(Never),

    [{"Verify a failed retry says what 911 calls carry"
     ,?_assertEqual({500, <<"fault by carrier: Telnyx could not register the E911 address."
                            " The previous address is still in use">>}
                   ,code_and_message(Retry)
                   )
     }
    ,{"Verify it puts the last working address back"
     ,?_assertEqual({<<"active">>, <<"address1">>}, RetryHeld)
     }
    ,{"Verify it deletes only the address it created"
     ,?_assertEqual([<<"address1">>, <<"address2">>], RetryAddresses)
     }
    ,{"Verify the change can still be made after that"
     ,?_assert(kz_json:are_equal(market(), e911_feature(Registered)))
     }
    ,{"Verify the addresses before it are deleted then"
     ,?_assertEqual([address_id(Registered)], RegisteredAddresses)
     }
    ,{"Verify nothing is left pending"
     ,?_assertEqual([<<"address_id">>], kz_json:get_keys(knm_phone_number:carrier_data(Registered)))
     }
    ,{"Verify a refused correction gives the reason and what 911 calls carry"
     ,?_assertEqual({400, <<"Telnyx refused the change to this number's E911 address:"
                            " Invalid address. The previous address is still in use">>}
                   ,code_and_message(Refused)
                   )
     }
    ,{"Verify it puts the last working address back too"
     ,?_assertEqual({<<"active">>, <<"address1">>}, RefusedHeld)
     }
    ,{"Verify the last working address is remembered over several failed changes"
     ,?_assertEqual({<<"active">>, <<"address1">>}, TwiceHeld)
     }
    ,{"Verify a number that never had one says so"
     ,?_assertEqual({400, <<"Telnyx refused the change to this number's E911 address:"
                            " Invalid address. 911 calls from this number may carry no location">>}
                   ,code_and_message(NeverRegistered)
                   )
     }
    ].

%% A number whose change from `address1' to `address2' was still being
%% activated when it was saved, and failed at Telnyx after that.
pending_then_failed() ->
    PN = registered(marina()),
    telnyx_update(#{on_arm => [<<"provisioning">>]}),
    {'ok', Pending} = save(reset_doc(PN, e911_doc(market()))),
    telnyx_settle(<<"provisioning-failed">>),
    Pending.

%%------------------------------------------------------------------------------
%% @doc The user has to be told why Telnyx turned an address down.
%% @end
%%------------------------------------------------------------------------------
e911_refused() ->
    Refusal = errors(422, [[{<<"code">>, <<"10015">>}
                           ,{<<"title">>, <<"Bad Request">>}
                           ,{<<"detail">>, <<"The street address provided is invalid.">>}
                           ,{<<"source">>, kz_json:from_list([{<<"pointer">>, <<"/street_address">>}])}
                           ]
                          ,[{<<"code">>, <<"20200">>}
                           ,{<<"title">>, <<"Invalid address">>}
                           ,{<<"detail">>, 'null'}
                           ]
                          ]),
    Expected = <<"Telnyx refused the change to this number's E911 address:"
                 " The street address provided is invalid. (street_address); Invalid address">>,

    telnyx(#{create => Refusal}),
    {'error', OnCreate} = save(in_service(e911_doc(marina()))),
    CreateWrites = writes(),

    telnyx(#{arm => Refusal}),
    {'error', OnArm} = save(in_service(e911_doc(marina()))),
    ArmAddresses = telnyx_get(addresses),

    telnyx(#{create => errors(401, [[{<<"title">>, <<"Authentication failed">>}]])}),
    {'error', Unauthenticated} = save(in_service(e911_doc(marina()))),

    [{"Verify a refused address is the requestor's error, with the reason"
     ,?_assertEqual({400, Expected}, code_and_message(OnCreate))
     }
    ,{"Verify the reason is also where the API documents it"
     ,?_assertEqual(Expected, kz_json:get_value([<<"address">>, <<"invalid">>, <<"message">>], OnCreate))
     }
    ,{"Verify the number is not armed"
     ,?_assertMatch([{'post', ["addresses"], _}], CreateWrites)
     }
    ,{"Verify a number Telnyx will not arm gives the reason too"
     ,?_assertEqual({400, Expected}, code_and_message(OnArm))
     }
    ,{"Verify its address is not left behind"
     ,?_assertEqual([], ArmAddresses)
     }
    ,{"Verify a refused token is not the requestor's error"
     ,?_assertEqual({500, <<"fault by carrier: Authentication failed">>}, code_and_message(Unauthenticated))
     }
    ].

%%------------------------------------------------------------------------------
%% @doc Telnyx turns down "Boulevard" where it wants "BLVD", and says what it
%% would take. That goes to the user as the API's `multiple_choice'.
%% @end
%%------------------------------------------------------------------------------
e911_suggested() ->
    Suggest = fun(Fields) ->
                      errors(422, [suggestion(<<"">>, <<"borough">>), suggestion(<<"">>, <<"neighborhood">>)
                                   | [suggestion(Value, Field) || {Field, Value} <- Fields]
                                  ])
              end,
    Blvd = [{<<"administrative_area">>, <<"CA">>}
           ,{<<"locality">>, <<"SAN FRANCISCO">>}
           ,{<<"street_address">>, <<"301 MARINA BLVD">>}
           ,{<<"postal_code">>, <<"94123">>}
           ,{<<"extended_address">>, <<"">>}
           ,{<<"country_code">>, <<"US">>}
           ],
    Given = kz_json:set_value(?E911_STREET1, <<"301 Marina Boulevard">>, marina()),

    telnyx(#{create => Suggest(Blvd)}),
    {'error', Suggested} = save(in_service(e911_doc(Given))),
    Writes = writes(),

    {'error', WithSuite} = save(in_service(e911_doc(kz_json:set_value(?E911_STREET2, <<"Suite 4">>, Given)))),

    SameStreet = kz_json:set_value(?E911_STREET1, <<"301 Marina Blvd">>, marina()),
    {'error', OnlySuite} = save(in_service(e911_doc(kz_json:set_value(?E911_STREET2, <<"Suite 4">>, SameStreet)))),

    Settings = [{?E911_NAME, <<"Front Desk">>}
               ,{<<"notification_contact_emails">>, [<<"security@example.com">>]}
               ],
    {'error', WithSettings} = save(in_service(e911_doc(kz_json:set_values(Settings, Given)))),

    telnyx(#{create => errors(422, [[{<<"title">>, <<"Invalid address">>}]
                                   ,suggestion(<<"301 MARINA BLVD">>, <<"street_address">>)
                                   ,suggestion(<<"">>, <<"borough">>)
                                   ])}),
    {'error', Mixed} = save(in_service(e911_doc(Given))),

    Failed = reset_doc(pending_then_failed(), e911_doc(Given)),
    telnyx_update(#{create => Suggest(Blvd), on_arm => [<<"active">>]}),
    {'error', Restored} = save(Failed),
    RestoredHeld = telnyx_held(),

    Message = <<"Telnyx does not take this address as it is written, but knows a similar one">>,
    Expected = kz_json:from_list([{?E911_STREET1, <<"301 MARINA BLVD">>}
                                 ,{?E911_CITY, <<"SAN FRANCISCO">>}
                                 ,{?E911_STATE, <<"CA">>}
                                 ,{?E911_ZIP, <<"94123">>}
                                 ,{?E911_COUNTRY, <<"US">>}
                                 ]),

    [{"Verify a suggestion is the requestor's to answer"
     ,?_assertEqual({400, Message}, code_and_message(Suggested))
     }
    ,{"Verify it is named the way the API documents it"
     ,?_assertEqual(<<"multiple_choice">>, knm_errors:error(Suggested))
     }
    ,{"Verify it offers the address in Kazoo's own fields, without the empty ones"
     ,?_assert(kz_json:are_equal(Expected, suggested(Suggested)))
     }
    ,{"Verify it says which address that is for"
     ,?_assert(kz_json:are_equal(Given, kz_json:get_value([<<"multiple_choice">>, <<"e911">>, <<"cause">>], Suggested)))
     }
    ,{"Verify the number is not armed"
     ,?_assertMatch([{'post', ["addresses"], _}], Writes)
     }
    ,{"Verify a suite Telnyx says nothing about is kept"
     ,?_assertEqual(<<"Suite 4">>, kz_json:get_value(?E911_STREET2, suggested(WithSuite)))
     }
    ,{"Verify the suite goes when it is all that can be wrong"
     ,?_assertEqual('undefined', kz_json:get_value(?E911_STREET2, suggested(OnlySuite)))
     }
    ,{"Verify the caller name and who to notify are kept"
     ,?_assert(kz_json:are_equal(kz_json:set_values(Settings, Expected), suggested(WithSettings)))
     }
    ,{"Verify an address with another problem is refused, without the empty suggestions"
     ,?_assertEqual({400, <<"Telnyx refused the change to this number's E911 address:"
                            " Invalid address; 301 MARINA BLVD (street_address)">>}
                   ,code_and_message(Mixed)
                   )
     }
    ,{"Verify it says what 911 calls carry when an earlier change had failed"
     ,?_assertEqual({400, <<Message/binary, ". The previous address is still in use">>}
                   ,code_and_message(Restored)
                   )
     }
    ,{"Verify it puts the last working address back"
     ,?_assertEqual({<<"active">>, <<"address1">>}, RestoredHeld)
     }
    ].

%% What Telnyx answered on 2026-12-25 for each field of an address.
suggestion(Value, Field) ->
    [{<<"code">>, <<"10015">>}
    ,{<<"title">>, <<"Suggestion">>}
    ,{<<"detail">>, Value}
    ,{<<"source">>, kz_json:from_list([{<<"pointer">>, <<"/", Field/binary>>}])}
    ].

suggested(Error) ->
    [Address] = kz_json:get_list_value([<<"multiple_choice">>, <<"e911">>, <<"details">>], Error),
    Address.

%%------------------------------------------------------------------------------
%% @doc A request that got no proper answer may still have been carried out.
%% @end
%%------------------------------------------------------------------------------
e911_unclear_reply() ->
    Lost = {'after', {'error', 'timeout'}},
    Old = {<<"active">>, <<"address1">>},

    telnyx(#{arm => Lost}),
    {'ok', Armed} = save(in_service(e911_doc(marina()))),

    Changing = registered(marina()),
    telnyx_update(#{arm => Lost, on_arm => [Old, Old, Old, <<"active">>]}),
    {'ok', Changed} = save(reset_doc(Changing, e911_doc(market()))),
    ChangedAddresses = telnyx_get(addresses),

    Unclear = unclear(),
    UnclearAddresses = telnyx_get(addresses),
    telnyx_update(#{number => {[<<"active">>], <<"address2">>}}),
    {'ok', Confirmed} = save(Unclear),
    ConfirmedWrites = writes(),

    Reverting = unclear(),
    telnyx_update(#{number => {[<<"active">>], <<"address2">>}}),
    {'ok', Reverted} = save(reset_doc(Reverting, e911_doc(marina()))),
    RevertedHeld = telnyx_held(),
    RevertedAddresses = telnyx_get(addresses),

    telnyx(#{arm => {'error', 'timeout'}}),
    {'ok', NeverSent} = save(in_service(e911_doc(marina()))),
    telnyx_update(#{arm => 'undefined'}),
    {'ok', SentAgain} = save(NeverSent),
    SentAgainAddresses = telnyx_get(addresses),

    telnyx(#{arm => Lost, read => {'error', 'timeout'}}),
    {'ok', Unreadable} = save(in_service(e911_doc(marina()))),
    UnreadableAddresses = telnyx_get(addresses),

    [{"Verify the number is read back when the reply is lost"
     ,?_assert(kz_json:are_equal(marina(), e911_feature(Armed)))
     }
    ,{"Verify the old address on the number is no refusal yet"
     ,?_assert(kz_json:are_equal(market(), e911_feature(Changed)))
     }
    ,{"Verify the new address is the one that is kept then"
     ,?_assertEqual([<<"address2">>], ChangedAddresses)
     }
    ,[{"Verify the feature is off while we cannot tell"
      ,?_assertEqual('undefined', e911_feature(PN))
      }
      || PN <- [Unclear, NeverSent, Unreadable]
     ]
    ,{"Verify neither address is deleted, as either may be in use"
     ,?_assertEqual([<<"address1">>, <<"address2">>], UnclearAddresses)
     }
    ,{"Verify the next save finds out that it went through"
     ,?_assert(kz_json:are_equal(market(), e911_feature(Confirmed)))
     }
    ,{"Verify it only deletes the old address"
     ,?_assertEqual([{'delete', <<"address1">>}], ConfirmedWrites)
     }
    ,{"Verify going back to the old address registers it again"
     ,?_assert(kz_json:are_equal(marina(), e911_feature(Reverted)))
     }
    ,{"Verify Telnyx holds the address we say it does"
     ,?_assertEqual({<<"active">>, address_id(Reverted)}, RevertedHeld)
     }
    ,{"Verify the others are deleted"
     ,?_assertEqual([address_id(Reverted)], RevertedAddresses)
     }
    ,{"Verify a request that never arrived is sent again by the next save"
     ,?_assert(kz_json:are_equal(marina(), e911_feature(SentAgain)))
     }
    ,{"Verify the first address is deleted then"
     ,?_assertEqual([address_id(SentAgain)], SentAgainAddresses)
     }
    ,{"Verify an address that may be in use is never deleted"
     ,?_assertEqual([<<"address1">>], UnreadableAddresses)
     }
    ].

%% A number whose change from `address1' to `address2' got no reply, and that
%% Telnyx still reported with `address1' when we stopped asking.
unclear() ->
    PN = registered(marina()),
    telnyx_update(#{arm => {'after', {'error', 'timeout'}}
                   ,on_arm => [{<<"active">>, <<"address1">>}]
                   }),
    {'ok', Unclear} = save(reset_doc(PN, e911_doc(market()))),
    telnyx_update(#{arm => 'undefined', on_arm => [<<"active">>]}),
    _ = requests(),
    Unclear.

%%------------------------------------------------------------------------------
%% @doc The provider is set per reseller, so it sees other carriers' numbers.
%% @end
%%------------------------------------------------------------------------------
e911_not_carried() ->
    telnyx(#{number => 'undefined'}),
    {'error', NotCarried} = save(in_service(e911_doc(marina()))),
    {'ok', PortIn} = save(in_state(e911_doc(marina()), ?NUMBER_STATE_PORT_IN)),
    Writes = writes(),

    %% the filter matches part of a number
    telnyx(#{phone_number => <<"+514355550107">>}),
    {'error', Partial} = save(in_service(e911_doc(marina()))),

    Message = <<"Telnyx does not carry ", ?TEST_TELNYX2_NUM/binary
               ,", so its E911 address cannot be registered there"
              >>,
    [{"Verify a number of another carrier is an error"
     ,?_assertEqual({400, Message}, code_and_message(NotCarried))
     }
    ,{"Verify a number that is still porting in can be saved, without the feature"
     ,?_assertEqual('undefined', e911_feature(PortIn))
     }
    ,{"Verify no address was created for either"
     ,?_assertEqual([], Writes)
     }
    ,{"Verify another number is not taken for ours"
     ,?_assertEqual({400, Message}, code_and_message(Partial))
     }
    ].

e911_dry_run() ->
    PN = registered(marina()),
    {'ok', Saved} = save(knm_phone_number:set_dry_run(reset_doc(PN, e911_doc(market())), 'true')),
    {'ok', Deleted} = delete(knm_phone_number:set_dry_run(PN, 'true')),
    Requests = requests(),
    [{"Verify a dry run shows the feature, so that it can be quoted"
     ,?_assert(kz_json:are_equal(market(), e911_feature(Saved)))
     }
    ,{"Verify a dry run shows the feature removed"
     ,?_assertEqual('undefined', e911_feature(Deleted))
     }
    ,{"Verify a dry run does not reach Telnyx"
     ,?_assertEqual([], Requests)
     }
    ].

%%------------------------------------------------------------------------------
%% @doc Same, through the module that picks the provider.
%% @end
%%------------------------------------------------------------------------------
e911_providers() ->
    telnyx(#{on_arm => [<<"provisioning">>]}),
    Pending = with_e911_provider(<<"knm_telnyx2_e911">>, in_service(e911_doc(marina()))),
    telnyx_settle(<<"active">>),
    _ = requests(),
    Withdrawn = with_e911_provider(<<"knm_telnyx2_e911">>, reset_doc(Pending, kz_json:new())),
    WithdrawnWrites = writes(),
    Missing = with_e911_provider(<<"knm_missing_e911">>, in_service(e911_doc(marina()))),

    [{"Verify the provider runs when a pending address is removed"
     ,?_assertEqual([{'disarm', <<"address1">>}, {'delete', <<"address1">>}], WithdrawnWrites)
     }
    ,{"Verify nothing is left of it"
     ,?_assert(kz_json:is_empty(knm_phone_number:carrier_data(Withdrawn)))
     }
    ,{"Verify a missing provider does not set the feature"
     ,?_assertEqual('undefined', e911_feature(Missing))
     }
    ].

with_e911_provider(Provider, PN) ->
    'ok' = meck:new('kapps_account_config', ['passthrough']),
    'ok' = meck:expect('kapps_account_config', 'get_from_reseller'
                      ,fun(_, _, <<"e911_provider">>, _) -> Provider;
                          (_, _, _, Default) -> Default
                       end
                      ),
    try knm_providers:save(knm_pipe:new(knm_options:default(), [PN])) of
        #{'succeeded' := [Saved]} -> Saved
    after
        meck:unload('kapps_account_config')
    end.

marina() ->
    kz_json:from_list([{?E911_STREET1, <<"301 Marina Blvd.">>}
                      ,{?E911_CITY, <<"San Francisco">>}
                      ,{?E911_STATE, <<"CA">>}
                      ,{?E911_ZIP, <<"94123">>}
                      ]).

market() ->
    kz_json:from_list([{?E911_STREET1, <<"1 Market St.">>}
                      ,{?E911_CITY, <<"San Francisco">>}
                      ,{?E911_STATE, <<"CA">>}
                      ,{?E911_ZIP, <<"94105">>}
                      ]).

e911_doc(E911) ->
    kz_json:from_list([{?FEATURE_E911, E911}]).

%% A number Telnyx holds an address for, with the requests that took forgotten.
registered(E911) ->
    telnyx(#{}),
    {'ok', PN} = save(in_service(e911_doc(E911))),
    _ = requests(),
    PN.

save(PN) ->
    knm_pipe:attempt(fun knm_telnyx2_e911:save/1, [PN]).

delete(PN) ->
    knm_pipe:attempt(fun knm_telnyx2_e911:delete/1, [PN]).

e911_feature(PN) ->
    knm_phone_number:feature(PN, ?FEATURE_E911).

address_id(PN) ->
    kz_json:get_ne_binary_value(<<"address_id">>, knm_phone_number:carrier_data(PN)).

code_and_message(Error) ->
    {knm_errors:code(Error), knm_errors:message(Error)}.

%%------------------------------------------------------------------------------
%% @doc The v2 filters are bracketed, and the query-string encoder is the thing
%% that renders the brackets. Encoding them by hand as well double-escapes the
%% `%' and Telnyx silently ignores every filter.
%% @end
%%------------------------------------------------------------------------------
query_string_test_() ->
    Query = [{<<"filter">>
             ,[{<<"limit">>, 5}
              ,{<<"best_effort">>, 'false'}
              ,{<<"national_destination_code">>, <<"301">>}
              ,{<<"phone_number">>, [{<<"starts_with">>, <<"359">>}]}
              ]
             }],
    QS = knm_telnyx2_util:query_string(Query),
    Sparse = knm_telnyx2_util:query_string(
               [{<<"filter">>, [{<<"limit">>, 5}
                               ,{<<"phone_number">>, [{<<"starts_with">>, 'undefined'}]}
                               ]}]),
    [{"Verify a scalar filter is bracketed"
     ,?_assert(contains(QS, <<"filter%5Blimit%5D=5">>))
     }
    ,{"Verify a nested filter is bracketed twice"
     ,?_assert(contains(QS, <<"filter%5Bphone_number%5D%5Bstarts_with%5D=359">>))
     }
    ,{"Verify booleans survive"
     ,?_assert(contains(QS, <<"filter%5Bbest_effort%5D=false">>))
     }
    ,{"Verify nothing is double-escaped"
     ,?_assertEqual('nomatch', binary:match(QS, <<"%25">>))
     }
    ,{"Verify undefined filters drop out entirely"
     ,?_assertEqual('nomatch', binary:match(Sparse, <<"starts_with">>))
     }
    ].

contains(Haystack, Needle) ->
    'nomatch' =/= binary:match(Haystack, Needle).

%%%=============================================================================
%%% Helpers
%%%=============================================================================

%% A number in the state the providers actually run against.
in_service(Doc) ->
    in_state(Doc, ?NUMBER_STATE_IN_SERVICE).

in_state(Doc, State) ->
    {'ok', PN} =
        knm_phone_number:setters(knm_phone_number:from_number(?TEST_TELNYX2_NUM)
                                ,[{fun knm_phone_number:set_assigned_to/2, ?RESELLER_ACCOUNT_ID}
                                 ,{fun knm_phone_number:set_module_name/2, <<"knm_telnyx2">>}
                                 ,{fun knm_phone_number:set_state/2, State}
                                 ,{fun knm_phone_number:reset_doc/2, Doc}
                                 ]),
    PN.

reset_doc(PN, Doc) ->
    knm_phone_number:reset_doc(PN, Doc).

%%%=============================================================================
%%% A stand-in for Telnyx
%%%
%%% It holds one number and its addresses. The options are:
%%%
%%% `on_arm', `on_disarm': the emergency statuses the number goes through, one
%%% per request; the last one stays. Can be a fun of the address id.
%%%
%%% A status can be `{Status, AddressId}' while the number still shows another
%%% address than the one asked for.
%%%
%%% `find', `create', `arm', `disarm', `read': answer this instead and do nothing, or
%%% with `{after, Reply}' do it and then answer this.
%%%
%%% The state is kept in the process dictionary, like the hook that
%%% {@link knm_telnyx2_util} looks for.
%%%=============================================================================
telnyx(Options) ->
    Default = #{number => {[<<"disabled">>], 'null'}
               ,phone_number => ?TEST_TELNYX2_NUM
               ,addresses => []
               ,created => 0
               ,requests => []
               ,on_arm => [<<"active">>]
               ,on_disarm => [<<"disabled">>]
               },
    _ = put('telnyx2', maps:merge(Default, Options)),
    _ = put('telnyx2_http', fun telnyx_http/4),
    'ok'.

telnyx_get(Key) -> maps:get(Key, get('telnyx2')).

telnyx_update(Changes) ->
    _ = put('telnyx2', maps:merge(get('telnyx2'), Changes)),
    'ok'.

telnyx_settle(Status) ->
    {_, AddressId} = telnyx_get(number),
    telnyx_update(#{number => {[Status], AddressId}}).

telnyx_held() ->
    {[Status|_], AddressId} = telnyx_get(number),
    {Status, AddressId}.

%% @doc The requests since the last time this was asked, oldest first.
requests() ->
    Requests = lists:reverse(telnyx_get(requests)),
    telnyx_update(#{requests => []}),
    Requests.

writes() ->
    [Request || Request <- requests(), element(1, Request) =/= 'get'].

telnyx_http('get', ["phone_numbers"]=Path, Query, _) ->
    <<"14355550107">> = props:get_value([<<"filter">>, <<"phone_number">>], Query),
    telnyx_log({'get', Path}),
    telnyx_answer(find
                 ,fun() -> telnyx_reply(200, [Number || Number <- [telnyx_number()], Number =/= 'undefined']) end
                 );
telnyx_http('get', ["phone_numbers", ?NUMBER_ID]=Path, [], _) ->
    telnyx_log({'get', Path}),
    telnyx_answer(read, fun() -> telnyx_reply(200, telnyx_number()) end);
telnyx_http('post', ["addresses"]=Path, [], Body) ->
    telnyx_log({'post', Path, Body}),
    telnyx_answer(create
                 ,fun() ->
                          N = telnyx_get(created) + 1,
                          Id = <<"address", (integer_to_binary(N))/binary>>,
                          telnyx_update(#{created => N, addresses => telnyx_get(addresses) ++ [Id]}),
                          telnyx_reply(200, kz_json:set_value(<<"id">>, Id, fixture_data("telnyx2_create_address.json")))
                  end);
telnyx_http('post', ["phone_numbers", ?NUMBER_ID, "actions", "enable_emergency"], [], Body) ->
    %% emergency_address_id is required even when disabling
    <<AddressId/binary>> = kz_json:get_ne_binary_value(<<"emergency_address_id">>, Body),
    'true' = lists:member(AddressId, telnyx_get(addresses)),
    {Action, Statuses} = case kz_json:get_value(<<"emergency_enabled">>, Body) of
                             'true' -> {'arm', telnyx_get(on_arm)};
                             'false' -> {'disarm', telnyx_get(on_disarm)}
                         end,
    telnyx_log({Action, AddressId}),
    telnyx_answer(Action
                 ,fun() ->
                          Next = case is_function(Statuses) of
                                     'true' -> Statuses(AddressId);
                                     'false' -> Statuses
                                 end,
                          telnyx_update(#{number => {Next, AddressId}}),
                          telnyx_reply(202, telnyx_voice_settings())
                  end);
telnyx_http('delete', ["addresses", Id], [], _) ->
    AddressId = list_to_binary(Id),
    telnyx_log({'delete', AddressId}),
    telnyx_update(#{addresses => telnyx_get(addresses) -- [AddressId]}),
    telnyx_reply(200, fixture_data("telnyx2_create_address.json")).

telnyx_answer(Key, Fun) ->
    case maps:get(Key, get('telnyx2'), 'undefined') of
        'undefined' -> Fun();
        {'after', Reply} -> _ = Fun(), Reply;
        Reply -> Reply
    end.

telnyx_log(Request) ->
    telnyx_update(#{requests => [Request | telnyx_get(requests)]}).

%% @doc The number itself has the emergency settings at the top level.
telnyx_number() ->
    case telnyx_get(number) of
        'undefined' -> 'undefined';
        {Statuses, AddressId} ->
            [Number] = fixture_data("telnyx2_list_phone_numbers.json"),
            kz_json:set_values([{<<"phone_number">>, telnyx_get(phone_number)}
                                | telnyx_emergency(Statuses, AddressId)
                               ]
                              ,Number
                              )
    end.

%% @doc `enable_emergency' answers with them under `emergency'.
telnyx_voice_settings() ->
    {Statuses, AddressId} = telnyx_get(number),
    Emergency = kz_json:from_list(telnyx_emergency(Statuses, AddressId)),
    kz_json:set_value(<<"emergency">>, Emergency, fixture_data("telnyx2_enable_emergency.json")).

telnyx_emergency([Next|Statuses], AddressId) ->
    Statuses =/= []
        andalso telnyx_update(#{number => {Statuses, AddressId}}),
    {Status, ShownId} = case Next of
                            {_, _} -> Next;
                            _ -> {Next, AddressId}
                        end,
    [{<<"emergency_status">>, Status}
    ,{<<"emergency_enabled">>, Status =:= <<"active">>}
    ,{<<"emergency_address_id">>, ShownId}
    ].

telnyx_reply(Code, Data) ->
    {'ok', Code, [], kz_json:encode(kz_json:from_list([{<<"data">>, Data}]))}.

fixture_data(Fixture) ->
    kz_json:get_value(<<"data">>, kz_json:decode(list_to_binary(knm_util:fixture(Fixture)))).

errors(Code, Errors) ->
    Body = kz_json:from_list([{<<"errors">>, [kz_json:from_list(Error) || Error <- Errors]}]),
    {'ok', Code, [], kz_json:encode(Body)}.
