%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Takes a node out of service without dropping the calls it controls.
%%%
%%% A call is controlled by the node that answered its route request, or that
%%% ran the originate that made it, and that node holds its command queue
%%% until the call ends. Stopping the node ends every such call's control.
%%% Draining stops the node taking new ones and waits for the ones it has:
%%%
%%% <ul>
%%%   <li>the listeners that bring a node new calls withdraw from the queues
%%%   they share with the other nodes: route requests, and originate
%%%   requests. Each subscribes here when it starts, and withdraws when it is
%%%   told the node is draining, or finds it so;</li>
%%%   <li>the calls in control then only end, and the drain is over when none
%%%   is left, or when its time is up;</li>
%%%   <li>when its time is up, the calls it still controls are handed to the
%%%   nodes that are in service (`ecallmgr_handover');</li>
%%%   <li>either way, the channels whose events it still publishes are
%%%   offered to those nodes: a call can outlive its control, as the two legs
%%%   an attended transfer leaves bridged do.</li>
%%% </ul>
%%%
%%% Everything else the node does goes on: it hears every call event, answers
%%% for registrations, and runs the commands of the calls it still has.
%%%
%%% A drained node stays out of service until it is restarted.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(ecallmgr_drain).

-export([start/0
        ,is_draining/0
        ,subscribe/0
        ]).
-export([drain/1, drain/2]).
-export([in_control/0
        ,originating/0
        ,remaining/0
        ,summarize/1
        ,state_of/1
        ]).

-include("ecallmgr.hrl").

-define(DRAINING, {?MODULE, 'draining'}).
-define(SUBSCRIBERS, {'p', 'l', ?MODULE}).

-define(CALL_CONTROL_SUP, 'ecallmgr_call_control_sup').
-define(ORIGINATE_SUP, 'ecallmgr_originate_sup').

-define(POLL_MS, ?MILLISECONDS_IN_SECOND).
%% A route request a listener had already been handed when it withdrew
%% becomes a call a moment later, so the node is drained once it has had no
%% call for this many polls in a row, not the first time it has none.
-define(QUIET_POLLS, 3).
-define(REPORT_EVERY_MS, ?MILLISECONDS_IN_MINUTE).
%% How long the calls left at the deadline are given to move to another
%% node. One whose offer no node took is offered again meanwhile.
-define(HANDOVER_MS, 10 * ?MILLISECONDS_IN_SECOND).
%% How long the calls that had not said how their handover went when that
%% time ran out are given to say: one that is waiting to hear it was taken
%% says nothing until it has, or has given up, and one still on offer may
%% yet be taken.
-define(ANSWER_MS, 4 * ?MILLISECONDS_IN_SECOND).
%% How long the media servers are given to tell this node of the channels
%% the calls took with them, before it offers the ones it still has.
-define(SETTLE_MS, ?MILLISECONDS_IN_SECOND).
%% How long the node goes on after that, forwarding the commands that were
%% on their way to it.
-define(LINGER_MS, 2 * ?MILLISECONDS_IN_SECOND).

%% What a call still in control at the deadline was doing: hung up and being
%% let go, between commands with none waiting, about to run one that is
%% waiting, running one (named), or not saying, as one whose route is still
%% being worked out does not.
-type call_state() :: 'ending' | 'idle' | 'queued' | 'unknown' | kz_term:ne_binary().
-type summary() :: [{call_state(), pos_integer()}].

%% At the deadline: the calls still in control then, the originates still
%% in progress, how many of those calls another node took, the ones none
%% did, and how many channels were offered for another node to publish the
%% events of. A node that drained in time says how long it took, and how
%% many channels it offered.
-type result() :: {'drained', #{seconds := non_neg_integer()
                               ,channels := non_neg_integer()
                               }} |
                  {'timeout', #{calls := [ecallmgr_call_control:drain_info() | 'unknown']
                               ,originates := non_neg_integer()
                               ,moved := non_neg_integer()
                               ,left := [ecallmgr_call_control:drain_info() | 'unknown']
                               ,channels := non_neg_integer()
                               }}.

-type options() :: #{poll_ms => pos_integer()
                    ,quiet_polls => pos_integer()
                    ,report_every_ms => pos_integer()
                    ,handover => boolean()
                    ,handover_ms => non_neg_integer()
                    ,answer_ms => non_neg_integer()
                    ,settle_ms => non_neg_integer()
                    ,linger_ms => non_neg_integer()
                    }.

-export_type([result/0, summary/0, call_state/0]).

%%%=============================================================================
%%% API
%%%=============================================================================

-spec is_draining() -> boolean().
is_draining() ->
    persistent_term:get(?DRAINING, 'false').

%% For a listener that brings the node new calls, called as it starts. It is
%% sent `{ecallmgr_drain, draining}' when a drain starts, and is told here
%% whether one already has.
-spec subscribe() -> boolean().
subscribe() ->
    try gproc:reg(?SUBSCRIBERS) of
        'true' -> is_draining()
    catch
        'error':'badarg' -> is_draining()
    end.

%% Stops the node taking new calls, and returns at once.
-spec start() -> 'ok'.
start() ->
    case is_draining() of
        'true' -> 'ok';
        'false' ->
            lager:notice("draining: no longer taking new calls"),
            persistent_term:put(?DRAINING, 'true')
    end,
    _ = gproc:send(?SUBSCRIBERS, {?MODULE, 'draining'}),
    'ok'.

%% Stops the node taking new calls, and returns when it controls none, or
%% after `TimeoutS' seconds, once the calls it still has then have been
%% handed to other nodes.
-spec drain(non_neg_integer()) -> result().
drain(TimeoutS) ->
    drain(TimeoutS, #{}).

-spec drain(non_neg_integer(), options()) -> result().
drain(TimeoutS, Options) ->
    Started = now_ms(),
    'ok' = start(),
    lager:notice("draining: ~b call(s) in control, ~b originate(s) in progress, waiting up to ~bs"
                ,[in_control(), originating(), TimeoutS]
                ),
    _ = maps:get('handover', Options, 'true')
        andalso not ecallmgr_handover_listener:is_running()
        andalso lager:warning("the handover listener is not running: the channels this node publishes"
                              " the events of will not be offered to another"
                             ),
    Wait = #{started => Started
            ,deadline => Started + TimeoutS * ?MILLISECONDS_IN_SECOND
            ,reported => Started
            ,quiet => 0
            ,poll_ms => maps:get('poll_ms', Options, ?POLL_MS)
            ,quiet_polls => maps:get('quiet_polls', Options, ?QUIET_POLLS)
            ,report_every_ms => maps:get('report_every_ms', Options, ?REPORT_EVERY_MS)
            ,handover => maps:get('handover', Options, 'true')
            ,handover_ms => maps:get('handover_ms', Options, ?HANDOVER_MS)
            ,answer_ms => maps:get('answer_ms', Options, ?ANSWER_MS)
            ,settle_ms => maps:get('settle_ms', Options, ?SETTLE_MS)
            ,linger_ms => maps:get('linger_ms', Options, ?LINGER_MS)
            },
    wait(Wait).

%% The calls this node controls, one that is still being routed included.
-spec in_control() -> non_neg_integer().
in_control() -> length(children(?CALL_CONTROL_SUP)).

-spec originating() -> non_neg_integer().
originating() -> length(children(?ORIGINATE_SUP)).

%% What each call in control is doing, `unknown' for one that did not say.
-spec remaining() -> [ecallmgr_call_control:drain_info() | 'unknown'].
remaining() ->
    drain_infos(children(?CALL_CONTROL_SUP)).

%% How many calls are in each state, the most common first.
-spec summarize([ecallmgr_call_control:drain_info() | 'unknown']) -> summary().
summarize(Calls) ->
    Counts = lists:foldl(fun(Call, Acc) ->
                                 maps:update_with(state_of(Call), fun(N) -> N + 1 end, 1, Acc)
                         end
                        ,#{}
                        ,Calls
                        ),
    lists:sort(fun({StateA, A}, {StateB, B}) -> {B, StateA} =< {A, StateB} end
              ,maps:to_list(Counts)
              ).

-spec state_of(ecallmgr_call_control:drain_info() | 'unknown') -> call_state().
state_of('unknown') -> 'unknown';
state_of(#{is_call_up := 'false'}) -> 'ending';
state_of(#{current_app := 'undefined', queued := 0}) -> 'idle';
state_of(#{current_app := 'undefined'}) -> 'queued';
state_of(#{current_app := App}) -> App.

%%%=============================================================================
%%% Internal functions
%%%=============================================================================

-spec wait(map()) -> result().
wait(#{started := Started
      ,deadline := Deadline
      ,quiet := Quiet
      ,quiet_polls := QuietPolls
      ,poll_ms := PollMs
      }=Wait) ->
    Now = now_ms(),
    case {in_control() + originating(), Now >= Deadline} of
        {0, _} when Quiet + 1 >= QuietPolls ->
            Seconds = (Now - Started) div ?MILLISECONDS_IN_SECOND,
            lager:notice("drained: no call in control after ~bs", [Seconds]),
            {'drained', #{seconds => Seconds
                         ,channels => offer_channels(Wait)
                         }};
        {0, _} ->
            timer:sleep(PollMs),
            wait(Wait#{quiet := Quiet + 1});
        {_, 'true'} ->
            timed_out(Now - Started, Wait);
        {Count, 'false'} ->
            timer:sleep(min(PollMs, Deadline - Now)),
            wait(maybe_report(Count, Now, Wait#{quiet := 0}))
    end.

-spec maybe_report(pos_integer(), integer(), map()) -> map().
maybe_report(Count, Now, #{reported := Reported
                          ,report_every_ms := Every
                          ,deadline := Deadline
                          }=Wait)
  when Now - Reported >= Every ->
    lager:info("draining: ~b call(s) or originate(s) left, ~bs to go"
              ,[Count, (Deadline - Now) div ?MILLISECONDS_IN_SECOND]
              ),
    Wait#{reported := Now};
maybe_report(_Count, _Now, Wait) -> Wait.

-spec timed_out(non_neg_integer(), map()) -> result().
timed_out(ElapsedMs, Wait) ->
    Calls = remaining(),
    Originates = originating(),
    lager:warning("drain timed out after ~bs with ~b call(s) in control (~s) and ~b originate(s) in progress"
                 ,[ElapsedMs div ?MILLISECONDS_IN_SECOND
                  ,length(Calls)
                  ,format_summary(summarize(Calls))
                  ,Originates
                  ]),
    {Moved, Left, Channels} = hand_over(Calls, Wait),
    lists:foreach(fun log_remaining/1, Left),
    {'timeout', #{calls => Calls
                 ,originates => Originates
                 ,moved => Moved
                 ,left => Left
                 ,channels => Channels
                 }}.

%% Hands the calls still in control to the nodes that are in service, then
%% the channels this node still publishes the events of.
-spec hand_over([ecallmgr_call_control:drain_info() | 'unknown'], map()) ->
          {non_neg_integer(), [ecallmgr_call_control:drain_info() | 'unknown'], non_neg_integer()}.
hand_over(Calls, #{handover := 'false'}) ->
    {0, Calls, 0};
hand_over(_Calls, #{handover_ms := HandoverMs
                   ,answer_ms := AnswerMs
                   ,settle_ms := SettleMs
                   ,linger_ms := LingerMs
                   }=Wait) ->
    'ok' = hand_over_calls(now_ms() + HandoverMs, Wait),
    {Moved, Left} = handed_over(now_ms() + AnswerMs, Wait),
    timer:sleep(SettleMs),
    Channels = ecallmgr_handover_listener:offer_orphans(channels_of(Moved)),
    lager:notice("handed over ~b call(s), ~b not taken (~s); offered ~b channel(s) for their events"
                ,[length(Moved), length(Left), format_summary(summarize(Left)), Channels]
                ),
    timer:sleep(LingerMs),
    {length(Moved), Left, Channels}.

%% The channels of the calls that moved: each call's own, and the one it is
%% bridged to. The node that took a call names itself on these, and this
%% node may not have heard that yet, so it does not offer them.
-spec channels_of([ecallmgr_call_control:drain_info()]) -> kz_term:ne_binaries().
channels_of(Moved) ->
    lists:usort(lists:flatmap(fun(#{call_id := CallId}) when is_binary(CallId) ->
                                      [CallId | ecallmgr_handover:legs(CallId, [])];
                                 (_Call) -> []
                              end
                             ,Moved
                             )).

%% For a node that controls no call: offers the channels whose events it
%% still publishes, and waits for the offers to be on their way.
-spec offer_channels(map()) -> non_neg_integer().
offer_channels(#{handover := 'false'}) -> 0;
offer_channels(#{linger_ms := LingerMs}) ->
    case ecallmgr_handover_listener:offer_orphans() of
        0 -> 0;
        Channels ->
            lager:notice("offered ~b channel(s) with no call in control here for their events", [Channels]),
            timer:sleep(LingerMs),
            Channels
    end.

%% Asks each call that has not been offered to offer itself, until each has
%% moved or ended, or the time is up. A call is on offer for a few seconds,
%% and one that no node took is asked again.
-spec hand_over_calls(integer(), map()) -> 'ok'.
hand_over_calls(Deadline, #{poll_ms := PollMs}=Wait) ->
    Pids = children(?CALL_CONTROL_SUP),
    Calls = lists:zip(Pids, drain_infos(Pids)),
    Waiting = [Call || {_Pid, Info}=Call <- Calls, handover_of(Info) =/= 'moved', state_of(Info) =/= 'ending'],
    case Waiting =:= []
        orelse now_ms() >= Deadline
    of
        'true' -> 'ok';
        'false' ->
            lists:foreach(fun({Pid, Info}) ->
                                  handover_of(Info) =:= 'undefined'
                                      andalso ecallmgr_call_control:handover(Pid)
                          end
                         ,Waiting
                         ),
            timer:sleep(PollMs),
            hand_over_calls(Deadline, Wait)
    end.

%% The calls another node took and the ones none did, once each has said
%% which it is, or the time is up. No call is asked to offer itself here.
%% One that was giving itself to another node when the time to hand over
%% ran out reads nothing until it hears it was taken, so it did not say
%% then, and would be counted as left, and its channels offered, when it
%% moved a moment later.
-spec handed_over(integer(), map()) ->
          {[ecallmgr_call_control:drain_info()], [ecallmgr_call_control:drain_info() | 'unknown']}.
handed_over(Deadline, #{poll_ms := PollMs}=Wait) ->
    Calls = remaining(),
    case lists:any(fun is_undecided/1, Calls)
        andalso now_ms() < Deadline
    of
        'true' ->
            timer:sleep(PollMs),
            handed_over(Deadline, Wait);
        'false' ->
            {[Call || Call <- Calls, handover_of(Call) =:= 'moved']
            ,[Call || Call <- Calls, handover_of(Call) =/= 'moved', state_of(Call) =/= 'ending']
            }
    end.

-spec is_undecided(ecallmgr_call_control:drain_info() | 'unknown') -> boolean().
is_undecided('unknown') -> 'true';
is_undecided(Call) -> handover_of(Call) =:= 'offered'.

-spec handover_of(ecallmgr_call_control:drain_info() | 'unknown') -> 'undefined' | 'offered' | 'moved'.
handover_of(#{handover := Handover}) -> Handover;
handover_of(_Info) -> 'undefined'.

-spec log_remaining(ecallmgr_call_control:drain_info() | 'unknown') -> 'ok'.
log_remaining('unknown') -> 'ok';
log_remaining(#{call_id := CallId, node := Node, queued := Queued, elapsed_s := Elapsed}=Call) ->
    lager:info("not taken by another node: ~s on ~s, ~s, ~b command(s) queued, ~bs old"
              ,[CallId, Node, state_of(Call), Queued, Elapsed]
              ).

-spec format_summary(summary()) -> iolist().
format_summary([]) -> "none";
format_summary(Summary) ->
    lists:join(", ", [io_lib:format("~s ~b", [State, Count]) || {State, Count} <- Summary]).

%% What each of these processes says of its call. They are all asked at
%% once and have a second between them, so a pass over the calls takes a
%% second however many of them are too busy to say.
-spec drain_infos([pid()]) -> [ecallmgr_call_control:drain_info() | 'unknown'].
drain_infos(Pids) ->
    ecallmgr_call_control:drain_infos(Pids).

%% A supervisor that is not running has no children: a node asked to drain
%% while ecallmgr is stopped has nothing to wait for.
-spec children(atom()) -> [pid()].
children(Supervisor) ->
    try supervisor:which_children(Supervisor) of
        Children -> [Pid || {_Id, Pid, _Type, _Modules} <- Children, is_pid(Pid)]
    catch
        'exit':_ -> []
    end.

-spec now_ms() -> integer().
now_ms() -> erlang:monotonic_time('millisecond').
