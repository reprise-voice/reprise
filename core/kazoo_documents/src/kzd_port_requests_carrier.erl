%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2010-2025, 2600Hz
%%% @doc Accessors for `port_requests_carrier' document.
%%% @end
%%%-----------------------------------------------------------------------------
-module(kzd_port_requests_carrier).

-export([new/0]).
-export([action/1, action/2, set_action/2]).
-export([carrier/1, carrier/2, set_carrier/2]).
-export([content/1, content/2, set_content/2]).
-export([numbers/1, numbers/2, set_numbers/2]).
-export([order_id/1, order_id/2, set_order_id/2]).
-export([requested_date/1, requested_date/2, set_requested_date/2]).


-include("kz_documents.hrl").

-type doc() :: kz_json:object().
-export_type([doc/0]).

-define(SCHEMA, <<"port_requests.carrier">>).

-spec new() -> doc().
new() ->
    kz_json_schema:default_object(?SCHEMA).

-spec action(doc()) -> kz_term:api_binary().
action(Doc) ->
    action(Doc, 'undefined').

-spec action(doc(), Default) -> binary() | Default.
action(Doc, Default) ->
    kz_json:get_binary_value([<<"action">>], Doc, Default).

-spec set_action(doc(), binary()) -> doc().
set_action(Doc, Action) ->
    kz_json:set_value([<<"action">>], Action, Doc).

-spec carrier(doc()) -> kz_term:api_ne_binary().
carrier(Doc) ->
    carrier(Doc, 'undefined').

-spec carrier(doc(), Default) -> kz_term:ne_binary() | Default.
carrier(Doc, Default) ->
    kz_json:get_ne_binary_value([<<"carrier">>], Doc, Default).

-spec set_carrier(doc(), kz_term:ne_binary()) -> doc().
set_carrier(Doc, Carrier) ->
    kz_json:set_value([<<"carrier">>], Carrier, Doc).

-spec content(doc()) -> kz_term:api_ne_binary().
content(Doc) ->
    content(Doc, 'undefined').

-spec content(doc(), Default) -> kz_term:ne_binary() | Default.
content(Doc, Default) ->
    kz_json:get_ne_binary_value([<<"content">>], Doc, Default).

-spec set_content(doc(), kz_term:ne_binary()) -> doc().
set_content(Doc, Content) ->
    kz_json:set_value([<<"content">>], Content, Doc).

-spec numbers(doc()) -> kz_term:api_ne_binaries().
numbers(Doc) ->
    numbers(Doc, 'undefined').

-spec numbers(doc(), Default) -> kz_term:ne_binaries() | Default.
numbers(Doc, Default) ->
    kz_json:get_list_value([<<"numbers">>], Doc, Default).

-spec set_numbers(doc(), kz_term:ne_binaries()) -> doc().
set_numbers(Doc, Numbers) ->
    kz_json:set_value([<<"numbers">>], Numbers, Doc).

-spec order_id(doc()) -> kz_term:api_ne_binary().
order_id(Doc) ->
    order_id(Doc, 'undefined').

-spec order_id(doc(), Default) -> kz_term:ne_binary() | Default.
order_id(Doc, Default) ->
    kz_json:get_ne_binary_value([<<"order_id">>], Doc, Default).

-spec set_order_id(doc(), kz_term:ne_binary()) -> doc().
set_order_id(Doc, OrderId) ->
    kz_json:set_value([<<"order_id">>], OrderId, Doc).

-spec requested_date(doc()) -> kz_term:api_integer().
requested_date(Doc) ->
    requested_date(Doc, 'undefined').

-spec requested_date(doc(), Default) -> integer() | Default.
requested_date(Doc, Default) ->
    kz_json:get_integer_value([<<"requested_date">>], Doc, Default).

-spec set_requested_date(doc(), integer()) -> doc().
set_requested_date(Doc, RequestedDate) ->
    kz_json:set_value([<<"requested_date">>], RequestedDate, Doc).
