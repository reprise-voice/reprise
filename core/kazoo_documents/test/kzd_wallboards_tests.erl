%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(kzd_wallboards_tests).

-include_lib("eunit/include/eunit.hrl").

%% A board saved without `metrics' shows all of them, in the schema's order.
metrics_default_test_() ->
    All = [<<"waiting">>, <<"longest_wait">>, <<"free">>, <<"on_call">>, <<"on_break">>],
    Some = [<<"free">>, <<"waiting">>],
    [?_assertEqual(All, kzd_wallboards:metrics(kz_json:new()))
    ,?_assertEqual(Some, kzd_wallboards:metrics(kzd_wallboards:set_metrics(kz_json:new(), Some)))
    ,?_assertEqual('undefined', kzd_wallboards:metrics(kz_json:new(), 'undefined'))
    ].
