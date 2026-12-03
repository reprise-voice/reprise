%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%% @end
%%%-----------------------------------------------------------------------------
-module(konami_event_listener_tests).

-include_lib("eunit/include/eunit.hrl").

-define(LEG, <<"transferor-leg">>).

order_test_() ->
    {setup
    ,fun() -> {ok, Started} = application:ensure_all_started(gproc), Started end
    ,fun(Started) -> lists:foreach(fun application:stop/1, lists:reverse(Started)) end
    ,fun(_) ->
             [{"a feature code's digits reach the state machine in the order delivered", fun digits_in_order/0}
             ,{"a call's events reach a metaflow process in the order delivered", fun events_in_order/0}
             ,{"an event that is not a call's is left to its responder", fun others_to_responders/0}
             ,{"a malformed call event is dropped where it is", fun malformed_dropped/0}
             ]
     end
    }.

%% The listener relays a call event itself. Left to a responder, each event
%% runs in a process of its own, and the digits of a code pressed quickly
%% reached the state machine as the code, then the binding digit.
digits_in_order() ->
    true = gproc:reg({p, l, {konami_event, {fsm, ?LEG}}}),
    Digits = [<<"*">>, <<"2">>, <<"*">>, <<"9">>],
    ?assertEqual([ignore || _ <- Digits]
                ,[konami_event_listener:handle_event(dtmf(D), state) || D <- Digits]),
    ?assertEqual([{dtmf, ?LEG, D} || D <- Digits], casts()),
    true = gproc:unreg({p, l, {konami_event, {fsm, ?LEG}}}).

events_in_order() ->
    true = gproc:reg({p, l, {konami_event, {pid, ?LEG}}}),
    Names = [<<"CHANNEL_ANSWER">>, <<"CHANNEL_BRIDGE">>, <<"DTMF">>, <<"CHANNEL_DESTROY">>],
    ?assertEqual([ignore || _ <- Names]
                ,[konami_event_listener:handle_event(call_event(N, []), state) || N <- Names]),
    ?assertEqual(Names, [kz_json:get_value(<<"Event-Name">>, JObj) || JObj <- relayed()]),
    true = gproc:unreg({p, l, {konami_event, {pid, ?LEG}}}).

others_to_responders() ->
    Action = kz_json:from_list([{<<"Event-Category">>, <<"metaflow">>}
                               ,{<<"Event-Name">>, <<"action">>}
                               ,{<<"Call-ID">>, ?LEG}
                               ]),
    ?assertEqual({reply, []}, konami_event_listener:handle_event(Action, state)).

malformed_dropped() ->
    NoCallId = kz_json:delete_key(<<"Call-ID">>, dtmf(<<"*">>)),
    ?assertEqual(ignore, konami_event_listener:handle_event(NoCallId, state)).

dtmf(Digit) ->
    call_event(<<"DTMF">>, [{<<"DTMF-Digit">>, Digit}, {<<"DTMF-Duration">>, 2000}]).

call_event(Name, Extra) ->
    kz_json:from_list([{<<"Event-Category">>, <<"call_event">>}
                      ,{<<"Event-Name">>, Name}
                      ,{<<"Call-ID">>, ?LEG}
                      ,{<<"App-Name">>, <<"probe">>}
                      ,{<<"App-Version">>, <<"1">>}
                      ,{<<"Msg-ID">>, <<"probe">>}
                      | Extra
                      ]).

%% what the state machine was cast, oldest first
casts() ->
    receive
        {'$gen_cast', Cast} -> [Cast | casts()]
    after 0 -> []
    end.

%% what a metaflow process was relayed, oldest first
relayed() ->
    receive
        {amqp_msg, JObj} -> [JObj | relayed()]
    after 0 -> []
    end.
