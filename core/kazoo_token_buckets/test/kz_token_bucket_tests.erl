%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(kz_token_bucket_tests).

-include_lib("eunit/include/eunit.hrl").

%% An idle bucket is stopped, and the next request starts a full one. That must
%% not give back what was used of a limit by the hour.
idle_bucket_test_() ->
    [{"an idle bucket that is full stops", ?_assertNot(alive_when_idle(0))}
    ,{"one with tokens missing does not", ?_assert(alive_when_idle(2))}
    ].

alive_when_idle(Used) ->
    {'ok', Srv} = kz_token_bucket:start_link(2, 2, 'true', 'hour'),
    Ref = erlang:monitor('process', Srv),
    'true' = kz_token_bucket:consume(Srv, Used),
    'ok' = kz_token_bucket:stop_if_full(Srv),
    receive {'DOWN', Ref, 'process', Srv, 'normal'} -> 'false'
    after 200 -> not kz_token_bucket:consume(Srv, 1)
    end.
