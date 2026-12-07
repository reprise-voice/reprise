%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc What two nodes say to each other to move a call's control from one
%%% to the other, and what a node does to a channel it takes.
%%%
%%% A node that is stopping offers each call it still controls on a queue the
%%% nodes that are not stopping share; the broker hands the offer to one of
%%% them. A node that is not connected to the call's media server puts the
%%% offer back for another (`pass_on/1'). The exchange, between the process that controls the call (the old
%%% one) and the process started for it on the node that took the offer (the
%%% new one):
%%%
%%% <ol>
%%%   <li>`offer', old node to the shared queue: the call, where to answer,
%%%   and every address the call's control is known by.</li>
%%%   <li>`ready', new to old: the new process is listening for the call's
%%%   events and for commands sent to those addresses, and is doing nothing
%%%   with them yet. It names its own address.</li>
%%%   <li>`commit', old to new: the call's commands, running and waiting.
%%%   `abort' instead, when the call ended or the offer was given up
%%%   meanwhile.</li>
%%%   <li>`taken', new to old: the new process has the commands and runs them
%%%   from here on. The old process reads nothing else until it has this, or
%%%   has waited long enough for it.</li>
%%%   <li>`command', old to new, for as long as the old node lives: the
%%%   commands that still reach the old process.</li>
%%%   <li>`event', old to new, as long: each of the call's commands that the
%%%   old node hears finish, and the call's channel being replaced.</li>
%%% </ol>
%%%
%%% Only one of the two runs commands: the old one until it sends `commit',
%%% the new one once it has it. The old process runs nothing while it waits
%%% to hear that the call was taken, and what reaches it meanwhile waits with
%%% it. If it does not hear, the call would be left with nobody running it:
%%% the commit was lost, or the new process or its node went before it could
%%% answer. So the old process keeps the call. It sends `abort', for a new
%%% process that has the call after all to let go of it, names itself on the
%%% call's channels again, goes on from where it stopped, and can offer the
%%% call again. A new process that had the call late names itself on the
%%% channel after that, before it lets go: over the old process's name, or
%%% over that of the process that took the call when it was offered again.
%%% So a process that kept a call, and one that took a call, names itself a
%%% second time, once a process from an offer before can no longer be given
%%% the call.
%%%
%%% That `abort' can be lost as the `taken' was, and two processes would run
%%% the call's commands from then on. So the old process also writes the
%%% offer it kept the call from on the call's channel (`keep_control/5'), and
%%% the new process, once the old one has had time to give up on it, asks the
%%% media server whether its offer is written there (`was_kept/3') and lets
%%% go of the call if it is. The old process writes every offer it kept the
%%% call from, the last few of them: the call can be offered again and kept
%%% once more before a process that took it under the first offer asks.
%%%
%%% The applications that command the call are told nothing. They go on
%%% sending to the address they have, which names the old process and the old
%%% node's queue: the new node takes messages sent to that queue's name
%%% (`ecallmgr_handover_listener') and gives the new process the ones that
%%% name the old one. From `ready' on, then, a command reaches both
%%% processes, and it is run once: it is known by when it was published and
%%% what it says (`key/2'), `commit' lists the ones the old process ran, and
%%% the new process runs each of the others the first time it sees it,
%%% whether the old process forwarded it or it came direct. A command that
%%% reached the old process before the new one answered for its address
%%% reaches no other, and can still be waiting in the old process's mailbox
%%% behind `ready'. The old process acts on those before it sends `commit',
%%% so they are not run after the commands that came direct.
%%%
%%% The call's events need less care. Every node hears every event of every
%%% media server it is connected to, but each hears them on its own, and not
%%% in step with the other. The new process hears the call's events from the
%%% moment it starts, and its node may have heard one a moment before that
%%% the old node had not yet heard when the old process let go. Of those,
%%% two matter. A command finishing: the new process would wait for it for
%%% as long as the call lasts, running nothing more. And the call's channel
%%% being replaced: the new process would go on controlling a channel that
%%% has gone. So the old process forwards each of these it hears after it
%%% let go (`event'). One that both processes heard, or heard twice, is of a
%%% command the new process no longer waits on, or of a channel it no longer
%%% controls, and changes nothing.
%%%
%%% Which node publishes a channel's events to the applications is a variable
%%% of the channel, and the media server copies it from one leg of a call to
%%% the other when they are bridged. So the new process names its node on the
%%% call's channel and on the channels it is bridged to (`take_control/4',
%%% `take_events/2'), and a channel the old node publishes for that no
%%% control process speaks for is offered on the same shared queue, as
%%% `adopt', for another node to name itself on. The old node offers what it
%%% last heard it publishes for, which is behind the media server by however
%%% long an event takes: a channel that went with a call a moment ago can be
%%% among them. So a node that takes such an offer asks the media server
%%% which node the channel names now, and leaves alone one that names any
%%% but the node that offered it (`adopt_events/3').
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(ecallmgr_handover).

-export([offer_queue/0]).
-export([publish_offer/1
        ,republish/1
        ,pass_on/1
        ,publish_adopt/2
        ,publish_ready/2
        ,publish_commit/3
        ,publish_abort/2
        ,publish_taken/1
        ,publish_command/3
        ,publish_event/2
        ]).
-export([offer/1
        ,ready/2
        ,commit/2
        ,abort/1
        ,taken/1
        ,command/2
        ,event/1
        ,adopt/2
        ]).
-export([type/1
        ,offer_id/1
        ,call_id/1
        ,media_node/1
        ,fetch_id/1
        ,reply_to/1
        ,aliases/1
        ,control_queue/1
        ,snapshot/1
        ,forwarded/1
        ,forwarded_key/1
        ,forwarded_event/1
        ]).
-export([alias/1, alias/2
        ,key/2
        ,remember/2
        ,is_remembered/2
        ]).
-export([owned_channels/0
        ,legs/2
        ,take_control/4
        ,keep_control/5
        ,kept/2
        ,was_kept/3
        ,take_events/2
        ,adopt_events/3
        ,publisher/1
        ]).

-include("ecallmgr.hrl").

-define(CATEGORY, <<"call_control">>).
-define(OFFER_QUEUE, <<"ecallmgr_call_handover">>).
%% An offer no node took is not left for one to take later: the node that
%% made it has given up on it by then.
-define(OFFER_EXPIRES_MS, <<"5000">>).
%% How many times an offer is passed on by nodes that cannot take it. The
%% broker gives each consumer its turn, so with a node that can take it
%% among them this is more turns than it needs, and with none the offer is
%% not passed around until it expires.
-define(OFFER_HOPS, 8).
%% How long a command is remembered for, which is longer than the old node
%% outlives the handover.
-define(REMEMBER_MS, 2 * ?MILLISECONDS_IN_MINUTE).
%% The channel variable a process that kept a call writes the offers under.
%% The media server does not copy it from one leg to the other at a bridge,
%% as it does the variables that name the call's control.
-define(KEPT_VARIABLE, <<"Call-Control-Kept">>).
%% How many of the offers it kept a call from a process writes there. A
%% process given the call under an offer asks a few seconds later whether
%% it was kept, and a process keeps a call no sooner than a few seconds
%% after it offered it, so only the last two or three are still asked about.
-define(KEPT_OFFERS, 8).

%% An address a call's control is known by: the name of a node's control
%% queue, and the process on that node as the address spells it.
-type alias() :: {kz_term:ne_binary(), kz_term:ne_binary()}.
-type aliases() :: [alias()].

%% What tells one published command from another: when it was published, to
%% the microsecond, and a hash of what it says.
-type key() :: {non_neg_integer(), non_neg_integer()}.
%% The commands a process has run, and when it ran each.
-type remembered() :: #{key() => integer()}.

-type type() :: 'offer' | 'adopt' | 'ready' | 'commit' | 'abort' | 'taken'
              | 'command' | 'event' | 'undefined'.

%% The commands of a call: the one the media server is running, if any, and
%% the ones waiting behind it. And what the applications commanding it hold
%% as the old process lets go, which is not what the offer said if the call
%% was routed again meanwhile.
-type snapshot() :: #{call_id := kz_term:api_ne_binary()
                     ,fetch_id := kz_term:api_ne_binary()
                     ,command_q := kz_json:objects()
                     ,current_app := kz_term:api_ne_binary()
                     ,current_cmd := kz_term:api_object()
                     ,current_cmd_uuid := kz_term:api_ne_binary()
                     ,event_uuids := kz_term:ne_binaries()
                     ,msg_id := kz_term:api_ne_binary()
                     ,other_legs := kz_term:ne_binaries()
                     ,controller_q := kz_term:api_ne_binary()
                     ,initial_ccvs := kz_term:api_object()
                     ,ran := [key()]
                     }.

-export_type([alias/0, aliases/0, key/0, remembered/0, type/0, snapshot/0]).

%%%=============================================================================
%%% Messages
%%%=============================================================================

-spec offer_queue() -> kz_term:ne_binary().
offer_queue() -> ?OFFER_QUEUE.

-spec publish_offer(kz_term:proplist()) -> 'ok'.
publish_offer(Props) -> republish(offer(Props)).

%% Puts an offer back, for another node to take.
-spec republish(kz_json:object()) -> 'ok'.
republish(Offer) ->
    kz_amqp_util:callctl_publish(?OFFER_QUEUE, kz_json:encode(Offer), ?DEFAULT_CONTENT_TYPE, [{'expiration', ?OFFER_EXPIRES_MS}]).

%% The same, from a node that is in service and cannot take the offer: it
%% is not connected to the media server the call is on, and another node may
%% be. The offer says how many nodes passed it on, and the last of them
%% keeps it.
-spec pass_on(kz_json:object()) -> 'ok' | 'passed_around'.
pass_on(Offer) ->
    case kz_json:get_integer_value(<<"Hops">>, Offer, 0) of
        Hops when Hops < ?OFFER_HOPS ->
            republish(kz_json:set_value(<<"Hops">>, Hops + 1, Offer));
        _Hops -> 'passed_around'
    end.

-spec publish_adopt(kz_term:ne_binary(), atom()) -> 'ok'.
publish_adopt(CallId, Node) -> republish(adopt(CallId, Node)).

-spec publish_ready(kz_json:object(), kz_term:ne_binary()) -> 'ok'.
publish_ready(Offer, ControlQueue) -> publish(reply_to(Offer), ready(Offer, ControlQueue)).

-spec publish_commit(kz_term:ne_binary(), kz_term:ne_binary(), snapshot()) -> 'ok'.
publish_commit(To, OfferId, Snapshot) -> publish(To, commit(OfferId, Snapshot)).

-spec publish_abort(kz_term:ne_binary(), kz_term:ne_binary()) -> 'ok'.
publish_abort(To, OfferId) -> publish(To, abort(OfferId)).

%% From the process that took the call an offer was for, to the one that
%% made the offer.
-spec publish_taken(kz_json:object()) -> 'ok'.
publish_taken(Offer) -> publish(reply_to(Offer), taken(Offer)).

-spec publish_command(kz_term:ne_binary(), key(), kz_json:object()) -> 'ok'.
publish_command(To, Key, Command) -> publish(To, command(Key, Command)).

%% From the process a call was taken from, an event of the call's that its
%% node had not yet told it of when it let go. The node that took the call
%% may have told the new process before that process listened for it.
-spec publish_event(kz_term:ne_binary(), kz_json:object()) -> 'ok'.
publish_event(To, Event) -> publish(To, event(Event)).

-spec publish(kz_term:ne_binary(), kz_json:object()) -> 'ok'.
publish(To, JObj) ->
    kz_amqp_util:callctl_publish(To, kz_json:encode(JObj)).

%% `Props': `offer_id', `call_id', `node', `fetch_id', `reply_to' and
%% `aliases'.
-spec offer(kz_term:proplist()) -> kz_json:object().
offer(Props) ->
    message(<<"handover_offer">>
           ,[{<<"Offer-ID">>, props:get_value('offer_id', Props)}
            ,{<<"Call-ID">>, props:get_value('call_id', Props)}
            ,{<<"Media-Node">>, kz_term:to_binary(props:get_value('node', Props))}
            ,{<<"Fetch-ID">>, props:get_value('fetch_id', Props)}
            ,{<<"Reply-To">>, props:get_value('reply_to', Props)}
            ,{<<"Aliases">>, [[Queue, Pid] || {Queue, Pid} <- props:get_value('aliases', Props, [])]}
            ]).

-spec adopt(kz_term:ne_binary(), atom()) -> kz_json:object().
adopt(CallId, Node) ->
    message(<<"handover_adopt">>
           ,[{<<"Call-ID">>, CallId}
            ,{<<"Media-Node">>, kz_term:to_binary(Node)}
            ]).

-spec ready(kz_json:object(), kz_term:ne_binary()) -> kz_json:object().
ready(Offer, ControlQueue) ->
    message(<<"handover_ready">>
           ,[{<<"Offer-ID">>, offer_id(Offer)}
            ,{<<"Call-ID">>, call_id(Offer)}
            ,{<<"Control-Queue">>, ControlQueue}
            ]).

-spec commit(kz_term:ne_binary(), snapshot()) -> kz_json:object().
commit(OfferId, #{call_id := CallId
                 ,fetch_id := FetchId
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
                 }) ->
    message(<<"handover_commit">>
           ,[{<<"Offer-ID">>, OfferId}
            ,{<<"Call-ID">>, CallId}
            ,{<<"Fetch-ID">>, FetchId}
            ,{<<"Ran">>, [[Published, Hash] || {Published, Hash} <- Ran]}
            ,{<<"Commands">>, Commands}
            ,{<<"Current-App">>, CurrentApp}
            ,{<<"Current-Command">>, CurrentCmd}
            ,{<<"Current-Command-UUID">>, CurrentCmdUUID}
            ,{<<"Event-UUIDs">>, EventUUIDs}
            ,{<<"Command-Msg-ID">>, MsgId}
            ,{<<"Other-Legs">>, OtherLegs}
            ,{<<"Controller-Queue">>, ControllerQ}
            ,{<<"Custom-Channel-Vars">>, CCVs}
            ]).

-spec abort(kz_term:ne_binary()) -> kz_json:object().
abort(OfferId) ->
    message(<<"handover_abort">>, [{<<"Offer-ID">>, OfferId}]).

-spec taken(kz_json:object()) -> kz_json:object().
taken(Offer) ->
    message(<<"handover_taken">>
           ,[{<<"Offer-ID">>, offer_id(Offer)}
            ,{<<"Call-ID">>, call_id(Offer)}
            ]).

-spec command(key(), kz_json:object()) -> kz_json:object().
command({Published, Hash}, Command) ->
    message(<<"handover_command">>
           ,[{<<"Command">>, Command}
            ,{<<"Published">>, Published}
            ,{<<"Hash">>, Hash}
            ]).

-spec event(kz_json:object()) -> kz_json:object().
event(Event) ->
    message(<<"handover_event">>, [{<<"Event">>, Event}]).

-spec message(kz_term:ne_binary(), kz_term:proplist()) -> kz_json:object().
message(Name, Props) ->
    kz_json:from_list([{<<"Event-Category">>, ?CATEGORY}
                      ,{<<"Event-Name">>, Name}
                      ,{<<"Msg-ID">>, kz_binary:rand_hex(8)}
                      ,{<<"Node">>, kz_term:to_binary(node())}
                       | Props
                      ]).

-spec type(kz_json:object()) -> type().
type(JObj) ->
    case {kz_json:get_ne_binary_value(<<"Event-Category">>, JObj)
         ,kz_json:get_ne_binary_value(<<"Event-Name">>, JObj)
         }
    of
        {?CATEGORY, <<"handover_offer">>} -> 'offer';
        {?CATEGORY, <<"handover_adopt">>} -> 'adopt';
        {?CATEGORY, <<"handover_ready">>} -> 'ready';
        {?CATEGORY, <<"handover_commit">>} -> 'commit';
        {?CATEGORY, <<"handover_abort">>} -> 'abort';
        {?CATEGORY, <<"handover_taken">>} -> 'taken';
        {?CATEGORY, <<"handover_command">>} -> 'command';
        {?CATEGORY, <<"handover_event">>} -> 'event';
        _ -> 'undefined'
    end.

-spec offer_id(kz_json:object()) -> kz_term:api_ne_binary().
offer_id(JObj) -> kz_json:get_ne_binary_value(<<"Offer-ID">>, JObj).

-spec call_id(kz_json:object()) -> kz_term:api_ne_binary().
call_id(JObj) -> kz_json:get_ne_binary_value(<<"Call-ID">>, JObj).

-spec media_node(kz_json:object()) -> kz_term:api_ne_binary().
media_node(JObj) -> kz_json:get_ne_binary_value(<<"Media-Node">>, JObj).

-spec fetch_id(kz_json:object()) -> kz_term:api_ne_binary().
fetch_id(JObj) -> kz_json:get_ne_binary_value(<<"Fetch-ID">>, JObj).

-spec reply_to(kz_json:object()) -> kz_term:api_ne_binary().
reply_to(JObj) -> kz_json:get_ne_binary_value(<<"Reply-To">>, JObj).

-spec aliases(kz_json:object()) -> aliases().
aliases(JObj) ->
    [{Queue, Pid} || [Queue, Pid] <- kz_json:get_list_value(<<"Aliases">>, JObj, [])].

-spec control_queue(kz_json:object()) -> kz_term:api_ne_binary().
control_queue(JObj) -> kz_json:get_ne_binary_value(<<"Control-Queue">>, JObj).

-spec snapshot(kz_json:object()) -> snapshot().
snapshot(Commit) ->
    #{call_id => call_id(Commit)
     ,fetch_id => fetch_id(Commit)
     ,ran => [{Published, Hash} || [Published, Hash] <- kz_json:get_list_value(<<"Ran">>, Commit, [])]
     ,command_q => kz_json:get_list_value(<<"Commands">>, Commit, [])
     ,current_app => kz_json:get_ne_binary_value(<<"Current-App">>, Commit)
     ,current_cmd => kz_json:get_json_value(<<"Current-Command">>, Commit)
     ,current_cmd_uuid => kz_json:get_ne_binary_value(<<"Current-Command-UUID">>, Commit)
     ,event_uuids => kz_json:get_list_value(<<"Event-UUIDs">>, Commit, [])
     ,msg_id => kz_json:get_ne_binary_value(<<"Command-Msg-ID">>, Commit)
     ,other_legs => kz_json:get_list_value(<<"Other-Legs">>, Commit, [])
     ,controller_q => kz_json:get_ne_binary_value(<<"Controller-Queue">>, Commit)
     ,initial_ccvs => kz_json:get_json_value(<<"Custom-Channel-Vars">>, Commit)
     }.

%% The command a `command' message forwards.
-spec forwarded(kz_json:object()) -> kz_term:api_object().
forwarded(JObj) -> kz_json:get_json_value(<<"Command">>, JObj).

%% The call's event an `event' message forwards.
-spec forwarded_event(kz_json:object()) -> kz_term:api_object().
forwarded_event(JObj) -> kz_json:get_json_value(<<"Event">>, JObj).

%% What the old process knew that command by.
-spec forwarded_key(kz_json:object()) -> key().
forwarded_key(JObj) ->
    {kz_json:get_integer_value(<<"Published">>, JObj, 0)
    ,kz_json:get_integer_value(<<"Hash">>, JObj, 0)
    }.

%%%=============================================================================
%%% Addresses and commands
%%%=============================================================================

%% The address `kapi:encode_pid/2' makes of a queue and a process, taken
%% apart again.
-spec alias(kz_term:ne_binary()) -> alias() | 'undefined'.
alias(<<"pid://", Rest/binary>>) ->
    case binary:split(Rest, <<"/">>) of
        [Pid, Queue] when Pid =/= <<>>, Queue =/= <<>> -> {Queue, Pid};
        _ -> 'undefined'
    end;
alias(_) -> 'undefined'.

-spec alias(kz_term:ne_binary(), pid()) -> alias().
alias(Queue, Pid) -> {Queue, kz_term:to_binary(Pid)}.

%% The same for a command however it arrived: both nodes decode the same
%% bytes, and the publisher stamped them once. A command that was not
%% stamped is known by what it says alone.
-spec key(any(), kz_json:object()) -> key().
key(#'P_basic'{timestamp=Published}, JObj) when is_integer(Published), Published >= 0 ->
    {Published, erlang:phash2(JObj)};
key(_Basic, JObj) ->
    {0, erlang:phash2(JObj)}.

-spec remember(key() | [key()], remembered()) -> remembered().
remember(Keys, Remembered) when is_list(Keys) ->
    lists:foldl(fun remember/2, Remembered, Keys);
remember(Key, Remembered) ->
    Now = erlang:monotonic_time('millisecond'),
    Recent = maps:filter(fun(_Key, At) -> Now - At < ?REMEMBER_MS end, Remembered),
    Recent#{Key => Now}.

-spec is_remembered(key(), remembered()) -> boolean().
is_remembered(Key, Remembered) ->
    maps:is_key(Key, Remembered).

%%%=============================================================================
%%% Channels
%%%=============================================================================

%% The channels whose events this node publishes: the ones that name it
%% (`ecallmgr_Ecallmgr-Node').
-spec owned_channels() -> [{kz_term:ne_binary(), atom()}].
owned_channels() ->
    MatchSpec = [{#channel{uuid='$1', node='$2', handling_locally='true', _='_'}
                 ,[]
                 ,[{{'$1', '$2'}}]
                 }],
    try ets:select(?CHANNELS_TBL, MatchSpec)
    catch 'error':'badarg' -> []
    end.

%% The other channels of a call: the ones its control process has heard of,
%% and the one it is bridged to.
-spec legs(kz_term:ne_binary(), kz_term:ne_binaries()) -> kz_term:ne_binaries().
legs(CallId, OtherLegs) ->
    Bridged = try ets:lookup_element(?CHANNELS_TBL, CallId, #channel.other_leg)
              catch 'error':'badarg' -> 'undefined'
              end,
    lists:usort([Leg || Leg <- [Bridged | OtherLegs], is_binary(Leg), Leg =/= CallId]).

%% Names this node, and the process `Pid' on it, as the control of the
%% channel `UUID'. The media server tells every node, which is how the old
%% node stops publishing the channel's events and this one starts.
-spec take_control(atom(), kz_term:ne_binary(), kz_term:ne_binary(), pid()) -> freeswitch:fs_api_return().
take_control(Node, UUID, ControlQ, Pid) ->
    freeswitch:api(Node, 'kz_uuid_setvar_multi_encoded', control_vars(UUID, ControlQ, Pid)).

%% The same, for the process that gave the call away under the offers
%% `OfferIds' and did not hear it was taken. The offers are written on the
%% channel with the rest, for the processes that did take it to find. All
%% of them, and not the last alone: a process that took the call under one
%% offer may ask after the call was kept from the next.
-spec keep_control(atom(), kz_term:ne_binary(), kz_term:ne_binary(), pid(), kz_term:ne_binaries()) ->
          freeswitch:fs_api_return().
keep_control(Node, UUID, ControlQ, Pid, OfferIds) ->
    Arg = <<(control_vars(UUID, ControlQ, Pid))/binary
           ,";", ?KEPT_VARIABLE/binary, "=", (kz_binary:join(OfferIds, <<",">>))/binary
          >>,
    freeswitch:api(Node, 'kz_uuid_setvar_multi_encoded', Arg).

%% The offers a process has kept its call from, with `OfferId' the latest.
-spec kept(kz_term:ne_binary(), kz_term:ne_binaries()) -> kz_term:ne_binaries().
kept(OfferId, Kept) -> lists:sublist([OfferId | Kept], ?KEPT_OFFERS).

-spec control_vars(kz_term:ne_binary(), kz_term:ne_binary(), pid()) -> kz_term:ne_binary().
control_vars(UUID, ControlQ, Pid) ->
    NodeBin = kz_term:to_binary(node()),
    list_to_binary([UUID
                   ," ^^;Call-Control-Queue=", ControlQ
                   ,";Call-Control-PID=", kz_term:to_binary(Pid)
                   ,";ecallmgr_Ecallmgr-Node=", NodeBin
                   ,";Call-Control-Node=", NodeBin
                   ]).

%% Whether the channel `UUID' says the call given away under the offer
%% `OfferId' was kept by the process that offered it, among the offers it
%% kept the call from. A media server that
%% does not answer, or a channel that is gone, says nothing either way.
-spec was_kept(atom(), kz_term:ne_binary(), kz_term:ne_binary()) -> boolean().
was_kept(Node, UUID, OfferId) ->
    case freeswitch:api(Node, 'uuid_getvar', <<UUID/binary, " ", ?KEPT_VARIABLE/binary>>) of
        {'ok', Value} -> lists:member(OfferId, binary:split(string:trim(Value), <<",">>, ['global']));
        _Error -> 'false'
    end.

%% For a channel the node `From' offered: names this node on it, unless it
%% names another already, or is gone. A node that took the call the channel
%% belongs to has named itself on it, and is the one to publish its events.
-spec adopt_events(atom(), kz_term:ne_binary(), kz_term:api_ne_binary()) -> 'taken' | {'left', any()}.
adopt_events(Node, UUID, From) ->
    case freeswitch:api(Node, 'uuid_getvar', <<UUID/binary, " ecallmgr_Ecallmgr-Node">>) of
        {'ok', Value} ->
            case publisher(Value) of
                Named when Named =:= From; Named =:= 'undefined' ->
                    _ = take_events(Node, UUID),
                    'taken';
                Named ->
                    lager:debug("leaving ~s, which ~s publishes the events of", [UUID, Named]),
                    {'left', Named}
            end;
        Error ->
            lager:debug("leaving ~s, which ~s did not answer for: ~p", [UUID, Node, Error]),
            {'left', Error}
    end.

%% The node a channel names, from what the media server says the variable
%% holds, which is `_undef_' for one that names none.
-spec publisher(binary()) -> kz_term:api_ne_binary().
publisher(Value) ->
    case string:trim(Value) of
        <<>> -> 'undefined';
        <<"_undef_">> -> 'undefined';
        Named -> Named
    end.

%% Names this node as the one that publishes the events of the channel
%% `UUID', which has no control process to move.
-spec take_events(atom(), kz_term:ne_binary()) -> freeswitch:fs_api_return().
take_events(Node, UUID) ->
    Arg = list_to_binary([UUID, " ^^;ecallmgr_Ecallmgr-Node=", kz_term:to_binary(node())]),
    freeswitch:api(Node, 'kz_uuid_setvar_multi_encoded', Arg).
