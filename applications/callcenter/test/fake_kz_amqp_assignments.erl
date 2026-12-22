%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%% @end
%%%-----------------------------------------------------------------------------
%% `kz_amqp_assignments' for `platform_fakes'.
-module(fake_kz_amqp_assignments).

-export([find/0, find/1
        ,get_channel/1, get_channel/2
        ,release/0
        ]).

find() ->
    platform_fakes:record('kz_amqp_assignments', 'find', []),
    case platform_fakes:get('find_sequence', []) of
        [] -> assignment_for('self');
        [Result | Rest] ->
            platform_fakes:set('find_sequence', Rest),
            Result
    end.

find(ConsumerPid) ->
    platform_fakes:record('kz_amqp_assignments', 'find', [ConsumerPid]),
    assignment_for({'consumer', ConsumerPid}).

get_channel(Timeout) ->
    platform_fakes:record('kz_amqp_assignments', 'get_channel', [Timeout]),
    case platform_fakes:get('get_channel_result', 'default') of
        'default' -> assignment_for('self');
        Other -> Other
    end.

get_channel(ConsumerPid, Timeout) ->
    platform_fakes:record('kz_amqp_assignments', 'get_channel', [ConsumerPid, Timeout]),
    case platform_fakes:get({'get_channel_result', ConsumerPid}, 'default') of
        'default' -> assignment_for({'consumer', ConsumerPid});
        Other -> Other
    end.

release() ->
    platform_fakes:record('kz_amqp_assignments', 'release', []),
    'ok'.

assignment_for(Target) ->
    case platform_fakes:get({'assignment', Target}, 'default') of
        'default' ->
            Ch = platform_fakes:get('channel_pid', self()),
            {'kz_amqp_assignment', 'undefined', 'undefined', 'undefined', 'undefined', 'undefined', Ch};
        Other ->
            Other
    end.
