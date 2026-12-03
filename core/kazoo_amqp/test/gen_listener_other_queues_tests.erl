%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc A gen_listener's extra queues across lost channels.
%%%
%%% A listener restores its extra queues itself on a channel that replaces a
%%% lost one, and tells its module of each queue it creates. A module that
%%% adds its extra queues on hearing of the queue before them --
%%% `ecallmgr_fs_resource' adds its node queue on hearing of its own, and
%%% the shared queue on hearing of the node queue -- therefore asks, on
%%% every such channel, for queues the listener has just restored. The
%%% bindings kept for a queue asked for again must stay a list of what was
%%% asked for, because the next channel is set up from them. And the queue
%%% is consumed once however often it is asked for: every consumer takes a
%%% turn at a shared queue, so a listener holding three would be handed
%%% three times the share of one holding one.
%%%
%%% Once on the channel it has, that is. A queue the listener kept from a
%%% channel that is gone, and did not get to on the one that replaced it,
%%% is not there to be left alone: asked for, it is declared and consumed.
%%%
%%% Except a queue the broker refuses to declare on a new channel, as it
%%% does a queue whose arguments differ from those of one it already has of
%%% that name: refused once, it is refused on every channel after, so the
%%% listener lets it go and restores the rest.
%%%
%%% No broker: the channel and the util calls that would reach it are
%%% mocked, and this module is the listener's own callback module.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(gen_listener_other_queues_tests).

-include_lib("eunit/include/eunit.hrl").

-export([init/1
        ,handle_call/3
        ,handle_cast/2
        ,handle_info/2
        ,handle_event/2
        ,terminate/2
        ,code_change/3
        ]).

-define(RUNNER, 'gen_listener_other_queues_tests_runner').

-define(OWN_QUEUE, <<"gen_listener_other_queues_tests">>).
-define(NODE_QUEUE, <<"gen_listener_other_queues_tests_node">>).
-define(SHARED_QUEUE, <<"gen_listener_other_queues_tests_shared">>).
-define(HELD_QUEUE, <<"gen_listener_other_queues_tests_held">>).

-define(QUEUE_PARAMS, [{'queue_options', [{'exclusive', 'false'}]}
                      ,{'consume_options', [{'exclusive', 'false'}]}
                      ]).
-define(NODE_BINDINGS, [{'conf', [{'doc_type', <<"node">>}]}]).
-define(SHARED_BINDINGS, [{'conf', [{'doc_type', <<"shared">>}]}]).
-define(LATER_BINDING, {'conf', [{'doc_type', <<"later">>}]}).
%% A queue the module never asks for itself: only the test does, once.
-define(LATE_QUEUE, <<"gen_listener_other_queues_tests_late">>).
-define(LATE_BINDINGS, [{'conf', [{'doc_type', <<"late">>}]}]).
-define(HELD_BINDINGS, [{'conf', [{'doc_type', <<"held">>}]}]).

other_queues_test_() ->
    {'foreach'
    ,fun start/0
    ,fun stop/1
    ,[fun(Listener) ->
              {"a queue asked for again keeps the bindings it was asked for with, once"
              ,fun() -> keeps_its_bindings(Listener) end
              }
      end
     ,fun(Listener) ->
              {"the listener consumes again on the second channel to replace a lost one"
              ,fun() -> consumes_after_two_lost_channels(Listener) end
              }
      end
     ,fun(Listener) ->
              {"every channel that replaces a lost one is bound as the one before it was"
              ,fun() -> binds_the_same_every_time(Listener) end
              }
      end
     ,fun(Listener) ->
              {"a queue asked for again is consumed once"
              ,fun() -> consumes_each_queue_once(Listener) end
              }
      end
     ,fun(Listener) ->
              {"a queue asked for again with a binding it lacked gets that binding, and keeps it"
              ,fun() -> adds_a_later_binding(Listener) end
              }
      end
     ,fun(Listener) ->
              {"a queue the listener failed to restore is consumed when the module asks for it"
              ,fun() -> consumes_what_it_failed_to_restore(Listener) end
              }
      end
     ,fun(Listener) ->
              {"a queue asked for with no channel waits for the next one"
              ,fun() -> waits_for_a_channel(Listener) end
              }
      end
     ,fun(Listener) ->
              {"a queue first asked for with no channel is consumed once on the next one"
              ,fun() -> keeps_a_new_queue_for_the_next_channel(Listener) end
              }
      end
     ,fun(Listener) ->
              {"a queue the broker refuses to declare on a new channel is let go, and the rest restored"
              ,fun() -> lets_go_of_a_refused_queue(Listener) end
              }
      end
     ]
    }.

start() ->
    'ok' = meck:new('kz_amqp_channel', ['passthrough']),
    'ok' = meck:expect('kz_amqp_channel', 'requisition', fun() -> 'true' end),
    'ok' = meck:expect('kz_amqp_channel', 'has_channel', fun() -> 'false' end),
    'ok' = meck:expect('kz_amqp_channel', 'consumer_channel', fun(_Channel) -> 'ok' end),
    'ok' = meck:expect('kz_amqp_channel', 'remove_consumer_channel', fun() -> 'ok' end),
    %% As on a live channel: a listener that fails to set one up tries again
    %% later, and is still the listener it was.
    'ok' = meck:expect('kz_amqp_channel', 'is_consumer_channel_valid', fun() -> 'true' end),
    'ok' = meck:new('kz_amqp_util', ['passthrough']),
    'ok' = meck:expect('kz_amqp_util', 'new_queue', fun(Queue, _Options) -> Queue end),
    'ok' = meck:expect('kz_amqp_util', 'basic_qos', fun(_Prefetch) -> 'ok' end),
    'ok' = meck:expect('kz_amqp_util', 'basic_consume'
                      ,fun(Queue, _Options) -> ?RUNNER ! {'consumed', Queue}, 'ok' end
                      ),
    'ok' = meck:expect('kz_amqp_util', 'configuration_exchange', fun() -> 'ok' end),
    'ok' = meck:expect('kz_amqp_util', 'bind_q_to_configuration'
                      ,fun(Queue, _RoutingKey) -> ?RUNNER ! {'bound', Queue}, 'ok' end
                      ),
    {'ok', Listener} =
        gen_listener:start_link(?MODULE
                               ,[{'bindings', []}
                                ,{'queue_name', ?OWN_QUEUE}
                                ,{'basic_qos', 1}
                                ,{'kz_monitor', 'false'}
                                ]
                               ,[]
                               ),
    Listener.

%% Killed rather than stopped: terminate would release the consumer to an
%% assignments server that is not running.
stop(Listener) ->
    'true' = erlang:unlink(Listener),
    'true' = exit(Listener, 'kill'),
    'ok' = meck:unload(['kz_amqp_channel', 'kz_amqp_util']).

keeps_its_bindings(Listener) ->
    be_the_runner(),
    first_channel(Listener),
    _ = replace_channel(Listener),

    ?assertEqual(lists:sort([?NODE_QUEUE, ?SHARED_QUEUE])
                ,lists:sort(gen_listener:other_queues(Listener))
                ),
    ?assertEqual(?NODE_BINDINGS, kept_bindings(Listener, ?NODE_QUEUE)),
    ?assertEqual(?SHARED_BINDINGS, kept_bindings(Listener, ?SHARED_QUEUE)).

consumes_after_two_lost_channels(Listener) ->
    be_the_runner(),
    first_channel(Listener),
    _ = replace_channel(Listener),
    Heard = replace_channel(Listener),

    ?assert(gen_listener:is_consuming(Listener)),
    ?assert(lists:member({'notified', 'true'}, Heard)).

binds_the_same_every_time(Listener) ->
    be_the_runner(),
    first_channel(Listener),
    First = bound(replace_channel(Listener)),
    Second = bound(replace_channel(Listener)),
    Third = bound(replace_channel(Listener)),

    ?assertEqual([?NODE_QUEUE, ?SHARED_QUEUE], First),
    ?assertEqual(First, Second),
    ?assertEqual(First, Third).

consumes_each_queue_once(Listener) ->
    be_the_runner(),
    Listener ! {'kz_amqp_assignment', {'new_channel', 'false', self()}},
    OnTheFirst = consumed(heard(Listener)),
    OnTheNext = consumed(replace_channel(Listener)),

    ?assertEqual(lists:sort([?OWN_QUEUE, ?NODE_QUEUE, ?SHARED_QUEUE]), OnTheFirst),
    ?assertEqual(OnTheFirst, OnTheNext).

adds_a_later_binding(Listener) ->
    be_the_runner(),
    first_channel(Listener),

    {'ok', ?NODE_QUEUE} = gen_listener:add_queue(Listener, ?NODE_QUEUE, ?QUEUE_PARAMS, ?LATER_BINDING),
    Heard = heard(Listener),
    ?assertEqual([?NODE_QUEUE], bound(Heard)),
    ?assertEqual([], consumed(Heard)),
    ?assertEqual(?NODE_BINDINGS ++ [?LATER_BINDING], kept_bindings(Listener, ?NODE_QUEUE)),

    ?assertEqual([?NODE_QUEUE, ?NODE_QUEUE, ?SHARED_QUEUE], bound(replace_channel(Listener))).

%% The shared queue is the first the listener restores, and here its
%% declaration fails once: the listener gives up on the channel's extra
%% queues with none of them restored, and still holds them all. The module
%% has heard of the listener's own queue by then and asks as it always does.
consumes_what_it_failed_to_restore(Listener) ->
    be_the_runner(),
    first_channel(Listener),
    'ok' = meck:expect('kz_amqp_util', 'new_queue'
                      ,fun(?SHARED_QUEUE=Queue, _Options) ->
                               case put('failed_once', 'true') of
                                   'undefined' -> {'error', 'timeout'};
                                   'true' -> Queue
                               end;
                          (Queue, _Options) -> Queue
                       end
                      ),
    Heard = replace_channel(Listener),

    ?assertNot(gen_listener:is_consuming(Listener)),
    ?assertEqual(lists:sort([?OWN_QUEUE, ?NODE_QUEUE, ?SHARED_QUEUE]), consumed(Heard)),
    ?assertEqual([?NODE_QUEUE, ?SHARED_QUEUE], bound(Heard)).

waits_for_a_channel(Listener) ->
    be_the_runner(),
    first_channel(Listener),

    Listener ! {'kz_amqp_assignment', 'lost_channel'},
    'ok' = meck:expect('kz_amqp_channel', 'is_consumer_channel_valid', fun() -> 'false' end),
    {'ok', ?NODE_QUEUE} = gen_listener:add_queue(Listener, ?NODE_QUEUE, ?QUEUE_PARAMS, ?LATER_BINDING),
    ?assertEqual([], heard(Listener)),

    'ok' = meck:expect('kz_amqp_channel', 'is_consumer_channel_valid', fun() -> 'true' end),
    Listener ! {'kz_amqp_assignment', {'new_channel', 'true', self()}},
    Heard = heard(Listener),
    ?assertEqual(lists:sort([?OWN_QUEUE, ?NODE_QUEUE, ?SHARED_QUEUE]), consumed(Heard)),
    ?assertEqual([?NODE_QUEUE, ?NODE_QUEUE, ?SHARED_QUEUE], bound(Heard)).

%% `waits_for_a_channel' starts from a queue the listener already holds. A
%% queue it has never been asked for is different: declaring one goes to
%% `kz_amqp_channel:command/1', which with no channel waits in the listener,
%% with no deadline, for one to be assigned. The mock of `new_queue' here
%% waits the same way, until the runner says the channel is back.
keeps_a_new_queue_for_the_next_channel(Listener) ->
    be_the_runner(),
    first_channel(Listener),
    'ok' = meck:expect('kz_amqp_util', 'new_queue'
                      ,fun(Queue, _Options) ->
                               case kz_amqp_channel:is_consumer_channel_valid() of
                                   'true' -> Queue;
                                   'false' ->
                                       ?RUNNER ! {'waiting_for_a_channel', Queue},
                                       receive 'channel_back' -> Queue end
                               end
                       end
                      ),

    Listener ! {'kz_amqp_assignment', 'lost_channel'},
    'ok' = meck:expect('kz_amqp_channel', 'is_consumer_channel_valid', fun() -> 'false' end),
    ?assertEqual({'ok', ?LATE_QUEUE}
                ,gen_server:call(Listener, {'add_queue', ?LATE_QUEUE, ?QUEUE_PARAMS, ?LATE_BINDINGS}, 1000)
                ),
    ?assert(lists:member(?LATE_QUEUE, gen_server:call(Listener, 'other_queues', 1000))),
    ?assertNot(gen_server:call(Listener, 'is_consuming', 1000)),
    Offline = heard(Listener),
    ?assertEqual([], [Queue || {'waiting_for_a_channel', Queue} <- Offline]),
    ?assertEqual([], consumed(Offline)),
    ?assertEqual([], bound(Offline)),

    'ok' = meck:expect('kz_amqp_channel', 'is_consumer_channel_valid', fun() -> 'true' end),
    Listener ! {'kz_amqp_assignment', {'new_channel', 'true', self()}},
    Heard = heard(Listener),
    ?assertEqual(lists:sort([?OWN_QUEUE, ?NODE_QUEUE, ?SHARED_QUEUE, ?LATE_QUEUE]), consumed(Heard)),
    ?assertEqual([?LATE_QUEUE, ?NODE_QUEUE, ?SHARED_QUEUE], bound(Heard)),
    ?assertEqual(?LATE_BINDINGS, kept_bindings(Listener, ?LATE_QUEUE)),

    Next = replace_channel(Listener),
    ?assertEqual(lists:sort([?OWN_QUEUE, ?NODE_QUEUE, ?SHARED_QUEUE, ?LATE_QUEUE]), consumed(Next)).

%% The held queue is one the module asked for once, and does not ask for
%% again on hearing of another. On the next channel the broker refuses its
%% declaration as it would a queue whose arguments are not those of the
%% queue of that name it has. It is the first the listener restores, so
%% none of the others are restored by the listener on that channel; the
%% module asks for those as it always does. On the channel after, the
%% listener restores them, and does not try the held queue again.
lets_go_of_a_refused_queue(Listener) ->
    be_the_runner(),
    first_channel(Listener),
    {'ok', ?HELD_QUEUE} = gen_listener:add_queue(Listener, ?HELD_QUEUE, ?QUEUE_PARAMS, ?HELD_BINDINGS),
    _ = heard(Listener),
    'ok' = meck:expect('kz_amqp_util', 'new_queue'
                      ,fun(?HELD_QUEUE=Queue, _Options) ->
                               ?RUNNER ! {'declared', Queue},
                               refused(Queue);
                          (Queue, _Options) -> Queue
                       end
                      ),

    Refused = replace_channel(Listener),
    ?assertEqual([?HELD_QUEUE], declared(Refused)),
    ?assertEqual(lists:sort([?NODE_QUEUE, ?SHARED_QUEUE])
                ,lists:sort(gen_listener:other_queues(Listener))
                ),
    ?assertEqual(lists:sort([?OWN_QUEUE, ?NODE_QUEUE, ?SHARED_QUEUE]), consumed(Refused)),
    ?assertEqual([?NODE_QUEUE, ?SHARED_QUEUE], bound(Refused)),

    Next = replace_channel(Listener),
    ?assertEqual([], declared(Next)),
    ?assertEqual(lists:sort([?OWN_QUEUE, ?NODE_QUEUE, ?SHARED_QUEUE]), consumed(Next)),
    ?assertEqual([?NODE_QUEUE, ?SHARED_QUEUE], bound(Next)),
    ?assert(lists:member({'notified', 'true'}, Next)),
    ?assert(gen_listener:is_consuming(Listener)).

%% What `kz_amqp_util:new_queue/2' returns when the broker refuses a
%% declaration and closes the channel: the exit of the call to the channel,
%% caught by `kz_amqp_channel' and returned with its call context.
refused(Queue) ->
    Text = <<"PRECONDITION_FAILED - inequivalent arg 'x-message-ttl' for queue '"
             ,Queue/binary, "' in vhost '/'"
           >>,
    Declare = {'queue.declare', 0, Queue, 'false', 'false', 'false', 'true', 'false', []},
    {'error', {{'shutdown', {'server_initiated_close', 406, Text}}
              ,{'gen_server', 'call', [self(), {'call', Declare, 'none', self()}, 60000]}
              }}.

%% The process a test runs in is not the one that ran the setup, so each
%% test takes the runner's name for itself before anything is sent to it.
be_the_runner() ->
    _ = (catch unregister(?RUNNER)),
    'true' = register(?RUNNER, self()).

first_channel(Listener) ->
    Listener ! {'kz_amqp_assignment', {'new_channel', 'false', self()}},
    _ = heard(Listener),
    'ok'.

%% What the runner hears while a lost channel is replaced.
replace_channel(Listener) ->
    Listener ! {'kz_amqp_assignment', 'lost_channel'},
    Listener ! {'kz_amqp_assignment', {'new_channel', 'true', self()}},
    heard(Listener).

%% The listener and its module work through a channel by casting to
%% themselves: the module asks for the node queue on hearing of the
%% listener's own, and for the shared queue on hearing of the node queue.
%% A call is answered after everything sent before it, so each one here
%% lets one more round of those casts through, and there are fewer rounds
%% than calls.
heard(Listener) ->
    _ = [gen_listener:other_queues(Listener) || _ <- lists:seq(1, 20)],
    mailbox().

mailbox() ->
    receive Message -> [Message | mailbox()]
    after 0 -> []
    end.

bound(Heard) -> lists:sort([Queue || {'bound', Queue} <- Heard]).

consumed(Heard) -> lists:sort([Queue || {'consumed', Queue} <- Heard]).

declared(Heard) -> lists:sort([Queue || {'declared', Queue} <- Heard]).

%% The bindings the listener keeps for one of its extra queues, found in its
%% state as the entry `{Queue, {Bindings, QueueParams}}' rather than by where
%% the record keeps them.
kept_bindings(Listener, Queue) ->
    [Kept] = [Bindings
              || Field <- tuple_to_list(sys:get_state(Listener)),
                 is_list(Field),
                 {Q, {Bindings, _QueueParams}} <- Field,
                 Q =:= Queue
             ],
    Kept.

%% --- The listener's module ---------------------------------------------------

init([]) -> {'ok', 'nothing'}.

handle_call(_Request, _From, State) -> {'reply', 'ok', State}.

handle_cast({'gen_listener', {'created_queue', ?SHARED_QUEUE}}, State) ->
    {'noreply', State};
handle_cast({'gen_listener', {'created_queue', ?NODE_QUEUE}}, State) ->
    gen_server:cast(self(), {'add_queue', ?SHARED_QUEUE, ?QUEUE_PARAMS, ?SHARED_BINDINGS}),
    {'noreply', State};
handle_cast({'gen_listener', {'created_queue', ?OWN_QUEUE}}, State) ->
    gen_server:cast(self(), {'add_queue', ?NODE_QUEUE, ?QUEUE_PARAMS, ?NODE_BINDINGS}),
    {'noreply', State};
handle_cast({'kz_amqp_channel', {'new_channel', Reconnected}}, State) ->
    ?RUNNER ! {'notified', Reconnected},
    {'noreply', State};
handle_cast(_Message, State) -> {'noreply', State}.

handle_info(_Info, State) -> {'noreply', State}.

handle_event(_JObj, _State) -> {'reply', []}.

terminate(_Reason, _State) -> 'ok'.

code_change(_OldVsn, State, _Extra) -> {'ok', State}.
