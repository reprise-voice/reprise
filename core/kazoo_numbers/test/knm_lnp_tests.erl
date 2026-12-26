%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Tests for LNP lookups and the modules that do them.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_lnp_tests).

-include_lib("eunit/include/eunit.hrl").
-include("../src/knm.hrl").

-define(PORTABLE, <<"+14155550101">>).
-define(REFUSED, <<"+14155550102">>).

lnp_test_() ->
    {'foreach'
    ,fun setup/0
    ,fun(_) -> meck:unload() end
    ,[{Name, Test} || {Name, Test} <- provider() ++ telnyx() ++ rates()]
    }.

setup() ->
    meck:new(['kapps_config', 'kapps_account_config'], ['passthrough']),
    meck:expect('kapps_config', 'get_is_true', fun(_, _, Default) -> Default end),
    meck:expect('kapps_config', 'get_float', fun(_, _, Default) -> Default end),
    use_provider(<<"knm_telnyx2_lnp">>).

use_provider(Provider) ->
    meck:expect('kapps_account_config', 'get_from_reseller'
               ,fun(?RESELLER_ACCOUNT_ID, ?KNM_CONFIG_CAT, <<"lnp_provider">>, Default) ->
                        case Provider of 'undefined' -> Default; _ -> Provider end
                end).

provider() ->
    [{"a provider that does not exist is no provider"
     ,fun() ->
              use_provider(<<"knm_missing_lnp">>),
              ?assertEqual({'error', 'no_provider'}, lookup([?PORTABLE]))
      end
     }
    ,{"without a setting there is no provider"
     ,fun() ->
              use_provider('undefined'),
              ?assertEqual({'error', 'no_provider'}, lookup([?PORTABLE]))
      end
     }
    ,{"only a module that does lookups can be set"
     ,fun() ->
              meck:expect('kapps_config', 'set_default', fun(_, _, _) -> {'ok', kz_json:new()} end),
              ?assertEqual('ok', knm_providers:set_lnp_provider('knm_telnyx2_lnp')),
              ?assertError(_, knm_providers:set_lnp_provider('knm_telnyx2_e911')),
              ?assertError(_, knm_providers:set_lnp_provider('knm_missing_lnp')),
              ?assertEqual(1, meck:num_calls('kapps_config', 'set_default', '_'))
      end
     }
    ].

telnyx() ->
    [{"says whether Telnyx can take each number, and why not"
     ,fun() ->
              telnyx(fun checks/1, fun approved/1),
              Numbers = numbers(lookup([?PORTABLE, ?REFUSED])),
              ?assertEqual('true', value([?PORTABLE, <<"carriers">>, 1, <<"portability">>], Numbers)),
              ?assertEqual('undefined', value([?PORTABLE, <<"carriers">>, 1, <<"reason">>], Numbers)),
              ?assertEqual('false', value([?REFUSED, <<"carriers">>, 1, <<"portability">>], Numbers)),
              ?assertEqual(<<"No coverage">>, value([?REFUSED, <<"carriers">>, 1, <<"reason">>], Numbers))
      end
     }
    ,{"an account approved for NPAC data is told who has the number"
     ,fun() ->
              telnyx(fun checks/1, fun approved/1),
              Carrier = value([?PORTABLE, <<"losing_carrier">>], numbers(lookup([?PORTABLE]))),
              Expected = json([{<<"name">>, <<"Telnyx/4">>}
                              ,{<<"spid">>, <<"073H">>}
                              ,{<<"is_confirmed">>, 'true'}
                              ,{<<"is_wireless">>, 'false'}
                              ]),
              ?assert(kz_json:are_equal(Expected, Carrier))
      end
     }
    ,{"another account is told so when the carrier may be out of date"
     ,fun() ->
              telnyx(fun checks/1, fun not_approved/1),
              Carrier = value([?PORTABLE, <<"losing_carrier">>], numbers(lookup([?PORTABLE]))),
              Expected = json([{<<"name">>, <<"Pacific Bell">>}, {<<"is_confirmed">>, 'false'}, {<<"is_wireless">>, 'true'}]),
              ?assert(kz_json:are_equal(Expected, Carrier))
      end
     }
    ,{"the city of the switch is not given as the rate center"
     ,fun() ->
              telnyx(fun checks/1, fun approved/1),
              ?assertEqual('undefined', value([?PORTABLE, <<"rate_center">>], numbers(lookup([?PORTABLE]))))
      end
     }
    ,{"a check that fails does not make a number not portable"
     ,fun() ->
              telnyx(fun(_) -> {'ok', 503, [], <<"{\"errors\":[{\"detail\":\"try later\"}]}">>} end, fun approved/1),
              Numbers = numbers(lookup([?PORTABLE])),
              ?assertEqual('undefined', value([?PORTABLE, <<"carriers">>], Numbers)),
              ?assertEqual(<<"Telnyx/4">>, value([?PORTABLE, <<"losing_carrier">>, <<"name">>], Numbers))
      end
     }
    ,{"a number that Telnyx refuses to check does not lose the check of the others"
     ,fun() ->
              Self = self(),
              Bad = <<"+1415">>,
              Good = [<<"+1415555", (integer_to_binary(N))/binary>> || N <- lists:seq(1000, 1019)],
              telnyx(fun(Numbers) ->
                             Self ! {'checked', length(Numbers)},
                             case lists:member(Bad, Numbers) of
                                 'true' -> {'ok', 422, [], <<"{\"errors\":[{\"detail\":\"invalid number\"}]}">>};
                                 'false' -> checks(Numbers)
                             end
                     end
                    ,fun approved/1
                    ),
              Numbers = numbers(lookup([Bad | Good])),
              ?assertEqual(Good, [N || N <- Good, value([N, <<"carriers">>, 1, <<"portability">>], Numbers)]),
              ?assertEqual('undefined', value([Bad, <<"carriers">>], Numbers)),
              ?assert(length(flush()) =< 11)
      end
     }
    ,{"a check that fails for another reason is not sent again in parts"
     ,fun() ->
              Self = self(),
              telnyx(fun(Numbers) -> Self ! {'checked', length(Numbers)}, {'ok', 429, [], <<"{}">>} end, fun approved/1),
              _ = numbers(lookup([?PORTABLE, ?REFUSED])),
              ?assertEqual([{'checked', 2}], flush())
      end
     }
    ,{"a request that crashes or never ends does not lose the others"
     ,fun() ->
              telnyx(fun checks/1
                    ,fun(?PORTABLE) -> timer:sleep('infinity');
                        (?REFUSED) -> error('crashed')
                     end),
              Numbers = numbers(lookup([?PORTABLE, ?REFUSED])),
              ?assertEqual('true', value([?PORTABLE, <<"carriers">>, 1, <<"portability">>], Numbers)),
              ?assertEqual('undefined', value([?PORTABLE, <<"losing_carrier">>], Numbers)),
              ?assertEqual('false', value([?REFUSED, <<"carriers">>, 1, <<"portability">>], Numbers))
      end
     }
    ,{"the lookup fails with Telnyx's reason when nothing was answered"
     ,fun() ->
              Refuse = fun(_) -> {'ok', 401, [], <<"{\"errors\":[{\"detail\":\"bad key\"}]}">>} end,
              telnyx(Refuse, Refuse),
              ?assertEqual({'error', {'unauthenticated', <<"bad key">>}}, lookup([?PORTABLE]))
      end
     }
    ,{"many numbers are checked in parts, and each is looked up once"
     ,fun() ->
              Self = self(),
              Many = [<<"+1415555", (integer_to_binary(N))/binary>> || N <- lists:seq(1000, 1249)],
              telnyx(fun(Numbers) -> Self ! {'checked', length(Numbers)}, checks(Numbers) end
                    ,fun(Number) -> Self ! {'looked_up', Number}, approved(Number) end
                    ),
              Numbers = numbers(lookup(Many ++ Many)),
              ?assertEqual(250, length([N || N <- Many, value([N, <<"carriers">>, 1, <<"portability">>], Numbers)])),
              Sent = flush(),
              ?assertEqual([50, 100, 100], lists:sort([L || {'checked', L} <- Sent])),
              ?assertEqual(Many, lists:sort([N || {'looked_up', N} <- Sent]))
      end
     }
    ,{"no numbers, no requests"
     ,fun() ->
              telnyx(fun(_) -> error('asked') end, fun(_) -> error('asked') end),
              ?assert(kz_json:is_empty(numbers(lookup([]))))
      end
     }
    ].

%% With `should_filter_rates' on, search results at another price are dropped.
rates() ->
    [{"replies without prices are not filtered by price"
     ,fun() ->
              meck:expect('kapps_config', 'get_is_true'
                         ,fun(_, <<"should_filter_rates">>, _) -> 'true';
                             (_, _, Default) -> Default
                          end),
              telnyx(fun checks/1, fun approved/1),
              ?assertEqual('true', value([?PORTABLE, <<"carriers">>, 1, <<"portability">>], numbers(lookup([?PORTABLE])))),

              Priced = fun(Id, Cost) ->
                               json([{<<"id">>, Id}
                                    ,{<<"cost_information">>, json([{<<"upfront_cost">>, Cost}, {<<"monthly_cost">>, <<"1.0">>}])}
                                    ])
                       end,
              Results = [Priced(<<"cheap">>, <<"1.0">>), Priced(<<"dear">>, <<"9.0">>)],
              put('telnyx2_http', fun('get', ["available_phone_numbers"], _, _) -> reply(Results) end),
              {'ok', Reply} = knm_telnyx2_util:try_req('get', ["available_phone_numbers"]),
              ?assertEqual([<<"cheap">>], [value(<<"id">>, R) || R <- value(<<"data">>, Reply)])
      end
     }
    ].

%%%=============================================================================
%%% A stand-in for Telnyx, which takes only the two requests it documents
%%%=============================================================================
telnyx(Check, Lookup) ->
    put('telnyx2_http'
       ,fun('post', ["portability_checks"], [], Body) ->
                [<<"phone_numbers">>] = kz_json:get_keys(Body),
                Check(kz_json:get_list_value(<<"phone_numbers">>, Body));
           ('get', ["number_lookup", "%2B" ++ Digits], [], _) ->
                Lookup(list_to_binary([$+ | Digits]))
        end).

checks(Numbers) ->
    reply([json([{<<"record_type">>, <<"portability_check_result">>}
                ,{<<"phone_number">>, Number}
                ,{<<"portable">>, Number =/= ?REFUSED}
                ,{<<"fast_portable">>, 'false'}
                ,{<<"not_portable_reason">>, case Number of ?REFUSED -> <<"No coverage">>; _ -> <<>> end}
                ])
           || Number <- Numbers
          ]).

approved(Number) ->
    looked_up(Number, [{<<"lrn">>, <<"2245701999">>}
                      ,{<<"ported_status">>, <<"Y">>}
                      ,{<<"line_type">>, <<"voip">>}
                      ,{<<"spid">>, <<"073H">>}
                      ,{<<"spid_carrier_name">>, <<"Telnyx/4">>}
                      ]).

not_approved(Number) ->
    looked_up(Number, [{<<"lrn">>, <<"224570XXXX">>}
                      ,{<<"ported_status">>, <<>>}
                      ,{<<"line_type">>, <<"mobile">>}
                      ,{<<"spid">>, <<>>}
                      ,{<<"spid_carrier_name">>, <<"Pacific Bell">>}
                      ]).

looked_up(Number, Portability) ->
    reply(json([{<<"record_type">>, <<"number_lookup">>}
               ,{<<"phone_number">>, Number}
               ,{<<"portability">>, json([{<<"city">>, <<"WAUKEGAN">>}, {<<"state">>, <<"Illinois">>} | Portability])}
               ])).

reply(Data) -> {'ok', 200, [], kz_json:encode(json([{<<"data">>, Data}]))}.

%%%=============================================================================
%%% Helpers
%%%=============================================================================
lookup(Numbers) ->
    knm_gen_lnp:lookup(?RESELLER_ACCOUNT_ID, Numbers).

numbers({'ok', Answer}) -> kz_json:get_json_value(<<"numbers">>, Answer).

value(Key, JObj) -> kz_json:get_value(Key, JObj).

json(Props) -> kz_json:from_list(Props).

flush() ->
    receive Message -> [Message | flush()] after 0 -> [] end.
