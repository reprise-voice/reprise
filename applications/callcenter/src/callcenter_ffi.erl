%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc The calls the call center makes that `kazoo_gleam' does not cover.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% The hash that puts an account in a shard, the queue declaration that also
%%% reports what is on the queue, where a callflow action can be reached,
%%% the exit signal a listener has to act on,
%%% the ways a supervised process ends, and the atom `sup' reads as a
%%% command that has already printed what it had to say.
%%%
%%% Like every FFI module in the release's Gleam applications this is
%%% compiled by the Gleam compiler, so: no parse transform (`lager:log/4' by
%%% hand, never `lager:debug/2'), no Kazoo header (literal atoms and
%%% proplists, never a record from an `.hrl'), and every call guarded with
%%% `code:ensure_loaded/1' so the test suite runs with no release around it.
%%% @end
%%%-----------------------------------------------------------------------------
-module(callcenter_ffi).

-export([shard_for/2
        ,rendezvous_weight/2
        ,presence_call_id/1
        ,status_change_id/3
        ,unsettled_delivery/0
        ,redelivered_delivery/0
        ,declare_queue/1
        ,passive_declare_queue/1
        ,is_not_found/1
        ,declare_marker/2
        ,is_precondition_failed/1
        ,node_term/1
        ,put_node_term/2
        ,register_views/0
        ,register_views_now/0
        ,is_exit_from/2
        ,monotonic_ms/0
        ,leg_prefix/1
        ,no_return/0
        ,broker_available/0
        ,stop_normally/0
        ,consumer_held/0
        ,consumer_was_held/0
        ,consumer_lost/0
        ,consumer_lost_at/0
        ,node_started_at/0
        ,stop_shutdown/0
        ,terminate/2
        ,log_debug/1
        ,callflow_executor/1
        ,callflow_queue/0
        ,shard_confirm_consuming/3
        ,shard_revoke_consuming/2
        ,shard_revoke_listener/2
        ,shard_is_consuming/1
        ,ownership_confirm/5
        ,ownership_begin_handover/2
        ,ownership_revoke_generation/2
        ,ownership_revoke_tree/2
        ,ownership_revoke_listener/2
        ,ownership_generation_valid/2
        ,ownership_current/1
        ,new_login_id/1
        ,records_wal_start/1
        ,records_wal_append/3
        ,records_wal_ack/2
        ,records_wal_pending_ops/1
        ,records_wal_unclaimed_before/2
        ,records_wal_unclaimed/1
        ,records_wal_batch/2
        ,records_wal_claim/2
        ,records_wal_attached/1
        ,records_wal_is_unclaimed/2
        ,records_wal_add_unresolved/2
        ,records_wal_clear/1
        ,records_wal_reset/1
        ,records_wal_detached_drop/1
        ,records_wal_incarnation/1
        ,survey_active_start/1
        ,survey_active_add/3
        ,survey_active_remove/2
        ,survey_active_clear/1
        ,survey_active_was_started/1
        ]).

%% The call actor's reach: see `callcenter/call/actor'.
-export([bind_call/1
        ,unbind_call/1
        ,kapi_payload/1
        ,reply_address/0
        ,send_command/2
        ,send_command_guarded/3
        ,with_guarded_call/2
        ,run_guarded_call/3
        ,callflow_branches/2
        ]).

%% The call publishers': see `callcenter/call/publishers'.
-export([ensure_channel/0
        ,has_channel/0
        ,acquire_channel_interruptible/2
        ,publish_here/3
        ,publish_here_to/4
        ,publish_guarded/5
        ,publish_originate_bounded/4
        ,run_guarded/1
        ,pub_track_send/4
        ,pub_track_missing/3
        ,pub_track_complete/5
        ,pub_track_failed/5
        ,pub_track_barrier/4
        ,pub_track_barrier_done/6
        ,pub_track_barrier_aborted/6
        ,pub_track_size/1
        ,pub_track_stats/0
        ,pub_track_overflows/1
        ,pub_track_retire_token/2
        ,pub_track_retire_call/3
        ]).

%% The node's stall watch: see `callcenter/stall'.
-export([stall_note/2
        ,stall_watch/0
        ,high_priority/0
        ,is_shutdown/1
        ]).

%%------------------------------------------------------------------------------
%% @doc The shard an account belongs to: `erlang:phash2(AccountId, Shards)'.
%%
%% The only place it is computed, through `callcenter/shards': the callflow
%% action that publishes a member and the node holding the shard have to
%% agree on it, or the message goes to a queue nobody is consuming.
%% @end
%%------------------------------------------------------------------------------
-spec shard_for(binary(), pos_integer()) -> non_neg_integer().
shard_for(AccountId, Shards) when Shards > 0 ->
    erlang:phash2(AccountId, Shards).

%%------------------------------------------------------------------------------
%% @doc How much a member wants a shard, for `callcenter/shards:assign/2'.
%%
%% `erlang:phash2/2' is the same on every node and every release of the
%% runtime, which is what lets every node rank the members the same way
%% without asking each other.
%% @end
%%------------------------------------------------------------------------------
-spec rendezvous_weight(binary(), non_neg_integer()) -> non_neg_integer().
rendezvous_weight(Member, Shard) ->
    erlang:phash2({Member, Shard}, 1 bsl 32).

%%------------------------------------------------------------------------------
%% @doc The call id a presence update for a presence id carries.
%%
%% `kapps_call_command:presence/2' makes one up from the presence id when
%% there is no call, so that every update for the same key carries the same
%% identifier and omnipresence treats them as one dialogue. This is that
%% function's `?FAKE_CALLID': the MD5 of the presence id, in hexadecimal.
%% @end
%%------------------------------------------------------------------------------
-spec presence_call_id(binary()) -> binary().
presence_call_id(PresenceId) ->
    Digest = crypto:hash('md5', PresenceId),
    <<<<(integer_to_binary(Nibble, 16))/binary>> || <<Nibble:4>> <= Digest>>.

%%------------------------------------------------------------------------------
%% @doc The document id of one availability change.
%%
%% Agent, new value and second. Requirement 0.6 says two nodes acting on one
%% event must give the same result as one, and this is where that is made
%% true for the status log: the same change written twice is one document,
%% not two lines in a supervisor's report.
%% @end
%%------------------------------------------------------------------------------
-spec status_change_id(binary(), binary(), integer()) -> binary().
status_change_id(AgentId, To, At) ->
    <<"agent_status_change-"
     ,AgentId/binary, "-"
     ,(integer_to_binary(At))/binary, "-"
     ,To/binary
    >>.

%%------------------------------------------------------------------------------
%% @doc A delivery that never came off a broker.
%%
%% `kazoo/listener' hands a delivery over as an opaque term and settles it
%% through `gen_listener', so a test that has no broker still needs one of
%% the right shape to hand to a dispatcher. Acking or nacking this one
%% reaches a `gen_listener' that is not there, which the library already
%% catches.
%% @end
%%------------------------------------------------------------------------------
-spec unsettled_delivery() -> {'kazoo_gleam_delivery', 'undefined', 'undefined'}.
unsettled_delivery() ->
    {'kazoo_gleam_delivery', 'undefined', 'undefined'}.

%%------------------------------------------------------------------------------
%% @doc The same, flagged as a message the broker has handed out before.
%%
%% Here beside `unsettled_delivery/0' and for the same reason: both are for
%% the suite and neither can live under `test'. `gleam export
%% erlang-shipment' copies every native module it finds, `test' included,
%% into the shipment's `ebin', so a module moved there would ship under a
%% name that says it should not have. Two functions that build a term cost
%% the release nothing.
%%
%% The flag lives in the `#'basic.deliver'{}' a delivery carries, which is
%% built by hand -- `{'basic.deliver', ConsumerTag, DeliveryTag, Redelivered,
%% Exchange, RoutingKey}' -- because this file, like every FFI module the
%% Gleam compiler builds, has no include path to name the record with.
%% `kazoo_gleam_listener:redelivered/1' reads it back the same way.
%% @end
%%------------------------------------------------------------------------------
-spec redelivered_delivery() -> {'kazoo_gleam_delivery', 'undefined', tuple()}.
redelivered_delivery() ->
    {'kazoo_gleam_delivery'
    ,'undefined'
    ,{'basic.deliver', 'undefined', 1, 'true', <<>>, <<>>}
    }.

%%------------------------------------------------------------------------------
%% @doc Register the application's CouchDB views, and bind so that they are
%% re-registered whenever the platform refreshes.
%%
%% `applications/callcenter/priv/couchdb/views' holds one file per
%% classification; `kapps_maintenance' calls `register_views/0' back on every
%% refresh, which is how skel does it and how a fresh database gets the views
%% without an operator step.
%% @end
%%------------------------------------------------------------------------------
-spec register_views() -> 'nil'.
register_views() ->
    _ = case code:ensure_loaded('kapps_maintenance') of
            {'error', _Reason} -> 'ok';
            {'module', 'kapps_maintenance'} ->
                catch kapps_maintenance:bind_and_register_views('callcenter'
                                                               ,'callcenter_ffi'
                                                               ,'register_views_now'
                                                               )
        end,
    'nil'.

%%------------------------------------------------------------------------------
%% @doc The callback `bind_and_register_views/3' binds and then calls.
%% @end
%%------------------------------------------------------------------------------
-spec register_views_now() -> 'ok'.
register_views_now() ->
    kz_datamgr:register_views_from_folder('callcenter').

%%------------------------------------------------------------------------------
%% @doc Declare one of the application's durable queues and answer what is on
%% it: `{MessageCount, ConsumerCount}'.
%%
%% `Spec' is the queue half of a `kazoo/listener' spec, the one
%% `callcenter/shards' gives the listener that consumes the queue, and it is
%% turned into options exactly as `kazoo_gleam_listener' turns it, so a queue
%% declared here and then consumed by a listener does not fail on mismatched
%% arguments.
%%
%% The counts are what the broker answers a `queue.declare' with, and there
%% is one thing they do not say: a message that has been delivered to a
%% consumer and not yet acked is on neither count. So a message count of zero
%% means "nothing is waiting", not "nothing exists" -- unless the consumer
%% count is zero as well, and then it means both. The consumer count is the
%% one the placement (`callcenter/placement') reads: a member queue with a
%% consumer is a shard some node holds, and a node's own queue with one is a
%% member (`callcenter/members').
%%
%% A channel is asked for with a timeout rather than taken with
%% `kz_amqp_channel:consumer_channel/0', which waits for one for ever: this
%% is reached from `sup' and from application start-up, and neither should
%% hang on a node whose broker is not there.
%% @end
%%------------------------------------------------------------------------------
-spec declare_queue(map()) -> {'ok', {non_neg_integer(), non_neg_integer()}} | {'error', binary()}.
declare_queue(Spec) ->
    case channel(5000) of
        'false' -> {'error', <<"unavailable">>};
        'true' -> declare_on_channel(Spec)
    end.

-spec declare_on_channel(map()) -> {'ok', {non_neg_integer(), non_neg_integer()}} | {'error', binary()}.
declare_on_channel(#{<<"name">> := Queue}=Spec) ->
    try kz_amqp_util:new_queue(Queue, queue_options(Spec)) of
        {_Q, MessageCount, ConsumerCount} -> {'ok', {MessageCount, ConsumerCount}};
        {'error', Reason} ->
            maybe_reset_probe_channel(Reason),
            {'error', reason(Reason)};
        _Other -> {'error', <<"unexpected_declare">>}
    catch
        _E:R ->
            maybe_reset_probe_channel(R),
            {'error', reason(R)}
    end.

%%------------------------------------------------------------------------------
%% @doc Passively inspect a queue on the calling process's AMQP channel without
%% creating it.
%%
%% `{ok, {some, {MessageCount, ConsumerCount}}}' when the queue exists;
%% `{ok, none}' when the broker confirmed it does not (`404 NOT_FOUND'), after
%% clearing the closed channel from the calling process so the next probe
%% reopens a fresh one; `{error, Reason}' on a timeout or transport failure so
%% a transient error never looks like a missing peer.
%% @end
%%------------------------------------------------------------------------------
-spec passive_declare_queue(binary()) ->
          {'ok', {'some', {non_neg_integer(), non_neg_integer()}} | 'none'} | {'error', binary()}.
passive_declare_queue(<<>>) ->
    {'error', <<"empty_queue">>};
passive_declare_queue(Queue) when is_binary(Queue) ->
    case channel(5000) of
        'false' -> {'error', <<"unavailable">>};
        'true' -> passive_declare_on_channel(Queue)
    end.

-spec passive_declare_on_channel(binary()) ->
          {'ok', {'some', {non_neg_integer(), non_neg_integer()}} | 'none'} | {'error', binary()}.
passive_declare_on_channel(Queue) ->
    Options = [{'passive', 'true'}, {'return_field', 'all'}],
    try kz_amqp_util:new_queue(Queue, Options) of
        {_Q, MessageCount, ConsumerCount} ->
            {'ok', {'some', {MessageCount, ConsumerCount}}};
        {'error', Reason} ->
            passive_declare_error(Reason);
        _Other ->
            {'error', <<"unexpected_declare">>}
    catch
        _E:R ->
            passive_declare_error(R)
    end.

-spec passive_declare_error(any()) -> {'ok', 'none'} | {'error', binary()}.
%% kz_amqp_channel catches the exit and returns its reason, without EXIT.
%% Only unwrap a channel shutdown with the actual gen_server call context.
passive_declare_error({{'shutdown', _}=Close, {'gen_server', 'call', _}}) ->
    passive_declare_error(Close);
passive_declare_error(Reason) ->
    case is_not_found_reason(Reason) of
        'true' ->
            reset_probe_channel(),
            %% release/0 returns after unregistering handlers. The assignment
            %% server removes its ETS row in a subsequent cast. get_channel/1
            %% can still return the dead PID until then, and a 404 defers its
            %% replacement. Never use that row for the next listener probe.
            await_probe_release(erlang:monotonic_time(millisecond) + 100);
        'false' ->
            maybe_reset_probe_channel(Reason),
            {'error', reason(Reason)}
    end.

-spec await_probe_release(integer()) -> {'ok', 'none'} | {'error', binary()}.
await_probe_release(Deadline) ->
    try kz_amqp_assignments:find() of
        {'error', 'no_channel'} -> {'ok', 'none'};
        _ ->
            case erlang:monotonic_time(millisecond) < Deadline of
                'true' ->
                    timer:sleep(1),
                    await_probe_release(Deadline);
                'false' -> {'error', <<"release_timeout">>}
            end
    catch
        _:_ -> {'error', <<"unavailable">>}
    end.

-spec is_not_found_reason(any()) -> boolean().
is_not_found_reason({'server_initiated_close', 404, _}) -> 'true';
is_not_found_reason({'shutdown', {'server_initiated_close', 404, _}}) -> 'true';
is_not_found_reason({'amqp_error', 'not_found', _, _}) -> 'true';
is_not_found_reason({'shutdown', {'amqp_error', 'not_found', _, _}}) -> 'true';
is_not_found_reason({'EXIT', {{'shutdown', Inner}, _}}) -> is_not_found_reason(Inner);
is_not_found_reason({'EXIT', {'shutdown', Inner}}) -> is_not_found_reason(Inner);
is_not_found_reason(Reason) when is_binary(Reason) -> is_not_found(Reason);
is_not_found_reason(_Reason) -> 'false'.

%%------------------------------------------------------------------------------
%% @doc Whether a broker refusal text is an AMQP `404 NOT_FOUND' close.
%%
%% Only matches structured AMQP 404 close representations or the broker reply
%% prefix `NOT_FOUND - ', never arbitrary substrings (such as a queue name
%% containing `not_found' inside a `PRECONDITION_FAILED' refusal).
%% @end
%%------------------------------------------------------------------------------
-spec is_not_found(binary()) -> boolean().
is_not_found(<<"NOT_FOUND - ", _/binary>>) -> 'true';
is_not_found(<<"NOT_FOUND">>) -> 'true';
is_not_found(<<"not_found">>) -> 'true';
is_not_found(<<"{server_initiated_close,404,", _/binary>>) -> 'true';
is_not_found(<<"{amqp_error,not_found,", _/binary>>) -> 'true';
is_not_found(_Text) -> 'false'.

-spec maybe_reset_probe_channel(any()) -> 'ok'.
maybe_reset_probe_channel('no_channel') -> reset_probe_channel();
maybe_reset_probe_channel({'server_initiated_close', _, _}) -> reset_probe_channel();
maybe_reset_probe_channel({'shutdown', _}) -> reset_probe_channel();
maybe_reset_probe_channel(_Reason) -> 'ok'.

-spec reset_probe_channel() -> 'ok'.
reset_probe_channel() ->
    _ = try kz_amqp_channel:remove_consumer_channel() catch _:_ -> 'ok' end,
    _ = try kz_amqp_assignments:release() catch _:_ -> 'ok' end,
    'ok'.

%% `kazoo_gleam_listener:queue_options/1', and the counts back.
-spec queue_options(map()) -> list().
queue_options(Spec) ->
    [{'durable', maps:get(<<"durable">>, Spec, 'false')}
    ,{'exclusive', maps:get(<<"exclusive">>, Spec, 'false')}
    ,{'auto_delete', maps:get(<<"auto_delete">>, Spec, 'true')}
    ,{'arguments', [{<<"x-message-ttl">>, limit(maps:get(<<"ttl">>, Spec, 'undefined'))}
                   ,{<<"x-max-length">>, limit(maps:get(<<"max_length">>, Spec, 'undefined'))}
                   ]}
    ,{'return_field', 'all'}
    ].

-spec limit(any()) -> any().
limit(<<"infinity">>) -> 'infinity';
limit(Limit) -> Limit.

%%------------------------------------------------------------------------------
%% @doc Declare the queue that carries the cluster's shard count, in a process
%% of its own, and say whether the broker agreed.
%%
%% `callcenter.shards' is durable, never consumed and never published to,
%% and declared with `x-max-length' set to the count. A second declaration
%% with other arguments is refused by the broker with `PRECONDITION_FAILED',
%% which is how a node whose count differs from the one the queue was
%% declared with finds out: `{error, {mismatch, Reason}}'. Anything else
%% going wrong -- no broker, no channel -- is `{error, {unreachable,
%% Reason}}', which says nothing about the count.
%%
%% A process of its own because a refused declaration closes the channel it
%% was made on, and the channel is the calling process's: an owner's, or the
%% callflow's. This one's goes with it, and the caller's is never touched.
%% @end
%%------------------------------------------------------------------------------
-spec declare_marker(binary(), pos_integer()) ->
          {'ok', 'nil'} | {'error', {'mismatch' | 'unreachable', binary()}}.
declare_marker(Queue, Count) ->
    Parent = self(),
    Ref = make_ref(),
    {Pid, Monitor} =
        spawn_monitor(fun() ->
                              Parent ! {Ref, declare_marker_here(Queue, Count)},
                              exit('shutdown')
                      end),
    receive
        {Ref, Result} ->
            erlang:demonitor(Monitor, ['flush']),
            Result;
        {'DOWN', Monitor, 'process', Pid, Reason} ->
            {'error', {'unreachable', reason(Reason)}}
    after 15000 ->
            erlang:demonitor(Monitor, ['flush']),
            exit(Pid, 'kill'),
            {'error', {'unreachable', <<"timeout">>}}
    end.

-spec declare_marker_here(binary(), pos_integer()) ->
          {'ok', 'nil'} | {'error', {'mismatch' | 'unreachable', binary()}}.
declare_marker_here(Queue, Count) ->
    case channel(5000) of
        'false' -> {'error', {'unreachable', <<"unavailable">>}};
        'true' ->
            Options = [{'durable', 'true'}
                      ,{'exclusive', 'false'}
                      ,{'auto_delete', 'false'}
                      ,{'arguments', [{<<"x-message-ttl">>, 'infinity'}
                                     ,{<<"x-max-length">>, Count}
                                     ]}
                      ,{'return_field', 'all'}
                      ],
            try kz_amqp_util:new_queue(Queue, Options) of
                {_Q, _Messages, _Consumers} -> {'ok', 'nil'};
                {'error', Reason} -> marker_error(Reason);
                Other -> marker_error(Other)
            catch
                _E:R -> marker_error(R)
            end
    end.

-spec marker_error(any()) -> {'error', {'mismatch' | 'unreachable', binary()}}.
marker_error(Reason) ->
    Text = reason(Reason),
    case is_precondition_failed(Text) of
        'true' -> {'error', {'mismatch', Text}};
        'false' -> {'error', {'unreachable', Text}}
    end.

%%------------------------------------------------------------------------------
%% @doc Whether the text of a refusal is the broker's `PRECONDITION_FAILED':
%% the reply text both RabbitMQ and LavinMQ close a channel with when a queue
%% is declared again with other arguments.
%% @end
%%------------------------------------------------------------------------------
-spec is_precondition_failed(binary()) -> boolean().
is_precondition_failed(Text) ->
    binary:match(Text, <<"PRECONDITION_FAILED">>) =/= 'nomatch'.

%%------------------------------------------------------------------------------
%% @doc One of this node's own values, kept for the life of the VM:
%% `persistent_term' under `{callcenter, Name}'. Written once or twice in a
%% node's life, read on every call.
%% @end
%%------------------------------------------------------------------------------
-spec node_term(binary()) -> {'ok', any()} | {'error', 'nil'}.
node_term(Name) ->
    try persistent_term:get({'callcenter', Name}) of
        Value -> {'ok', Value}
    catch
        'error':'badarg' -> {'error', 'nil'}
    end.

-spec put_node_term(binary(), any()) -> 'nil'.
put_node_term(Name, Value) ->
    persistent_term:put({'callcenter', Name}, Value),
    'nil'.

%%------------------------------------------------------------------------------
%% @doc Whether there is a `gen_listener' in this VM to start at all.
%%
%% False under `gleam test' and `gleam run', which have the application but
%% not the release around it. The lease listeners are the whole of the tree,
%% so without this the application cannot start at all off a node.
%% @end
%%------------------------------------------------------------------------------
-spec broker_available() -> boolean().
broker_available() ->
    case code:ensure_loaded('gen_listener') of
        {'module', 'gen_listener'} -> 'true';
        {'error', _Reason} -> 'false'
    end.

%%------------------------------------------------------------------------------
%% @doc The `cf_exe' running a callflow action, spelled as `kapi:encode_pid/2'
%% spells it in a `Controller-Queue': `<0.123.0>'. `none' for anything that
%% is not a call a callflow is running, the test suite's calls included.
%% @end
%%------------------------------------------------------------------------------
-spec callflow_executor(any()) -> {'some', binary()} | 'none'.
callflow_executor(Call) ->
    case code:ensure_loaded('kapps_call') of
        {'module', 'kapps_call'} ->
            try kapps_call:kvs_fetch('cf_exe_pid', Call) of
                Pid when is_pid(Pid) -> {'some', list_to_binary(pid_to_list(Pid))};
                _ -> 'none'
            catch
                _:_ -> 'none'
            end;
        _ -> 'none'
    end.

%%------------------------------------------------------------------------------
%% @doc The queue one of this node's callflow listeners consumes.
%%
%% `cf_listener_sup' runs every `cf_listener' of the node, and they share one
%% queue, `callflow_route_<instance>', which is bound to the `targeted'
%% exchange under its own name and is where a route win arrives. A listener
%% hands a message carrying `Deliver-To-PID' to that pid, so a
%% `pid://<pid>/<queue>' address with this queue reaches any process on this
%% node. `none' when callflow is not running here, or no listener answers.
%% @end
%%------------------------------------------------------------------------------
-spec callflow_queue() -> {'some', binary()} | 'none'.
callflow_queue() ->
    try supervisor:which_children('cf_listener_sup') of
        Children ->
            first_queue([Pid || {_, Pid, _, _} <- Children, is_pid(Pid)])
    catch
        _:_ -> 'none'
    end.

-spec first_queue([pid()]) -> {'some', binary()} | 'none'.
first_queue([]) -> 'none';
first_queue([Pid | Pids]) ->
    try gen_listener:queue_name(Pid) of
        Queue when is_binary(Queue), Queue =/= <<>> -> {'some', Queue};
        _ -> first_queue(Pids)
    catch
        _:_ -> first_queue(Pids)
    end.

%%------------------------------------------------------------------------------
%% @doc Whether a term a listener was sent is an exit signal from that pid.
%%
%% `gen_listener' traps exits, so a link to a dead owner arrives as an
%% ordinary message and the listener carries on consuming a queue nobody owns
%% any more. The member listener watches for this one and stops.
%% @end
%%------------------------------------------------------------------------------
-spec is_exit_from(any(), pid()) -> boolean().
is_exit_from({'EXIT', Pid, _Reason}, Pid) -> 'true';
is_exit_from({'other', {'EXIT', Pid, _Reason}}, Pid) -> 'true';
is_exit_from(_Term, _Pid) -> 'false'.

%%------------------------------------------------------------------------------
%% @doc End the calling process with reason `shutdown', from inside one of
%% its own callbacks: what a supervisor's child answers the supervisor's
%% shutdown with, once it has finished tidying up.
%% @end
%%------------------------------------------------------------------------------
-spec stop_shutdown() -> no_return().
stop_shutdown() -> exit('shutdown').

%%------------------------------------------------------------------------------
%% @doc Shut a supervisor down, from any process, and wait for it to be gone.
%%
%% `sys:terminate/3' is a system message, so unlike an exit signal it does
%% not have to come from the supervisor's parent. It is answered before the
%% supervisor acts on it -- `sys' replies and then calls `system_terminate'
%% -- so the answer says nothing about whether the children have stopped;
%% the monitor does. `true' once the supervisor has exited, `false' when it
%% has not within the time given. A supervisor that is already gone is
%% `true'.
%% @end
%%------------------------------------------------------------------------------
-spec terminate(pid(), pos_integer()) -> boolean().
terminate(Pid, TimeoutMs) ->
    Ref = erlang:monitor('process', Pid),
    _ = (catch sys:terminate(Pid, 'shutdown', TimeoutMs)),
    receive
        {'DOWN', Ref, 'process', Pid, _Reason} -> 'true'
    after TimeoutMs ->
            erlang:demonitor(Ref, ['flush']),
            'false'
    end.

%%------------------------------------------------------------------------------
%% @doc The VM's monotonic clock in milliseconds, for a wait that is bounded
%% by time passing and not by how often it looked.
%% @end
%%------------------------------------------------------------------------------
-spec monotonic_ms() -> integer().
monotonic_ms() ->
    erlang:monotonic_time('millisecond').

%%------------------------------------------------------------------------------
%% @doc Twenty-four lower-case hex characters: the part every call id an offer
%% gives its legs starts with, worked out from the reference the dispatcher
%% made for that offer.
%%
%% A reference is unique to the node and its incarnation, so no two offers
%% anywhere share a prefix; and it is a function of the reference, so the
%% dispatcher can write on the caller's record the prefix the caller's actor
%% rings with, for whoever takes the caller over to read. A callflow action
%% names a passage the same way.
%% @end
%%------------------------------------------------------------------------------
-spec leg_prefix(reference()) -> binary().
leg_prefix(Serial) ->
    <<Part:12/binary, _/binary>> = crypto:hash('sha256', term_to_binary(Serial)),
    string:lowercase(binary:encode_hex(Part)).

%%------------------------------------------------------------------------------
%% @doc End the calling process, from inside one of its own callbacks.
%%
%% A `gen_server' callback that exits with `normal' terminates the server
%% normally: `terminate/2' runs and no crash is reported. It is how a
%% listener stops itself, which it cannot do with `gen_listener:stop/1' --
%% that is a call, and a process cannot call itself.
%% @end
%%------------------------------------------------------------------------------
-spec stop_normally() -> no_return().
stop_normally() -> exit('normal').

%%------------------------------------------------------------------------------
%% @doc Note that this node has just lost a member consumer it had not given
%% up, and when it last did, in Gregorian seconds; 0 when it never has.
%%
%% One time for the node and not one for each shard: a broker restart takes
%% every consumer at once, and the shard that takes a member queue next may
%% never have held it. Kept in the application's environment, which is
%% there whether or not the application is running and is gone with the VM,
%% as the consumers it speaks of are.
%% @end
%%------------------------------------------------------------------------------
%%------------------------------------------------------------------------------
%% @doc Note, in the listener's own process, that the broker gave it its
%% consumer, and whether it ever did.
%%
%% A listener's consumer is not its to consume when the broker took it away
%% and when the broker never gave it: another node holds the queue. Only
%% the first is a consumer lost (`consumer_lost/0'), and the listener is
%% told the two the same way.
%% @end
%%------------------------------------------------------------------------------
-spec consumer_held() -> 'nil'.
consumer_held() ->
    _ = put('callcenter_member_consumer_held', 'true'),
    'nil'.

-spec consumer_was_held() -> boolean().
consumer_was_held() ->
    get('callcenter_member_consumer_held') =:= 'true'.

-spec consumer_lost() -> 'nil'.
consumer_lost() ->
    Now = calendar:datetime_to_gregorian_seconds(calendar:universal_time()),
    'ok' = application:set_env('callcenter', 'member_consumer_lost_at', Now),
    'nil'.

-spec consumer_lost_at() -> non_neg_integer().
consumer_lost_at() ->
    case application:get_env('callcenter', 'member_consumer_lost_at') of
        {'ok', At} when is_integer(At), At > 0 -> At;
        _ -> 0
    end.

%%------------------------------------------------------------------------------
%% @doc The Gregorian second this VM started.
%%
%% What `consumer_lost/0' notes is gone with the VM. A node that restarts
%% while the broker is away comes back knowing of no consumer lost, and the
%% broker it comes back to has forgotten which members it had delivered. A
%% caller who joined before the VM started was never this VM's to know of,
%% whatever became of the node that held them.
%% @end
%%------------------------------------------------------------------------------
-spec node_started_at() -> non_neg_integer().
node_started_at() ->
    Now = calendar:datetime_to_gregorian_seconds(calendar:universal_time()),
    Up = erlang:monotonic_time() - erlang:system_info('start_time'),
    Now - erlang:convert_time_unit(Up, 'native', 'second').

%%------------------------------------------------------------------------------
%% @doc The atom `sup' reads as "this command printed what it had to say".
%%
%% Without it `sup' prints the function's return value after the report, and
%% a Gleam function always returns something.
%% @end
%%------------------------------------------------------------------------------
-spec no_return() -> 'no_return'.
no_return() -> 'no_return'.

%%------------------------------------------------------------------------------
%% @doc One line in the Kazoo log at debug level, for what is only worth
%% reading while chasing something: a reply the dispatcher dropped because
%% the offer it names is gone. `kazoo_gleam' logs at info and error only.
%%
%% Guarded the way `kazoo_gleam_ffi:log_info/1' is: no lager in a test suite.
%% @end
%%------------------------------------------------------------------------------
-spec log_debug(binary()) -> 'nil'.
log_debug(Message) ->
    _ = case code:ensure_loaded('lager') of
            {'module', 'lager'} -> lager:log('debug', self(), "~s", [Message]);
            {'error', _Reason} -> logger:debug("~s", [Message])
        end,
    'nil'.

%%%=============================================================================
%%% The call actor
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc Hear every event of a call id from now on, in the calling process's
%% mailbox, as `{kapi, Msg}': `kz_events:bind_call_id/1', the node's pooled
%% call events. The caller's own events and each of its offer's legs are
%% bound one by one, by the actor that commands them. Nothing where there
%% are no call events to bind to: the test suite, which hands the actor its
%% events itself.
%% @end
%%------------------------------------------------------------------------------
-spec bind_call(binary()) -> 'nil'.
bind_call(CallId) ->
    try kz_events:bind_call_id(CallId)
    catch _E:_R -> 'ok'
    end,
    'nil'.

%%------------------------------------------------------------------------------
%% @doc Stop hearing a call id. `gproc' refuses to take back what was never
%% registered, and a leg unbound twice is nothing.
%% @end
%%------------------------------------------------------------------------------
-spec unbind_call(binary()) -> 'nil'.
unbind_call(CallId) ->
    try kz_events:unbind_call_id(CallId)
    catch _E:_R -> 'ok'
    end,
    'nil'.

%%------------------------------------------------------------------------------
%% @doc The message a `{kapi, Msg}' carries, as a map for `kazoo/doc': a call
%% event from `kz_events', or a reply `gen_listener' handed straight to the
%% pid its `Deliver-To-PID' named. `nil' for anything else of that shape.
%% @end
%%------------------------------------------------------------------------------
-spec kapi_payload(any()) -> {'ok', map()} | {'error', 'nil'}.
kapi_payload({'kapi', {_Delivery, _Type, Map}}) when is_map(Map) -> {'ok', Map};
kapi_payload({'kapi', {_Delivery, _Type, JObj}}) ->
    try {'ok', kz_json:to_map(JObj)}
    catch _E:_R -> {'error', 'nil'}
    end;
kapi_payload(_Other) -> {'error', 'nil'}.

%%------------------------------------------------------------------------------
%% @doc Where a reply to the calling process goes: `pid://<self>/<queue>',
%% the queue of this node's call reply listener (`callcenter/call/replies'),
%% which hands whatever carries that address straight to this pid. `nil'
%% until the listener has said what its queue is.
%% @end
%%------------------------------------------------------------------------------
-spec reply_address() -> {'ok', binary()} | {'error', 'nil'}.
reply_address() ->
    case node_term(<<"call_replies_queue">>) of
        {'ok', Queue} when is_binary(Queue), Queue =/= <<>> ->
            {'ok', kapi:encode_pid(Queue, self())};
        _ -> {'error', 'nil'}
    end.

%%------------------------------------------------------------------------------
%% @doc Send one command to a call's control queue from the calling process,
%% as `kapps_call_command:send_command/2' sends every command: the call's
%% `Call-ID' and the caller's own headers added. `Json' is the command's
%% fields. Anything `kazoo_gleam' has no function for -- a `noop' with a
%% known `Msg-ID', `connect_leg', a `set' run at once -- goes this way.
%% On a node with a broker the calling process is the call's publisher
%% (`callcenter/call/publishers'), running what the call's actor handed it,
%% and never the actor.
%% @end
%%------------------------------------------------------------------------------
-spec send_command(any(), binary()) -> {'ok', 'nil'} | {'error', binary()}.
send_command(Call, Json) ->
    send_command_guarded(Call, Json, fun() -> 'true' end).

%%------------------------------------------------------------------------------
%% @doc Send one dialplan command to `Call''s control queue through the guarded
%% `publish_on/3' path: builds the dialplan payload, resolves any `consumer://'
%% target, acquires the exact channel interruptibly, rechecks `ValidFun()', and
%% publishes directly on that channel without falling back to `publish/2'.
%% @end
%%------------------------------------------------------------------------------
-spec send_command_guarded(any(), binary(), fun(() -> boolean())) ->
          {'ok', 'nil'} | {'error', binary()}.
send_command_guarded(Call, Json, ValidFun) ->
    case ValidFun() of
        'false' -> {'error', <<"revoked">>};
        'true' ->
            case code:ensure_loaded('kapps_call') of
                {'error', _} ->
                    case Call of
                        {'kazoo_gleam_call', Map} when is_map(Map) ->
                            case maps:get(<<"Control-Queue">>, Map, <<>>) of
                                CtrlQ when is_binary(CtrlQ), CtrlQ =/= <<>> -> {'ok', 'nil'};
                                _ -> {'error', <<"no_control_queue">>}
                            end;
                        _ -> {'error', <<"unavailable">>}
                    end;
                {'module', 'kapps_call'} ->
                    try kz_json:to_proplist(kz_json:decode(Json)) of
                        Cmd -> send_command_proplist_guarded(Call, Cmd, ValidFun)
                    catch
                        _E:R -> {'error', reason(R)}
                    end
            end
    end.

%%------------------------------------------------------------------------------
%% @doc Attach a custom publish function to a `kapps_call' so `call.play',
%% `call.hold', `call.hangup', `call.start_recording', and `send_command' all
%% route through the guarded `publish_on/3' path with `ValidFun'. Fails
%% explicitly if installing the guard fails or the call has no control queue.
%% @end
%%------------------------------------------------------------------------------
-spec with_guarded_call(any(), fun(() -> boolean())) -> {'ok', any()} | {'error', binary()}.
with_guarded_call(Call, ValidFun) ->
    case ValidFun() of
        'false' -> {'error', <<"revoked">>};
        'true' ->
            case code:ensure_loaded('kapps_call') of
                {'error', _} ->
                    case Call of
                        {'kazoo_gleam_call', Map} when is_map(Map) ->
                            case maps:get(<<"Control-Queue">>, Map, <<>>) of
                                CtrlQ when is_binary(CtrlQ), CtrlQ =/= <<>> -> {'ok', Call};
                                _ -> {'error', <<"no_control_queue">>}
                            end;
                        _ -> {'error', <<"unavailable">>}
                    end;
                {'module', 'kapps_call'} ->
                    try kapps_call:is_call(Call) of
                        'true' ->
                            case kapps_call:control_queue(Call) of
                                CtrlQ when is_binary(CtrlQ), CtrlQ =/= <<>> ->
                                    PubFun = fun(Cmd, C) ->
                                                     case send_command_proplist_guarded(C, Cmd, ValidFun) of
                                                         {'ok', 'nil'} ->
                                                             Prev = case get('$callcenter_guarded_sent') of
                                                                        N when is_integer(N) -> N;
                                                                        _ -> 0
                                                                    end,
                                                             _ = put('$callcenter_guarded_sent', Prev + 1),
                                                             'ok';
                                                         {'error', Reason} ->
                                                             throw({'callcenter_publish_error', Reason})
                                                     end
                                             end,
                                    {'ok', kapps_call:set_custom_publish_function(PubFun, Call)};
                                _ ->
                                    {'error', <<"no_control_queue">>}
                            end;
                        'false' ->
                            {'error', <<"invalid_call">>}
                    catch
                        _E:R -> {'error', reason(R)}
                    end
            end
    end.

%%------------------------------------------------------------------------------
%% @doc Run `ActionFun(GuardedCall)' after installing the guarded publisher on
%% `Call'. Returns `{error, Reason}' if installing the guard fails, if the
%% underlying guarded publish fails, or if a real `kapps_call' action returns
%% without invoking the guarded publish hook.
%% @end
%%------------------------------------------------------------------------------
-spec run_guarded_call(any(), fun(() -> boolean()), fun((any()) -> any())) ->
          {'ok', 'nil'} | {'error', binary()}.
run_guarded_call(Call, ValidFun, ActionFun) ->
    case with_guarded_call(Call, ValidFun) of
        {'error', Reason} -> {'error', Reason};
        {'ok', Guarded} ->
            IsFake = (code:ensure_loaded('kapps_call') =/= {'module', 'kapps_call'})
                andalso is_tuple(Call)
                andalso tuple_size(Call) =:= 2
                andalso element(1, Call) =:= 'kazoo_gleam_call',
            PrevSent = put('$callcenter_guarded_sent', 0),
            try ActionFun(Guarded) of
                {'error', Reason} when is_binary(Reason) ->
                    {'error', Reason};
                _ ->
                    Sent = get('$callcenter_guarded_sent'),
                    case IsFake orelse (is_integer(Sent) andalso Sent > 0) of
                        'true' -> {'ok', 'nil'};
                        'false' -> {'error', <<"no_command_sent">>}
                    end
            catch
                'throw':{'callcenter_publish_error', Reason} ->
                    {'error', Reason};
                Class:Reason ->
                    {'error', iolist_to_binary(io_lib:format("~s: ~0P", [Class, Reason, 30]))}
            after
                case PrevSent of
                    'undefined' -> erase('$callcenter_guarded_sent');
                    _ -> put('$callcenter_guarded_sent', PrevSent)
                end
            end
    end.

send_command_proplist_guarded(Call, Command, ValidFun) ->
    case ValidFun() of
        'false' -> {'error', <<"revoked">>};
        'true' ->
            Modules = ['kapps_call', 'kapi_dialplan', 'kz_api', 'props', 'kz_amqp_util', 'kz_amqp_channel'],
            case lists:all(fun(M) -> element(1, code:ensure_loaded(M)) =:= 'module' end, Modules) of
                'false' -> {'error', <<"unavailable">>};
                'true' ->
                    try
                        CtrlQ = kapps_call:control_queue(Call),
                        case is_binary(CtrlQ) andalso CtrlQ =/= <<>> of
                            'false' -> {'error', <<"no_control_queue">>};
                            'true' ->
                                Q = kapps_call:controller_queue(Call),
                                CallId = kapps_call:call_id(Call),
                                AppName = kapps_call:application_name(Call),
                                AppVersion = kapps_call:application_version(Call),
                                Prop = props:insert_value(<<"Call-ID">>, CallId, Command)
                                    ++ kz_api:default_headers(Q, <<"call">>, <<"command">>, AppName, AppVersion),
                                case kapi_dialplan:build_command(props:filter_undefined(Prop)) of
                                    {'ok', Payload} ->
                                        guarded_publish_prepared(<<"callctl">>, CtrlQ, Payload, [], 500, ValidFun);
                                    {'error', Reason} ->
                                        {'error', reason(Reason)}
                                end
                        end
                    catch
                        _E:R -> {'error', reason(R)}
                    end
            end
    end.

%%------------------------------------------------------------------------------
%% @doc Make sure the calling process has an AMQP channel of its own. Bounded
%% to 500 ms so startup or reconnect never stalls a publisher beyond the
%% quiescence budget.
%% @end
%%------------------------------------------------------------------------------
-spec ensure_channel() -> boolean().
ensure_channel() -> channel(500).

%%------------------------------------------------------------------------------
%% @doc Non-blocking check for whether this publisher process already holds a
%% live AMQP channel.
%% @end
%%------------------------------------------------------------------------------
-spec has_channel() -> boolean().
has_channel() ->
    case get('$kz_amqp_consumer_channel') of
        Ch when is_pid(Ch) ->
            case is_process_alive(Ch) of
                'true' -> 'true';
                'false' ->
                    _ = put('$kz_amqp_consumer_channel', 'undefined'),
                    find_live_channel('self') =/= 'none'
            end;
        _ ->
            find_live_channel('self') =/= 'none'
    end.

%%------------------------------------------------------------------------------
%% @doc Acquire a channel for the calling publisher within `TimeoutMs', polling
%% in short slices so revocation (`ValidFun() =:= false') interrupts promptly.
%% @end
%%------------------------------------------------------------------------------
-spec acquire_channel_interruptible(non_neg_integer(), fun(() -> boolean())) ->
          'ready' | 'revoked' | {'unavailable', binary()}.
acquire_channel_interruptible(TimeoutMs, ValidFun) ->
    Deadline = monotonic_ms() + erlang:max(0, TimeoutMs),
    case acquire_channel_until('self', Deadline, ValidFun) of
        {'ok', _Ch} -> 'ready';
        {'error', <<"revoked">>} -> 'revoked';
        {'error', Reason} -> {'unavailable', Reason}
    end.

%%------------------------------------------------------------------------------
%% @doc Publish through the guarded `publish_on/3' path for a KAPI module and
%% function, with optional target queue.
%% @end
%%------------------------------------------------------------------------------
-spec publish_here(binary(), binary(), binary()) -> {'ok', 'nil'} | {'error', binary()}.
publish_here(Module, Function, Json) ->
    publish_guarded(Module, Function, 'none', Json, fun() -> 'true' end).

-spec publish_here_to(binary(), binary(), binary(), binary()) -> {'ok', 'nil'} | {'error', binary()}.
publish_here_to(Target, Module, Function, Json) ->
    publish_guarded(Module, Function, {'some', Target}, Json, fun() -> 'true' end).

-spec publish_guarded(binary(), binary(), {'some', binary()} | 'none', binary(), fun(() -> boolean())) ->
          {'ok', 'nil'} | {'error', binary()}.
publish_guarded(Module, Function, TargetOpt, Json, ValidFun) ->
    case ValidFun() of
        'false' -> {'error', <<"revoked">>};
        'true' ->
            case prepare_kapi(Module, Function, TargetOpt, Json) of
                {'ok', {Exchange, RK, Payload, Props}} ->
                    guarded_publish_prepared(Exchange, RK, Payload, Props, 500, ValidFun);
                {'error', Reason} ->
                    {'error', Reason}
            end
    end.

%%------------------------------------------------------------------------------
%% @doc Acquire an AMQP channel within `DeadlineMs', prepare `originate_req',
%% recheck deadline and ownership/stall freshness, and send on that exact
%% channel via `kz_amqp_channel:publish_on/3'. Interruptible on revocation.
%% @end
%%------------------------------------------------------------------------------
-spec publish_originate_bounded(binary(), integer(), fun(() -> integer()), fun(() -> boolean())) ->
          {'ok', 'nil'} | {'error', binary()}.
publish_originate_bounded(Json, DeadlineMs, NowMsFun, FreshFun) ->
    case NowMsFun() > DeadlineMs of
        'true' -> {'error', <<"too_late">>};
        'false' ->
            case FreshFun() of
                'false' -> {'error', <<"stale">>};
                'true' ->
                    case prepare_kapi(<<"resource">>, <<"originate_req">>, 'none', Json) of
                        {'error', Reason} -> {'error', Reason};
                        {'ok', {Exchange, RK, Payload, Props}} ->
                            ValidBeforeSend = fun() ->
                                                      (NowMsFun() =< DeadlineMs) andalso FreshFun()
                                              end,
                            case prepare_and_resolve(Exchange, RK, Payload, Props) of
                                {'error', Reason} -> {'error', Reason};
                                {'ok', {Target, BasicPub, AmqpMsg}} ->
                                    case acquire_channel_until_clock(Target, DeadlineMs, NowMsFun, FreshFun) of
                                        {'error', Reason} -> {'error', Reason};
                                        {'ok', ChannelPid} ->
                                            case NowMsFun() > DeadlineMs of
                                                'true' -> {'error', <<"too_late">>};
                                                'false' ->
                                                    case ValidBeforeSend() of
                                                        'false' -> {'error', <<"stale">>};
                                                        'true' ->
                                                            publish_on_channel(Target, ChannelPid, BasicPub, AmqpMsg)
                                                    end
                                            end
                                    end
                            end
                    end
            end
    end.

-define(CHANNEL_SLICE_MS, 50).

guarded_publish_prepared(Exchange, RK, Payload, Props, TimeoutMs, ValidFun) ->
    case ValidFun() of
        'false' -> {'error', <<"revoked">>};
        'true' ->
            case prepare_and_resolve(Exchange, RK, Payload, Props) of
                {'error', Reason} -> {'error', Reason};
                {'ok', {Target, BasicPub, AmqpMsg}} ->
                    Deadline = monotonic_ms() + erlang:max(0, TimeoutMs),
                    case acquire_channel_until(Target, Deadline, ValidFun) of
                        {'error', Reason} -> {'error', Reason};
                        {'ok', ChannelPid} ->
                            case ValidFun() of
                                'false' -> {'error', <<"revoked">>};
                                'true' ->
                                    publish_on_channel(Target, ChannelPid, BasicPub, AmqpMsg)
                            end
                    end
            end
    end.

prepare_and_resolve(Exchange, RK, Payload, Props) ->
    case code:ensure_loaded('kz_amqp_util') of
        {'error', _} -> {'error', <<"unavailable">>};
        {'module', 'kz_amqp_util'} ->
            try
                {BasicPub0, AmqpMsg0} =
                    kz_amqp_util:prepare_basic_publish(Exchange
                                                      ,RK
                                                      ,Payload
                                                      ,<<"application/json">>
                                                      ,Props
                                                      ),
                {Target, BasicPub, AmqpMsg} = resolve_consumer_route(BasicPub0, AmqpMsg0),
                {'ok', {Target, BasicPub, AmqpMsg}}
            catch
                _E:R -> {'error', reason(R)}
            end
    end.

resolve_consumer_route(BasicPub, AmqpMsg) ->
    case prepared_routing_key(BasicPub) of
        {Index, <<"consumer://", _/binary>> = RK} ->
            Size = byte_size(RK),
            {Start, _} = lists:last(binary:matches(RK, <<"/">>)),
            PidStr = binary_to_list(binary:part(RK, 11, Start - 11)),
            RemoteRK = binary_part_or_empty(RK, Start + 1, Size - Start - 1),
            ConsumerPid = list_to_pid(PidStr),
            BasicPub1 = setelement(Index, BasicPub, RemoteRK),
            AmqpMsg1 = ensure_amqp_zone_header(AmqpMsg),
            {{'consumer', ConsumerPid}, BasicPub1, AmqpMsg1};
        _ ->
            {'self', BasicPub, AmqpMsg}
    end.

prepared_routing_key(BasicPub) when is_tuple(BasicPub),
                                    tuple_size(BasicPub) >= 4,
                                    element(1, BasicPub) =:= 'basic.publish' ->
    {4, element(4, BasicPub)};
prepared_routing_key(BasicPub) when is_tuple(BasicPub),
                                    tuple_size(BasicPub) >= 3,
                                    element(1, BasicPub) =:= 'prepared' ->
    {3, element(3, BasicPub)};
prepared_routing_key(_BasicPub) ->
    'none'.

binary_part_or_empty(_Bin, _Pos, Len) when Len =< 0 -> <<>>;
binary_part_or_empty(Bin, Pos, Len) -> binary:part(Bin, Pos, Len).

ensure_amqp_zone_header(AmqpMsg) ->
    case code:ensure_loaded('kz_amqp_basic') of
        {'module', 'kz_amqp_basic'} ->
            try
                Zone = kz_config:zone('binary'),
                %% #'amqp_msg'{props = Basic, payload = Payload}
                Basic0 = element(2, AmqpMsg),
                Basic1 = kz_amqp_basic:set_header_binary(Basic0, <<"AMQP-Zone">>, Zone),
                setelement(2, AmqpMsg, Basic1)
            catch
                _:_ -> AmqpMsg
            end;
        _ -> AmqpMsg
    end.

find_live_channel('self') ->
    case get('$kz_amqp_consumer_channel') of
        Ch when is_pid(Ch) ->
            case is_process_alive(Ch) of
                'true' -> {'some', Ch};
                'false' ->
                    _ = put('$kz_amqp_consumer_channel', 'undefined'),
                    find_live_assignment('self')
            end;
        _ ->
            find_live_assignment('self')
    end;
find_live_channel({'consumer', ConsumerPid}) ->
    find_live_assignment({'consumer', ConsumerPid}).

find_live_assignment(Target) ->
    case code:ensure_loaded('kz_amqp_assignments') of
        {'error', _} -> 'none';
        {'module', 'kz_amqp_assignments'} ->
            Res = case Target of
                      'self' -> (catch kz_amqp_assignments:find());
                      {'consumer', ConsumerPid} -> (catch kz_amqp_assignments:find(ConsumerPid))
                  end,
            case Res of
                Assignment when is_tuple(Assignment),
                                tuple_size(Assignment) >= 7,
                                element(1, Assignment) =:= 'kz_amqp_assignment',
                                is_pid(element(7, Assignment)) ->
                    Ch = element(7, Assignment),
                    case is_process_alive(Ch) of
                        'true' ->
                            case Target of
                                'self' -> _ = put('$kz_amqp_consumer_channel', Ch);
                                _ -> 'ok'
                            end,
                            {'some', Ch};
                        'false' -> 'none'
                    end;
                _ -> 'none'
            end
    end.

acquire_channel_until(Target, DeadlineMs, ValidFun) ->
    case ValidFun() of
        'false' -> {'error', <<"revoked">>};
        'true' ->
            case find_live_channel(Target) of
                {'some', Ch} -> {'ok', Ch};
                'none' ->
                    Remaining = DeadlineMs - monotonic_ms(),
                    case Remaining =< 0 of
                        'true' -> {'error', <<"no_channel">>};
                        'false' ->
                            Slice = erlang:min(?CHANNEL_SLICE_MS, Remaining),
                            case request_channel_pid(Target, Slice) of
                                {'ok', Ch} -> {'ok', Ch};
                                {'error', <<"timeout">>} ->
                                    acquire_channel_until(Target, DeadlineMs, ValidFun);
                                {'error', Reason} ->
                                    {'error', Reason}
                            end
                    end
            end
    end.

acquire_channel_until_clock(Target, DeadlineMs, NowMsFun, FreshFun) ->
    case NowMsFun() > DeadlineMs of
        'true' -> {'error', <<"too_late">>};
        'false' ->
            case FreshFun() of
                'false' -> {'error', <<"stale">>};
                'true' ->
                    case find_live_channel(Target) of
                        {'some', Ch} -> {'ok', Ch};
                        'none' ->
                            Remaining = DeadlineMs - NowMsFun(),
                            case Remaining =< 0 of
                                'true' -> {'error', <<"too_late">>};
                                'false' ->
                                    Slice = erlang:min(?CHANNEL_SLICE_MS, Remaining),
                                    case request_channel_pid(Target, Slice) of
                                        {'ok', Ch} -> {'ok', Ch};
                                        {'error', <<"timeout">>} ->
                                            acquire_channel_until_clock(Target, DeadlineMs, NowMsFun, FreshFun);
                                        {'error', Reason} ->
                                            {'error', Reason}
                                    end
                            end
                    end
            end
    end.

request_channel_pid(Target, TimeoutMs) ->
    case code:ensure_loaded('kz_amqp_assignments') of
        {'error', _Reason} -> {'error', <<"unavailable">>};
        {'module', 'kz_amqp_assignments'} ->
            try
                Res = case Target of
                          'self' -> kz_amqp_assignments:get_channel(TimeoutMs);
                          {'consumer', ConsumerPid} -> kz_amqp_assignments:get_channel(ConsumerPid, TimeoutMs)
                      end,
                case Res of
                    {'error', 'timeout'} -> {'error', <<"timeout">>};
                    {'error', Reason} -> {'error', reason(Reason)};
                    Assignment when is_tuple(Assignment),
                                    tuple_size(Assignment) >= 7,
                                    element(1, Assignment) =:= 'kz_amqp_assignment',
                                    is_pid(element(7, Assignment)) ->
                        Ch = element(7, Assignment),
                        case is_process_alive(Ch) of
                            'true' ->
                                case Target of
                                    'self' -> _ = put('$kz_amqp_consumer_channel', Ch);
                                    _ -> 'ok'
                                end,
                                {'ok', Ch};
                            'false' ->
                                {'error', <<"channel_down">>}
                        end;
                    Other ->
                        {'error', reason(Other)}
                end
            catch
                _E:R -> {'error', reason(R)}
            end
    end.

prepare_kapi(<<"callcenter">>, Function, 'none', Json) ->
    Modules = ['kz_json', 'kapi_callcenter', 'kz_api'],
    case lists:all(fun(M) -> element(1, code:ensure_loaded(M)) =:= 'module' end, Modules) of
        'false' -> {'error', <<"unavailable">>};
        'true' ->
            try
                JObj = kz_json:from_map(json:decode(Json)),
                case kapi_callcenter:prepare_event(Function, JObj) of
                    {'ok', Spec} -> {'ok', Spec};
                    {'error', {'unknown_event', _}} -> {'error', <<"no_such_publisher">>};
                    {'error', Reason} -> {'error', reason(Reason)}
                end
            catch
                _E:R -> {'error', reason(R)}
            end
    end;
prepare_kapi(<<"callcenter">>, Function, {'some', Target}, Json) ->
    Modules = ['kz_json', 'kapi_callcenter', 'kz_api'],
    case lists:all(fun(M) -> element(1, code:ensure_loaded(M)) =:= 'module' end, Modules) of
        'false' -> {'error', <<"unavailable">>};
        'true' ->
            try
                JObj = kz_json:from_map(json:decode(Json)),
                case kapi_callcenter:prepare_targeted(Target, Function, JObj) of
                    {'ok', Spec} -> {'ok', Spec};
                    {'error', {'unknown_targeted', _}} -> {'error', <<"no_such_publisher">>};
                    {'error', Reason} -> {'error', reason(Reason)}
                end
            catch
                _E:R -> {'error', reason(R)}
            end
    end;
prepare_kapi(<<"resource">>, <<"originate_req">>, 'none', Json) ->
    Modules = ['kz_json', 'kapi_resource', 'kapi_definition', 'kz_api', 'kz_amqp_util'],
    case lists:all(fun(M) -> element(1, code:ensure_loaded(M)) =:= 'module' end, Modules) of
        'false' -> {'error', <<"unavailable">>};
        'true' ->
            try
                JObj = kz_json:from_map(json:decode(Json)),
                Definition = kapi_resource:api_definition(<<"originate_req">>),
                BaseKey = kapi_definition:binding(Definition),
                RK = case kz_json:get_ne_binary_value(<<"Switch-Nodename">>, JObj) of
                         'undefined' -> BaseKey;
                         Switch -> list_to_binary([BaseKey, ".", kz_amqp_util:encode(Switch)])
                     end,
                case kz_api:prepare_api_payload(JObj
                                               ,kapi_definition:values(Definition)
                                               ,kapi_definition:build_fun(Definition)
                                               )
                of
                    {'ok', Payload} -> {'ok', {<<"callmgr">>, RK, Payload, [{'mandatory', 'true'}]}};
                    {'error', Reason} -> {'error', reason(Reason)}
                end
            catch
                _E:R -> {'error', reason(R)}
            end
    end;
prepare_kapi(<<"switch">>, <<"fs_command">>, 'none', Json) ->
    Modules = ['kz_json', 'kapi_switch', 'kapi_definition', 'kz_api', 'kz_amqp_util'],
    case lists:all(fun(M) -> element(1, code:ensure_loaded(M)) =:= 'module' end, Modules) of
        'false' -> {'error', <<"unavailable">>};
        'true' ->
            try
                JObj = kz_json:from_map(json:decode(Json)),
                Definition = kapi_switch:api_definition(<<"fs_command">>),
                Node = kz_json:get_ne_binary_value(<<"FreeSWITCH-Node">>, JObj, <<"*">>),
                BindingFun = kapi_definition:binding(Definition),
                RK = BindingFun(Node),
                case kz_api:prepare_api_payload(JObj
                                               ,kapi_definition:values(Definition)
                                               ,kapi_definition:build_fun(Definition)
                                               )
                of
                    {'ok', Payload} -> {'ok', {<<"switch">>, RK, Payload, []}};
                    {'error', Reason} -> {'error', reason(Reason)}
                end
            catch
                _E:R -> {'error', reason(R)}
            end
    end;
prepare_kapi(<<"callflow">>, <<"resume">>, 'none', Json) ->
    Modules = ['kz_json', 'kapi_callflow', 'kapi_definition', 'kz_api'],
    case lists:all(fun(M) -> element(1, code:ensure_loaded(M)) =:= 'module' end, Modules) of
        'false' -> {'error', <<"unavailable">>};
        'true' ->
            try
                JObj = kz_json:from_map(json:decode(Json)),
                Definition = kapi_callflow:api_definition(<<"resume">>),
                RK = kapi_definition:binding(Definition),
                case kz_api:prepare_api_payload(JObj
                                               ,kapi_definition:values(Definition)
                                               ,[{'formatter', kapi_definition:build_fun(Definition)}
                                                ,{'remove_recursive', 'false'}
                                                ]
                                               )
                of
                    {'ok', Payload} -> {'ok', {<<"kapps">>, RK, Payload, []}};
                    {'error', Reason} -> {'error', reason(Reason)}
                end
            catch
                _E:R -> {'error', reason(R)}
            end
    end;
prepare_kapi(Module, Function, _TargetOpt, _Json) ->
    Mod = try binary_to_existing_atom(<<"kapi_", Module/binary>>, 'utf8')
          catch 'error':'badarg' -> 'undefined'
          end,
    case Mod =/= 'undefined' andalso element(1, code:ensure_loaded(Mod)) =:= 'module' of
        'false' -> {'error', <<"unavailable">>};
        'true' -> {'error', <<"unsupported_kapi:", Module/binary, ":", Function/binary>>}
    end.

-spec publish_on_channel('self' | {'consumer', pid()}, pid(), any(), any()) ->
          {'ok', 'nil'} | {'error', binary()}.
publish_on_channel(Target, ChannelPid, BasicPub, AmqpMsg) ->
    case is_process_alive(ChannelPid) of
        'false' ->
            clear_cached_channel(Target),
            {'error', <<"channel_down">>};
        'true' ->
            case kz_amqp_channel:publish_on(ChannelPid, BasicPub, AmqpMsg) of
                'ok' -> {'ok', 'nil'};
                'blocked' -> {'error', <<"channel_blocked">>};
                'closing' ->
                    clear_cached_channel(Target),
                    {'error', <<"channel_closing">>};
                {'error', Reason} ->
                    clear_cached_channel(Target),
                    {'error', reason(Reason)}
            end
    end.

clear_cached_channel('self') ->
    _ = put('$kz_amqp_consumer_channel', 'undefined'),
    'ok';
clear_cached_channel(_) ->
    'ok'.

-spec run_guarded(fun(() -> any())) -> {'ok', 'nil'} | {'error', binary()}.
run_guarded(Fun) ->
    try Fun() of
        {'error', Reason} when is_binary(Reason) -> {'error', Reason};
        _ -> {'ok', 'nil'}
    catch
        'throw':{'callcenter_publish_error', Reason} ->
            {'error', Reason};
        Class:Reason ->
            {'error', iolist_to_binary(io_lib:format("~s: ~0P", [Class, Reason, 30]))}
    end.

%%------------------------------------------------------------------------------
%% @doc The flows the callflow running a call would go on into on each of
%% `Keys', as its executor says (`cf_exe:next/2': the branch's own child, or
%% the default child when it has none), as a map. A key with neither is left
%% out, and so is everything where there is no executor to ask.
%% @end
%%------------------------------------------------------------------------------
-spec callflow_branches(any(), [binary()]) -> map().
callflow_branches(Call, Keys) ->
    lists:foldl(fun(Key, Acc) ->
                        try cf_exe:next(Key, Call) of
                            'undefined' -> Acc;
                            Flow -> Acc#{Key => kz_json:to_map(Flow)}
                        catch
                            _E:_R -> Acc
                        end
                end
               ,#{}
               ,Keys
               ).

%%%=============================================================================
%%% Internal functions
%%%=============================================================================

%% @doc Make sure the calling process has an AMQP channel, without waiting for
%% one for ever. The assignment is released when the process ends.
-spec channel(pos_integer()) -> boolean().
channel(Timeout) ->
    case code:ensure_loaded('kz_amqp_assignments') of
        {'error', _Reason} -> 'false';
        {'module', 'kz_amqp_assignments'} -> assigned(Timeout)
    end.

-spec assigned(pos_integer()) -> boolean().
assigned(Timeout) ->
    try kz_amqp_assignments:get_channel(Timeout) of
        {'error', _Reason} -> 'false';
        _Assignment -> 'true'
    catch
        _E:_R -> 'false'
    end.

-spec reason(any()) -> binary().
reason(Reason) when is_binary(Reason) -> Reason;
reason(Reason) when is_atom(Reason) -> atom_to_binary(Reason, 'utf8');
reason(Reason) -> iolist_to_binary(io_lib:format("~p", [Reason])).

%%------------------------------------------------------------------------------
%% @doc The stall watch's notes: an `atomics' array of two, the last note and
%% the last stall, in the VM's monotonic milliseconds, found through a
%% persistent term put once in the node's life. A watch started again keeps
%% the array, and with it the last stall.
%%
%% A stall is written before the note that saw it, and read after: whoever
%% reads the new note reads the stall with it.
%% @end
%%------------------------------------------------------------------------------
-define(STALL_WATCH, {'callcenter', 'stall_watch'}).

-spec stall_note(integer(), boolean()) -> 'nil'.
stall_note(Now, Stalled) ->
    Ref = stall_array(Now),
    case Stalled of
        'true' -> atomics:put(Ref, 2, Now);
        'false' -> 'ok'
    end,
    atomics:put(Ref, 1, Now),
    'nil'.

stall_array(Now) ->
    case persistent_term:get(?STALL_WATCH, 'undefined') of
        'undefined' ->
            Ref = atomics:new(2, [{'signed', 'true'}]),
            %% No stall yet: anything started from now on is fresh.
            atomics:put(Ref, 2, Now - 1),
            persistent_term:put(?STALL_WATCH, Ref),
            Ref;
        Ref -> Ref
    end.

%%------------------------------------------------------------------------------
%% @doc The watch's last note and last stall, while the watch runs: an array
%% whose watch has ended says nothing, or every shard would be fenced for good.
%% @end
%%------------------------------------------------------------------------------
-spec stall_watch() -> {'ok', {integer(), integer()}} | {'error', 'nil'}.
stall_watch() ->
    case whereis('callcenter_stall') of
        'undefined' -> {'error', 'nil'};
        _Watch ->
            case persistent_term:get(?STALL_WATCH, 'undefined') of
                'undefined' -> {'error', 'nil'};
                Ref ->
                    Last = atomics:get(Ref, 1),
                    Stalled = atomics:get(Ref, 2),
                    {'ok', {Last, Stalled}}
            end
    end.

%%------------------------------------------------------------------------------
%% @doc Run this process ahead of the node's others: the stall watch, which
%% has to be among the first to run when the node moves again.
%% @end
%%------------------------------------------------------------------------------
-spec high_priority() -> 'nil'.
high_priority() ->
    _ = process_flag('priority', 'high'),
    'nil'.

%%------------------------------------------------------------------------------
%% @doc Whether a process ended because its supervisor shut it down.
%% @end
%%------------------------------------------------------------------------------
-spec is_shutdown(any()) -> boolean().
is_shutdown('shutdown') -> 'true';
is_shutdown({'shutdown', _}) -> 'true';
is_shutdown(_) -> 'false'.

%%------------------------------------------------------------------------------
%% @doc Wait-free confirmed-consuming state and consumer lifetime generations
%% per shard (unbounded shard count).
%%
%% Stored in a `read_concurrency' ETS table owned by a permanent process as
%% `{Shard, Gen, TreePid, ActorPid, ListenerPid | none, HandingOver, Since}'.
%% Every confirmation mints a fresh positive monotonic `Gen'. Revocations match
%% on exact `{Shard, Gen}' (or tree/listener pid) so stale cleanups can never
%% invalidate a newer generation, and process death of the tree, shard actor,
%% or listener invalidates the generation automatically.
%% @end
%%------------------------------------------------------------------------------
-define(SHARD_CONSUMING_TABLE, 'callcenter_shard_consuming').
-define(SHARD_CONSUMING_OWNER, 'callcenter_shard_consuming_owner').

-spec ownership_confirm(non_neg_integer(), pid(), pid(), {'some', pid()} | 'none', integer()) ->
          {'some', pos_integer()} | 'none'.
ownership_confirm(Shard, TreePid, ActorPid, ListenerOpt, Since)
  when is_integer(Shard), Shard >= 0, is_pid(TreePid), is_pid(ActorPid), is_integer(Since) ->
    ListenerPid = case ListenerOpt of
                      {'some', LPid} when is_pid(LPid) -> LPid;
                      _ -> 'none'
                  end,
    ListenerAlive = ListenerPid =:= 'none' orelse is_process_alive(ListenerPid),
    case is_process_alive(TreePid)
        andalso is_process_alive(ActorPid)
        andalso ListenerAlive
        andalso current_tree_matches(Shard, TreePid)
    of
        'true' ->
            Tab = ensure_shard_consuming_table(),
            Gen = erlang:unique_integer(['monotonic', 'positive']),
            ets:insert(Tab, {Shard, Gen, TreePid, ActorPid, ListenerPid, 'false', Since}),
            {'some', Gen};
        'false' ->
            'none'
    end;
ownership_confirm(_Shard, _TreePid, _ActorPid, _ListenerOpt, _Since) ->
    'none'.

-spec ownership_begin_handover(non_neg_integer(), pos_integer()) -> 'nil'.
ownership_begin_handover(Shard, Gen)
  when is_integer(Shard), Shard >= 0, is_integer(Gen), Gen > 0 ->
    case ets:whereis(?SHARD_CONSUMING_TABLE) of
        'undefined' -> 'nil';
        Tab ->
            MatchSpec = [{{Shard, Gen, '$1', '$2', '$3', '_', '$4'},
                          [],
                          [{{Shard, Gen, '$1', '$2', '$3', 'true', '$4'}}]}],
            _ = ets:select_replace(Tab, MatchSpec),
            'nil'
    end;
ownership_begin_handover(_Shard, _Gen) ->
    'nil'.

-spec ownership_revoke_generation(non_neg_integer(), pos_integer()) -> 'nil'.
ownership_revoke_generation(Shard, Gen)
  when is_integer(Shard), Shard >= 0, is_integer(Gen), Gen > 0 ->
    case ets:whereis(?SHARD_CONSUMING_TABLE) of
        'undefined' -> 'nil';
        Tab ->
            _ = ets:match_delete(Tab, {Shard, Gen, '_', '_', '_', '_', '_'}),
            'nil'
    end;
ownership_revoke_generation(_Shard, _Gen) ->
    'nil'.

-spec ownership_revoke_tree(non_neg_integer(), pid()) -> 'nil'.
ownership_revoke_tree(Shard, TreePid)
  when is_integer(Shard), Shard >= 0, is_pid(TreePid) ->
    case ets:whereis(?SHARD_CONSUMING_TABLE) of
        'undefined' -> 'nil';
        Tab ->
            _ = ets:match_delete(Tab, {Shard, '_', TreePid, '_', '_', '_', '_'}),
            'nil'
    end;
ownership_revoke_tree(_Shard, _TreePid) ->
    'nil'.

-spec ownership_revoke_listener(non_neg_integer(), pid()) -> 'nil'.
ownership_revoke_listener(Shard, ListenerPid)
  when is_integer(Shard), Shard >= 0, is_pid(ListenerPid) ->
    case ets:whereis(?SHARD_CONSUMING_TABLE) of
        'undefined' -> 'nil';
        Tab ->
            _ = ets:match_delete(Tab, {Shard, '_', '_', '_', ListenerPid, '_', '_'}),
            'nil'
    end;
ownership_revoke_listener(_Shard, _ListenerPid) ->
    'nil'.

-spec ownership_generation_valid(non_neg_integer(), pos_integer()) -> boolean().
ownership_generation_valid(Shard, Gen)
  when is_integer(Shard), Shard >= 0, is_integer(Gen), Gen > 0 ->
    case ets:whereis(?SHARD_CONSUMING_TABLE) of
        'undefined' -> 'false';
        Tab ->
            case ets:lookup(Tab, Shard) of
                [{Shard, Gen, TreePid, ActorPid, ListenerPid, _HandingOver, _Since}] ->
                    entry_alive(Shard, TreePid, ActorPid, ListenerPid);
                _ -> 'false'
            end
    end;
ownership_generation_valid(_Shard, _Gen) ->
    'false'.

-spec ownership_current(non_neg_integer()) -> {'some', {pos_integer(), integer()}} | 'none'.
ownership_current(Shard) when is_integer(Shard), Shard >= 0 ->
    case ets:whereis(?SHARD_CONSUMING_TABLE) of
        'undefined' -> 'none';
        Tab ->
            case ets:lookup(Tab, Shard) of
                [{Shard, Gen, TreePid, ActorPid, ListenerPid, 'false', Since}] ->
                    case entry_alive(Shard, TreePid, ActorPid, ListenerPid) of
                        'true' -> {'some', {Gen, Since}};
                        'false' -> 'none'
                    end;
                _ -> 'none'
            end
    end;
ownership_current(_Shard) ->
    'none'.

-spec shard_confirm_consuming(non_neg_integer(), pid(), {'some', pid()} | 'none') -> 'nil'.
shard_confirm_consuming(Shard, TreePid, ListenerOpt) ->
    _ = ownership_confirm(Shard, TreePid, self(), ListenerOpt, monotonic_ms()),
    'nil'.

-spec shard_revoke_consuming(non_neg_integer(), pid()) -> 'nil'.
shard_revoke_consuming(Shard, TreePid) ->
    ownership_revoke_tree(Shard, TreePid).

-spec shard_revoke_listener(non_neg_integer(), pid()) -> 'nil'.
shard_revoke_listener(Shard, ListenerPid) ->
    ownership_revoke_listener(Shard, ListenerPid).

-spec shard_is_consuming(non_neg_integer()) -> boolean().
shard_is_consuming(Shard) when is_integer(Shard), Shard >= 0 ->
    case ets:whereis(?SHARD_CONSUMING_TABLE) of
        'undefined' -> 'false';
        Tab ->
            case ets:lookup(Tab, Shard) of
                [{Shard, _Gen, TreePid, ActorPid, ListenerPid, 'false', _Since}] ->
                    entry_alive(Shard, TreePid, ActorPid, ListenerPid);
                _ -> 'false'
            end
    end;
shard_is_consuming(_Shard) ->
    'false'.

-spec entry_alive(non_neg_integer(), pid(), pid(), pid() | 'none') -> boolean().
entry_alive(Shard, TreePid, ActorPid, ListenerPid) ->
    ListenerAlive = ListenerPid =:= 'none' orelse is_process_alive(ListenerPid),
    is_process_alive(TreePid)
        andalso is_process_alive(ActorPid)
        andalso ListenerAlive
        andalso current_tree_matches(Shard, TreePid).

-spec current_tree_matches(non_neg_integer(), pid()) -> boolean().
current_tree_matches(Shard, TreePid) ->
    TreeAtom = list_to_atom("callcenter_shard_tree_" ++ integer_to_list(Shard)),
    case whereis(TreeAtom) of
        'undefined' ->
            %% Tests that start `shard` actor directly without a registered
            %% supervisor tree still verify `TreePid` liveness above.
            'true';
        RegPid ->
            RegPid =:= TreePid
    end.

ensure_shard_consuming_table() ->
    case ets:whereis(?SHARD_CONSUMING_TABLE) of
        'undefined' ->
            Parent = self(),
            Ref = make_ref(),
            _ = spawn(fun() ->
                              case catch register(?SHARD_CONSUMING_OWNER, self()) of
                                  'true' ->
                                      Tab = ets:new(?SHARD_CONSUMING_TABLE
                                                   ,['named_table', 'public', 'set', {'read_concurrency', 'true'}]
                                                   ),
                                      Parent ! {Ref, Tab},
                                      receive after 'infinity' -> 'ok' end;
                                  _ ->
                                      Parent ! {Ref, wait_shard_consuming_table(50)}
                              end
                      end),
            receive
                {Ref, Tab} -> Tab
            after 2000 ->
                ets:whereis(?SHARD_CONSUMING_TABLE)
            end;
        Tab -> Tab
    end.

wait_shard_consuming_table(0) ->
    ets:whereis(?SHARD_CONSUMING_TABLE);
wait_shard_consuming_table(N) ->
    case ets:whereis(?SHARD_CONSUMING_TABLE) of
        'undefined' ->
            timer:sleep(5),
            wait_shard_consuming_table(N - 1);
        Tab -> Tab
    end.

%%------------------------------------------------------------------------------
%% @doc Unique login session identifier for same-second login counter resets.
%% @end
%%------------------------------------------------------------------------------
-spec new_login_id(integer()) -> binary().
new_login_id(Timestamp) ->
    NodeBin = atom_to_binary(node(), 'utf8'),
    TsBin = integer_to_binary(Timestamp),
    SeqBin = integer_to_binary(erlang:unique_integer(['monotonic', 'positive'])),
    <<NodeBin/binary, ":", TsBin/binary, ":", SeqBin/binary>>.

%%------------------------------------------------------------------------------
%% @doc The tracker serializes sequence and barrier changes. The tables live
%% independently so a restart cannot erase a reservation. Loss records can
%% also be added directly while the tracker is unavailable. The tracker uses
%%   - per-incarnation `TrackerId',
%%   - bounded out-of-order completions and persistent loss records so later
%%     successes cannot mask a timed-out or missing failure,
%%   - per-barrier `{BarrierRef, BoundarySeq}' identities,
%%   - exact loss receipts with bounded, conservative overflow per lease,
%%   - explicit call/token retirement and revoked-lease cleanup, and
%%   - bounded call timeouts (250 ms, well below the 3,000 ms quiesce budget)
%%     with no late admission of timed-out work or waiters.
%%
%% Each call entry in `?PUB_TRACK_TABLE' has shape:
%%   `{Key, OwnerPid, SubSeq, ContigCompSeq, OutOfOrder, Barriers, TimestampMs}'
%%   where `Barriers = [{BarrierRef, BoundarySeq}, ...]'.
%% @end
%%------------------------------------------------------------------------------
-define(PUB_TRACK_TABLE, 'callcenter_publisher_track').
-define(PUB_TRACK_OWNER, 'callcenter_publisher_track_owner').
-define(PUB_TRACK_MAX_ENTRIES, 16384).
-define(PUB_LOSSES, callcenter_publisher_losses).
-define(PUB_STATE_OWNER, callcenter_publisher_state_owner).
-define(MAX_COMPLETION_GAPS, 64).
-define(PUB_TRACK_CALL_TIMEOUT_MS, 250).
-define(METRIC_COUNTER_PUB_TRACK_OVERFLOW, 65).

-type call_key() :: binary() | {shared_call, binary()} | {actor_call, binary(), pid()}.

%% Keep the public Erlang API and standalone pools on the same binary key.
track_key(Pool, {shared_call, Id}, Token) -> {Pool, Id, Token};
track_key(Pool, Call, Token) -> {Pool, Call, Token}.

-spec pub_track_send(binary(), call_key(), binary(), pid()) ->
          {'ok', {reference(), pos_integer()}} | {'error', binary()}.
pub_track_send(PoolPrefix, CallId, TokenKey, WorkerPid) ->
    Key = track_key(PoolPrefix, CallId, TokenKey),
    track_update(Key, {'send', Key, WorkerPid}).

-spec pub_track_missing(binary(), call_key(), binary()) -> 'nil'.
pub_track_missing(PoolPrefix, CallId, TokenKey) ->
    %% There may be no worker at all and the tracker may be stalled.
    remember_pub_loss(track_key(PoolPrefix, CallId, TokenKey), <<"prior_work_lost">>).

-spec pub_track_complete(binary(), call_key(), binary(), pid(), pos_integer()) ->
          {'ok', 'nil'} | {'error', binary()}.
pub_track_complete(PoolPrefix, CallId, TokenKey, WorkerPid, Seq) ->
    Key = track_key(PoolPrefix, CallId, TokenKey),
    track_update(Key, {'complete', Key, WorkerPid, Seq}).

-spec pub_track_failed(binary(), call_key(), binary(), pid(), pos_integer()) ->
          {'ok', 'nil'} | {'error', binary()}.
pub_track_failed(PoolPrefix, CallId, TokenKey, WorkerPid, Seq) ->
    Key = track_key(PoolPrefix, CallId, TokenKey),
    remember_pub_loss(Key, <<"prior_work_dropped">>),
    track_update(Key, {'complete', Key, WorkerPid, Seq}).

track_update(Key, Req) ->
    case pub_track_call(Req, ?PUB_TRACK_CALL_TIMEOUT_MS) of
        {error, Reason} = Error ->
            remember_pub_loss(Key, Reason),
            Error;
        Ok -> Ok
    end.

%% A cancellation belongs to the call lifetime. It must survive both tracker
%% and worker replacement. Store it directly, before notifying the caller,
%% without waiting on either mailbox. Keep one copy of each failure.
remember_pub_loss({Pool, _, Token} = Key, Reason) ->
    Tab = ensure_pub_state(),
    Scope = {Pool, Token},
    case is_revoked_lease_token(Token) of
        true -> ok;
        false ->
            case ets:lookup(Tab, Scope) of
                [{_, Bits}] -> mark_loss(Bits, Key);
                [] ->
                    case ets:insert_new(Tab, {Key, Reason}) andalso
                         ets:info(Tab, size) > ?PUB_TRACK_MAX_ENTRIES of
                        true -> spill_loss(Tab, Scope, Key);
                        false -> ok
                    end
            end,
            %% Revocation can race a final callback.
            case is_revoked_lease_token(Token) of
                true -> ets:delete(Tab, Key), ets:delete(Tab, Scope);
                false -> ok
            end
    end,
    nil.

%% Only excess failures spill. A 32 KiB Bloom filter per overflowing
%% generation bounds memory while avoiding a blanket veto on healthy calls.
%% Bits are monotone until token retirement. Collisions can cancel a healthy
%% barrier, never certify a lost command. Mark before deleting the exact row.
spill_loss(Tab, {Pool, _} = Scope, Key) ->
    Filter = atomics:new(4096, [{signed, false}]),
    case ets:insert_new(Tab, {Scope, Filter}) of
        true ->
            ets:update_counter(?PUB_TRACK_TABLE, {overflow_count, Pool}, {2, 1},
                               {{overflow_count, Pool}, 0}),
            callcenter_metrics_ffi:inc(?METRIC_COUNTER_PUB_TRACK_OVERFLOW, 1);
        false -> ok
    end,
    case ets:lookup(Tab, Scope) of
        [{_, Bits}] -> mark_loss(Bits, Key), ets:delete(Tab, Key);
        [] -> ok
    end.

loss_bits(Key) ->
    [begin
         H = erlang:phash2({Salt, Key}, 4096 * 64),
         {1 + (H bsr 6), 1 bsl (H band 63)}
     end || Salt <- [1, 2, 3]].

mark_loss(Bits, Key) ->
    lists:foreach(fun({I, Mask}) -> set_loss_bit(Bits, I, Mask) end, loss_bits(Key)).

set_loss_bit(Bits, I, Mask) ->
    Old = atomics:get(Bits, I),
    case atomics:compare_exchange(Bits, I, Old, Old bor Mask) of
        ok -> ok;
        _ -> set_loss_bit(Bits, I, Mask)
    end.

pub_loss({Pool, _, Token} = Key) ->
    case ets:whereis(?PUB_LOSSES) of
        undefined -> none;
        Tab ->
            Exact = ets:lookup(Tab, Key),
            case {Exact, ets:lookup(Tab, {Pool, Token})} of
                {[], []} -> none;
                {[{_, Reason}], []} -> {error, Reason};
                {_, [{_, Bits}]} ->
                    case Exact =/= [] orelse lists:all(fun({I, Mask}) ->
                             (atomics:get(Bits, I) band Mask) =/= 0
                         end, loss_bits(Key)) of
                        true -> {error, <<"prior_work_lost">>};
                        false -> none
                    end
            end
    end.

ensure_pub_state() ->
    case ets:whereis(?PUB_LOSSES) of
        undefined ->
            ensure_table_owner(?PUB_STATE_OWNER, [{?PUB_TRACK_TABLE, set}, {?PUB_LOSSES, set}]),
            ?PUB_LOSSES;
        Tab -> Tab
    end.

%% Sample the live tables only when reading telemetry. A reserved command
%% remains pending until its completion arrives. A gap starts when the first
%% later completion arrives out of order and ends when the tail drains.
-spec pub_track_stats() -> {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()}.
pub_track_stats() ->
    case ets:whereis(?PUB_TRACK_TABLE) of
        undefined -> {0, 0, 0, 0};
        Tab ->
            Now = monotonic_ms(),
            {Rows, Pending, Oldest} = ets:foldl(
                fun({_, _, Sub, Comp, Out, _, Ts}, {N, P, Age}) ->
                        GapAge = case Out of [] -> 0; _ -> Now - Ts end,
                        {N + 1, P + max(0, Sub - Comp - length(Out)), max(Age, GapAge)};
                   (_, Acc) -> Acc
                end, {0, 0, 0}, Tab),
            Losses = case ets:info(?PUB_LOSSES, size) of
                         undefined -> 0;
                         Size -> Size
                     end,
            {Rows + Losses, Losses, Pending, Oldest}
    end.

%% Keep only outstanding work or armed waiters. Loss receipts live in
%% their own table so even repeated barriers remain fail-closed.
save_track(Tab, {Key, _, Sub, Comp, [], [], _}) when Comp >= Sub -> ets:delete(Tab, Key);
save_track(Tab, Row) -> ets:insert(Tab, Row).

-spec pub_track_barrier(binary(), call_key(), binary(), pid()) ->
          {'ok', {reference(), reference(), non_neg_integer()}} | {'error', binary()}.
pub_track_barrier(PoolPrefix, CallId, TokenKey, CurrentPid) ->
    pub_track_call({'barrier', track_key(PoolPrefix, CallId, TokenKey), CurrentPid}, ?PUB_TRACK_CALL_TIMEOUT_MS).

-spec pub_track_barrier_done(binary(), call_key(), binary(), pid(), reference(), {reference(), non_neg_integer()}) ->
          {'ok', 'nil'} | {'error', binary()}.
pub_track_barrier_done(PoolPrefix, CallId, TokenKey, WorkerPid, TrackerId, BarrierRefAndSeq) ->
    Key = track_key(PoolPrefix, CallId, TokenKey),
    pub_track_call({barrier_done, Key, WorkerPid, TrackerId, BarrierRefAndSeq},
                   ?PUB_TRACK_CALL_TIMEOUT_MS).

-spec pub_track_barrier_aborted(binary(), call_key(), binary(), pid(), reference(), {reference(), non_neg_integer()}) -> 'nil'.
pub_track_barrier_aborted(PoolPrefix, CallId, TokenKey, WorkerPid, TrackerId, BarrierRefAndSeq) ->
    _ = pub_track_call({'barrier_aborted', track_key(PoolPrefix, CallId, TokenKey), WorkerPid, TrackerId, BarrierRefAndSeq}, ?PUB_TRACK_CALL_TIMEOUT_MS),
    'nil'.

-spec pub_track_retire_token(binary(), binary()) -> 'nil'.
pub_track_retire_token(PoolPrefix, TokenKey) ->
    _ = pub_track_call({'retire_token', PoolPrefix, TokenKey}, ?PUB_TRACK_CALL_TIMEOUT_MS),
    'nil'.

-spec pub_track_retire_call(binary(), call_key(), binary()) -> 'nil'.
pub_track_retire_call(PoolPrefix, CallId, TokenKey) ->
    Key = track_key(PoolPrefix, CallId, TokenKey),
    %% Normal completed calls have no state and need no tracker round trip.
    case pub_loss(Key) =/= none orelse tracked(Key) of
        true -> _ = pub_track_call({'retire_call', Key}, ?PUB_TRACK_CALL_TIMEOUT_MS);
        false -> ok
    end,
    nil.

tracked(Key) ->
    try ets:member(?PUB_TRACK_TABLE, Key)
    catch error:badarg -> false
    end.

-spec pub_track_size(binary()) -> non_neg_integer().
pub_track_size(PoolPrefix) ->
    case ets:whereis(?PUB_TRACK_TABLE) of
        'undefined' -> 0;
        Tab ->
            MatchSpec = [{{{PoolPrefix, '_', '_'}, '_', '_', '_', '_', '_', '_'}, [], ['true']}],
            try ets:select_count(Tab, MatchSpec) catch error:badarg -> 0 end
    end.

-spec pub_track_overflows(binary()) -> non_neg_integer().
pub_track_overflows(PoolPrefix) ->
    case ets:whereis(?PUB_TRACK_TABLE) of
        'undefined' -> 0;
        Tab ->
            case ets:lookup(Tab, {'overflow_count', PoolPrefix}) of
                [{{'overflow_count', PoolPrefix}, N}] when is_integer(N), N > 0 -> N;
                _ -> 0
            end
    end.

pub_track_call(Req, TimeoutMs) ->
    case ensure_pub_track_owner(TimeoutMs) of
        'undefined' ->
            {'error', <<"pub_track_timeout">>};
        Owner ->
            Ref = make_ref(),
            DeadlineMs = monotonic_ms() + TimeoutMs,
            Owner ! {'pub_track', self(), Ref, DeadlineMs, Req},
            receive
                {Ref, Reply} -> Reply
            after TimeoutMs ->
                {'error', <<"pub_track_timeout">>}
            end
    end.

ensure_pub_track_owner(TimeoutMs) ->
    case whereis(?PUB_TRACK_OWNER) of
        'undefined' ->
            Parent = self(),
            Ref = make_ref(),
            _ = spawn(fun() ->
                              case catch register(?PUB_TRACK_OWNER, self()) of
                                  'true' ->
                                      _ = ensure_pub_state(),
                                      Tab = ?PUB_TRACK_TABLE,
                                      TrackerId = make_ref(),
                                      disarm_old_barriers(Tab),
                                      Parent ! {Ref, self()},
                                      pub_track_loop(Tab, TrackerId);
                                  _ ->
                                      Parent ! {Ref, wait_pub_track_owner(20)}
                              end
                      end),
            receive
                {Ref, Pid} -> Pid
            after TimeoutMs ->
                whereis(?PUB_TRACK_OWNER)
            end;
        Pid -> Pid
    end.

%% The old incarnation's waiters will cancel on TrackerId mismatch. Keep
%% reservations and sequence numbers so late completions still match their
%% original submissions, even if the worker is replaced during the restart.
disarm_old_barriers(Tab) ->
    ets:foldl(
        fun({Key, Pid, Sub, Comp, Out, [_|_], Ts}, ok) ->
                save_track(Tab, {Key, Pid, Sub, Comp, Out, [], Ts}),
                ok;
           (_, ok) -> ok
        end, ok, Tab).

wait_pub_track_owner(0) ->
    whereis(?PUB_TRACK_OWNER);
wait_pub_track_owner(N) ->
    case whereis(?PUB_TRACK_OWNER) of
        'undefined' ->
            timer:sleep(5),
            wait_pub_track_owner(N - 1);
        Pid -> Pid
    end.

pub_track_loop(Tab, TrackerId) ->
    receive
        {'pub_track', From, Ref, DeadlineMs, Req} ->
            case monotonic_ms() > DeadlineMs of
                'true' ->
                    %% Never admit late work. A terminal update still closes
                    %% its reserved sequence or disarms its waiter. Otherwise
                    %% a lost acknowledgement leaves an unfillable gap.
                    case Req of
                        {send, _, _} -> ok;
                        {barrier, _, _} -> ok;
                        _ -> handle_pub_track(Tab, TrackerId, Req)
                    end,
                    pub_track_loop(Tab, TrackerId);
                'false' ->
                    Reply = handle_pub_track(Tab, TrackerId, Req),
                    From ! {Ref, Reply},
                    pub_track_loop(Tab, TrackerId)
            end;
        _ ->
            pub_track_loop(Tab, TrackerId)
    end.

advance_contig(_Key, Comp, Seq, Out) when Seq =< Comp ->
    {Comp, Out};
advance_contig(_Key, Comp, Seq, Out) when Seq =:= Comp + 1 ->
    drain_contig(Seq, Out);
advance_contig(Key, Comp, Seq, Out) ->
    %% A publisher may disappear between reservation and enqueue. Bound
    %% genuinely reordered completions and veto success before compacting.
    case length(Out) >= ?MAX_COMPLETION_GAPS orelse pub_loss(Key) =/= none of
        true ->
            remember_pub_loss(Key, <<"missing_submission">>),
            {max(Seq, lists:max([Comp | Out])), []};
        false -> {Comp, ordsets:add_element(Seq, Out)}
    end.

drain_contig(Comp, [Next | Rest]) when Next =:= Comp + 1 ->
    drain_contig(Next, Rest);
drain_contig(Comp, Out) ->
    {Comp, Out}.

is_revoked_lease_token(<<"L:", Rest/binary>>) ->
    case binary:split(Rest, <<":">>) of
        [ShardBin, GenBin] ->
            try
                Shard = binary_to_integer(ShardBin),
                Gen = binary_to_integer(GenBin),
                not ownership_generation_valid(Shard, Gen)
            catch
                _:_ -> 'false'
            end;
        _ -> 'false'
    end;
is_revoked_lease_token(<<"R">>) ->
    'true';
is_revoked_lease_token(_) ->
    'false'.

handle_pub_track(Tab, TrackerId, {send, Key, Pid}) ->
    {Sub, Comp, Out, Waiters, Ts} = case ets:lookup(Tab, Key) of
        [] -> {0, 0, [], [], 0};
        [{Key, Pid, S, C, O, W, T}] -> {S, C, O, W, T};
        [{Key, _, S, C, O, W, _}] ->
            note_replacement(Key, S, C, O),
            {S, S, [], W, 0}
    end,
    ets:insert(Tab, {Key, Pid, Sub + 1, Comp, Out, Waiters, Ts}),
    {ok, {TrackerId, Sub + 1}};

handle_pub_track(Tab, _, {complete, Key, Pid, Seq}) ->
    case ets:lookup(Tab, Key) of
        [{Key, Pid, Sub, Comp, Out, Waiters, Ts}] ->
            {Next, Gaps} = advance_contig(Key, Comp, Seq, Out),
            Since = case Out =:= [] andalso Gaps =/= [] of
                true -> monotonic_ms();
                false -> Ts
            end,
            save_track(Tab, {Key, Pid, Sub, Next, Gaps, Waiters, Since});
        _ -> ok
    end,
    {ok, nil};

handle_pub_track(Tab, TrackerId, {barrier, Key, Pid}) ->
    Ref = make_ref(),
    case ets:lookup(Tab, Key) of
        [] -> {ok, {TrackerId, Ref, 0}};
        [{Key, Pid, Sub, Comp, Out, Waiters, Ts}] ->
            ets:insert(Tab, {Key, Pid, Sub, Comp, Out, [{Ref, Sub}|Waiters], Ts}),
            {ok, {TrackerId, Ref, Sub}};
        [{Key, _, Sub, Comp, Out, Waiters, _}] ->
            Loss = note_replacement(Key, Sub, Comp, Out),
            case Waiters of [] -> ets:delete(Tab, Key); _ -> ok end,
            case Loss of
                true -> {error, <<"publisher_replaced">>};
                false -> {ok, {TrackerId, Ref, 0}}
            end
    end;

handle_pub_track(Tab, TrackerId, {Action, Key, Pid, Expected, {Ref, Boundary}})
  when Action =:= barrier_done; Action =:= barrier_aborted ->
    case TrackerId =:= Expected of
        false -> {error, <<"tracker_restarted">>};
        true when Boundary =:= 0 -> barrier_result(Key);
        true ->
            case ets:lookup(Tab, Key) of
                [] -> {error, <<"prior_work_lost">>};
                [{Key, Owner, Sub, Comp, Out, Waiters, Ts}] ->
                    Rest = lists:keydelete(Ref, 1, Waiters),
                    save_track(Tab, {Key, Owner, Sub, Comp, Out, Rest, Ts}),
                    if
                        Action =:= barrier_aborted -> nil;
                        Owner =/= Pid -> {error, <<"publisher_replaced">>};
                        Comp < Boundary -> {error, <<"missing_submission">>};
                        true -> barrier_result(Key)
                    end
            end
    end;

handle_pub_track(Tab, _, {retire_token, Pool, Token}) ->
    ets:match_delete(Tab, {{Pool, '_', Token}, '_', '_', '_', '_', [], '_'}),
    ets:match_delete(?PUB_LOSSES, {{Pool, '_', Token}, '_'}),
    ets:delete(?PUB_LOSSES, {Pool, Token}),
    nil;

handle_pub_track(Tab, _, {retire_call, Key}) ->
    case ets:member(Tab, Key) of
        true -> ok;
        false -> ets:delete(?PUB_LOSSES, Key)
    end,
    nil.

note_replacement(Key, Sub, Comp, Out) ->
    case Comp < Sub orelse Out =/= [] of
        true -> remember_pub_loss(Key, <<"publisher_replaced">>), true;
        false -> false
    end.

barrier_result(Key) ->
    case pub_loss(Key) of
        none -> {ok, nil};
        Error -> Error
    end.

%%------------------------------------------------------------------------------
%% @doc Node-local ETS write-ahead backlog and monotonic incarnation tracker for
%% `callcenter/records' (Finding E). Owned by an independent process so held
%% writes survive a `callcenter_records' crash/kill and are reloaded and
%% flushed by the replacement writer incarnation.
%% @end
%%------------------------------------------------------------------------------
-define(RECORDS_WAL_TABLE, 'callcenter_records_wal').
-define(RECORDS_WAL_OPS_TABLE, 'callcenter_records_wal_ops').
-define(RECORDS_WAL_OWNER, 'callcenter_records_wal_owner').
-define(RECORDS_BOOT_NONCE_KEY, 'callcenter_records_boot_nonce').

boot_nonce_hex() ->
    case persistent_term:get(?RECORDS_BOOT_NONCE_KEY, 'undefined') of
        'undefined' ->
            Bytes = crypto:strong_rand_bytes(8),
            Hex = binary:encode_hex(Bytes, 'lowercase'),
            persistent_term:put(?RECORDS_BOOT_NONCE_KEY, Hex),
            Hex;
        Hex -> Hex
    end.

-spec records_wal_start(binary()) -> non_neg_integer().
records_wal_start(ScopeBin) ->
    {MetaTab, OpsTab} = ensure_records_wal_tables(),
    NodeBin = atom_to_binary(node(), 'utf8'),
    BootBin = boot_nonce_hex(),
    SeqBin = integer_to_binary(erlang:unique_integer(['monotonic', 'positive'])),
    IncId = <<NodeBin/binary, ":", BootBin/binary, ":", SeqBin/binary>>,
    _ = ets:insert(MetaTab, {{'owner', ScopeBin}, self()}),
    _ = ets:insert(MetaTab, {{'started', ScopeBin}, 'true'}),
    _ = ets:insert(MetaTab, {{'incarnation', ScopeBin}, IncId}),
    %% Re-open claims left by the former owner. Do not copy the journal
    %% into the bounded retry queue before trying the store.
    restore_claims(OpsTab, ScopeBin, ets:next(OpsTab, {ScopeBin, 0})),
    Unresolved =
        case ets:lookup(MetaTab, {'unresolved', ScopeBin}) of
            [{{'unresolved', ScopeBin}, Count}] when is_integer(Count), Count > 0 -> Count;
            _ -> 0
        end,
    Unresolved.

restore_claims(Tab, Scope, {Scope, Seq} = Key) ->
    ets:insert(Tab, {{Scope, unclaimed, Seq}}),
    restore_claims(Tab, Scope, ets:next(Tab, Key));
restore_claims(_, _, _) -> ok.

collect_scope_ops(OpsTab, ScopeBin) ->
    collect_scope_ops(OpsTab, ScopeBin, ets:next(OpsTab, {ScopeBin, 0}), []).

collect_scope_ops(_OpsTab, _ScopeBin, '$end_of_table', Acc) ->
    lists:reverse(Acc);
collect_scope_ops(OpsTab, ScopeBin, {ScopeBin, OpSeq} = Key, Acc) ->
    NextKey = ets:next(OpsTab, Key),
    Acc1 =
        case ets:lookup(OpsTab, Key) of
            [{Key, EditTerm, SinceMs}] -> [{OpSeq, EditTerm, SinceMs} | Acc];
            [] -> Acc
        end,
    collect_scope_ops(OpsTab, ScopeBin, NextKey, Acc1);
collect_scope_ops(_OpsTab, _ScopeBin, _OtherScopeKey, Acc) ->
    lists:reverse(Acc).

-spec records_wal_append(binary(), term(), integer()) -> pos_integer().
records_wal_append(ScopeBin, EditTerm, SinceMs) ->
    {MetaTab, OpsTab} = ensure_records_wal_tables(),
    OpSeq = ets:update_counter(MetaTab, {'seq', ScopeBin}, {2, 1}, {{'seq', ScopeBin}, 0}),
    %% Commit both records in one ETS operation. Two-element keys hold the
    %% restart journal. Three-element keys index only work the writer has
    %% not yet handled. An interrupted sender leaves both or neither.
    _ = ets:insert(OpsTab, [{{ScopeBin, OpSeq}, EditTerm, SinceMs},
                            {{ScopeBin, unclaimed, OpSeq}}]),
    OpSeq.

-spec records_wal_pending_ops(binary()) -> [{pos_integer(), term(), integer()}].
records_wal_pending_ops(ScopeBin) ->
    case ets:whereis(?RECORDS_WAL_OPS_TABLE) of
        'undefined' -> [];
        OpsTab -> collect_scope_ops(OpsTab, ScopeBin)
    end.

-spec records_wal_attached(binary()) -> boolean().
records_wal_attached(Scope) ->
    case ets:whereis(?RECORDS_WAL_TABLE) of
        undefined -> false;
        Meta ->
            ets:whereis(?RECORDS_WAL_OPS_TABLE) =/= undefined andalso
                ets:lookup(Meta, {owner, Scope}) =:= [{{owner, Scope}, self()}]
    end.

-spec records_wal_unclaimed(binary()) -> [{pos_integer(), term(), integer()}].
records_wal_unclaimed(Scope) ->
    records_wal_unclaimed_before(Scope, infinity).

-spec records_wal_unclaimed_before(binary(), pos_integer() | infinity) ->
          [{pos_integer(), term(), integer()}].
records_wal_unclaimed_before(Scope, Limit) ->
    records_wal_batch(Scope, Limit, -1).

-spec records_wal_batch(binary(), pos_integer()) -> [{pos_integer(), term(), integer()}].
records_wal_batch(Scope, Count) ->
    records_wal_batch(Scope, infinity, Count).

records_wal_batch(Scope, Limit, Count) ->
    Tab = ?RECORDS_WAL_OPS_TABLE,
    collect_unclaimed(Tab, Scope, Limit, Count, ets:next(Tab, {Scope, unclaimed, 0}), []).

collect_unclaimed(Tab, Scope, Limit, Count, {Scope, unclaimed, Seq} = Key, Acc)
  when Count =/= 0, Seq < Limit ->
    Next = ets:next(Tab, Key),
    case ets:lookup(Tab, {Scope, Seq}) of
        [{{Scope, Seq}, Edit, Since}] ->
            collect_unclaimed(Tab, Scope, Limit, Count - 1, Next, [{Seq, Edit, Since} | Acc]);
        [] ->
            collect_unclaimed(Tab, Scope, Limit, Count, Next, Acc)
    end;
collect_unclaimed(_, _, _, _, _, Acc) ->
    lists:reverse(Acc).

%% Claiming never removes the edit from the restart journal. Recovery
%% enumerates the full journal even if a writer died just after claiming.
-spec records_wal_claim(binary(), pos_integer()) -> nil.
records_wal_claim(Scope, Seq) ->
    true = ets:delete(?RECORDS_WAL_OPS_TABLE, {Scope, unclaimed, Seq}),
    nil.

-spec records_wal_is_unclaimed(binary(), pos_integer()) -> boolean().
records_wal_is_unclaimed(ScopeBin, OpSeq) ->
    case ets:whereis(?RECORDS_WAL_OPS_TABLE) of
        'undefined' -> 'false';
        OpsTab -> ets:member(OpsTab, {ScopeBin, unclaimed, OpSeq})
    end.

-spec records_wal_ack(binary(), pos_integer()) -> 'nil'.
records_wal_ack(ScopeBin, OpSeq) ->
    case {ets:whereis(?RECORDS_WAL_TABLE), ets:whereis(?RECORDS_WAL_OPS_TABLE)} of
        {'undefined', _} -> 'nil';
        {_, 'undefined'} -> 'nil';
        {MetaTab, OpsTab} ->
            case ets:lookup(MetaTab, {'owner', ScopeBin}) of
                [{{'owner', ScopeBin}, Pid}] when Pid =:= self() ->
                    records_wal_claim(ScopeBin, OpSeq),
                    _ = ets:delete(OpsTab, {ScopeBin, OpSeq}),
                    'nil';
                _ -> 'nil'
            end
    end.

-spec records_wal_add_unresolved(binary(), non_neg_integer()) -> 'nil'.
records_wal_add_unresolved(_ScopeBin, 0) ->
    'nil';
records_wal_add_unresolved(ScopeBin, Delta) when is_integer(Delta), Delta > 0 ->
    case ets:whereis(?RECORDS_WAL_TABLE) of
        'undefined' -> 'nil';
        MetaTab ->
            case ets:lookup(MetaTab, {'owner', ScopeBin}) of
                [{{'owner', ScopeBin}, Pid}] when Pid =:= self() ->
                    _ = ets:update_counter(MetaTab, {'unresolved', ScopeBin}, {2, Delta}, {{'unresolved', ScopeBin}, 0}),
                    'nil';
                _ -> 'nil'
            end
    end.

-spec records_wal_clear(binary()) -> 'nil'.
records_wal_clear(ScopeBin) ->
    case ets:whereis(?RECORDS_WAL_TABLE) of
        'undefined' -> 'nil';
        MetaTab ->
            case ets:lookup(MetaTab, {'owner', ScopeBin}) of
                [{{'owner', ScopeBin}, Pid}] when Pid =:= self() ->
                    records_wal_reset(ScopeBin);
                _ -> 'nil'
            end
    end.

-spec records_wal_reset(binary()) -> 'nil'.
records_wal_reset(ScopeBin) ->
    case ets:whereis(?RECORDS_WAL_TABLE) of
        'undefined' -> 'ok';
        MetaTab ->
            _ = ets:delete(MetaTab, {'owner', ScopeBin}),
            _ = ets:delete(MetaTab, {'unresolved', ScopeBin}),
            _ = ets:delete(MetaTab, {'seq', ScopeBin}),
            _ = ets:delete(MetaTab, {'started', ScopeBin}),
            _ = ets:delete(MetaTab, {'incarnation', ScopeBin}),
            'ok'
    end,
    case ets:whereis(?RECORDS_WAL_OPS_TABLE) of
        'undefined' -> 'nil';
        OpsTab ->
            _ = ets:match_delete(OpsTab, {{ScopeBin, unclaimed, '_'}}),
            _ = ets:match_delete(OpsTab, {{ScopeBin, '_'}, '_', '_'}),
            'nil'
    end.

-spec records_wal_detached_drop(binary()) -> boolean().
records_wal_detached_drop(ScopeBin) ->
    case ets:whereis(?RECORDS_WAL_TABLE) of
        'undefined' -> 'false';
        MetaTab ->
            case ets:lookup(MetaTab, {'started', ScopeBin}) of
                [{{'started', ScopeBin}, 'true'}] ->
                    _ = ets:update_counter(MetaTab, {'unresolved', ScopeBin}, {2, 1}, {{'unresolved', ScopeBin}, 0}),
                    'true';
                _ -> 'false'
            end
    end.

-spec records_wal_incarnation(binary()) -> binary().
records_wal_incarnation(ScopeBin) ->
    case ets:whereis(?RECORDS_WAL_TABLE) of
        'undefined' -> <<"none">>;
        MetaTab ->
            case ets:lookup(MetaTab, {'incarnation', ScopeBin}) of
                [{{'incarnation', ScopeBin}, IncId}] -> IncId;
                _ -> <<"none">>
            end
    end.

ensure_records_wal_tables() ->
    case {ets:whereis(?RECORDS_WAL_TABLE), ets:whereis(?RECORDS_WAL_OPS_TABLE)} of
        {MetaTab, OpsTab} when MetaTab =/= 'undefined', OpsTab =/= 'undefined' ->
            {MetaTab, OpsTab};
        _ ->
            ensure_table_owner(?RECORDS_WAL_OWNER, [{?RECORDS_WAL_TABLE, set},
                                                    {?RECORDS_WAL_OPS_TABLE, ordered_set}]),
            {?RECORDS_WAL_TABLE, ?RECORDS_WAL_OPS_TABLE}
    end.

%% Each group has its own owner and a standby. ETS transfers the tables
%% in place on owner death. A standby failure only requires a new heir.
ensure_table_owner(Name, Specs) ->
    Parent = self(),
    Ref = make_ref(),
    _ = spawn(fun() ->
        case catch register(Name, self()) of
            true ->
                Tables = [T || {T, _} <- Specs],
                {Heir, Mon} = new_table_heir(Name, Tables),
                [ets:new(T, [named_table, public, Kind, {write_concurrency, true},
                             {heir, Heir, Name}]) || {T, Kind} <- Specs],
                Parent ! {Ref, ready},
                table_owner_loop(Name, Tables, Heir, Mon);
            _ -> Parent ! {Ref, starting}
        end
    end),
    receive
        {Ref, ready} -> ok;
        {Ref, starting} -> await_tables(Specs, 100)
    after 2000 -> error({table_owner_timeout, Name})
    end.

await_tables(Specs, N) ->
    case lists:all(fun({T, _}) -> ets:whereis(T) =/= undefined end, Specs) of
        true -> ok;
        false when N > 0 -> timer:sleep(2), await_tables(Specs, N - 1);
        false -> error({table_start_timeout, Specs})
    end.

new_table_heir(Name, Tables) ->
    Owner = self(),
    spawn_monitor(fun() ->
        Ref = monitor(process, Owner),
        receive
            {'DOWN', Ref, process, Owner, _} ->
                case lists:all(fun(T) -> ets:info(T, owner) =:= self() end, Tables) of
                    true ->
                        true = register(Name, self()),
                        rearm_table_heir(Name, Tables);
                    false -> ok
                end
        end
    end).

rearm_table_heir(Name, Tables) ->
    {Heir, Mon} = new_table_heir(Name, Tables),
    [ets:setopts(T, [{heir, Heir, Name}]) || T <- Tables],
    table_owner_loop(Name, Tables, Heir, Mon).

table_owner_loop(Name, Tables, Heir, Mon) ->
    receive
        {'DOWN', Mon, process, Heir, _} -> rearm_table_heir(Name, Tables);
        _ -> table_owner_loop(Name, Tables, Heir, Mon)
    end.

%%------------------------------------------------------------------------------
%% @doc Node-local active survey permit table (`callcenter_survey_active') so a
%% restarted `callcenter_survey_limiter' recovers still-running survey workers
%% before granting replacement permits, and `run_if_started' never bypasses
%% limits during a supervisor restart registration gap (Finding 8).
%% @end
%%------------------------------------------------------------------------------
-define(SURVEY_ACTIVE_TABLE, 'callcenter_survey_active').
-define(SURVEY_ACTIVE_OWNER, 'callcenter_survey_active_owner').

-spec survey_active_start(binary()) -> [{reference(), pid()}].
survey_active_start(ScopeBin) ->
    Tab = ensure_survey_active_table(),
    persistent_term:put({?SURVEY_ACTIVE_TABLE, ScopeBin}, true),
    ets:foldl(
      fun({{'active', S, Ticket}, HolderPid}, Acc) when S =:= ScopeBin ->
              [{Ticket, HolderPid} | Acc];
         (_, Acc) -> Acc
      end,
      [],
      Tab).

-spec survey_active_add(binary(), reference(), pid()) -> 'nil'.
survey_active_add(ScopeBin, Ticket, HolderPid) ->
    Tab = ensure_survey_active_table(),
    _ = ets:insert(Tab, {{'active', ScopeBin, Ticket}, HolderPid}),
    'nil'.

-spec survey_active_remove(binary(), reference()) -> 'nil'.
survey_active_remove(ScopeBin, Ticket) ->
    case ets:whereis(?SURVEY_ACTIVE_TABLE) of
        'undefined' -> 'nil';
        Tab ->
            _ = ets:delete(Tab, {'active', ScopeBin, Ticket}),
            'nil'
    end.

-spec survey_active_clear(binary()) -> 'nil'.
survey_active_clear(ScopeBin) ->
    persistent_term:erase({?SURVEY_ACTIVE_TABLE, ScopeBin}),
    case ets:whereis(?SURVEY_ACTIVE_TABLE) of
        'undefined' -> 'nil';
        Tab ->
            _ = ets:match_delete(Tab, {{'active', ScopeBin, '_'}, '_'}),
            'nil'
    end.

-spec survey_active_was_started(binary()) -> boolean().
survey_active_was_started(ScopeBin) ->
    persistent_term:get({?SURVEY_ACTIVE_TABLE, ScopeBin}, false).

ensure_survey_active_table() ->
    case ets:whereis(?SURVEY_ACTIVE_TABLE) of
        undefined ->
            ensure_table_owner(?SURVEY_ACTIVE_OWNER, [{?SURVEY_ACTIVE_TABLE, set}]),
            ?SURVEY_ACTIVE_TABLE;
        Tab -> Tab
    end.
