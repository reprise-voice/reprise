%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%% @end
%%%-----------------------------------------------------------------------------
%% `kz_amqp_channel' for `platform_fakes'.
-module(fake_kz_amqp_channel).

-export([publish_on/3
        ,remove_consumer_channel/0
        ]).

publish_on(Channel, BasicPub, AmqpMsg) ->
    platform_fakes:record('kz_amqp_channel', 'publish_on', [Channel, BasicPub, AmqpMsg]),
    platform_fakes:get('publish_on_result', 'ok').

remove_consumer_channel() ->
    _ = put('$kz_amqp_consumer_channel', 'undefined'),
    platform_fakes:record('kz_amqp_channel', 'remove_consumer_channel', []),
    'ok'.
