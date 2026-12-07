%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Takes the calls a node that is stopping hands over, and the commands
%%% still sent to where those calls used to be controlled.
%%%
%%% One per node, doing two things (see `ecallmgr_handover' for the exchange
%%% they are part of):
%%%
%%% <ul>
%%%   <li>it consumes the queue the nodes share for offers, unless its own
%%%   node is draining, and starts a control process for each call offered.
%%%   The broker gives an offer to one consumer, which is how the node that
%%%   takes a call is chosen: any node that is in service and connected to
%%%   the call's media server will do, and the broker spreads the offers
%%%   among them. A node that is not connected to it puts the offer back,
%%%   for one that is;</li>
%%%   <li>it has a queue of its own that it binds to the names of other
%%%   nodes' control queues: one name for each queue a call it has taken was
%%%   controlled through. A command sent to such a name is addressed to a
%%%   process of the node that had the queue; the control process that took
%%%   that process's call has registered under the address, and is given the
%%%   command.</li>
%%% </ul>
%%%
%%% The second is why this listener is started with `deliver_to_pid' false:
%%% the process a command names is one of another node's, and the process of
%%% that number on this node is some other process.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(ecallmgr_handover_listener).
-behaviour(gen_listener).

-export([start_link/0]).
-export([is_running/0
        ,answer_for/1
        ,offer_orphans/0, offer_orphans/1
        ]).
-export([init/1
        ,handle_call/3
        ,handle_cast/2
        ,handle_info/2
        ,handle_event/3
        ,terminate/2
        ,code_change/3
        ]).

-include("ecallmgr.hrl").

-define(SERVER, ?MODULE).

-define(BINDINGS, [{'self', []}]).
-define(RESPONDERS, []).
-define(QUEUE_NAME, <<>>).
-define(QUEUE_OPTIONS, []).
-define(CONSUME_OPTIONS, []).

%% The offers queue is consumed under a tag named here, so that a node that
%% is draining can stop consuming it and keep its own queue.
-define(OFFERS_TAG, <<"ecallmgr_handover_listener.offers">>).
-define(OFFERS_BINDINGS, [{'dialplan', []}]).
-define(OFFERS_PARAMS, [{'queue_options', [{'exclusive', 'false'}]}
                       ,{'consume_options', [{'exclusive', 'false'}
                                            ,{'consumer_tag', ?OFFERS_TAG}
                                            ]}
                       ]).

%% What a control process registers under to be given the commands sent to
%% an address its call was controlled at.
-define(ALIAS(Queue, Pid), {'p', 'l', {'call_control_alias', Queue, Pid}}).

-define(SWEEP_MS, ?MILLISECONDS_IN_MINUTE).

%% `queue' is this listener's own, `bound' the other nodes' queue names it
%% is bound to, and `offers' whether the offers queue is being consumed on
%% the channel held now: a cancel for a tag the channel does not have closes
%% it.
-type state() :: #{queue := kz_term:api_ne_binary()
                  ,bound := kz_term:ne_binaries()
                  ,offers := boolean()
                  }.

%%%=============================================================================
%%% API
%%%=============================================================================

-spec start_link() -> kz_types:startlink_ret().
start_link() ->
    gen_listener:start_link({'local', ?SERVER}
                           ,?MODULE
                           ,[{'bindings', ?BINDINGS}
                            ,{'responders', ?RESPONDERS}
                            ,{'queue_name', ?QUEUE_NAME}
                            ,{'queue_options', ?QUEUE_OPTIONS}
                            ,{'consume_options', ?CONSUME_OPTIONS}
                            ,{'deliver_to_pid', 'false'}
                            ]
                           ,[]
                           ).

%% For the control process that is taking a call, before it says it is
%% ready: from here on it is sent, as `{handover_alias, Basic, JObj}', what
%% is published to any of the addresses the call was controlled at.
%% Whether this node has its listener. Without it the node takes no call
%% another hands over, and offers none of its channels when it drains.
-spec is_running() -> boolean().
is_running() ->
    is_pid(whereis(?SERVER)).

-spec answer_for(ecallmgr_handover:aliases()) -> 'ok' | {'error', any()}.
answer_for(Aliases) ->
    lists:foreach(fun({Queue, Pid}) -> gproc:reg(?ALIAS(Queue, Pid)) end, Aliases),
    Queues = lists:usort([Queue || {Queue, _Pid} <- Aliases]),
    try gen_listener:call(?SERVER, {'bind', Queues})
    catch
        _E:Reason -> {'error', Reason}
    end.

%% For a node that is draining, once the calls it controlled have been
%% handed over: offers the channels whose events it still publishes, which
%% no control process speaks for, and says how many there were. `Taken' are
%% channels that went with those calls, which this node may not have heard
%% yet that it no longer publishes for.
-spec offer_orphans() -> non_neg_integer().
offer_orphans() ->
    offer_orphans([]).

-spec offer_orphans(kz_term:ne_binaries()) -> non_neg_integer().
offer_orphans(Taken) ->
    try gen_listener:call(?SERVER, {'offer_orphans', Taken})
    catch
        _E:_Reason -> 0
    end.

%%%=============================================================================
%%% gen_listener callbacks
%%%=============================================================================

-spec init([]) -> {'ok', state()}.
init([]) ->
    process_flag('trap_exit', 'true'),
    kz_log:put_callid(?MODULE),
    _ = ecallmgr_drain:subscribe(),
    _ = erlang:send_after(?SWEEP_MS, self(), 'sweep'),
    {'ok', #{queue => 'undefined', bound => [], offers => 'false'}}.

-spec handle_call(any(), kz_term:pid_ref(), state()) -> kz_types:handle_call_ret_state(state()).
handle_call({'bind', _Queues}, _From, #{queue := 'undefined'}=State) ->
    {'reply', {'error', 'not_ready'}, State};
handle_call({'bind', Queues}, _From, State) ->
    {Reply, NewState} = bind(Queues, State),
    {'reply', Reply, NewState};
handle_call({'offer_orphans', Taken}, _From, State) ->
    Orphans = [Channel
               || {CallId, _Node}=Channel <- ecallmgr_handover:owned_channels(),
                  not lists:member(CallId, Taken)
              ],
    lists:foreach(fun({CallId, Node}) -> ecallmgr_handover:publish_adopt(CallId, Node) end, Orphans),
    {'reply', length(Orphans), State};
handle_call(_Request, _From, State) ->
    {'reply', {'error', 'not_implemented'}, State}.

-spec handle_cast(any(), state()) -> kz_types:handle_cast_ret_state(state()).
handle_cast({'gen_listener', {'created_queue', Queue}}, State) ->
    case ecallmgr_handover:offer_queue() of
        Queue ->
            lager:debug("consuming the handover offers queue"),
            {'noreply', maybe_withdraw(State#{offers := 'true'})};
        OffersQueue ->
            lager:debug("started handover queue ~s", [Queue]),
            %% A new queue has none of the old one's bindings.
            {_Reply, NewState} = bind(answered_queues(), State#{queue := Queue, bound := []}),
            _ = case ecallmgr_drain:is_draining() of
                    'true' -> 'ok';
                    'false' ->
                        gen_server:cast(self(), {'add_queue', OffersQueue, ?OFFERS_PARAMS, ?OFFERS_BINDINGS})
                end,
            {'noreply', NewState}
    end;
handle_cast({'gen_listener', {'is_consuming', 'false'}}, State) ->
    %% The channel was lost, and its consumers with it.
    {'noreply', State#{offers := 'false'}};
handle_cast(_Msg, State) ->
    {'noreply', State}.

-spec handle_info(any(), state()) -> kz_types:handle_info_ret_state(state()).
handle_info({'ecallmgr_drain', 'draining'}, State) ->
    {'noreply', maybe_withdraw(State)};
handle_info('sweep', State) ->
    _ = erlang:send_after(?SWEEP_MS, self(), 'sweep'),
    {'noreply', sweep(State)};
handle_info(_Info, State) ->
    {'noreply', State}.

%% Runs in the listener itself, so what is sent to an address is given to
%% the process that answers for it in the order it arrived.
-spec handle_event(kz_json:object(), kz_term:proplist(), state()) -> gen_listener:handle_event_return().
handle_event(JObj, Props, _State) ->
    %% One message this cannot make sense of is not worth the listener: it
    %% is what answers for every call the node has taken.
    try deliver(JObj, Props)
    catch
        _E:_Reason:Stacktrace ->
            lager:warning("failed to handle ~s: ~p:~p", [kz_api:event_name(JObj), _E, _Reason]),
            kz_log:log_stacktrace(Stacktrace)
    end,
    'ignore'.

-spec deliver(kz_json:object(), kz_term:proplist()) -> any().
deliver(JObj, Props) ->
    Basic = props:get_value('basic', Props),
    case kz_amqp_basic:header_value(Basic, ?KEY_DELIVER_TO_PID) of
        'undefined' ->
            shared(ecallmgr_handover:type(JObj), JObj);
        Pid ->
            #'basic.deliver'{routing_key=Queue} = props:get_value('deliver', Props),
            gproc:send(?ALIAS(Queue, Pid), {'handover_alias', Basic, JObj})
    end.

-spec terminate(any(), state()) -> 'ok'.
terminate(_Reason, _State) ->
    lager:debug("handover listener terminating: ~p", [_Reason]).

-spec code_change(any(), state(), any()) -> {'ok', state()}.
code_change(_OldVsn, State, _Extra) ->
    {'ok', State}.

%%%=============================================================================
%%% Internal functions
%%%=============================================================================

%% What arrives on the queue the nodes share.
-spec shared(ecallmgr_handover:type(), kz_json:object()) -> any().
shared('offer', Offer) ->
    CallId = ecallmgr_handover:call_id(Offer),
    kz_log:put_callid(CallId),
    Taken = case can_take(Offer) of
                'true' -> take(Offer);
                Reason -> Reason
            end,
    _ = case Taken of
            'draining' ->
                %% Taken from the queue as this node stopped consuming it:
                %% back it goes, for a node that is in service.
                ecallmgr_handover:republish(Offer);
            'ok' ->
                lager:info("taking control of ~s from ~s", [CallId, kz_json:get_value(<<"Node">>, Offer)]);
            'media_node_not_connected' ->
                pass_on(Offer, "control");
            _ ->
                lager:warning("not taking control of ~s from ~s: ~p"
                             ,[CallId, kz_json:get_value(<<"Node">>, Offer), Taken]
                             )
        end,
    kz_log:put_callid(?MODULE);
shared('adopt', Adopt) ->
    case can_take(Adopt) of
        'true' ->
            Node = media_node(Adopt),
            CallId = ecallmgr_handover:call_id(Adopt),
            From = kz_json:get_ne_binary_value(<<"Node">>, Adopt),
            lager:debug("offered the events of ~s on ~s by ~s", [CallId, Node, From]),
            kz_process:spawn(fun ecallmgr_handover:adopt_events/3, [Node, CallId, From]);
        'draining' ->
            ecallmgr_handover:republish(Adopt);
        'media_node_not_connected' ->
            pass_on(Adopt, "the events")
    end;
shared(_Type, _JObj) -> 'ok'.

%% This node is in service and is not connected to the media server the
%% offer is for. Another may be, and the node that made the offer makes it
%% once, or a few times: back it goes, unless enough nodes have said the
%% same.
-spec pass_on(kz_json:object(), string()) -> 'ok'.
pass_on(Offer, What) ->
    CallId = ecallmgr_handover:call_id(Offer),
    MediaNode = ecallmgr_handover:media_node(Offer),
    case ecallmgr_handover:pass_on(Offer) of
        'ok' ->
            lager:info("not connected to ~s: leaving ~s of ~s to another node", [MediaNode, What, CallId]);
        'passed_around' ->
            lager:warning("not taking ~s of ~s from ~s: no node that was offered it is connected to ~s"
                         ,[What, CallId, kz_json:get_value(<<"Node">>, Offer), MediaNode]
                         )
    end.

-spec can_take(kz_json:object()) -> 'true' | 'draining' | 'media_node_not_connected'.
can_take(JObj) ->
    case ecallmgr_drain:is_draining() of
        'true' -> 'draining';
        'false' ->
            case is_connected(media_node(JObj)) of
                'true' -> 'true';
                'false' -> 'media_node_not_connected'
            end
    end.

-spec take(kz_json:object()) -> 'ok' | any().
take(Offer) ->
    Context = #{call_id => ecallmgr_handover:call_id(Offer)
               ,node => media_node(Offer)
               ,fetch_id => ecallmgr_handover:fetch_id(Offer)
               ,handover => Offer
               },
    try ecallmgr_call_control_manager:start_call_control(Context) of
        {'ok', _Pid} -> 'ok';
        Other -> Other
    catch
        _E:Reason -> Reason
    end.

%% The media server an offer names, if this node knows one by that name.
-spec media_node(kz_json:object()) -> atom().
media_node(JObj) ->
    case ecallmgr_handover:media_node(JObj) of
        'undefined' -> 'undefined';
        Name ->
            try binary_to_existing_atom(Name, 'utf8')
            catch 'error':'badarg' -> 'undefined'
            end
    end.

-spec is_connected(atom()) -> boolean().
is_connected('undefined') -> 'false';
is_connected(Node) ->
    try ecallmgr_fs_nodes:is_node_up(Node)
    catch _E:_R -> 'false'
    end.

-spec bind(kz_term:ne_binaries(), state()) -> {'ok' | {'error', any()}, state()}.
bind([], State) -> {'ok', State};
bind([Name | Names], #{queue := Queue, bound := Bound}=State) ->
    case lists:member(Name, Bound) of
        'true' -> bind(Names, State);
        'false' ->
            case kz_amqp_util:bind_q_to_callctl(Queue, Name) of
                'ok' ->
                    lager:debug("answering for what is sent to ~s", [Name]),
                    bind(Names, State#{bound := [Name | Bound]});
                Error ->
                    lager:warning("failed to bind to ~s: ~p", [Name, Error]),
                    {{'error', Error}, State}
            end
    end.

%% The queue names some control process of this node answers for.
-spec answered_queues() -> kz_term:ne_binaries().
answered_queues() ->
    MatchSpec = [{{?ALIAS('$1', '_'), '_', '_'}, [], ['$1']}],
    lists:usort(gproc:select({'l', 'p'}, MatchSpec)).

%% Lets go of the names whose calls have all ended.
-spec sweep(state()) -> state().
sweep(#{queue := 'undefined'}=State) -> State;
sweep(#{queue := Queue, bound := Bound}=State) ->
    Answered = answered_queues(),
    {Keep, Drop} = lists:partition(fun(Name) -> lists:member(Name, Answered) end, Bound),
    lists:foreach(fun(Name) ->
                          lager:debug("no call left that was controlled through ~s", [Name]),
                          kz_amqp_util:unbind_q_from_exchange(Queue, Name, ?EXCHANGE_CALLCTL)
                  end
                 ,Drop
                 ),
    State#{bound := Keep}.

%% A node that is draining its calls takes none from another.
-spec maybe_withdraw(state()) -> state().
maybe_withdraw(#{offers := 'false'}=State) -> State;
maybe_withdraw(#{offers := 'true'}=State) ->
    case ecallmgr_drain:is_draining() of
        'false' -> State;
        'true' ->
            lager:info("draining: no longer taking calls handed over by other nodes"),
            kz_amqp_util:basic_cancel(?OFFERS_TAG),
            State#{offers := 'false'}
    end.
