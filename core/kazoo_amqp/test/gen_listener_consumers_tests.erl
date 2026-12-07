%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc A gen_listener's consumers, when it has more than one.
%%%
%%% A listener with a queue of its own and another it shares can stop
%%% consuming the shared one and keep its own: a node that is being taken
%%% out of service does, to take no more work and still hear what is sent
%%% to it. Such a listener is still consuming, and says so.
%%%
%%% And a listener that sets its queues up again on the channel it already
%%% has, after an attempt that failed part of the way, lets go first of the
%%% consumers it named, and of no other. The shared queue here is consumed
%%% under a tag the module named, to cancel it by, and a broker refuses a
%%% second consumer of that tag on a channel. Its own queue is consumed
%%% under a tag of the broker's, and cancelling its only consumer would
%%% delete it. An attempt that was due on a channel since replaced is not
%%% made at all.
%%%
%%% No broker: the channel and the util calls that would reach it are
%%% mocked, the mocks answer a consume and a cancel as a channel does, and
%%% this module is the listener's own callback module.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(gen_listener_consumers_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("amqp_client/include/amqp_client.hrl").

-export([init/1
        ,handle_call/3
        ,handle_cast/2
        ,handle_info/2
        ,handle_event/2
        ,terminate/2
        ,code_change/3
        ]).

-define(RUNNER, 'gen_listener_consumers_tests_runner').
%% The queues whose next consume the channel refuses, once each.
-define(REFUSE, {?MODULE, 'refuse'}).
%% The timer message of a listener's next attempt on its channel.
-define(RETRY(Ref), {'timeout', Ref, {'gen_listener', 'retry'}}).

-define(OWN_QUEUE, <<"gen_listener_consumers_tests">>).
-define(SHARED_QUEUE, <<"gen_listener_consumers_tests_shared">>).
-define(SHARED_TAG, <<"gen_listener_consumers_tests.shared">>).
-define(SHARED_PARAMS, [{'queue_options', [{'exclusive', 'false'}]}
                       ,{'consume_options', [{'exclusive', 'false'}
                                            ,{'consumer_tag', ?SHARED_TAG}
                                            ]}
                       ]).

consumers_test_() ->
    {'foreach'
    ,fun start/0
    ,fun stop/1
    ,[fun(Listener) ->
              {"a listener that stops consuming one of its queues is still consuming"
              ,fun() -> still_consuming_with_one_left(Listener) end
              }
      end
     ,fun(Listener) ->
              {"a listener that stops consuming the last of its queues is not"
              ,fun() -> not_consuming_with_none_left(Listener) end
              }
      end
     ,fun(Listener) ->
              {"a listener that tries again on the channel it has cancels only the consumer it named"
              ,fun() -> cancels_what_it_named_before_trying_again(Listener) end
              }
      end
     ,fun(Listener) ->
              {"a listener does not try again on a channel that was replaced"
              ,fun() -> does_not_try_again_on_a_replaced_channel(Listener) end
              }
      end
     ]
    }.

start() ->
    'ok' = meck:new('kz_amqp_channel', ['passthrough']),
    'ok' = meck:expect('kz_amqp_channel', 'requisition', fun() -> 'true' end),
    'ok' = meck:expect('kz_amqp_channel', 'has_channel', fun() -> 'false' end),
    'ok' = meck:expect('kz_amqp_channel', 'consumer_channel', fun new_channel/1),
    'ok' = meck:expect('kz_amqp_channel', 'remove_consumer_channel', fun() -> 'ok' end),
    'ok' = meck:expect('kz_amqp_channel', 'is_consumer_channel_valid', fun() -> 'true' end),
    'ok' = meck:new('kz_amqp_util', ['passthrough']),
    'ok' = meck:expect('kz_amqp_util', 'new_queue', fun(Queue, _Options) -> Queue end),
    'ok' = meck:expect('kz_amqp_util', 'basic_qos', fun(_Prefetch) -> 'ok' end),
    'ok' = meck:expect('kz_amqp_util', 'basic_consume', fun consume/2),
    'ok' = meck:expect('kz_amqp_util', 'basic_cancel', fun cancel/1),
    persistent_term:put(?REFUSE, []),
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
    _ = persistent_term:erase(?REFUSE),
    'ok' = meck:unload(['kz_amqp_channel', 'kz_amqp_util']).

%% A channel starts with no consumers.
new_channel(_Channel) ->
    _ = erase({?MODULE, 'tags'}),
    'ok'.

%% The channel's side of a consume: the consumer is told the tag it has,
%% the one it named or one of the broker's, which are each new. A tag that
%% is already in use on the channel is refused, and so is the next consume
%% of a queue a test asked to have refused.
consume(Queue, Options) ->
    Refuse = persistent_term:get(?REFUSE, []),
    case lists:member(Queue, Refuse) of
        'true' ->
            persistent_term:put(?REFUSE, lists:delete(Queue, Refuse)),
            ?RUNNER ! {'refused', Queue},
            {'error', 'refused'};
        'false' ->
            consume_under(Queue, props:get_value('consumer_tag', Options, broker_tag(Queue)))
    end.

consume_under(Queue, Tag) ->
    InUse = case get({?MODULE, 'tags'}) of 'undefined' -> []; Tags -> Tags end,
    case lists:member(Tag, InUse) of
        'true' ->
            ?RUNNER ! {'tag_in_use', Tag},
            {'error', 'not_allowed'};
        'false' ->
            put({?MODULE, 'tags'}, [Tag | InUse]),
            ?RUNNER ! {'consumed', Queue, Tag},
            self() ! #'basic.consume_ok'{consumer_tag=Tag},
            'ok'
    end.

broker_tag(Queue) ->
    N = integer_to_binary(erlang:unique_integer(['positive'])),
    <<"amq.ctag-", Queue/binary, "-", N/binary>>.

cancel(Tag) ->
    put({?MODULE, 'tags'}, lists:delete(Tag, get({?MODULE, 'tags'}))),
    ?RUNNER ! {'cancelled', Tag},
    self() ! #'basic.cancel_ok'{consumer_tag=Tag},
    'ok'.

still_consuming_with_one_left(Listener) ->
    be_the_runner(),
    _OwnTag = first_channel(Listener),
    Listener ! #'basic.cancel_ok'{consumer_tag=?SHARED_TAG},
    Heard = heard(Listener),

    ?assert(gen_listener:is_consuming(Listener)),
    ?assertNot(lists:member({'consuming', 'false'}, Heard)).

not_consuming_with_none_left(Listener) ->
    be_the_runner(),
    OwnTag = first_channel(Listener),
    Listener ! #'basic.cancel_ok'{consumer_tag=?SHARED_TAG},
    Listener ! #'basic.cancel_ok'{consumer_tag=OwnTag},
    Heard = heard(Listener),

    ?assertNot(gen_listener:is_consuming(Listener)),
    ?assert(lists:member({'consuming', 'false'}, Heard)).

cancels_what_it_named_before_trying_again(Listener) ->
    be_the_runner(),
    _ = first_channel(Listener),
    Ref = a_channel_that_fails_part_of_the_way(Listener),

    Listener ! ?RETRY(Ref),
    Heard = heard(Listener),

    ?assertEqual([?SHARED_TAG], [Tag || {'cancelled', Tag} <- Heard]),
    ?assertEqual([], [Tag || {'tag_in_use', Tag} <- Heard]),
    ?assertEqual([?SHARED_TAG], [Tag || {'consumed', ?SHARED_QUEUE, Tag} <- Heard]),
    ?assert(gen_listener:is_consuming(Listener)),
    ?assertEqual('undefined', retry_ref(Listener)).

does_not_try_again_on_a_replaced_channel(Listener) ->
    be_the_runner(),
    _ = first_channel(Listener),
    Ref = a_channel_that_fails_part_of_the_way(Listener),
    _ = next_channel(Listener),
    ?assertEqual('undefined', retry_ref(Listener)),

    Listener ! ?RETRY(Ref),
    Heard = heard(Listener),

    ?assertEqual([], [Tag || {'cancelled', Tag} <- Heard]),
    ?assertEqual([], [Queue || {'consumed', Queue, _Tag} <- Heard]),
    ?assert(gen_listener:is_consuming(Listener)).

%% The process a test runs in is not the one that ran the setup, so each
%% test takes the runner's name for itself before anything is sent to it.
be_the_runner() ->
    _ = (catch unregister(?RUNNER)),
    'true' = register(?RUNNER, self()).

%% Returns the tag its own queue is consumed under.
first_channel(Listener) ->
    Listener ! {'kz_amqp_assignment', {'new_channel', 'false', self()}},
    consumed_both(heard(Listener)).

next_channel(Listener) ->
    Listener ! {'kz_amqp_assignment', 'lost_channel'},
    Listener ! {'kz_amqp_assignment', {'new_channel', 'true', self()}},
    consumed_both(heard(Listener)).

consumed_both(Heard) ->
    ?assertEqual(lists:sort([?OWN_QUEUE, ?SHARED_QUEUE])
                ,lists:sort([Queue || {'consumed', Queue, _Tag} <- Heard])
                ),
    [OwnTag] = [Tag || {'consumed', ?OWN_QUEUE, Tag} <- Heard],
    OwnTag.

%% A channel that replaces the first, on which the shared queue cannot be
%% consumed when the listener restores it: the attempt stops there, and
%% another is due. The module, told of its own queue, asks for the shared
%% one again, and by then it can be consumed, under the tag it names.
%% Returns the reference of the timer for the next attempt.
a_channel_that_fails_part_of_the_way(Listener) ->
    persistent_term:put(?REFUSE, [?SHARED_QUEUE]),
    Listener ! {'kz_amqp_assignment', 'lost_channel'},
    Listener ! {'kz_amqp_assignment', {'new_channel', 'true', self()}},
    Heard = heard(Listener),
    ?assertEqual([?SHARED_QUEUE], [Queue || {'refused', Queue} <- Heard]),
    ?assertEqual([?SHARED_TAG], [Tag || {'consumed', ?SHARED_QUEUE, Tag} <- Heard]),
    Ref = retry_ref(Listener),
    ?assert(is_reference(Ref)),
    Ref.

%% The timer of the listener's next attempt, the one reference its state
%% holds here, or `undefined' with none due.
retry_ref(Listener) ->
    case [Field || Field <- tuple_to_list(sys:get_state(Listener)), is_reference(Field)] of
        [] -> 'undefined';
        [Ref] -> Ref
    end.

%% The listener and its module work through a channel by casting to
%% themselves. A call is answered after everything sent before it, so each
%% one here lets one more round of those casts through, and there are fewer
%% rounds than calls.
heard(Listener) ->
    _ = [gen_listener:other_queues(Listener) || _ <- lists:seq(1, 20)],
    mailbox().

mailbox() ->
    receive Message -> [Message | mailbox()]
    after 0 -> []
    end.

%% --- The listener's module ---------------------------------------------------

init([]) -> {'ok', 'nothing'}.

handle_call(_Request, _From, State) -> {'reply', 'ok', State}.

handle_cast({'gen_listener', {'created_queue', ?OWN_QUEUE}}, State) ->
    gen_server:cast(self(), {'add_queue', ?SHARED_QUEUE, ?SHARED_PARAMS, []}),
    {'noreply', State};
handle_cast({'gen_listener', {'is_consuming', IsConsuming}}, State) ->
    ?RUNNER ! {'consuming', IsConsuming},
    {'noreply', State};
handle_cast(_Message, State) -> {'noreply', State}.

handle_info(_Info, State) -> {'noreply', State}.

handle_event(_JObj, _State) -> {'reply', []}.

terminate(_Reason, _State) -> 'ok'.

code_change(_OldVsn, State, _Extra) -> {'ok', State}.
