%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Port requests that a carrier carries out through its API.
%%%
%%% <ol>
%%% <li>When a request is `submitted', its orders are drafted at the carrier, so
%%% that whoever reviews it sees what the carrier still misses.</li>
%%% <li>The reviewer has the orders submitted, which makes the request
%%% `pending'. Nothing is ordered before that.</li>
%%% <li>From then on the request follows its orders: `scheduled' with the date of
%%% the carrier, and each number in service once its order is ported. The request
%%% is `completed' with the last of them.</li>
%%% <li>What needs a person is an alert on the request, and a private comment,
%%% which is mailed to the port authority. The customer is not told.</li>
%%% </ol>
%%%
%%% This is the same for every carrier, whatever its API is like. The numbers of
%%% one request can go to several, see {@link knm_port_carriers}, and each carrier
%%% can need several orders, which {@link knm_port_drafts} sees to.
%%%
%%% What the carrier has is kept in `pvt_carrier'. Several nodes look after the
%%% same requests, so a node claims a request in the database before it changes
%%% anything here or at the carrier. A claim that a node died with runs out.
%%%
%%% The carriers can take long, so what is claimed is done in a process of its
%%% own. Whoever asked for it waits a while, and then gets the request as busy.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @see knm_gen_port_provider
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_port_orders).

%% What the request says
-export([is_ordered/1
        ,is_open/1
        ,is_busy/1
        ,ordered_numbers/1
        ,carrier_module/2
        ,public_fields/1
        ]).

%% For those who oversee it
-export([prepare/1, prepare/3
        ,submit/3
        ,cancel/3
        ,details/1
        ,add_comment/3
        ]).

%% By itself
-export([sync/0
        ,refresh/1
        ,called/2
        ]).

-ifdef(TEST).
-export([sync_request/2]).
-endif.

-export_type([error/0]).

-include("knm.hrl").
-include_lib("kazoo_numbers/include/knm_port_request.hrl").
-include_lib("kazoo_numbers/include/knm_port_order.hrl").

-define(LISTING, <<"port_requests/carrier_orders">>).

%% How long a claim lasts. The work it is for is ended before that, so that no two
%% processes ever order the same numbers. What came of it is found at the carrier.
-define(CLAIM_S, 15 * ?SECONDS_IN_MINUTE).
-define(WORK_MS, 14 * ?MILLISECONDS_IN_MINUTE).
%% How long to wait for that work. Load balancers give up after 30 seconds.
-define(WAIT_MS, 25 * ?MILLISECONDS_IN_SECOND).
%% How long to leave a request alone after something went wrong with it here.
-define(RETRY_S, 5 * ?SECONDS_IN_MINUTE).
%% How long an order is not looked at again, while its date is not near. That is
%% five minutes, and a little less so that a crawl right at that time counts.
-define(IDLE_S, 5 * ?SECONDS_IN_MINUTE - 10).
%% A number gets many calls right after it moved.
-define(REFRESH_CALLS_S, 10).
-define(SAVE_ATTEMPTS, 5).

%% Alerts about what somebody just asked for, who looks at the request then. They
%% are not mailed.
-define(ALERT_PREPARE, <<"prepare_failed">>).
-define(ALERT_NOT_SUBMITTED, <<"not_submitted">>).
-define(ALERT_SUBMIT, <<"submit_failed">>).
-define(ALERT_CANCEL, <<"cancel_failed">>).
-define(QUIET_ALERTS, [?ALERT_PREPARE, ?ALERT_NOT_SUBMITTED, ?ALERT_SUBMIT, ?ALERT_CANCEL]).

-define(SOMETHING_WRONG, <<"Something went wrong here. Try again.">>).

-type error() :: 'no_provider' | 'unknown_carrier' | 'busy' | 'nothing_to_do' | 'invalid_state' |
                 kazoo_data:data_errors() | knm_gen_port_provider:error().
-type reply() :: 'ok' | {'error', error()}.
-type return() :: {'ok', kz_json:object()} | {'error', error()}.
-type claimed_fun() :: fun((kz_json:object(), kz_json:object()) -> {reply(), kz_json:object()}).
%% The order as it is now, also when the change failed.
-type change() :: {'ok', knm_gen_port_provider:order()} | {{'error', error()}, knm_gen_port_provider:order()}.
-type event() :: {'state', kz_term:ne_binary()} | {'comment', kz_json:object()}.
-type metadata() :: knm_port_request:transition_metadata().

%%%=============================================================================
%%% What the request says
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc Whether a carrier was told to port the numbers, and was not told since
%% that it should not. Without an answer to a submission it may have the order, so
%% that counts until the carrier says.
%% @end
%%------------------------------------------------------------------------------
-spec is_ordered(kz_json:object()) -> boolean().
is_ordered(PortReq) ->
    lists:any(fun knm_port_order:is_held/1, orders(carrier(PortReq))).

%%------------------------------------------------------------------------------
%% @doc Whether something can still come of the orders.
%% @end
%%------------------------------------------------------------------------------
-spec is_open(kz_json:object()) -> boolean().
is_open(PortReq) ->
    kz_json:is_true(<<"is_open">>, carrier(PortReq)).

%%------------------------------------------------------------------------------
%% @doc Whether the carriers are being asked about it right now. What it says of
%% its orders may be out of date then.
%% @end
%%------------------------------------------------------------------------------
-spec is_busy(kz_json:object()) -> boolean().
is_busy(PortReq) ->
    is_claimed(PortReq, kz_time:now_s()).

%%------------------------------------------------------------------------------
%% @doc The numbers that carriers were told to port. They move also when they are
%% taken off the request.
%% @end
%%------------------------------------------------------------------------------
-spec ordered_numbers(kz_json:object()) -> kz_term:ne_binaries().
ordered_numbers(PortReq) ->
    knm_port_order:all_numbers([Order || Order <- orders(carrier(PortReq)), knm_port_order:is_held(Order)]).

%%------------------------------------------------------------------------------
%% @doc The carrier module of a number that this request ports in, when a carrier
%% was told to.
%% @end
%%------------------------------------------------------------------------------
-spec carrier_module(kz_json:object(), kz_term:ne_binary()) -> kz_term:api_ne_binary().
carrier_module(PortReq, Number) ->
    case [knm_port_order:provider(Order)
          || Order <- orders(carrier(PortReq)),
             knm_port_order:is_submitted(Order),
             lists:member(Number, knm_port_order:numbers(Order))
         ]
    of
        [Provider|_] -> Provider:carrier_module();
        [] -> 'undefined'
    end.

%%------------------------------------------------------------------------------
%% @doc What to show of it to those who may know the carriers. A number without a
%% carrier is ordered by hand.
%% @end
%%------------------------------------------------------------------------------
-spec public_fields(kz_json:object()) -> kz_term:api_object().
public_fields(PortReq) ->
    Carrier = carrier(PortReq),
    Orders = orders(Carrier),
    case {knm_port_carriers:choices(PortReq), Orders} of
        {[], []} -> 'undefined';
        {Choices, _} ->
            kz_json:from_list(
              [{<<"choices">>, Choices}
              ,{<<"numbers">>, public_numbers(PortReq, Carrier)}
              ,{<<"orders">>, [knm_port_order:public(Order) || Order <- knm_port_carriers:without_leftovers(PortReq, Carrier)]}
              ,{<<"alerts">>, kz_json:get_list_value(<<"alerts">>, Carrier, [])}
              ,{<<"requested_date">>, kz_json:get_integer_value(<<"requested_date">>, Carrier)}
              ,{<<"is_busy">>, is_busy(PortReq)}
              ,{<<"can_submit">>, can_submit(PortReq)}
              ,{<<"can_cancel">>, lists:any(fun knm_port_order:can_cancel/1, Orders)}
              ])
    end.

-spec public_numbers(kz_json:object(), kz_json:object()) -> kz_json:object().
public_numbers(PortReq, Carrier) ->
    Movable = movable_numbers(PortReq),
    kz_json:from_list([{Number
                       ,kz_json:from_list([{<<"carrier">>, knm_port_carriers:name(Target)}
                                          ,{<<"can_move">>, lists:member(Number, Movable)}
                                          ])
                       }
                       || {Number, Target} <- maps:to_list(knm_port_carriers:assignments(PortReq, Carrier))
                      ]).

%% The numbers that can go to another carrier. One that is ordered has to be off
%% that order first.
-spec movable_numbers(kz_json:object()) -> kz_term:ne_binaries().
movable_numbers(PortReq) ->
    Carrier = carrier(PortReq),
    case is_with_us(PortReq, Carrier) of
        'false' -> [];
        'true' ->
            Held = [Order || Order <- orders(Carrier), knm_port_order:is_held(Order)],
            knm_port_carriers:numbers(PortReq) -- knm_port_order:all_numbers(Held)
    end.

%% Whether orders can be made for the request. Without any that far on, somebody
%% submitted it by hand, maybe elsewhere.
-spec is_with_us(kz_json:object(), kz_json:object()) -> boolean().
is_with_us(PortReq, Carrier) ->
    case knm_port_request:current_state(PortReq) of
        ?PORT_SUBMITTED -> 'true';
        State when State =:= ?PORT_PENDING;
                   State =:= ?PORT_SCHEDULED ->
            orders(Carrier) =/= []
                orelse was_ordered(Carrier);
        _State -> 'false'
    end.

-spec can_submit(kz_json:object()) -> boolean().
can_submit(PortReq) ->
    Carrier = carrier(PortReq),
    is_with_us(PortReq, Carrier)
        andalso (lists:any(fun knm_port_order:can_submit/1, knm_port_carriers:without_leftovers(PortReq, Carrier))
                 orelse knm_port_carriers:waiting_numbers(PortReq, Carrier) =/= []
                ).

%%%=============================================================================
%%% For those who oversee it
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc Draft the orders, or bring the drafts in line with the request.
%% @end
%%------------------------------------------------------------------------------
-spec prepare(kz_json:object()) -> return().
prepare(PortReq) ->
    case knm_port_request:current_state(PortReq) of
        ?PORT_SUBMITTED -> with_claim(PortReq, fun knm_port_drafts:prepare/2, 'undefined');
        _State -> {'error', 'invalid_state'}
    end.

%%------------------------------------------------------------------------------
%% @doc Have the carrier of that name port these numbers, or all that can still go
%% to another. With `by_hand' no order is made for them.
%% @end
%%------------------------------------------------------------------------------
-spec prepare(kz_json:object(), kz_term:ne_binary(), kz_term:ne_binaries() | 'all') -> return().
prepare(PortReq, Name, Numbers) ->
    case can_move(movable_numbers(PortReq), Numbers)
        andalso knm_port_carriers:find(PortReq, Name)
    of
        'false' -> {'error', 'invalid_state'};
        {'error', _}=Error -> Error;
        {'ok', Target} ->
            Fun = fun(Claimed, Carrier) ->
                          Going = kz_json:delete_key(<<"is_canceled">>, knm_port_order:forget_failures(Carrier)),
                          %% without a number left to order there is just nothing to draft
                          case knm_port_drafts:prepare(Claimed, knm_port_carriers:assign(Going, Target, Numbers)) of
                              {{'error', 'nothing_to_do'}, Changed} -> {'ok', Changed};
                              Result -> Result
                          end
                  end,
            with_claim(PortReq, Fun, 'undefined')
    end.

-spec can_move(kz_term:ne_binaries(), kz_term:ne_binaries() | 'all') -> boolean().
can_move(Movable, 'all') -> Movable =/= [];
can_move(Movable, Numbers) ->
    Numbers =/= []
        andalso Numbers -- Movable =:= [].

%%------------------------------------------------------------------------------
%% @doc Have the carriers port the numbers, on that date if it is given. Orders
%% that were refused are corrected and submitted again. Nothing is submitted
%% while one of the carriers cannot be told what the request says.
%% @end
%%------------------------------------------------------------------------------
-spec submit(kz_json:object(), kz_time:api_seconds(), metadata()) -> return().
submit(PortReq, Date, Metadata) ->
    case can_submit(PortReq) of
        'false' -> {'error', 'invalid_state'};
        'true' ->
            Fun = fun(Claimed, Carrier) ->
                          Dated = maybe_set_date(knm_port_order:forget_failures(Carrier), Date),
                          submit_prepared(Claimed, knm_port_drafts:prepare_to_submit(Claimed, Dated))
                  end,
            with_claim(PortReq, Fun, Metadata)
    end.

-spec maybe_set_date(kz_json:object(), kz_time:api_seconds()) -> kz_json:object().
maybe_set_date(Carrier, 'undefined') -> Carrier;
maybe_set_date(Carrier, Date) -> kz_json:set_value(<<"requested_date">>, Date, Carrier).

%% With some carriers an order that was refused is under way again as soon as it
%% is corrected, and then there is nothing left to submit.
-spec submit_prepared(kz_json:object(), {reply(), kz_json:object()}) -> {reply(), kz_json:object()}.
submit_prepared(_PortReq, {{'error', _}, _Carrier}=Error) -> Error;
submit_prepared(PortReq, {'ok', Carrier}) ->
    Going = kz_json:delete_key(<<"is_canceled">>, Carrier),
    Leftovers = knm_port_carriers:leftovers(PortReq, Carrier),
    Filter = fun(Order) ->
                     knm_port_order:can_submit(Order)
                         andalso not lists:member(Order, Leftovers)
             end,
    case lists:any(Filter, orders(Carrier)) of
        'false' -> {'ok', Going};
        'true' ->
            change_orders('submit'
                         ,Filter
                         ,fun(Order) -> submit_order(PortReq, Carrier, Order) end
                         ,Going
                         )
    end.

%% Without an answer the order may have been submitted all the same.
-spec submit_order(kz_json:object(), kz_json:object(), knm_gen_port_provider:order()) -> change().
submit_order(PortReq, Carrier, Order) ->
    Provider = knm_port_order:provider(Order),
    Reply = case knm_port_order:is_local(Order)
                andalso knm_port_drafts:documents(PortReq)
            of
                'false' -> Provider:submit_order(Order);
                {'error', _}=Error -> Error;
                {'ok', Documents} ->
                    Provider:place_order(PortReq, Documents, knm_port_drafts:requested_date(PortReq, Carrier), Order)
            end,
    case Reply of
        {'ok', _} -> Reply;
        {'error', {Code, _}} when Code =:= 'no_response'; Code =:= 'server_error' ->
            {Reply, knm_port_order:set_uncertain(Order)};
        {'error', _} -> {Reply, Order}
    end.

%%------------------------------------------------------------------------------
%% @doc Have the carriers leave the numbers where they are. The request is canceled
%% once none of its orders is under way. Numbers that have moved by then are in
%% service and stay so.
%%
%% With the ID of an order only that one is canceled, and the request stays: its
%% numbers can go to another carrier then.
%%
%% When a submission got no answer the carrier is asked first whether it has the
%% order. What is a draft here can be under way there.
%% @end
%%------------------------------------------------------------------------------
-spec cancel(kz_json:object(), kz_term:api_ne_binary(), metadata()) -> return().
cancel(PortReq, OrderId, Metadata) ->
    Fun = fun(Claimed, Carrier) ->
                  Known = look_up_uncertain(Claimed, knm_port_order:forget_failures(Carrier)),
                  Filter = fun(Order) ->
                                   knm_port_order:can_cancel(Order)
                                       andalso is_meant(Order, OrderId, orders(Carrier))
                           end,
                  {Reply, Changed} = change_orders('cancel', Filter, fun cancel_order/1, Known),
                  case OrderId of
                      'undefined' -> {Reply, set_canceled(Changed, Reply, orders(Known))};
                      _ -> {Reply, Changed}
                  end
          end,
    with_claim(PortReq, Fun, Metadata).

%% One whose carrier does not say now stays uncertain.
-spec look_up_uncertain(kz_json:object(), kz_json:object()) -> kz_json:object().
look_up_uncertain(PortReq, Carrier) ->
    Uncertain = lists:usort([knm_port_order:provider(Order) || Order <- orders(Carrier), knm_port_order:is_uncertain(Order)]),
    Others = [Order || Order <- orders(Carrier), not lists:member(knm_port_order:provider(Order), Uncertain)],
    Latest = [latest_orders(Provider, kz_doc:id(PortReq), knm_port_order:list(Carrier, Provider)) || Provider <- Uncertain],
    knm_port_order:set_list(Carrier, Others ++ lists:append(Latest)).

%% A draft that is only kept here has another ID than the order that the carrier
%% made of it, which has its numbers.
-spec is_meant(knm_gen_port_provider:order(), kz_term:api_ne_binary(), knm_gen_port_provider:orders()) -> boolean().
is_meant(_Order, 'undefined', _Before) -> 'true';
is_meant(Order, OrderId, Before) ->
    Id = kz_doc:id(Order),
    IsNew = not lists:member(Id, [kz_doc:id(Old) || Old <- Before]),
    Wanted = lists:append([knm_port_order:numbers(Old) || Old <- Before, kz_doc:id(Old) =:= OrderId]),
    Id =:= OrderId
        orelse (IsNew
                andalso lists:any(fun(Number) -> lists:member(Number, Wanted) end, knm_port_order:numbers(Order))
               ).

%% The carriers can all refuse, and then the numbers are ported all the same. An
%% order that was canceled before says nothing about that.
-spec set_canceled(kz_json:object(), reply(), knm_gen_port_provider:orders()) -> kz_json:object().
set_canceled(Carrier, Reply, Before) ->
    IsCanceled = fun({Old, New}) ->
                         lists:member(knm_port_order:status(New), [?ORDER_CANCELING, ?ORDER_CANCELED])
                             andalso knm_port_order:status(New) =/= knm_port_order:status(Old)
                 end,
    case Reply =:= 'ok'
        orelse lists:any(IsCanceled, lists:zip(Before, orders(Carrier)))
    of
        'false' -> Carrier;
        'true' -> kz_json:set_value(<<"is_canceled">>, 'true', Carrier)
    end.

-spec cancel_order(knm_gen_port_provider:order()) -> change().
cancel_order(Order) ->
    IsUncertain = knm_port_order:is_uncertain(Order),
    Provider = knm_port_order:provider(Order),
    Reply = case {knm_port_order:is_draft(Order), knm_port_order:is_local(Order)} of
                {'true', _} when IsUncertain ->
                    {'error', {'no_response', <<"The carrier does not say whether it has this order.">>}};
                {'true', 'true'} -> 'ok';
                {'true', 'false'} -> Provider:delete_order(Order);
                {'false', _} -> Provider:cancel_order(Order)
            end,
    case Reply of
        'ok' -> {'ok', knm_port_order:set_status(Order, ?ORDER_CANCELED)};
        {'ok', _} -> Reply;
        {'error', {'not_found', _}} ->
            %% whoever cancels it was told before that the carrier does not know it
            case knm_port_order:is_missing(Order) of
                'true' -> {'ok', knm_port_order:set_status(Order, ?ORDER_CANCELED)};
                'false' -> {Reply, Order}
            end;
        {'error', _} -> {Reply, Order}
    end.

%%------------------------------------------------------------------------------
%% @doc One order that fails does not keep the others from being changed: they
%% are separate at the carrier too. The first failure is the answer. Each is also
%% kept with its order, because nobody may be waiting for the answer any more.
%% @end
%%------------------------------------------------------------------------------
-spec change_orders('submit' | 'cancel'
                   ,fun((knm_gen_port_provider:order()) -> boolean())
                   ,fun((knm_gen_port_provider:order()) -> change())
                   ,kz_json:object()
                   ) -> {reply(), kz_json:object()}.
change_orders(Action, Filter, Change, Carrier) ->
    Orders = orders(Carrier),
    case lists:any(Filter, Orders) of
        'false' -> {{'error', 'nothing_to_do'}, Carrier};
        'true' ->
            {Changed, Reply} = lists:mapfoldl(fun(Order, Reply) ->
                                                      change_order(Action, Order, Filter(Order), Change, Reply)
                                              end
                                             ,'ok'
                                             ,Orders
                                             ),
            {Reply, knm_port_order:set_list(Carrier, Changed)}
    end.

change_order(_Action, Order, 'false', _Change, Reply) -> {Order, Reply};
change_order(Action, Order, 'true', Change, Reply) ->
    case Change(Order) of
        {'ok', Changed} -> {knm_port_order:keep_known(Order, Changed), Reply};
        {{'error', Reason}=Error, Left} ->
            lager:error("carrier refused to ~s order ~s: ~p", [Action, kz_doc:id(Order), Reason]),
            {knm_port_order:set_failure(Left, Action, failure_message(Reason)), first_error(Reply, Error)}
    end.

-spec failure_message(error()) -> kz_term:ne_binary().
failure_message({'no_response', _}) -> <<"The carrier did not answer.">>;
failure_message({_Code, Message}) -> Message;
failure_message(_Reason) -> ?SOMETHING_WRONG.

first_error('ok', Error) -> Error;
first_error(Error, _) -> Error.

%%------------------------------------------------------------------------------
%% @doc The public fields, with what has to be asked of the carrier each time:
%% the dates it can do, and what it and we said about the orders.
%% @end
%%------------------------------------------------------------------------------
-spec details(kz_json:object()) -> return().
details(PortReq) ->
    case public_fields(PortReq) of
        'undefined' -> {'error', 'no_provider'};
        Fields ->
            Orders = knm_port_carriers:without_leftovers(PortReq, carrier(PortReq)),
            Setters = [{<<"orders">>, [with_comments(Order) || Order <- Orders]}
                      ,{<<"available_dates">>, available_dates(Orders)}
                      ],
            {'ok', kz_json:set_values(Setters, Fields)}
    end.

-spec with_comments(knm_gen_port_provider:order()) -> knm_gen_port_provider:order().
with_comments(Order) ->
    Provider = knm_port_order:provider(Order),
    Public = knm_port_order:public(Order),
    case knm_port_order:is_submitted(Order)
        andalso knm_port_carriers:can(Provider, 'comments', 1)
        andalso Provider:comments(Order)
    of
        {'ok', Comments} -> kz_json:set_value(<<"comments">>, Comments, Public);
        _ -> Public
    end.

%% The orders of one request are for one date, so it has to suit all of them. A
%% carrier that does not say is left out: it takes the first date it can.
-spec available_dates(knm_gen_port_provider:orders()) -> kz_json:objects().
available_dates(Orders) ->
    Open = [Order || Order <- Orders, knm_port_order:can_submit(Order)],
    Providers = lists:usort([knm_port_order:provider(Order) || Order <- Open]),
    knm_port_carriers:common_dates(
      lists:append([dates_at(Provider, [Order || Order <- Open, knm_port_order:provider(Order) =:= Provider])
                    || Provider <- Providers,
                       knm_port_carriers:can(Provider, 'available_dates', 1)
                   ])
     ).

%% The windows of each order, or none when it is not known for one of them.
-spec dates_at(module(), knm_gen_port_provider:orders()) -> [kz_json:objects()].
dates_at(Provider, Orders) ->
    Answers = [Provider:available_dates(Order) || Order <- Orders],
    Known = [Dates || {'ok', Dates} <- Answers],
    case length(Known) =:= length(Answers) of
        'true' -> Known;
        'false' -> []
    end.

-spec add_comment(kz_json:object(), kz_term:ne_binary(), kz_term:ne_binary()) -> reply().
add_comment(PortReq, OrderId, Content) ->
    case [Order || Order <- orders(carrier(PortReq)), kz_doc:id(Order) =:= OrderId] of
        [] -> {'error', 'not_found'};
        [Order|_] ->
            Provider = knm_port_order:provider(Order),
            case knm_port_carriers:can(Provider, 'add_comment', 2) of
                'true' -> Provider:add_comment(Order, Content);
                'false' -> {'error', 'nothing_to_do'}
            end
    end.

%%%=============================================================================
%%% By itself
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc Look after all requests that wait for a carrier. Runs every minute, and
%% not again before the last time is done.
%% @end
%%------------------------------------------------------------------------------
-spec sync() -> 'ok'.
sync() ->
    case try_register() of
        'false' -> lager:info("still busy with the port orders of the last time");
        'true' ->
            sync_all(kz_time:now_s()),
            'true' = unregister(?MODULE),
            'ok'
    end.

-spec try_register() -> boolean().
try_register() ->
    try register(?MODULE, self())
    catch
        'error':'badarg' -> 'false'
    end.

-spec sync_all(kz_time:gregorian_seconds()) -> 'ok'.
sync_all(Now) ->
    case kz_datamgr:get_results(?KZ_PORT_REQUESTS_DB, ?LISTING, ['include_docs']) of
        {'error', _R} -> lager:error("failed to list port requests with orders: ~p", [_R]);
        {'ok', JObjs} ->
            lists:foreach(fun(JObj) -> try_sync_request(kz_json:get_json_value(<<"doc">>, JObj), Now) end, JObjs)
    end.

%% One that goes wrong must not keep the others from being looked at.
-spec try_sync_request(kz_json:object(), kz_time:gregorian_seconds()) -> 'ok'.
try_sync_request(PortReq, Now) ->
    kz_log:put_callid(kz_doc:id(PortReq)),
    try sync_request(PortReq, Now)
    catch
        ?STACKTRACE(_E, _R, ST)
        lager:error("failed to look after port request: ~s: ~p", [_E, _R]),
        kz_log:log_stacktrace(ST)
        end.

-spec sync_request(kz_json:object(), kz_time:gregorian_seconds()) -> 'ok'.
sync_request(PortReq, Now) ->
    case next_step(PortReq, Now) of
        'none' -> 'ok';
        'prepare' -> log_failure(prepare(PortReq));
        'delete_drafts' -> log_failure(delete_drafts(PortReq));
        'refresh' ->
            set_last_look(PortReq, Now),
            refresh(PortReq)
    end.

-spec log_failure(return()) -> 'ok'.
log_failure({'ok', _}) -> 'ok';
log_failure({'error', _Reason}) -> lager:info("nothing came of it: ~p", [_Reason]).

-spec next_step(kz_json:object(), kz_time:gregorian_seconds()) -> 'none' | 'prepare' | 'delete_drafts' | 'refresh'.
next_step(PortReq, Now) ->
    Carrier = carrier(PortReq),
    Waits = is_claimed(PortReq, Now)
        orelse kz_json:get_integer_value(<<"retry_at">>, Carrier, 0) > Now
        orelse (knm_port_carriers:in_play(PortReq, Carrier) =:= []
                andalso ported_numbers(PortReq, Carrier) =:= []
               ),
    case Waits
        orelse knm_port_request:current_state(PortReq)
    of
        'true' -> 'none';
        ?PORT_SUBMITTED -> next_step_for_review(PortReq, Carrier, Now);
        State -> next_step_after_review(PortReq, Carrier, State, Now)
    end.

next_step_for_review(PortReq, Carrier, Now) ->
    case not is_ordered(PortReq)
        andalso knm_port_drafts:is_due(PortReq, Carrier)
    of
        'true' -> 'prepare';
        'false' -> refresh_if_due(PortReq, orders(Carrier), Now)
    end.

%% A request that somebody took further by hand, or canceled, leaves its drafts.
%% One that went back to the customer comes back, and then they are used. They
%% are also for use when the carrier let go of its orders.
next_step_after_review(PortReq, Carrier, State, Now) ->
    IsOrdered = is_ordered(PortReq)
        orelse ported_numbers(PortReq, Carrier) =/= [],
    IsForUse = was_ordered(Carrier)
        orelse lists:member(State, ?PORT_SUSPENDED_STATES),
    case lists:any(fun knm_port_order:is_draft/1, orders(Carrier)) of
        'true' when not IsOrdered, not IsForUse -> 'delete_drafts';
        'true' -> refresh_if_due(PortReq, orders(Carrier), Now);
        'false' when IsOrdered -> refresh_if_due(PortReq, orders(Carrier), Now);
        'false' -> 'none'
    end.

%% From a day before its date an order is looked at every minute. A number that was
%% ordered by hand can be left without an order, and still not be in service.
-spec refresh_if_due(kz_json:object(), knm_gen_port_provider:orders(), kz_time:gregorian_seconds()) -> 'refresh' | 'none'.
refresh_if_due(PortReq, Orders, Now) ->
    case (Orders =/= []
          orelse ported_numbers(PortReq, carrier(PortReq)) =/= []
         )
        andalso (lists:any(fun(Order) -> is_near(Order, Now) end, Orders)
                 orelse last_look(PortReq) + ?IDLE_S =< Now
                )
    of
        'true' -> 'refresh';
        'false' -> 'none'
    end.

%% When this node last looked. That is not worth a save of the request each time.
-spec last_look(kz_json:object()) -> kz_time:gregorian_seconds().
last_look(PortReq) ->
    case kz_cache:peek_local(?CACHE_NAME, {?MODULE, 'last_look', kz_doc:id(PortReq)}) of
        {'ok', Time} -> Time;
        {'error', 'not_found'} -> 0
    end.

-spec set_last_look(kz_json:object(), kz_time:gregorian_seconds()) -> 'ok'.
set_last_look(PortReq, Now) ->
    CacheKey = {?MODULE, 'last_look', kz_doc:id(PortReq)},
    kz_cache:store_local(?CACHE_NAME, CacheKey, Now, [{'expires', 2 * ?IDLE_S}]).

-spec is_near(knm_gen_port_provider:order(), kz_time:gregorian_seconds()) -> boolean().
is_near(Order, Now) ->
    case knm_port_order:status(Order) of
        ?ORDER_ACTIVATING -> 'true';
        ?ORDER_SCHEDULED -> kz_json:get_integer_value(<<"scheduled_date">>, Order, 0) - ?SECONDS_IN_DAY =< Now;
        _Status -> 'false'
    end.

-spec delete_drafts(kz_json:object()) -> return().
delete_drafts(PortReq) ->
    with_claim(PortReq, fun(_Claimed, Carrier) -> knm_port_drafts:delete(Carrier) end, 'undefined').

%%------------------------------------------------------------------------------
%% @doc A number of the request gets calls, which shows that it was ported, but
%% not that the others were. The carrier that has it on an order is asked. When it
%% is on none it was ordered by hand, and only that number is put in service.
%%
%% `not_ordered' says that no carrier was told to port any of them, so that the
%% whole request is with people.
%% @end
%%------------------------------------------------------------------------------
-spec called(kz_json:object(), kz_term:ne_binary()) -> 'ok' | 'not_ordered'.
called(PortReq, Number) ->
    Carrier = carrier(PortReq),
    IsOrdered = is_ordered(PortReq)
        orelse was_ordered(Carrier),
    case IsOrdered
        andalso lists:member(Number, knm_port_order:all_numbers(orders(Carrier)))
    of
        'false' when not IsOrdered -> 'not_ordered';
        'true' -> not_for_every_call({'refresh', kz_doc:id(PortReq)}, fun() -> refresh(PortReq) end);
        'false' -> not_for_every_call({'arrived', Number}, fun() -> arrived(PortReq, Number) end)
    end.

-spec not_for_every_call(tuple(), fun(() -> 'ok')) -> 'ok'.
not_for_every_call(Key, Fun) ->
    CacheKey = {?MODULE, Key},
    case kz_cache:peek_local(?CACHE_NAME, CacheKey) of
        {'ok', _} -> 'ok';
        {'error', 'not_found'} ->
            kz_cache:store_local(?CACHE_NAME, CacheKey, 'true', [{'expires', ?REFRESH_CALLS_S}]),
            Fun()
    end.

%% A request that waits for a review is not taken further by a call. The number is
%% kept with the orders until it is in service, so that a failure is tried again.
-spec arrived(kz_json:object(), kz_term:ne_binary()) -> 'ok'.
arrived(PortReq, Number) ->
    Fun = fun(_Claimed, Carrier) ->
                  {'ok', kz_json:set_value(<<"arrived">>, lists:usort([Number | arrived_numbers(Carrier)]), Carrier)}
          end,
    case lists:member(knm_port_request:current_state(PortReq), [?PORT_PENDING, ?PORT_SCHEDULED, ?PORT_REJECTED]) of
        'true' -> log_failure(with_claim(PortReq, Fun, 'undefined'));
        'false' -> 'ok'
    end.

-spec arrived_numbers(kz_json:object()) -> kz_term:ne_binaries().
arrived_numbers(Carrier) ->
    kz_json:get_list_value(<<"arrived">>, Carrier, []).

%%------------------------------------------------------------------------------
%% @doc See what the carrier has made of the orders, and follow it.
%% @end
%%------------------------------------------------------------------------------
-spec refresh(kz_json:object()) -> 'ok'.
refresh(PortReq) ->
    Carrier = carrier(PortReq),
    Latest = case is_claimed(PortReq, kz_time:now_s()) of
                 'true' -> Carrier;
                 'false' -> look_up(PortReq, Carrier)
             end,
    case is_claimed(PortReq, kz_time:now_s())
        orelse is_settled(PortReq, Carrier, Latest)
    of
        'true' -> 'ok';
        'false' ->
            Fun = fun(Claimed, _) -> {'ok', knm_port_drafts:delete_leftovers(Claimed, Latest)} end,
            log_failure(with_claim(PortReq, Fun, 'undefined'))
    end.

%% A carrier that cannot be asked now does not keep the others from being followed.
-spec look_up(kz_json:object(), kz_json:object()) -> kz_json:object().
look_up(PortReq, Carrier) ->
    Orders = [latest_orders(Provider, kz_doc:id(PortReq), knm_port_order:list(Carrier, Provider))
              || Provider <- knm_port_carriers:in_play(PortReq, Carrier)
             ],
    knm_port_order:set_list(Carrier, lists:append(Orders)).

-spec latest_orders(module(), kz_term:ne_binary(), knm_gen_port_provider:orders()) -> knm_gen_port_provider:orders().
latest_orders(Provider, PortReqId, Known) ->
    case knm_port_order:latest(Provider, PortReqId, Known) of
        {'ok', Latest} -> Latest;
        {'error', _Reason} ->
            lager:info("could not look up the orders at ~s: ~p", [Provider, _Reason]),
            Known
    end.

%%%=============================================================================
%%% Claims
%%%=============================================================================

-spec is_claimed(kz_json:object(), kz_time:gregorian_seconds()) -> boolean().
is_claimed(PortReq, Now) ->
    kz_json:get_integer_value(<<"claimed_until">>, carrier(PortReq), 0) > Now.

%%------------------------------------------------------------------------------
%% @doc Change the orders of a request while nobody else does. The request can
%% still be edited meanwhile, so what comes of it goes on the latest version.
%%
%% When it takes long the answer is the claimed request, and the work goes on. It
%% also does when whoever asked for it is gone, such as a request to our API.
%% @end
%%------------------------------------------------------------------------------
-spec with_claim(kz_json:object(), claimed_fun(), metadata() | 'undefined') -> return().
with_claim(PortReq, Fun, Metadata) ->
    Now = kz_time:now_s(),
    case is_claimed(PortReq, Now)
        orelse {knm_port_carriers:choices(PortReq), orders(carrier(PortReq))}
    of
        'true' -> {'error', 'busy'};
        {[], []} -> {'error', 'no_provider'};
        _ ->
            Carrier = kz_json:set_value(<<"claimed_until">>, Now + ?CLAIM_S, carrier(PortReq)),
            case save_doc(kzd_port_requests:set_pvt_carrier(PortReq, Carrier)) of
                {'error', 'conflict'} -> {'error', 'busy'};
                {'error', _}=Error -> Error;
                {'ok', Claimed} ->
                    Work = fun() ->
                                   {Reply, Changed} = run_claimed(Claimed, Carrier, Fun),
                                   finish(kz_doc:id(Claimed), Changed, metadata(Metadata), Reply, ?SAVE_ATTEMPTS)
                           end,
                    wait_for(Work, Claimed)
            end
    end.

-spec wait_for(fun(() -> return()), kz_json:object()) -> return().
wait_for(Work, Claimed) ->
    Prepare = worker_setup(),
    {Pid, Ref} = kz_process:spawn_monitor(fun() ->
                                                  {'ok', _} = timer:kill_after(?WORK_MS),
                                                  _ = Prepare(),
                                                  exit({'shutdown', {'done', Work()}})
                                          end
                                         ,[]
                                         ),
    receive
        {'DOWN', Ref, 'process', Pid, {'shutdown', {'done', Return}}} -> Return;
        {'DOWN', Ref, 'process', Pid, _Reason} ->
            lager:error("failed to change the orders: ~p", [_Reason]),
            {'error', {'failed', ?SOMETHING_WRONG}}
    after wait_ms() ->
            lager:info("the carriers take long, going on without waiting for them"),
            'true' = erlang:demonitor(Ref, ['flush']),
            {'ok', Claimed}
    end.

-ifdef(TEST).
%% What answers for the carriers in a test is in its process dictionary.
worker_setup() ->
    Inherited = get(),
    fun() -> [put(Key, Value) || {Key, Value} <- Inherited] end.

wait_ms() ->
    case get('claim_wait_ms') of
        'undefined' -> ?WAIT_MS;
        Time -> Time
    end.
-else.
-spec worker_setup() -> fun(() -> 'ok').
worker_setup() -> fun() -> 'ok' end.

-spec wait_ms() -> pos_integer().
wait_ms() -> ?WAIT_MS.
-endif.

-spec run_claimed(kz_json:object(), kz_json:object(), claimed_fun()) -> {reply(), kz_json:object()}.
run_claimed(PortReq, Carrier, Fun) ->
    try Fun(PortReq, Carrier)
    catch
        ?STACKTRACE(_E, _R, ST)
        lager:error("failed to change the orders: ~s: ~p", [_E, _R]),
        kz_log:log_stacktrace(ST),
        {{'error', {'failed', ?SOMETHING_WRONG}}
        ,kz_json:set_value(<<"retry_at">>, kz_time:now_s() + ?RETRY_S, Carrier)
        }
        end.

%%------------------------------------------------------------------------------
%% @doc Save the orders, end the claim, and only then tell anybody.
%% @end
%%------------------------------------------------------------------------------
-spec finish(kz_term:ne_binary(), kz_json:object(), metadata(), reply(), non_neg_integer()) -> return().
finish(_Id, _Carrier, _Metadata, _Reply, 0) ->
    lager:error("port request kept being changed while its orders were saved"),
    {'error', 'conflict'};
finish(Id, Carrier, Metadata, Reply, Attempts) ->
    case kz_datamgr:open_doc(?KZ_PORT_REQUESTS_DB, Id) of
        {'error', _}=Error -> Error;
        {'ok', PortReq} ->
            {Settled, Events} = settle(PortReq, kz_json:delete_key(<<"claimed_until">>, Carrier), Metadata),
            case save_doc(Settled) of
                {'error', 'conflict'} -> finish(Id, Carrier, Metadata, Reply, Attempts - 1);
                {'error', _}=Error -> Error;
                {'ok', Saved} ->
                    lists:foreach(fun(Event) -> publish(Saved, Metadata, Event) end, Events),
                    reply(Reply, Saved)
            end
    end.

-spec reply(reply(), kz_json:object()) -> return().
reply('ok', Saved) -> {'ok', Saved};
reply({'error', _}=Error, _Saved) -> Error.

-spec save_doc(kz_json:object()) -> {'ok', kz_json:object()} | kazoo_data:data_error().
save_doc(PortReq) ->
    kz_datamgr:save_doc(?KZ_PORT_REQUESTS_DB, PortReq).

-spec metadata(metadata() | 'undefined') -> metadata().
metadata('undefined') ->
    {'ok', MasterAccountId} = kapps_util:get_master_account_id(),
    knm_port_request:transition_metadata(MasterAccountId, 'undefined');
metadata(Metadata) -> Metadata.

%%%=============================================================================
%%% Following the orders
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc Have the request say what its orders do.
%% @end
%%------------------------------------------------------------------------------
-spec settle(kz_json:object(), kz_json:object(), metadata()) -> {kz_json:object(), [event()]}.
settle(PortReq, Carrier, Metadata) ->
    Before = kz_json:get_list_value(<<"alerts">>, carrier(PortReq), []),
    WithOrders = kzd_port_requests:set_pvt_carrier(PortReq, Carrier),
    {Ported, NotInService} = complete_ported(WithOrders, ported_numbers(WithOrders, Carrier)),
    {Moved, StateEvents} = follow(Ported, Carrier, Metadata),

    Alerts = alerts(Moved, Carrier, NotInService, kz_time:now_s()),
    {Commented, CommentEvents} = add_comments(Moved, new_alerts(Alerts, Before), Metadata),
    WasOrdered = was_ordered(Carrier)
        orelse lists:any(fun knm_port_order:is_submitted/1, orders(Carrier)),
    Arrived = [Number || Number <- arrived_numbers(Carrier), lists:member(Number, NotInService)],
    NewCarrier = kz_json:set_values([{<<"alerts">>, Alerts}
                                    ,{<<"was_ordered">>, WasOrdered}
                                    ,{<<"is_open">>, has_open_orders(Moved, Carrier)}
                                     | [{<<"arrived">>, Arrived} || Arrived =/= []]
                                    ]
                                   ,kz_json:delete_key(<<"arrived">>, Carrier)
                                   ),
    {kzd_port_requests:set_pvt_carrier(Commented, NewCarrier), StateEvents ++ CommentEvents}.

%%------------------------------------------------------------------------------
%% @doc Whether there is nothing to do about what the carrier says.
%% @end
%%------------------------------------------------------------------------------
-spec is_settled(kz_json:object(), kz_json:object(), kz_json:object()) -> boolean().
is_settled(PortReq, Carrier, Latest) ->
    are_equal(orders(Carrier), orders(Latest))
        andalso knm_port_carriers:leftovers(PortReq, Latest) =:= []
        andalso ported_numbers(PortReq, Latest) =:= []
        andalso [] =:= new_alerts(alerts(PortReq, Latest, [], kz_time:now_s())
                                 ,kz_json:get_list_value(<<"alerts">>, Carrier, [])
                                 ).

-spec are_equal(kz_json:objects(), kz_json:objects()) -> boolean().
are_equal(Before, After) when length(Before) =:= length(After) ->
    lists:all(fun({A, B}) -> kz_json:are_equal(A, B) end, lists:zip(Before, After));
are_equal(_Before, _After) -> 'false'.

%% The numbers that have moved and are not in service here yet.
-spec ported_numbers(kz_json:object(), kz_json:object()) -> kz_term:ne_binaries().
ported_numbers(PortReq, Carrier) ->
    Ported = arrived_numbers(Carrier)
        ++ lists:append([knm_port_order:numbers(Order) || Order <- orders(Carrier), knm_port_order:status(Order) =:= ?ORDER_PORTED]),
    [Number || Number <- knm_port_carriers:numbers(PortReq), lists:member(Number, Ported)].

-spec complete_ported(kz_json:object(), kz_term:ne_binaries()) -> {kz_json:object(), kz_term:ne_binaries()}.
complete_ported(PortReq, []) -> {PortReq, []};
complete_ported(PortReq, Numbers) ->
    lager:info("~b number(s) were ported, putting them in service", [length(Numbers)]),
    case knm_port_request:complete_numbers(PortReq, Numbers) of
        {'ok', Completed} -> {Completed, []};
        {'error', Completed} ->
            Left = [Number || Number <- knm_port_carriers:numbers(Completed), lists:member(Number, Numbers)],
            lager:error("failed to put ported numbers in service: ~s", [join(Left)]),
            {Completed, Left}
    end.

-spec has_open_orders(kz_json:object(), kz_json:object()) -> boolean().
has_open_orders(PortReq, Carrier) ->
    ported_numbers(PortReq, Carrier) =/= []
        orelse orders_under_way(Carrier) =/= [].

-spec orders_under_way(kz_json:object()) -> knm_gen_port_provider:orders().
orders_under_way(Carrier) ->
    [Order || Order <- orders(Carrier), not lists:member(knm_port_order:status(Order), [?ORDER_PORTED, ?ORDER_CANCELED])].

%%------------------------------------------------------------------------------
%% @doc Move the request to the state that its orders are in. It never goes back:
%% an order that is refused after it was scheduled is an alert, and whoever sees
%% to it decides whether the customer has to do something.
%% @end
%%------------------------------------------------------------------------------
-spec follow(kz_json:object(), kz_json:object(), metadata()) -> {kz_json:object(), [event()]}.
follow(PortReq, Carrier, Metadata) ->
    {Target, Date} = target(PortReq, Carrier),
    State = knm_port_request:current_state(PortReq),
    Moved = lists:foldl(fun(ToState, Acc) -> move(Acc, Metadata, ToState) end, PortReq, steps(State, Target)),
    {Dated, IsNewDate} = set_scheduled_date(Moved, Date),
    case knm_port_request:current_state(Dated) of
        State when not IsNewDate -> {Dated, []};
        NewState -> {kz_doc:set_modified(Dated, kz_time:now_s()), [{'state', NewState}]}
    end.

-spec move(kz_json:object(), metadata(), kz_term:ne_binary()) -> kz_json:object().
move(PortReq, Metadata, ToState) ->
    case knm_port_request:transition(PortReq, Metadata, ToState) of
        {'ok', Moved} -> Moved;
        {'error', _Reason} ->
            lager:error("port request could not be ~s: ~p", [ToState, _Reason]),
            PortReq
    end.

-spec target(kz_json:object(), kz_json:object()) -> {kz_term:api_ne_binary(), kz_time:api_seconds()}.
target(PortReq, Carrier) ->
    IsAccepted = lists:any(fun is_order_accepted/1, orders(Carrier)),
    case orders_under_way(Carrier) -- knm_port_carriers:leftovers(PortReq, Carrier) of
        [] -> {final_target(PortReq, Carrier, IsAccepted), 'undefined'};
        Waiting when IsAccepted -> scheduled_target(Waiting);
        _Waiting -> {'undefined', 'undefined'}
    end.

%%------------------------------------------------------------------------------
%% @doc Without an order under way it is over once all numbers have moved, or when
%% the port was canceled. What had moved before that is in service, and the
%% request is canceled with the numbers that stay where they are.
%% @end
%%------------------------------------------------------------------------------
-spec final_target(kz_json:object(), kz_json:object(), boolean()) -> kz_term:api_ne_binary().
final_target(PortReq, Carrier, IsAccepted) ->
    HasMoved = IsAccepted
        orelse not kz_json:is_empty(kzd_port_requests:pvt_ported_numbers(PortReq, kz_json:new())),
    IsCanceled = kz_json:is_true(<<"is_canceled">>, Carrier)
        andalso orders(Carrier) =/= []
        andalso ported_numbers(PortReq, Carrier) =:= [],
    case knm_port_carriers:numbers(PortReq) of
        [] when HasMoved -> ?PORT_COMPLETED;
        _Left when IsCanceled -> ?PORT_CANCELED;
        _Left when IsAccepted -> ?PORT_PENDING;
        _Left -> 'undefined'
    end.

%% One that was refused is not under way: the customer may have corrected the
%% request since, and then it waits for review like a new one.
-spec is_order_accepted(knm_gen_port_provider:order()) -> boolean().
is_order_accepted(Order) ->
    knm_port_order:is_submitted(Order)
        andalso knm_port_order:status(Order) =/= ?ORDER_EXCEPTION.

%% With several orders the first date counts: the customer has to be ready then.
-spec scheduled_target(knm_gen_port_provider:orders()) -> {kz_term:ne_binary(), kz_time:api_seconds()}.
scheduled_target(Waiting) ->
    Dates = [Date
             || Order <- Waiting,
                lists:member(knm_port_order:status(Order), [?ORDER_SCHEDULED, ?ORDER_ACTIVATING]),
                Date <- [kz_json:get_integer_value(<<"scheduled_date">>, Order)],
                Date =/= 'undefined'
            ],
    case length(Dates) =:= length(Waiting) of
        'true' -> {?PORT_SCHEDULED, lists:min(Dates)};
        'false' -> {?PORT_PENDING, 'undefined'}
    end.

%% The states in between are not skipped, so that the timeline has them.
-spec steps(kz_term:ne_binary(), kz_term:api_ne_binary()) -> kz_term:ne_binaries().
steps(State, State) -> [];
steps(State, ?PORT_CANCELED) when State =/= ?PORT_COMPLETED -> [?PORT_CANCELED];
steps(?PORT_SUBMITTED, ?PORT_PENDING) -> [?PORT_PENDING];
steps(?PORT_SUBMITTED, ?PORT_SCHEDULED) -> [?PORT_PENDING, ?PORT_SCHEDULED];
steps(?PORT_SUBMITTED, ?PORT_COMPLETED) -> [?PORT_PENDING, ?PORT_COMPLETED];
steps(?PORT_PENDING, ?PORT_SCHEDULED) -> [?PORT_SCHEDULED];
steps(State, ?PORT_COMPLETED)
  when State =:= ?PORT_PENDING;
       State =:= ?PORT_SCHEDULED;
       State =:= ?PORT_REJECTED -> [?PORT_COMPLETED];
steps(_State, _Target) -> [].

-spec set_scheduled_date(kz_json:object(), kz_time:api_seconds()) -> {kz_json:object(), boolean()}.
set_scheduled_date(PortReq, 'undefined') -> {PortReq, 'false'};
set_scheduled_date(PortReq, Date) ->
    case knm_port_request:current_state(PortReq) =:= ?PORT_SCHEDULED
        andalso kz_json:get_integer_value(<<"scheduled_date">>, PortReq) =/= Date
    of
        'true' ->
            %% that is a date somebody set by hand, and is preferred when there is one
            ByCarrier = kz_json:delete_key(<<"schedule_on">>, PortReq),
            {kz_json:set_value(<<"scheduled_date">>, Date, ByCarrier), 'true'};
        'false' -> {PortReq, 'false'}
    end.

%%%=============================================================================
%%% Alerts
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc What needs a person, as `{code, message, order_id, carrier}'.
%% @end
%%------------------------------------------------------------------------------
-spec alerts(kz_json:object(), kz_json:object(), kz_term:ne_binaries(), kz_time:gregorian_seconds()) -> kz_json:objects().
alerts(PortReq, Carrier, NotInService, Now) ->
    Orders = knm_port_carriers:without_leftovers(PortReq, Carrier),
    %% after a carrier let go of its orders, the request still waits for one
    IsOrdered = was_ordered(Carrier)
        orelse lists:any(fun knm_port_order:is_submitted/1, Orders),
    IsCanceled = kz_json:is_true(<<"is_canceled">>, Carrier),
    LetGo = lists:append([knm_port_order:numbers(Order) || Order <- Orders, knm_port_order:status(Order) =:= ?ORDER_CANCELED]),
    Waiting = [Number || {Number, _} <- knm_port_carriers:waiting_numbers(PortReq, Carrier), not lists:member(Number, LetGo)],
    [prepare_alert(Error) || Error <- kz_json:get_list_value(<<"errors">>, Carrier, [])]
        ++ [alert(<<"not_in_service">>
                 ,<<"These numbers were ported, but they could not be put in service: ", (join(NotInService))/binary>>
                 ,'undefined'
                 )
            || NotInService =/= []
           ]
        ++ lists:append([failure_alerts(Order) ++ order_alerts(Order, IsOrdered, IsCanceled, Now) || Order <- Orders])
        ++ stranger_alerts(PortReq, Orders)
        ++ unordered_alerts(Waiting, IsOrdered, IsCanceled).

-spec prepare_alert(kz_json:object()) -> kz_json:object().
prepare_alert(Error) ->
    Provider = kz_term:to_atom(kz_json:get_ne_binary_value(<<"provider">>, Error), 'true'),
    kz_json:from_list([{<<"code">>, ?ALERT_PREPARE}
                      ,{<<"message">>, kz_json:get_ne_binary_value(<<"message">>, Error)}
                      ,{<<"carrier">>, Provider:name()}
                      ]).

-spec failure_alerts(knm_gen_port_provider:order()) -> kz_json:objects().
failure_alerts(Order) ->
    case knm_port_order:failure(Order) of
        'undefined' -> [];
        {'submit', Message} -> [alert(?ALERT_SUBMIT, <<"This order could not be submitted: ", Message/binary>>, Order)];
        {'cancel', Message} -> [alert(?ALERT_CANCEL, <<"This order could not be canceled: ", Message/binary>>, Order)]
    end.

-spec order_alerts(knm_gen_port_provider:order(), boolean(), boolean(), kz_time:gregorian_seconds()) -> kz_json:objects().
order_alerts(Order, IsOrdered, IsCanceled, Now) ->
    case knm_port_order:is_missing(Order)
        orelse knm_port_order:status(Order)
    of
        'true' ->
            Message = <<"The carrier no longer finds this order. Check its account in the settings. If the carrier"
                       ," did cancel the order, cancel it here too."
                      >>,
            [alert(<<"missing">>, Message, Order)];
        ?ORDER_EXCEPTION -> problem_alerts(Order, kz_json:get_list_value(<<"problems">>, Order, []));
        ?ORDER_DRAFT when IsOrdered ->
            [alert(?ALERT_NOT_SUBMITTED, <<"This order was not submitted yet.">>, Order)];
        ?ORDER_CANCELED when not IsCanceled ->
            [alert(<<"canceled">>, <<"This order was canceled.">>, Order)];
        Status when Status =:= ?ORDER_SCHEDULED;
                    Status =:= ?ORDER_ACTIVATING ->
            Date = kz_json:get_integer_value(<<"scheduled_date">>, Order, Now),
            [alert(<<"overdue">>, <<"The date of this order has passed, and the numbers were not ported.">>, Order)
             || Date + ?SECONDS_IN_DAY < Now
            ];
        _Status -> []
    end.

problem_alerts(Order, []) ->
    [alert(<<"refused">>, <<"The carrier refused this order and did not say why.">>, Order)];
problem_alerts(Order, Problems) ->
    [alert(kz_json:get_ne_binary_value(<<"code">>, Problem, <<"refused">>)
          ,kz_json:get_ne_binary_value(<<"message">>, Problem, <<"The carrier refused this order.">>)
          ,Order
          )
     || Problem <- Problems
    ].

%% Nobody has the number once it moved, not even who it belongs to.
-spec stranger_alerts(kz_json:object(), knm_gen_port_provider:orders()) -> kz_json:objects().
stranger_alerts(PortReq, Orders) ->
    Known = knm_port_carriers:numbers(PortReq)
        ++ kz_json:get_keys(kzd_port_requests:pvt_ported_numbers(PortReq, kz_json:new())),
    [alert(<<"not_on_request">>
          ,<<"These numbers are on the order and not on the request, so they are not put in service: ", (join(Strangers))/binary>>
          ,Order
          )
     || Order <- Orders,
        knm_port_order:is_submitted(Order),
        knm_port_order:status(Order) =/= ?ORDER_CANCELING,
        Strangers <- [knm_port_order:numbers(Order) -- Known],
        Strangers =/= []
    ].

-spec unordered_alerts(kz_term:ne_binaries(), boolean(), boolean()) -> kz_json:objects().
unordered_alerts([_|_]=Numbers, 'true', 'false') ->
    [alert(<<"not_ordered">>, <<"These numbers are not on any order: ", (join(Numbers))/binary>>, 'undefined')];
unordered_alerts(_Numbers, _IsOrdered, _IsCanceled) -> [].

-spec alert(kz_term:ne_binary(), kz_term:ne_binary(), knm_gen_port_provider:order() | 'undefined') -> kz_json:object().
alert(Code, Message, 'undefined') ->
    kz_json:from_list([{<<"code">>, Code}, {<<"message">>, Message}]);
alert(Code, Message, Order) ->
    kz_json:from_list([{<<"code">>, Code}
                      ,{<<"message">>, Message}
                      ,{<<"order_id">>, kz_doc:id(Order)}
                      ,{<<"carrier">>, knm_port_carriers:name(knm_port_order:provider(Order))}
                      ]).

-spec new_alerts(kz_json:objects(), kz_json:objects()) -> kz_json:objects().
new_alerts(Alerts, Before) ->
    [Alert || Alert <- Alerts, not lists:any(fun(Old) -> kz_json:are_equal(Alert, Old) end, Before)].

-spec add_comments(kz_json:object(), kz_json:objects(), metadata()) -> {kz_json:object(), [event()]}.
add_comments(PortReq, Alerts, Metadata) ->
    Loud = [Alert
            || Alert <- Alerts,
               not lists:member(kz_json:get_ne_binary_value(<<"code">>, Alert), ?QUIET_ALERTS)
           ],
    case [alert_comment(PortReq, Alert, Metadata) || Alert <- Loud] of
        [] -> {PortReq, []};
        New ->
            Comments = kzd_port_requests:comments(PortReq, []) ++ New,
            {kzd_port_requests:set_comments(PortReq, Comments), [{'comment', Comment} || Comment <- New]}
    end.

-spec alert_comment(kz_json:object(), kz_json:object(), metadata()) -> kz_json:object().
alert_comment(PortReq, Alert, #{auth_account_id := AccountId}) ->
    Reference = order_reference(PortReq, kz_json:get_ne_binary_value(<<"order_id">>, Alert)),
    Content = <<Reference/binary, (kz_json:get_ne_binary_value(<<"message">>, Alert))/binary>>,
    kz_doc:setters(kzd_comment:new()
                  ,[{fun kzd_comment:set_content/2, Content}
                   ,{fun kzd_comment:set_author/2, comment_author(PortReq, Alert)}
                   ,{fun kzd_comment:set_account_id/2, AccountId}
                   ,{fun kzd_comment:set_timestamp/2, kz_time:now_s()}
                   ,{fun kzd_comment:set_is_private/2, 'true'}
                   ]).

%% What is not about one order is about all of them.
-spec comment_author(kz_json:object(), kz_json:object()) -> kz_term:ne_binary().
comment_author(PortReq, Alert) ->
    case kz_json:get_ne_binary_value(<<"carrier">>, Alert) of
        'undefined' ->
            Providers = knm_port_carriers:in_play(PortReq, carrier(PortReq)),
            kz_binary:join([knm_port_carriers:name(Provider) || Provider <- Providers], <<" and ">>);
        Name -> Name
    end.

-spec order_reference(kz_json:object(), kz_term:api_ne_binary()) -> binary().
order_reference(PortReq, OrderId) ->
    case [Reference
          || Order <- orders(carrier(PortReq)),
             kz_doc:id(Order) =:= OrderId,
             Reference <- [kz_json:get_ne_binary_value(<<"reference">>, Order)],
             Reference =/= 'undefined'
         ]
    of
        [Reference|_] -> <<"Order ", Reference/binary, ": ">>;
        [] -> <<>>
    end.

%%%=============================================================================
%%% Notifications
%%%=============================================================================

-spec publish(kz_json:object(), metadata(), event()) -> 'ok'.
publish(PortReq, Metadata, {'comment', Comment}) ->
    publish(PortReq, Metadata, [{<<"Comment">>, Comment}], fun kapi_notifications:publish_port_comment/1);
publish(PortReq, Metadata, {'state', State}) ->
    publish(PortReq, Metadata, [], state_publisher(State)).

-spec publish(kz_json:object(), metadata(), kz_term:proplist(), kz_amqp_worker:publish_fun()) -> 'ok'.
publish(PortReq, #{auth_account_id := AuthAccountId}, Props, Publisher) ->
    Req = [{<<"Account-ID">>, kz_doc:account_id(PortReq)}
          ,{<<"Authorized-By">>, AuthAccountId}
          ,{<<"Port-Request-ID">>, kz_doc:id(PortReq)}
          | Props ++ kz_api:default_headers(?APP_NAME, ?APP_VERSION)
          ],
    %% it is saved by now, and is not undone for want of an email
    try kapps_notify_publisher:cast(Req, Publisher)
    catch
        _E:_R -> lager:error("failed to notify about the port request: ~s: ~p", [_E, _R])
    end.

-spec state_publisher(kz_term:ne_binary()) -> kz_amqp_worker:publish_fun().
state_publisher(?PORT_PENDING) -> fun kapi_notifications:publish_port_pending/1;
state_publisher(?PORT_SCHEDULED) -> fun kapi_notifications:publish_port_scheduled/1;
state_publisher(?PORT_COMPLETED) -> fun kapi_notifications:publish_ported/1;
state_publisher(?PORT_CANCELED) -> fun kapi_notifications:publish_port_cancel/1.

%%%=============================================================================
%%% Accessors
%%%=============================================================================

-spec carrier(kz_json:object()) -> kz_json:object().
carrier(PortReq) ->
    kzd_port_requests:pvt_carrier(PortReq, kz_json:new()).

%% Whether somebody had a carrier port the numbers, whatever became of it.
-spec was_ordered(kz_json:object()) -> boolean().
was_ordered(Carrier) ->
    kz_json:is_true(<<"was_ordered">>, Carrier).

-spec orders(kz_json:object()) -> knm_gen_port_provider:orders().
orders(Carrier) ->
    knm_port_order:list(Carrier).

-spec join(kz_term:ne_binaries()) -> binary().
join(Numbers) ->
    kz_binary:join(Numbers, <<", ">>).
