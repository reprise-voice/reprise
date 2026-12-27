%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc A carrier for the tests of {@link knm_port_orders} that is as unlike
%%% Telnyx as its interface allows. It goes by what Bandwidth documents:
%%% <ul>
%%% <li>an order takes numbers of one losing carrier, and it is up to us to
%%% divide them</li>
%%% <li>a draft goes by itself when nobody touches it for a while</li>
%%% <li>to correct an order that was refused is to submit it again</li>
%%% <li>each order has dates of its own</li>
%%% </ul>
%%% With the flag `no_drafts' it only takes orders that are to be carried out.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_other_port).
-behaviour(knm_gen_port_provider).

-export([name/0
        ,carrier_module/0
        ,find_orders/1
        ,fetch_order/1
        ,create_orders/2
        ,update_orders/4
        ,submit_order/1
        ,place_order/4
        ,cancel_order/1
        ,delete_order/1
        ,available_dates/1
        ]).
%% For the tests
-export([start/0, stop/0, flag/2, orders/0, says/2, says/3, calls/1]).

-include("../src/knm.hrl").
-include("../include/knm_port_order.hrl").

name() -> <<"Bandwidth">>.
carrier_module() -> <<"knm_bandwidth2">>.

find_orders(PortReqId) ->
    log('find', PortReqId),
    case flag('down') of
        'true' -> {'error', {'no_response', <<"timeout">>}};
        'false' -> {'ok', [to_order(Order) || #{reference := Reference}=Order <- orders(), Reference =:= PortReqId]}
    end.

fetch_order(Id) ->
    case [Order || #{id := OrderId}=Order <- orders(), OrderId =:= Id] of
        [Order] -> {'ok', to_order(Order)};
        [] -> {'error', {'not_found', <<"The order was not found">>}}
    end.

create_orders(PortReq, Numbers) ->
    log('create', Numbers),
    Groups = [Group || Group <- [[N || N <- Numbers, is_local_number(N)], [N || N <- Numbers, not is_local_number(N)]], Group =/= []],
    case flag('no_drafts') of
        'true' -> {'ok', [local_draft(Group) || Group <- Groups]};
        'false' -> {'ok', [to_order(new(PortReq, Group, <<"DRAFT">>)) || Group <- Groups]}
    end.

is_local_number(<<"+1415", _/binary>>) -> 'true';
is_local_number(_) -> 'false'.

local_draft([First|_]=Numbers) ->
    kz_json:from_list([{<<"id">>, <<"draft-", First/binary>>}
                      ,{<<"status">>, ?ORDER_DRAFT}
                      ,{<<"numbers">>, Numbers}
                      ,{<<"is_local">>, 'true'}
                      ]).

update_orders(_PortReq, _Documents, _Date, Orders) ->
    {'ok', [update(kz_doc:id(Order), Order) || Order <- Orders]}.

update(Id, Order) ->
    log('update', Id),
    case fetch_order(Id) of
        {'error', _} -> kz_json:set_value(<<"missing">>, [], Order);
        {'ok', Known} ->
            _ = kz_json:get_value(<<"status">>, Known) =:= ?ORDER_EXCEPTION
                andalso says(Id, <<"SUBMITTED">>),
            {'ok', Updated} = fetch_order(Id),
            Updated
    end.

submit_order(Order) ->
    log('submit', kz_doc:id(Order)),
    case fetch_order(kz_doc:id(Order)) of
        {'error', _}=Error -> Error;
        {'ok', _} ->
            says(kz_doc:id(Order), <<"SUBMITTED">>),
            fetch_order(kz_doc:id(Order))
    end.

place_order(PortReq, Documents, Date, Order) ->
    log('place', {maps:keys(Documents), Date}),
    Placed = to_order(new(PortReq, kz_json:get_value(<<"numbers">>, Order), <<"SUBMITTED">>)),
    case flag('lose_answer') of
        'true' -> {'error', {'no_response', <<"timeout">>}};
        'false' -> {'ok', Placed}
    end.

cancel_order(Order) ->
    says(kz_doc:id(Order), <<"REQUESTED_CANCEL">>),
    fetch_order(kz_doc:id(Order)).

delete_order(Order) ->
    'true' = ets:delete(?MODULE, {'order', kz_doc:id(Order)}),
    'ok'.

available_dates(Order) ->
    case flag({'dates', hd(kz_json:get_value(<<"numbers">>, Order))}) of
        'false' -> {'error', {'not_found', <<"Not for this account">>}};
        Dates -> {'ok', [kz_json:from_list([{<<"start">>, Start}, {<<"end">>, End}]) || {Start, End} <- Dates]}
    end.

new(PortReq, Numbers, State) ->
    Id = <<"bw-", (integer_to_binary(erlang:unique_integer(['monotonic', 'positive']) + 1000000000))/binary>>,
    Order = #{id => Id, reference => kz_doc:id(PortReq), state => State, numbers => Numbers, date => 'undefined'},
    'true' = ets:insert(?MODULE, {{'order', Id}, Order}),
    Order.

to_order(#{id := Id, state := State, numbers := Numbers, date := Date}) ->
    Status = status(State),
    Problems = [kz_json:from_list([{<<"code">>, <<"7205">>}, {<<"message">>, <<"Wrong account number">>}])
                || Status =:= ?ORDER_EXCEPTION
               ],
    kz_json:from_list([{<<"id">>, Id}
                      ,{<<"reference">>, Id}
                      ,{<<"status">>, Status}
                      ,{<<"numbers">>, Numbers}
                      ,{<<"scheduled_date">>, Date}
                      ,{<<"problems">>, Problems}
                      ]).

status(<<"DRAFT">>) -> ?ORDER_DRAFT;
status(<<"SUBMITTED">>) -> ?ORDER_SUBMITTED;
status(<<"EXCEPTION">>) -> ?ORDER_EXCEPTION;
status(<<"FOC">>) -> ?ORDER_SCHEDULED;
status(<<"COMPLETE">>) -> ?ORDER_PORTED;
status(<<"REQUESTED_CANCEL">>) -> ?ORDER_CANCELING;
status(<<"CANCELLED">>) -> ?ORDER_CANCELED.

%%% For the tests

start() ->
    ets:new(?MODULE, ['named_table', 'public', 'ordered_set']).

stop() ->
    ets:delete(?MODULE).

flag(Key) ->
    case ets:lookup(?MODULE, {'flag', Key}) of
        [{_, Value}] -> Value;
        [] -> 'false'
    end.

flag(Key, Value) ->
    ets:insert(?MODULE, {{'flag', Key}, Value}).

orders() ->
    [Order || {{'order', _}, Order} <- ets:tab2list(?MODULE)].

says(Id, State) ->
    says(Id, State, 'undefined').

says(Id, State, Date) ->
    [{Key, Order}] = ets:lookup(?MODULE, {'order', Id}),
    'true' = ets:insert(?MODULE, {Key, Order#{state => State, date => Date}}).

log(Call, Argument) ->
    ets:insert(?MODULE, {{'call', erlang:unique_integer(['monotonic'])}, Call, Argument}).

calls(Call) ->
    [Argument || {{'call', _}, Name, Argument} <- ets:tab2list(?MODULE), Name =:= Call].
