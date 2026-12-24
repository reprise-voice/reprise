%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc When an account's day began.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% Like every FFI module in the release's Gleam applications this is
%%% compiled by the Gleam compiler, so: no parse transform, no Kazoo header,
%%% and every call guarded with `code:ensure_loaded/1' so the test suite runs
%%% with no release around it.
%%% @end
%%%-----------------------------------------------------------------------------
-module(callcenter_today_ffi).

-export([day_start/2]).

%% Exported for the tests, which run without `localtime'.
-export([day_start/3]).

-define(UTC, <<"Etc/UTC">>).

%% How far past midnight a day is looked for when the clocks skip midnight.
-define(STEP_S, 1800).
-define(STEPS, 6).

%%------------------------------------------------------------------------------
%% @doc The Gregorian second at which the day that `Now' falls in began where
%% the account is, and the timezone that was read in. An account with no
%% timezone has its parent's, and then the system's: `kzd_accounts:timezone/1'.
%% @end
%%------------------------------------------------------------------------------
-spec day_start(binary(), integer()) -> {integer(), binary()}.
day_start(AccountId, Now) ->
    day_start(Now, timezone(AccountId), 'localtime').

%%------------------------------------------------------------------------------
%% @doc The same in a named timezone. One nobody knows is read as UTC, and the
%% answer says so.
%% @end
%%------------------------------------------------------------------------------
-spec day_start(integer(), binary(), module()) -> {integer(), binary()}.
day_start(Now, Timezone, Localtime) ->
    Zone = binary_to_list(Timezone),
    try
        {Date, _Time} = first(Localtime:utc_to_local(calendar:gregorian_seconds_to_datetime(Now), Zone)),
        {began(calendar:date_to_gregorian_days(Date), Now, Zone, Localtime), Timezone}
    catch
        _E:_R -> {Now - Now rem 86400, ?UTC}
    end.

%% Where the clocks go back over midnight, `localtime' reads the moment they do
%% as already the next day, and says that day begins an hour later. It is still
%% the day before.
-spec began(integer(), integer(), string(), module()) -> integer().
began(Days, Now, Zone, Localtime) ->
    {'ok', From} = to_utc(Days * 86400, Zone, Localtime, ?STEPS),
    case From > Now of
        'false' -> From;
        'true' ->
            {'ok', Before} = to_utc((Days - 1) * 86400, Zone, Localtime, ?STEPS),
            Before
    end.

%% The hour the clocks go back over is answered twice, standard time first.
%% `localtime' only answers so once the clocks have gone back, so standard time
%% is the right one, which matters where they go back over midnight.
-spec first(any()) -> calendar:datetime().
first([Standard, _Dst]) -> Standard;
first({{_, _, _}, {_, _, _}}=DateTime) -> DateTime.

%% Where the clocks go forward at midnight there is no midnight, and the day
%% begins at the first time there is. Where midnight comes twice it begins at
%% the earlier one.
-spec to_utc(integer(), string(), module(), non_neg_integer()) ->
          {'ok', integer()} | 'error'.
to_utc(Local, Zone, Localtime, Steps) ->
    case Localtime:local_to_utc(calendar:gregorian_seconds_to_datetime(Local), Zone) of
        {{_, _, _}, {_, _, _}}=Utc ->
            {'ok', calendar:datetime_to_gregorian_seconds(Utc)};
        [_, _]=Both ->
            {'ok', lists:min([calendar:datetime_to_gregorian_seconds(Utc) || Utc <- Both])};
        'time_not_exists' when Steps > 0 ->
            to_utc(Local + ?STEP_S, Zone, Localtime, Steps - 1);
        _Other -> 'error'
    end.

-spec timezone(binary()) -> binary().
timezone(AccountId) ->
    case code:ensure_loaded('kzd_accounts') of
        {'error', _} -> ?UTC;
        {'module', _} ->
            try kzd_accounts:timezone(AccountId) of
                <<_, _/binary>>=Timezone -> Timezone;
                _Other -> ?UTC
            catch
                _E:_R -> ?UTC
            end
    end.
