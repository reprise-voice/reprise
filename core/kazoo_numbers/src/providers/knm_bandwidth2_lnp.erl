%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc LNP lookups through the Bandwidth API v2.
%%%
%%% One request says which numbers Bandwidth can take, who has them and where
%%% they are. It is the check that {@link knm_bandwidth2_port} drafts its orders
%%% with, so a number that passes here is not refused there.
%%%
%%% Who has a number that Bandwidth cannot take is not in the answer, nor is
%%% whether a carrier is wireless.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_bandwidth2_lnp).
-behaviour(knm_gen_lnp).

-export([lookup/1]).

-include("knm.hrl").

-define(CARRIER_NAME, <<"bandwidth2">>).

%% Someone is waiting for the answer in a form.
-ifdef(TEST).
-define(LOOKUP_TIMEOUT_MS, 300).
-else.
-define(LOOKUP_TIMEOUT_MS, 15 * ?MILLISECONDS_IN_SECOND).
-endif.

-type reply() :: {'ok', kz_json:object()} | {'error', knm_bandwidth2_util:failure()}.

%%------------------------------------------------------------------------------
%% @doc Fails only when Bandwidth answered nothing at all. Otherwise a number
%% lacks what could not be found out, so that an outage does not read as a
%% refusal.
%% @end
%%------------------------------------------------------------------------------
-spec lookup(kz_term:ne_binaries()) -> knm_gen_lnp:response().
lookup([]) -> found([], []);
lookup(Numbers) ->
    Replies = check(Numbers, erlang:monotonic_time('millisecond') + ?LOOKUP_TIMEOUT_MS),
    case [Reply || {'ok', Reply} <- Replies] of
        [] -> hd(Replies);
        Answers -> found(Numbers, Answers)
    end.

-spec found(kz_term:ne_binaries(), kz_json:objects()) -> knm_gen_lnp:response().
found(Numbers, Answers) ->
    Known = maps:from_list(lists:flatmap(fun known/1, Answers)),
    JObj = kz_json:from_list([{Number, maps:get(Number, Known, kz_json:new())} || Number <- Numbers]),
    {'ok', kz_json:from_list([{<<"numbers">>, JObj}])}.

%%------------------------------------------------------------------------------
%% @doc Bandwidth has a limit to how many numbers a check can have, and does not
%% document it. A refused check is therefore sent again in halves.
%% @end
%%------------------------------------------------------------------------------
-spec check(kz_term:ne_binaries(), integer()) -> [reply()].
check(Numbers, Deadline) ->
    case send(Numbers, Deadline - erlang:monotonic_time('millisecond')) of
        {'error', {'bad_request', _}} when length(Numbers) > 1 ->
            lager:info("bandwidth refused to check ~b numbers together, trying halves", [length(Numbers)]),
            {First, Second} = lists:split(length(Numbers) div 2, Numbers),
            check(First, Deadline) ++ check(Second, Deadline);
        Reply -> [Reply]
    end.

-spec send(kz_term:ne_binaries(), integer()) -> reply().
send(Numbers, TimeLeft) when TimeLeft > 0 ->
    Body = kz_json:from_list([{<<"phoneNumbers">>, Numbers}]),
    case kz_process:runs_in(TimeLeft, fun knm_bandwidth2_util:json/3, ['post', "porting/portability/phoneNumbers", Body]) of
        {'ok', Reply} -> Reply;
        'timeout' -> timed_out(Numbers)
    end;
send(Numbers, _TimeLeft) -> timed_out(Numbers).

-spec timed_out(kz_term:ne_binaries()) -> reply().
timed_out(Numbers) ->
    lager:warning("bandwidth did not check ~b number(s) in time", [length(Numbers)]),
    {'error', {'timeout', <<"Bandwidth did not answer in time.">>}}.

%%------------------------------------------------------------------------------
%% @doc Numbers that can be ported together come as a group.
%% @end
%%------------------------------------------------------------------------------
-spec known(kz_json:object()) -> [{kz_term:ne_binary(), kz_json:object()}].
known(Answer) ->
    List = fun(Key) -> kz_json:get_list_value([<<"data">>, Key], Answer, []) end,
    [{Number, portable(Group)}
     || Group <- List(<<"portablePhoneNumbers">>),
        Number <- kz_json:get_list_value(<<"phoneNumbers">>, Group, [])
    ]
        ++ [{kz_json:get_ne_binary_value(<<"phoneNumber">>, Item), not_portable(Item)}
            || Item <- List(<<"nonPortablePhoneNumbers">>)
           ].

-spec portable(kz_json:object()) -> kz_json:object().
portable(Group) ->
    kz_json:from_list([{<<"carriers">>, [carrier('true', 'undefined')]}
                      ,{<<"losing_carrier">>, part(<<"losingCarrier">>, [<<"name">>, <<"spid">>], Group)}
                      ,{<<"rate_center">>, part(<<"rateCenter">>, [<<"name">>, <<"state">>, <<"lata">>, <<"tier">>], Group)}
                      ]).

-spec not_portable(kz_json:object()) -> kz_json:object().
not_portable(Item) ->
    Reason = case kz_json:get_list_value(<<"reasons">>, Item, []) of
                 [] -> 'undefined';
                 Reasons -> kz_binary:join(Reasons, <<", ">>)
             end,
    kz_json:from_list([{<<"carriers">>, [carrier('false', Reason)]}]).

-spec carrier(boolean(), kz_term:api_ne_binary()) -> kz_json:object().
carrier(IsPortable, Reason) ->
    kz_json:from_list([{<<"name">>, ?CARRIER_NAME}
                      ,{<<"portability">>, IsPortable}
                      ,{<<"reason">>, Reason}
                      ]).

%% Toll-free numbers have neither a losing carrier nor a rate center. A tier is
%% a number there, and text here.
-spec part(kz_json:key(), kz_json:keys(), kz_json:object()) -> kz_term:api_object().
part(Key, Fields, Group) ->
    Values = [{Field, kz_json:get_ne_binary_value([Key, Field], Group)} || Field <- Fields],
    case props:filter_undefined(Values) of
        [] -> 'undefined';
        Known -> kz_json:from_list(Known)
    end.
