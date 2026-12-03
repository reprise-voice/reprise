%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2014-2020, 2600Hz
%%% @doc Transfers caller to the extension extracted in the regex
%%% Data = {
%%%   "takeback_dtmf":"2" // Transferor can cancel the transfer request
%%%   ,"moh":"media_id" // custom music on hold
%%%   ,"target":"1000" // extension/DID to transfer to
%%%   ,"ringback":"%(2000,4000,440,480)" // ringback to play to transferor
%%% }
%%%
%%% @author James Aimonetti
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(konami_transfer).

-behaviour(gen_statem).

%% pattern_builder/1 and number_builder/1 prompt at the console
-elvis([{elvis_style, no_debug_call, disable}]).

%% API
-export([handle/2
        ,pattern_builder/1
        ,number_builder/1
        ]).

%% gen_statem callbacks
-export([init/1
        ,callback_mode/0
        ,terminate/3
        ,code_change/4
        ]).

-export([pre_originate/3
        ,attended_wait/3
        ,partial_wait/3
        ,attended_answer/3
        ,finished/3
        ,takeback/3
        ]).

-include("konami.hrl").

-ifdef(TEST).
-export([originate_to_extension/3]).
-endif.

-define(WSD_ID, {'file', <<(get('callid'))/binary, "_transfer">>}).

-define(WSD_EVT(Fr, T, E), ?WSD_ENABLED
        andalso webseq:evt(?WSD_ID, Fr, T, <<(kz_term:to_binary(?LINE))/binary, "-", E/binary>>)).

-define(WSD_NOTE(W, D, N), ?WSD_ENABLED
        andalso webseq:note(?WSD_ID, W, D, <<(kz_term:to_binary(?LINE))/binary, "-", N/binary>>)).

-define(WSD_TITLE(T), ?WSD_ENABLED
        andalso webseq:title(?WSD_ID, T)).

-define(WSD_START(), ?WSD_ENABLED
        andalso webseq:start(?WSD_ID)).

-define(WSD_STOP(), ?WSD_ENABLED
        andalso webseq:stop(?WSD_ID)).

-record(state, {transferor :: kz_term:api_ne_binary()
               ,transferee :: kz_term:api_ne_binary()
               ,target :: kz_term:api_ne_binary() %% this is the real b-leg, if any
               ,target_a_leg :: kz_term:api_ne_binary() %% loopback-a
               ,target_b_leg :: kz_term:api_ne_binary() %% loopback-b
               ,target_legs = [] :: kz_term:ne_binaries()
               ,call :: kapps_call:call() | 'undefined'
               ,target_call = kapps_call:new() :: kapps_call:call()
               ,takeback_dtmf :: kz_term:api_ne_binary()
               ,transferor_dtmf = <<>> :: binary()
               ,ringback :: kz_term:api_ne_binary()
               ,moh :: kz_term:api_ne_binary()
               ,extension :: kz_term:api_ne_binary()
               ,purgatory_ref :: kz_term:api_reference()
               ,originate_complete = 'false' :: boolean()
               ,target_connect_sent = 'false' :: boolean()
               ,takeback_connect_sent = 'false' :: boolean()
               ,event_node :: kz_term:api_ne_binary()
               }).
-type state() :: #state{}.

-define(DEFAULT_TAKEBACK_DTMF,
        kapps_config:get_ne_binary(?CONFIG_CAT, [<<"transfer">>, <<"default_takeback_dtmf">>], <<"*1">>)).

-define(DEFAULT_TARGET_TIMEOUT,
        kapps_config:get_integer(?CONFIG_CAT, [<<"transfer">>, <<"default_target_timeout_ms">>], 20 * ?MILLISECONDS_IN_SECOND)).

%% The transferor has been answered, so without a ringback of the metaflow's
%% own it hears ecallmgr's transfer ringback: default_transfer_ringback, else
%% default_ringback, else the tone. Konami plays it as a tone_stream, so one
%% that is a file or stream (local_stream://hold, a URL, a path), which
%% FreeSWITCH plays for ecallmgr, is passed over (transferor_ringback/1).
%% Neither setting is read with a default, which kapps_config would store: a
%% stored default_ringback would pre-answer every caller not answered yet
%% (applications/ecallmgr/doc/ringback.md).
-define(DEFAULT_TRANSFER_RINGBACK, <<"%(2000,4000,440,480)">>).

-define(TRANSFEROR_CALL_EVENTS, [<<"CHANNEL_BRIDGE">>, <<"CHANNEL_UNBRIDGE">>
                                ,<<"DTMF">>
                                ,<<"CHANNEL_DESTROY">>
                                ,<<"dialplan">>
                                ]).

-define(TRANSFEREE_CALL_EVENTS, ?TRANSFEROR_CALL_EVENTS).

-define(TARGET_CALL_EVENTS, [<<"CHANNEL_BRIDGE">>
                            ,<<"CHANNEL_CREATE">>
                            ,<<"CHANNEL_DESTROY">>
                            ,<<"CHANNEL_REPLACED">>
                            ,<<"DTMF">>
                            ,<<"LEG_CREATED">>
                            ,<<"LEG_DESTROYED">>
                            ,<<"dialplan">>
                            ]).

-spec handle(kz_json:object(), kapps_call:call()) -> no_return().
handle(Data, Call) ->
    kapps_call:put_callid(Call),
    Extension = get_extension(Data),
    Transferor = kz_json:get_ne_binary_value(<<"dtmf_leg">>, Data),
    Transferee =
        case kapps_call:call_id(Call) of
            Transferor -> kapps_call:other_leg_call_id(Call);
            CallId -> CallId
        end,

    lager:info("first, we need to receive call events for our two legs"),
    add_transferor_bindings(Transferor),
    add_transferee_bindings(Transferee),

    ?WSD_START(),

    ?WSD_TITLE(["Transferee: ", Transferee, " and Transferor: ", Transferor]),

    ?WSD_EVT(Transferor, Transferee, <<"bridged">>),

    lager:info("unbridge transferee ~s and transferor ~s", [Transferee, Transferor]),
    unbridge(Call),

    try gen_statem:enter_loop(?MODULE, [], 'pre_originate'
                             ,#state{transferor = Transferor
                                    ,transferee = Transferee
                                    ,call = kapps_call:set_controller_queue(konami_event_listener:queue_name(), Call)
                                    ,takeback_dtmf = kz_json:get_value(<<"takeback_dtmf">>, Data, ?DEFAULT_TAKEBACK_DTMF)
                                    ,ringback = to_tonestream(transferor_ringback(Data))
                                    ,moh = find_moh(Data, Call)
                                    ,extension = Extension
                                    }
                             )
    of
        _ -> 'ok'
    catch
        'exit':'normal' -> 'ok';
        ?STACKTRACE(_E, _R, ST)
        lager:info("statem terminated abnormally: ~s: ~p", [_E, _R]),
        kz_log:log_stacktrace(ST)
        end.

-spec get_extension(kz_json:object()) -> kz_term:ne_binary().
get_extension(Data) ->
    %% Current schemas add captures=["no_match"] even to fixed-number features.
    %% An explicit target is authoritative, as in the current callflow consumer.
    case kz_json:get_ne_binary_value(<<"target">>, Data) of
        Target when is_binary(Target) -> Target;
        _ ->
            case kz_json:get_value(<<"captures">>, Data) of
                [Ext|_] when is_binary(Ext), Ext =/= <<>>, Ext =/= <<"no_match">> -> Ext;
                _ -> error('invalid_transfer_target')
            end
    end.

-spec pre_originate(gen_statem:event_type(), any(), state()) -> kz_types:handle_fsm_ret(state()).
pre_originate('cast', ?EVENT(UUID, <<"CHANNEL_UNBRIDGE">>, _Evt)
             ,#state{call=Call
                    ,moh=MOH
                    ,transferee=Transferee
                    ,transferor=Transferor
                    ,extension=Extension
                    }=State
             )
  when UUID =:= Transferee;
       UUID =:= Transferor ->
    MOHToPlay = kz_media_util:media_path(MOH, kapps_call:account_id(Call)),
    lager:info("putting transferee ~s on hold with MOH ~s", [Transferee, MOHToPlay]),
    HoldCommand = kapps_call_command:hold_command(MOHToPlay, Transferee),
    kapps_call_command:send_command(HoldCommand, Call),

    lager:info("ok, now we need to originate to the requested number ~s", [Extension]),

    Target = originate_to_extension(Extension, Transferor, Call),
    lager:info("originating to target 'a' ~s", [Target]),
    {'next_state', 'attended_wait', State#state{target_a_leg=Target
                                                       ,target_call=kapps_call:set_call_id(Target, kapps_call:new())}};
pre_originate('cast', ?EVENT(_CallId, <<"CHANNEL_DESTROY">>, _Evt), State) ->
    lager:debug("~s has hungup before we originated, done here", [_CallId]),
    {'stop', 'normal', State};
pre_originate('cast', ?EVENT(_CallId, _EventName, _Evt), State) ->
    case kz_call_event:other_leg_call_id(_Evt) of
        'undefined' ->
            lager:info("unhandled event ~s for ~s", [_EventName, _CallId]),
            ?WSD_NOTE(_CallId, 'right', <<"unhandled ", _EventName/binary>>);
        _OtherLeg ->
            lager:info("unhandled event ~s for ~s to ~s", [_EventName, _CallId, _OtherLeg]),
            ?WSD_EVT(_CallId, _OtherLeg, <<"unhandled ", _EventName/binary>>)
    end,
    {'next_state', 'pre_originate', State};
pre_originate('info', Evt, State) ->
    handle_info(Evt, ?FUNCTION_NAME, State).

-spec attended_wait(gen_statem:event_type(), any(), state()) -> kz_types:handle_fsm_ret(state()).
attended_wait('cast', ?EVENT(Transferor, <<"DTMF">>, Evt), #state{transferor=Transferor}=State) ->
    handle_transferor_dtmf(Evt, 'attended_wait', State);
attended_wait('cast', ?EVENT(Transferee, <<"CHANNEL_DESTROY">>, _Evt)
             ,#state{transferee=Transferee, target_call=TargetCall}=State
             ) ->
    hangup_target(TargetCall),
    lager:info("transferee ~s hungup (~s) before target could be reached"
              ,[Transferee, kz_call_event:hangup_cause(_Evt)]
              ),
    lager:info("cancelling the pending transfer target"),
    ?WSD_NOTE(Transferee, 'right', <<"Transferee down in attended_wait">>),
    {'stop', 'normal', State};
attended_wait('cast', ?EVENT(Transferor, <<"CHANNEL_DESTROY">>, _Evt)
             ,#state{transferor=Transferor
                    ,target=Target
                    ,transferee=Transferee
                    }=State
             ) ->
    lager:info("transferor ~s hungup (~s), connecting transferee ~s and target ~s (or tbd)"
              ,[Transferor, kz_call_event:hangup_cause(_Evt), Transferee, Target]
              ),
    ?WSD_NOTE(Transferor, 'right', <<"Transferor down in attended wait">>),
    case kapps_call:control_queue(State#state.target_call) of
        Q when is_binary(Q), is_binary(Target) -> connect_to(State, 'transferee');
        _ -> 'ok'
    end,
    {'next_state', 'partial_wait', State};
attended_wait('cast', ?EVENT(Transferor, <<"CHANNEL_BRIDGE">>, Evt)
             ,#state{transferor=Transferor
                    ,transferee=Transferee
                    ,target=Target
                    ,target_call=TargetCall
                    }=State
             ) ->
    case kz_call_event:other_leg_call_id(Evt) of
        Target ->
            lager:info("transferor and target ~s are connected, moving to attended_answer", [Target]),
            ?WSD_EVT(Transferor, Target, <<"Bridged to target">>),

            NewCall = kapps_call:exec([{fun kapps_call:set_call_id/2, Target}
                                      ,{fun kapps_call:set_other_leg_call_id/2, Transferor}
                                      ]
                                     ,TargetCall
                                     ),

            {'next_state', 'attended_answer', State#state{target_call=NewCall}};
        Transferee ->
            lager:info("transferor and transferee have reconnected"),
            ?WSD_EVT(Transferor, Transferee, <<"Bridged to transferee">>),
            hangup_target(TargetCall),
            {'stop', 'normal', State}
    end;
attended_wait('cast', ?EVENT(TargetA, <<"CHANNEL_ANSWER">>, _Evt)
             ,#state{target_a_leg=TargetA}=State
             ) ->
    case kz_call_event:other_leg_call_id(_Evt) of
        'undefined' ->
            ?WSD_NOTE(TargetA, 'right', <<"target 'a' answered">>),
            lager:info("target 'a' leg ~s has answered", [TargetA]);
        TargetA ->
            ?WSD_NOTE(TargetA, 'right', <<"target 'a' answered">>),
            lager:info("target 'a' leg ~s has answered", [TargetA]);
        _OtherLeg ->
            ?WSD_EVT(TargetA, _OtherLeg, <<"target 'a' answered">>),
            lager:info("target 'a' leg ~s has answered, attached to ~s", [TargetA, _OtherLeg])
    end,
    {'next_state', 'attended_wait', State};
attended_wait('cast', ?EVENT(Target, <<"CHANNEL_BRIDGE">>, Evt)
             ,#state{target=Target
                    ,transferor=Transferor
                    ,purgatory_ref=Ref
                    }=State
             ) ->
    case kz_call_event:other_leg_call_id(Evt) of
        Transferor ->
            lager:info("recv CHANNEL_BRIDGE on target ~s to transferor ~s, moving to attended_answer"
                      ,[Target, Transferor]
                      ),
            ?WSD_EVT(Target, Transferor, <<"bridged">>),
            maybe_cancel_timer(Ref),
            {'next_state', 'attended_answer', State#state{purgatory_ref='undefined'}};
        _CallId ->
            lager:info("recv CHANNEL_BRIDGE on target ~s to call id ~s", [Target, _CallId]),
            {'next_state', 'attended_wait', State}
    end;
attended_wait('cast', ?EVENT(Target, <<"CHANNEL_DESTROY">>, _Evt)
             ,#state{target=Target}=State
             ) ->
    lager:debug("target ~s hungup before bridging to transferor", [Target]),
    ?WSD_NOTE(Target, 'right', <<"hungup">>),
    Ref = erlang:start_timer(?MILLISECONDS_IN_SECOND, self(), 'purgatory'),
    {'next_state', 'attended_wait', State#state{purgatory_ref=Ref}};
attended_wait('cast', ?EVENT(TargetA, <<"originate_uuid">>, Evt)
             ,#state{target_a_leg=TargetA
                    ,target_call=TargetCall
                    }=State
             ) ->
    Node = kz_json:get_value(<<"Node">>, Evt),
    lager:info("recv control for target 'a' ~s from node ~s", [TargetA, Node]),
    TargetCall1 = kapps_call:from_originate_uuid(Evt, TargetCall),
    ?WSD_NOTE(TargetA, 'right', <<"control for target recv">>),
    {'next_state', 'attended_wait', State#state{target_call=TargetCall1
                                               ,event_node=Node
                                               }};
attended_wait('cast', ?EVENT(Transferor, <<"CHANNEL_BRIDGE">>, Evt)
             ,#state{transferor=Transferor
                    ,transferee=Transferee
                    ,target=Target
                    ,target_call=TargetCall
                    }=State
             ) ->
    case kz_call_event:other_leg_call_id(Evt) of
        Target ->
            ?WSD_EVT(Transferor, Target, <<"bridge">>),
            lager:info("transferor and target are connected, moving to attended_answer"),
            {'next_state', 'attended_answer', State};
        Transferee ->
            ?WSD_EVT(Transferor, Transferee, <<"bridge">>),
            lager:info("transferor and transferee have reconnected"),
            hangup_target(TargetCall),
            {'stop', 'normal', State};
        _CallId ->
            ?WSD_EVT(Transferor, _CallId, <<"unknown bridge">>),
            lager:info("transferor ~s bridged to ~s, moving to attended_answer"
                      ,[Transferor, _CallId]
                      ),
            {'next_state', 'attended_answer', State}
    end;
attended_wait('cast', ?EVENT(TargetA, <<"CHANNEL_CREATE">>, _Evt)
             ,#state{target_a_leg=TargetA
                    ,transferor=Transferor
                    ,ringback=Ringback
                    ,call=Call
                    }=State
             ) ->
    lager:info("transfer target 'a' ~s channel created", [TargetA]),
    ?WSD_NOTE(TargetA, 'right', <<"created">>),
    maybe_start_transferor_ringback(Call, Transferor, Ringback),
    {'next_state', 'attended_wait', State};
attended_wait('cast', ?EVENT(TargetA, <<"LEG_CREATED">>, Evt)
             ,#state{target_a_leg=TargetA
                    ,target_b_leg='undefined'
                    }=State
             ) ->
    TargetB = kz_call_event:other_leg_call_id(Evt),
    lager:debug("target 'b' started: ~s", [TargetB]),
    konami_event_listener:add_call_binding(TargetB, ?TARGET_CALL_EVENTS),

    ?WSD_EVT(TargetA, TargetB, <<"target b leg created">>),

    {'next_state', 'attended_wait', State#state{target_b_leg=TargetB}};
attended_wait('cast', ?EVENT(TargetA, <<"originate_resp">>, _Evt)
             ,#state{target_a_leg=TargetA}=State) ->
    lager:info("originate has responded for target ~s", [TargetA]),
    ?WSD_NOTE(TargetA, 'right', <<"originated">>),
    {'next_state', 'attended_wait', State};
attended_wait('cast', ?EVENT(TargetA, <<"CHANNEL_DESTROY">>, _Evt)
             ,#state{target_a_leg=TargetA
                    ,target='undefined'
                    ,purgatory_ref='undefined'
                    }=State
             ) ->
    Ref = erlang:start_timer(?MILLISECONDS_IN_SECOND, self(), 'purgatory'),
    lager:debug("target 'a' ~s has gone done (~s), going to purgatory in ~p"
               ,[TargetA, kz_call_event:hangup_cause(_Evt), Ref]
               ),
    {'next_state', 'attended_wait', State#state{purgatory_ref=Ref}};
attended_wait('cast', ?EVENT(TargetB, <<"CHANNEL_DESTROY">>, _Evt)
             ,#state{target_b_leg=TargetB}=State
             ) ->
    lager:debug("target 'b' ~s has gone done: ~s"
               ,[TargetB, kz_call_event:hangup_cause(_Evt)]
               ),
    {'next_state', 'attended_wait', State};
attended_wait('cast', ?EVENT(TargetA, <<"CHANNEL_REPLACED">>, Evt)
             ,#state{target_a_leg=TargetA
                    ,target='undefined'
                    }=State
             ) ->
    {'next_state', 'attended_wait', handle_real_target(State, kz_call_event:replaced_by(Evt))};
attended_wait('cast', ?EVENT(TargetA, <<"CHANNEL_REPLACED">>, Evt)
             ,#state{target_a_leg=TargetA
                    ,target=Target
                    }=State
             ) ->
    case kz_call_event:replaced_by(Evt) of
        Target ->
            lager:debug("target 'a' ~s replaced by known target ~s", [TargetA, Target]),
            {'next_state', 'attended_wait', State};
        ReplacementId ->
            {'next_state', 'attended_wait', handle_real_target(State, ReplacementId)}
    end;
attended_wait('cast', ?EVENT(TargetB, <<"CHANNEL_ANSWER">>, _Evt)
             ,#state{target_b_leg=TargetB
                    ,target_a_leg=TargetA
                    ,target_legs=[]
                    }=State
             ) ->
    lager:debug("target 'b' ~s answered with no target legs, connecting to transferor", [TargetB]),
    ?WSD_NOTE(TargetB, 'right', <<"answered with no target legs">>),
    {'next_state', 'attended_wait', handle_real_target(State, TargetA)};
attended_wait('cast', ?EVENT(TargetB, <<"CHANNEL_ANSWER">>, _Evt)
             ,#state{target_b_leg=TargetB}=State
             ) ->
    lager:debug("target 'b' ~s answered: ~s", [TargetB, kz_json:encode(_Evt)]),
    ?WSD_NOTE(TargetB, 'right', <<"answered">>),
    {'next_state', 'attended_wait', State};
attended_wait('cast', ?EVENT(TargetB, <<"LEG_CREATED">>, Evt)
             ,#state{target_b_leg=TargetB
                    ,target_legs=TargetLegs
                    }=State
             ) ->
    OtherLeg = kz_call_event:other_leg_call_id(Evt),
    lager:debug("target 'b' ~s has leg ~s starting"
               ,[TargetB, OtherLeg]
               ),
    ?WSD_EVT(TargetB, OtherLeg, <<"created">>),
    {'next_state', 'attended_wait', State#state{target_legs=[OtherLeg | TargetLegs]}};
attended_wait('cast', ?EVENT(TargetB, <<"LEG_DESTROYED">>, Evt)
             ,#state{target_b_leg=TargetB
                    ,target_legs=TargetLegs
                    }=State
             ) ->
    OtherLeg = kz_call_event:other_leg_call_id(Evt),
    lager:debug("target 'b' ~s has leg ~s ending"
               ,[TargetB, OtherLeg]
               ),
    ?WSD_EVT(TargetB, OtherLeg, <<"created">>),
    {'next_state', 'attended_wait', State#state{target_legs=props:delete(OtherLeg, TargetLegs)}};
attended_wait('cast', ?EVENT(TargetB, <<"CHANNEL_BRIDGE">>, Evt)
             ,#state{target_b_leg=TargetB
                    ,target=Target
                    }=State
             ) ->
    case kz_call_event:other_leg_call_id(Evt) of
        Target ->
            lager:debug("target 'b' ~s bridged to target ~s", [TargetB, Target]),
            ?WSD_EVT(TargetB, Target, <<"bridged to target">>),
            {'next_state', 'attended_wait', State};
        OtherLeg ->
            lager:debug("target 'b' ~s bridged to other leg ~s", [TargetB, OtherLeg]),
            ?WSD_EVT(TargetB, OtherLeg, <<"bridged to target">>),
            {'next_state', 'attended_wait', handle_real_target(State, OtherLeg)}
    end;
attended_wait('cast', ?EVENT(_CallId, <<"LEG_CREATED">>, _Evt), State) ->
    lager:debug("ignoring leg_created for ~s and ~s"
               ,[_CallId, kz_call_event:other_leg_call_id(_Evt)]
               ),
    {'next_state', 'attended_wait', State};
attended_wait('cast', ?EVENT(TargetA, _EventName, _Evt)
             ,#state{target_a_leg=TargetA}=State
             ) ->
    lager:debug("ignoring event for target 'a' ~s: ~s", [TargetA, _EventName]),
    {'next_state', 'attended_wait', State};
attended_wait('cast', ?EVENT(_CallId, _EventName, _Evt), State) ->
    case kz_call_event:other_leg_call_id(_Evt) of
        'undefined' ->
            lager:info("unhandled event ~s for ~s", [_EventName, _CallId]),
            ?WSD_NOTE(_CallId, 'right', <<"unhandled ", _EventName/binary>>);
        _OtherLeg ->
            lager:info("unhandled event ~s for ~s to ~s", [_EventName, _CallId, _OtherLeg]),
            ?WSD_EVT(_CallId, _OtherLeg, <<"unhandled ", _EventName/binary>>)
    end,
    {'next_state', 'attended_wait', State};
attended_wait('cast', Msg, State) ->
    lager:info("attended_wait: unhandled msg ~p", [Msg]),
    {'next_state', 'attended_wait', State};
attended_wait('info', Evt, State) ->
    handle_info(Evt, ?FUNCTION_NAME, State).

-spec partial_wait(gen_statem:event_type(), any(), state()) -> kz_types:handle_fsm_ret(state()).
partial_wait('cast', ?EVENT(Transferee, <<"CHANNEL_BRIDGE">>, Evt)
            ,#state{transferee=Transferee
                   ,target=Target
                   }=State
            ) ->
    case kz_call_event:other_leg_call_id(Evt) of
        Target ->
            lager:debug("transfreee has bridged to target ~s", [Target]),
            {'next_state', 'finished', State};
        _OID ->
            lager:debug("transferee has bridged to unknown ~s", [_OID]),
            {'stop', 'normal', State}
    end;
partial_wait('cast', ?EVENT(Transferee, <<"CHANNEL_DESTROY">>, _Evt)
            ,#state{transferee=Transferee
                   ,target_call=TargetCall
                   }=State
            ) ->
    lager:info("transferee ~s hungup (~s) while target was being rung"
              ,[Transferee, kz_call_event:hangup_cause(_Evt)]
              ),
    hangup_target(TargetCall),
    {'stop', 'normal', State};
partial_wait('cast', ?EVENT(Transferor, <<"CHANNEL_DESTROY">>, _Evt)
            ,#state{transferor=Transferor}=State
            ) ->
    lager:info("transferor ~s hungup(~s), still waiting on target and transferee"
              ,[Transferor, kz_call_event:hangup_cause(_Evt)]
              ),
    {'next_state', 'partial_wait', State};
partial_wait('cast', ?EVENT(TargetA, <<"CHANNEL_DESTROY">>, _Evt)
            ,#state{target_a_leg=TargetA
                   ,target='undefined'
                   ,purgatory_ref='undefined'
                   }=State
            ) ->
    Ref = erlang:start_timer(?MILLISECONDS_IN_SECOND, self(), 'purgatory'),
    lager:debug("target 'a' ~s has gone done (~s), going to purgatory in ~p"
               ,[TargetA, kz_call_event:hangup_cause(_Evt), Ref]
               ),
    {'next_state', 'partial_wait', State#state{purgatory_ref=Ref}};
partial_wait('cast', ?EVENT(Target, <<"CHANNEL_DESTROY">>, _Evt)
            ,#state{target=Target
                   ,purgatory_ref='undefined'
                   }=State
            ) ->
    Ref = erlang:start_timer(?MILLISECONDS_IN_SECOND, self(), 'purgatory'),
    {'next_state', 'partial_wait', State#state{purgatory_ref=Ref}};
partial_wait('cast', ?EVENT(Target, <<"CHANNEL_ANSWER">>, _Evt)
            ,#state{target=Target}=State
            ) ->
    lager:info("target ~s has answered (with ~s)"
              ,[Target, kz_call_event:other_leg_call_id(_Evt)]
              ),
    {'next_state', 'partial_wait', State};
partial_wait('cast', ?EVENT(Target, <<"originate_uuid">>, Evt)
            ,#state{target=Target
                   ,target_call=TargetCall
                   }=State
            ) ->
    lager:info("recv control for target ~s", [Target]),
    ?WSD_NOTE(Target, 'right', <<"control for target recv">>),
    {'next_state', 'partial_wait', State#state{target_call=kapps_call:from_originate_uuid(Evt, TargetCall)}};

partial_wait('cast', ?EVENT(TargetB, <<"CHANNEL_ANSWER">>, _Evt)
            ,#state{target_b_leg=TargetB
                   ,target_a_leg=TargetA
                   ,target_legs=[]
                   }=State
            ) ->
    lager:debug("target 'b' ~s answered with no target legs, connecting to transferor", [TargetB]),
    ?WSD_NOTE(TargetB, 'right', <<"answered with no target legs">>),
    {'next_state', 'partial_wait', handle_real_target(State, TargetA, 'transferee')};
partial_wait('cast', ?EVENT(TargetB, <<"CHANNEL_ANSWER">>, _Evt)
            ,#state{target_b_leg=TargetB}=State
            ) ->
    lager:debug("target 'b' ~s answered: ~s", [TargetB, kz_json:encode(_Evt)]),
    ?WSD_NOTE(TargetB, 'right', <<"answered">>),
    {'next_state', 'partial_wait', State};

partial_wait('cast', ?EVENT(TargetB, <<"CHANNEL_BRIDGE">>, Evt)
            ,#state{target_b_leg=TargetB
                   ,target=Target
                   }=State
            ) ->
    case kz_call_event:other_leg_call_id(Evt) of
        Target ->
            lager:debug("target 'b' ~s bridged to target ~s", [TargetB, Target]),
            ?WSD_EVT(TargetB, Target, <<"bridged to target">>),
            {'next_state', 'partial_wait', State};
        OtherLeg ->
            lager:debug("target 'b' ~s bridged to other leg ~s", [TargetB, Target]),
            ?WSD_EVT(TargetB, OtherLeg, <<"bridged to target">>),
            {'next_state', 'partial_wait', handle_real_target(State, OtherLeg, 'transferee')}
    end;
partial_wait('cast', ?EVENT(TargetA, <<"CHANNEL_REPLACED">>, Evt)
            ,#state{target_a_leg=TargetA
                   ,target='undefined'
                   }=State
            ) ->
    {'next_state', 'partial_wait', handle_real_target(State, kz_call_event:replaced_by(Evt), 'transferee')};
partial_wait('cast', ?EVENT(TargetA, <<"CHANNEL_REPLACED">>, Evt)
            ,#state{target_a_leg=TargetA
                   ,target=Target
                   }=State
            ) ->
    case kz_call_event:replaced_by(Evt) of
        Target ->
            lager:debug("target 'a' ~s replaced by known target ~s", [TargetA, Target]),
            {'next_state', 'partial_wait', State};
        ReplacementId ->
            {'next_state', 'partial_wait', handle_real_target(State, ReplacementId, 'transferee')}
    end;
partial_wait('cast', ?EVENT(TargetA, <<"CHANNEL_DESTROY">>, _Evt)
            ,#state{target_a_leg=TargetA}=State
            ) ->
    lager:debug("target 'a' ~s hungup", [TargetA]),
    ?WSD_NOTE(TargetA, 'right', <<"hungup">>),
    {'next_state', 'partial_wait', State};
partial_wait('cast', ?EVENT(TargetB, <<"CHANNEL_DESTROY">>, _Evt)
            ,#state{target_b_leg=TargetB}=State
            ) ->
    lager:debug("target 'b' ~s hungup", [TargetB]),
    ?WSD_NOTE(TargetB, 'right', <<"hungup">>),
    {'next_state', 'partial_wait', State};
partial_wait('cast', ?EVENT(TargetA, _EventName, _Evt)
            ,#state{target_a_leg=TargetA}=State
            ) ->
    lager:debug("ignoring target 'a' ~s: ~s", [TargetA, _EventName]),
    {'next_state', 'partial_wait', State};
partial_wait('cast', ?EVENT(TargetB, _EventName, _Evt)
            ,#state{target_b_leg=TargetB}=State
            ) ->
    lager:debug("ignoring target 'b' ~s: ~s", [TargetB, _EventName]),
    {'next_state', 'partial_wait', State};
partial_wait('cast', ?EVENT(_CallId, _EventName, _Evt), State) ->
    case kz_call_event:other_leg_call_id(_Evt) of
        'undefined' ->
            lager:info("unhandled event ~s for ~s", [_EventName, _CallId]),
            ?WSD_NOTE(_CallId, 'right', <<"unhandled ", _EventName/binary>>);
        _OtherLeg ->
            lager:info("unhandled event ~s for ~s to ~s", [_EventName, _CallId, _OtherLeg]),
            ?WSD_EVT(_CallId, _OtherLeg, <<"unhandled ", _EventName/binary>>)
    end,
    {'next_state', 'partial_wait', State};
partial_wait('cast', Msg, State) ->
    lager:info("partial_wait: unhandled msg ~p", [Msg]),
    {'next_state', 'partial_wait', State};
partial_wait('info', Evt, State) ->
    handle_info(Evt, ?FUNCTION_NAME, State).

-spec attended_answer(gen_statem:event_type(), any(), state()) -> kz_types:handle_fsm_ret(state()).
attended_answer('cast', ?EVENT(Transferor, <<"DTMF">>, Evt), #state{transferor=Transferor}=State) ->
    handle_transferor_dtmf(Evt, 'attended_answer', State);
attended_answer('cast', ?EVENT(Transferor, <<"CHANNEL_BRIDGE">>, Evt)
               ,#state{transferor=Transferor
                      ,transferee=Transferee
                      ,target=Target
                      ,target_call=TargetCall
                      }=State
               ) ->
    case kz_call_event:other_leg_call_id(Evt) of
        Target ->
            lager:info("transferor and target ~s are connected", [Target]),
            ?WSD_EVT(Transferor, Target, <<"transferor bridged to target">>),
            {'next_state', 'attended_answer', State};
        Transferee ->
            ?WSD_EVT(Transferor, Target, <<"transferor bridged to transferee">>),
            lager:info("transferor and transferee have reconnected"),
            hangup_target(TargetCall),
            {'stop', 'normal', State};
        _CallId ->
            lager:info("transferor ~s bridged to unknown ~s", [Transferor, _CallId]),
            {'next_state', 'attended_answer', State}
    end;
attended_answer('cast', ?EVENT(Target, <<"originate_uuid">>, Evt)
               ,#state{target=Target
                      ,target_call=TargetCall
                      }=State
               ) ->
    lager:info("recv control for target ~s", [Target]),
    ?WSD_NOTE(Target, 'right', <<"control for target recv">>),
    TargetCall1 = kapps_call:from_originate_uuid(Evt, TargetCall),
    {'next_state', 'attended_answer', State#state{target_call=TargetCall1}};
attended_answer('cast', ?EVENT(Target, <<"CHANNEL_BRIDGE">>, Evt)
               ,#state{transferor=Transferor
                      ,target=Target
                      }=State
               ) ->
    case kz_call_event:other_leg_call_id(Evt) of
        Transferor ->
            lager:info("transferor and target are connected"),
            ?WSD_EVT(Target, Transferor, <<"bridged">>),
            {'next_state', 'attended_answer', State};
        _CallId ->
            lager:info("target ~s bridged to ~s", [Target, _CallId]),
            ?WSD_EVT(Target, _CallId, <<"target bridged to unknown">>),
            {'next_state', 'attended_answer', State}
    end;
attended_answer('cast', ?EVENT(Transferee, <<"CHANNEL_DESTROY">>, _Evt)
               ,#state{transferee=Transferee}=State
               ) ->
    lager:info("transferee ~s hungup(~s) while transferor and target were talking"
              ,[Transferee, kz_call_event:hangup_cause(_Evt)]
              ),
    lager:info("transferor and target are on their own"),
    ?WSD_NOTE(Transferee, 'right', <<"channel done">>),
    {'next_state', 'finished', State};
attended_answer('cast', ?EVENT(Transferor, <<"CHANNEL_DESTROY">>, _Evt)
               ,#state{transferor=Transferor
                      ,transferee=Transferee
                      ,target=Target
                      ,call=OriginalCall
                      ,target_call=TargetCall
                      }=State
               ) ->
    lager:info("transferor ~s hungup(~s), connecting transferee ~s and target ~s"
              ,[Transferor, kz_call_event:hangup_cause(_Evt), Transferee, Target]
              ),
    ?WSD_NOTE(Transferor, 'right', <<"channel done">>),
    {Leg, Call} = how_to_transfer(OriginalCall, TargetCall, Transferor, Target, Transferee),
    connect_transferee_to_target(Leg, Call),
    {'next_state', 'finished', State};
attended_answer('cast', ?EVENT(Target, <<"CHANNEL_DESTROY">>, _Evt)
               ,#state{target=Target
                      ,transferor=Transferor
                      ,transferee=Transferee
                      ,call=Call
                      }=State
               ) ->
    lager:info("target ~s hungup(~s), reconnecting transferor ~s to transferee ~s"
              ,[Target, kz_call_event:hangup_cause(_Evt), Transferor, Transferee]
              ),
    ?WSD_NOTE(Target, 'right', <<"target done">>),

    connect_to_transferee(Call),
    {'next_state', 'finished', State};
attended_answer('cast', ?EVENT(TargetA, <<"CHANNEL_DESTROY">>, _Evt)
               ,#state{target_a_leg=TargetA}=State
               ) ->
    lager:debug("target 'a' ~s destroyed(~s)", [TargetA, kz_call_event:hangup_cause(_Evt)]),
    ?WSD_NOTE(TargetA, 'right', <<"destroyed">>),
    {'next_state', 'attended_answer', State};
attended_answer('cast', ?EVENT(TargetB, <<"CHANNEL_DESTROY">>, _Evt)
               ,#state{target_b_leg=TargetB}=State
               ) ->
    lager:debug("target 'b' ~s destroyed: ~s", [TargetB, kz_call_event:hangup_cause(_Evt)]),
    ?WSD_NOTE(TargetB, 'right', <<"destroyed">>),
    {'next_state', 'attended_answer', State};
attended_answer('cast', ?EVENT(_CallId, _EventName, _Evt), State) ->
    case kz_call_event:other_leg_call_id(_Evt) of
        'undefined' ->
            lager:info("unhandled event ~s for ~s", [_EventName, _CallId]),
            ?WSD_NOTE(_CallId, 'right', <<"unhandled ", _EventName/binary>>);
        _OtherLeg ->
            lager:info("unhandled event ~s for ~s to ~s", [_EventName, _CallId, _OtherLeg]),
            ?WSD_EVT(_CallId, _OtherLeg, <<"unhandled ", _EventName/binary>>)
    end,
    {'next_state', 'attended_answer', State};
attended_answer('cast', Msg, State) ->
    lager:info("attended_answer: unhandled msg ~p", [Msg]),
    {'next_state', 'attended_answer', State};
attended_answer('info', Evt, State) ->
    handle_info(Evt, ?FUNCTION_NAME, State).

-spec finished(gen_statem:event_type(), any(), state()) -> kz_types:handle_fsm_ret(state()).
finished('cast', ?EVENT(Transferor, <<"CHANNEL_BRIDGE">>, Evt)
        ,#state{transferee=Transferee
               ,target=Target
               ,transferor=Transferor
               }=State
        ) ->
    case kz_call_event:other_leg_call_id(Evt) of
        Target ->
            ?WSD_EVT(Target, Transferor, <<"bridged">>),
            lager:debug("transferor and target are bridged"),
            {'stop', 'normal', State};
        Transferee ->
            ?WSD_EVT(Transferor, Transferee, <<"bridged">>),
            lager:debug("transferor and transferee bridged"),
            {'stop', 'normal', State};
        _CallId ->
            ?WSD_EVT(_CallId, Transferor, <<"bridged">>),
            lager:debug("transferor bridged to unknown callid ~s", [_CallId]),
            {'next_state', 'finished', State, [{'state_timeout', 5 * ?MILLISECONDS_IN_SECOND, 'timeout'}]}
    end;
finished('cast', ?EVENT(Transferee, <<"CHANNEL_BRIDGE">>, Evt)
        ,#state{transferee=Transferee
               ,target=Target
               ,transferor=Transferor
               }=State
        ) ->
    case kz_call_event:other_leg_call_id(Evt) of
        Target ->
            ?WSD_EVT(Target, Transferee, <<"bridged">>),
            lager:debug("transferee and target are bridged"),
            {'stop', 'normal', State};
        Transferor ->
            ?WSD_EVT(Transferor, Transferee, <<"bridged">>),
            lager:debug("transferor and transferee bridged"),
            {'stop', 'normal', State};
        _CallId ->
            ?WSD_EVT(_CallId, Transferee, <<"bridged">>),
            lager:debug("transferee bridged to unknown callid ~s", [_CallId]),
            {'next_state', 'finished', State, [{'state_timeout', 5 * ?MILLISECONDS_IN_SECOND, 'timeout'}]}
    end;
finished('cast', ?EVENT(Target, <<"CHANNEL_BRIDGE">>, Evt)
        ,#state{target=Target
               ,transferee=Transferee
               }=State
        ) ->
    case kz_call_event:other_leg_call_id(Evt) of
        Transferee ->
            ?WSD_EVT(Target, Transferee, <<"bridged">>),
            lager:debug("target ~s bridged to transferee ~s", [Target, Transferee]),
            {'stop', 'normal', State};
        _CallId ->
            ?WSD_EVT(Target, _CallId, <<"bridged">>),
            lager:debug("target ~s bridged to ~s", [Target, _CallId]),
            {'next_state', 'finished', State, [{'state_timeout', 5 * ?MILLISECONDS_IN_SECOND, 'timeout'}]}
    end;
finished('cast', ?EVENT(Target, <<"CHANNEL_DESTROY">>, _Evt)
        ,#state{target=Target}=State
        ) ->
    ?WSD_NOTE(Target, 'right', <<"target hungup">>),
    lager:info("target ~s has hungup: ~s", [Target, kz_call_event:hangup_cause(_Evt)]),
    {'stop', 'normal', State};
finished('cast', ?EVENT(Transferor, <<"CHANNEL_DESTROY">>, _Evt)
        ,#state{transferor=Transferor}=State
        ) ->
    ?WSD_NOTE(Transferor, 'right', <<"transferor hungup">>),
    lager:info("transferor ~s has hungup: ~s", [Transferor, kz_call_event:hangup_cause(_Evt)]),
    {'next_state', 'finished', State, [{'state_timeout', 5 * ?MILLISECONDS_IN_SECOND, 'timeout'}]};
finished('cast', ?EVENT(Transferee, <<"CHANNEL_DESTROY">>, _Evt)
        ,#state{transferee=Transferee
               ,target_call=TargetCall
               }=State
        ) ->
    lager:info("transferee ~s has hungup: ~s", [Transferee, kz_call_event:hangup_cause(_Evt)]),
    ?WSD_NOTE(Transferee, 'right', <<"transferee hungup">>),
    hangup_target(TargetCall),
    {'stop', 'normal', State};
finished('cast', ?EVENT(_CallId, _EventName, _Evt)
        ,State
        ) ->
    case kz_call_event:other_leg_call_id(_Evt) of
        'undefined' ->
            lager:info("unhandled event ~s for ~s", [_EventName, _CallId]),
            ?WSD_NOTE(_CallId, 'right', <<"unhandled ", _EventName/binary>>);
        _OtherLeg ->
            lager:info("unhandled event ~s for ~s to ~s", [_EventName, _CallId, _OtherLeg]),
            ?WSD_NOTE(_CallId, 'right', <<"unhandled ", _EventName/binary>>)
    end,
    {'next_state', 'finished', State};
finished('state_timeout', 'timeout', State) ->
    lager:info("haven't received anything in a while, going down"),
    {'stop', 'normal', State};
finished('cast', _Msg, State) ->
    lager:info("unhandled message ~p", [_Msg]),
    {'next_state', 'finished', State, [{'state_timeout', 5 * ?MILLISECONDS_IN_SECOND, 'timeout'}]};
finished('info', Evt, State) ->
    handle_info(Evt, ?FUNCTION_NAME, State).

-spec takeback(gen_statem:event_type(), any(), state()) -> kz_types:handle_fsm_ret(state()).
takeback('cast', ?EVENT(Transferor, <<"CHANNEL_UNBRIDGE">>, _Evt)
        ,#state{transferor=Transferor
               ,call=_Call
               }=State) ->
    lager:debug("transferor ~s unbridged: ~p", [_Evt]),
    lager:debug("now connect to the transferee"),

    State1 = takeback_reconnect(State),
    {'next_state', 'takeback', State1};
takeback('cast', ?EVENT(Transferor, <<"CHANNEL_BRIDGE">>, Evt)
        ,#state{transferor=Transferor
               ,target=Target
               ,target_call=TargetCall
               }=State
        ) ->
    _OtherLeg = kz_call_event:other_leg_call_id(Evt),
    lager:debug("transferor ~s bridged to ~s, tearing down target ~s"
               ,[Transferor
                ,_OtherLeg
                ,Target
                ]),
    ?WSD_EVT(Transferor, _OtherLeg, <<"bridged">>),
    hangup_target(TargetCall),
    {'stop', 'normal', State};
takeback('cast', ?EVENT(Transferee, <<"CHANNEL_BRIDGE">>, Evt)
        ,#state{transferee=Transferee
               ,target=Target
               ,target_call=TargetCall
               }=State
        ) ->
    _OtherLeg = kz_call_event:other_leg_call_id(Evt),
    lager:debug("transferee ~s bridged to ~s, tearing down target ~s"
               ,[Transferee
                ,_OtherLeg
                ,Target
                ]),
    ?WSD_EVT(Transferee, _OtherLeg, <<"bridged">>),
    hangup_target(TargetCall),
    {'stop', 'normal', State};
takeback('cast', ?EVENT(Target, <<"CHANNEL_BRIDGE">>, Evt)
        ,#state{target=Target
               ,target_call=TargetCall
               ,transferor=Transferor
               }=State
        ) ->
    case kz_call_event:other_leg_call_id(Evt) of
        Transferor ->
            lager:debug("target ~s is bridged to transferor ~s while in takeback"
                       ,[Target, Transferor]
                       ),
            ?WSD_EVT(Target, Transferor, <<"bridged, need takeback again">>),
            hangup_target(TargetCall);
        _CallId ->
            ?WSD_EVT(Target, _CallId, <<"bridged">>),
            lager:debug("ignoring bridge from target ~s to ~s", [Target, _CallId])
    end,
    {'next_state', 'takeback', State};
takeback('cast', ?EVENT(Target, <<"CHANNEL_DESTROY">>, _Evt)
        ,#state{target=Target
               ,call=_Call
               }=State
        ) ->
    lager:debug("target ~s has ended: ~s", [Target, kz_call_event:hangup_cause(_Evt)]),
    ?WSD_NOTE(Target, 'right', <<"hungup">>),
    State1 = takeback_reconnect(State),
    {'next_state', 'takeback', State1, [{'state_timeout', 5 * ?MILLISECONDS_IN_SECOND, 'timeout'}]};
takeback('cast', ?EVENT(TargetA, <<"CHANNEL_DESTROY">>, _Evt)
        ,#state{target_a_leg=TargetA
               ,call=_Call
               }=State
        ) ->
    lager:debug("target 'a' ~s has ended: ~s", [TargetA, kz_call_event:hangup_cause(_Evt)]),
    ?WSD_NOTE(TargetA, 'right', <<"hungup">>),
    State1 = takeback_reconnect(State),
    {'next_state', 'takeback', State1, [{'state_timeout', 5 * ?MILLISECONDS_IN_SECOND, 'timeout'}]};
takeback('cast', ?EVENT(TargetB, <<"CHANNEL_DESTROY">>, _Evt)
        ,#state{target_b_leg=TargetB}=State
        ) ->
    lager:debug("target 'a' ~s has ended: ~s", [TargetB, kz_call_event:hangup_cause(_Evt)]),
    ?WSD_NOTE(TargetB, 'right', <<"hungup">>),
    {'next_state', 'takeback', State};
takeback('cast', ?EVENT(Transferor, <<"CHANNEL_DESTROY">>, _Evt)
        ,#state{transferor=Transferor}=State
        ) ->
    ?WSD_NOTE(Transferor, 'right', <<"hungup">>),
    lager:debug("transferor ~s has ended: ~s", [Transferor, kz_call_event:hangup_cause(_Evt)]),
    {'stop', 'normal', State};
takeback('cast', ?EVENT(Transferee, <<"CHANNEL_DESTROY">>, _Evt)
        ,#state{transferee=Transferee}=State
        ) ->
    ?WSD_NOTE(Transferee, 'right', <<"hungup">>),
    lager:debug("transferee ~s has ended: ~s", [Transferee, kz_call_event:hangup_cause(_Evt)]),
    {'stop', 'normal', State};
takeback('cast', ?EVENT(TargetA, _EventName, _Evt)
        ,#state{target_a_leg=TargetA}=State
        ) ->
    lager:debug("ignoring target 'a' ~s: ~s", [TargetA, _EventName]),
    {'next_state', 'takeback', State};
takeback('cast', ?EVENT(_CallId, _EventName, _Evt), State) ->
    case kz_call_event:other_leg_call_id(_Evt) of
        'undefined' ->
            lager:info("unhandled event ~s for ~s", [_EventName, _CallId]),
            ?WSD_NOTE(_CallId, 'right', <<"unhandled ", _EventName/binary>>);
        _OtherLeg ->
            lager:info("unhandled event ~s for ~s to ~s", [_EventName, _CallId, _OtherLeg]),
            ?WSD_EVT(_CallId, _OtherLeg, <<"unhandled ", _EventName/binary>>)
    end,
    {'next_state', 'takeback', State};
takeback('state_timeout', 'timeout', State) ->
    lager:debug("we haven't heard from anyone during takeback, trying to connect again"),
    State1 = takeback_reconnect(State#state{takeback_connect_sent='false'}),
    {'next_state', 'takeback', State1, [{'state_timeout', 2600, 'timeout'}]};
takeback('cast', _Msg, State) ->
    lager:debug("unhandled message ~p", [_Msg]),
    {'next_state', 'takeback', State};
takeback('info', Evt, State) ->
    handle_info(Evt, ?FUNCTION_NAME, State).

-spec handle_info(any(), atom(), state()) -> kz_types:handle_fsm_ret(state()).
handle_info({'amqp_msg', JObj}, StateName, State) ->
    case kz_api:event_name(JObj) of
        <<"originate_", _/binary>> -> handle_originate(JObj, StateName, State);
        _ -> handle_call_message(JObj, StateName, State)
    end;
handle_info({'timeout', Ref, 'purgatory'}
           ,'attended_wait'
           ,#state{purgatory_ref=Ref
                  ,target=Target
                  ,call=Call
                  }=State
           ) ->
    lager:info("target ~s didn't answer, reconnecting transferor and transferee", [Target]),
    ?WSD_NOTE(Target, 'right', <<"hungup">>),
    connect_to_transferee(Call),
    {'next_state', 'finished', State};
handle_info({'timeout', Ref, 'purgatory'}
           ,'partial_wait'
           ,#state{purgatory_ref=Ref
                  ,target=Target
                  ,transferee=_Transferee
                  ,call=Call
                  }=State
           ) ->
    lager:info("target ~s hungup, sorry transferee ~s"
              ,[Target, _Transferee]
              ),
    kapps_call_command:hangup(Call),
    {'stop', 'normal', State};
handle_info(_Info, StateName, State) ->
    lager:info("unhandled msg in ~s: ~p", [StateName, _Info]),
    {'next_state', StateName, State}.

handle_call_message(JObj, StateName, #state{event_node='undefined'}=State) ->
    send_event(JObj),
    {'next_state', StateName, State};
handle_call_message(JObj, StateName, #state{event_node=EventNode
                                                 ,target_a_leg=TargetA
                                                 ,target_b_leg=TargetB
                                                 ,target=Target
                                                 }=State) ->
    case {kz_call_event:call_id(JObj)
         ,kz_api:node(JObj)
         }
    of
        {_CallId, 'undefined'} -> send_event(JObj);
        {_CallId, EventNode} -> send_event(JObj);
        {Target, OtherNode} -> suppress_event(JObj, EventNode, OtherNode);
        {TargetA, OtherNode} -> suppress_event(JObj, EventNode, OtherNode);
        {TargetB, OtherNode} -> suppress_event(JObj, EventNode, OtherNode);
        {_CallId, _Node} -> send_event(JObj)
    end,
    {'next_state', StateName, State}.

-spec send_event(kz_json:object()) -> 'ok'.
send_event(JObj) ->
    gen_statem:cast(self()
                   ,?EVENT(kz_json:get_first_defined([<<"Call-ID">>
                                                     ,<<"Outbound-Call-ID">>
                                                     ], JObj)
                          ,kz_json:get_value(<<"Event-Name">>, JObj)
                          ,JObj
                          )
                   ).

-spec terminate(any(), atom(), state()) -> 'ok'.
terminate(_Reason, _StateName, #state{target_a_leg=TargetA
                                     ,target_b_leg=TargetB
                                     ,transferor=Transferor
                                     ,transferee=Transferee
                                     ,target=Target
                                     }) ->
    konami_event_listener:rm_call_binding(Transferor, ?TRANSFEROR_CALL_EVENTS),
    konami_event_listener:rm_call_binding(Transferee, ?TRANSFEREE_CALL_EVENTS),
    konami_event_listener:rm_call_binding(Target, ?TARGET_CALL_EVENTS),
    konami_event_listener:rm_call_binding(TargetA, ?TARGET_CALL_EVENTS),
    konami_event_listener:rm_call_binding(TargetB, ?TARGET_CALL_EVENTS),
    ?WSD_NOTE(Transferor, 'right', <<"eot while in ", (kz_term:to_binary(_StateName))/binary>>),
    ?WSD_STOP(),
    lager:info("statem terminating while in ~s: ~p", [_StateName, _Reason]).

-spec code_change(any(), atom(), state(), any()) -> {ok, atom(), state()}.
code_change(_OldVsn, StateName, State, _Extra) ->
    {'ok', StateName, State}.

-spec init(any()) -> {'ok', 'attended_wait', state()}.
init(_) -> {'ok', 'attended_wait', #state{}}.

-spec callback_mode() -> 'state_functions'.
callback_mode() ->
    'state_functions'.

-spec add_transferor_bindings(kz_term:ne_binary()) -> 'ok'.
add_transferor_bindings(CallId) ->
    konami_event_listener:add_call_binding(CallId, ?TRANSFEROR_CALL_EVENTS).

-spec add_transferee_bindings(kz_term:ne_binary()) -> 'ok'.
add_transferee_bindings(CallId) ->
    konami_event_listener:add_call_binding(CallId, ?TRANSFEREE_CALL_EVENTS).

-spec originate_to_extension(kz_term:ne_binary(), kz_term:ne_binary(), kapps_call:call()) -> kz_term:ne_binary().
originate_to_extension(Extension, TransferorLeg, Call) ->
    CallerIdNumber = caller_id_number(Call, TransferorLeg),

    CCVs = kz_json:from_list(
             [{<<"Account-ID">>, kapps_call:account_id(Call)}
             ,{<<"Authorizing-Type">>, kapps_call:authorizing_type(Call)}
             ,{<<"Authorizing-ID">>, kapps_call:authorizing_id(Call)}
             ,{<<"Channel-Authorized">>, 'true'}
             ,{<<"From-URI">>, <<CallerIdNumber/binary, "@", (kapps_call:account_realm(Call))/binary>>}
             ,{<<"Metaflow-App">>, ?APP_NAME}
             ,{<<"Ignore-Early-Media">>, 'true'}
             ]),

    TargetCallId = create_call_id(),

    Endpoint = kz_json:from_list(
                 [{<<"Invite-Format">>, <<"loopback">>}
                 ,{<<"Route">>,  Extension}
                 ,{<<"To-DID">>, Extension}
                 ,{<<"To-Realm">>, kapps_call:account_realm(Call)}
                 ,{<<"Custom-Channel-Vars">>, CCVs}
                 ,{<<"Outbound-Call-ID">>, TargetCallId}
                 ,{<<"Outbound-Caller-ID-Name">>, caller_id_name(Call, TransferorLeg)}
                 ,{<<"Outbound-Caller-ID-Number">>, caller_id_number(Call, TransferorLeg)}
                 ,{<<"Caller-ID-Name">>, caller_id_name(Call, TransferorLeg)}
                 ,{<<"Caller-ID-Number">>, CallerIdNumber}
                 ,{<<"Ignore-Early-Media">>, 'true'}
                 ]),

    Request = props:filter_undefined(
                [{<<"Endpoints">>, [Endpoint]}
                ,{<<"Outbound-Call-ID">>, TargetCallId}
                ,{<<"Dial-Endpoint-Method">>, <<"single">>}
                ,{<<"Msg-ID">>, TargetCallId}
                ,{<<"Continue-On-Fail">>, 'true'}
                ,{<<"Custom-Channel-Vars">>, CCVs}
                ,{<<"Export-Custom-Channel-Vars">>, [<<"Account-ID">>, <<"Retain-CID">>
                                                    ,<<"Authorizing-Type">>, <<"Authorizing-ID">>
                                                    ,<<"Channel-Authorized">>, <<"Metaflow-App">>
                                                    ]}
                ,{<<"Application-Name">>, <<"park">>}
                ,{<<"Timeout">>, konami_originate:timeout_seconds(?DEFAULT_TARGET_TIMEOUT)}

                ,{<<"Outbound-Caller-ID-Name">>, caller_id_name(Call, TransferorLeg)}
                ,{<<"Outbound-Caller-ID-Number">>, caller_id_number(Call, TransferorLeg)}
                ,{<<"Caller-ID-Name">>, caller_id_name(Call, TransferorLeg)}
                ,{<<"Caller-ID-Number">>, caller_id_number(Call, TransferorLeg)}

                ,{<<"Existing-Call-ID">>, TransferorLeg}
                ,{<<"Resource-Type">>, <<"originate">>}
                ,{<<"Originate-Immediate">>, 'false'}
                ,%% Control starts after originate returns. Retain the parked
                %% channel until that response supplies its control queue.
                {<<"Simplify-Loopback">>, 'false'}
                 | kz_api:default_headers(konami_event_listener:queue_name(), ?APP_NAME, ?APP_VERSION)
                ]),
    ?WSD_NOTE(TargetCallId, 'right', <<"originating to target ", Extension/binary>>),
    konami_event_listener:originate(Request),
    TargetCallId.

-spec create_call_id() -> kz_term:ne_binary().
create_call_id() ->
    TargetCallId = <<"konami-transfer-", (kz_binary:rand_hex(4))/binary>>,
    bind_target_call_events(TargetCallId),
    TargetCallId.

-spec bind_target_call_events(kz_term:ne_binary()) -> 'ok'.
bind_target_call_events(CallId) ->
    konami_event_listener:add_call_binding(CallId, ?TARGET_CALL_EVENTS).

-spec caller_id_name(kapps_call:call(), kz_term:ne_binary()) -> kz_term:ne_binary().
caller_id_name(Call, CallerLeg) ->
    case kapps_call:call_id(Call) of
        CallerLeg -> kapps_call:caller_id_name(Call);
        _CalleeLeg -> kapps_call:callee_id_name(Call)
    end.

-spec caller_id_number(kapps_call:call(), kz_term:ne_binary()) -> kz_term:ne_binary().
caller_id_number(Call, CallerLeg) ->
    case kapps_call:call_id_direct(Call) of
        CallerLeg -> kapps_call:caller_id_number(Call);
        _CalleeLeg -> kapps_call:callee_id_number(Call)
    end.

-spec connect_transferee_to_target(kz_term:ne_binary(), kapps_call:call()) -> 'ok'.
connect_transferee_to_target(Target, Call) ->
    issue_transferee_event(Target, Call),
    Flags = [{<<"Target-Call-ID">>, Target}
            ,{<<"Continue-On-Fail">>, 'false'}
            ,{<<"Continue-On-Cancel">>, 'false'}
            ,{<<"Park-After-Pickup">>, 'false'}
            ,{<<"Hangup-After-Pickup">>, 'true'}
            ,{<<"B-Leg-Events">>, ?TARGET_CALL_EVENTS}
            ],
    lager:debug("connecting transferee to target ~s, hangup is ~s", [Target, 'true']),
    konami_util:listen_on_other_leg(Call, ?TARGET_CALL_EVENTS),
    connect(Flags, Call).

-spec connect_transferor_to_target(kz_term:ne_binary(), kapps_call:call()) -> 'ok'.
connect_transferor_to_target(Transferor, TargetCall) ->
    Flags = [{<<"Target-Call-ID">>, Transferor}
            ,{<<"Continue-On-Fail">>, 'true'}
            ,{<<"Continue-On-Cancel">>, 'true'}
            ,{<<"Park-After-Pickup">>, 'true'}
            ,{<<"Hangup-After-Pickup">>, 'false'}
            ,{<<"Publish-Usurp">>, 'false'}
            ,{<<"B-Leg-Events">>, ?TRANSFEROR_CALL_EVENTS}
            ],
    konami_util:listen_on_other_leg(TargetCall, ?TRANSFEROR_CALL_EVENTS),
    lager:debug("connecting transferor to target ~s, hangup is ~s", [kapps_call:call_id(TargetCall), 'false']),
    connect(Flags, TargetCall).

-spec connect_to_transferee(kapps_call:call()) -> 'ok'.
connect_to_transferee(Call) ->
    Flags = [{<<"Target-Call-ID">>, kapps_call:other_leg_call_id(Call)}
            ,{<<"Continue-On-Fail">>, 'false'}
            ,{<<"Continue-On-Cancel">>, 'false'}
            ,{<<"Park-After-Pickup">>, 'false'}
            ,{<<"Hangup-After-Pickup">>, 'true'}
            ,{<<"B-Leg-Events">>, ?TRANSFEROR_CALL_EVENTS}
            ],
    lager:debug("reconnecting transferor/ee: ~s and ~s, hangup is ~s"
               ,[kapps_call:call_id(Call)
                ,kapps_call:other_leg_call_id(Call)
                ,'true'
                ]),
    connect(Flags, Call).

-spec connect(kz_term:proplist(), kapps_call:call()) -> 'ok'.
connect(Flags, Call) ->
    Command = [{<<"Application-Name">>, <<"connect_leg">>}
              ,{<<"Call-ID">>, kapps_call:call_id(Call)}
              ,{<<"Insert-At">>, <<"now">>}
               | Flags
              ],
    ?WSD_EVT(props:get_value(<<"Call-ID">>, Command)
            ,props:get_value(<<"Target-Call-ID">>, Command)
            ,<<"Connect Legs">>
            ),
    kapps_call_command:send_command(Command, Call).

-type dtmf_next_state() :: 'attended_wait' | 'attended_answer' | 'takeback'.
-spec handle_transferor_dtmf(kz_json:object(), dtmf_next_state(), state()) ->
          {'stop', 'normal', state()} |
          {'next_state', dtmf_next_state(), state()}.
handle_transferor_dtmf(Evt
                      ,NextState
                      ,#state{target_call=TargetCall
                             ,takeback_dtmf=TakebackDTMF
                             ,transferor_dtmf=DTMFs
                             ,transferor=_Transferor
                             ,transferee=_Transferee
                             ,target=_Target
                             }=State
                      ) ->
    Digit = kz_json:get_value(<<"DTMF-Digit">>, Evt),
    lager:info("recv transferor dtmf '~s', adding to '~s'", [Digit, DTMFs]),

    Collected = <<DTMFs/binary, Digit/binary>>,

    case kz_binary:suffix(TakebackDTMF, Collected) of
        'true' ->
            lager:info("takeback dtmf sequence (~s) engaged!", [TakebackDTMF]),
            ?WSD_NOTE(_Transferor, 'right', <<"takeback sequence engaged">>),
            hangup_target(TargetCall),
            State1 = case kapps_call:control_queue(TargetCall) of
                         'undefined' -> takeback_reconnect(State);
                         _ -> State
                     end,
            {'next_state', 'takeback', State1, [{'state_timeout', 5000, 'timeout'}]};
        'false' ->
            {'next_state', NextState, State#state{transferor_dtmf=Collected}}
    end.

-spec unbridge(kapps_call:call()) -> 'ok'.
unbridge(Call) ->
    unbridge(Call, kapps_call:call_id(Call)).

-spec unbridge(kapps_call:call(), kz_term:ne_binary()) -> 'ok'.
unbridge(Call, CallId) ->
    Command = [{<<"Application-Name">>, <<"unbridge">>}
              ,{<<"Insert-At">>, <<"now">>}
              ,{<<"Leg">>, <<"Both">>}
              ,{<<"Call-ID">>, CallId}
              ],
    ?WSD_NOTE(CallId, 'right', <<"unbridging">>),
    kapps_call_command:send_command(Command, Call).

-spec pattern_builder(kz_json:object()) -> kz_json:object().
pattern_builder(DefaultJObj) ->
    io:format("Let's add a transfer metaflow using a regex to capture the extension/DID~n", []),

    pattern_builder_regex(DefaultJObj).

-spec pattern_builder_regex(kz_json:object()) -> kz_json:object().
pattern_builder_regex(DefaultJObj) ->
    {'ok', [Regex]} = io:fread("First, what regex should invoke the 'transfer'? ", "~s"),
    case re:compile(Regex) of
        {'ok', _} ->
            K = [<<"patterns">>, kz_term:to_binary(Regex)],
            case pattern_builder_check(kz_json:get_value(K, DefaultJObj)) of
                'undefined' -> kz_json:delete_key(K, DefaultJObj);
                PatternJObj -> kz_json:set_value(K, PatternJObj, DefaultJObj)
            end;
        {'error', _E} ->
            io:format("We were unable to compile the regex supplied: ~p~n", [_E]),
            pattern_builder_regex(DefaultJObj)
    end.

-spec pattern_builder_check(kz_term:api_object()) -> kz_term:api_object().
pattern_builder_check('undefined') ->
    builder_takeback_dtmf(kz_json:new(), 'undefined');
pattern_builder_check(PatternJObj) ->
    io:format("  Existing config for this pattern: ~s~n", [kz_json:encode(PatternJObj)]),
    io:format("  e. Edit Pattern~n", []),
    io:format("  d. Delete Pattern~n", []),
    {'ok', [Option]} = io:fread("What would you like to do: ", "~s"),
    builder_check_option(PatternJObj
                        ,Option
                        ,fun pattern_builder_check/1
                        ,fun(JObj) ->
                                 builder_takeback_dtmf(JObj, 'undefined')
                         end
                        ).

-spec number_builder(kz_json:object()) -> kz_json:object().
number_builder(DefaultJObj) ->
    io:format("Let's add a transfer metaflow to a specific extension/DID~n", []),

    {'ok', [Number]} = io:fread("First, what number should invoke 'transfer'? ", "~d"),

    K = [<<"numbers">>, kz_term:to_binary(Number)],
    case number_builder_check(kz_json:get_value(K, DefaultJObj)) of
        'undefined' -> kz_json:delete_key(K, DefaultJObj);
        NumberJObj -> kz_json:set_value(K, NumberJObj, DefaultJObj)
    end.

-spec number_builder_check(kz_term:api_object()) -> kz_term:api_object().
number_builder_check('undefined') ->
    builder_target(kz_json:new());
number_builder_check(NumberJObj) ->
    io:format("  Existing config for this number: ~s~n", [kz_json:encode(NumberJObj)]),
    io:format("  e. Edit Number~n", []),
    io:format("  d. Delete Number~n", []),
    {'ok', [Option]} = io:fread("What would you like to do: ", "~s"),
    builder_check_option(NumberJObj
                        ,Option
                        ,fun number_builder_check/1
                        ,fun builder_target/1
                        ).

-type check_fun() :: fun((kz_term:api_object()) -> kz_term:api_object()).
-type build_fun() :: fun((kz_json:object()) -> kz_json:object()).

-spec builder_check_option(kz_json:object(), string(), check_fun(), build_fun()) -> kz_term:api_object().
builder_check_option(JObj, "e", _CheckFun, BuilderFun) ->
    BuilderFun(JObj);
builder_check_option(_JObj, "d", _CheckFun, _BuilderFun) ->
    'undefined';
builder_check_option(JObj, _Option, CheckFun, _BuilderFun) ->
    io:format("invalid selection~n", []),
    CheckFun(JObj).

-spec builder_target(kz_json:object()) -> kz_json:object().
builder_target(JObj) ->
    {'ok', [Target]} = io:fread("What is the target extension/DID to transfer to? ", "~s"),
    builder_takeback_dtmf(JObj, kz_term:to_binary(Target)).

-spec builder_takeback_dtmf(kz_json:object(), kz_term:api_binary()) -> kz_json:object().
builder_takeback_dtmf(JObj, Target) ->
    {'ok', [Takeback]} = io:fread("What is the takeback DTMF ('n' to use the default)? ", "~s"),
    builder_moh(JObj, Target, kz_term:to_binary(Takeback)).

-spec builder_moh(kz_json:object(), kz_term:api_binary(), kz_term:ne_binary()) -> kz_json:object().
builder_moh(JObj, Target, Takeback) ->
    {'ok', [MOH]} = io:fread("Any custom music-on-hold ('n' for none, 'h' for help')? ", "~s"),
    metaflow_jobj(JObj, Target, Takeback, kz_term:to_binary(MOH)).

-spec metaflow_jobj(kz_json:object(), kz_term:api_binary(), kz_term:api_binary(), kz_term:api_binary()) -> kz_json:object().
metaflow_jobj(JObj, Target, Takeback, <<"h">>) ->
    io:format("To set a system_media file as MOH, enter: /system_media/{MEDIA_ID}~n", []),
    io:format("To set an account's media file as MOH, enter: /{ACCOUNT_ID}/{MEDIA_ID}~n", []),
    io:format("To set an third-party HTTP url, enter: http://other.server.com/moh.mp3~n~n", []),
    builder_moh(JObj, Target, Takeback);
metaflow_jobj(JObj, Target, Takeback, MOH) ->
    kz_json:set_values([{<<"module">>, <<"transfer">>}
                       ,{<<"data">>, transfer_data(Target, Takeback, MOH)}
                       ], JObj).

-spec transfer_data(kz_term:api_binary(), kz_term:api_binary(), kz_term:api_binary()) -> kz_json:object().
transfer_data(Target, Takeback, <<"n">>) ->
    transfer_data(Target, Takeback, 'undefined');
transfer_data(Target, <<"n">>, MOH) ->
    transfer_data(Target, 'undefined', MOH);
transfer_data(Target, Takeback, MOH) ->
    kz_json:from_list(
      [{<<"target">>, Target}
      ,{<<"takeback_dtmf">>, Takeback}
      ,{<<"moh">>, MOH}
      ]).

-spec find_moh(kz_json:object(), kapps_call:call()) -> kz_term:api_binary().
find_moh(Data, Call) ->
    case kz_json:get_value(<<"moh">>, Data) of
        'undefined' -> find_moh(Call);
        MOH -> MOH
    end.

-spec find_moh(kapps_call:call()) -> kz_term:api_binary().
find_moh(Call) ->
    {'ok', JObj} = kzd_accounts:fetch(kapps_call:account_id(Call)),
    kz_json:get_value([<<"music_on_hold">>, <<"media_id">>], JObj).

-spec issue_transferee_event(kz_term:ne_binary(), kapps_call:call()) -> 'ok'.
issue_transferee_event(Target, Call) ->
    kapi_call:publish_event(
      [{<<"Event-Name">>, <<"CHANNEL_TRANSFEREE">>}
      ,{<<"Call-ID">>, kapps_call:call_id(Call)}
      ,{<<"DISPOSITION">>, <<"SUCCESS">>}
      ,{<<"Raw-Application-Name">>,<<"sofia::transferee">>}
       %%,{<<"Direction">>, kapps_call:direction(Call)}
      ,{<<"Caller-ID-Name">>, kapps_call:caller_id_name(Call)}
      ,{<<"Caller-ID-Number">>, kapps_call:caller_id_number(Call)}
      ,{<<"Callee-ID-Name">>, kapps_call:callee_id_name(Call)}
      ,{<<"Callee-ID-Number">>, kapps_call:callee_id_number(Call)}
      ,{<<"Other-Leg-Call-ID">>, kapps_call:other_leg_call_id(Call)}
      ,{<<"Custom-Channel-Vars">>, kapps_call:custom_channel_vars(Call)}
      ,{<<"Target-Call-ID">>, Target}
       | kz_api:default_headers(?APP_NAME, ?APP_VERSION)
      ]).

%% We need to figure out which kapps call to issue the connect_leg against
%% When the A-leg is the transferor, its ecallmgr control will be down at this
%% point so use Target's call record; otherwise use the A-leg's.
-spec how_to_transfer(kapps_call:call(), kapps_call:call(), kz_term:ne_binary(), kz_term:ne_binary(), kz_term:ne_binary()) ->
          {kz_term:ne_binary(), kapps_call:call()}.
how_to_transfer(OriginalCall, TargetCall, Transferor, Target, Transferee) ->
    case kapps_call:call_id(OriginalCall) of
        Transferor ->
            lager:debug("transferor ~s is in control, but has died; use target call", [Transferor]),
            konami_util:listen_on_other_leg(TargetCall, ?TRANSFEREE_CALL_EVENTS),
            {Transferee, TargetCall};
        Transferee ->
            lager:debug("transferee ~s is in control, use original call", [Transferee]),
            {Target, OriginalCall}
    end.

-spec hangup_target(kapps_call:call()) -> 'ok'.
hangup_target(Call) ->
    case kapps_call:kvs_fetch('konami_originate', Call) of
        {UUID, Queue} ->
            kapi_dialplan:publish_originate_cancel(Queue,
              [{<<"Originate-UUID">>, UUID} | kz_api:default_headers(?APP_NAME, ?APP_VERSION)]);
        _ -> 'ok'
    end,
    ?WSD_NOTE(kapps_call:call_id(Call), 'right', <<"hangup sent">>),
    kapps_call_command:hangup(Call).

-spec to_tonestream(kz_term:ne_binary()) -> kz_term:ne_binary().
to_tonestream(<<"tone_stream://", _/binary>> = TS) -> <<TS/binary, ";loops=-1">>;
to_tonestream(Ringback) -> <<"tone_stream://", Ringback/binary, ";loops=-1">>.

%% The metaflow's own ringback, else ecallmgr's default_transfer_ringback,
%% else its default_ringback, else the tone: the first of them that is a tone.
-spec transferor_ringback(kz_json:object()) -> kz_term:ne_binary().
transferor_ringback(Data) ->
    first_tone([{<<"metaflow">>, <<"ringback">>, fun() -> kz_json:get_ne_binary_value(<<"ringback">>, Data) end}
               | [{<<"ecallmgr">>, Key, fun() -> kapps_config:get_ne_binary(<<"ecallmgr">>, Key) end}
                  || Key <- [<<"default_transfer_ringback">>, <<"default_ringback">>]
                 ]
               ]).

-spec first_tone([{kz_term:ne_binary(), kz_term:ne_binary(), fun(() -> kz_term:api_ne_binary())}]) ->
          kz_term:ne_binary().
first_tone([]) -> ?DEFAULT_TRANSFER_RINGBACK;
first_tone([{Source, Key, Get} | Rest]) ->
    case Get() of
        'undefined' -> first_tone(Rest);
        Ringback ->
            case is_tone(Ringback) of
                'true' -> Ringback;
                'false' ->
                    %% the value itself may be a URL with credentials in it
                    lager:debug("~s ~s is not a tone, passing it over", [Source, Key]),
                    first_tone(Rest)
            end
    end.

%% FreeSWITCH plays a ringback as a file when it starts with / or has a scheme,
%% after any {var=value} blocks (switch_is_file_path/1); anything else is
%% TGML. Only TGML, bare or as a tone_stream URI, survives to_tonestream/1,
%% and TGML never starts with {. A ${variable} is taken as a tone: what it
%% expands to is FreeSWITCH's to know.
-spec is_tone(kz_term:ne_binary()) -> boolean().
is_tone(<<"tone_stream://", _/binary>>) -> 'true';
is_tone(<<"/", _/binary>>) -> 'false';
is_tone(<<"{", _/binary>>) -> 'false';
is_tone(Ringback) -> 'nomatch' =:= binary:match(Ringback, <<"://">>).

-spec maybe_start_transferor_ringback(kapps_call:call(), kz_term:ne_binary(), kz_term:api_binary()) -> 'ok'.
maybe_start_transferor_ringback(_Call, _Transferor, 'undefined') -> 'ok';
maybe_start_transferor_ringback(Call, Transferor, Ringback) ->
    Command = kapps_call_command:play_command(Ringback, Transferor),
    lager:debug("playing ringback on ~s to ~s", [Transferor, Ringback]),
    kapps_call_command:send_command(kz_json:set_values([{<<"Insert-At">>, <<"now">>}], Command), Call).

-spec maybe_cancel_timer(kz_term:api_reference()) -> 'ok'.
maybe_cancel_timer('undefined') -> 'ok';
maybe_cancel_timer(Ref) -> erlang:cancel_timer(Ref).

-spec suppress_event(kz_json:object(), kz_term:api_binary(), kz_term:ne_binary()) -> 'ok'.
suppress_event(JObj, _EventNode, _OtherNode) ->
    lager:debug("supressing event ~s from ~s (we want events from ~s): ~s"
               ,[kz_call_event:event_name(JObj)
                ,_OtherNode
                ,_EventNode
                ,kz_json:encode(JObj)
                ]).

-type connect_to() :: 'transferee' | 'transferor'.

-spec handle_real_target(state(), kz_term:ne_binary()) -> state().
handle_real_target(State, ReplacementId) ->
    handle_real_target(State, ReplacementId, 'transferor').

-spec handle_real_target(state(), kz_term:ne_binary(), connect_to()) -> state().
handle_real_target(#state{target_a_leg=TargetA
                         ,target_call=TargetCall
                         ,purgatory_ref=Ref
                         }=State
                  ,ReplacementId
                  ,ConnectTo
                  ) ->
    maybe_cancel_timer(Ref),

    lager:debug("target 'a' ~s being replaced by ~s", [TargetA, ReplacementId]),
    ?WSD_EVT(TargetA, ReplacementId, <<"replaced target 'a'">>),

    konami_event_listener:add_call_binding(ReplacementId, ?TARGET_CALL_EVENTS),

    State1 = State#state{target_call=kapps_call:set_call_id(ReplacementId, TargetCall)
                        ,target=ReplacementId
                        ,purgatory_ref='undefined'
                        },

    case {kapps_call:control_queue(TargetCall), State#state.target_connect_sent} of
        {Q, Sent} when is_binary(Q), Sent =/= 'true' ->
            connect_to(State1, ConnectTo),
            State1#state{target_connect_sent='true'};
        _ -> State1
    end.

-spec connect_to(state(), connect_to()) -> 'ok'.
connect_to(#state{transferor=Transferor
                 ,target_call=TargetCall
                 }
          ,'transferor'
          ) ->
    lager:debug("connecting transferor ~s to target", [Transferor]),
    connect_transferor_to_target(Transferor, TargetCall);
connect_to(#state{call=OriginalCall
                 ,target_call=TargetCall
                 ,transferor=Transferor
                 ,target=Target
                 ,transferee=Transferee
                 }
          ,'transferee'
          ) ->
    lager:debug("connecting transferee ~s to target", [Transferee]),
    {Leg, Call} = how_to_transfer(OriginalCall, TargetCall, Transferor, Target, Transferee),
    connect_transferee_to_target(Leg, Call).

%% The ready queue controls the pending originate; it is not a channel control
%% queue. Adopt channel control only from the correlated successful response.
handle_originate(JObj, StateName, #state{target_a_leg=RequestId}=State) ->
    case is_binary(RequestId) andalso konami_originate:event_key(JObj) =:= RequestId of
        'true' -> handle_originate_reply(kz_api:event_name(JObj), JObj, StateName, State);
        'false' -> {'keep_state', State}
    end.

handle_originate_reply(<<"originate_ready">>, JObj, StateName,
                       #state{target_call=Call}=State) ->
    case kapi_dialplan:originate_ready_v(JObj) of
        'false' -> {'keep_state', State};
        'true' ->
            UUID = kz_json:get_ne_binary_value(<<"Originate-UUID">>, JObj),
            Queue = kz_json:get_ne_binary_value(<<"Originate-Queue">>, JObj),
            case {UUID, Queue, kapps_call:kvs_fetch('konami_originate', Call)} of
                {Id, Q, 'undefined'} when is_binary(Id), is_binary(Q) ->
                    Props = [{<<"Originate-UUID">>, Id} | kz_api:default_headers(?APP_NAME, ?APP_VERSION)],
                    case StateName of
                        'takeback' -> kapi_dialplan:publish_originate_cancel(Q, Props);
                        'finished' -> kapi_dialplan:publish_originate_cancel(Q, Props);
                        _ -> kapi_dialplan:publish_originate_execute(Q, Props)
                    end,
                    {'keep_state', State#state{target_call=kapps_call:kvs_store('konami_originate', {Id,Q}, Call)}};
                _ -> {'keep_state', State}
            end
    end;
handle_originate_reply(<<"originate_resp">>, _JObj, _StateName,
                       #state{originate_complete='true'}=State) ->
    {'keep_state', State};
handle_originate_reply(<<"originate_resp">>, JObj, StateName,
                       #state{target_call=Call, target=Target}=State) ->
    case konami_originate:control([JObj]) of
        {'ok', Id, Queue} when Target =:= 'undefined'; Target =:= Id ->
            NewCall = kapps_call:set_control_queue(Queue, kapps_call:set_call_id(Id, Call)),
            State1 = State#state{target_call=NewCall, originate_complete='true'},
            case StateName of
                'attended_wait' -> {'keep_state', handle_real_target(State1, Id)};
                'partial_wait' -> {'keep_state', handle_real_target(State1, Id, 'transferee')};
                _ -> hangup_target(NewCall), {'keep_state', State1}
            end;
        _ ->
            %% Do not attach a retired channel's queue to its replacement.
            lager:warning("originate response has no matching target control"),
            originate_failed(StateName, State)
    end;
handle_originate_reply(_, _JObj, _StateName, State) -> {'keep_state', State}.

originate_failed('attended_wait', #state{call=Call}=State) ->
    connect_to_transferee(Call),
    {'next_state', 'finished', State, [{'state_timeout', 5000, 'timeout'}]};
originate_failed('partial_wait', #state{call=Call}=State) ->
    kapps_call_command:hangup(Call),
    {'stop', 'normal', State};
originate_failed(_StateName, State) -> {'keep_state', State}.

%% Cancellation and target destruction can arrive in the same scheduling turn.
%% Sending uuid_bridge twice while its first transition is pending tears down
%% the recovering pair. Only the existing state timeout may request a retry.
takeback_reconnect(#state{takeback_connect_sent='true'}=State) -> State;
takeback_reconnect(#state{call=Call}=State) ->
    connect_to_transferee(Call),
    State#state{takeback_connect_sent='true'}.
