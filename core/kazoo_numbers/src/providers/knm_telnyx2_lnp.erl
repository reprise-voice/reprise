%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc LNP lookups through the Telnyx API v2.
%%%
%%% Two requests make up the answer. `portability_checks' says whether Telnyx
%%% can take a number, for many numbers at once. `number_lookup' says who has
%%% the number, for one number at a time, and is billed for each.
%%%
%%% Who has a ported number is known to the NPAC only, and Telnyx passes that on
%%% to accounts it has approved as Permitted NPAC Users. The others get the
%%% carrier the number's block was first given to. Telnyx leaves the SPID empty
%%% for them, which is how `losing_carrier.is_confirmed' is told.
%%%
%%% Telnyx's `city' is not passed on as the rate center: it is where the switch
%%% is that the number routes to, which can be another city than the number's.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_telnyx2_lnp).
-behaviour(knm_gen_lnp).

-export([lookup/1]).

-include("knm.hrl").

-define(CARRIER_NAME, <<"telnyx2">>).

%% Telnyx does not document how many numbers a check can have, nor whether it
%% refuses all of them for one it does not take. A refused check is therefore
%% sent again in halves, down to the numbers at fault.
-define(NUMBERS_PER_CHECK, 100).

-define(MAX_REQUESTS, 10).

%% Someone is waiting for the answer in a form. What has not come by then is
%% left out of it.
-ifdef(TEST).
-define(LOOKUP_TIMEOUT_MS, 300).
-else.
-define(LOOKUP_TIMEOUT_MS, 15 * ?MILLISECONDS_IN_SECOND).
-endif.

-type request() :: {'check', kz_term:ne_binaries()} | {'carrier', kz_term:ne_binary()}.
-type reply() :: {'ok', kz_json:object()} | {'error', knm_telnyx2_util:failure()}.
-type replies() :: [{request(), reply()}].

%%------------------------------------------------------------------------------
%% @doc Fails only when Telnyx answered nothing at all. Otherwise a number lacks
%% what could not be found out, so that an outage does not read as a refusal.
%% @end
%%------------------------------------------------------------------------------
-spec lookup(kz_term:ne_binaries()) -> knm_gen_lnp:response().
lookup(Numbers) ->
    Requests = [{'check', Chunk} || Chunk <- chunks(Numbers)]
        ++ [{'carrier', Number} || Number <- Numbers],
    Replies = send_all(Requests),
    Errors = [Error || {_, {'error', Error}} <- Replies],
    case Errors =/= []
        andalso length(Errors) =:= length(Replies)
    of
        'true' -> {'error', failure(hd(Errors))};
        'false' ->
            lager:debug("telnyx answered ~b of ~b requests"
                       ,[length(Replies) - length(Errors), length(Replies)]
                       ),
            {'ok', kz_json:from_list([{<<"numbers">>, numbers(Numbers, Replies)}])}
    end.

-spec failure(knm_telnyx2_util:failure()) -> {atom(), kz_term:ne_binary()}.
failure({'suggestion', _}) -> {'bad_request', <<"bad_request">>};
failure({_Code, _Reason}=Failure) -> Failure.

-spec chunks(kz_term:ne_binaries()) -> [kz_term:ne_binaries()].
chunks([]) -> [];
chunks(Numbers) when length(Numbers) =< ?NUMBERS_PER_CHECK -> [Numbers];
chunks(Numbers) ->
    {Chunk, Rest} = lists:split(?NUMBERS_PER_CHECK, Numbers),
    [Chunk | chunks(Rest)].

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec numbers(kz_term:ne_binaries(), replies()) -> kz_json:object().
numbers(Numbers, Replies) ->
    Checks = maps:from_list([{knm_telnyx2_util:text(<<"phone_number">>, Result), Result}
                             || {{'check', _}, {'ok', Reply}} <- Replies,
                                Result <- kz_json:get_list_value(<<"data">>, Reply, [])
                            ]),
    Carriers = maps:from_list([{Number, Reply} || {{'carrier', Number}, {'ok', Reply}} <- Replies]),
    kz_json:from_list([{Number, number(maps:find(Number, Checks), maps:find(Number, Carriers))}
                       || Number <- Numbers
                      ]).

-spec number({'ok', kz_json:object()} | 'error', {'ok', kz_json:object()} | 'error') -> kz_json:object().
number(Check, Carrier) ->
    kz_json:from_list([{<<"carriers">>, carriers(Check)}
                      ,{<<"losing_carrier">>, losing_carrier(Carrier)}
                      ]).

-spec carriers({'ok', kz_json:object()} | 'error') -> kz_term:api_objects().
carriers('error') -> 'undefined';
carriers({'ok', Result}) ->
    case kz_json:get_value(<<"portable">>, Result) of
        Portable when is_boolean(Portable) ->
            [kz_json:from_list([{<<"name">>, ?CARRIER_NAME}
                               ,{<<"portability">>, Portable}
                               ,{<<"reason">>, knm_telnyx2_util:text(<<"not_portable_reason">>, Result)}
                               ])
            ];
        _ -> 'undefined'
    end.

-spec losing_carrier({'ok', kz_json:object()} | 'error') -> kz_term:api_object().
losing_carrier('error') -> 'undefined';
losing_carrier({'ok', Reply}) ->
    Text = fun(Key) -> knm_telnyx2_util:text([<<"data">>, <<"portability">>, Key], Reply) end,
    SPID = Text(<<"spid">>),
    case Text(<<"spid_carrier_name">>) of
        'undefined' -> 'undefined';
        Name ->
            kz_json:from_list([{<<"name">>, Name}
                              ,{<<"spid">>, SPID}
                              ,{<<"is_confirmed">>, SPID =/= 'undefined'}
                              ,{<<"is_wireless">>, is_wireless(Text(<<"line_type">>))}
                              ])
    end.

-spec is_wireless(kz_term:api_ne_binary()) -> kz_term:api_boolean().
is_wireless(<<"mobile">>) -> 'true';
is_wireless(<<"fixed line">>) -> 'false';
is_wireless(<<"voip">>) -> 'false';
is_wireless(<<"toll free">>) -> 'false';
is_wireless(_) -> 'undefined'.

%%------------------------------------------------------------------------------
%% @doc Send the requests side by side, a few at a time, until the time is up.
%% @end
%%------------------------------------------------------------------------------
-spec send_all([request()]) -> replies().
send_all(Requests) ->
    Deadline = erlang:monotonic_time('millisecond') + ?LOOKUP_TIMEOUT_MS,
    collect(#{}, Requests, Deadline, []).

-spec collect(#{reference() => {pid(), request()}}, [request()], integer(), replies()) -> replies().
collect(Sent, [], _Deadline, Replies) when map_size(Sent) =:= 0 -> Replies;
collect(Sent, [Request|Requests], Deadline, Replies) when map_size(Sent) < ?MAX_REQUESTS ->
    {Pid, Ref} = start(Request),
    collect(Sent#{Ref => {Pid, Request}}, Requests, Deadline, Replies);
collect(Sent, Requests, Deadline, Replies) ->
    Timeout = max(0, Deadline - erlang:monotonic_time('millisecond')),
    receive
        {'DOWN', Ref, 'process', _Pid, Reason} when is_map_key(Ref, Sent) ->
            {{_, Request}, Rest} = maps:take(Ref, Sent),
            Reply = reply(Reason),
            case halves(Request, Reply) of
                [] -> collect(Rest, Requests, Deadline, [{Request, Reply} | Replies]);
                Halves -> collect(Rest, Halves ++ Requests, Deadline, Replies)
            end
    after Timeout ->
            Unanswered = [stop(Ref, Job) || {Ref, Job} <- maps:to_list(Sent)] ++ Requests,
            lager:warning("telnyx left ~b request(s) unanswered", [length(Unanswered)]),
            [{Request, {'error', {'timeout', <<"timeout">>}}} || Request <- Unanswered] ++ Replies
    end.

%% @doc What to send in place of a check that was refused for what is in it.
-spec halves(request(), reply()) -> [request()].
halves({'check', [_, _ | _]=Numbers}, {'error', {Code, _}})
  when Code =:= 'bad_request';
       Code =:= 'unprocessable_entity' ->
    lager:info("telnyx refused to check ~b numbers together, trying halves", [length(Numbers)]),
    {First, Second} = lists:split(length(Numbers) div 2, Numbers),
    [{'check', First}, {'check', Second}];
halves(_Request, _Reply) -> [].

-spec reply(any()) -> reply().
reply({'reply', Reply}) -> Reply;
reply(_Crash) ->
    lager:error("telnyx request crashed: ~p", [_Crash]),
    {'error', {'failed', <<"failed">>}}.

-spec stop(reference(), {pid(), request()}) -> request().
stop(Ref, {Pid, Request}) ->
    _ = erlang:demonitor(Ref, ['flush']),
    _ = exit(Pid, 'kill'),
    Request.

-spec start(request()) -> {pid(), reference()}.
start(Request) ->
    Inherit = inherit(),
    spawn_monitor(fun() ->
                          _ = Inherit(),
                          exit({'reply', send(Request)})
                  end).

-ifdef(TEST).
%% Where a test keeps its stand-in for Telnyx.
-spec inherit() -> fun(() -> any()).
inherit() ->
    Http = get('telnyx2_http'),
    fun() -> put('telnyx2_http', Http) end.
-else.
-spec inherit() -> fun(() -> any()).
inherit() ->
    CallId = kz_log:get_callid(),
    fun() -> kz_log:put_callid(CallId) end.
-endif.

-spec send(request()) -> reply().
send({'check', Numbers}) ->
    Body = kz_json:from_list([{<<"phone_numbers">>, Numbers}]),
    knm_telnyx2_util:try_req('post', ["portability_checks"], Body);
send({'carrier', Number}) ->
    %% Without a `type' it has the portability data, and costs the least.
    knm_telnyx2_util:try_req('get', ["number_lookup", binary_to_list(kz_http_util:urlencode(Number))]).
