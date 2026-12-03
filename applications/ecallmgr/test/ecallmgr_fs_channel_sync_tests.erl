%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, 2600Hz
%%% @doc CHANNEL_SYNC replies: matching a reply to the channel asked about,
%%% and telling a live channel from a gone one.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(ecallmgr_fs_channel_sync_tests).

-include_lib("eunit/include/eunit.hrl").

-define(UUID, <<"11111111-2222-3333-4444-555555555555">>).
-define(OTHER, <<"66666666-7777-8888-9999-000000000000">>).

reply(Props) -> {'channel_sync', kz_json:from_list(Props)}.

%% the channel's own call id identifies the reply
matching_reply_test() ->
    self() ! reply([{<<"Call-ID">>, ?UUID}]),
    ?assertMatch({'ok', _}, ecallmgr_fs_channel:wait_channel_sync(?UUID, 100)).

%% a late reply to an earlier request is discarded, not taken as the answer
late_reply_for_other_channel_is_discarded_test() ->
    self() ! reply([{<<"Call-ID">>, ?OTHER}, {<<"Marker">>, <<"late">>}]),
    self() ! reply([{<<"Call-ID">>, ?UUID}, {<<"Marker">>, <<"ours">>}]),
    {'ok', JObj} = ecallmgr_fs_channel:wait_channel_sync(?UUID, 100),
    ?assertEqual(<<"ours">>, kz_json:get_value(<<"Marker">>, JObj)),
    ?assertEqual('false', has_channel_sync_message()).

%% only a reply for another channel: the wait times out
only_other_channel_times_out_test() ->
    self() ! reply([{<<"Call-ID">>, ?OTHER}]),
    ?assertEqual({'error', 'timeout'}, ecallmgr_fs_channel:wait_channel_sync(?UUID, 50)).

%% Sync-Call-ID (the call id the request carried) wins over Call-ID
sync_call_id_wins_test() ->
    ?assertEqual(?UUID
                ,ecallmgr_fs_channel:channel_sync_call_id(
                   kz_json:from_list([{<<"Sync-Call-ID">>, ?UUID}, {<<"Call-ID">>, ?OTHER}])
                  )
                ),
    self() ! reply([{<<"Sync-Call-ID">>, ?UUID}, {<<"Call-ID">>, ?UUID}]),
    ?assertMatch({'ok', _}, ecallmgr_fs_channel:wait_channel_sync(?UUID, 100)).

%% the timeout is a deadline: discarded replies do not extend it
discards_do_not_extend_the_wait_test() ->
    Self = self(),
    Feeder = spawn(fun() -> feed(Self, 20) end),
    Start = erlang:monotonic_time('millisecond'),
    ?assertEqual({'error', 'timeout'}, ecallmgr_fs_channel:wait_channel_sync(?UUID, 100)),
    Elapsed = erlang:monotonic_time('millisecond') - Start,
    exit(Feeder, 'kill'),
    flush(),
    ?assert(Elapsed < 300).

%% mod_reprise marks a reply for a channel it no longer has
not_found_reply_ends_the_wait_test() ->
    self() ! reply([{<<"Sync-Call-ID">>, ?UUID}, {<<"Channel-Not-Found">>, <<"true">>}]),
    Start = erlang:monotonic_time('millisecond'),
    ?assertEqual({'error', 'not_found'}, ecallmgr_fs_channel:wait_channel_sync(?UUID, 1000)),
    ?assert(erlang:monotonic_time('millisecond') - Start < 500).

%% the mark wins even if channel data came along
not_found_mark_wins_test() ->
    self() ! reply([{<<"Call-ID">>, ?UUID}, {<<"Channel-Not-Found">>, 'true'}]),
    ?assertEqual({'error', 'not_found'}, ecallmgr_fs_channel:wait_channel_sync(?UUID, 100)).

%% a reply without the channel's own call id carries no channel data (a module
%% that does not mark gone channels, routed on Call-ID): not a channel either
reply_without_channel_data_is_not_found_test() ->
    self() ! reply([{<<"Sync-Call-ID">>, ?UUID}, {<<"Event-PID">>, <<"<0.1.0>">>}]),
    ?assertEqual({'error', 'not_found'}, ecallmgr_fs_channel:wait_channel_sync(?UUID, 100)).

%% a not-found reply for another channel is discarded like any other
not_found_for_other_channel_is_discarded_test() ->
    self() ! reply([{<<"Sync-Call-ID">>, ?OTHER}, {<<"Channel-Not-Found">>, <<"true">>}]),
    self() ! reply([{<<"Sync-Call-ID">>, ?UUID}, {<<"Call-ID">>, ?UUID}]),
    ?assertMatch({'ok', _}, ecallmgr_fs_channel:wait_channel_sync(?UUID, 100)).

is_channel_sync_found_test_() ->
    Found = fun(Props) -> ecallmgr_fs_channel:is_channel_sync_found(kz_json:from_list(Props)) end,
    [?_assert(Found([{<<"Call-ID">>, ?UUID}]))
    ,?_assert(Found([{<<"Call-ID">>, ?UUID}, {<<"Channel-Not-Found">>, <<"false">>}]))
    ,?_assertNot(Found([{<<"Call-ID">>, ?UUID}, {<<"Channel-Not-Found">>, <<"true">>}]))
    ,?_assertNot(Found([{<<"Sync-Call-ID">>, ?UUID}]))
    ,?_assertNot(Found([]))
    ].

feed(Pid, 0) -> Pid;
feed(Pid, N) ->
    Pid ! reply([{<<"Call-ID">>, ?OTHER}]),
    timer:sleep(10),
    feed(Pid, N - 1).

has_channel_sync_message() ->
    receive {'channel_sync', _} -> 'true' after 0 -> 'false' end.

flush() ->
    receive {'channel_sync', _} -> flush() after 0 -> 'ok' end.
