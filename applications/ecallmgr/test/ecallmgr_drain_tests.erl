%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Draining a node: it stops taking calls, and waits for the ones it has.
%%%
%%% The two supervisors a drain watches are stood in for by supervisors
%%% registered under their names, and a call in control by a process that
%%% answers the one call a drain makes of it.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%% @end
%%%-----------------------------------------------------------------------------
-module(ecallmgr_drain_tests).

-include_lib("eunit/include/eunit.hrl").

%% the stand-ins' callbacks
-export([init/1
        ,handle_call/3
        ,handle_cast/2
        ,start_call/1
        ]).

-define(CALL_CONTROL_SUP, 'ecallmgr_call_control_sup').
-define(ORIGINATE_SUP, 'ecallmgr_originate_sup').
-define(NODE, 'freeswitch@fs-1.test').

%% A drain polls every second and wants three quiet polls; the tests do not.
%% Nor do most of them have another node to hand the calls left over to.
-define(FAST, #{poll_ms => 10, quiet_polls => 2, handover => 'false'}).
-define(HANDING_OVER, #{poll_ms => 10
                       ,quiet_polls => 2
                       ,handover_ms => 200
                       ,answer_ms => 0
                       ,settle_ms => 0
                       ,linger_ms => 0
                       }).

drain_test_() ->
    {'foreach'
    ,fun setup/0
    ,fun cleanup/1
    ,[fun a_node_is_not_draining_until_told/1
     ,fun a_listener_is_told_when_a_drain_starts/1
     ,fun a_listener_that_starts_during_a_drain_finds_it_so/1
     ,fun a_node_with_no_calls_is_drained_at_once/1
     ,fun a_node_whose_supervisors_are_not_running_is_drained/1
     ,fun a_drain_ends_when_the_last_call_does/1
     ,fun a_drain_waits_for_an_originate_in_progress/1
     ,fun a_drain_times_out_with_the_calls_it_still_has/1
     ,fun a_call_that_does_not_answer_is_still_counted/1
     ,fun calls_that_do_not_answer_are_asked_at_once/1
     ,fun a_drain_of_no_seconds_only_stops_new_calls/1
     ,fun a_drain_hands_over_the_calls_left_at_its_deadline/1
     ,fun a_drain_asks_a_call_no_node_took_again/1
     ,fun a_drain_does_not_offer_the_channels_of_calls_that_moved/1
     ,fun a_call_taken_as_the_time_runs_out_is_counted_as_moved/1
     ,fun a_node_that_drained_offers_the_channels_it_still_has/1
     ,fun a_node_that_drained_with_no_channels_does_not_linger/1
     ]
    }.

setup() ->
    {'ok', _} = application:ensure_all_started('gproc'),
    {'ok', Calls} = supervisor:start_link({'local', ?CALL_CONTROL_SUP}, ?MODULE, 'supervisor'),
    {'ok', Originates} = supervisor:start_link({'local', ?ORIGINATE_SUP}, ?MODULE, 'supervisor'),
    [Calls, Originates].

cleanup(Supervisors) ->
    lists:foreach(fun stop_supervisor/1, Supervisors),
    _ = persistent_term:erase({'ecallmgr_drain', 'draining'}),
    'ok'.

a_node_is_not_draining_until_told(_) ->
    Before = ecallmgr_drain:is_draining(),
    'ok' = ecallmgr_drain:start(),
    {"a node is not draining until told"
    ,[?_assertNot(Before)
     ,?_assert(ecallmgr_drain:is_draining())
     ]
    }.

a_listener_is_told_when_a_drain_starts(_) ->
    Subscribed = ecallmgr_drain:subscribe(),
    'ok' = ecallmgr_drain:start(),
    Told = receive {'ecallmgr_drain', 'draining'} -> 'true' after 1000 -> 'false' end,
    'true' = gproc:unreg({'p', 'l', 'ecallmgr_drain'}),
    {"a listener is told when a drain starts"
    ,[?_assertNot(Subscribed)
     ,?_assert(Told)
     ]
    }.

a_listener_that_starts_during_a_drain_finds_it_so(_) ->
    'ok' = ecallmgr_drain:start(),
    Subscribed = ecallmgr_drain:subscribe(),
    Again = ecallmgr_drain:subscribe(),
    'true' = gproc:unreg({'p', 'l', 'ecallmgr_drain'}),
    {"a listener that starts during a drain finds it so"
    ,[?_assert(Subscribed)
     ,?_assert(Again)
     ]
    }.

a_node_with_no_calls_is_drained_at_once(_) ->
    {"a node with no calls is drained at once"
    ,?_assertMatch({'drained', #{seconds := 0, channels := 0}}, ecallmgr_drain:drain(60, ?FAST))
    }.

a_node_whose_supervisors_are_not_running_is_drained([Calls, Originates]) ->
    stop_supervisor(Calls),
    stop_supervisor(Originates),
    {"a node whose supervisors are not running is drained"
    ,?_assertMatch({'drained', #{seconds := 0, channels := 0}}, ecallmgr_drain:drain(60, ?FAST))
    }.

a_drain_ends_when_the_last_call_does(_) ->
    Call = call(<<"call-1">>, <<"bridge">>, 0),
    _ = timer:apply_after(100, 'gen_server', 'cast', [Call, 'hangup']),
    Result = ecallmgr_drain:drain(60, ?FAST),
    {"a drain ends when the last call does"
    ,[?_assertMatch({'drained', _}, Result)
     ,?_assertEqual(0, ecallmgr_drain:in_control())
     ,?_assert(ecallmgr_drain:is_draining())
     ]
    }.

a_drain_waits_for_an_originate_in_progress(_) ->
    {'ok', Originate} = supervisor:start_child(?ORIGINATE_SUP, [#{}]),
    Counted = ecallmgr_drain:originating(),
    _ = timer:apply_after(100, 'gen_server', 'cast', [Originate, 'hangup']),
    Result = ecallmgr_drain:drain(60, ?FAST),
    {"a drain waits for an originate in progress"
    ,[?_assertEqual(1, Counted)
     ,?_assertMatch({'drained', _}, Result)
     ,?_assertEqual(0, ecallmgr_drain:originating())
     ]
    }.

a_drain_times_out_with_the_calls_it_still_has(_) ->
    _ = call(<<"call-1">>, <<"bridge">>, 0),
    _ = call(<<"call-2">>, <<"bridge">>, 2),
    _ = call(<<"call-3">>, 'undefined', 0),
    _ = call(<<"call-4">>, 'undefined', 1),
    _ = supervisor:start_child(?CALL_CONTROL_SUP, [(info(<<"call-5">>, <<"play">>, 0))#{is_call_up := 'false'}]),
    {'ok', _} = supervisor:start_child(?ORIGINATE_SUP, [#{}]),
    {'timeout', #{calls := Calls, originates := Originates}} = ecallmgr_drain:drain(1, ?FAST),
    {"a drain times out with the calls it still has"
    ,[?_assertEqual(5, length(Calls))
     ,?_assertEqual(1, Originates)
     ,?_assertEqual([{<<"bridge">>, 2}, {'ending', 1}, {'idle', 1}, {'queued', 1}]
                   ,ecallmgr_drain:summarize(Calls)
                   )
     ,?_assertEqual([<<"call-1">>, <<"call-2">>, <<"call-3">>, <<"call-4">>, <<"call-5">>]
                   ,lists:sort([CallId || #{call_id := CallId} <- Calls])
                   )
     ]
    }.

%% One whose route is still being worked out is busy with that, and one that
%% is stopping may be gone by the time it is asked.
a_call_that_does_not_answer_is_still_counted(_) ->
    {'ok', _} = supervisor:start_child(?CALL_CONTROL_SUP, ['silent']),
    _ = call(<<"call-1">>, 'undefined', 0),
    {"a call that does not answer is still counted"
    ,{'timeout', 10
     ,?_assertEqual([{'idle', 1}, {'unknown', 1}]
                   ,ecallmgr_drain:summarize(ecallmgr_drain:remaining())
                   )
     }
    }.

%% Each has a second to answer in. Asked in turn, five would take five.
calls_that_do_not_answer_are_asked_at_once(_) ->
    _ = [{'ok', _} = supervisor:start_child(?CALL_CONTROL_SUP, ['silent']) || _ <- lists:seq(1, 5)],
    _ = call(<<"call-1">>, 'undefined', 0),
    {"calls that do not answer are asked at once"
    ,{'timeout', 20
     ,fun() ->
              Started = erlang:monotonic_time('millisecond'),
              Calls = ecallmgr_drain:remaining(),
              Took = erlang:monotonic_time('millisecond') - Started,
              ?assertEqual([{'unknown', 5}, {'idle', 1}], ecallmgr_drain:summarize(Calls)),
              ?assert(Took < 2500)
      end
     }
    }.

a_drain_of_no_seconds_only_stops_new_calls(_) ->
    _ = call(<<"call-1">>, <<"bridge">>, 0),
    Result = ecallmgr_drain:drain(0, ?FAST),
    {"a drain of no seconds only stops new calls"
    ,[?_assertMatch({'timeout', #{calls := [#{call_id := <<"call-1">>}], originates := 0}}, Result)
     ,?_assert(ecallmgr_drain:is_draining())
     ,?_assertEqual(1, ecallmgr_drain:in_control())
     ]
    }.

%% One call a node takes, one no node does, and one that has hung up and has
%% nothing to move.
a_drain_hands_over_the_calls_left_at_its_deadline(_) ->
    _ = supervisor:start_child(?CALL_CONTROL_SUP, [(info(<<"call-1">>, <<"hold">>, 0))#{taken_after => 1}]),
    _ = call(<<"call-2">>, <<"bridge">>, 0),
    _ = supervisor:start_child(?CALL_CONTROL_SUP, [(info(<<"call-3">>, <<"play">>, 0))#{is_call_up := 'false'}]),
    {'timeout', Result} = ecallmgr_drain:drain(0, ?HANDING_OVER),
    {"a drain hands over the calls left at its deadline"
    ,[?_assertMatch(#{moved := 1, channels := 0, originates := 0}, Result)
     ,?_assertEqual(3, length(maps:get('calls', Result)))
     ,?_assertMatch([#{call_id := <<"call-2">>}], maps:get('left', Result))
     ,?_assertEqual(3, ecallmgr_drain:in_control())
     ]
    }.

%% A call is on offer for a few seconds, and one whose offer ran out is not
%% on offer any more.
a_drain_asks_a_call_no_node_took_again(_) ->
    _ = supervisor:start_child(?CALL_CONTROL_SUP, [(info(<<"call-1">>, <<"hold">>, 0))#{taken_after => 3}]),
    {'timeout', Result} = ecallmgr_drain:drain(0, ?HANDING_OVER),
    {"a drain asks a call no node took again"
    ,[?_assertMatch(#{moved := 1, left := []}, Result)]
    }.

%% The node that took a call names itself on the call's channel, and this
%% node may not have heard so when it offers what it still has.
a_drain_does_not_offer_the_channels_of_calls_that_moved(_) ->
    Listener = handover_listener(1),
    _ = supervisor:start_child(?CALL_CONTROL_SUP, [(info(<<"call-1">>, <<"hold">>, 0))#{taken_after => 1}]),
    _ = call(<<"call-2">>, <<"bridge">>, 0),
    {'timeout', Result} = ecallmgr_drain:drain(0, ?HANDING_OVER),
    Taken = gen_server:call(Listener, 'taken', 5000),
    'ok' = gen_server:stop(Listener),
    {"a drain does not offer the channels of calls that moved"
    ,[?_assertMatch(#{moved := 1, channels := 1}, Result)
     ,?_assertEqual([[<<"call-1">>]], Taken)
     ]
    }.

%% A call that is giving itself to another node says nothing until it hears
%% that it was taken, and the time to hand over can run out meanwhile.
a_call_taken_as_the_time_runs_out_is_counted_as_moved(_) ->
    Listener = handover_listener(0),
    _ = supervisor:start_child(?CALL_CONTROL_SUP, [(info(<<"call-1">>, <<"hold">>, 0))#{taken_in => 1500}]),
    {'timeout', Result} = ecallmgr_drain:drain(0, maps:put('answer_ms', 4000, ?HANDING_OVER)),
    Taken = gen_server:call(Listener, 'taken', 5000),
    'ok' = gen_server:stop(Listener),
    {"a call taken as the time runs out is counted as moved"
    ,[?_assertMatch(#{moved := 1, left := []}, Result)
     ,?_assertEqual([[<<"call-1">>]], Taken)
     ]
    }.

%% The legs an attended transfer leaves bridged have no control process, and
%% this node still publishes their events.
a_node_that_drained_offers_the_channels_it_still_has(_) ->
    Listener = handover_listener(2),
    Call = call(<<"call-1">>, <<"bridge">>, 0),
    _ = timer:apply_after(50, 'gen_server', 'cast', [Call, 'hangup']),
    Result = ecallmgr_drain:drain(60, ?HANDING_OVER),
    Asked = asked_for_orphans(Listener),
    {"a node that drained offers the channels it still has"
    ,[?_assertMatch({'drained', #{channels := 2}}, Result)
     ,?_assertEqual(1, Asked)
     ]
    }.

a_node_that_drained_with_no_channels_does_not_linger(_) ->
    Listener = handover_listener(0),
    Started = erlang:monotonic_time('millisecond'),
    Result = ecallmgr_drain:drain(60, maps:put('linger_ms', 5000, ?HANDING_OVER)),
    Took = erlang:monotonic_time('millisecond') - Started,
    Asked = asked_for_orphans(Listener),
    {"a node that drained with no channels does not linger"
    ,[?_assertMatch({'drained', #{seconds := 0, channels := 0}}, Result)
     ,?_assertEqual(1, Asked)
     ,?_assert(Took < 2000)
     ]
    }.

state_test_() ->
    Info = info(<<"call-1">>, 'undefined', 0),
    [{"a call between commands with none waiting is idle"
     ,?_assertEqual('idle', ecallmgr_drain:state_of(Info))
     }
    ,{"a call between commands with one waiting is about to run it"
     ,?_assertEqual('queued', ecallmgr_drain:state_of(Info#{queued := 1}))
     }
    ,{"a call running a command is named for it"
     ,?_assertEqual(<<"bridge">>, ecallmgr_drain:state_of(Info#{current_app := <<"bridge">>, queued := 3}))
     }
    ,{"a call that has hung up is ending, whatever it was running"
     ,?_assertEqual('ending', ecallmgr_drain:state_of(Info#{current_app := <<"bridge">>, is_call_up := 'false'}))
     }
    ,{"no calls, no summary"
     ,?_assertEqual([], ecallmgr_drain:summarize([]))
     }
    ,{"the most common state comes first, and equals are in order"
     ,?_assertEqual([{<<"play">>, 2}, {'idle', 1}, {<<"bridge">>, 1}]
                   ,ecallmgr_drain:summarize([Info#{current_app := <<"play">>}
                                             ,Info#{current_app := <<"bridge">>}
                                             ,Info
                                             ,Info#{current_app := <<"play">>}
                                             ])
                   )
     }
    ].

%% What the process that controls a call says of it.
control_process_test_() ->
    Running = ecallmgr_call_control:running(?NODE, <<"call-1">>, <<"bridge">>),
    Queue = queue:from_list([kz_json:from_list([{<<"Application-Name">>, <<"hold">>}])]),
    {'reply', Idle, _} =
        ecallmgr_call_control:handle_call('drain_info', {self(), make_ref()}
                                         ,ecallmgr_call_control:running(?NODE, <<"call-1">>, 'undefined')
                                         ),
    {'reply', Busy, _} =
        ecallmgr_call_control:handle_call('drain_info', {self(), make_ref()}
                                         ,ecallmgr_call_control:with_queue(Running, Queue)
                                         ),
    [{"a call between commands"
     ,?_assertMatch(#{call_id := <<"call-1">>
                     ,node := ?NODE
                     ,current_app := 'undefined'
                     ,queued := 0
                     ,is_call_up := 'true'
                     ,handover := 'undefined'
                     }
                   ,Idle
                   )
     }
    ,{"a call running a command with another waiting"
     ,?_assertMatch(#{current_app := <<"bridge">>, queued := 1}, Busy)
     }
    ,{"how long it has been in control"
     ,?_assert(is_integer(maps:get('elapsed_s', Idle)))
     }
    ,{"what a drain makes of them"
     ,?_assertEqual(['idle', <<"bridge">>]
                   ,[ecallmgr_drain:state_of(Idle), ecallmgr_drain:state_of(Busy)]
                   )
     }
    ].

%%%=============================================================================
%%% Stand-ins
%%%=============================================================================

info(CallId, CurrentApp, Queued) ->
    #{call_id => CallId
     ,node => ?NODE
     ,current_app => CurrentApp
     ,queued => Queued
     ,is_call_up => 'true'
     ,elapsed_s => 42
     ,handover => 'undefined'
     }.

call(CallId, CurrentApp, Queued) ->
    {'ok', Pid} = supervisor:start_child(?CALL_CONTROL_SUP, [info(CallId, CurrentApp, Queued)]),
    Pid.

start_call(Info) ->
    gen_server:start_link(?MODULE, {'call', Info}, []).

%% The node's handover listener, which has `Channels' channels to offer each
%% time it is asked.
handover_listener(Channels) ->
    {'ok', Pid} = gen_server:start({'local', 'ecallmgr_handover_listener'}, ?MODULE, {'listener', Channels}, []),
    Pid.

%% How many times it was asked, and stops it.
asked_for_orphans(Listener) ->
    Asked = gen_server:call(Listener, 'asked', 5000),
    'ok' = gen_server:stop(Listener),
    Asked.

init('supervisor') ->
    {'ok', {#{strategy => 'simple_one_for_one'}
           ,[#{id => 'call'
              ,start => {?MODULE, 'start_call', []}
              ,restart => 'temporary'
              }]
           }};
init({'listener', Channels}) ->
    {'ok', {'listener', Channels, []}};
init({'call', Info}) ->
    {'ok', Info}.

handle_call({'$client_call', {'offer_orphans', Taken}}, _From, {'listener', Channels, Asked}) ->
    {'reply', Channels, {'listener', Channels, [Taken | Asked]}};
handle_call('asked', _From, {'listener', _Channels, Asked}=Listener) ->
    {'reply', length(Asked), Listener};
handle_call('taken', _From, {'listener', _Channels, Asked}=Listener) ->
    {'reply', Asked, Listener};
handle_call('drain_info', _From, 'silent') ->
    {'noreply', 'silent'};
handle_call('drain_info', _From, Info) ->
    {'reply', Info, Info}.

handle_cast('hangup', Info) ->
    {'stop', 'normal', Info};
%% A call that some node takes the `taken_after'th time it is asked to offer
%% itself, and one that no node takes.
%% And one that takes `taken_in' milliseconds to hear it was taken, and
%% answers nothing meanwhile.
handle_cast('handover', #{taken_in := Ms}=Info) ->
    timer:sleep(Ms),
    {'noreply', maps:remove('taken_in', Info#{handover => 'moved'})};
handle_cast('handover', #{taken_after := 1}=Info) ->
    {'noreply', Info#{handover => 'moved'}};
handle_cast('handover', #{taken_after := Asks}=Info) ->
    {'noreply', Info#{taken_after := Asks - 1}};
handle_cast('handover', Info) ->
    {'noreply', Info}.

stop_supervisor(Supervisor) ->
    case is_process_alive(Supervisor) of
        'false' -> 'ok';
        'true' ->
            unlink(Supervisor),
            Ref = monitor('process', Supervisor),
            exit(Supervisor, 'shutdown'),
            receive {'DOWN', Ref, 'process', Supervisor, _} -> 'ok' after 5000 -> 'ok' end
    end.
