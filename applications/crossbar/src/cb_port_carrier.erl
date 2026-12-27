%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc What an admin sees of the carriers that carry out a port request, and
%%% has them do. For super duper admins only: the orders are made with the
%%% accounts that the platform has with the carriers.
%%%
%%% Used by {@link cb_port_requests}.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @see knm_port_orders
%%% @end
%%%-----------------------------------------------------------------------------
-module(cb_port_carrier).

-export([authorize/2
        ,validate/1
        ,run/1
        ,add_fields/3
        ,check_no_orders/1
        ,check_removed_numbers/1
        ]).

-include("crossbar.hrl").

-define(SCHEMA, <<"port_requests.carrier">>).

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec authorize(cb_context:context(), fun((cb_context:context()) -> cb_context:context())) -> cb_context:context().
authorize(Context, OnSuccess) ->
    case cb_context:is_superduper_admin(Context) of
        'true' -> OnSuccess(Context);
        'false' -> cb_context:add_system_error('forbidden', Context)
    end.

%%------------------------------------------------------------------------------
%% @doc The port request is loaded as the document of the context.
%% @end
%%------------------------------------------------------------------------------
-spec validate(cb_context:context()) -> cb_context:context().
validate(Context) ->
    case {cb_context:resp_status(Context), cb_context:req_verb(Context)} of
        {'success', ?HTTP_GET} -> reply(Context, knm_port_orders:details(cb_context:doc(Context)));
        {'success', ?HTTP_POST} -> validate_action(Context);
        _NotLoaded -> Context
    end.

-spec validate_action(cb_context:context()) -> cb_context:context().
validate_action(Context) ->
    PortRequest = cb_context:doc(Context),
    OnSuccess = fun(C) -> check_action(cb_context:set_doc(C, PortRequest)) end,
    cb_context:validate_request_data(?SCHEMA, Context, OnSuccess).

-spec check_action(cb_context:context()) -> cb_context:context().
check_action(Context) ->
    ReqData = cb_context:req_data(Context),
    Required = case action(Context) of
                   <<"comment">> -> [<<"order_id">>, <<"content">>];
                   <<"prepare">> -> [<<"carrier">> || kz_json:is_defined(<<"numbers">>, ReqData)];
                   _Action -> []
               end,
    lists:foldl(fun require_field/2
               ,Context
               ,[Field || Field <- Required, kz_json:get_ne_binary_value(Field, ReqData) =:= 'undefined']
               ).

require_field(Field, Context) ->
    Msg = kz_json:from_list([{<<"message">>, <<"Field is required but missing">>}]),
    cb_context:add_validation_error(Field, <<"required">>, Msg, Context).

-spec action(cb_context:context()) -> kz_term:api_ne_binary().
action(Context) ->
    kz_json:get_ne_binary_value(<<"action">>, cb_context:req_data(Context)).

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec run(cb_context:context()) -> cb_context:context().
run(Context) ->
    PortRequest = cb_context:doc(Context),
    lager:info("~s port request ~s at the carrier", [action(Context), kz_doc:id(PortRequest)]),
    case run(Context, action(Context), PortRequest) of
        {'ok', Changed} -> reply(Context, {'ok', knm_port_orders:public_fields(Changed)});
        {'error', _}=Error -> reply(Context, Error)
    end.

-spec run(cb_context:context(), kz_term:ne_binary(), kz_json:object()) ->
          {'ok', kz_json:object()} | {'error', knm_port_orders:error()}.
run(Context, <<"prepare">>, PortRequest) ->
    ReqData = cb_context:req_data(Context),
    case kz_json:get_ne_binary_value(<<"carrier">>, ReqData) of
        'undefined' -> knm_port_orders:prepare(PortRequest);
        Carrier -> knm_port_orders:prepare(PortRequest, Carrier, kz_json:get_list_value(<<"numbers">>, ReqData, 'all'))
    end;
run(Context, <<"submit">>, PortRequest) ->
    Date = kz_json:get_integer_value(<<"requested_date">>, cb_context:req_data(Context)),
    knm_port_orders:submit(PortRequest, Date, metadata(Context));
run(Context, <<"cancel">>, PortRequest) ->
    OrderId = kz_json:get_ne_binary_value(<<"order_id">>, cb_context:req_data(Context)),
    knm_port_orders:cancel(PortRequest, OrderId, metadata(Context));
run(_Context, <<"refresh">>, PortRequest) ->
    'ok' = knm_port_orders:refresh(PortRequest),
    kz_datamgr:open_doc(?KZ_PORT_REQUESTS_DB, kz_doc:id(PortRequest));
run(Context, <<"comment">>, PortRequest) ->
    ReqData = cb_context:req_data(Context),
    OrderId = kz_json:get_ne_binary_value(<<"order_id">>, ReqData),
    case knm_port_orders:add_comment(PortRequest, OrderId, kz_json:get_ne_binary_value(<<"content">>, ReqData)) of
        'ok' -> {'ok', PortRequest};
        {'error', _}=Error -> Error
    end.

-spec metadata(cb_context:context()) -> knm_port_request:transition_metadata().
metadata(Context) ->
    knm_port_request:transition_metadata(cb_context:auth_account_id(Context), cb_context:auth_user_id(Context)).

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec reply(cb_context:context(), {'ok', kz_term:api_object()} | {'error', knm_port_orders:error()}) ->
          cb_context:context().
reply(Context, {'ok', Fields}) ->
    crossbar_doc:handle_datamgr_success(Fields, Context);
reply(Context, {'error', 'no_provider'}) ->
    cb_context:add_system_error(503, 'no_port_provider', <<"no port provider is set up">>, Context);
reply(Context, {'error', 'unknown_carrier'}) ->
    Msg = kz_json:from_list([{<<"message">>, <<"No port provider is set up for this carrier">>}]),
    cb_context:add_validation_error(<<"carrier">>, <<"enum">>, Msg, Context);
reply(Context, {'error', 'busy'}) ->
    cb_context:add_system_error(409, 'port_request_busy', <<"the carrier is being asked about this port request already, try again in a moment">>, Context);
reply(Context, {'error', 'conflict'}) ->
    cb_context:add_system_error('datastore_conflict', Context);
reply(Context, {'error', Reason}) when Reason =:= 'invalid_state'; Reason =:= 'nothing_to_do' ->
    cb_context:add_system_error(409, 'invalid_port_state', <<"the orders of this port request do not allow that now">>, Context);
reply(Context, {'error', {Reason, Message}}) ->
    lager:info("the carrier did not do it: ~s: ~s", [Reason, Message]),
    case is_failure(Reason) of
        'true' -> cb_context:add_system_error('bad_gateway', Message, Context);
        'false' -> cb_context:add_system_error(422, 'carrier_refused', Message, Context)
    end;
reply(Context, {'error', Reason}) ->
    crossbar_doc:handle_datamgr_errors(Reason, kz_doc:id(cb_context:doc(Context)), Context).

%% The request is not at fault, so that there is nothing in it to correct.
-spec is_failure(atom()) -> boolean().
is_failure(Reason) ->
    lists:member(Reason, ['no_response', 'server_error', 'too_many_requests', 'unauthenticated', 'datastore', 'failed']).

%%------------------------------------------------------------------------------
%% @doc What the carrier has is on a port request for an admin only: a customer
%% is not told which carrier the platform uses, nor what is wrong with an order.
%% @end
%%------------------------------------------------------------------------------
-spec add_fields(cb_context:context(), kz_json:object(), kz_json:object()) -> kz_json:object().
add_fields(Context, PortRequest, PublicFields) ->
    case cb_context:is_superduper_admin(Context)
        andalso knm_port_orders:public_fields(PortRequest)
    of
        'false' -> PublicFields;
        'undefined' -> PublicFields;
        Fields -> kz_json:set_value([<<"_read_only">>, <<"carrier">>], Fields, PublicFields)
    end.

%%------------------------------------------------------------------------------
%% @doc A port request that is canceled or deleted here while the carrier goes
%% on would have its numbers moved with nobody to put them in service. While the
%% orders are being submitted, the request does not say yet that they are.
%% @end
%%------------------------------------------------------------------------------
-spec check_no_orders(cb_context:context()) -> cb_context:context().
check_no_orders(Context) ->
    case cb_context:resp_status(Context) of
        'success' -> check_no_orders(Context, cb_context:doc(Context));
        _ -> Context
    end.

-spec check_no_orders(cb_context:context(), kz_json:object()) -> cb_context:context().
check_no_orders(Context, PortRequest) ->
    IsOrdered = knm_port_orders:is_open(PortRequest)
        andalso knm_port_orders:is_ordered(PortRequest),
    case IsOrdered
        orelse knm_port_orders:is_busy(PortRequest)
    of
        'false' -> Context;
        'true' when IsOrdered ->
            Msg = <<"the numbers are being ported, so the order has to be canceled with the carrier first">>,
            cb_context:add_system_error(409, 'port_is_ordered', Msg, Context);
        'true' -> reply(Context, {'error', 'busy'})
    end.

%%------------------------------------------------------------------------------
%% @doc A number that is taken off the request while a carrier ports it would
%% still move, and belong to nobody. While the orders are being submitted, the
%% request does not say yet which numbers are on them.
%% @end
%%------------------------------------------------------------------------------
-spec check_removed_numbers(cb_context:context()) -> cb_context:context().
check_removed_numbers(Context) ->
    Saved = cb_context:fetch(Context, 'db_doc'),
    Ordered = knm_port_orders:ordered_numbers(Saved),
    Before = kz_json:get_keys(kzd_port_requests:numbers(knm_port_request:normalize_numbers(Saved))),
    Left = kz_json:get_keys(kzd_port_requests:numbers(cb_context:doc(Context), kz_json:new())),
    Removed = Before -- Left,
    case cb_context:resp_status(Context) =:= 'success'
        andalso Removed =/= []
        andalso [Number || Number <- Removed, lists:member(Number, Ordered)]
    of
        'false' -> Context;
        [] ->
            case knm_port_orders:is_busy(Saved) of
                'true' -> reply(Context, {'error', 'busy'});
                'false' -> Context
            end;
        Moving ->
            Msg = <<"these numbers are being ported, so their order has to be canceled with the carrier first: "
                    ,(kz_binary:join(Moving, <<", ">>))/binary
                  >>,
            cb_context:add_system_error(409, 'port_is_ordered', Msg, Context)
    end.
