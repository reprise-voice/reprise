%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Which carrier each number of a port request goes to.
%%%
%%% `port_providers' in `number_manager' lists the modules that port numbers
%%% through the API of a carrier. These decide, in this order:
%%% <ol>
%%% <li>a number that is ordered stays with the carrier that has the order</li>
%%% <li>`assigned' in `pvt_carrier' has what an admin chose for a number</li>
%%% <li>`chosen' there is what an admin chose for the request</li>
%%% <li>`winning_carrier' is what the request names</li>
%%% <li>the first in the list</li>
%%% </ol>
%%% A number can also be `by_hand': somebody orders it from a carrier that has no
%%% module here. That is so for all when the request names such a carrier.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @see knm_gen_port_provider
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_port_carriers).

-export([assignments/2
        ,in_play/2
        ,numbers/1
        ,waiting_numbers/2
        ,leftovers/2
        ,without_leftovers/2
        ,assign/3
        ,find/2
        ,choices/1
        ,name/1
        ,can/3
        ]).
-export([first_date/2
        ,common_dates/1
        ]).

-include("knm.hrl").

-export_type([target/0]).

%% Where a number goes.
-type target() :: module() | 'by_hand'.
-type assignments() :: #{kz_term:ne_binary() => target()}.

-define(BY_HAND, <<"by_hand">>).

%%------------------------------------------------------------------------------
%% @doc Where each number of the request goes. `Carrier' is its `pvt_carrier', or
%% what that is about to be.
%% @end
%%------------------------------------------------------------------------------
-spec assignments(kz_json:object(), kz_json:object()) -> assignments().
assignments(PortReq, Carrier) ->
    Providers = providers(PortReq),
    Default = default(PortReq, Carrier, Providers),
    Held = maps:from_list([{Number, knm_port_order:provider(Order)}
                           || Order <- knm_port_order:list(Carrier),
                              knm_port_order:is_held(Order),
                              Number <- knm_port_order:numbers(Order)
                          ]),
    Assigned = kz_json:get_json_value(<<"assigned">>, Carrier, kz_json:new()),
    maps:from_list([{Number
                    ,case Held of
                         #{Number := Provider} -> Provider;
                         #{} -> target(kz_json:get_ne_binary_value(Number, Assigned), Providers, Default)
                     end
                    }
                    || Number <- numbers(PortReq)
                   ]).

-spec default(kz_json:object(), kz_json:object(), [module()]) -> target().
default(_PortReq, _Carrier, []) -> 'by_hand';
default(PortReq, Carrier, [First|_]=Providers) ->
    Named = case winning_carrier(PortReq) of
                'undefined' -> First;
                Name -> hd([Provider || Provider <- Providers, is_called(Provider, Name)] ++ ['by_hand'])
            end,
    target(kz_json:get_ne_binary_value(<<"chosen">>, Carrier), Providers, Named).

%% What was chosen no longer counts when that provider was taken off the list.
-spec target(kz_term:api_ne_binary(), [module()], target()) -> target().
target(?BY_HAND, _Providers, _Default) -> 'by_hand';
target(Chosen, Providers, Default) ->
    hd([Provider || Provider <- Providers, kz_term:to_binary(Provider) =:= Chosen] ++ [Default]).

%%------------------------------------------------------------------------------
%% @doc The carriers that have an order of this request, or will get one.
%% @end
%%------------------------------------------------------------------------------
-spec in_play(kz_json:object(), kz_json:object()) -> [module()].
in_play(PortReq, Carrier) ->
    WithOrders = [knm_port_order:provider(Order) || Order <- knm_port_order:list(Carrier)],
    Assigned = maps:values(assignments(PortReq, Carrier)),
    [Provider
     || Provider <- lists:uniq(WithOrders ++ providers(PortReq)),
        lists:member(Provider, WithOrders)
            orelse lists:member(Provider, Assigned)
    ].

-spec numbers(kz_json:object()) -> kz_term:ne_binaries().
numbers(PortReq) ->
    kz_json:get_keys(kzd_port_requests:numbers(PortReq, kz_json:new())).

%%------------------------------------------------------------------------------
%% @doc The numbers that are to go on an order and are on none.
%% @end
%%------------------------------------------------------------------------------
-spec waiting_numbers(kz_json:object(), kz_json:object()) -> [{kz_term:ne_binary(), module()}].
waiting_numbers(PortReq, Carrier) ->
    Ordered = knm_port_order:all_numbers(without_leftovers(PortReq, Carrier)),
    [{Number, Provider}
     || {Number, Provider} <- lists:sort(maps:to_list(assignments(PortReq, Carrier))),
        Provider =/= 'by_hand',
        not lists:member(Number, Ordered)
    ].

%%------------------------------------------------------------------------------
%% @doc Drafts with a number that goes elsewhere now, is on another order or is no
%% longer on the request. The carrier did not delete them yet, or they turned up
%% later. They must never be submitted: the number would be ordered twice.
%% @end
%%------------------------------------------------------------------------------
-spec leftovers(kz_json:object(), kz_json:object()) -> knm_gen_port_provider:orders().
leftovers(PortReq, Carrier) ->
    Orders = knm_port_order:list(Carrier),
    Assignments = assignments(PortReq, Carrier),
    Held = knm_port_order:all_numbers([Order || Order <- Orders, knm_port_order:is_held(Order)]),
    IsElsewhere = fun(Number, Provider) ->
                          maps:get(Number, Assignments, 'undefined') =/= Provider
                              orelse lists:member(Number, Held)
                  end,
    [Order
     || Order <- Orders,
        knm_port_order:is_draft(Order),
        not knm_port_order:is_held(Order),
        lists:any(fun(Number) -> IsElsewhere(Number, knm_port_order:provider(Order)) end, knm_port_order:numbers(Order))
    ].

-spec without_leftovers(kz_json:object(), kz_json:object()) -> knm_gen_port_provider:orders().
without_leftovers(PortReq, Carrier) ->
    knm_port_order:list(Carrier) -- leftovers(PortReq, Carrier).

%%------------------------------------------------------------------------------
%% @doc Have these numbers go there, or the whole request.
%% @end
%%------------------------------------------------------------------------------
-spec assign(kz_json:object(), target(), kz_term:ne_binaries() | 'all') -> kz_json:object().
assign(Carrier, Target, 'all') ->
    kz_json:set_value(<<"chosen">>, kz_term:to_binary(Target), kz_json:delete_key(<<"assigned">>, Carrier));
assign(Carrier, Target, Numbers) ->
    kz_json:set_values([{[<<"assigned">>, Number], kz_term:to_binary(Target)} || Number <- Numbers], Carrier).

-spec find(kz_json:object(), kz_term:ne_binary()) -> {'ok', target()} | {'error', 'unknown_carrier'}.
find(_PortReq, ?BY_HAND) -> {'ok', 'by_hand'};
find(PortReq, Name) ->
    case [Provider || Provider <- providers(PortReq), is_called(Provider, Name)] of
        [Provider|_] -> {'ok', Provider};
        [] -> {'error', 'unknown_carrier'}
    end.

%% The names of the carriers that there are to choose from.
-spec choices(kz_json:object()) -> kz_term:ne_binaries().
choices(PortReq) ->
    [Provider:name() || Provider <- providers(PortReq)].

-spec name(target()) -> kz_term:api_ne_binary().
name('by_hand') -> 'undefined';
name(Provider) -> Provider:name().

%%------------------------------------------------------------------------------
%% @doc Whether the carrier can do what not every carrier can.
%% @end
%%------------------------------------------------------------------------------
-spec can(module(), atom(), arity()) -> boolean().
can(Provider, Function, Arity) ->
    kz_module:is_exported(Provider, Function, Arity).

-spec providers(kz_json:object()) -> [module()].
providers(PortReq) ->
    [Provider
     || Name <- knm_providers:port_providers(kz_doc:account_id(PortReq)),
        Provider <- [load(Name)],
        Provider =/= 'undefined'
    ].

-spec load(kz_term:ne_binary()) -> module() | 'undefined'.
load(Name) ->
    case kz_module:ensure_loaded(Name) of
        'false' ->
            lager:error("port provider ~s does not exist", [Name]),
            'undefined';
        Provider -> Provider
    end.

-spec winning_carrier(kz_json:object()) -> kz_term:api_ne_binary().
winning_carrier(PortReq) ->
    case kzd_port_requests:winning_carrier(PortReq) of
        ?NE_BINARY=Name -> Name;
        _ -> 'undefined'
    end.

%% People can also choose from the carrier modules, listed without prefix.
-spec is_called(module(), kz_term:ne_binary()) -> boolean().
is_called(Provider, Name) ->
    Module = Provider:carrier_module(),
    lists:member(kz_term:to_lower_binary(Name)
                ,[kz_term:to_lower_binary(Provider:name())
                 ,kz_term:to_binary(Provider)
                 ,Module
                 ,binary:replace(Module, <<"knm_">>, <<>>)
                 ]).

%%------------------------------------------------------------------------------
%% @doc The date itself when the carrier can do it, or else the start of the
%% first window from that day on.
%% @end
%%------------------------------------------------------------------------------
-spec first_date(kz_json:objects(), kz_time:gregorian_seconds()) -> kz_time:api_seconds().
first_date(Windows, Date) ->
    Bounds = bounds(Windows),
    case [Date || {Start, End} <- Bounds, Start =< Date, Date =< End] of
        [_|_] -> Date;
        [] ->
            case [Start || {Start, _} <- Bounds, Start >= start_of_day(Date)] of
                [] -> 'undefined';
                [Start|_] -> Start
            end
    end.

%% A day is saved as noon UTC, or as midnight where the user was: both are the
%% day that begins at the last midnight before 12 hours later.
-spec start_of_day(kz_time:gregorian_seconds()) -> kz_time:gregorian_seconds().
start_of_day(Date) ->
    (Date + 12 * ?SECONDS_IN_HOUR - 1) div ?SECONDS_IN_DAY * ?SECONDS_IN_DAY.

%%------------------------------------------------------------------------------
%% @doc When all orders can be done, from the windows of each.
%% @end
%%------------------------------------------------------------------------------
-spec common_dates([kz_json:objects()]) -> kz_json:objects().
common_dates([]) -> [];
common_dates([First|Others]) ->
    Common = lists:foldl(fun(Windows, Acc) -> overlaps(bounds(Windows), Acc) end, bounds(First), Others),
    [kz_json:from_list([{<<"start">>, Start}, {<<"end">>, End}]) || {Start, End} <- Common].

overlaps(Ones, Others) ->
    lists:usort([{max(Start1, Start2), min(End1, End2)}
                 || {Start1, End1} <- Ones,
                    {Start2, End2} <- Others,
                    max(Start1, Start2) =< min(End1, End2)
                ]).

bounds(Windows) ->
    lists:sort([{kz_json:get_integer_value(<<"start">>, Window), kz_json:get_integer_value(<<"end">>, Window)}
                || Window <- Windows
               ]).
