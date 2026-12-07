%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2010-2024, 2600Hz
%%% @doc Created when a call hits a fetch_handler in ecallmgr_route.
%%% A Control Queue is created by the lookup_route function in the
%%% fetch_handler. On initialization, besides adding itself as the
%%% consumer for the AMQP messages, Call Control creates an empty queue
%%% object (not to be confused with AMQP queues), sets the current
%%% application running on the switch to the empty binary, and records
%%% the timestamp of when the initialization finishes. The process then
%%% enters its loop to wait.
%%%
%%% When receiving an AMQP message, after decoding the JSON into a proplist,
%%% we check if the application is "queue" or not; if it is "queue", we
%%% extract the default headers out, iterate through the Commands portion,
%%% and append the default headers to the application-specific portions, and
%%% insert these commands into the CmdQ. We then check whether the old CmdQ is
%%% empty AND the new CmdQ is not, and that the current App is the empty
%%% binary. If so, we de-queue the next command, execute it, and loop; otherwise
%%% we loop with the CmdQ.
%%% If just a single application is sent in the message, we check the CmdQ's
%%% size and the current App's status; if both are empty, we fire the command
%%% immediately; otherwise we add the command to the CmdQ and loop.
%%%
%%% When receiving an {execute_complete, CALLID, EvtName} tuple from
%%% the corresponding ecallmgr_call_events process tracking the call,
%%% we convert the CurrApp name from Kazoo parlance to FS, matching
%%% it against what application name we got from FS via the events
%%% process. If CurrApp is empty, we just loop since the completed
%%% execution probably wasn't related to our stuff (perhaps FS internal);
%%% if the converted Kazoo name matches the passed FS name, we know
%%% the CurrApp cmd has finished and can execute the next command in the
%%% queue. If there are no commands in the queue, set CurrApp to 'undefined' and
%%% loop; otherwise take the next command, execute it, and look with it as
%%% the CurrApp. If EvtName and the converted Kazoo name don't match,
%%% something else executed that might have been related to the main
%%% application's execute (think set commands, like playback terminators);
%%% we can note the event happened, and continue looping as we were.
%%%
%%%
%%% @author James Aimonetti <james@2600hz.org>
%%% @author Karl Anderson <karl@2600hz.org>
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(ecallmgr_call_control).
-behaviour(gen_server).

%% API
-export([start_link/1, stop/1]).
-export([callid/1]).
-export([node/1]).
-export([hostname/1]).
-export([queue_name/1]).
-export([other_legs/1
        ,update_node/2
        ,control_procs/1
        ,drain_info/1
        ,drain_infos/1
        ,handover/1
        ]).
-export([fs_nodeup/2]).
-export([fs_nodedown/2]).

-ifdef(TEST).
%% The command queue's rules, which are what a caller on hold music and an
%% application that wants to bridge them both depend on.
-export([insert_command/3
        ,running/3
        ,with_queue/2
        ,queued_applications/1
        ,exception_error/1
        ]).
-endif.

%% gen_server callbacks
-export([handle_call/3
        ,handle_cast/2
        ,handle_info/2
        ,terminate/2
        ,code_change/3
        ,init/1
        ,init_control/2
        ]).

-include("ecallmgr.hrl").

-define(KEEP_ALIVE, 2 * ?MILLISECONDS_IN_SECOND).
%% gen_server:call/2's own default, written out
-define(CALL_TIMEOUT, 5 * ?MILLISECONDS_IN_SECOND).
%% How long a call that is being handed to another node waits for one to
%% take it, and how long the process started there waits to be given it.
-define(HANDOVER_TIMEOUT, 5 * ?MILLISECONDS_IN_SECOND).
%% How long the process that gave a call to another waits to hear that it
%% was taken, reading nothing else, before it keeps the call. An answer
%% takes as long as two messages through the broker.
-define(HANDOVER_TAKEN_TIMEOUT, 3 * ?MILLISECONDS_IN_SECOND).
%% How long after it took a call a process asks the media server whether
%% the one it took it from kept it: once that one has given up waiting and
%% has had time to write that on the channel.
-define(HANDOVER_KEPT_AFTER, ?HANDOVER_TAKEN_TIMEOUT + 2 * ?MILLISECONDS_IN_SECOND).
%% How long after it kept a call a process names itself on the call's
%% channel a second time. A process that was given the call under an offer
%% since given up on may have had it late, and named itself after this one
%% did: it can do that for as long as it waits for the call
%% (?HANDOVER_TIMEOUT), which began before the process that offered it
%% waited to hear of it (?HANDOVER_TAKEN_TIMEOUT), so no later than the
%% difference of the two after that offer was given up. A process that has
%% the call got it after that, and this is longer. A process that took a
%% call names itself again when it has asked whether the call was kept,
%% ?HANDOVER_KEPT_AFTER after it took it, which is as long.
-define(HANDOVER_NAME_AGAIN, ?HANDOVER_TIMEOUT).

-type insert_at_options() :: 'now' | 'head' | 'tail' | 'flush' | 'interrupt'.

-record(state, {node :: atom()
               ,call_id :: kz_term:api_ne_binary()
               ,command_q = queue:new() :: queue:queue()
               ,current_app :: kz_term:api_ne_binary()
               ,current_cmd :: kz_term:api_object()
               ,start_time = kz_time:start_time() :: kz_time:start_time()
               ,is_call_up = 'true' :: boolean()
               ,is_node_up = 'true' :: boolean()
               ,keep_alive_ref :: kz_term:api_reference()
               ,other_legs = [] :: kz_term:ne_binaries()
               ,sanity_check_tref :: kz_term:api_reference()
               ,msg_id :: kz_term:api_ne_binary()
               ,fetch_id :: kz_term:api_ne_binary()
               ,controller_q :: kz_term:api_ne_binary()
               ,control_q :: kz_term:api_ne_binary()
               ,initial_ccvs :: kz_term:api_object()
               ,node_down_tref :: kz_term:api_reference()
               ,current_cmd_uuid :: kz_term:api_binary()
               ,event_uuids = [] :: kz_term:ne_binaries()
               ,handover :: handover()
               ,aliases = [] :: ecallmgr_handover:aliases()
               ,ran = #{} :: ecallmgr_handover:remembered()
               ,took :: kz_term:api_ne_binary()
               ,kept = [] :: kz_term:ne_binaries()
               }).
-type state() :: #state{}.

%% Where the call is in being handed to another node (`ecallmgr_handover'):
%% not at all, offered and waiting for a node to take it, or moved to the
%% process at this address, which this one now only forwards to.
%%
%% `aliases' are the addresses the call was controlled at before this
%% process took it, on the nodes that handed it over, `ran' the commands
%% run since there was another process that could be sent them too, and
%% `took' the offer this process took the call under, and `kept' the last
%% offers it gave the call away under and kept it from, the latest first.
-type handover() :: 'undefined' |
                    {'offered', kz_term:ne_binary(), reference()} |
                    {'moved', kz_term:ne_binary()}.

-type error() :: map().

%% What a node that is draining its calls reports about one still in its
%% control: the application the media server is running for it, if any, and
%% how many commands wait behind that.
-type drain_info() :: #{call_id := kz_term:api_ne_binary()
                       ,node := atom()
                       ,current_app := kz_term:api_ne_binary()
                       ,queued := non_neg_integer()
                       ,is_call_up := boolean()
                       ,elapsed_s := non_neg_integer()
                       ,handover := 'undefined' | 'offered' | 'moved'
                       }.
-export_type([drain_info/0]).


%%%=============================================================================
%%% API
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc Starts the server
%% @end
%%------------------------------------------------------------------------------
-spec start_link(map()) -> kz_types:startlink_ret().
start_link(Map) ->
    proc_lib:start_link(?MODULE, 'init_control', [self(), Map]).

-spec stop(pid()) -> 'ok'.
stop(Srv) ->
    gen_server:cast(Srv, 'stop').

-spec callid(pid()) -> kz_term:ne_binary().
callid(Srv) ->
    gen_server:call(Srv, 'callid', ?MILLISECONDS_IN_SECOND).

-spec drain_info(pid()) -> drain_info().
drain_info(Srv) ->
    gen_server:call(Srv, 'drain_info', ?MILLISECONDS_IN_SECOND).

%% The same of many processes at once, in the order given, and `unknown' for
%% each that did not say within the second they all have: asked one after
%% the other, a hundred processes that are busy would take a hundred
%% seconds to not answer.
-spec drain_infos(kz_term:pids()) -> [drain_info() | 'unknown'].
drain_infos(Pids) ->
    Deadline = erlang:monotonic_time('millisecond') + ?MILLISECONDS_IN_SECOND,
    Requests = [gen_server:send_request(Pid, 'drain_info') || Pid <- Pids],
    [drain_info_response(Request, Deadline) || Request <- Requests].

-spec drain_info_response(gen_server:request_id(), integer()) -> drain_info() | 'unknown'.
drain_info_response(Request, Deadline) ->
    try gen_server:receive_response(Request, {'abs', Deadline}) of
        {'reply', #{}=Info} -> Info;
        _Other -> 'unknown'
    catch
        _E:_R -> 'unknown'
    end.

%% Asks the process to offer its call to another node. It says nothing
%% back: `drain_info/1' tells how far the call has got.
-spec handover(pid()) -> 'ok'.
handover(Srv) ->
    gen_server:cast(Srv, 'handover').

-spec node(pid()) -> kz_term:ne_binary().
node(Srv) ->
    gen_server:call(Srv, 'node', ?MILLISECONDS_IN_SECOND).

-spec hostname(pid()) -> binary().
hostname(Srv) ->
    Node = ?MODULE:node(Srv),
    case binary:split(kz_term:to_binary(Node), <<"@">>) of
        [_, Hostname] -> Hostname;
        Other -> Other
    end.

-spec queue_name(kz_term:api_pid()) -> kz_term:api_ne_binary().
queue_name('undefined') -> 'undefined';
queue_name(Srv) when is_pid(Srv) -> gen_server:call(Srv, 'queue_name', ?CALL_TIMEOUT);
queue_name(_) -> 'undefined'.

-spec other_legs(pid()) -> kz_term:ne_binaries().
other_legs(Srv) ->
    gen_server:call(Srv, 'other_legs', ?MILLISECONDS_IN_SECOND).

-spec update_node(atom(), kz_term:ne_binary() | kz_term:pids()) -> 'ok'.
update_node(Node, CallId) when is_binary(CallId) ->
    update_node(Node, gproc:lookup_pids({'p', 'l', {'call_control', CallId}}));
update_node(Node, Pids) when is_list(Pids) ->
    _ = [gen_server:cast(Srv, {'update_node', Node}) || Srv <- Pids],
    'ok'.

-spec control_procs(kz_term:ne_binary()) -> kz_term:pids().
control_procs(CallId) ->
    gproc:lookup_pids({'p', 'l', {'call_control', CallId}}).

-spec fs_nodeup(pid(), atom()) -> 'ok'.
fs_nodeup(Srv, Node) ->
    gen_server:cast(Srv, {'fs_nodeup', Node}).

-spec fs_nodedown(pid(), atom()) -> 'ok'.
fs_nodedown(Srv, Node) ->
    gen_server:cast(Srv, {'fs_nodedown', Node}).

%%%=============================================================================
%%% gen_server callbacks
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc Initializes the server.
%% @end
%%------------------------------------------------------------------------------
-spec init(list()) -> {'ok', state()}.
init(_) -> {'ok', #state{}}.

-spec init_control(pid() , map()) -> 'ok'.
init_control(Pid, #{handover := Offer
                   ,node := Node
                   ,call_id := CallId
                   ,control_q := ControlQ
                   ,channel := Channel
                   }) ->
    proc_lib:init_ack(Pid, {'ok', self()}),
    kz_amqp_channel:consumer_channel(Channel),
    bind(Node, CallId),
    %% From here the call's events and the commands sent to where it has
    %% been controlled collect in this process's mailbox, and are handled
    %% once the call is its own.
    case ecallmgr_handover_listener:answer_for(ecallmgr_handover:aliases(Offer)) of
        'ok' ->
            ecallmgr_handover:publish_ready(Offer, kapi:encode_pid(ControlQ)),
            await_commit(Offer, Node, ControlQ);
        {'error', _Reason} ->
            lager:info("not taking the call, its commands cannot be had here: ~p", [_Reason])
    end;
init_control(Pid, #{node := Node
                   ,call_id := CallId
                   ,callback := Fun
                   ,fetch_id := FetchId
                   ,control_q := ControlQ
                   ,channel := Channel
                   }=Payload) ->
    proc_lib:init_ack(Pid, {'ok', self()}),
    kz_amqp_channel:consumer_channel(Channel),
    bind(Node, CallId),
    try Fun(Payload) of
        {'ok', #{controller_q := ControllerQ
                ,initial_ccvs := CCVs
                }} ->
            TRef = erlang:send_after(?SANITY_CHECK_PERIOD, self(), 'sanity_check'),
            State = #state{node=Node
                          ,call_id=CallId
                          ,command_q=queue:new()
                          ,start_time=kz_time:start_time()
                          ,sanity_check_tref=TRef
                          ,fetch_id=FetchId
                          ,controller_q=ControllerQ
                          ,control_q=ControlQ
                          ,initial_ccvs=CCVs
                          ,is_node_up='true'
                          ,is_call_up='true'
                          },
            call_control_ready(State),
            gen_server:enter_loop(?MODULE, [], State);
        _Other -> lager:debug("callback doesn't want to proceed")
    catch
        _Ex:_Err:_Stacktrace ->
            kz_log:log_stacktrace(_Stacktrace),
            lager:debug("error running callback ~p : ~p", [_Ex, _Err])

    end;
init_control(Pid, #{node := Node
                   ,call_id := CallId
                   ,fetch_id := FetchId
                   ,controller_q := ControllerQ
                   ,control_q := ControlQ
                   ,initial_ccvs := CCVs
                   ,channel := Channel
                   }) ->
    proc_lib:init_ack(Pid, {'ok', self()}),
    kz_amqp_channel:consumer_channel(Channel),
    bind(Node, CallId),
    TRef = erlang:send_after(?SANITY_CHECK_PERIOD, self(), 'sanity_check'),
    State = #state{node=Node
                  ,call_id=CallId
                  ,command_q=queue:new()
                  ,start_time=kz_time:start_time()
                  ,sanity_check_tref=TRef
                  ,fetch_id=FetchId
                  ,controller_q=ControllerQ
                  ,control_q=ControlQ
                  ,initial_ccvs=CCVs
                  ,is_node_up='true'
                  ,is_call_up='true'
                  },
    call_control_ready(State),
    gen_server:enter_loop(?MODULE, [], State).

%% The process that controls the call goes on controlling it until it says
%% otherwise, so nothing is run here before it has.
-spec await_commit(kz_json:object(), atom(), kz_term:ne_binary()) -> 'ok'.
await_commit(Offer, Node, ControlQ) ->
    OfferId = ecallmgr_handover:offer_id(Offer),
    receive
        {'kapi', {{<<"callctl">>, _, _}, {'call_control', 'handover_commit'}, Commit}} ->
            case ecallmgr_handover:offer_id(Commit) of
                OfferId -> committed(Offer, Commit, Node, ControlQ);
                _Other -> await_commit(Offer, Node, ControlQ)
            end;
        {'kapi', {{<<"callctl">>, _, _}, {'call_control', 'handover_abort'}, _Abort}} ->
            lager:info("the call was not handed over after all")
    after ?HANDOVER_TIMEOUT ->
            lager:info("the call was not handed over in time")
    end.

-spec committed(kz_json:object(), kz_json:object(), atom(), kz_term:ne_binary()) -> 'ok'.
committed(Offer, Commit, Node, ControlQ) ->
    #{call_id := CommittedCallId
     ,fetch_id := CommittedFetchId
     ,command_q := Commands
     ,current_app := CurrentApp
     ,current_cmd := CurrentCmd
     ,current_cmd_uuid := CurrentCmdUUID
     ,event_uuids := EventUUIDs
     ,msg_id := MsgId
     ,other_legs := OtherLegs
     ,controller_q := ControllerQ
     ,initial_ccvs := CCVs
     ,ran := Ran
     } = ecallmgr_handover:snapshot(Commit),
    CallId = committed_call_id(Node, ecallmgr_handover:call_id(Offer), CommittedCallId),
    %% What the old process had when it let go: a call that is routed again
    %% while it is on offer has another by then.
    FetchId = case CommittedFetchId of
                  'undefined' -> ecallmgr_handover:fetch_id(Offer);
                  _ -> CommittedFetchId
              end,
    TRef = erlang:send_after(?SANITY_CHECK_PERIOD, self(), 'sanity_check'),
    State = #state{node=Node
                  ,call_id=CallId
                  ,command_q=queue:from_list(Commands)
                  ,current_app=CurrentApp
                  ,current_cmd=CurrentCmd
                  ,current_cmd_uuid=CurrentCmdUUID
                  ,event_uuids=EventUUIDs
                  ,msg_id=MsgId
                  ,other_legs=OtherLegs
                  ,start_time=kz_time:start_time()
                  ,sanity_check_tref=TRef
                  ,fetch_id=FetchId
                  ,controller_q=ControllerQ
                  ,control_q=ControlQ
                  ,initial_ccvs=CCVs
                  ,is_node_up='true'
                  ,is_call_up='true'
                  ,aliases=ecallmgr_handover:aliases(Offer)
                  ,ran=ecallmgr_handover:remember(Ran, #{})
                  ,took=ecallmgr_handover:offer_id(Offer)
                  },
    lager:info("took control of the call from ~s: ~s running, ~b command(s) waiting"
              ,[kz_json:get_value(<<"Node">>, Commit), CurrentApp, length(Commands)]
              ),
    %% The applications commanding the call hold the same fetch id, so they
    %% are not usurped, and are not told: the address they have still works.
    _ = is_binary(FetchId)
        andalso ecallmgr_usurp_monitor:register('usurp_control', CallId, FetchId),
    %% The process the call came from runs nothing until it hears this, and
    %% keeps the call if it does not.
    ecallmgr_handover:publish_taken(Offer),
    take_channels(State),
    ask_whether_kept(State),
    %% Nothing is running on the media server, so nothing will say when to
    %% run what is waiting.
    _ = CurrentCmdUUID =:= 'undefined'
        andalso (self() ! {'forward_queue', CallId}),
    gen_server:enter_loop(?MODULE, [], State).

%% The call the old process had when it let go, which is not the one it
%% offered if the channel was replaced meanwhile.
-spec committed_call_id(atom(), kz_term:ne_binary(), kz_term:api_ne_binary()) -> kz_term:ne_binary().
committed_call_id(_Node, CallId, 'undefined') -> CallId;
committed_call_id(_Node, CallId, CallId) -> CallId;
committed_call_id(Node, OfferedCallId, CallId) ->
    unbind(Node, OfferedCallId),
    bind(Node, CallId),
    CallId.

%% Has the media server name this node, and this process, on the call's
%% channel, and this node on the channels it is bridged to: the media server
%% copies these from one leg to the other at the next bridge. For the
%% process that takes a call, and for one that keeps a call it had given
%% away, which the process it gave it to may have named itself on.
-spec take_channels(state()) -> 'ok'.
take_channels(State) ->
    take_channels(State, 'undefined').

%% `Kept' are the offers a process that keeps its call gave it away under,
%% which it leaves on the channel for the processes that took the call.
-spec take_channels(state(), kz_term:ne_binaries() | 'undefined') -> 'ok'.
take_channels(#state{node=Node
                    ,call_id=CallId
                    ,control_q=ControlQ
                    ,other_legs=OtherLegs
                    }
             ,Kept
             ) ->
    Self = self(),
    Address = kapi:encode_pid(ControlQ),
    _ = kz_process:spawn(fun() ->
                                 _ = case Kept of
                                         [_|_] -> ecallmgr_handover:keep_control(Node, CallId, Address, Self, Kept);
                                         _None -> ecallmgr_handover:take_control(Node, CallId, Address, Self)
                                     end,
                                 lists:foreach(fun(Leg) -> ecallmgr_handover:take_events(Node, Leg) end
                                              ,ecallmgr_handover:legs(CallId, OtherLegs)
                                              )
                         end),
    'ok'.

%% A process that is given a call under an offer since given up on names
%% itself on the call's channel as soon as it has the call, then reads that
%% it is to let go, and leaves its name there. That can be after the
%% process that kept the call named itself, and after the process that took
%% the call when it was offered again did. By now it has happened if it was
%% going to, so the process that has the call names itself once more, with
%% the offers it kept the call from if it kept it. Not while the call
%% is on offer, when the process that takes it may be naming itself: an
%% offer is over in ?HANDOVER_TIMEOUT, one way or the other. And not once
%% the call has moved.
-spec name_again(state()) -> state().
name_again(#state{handover='undefined', kept=Kept}=State) ->
    lager:debug("naming this process on the call's channel again"),
    take_channels(State, Kept),
    State;
name_again(#state{handover={'offered', _OfferId, _TRef}}=State) ->
    _ = erlang:send_after(?MILLISECONDS_IN_SECOND, self(), 'handover_name_again'),
    State;
name_again(#state{handover={'moved', _To}}=State) ->
    State.

%% The process this call was taken from keeps it if it does not hear that
%% it was taken, and says so in a message that can be lost as well. It
%% also writes the offer on the call's channel, so the media server is
%% asked, once, after the old process has had time to give up.
%%
%% A call that was not kept is this process's, which names itself on the
%% channel a second time (`name_again/1'). Only then: a process that is to
%% let go of its call and named itself first would leave its name there,
%% after the process that has the call had named itself for the last time.
-spec ask_whether_kept(state()) -> 'ok'.
ask_whether_kept(#state{node=Node
                       ,call_id=CallId
                       ,took=OfferId
                       }) ->
    Self = self(),
    _ = kz_process:spawn(fun() ->
                                 timer:sleep(?HANDOVER_KEPT_AFTER),
                                 Self ! case ecallmgr_handover:was_kept(Node, CallId, OfferId) of
                                            'true' -> {'handover_kept', OfferId};
                                            'false' -> 'handover_name_again'
                                        end
                         end),
    'ok'.

%%------------------------------------------------------------------------------
%% @doc Handling call messages.
%% @end
%%------------------------------------------------------------------------------
-spec handle_call(any(), kz_term:pid_ref(), state()) -> kz_types:handle_call_ret_state(state()).
handle_call('node', _From, #state{node=Node}=State) ->
    {'reply', Node, State};
handle_call('queue_name', _From, #state{control_q=Q}=State) ->
    {'reply', kapi:encode_pid(Q), State};
handle_call('callid', _From, #state{call_id=CallId}=State) ->
    {'reply', CallId, State};
handle_call('other_legs', _From, #state{other_legs=Legs}=State) ->
    {'reply', Legs, State};
handle_call('drain_info', _From, #state{node=Node
                                       ,call_id=CallId
                                       ,command_q=CommandQ
                                       ,current_app=CurrentApp
                                       ,start_time=StartTime
                                       ,is_call_up=IsCallUp
                                       ,handover=Handover
                                       }=State) ->
    Info = #{call_id => CallId
            ,node => Node
            ,current_app => CurrentApp
            ,queued => queue:len(CommandQ)
            ,is_call_up => IsCallUp
            ,elapsed_s => kz_time:elapsed_s(StartTime)
            ,handover => handover_state(Handover)
            },
    {'reply', Info, State};
handle_call(_Request, _From, State) ->
    {'reply', {'error', 'not_implemented'}, State}.

%%------------------------------------------------------------------------------
%% @doc Handling cast messages.
%% @end
%%------------------------------------------------------------------------------
-spec handle_cast(any(), state()) -> kz_types:handle_cast_ret_state(state()).
handle_cast({'replace_channel', Channel}, State) ->
    _ = kz_amqp_channel:consumer_channel(Channel),
    {'noreply', State};
handle_cast('stop', State) ->
    {'stop', 'normal', State};
handle_cast({'update_node', Node}, #state{node=OldNode}=State) ->
    lager:debug("channel has moved from ~s to ~s", [OldNode, Node]),
    {'noreply', State#state{node=Node}};
handle_cast({'dialplan', JObj}, State) ->
    handle_cast({'dialplan', JObj, 'undefined'}, State);
handle_cast({'dialplan', JObj, Key}, #state{handover={'moved', To}}=State) ->
    ecallmgr_handover:publish_command(To, forwarded_key(Key, JObj), JObj),
    {'noreply', State};
handle_cast({'dialplan', JObj, 'undefined'}, State) ->
    {'noreply', handle_dialplan(JObj, State)};
handle_cast({'dialplan', JObj, Key}, #state{ran=Ran}=State) ->
    case ecallmgr_handover:is_remembered(Key, Ran) of
        'true' ->
            lager:debug("command ~s was already run", [kz_api:msg_id(JObj)]),
            {'noreply', State};
        'false' ->
            {'noreply', handle_dialplan(JObj, State#state{ran=ecallmgr_handover:remember(Key, Ran)})}
    end;
handle_cast('handover', #state{handover='undefined'
                              ,is_call_up='true'
                              ,is_node_up='true'
                              ,control_q=ControlQ
                              }=State) when is_binary(ControlQ) ->
    {'noreply', offer(State)};
handle_cast('handover', State) ->
    {'noreply', State};
handle_cast(_Msg, #state{handover={'moved', _To}}=State) ->
    {'noreply', State};
handle_cast({'fs_nodedown', Node}, #state{node=Node
                                         ,is_node_up='true'
                                         }=State) ->
    lager:debug("lost connection to media node ~s", [Node]),
    TRef = erlang:send_after(?MAX_TIMEOUT_FOR_NODE_RESTART, self(), 'nodedown_restart_exceeded'),
    {'noreply', State#state{is_node_up='false'
                           ,node_down_tref=TRef
                           }};
handle_cast({'fs_nodeup', Node}, #state{node=Node
                                       ,call_id=CallId
                                       ,is_node_up='false'
                                       ,node_down_tref=TRef
                                       }=State) ->
    lager:debug("regained connection to media node ~s", [Node]),
    _ = (catch erlang:cancel_timer(TRef)),
    _ = timer:sleep(100 + rand:uniform(1400)),
    case freeswitch:api(Node, 'uuid_exists', CallId) of
        {'ok', <<"true">>} ->
            {'noreply', force_queue_advance(State#state{is_node_up='true'})};
        _Else ->
            {'noreply', handle_channel_destroyed(State)}
    end;
handle_cast(_, State) ->
    {'noreply', State}.

%%------------------------------------------------------------------------------
%% @doc Handling all non call/cast messages.
%% @end
%%------------------------------------------------------------------------------
-spec handle_info(any(), state()) -> kz_types:handle_info_ret_state(state()).
handle_info({'call_control', JObj}, State) ->
    {'noreply', handle_call_control('undefined', JObj, State)};
handle_info({'kapi', {{<<"callctl">>, _, _}, {'call_control', 'handover_abort'}, Abort}}
           ,#state{took=OfferId}=State
           ) when is_binary(OfferId) ->
    %% The process this call was taken from did not hear that it was, and
    %% has kept it: it runs the call's commands, so this one must not.
    case ecallmgr_handover:offer_id(Abort) of
        OfferId ->
            lager:warning("the call was kept by ~s, which did not hear it was taken: letting go of it"
                         ,[kz_json:get_value(<<"Node">>, Abort)]
                         ),
            {'stop', 'normal', State};
        _Other ->
            {'noreply', State}
    end;
handle_info({'handover_kept', OfferId}, #state{took=OfferId}=State) ->
    %% The same, read from the call's channel: the message that said so
    %% did not arrive.
    lager:warning("the call was kept by the process it was taken from, says its channel: letting go of it"),
    {'stop', 'normal', State};
handle_info({'handover_kept', _OfferId}, State) ->
    {'noreply', State};
handle_info('handover_name_again', State) ->
    {'noreply', name_again(State)};
handle_info({'kapi', {{<<"callctl">>, _, _}, {'call_control', 'handover_event'}, JObj}}, State) ->
    %% One the process this call was taken from heard after it let go. If
    %% this process heard it as well, or the call has moved on from here,
    %% it is handled as any of the call's events is.
    case ecallmgr_handover:forwarded_event(JObj) of
        'undefined' -> {'noreply', State};
        Event -> handle_info({'event', kz_call_event:call_id(Event), Event}, State)
    end;
handle_info({'kapi', {{<<"callctl">>, _, {Basic, _Deliver}}, _, JObj}}, State) ->
    {'noreply', handle_call_control(Basic, JObj, State)};
handle_info({'kapi', _}, State) ->
    {'noreply', State};
handle_info({'handover_alias', Basic, JObj}, State) ->
    %% Sent to an address the call was controlled at, on a node that handed
    %% it over. What the nodes said to each other there was for the process
    %% that had the address.
    case ecallmgr_handover:type(JObj) of
        'undefined' -> {'noreply', handle_call_control(Basic, JObj, State)};
        _Type -> {'noreply', State}
    end;
handle_info({'handover_timeout', OfferId}, #state{handover={'offered', OfferId, _TRef}}=State) ->
    lager:info("no node took the call"),
    {'noreply', State#state{handover='undefined'}};
handle_info({'handover_timeout', _OfferId}, State) ->
    {'noreply', State};
handle_info(Info, #state{handover={'moved', _To}}=State) ->
    handle_info_moved(Info, State);
handle_info({'event', CallId, JObj}, #state{call_id=CallId}=State) ->
    handle_event_info(CallId, JObj, State);
handle_info({'event', _CallId, _JObj}, State) ->
    lager:debug("not handling ~s : ~s", [_CallId, kz_api:event_name(_JObj)]),
    {'noreply', State};
handle_info({'usurp_control', CallId, FetchId, _JObj}, #state{call_id = CallId
                                                             ,fetch_id = FetchId
                                                             } = State) ->
    {'noreply', State};
handle_info({'usurp_control', CallId, _FetchId, _JObj}, #state{call_id = CallId} = State) ->
    lager:debug("the call has been usurped by an external process"),
    {'stop', 'normal', State};
handle_info({'usurp_control', _CallId, _FetchId, _JObj}, State) ->
    {'noreply', State};
handle_info({'force_queue_advance', CallId}, #state{call_id=CallId}=State) ->
    {'noreply', advance_queue('force_queue_advance', State)};
handle_info({'force_queue_advance', _}, State) ->
    {'noreply', State};
handle_info({'forward_queue', CallId}, #state{call_id=CallId}=State) ->
    {'noreply', advance_queue('forward_queue', State)};
handle_info('keep_alive_expired', State) ->
    lager:debug("no new commands received after channel destruction, our job here is done"),
    {'stop', 'normal', State};
handle_info('sanity_check', #state{call_id=CallId}=State) ->
    case ecallmgr_fs_channel:exists(CallId) of
        'true' ->
            lager:debug("listener passed sanity check, call is still up"),
            TRef = erlang:send_after(?SANITY_CHECK_PERIOD, self(), 'sanity_check'),
            {'noreply', State#state{sanity_check_tref=TRef}};
        'false' ->
            lager:debug("call uuid does not exist, executing post-hangup events and terminating"),
            {'noreply', handle_channel_destroyed(State)}
    end;
handle_info('nodedown_restart_exceeded', #state{is_node_up='false'}=State) ->
    lager:debug("we have not received a node up in time, assuming down for good for this call", []),
    {'noreply', handle_channel_destroyed(State)};
handle_info({'switch_reply', _}, State) ->
    {'noreply', State};
handle_info({'switch_reply', _, _}, State) ->
    {'noreply', State};
handle_info({'route_resp', _, _}, State) ->
    {'noreply', State};
handle_info(_Msg, State) ->
    lager:debug("unhandled message: ~p", [_Msg]),
    {'noreply', State}.

%% What this process sends itself to run the next command: the one running
%% has finished, or is to be left to finish on its own. Its completion, if
%% it has one, is not waited for then.
-spec advance_queue('force_queue_advance' | 'forward_queue', state()) -> state().
advance_queue(How, #state{current_cmd_uuid='undefined'}=State) ->
    advance(How, State);
advance_queue(How, #state{current_cmd_uuid=EventUUID
                         ,event_uuids=EventUUIDs
                         }=State) ->
    advance(How, State#state{event_uuids=[EventUUID | EventUUIDs]}).

-spec advance('force_queue_advance' | 'forward_queue', state()) -> state().
advance('force_queue_advance', State) -> force_queue_advance(State);
advance('forward_queue', State) -> forward_queue(State).

%% What this process has sent itself and not yet read when the call is
%% given away: the advances above, and the commands it was sent, which it
%% passes to itself as casts (`handle_command/2'). Those are behind the
%% node's answer in the mailbox, though they reached this process before it.
%%
%% The snapshot would leave them out. After the call has moved this process
%% reads an advance to no effect, and forwards a command behind the ones the
%% new process has had direct since it answered for this process's address:
%% a flush sent before a connect would break into the connect. So they are
%% acted on first, in the order they were sent, and the snapshot has what
%% they did. One sent while they are, such as the advance a command that
%% finishes as soon as it runs sends, is read here too.
-spec catch_up(state()) -> state().
catch_up(#state{call_id=CallId}=State) ->
    receive
        {'force_queue_advance', CallId} -> catch_up(advance_queue('force_queue_advance', State));
        {'forward_queue', CallId} -> catch_up(advance_queue('forward_queue', State));
        {'$gen_cast', {'dialplan', _JObj}=Dialplan} -> catch_up(cast_now(Dialplan, State));
        {'$gen_cast', {'dialplan', _JObj, _Key}=Dialplan} -> catch_up(cast_now(Dialplan, State))
    after 0 -> State
    end.

-spec cast_now(tuple(), state()) -> state().
cast_now(Dialplan, State) ->
    {'noreply', State1} = handle_cast(Dialplan, State),
    State1.

%%------------------------------------------------------------------------------
%% @doc Allows listener to pass options to handlers.
%% @end
%%------------------------------------------------------------------------------
-spec handle_call_control(any(), kz_json:object(), state()) -> state().
handle_call_control(Basic, JObj, State) ->
    case ecallmgr_handover:type(JObj) of
        'undefined' ->
            handle_command(command_key(Basic, JObj, State), JObj),
            State;
        'command' ->
            %% One the process this call was taken from was sent.
            _ = case ecallmgr_handover:forwarded(JObj) of
                    'undefined' -> 'ok';
                    Command -> handle_command(ecallmgr_handover:forwarded_key(JObj), Command)
                end,
            State;
        'ready' ->
            handle_handover_ready(JObj, State);
        _Type ->
            State
    end.

-spec handle_command(ecallmgr_handover:key() | 'undefined', kz_json:object()) -> 'ok'.
handle_command(Key, JObj) ->
    case kz_api:event_type(JObj) of
        {<<"call">>, <<"command">>} ->
            gen_server:cast(self(), {'dialplan', JObj, Key});
        {<<"conference">>, <<"command">>} ->
            gen_server:cast(self(), {'dialplan', JObj, Key});
        {_Category, _Event} ->
            lager:debug_unsafe("event ~s : ~s not handled : ~s"
                              ,[_Category, _Event, kz_json:encode(JObj)]
                              )
    end.

%% What a command is known by, for a call that another process is, was or
%% may be sent the same commands for. A call that was never handed over, or
%% offered, has no such process, and its commands need no telling apart.
-spec command_key(any(), kz_json:object(), state()) -> ecallmgr_handover:key() | 'undefined'.
command_key(_Basic, _JObj, #state{handover='undefined', aliases=[]}) -> 'undefined';
command_key(Basic, JObj, _State) -> ecallmgr_handover:key(Basic, JObj).

-spec forwarded_key(ecallmgr_handover:key() | 'undefined', kz_json:object()) -> ecallmgr_handover:key().
forwarded_key('undefined', JObj) -> ecallmgr_handover:key('undefined', JObj);
forwarded_key(Key, _JObj) -> Key.

%%------------------------------------------------------------------------------
%% @doc Offers the call to the nodes that are in service. The call goes on
%% being controlled here until one says it is ready for it.
%% @end
%%------------------------------------------------------------------------------
-spec offer(state()) -> state().
offer(#state{node=Node
            ,call_id=CallId
            ,fetch_id=FetchId
            ,control_q=ControlQ
            ,aliases=Aliases
            }=State) ->
    OfferId = kz_binary:rand_hex(8),
    lager:info("offering the call to another node (~s)", [OfferId]),
    ecallmgr_handover:publish_offer([{'offer_id', OfferId}
                                    ,{'call_id', CallId}
                                    ,{'node', Node}
                                    ,{'fetch_id', FetchId}
                                    ,{'reply_to', kapi:encode_pid(ControlQ)}
                                    ,{'aliases', [ecallmgr_handover:alias(ControlQ, self()) | Aliases]}
                                    ]),
    TRef = erlang:send_after(?HANDOVER_TIMEOUT, self(), {'handover_timeout', OfferId}),
    State#state{handover={'offered', OfferId, TRef}}.

%% A node has a process waiting for the call. If the call is still on offer
%% it is given everything, and once that process says it has the call this
%% one runs nothing more. If it does not say, the call stays here.
-spec handle_handover_ready(kz_json:object(), state()) -> state().
handle_handover_ready(Ready, #state{handover={'offered', OfferId, TRef}
                                   ,is_call_up='true'
                                   }=State0) ->
    case {ecallmgr_handover:offer_id(Ready), ecallmgr_handover:control_queue(Ready)} of
        {OfferId, <<To/binary>>} ->
            _ = erlang:cancel_timer(TRef),
            State = catch_up(State0),
            ecallmgr_handover:publish_commit(To, OfferId, snapshot(State)),
            Deadline = erlang:monotonic_time('millisecond') + ?HANDOVER_TAKEN_TIMEOUT,
            case await_taken(OfferId, Deadline) of
                'true' ->
                    cancel_timers(State),
                    lager:info("control of the call has moved to ~s on ~s", [To, kz_json:get_value(<<"Node">>, Ready)]),
                    State#state{handover={'moved', To}};
                'false' ->
                    lager:warning("~s on ~s did not say it has the call: keeping it"
                                 ,[To, kz_json:get_value(<<"Node">>, Ready)]
                                 ),
                    ecallmgr_handover:publish_abort(To, OfferId),
                    Kept = ecallmgr_handover:kept(OfferId, State#state.kept),
                    take_channels(State, Kept),
                    _ = erlang:send_after(?HANDOVER_NAME_AGAIN, self(), 'handover_name_again'),
                    State#state{handover='undefined', kept=Kept}
            end;
        _Else ->
            refuse_handover(Ready),
            State0
    end;
handle_handover_ready(Ready, State) ->
    refuse_handover(Ready),
    State.

%% Whether the process the call was given to says it has it, in time. What
%% else arrives meanwhile stays in the mailbox, in the order it came: this
%% process forwards it if the call has moved, and acts on it if not.
-spec await_taken(kz_term:ne_binary(), integer()) -> boolean().
await_taken(OfferId, Deadline) ->
    Wait = max(0, Deadline - erlang:monotonic_time('millisecond')),
    receive
        {'kapi', {{<<"callctl">>, _, _}, {'call_control', 'handover_taken'}, Taken}} ->
            case ecallmgr_handover:offer_id(Taken) of
                OfferId -> 'true';
                _Other -> await_taken(OfferId, Deadline)
            end
    after Wait -> 'false'
    end.

-spec refuse_handover(kz_json:object()) -> 'ok'.
refuse_handover(Ready) ->
    case ecallmgr_handover:control_queue(Ready) of
        'undefined' -> 'ok';
        To ->
            lager:debug("the call is not on offer, refusing ~s", [To]),
            ecallmgr_handover:publish_abort(To, ecallmgr_handover:offer_id(Ready))
    end.

-spec snapshot(state()) -> ecallmgr_handover:snapshot().
snapshot(#state{call_id=CallId
               ,fetch_id=FetchId
               ,command_q=CommandQ
               ,current_app=CurrentApp
               ,current_cmd=CurrentCmd
               ,current_cmd_uuid=CurrentCmdUUID
               ,event_uuids=EventUUIDs
               ,msg_id=MsgId
               ,other_legs=OtherLegs
               ,controller_q=ControllerQ
               ,initial_ccvs=CCVs
               ,ran=Ran
               }) ->
    #{call_id => CallId
     ,fetch_id => FetchId
     ,command_q => queue:to_list(CommandQ)
     ,current_app => CurrentApp
     ,current_cmd => CurrentCmd
     ,current_cmd_uuid => CurrentCmdUUID
     ,event_uuids => EventUUIDs
     ,msg_id => MsgId
     ,other_legs => OtherLegs
     ,controller_q => ControllerQ
     ,initial_ccvs => CCVs
     ,ran => maps:keys(Ran)
     }.

-spec handover_state(handover()) -> 'undefined' | 'offered' | 'moved'.
handover_state('undefined') -> 'undefined';
handover_state({'offered', _OfferId, _TRef}) -> 'offered';
handover_state({'moved', _To}) -> 'moved'.

%% The call is controlled on another node. Commands sent here are forwarded
%% as they arrive (`handle_cast'), and nothing else that happens to the call
%% is this process's to act on: it stays to forward, and goes with the call.
%%
%% Each node hears of the call's events on its own, and the node that took
%% the call may have heard an event before the new process listened for it,
%% while this node had not yet when this process let go. Then only this
%% process hears it. Two such events matter, and are forwarded too: a
%% command finishing, which the new process would otherwise wait for as long
%% as the call lasts, and the call's channel being replaced, without which
%% the new process would go on controlling a channel that has gone. A copy
%% the new process heard as well changes nothing: the completion is of a
%% command it no longer waits on, and the replacement is of a channel it
%% no longer controls.
-spec handle_info_moved(any(), state()) -> kz_types:handle_info_ret_state(state()).
handle_info_moved({'event', CallId, JObj}, #state{call_id=CallId
                                                 ,handover={'moved', To}
                                                 }=State) ->
    case kz_call_event:event_name(JObj) of
        <<"CHANNEL_DESTROY">> ->
            lager:debug("the call has ended, nothing more to forward"),
            {'stop', 'normal', State};
        Forwarded when Forwarded =:= <<"CHANNEL_EXECUTE_COMPLETE">>;
                       Forwarded =:= <<"CHANNEL_REPLACED">> ->
            ecallmgr_handover:publish_event(To, JObj),
            {'noreply', State};
        _Else ->
            {'noreply', State}
    end;
handle_info_moved({'usurp_control', CallId, FetchId, _JObj}, #state{call_id=CallId
                                                                   ,fetch_id=FetchId
                                                                   }=State) ->
    {'noreply', State};
handle_info_moved({'usurp_control', CallId, _FetchId, _JObj}, #state{call_id=CallId}=State) ->
    lager:debug("the call has been usurped by an external process"),
    {'stop', 'normal', State};
handle_info_moved(_Info, State) ->
    {'noreply', State}.

%%------------------------------------------------------------------------------
%% @doc This function is called by a `gen_listener' when it is about to
%% terminate. It should be the opposite of `Module:init/1' and do any
%% necessary cleaning up. When it returns, the `gen_listener' terminates
%% with Reason. The return value is ignored.
%%
%% @end
%%------------------------------------------------------------------------------
-spec terminate(any(), state()) -> 'ok'.
terminate(_Reason, #state{start_time=StartTime}=State) ->
    cancel_timers(State),
    lager:debug("control queue was up for ~p microseconds", [kz_time:elapsed_us(StartTime)]).

%%------------------------------------------------------------------------------
%% @doc Convert process state when code is changed.
%% @end
%%------------------------------------------------------------------------------
-spec code_change(any(), state(), any()) -> {'ok', state()}.
code_change(_OldVsn, State, _Extra) ->
    {'ok', State}.

%%%=============================================================================
%%% Internal functions
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec call_control_ready(state()) -> 'ok'.
call_control_ready(#state{controller_q='undefined'}) -> 'ok';
call_control_ready(State) ->
    publish_route_win(State),
    publish_usurp(State).

-spec publish_usurp(state()) -> 'ok'.
publish_usurp(#state{call_id=CallId
                    ,fetch_id=FetchId
                    ,node=Node
                    }) ->
    publish_usurp(CallId, FetchId, Node).

-spec publish_usurp(kz_term:ne_binary(), kz_term:ne_binary(), atom()) -> 'ok'.
publish_usurp(CallId, FetchId, Node) ->
    Usurp = [{<<"Call-ID">>, CallId}
            ,{<<"Fetch-ID">>, FetchId}
            ,{<<"Reason">>, <<"Route-Win">>}
            ,{<<"Media-Node">>, kz_term:to_binary(Node)}
            | kz_api:default_headers(?APP_NAME, ?APP_VERSION)
            ],
    lager:debug("sending control usurp for fetch-id ~s(~s)", [FetchId, CallId]),
    kapi_call:publish_usurp_control(CallId, Usurp),
    ecallmgr_usurp_monitor:register('usurp_control', CallId, FetchId).

-spec publish_route_win(state()) -> 'ok'.
publish_route_win(#state{call_id=CallId
                        ,controller_q=ControllerQ
                        ,control_q=Q
                        ,initial_ccvs=CCVs
                        }) ->

    Win = [{<<"Msg-ID">>, CallId}
          ,{<<"Call-ID">>, CallId}
          ,{<<"Control-Queue">>, kapi:encode_pid(Q)}
          ,{<<"Custom-Channel-Vars">>, CCVs}
          | kz_api:default_headers(Q, <<"dialplan">>, <<"route_win">>, ?APP_NAME, ?APP_VERSION)
          ],
    lager:debug("sending route_win to ~s", [ControllerQ]),
    kapi_route:publish_win(ControllerQ, Win).


%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec forward_queue(state()) -> state().
forward_queue(#state{call_id = CallId
                    ,is_node_up = IsNodeUp
                    ,is_call_up = CallUp
                    ,command_q = CmdQ
                    ,node = Node
                    }=State) ->
    case IsNodeUp
        andalso queue:out(CmdQ)
    of
        'false' ->
            %% if the node is down, don't inject the next FS event
            lager:debug("not continuing until the media node becomes available"),
            State#state{current_app='undefined', current_cmd_uuid='undefined'};
        {'empty', _} ->
            lager:debug("no call commands remain queued, hibernating"),
            State#state{current_app='undefined', current_cmd_uuid='undefined'};
        {{'value', Cmd}, CmdQ1} ->
            AppName = kapi_dialplan:application_name(Cmd),
            MsgId = kz_api:msg_id(Cmd),
            case CallUp
                andalso execute_control_request(Cmd, State)
            of
                'false' ->
                    lager:debug("command '~s' is not valid after hangup, skipping ~s", [AppName, MsgId]),
                    send_error_resp(Node, CallId, Cmd, 'DOWN'),
                    self() ! {'forward_queue', CallId},
                    State#state{command_q=CmdQ1
                               ,current_app=AppName
                               ,current_cmd_uuid = 'undefined'
                               ,current_cmd=Cmd
                               ,msg_id=MsgId
                               };
                {'error', Error} ->
                    lager:debug("command '~s' returned an error ~p : ~s", [AppName, Error, MsgId]),
                    send_error_resp(Node, CallId, Cmd, Error),
                    self() ! {'forward_queue', CallId},
                    State#state{command_q=CmdQ1
                               ,current_app=AppName
                               ,current_cmd_uuid = 'undefined'
                               ,current_cmd=Cmd
                               ,msg_id=MsgId
                               };
                'ok' ->
                    self() ! {'forward_queue', CallId},
                    lager:debug("command ~s execute complete : ~s", [AppName, MsgId]),
                    State#state{command_q=CmdQ1
                               ,current_app=AppName
                               ,current_cmd_uuid = 'undefined'
                               ,current_cmd=Cmd
                               ,msg_id=MsgId
                               };
                {'ok', EventUUID} ->
                    lager:debug("command ~s queued for completion : ~s => ~s", [AppName, MsgId, EventUUID]),
                    State#state{command_q=CmdQ1
                               ,current_app=AppName
                               ,current_cmd=Cmd
                               ,current_cmd_uuid=EventUUID
                               ,msg_id=MsgId
                               }
            end
    end.

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec force_queue_advance(state()) -> state().
force_queue_advance(#state{current_cmd_uuid='undefined'}=State) ->
    forward_queue(State);
force_queue_advance(#state{current_app=CurrApp
                          ,current_cmd_uuid=CurrUUID
                          }=State) ->
    lager:debug("received control queue unconditional advance, skipping wait for command completion of '~s : ~s'"
               ,[CurrApp, CurrUUID]
               ),
    forward_queue(State).

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec handle_channel_destroyed(state()) -> state().
handle_channel_destroyed(#state{sanity_check_tref=SCTRef
                               ,current_app=CurrentApp
                               ,current_cmd=CurrentCmd
                               ,current_cmd_uuid=EventUUID
                               ,call_id=CallId
                               ,node=Node
                               }=State
                        ) ->
    lager:debug("our channel has been destroyed, executing any post-hangup commands"),
    %% if our sanity check timer is running stop it, it will always return false
    %% now that the channel is gone
    catch (erlang:cancel_timer(SCTRef)),

    %% if the current application can not be run without a channel and we have received the
    %% channel_destroy (the last event we will ever receive from freeswitch for this call)
    %% then create an error and force advance. This will happen with dialplan actions that
    %% have not been executed on freeswitch but were already queued (for example in xferext).
    %% Commonly events like masquerade, noop, etc

    _ = case CurrentApp =:= 'undefined'
            andalso EventUUID =:= 'undefined'
        of
            'true' -> 'ok';
            'false' when CurrentApp =:= <<"bridge">> ->
                self() ! {'force_queue_advance', CallId};
            'false' ->
                send_error_resp(Node, CallId, CurrentCmd, 'DOWN'),
                self() ! {'force_queue_advance', CallId}
        end,
    State#state{keep_alive_ref=get_keep_alive_ref(State#state{is_call_up='false'})
               ,is_call_up='false'
               ,is_node_up='true'
               }.

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec handle_execute_complete(kz_term:api_binary(), kz_term:api_binary(), kz_json:object(), state()) -> state().
handle_execute_complete(_AppName, <<"null">>, _JObj, State) ->
    lager:debug_unsafe("ignoring ~s completion", [_AppName]),
    State;
handle_execute_complete('undefined', _, _JObj, State) ->
    %% lager:debug_unsafe("call control received undefined : ~s", [kz_json:encode(_JObj)]),
    State;
handle_execute_complete(_, 'undefined', _JObj, State) ->
    %% lager:debug_unsafe("call control received undefined : ~s", [kz_json:encode(_JObj)]),
    State;
handle_execute_complete(_AppName, EventUUID, _JObj, #state{current_cmd_uuid='undefined'
                                                          ,event_uuids=EventUUIDs
                                                          }=State) ->
    case lists:member(EventUUID, EventUUIDs) of
        'true' -> State#state{event_uuids=lists:delete(EventUUID, EventUUIDs)};
        'false' ->
            lager:debug("execute complete not handled : ~s:~s", [_AppName, EventUUID]),
            State
    end;
handle_execute_complete(AppName, EventUUID, JObj, #state{current_app=AppName
                                                        ,current_cmd_uuid=EventUUID
                                                        }=State) ->
    lager:debug("~s execute complete, advancing control queue : ~s", [AppName, EventUUID]),
    handle_execute_complete(AppName, JObj, State);
handle_execute_complete(AppName, EventUUID, JObj, #state{current_app=CurrApp
                                                        ,current_cmd_uuid=EventUUID
                                                        }=State) ->
    RawAppName = kz_json:get_ne_binary_value(<<"Raw-Application-Name">>, JObj, AppName),
    lager:debug("converting app name ~s for ~s", [CurrApp, RawAppName]),
    CurrentAppNames = ecallmgr_util:convert_kazoo_app_name(CurrApp),
    case lists:member(RawAppName, CurrentAppNames) of
        'true' -> handle_execute_complete(CurrApp, EventUUID, JObj, State);
        'false' ->
            lager:warning("couldn't translate the app name ~s for ~s", [CurrApp, RawAppName]),
            State
    end;
handle_execute_complete(_AppName, _EventUUID, _JObj, #state{current_app=_CurrApp
                                                           ,current_cmd_uuid=__EventUUID
                                                           }=State) ->
    State.

handle_execute_complete(AppName, JObj, State) ->
    Routines = [fun handle_execute_complete_error/2
               ,fun handle_playback_complete/3
               ,fun forward_queue/1
               ],
    lists:foldl(handle_execute_complete_fun(AppName, JObj), State, Routines).

handle_execute_complete_fun(AppName, JObj) ->
    fun(F, State) when is_function(F, 1) ->
            F(State);
       (F, State) when is_function(F, 2) ->
            F(JObj, State);
       (F, State) when is_function(F, 3) ->
            F(AppName, JObj, State)
    end.

-spec play_apps() -> kz_term:ne_binaries().
play_apps() -> [<<"play">>
               ,<<"playback">>
               ,<<"tts">>
               ].

-spec is_play_app(kz_term:ne_binary()) -> boolean().
is_play_app(AppName) -> lists:member(AppName, play_apps()).

-spec handle_playback_complete(kz_term:ne_binary(), kz_json:object(), state()) -> state().
handle_playback_complete(AppName, JObj, State) ->
    case is_play_app(AppName) of
        'true' -> handle_playback_flush(AppName, JObj, State);
        'false' -> State
    end.

-spec handle_playback_flush(kz_term:ne_binary(), kz_json:object(), state()) -> state().
handle_playback_flush(AppName, JObj, #state{command_q=CmdQ}=State) ->
    lager:debug("~s finished, checking for group-id/DTMF termination", [AppName]),
    case kz_json:get_ne_binary_value(<<"DTMF-Digit">>, JObj) of
        'undefined' -> State;
        _DTMF ->
            GroupId = kz_json:get_ne_binary_value(<<"Group-ID">>, JObj),
            lager:debug("DTMF ~s terminated playback, flushing all with group id ~s"
                       ,[_DTMF, GroupId]
                       ),
            State#state{command_q=flush_group_id(CmdQ, GroupId, AppName)}
    end.

-spec flush_group_id(queue:queue(), kz_term:api_binary(), kz_term:ne_binary()) -> queue:queue().
flush_group_id(CmdQ, 'undefined', _) -> CmdQ;
flush_group_id(CmdQ, GroupId, AppName) ->
    lager:debug("filtering commands ~s for group-id ~s", [AppName, GroupId]),
    Filter = kz_json:from_list([{<<"Application-Name">>, AppName}
                               ,{<<"Group-ID">>, GroupId}
                               ,{<<"Fields">>, kz_json:from_list([{<<"Group-ID">>, GroupId}])}
                               ]),
    maybe_filter_queue([Filter], CmdQ).


execute_complete_error_message(JObj) ->
    kz_call_event:application_error_message(JObj, <<"unspecified error">>).

execute_complete_error(JObj, #state{current_cmd=Cmd
                                   ,call_id = CallId
                                   }) ->
    AppName = kapi_dialplan:application_name(Cmd),
    Msg = <<"Could not execute dialplan action: ", AppName/binary>>,
    Error = execute_complete_error_message(JObj),
    ChannelState = kz_call_event:channel_state(JObj),
    CallState = kz_call_event:channel_call_state(JObj),
    #{cmd => Cmd
     ,msg => Msg
     ,error => Error
     ,call_state => CallState
     ,channel_state => ChannelState
     ,call_id => CallId
     }.

execute_complete_has_error(JObj) ->
    kz_call_event:application_response(JObj) =:= <<"ERROR">>
        orelse kz_call_event:application_error_message(JObj) =/= 'undefined'.

handle_execute_complete_error(JObj, State) ->
    handle_execute_complete_error(execute_complete_has_error(JObj), JObj, State).

handle_execute_complete_error('true', JObj, State) ->
    Reply = execute_complete_error(JObj, State),
    publish_error_resp(Reply),
    State;
handle_execute_complete_error('false', _JObj, State) ->
    State.

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec handle_sofia_replaced(kz_term:ne_binary(), state()) -> state().
handle_sofia_replaced(<<CallId/binary>>, #state{call_id=CallId}=State) ->
    lager:debug("call id hasn't changed, no replacement necessary"),
    State;
handle_sofia_replaced(<<ReplacedBy/binary>>
                     ,#state{node=Node
                            ,call_id=CallId
                            ,command_q=CommandQ
                            }=State
                     )->
    lager:debug("channel replaced by ~s in ~s", [ReplacedBy, Node]),
    unbind(Node, CallId),
    bind(Node, ReplacedBy),
    lager:info("...call id updated, continuing post-transfer"),
    set_control_info(ReplacedBy, State),

    Commands = [kz_json:set_value(<<"Call-ID">>, ReplacedBy, JObj)
                || JObj <- queue:to_list(CommandQ)
               ],
    force_queue_advance(State#state{call_id = ReplacedBy
                                   ,command_q=queue:from_list(Commands)
                                   }).

-spec set_control_info(kz_term:ne_binary(), state()) -> 'ok'.
set_control_info(UUID, #state{node=Node
                             ,fetch_id=FetchId
                             ,control_q=ControlQ
                             })->
    Cmd = 'kz_uuid_setvar_multi_encoded',
    Arg = list_to_binary([UUID
                         ," ^^;Call-Control-Queue=", kapi:encode_pid(ControlQ)
                         ,";Call-Control-PID=", kz_term:to_binary(self())
                         ,";ecallmgr_Ecallmgr-Node=", kz_term:to_binary(node())
                         ,";Call-Control-Node=", kz_term:to_binary(node())
                         ,";Fetch-UUID=", FetchId
                         ,";hangup_after_bridge=true"
                         ]),
    defer_set_control_info(Node, Cmd, Arg).

-spec defer_set_control_info(node(), atom(), binary()) -> 'ok'.
defer_set_control_info(Node, Cmd, Arg) ->
    _ = kz_process:spawn(fun set_control_info/3, [Node, Cmd, Arg]),
    'ok'.

-spec set_control_info(node(), atom(), binary()) -> freeswitch:fs_api_return().
set_control_info(Node, Cmd, Arg) ->
    timer:sleep(1500),
    freeswitch:api(Node, Cmd, Arg).

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec handle_dialplan(kz_json:object(), state()) -> state().
handle_dialplan(JObj, #state{call_id=CallId
                            ,is_node_up=INU
                            ,command_q=CmdQ
                            ,current_cmd_uuid=CurrCmdId
                            }=State
               ) ->
    At = kz_term:to_atom(kz_json:get_value(<<"Insert-At">>, JObj, 'tail')),
    lager:debug("received dialpan cmd ~s to execute at ~s", [kapi_dialplan:application_name(JObj), At]),
    NewCmdQ = try
                  insert_command(State, At, JObj)
              catch _T:_R ->
                      lager:debug("failed to insert command into control queue: ~p:~p", [_T, _R]),
                      CmdQ
              end,
    case INU
        andalso (not queue:is_empty(NewCmdQ))
        andalso queue:is_empty(CmdQ)
        andalso CurrCmdId =:= 'undefined'
    of
        'true' ->
            self() ! {'forward_queue', CallId},
            State#state{command_q=NewCmdQ};
        'false' ->
            State#state{command_q=NewCmdQ
                       ,keep_alive_ref=get_keep_alive_ref(State)
                       }
    end.

-ifdef(TEST).
%% @doc A control process for `CallId' on `Node' whose switch is running
%% `CurrentApp' for it, or nothing.
-spec running(atom(), kz_term:ne_binary(), kz_term:api_ne_binary()) -> state().
running(Node, CallId, 'undefined') ->
    #state{node=Node, call_id=CallId};
running(Node, CallId, CurrentApp) ->
    #state{node=Node
          ,call_id=CallId
          ,current_app=CurrentApp
          ,current_cmd_uuid=kz_binary:rand_hex(16)
          }.

%% @doc The same process with these commands already waiting: what a flush
%% leaves behind before the advance it sent itself has been handled.
-spec with_queue(state(), queue:queue()) -> state().
with_queue(State, Queue) ->
    State#state{command_q=Queue}.

%% @doc What is waiting in a command queue, in the order it will run.
-spec queued_applications(queue:queue()) -> kz_term:ne_binaries().
queued_applications(Queue) ->
    [kapi_dialplan:application_name(JObj) || JObj <- queue:to_list(Queue)].
-endif.

%% execute all commands in JObj immediately, regardless of what is running (if anything).
-spec insert_command(state(), insert_at_options(), kz_json:object()) -> queue:queue().
insert_command(#state{node=Node
                     ,call_id=CallId
                     ,command_q=CommandQ
                     ,is_node_up=IsNodeUp
                     }=State
              ,'now'
              ,JObj
              ) ->
    AName = kapi_dialplan:application_name(JObj),
    case IsNodeUp
        andalso AName
    of
        'false' ->
            lager:debug("node ~s is not available", [Node]),
            send_error_resp(Node, CallId, JObj, 'NODE_DOWN'),
            CommandQ;
        <<"queue">> ->
            'true' = kapi_dialplan:queue_v(JObj),
            Commands = kz_json:get_list_value(<<"Commands">>, JObj, []),
            DefJObj = kz_json:from_list(kz_api:extract_defaults(JObj)),
            freeswitch:call_cmd_sync('true'),
            _ = execute_queue_commands(Commands, DefJObj, State),
            freeswitch:call_cmd_sync('false'),
            CommandQ;
        <<"noop">> ->
            freeswitch:call_cmd_sync('true'),
            _ = execute_control_request(JObj, State),
            freeswitch:call_cmd_sync('false'),
            maybe_filter_queue(kz_json:get_value(<<"Filter-Applications">>, JObj), CommandQ);
        _ ->
            lager:debug("recv and executing ~s now!", [AName]),
            freeswitch:call_cmd_sync('true'),
            _ = execute_control_request(JObj, State),
            freeswitch:call_cmd_sync('false'),
            CommandQ
    end;
insert_command(#state{node=Node
                     ,call_id=CallId
                     ,command_q=CmdQ
                     ,current_cmd_uuid=CurrCmdId
                     }
              ,'flush'
              ,JObj
              ) ->
    lager:debug("received control queue flush command, clearing all waiting commands"),
    _ = freeswitch:api(Node, 'uuid_break', <<CallId/binary, " all">>),
    _ = maybe_force_queue_advance(CallId, CurrCmdId, queue:is_empty(CmdQ)),
    insert_command_into_queue(queue:new(), 'tail', JObj);
%% `interrupt' is a flush that will not break into a bridge, running or
%% waiting. The one thing a running bridge cannot afford is a command
%% executed on top of it: the switch runs it nested inside the bridge, and a
%% playback started that way carries on into the answered call. A waiting
%% bridge is one a flush has just put there: the flush sends this process an
%% advance and returns, and until that advance is handled the old
%% application is still the current one, so a command that looked only at
%% that would throw the bridge away and nothing would ring. Either way the
%% command goes behind the bridge and runs when the bridge is over -- and
%% otherwise it is the flush it asked for.
insert_command(State, 'interrupt', JObj) ->
    case has_bridge(State) of
        'true' ->
            lager:debug("a bridge is running or about to: the interrupting command waits behind it"),
            insert_command(State, 'tail', JObj);
        'false' ->
            insert_command(State, 'flush', JObj)
    end;
insert_command(#state{command_q=CommandQ}, 'head', JObj) ->
    insert_command_into_queue(CommandQ, 'head', JObj);
insert_command(#state{command_q=CommandQ}, 'tail', JObj) ->
    insert_command_into_queue(CommandQ, 'tail', JObj);
insert_command(Q, Pos, _) ->
    lager:debug("received command for an unknown queue position: ~p", [Pos]),
    Q.

-spec has_bridge(state()) -> boolean().
has_bridge(#state{current_app = <<"bridge">>}) -> 'true';
has_bridge(#state{command_q=CommandQ}) ->
    lists:any(fun(JObj) -> kapi_dialplan:application_name(JObj) =:= <<"bridge">> end
             ,queue:to_list(CommandQ)
             ).

maybe_force_queue_advance(_CallId, 'undefined', 'true') -> 'ok';
maybe_force_queue_advance(CallId, _, _) ->
    self() ! {'force_queue_advance', CallId},
    'ok'.

execute_queue_commands([], _, _) -> 'ok';
execute_queue_commands([Command|Commands], DefJObj, State) ->
    case kz_json:is_empty(Command)
        orelse 'undefined' =:= kapi_dialplan:application_name(Command)
    of
        'true' -> execute_queue_commands(Commands, DefJObj, State);
        'false' ->
            JObj = kz_json:merge_jobjs(Command, DefJObj),
            'true' = kapi_dialplan:v(JObj),
            _Ugly = insert_command(State, 'now', JObj),
            execute_queue_commands(Commands, DefJObj, State)
    end.

-spec insert_command_into_queue(queue:queue(), 'tail' | 'head', kz_json:object()) -> queue:queue().
insert_command_into_queue(Q, Position, JObj) ->
    InsertFun = queue_insert_fun(Position),
    case kapi_dialplan:application_name(JObj) of
        <<"queue">> -> %% list of commands that need to be added
            insert_queue_command_into_queue(InsertFun, Q, JObj);
        _Else -> InsertFun(JObj, Q)
    end.

-spec insert_queue_command_into_queue(function(), queue:queue(), kz_json:object()) -> queue:queue().
insert_queue_command_into_queue(InsertFun, CommandQueue, JObj) ->
    'true' = kapi_dialplan:queue_v(JObj),
    DefJObj = kz_json:from_list(kz_api:extract_defaults(JObj)),
    lists:foldr(fun(CmdJObj, TmpQueue) ->
                        AppCmd = kz_json:merge_jobjs(CmdJObj, DefJObj),
                        InsertFun(AppCmd, TmpQueue)
                end
               ,CommandQueue
               ,kz_json:get_list_value(<<"Commands">>, JObj)
               ).

-type insert_fun() :: fun((kz_json:object(), queue:queue()) -> queue:queue()).

-spec queue_insert_fun('tail' | 'head') -> insert_fun().
queue_insert_fun('tail') ->
    queue_insert_fun('tail', fun queue:in/2);

queue_insert_fun('head') ->
    queue_insert_fun('head', fun queue:in_r/2).

-spec queue_insert_fun('tail' | 'head', insert_fun()) -> insert_fun().
queue_insert_fun(Position, QueueFun) when is_function(QueueFun, 2) ->
    fun(JObj, Queue) ->
            'true' = kapi_dialplan:v(JObj),
            case kapi_dialplan:application_name(JObj) of
                'undefined' -> Queue;
                AppName ->
                    MsgId = kz_api:msg_id(JObj),
                    lager:debug("inserting at the ~p of the control queue call command ~s(~s)"
                               ,[Position, AppName, MsgId]
                               ),
                    QueueFun(JObj, Queue)
            end
    end.

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
%% See Noop documentation for Filter-Applications to get an idea of this function's purpose
-spec maybe_filter_queue(kz_term:api_objects(), queue:queue()) -> queue:queue().
maybe_filter_queue('undefined', CommandQ) -> CommandQ;
maybe_filter_queue([], CommandQ) -> CommandQ;
maybe_filter_queue([AppName|T]=Apps, CommandQ) when is_binary(AppName) ->
    case queue:out(CommandQ) of
        {'empty', _} -> CommandQ;
        {{'value', NextJObj}, CommandQ1} ->
            case AppName =:= kapi_dialplan:application_name(NextJObj) of
                'false' -> maybe_filter_queue(T, CommandQ);
                'true' ->
                    lager:debug("app ~s matched next command, popping off", [AppName]),
                    maybe_filter_queue(Apps, CommandQ1)
            end
    end;
maybe_filter_queue(Apps, CommandQ) ->
    maybe_filter_queue(Apps, CommandQ, queue:out(CommandQ)).

maybe_filter_queue(_Apps, CommandQ, {'empty', _}) ->
    CommandQ;
maybe_filter_queue([AppJObj | T]=Apps
                  ,CommandQ
                  ,{{'value', NextJObj}, CommandQ1}
                  ) ->
    case app_name_matches(AppJObj, NextJObj)
        orelse group_id_matches(AppJObj, NextJObj)
    of
        'false' -> maybe_filter_queue(T, CommandQ);
        'true' ->
            Fields = kz_json:get_json_value(<<"Fields">>, AppJObj, kz_json:new()),
            lager:debug("fields: ~p", [Fields]),

            case kz_json:all(fun({AppField, AppValue}) ->
                                     kz_json:get_value(AppField, NextJObj) =:= AppValue
                             end
                            ,Fields
                            )
            of
                'false' -> maybe_filter_queue(T, CommandQ);
                'true' ->
                    lager:debug("all fields matched queued command, popping it off"),
                    maybe_filter_queue(Apps, CommandQ1) % same app and all fields matched
            end
    end.

app_name_matches(AppJObj, NextJObj) ->
    case {kapi_dialplan:application_name(NextJObj)
         ,kapi_dialplan:application_name(AppJObj)
         }
    of
        {AppMatches, AppMatches} ->
            lager:debug("app ~s matched next command, checking fields", [AppMatches]),
            'true';
        {_NextAppName, _CurrentAppName} ->
            'false'
    end.

group_id_matches(AppJObj, NextJObj) ->
    kz_json:get_ne_binary_value(<<"Group-ID">>, NextJObj)
        =:= kz_json:get_ne_binary_value(<<"Group-ID">>, AppJObj, <<"nomatch">>).

-spec get_module(kz_term:ne_binary(), kz_term:ne_binary()) -> atom().
get_module(Category, Name) ->
    ModuleName = <<"ecallmgr_", Category/binary, "_", Name/binary>>,
    try kz_term:to_atom(ModuleName)
    catch
        'error':'badarg' ->
            kz_term:to_atom(ModuleName, 'true')
    end.

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec execute_control_request(kz_json:object(), state()) ->
          'ok' | {'ok', kz_term:ne_binary()} |
          {'error', any()}.
execute_control_request(Cmd, #state{node=Node
                                   ,call_id=CallId
                                   ,other_legs=OtherLegs
                                   }) ->
    kz_log:put_callid(CallId),

    Application = kapi_dialplan:application_name(Cmd),

    lager:debug("executing call command '~s' ~s", [Application, kz_api:msg_id(Cmd)]),

    Mod = get_module(kz_api:event_category(Cmd), kz_api:event_name(Cmd)),

    CmdLeg = kz_api:call_id(Cmd),
    CallLeg = which_call_leg(CmdLeg, OtherLegs, CallId),

    try Mod:exec_cmd(Node, CallLeg, Cmd)
    catch
        'throw':{'error', 'baduuid'}:_ ->
            lager:debug("unable to execute command, baduuid"),
            Msg = list_to_binary(["Session ", CallId
                                 ," not found for ", Application
                                 ]),
            send_error_resp(Node, CallId, Cmd, 'baduuid', Msg);
        _:{'error', 'nosession'}:_ ->
            lager:debug("unable to execute command, no session"),
            Msg = list_to_binary(["Session ", CallId
                                 ," not found for ", Application
                                 ]),
            send_error_resp(Node, CallId, Cmd, 'nosession', Msg);
        'error':{'badmatch', {'error', 'nosession'}}:_ ->
            lager:debug("unable to execute command, no session"),
            Msg = list_to_binary(["Session ", CallId
                                 ," not found for ", Application
                                 ]),
            send_error_resp(Node, CallId, Cmd, 'nosession', Msg);
        'error':{'badmatch', {'error', ErrMsg}}:ST ->
            lager:debug("invalid command ~s: ~p", [Application, ErrMsg]),
            kz_log:log_stacktrace(ST),
            send_error_resp(Node, CallId, Cmd, ErrMsg);
        'throw':{'msg', ErrMsg} ->
            lager:debug("error while executing command ~s: ~s", [Application, ErrMsg]),
            send_error_resp(Node, CallId, Cmd, 'throw', ErrMsg);
        'throw':{Error, Msg} ->
            lager:debug("failed to execute ~s: ~s : ~s", [Application, Error, Msg]),
            send_error_resp(Node, CallId, Cmd, Error, Msg);
        'throw':Msg ->
            lager:debug("failed to execute ~s: ~s", [Application, Msg]),
            lager:debug("only handling call id(s): ~p", [[CallId | OtherLegs]]),

            send_error_resp(Node, CallId, Cmd, 'throw', Msg);
        'exit':{{'nodedown',FSNode}, {'gen_server', 'call', Args}}:ST ->
            lager:error("lost the connection to ~s when sending it ~p", [FSNode, Args]),
            kz_log:log_stacktrace(ST),
            send_error_resp(Node, CallId, Cmd, 'exit');
        _A:Error:ST ->
            lager:debug("exception (~s) while executing ~s: ~p", [_A, Application, Error]),
            kz_log:log_stacktrace(ST),
            send_error_resp(Node, CallId, Cmd, exception_error(Error))
    end.

%%------------------------------------------------------------------------------
%% @doc The Dialplan-Error for an exception: the error response carries it
%% as a binary, and an arbitrary term (a case_clause with its value, say)
%% has none, so reporting the exception crashed the control process.
%%
%% A reason's tag names the exception, not the channel: a tag that reads as
%% a gone channel (a `{timeout, {gen_server, call, _}}' exit, say) becomes
%% `exception', so the channel's state is asked for instead of reported DOWN.
%% @end
%%------------------------------------------------------------------------------
-spec exception_error(any()) -> atom() | binary().
exception_error(Error) when is_atom(Error); is_binary(Error) -> Error;
exception_error({Error, _}) when is_atom(Error) ->
    case is_down_error(Error) of
        'true' -> 'exception';
        'false' -> Error
    end;
exception_error(_Error) -> 'exception'.

-spec which_call_leg(kz_term:ne_binary(), kz_term:ne_binaries(), kz_term:ne_binary()) -> kz_term:ne_binary().
which_call_leg(CallId, _OtherLegs, CallId) -> CallId;
which_call_leg(CmdLeg, OtherLegs, CallId) ->
    case lists:member(CmdLeg, OtherLegs) of
        'true' ->
            lager:debug("executing against ~s instead", [CmdLeg]),
            CmdLeg;
        'false' ->
            case ecallmgr_fs_channel:fetch(CmdLeg, 'record') of
                {'ok', #channel{other_leg=CallId}} -> CmdLeg;
                _Else -> CallId
            end
    end.

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec get_keep_alive_ref(state()) -> kz_term:api_reference().
get_keep_alive_ref(#state{is_call_up='true'}) -> 'undefined';
get_keep_alive_ref(#state{keep_alive_ref='undefined'
                         ,is_call_up='false'
                         }) ->
    lager:debug("started post hangup keep alive timer for ~bms", [?KEEP_ALIVE]),
    erlang:send_after(?KEEP_ALIVE, self(), 'keep_alive_expired');
get_keep_alive_ref(#state{keep_alive_ref=TRef
                         ,is_call_up='false'
                         }) ->
    _ = case erlang:cancel_timer(TRef) of
            'false' -> 'ok';
            _ -> %% flush the receive buffer of expiration messages
                receive 'keep_alive_expired' -> 'ok'
                after 0 -> 'ok' end
        end,
    lager:debug("reset post hangup keep alive timer"),
    erlang:send_after(?KEEP_ALIVE, self(), 'keep_alive_expired').

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec bind(atom(), kz_term:ne_binary()) -> 'true'.
bind(Node, CallId) ->
    kz_log:put_callid(CallId),
    lager:debug("binding to call events on node ~s", [Node]),
    'true' = gproc:reg({'p', 'l', {'call_control', CallId}}),
    'true' = gproc:reg({'p', 'l', {'call_event', Node, CallId}}).

-spec unbind(atom(), kz_term:ne_binary()) -> 'true'.
unbind(Node, CallId) ->
    lager:debug("unbinding from call events on node ~s", [Node]),
    _ = (catch gproc:unreg({'p', 'l', {'call_control', CallId}})),
    _ = (catch gproc:unreg({'p', 'l', {'call_event', Node, CallId}})),
    'true'.

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec handle_replaced(kz_json:object(), state()) ->
          {'noreply', state()}.
handle_replaced(JObj, #state{fetch_id=FetchId
                            ,node=_Node
                            ,call_id=_CallId
                            }=State) ->
    case kz_call_event:custom_channel_var(JObj, <<"Fetch-ID">>) of
        FetchId ->
            ReplacedBy = kz_json:get_ne_binary_value(<<"Replaced-By">>, JObj),
            case ecallmgr_fs_channel:fetch(ReplacedBy) of
                {'ok', _Channel} ->
                    {'noreply', handle_sofia_replaced(ReplacedBy, State)};
                _Else ->
                    lager:debug("channel replaced was not handled : ~p", [_Else]),
                    {'noreply', State}
            end;
        _Else ->
            lager:info("sofia replaced on our channel but different fetch id ~s => ~s", [FetchId, _Else]),
            {'noreply', State}
    end.

-spec handle_sync(kz_json:object(), state()) ->
          {'noreply', state()}.
handle_sync(JObj, #state{fetch_id=FetchId
                        ,node=_Node
                        ,call_id=_CallId
                        }=State) ->
    case kz_call_event:custom_channel_var(JObj, <<"Fetch-ID">>) of
        FetchId -> {'noreply', State};
        New -> {'noreply', State#state{fetch_id=New}}
    end.

-spec handle_transferee(kz_json:object(), state()) ->
          {'noreply', state()}.
handle_transferee(JObj, #state{fetch_id=FetchId
                              ,node=Node
                              ,call_id=UUID
                              }=State) ->
    case kz_call_event:custom_channel_var(JObj, <<"Fetch-ID">>) of
        FetchId ->
            lager:info("we have been transferred, terminate immediately"),
            _ = ecallmgr_fs_command:set(Node, UUID, [{<<"Hangup-After-Bridge">>, <<"true">>}]),
            {'stop', 'normal', State};
        _Else ->
            lager:info("we were a different instance of this transferred call ~s : ~s", [FetchId, _Else]),
            {'noreply', State}
    end.

-spec handle_transferor(kz_json:object(), state()) ->
          {'noreply', state()}.
handle_transferor(JObj, #state{fetch_id=FetchId
                              }=State) ->
    case kz_call_event:custom_channel_var(JObj, <<"Fetch-ID">>) of
        FetchId ->
            lager:info("we transferred the call, terminate immediately"),
            {'stop', 'normal', State};
        _Else ->
            lager:info("we were a different instance of this transferror call ~s : ~s", [FetchId, _Else]),
            {'noreply', State}
    end.

-spec handle_event_info(kz_term:ne_binary(), kz_evt_freeswitch:payload(), state()) ->
          {'noreply', state()} |
          {'stop', any(), state()}.
handle_event_info(CallId, JObj, #state{call_id=CallId}=State) ->
    Application = kz_call_event:application_name(JObj),
    case kz_call_event:event_name(JObj) of
        <<"CHANNEL_EXECUTE_COMPLETE">> ->
            lager:info("handling channel execute complete for ~s : ~s", [Application, kz_call_event:application_uuid(JObj)]),
            {'noreply', handle_execute_complete(Application, kz_call_event:application_uuid(JObj), JObj, State)};
        <<"CHANNEL_DESTROY">> ->
            {'noreply', handle_channel_destroyed(State)};
        <<"CHANNEL_TRANSFEREE">> ->
            handle_transferee(JObj, State);
        <<"CHANNEL_TRANSFEROR">> ->
            handle_transferor(JObj, State);
        <<"CHANNEL_REPLACED">> ->
            handle_replaced(JObj, State);
        <<"CHANNEL_DIRECT">> ->
            lager:info("this call control is the target of a direct bowout, terminate immediately"),
            {'stop', 'normal', State};
        <<"CHANNEL_EXECUTE">> when Application =:= <<"redirect">> ->
            {'stop', 'normal', State};
        <<"CHANNEL_SYNC">> ->
            handle_sync(JObj, State);
        _Else ->
            %% lager:info("EVENT NOT HANDLED ~s =>  ~s : ~s", [_Else, Application, kz_call_event:application_uuid(JObj)]),
            {'noreply', State}
    end.

-spec cancel_timers(state()) -> any().
cancel_timers(#state{sanity_check_tref=SCTRef
                    ,keep_alive_ref=KATRef
                    }) ->
    catch (erlang:cancel_timer(SCTRef)),
    catch (erlang:cancel_timer(KATRef)).

-spec maybe_query_state(atom(), kz_term:ne_binary(), any()) -> {kz_term:ne_binary(), kz_term:ne_binary()}.
maybe_query_state(Node, CallId, Error) ->
    case is_down_error(Error) of
        'true' -> {<<"DOWN">>, <<"DOWN">>};
        'false' -> query_state(Node, CallId)
    end.

%% errors that mean the channel is gone: reported DOWN without asking
-spec is_down_error(any()) -> boolean().
is_down_error('baduuid') -> 'true';
is_down_error('NODE_DOWN') -> 'true';
is_down_error('DOWN') -> 'true';
is_down_error('nosession') -> 'true';
is_down_error('timeout') -> 'true';
is_down_error(<<"invalid session", _/binary>>) -> 'true';
is_down_error(_Error) -> 'false'.

-spec query_state(atom(), kz_term:ne_binary()) -> {kz_term:ne_binary(), kz_term:ne_binary()}.
query_state(Node, CallId) ->
    API = list_to_binary(["uuid:"
                         ,CallId
                         ," "
                         ,"\\${Channel-Call-State}"
                         ,"|"
                         ,"\\${regex(\\${Channel-State}|CS_(.*)|%1)}"
                         ]),
    case freeswitch:api(Node, 'kz_expand', API) of
        {'ok', <<"|">>} ->
            {<<"DOWN">>, <<"DOWN">>};
        {'ok', Reply} ->
            list_to_tuple(binary:split(Reply, <<"|">>));
        _ ->
            {<<"DOWN">>, <<"DOWN">>}
    end.

-spec send_error_resp(error()) -> 'ok'.
send_error_resp(#{app_name := <<"hangup">>}) -> 'ok';
send_error_resp(Error) -> publish_error_resp(Error).

-spec send_error_resp(atom(), kz_term:ne_binary(), kz_json:object(), atom() | kz_term:ne_binary(), kz_term:ne_binary()) -> 'ok'.
send_error_resp(Node, CallId, Cmd, Error, Msg) ->
    send_error_resp(error(Node, CallId, Cmd, Error, Msg)).

-spec send_error_resp(atom(), kz_term:ne_binary(), kz_json:object(), atom() | kz_term:ne_binary()) -> 'ok'.
send_error_resp(Node, CallId, Cmd, Error) ->
    send_error_resp(error(Node, CallId, Cmd, Error)).

-spec publish_error_resp(error()) -> 'ok'.
publish_error_resp(#{cmd := Cmd
                    ,msg := Msg
                    ,error := Err
                    ,call_state := CallState
                    ,channel_state := ChannelState
                    ,call_id := CallId
                    }) ->
    Resp = [{<<"Msg-ID">>, kz_api:msg_id(Cmd)}
           ,{<<"Error-Message">>, Msg}
           ,{<<"Dialplan-Error">>, kz_term:to_binary(Err)}
           ,{<<"Channel-State">>, ChannelState}
           ,{<<"Channel-Call-State">>, CallState}
           ,{<<"Request">>, kz_api:remove_defaults(Cmd)}
           ,{<<"Call-ID">>, CallId}
           | kz_api:default_headers(<<"error">>, <<"dialplan">>, ?APP_NAME, ?APP_VERSION)
           ],
    lager:debug("sending execution error: ~p", [Resp]),
    kapi_dialplan:publish_error(CallId, Resp).

-spec error(atom(), kz_term:ne_binary(), kz_json:object(), atom() | kz_term:ne_binary()) -> error().
error(Node, CallId, Cmd, Error) ->
    AppName = kapi_dialplan:application_name(Cmd),
    Msg = <<"Could not execute dialplan action: ", AppName/binary>>,
    error(Node, CallId, Cmd, Error, Msg).

-spec error(atom(), kz_term:ne_binary(), kz_json:object(), atom() | kz_term:ne_binary(), kz_term:ne_binary()) -> error().
error(Node, CallId, Cmd, Error, Msg) ->
    {CallState, ChannelState} = maybe_query_state(Node, CallId, Error),
    #{msg => Msg
     ,error => Error
     ,channel_state => ChannelState
     ,call_state => CallState
     ,cmd => Cmd
     ,call_id => CallId
     ,node => Node
     ,app_name => kapi_dialplan:application_name(Cmd)
     }.
