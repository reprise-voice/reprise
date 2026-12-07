%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, 2600Hz
%%% @doc Which media servers the monitor syncs, and when: the ones heard from
%%% before this node's broker channel was replaced, and the ones whose own
%%% heartbeats stopped for a while.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(mod_com_kazoo_monitor_tests).

-include_lib("eunit/include/eunit.hrl").

-define(FS, 'freeswitch@fs-1.test').
-define(OTHER, 'freeswitch@fs-2.test').

%% FreeSWITCH advertises every 5 s; kz_nodes keeps its record for 45 s
-define(EXPIRES, 45000).

state() ->
    #{zone => 'local'
     ,nodes => #{}
     ,heard => #{}
     ,resync => #{}
     ,resyncing => #{}
     }.

heard(Nodename, At, State) ->
    mod_com_kazoo_monitor:note_heartbeat(Nodename, ?EXPIRES, At, State).

marked(#{resync := Resync}) -> lists:sort(maps:keys(Resync)).

%% a first heartbeat is a server starting here, which syncs it anyway
a_first_heartbeat_marks_nothing_test() ->
    ?assertEqual([], marked(heard(?FS, 0, state()))).

heartbeats_on_time_mark_nothing_test() ->
    State = lists:foldl(fun(At, S) -> heard(?FS, At, S) end, state(), [0, 5000, 10000, 15000]),
    ?assertEqual([], marked(State)).

%% one heartbeat lost on the way is not an outage
one_missed_heartbeat_marks_nothing_test() ->
    ?assertEqual([], marked(heard(?FS, 10000, heard(?FS, 0, state())))).

%% the server was away for longer than three heartbeats and came back before
%% it expired: nothing took it down, and what it published meanwhile is lost
a_silence_short_of_expiry_marks_the_server_test() ->
    State = heard(?OTHER, 20000, heard(?FS, 20000, heard(?OTHER, 15000, heard(?FS, 0, state())))),
    ?assertEqual([?FS], marked(State)).

a_server_with_no_expiry_is_never_due_test() ->
    ?assertEqual('false', mod_com_kazoo_monitor:due(0, 5000, 'undefined', 600000)),
    ?assertEqual('false', mod_com_kazoo_monitor:due(0, 5000, 0, 600000)),
    ?assertEqual('false', mod_com_kazoo_monitor:due('undefined', 'undefined', ?EXPIRES, 600000)).

%% a server that advertises every 20 s and expires after 45 is on time at
%% every heartbeat: judged by a third of its expiry alone it was out of
%% touch at each of them, and synced after each for as long as it ran.
%% Before its pace is known the expiry decides, once.
a_server_that_advertises_slowly_is_judged_by_its_own_pace_test() ->
    Second = heard(?FS, 20000, heard(?FS, 0, state())),
    ?assertEqual([?FS], marked(Second)),
    Unmarked = Second#{resync => #{}},
    Later = lists:foldl(fun(At, S) -> heard(?FS, At, S) end, Unmarked, [40000, 60000, 80000]),
    ?assertEqual([], marked(Later)).

%% a silence that was an outage is not the server's pace: a second one
%% straight after it, with one heartbeat between, is an outage too
a_second_silence_straight_after_the_first_marks_the_server_test() ->
    Paced = lists:foldl(fun(At, S) -> heard(?FS, At, S) end, state(), [0, 5000, 10000]),
    First = heard(?FS, 50000, Paced),
    ?assertEqual([?FS], marked(First)),
    Second = heard(?FS, 90000, First#{resync => #{}}),
    ?assertEqual([?FS], marked(Second)).

%% a server that slowed down for good looks like one that was away, at
%% first: it is marked while its new pace is reached, and then no more
a_server_that_slowed_down_stops_being_marked_test() ->
    Paced = lists:foldl(fun(At, S) -> heard(?FS, At, S) end, state(), [0, 5000, 10000]),
    Slowed = heard(?FS, 30000, Paced),
    ?assertEqual([?FS], marked(Slowed)),
    Later = lists:foldl(fun(At, S) -> heard(?FS, At, S) end
                       ,Slowed#{resync => #{}}
                       ,[50000, 70000, 90000]
                       ),
    ?assertEqual([], marked(Later)).

%% the same heartbeat told twice says nothing of the server's pace: the
%% silence after it is still measured against the gap before
a_heartbeat_told_twice_does_not_change_the_pace_test() ->
    State = lists:foldl(fun(At, S) -> heard(?FS, At, S) end, state(), [0, 5000, 5010, 10000]),
    ?assertEqual([], marked(State)),
    ?assertEqual([?FS], marked(heard(?FS, 30000, State))).

the_broker_returning_marks_every_server_heard_from_test() ->
    State = heard(?OTHER, 1000, heard(?FS, 0, state())),
    ?assertEqual([?FS, ?OTHER], marked(mod_com_kazoo_monitor:broker_returned(State))).

the_broker_returning_with_no_servers_marks_nothing_test() ->
    ?assertEqual([], marked(mod_com_kazoo_monitor:broker_returned(state()))).

%% every listener of the node says the broker returned, one after another:
%% only the first marks anything
the_broker_returning_again_at_once_changes_nothing_test() ->
    Marked = mod_com_kazoo_monitor:broker_returned(heard(?FS, 0, state())),
    ?assertEqual(Marked, mod_com_kazoo_monitor:broker_returned(Marked)).

%% a return after a sync was made is another outage, and marks afresh
the_broker_returning_after_a_sync_marks_again_test() ->
    Marked = mod_com_kazoo_monitor:broker_returned(heard(?FS, 0, state())),
    Once = mod_com_kazoo_monitor:resynced(?FS, 'ok', 5000, syncing(?FS, Marked)),
    ?assertEqual(maps:get('resync', Marked)
                ,maps:get('resync', mod_com_kazoo_monitor:broker_returned(Once))
                ).

%% the first heartbeat back does not say the server's events are flowing
%% again, so it is synced at that one and at the one after; and once more
%% half a minute later, for an event connection that took its time
a_marked_server_is_synced_three_times_test() ->
    Marked = mod_com_kazoo_monitor:broker_returned(heard(?FS, 0, state())),
    ?assert(mod_com_kazoo_monitor:resync_due(?FS, 5000, Marked)),
    Once = mod_com_kazoo_monitor:resynced(?FS, 'ok', 5000, syncing(?FS, Marked)),
    ?assertEqual([?FS], marked(Once)),
    ?assertEqual(#{}, maps:get('resyncing', Once)),
    ?assert(mod_com_kazoo_monitor:resync_due(?FS, 10000, Once)),
    Twice = mod_com_kazoo_monitor:resynced(?FS, 'ok', 10000, syncing(?FS, Once)),
    ?assertEqual([?FS], marked(Twice)),
    ?assertNot(mod_com_kazoo_monitor:resync_due(?FS, 15000, Twice)),
    ?assertNot(mod_com_kazoo_monitor:resync_due(?FS, 39999, Twice)),
    ?assert(mod_com_kazoo_monitor:resync_due(?FS, 40000, Twice)),
    Thrice = mod_com_kazoo_monitor:resynced(?FS, 'ok', 40000, syncing(?FS, Twice)),
    ?assertEqual([], marked(Thrice)),
    ?assertNot(mod_com_kazoo_monitor:resync_due(?FS, 45000, Thrice)).

%% the last sync that could not be done is tried again, not given up
the_last_sync_failing_is_tried_again_test() ->
    Marked = mod_com_kazoo_monitor:broker_returned(heard(?FS, 0, state())),
    Once = mod_com_kazoo_monitor:resynced(?FS, 'ok', 5000, syncing(?FS, Marked)),
    Twice = mod_com_kazoo_monitor:resynced(?FS, 'ok', 10000, syncing(?FS, Once)),
    Failed = mod_com_kazoo_monitor:resynced(?FS, {'error', 'timeout'}, 40000, syncing(?FS, Twice)),
    ?assert(mod_com_kazoo_monitor:resync_due(?FS, 45000, Failed)).

%% a server that did not list its channels has not been synced
a_sync_that_failed_is_tried_again_test() ->
    Marked = mod_com_kazoo_monitor:broker_returned(heard(?FS, 0, state())),
    Failed = mod_com_kazoo_monitor:resynced(?FS, {'error', 'timeout'}, 5000, syncing(?FS, Marked)),
    ?assertEqual(maps:get('resync', Marked), maps:get('resync', Failed)),
    ?assertEqual(#{}, maps:get('resyncing', Failed)).

%% a sync asked for by hand, or finishing after the server expired
a_sync_of_a_server_not_marked_changes_nothing_test() ->
    State = heard(?FS, 0, state()),
    ?assertNot(mod_com_kazoo_monitor:resync_due(?FS, 0, State)),
    ?assertEqual([], marked(mod_com_kazoo_monitor:resynced(?FS, 'ok', 0, State))).

%% a sync's process that ended without saying how it went is not a sync in
%% progress for ever: the server stays marked and can be synced again
a_sync_that_ended_without_a_word_is_forgotten_test() ->
    Marked = mod_com_kazoo_monitor:broker_returned(heard(?FS, 0, state())),
    {Pid, Ref} = PidRef = {self(), make_ref()},
    Syncing = Marked#{resyncing => #{?FS => PidRef, ?OTHER => {self(), make_ref()}}},
    Ended = mod_com_kazoo_monitor:sync_ended(Pid, Ref, 'killed', Syncing),
    ?assertEqual([?OTHER], maps:keys(maps:get('resyncing', Ended))),
    ?assertEqual([?FS], marked(Ended)).

%% a process this server watched for something else, or a sync that had
%% already said how it went
the_end_of_a_process_that_is_no_sync_changes_nothing_test() ->
    State = syncing(?FS, heard(?FS, 0, state())),
    ?assertEqual(State, mod_com_kazoo_monitor:sync_ended(self(), make_ref(), 'normal', State)).

%% a server started before the syncing kept anything in the state, running
%% this code since a hot load
a_state_from_before_the_syncing_is_taken_as_it_is_test() ->
    Old = #{zone => 'local', nodes => #{}},
    Heard = heard(?FS, 0, Old),
    ?assertEqual([], marked(Heard)),
    ?assertEqual([], marked(mod_com_kazoo_monitor:broker_returned(Old))),
    ?assertEqual([?FS], marked(mod_com_kazoo_monitor:broker_returned(Heard))),
    ?assertNot(mod_com_kazoo_monitor:resync_due(?FS, 0, Old)),
    ?assertEqual([], marked(mod_com_kazoo_monitor:resynced(?FS, 'ok', 0, Old))),
    ?assertEqual(#{}, maps:get('resyncing', mod_com_kazoo_monitor:resynced(?FS, {'error', 'timeout'}, 0, Old))),
    ?assertEqual(#{}, maps:get('resyncing', mod_com_kazoo_monitor:sync_ended(self(), make_ref(), 'killed', Old))).

syncing(Nodename, #{resyncing := Resyncing}=State) ->
    State#{resyncing => Resyncing#{Nodename => {self(), make_ref()}}}.
