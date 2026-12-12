%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc A call's control moving from one node to another.
%%%
%%% The second half runs two real control processes, one for each node, in
%%% this one. The broker between them is stood in for by `route/2': what is
%%% published to an address reaches the process it names, and the process
%%% that has registered to answer for that address, as it would through the
%%% two nodes' queues.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(ecallmgr_handover_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("amqp_client/include/amqp_client.hrl").

-define(NODE, 'freeswitch@fs-1.test').
-define(OLD_QUEUE, <<"callctl-old">>).
-define(NEW_QUEUE, <<"callctl-new">>).
-define(TEST_PROCESS, {?MODULE, 'test_process'}).
%% What the broker loses, by name.
-define(LOST, {?MODULE, 'lost'}).
%% What the stand-in media server holds in `Call-Control-Kept'.
-define(KEPT, {?MODULE, 'kept'}).

%%%=============================================================================
%%% What the nodes say
%%%=============================================================================

address_test_() ->
    [{"an address is a process and the queue it is reached through"
     ,?_assertEqual({<<"callctl-1">>, <<"<0.123.0>">>}
                   ,ecallmgr_handover:alias(<<"pid://<0.123.0>/callctl-1">>)
                   )
     }
    ,{"what kapi makes of a queue and a process comes apart the same"
     ,?_assertEqual(ecallmgr_handover:alias(<<"callctl-1">>, self())
                   ,ecallmgr_handover:alias(kapi:encode_pid(<<"callctl-1">>, self()))
                   )
     }
    ,{"a bare queue name is not an address"
     ,?_assertEqual('undefined', ecallmgr_handover:alias(<<"callctl-1">>))
     }
    ].

offer_test_() ->
    Aliases = [{<<"callctl-2">>, <<"<0.9.0>">>}, {<<"callctl-1">>, <<"<0.7.0>">>}],
    Offer = over_the_wire(ecallmgr_handover:offer([{'offer_id', <<"offer-1">>}
                                                  ,{'call_id', <<"call-1">>}
                                                  ,{'node', ?NODE}
                                                  ,{'fetch_id', <<"fetch-1">>}
                                                  ,{'reply_to', <<"pid://<0.9.0>/callctl-2">>}
                                                  ,{'aliases', Aliases}
                                                  ])),
    [{"an offer is an offer", ?_assertEqual('offer', ecallmgr_handover:type(Offer))}
    ,{"it names the call", ?_assertEqual(<<"call-1">>, ecallmgr_handover:call_id(Offer))}
    ,{"and its media server", ?_assertEqual(<<"freeswitch@fs-1.test">>, ecallmgr_handover:media_node(Offer))}
    ,{"and what its applications hold", ?_assertEqual(<<"fetch-1">>, ecallmgr_handover:fetch_id(Offer))}
    ,{"and where to answer", ?_assertEqual(<<"pid://<0.9.0>/callctl-2">>, ecallmgr_handover:reply_to(Offer))}
    ,{"and every address the call was controlled at, the latest first"
     ,?_assertEqual(Aliases, ecallmgr_handover:aliases(Offer))
     }
    ,{"the answer names the offer and the new address"
     ,?_assertMatch({'ready', <<"offer-1">>, <<"pid://<0.1.0>/callctl-3">>}
                   ,begin
                        Ready = over_the_wire(ecallmgr_handover:ready(Offer, <<"pid://<0.1.0>/callctl-3">>)),
                        {ecallmgr_handover:type(Ready)
                        ,ecallmgr_handover:offer_id(Ready)
                        ,ecallmgr_handover:control_queue(Ready)
                        }
                    end
                   )
     }
    ,{"the new process says it has the call, to where the offer said to answer"
     ,?_assertMatch({'taken', <<"offer-1">>, <<"call-1">>}
                   ,begin
                        Taken = over_the_wire(ecallmgr_handover:taken(Offer)),
                        {ecallmgr_handover:type(Taken)
                        ,ecallmgr_handover:offer_id(Taken)
                        ,ecallmgr_handover:call_id(Taken)
                        }
                    end
                   )
     }
    ,{"a command is not one of these"
     ,?_assertEqual('undefined', ecallmgr_handover:type(command(<<"call-1">>, <<"cmd-1">>)))
     }
    ].

commit_test_() ->
    Running = command(<<"call-1">>, <<"cmd-1">>),
    Snapshot = #{call_id => <<"call-1">>
                ,fetch_id => <<"fetch-2">>
                ,command_q => [command(<<"call-1">>, <<"cmd-2">>), command(<<"call-1">>, <<"cmd-3">>)]
                ,current_app => <<"noop">>
                ,current_cmd => Running
                ,current_cmd_uuid => <<"uuid-1">>
                ,event_uuids => [<<"uuid-0">>]
                ,msg_id => <<"cmd-1">>
                ,other_legs => [<<"call-2">>]
                ,controller_q => <<"controller">>
                ,initial_ccvs => kz_json:from_list([{<<"Account-ID">>, <<"account-1">>}])
                ,ran => [{1765000000000001, 42}, {0, 7}]
                },
    Idle = Snapshot#{fetch_id := 'undefined'
                    ,command_q := []
                    ,current_app := 'undefined'
                    ,current_cmd := 'undefined'
                    ,current_cmd_uuid := 'undefined'
                    ,event_uuids := []
                    ,msg_id := 'undefined'
                    ,other_legs := []
                    ,controller_q := 'undefined'
                    ,initial_ccvs := 'undefined'
                    ,ran := []
                    },
    [{"a call's commands arrive as they left"
     ,?_assertEqual(Snapshot
                   ,ecallmgr_handover:snapshot(over_the_wire(ecallmgr_handover:commit(<<"offer-1">>, Snapshot)))
                   )
     }
    ,{"and so does a call with none"
     ,?_assertEqual(Idle
                   ,ecallmgr_handover:snapshot(over_the_wire(ecallmgr_handover:commit(<<"offer-1">>, Idle)))
                   )
     }
    ,{"a forwarded command arrives with what it is known by"
     ,?_assertEqual({Running, {1765000000000001, 42}}
                   ,begin
                        Forwarded = over_the_wire(ecallmgr_handover:command({1765000000000001, 42}, Running)),
                        {ecallmgr_handover:forwarded(Forwarded), ecallmgr_handover:forwarded_key(Forwarded)}
                    end
                   )
     }
    ].

key_test_() ->
    Command = command(<<"call-1">>, <<"cmd-1">>),
    Stamped = #'P_basic'{timestamp=1765000000000001},
    Key = ecallmgr_handover:key(Stamped, Command),
    [{"the same command is known the same way on every node"
     ,?_assertEqual(Key, ecallmgr_handover:key(Stamped, over_the_wire(Command)))
     }
    ,{"the same words published again are another command"
     ,?_assertNotEqual(Key, ecallmgr_handover:key(#'P_basic'{timestamp=1765000000000002}, Command))
     }
    ,{"another command published at the same moment is another command"
     ,?_assertNotEqual(Key, ecallmgr_handover:key(Stamped, command(<<"call-1">>, <<"cmd-2">>)))
     }
    ,{"a command that was not stamped is known by what it says"
     ,?_assertMatch({0, _Hash}, ecallmgr_handover:key(#'P_basic'{}, Command))
     }
    ,{"a command that was run is remembered"
     ,?_assert(ecallmgr_handover:is_remembered(Key, ecallmgr_handover:remember(Key, #{})))
     }
    ,{"and one that was not is not"
     ,?_assertNot(ecallmgr_handover:is_remembered(Key, ecallmgr_handover:remember([{1, 1}, {2, 2}], #{})))
     }
    ].

%%%=============================================================================
%%% A call moving
%%%=============================================================================

handover_test_() ->
    {'setup'
    ,fun setup/0
    ,fun cleanup/1
    ,[{"a call moves with what it is running and what is waiting", fun a_call_moves_with_its_commands/0}
     ,{"a command sent to the old address is run once, on the new node", fun a_command_sent_to_the_old_address_is_run_once/0}
     ,{"a command the old process had not got to is not lost", fun a_command_the_old_process_had_not_got_to_is_not_lost/0}
     ,{"a flush sent before the new node answered runs before a connect sent after"
      ,fun a_flush_sent_before_the_answer_runs_before_a_connect/0
      }
     ,{"a channel replaced as the call moves is controlled by the new process"
      ,fun a_channel_replaced_as_the_call_moves_is_followed/0
      }
     ,{"a replacement both processes hear is made once"
      ,{'timeout', 10, fun a_replacement_heard_twice_is_made_once/0}
      }
     ,{"a flush handled just before the call moves is not left half done"
      ,fun a_flush_just_before_the_move_is_not_left_half_done/0
      }
     ,{"a command that finished as the call moved is not waited on"
      ,fun a_command_that_finished_as_the_call_moved_is_not_waited_on/0
      }
     ,{"the new node names itself on the call's channel", fun the_new_node_names_itself_on_the_channel/0}
     ,{"a call that moved once can move again, and every old address still works", fun a_call_can_move_again/0}
     ,{"an offer no node takes leaves the call where it is", fun an_offer_no_node_takes_leaves_the_call/0}
     ,{"a node that answers an offer that is over is turned away", fun a_late_answer_is_turned_away/0}
     ,{"a call that has ended is not offered", fun a_call_that_has_ended_is_not_offered/0}
     ,{"the old process goes when the call does", fun the_old_process_goes_with_the_call/0}
     ,{"a call routed again while it is on offer is taken as its applications know it"
      ,fun a_call_routed_again_while_on_offer/0
      }
     ,{"a channel is only taken from the node that offered it", fun a_channel_is_only_taken_from_the_node_that_offered_it/0}
     ,{"a call no process says it took stays where it was"
      ,{'timeout', 20, fun a_call_no_process_says_it_took_stays/0}
      }
     ,{"a process that took a call names itself on the channel a second time"
      ,{'timeout', 30, fun a_process_that_took_a_call_names_itself_again/0}
      }
     ,{"a process that kept its call names itself on the channel a second time"
      ,{'timeout', 30, fun a_process_that_kept_its_call_names_itself_again/0}
      }
     ,{"and does not, once the call has moved after all"
      ,{'timeout', 30, fun a_process_whose_call_then_moved_does_not_name_itself/0}
      }
     ,{"an offer a node cannot take is passed on, so many times", fun an_offer_is_passed_on_so_many_times/0}
     ,{"a process that took a call lets go of it when the old one did not hear"
      ,{'timeout', 20, fun a_process_that_was_not_heard_lets_go/0}
      }
     ,{"a process that took a call and was told nothing finds on the channel that it was kept"
      ,{'timeout', 30, fun a_process_that_was_told_nothing_lets_go/0}
      }
     ,{"a process that took a call keeps it when the channel does not say it was kept"
      ,{'timeout', 30, fun a_process_whose_call_was_not_kept_stays/0}
      }
     ,{"a call kept twice says on its channel it was kept from both offers"
      ,{'timeout', 30, fun a_call_kept_twice_names_both_offers/0}
      }
     ,{"a process finds its offer among those the call was kept from", fun a_process_finds_its_offer_among_the_kept/0}
     ]
    }.

setup() ->
    {'ok', _} = application:ensure_all_started('gproc'),
    Mocked = ['kz_amqp_util', 'ecallmgr_handover_listener', 'ecallmgr_usurp_monitor', 'freeswitch', 'ecallmgr_call_command'],
    _ = [catch meck:unload(Module) || Module <- Mocked],
    meck:new('kz_amqp_util', ['passthrough', 'no_link']),
    meck:expect('kz_amqp_util', 'callctl_publish', fun(To, Payload) -> route(To, Payload) end),
    meck:expect('kz_amqp_util', 'callctl_publish', fun(To, Payload, _ContentType, _Props) -> route(To, Payload) end),
    meck:new('ecallmgr_handover_listener', ['non_strict', 'no_link']),
    meck:expect('ecallmgr_handover_listener', 'answer_for', fun answer_for/1),
    meck:new('ecallmgr_usurp_monitor', ['non_strict', 'no_link']),
    meck:expect('ecallmgr_usurp_monitor', 'register', fun(_Type, _CallId, _FetchId) -> 'ok' end),
    meck:new('freeswitch', ['non_strict', 'no_link']),
    meck:expect('freeswitch', 'api', fun(_Node, _Command, _Arg) -> {'ok', <<"+OK">>} end),
    meck:new('ecallmgr_call_command', ['non_strict', 'no_link']),
    meck:expect('ecallmgr_call_command', 'exec_cmd', fun exec_cmd/3),
    Mocked.

cleanup(Mocked) ->
    _ = persistent_term:erase(?TEST_PROCESS),
    _ = persistent_term:erase(?LOST),
    _ = persistent_term:erase(?KEPT),
    lists:foreach(fun meck:unload/1, Mocked).

a_call_moves_with_its_commands() ->
    CallId = <<"call-moves">>,
    Old = old_process(CallId),
    send(Old, ?OLD_QUEUE, command(CallId, <<"cmd-1">>)),
    send(Old, ?OLD_QUEUE, command(CallId, <<"cmd-2">>)),
    ?assertEqual({Old, <<"cmd-1">>}, ran()),
    Before = eventually(Old, fun(#{queued := Queued}) -> Queued =:= 1 end),
    New = hand_over(Old),
    After = ecallmgr_call_control:drain_info(New),
    ?assertMatch(#{current_app := <<"noop">>, queued := 1, handover := 'undefined'}, Before),
    ?assertMatch(#{call_id := CallId, node := ?NODE, current_app := <<"noop">>, queued := 1, handover := 'undefined'}
                ,After
                ),
    %% What was running finishes, and the new process runs what waited.
    New ! execute_complete(CallId, <<"cmd-1">>),
    ?assertEqual({New, <<"cmd-2">>}, ran()),
    ?assertEqual('nothing', ran(100)),
    stop([Old, New]).

a_command_sent_to_the_old_address_is_run_once() ->
    CallId = <<"call-once">>,
    Old = old_process(CallId),
    New = hand_over(Old),
    %% It reaches the old process, which forwards it, and the new one, which
    %% answers for the old address.
    send(Old, ?OLD_QUEUE, command(CallId, <<"cmd-1">>)),
    ?assertEqual({New, <<"cmd-1">>}, ran()),
    New ! execute_complete(CallId, <<"cmd-1">>),
    ?assertEqual('nothing', ran(200)),
    ?assertMatch(#{queued := 0}, ecallmgr_call_control:drain_info(New)),
    %% And one sent to the new address is run as any command is.
    send(New, ?NEW_QUEUE, command(CallId, <<"cmd-2">>)),
    ?assertEqual({New, <<"cmd-2">>}, ran()),
    stop([Old, New]).

%% It was in the old process's mailbox behind the node's answer, so it is not
%% among the commands the old process gave up, and the node that took the
%% call was not yet answering for the address when it was published.
a_command_the_old_process_had_not_got_to_is_not_lost() ->
    CallId = <<"call-in-flight">>,
    Old = old_process(CallId),
    'ok' = ecallmgr_call_control:handover(Old),
    Offer = offered(),
    'ok' = sys:suspend(Old),
    New = new_process(Offer, ?NEW_QUEUE),
    'ok' = answered(Old, 200),
    Old ! {'kapi', {{<<"callctl">>, ?OLD_QUEUE, {#'P_basic'{timestamp=1}, #'basic.deliver'{routing_key=?OLD_QUEUE}}}
                   ,{'call', 'command'}
                   ,command(CallId, <<"cmd-1">>)
                   }},
    'ok' = sys:resume(Old),
    ?assertEqual({New, <<"cmd-1">>}, ran()),
    ?assertEqual('nothing', ran(100)),
    stop([Old, New]).

%% A caller on hold is connected to an agent: a flush to stop the hold
%% media, then the connect. The flush reached only the old process, before
%% the new node answered for its address, and the old process had not read
%% it when the new node said it was ready. The connect reached both.
a_flush_sent_before_the_answer_runs_before_a_connect() ->
    CallId = <<"call-flush-then-connect">>,
    Old = old_process(CallId),
    send(Old, ?OLD_QUEUE, command(CallId, <<"hold">>)),
    ?assertEqual({Old, <<"hold">>}, ran()),
    'ok' = ecallmgr_call_control:handover(Old),
    Offer = offered(),
    'ok' = sys:suspend(Old),
    meck:reset('freeswitch'),
    send(Old, ?OLD_QUEUE, command(CallId, <<"flush">>, <<"flush">>)),
    New = new_process(Offer, ?NEW_QUEUE),
    'ok' = mailbox_holds(Old, 2, 200),
    send(Old, ?OLD_QUEUE, command(CallId, <<"connect">>)),
    'ok' = sys:resume(Old),
    %% The flush breaks into the hold and its command runs, before the call
    %% is given away.
    ?assertEqual({Old, <<"flush">>}, ran()),
    _ = eventually(Old, fun(#{handover := Handover}) -> Handover =:= 'moved' end),
    _ = eventually(New, fun(#{handover := Handover}) -> Handover =:= 'undefined' end),
    ?assertEqual('nothing', ran(200)),
    %% The connect runs after it, once.
    New ! execute_complete(CallId, <<"flush">>),
    ?assertEqual({New, <<"connect">>}, ran()),
    ?assertEqual('nothing', ran(200)),
    ?assertEqual(1, meck:num_calls('freeswitch', 'api', [?NODE, 'uuid_break', <<CallId/binary, " all">>])),
    stop([Old, New]).

%% The new node heard the channel was replaced before the new process
%% listened for it, and the old node heard it after the old process let go.
a_channel_replaced_as_the_call_moves_is_followed() ->
    CallId = <<"call-replaced">>,
    Replacement = <<"leg-replacement">>,
    Mocked = replacement_found(Replacement),
    Old = old_process(CallId),
    'ok' = ecallmgr_call_control:handover(Old),
    Offer = offered(),
    'ok' = sys:suspend(Old),
    New = new_process(Offer, ?NEW_QUEUE),
    'ok' = mailbox_holds(Old, 1, 200),
    Old ! channel_replaced(CallId, ecallmgr_handover:fetch_id(Offer), Replacement),
    'ok' = sys:resume(Old),
    _ = eventually(New, fun(#{call_id := Id}) -> Id =:= Replacement end),
    %% A command sent where the applications have always sent them runs on
    %% the channel that replaced the call's.
    send(Old, ?OLD_QUEUE, command(CallId, <<"cmd-1">>)),
    ?assertEqual({New, <<"cmd-1">>}, ran()),
    %% The mock says it ran before meck records the call, so wait for the
    %% record rather than read the history at once.
    ?assertEqual('ok', meck:wait('ecallmgr_call_command', 'exec_cmd', [?NODE, Replacement, '_'], 1000)),
    stop([Old, New]),
    meck:unload(Mocked).

a_replacement_heard_twice_is_made_once() ->
    CallId = <<"call-replaced-twice">>,
    Replacement = <<"leg-replacement-2">>,
    Mocked = replacement_found(Replacement),
    Old = old_process(CallId),
    'ok' = ecallmgr_call_control:handover(Old),
    Offer = offered(),
    'ok' = sys:suspend(Old),
    New = new_process(Offer, ?NEW_QUEUE),
    'ok' = mailbox_holds(Old, 1, 200),
    Replaced = channel_replaced(CallId, ecallmgr_handover:fetch_id(Offer), Replacement),
    Old ! Replaced,
    New ! Replaced,
    meck:reset('freeswitch'),
    'ok' = sys:resume(Old),
    _ = eventually(New, fun(#{call_id := Id}) -> Id =:= Replacement end),
    _ = eventually(Old, fun(#{handover := Handover}) -> Handover =:= 'moved' end),
    %% A process that is given a replacement channel names itself on it a
    %% moment later.
    timer:sleep(2500),
    Named = [Call || {_Pid, {'freeswitch', 'api', [_Node, 'kz_uuid_setvar_multi_encoded', <<Leg:(byte_size(Replacement))/binary, " ", _/binary>>]}, _Result}=Call
                         <- meck:history('freeswitch'),
                     Leg =:= Replacement
            ],
    ?assertEqual(1, length(Named)),
    stop([Old, New]),
    meck:unload(Mocked).

%% The flush breaks into what is running and sends the process an advance,
%% which is behind the node's answer in its mailbox. The call is given away
%% with the flush's command running, not waiting on what it broke into.
a_flush_just_before_the_move_is_not_left_half_done() ->
    CallId = <<"call-flushed">>,
    Old = old_process(CallId),
    send(Old, ?OLD_QUEUE, command(CallId, <<"cmd-1">>)),
    ?assertEqual({Old, <<"cmd-1">>}, ran()),
    'ok' = ecallmgr_call_control:handover(Old),
    Offer = offered(),
    'ok' = sys:suspend(Old),
    gen_server:cast(Old, {'dialplan', command(CallId, <<"cmd-2">>, <<"flush">>)}),
    New = new_process(Offer, ?NEW_QUEUE),
    'ok' = mailbox_holds(Old, 2, 200),
    'ok' = sys:resume(Old),
    ?assertEqual({Old, <<"cmd-2">>}, ran()),
    _ = eventually(Old, fun(#{handover := Handover}) -> Handover =:= 'moved' end),
    ?assertMatch(#{current_app := <<"noop">>, queued := 0}
                ,eventually(New, fun(#{handover := Handover}) -> Handover =:= 'undefined' end)
                ),
    %% What the flush broke into says it finished, late, and changes nothing.
    New ! execute_complete(CallId, <<"cmd-1">>),
    send(New, ?NEW_QUEUE, command(CallId, <<"cmd-3">>)),
    ?assertEqual('nothing', ran(200)),
    %% The flush's command finishing does.
    New ! execute_complete(CallId, <<"cmd-2">>),
    ?assertEqual({New, <<"cmd-3">>}, ran()),
    stop([Old, New]).

%% The new node heard the running command finish before the new process
%% listened for it, and the old node heard it after the old process let go.
a_command_that_finished_as_the_call_moved_is_not_waited_on() ->
    CallId = <<"call-straddled">>,
    Old = old_process(CallId),
    send(Old, ?OLD_QUEUE, command(CallId, <<"cmd-1">>)),
    send(Old, ?OLD_QUEUE, command(CallId, <<"cmd-2">>)),
    ?assertEqual({Old, <<"cmd-1">>}, ran()),
    _ = eventually(Old, fun(#{queued := Queued}) -> Queued =:= 1 end),
    New = hand_over(Old),
    Old ! execute_complete(CallId, <<"cmd-1">>),
    ?assertEqual({New, <<"cmd-2">>}, ran()),
    %% The new node's word of it, late, and the old node's again, change
    %% nothing.
    New ! execute_complete(CallId, <<"cmd-1">>),
    Old ! execute_complete(CallId, <<"cmd-1">>),
    ?assertEqual('nothing', ran(200)),
    ?assertMatch(#{current_app := <<"noop">>, queued := 0}, ecallmgr_call_control:drain_info(New)),
    %% And what the new process runs next finishes as any command does.
    New ! execute_complete(CallId, <<"cmd-2">>),
    _ = eventually(New, fun(#{current_app := App}) -> App =:= 'undefined' end),
    stop([Old, New]).

the_new_node_names_itself_on_the_channel() ->
    CallId = <<"call-named">>,
    Old = old_process(CallId),
    meck:reset('freeswitch'),
    New = hand_over(Old),
    Expected = list_to_binary([CallId
                              ," ^^;Call-Control-Queue=", kapi:encode_pid(?NEW_QUEUE, New)
                              ,";Call-Control-PID=", kz_term:to_binary(New)
                              ,";ecallmgr_Ecallmgr-Node=", kz_term:to_binary(node())
                              ,";Call-Control-Node=", kz_term:to_binary(node())
                              ]),
    ?assertEqual('ok', meck:wait('freeswitch', 'api', [?NODE, 'kz_uuid_setvar_multi_encoded', Expected], 1000)),
    stop([Old, New]).

a_call_can_move_again() ->
    CallId = <<"call-twice">>,
    First = old_process(CallId),
    Second = hand_over(First),
    'ok' = ecallmgr_call_control:handover(Second),
    Offer = offered(),
    Third = new_process(Offer, <<"callctl-newer">>),
    _ = eventually(Second, fun(#{handover := Handover}) -> Handover =:= 'moved' end),
    ?assertEqual([ecallmgr_handover:alias(?NEW_QUEUE, Second), ecallmgr_handover:alias(?OLD_QUEUE, First)]
                ,ecallmgr_handover:aliases(Offer)
                ),
    %% The address the applications were first given.
    send(First, ?OLD_QUEUE, command(CallId, <<"cmd-1">>)),
    ?assertEqual({Third, <<"cmd-1">>}, ran()),
    ?assertEqual('nothing', ran(200)),
    stop([First, Second, Third]).

an_offer_no_node_takes_leaves_the_call() ->
    CallId = <<"call-untaken">>,
    Old = old_process(CallId),
    'ok' = ecallmgr_call_control:handover(Old),
    Offer = offered(),
    ?assertMatch(#{handover := 'offered'}, ecallmgr_call_control:drain_info(Old)),
    %% Asked again while it is on offer, it does not offer itself twice.
    'ok' = ecallmgr_call_control:handover(Old),
    ?assertEqual('nothing', offered(100)),
    Old ! {'handover_timeout', ecallmgr_handover:offer_id(Offer)},
    ?assertMatch(#{handover := 'undefined'}, ecallmgr_call_control:drain_info(Old)),
    %% It is still the one that runs the call's commands.
    send(Old, ?OLD_QUEUE, command(CallId, <<"cmd-1">>)),
    ?assertEqual({Old, <<"cmd-1">>}, ran()),
    %% And it can be offered again.
    'ok' = ecallmgr_call_control:handover(Old),
    ?assertNotEqual(ecallmgr_handover:offer_id(Offer), ecallmgr_handover:offer_id(offered())),
    stop([Old]).

a_late_answer_is_turned_away() ->
    CallId = <<"call-late">>,
    Old = old_process(CallId),
    'ok' = ecallmgr_call_control:handover(Old),
    Offer = offered(),
    Old ! {'handover_timeout', ecallmgr_handover:offer_id(Offer)},
    New = new_process(Offer, ?NEW_QUEUE),
    Ref = monitor('process', New),
    Reason = receive {'DOWN', Ref, 'process', New, Why} -> Why after 2000 -> 'still_waiting' end,
    ?assertEqual('normal', Reason),
    ?assertMatch(#{handover := 'undefined'}, ecallmgr_call_control:drain_info(Old)),
    stop([Old]).

a_call_that_has_ended_is_not_offered() ->
    CallId = <<"call-ended">>,
    Old = old_process(CallId),
    Old ! channel_destroy(CallId),
    'ok' = ecallmgr_call_control:handover(Old),
    ?assertEqual('nothing', offered(200)),
    ?assertMatch(#{is_call_up := 'false', handover := 'undefined'}, ecallmgr_call_control:drain_info(Old)),
    stop([Old]).

the_old_process_goes_with_the_call() ->
    CallId = <<"call-over">>,
    Old = old_process(CallId),
    New = hand_over(Old),
    Ref = monitor('process', Old),
    Old ! channel_destroy(CallId),
    Reason = receive {'DOWN', Ref, 'process', Old, Why} -> Why after 2000 -> 'still_there' end,
    ?assertEqual('normal', Reason),
    stop([New]).

%% The applications commanding the call hold what the last route gave them,
%% and a process that holds anything else is usurped by them.
a_call_routed_again_while_on_offer() ->
    CallId = <<"call-rerouted">>,
    Old = old_process(CallId),
    'ok' = ecallmgr_call_control:handover(Old),
    Offer = offered(),
    Old ! channel_sync(CallId, <<"fetch-again">>),
    meck:reset('ecallmgr_usurp_monitor'),
    New = new_process(Offer, ?NEW_QUEUE),
    ?assertEqual('ok'
                ,meck:wait('ecallmgr_usurp_monitor', 'register', ['usurp_control', CallId, <<"fetch-again">>], 2000)
                ),
    ?assertNot(meck:called('ecallmgr_usurp_monitor', 'register'
                          ,['usurp_control', CallId, ecallmgr_handover:fetch_id(Offer)]
                          )),
    stop([Old, New]).

%% The node that offers a channel may not have heard that another has it.
a_channel_is_only_taken_from_the_node_that_offered_it() ->
    Named = fun(<<"leg-1 ", _/binary>>) -> {'ok', <<"ecallmgr@old.test">>};
               (<<"leg-2 ", _/binary>>) -> {'ok', <<"ecallmgr@other.test\n">>};
               (<<"leg-3 ", _/binary>>) -> {'ok', <<"_undef_">>};
               (_Gone) -> {'error', <<"No such channel!">>}
            end,
    meck:expect('freeswitch', 'api', fun(_Node, 'uuid_getvar', Arg) -> Named(Arg);
                                        (_Node, _Command, _Arg) -> {'ok', <<"+OK">>}
                                     end),
    Adopt = fun(UUID) -> ecallmgr_handover:adopt_events(?NODE, UUID, <<"ecallmgr@old.test">>) end,
    Taken = fun(UUID) ->
                    Arg = <<UUID/binary, " ^^;ecallmgr_Ecallmgr-Node=", (kz_term:to_binary(node()))/binary>>,
                    meck:called('freeswitch', 'api', [?NODE, 'kz_uuid_setvar_multi_encoded', Arg])
            end,
    Results = [Adopt(UUID) || UUID <- [<<"leg-1">>, <<"leg-2">>, <<"leg-3">>, <<"leg-4">>]],
    Named1 = [Taken(UUID) || UUID <- [<<"leg-1">>, <<"leg-2">>, <<"leg-3">>, <<"leg-4">>]],
    meck:expect('freeswitch', 'api', fun(_Node, _Command, _Arg) -> {'ok', <<"+OK">>} end),
    ?assertMatch(['taken', {'left', <<"ecallmgr@other.test">>}, 'taken', {'left', {'error', _}}], Results),
    ?assertEqual(['true', 'false', 'true', 'false'], Named1).

%% The node that answered the offer went before it could take the call: the
%% old process is given nothing back, and what was sent to it meanwhile is
%% not lost.
a_call_no_process_says_it_took_stays() ->
    CallId = <<"call-kept">>,
    Old = old_process(CallId),
    send(Old, ?OLD_QUEUE, command(CallId, <<"cmd-1">>)),
    ?assertEqual({Old, <<"cmd-1">>}, ran()),
    'ok' = ecallmgr_call_control:handover(Old),
    Offer = offered(),
    Gone = silent_process(),
    meck:reset('freeswitch'),
    ecallmgr_handover:publish_ready(Offer, kapi:encode_pid(<<"callctl-gone">>, Gone)),
    ?assertEqual('commit', said(Gone, 2000)),
    send(Old, ?OLD_QUEUE, command(CallId, <<"cmd-2">>)),
    ?assertEqual('abort', said(Gone, 10000)),
    %% The call is the old process's again, with the command that waited.
    Kept = eventually(Old, fun(#{queued := Queued}) -> Queued =:= 1 end),
    ?assertMatch(#{handover := 'undefined', current_app := <<"noop">>}, Kept),
    Old ! execute_complete(CallId, <<"cmd-1">>),
    ?assertEqual({Old, <<"cmd-2">>}, ran()),
    ?assertEqual('nothing', ran(100)),
    %% It names itself on the channel again: the other process may have.
    Expected = kept_variables(CallId, Old, Offer),
    ?assertEqual('ok', meck:wait('freeswitch', 'api', [?NODE, 'kz_uuid_setvar_multi_encoded', Expected], 1000)),
    %% And the call can be offered again.
    'ok' = ecallmgr_call_control:handover(Old),
    ?assertNotEqual(ecallmgr_handover:offer_id(Offer), ecallmgr_handover:offer_id(offered())),
    exit(Gone, 'kill'),
    stop([Old]).

%% A process that was given the call under an offer before this one, late,
%% names itself on the channel and then lets go: after the process that
%% took the call has named itself, it may be. That one names itself once
%% more when it can no longer happen, and not again after that.
a_process_that_took_a_call_names_itself_again() ->
    CallId = <<"call-taken-twice">>,
    Old = old_process(CallId),
    meck:reset('freeswitch'),
    New = hand_over(Old),
    Expected = list_to_binary([CallId
                              ," ^^;Call-Control-Queue=", kapi:encode_pid(?NEW_QUEUE, New)
                              ,";Call-Control-PID=", kz_term:to_binary(New)
                              ,";ecallmgr_Ecallmgr-Node=", kz_term:to_binary(node())
                              ,";Call-Control-Node=", kz_term:to_binary(node())
                              ]),
    Named = [?NODE, 'kz_uuid_setvar_multi_encoded', Expected],
    ?assertEqual('ok', meck:wait(1, 'freeswitch', 'api', Named, 1000)),
    ?assertEqual('ok', meck:wait(2, 'freeswitch', 'api', Named, 8000)),
    timer:sleep(1500),
    ?assertEqual(2, meck:num_calls('freeswitch', 'api', Named)),
    stop([Old, New]).

%% The process a kept call was given to can have the call late, name itself
%% on the channel after the old one did, and then let go. The old process
%% names itself once more when that can no longer happen.
a_process_that_kept_its_call_names_itself_again() ->
    CallId = <<"call-kept-twice">>,
    Old = old_process(CallId),
    {Offer, Gone} = keeps_its_call(Old),
    Expected = kept_variables(CallId, Old, Offer),
    Named = [?NODE, 'kz_uuid_setvar_multi_encoded', Expected],
    ?assertEqual('ok', meck:wait(1, 'freeswitch', 'api', Named, 1000)),
    ?assertEqual('ok', meck:wait(2, 'freeswitch', 'api', Named, 8000)),
    timer:sleep(1500),
    ?assertEqual(2, meck:num_calls('freeswitch', 'api', Named)),
    exit(Gone, 'kill'),
    stop([Old]).

%% A call that was kept and then taken by another node is that node's: the
%% process that kept it leaves the channel alone.
a_process_whose_call_then_moved_does_not_name_itself() ->
    CallId = <<"call-kept-then-moved">>,
    Old = old_process(CallId),
    {Offer, Gone} = keeps_its_call(Old),
    Named = [?NODE, 'kz_uuid_setvar_multi_encoded', kept_variables(CallId, Old, Offer)],
    ?assertEqual('ok', meck:wait(1, 'freeswitch', 'api', Named, 1000)),
    New = hand_over(Old),
    timer:sleep(7000),
    ?assertEqual(1, meck:num_calls('freeswitch', 'api', Named)),
    ?assertMatch(#{handover := 'moved'}, ecallmgr_call_control:drain_info(Old)),
    exit(Gone, 'kill'),
    stop([Old, New]).

%% A node that is not connected to the call's media server puts the offer
%% back for another, and the offer counts the nodes that did.
an_offer_is_passed_on_so_many_times() ->
    persistent_term:put(?TEST_PROCESS, self()),
    flush(),
    Adopt = over_the_wire(ecallmgr_handover:adopt(<<"leg-far">>, ?NODE)),
    Passed = lists:foldl(fun(_Hop, Offer) ->
                                 'ok' = ecallmgr_handover:pass_on(Offer),
                                 offered()
                         end
                        ,Adopt
                        ,lists:seq(1, 8)
                        ),
    ?assertEqual('adopt', ecallmgr_handover:type(Passed)),
    ?assertEqual(<<"leg-far">>, ecallmgr_handover:call_id(Passed)),
    ?assertEqual('passed_around', ecallmgr_handover:pass_on(Passed)),
    ?assertEqual('nothing', offered(50)).

%% The new process took the call and said so, and the old one never heard.
%% Both have the call's commands then, and only one may run them.
a_process_that_was_not_heard_lets_go() ->
    CallId = <<"call-unheard">>,
    Old = old_process(CallId),
    'ok' = ecallmgr_call_control:handover(Old),
    Offer = offered(),
    persistent_term:put(?LOST, [<<"handover_taken">>]),
    New = new_process(Offer, ?NEW_QUEUE),
    Ref = monitor('process', New),
    Reason = receive {'DOWN', Ref, 'process', New, Why} -> Why after 10000 -> 'still_there' end,
    _ = persistent_term:erase(?LOST),
    ?assertEqual('normal', Reason),
    ?assertMatch(#{handover := 'undefined'}, ecallmgr_call_control:drain_info(Old)),
    send(Old, ?OLD_QUEUE, command(CallId, <<"cmd-1">>)),
    ?assertEqual({Old, <<"cmd-1">>}, ran()),
    ?assertEqual('nothing', ran(100)),
    stop([Old]).

%% The same, and the old process's word that it kept the call is lost as
%% well. It is on the call's channel, where the new process looks.
a_process_that_was_told_nothing_lets_go() ->
    CallId = <<"call-untold">>,
    Old = old_process(CallId),
    'ok' = ecallmgr_call_control:handover(Old),
    Offer = offered(),
    persistent_term:put(?LOST, [<<"handover_taken">>, <<"handover_abort">>]),
    meck:expect('freeswitch', 'api', fun channel_variables/3),
    New = new_process(Offer, ?NEW_QUEUE),
    Ref = monitor('process', New),
    Reason = receive {'DOWN', Ref, 'process', New, Why} -> Why after 15000 -> 'still_there' end,
    _ = persistent_term:erase(?LOST),
    meck:expect('freeswitch', 'api', fun(_Node, _Command, _Arg) -> {'ok', <<"+OK">>} end),
    ?assertEqual('normal', Reason),
    ?assertEqual(ecallmgr_handover:offer_id(Offer), persistent_term:get(?KEPT, 'undefined')),
    %% It named itself when it took the call, and not again before it let
    %% go: that would be after the process that has the call named itself.
    Named = [?NODE, 'kz_uuid_setvar_multi_encoded', control_variables(CallId, ?NEW_QUEUE, New)],
    ?assertEqual(1, meck:num_calls('freeswitch', 'api', Named)),
    ?assertMatch(#{handover := 'undefined'}, ecallmgr_call_control:drain_info(Old)),
    send(Old, ?OLD_QUEUE, command(CallId, <<"cmd-1">>)),
    ?assertEqual({Old, <<"cmd-1">>}, ran()),
    ?assertEqual('nothing', ran(100)),
    _ = persistent_term:erase(?KEPT),
    stop([Old]).

%% A channel that carries the offer of a handover before this one, which
%% the old process kept the call from, says nothing about this one.
a_process_whose_call_was_not_kept_stays() ->
    CallId = <<"call-not-kept">>,
    Old = old_process(CallId),
    persistent_term:put(?KEPT, <<"an-offer-before">>),
    meck:expect('freeswitch', 'api', fun channel_variables/3),
    New = hand_over(Old),
    timer:sleep(6000),
    meck:expect('freeswitch', 'api', fun(_Node, _Command, _Arg) -> {'ok', <<"+OK">>} end),
    ?assert(meck:called('freeswitch', 'api', [?NODE, 'uuid_getvar', <<CallId/binary, " Call-Control-Kept">>])),
    ?assert(is_process_alive(New)),
    ?assertMatch(#{handover := 'undefined'}, ecallmgr_call_control:drain_info(New)),
    ?assertMatch(#{handover := 'moved'}, ecallmgr_call_control:drain_info(Old)),
    _ = persistent_term:erase(?KEPT),
    stop([Old, New]).

%% The process that took the call under the first offer can ask after the
%% call was kept from the second, and must find its own offer there.
a_call_kept_twice_names_both_offers() ->
    CallId = <<"call-kept-from-two">>,
    Old = old_process(CallId),
    {First, Gone1} = keeps_its_call(Old),
    {Second, Gone2} = keeps_its_call(Old),
    Expected = kept_variables(CallId, Old, [Second, First]),
    ?assertEqual('ok', meck:wait('freeswitch', 'api', [?NODE, 'kz_uuid_setvar_multi_encoded', Expected], 1000)),
    exit(Gone1, 'kill'),
    exit(Gone2, 'kill'),
    stop([Old]).

a_process_finds_its_offer_among_the_kept() ->
    _ = persistent_term:erase(?KEPT),
    meck:expect('freeswitch', 'api', fun channel_variables/3),
    _ = ecallmgr_handover:keep_control(?NODE, <<"leg-kept">>, ?OLD_QUEUE, self()
                                      ,ecallmgr_handover:kept(<<"offer-2">>, [<<"offer-1">>])
                                      ),
    Asked = [ecallmgr_handover:was_kept(?NODE, <<"leg-kept">>, OfferId)
             || OfferId <- [<<"offer-1">>, <<"offer-2">>, <<"offer-3">>]
            ],
    Oldest = ecallmgr_handover:kept(<<"offer-9">>, [<<"offer-", (integer_to_binary(N))/binary>> || N <- lists:seq(8, 1, -1)]),
    meck:expect('freeswitch', 'api', fun(_Node, _Command, _Arg) -> {'ok', <<"+OK">>} end),
    _ = persistent_term:erase(?KEPT),
    ?assertEqual(['true', 'true', 'false'], Asked),
    ?assertEqual(8, length(Oldest)),
    ?assertEqual(<<"offer-9">>, hd(Oldest)),
    ?assertNot(lists:member(<<"offer-1">>, Oldest)).

%%%=============================================================================
%%% Stand-ins
%%%=============================================================================

%% A media server that keeps the one channel variable a process writes
%% when it keeps a call, and says what it holds.
channel_variables(_Node, 'kz_uuid_setvar_multi_encoded', Arg) ->
    case binary:split(Arg, <<";Call-Control-Kept=">>) of
        [_Others, OfferId] -> persistent_term:put(?KEPT, OfferId);
        [_Others] -> 'ok'
    end,
    {'ok', <<"+OK">>};
channel_variables(_Node, 'uuid_getvar', _Arg) ->
    {'ok', persistent_term:get(?KEPT, <<"_undef_">>)};
channel_variables(_Node, _Command, _Arg) ->
    {'ok', <<"+OK">>}.

%% Has `Old' give its call to a process that never says it has it, and
%% waits until `Old' has kept the call.
keeps_its_call(Old) ->
    'ok' = ecallmgr_call_control:handover(Old),
    Offer = offered(),
    Gone = silent_process(),
    meck:reset('freeswitch'),
    ecallmgr_handover:publish_ready(Offer, kapi:encode_pid(<<"callctl-gone">>, Gone)),
    'commit' = said(Gone, 2000),
    'abort' = said(Gone, 10000),
    {Offer, Gone}.

%% What a process that takes a call writes on the call's channel.
control_variables(CallId, Queue, Pid) ->
    list_to_binary([CallId
                   ," ^^;Call-Control-Queue=", kapi:encode_pid(Queue, Pid)
                   ,";Call-Control-PID=", kz_term:to_binary(Pid)
                   ,";ecallmgr_Ecallmgr-Node=", kz_term:to_binary(node())
                   ,";Call-Control-Node=", kz_term:to_binary(node())
                   ]).

%% What a process that kept the call it gave away under `Offer', or under
%% each of `Offers', the latest first, writes on the call's channel.
kept_variables(CallId, Pid, [_|_]=Offers) ->
    list_to_binary([CallId
                   ," ^^;Call-Control-Queue=", kapi:encode_pid(?OLD_QUEUE, Pid)
                   ,";Call-Control-PID=", kz_term:to_binary(Pid)
                   ,";ecallmgr_Ecallmgr-Node=", kz_term:to_binary(node())
                   ,";Call-Control-Node=", kz_term:to_binary(node())
                   ,";Call-Control-Kept=", kz_binary:join([ecallmgr_handover:offer_id(Offer) || Offer <- Offers], <<",">>)
                   ]);
kept_variables(CallId, Pid, Offer) ->
    list_to_binary([CallId
                   ," ^^;Call-Control-Queue=", kapi:encode_pid(?OLD_QUEUE, Pid)
                   ,";Call-Control-PID=", kz_term:to_binary(Pid)
                   ,";ecallmgr_Ecallmgr-Node=", kz_term:to_binary(node())
                   ,";Call-Control-Node=", kz_term:to_binary(node())
                   ,";Call-Control-Kept=", ecallmgr_handover:offer_id(Offer)
                   ]).

%% The process a node that answered the call's route request has for it.
old_process(CallId) ->
    persistent_term:put(?TEST_PROCESS, self()),
    flush(),
    {'ok', Pid} = proc_lib:start_link('ecallmgr_call_control'
                                     ,'init_control'
                                     ,[self(), #{node => ?NODE
                                                ,call_id => CallId
                                                ,fetch_id => <<"fetch-", CallId/binary>>
                                                ,controller_q => 'undefined'
                                                ,control_q => ?OLD_QUEUE
                                                ,initial_ccvs => kz_json:new()
                                                ,channel => self()
                                                }]
                                     ),
    Pid.

%% What a node's handover listener does with an offer it takes.
new_process(Offer, Queue) ->
    {'ok', Pid} = proc_lib:start_link('ecallmgr_call_control'
                                     ,'init_control'
                                     ,[self(), #{node => ?NODE
                                                ,call_id => ecallmgr_handover:call_id(Offer)
                                                ,fetch_id => ecallmgr_handover:fetch_id(Offer)
                                                ,control_q => Queue
                                                ,channel => self()
                                                ,handover => Offer
                                                }]
                                     ),
    Pid.

hand_over(Old) ->
    'ok' = ecallmgr_call_control:handover(Old),
    New = new_process(offered(), ?NEW_QUEUE),
    _ = eventually(Old, fun(#{handover := Handover}) -> Handover =:= 'moved' end),
    _ = eventually(New, fun(#{handover := Handover}) -> Handover =:= 'undefined' end),
    New.

stop(Pids) ->
    lists:foreach(fun(Pid) ->
                          unlink(Pid),
                          Ref = monitor('process', Pid),
                          ecallmgr_call_control:stop(Pid),
                          receive {'DOWN', Ref, 'process', Pid, _} -> 'ok' after 1000 -> 'ok' end
                  end
                 ,Pids
                 ).

%% Publishes a command to a process's address, as an application does.
send(Pid, Queue, Command) ->
    kz_amqp_util:callctl_publish(kapi:encode_pid(Queue, Pid), kz_json:encode(Command)).

%% The broker: what is published to an address reaches the process it names
%% through its node's queue, and whichever process answers for the address
%% through the queue of the node that took its call. What is published to
%% the queue the nodes share comes to the test, which is the node that takes
%% it.
route(<<"pid://", _/binary>>=To, Payload) ->
    JObj = kz_json:decode(Payload),
    case lists:member(kz_api:event_name(JObj), persistent_term:get(?LOST, [])) of
        'true' -> 'ok';
        'false' -> deliver(To, JObj)
    end;
route(_OffersQueue, Payload) ->
    _ = persistent_term:get(?TEST_PROCESS) ! {'offered', kz_json:decode(Payload)},
    'ok'.

deliver(To, JObj) ->
    {Queue, PidBin} = ecallmgr_handover:alias(To),
    Basic = #'P_basic'{timestamp=erlang:unique_integer(['positive', 'monotonic'])},
    Deliver = #'basic.deliver'{routing_key=Queue},
    Type = {kz_term:to_atom(kz_api:event_category(JObj), 'true'), kz_term:to_atom(kz_api:event_name(JObj), 'true')},
    _ = kz_term:to_pid(PidBin) ! {'kapi', {{<<"callctl">>, Queue, {Basic, Deliver}}, Type, JObj}},
    _ = gproc:send({'p', 'l', {'call_control_alias', Queue, PidBin}}, {'handover_alias', Basic, JObj}),
    'ok'.

%% A process at an address that says nothing back, and tells the test what
%% it is sent.
silent_process() ->
    Test = self(),
    spawn(fun() -> silent_process(Test) end).

silent_process(Test) ->
    receive
        {'kapi', {_Delivery, _Type, JObj}} ->
            Test ! {'said', self(), ecallmgr_handover:type(JObj)},
            silent_process(Test)
    end.

said(Pid, Timeout) ->
    receive {'said', Pid, Type} -> Type after Timeout -> 'nothing' end.

answer_for(Aliases) ->
    lists:foreach(fun({Queue, Pid}) -> gproc:reg({'p', 'l', {'call_control_alias', Queue, Pid}}) end, Aliases).

%% The media server takes the command and will say when it has finished.
exec_cmd(_Node, _CallId, Command) ->
    MsgId = kz_api:msg_id(Command),
    _ = persistent_term:get(?TEST_PROCESS) ! {'ran', self(), MsgId},
    {'ok', <<"uuid-", MsgId/binary>>}.

%% Waits for the node's answer to be in the mailbox of a process that is
%% not reading it.
answered(_Pid, 0) -> 'never';
answered(Pid, Tries) ->
    case process_info(Pid, 'message_queue_len') of
        {'message_queue_len', 0} ->
            timer:sleep(10),
            answered(Pid, Tries - 1);
        {'message_queue_len', _} -> 'ok'
    end.

%% The media server has the channel `Replacement'.
replacement_found(Replacement) ->
    catch meck:unload('ecallmgr_fs_channel'),
    meck:new('ecallmgr_fs_channel', ['passthrough', 'no_link']),
    meck:expect('ecallmgr_fs_channel', 'fetch', fun(UUID) when UUID =:= Replacement -> {'ok', kz_json:new()};
                                                    (_UUID) -> {'error', 'not_found'}
                                                 end),
    meck:expect('ecallmgr_fs_channel', 'fetch', fun(_UUID, _Format) -> {'error', 'not_found'} end),
    'ecallmgr_fs_channel'.

%% Waits for `Count' messages to be in the mailbox of a process that is not
%% reading it.
mailbox_holds(_Pid, _Count, 0) -> 'never';
mailbox_holds(Pid, Count, Tries) ->
    case process_info(Pid, 'message_queue_len') of
        {'message_queue_len', Len} when Len >= Count -> 'ok';
        _Fewer ->
            timer:sleep(10),
            mailbox_holds(Pid, Count, Tries - 1)
    end.

offered() ->
    case offered(2000) of
        'nothing' -> error('no_offer');
        Offer -> Offer
    end.

offered(Timeout) ->
    receive {'offered', Offer} -> Offer after Timeout -> 'nothing' end.

ran() -> ran(2000).

ran(Timeout) ->
    receive {'ran', Pid, MsgId} -> {Pid, MsgId} after Timeout -> 'nothing' end.

flush() ->
    receive
        {'offered', _} -> flush();
        {'ran', _, _} -> flush()
    after 0 -> 'ok'
    end.

eventually(Pid, Fun) ->
    eventually(Pid, Fun, 200).

eventually(Pid, _Fun, 0) ->
    error({'never', ecallmgr_call_control:drain_info(Pid)});
eventually(Pid, Fun, Tries) ->
    Info = ecallmgr_call_control:drain_info(Pid),
    case Fun(Info) of
        'true' -> Info;
        'false' ->
            timer:sleep(10),
            eventually(Pid, Fun, Tries - 1)
    end.

command(CallId, MsgId) ->
    command(CallId, MsgId, <<"tail">>).

command(CallId, MsgId, InsertAt) ->
    kz_json:from_list([{<<"Application-Name">>, <<"noop">>}
                      ,{<<"Call-ID">>, CallId}
                      ,{<<"Msg-ID">>, MsgId}
                      ,{<<"Insert-At">>, InsertAt}
                       | kz_api:default_headers(<<"call">>, <<"command">>, <<"handover_tests">>, <<"1.0">>)
                      ]).

execute_complete(CallId, MsgId) ->
    {'event', CallId, kz_json:from_list([{<<"Event-Name">>, <<"CHANNEL_EXECUTE_COMPLETE">>}
                                        ,{<<"Application-Name">>, <<"noop">>}
                                        ,{<<"Application-UUID">>, <<"uuid-", MsgId/binary>>}
                                        ,{<<"Call-ID">>, CallId}
                                        ])}.

channel_sync(CallId, FetchId) ->
    {'event', CallId, kz_json:from_list([{<<"Event-Name">>, <<"CHANNEL_SYNC">>}
                                        ,{<<"Call-ID">>, CallId}
                                        ,{<<"Custom-Channel-Vars">>, kz_json:from_list([{<<"Fetch-ID">>, FetchId}])}
                                        ])}.

channel_replaced(CallId, FetchId, ReplacedBy) ->
    {'event', CallId, kz_json:from_list([{<<"Event-Name">>, <<"CHANNEL_REPLACED">>}
                                        ,{<<"Call-ID">>, CallId}
                                        ,{<<"Replaced-By">>, ReplacedBy}
                                        ,{<<"Custom-Channel-Vars">>, kz_json:from_list([{<<"Fetch-ID">>, FetchId}])}
                                        ])}.

channel_destroy(CallId) ->
    {'event', CallId, kz_json:from_list([{<<"Event-Name">>, <<"CHANNEL_DESTROY">>}
                                        ,{<<"Call-ID">>, CallId}
                                        ])}.

over_the_wire(JObj) ->
    kz_json:decode(kz_json:encode(JObj)).
