%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2011-2025, 2600Hz
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_config).

-export([should_permanently_delete/0
        ,released_state/0
        ,should_age/0
        ,should_force_outbound/0
        ,should_force_local_outbound/0
        ,should_force_port_in_outbound/0
        ,should_force_port_out_outbound/0
        ,should_fetch_account_from_ports/0
        ,batch_suppress_change_notice/0

        ,should_parallelize_operations/0
        ,parallel_batch_size/0
        ]).

-include("knm.hrl").

-spec should_parallelize_operations() -> boolean().
should_parallelize_operations() ->
    kapps_config:is_true(?KNM_CONFIG_CAT, <<"parallelize_operations">>, 'false').

-spec parallel_batch_size() -> pos_integer().
parallel_batch_size() ->
    kapps_config:get_pos_integer(?KNM_CONFIG_CAT, <<"parallel_batch_size">>, 100).

-spec batch_suppress_change_notice() -> boolean().
batch_suppress_change_notice() ->
    kapps_config:get_is_true(?KNM_CONFIG_CAT, <<"batch_suppress_change_notice">>, 'false').

-spec should_age() -> boolean().
should_age() ->
    kapps_config:get_is_true(?KNM_CONFIG_CAT, <<"should_age">>, 'false').

-spec should_permanently_delete() -> boolean().
should_permanently_delete() ->
    kapps_config:get_is_true(?KNM_CONFIG_CAT, <<"should_permanently_delete">>, 'false').

-spec released_state() -> kz_term:ne_binary().
released_state() ->
    kapps_config:get_ne_binary(?KNM_CONFIG_CAT, <<"released_state">>, ?NUMBER_STATE_AVAILABLE).

-spec should_force_outbound() -> boolean().
should_force_outbound() ->
    kapps_config:get_is_true(?KNM_CONFIG_CAT, <<"default_force_outbound">>, 'false').

-spec should_force_local_outbound() -> boolean().
should_force_local_outbound() ->
    kapps_config:get_is_true(?KNM_CONFIG_CAT, <<"force_local_outbound">>, 'true').

-spec should_force_port_in_outbound() -> boolean().
should_force_port_in_outbound() ->
    kapps_config:get_is_true(?KNM_CONFIG_CAT, <<"force_port_in_outbound">>, 'true').

-spec should_force_port_out_outbound() -> boolean().
should_force_port_out_outbound() ->
    kapps_config:get_is_true(?KNM_CONFIG_CAT, <<"force_port_out_outbound">>, 'true').

-spec should_fetch_account_from_ports() -> boolean().
should_fetch_account_from_ports() ->
    kapps_config:get_is_true(?KNM_CONFIG_CAT, <<"fetch_account_from_ports">>, 'true').
