%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%% @end
%%%-----------------------------------------------------------------------------
%% When a day begins. This module stands in for `localtime', which the suite
%% does not have: `utc_to_local/2' and `local_to_utc/2' answer what the real
%% one does for the times asked here.
-module(callcenter_today_ffi_tests).

-export([utc_to_local/2, local_to_utc/2]).

-include_lib("eunit/include/eunit.hrl").

%% An ordinary day.
utc_to_local({{2026,12,24},{3,0,0}}, "America/New_York") -> {{2026,12,23},{22,0,0}};
%% The clocks went forward at midnight.
utc_to_local({{2026,3,8},{16,0,0}}, "America/Havana") -> {{2026,3,8},{12,0,0}};
%% The clocks went back from 01:00 to midnight.
utc_to_local({{2026,11,1},{5,30,0}}, "America/Havana") -> [{{2026,11,1},{0,30,0}}, {{2026,11,1},{1,30,0}}];
%% The clocks went back from midnight to 23:00, so it is still the 21st.
utc_to_local({{2026,3,22},{3,30,0}}, "America/Asuncion") -> {{2026,3,22},{0,30,0}};
utc_to_local(_, _) -> {'error', 'unknown_tz'}.

local_to_utc({{2026,12,23},{0,0,0}}, "America/New_York") -> {{2026,12,23},{5,0,0}};
local_to_utc({{2026,3,8},{0,_,0}}, "America/Havana") -> 'time_not_exists';
local_to_utc({{2026,3,8},{1,0,0}}, "America/Havana") -> {{2026,3,8},{5,0,0}};
local_to_utc({{2026,11,1},{0,0,0}}, "America/Havana") -> [{{2026,11,1},{5,0,0}}, {{2026,11,1},{4,0,0}}];
local_to_utc({{2026,3,21},{0,0,0}}, "America/Asuncion") -> {{2026,3,21},{3,0,0}};
local_to_utc({{2026,3,22},{0,0,0}}, "America/Asuncion") -> {{2026,3,22},{4,0,0}}.

day_start_test_() ->
    [{Title, ?_assertEqual({secs(From), Zone}, start(Now, Zone))}
     || {Title, Now, Zone, From} <-
            [{"an ordinary day", {{2026,12,24},{3,0,0}}, <<"America/New_York">>, {{2026,12,23},{5,0,0}}}
            ,{"a day with no midnight", {{2026,3,8},{16,0,0}}, <<"America/Havana">>, {{2026,3,8},{5,0,0}}}
            ,{"a day with two midnights", {{2026,11,1},{5,30,0}}, <<"America/Havana">>, {{2026,11,1},{4,0,0}}}
            ,{"the hour before midnight, again", {{2026,3,22},{3,30,0}}, <<"America/Asuncion">>, {{2026,3,21},{3,0,0}}}
            ]
    ].

%% The answer names the timezone it was made in.
a_timezone_nobody_knows_is_utc_test() ->
    ?assertEqual({secs({{2026,12,24},{0,0,0}}), <<"Etc/UTC">>}
                ,start({{2026,12,24},{3,0,0}}, <<"Mars/Olympus">>)
                ).

%% Outside a release there is no account to ask.
no_platform_is_utc_test() ->
    ?assertEqual({secs({{2026,12,24},{0,0,0}}), <<"Etc/UTC">>}
                ,callcenter_today_ffi:day_start(<<"4b1f0c2d7e8a9b0c1d2e3f4051627384">>, secs({{2026,12,24},{3,0,0}}))
                ).

start(Now, Zone) -> callcenter_today_ffi:day_start(secs(Now), Zone, ?MODULE).

secs(DateTime) -> calendar:datetime_to_gregorian_seconds(DateTime).
