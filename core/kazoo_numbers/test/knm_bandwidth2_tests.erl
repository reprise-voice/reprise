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
-module(knm_bandwidth2_tests).

-include_lib("eunit/include/eunit.hrl").
-include("../src/knm.hrl").

api_test_() ->
    Options = [{'account_id', ?RESELLER_ACCOUNT_ID}
              ,{'carriers', [<<"knm_bandwidth2">>]}
              ,{'query_id', <<"QID">>}
              ],
    {setup
    ,fun () -> {'ok', Pid} = knm_search:start_link(), Pid end
    ,fun gen_server:stop/1
    ,fun (_ReturnOfSetup) ->
             [find_numbers(Options)
             ,find_tollfree_numbers(Options)
             ,acquire_number()
             ,no_connection()
             ]
     end
    }.

find_numbers(Options) ->
    Limit = 2,
    Prefix = <<"973">>,
    MatchPrefix =
        fun (JObj) ->
                Size = byte_size(Prefix),
                Number = kz_json:get_value(<<"number">>, JObj),
                case Number of
                    <<"+1", Prefix:Size/binary, _/binary>> -> 'true';
                    _Else -> 'false'
                end
        end,
    Results = knm_search:find([{'quantity',Limit}
                              ,{'prefix', Prefix}
                              ,{'query_id', <<"QID-", Prefix/binary>>}
                              |Options
                              ]),
    [{"Verify found numbers"
     ,?_assertEqual(Limit, length(Results))
     }
    ,{"Verify results match queried prefix"
     ,?_assertEqual('true', lists:all(MatchPrefix, Results))
     }
    ].

find_tollfree_numbers(Options) ->
    Limit = 15,
    Prefix = <<"855">>,
    MatchPrefix =
        fun (JObj) ->
                Size = byte_size(Prefix),
                Number = kz_json:get_value(<<"number">>, JObj),
                case Number of
                    <<"+1", Prefix:Size/binary, _/binary>> -> 'true';
                    _Else -> 'false'
                end
        end,
    Results = knm_search:find([{'quantity',Limit}
                              ,{'prefix', Prefix}
                              ,{'query_id', <<"QID-", Prefix/binary>>}
                              |Options]),
    [{"Verify found numbers"
     ,?_assertEqual(Limit, length(Results))
     }
    ,{"Verify results match queried prefix"
     ,?_assertEqual('true', lists:all(MatchPrefix, Results))
     }
    ].

acquire_number() ->
    Num = <<"+19734096113">>,
    PN = knm_phone_number:from_number(Num),
    Result = knm_bandwidth2:acquire_number(PN),
    [?_assert(knm_phone_number:is_dirty(PN))
    ,{"Verify number is still one inputed"
     ,?_assertEqual(Num, knm_phone_number:number(Result))
     }
    ].

%%------------------------------------------------------------------------------
%% @doc A failed connection is reported as the carrier's error. Its reason is
%% mostly a tuple, as it is here for a certificate that was refused.
%% @end
%%------------------------------------------------------------------------------
no_connection() ->
    Refused = {'error', {'failed_connect', {'tls_alert', {'unknown_ca', "Unknown CA"}}}},
    Buy = fun() -> knm_bandwidth2:acquire_number(knm_phone_number:from_number(<<"+19734096113">>)) end,
    Search = fun() -> knm_bandwidth2:find_numbers(<<"973">>, 1, [{'query_id', <<"QID">>}]) end,
    CannotCheck = fun('post', "orders") -> {'ok', 200, [], knm_util:fixture("bandwidth2_buy_a_number.xml")};
                     ('get', "orders/" ++ _) -> Refused
                  end,
    NoResponse = <<"Unable to acquire number: no_response">>,
    [{"ordering a number"
     ,?_assertThrow({'error', 'by_carrier', <<"+19734096113">>, {'knm_bandwidth2', NoResponse}}
                   ,answered_by(fun(_, _) -> Refused end, Buy)
                   )
     }
    ,{"checking on an order"
     ,?_assertThrow({'error', 'by_carrier', <<"9734096113">>, {'knm_bandwidth2', NoResponse}}
                   ,answered_by(CannotCheck, Buy)
                   )
     }
    ,{"a reason that can be read is kept"
     ,?_assertThrow({'error', 'by_carrier', _, {'knm_bandwidth2', <<"Unable to acquire number: timeout">>}}
                   ,answered_by(fun(_, _) -> {'error', 'timeout'} end, Buy)
                   )
     }
    ,{"searching for numbers"
     ,?_assertEqual({'error', <<"no_response">>}
                   ,answered_by(fun(_, _) -> Refused end, Search)
                   )
     }
    ].

answered_by(Bandwidth, Fun) ->
    _ = put('bandwidth2_http', Bandwidth),
    try Fun()
    after erase('bandwidth2_http')
    end.
