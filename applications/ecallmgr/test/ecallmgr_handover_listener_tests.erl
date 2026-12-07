%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc What a node does with an offer it takes from the queue the nodes
%%% share: the listener's own handling of one message, with the node's
%%% state, the media servers and the broker stood in for.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(ecallmgr_handover_listener_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("amqp_client/include/amqp_client.hrl").

-define(NODE, 'freeswitch@fs-far.test').
-define(TEST_PROCESS, {?MODULE, 'test_process'}).
%% Whether this node is draining, and whether it is connected to ?NODE.
-define(DRAINING, {?MODULE, 'draining'}).
-define(CONNECTED, {?MODULE, 'connected'}).

offers_test_() ->
    {'foreach'
    ,fun setup/0
    ,fun cleanup/1
    ,[{"a channel on a media server this node is not connected to is left to another node"
      ,fun a_channel_it_cannot_reach_is_passed_on/0
      }
     ,{"a call on one is too, and no process is started for it", fun a_call_it_cannot_reach_is_passed_on/0}
     ,{"an offer enough nodes have passed on is dropped", fun an_offer_passed_around_is_dropped/0}
     ,{"a node that is connected takes the channel, and puts nothing back", fun a_channel_it_can_reach_is_taken/0}
     ,{"a node that is draining puts the offer back as it was", fun a_draining_node_puts_the_offer_back/0}
     ]
    }.

setup() ->
    Mocked = ['kz_amqp_util', 'ecallmgr_drain', 'ecallmgr_fs_nodes', 'ecallmgr_call_control_manager', 'freeswitch'],
    _ = [catch meck:unload(Module) || Module <- Mocked],
    persistent_term:put(?DRAINING, 'false'),
    persistent_term:put(?CONNECTED, 'false'),
    meck:new('kz_amqp_util', ['passthrough', 'no_link']),
    meck:expect('kz_amqp_util', 'callctl_publish', fun published/4),
    meck:new('ecallmgr_drain', ['non_strict', 'no_link']),
    meck:expect('ecallmgr_drain', 'is_draining', fun() -> persistent_term:get(?DRAINING) end),
    meck:new('ecallmgr_fs_nodes', ['non_strict', 'no_link']),
    meck:expect('ecallmgr_fs_nodes', 'is_node_up', fun(?NODE) -> persistent_term:get(?CONNECTED) end),
    meck:new('ecallmgr_call_control_manager', ['non_strict', 'no_link']),
    meck:expect('ecallmgr_call_control_manager', 'start_call_control', fun started/1),
    meck:new('freeswitch', ['non_strict', 'no_link']),
    meck:expect('freeswitch', 'api', fun media_server/3),
    Mocked.

cleanup(Mocked) ->
    _ = persistent_term:erase(?TEST_PROCESS),
    _ = persistent_term:erase(?DRAINING),
    _ = persistent_term:erase(?CONNECTED),
    lists:foreach(fun meck:unload/1, Mocked).

a_channel_it_cannot_reach_is_passed_on() ->
    Adopt = adopt(<<"leg-far">>),
    taken_from_the_queue(Adopt),
    Passed = published(),
    ?assertEqual('adopt', ecallmgr_handover:type(Passed)),
    ?assertEqual(<<"leg-far">>, ecallmgr_handover:call_id(Passed)),
    ?assertEqual(kz_term:to_binary(?NODE), ecallmgr_handover:media_node(Passed)),
    ?assertEqual(1, kz_json:get_integer_value(<<"Hops">>, Passed)),
    %% The next node that cannot reach it says so as well.
    taken_from_the_queue(Passed),
    ?assertEqual(2, kz_json:get_integer_value(<<"Hops">>, published())),
    ?assertNot(meck:called('freeswitch', 'api', '_')).

a_call_it_cannot_reach_is_passed_on() ->
    Offer = offer(<<"call-far">>),
    taken_from_the_queue(Offer),
    Passed = published(),
    ?assertEqual('offer', ecallmgr_handover:type(Passed)),
    ?assertEqual(ecallmgr_handover:offer_id(Offer), ecallmgr_handover:offer_id(Passed)),
    ?assertEqual(ecallmgr_handover:aliases(Offer), ecallmgr_handover:aliases(Passed)),
    ?assertEqual(1, kz_json:get_integer_value(<<"Hops">>, Passed)),
    ?assertEqual('nothing', started(50)).

an_offer_passed_around_is_dropped() ->
    Last = lists:foldl(fun(Hops, Offer) ->
                               taken_from_the_queue(Offer),
                               Passed = published(),
                               ?assertEqual(Hops, kz_json:get_integer_value(<<"Hops">>, Passed)),
                               Passed
                       end
                      ,adopt(<<"leg-nowhere">>)
                      ,lists:seq(1, 8)
                      ),
    taken_from_the_queue(Last),
    ?assertEqual('nothing', published(50)).

a_channel_it_can_reach_is_taken() ->
    persistent_term:put(?CONNECTED, 'true'),
    taken_from_the_queue(adopt(<<"leg-near">>)),
    Named = <<"leg-near ^^;ecallmgr_Ecallmgr-Node=", (kz_term:to_binary(node()))/binary>>,
    ?assertEqual('ok', meck:wait('freeswitch', 'api', [?NODE, 'kz_uuid_setvar_multi_encoded', Named], 2000)),
    ?assertEqual('nothing', published(50)),
    %% And a call, for which it starts a process.
    Offer = offer(<<"call-near">>),
    taken_from_the_queue(Offer),
    ?assertMatch(#{call_id := <<"call-near">>, node := ?NODE, handover := Offer}, started(2000)),
    ?assertEqual('nothing', published(50)).

a_draining_node_puts_the_offer_back() ->
    persistent_term:put(?DRAINING, 'true'),
    Adopt = adopt(<<"leg-far">>),
    taken_from_the_queue(Adopt),
    ?assertEqual(Adopt, published()),
    Offer = offer(<<"call-far">>),
    taken_from_the_queue(Offer),
    ?assertEqual(Offer, published()),
    ?assertEqual('nothing', started(50)).

%%%=============================================================================
%%% Stand-ins
%%%=============================================================================

%% The listener given a message from the queue the nodes share: one with no
%% process named on it. What it does about it is told to the test that gave
%% it the message.
taken_from_the_queue(JObj) ->
    persistent_term:put(?TEST_PROCESS, self()),
    Props = [{'basic', #'P_basic'{}}, {'deliver', #'basic.deliver'{routing_key=ecallmgr_handover:offer_queue()}}],
    ?assertEqual('ignore', ecallmgr_handover_listener:handle_event(JObj, Props, #{})).

adopt(CallId) ->
    over_the_wire(ecallmgr_handover:adopt(CallId, ?NODE)).

offer(CallId) ->
    over_the_wire(ecallmgr_handover:offer([{'offer_id', <<"offer-", CallId/binary>>}
                                          ,{'call_id', CallId}
                                          ,{'node', ?NODE}
                                          ,{'fetch_id', <<"fetch-", CallId/binary>>}
                                          ,{'reply_to', <<"pid://<0.9.0>/callctl-old">>}
                                          ,{'aliases', [{<<"callctl-old">>, <<"<0.9.0>">>}]}
                                          ])).

over_the_wire(JObj) ->
    kz_json:decode(kz_json:encode(JObj)).

%% The broker: what is put on the queue the nodes share comes to the test.
published(To, Payload, _ContentType, _Props) ->
    To = ecallmgr_handover:offer_queue(),
    _ = persistent_term:get(?TEST_PROCESS) ! {'published', kz_json:decode(Payload)},
    'ok'.

published() ->
    case published(2000) of
        'nothing' -> error('nothing_published');
        JObj -> JObj
    end.

published(Timeout) ->
    receive {'published', JObj} -> JObj after Timeout -> 'nothing' end.

started(#{}=Context) ->
    _ = persistent_term:get(?TEST_PROCESS) ! {'started', Context},
    {'ok', self()};
started(Timeout) ->
    receive {'started', Context} -> Context after Timeout -> 'nothing' end.

%% A media server whose channels name the node that offers them.
media_server(_Node, 'uuid_getvar', _Arg) -> {'ok', kz_term:to_binary(node())};
media_server(_Node, _Command, _Arg) -> {'ok', <<"+OK">>}.
