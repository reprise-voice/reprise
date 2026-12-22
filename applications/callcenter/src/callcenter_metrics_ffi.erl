%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Lock-free counters, histograms, gauges, transition ring buffer and
%%% mailbox/BEAM sampling for `callcenter/metrics'.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% Compiled by the Gleam compiler: no parse transform and no Kazoo header.
%%% Never stores account IDs or call IDs. Every metric write is a lock-free
%%% counter or atomic update behind a `persistent_term' enable flag so
%%% telemetry can be compared on vs. off at fixed load.
%%% @end
%%%-----------------------------------------------------------------------------
-module(callcenter_metrics_ffi).

-export([create/0
        ,delete/0
        ,is_enabled/0
        ,set_enabled/1
        ,epoch/0
        ,inc/2
        ,observe/2
        ,set_gauge/2
        ,add_gauge/2
        ,get_counter/1
        ,get_gauge/1
        ,get_histogram/1
        ,record_transition/3
        ,transitions/0
        ,reset/0
        ,reset_delta_gauges/0
        ,monotonic_us/0
        ,wall_ms/0
        ,sample_beam/0
        ,sample_named_mailboxes/1
        ,sample_prefix_mailboxes/2
        ,mailbox_len/1
        ,registered_pid/1
        ,record_dispatcher_gauges/3
        ,clear_dispatcher_gauges/0
        ,reconcile_live_gauges/0
        ]).

%% Include array sizes in the keys. A code upgrade can leave smaller
%% persistent arrays (and a different epoch slot) in a running VM.
-define(ENABLED_KEY, {'callcenter', 'metrics_enabled'}).
-define(TRANSITIONS_TABLE, 'callcenter_metrics_transitions').
-define(DISPATCHERS_TABLE, 'callcenter_metrics_dispatchers').
-define(DISPATCHERS_OWNER, 'callcenter_metrics_dispatchers_owner').

-define(COUNTER_SLOTS, 72).
-define(HIST_COUNT, 18).
-define(HIST_STRIDE, 14).
-define(TOTAL_COUNTERS, (?COUNTER_SLOTS + (?HIST_COUNT * ?HIST_STRIDE))).

-define(GAUGE_SLOTS, 32).
-define(EPOCH_SLOT, (?GAUGE_SLOTS + ?HIST_COUNT + 1)).
-define(TOTAL_ATOMICS, ?EPOCH_SLOT).

-define(COUNTERS_KEY, {'callcenter', 'metrics_counters', ?TOTAL_COUNTERS}).
-define(GAUGES_KEY, {'callcenter', 'metrics_gauges', ?TOTAL_ATOMICS}).

-define(MAX_TRANSITIONS, 128).

%% @doc Create the transition ETS table and ensure counter/atomic arrays exist.
-spec create() -> 'nil'.
create() ->
    _ = counters_ref(),
    _ = gauges_ref(),
    case ets:whereis(?TRANSITIONS_TABLE) of
        'undefined' ->
            _ = ets:new(?TRANSITIONS_TABLE, ['named_table'
                                            ,'public'
                                            ,'ordered_set'
                                            ,{'read_concurrency', 'true'}
                                            ,{'write_concurrency', 'true'}
                                            ]),
            'nil';
        _Tid -> 'nil'
    end.

%% @doc Drop the transition table (for tests).
-spec delete() -> 'nil'.
delete() ->
    try ets:delete(?TRANSITIONS_TABLE) of
        _ -> 'nil'
    catch
        'error':'badarg' -> 'nil'
    end.

%% @doc Whether telemetry recording is enabled (default true).
-spec is_enabled() -> boolean().
is_enabled() ->
    persistent_term:get(?ENABLED_KEY, 'true').

%% @doc Enable or disable telemetry recording on this node. Re-enabling zeroes
%% delta occupancy gauges so stale occupancy from a disabled window cannot leak.
-spec set_enabled(boolean()) -> 'nil'.
set_enabled(Enabled) when is_boolean(Enabled) ->
    WasEnabled = is_enabled(),
    persistent_term:put(?ENABLED_KEY, Enabled),
    case Enabled =:= 'true' andalso not WasEnabled of
        'true' -> reset_delta_gauges();
        'false' -> 'ok'
    end,
    'nil'.

%% @doc Monotonic epoch incremented whenever delta occupancy gauges are reset
%% or telemetry transitions from disabled to enabled.
-spec epoch() -> pos_integer().
epoch() ->
    atomics:get(gauges_ref(), ?EPOCH_SLOT).

%% @doc Increment a counter slot (1..72) by Delta.
-spec inc(pos_integer(), integer()) -> 'nil'.
inc(Slot, Delta) ->
    case is_enabled() of
        'false' -> 'nil';
        'true' ->
            counters:add(counters_ref(), Slot, Delta),
            'nil'
    end.

%% @doc Record one observation (in microseconds) into histogram H (1..18).
-spec observe(pos_integer(), integer()) -> 'nil'.
observe(Hist, ValueUs) ->
    case is_enabled() of
        'false' -> 'nil';
        'true' ->
            Us = case ValueUs < 0 of
                     'true' -> 0;
                     'false' -> ValueUs
                 end,
            Ref = counters_ref(),
            Base = ?COUNTER_SLOTS + ((Hist - 1) * ?HIST_STRIDE),
            Bucket = bucket_index(Us),
            counters:add(Ref, Base + Bucket, 1),
            counters:add(Ref, Base + 13, 1),
            counters:add(Ref, Base + 14, Us),
            update_max(gauges_ref(), ?GAUGE_SLOTS + Hist, Us),
            'nil'
    end.

%% @doc Set a gauge slot (1..32) to Value.
-spec set_gauge(pos_integer(), integer()) -> 'nil'.
set_gauge(Slot, Value) ->
    case is_enabled() of
        'false' -> 'nil';
        'true' ->
            atomics:put(gauges_ref(), Slot, Value),
            'nil'
    end.

%% @doc Add Delta to a gauge slot (1..32).
-spec add_gauge(pos_integer(), integer()) -> 'nil'.
add_gauge(Slot, Delta) ->
    case is_enabled() of
        'false' -> 'nil';
        'true' ->
            atomics:add(gauges_ref(), Slot, Delta),
            'nil'
    end.

%% @doc Read a counter slot (1..72).
-spec get_counter(pos_integer()) -> integer().
get_counter(Slot) ->
    counters:get(counters_ref(), Slot).

%% @doc Read a gauge slot (1..32).
-spec get_gauge(pos_integer()) -> integer().
get_gauge(Slot) ->
    atomics:get(gauges_ref(), Slot).

%% @doc Read histogram H (1..18) as {Count, SumUs, MaxUs, Buckets12}.
-spec get_histogram(pos_integer()) -> {integer(), integer(), integer(), [integer()]}.
get_histogram(Hist) ->
    Ref = counters_ref(),
    Base = ?COUNTER_SLOTS + ((Hist - 1) * ?HIST_STRIDE),
    Buckets = [counters:get(Ref, Base + I) || I <- lists:seq(1, 12)],
    Count = counters:get(Ref, Base + 13),
    SumUs = counters:get(Ref, Base + 14),
    MaxUs = atomics:get(gauges_ref(), ?GAUGE_SLOTS + Hist),
    {Count, SumUs, MaxUs, Buckets}.

%% @doc Append a bounded ownership/state transition event (no account/call IDs).
-spec record_transition(binary(), integer(), integer()) -> 'nil'.
record_transition(Kind, Shard, Detail) ->
    case is_enabled() of
        'false' -> 'nil';
        'true' ->
            Key = {erlang:monotonic_time('microsecond'), erlang:unique_integer(['monotonic', 'positive'])},
            Wall = erlang:system_time('millisecond'),
            try
                ets:insert(?TRANSITIONS_TABLE, {Key, Kind, Shard, Detail, Wall}),
                trim_transitions()
            catch
                'error':'badarg' -> 'nil'
            end,
            'nil'
    end.

%% @doc Return transitions newest-last as [{Kind, Shard, Detail, WallMs}].
-spec transitions() -> [{binary(), integer(), integer(), integer()}].
transitions() ->
    try
        [{Kind, Shard, Detail, Wall}
         || {_Key, Kind, Shard, Detail, Wall} <- ets:tab2list(?TRANSITIONS_TABLE)]
    catch
        'error':'badarg' -> []
    end.

%% @doc Zero all counters, histogram buckets/maxes, delta occupancy gauges, and
%% transitions. Level gauges (shards, members, backlog) are preserved.
-spec reset() -> 'nil'.
reset() ->
    Ref = counters_ref(),
    lists:foreach(fun(I) -> counters:put(Ref, I, 0) end, lists:seq(1, ?TOTAL_COUNTERS)),
    GRef = gauges_ref(),
    lists:foreach(fun(I) -> atomics:put(GRef, ?GAUGE_SLOTS + I, 0) end, lists:seq(1, ?HIST_COUNT)),
    reset_delta_gauges(),
    try ets:delete_all_objects(?TRANSITIONS_TABLE)
    catch 'error':'badarg' -> 'ok'
    end,
    'nil'.

%% Delta occupancy gauge slots: held_deliveries(5), dispatchers_active(6),
%% calls_waiting(7), calls_ringing(8), calls_connected(9), surveys_in_flight(12).
-spec reset_delta_gauges() -> 'nil'.
reset_delta_gauges() ->
    GRef = gauges_ref(),
    _ = atomics:add_get(GRef, ?EPOCH_SLOT, 1),
    lists:foreach(fun(Slot) -> atomics:put(GRef, Slot, 0) end, [5, 6, 7, 8, 9, 12]),
    reconcile_live_gauges().

%% @doc Return the registered PID of `Name' as a binary string, or `<<"none">>'.
-spec registered_pid(binary()) -> binary().
registered_pid(Name) when is_binary(Name) ->
    try binary_to_existing_atom(Name, 'utf8') of
        Atom ->
            case whereis(Atom) of
                'undefined' -> <<"none">>;
                Pid when is_pid(Pid) -> list_to_binary(pid_to_list(Pid))
            end
    catch
        'error':'badarg' -> <<"none">>
    end.

%% @doc Record the calling dispatcher's live occupancy counts so gauge reads
%% and `reset/0' always reflect live (including quiet) dispatchers and prune
%% dead dispatchers automatically.
-spec record_dispatcher_gauges(integer(), integer(), integer()) -> 'nil'.
record_dispatcher_gauges(Waiting, Ringing, Connected) ->
    case ensure_dispatchers_table() of
        'undefined' -> 'nil';
        Tab ->
            _ = ets:insert(Tab, {self(), Waiting, Ringing, Connected}),
            'nil'
    end.

%% @doc Remove the calling dispatcher from the live occupancy table.
-spec clear_dispatcher_gauges() -> 'nil'.
clear_dispatcher_gauges() ->
    case ets:whereis(?DISPATCHERS_TABLE) of
        'undefined' -> 'nil';
        Tab ->
            _ = ets:delete(Tab, self()),
            'nil'
    end.

%% @doc Reconcile live dispatcher occupancy gauges (slots 6..9) against living
%% dispatcher processes, pruning any dead PIDs automatically.
-spec reconcile_live_gauges() -> 'nil'.
reconcile_live_gauges() ->
    case ets:whereis(?DISPATCHERS_TABLE) of
        'undefined' -> 'nil';
        Tab ->
            {Active, Wait, Ring, Conn} =
                ets:foldl(
                  fun({Pid, W, R, C}, {A, WS, RS, CS}) ->
                          case is_pid(Pid) andalso is_process_alive(Pid) of
                              'true' -> {A + 1, WS + W, RS + R, CS + C};
                              'false' ->
                                  _ = ets:delete(Tab, Pid),
                                  {A, WS, RS, CS}
                          end
                  end
                 ,{0, 0, 0, 0}
                 ,Tab
                 ),
            GRef = gauges_ref(),
            atomics:put(GRef, 6, Active),
            atomics:put(GRef, 7, Wait),
            atomics:put(GRef, 8, Ring),
            atomics:put(GRef, 9, Conn),
            'nil'
    end.

ensure_dispatchers_table() ->
    case ets:whereis(?DISPATCHERS_TABLE) of
        'undefined' ->
            Parent = self(),
            Ref = make_ref(),
            _ = spawn(fun() ->
                              case catch register(?DISPATCHERS_OWNER, self()) of
                                  'true' ->
                                      Tab = ets:new(?DISPATCHERS_TABLE
                                                   ,['named_table', 'public', 'set', {'write_concurrency', 'true'}]
                                                   ),
                                      Parent ! {Ref, Tab},
                                      receive after 'infinity' -> 'ok' end;
                                  _ ->
                                      Parent ! {Ref, wait_dispatchers_table(50)}
                              end
                      end),
            receive
                {Ref, Tab} -> Tab
            after 2000 ->
                ets:whereis(?DISPATCHERS_TABLE)
            end;
        Tab -> Tab
    end.

wait_dispatchers_table(0) ->
    ets:whereis(?DISPATCHERS_TABLE);
wait_dispatchers_table(N) ->
    case ets:whereis(?DISPATCHERS_TABLE) of
        'undefined' ->
            timer:sleep(5),
            wait_dispatchers_table(N - 1);
        Tab -> Tab
    end.

-spec monotonic_us() -> integer().
monotonic_us() ->
    erlang:monotonic_time('microsecond').

-spec wall_ms() -> integer().
wall_ms() ->
    erlang:system_time('millisecond').

%% @doc Sample BEAM VM metrics without touching any application actor.
%% Returns {Processes, RunQueue, MemTotal, MemProcesses, MemBinary, MemEts, Schedulers}.
-spec sample_beam() -> {integer(), integer(), integer(), integer(), integer(), integer(), integer()}.
sample_beam() ->
    Mem = erlang:memory(),
    {erlang:system_info('process_count')
    ,erlang:statistics('run_queue')
    ,proplists:get_value('total', Mem, 0)
    ,proplists:get_value('processes', Mem, 0)
    ,proplists:get_value('binary', Mem, 0)
    ,proplists:get_value('ets', Mem, 0)
    ,erlang:system_info('schedulers_online')
    }.

%% @doc Sample message_queue_len for a list of registered process names (as binaries).
%% Returns [{Name, QueueLen}] for processes currently alive (-1 if not registered).
-spec sample_named_mailboxes([binary()]) -> [{binary(), integer()}].
sample_named_mailboxes(Names) ->
    [{Name, mailbox_of_binary(Name)} || Name <- Names].

%% @doc Sample message_queue_len across `<Prefix>0` .. `<Prefix>(Count-1)`.
%% Returns {AliveCount, MaxLen, SumLen}.
-spec sample_prefix_mailboxes(binary(), non_neg_integer()) -> {integer(), integer(), integer()}.
sample_prefix_mailboxes(_Prefix, 0) -> {0, 0, 0};
sample_prefix_mailboxes(Prefix, Count) ->
    lists:foldl(
      fun(Idx, {Alive, Max, Sum}) ->
              Name = <<Prefix/binary, (integer_to_binary(Idx))/binary>>,
              case mailbox_of_binary(Name) of
                  -1 -> {Alive, Max, Sum};
                  Len -> {Alive + 1, erlang:max(Max, Len), Sum + Len}
              end
      end
     ,{0, 0, 0}
     ,lists:seq(0, Count - 1)
     ).

%% @doc Read `message_queue_len' for a single Pid (0 if dead).
-spec mailbox_len(pid()) -> integer().
mailbox_len(Pid) when is_pid(Pid) ->
    case erlang:process_info(Pid, 'message_queue_len') of
        {'message_queue_len', Len} -> Len;
        'undefined' -> 0
    end.

%%%=============================================================================
%%% Internal functions
%%%=============================================================================

counters_ref() ->
    case persistent_term:get(?COUNTERS_KEY, 'undefined') of
        'undefined' ->
            Ref = counters:new(?TOTAL_COUNTERS, ['write_concurrency']),
            persistent_term:put(?COUNTERS_KEY, Ref),
            Ref;
        Ref -> Ref
    end.

gauges_ref() ->
    case persistent_term:get(?GAUGES_KEY, 'undefined') of
        'undefined' ->
            Ref = atomics:new(?TOTAL_ATOMICS, [{'signed', 'true'}]),
            atomics:put(Ref, ?EPOCH_SLOT, 1),
            persistent_term:put(?GAUGES_KEY, Ref),
            Ref;
        Ref -> Ref
    end.

%% 12 log-spaced upper bounds in microseconds:
%% 1ms, 2ms, 5ms, 10ms, 25ms, 50ms, 100ms, 250ms, 500ms, 1000ms, 3000ms, +inf
bucket_index(Us) when Us =< 1000 -> 1;
bucket_index(Us) when Us =< 2000 -> 2;
bucket_index(Us) when Us =< 5000 -> 3;
bucket_index(Us) when Us =< 10000 -> 4;
bucket_index(Us) when Us =< 25000 -> 5;
bucket_index(Us) when Us =< 50000 -> 6;
bucket_index(Us) when Us =< 100000 -> 7;
bucket_index(Us) when Us =< 250000 -> 8;
bucket_index(Us) when Us =< 500000 -> 9;
bucket_index(Us) when Us =< 1000000 -> 10;
bucket_index(Us) when Us =< 3000000 -> 11;
bucket_index(_Us) -> 12.

update_max(Ref, Slot, Val) ->
    Cur = atomics:get(Ref, Slot),
    case Val > Cur of
        'false' -> 'ok';
        'true' ->
            case atomics:compare_exchange(Ref, Slot, Cur, Val) of
                'ok' -> 'ok';
                _ -> update_max(Ref, Slot, Val)
            end
    end.

trim_transitions() ->
    case ets:info(?TRANSITIONS_TABLE, 'size') of
        Size when is_integer(Size), Size > ?MAX_TRANSITIONS ->
            case ets:first(?TRANSITIONS_TABLE) of
                '$end_of_table' -> 'ok';
                First ->
                    ets:delete(?TRANSITIONS_TABLE, First),
                    trim_transitions()
            end;
        _ -> 'ok'
    end.

mailbox_of_binary(Name) ->
    try binary_to_existing_atom(Name, 'utf8') of
        Atom ->
            case whereis(Atom) of
                'undefined' -> -1;
                Pid ->
                    case erlang:process_info(Pid, 'message_queue_len') of
                        {'message_queue_len', Len} -> Len;
                        'undefined' -> -1
                    end
            end
    catch
        'error':'badarg' -> -1
    end.
