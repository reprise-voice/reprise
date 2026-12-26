%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2016-2025, 2600Hz
%%% @doc
%%% @author James Aimonetti
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_carriers_find_tests).

-include_lib("eunit/include/eunit.hrl").
-include("../src/knm.hrl").

-export([db_dependant/0]).

knm_carriers_find_test_() ->
    knm_test_util:start_db(fun db_dependant/0).

db_dependant() ->
    [carrier_info()
    ,is_number_billable()
    ,check()
    ,find_local()
    ,find_nothing()
    ,removed_carrier()
    ,saved_list_names_removed_carrier()
    ].

carrier_info() ->
    InfoJObj1 = knm_carriers:info(?MASTER_ACCOUNT_ID, ?RESELLER_ACCOUNT_ID, ?RESELLER_ACCOUNT_ID),
    InfoJObj2 = knm_carriers:info(?MASTER_ACCOUNT_ID, ?CHILD_ACCOUNT_ID, ?RESELLER_ACCOUNT_ID),
    InfoJObj3 = knm_carriers:info(?MASTER_ACCOUNT_ID, ?CHILD_ACCOUNT_ID, 'undefined'),
    InfoJObj4 = knm_carriers:info(?MASTER_ACCOUNT_ID, ?CHILD_ACCOUNT_ID, ?CHILD_ACCOUNT_ID),
    InfoJObj5 = knm_carriers:info(?RESELLER_ACCOUNT_ID, ?RESELLER_ACCOUNT_ID, ?RESELLER_ACCOUNT_ID),
    InfoJObj6 = knm_carriers:info(?CHILD_ACCOUNT_ID, ?CHILD_ACCOUNT_ID, ?CHILD_ACCOUNT_ID),
    [?_assertEqual(10, kz_json:get_value(<<"maximal_prefix_length">>, InfoJObj1))
    ,?_assertEqual(10, kz_json:get_value(<<"maximal_prefix_length">>, InfoJObj2))
    ,?_assertEqual(10, kz_json:get_value(<<"maximal_prefix_length">>, InfoJObj3))
    ,?_assertEqual(3, kz_json:get_value(<<"maximal_prefix_length">>, InfoJObj4))
    ,?_assert(lists:member(<<"local">>, kz_json:get_value(<<"usable_carriers">>, InfoJObj4)))
    ,?_assert(sets:is_subset(sets:from_list([?NUMBER_STATE_IN_SERVICE
                                            ,?NUMBER_STATE_RESERVED
                                            ,?NUMBER_STATE_AVAILABLE
                                            ])
                            ,sets:from_list(kz_json:get_value(<<"usable_creation_states">>, InfoJObj4))
                            )
             )
    ,?_assertEqual([?NUMBER_STATE_IN_SERVICE, ?NUMBER_STATE_RESERVED]
                  ,lists:usort(kz_json:get_value(<<"usable_creation_states">>, InfoJObj5))
                  )
    ,?_assertEqual([], kz_json:get_value(<<"usable_creation_states">>, InfoJObj6))
    ].

is_number_billable() ->
    [PN1] = knm_pipe:succeeded(knm_ops:get([?TEST_OLD1_NUM])),
    PN2 = knm_phone_number:set_module_name(PN1, <<"knm_bandwidth2">>),
    PN3 = knm_phone_number:set_module_name(PN1, <<"wnm_pacwest">>),
    [?_assertEqual('false', knm_carriers:is_number_billable(PN1))
    ,?_assertEqual('true', knm_carriers:is_number_billable(PN2))
    ,?_assertEqual('true', knm_carriers:is_number_billable(PN3))
    ].

check() ->
    Nums = [?TEST_AVAILABLE_NUM
           ,?TEST_IN_SERVICE_NUM
           ,?TEST_IN_SERVICE_WITH_HISTORY_NUM
           ,?TEST_EXISTING_TOLL
           ],
    [?_assertEqual(kz_json:new(), knm_carriers:check([]))
    ,{"Checking numbers against unconfigured carriers"
     ,?_assertEqual(#{?TEST_AVAILABLE_NUM => <<"error">>
                     ,?TEST_IN_SERVICE_NUM => <<"error">>
                     ,?TEST_IN_SERVICE_WITH_HISTORY_NUM => <<"error">>
                     ,?TEST_EXISTING_TOLL => <<"error">>
                     }
                   ,kz_json:to_map(knm_carriers:check(Nums))
                   )
     }
    ].

find_local() ->
    [{"Finding local numbers not supported"
     ,?_assertMatch({'error', 'not_available'}, knm_local:find_numbers(<<"415">>, 1, []))
     }
    ].

find_nothing() ->
    {'setup'
    ,fun () -> {'ok', Pid} = knm_search:start_link(), Pid end
    ,fun gen_server:stop/1
    ,fun (_ReturnOfSetup) ->
             [{"A search that no carrier can answer yields no results"
              ,?_assertEqual([], knm_search:find([{'prefix', <<"415">>}]))
              }
             ]
     end
    }.

%% The number is saved with `knm_pacwest', a carrier module that is gone.
removed_carrier() ->
    [PN] = knm_pipe:succeeded(knm_ops:get([?TEST_IN_SERVICE_BAD_CARRIER_NUM])),
    Moved = knm_ops:update([PN], [{fun knm_phone_number:set_module_name/2, ?CARRIER_INVENTORY}]),
    [{"A number loads without its carrier module"
     ,?_assertEqual(<<"knm_pacwest">>, knm_phone_number:module_name(PN))
     }
    ,{"and can be moved to another one"
     ,?_assertEqual([?CARRIER_INVENTORY]
                   ,[knm_phone_number:module_name(PN1) || PN1 <- knm_pipe:succeeded(Moved)]
                   )
     }
    ].

%% A cluster can have the list of carriers saved from before one was removed.
saved_list_names_removed_carrier() ->
    [{"A removed carrier in the saved list is not offered"
     ,fun() ->
              meck:new('kapps_config', ['passthrough']),
              meck:expect('kapps_config'
                         ,'get_ne_binaries'
                         ,fun(_, <<"all_available_carrier_modules">>, _) ->
                                  [?CARRIER_LOCAL, <<"knm_pacwest">>, ?CARRIER_INVENTORY];
                             (Category, Key, Default) ->
                                  meck:passthrough([Category, Key, Default])
                          end
                         ),
              try
                  ?assertEqual([?CARRIER_LOCAL, ?CARRIER_INVENTORY], knm_carriers:all_modules()),
                  Info = knm_carriers:info(?MASTER_ACCOUNT_ID, ?CHILD_ACCOUNT_ID, ?RESELLER_ACCOUNT_ID),
                  ?assertEqual([<<"local">>, <<"inventory">>], kz_json:get_value(<<"usable_carriers">>, Info))
              after
                  meck:unload('kapps_config')
              end
      end
     }
    ].
