%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Have the orders say what the port request says: each number on one order
%%% at the carrier that it goes to, with the details and documents.
%%%
%%% Each carrier is seen to by itself, so that one that is out of reach does not
%%% keep the others from being ready. What went wrong is kept per carrier.
%%%
%%% Called by {@link knm_port_orders} for a request that it has claimed.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_port_drafts).

-export([prepare/2
        ,prepare_to_submit/2
        ,is_due/2
        ,delete/1
        ,delete_leftovers/2
        ]).
-export([documents/1
        ,requested_date/2
        ]).

-include("knm.hrl").
-include_lib("kazoo_numbers/include/knm_port_order.hrl").

%% How long to leave a carrier alone when it could not be reached.
-define(RETRY_S, 5 * ?SECONDS_IN_MINUTE).

-type reply() :: 'ok' | {'error', knm_gen_port_provider:error() | 'nothing_to_do'}.
-type filter() :: fun((knm_gen_port_provider:order()) -> boolean()).
-type failures() :: #{module() => knm_gen_port_provider:error()}.
%% What became of the orders at one carrier.
-type result() :: {module(), knm_gen_port_provider:orders(), 'ok' | 'none' | {'error', knm_gen_port_provider:error()}}.

%%------------------------------------------------------------------------------
%% @doc Make the drafts, or bring them in line with the request. An order that was
%% refused is left alone: to correct it can be to submit it again, and that is for
%% a person to do.
%% @end
%%------------------------------------------------------------------------------
-spec prepare(kz_json:object(), kz_json:object()) -> {reply(), kz_json:object()}.
prepare(PortReq, Carrier) ->
    IsEditable = fun knm_port_order:is_draft/1,
    {Latest, Failures} = look_up(PortReq, Carrier, IsEditable),
    prepare(PortReq, Latest, Failures, IsEditable).

%%------------------------------------------------------------------------------
%% @doc The same right before a submission, with the refused orders. Drafts may be
%% gone since they were last looked at, and an order may have been placed without
%% us getting to know.
%% @end
%%------------------------------------------------------------------------------
-spec prepare_to_submit(kz_json:object(), kz_json:object()) -> {reply(), kz_json:object()}.
prepare_to_submit(PortReq, Carrier) ->
    IsEditable = fun knm_port_order:can_submit/1,
    {Latest, Failures} = look_up(PortReq, Carrier, IsEditable),
    Refused = [Order || Order <- knm_port_order:list(Latest), knm_port_order:status(Order) =:= ?ORDER_EXCEPTION],
    case map_size(Failures) =:= 0
        andalso Refused =:= []
        andalso errors(Latest) =:= []
        andalso is_prepared(PortReq, Latest)
        andalso knm_port_carriers:waiting_numbers(PortReq, Latest) =:= []
        andalso knm_port_carriers:leftovers(PortReq, Latest) =:= []
    of
        'true' -> {'ok', Latest};
        'false' -> prepare(PortReq, Latest, Failures, IsEditable)
    end.

%%------------------------------------------------------------------------------
%% @doc Whether the drafts are not what they should be. A carrier does not keep
%% them forever, nor lets them all go at once.
%% @end
%%------------------------------------------------------------------------------
-spec is_due(kz_json:object(), kz_json:object()) -> boolean().
is_due(PortReq, Carrier) ->
    Failed = [kz_json:get_ne_binary_value(<<"provider">>, Error) || Error <- errors(Carrier)],
    not is_prepared(PortReq, Carrier)
        orelse lists:any(fun({_Number, Provider}) -> not lists:member(kz_term:to_binary(Provider), Failed) end
                        ,knm_port_carriers:waiting_numbers(PortReq, Carrier)
                        ).

%%------------------------------------------------------------------------------
%% @doc What the carriers have that something is to be done at.
%% @end
%%------------------------------------------------------------------------------
-spec look_up(kz_json:object(), kz_json:object(), filter()) -> {kz_json:object(), failures()}.
look_up(PortReq, Carrier, IsEditable) ->
    Waiting = [Provider || {_Number, Provider} <- knm_port_carriers:waiting_numbers(PortReq, Carrier)],
    {Orders, Failures} =
        lists:mapfoldl(fun(Provider, Acc) ->
                               Known = knm_port_order:list(Carrier, Provider),
                               IsNeeded = lists:member(Provider, Waiting)
                                   orelse lists:any(fun(Order) -> needs_look(Order, IsEditable) end, Known),
                               case IsNeeded
                                   andalso knm_port_order:latest(Provider, kz_doc:id(PortReq), Known)
                               of
                                   'false' -> {Known, Acc};
                                   {'ok', Latest} -> {Latest, Acc};
                                   {'error', Reason} -> {Known, Acc#{Provider => Reason}}
                               end
                       end
                      ,#{}
                      ,knm_port_carriers:in_play(PortReq, Carrier)
                      ),
    {knm_port_order:set_list(Carrier, lists:append(Orders)), Failures}.

%% A draft that is to go is looked at too: it may have been submitted.
needs_look(Order, IsEditable) ->
    knm_port_order:is_draft(Order)
        orelse IsEditable(Order).

-spec prepare(kz_json:object(), kz_json:object(), failures(), filter()) -> {reply(), kz_json:object()}.
prepare(PortReq, Carrier, Failures, IsEditable) ->
    Assignments = knm_port_carriers:assignments(PortReq, Carrier),
    Results = [prepare_at(Provider, PortReq, Carrier, Assignments, maps:get(Provider, Failures, 'undefined'), IsEditable)
               || Provider <- knm_port_carriers:in_play(PortReq, Carrier)
              ],
    Orders = lists:append([Changed || {_, Changed, _} <- Results]),
    finish(PortReq, knm_port_order:set_list(Carrier, Orders), Results).

%%------------------------------------------------------------------------------
%% @doc What a carrier found wrong stays wrong until somebody changes the request.
%% When it could not be asked, it is asked again.
%% @end
%%------------------------------------------------------------------------------
-spec finish(kz_json:object(), kz_json:object(), [result()]) -> {reply(), kz_json:object()}.
finish(PortReq, Carrier, Results) ->
    Clean = kz_json:delete_keys([<<"errors">>, <<"retry_at">>], Carrier),
    case [{Provider, Reason} || {Provider, _, {'error', Reason}} <- Results] of
        [] ->
            Reply = case lists:any(fun({_, _, Outcome}) -> Outcome =:= 'ok' end, Results) of
                        'true' -> 'ok';
                        'false' -> {'error', 'nothing_to_do'}
                    end,
            {Reply, set_prepared(PortReq, Clean)};
        [{_, First}|_]=Errors ->
            Failed = kz_json:set_value(<<"errors">>, [error_to_json(Error) || Error <- Errors], Clean),
            case lists:any(fun({_, {Code, _}}) -> knm_port_order:is_transient(Code) end, Errors) of
                'true' -> {{'error', First}, kz_json:set_value(<<"retry_at">>, kz_time:now_s() + ?RETRY_S, Failed)};
                'false' -> {{'error', First}, set_prepared(PortReq, Failed)}
            end
    end.

-spec error_to_json({module(), knm_gen_port_provider:error()}) -> kz_json:object().
error_to_json({Provider, {Code, Message}}) ->
    lager:info("could not prepare the orders at ~s: ~s: ~s", [Provider, Code, Message]),
    kz_json:from_list([{<<"provider">>, kz_term:to_binary(Provider)}, {<<"message">>, Message}]).

-spec errors(kz_json:object()) -> kz_json:objects().
errors(Carrier) ->
    kz_json:get_list_value(<<"errors">>, Carrier, []).

%%%=============================================================================
%%% At one carrier
%%%=============================================================================

-spec prepare_at(module(), kz_json:object(), kz_json:object(), map(), knm_gen_port_provider:error() | 'undefined', filter()) ->
          result().
prepare_at(Provider, PortReq, Carrier, Assignments, Failure, IsEditable) ->
    Orders = [Order
              || Order <- knm_port_order:list(Carrier, Provider),
                 knm_port_order:status(Order) =/= ?ORDER_CANCELED
             ],
    Held = [Order || Order <- Orders, knm_port_order:is_held(Order)],
    ToHold = [Number || {Number, Target} <- lists:sort(maps:to_list(Assignments)), Target =:= Provider]
        -- knm_port_order:all_numbers(Held),
    case ToHold =:= []
        andalso not lists:any(IsEditable, Held)
    of
        'true' ->
            %% What it does not delete now is a leftover, and is tried again.
            {_, Left} = delete_each(Orders -- Held),
            {Provider, Held ++ Left, 'none'};
        'false' when Failure =/= 'undefined' -> {Provider, Orders, {'error', Failure}};
        'false' ->
            case order_numbers(Provider, PortReq, Orders, ToHold) of
                {'error', Reason, Left} -> {Provider, Left, {'error', Reason}};
                {'ok', Ordered} -> update(Provider, PortReq, Carrier, Ordered, IsEditable)
            end
    end.

%%------------------------------------------------------------------------------
%% @doc Have each of these numbers on one order, and no others.
%% @end
%%------------------------------------------------------------------------------
-spec order_numbers(module(), kz_json:object(), knm_gen_port_provider:orders(), kz_term:ne_binaries()) ->
          {'ok', knm_gen_port_provider:orders()} |
          {'error', knm_gen_port_provider:error(), knm_gen_port_provider:orders()}.
order_numbers(Provider, PortReq, Orders, ToHold) ->
    Wanted = knm_port_carriers:numbers(PortReq),
    Strangers = [Number
                 || Order <- Orders,
                    knm_port_order:is_held(Order),
                    knm_port_order:status(Order) =/= ?ORDER_PORTED,
                    Number <- knm_port_order:numbers(Order),
                    not lists:member(Number, Wanted)
                ],
    {Wrong, Right} = lists:partition(fun(Order) -> is_wrong_draft(Order, ToHold) end, Orders),
    case Strangers =:= []
        andalso delete_each(Wrong)
    of
        'false' ->
            Message = <<"The carrier is already porting numbers that are not on the request: "
                       ,(kz_binary:join(Strangers, <<", ">>))/binary
                      >>,
            {'error', {'already_ordered', Message}, Orders};
        {{'error', Reason}, Left} -> {'error', Reason, Left ++ Right};
        {'ok', []} -> create(Provider, PortReq, Right, ToHold -- knm_port_order:all_numbers(Right))
    end.

is_wrong_draft(Order, ToHold) ->
    not knm_port_order:is_held(Order)
        andalso knm_port_order:numbers(Order) -- ToHold =/= [].

create(_Provider, _PortReq, Orders, []) -> {'ok', Orders};
create(Provider, PortReq, Orders, Numbers) ->
    case lists:any(fun(Order) -> knm_port_order:numbers(Order) =:= [] end, Orders) of
        'true' ->
            %% they may be the very numbers, and must not be ordered twice
            {'error', {'no_response', <<"The carrier does not say which numbers it has on an order.">>}, Orders};
        'false' ->
            case Provider:create_orders(PortReq, Numbers) of
                {'ok', New} -> {'ok', Orders ++ knm_port_order:tag(Provider, New)};
                {'error', Reason} -> {'error', Reason, Orders}
            end
    end.

-spec update(module(), kz_json:object(), kz_json:object(), knm_gen_port_provider:orders(), filter()) -> result().
update(Provider, PortReq, Carrier, Orders, IsEditable) ->
    {Editable, Others} = lists:partition(IsEditable, Orders),
    case Editable =:= []
        orelse documents(PortReq)
    of
        'true' -> {Provider, Orders, 'none'};
        {'error', Reason} -> {Provider, Orders, {'error', Reason}};
        {'ok', Documents} ->
            case Provider:update_orders(PortReq, Documents, requested_date(PortReq, Carrier), Editable) of
                {'error', Reason} -> {Provider, Orders, {'error', Reason}};
                {'error', Reason, Left} -> {Provider, Others ++ keep_known(Editable, Left), {'error', Reason}};
                {'ok', Updated} -> {Provider, Others ++ keep_known(Editable, Updated), 'ok'}
            end
    end.

-spec keep_known(knm_gen_port_provider:orders(), knm_gen_port_provider:orders()) -> knm_gen_port_provider:orders().
keep_known(Orders, Latest) ->
    [knm_port_order:keep_known(Order, New) || {Order, New} <- lists:zip(Orders, Latest)].

%%------------------------------------------------------------------------------
%% @doc Delete the drafts among these orders, and answer with what is left. One
%% that the carrier may have taken for an order is not just a draft.
%% @end
%%------------------------------------------------------------------------------
-spec delete(kz_json:object()) -> {reply(), kz_json:object()}.
delete(Carrier) ->
    IsDraft = fun(Order) -> not knm_port_order:is_held(Order) andalso knm_port_order:is_draft(Order) end,
    {Drafts, Others} = lists:partition(IsDraft, knm_port_order:list(Carrier)),
    {Reply, Left} = delete_each(Drafts),
    {Reply, knm_port_order:set_list(Carrier, Others ++ Left)}.

%% One that cannot be deleted now is kept, so that it is known for what it is.
-spec delete_leftovers(kz_json:object(), kz_json:object()) -> kz_json:object().
delete_leftovers(PortReq, Carrier) ->
    Leftovers = knm_port_carriers:leftovers(PortReq, Carrier),
    {_, Left} = delete_each(Leftovers),
    knm_port_order:set_list(Carrier, knm_port_order:list(Carrier) -- (Leftovers -- Left)).

-spec delete_each(knm_gen_port_provider:orders()) -> {'ok' | {'error', knm_gen_port_provider:error()}, knm_gen_port_provider:orders()}.
delete_each([]) -> {'ok', []};
delete_each([Order|Orders]=All) ->
    Provider = knm_port_order:provider(Order),
    case knm_port_order:is_local(Order)
        orelse Provider:delete_order(Order)
    of
        'true' -> delete_each(Orders);
        'ok' -> delete_each(Orders);
        {'error', _}=Error -> {Error, All}
    end.

%%%=============================================================================
%%% What the request says
%%%=============================================================================

-spec requested_date(kz_json:object(), kz_json:object()) -> kz_time:api_seconds().
requested_date(PortReq, Carrier) ->
    kz_json:get_integer_value(<<"requested_date">>, Carrier, kzd_port_requests:transfer_date(PortReq)).

%%------------------------------------------------------------------------------
%% @doc The letter of authorization and the bill, by the names that the user
%% interfaces save them under.
%% @end
%%------------------------------------------------------------------------------
-spec documents(kz_json:object()) ->
          {'ok', knm_gen_port_provider:documents()} | {'error', knm_gen_port_provider:error()}.
documents(PortReq) ->
    Names = kz_json:get_keys(kz_doc:attachments(PortReq, kz_json:new())),
    Wanted = [{Type, Name} || Name <- Names, Type <- [document_type(kz_term:to_lower_binary(Name))], Type =/= 'other'],
    fetch_documents(kz_doc:id(PortReq), Wanted, #{}).

-spec document_type(kz_term:ne_binary()) -> 'loa' | 'bill' | 'other'.
document_type(Name) ->
    case filename:rootname(Name, <<".pdf">>) of
        <<"loa">> -> 'loa';
        <<"form">> -> 'loa';
        <<"bill">> -> 'bill';
        _ -> 'other'
    end.

fetch_documents(_PortReqId, [], Documents) -> {'ok', Documents};
fetch_documents(PortReqId, [{Type, Name}|Wanted], Documents) ->
    case kz_datamgr:fetch_attachment(?KZ_PORT_REQUESTS_DB, PortReqId, Name) of
        {'ok', Contents} -> fetch_documents(PortReqId, Wanted, Documents#{Type => {Name, Contents}});
        _Error ->
            lager:error("failed to fetch ~s: ~p", [Name, _Error]),
            {'error', {'datastore', <<"The document could not be read: ", Name/binary>>}}
    end.

%%------------------------------------------------------------------------------
%% @doc Whether the drafts were made from what the request says now.
%% @end
%%------------------------------------------------------------------------------
-spec is_prepared(kz_json:object(), kz_json:object()) -> boolean().
is_prepared(PortReq, Carrier) ->
    fingerprint(PortReq, Carrier) =:= kz_json:get_ne_binary_value(<<"prepared">>, Carrier).

-spec set_prepared(kz_json:object(), kz_json:object()) -> kz_json:object().
set_prepared(PortReq, Carrier) ->
    kz_json:set_value(<<"prepared">>, fingerprint(PortReq, Carrier), Carrier).

-spec fingerprint(kz_json:object(), kz_json:object()) -> kz_term:ne_binary().
fingerprint(PortReq, Carrier) ->
    Keys = [<<"bill">>, <<"signee_name">>, <<"transfer_date">>, <<"remaining_numbers">>, <<"remaining_btn">>],
    Digests = [{Name, kz_json:get_value(<<"digest">>, Attachment)}
               || {Name, Attachment} <- kz_json:to_proplist(kz_doc:attachments(PortReq, kz_json:new()))
              ],
    Parts = [lists:sort(maps:to_list(knm_port_carriers:assignments(PortReq, Carrier)))
            ,kz_json:get_value(<<"requested_date">>, Carrier)
            ,lists:sort(Digests)
            | [sorted(kz_json:get_value(Key, PortReq)) || Key <- Keys]
            ],
    kz_binary:md5(term_to_binary(Parts)).

sorted(Value) ->
    case kz_json:is_json_object(Value) of
        'true' -> lists:sort(kz_json:to_proplist(Value));
        'false' -> Value
    end.
