%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, 2600Hz
%%% @doc Channel sync with a FreeSWITCH node: the renewals run outside the
%%% channels server, a bounded number at a time, and never overwrite a
%%% channel inserted meanwhile.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(ecallmgr_fs_channels_sync_tests).

-include_lib("eunit/include/eunit.hrl").
-include("../src/ecallmgr.hrl").

-define(NODE, 'freeswitch@fs.example.invalid').
-define(SYNC_NODE, 'freeswitch@sync.example.invalid').
-define(REMOVE_NODE, 'freeswitch@remove.example.invalid').
-define(RECHECK_NODE, 'freeswitch@recheck.example.invalid').
-define(SILENT_NODE, 'freeswitch@silent.example.invalid').

sync_plan_test_() ->
    Plan = fun(Cached, Listed) ->
                   {Remove, Add} = ecallmgr_fs_channels:sync_plan(Cached, Listed),
                   {lists:sort(Remove), lists:sort(Add)}
           end,
    [?_assertEqual({[], []}, Plan([], []))
    ,?_assertEqual({[], [<<"a">>, <<"b">>]}, Plan([], [<<"a">>, <<"b">>]))
    ,?_assertEqual({[<<"a">>], []}, Plan([<<"a">>], []))
    ,?_assertEqual({[<<"a">>], [<<"c">>]}, Plan([<<"a">>, <<"b">>], [<<"b">>, <<"c">>]))
    ].

run_bounded_empty_test() ->
    ?assertEqual([], ecallmgr_fs_channels:run_bounded(fun(X) -> X end, [], 3)).

%% every item runs, never more than Max at once
run_bounded_bounds_concurrency_test() ->
    Counter = counters:new(2, []),
    Fun = fun(I) ->
                  counters:add(Counter, 1, 1),
                  observe_peak(Counter),
                  timer:sleep(20),
                  counters:sub(Counter, 1, 1),
                  I * 2
          end,
    Results = ecallmgr_fs_channels:run_bounded(Fun, lists:seq(1, 20), 4),
    ?assertEqual([2 * I || I <- lists:seq(1, 20)], lists:sort(Results)),
    ?assert(counters:get(Counter, 2) =< 4),
    ?assert(counters:get(Counter, 2) >= 2).

%% the bound is what makes it faster than one after another
run_bounded_runs_in_parallel_test() ->
    Start = erlang:monotonic_time('millisecond'),
    _ = ecallmgr_fs_channels:run_bounded(fun(_) -> timer:sleep(100) end, lists:seq(1, 10), 10),
    ?assert(erlang:monotonic_time('millisecond') - Start < 600).

run_bounded_crash_test() ->
    Results = ecallmgr_fs_channels:run_bounded(fun(1) -> erlang:error('boom'); (I) -> I end, [1, 2], 2),
    ?assertMatch([2, {'crashed', {'boom', _}}], lists:sort(Results)).

observe_peak(Counter) ->
    Now = counters:get(Counter, 1),
    case counters:get(Counter, 2) of
        Peak when Peak >= Now -> 'ok';
        _ -> counters:put(Counter, 2, Now)
    end.

%%------------------------------------------------------------------------------
%% Against the channels table
%%------------------------------------------------------------------------------

table_test_() ->
    {'setup'
    ,fun setup_table/0
    ,fun cleanup_table/1
    ,fun(_) ->
             [{"a renewed channel is added", fun renewed_is_added/0}
             ,{"a channel inserted meanwhile is kept", fun inserted_meanwhile_is_kept/0}
             ,{"a channel destroyed during its renewal is not kept", fun destroyed_meanwhile_is_removed/0}
             ,{"a channel that cannot be checked is not kept", fun unconfirmed_is_removed/0}
             ,{"an unlisted channel FreeSWITCH has is kept", fun unlisted_live_is_kept/0}
             ,{"an unlisted channel FreeSWITCH does not have is removed", fun unlisted_gone_is_removed/0}
             ,{"an unlisted channel that cannot be checked is kept", fun unlisted_unconfirmed_is_kept/0}
             ,{"an unlisted channel is removed on nothing but false", fun unlisted_odd_answer_is_kept/0}
             ,{"a sync returns at once and renews outside the server", fun sync_does_not_block/0}
             ,{"a sync removes only the unlisted channels that are gone", fun sync_removes_only_gone/0}
             ,{"a sync asks again about a channel it could not check", fun sync_asks_again/0}
             ,{"a sync stops asking after a few tries", fun sync_stops_asking/0}
             ]
     end
    }.

setup_table() ->
    meck:new(freeswitch, ['non_strict', 'no_link']),
    meck:expect(freeswitch, 'api', fun(_Node, 'uuid_exists', UUID) -> uuid_exists(UUID) end),
    case ets:info(?CHANNELS_TBL) of
        'undefined' ->
            _ = ets:new(?CHANNELS_TBL, ['set', 'public', 'named_table', {'keypos', #channel.uuid}]),
            'created';
        _ -> 'existed'
    end.

cleanup_table(Table) ->
    meck:unload(freeswitch),
    cleanup(Table).

cleanup('created') -> ets:delete(?CHANNELS_TBL);
cleanup('existed') -> 'ok'.

%% what the mocked FreeSWITCH says about a channel
uuid_exists(<<"gone-", _/binary>>) -> {'ok', <<"false">>};
uuid_exists(<<"unreachable-", _/binary>>) -> {'error', 'timeout'};
uuid_exists(<<"odd-", _/binary>>) -> {'ok', <<"+OK uuid_exists not available">>};
uuid_exists(_UUID) -> {'ok', <<"true">>}.

renewed_is_added() ->
    UUID = <<"renewed-is-added">>,
    ?assertEqual('added', ecallmgr_fs_channels:insert_renewed(#channel{uuid=UUID, node=?NODE}, 'false')),
    ?assertMatch([#channel{uuid=UUID}], ets:lookup(?CHANNELS_TBL, UUID)).

%% the CHANNEL_DESTROY was handled before the insert, so it deleted nothing:
%% FreeSWITCH no longer has the channel, the insert is undone
destroyed_meanwhile_is_removed() ->
    UUID = <<"gone-during-renewal">>,
    ?assertEqual('gone', ecallmgr_fs_channels:insert_renewed(#channel{uuid=UUID, node=?NODE}, 'false')),
    ?assertEqual([], ets:lookup(?CHANNELS_TBL, UUID)).

%% the node went away (flushed) or does not answer: the next sync adds a live
%% channel back, a ghost would stay
unconfirmed_is_removed() ->
    UUID = <<"unreachable-node">>,
    ?assertEqual('gone', ecallmgr_fs_channels:insert_renewed(#channel{uuid=UUID, node=?NODE}, 'false')),
    ?assertEqual([], ets:lookup(?CHANNELS_TBL, UUID)).

%% a CHANNEL_CREATE that lands while the channel is being renewed wins
inserted_meanwhile_is_kept() ->
    UUID = <<"inserted-meanwhile">>,
    'true' = ets:insert_new(?CHANNELS_TBL, #channel{uuid=UUID, node=?NODE, destination = <<"from-create">>}),
    ?assertEqual('exists'
                ,ecallmgr_fs_channels:insert_renewed(#channel{uuid=UUID, node=?NODE, destination = <<"stale">>}, 'false')
                ),
    ?assertMatch([#channel{destination = <<"from-create">>}], ets:lookup(?CHANNELS_TBL, UUID)).

%% its CHANNEL_CREATE was inserted after FreeSWITCH listed the node's
%% channels: not in the list, but live
unlisted_live_is_kept() ->
    UUID = <<"started-after-listing">>,
    'true' = ets:insert_new(?CHANNELS_TBL, #channel{uuid=UUID, node=?NODE}),
    ?assertEqual('kept', ecallmgr_fs_channels:remove_unlisted(?NODE, UUID)),
    ?assertMatch([#channel{uuid=UUID}], ets:lookup(?CHANNELS_TBL, UUID)).

unlisted_gone_is_removed() ->
    UUID = <<"gone-unlisted">>,
    'true' = ets:insert_new(?CHANNELS_TBL, #channel{uuid=UUID, node=?NODE}),
    ?assertEqual('removed', ecallmgr_fs_channels:remove_unlisted(?NODE, UUID)),
    ?assertEqual([], ets:lookup(?CHANNELS_TBL, UUID)).

%% a node that did not say whether it has the channel has not said it is
%% gone: removing it would publish a disconnect for what may be a live call
unlisted_unconfirmed_is_kept() ->
    UUID = <<"unreachable-unlisted">>,
    'true' = ets:insert_new(?CHANNELS_TBL, #channel{uuid=UUID, node=?NODE}),
    ?assertEqual('unchecked', ecallmgr_fs_channels:remove_unlisted(?NODE, UUID)),
    ?assertMatch([#channel{uuid=UUID}], ets:lookup(?CHANNELS_TBL, UUID)).

%% a node with no uuid_exists to run answers ok, and has not said the
%% channel is gone
unlisted_odd_answer_is_kept() ->
    UUID = <<"odd-unlisted">>,
    'true' = ets:insert_new(?CHANNELS_TBL, #channel{uuid=UUID, node=?NODE}),
    ?assertEqual('unchecked', ecallmgr_fs_channels:remove_unlisted(?NODE, UUID)),
    ?assertMatch([#channel{uuid=UUID}], ets:lookup(?CHANNELS_TBL, UUID)).

%% the cast is handled while every renewal still waits on FreeSWITCH; the
%% renewals then run at most sync_channels_concurrency at a time
sync_does_not_block() ->
    UUIDs = [<<"sync-", (integer_to_binary(I))/binary>> || I <- lists:seq(1, 6)],
    Self = self(),
    Counter = counters:new(2, []),
    meck:new(kapps_config, ['non_strict', 'no_link']),
    meck:new(ecallmgr_fs_channel, ['passthrough', 'no_link']),
    try
        meck:expect(kapps_config, 'get_integer', fun(_, <<"sync_channels_concurrency">>, _) -> 2 end),
        meck:expect(kapps_config, 'get_boolean', fun(_, _, Default) -> Default end),
        meck:expect(ecallmgr_fs_channel, 'renew'
                   ,fun(Node, UUID) ->
                            counters:add(Counter, 1, 1),
                            observe_peak(Counter),
                            timer:sleep(150),
                            counters:sub(Counter, 1, 1),
                            Self ! {'renewed', UUID},
                            {'ok', #channel{uuid=UUID, node=Node}}
                    end
                   ),
        Start = erlang:monotonic_time('millisecond'),
        ?assertMatch({'noreply', 'state', 'hibernate'}
                    ,ecallmgr_fs_channels:handle_cast({'sync_channels', ?SYNC_NODE, UUIDs}, 'state')
                    ),
        ?assert(erlang:monotonic_time('millisecond') - Start < 100),
        [receive {'renewed', UUID} -> 'ok' after 2000 -> erlang:error({'not_renewed', UUID}) end
         || UUID <- UUIDs
        ],
        wait_until(fun() -> lists:all(fun(U) -> ets:member(?CHANNELS_TBL, U) end, UUIDs) end, 1000),
        ?assertEqual(2, counters:get(Counter, 2))
    after
        meck:unload(ecallmgr_fs_channel),
        meck:unload(kapps_config)
    end.

%% the node listed none of the cached channels; one started after the listing
sync_removes_only_gone() ->
    Gone = <<"gone-at-sync">>,
    Live = <<"live-at-sync">>,
    'true' = ets:insert_new(?CHANNELS_TBL, #channel{uuid=Gone, node=?REMOVE_NODE}),
    'true' = ets:insert_new(?CHANNELS_TBL, #channel{uuid=Live, node=?REMOVE_NODE}),
    meck:new(kapps_config, ['non_strict', 'no_link']),
    try
        meck:expect(kapps_config, 'get_integer', fun(_, _, Default) -> Default end),
        meck:expect(kapps_config, 'get_boolean', fun(_, _, Default) -> Default end),
        ?assertMatch({'noreply', 'state', 'hibernate'}
                    ,ecallmgr_fs_channels:handle_cast({'sync_channels', ?REMOVE_NODE, []}, 'state')
                    ),
        wait_until(fun() -> not ets:member(?CHANNELS_TBL, Gone) end, 1000),
        ?assert(ets:member(?CHANNELS_TBL, Live))
    after
        meck:unload(kapps_config)
    end.

%% the first question about the channel timed out; nothing else syncs the
%% node again, so the sync itself asks once more and hears it is gone
sync_asks_again() ->
    Late = <<"late-answer-at-sync">>,
    'true' = ets:insert_new(?CHANNELS_TBL, #channel{uuid=Late, node=?RECHECK_NODE}),
    Asked = counters:new(1, []),
    meck:new(kapps_config, ['non_strict', 'no_link']),
    try
        meck:expect(freeswitch, 'api'
                   ,fun(_Node, 'uuid_exists', UUID) when UUID =:= Late ->
                            counters:add(Asked, 1, 1),
                            case counters:get(Asked, 1) of
                                1 -> {'error', 'timeout'};
                                _ -> {'ok', <<"false">>}
                            end;
                       (_Node, 'uuid_exists', UUID) -> uuid_exists(UUID)
                    end
                   ),
        meck:expect(kapps_config, 'get_integer', fun(_, <<"sync_channels_recheck_ms">>, _) -> 20;
                                                    (_, _, Default) -> Default
                                                 end),
        meck:expect(kapps_config, 'get_boolean', fun(_, _, Default) -> Default end),
        ?assertMatch({'noreply', 'state', 'hibernate'}
                    ,ecallmgr_fs_channels:handle_cast({'sync_channels', ?RECHECK_NODE, []}, 'state')
                    ),
        wait_until(fun() -> not ets:member(?CHANNELS_TBL, Late) end, 1000),
        ?assertEqual(2, counters:get(Asked, 1))
    after
        meck:expect(freeswitch, 'api', fun(_Node, 'uuid_exists', UUID) -> uuid_exists(UUID) end),
        meck:unload(kapps_config)
    end.

%% a node that never answers is asked three times more, and its channel is
%% kept: its silence is not the channel's end
sync_stops_asking() ->
    Silent = <<"unreachable-at-sync">>,
    'true' = ets:insert_new(?CHANNELS_TBL, #channel{uuid=Silent, node=?SILENT_NODE}),
    meck:new(kapps_config, ['non_strict', 'no_link']),
    try
        meck:expect(kapps_config, 'get_integer', fun(_, <<"sync_channels_recheck_ms">>, _) -> 10;
                                                    (_, _, Default) -> Default
                                                 end),
        meck:expect(kapps_config, 'get_boolean', fun(_, _, Default) -> Default end),
        ?assertMatch({'noreply', 'state', 'hibernate'}
                    ,ecallmgr_fs_channels:handle_cast({'sync_channels', ?SILENT_NODE, []}, 'state')
                    ),
        Asks = fun() -> meck:num_calls(freeswitch, 'api', [?SILENT_NODE, 'uuid_exists', Silent]) end,
        wait_until(fun() -> Asks() =:= 4 end, 1000),
        timer:sleep(100),
        ?assertEqual(4, Asks()),
        ?assert(ets:member(?CHANNELS_TBL, Silent))
    after
        meck:unload(kapps_config)
    end.

wait_until(Fun, Timeout) when Timeout =< 0 ->
    ?assert(Fun());
wait_until(Fun, Timeout) ->
    case Fun() of
        'true' -> 'ok';
        'false' -> timer:sleep(10), wait_until(Fun, Timeout - 10)
    end.
