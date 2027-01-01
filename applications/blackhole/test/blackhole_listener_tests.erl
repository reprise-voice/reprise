%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2027, Vonix LLC
%%% @doc What the broker sends while sockets come and go.
%%%
%%% A routing key is bound once for all sockets of a node, so it has to stay for
%%% as long as one of them needs it, also when they asked for it in other words.
%%% These go through the modules, the listener and the API modules, down to what
%%% is bound on the broker.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(blackhole_listener_tests).

-include_lib("eunit/include/eunit.hrl").

-define(ACCOUNT, <<"6f3b2a1c9d8e7f6a5b4c3d2e1f0a9b8c">>).
-define(OTHER, <<"0a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d">>).
-define(TABLE, 'blackhole_listener_tests').

-define(MISSED_CALL, {'bh_notifications', [<<"sip">>, <<"missed_call">>]}).
-define(SIP, {'bh_notifications', [<<"sip">>, <<"*">>]}).
-define(FAX, {'bh_fax', [<<"object">>, <<"doc_created">>]}).
-define(FAX_OBJECT, {'bh_object', [<<"doc_created">>, <<"fax">>]}).

shared_keys_test_() ->
    {'foreach'
    ,fun setup/0
    ,fun cleanup/1
    ,[{lists:flatten(io_lib:format("~p stays when ~p ends", [Stays, Ends]))
      ,fun() -> stays(StaysFor, Stays, EndsFor, Ends) end
      }
      || {StaysFor, Stays, EndsFor, Ends} <- [{?OTHER, ?MISSED_CALL, ?ACCOUNT, ?SIP}
                                             ,{?OTHER, ?SIP, ?ACCOUNT, ?MISSED_CALL}
                                             ,{?ACCOUNT, ?FAX, ?ACCOUNT, ?FAX_OBJECT}
                                             ,{?ACCOUNT, ?FAX_OBJECT, ?ACCOUNT, ?FAX}
                                             ]
     ]
    }.

stays(StaysFor, Stays, EndsFor, Ends) ->
    Listeners = listeners(StaysFor, Stays),
    blackhole_listener:add_bindings(Listeners),
    Needed = bound(),
    ?assertNotEqual([], Needed),

    blackhole_listener:add_bindings(listeners(EndsFor, Ends)),
    blackhole_listener:remove_bindings(listeners(EndsFor, Ends)),
    ?assertEqual(Needed, bound()),

    blackhole_listener:remove_bindings(Listeners),
    ?assertEqual([], bound()).

listeners(AccountId, {Module, Keys}) ->
    #{listeners := Listeners} = Module:bindings(bh_context:new(), #{account_id => AccountId, keys => Keys}),
    Listeners.

%% The routing keys the broker has for the listener.
bound() -> lists:sort([Key || {{'bound', Key}} <- ets:tab2list(?TABLE)]).

setup() ->
    ?TABLE = ets:new(?TABLE, ['named_table', 'public']),

    meck:new('kapps_config', ['passthrough']),
    meck:expect('kapps_config', 'get_ne_binaries'
               ,fun(_, <<"notification_events">>, _) -> [<<"missed_call">>, <<"register">>];
                   (_, _, Default) -> Default
                end
               ),

    meck:new('kz_amqp_util', ['passthrough']),
    [meck:expect('kz_amqp_util', Bind, fun(_Queue, Key) -> bind(Key) end)
     || Bind <- ['bind_q_to_notifications', 'bind_q_to_configuration']
    ],
    [meck:expect('kz_amqp_util', Unbind, fun(_Queue, Key) -> unbind(Key) end)
     || Unbind <- ['unbind_q_from_notifications', 'unbind_q_from_configuration']
    ],

    meck:new('kz_events', ['passthrough']),
    meck:expect('kz_events', 'add_async_call_event_handler', fun(_, _, _) -> 'ok' end),

    meck:new('gen_listener', ['passthrough']),
    meck:expect('gen_listener', 'add_binding', fun(_, API, Props) -> (api(API)):bind_q(<<"queue">>, Props) end),
    meck:expect('gen_listener', 'rm_binding', fun(_, API, Props) -> (api(API)):unbind_q(<<"queue">>, Props) end),

    Listener = spawn_link(fun() ->
                                  {'ok', State} = blackhole_listener:init([]),
                                  listener(State)
                          end),
    meck:expect('gen_listener', 'cast', fun('blackhole_listener', Msg) -> cast(Listener, Msg) end),
    Listener.

cleanup(Listener) ->
    unlink(Listener),
    exit(Listener, 'kill'),
    meck:unload(),
    ets:delete(?TABLE).

%% `blackhole_listener' without a connection to the broker.
listener(State) ->
    receive
        {From, Ref, Msg} ->
            {'noreply', NewState} = blackhole_listener:handle_cast(Msg, State),
            From ! Ref,
            listener(NewState)
    end.

%% Returns when the message has been handled.
cast(Listener, Msg) ->
    Ref = monitor('process', Listener),
    Listener ! {self(), Ref, Msg},
    receive
        Ref -> demonitor(Ref, ['flush']), 'ok';
        {'DOWN', Ref, 'process', Listener, Reason} -> error(Reason)
    end.

bind(Key) ->
    ets:insert(?TABLE, {{'bound', Key}}),
    'ok'.

unbind(Key) ->
    ets:delete(?TABLE, {'bound', Key}),
    'ok'.

api('notifications') -> 'kapi_notifications';
api('conf') -> 'kapi_conf'.
