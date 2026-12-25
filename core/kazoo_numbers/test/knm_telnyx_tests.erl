%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2016-2025, 2600Hz
%%% @doc
%%% @author Pierre Fenoll
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_telnyx_tests).

-include_lib("eunit/include/eunit.hrl").
-include("../src/knm.hrl").

-export([db_dependant/0]).

knm_number_test_() ->
    knm_test_util:start_db(fun db_dependant/0).

db_dependant() ->
    [api()
    ,acquire_number()
    ,e911()
    ,cnam()
    ,no_connection()
    ].

api() ->
    Options = [{'account_id', ?RESELLER_ACCOUNT_ID}
              ,{'carriers', [<<"knm_telnyx">>]}
              ,{'query_id', <<"QID">>}
              ],
    {'setup'
    ,fun () -> {'ok', Pid} = knm_search:start_link(), Pid end
    ,fun gen_server:stop/1
    ,fun (_ReturnOfSetup) ->
             [find_numbers(Options)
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

find_international_numbers(Options0) ->
    Country = <<"GB">>,
    [[{"Verify found numbers"
      ,?_assertEqual(Limit, length(Results))
      }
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

acquire_number() ->
    Num = ?TEST_TELNYX_NUM,
    PN = knm_phone_number:from_number(Num),
    Result = knm_telnyx:acquire_number(PN),
    [?_assert(knm_phone_number:is_dirty(PN))
    ,{"Verify number is still one inputed"
     ,?_assertEqual(Num, knm_phone_number:number(Result))
     }
    ].

e911() ->
    E911 = kz_json:from_list(
             [{?E911_STREET1, <<"301 Marina Blvd.">>}
             ,{?E911_CITY, <<"San Francisco">>}
             ,{?E911_STATE, <<"CA">>}
             ,{?E911_ZIP, <<"94123">>}
             ]),
    JObj = kz_json:from_list([{?FEATURE_E911, E911}]),
    Options = [{'auth_by', ?MASTER_ACCOUNT_ID}
              ,{'assign_to', ?RESELLER_ACCOUNT_ID}
              ,{'public_fields', JObj}
              ],
    [PN1] = knm_pipe:succeeded(knm_ops:create([?TEST_TELNYX_NUM], Options)),
    #{'succeeded' := [PN2]} = knm_ops:update([PN1], [{fun knm_phone_number:reset_doc/2, JObj}]),
    [?_assert(knm_phone_number:is_dirty(PN1))
    ,{"Verify feature is properly set"
     ,?_assert(kz_json:are_equal(E911, knm_phone_number:feature(PN1, ?FEATURE_E911)))
     }
    ,{"Verify we are keeping track of intermediary address_id"
     ,?_assertEqual(<<"421564943280637078">>
                   ,kz_json:get_value(<<"address_id">>, knm_phone_number:carrier_data(PN1))
                   )
     }
    ,?_assertEqual('false', knm_phone_number:is_dirty(PN2))
    ,{"Verify feature is still properly set"
     ,?_assert(kz_json:are_equal(E911, knm_phone_number:feature(PN2, ?FEATURE_E911)))
     }
    ,{"Verify we are keeping track of same intermediary address_id"
     ,?_assertEqual(<<"421564943280637078">>
                   ,kz_json:get_value(<<"address_id">>, knm_phone_number:carrier_data(PN2))
                   )
     }
    ].

cnam() ->
    CNAM = kz_json:from_list(
             [{?CNAM_INBOUND_LOOKUP, 'true'}
             ,{?CNAM_DISPLAY_NAME, <<"my CNAM">>}
             ]),
    JObj = kz_json:from_list([{?FEATURE_CNAM, CNAM}]),
    Options = [{'auth_by', ?MASTER_ACCOUNT_ID}
              ,{'assign_to', ?RESELLER_ACCOUNT_ID}
              ,{'public_fields', JObj}
              ],
    [PN1] = knm_pipe:succeeded(knm_ops:create([?TEST_TELNYX_NUM], Options)),
    #{'succeeded' := [PN2]} = knm_ops:update([PN1], [{fun knm_phone_number:reset_doc/2, JObj}]),
    Deactivate = kz_json:from_list(
                   [{?CNAM_INBOUND_LOOKUP, 'false'}
                   ,{?CNAM_DISPLAY_NAME, 'undefined'}
                   ]),
    #{'succeeded' := [PN3]} = knm_ops:update([PN2], [{fun knm_phone_number:reset_doc/2, Deactivate}]),
    [?_assert(knm_phone_number:is_dirty(PN1))
    ,{"Verify inbound CNAM is properly activated"
     ,?_assertEqual('true', is_cnam_activated(PN1))
     }
    ,{"Verify outbound CNAM is properly set"
     ,?_assertEqual(<<"my CNAM">>, cnam_name(PN1))
     }
    ,?_assertEqual('false', knm_phone_number:is_dirty(PN2))
    ,{"Verify inbound CNAM is still properly activated"
     ,?_assertEqual('true', is_cnam_activated(PN2))
     }
    ,{"Verify outbound CNAM is still properly set"
     ,?_assertEqual(<<"my CNAM">>, cnam_name(PN2))
     }
    ,?_assert(knm_phone_number:is_dirty(PN3))
    ,{"Verify inbound CNAM is indeed deactivated"
     ,?_assertEqual('false', is_cnam_activated(PN3))
     }
    ,{"Verify outbound CNAM is indeed reset"
     ,?_assertEqual('undefined', cnam_name(PN3))
     }
    ,{"Verify pvt features are no longer present"
     ,?_assertEqual([], knm_phone_number:features_list(PN3))
     }
    ,{"Verify pub features were cleansed"
     ,?_assertEqual('undefined', kz_json:get_ne_value(?FEATURE_CNAM, knm_phone_number:doc(PN3)))
     }
    ].

is_cnam_activated(PN) ->
    kz_json:is_true(?CNAM_INBOUND_LOOKUP, knm_phone_number:feature(PN, ?FEATURE_CNAM_INBOUND)).

cnam_name(PN) ->
    Outbound = knm_phone_number:feature(PN, ?FEATURE_CNAM_OUTBOUND),
    kz_json:get_ne_binary_value(?CNAM_DISPLAY_NAME, Outbound).

%%------------------------------------------------------------------------------
%% @doc A failed connection, or a refused request, is reported as the carrier's
%% error. The reason for a failed connection is mostly a tuple, as it is here
%% for a certificate that was refused.
%% @end
%%------------------------------------------------------------------------------
no_connection() ->
    Refused = {'error', {'failed_connect', {'tls_alert', {'unknown_ca', "Unknown CA"}}}},
    Down = fun(_, _, _) -> Refused end,
    CannotAssign = fun('post', ["e911_addresses"], _) ->
                           {'ok', 200, [], <<"{\"id\":\"1\",\"status\":\"success\"}">>};
                      (_, _, _) -> Refused
                   end,
    Unauthenticated = fun(_, _, _) -> {'ok', 401, [], <<>>} end,

    Address = kz_json:from_list([{?E911_STREET1, <<"301 Marina Blvd.">>}
                                ,{?E911_CITY, <<"San Francisco">>}
                                ,{?E911_STATE, <<"CA">>}
                                ,{?E911_ZIP, <<"94123">>}
                                ]),
    New = number(kz_json:from_list([{?FEATURE_E911, Address}])),
    {'ok', Registered} = attempt('undefined', fun knm_telnyx_e911:save/1, New),
    Cleared = knm_phone_number:reset_doc(Registered, kz_json:new()),

    [{Title, ?_assertEqual(Reason, reason(attempt(Telnyx, Fun, PN)))}
     || {Title, Telnyx, Fun, PN, Reason} <-
            [{"buying a number", Down, fun knm_telnyx:acquire_number/1, New
             ,<<"fault by carrier: no_response">>
             }
            ,{"creating an E911 address", Down, fun knm_telnyx_e911:save/1, New
             ,<<"no_response">>
             }
            ,{"assigning an E911 address", CannotAssign, fun knm_telnyx_e911:save/1, New
             ,<<"no_response">>
             }
            ,{"removing an E911 address", Down, fun knm_telnyx_e911:save/1, Cleared
             ,<<"no_response">>
             }
            ,{"deleting a number with E911", Down, fun knm_telnyx_e911:delete/1, Registered
             ,<<"no_response">>
             }
            ,{"deleting a number with a wrong token", Unauthenticated, fun knm_telnyx_e911:delete/1, Registered
             ,<<"unauthenticated">>
             }
            ]
    ].

number(Doc) ->
    {'ok', PN} =
        knm_phone_number:setters(knm_phone_number:from_number(?TEST_TELNYX_NUM)
                                ,[{fun knm_phone_number:set_assigned_to/2, ?RESELLER_ACCOUNT_ID}
                                 ,{fun knm_phone_number:set_module_name/2, <<"knm_telnyx">>}
                                 ,{fun knm_phone_number:set_state/2, ?NUMBER_STATE_IN_SERVICE}
                                 ,{fun knm_phone_number:reset_doc/2, Doc}
                                 ]),
    PN.

attempt(Telnyx, Fun, PN) ->
    _ = put('telnyx_http', Telnyx),
    try knm_pipe:attempt(Fun, [PN])
    after erase('telnyx_http')
    end.

reason({'error', Error}) -> knm_errors:message(Error);
reason(Else) -> Else.
