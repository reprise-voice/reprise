%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc A consumer whose channel went with the broker's connection is given
%%% a channel as soon as the connection is back.
%%%
%%% A broker that shuts down closes each connection with 320
%%% CONNECTION_FORCED, and every channel on it exits with
%%% `{shutdown, {connection_closing, _}}'. `kz_amqp_assignments' used to leave
%%% the dead channel on the consumer's assignment for 30 s, and only then
%%% look for another. An assignment that still names a channel is not a
%%% reservation, so the channels of a connection that returned sooner went to
%%% the pool and no consumer got one. Seen on a load lab: the broker was
%%% back after 6 s and the node connected after 11, but no queue was
%%% declared for 30, and the events published in between (call recordings to
%%% store, CDRs) were unroutable and lost.
%%%
%%% No broker and no AMQP client here. The connection's manager, the
%%% channels and the consumer are processes of this module. The registry and
%%% the assignments server are the real ones.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%% @end
%%%-----------------------------------------------------------------------------
-module(kz_amqp_assignments_reconnect_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("kazoo_amqp/include/kz_amqp.hrl").

%% primary_broker/0 is the first of the available brokers in sort order.
-define(BROKER, <<"amqp://guest:guest@127.0.0.1:1">>).
-define(OTHER_BROKER, <<"amqp://guest:guest@127.0.0.1:2">>).

%% What a channel exits with when the broker shuts down, from a lab's log.
-define(BROKER_SHUTDOWN
       ,{'shutdown'
        ,{'connection_closing'
         ,{'server_initiated_close', 320, <<"CONNECTION_FORCED - Broker shutdown">>}
         }
        }
       ).

%% The server's wait before it looks at the pool again, set for it in
%% start/0. 30 s on a node.
-define(RETRY_PERIOD, 500).
%% Well inside the wait: what is told by then was not told by the look at
%% the pool that ends it.
-define(BEFORE_THE_WAIT_ENDS, 200).
-define(AFTER_THE_WAIT, ?RETRY_PERIOD + 1500).

-define(SERVERS, ['kz_amqp_connections', 'kz_amqp_assignments']).

-define(PAYLOAD, <<"{}">>).

reconnect_test_() ->
    {'timeout'
    ,60
    ,{'spawn'
     ,{'foreach'
      ,fun start/0
      ,fun stop/1
      ,[{"a consumer that lost its channel to a closing connection gets the first channel of the next one, and keeps it"
        ,fun the_next_connection_s_first_channel_is_the_consumer_s/0
        }
       ,{"every consumer waiting gets a channel as the next connection adds them"
        ,fun every_waiting_consumer_gets_a_channel/0
        }
       ,{"it is not given a channel the closing connection left in the pool"
        ,fun a_pool_channel_of_the_closing_connection_is_left_alone/0
        }
       ,{"nor one that was gone before it was added"
        ,fun a_channel_gone_before_it_is_added_is_given_to_nobody/0
        }
       ,{"nor one that was gone and is taken in ahead of another consumer's request"
        ,fun a_gone_channel_taken_in_with_a_request_is_given_to_nobody/0
        }
       ,{"a consumer still waiting after the wait is moved to the broker that is primary by then"
        ,fun a_consumer_still_waiting_moves_to_the_primary_broker/0
        }
       ,{"a sticky consumer of the primary broker gets the first channel of the next connection"
        ,fun a_sticky_consumer_of_the_primary_broker/0
        }
       ,{"a sticky consumer of another broker gets the first channel of that broker's next connection"
        ,fun a_sticky_consumer_of_another_broker/0
        }
       ,{"a consumer that publishes while it waits publishes on the next channel"
        ,fun a_publish_goes_out_on_the_next_channel/0
        }
       ]
      }
     }
    }.

%% Both servers are started here under their registered names, and stop/1
%% stops whatever holds them: a suite that left one running is named, not
%% stopped.
start() ->
    Running = [Server || Server <- ?SERVERS, whereis(Server) =/= 'undefined'],
    Running =:= [] orelse erlang:error({'already_running', Running}),
    ?MODULE = ets:new(?MODULE, ['named_table', 'public']),
    'ok' = application:set_env('kazoo_amqp', 'assignment_retry_period_ms', ?RETRY_PERIOD),
    {'ok', Registry} = kz_amqp_connections:start_link(),
    'true' = unlink(Registry),
    {'ok', Assignments} = kz_amqp_assignments:start_link(),
    'true' = unlink(Assignments),
    'ok'.

%% Nothing of a case outlives it. The assignments server starts a process
%% that sleeps the wait out for each channel it lost, and that one casts to
%% the server's name: it has cast by the time the server is stopped, and
%% not to the next case's.
stop(_) ->
    timer:sleep(?RETRY_PERIOD + 100),
    'ok' = gen_server:stop('kz_amqp_assignments'),
    'ok' = gen_server:stop('kz_amqp_connections'),
    _ = [exit(Pid, 'kill') || {Pid} <- ets:tab2list(?MODULE)],
    'true' = ets:delete(?MODULE),
    application:unset_env('kazoo_amqp', 'assignment_retry_period_ms').

%% A process of the case, for stop/1 to end.
mine(Pid) ->
    'true' = ets:insert(?MODULE, {Pid}),
    Pid.

%%------------------------------------------------------------------------------
%% The cases
%%------------------------------------------------------------------------------
the_next_connection_s_first_channel_is_the_consumer_s() ->
    Manager = manager(?BROKER),
    Consumer = consumer(),
    Old = assign_first_channel(Manager, Consumer),

    lose(Consumer, Old),
    unavailable(Manager),

    %% The manager reconnects: it is available again and opens a channel.
    available(Manager),
    New = channel(),
    add_channel(?BROKER, Manager, New),

    ?assertEqual({'new_channel', 'true', New}, told(Consumer)),
    ?assertEqual(New, channel_of(Consumer)),

    %% The look at the pool that ends the wait finds a consumer that has a
    %% channel, and leaves it alone.
    timer:sleep(?AFTER_THE_WAIT),
    assignments_settled(),
    ?assertEqual('nothing', told(Consumer, 0)),
    ?assertEqual(New, channel_of(Consumer)).

every_waiting_consumer_gets_a_channel() ->
    Manager = manager(?BROKER),
    Consumers = [consumer() || _ <- lists:seq(1, 5)],
    Olds = [assign_first_channel(Manager, Consumer) || Consumer <- Consumers],

    _ = [close(Old, ?BROKER_SHUTDOWN) || Old <- Olds],
    _ = [?assertEqual('lost_channel', told(Consumer)) || Consumer <- Consumers],
    unavailable(Manager),

    available(Manager),
    News = [channel() || _ <- Consumers],
    _ = [add_channel(?BROKER, Manager, New) || New <- News],

    Given = [channel_of(Consumer) || Consumer <- Consumers],
    ?assertEqual(lists:sort(News), lists:sort(Given)).

%% The closing connection takes its unused channels too, a moment after the
%% used ones. One that is still alive when the consumer's own channel is
%% heard to go is no use to the consumer.
a_pool_channel_of_the_closing_connection_is_left_alone() ->
    Manager = manager(?BROKER),
    Consumer = consumer(),
    Old = assign_first_channel(Manager, Consumer),
    Spare = channel(),
    add_channel(?BROKER, Manager, Spare),

    lose(Consumer, Old),
    ?assertEqual('undefined', channel_of(Consumer)),
    ?assertEqual('nothing', told(Consumer, 0)),

    close(Spare, ?BROKER_SHUTDOWN),
    unavailable(Manager),
    available(Manager),
    New = channel(),
    add_channel(?BROKER, Manager, New),

    ?assertEqual({'new_channel', 'true', New}, told(Consumer)),
    ?assertEqual(New, channel_of(Consumer)).

%% A channel opened as the connection closes is added behind the news that
%% the consumer's own channel went, and is dead by the time it is handled.
a_channel_gone_before_it_is_added_is_given_to_nobody() ->
    Manager = manager(?BROKER),
    Consumer = consumer(),
    Old = assign_first_channel(Manager, Consumer),

    lose(Consumer, Old),
    add_channel(?BROKER, Manager, gone_channel()),

    ?assertEqual('nothing', told(Consumer, ?BEFORE_THE_WAIT_ENDS)),
    ?assertEqual('undefined', channel_of(Consumer)),

    New = channel(),
    add_channel(?BROKER, Manager, New),
    ?assertEqual({'new_channel', 'true', New}, told(Consumer)),
    ?assertEqual(New, channel_of(Consumer)).

%% A request for a channel takes in the channels that wait behind it in the
%% server's mailbox before it is answered (import_pending_channels/0), and
%% on a busy node there is a request ahead of most of them.
a_gone_channel_taken_in_with_a_request_is_given_to_nobody() ->
    Manager = manager(?BROKER),
    Consumer = consumer(),
    Old = assign_first_channel(Manager, Consumer),
    lose(Consumer, Old),

    Gone = gone_channel(),
    Another = consumer(),
    'ok' = sys:suspend('kz_amqp_assignments'),
    kz_amqp_assignments:request_channel(Another, 'undefined'),
    kz_amqp_assignments:add_channel(?BROKER, Manager, Gone),
    'ok' = sys:resume('kz_amqp_assignments'),
    assignments_settled(),

    ?assertEqual('nothing', told(Consumer, ?BEFORE_THE_WAIT_ENDS)),
    ?assertEqual('undefined', channel_of(Consumer)),
    ?assertEqual('undefined', channel_of(Another)).

%% The broker does not return, and another one of the zone is available with
%% channels in its pool. Nothing tells the assignments that the primary
%% broker changed: the look at the pool after the wait is what moves the
%% consumer, as it was before.
a_consumer_still_waiting_moves_to_the_primary_broker() ->
    Manager = manager(?BROKER),
    OtherManager = manager(?OTHER_BROKER),
    ?assertEqual(?BROKER, kz_amqp_connections:primary_broker()),
    Consumer = consumer(),
    Old = assign_first_channel(Manager, Consumer),
    Other = channel(),
    add_channel(?OTHER_BROKER, OtherManager, Other),

    lose(Consumer, Old),
    unavailable(Manager),
    ?assertEqual(?OTHER_BROKER, kz_amqp_connections:primary_broker()),

    ?assertEqual({'new_channel', 'true', Other}, told(Consumer, ?AFTER_THE_WAIT)),
    ?assertEqual(Other, channel_of(Consumer)).

%% A sticky consumer asked for a broker by name, and waits for that one.
a_sticky_consumer_of_the_primary_broker() ->
    Manager = manager(?BROKER),
    a_sticky_consumer_gets_the_next_channel(?BROKER, Manager).

%% The channels of a broker that is not the primary one are added another
%% way (add_channel_alternate_broker/3): a broker of another zone is one.
a_sticky_consumer_of_another_broker() ->
    _Manager = manager(?BROKER),
    OtherManager = manager(?OTHER_BROKER),
    ?assertEqual(?BROKER, kz_amqp_connections:primary_broker()),
    a_sticky_consumer_gets_the_next_channel(?OTHER_BROKER, OtherManager).

a_sticky_consumer_gets_the_next_channel(Broker, Manager) ->
    Consumer = consumer(),
    kz_amqp_assignments:request_channel(Consumer, Broker),
    Old = channel(),
    add_channel(Broker, Manager, Old),
    ?assertEqual({'new_channel', 'false', Old}, told(Consumer)),

    lose(Consumer, Old),
    unavailable(Manager),

    available(Manager),
    New = channel(),
    add_channel(Broker, Manager, New),

    ?assertEqual({'new_channel', 'true', New}, told(Consumer, ?BEFORE_THE_WAIT_ENDS)),
    ?assertEqual(New, channel_of(Consumer)).

%% kz_amqp_channel:publish/2, from a process whose channel went: it waits
%% for the next channel, however long that takes, and the message goes out
%% on it. The process answers nothing else while it waits, which is the
%% price of not dropping the message.
a_publish_goes_out_on_the_next_channel() ->
    Manager = manager(?BROKER),
    Consumer = consumer(),
    Old = assign_first_channel(Manager, Consumer),

    lose(Consumer, Old),
    unavailable(Manager),

    publish(Consumer),
    ?assertEqual('nothing', publish_returned(Consumer, 100)),

    available(Manager),
    New = channel(),
    add_channel(?BROKER, Manager, New),

    ?assertEqual('returned', publish_returned(Consumer, 1000)),
    ?assertEqual({'published', ?PAYLOAD}, told(New)).

%%------------------------------------------------------------------------------
%% A connection's manager, as far as the registry and the assignments know
%% one: a process that registered, and that is asked for another channel
%% each time one of its channels is assigned.
%%------------------------------------------------------------------------------
manager(Broker) ->
    Test = self(),
    Manager = mine(spawn(fun() ->
                                 kz_amqp_connections:register_connection(
                                   #kz_amqp_connection{broker=Broker
                                                      ,zone='local'
                                                      ,available='true'
                                                      }
                                  ),
                                 Test ! {self(), 'registered'},
                                 ignore_everything()
                         end)),
    receive {Manager, 'registered'} -> 'ok' end,
    registry_settled(),
    Manager.

ignore_everything() ->
    receive _ -> ignore_everything() end.

available(Manager) ->
    kz_amqp_connections:available(Manager),
    registry_settled().

unavailable(Manager) ->
    kz_amqp_connections:unavailable(Manager),
    registry_settled().

%% A call after the casts: the registry has handled every one sent so far.
registry_settled() ->
    _ = kz_amqp_connections:broker_connections(?BROKER),
    'ok'.

%%------------------------------------------------------------------------------
%% A channel: it exits with the reason it is told, answers the close an
%% assignment's release sends it, and tells the test what is published on it.
%%------------------------------------------------------------------------------
channel() ->
    Test = self(),
    mine(spawn(fun() -> channel_loop(Test) end)).

channel_loop(Test) ->
    receive
        {'exit', Reason} -> exit(Reason);
        {'$gen_call', From, {'close', _, _}} -> gen_server:reply(From, 'ok');
        {'$gen_call', From, {'call', #'basic.publish'{}, #'amqp_msg'{payload=Payload}, _Sender}} ->
            gen_server:reply(From, 'ok'),
            Test ! {self(), {'published', Payload}},
            channel_loop(Test);
        _ -> channel_loop(Test)
    end.

%% One that has exited already.
gone_channel() ->
    Channel = channel(),
    Ref = monitor('process', Channel),
    Channel ! {'exit', 'normal'},
    receive {'DOWN', Ref, 'process', Channel, _} -> Channel end.

%% The channel exits, and the assignments server has handled its going and
%% whatever it sent itself on hearing of it.
close(Channel, Reason) ->
    Ref = monitor('process', Channel),
    Channel ! {'exit', Reason},
    receive {'DOWN', Ref, 'process', Channel, _} -> 'ok' end,
    assignments_settled().

%% The consumer's channel goes with the broker's connection. The server
%% tells the consumer before it writes the assignment, and nothing orders
%% its hearing of the exit against this process's: it is settled again once
%% the consumer was told, which is when it has heard.
lose(Consumer, Channel) ->
    close(Channel, ?BROKER_SHUTDOWN),
    ?assertEqual('lost_channel', told(Consumer)),
    assignments_settled().

add_channel(Broker, Manager, Channel) ->
    kz_amqp_assignments:add_channel(Broker, Manager, Channel),
    assignments_settled().

%% Twice: what the server handles first can cast to itself.
assignments_settled() ->
    _ = sys:get_state('kz_amqp_assignments'),
    _ = sys:get_state('kz_amqp_assignments'),
    'ok'.

%%------------------------------------------------------------------------------
%% A consumer: it passes on what the assignments server tells it, and
%% publishes when asked to.
%%------------------------------------------------------------------------------
consumer() ->
    Test = self(),
    mine(spawn(fun() -> pass_on(Test) end)).

pass_on(Test) ->
    receive
        {'kz_amqp_assignment', Told} ->
            Test ! {self(), Told},
            pass_on(Test);
        'publish' ->
            {Publish, Message} = kz_amqp_util:prepare_basic_publish(<<"an_exchange">>
                                                                   ,<<"a.routing.key">>
                                                                   ,?PAYLOAD
                                                                   ,<<"application/json">>
                                                                   ,[]
                                                                   ),
            %% What it returns is its last log line's, and no logger runs here.
            _ = kz_amqp_channel:publish(Publish, Message),
            Test ! {'publish_returned', self()},
            pass_on(Test);
        _ -> pass_on(Test)
    end.

publish(Consumer) ->
    Consumer ! 'publish',
    'ok'.

publish_returned(Consumer, Timeout) ->
    receive {'publish_returned', Consumer} -> 'returned'
    after Timeout -> 'nothing'
    end.

%% What a consumer was told by the server, or a channel had published on it.
told(Pid) ->
    told(Pid, 1000).

told(Pid, Timeout) ->
    receive {Pid, Told} -> Told
    after Timeout -> 'nothing'
    end.

channel_of(Consumer) ->
    #kz_amqp_assignment{channel=Channel} = kz_amqp_assignments:find(Consumer),
    Channel.

%% The consumer asks for a channel while the manager has none to give, and
%% is given the first one the manager opens: how a node starts.
assign_first_channel(Manager, Consumer) ->
    kz_amqp_assignments:request_channel(Consumer, 'undefined'),
    Channel = channel(),
    add_channel(?BROKER, Manager, Channel),
    ?assertEqual({'new_channel', 'false', Channel}, told(Consumer)),
    Channel.
