%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc An order at a carrier, for some of the numbers of a port request.
%%%
%%% What an order is made of is described in {@link knm_gen_port_provider}. Kept
%%% on a port request it also has
%%% <ul>
%%% <li>`provider': the module of the carrier that has it</li>
%%% <li>`is_uncertain': `true' when the carrier did not answer to a submission.
%%% The numbers may be ordered, so they are not ordered elsewhere until the
%%% carrier says.</li>
%%% <li>`is_missing': `true' when the carrier no longer knows an order that was
%%% submitted. That can also be because the settings name another account, so the
%%% order counts until a person says that it is canceled.</li>
%%% <li>`failure': why the carrier did not submit or cancel it when a person asked
%%% for that. It counts while the order is as it was then.</li>
%%% </ul>
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_port_order).

-export([list/1, list/2
        ,set_list/2
        ,all_numbers/1
        ]).
-export([status/1, set_status/2
        ,numbers/1
        ,provider/1
        ,is_draft/1
        ,is_local/1
        ,is_submitted/1
        ,is_held/1
        ,set_uncertain/1, is_uncertain/1
        ,is_missing/1
        ,set_failure/3, failure/1
        ,forget_failures/1
        ,can_submit/1
        ,can_cancel/1
        ,public/1
        ]).
-export([tag/2
        ,keep_known/2
        ,latest/3
        ]).
-export([is_transient/1
        ,timestamp/1
        ]).

-include("knm.hrl").
-include_lib("kazoo_numbers/include/knm_port_order.hrl").

-type order() :: knm_gen_port_provider:order().
-type orders() :: knm_gen_port_provider:orders().

%%%=============================================================================
%%% Those of a port request
%%%=============================================================================

-spec list(kz_json:object()) -> orders().
list(Carrier) ->
    kz_json:get_list_value(<<"orders">>, Carrier, []).

%% Those at this carrier.
-spec list(kz_json:object(), module()) -> orders().
list(Carrier, Provider) ->
    [Order || Order <- list(Carrier), provider(Order) =:= Provider].

-spec set_list(kz_json:object(), orders()) -> kz_json:object().
set_list(Carrier, Orders) ->
    kz_json:set_value(<<"orders">>, Orders, Carrier).

%% What a canceled order had is on no order.
-spec all_numbers(orders()) -> kz_term:ne_binaries().
all_numbers(Orders) ->
    lists:append([numbers(Order) || Order <- Orders, status(Order) =/= ?ORDER_CANCELED]).

%%%=============================================================================
%%% One of them
%%%=============================================================================

-spec status(order()) -> kz_term:ne_binary().
status(Order) ->
    kz_json:get_ne_binary_value(<<"status">>, Order).

-spec set_status(order(), kz_term:ne_binary()) -> order().
set_status(Order, Status) ->
    kz_json:set_value(<<"status">>, Status, kz_json:delete_keys([<<"is_uncertain">>, <<"is_missing">>, <<"failure">>], Order)).

-spec numbers(order()) -> kz_term:ne_binaries().
numbers(Order) ->
    kz_json:get_list_value(<<"numbers">>, Order, []).

%% One that was taken off the settings still finishes what it started.
-spec provider(order()) -> module().
provider(Order) ->
    kz_term:to_atom(kz_json:get_ne_binary_value(<<"provider">>, Order), 'true').

-spec is_draft(order()) -> boolean().
is_draft(Order) ->
    status(Order) =:= ?ORDER_DRAFT.

%% The carrier has no drafts, and does not know of it yet.
-spec is_local(order()) -> boolean().
is_local(Order) ->
    kz_json:is_true(<<"is_local">>, Order).

-spec is_submitted(order()) -> boolean().
is_submitted(Order) ->
    not lists:member(status(Order), [?ORDER_DRAFT, ?ORDER_CANCELED]).

%% Whether its numbers cannot go on another order.
-spec is_held(order()) -> boolean().
is_held(Order) ->
    is_submitted(Order)
        orelse is_uncertain(Order).

-spec set_uncertain(order()) -> order().
set_uncertain(Order) ->
    kz_json:set_value(<<"is_uncertain">>, 'true', Order).

-spec is_uncertain(order()) -> boolean().
is_uncertain(Order) ->
    kz_json:is_true(<<"is_uncertain">>, Order).

-spec is_missing(order()) -> boolean().
is_missing(Order) ->
    kz_json:is_true(<<"is_missing">>, Order).

-spec set_failure(order(), 'submit' | 'cancel', kz_term:ne_binary()) -> order().
set_failure(Order, Action, Message) ->
    Failure = kz_json:from_list([{<<"action">>, kz_term:to_binary(Action)}
                                ,{<<"message">>, Message}
                                ,{<<"status">>, status(Order)}
                                ]),
    kz_json:set_value(<<"failure">>, Failure, Order).

-spec failure(order()) -> {'submit' | 'cancel', kz_term:ne_binary()} | 'undefined'.
failure(Order) ->
    Message = kz_json:get_ne_binary_value([<<"failure">>, <<"message">>], Order),
    case kz_json:get_ne_binary_value([<<"failure">>, <<"status">>], Order) =:= status(Order)
        andalso kz_json:get_ne_binary_value([<<"failure">>, <<"action">>], Order)
    of
        <<"submit">> -> {'submit', Message};
        <<"cancel">> -> {'cancel', Message};
        _ -> 'undefined'
    end.

%% When a person has the carriers do something, what failed before is over.
-spec forget_failures(kz_json:object()) -> kz_json:object().
forget_failures(Carrier) ->
    set_list(Carrier, [kz_json:delete_key(<<"failure">>, Order) || Order <- list(Carrier)]).

-spec can_submit(order()) -> boolean().
can_submit(Order) ->
    lists:member(status(Order), [?ORDER_DRAFT, ?ORDER_EXCEPTION]).

-spec can_cancel(order()) -> boolean().
can_cancel(Order) ->
    is_missing(Order)
        orelse lists:member(status(Order), [?ORDER_DRAFT, ?ORDER_SUBMITTED, ?ORDER_EXCEPTION, ?ORDER_SCHEDULED]).

%% With the name of the carrier, and without what is only for its module.
-spec public(order()) -> order().
public(Order) ->
    Provider = provider(Order),
    kz_json:set_values([{<<"carrier">>, Provider:name()}
                       ,{<<"can_comment">>, knm_port_carriers:can(Provider, 'add_comment', 2)}
                       ]
                      ,kz_json:delete_keys([<<"provider">>, <<"provider_data">>, <<"is_missing">>, <<"failure">>], Order)
                      ).

%%%=============================================================================
%%% What the carrier says
%%%=============================================================================

-spec tag(module(), orders()) -> orders().
tag(Provider, Orders) ->
    [kz_json:set_value(<<"provider">>, kz_term:to_binary(Provider), Order) || Order <- Orders].

%% Not every reply about an order says all of it.
-spec keep_known(order(), order()) -> order().
keep_known(Order, Latest) ->
    Keys = [<<"numbers">>, <<"provider">>, <<"provider_data">>
           | [<<"missing">> || can_submit(Latest)] ++ [<<"failure">> || status(Latest) =:= status(Order)]
           ],
    kz_json:insert_values([{Key, Value}
                           || Key <- Keys,
                              Value <- [kz_json:get_value(Key, Order)],
                              Value =/= 'undefined'
                          ]
                         ,Latest
                         ).

%%------------------------------------------------------------------------------
%% @doc All orders of the request that the carrier has. It can make more of them
%% later on, by splitting one.
%% @end
%%------------------------------------------------------------------------------
-spec latest(module(), kz_term:ne_binary(), orders()) ->
          {'ok', orders()} | {'error', knm_gen_port_provider:error()}.
latest(Provider, PortReqId, Known) ->
    case Provider:find_orders(PortReqId) of
        {'error', _}=Error -> Error;
        {'ok', Found} ->
            FoundIds = [kz_doc:id(Order) || Order <- Found],
            KnownIds = [kz_doc:id(Order) || Order <- Known],
            Latest = [latest_order(Provider, Order, lists:member(kz_doc:id(Order), FoundIds), Found)
                      || Order <- Known,
                         not is_draft_gone(Provider, Order, Found)
                     ],
            New = [Order
                   || Order <- Found,
                      not lists:member(kz_doc:id(Order), KnownIds),
                      status(Order) =/= ?ORDER_CANCELED
                  ],
            {'ok', Latest ++ tag(Provider, New)}
    end.

%% A draft that is gone was never an order, so nothing is wrong. One that is only
%% kept here is gone when the carrier has an order for its numbers: that was
%% placed, and the answer was lost.
-spec is_draft_gone(module(), order(), orders()) -> boolean().
is_draft_gone(Provider, Order, Found) ->
    case is_draft(Order)
        andalso is_local(Order)
    of
        'true' ->
            Placed = all_numbers(Found),
            lists:any(fun(Number) -> lists:member(Number, Placed) end, numbers(Order));
        'false' ->
            is_draft(Order)
                andalso not lists:member(kz_doc:id(Order), [kz_doc:id(Other) || Other <- Found])
                andalso is_not_found(Provider:fetch_order(kz_doc:id(Order)))
    end.

is_not_found({'error', {'not_found', _}}) -> 'true';
is_not_found(_Reply) -> 'false'.

-spec latest_order(module(), order(), boolean(), orders()) -> order().
latest_order(_Provider, Order, 'true', Found) ->
    [Latest|_] = [Latest || Latest <- Found, kz_doc:id(Latest) =:= kz_doc:id(Order)],
    keep_known(Order, Latest);
latest_order(Provider, Order, 'false', _Found) ->
    case status(Order) =:= ?ORDER_CANCELED
        orelse is_local(Order)
        orelse Provider:fetch_order(kz_doc:id(Order))
    of
        %% the carrier just said that it has no order for it
        'true' -> kz_json:delete_key(<<"is_uncertain">>, Order);
        {'ok', Latest} -> keep_known(Order, Latest);
        {'error', {'not_found', _}} -> not_known(Order, status(Order));
        {'error', _Reason} ->
            lager:info("could not look up order ~s: ~p", [kz_doc:id(Order), _Reason]),
            Order
    end.

%% With the wrong account in the settings a carrier knows none of the orders, and
%% carries them out all the same.
-spec not_known(order(), kz_term:ne_binary()) -> order().
not_known(Order, ?ORDER_CANCELING) -> set_status(Order, ?ORDER_CANCELED);
not_known(Order, ?ORDER_PORTED) -> Order;
not_known(Order, _Status) ->
    lager:error("the carrier does not know order ~s", [kz_doc:id(Order)]),
    kz_json:set_value(<<"is_missing">>, 'true', Order).

%%------------------------------------------------------------------------------
%% @doc Whether the request is not at fault, and trying again can help.
%% @end
%%------------------------------------------------------------------------------
-spec is_transient(atom()) -> boolean().
is_transient(Reason) ->
    lists:member(Reason, ['no_response', 'server_error', 'too_many_requests', 'unauthenticated', 'datastore']).

%%------------------------------------------------------------------------------
%% @doc A time as carriers write it, with or without fractions of a second, or
%% only the day.
%% @end
%%------------------------------------------------------------------------------
-spec timestamp(kz_term:api_binary()) -> kz_time:api_seconds().
timestamp('undefined') -> 'undefined';
timestamp(<<Day:10/binary>>) -> timestamp(<<Day/binary, "T00:00:00Z">>);
timestamp(<<Day:10/binary, "Z">>) -> timestamp(Day);
timestamp(Text) ->
    Whole = re:replace(Text, <<"\\.[0-9]+">>, <<>>, [{'return', 'binary'}]),
    %% also "+0000", which is not RFC 3339
    Zoned = re:replace(Whole, <<"([+-][0-9]{2})([0-9]{2})$">>, <<"\\1:\\2">>, [{'return', 'binary'}]),
    try calendar:rfc3339_to_system_time(binary_to_list(Zoned)) of
        Seconds -> Seconds + ?UNIX_EPOCH_IN_GREGORIAN
    catch
        _E:_R ->
            lager:warning("the carrier sent a time that cannot be read: ~s", [Text]),
            'undefined'
    end.
