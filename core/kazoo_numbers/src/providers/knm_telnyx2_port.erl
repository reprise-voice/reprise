%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Port numbers in through porting orders of the Telnyx API v2.
%%%
%%% Telnyx splits the numbers of an order by country, type, and the carrier
%%% that has them, so there can be several for one port request. They are told
%%% apart from those of other requests by `customer_reference', which is the ID
%%% of the port request.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_telnyx2_port).
-behaviour(knm_gen_port_provider).

-export([name/0
        ,carrier_module/0
        ,find_orders/1
        ,fetch_order/1
        ,create_orders/2
        ,update_orders/4
        ,submit_order/1
        ,cancel_order/1
        ,delete_order/1
        ,available_dates/1
        ,comments/1
        ,add_comment/2
        ]).

-include("knm.hrl").
-include_lib("kazoo_numbers/include/knm_port_order.hrl").

%% The most that Telnyx gives per page.
-define(PAGE_SIZE, 250).

-spec name() -> kz_term:ne_binary().
name() -> <<"Telnyx">>.

-spec carrier_module() -> kz_term:ne_binary().
carrier_module() -> <<"knm_telnyx2">>.

%%------------------------------------------------------------------------------
%% @doc The filter is not said to match whole references only, so what comes
%% back is checked.
%% @end
%%------------------------------------------------------------------------------
-spec find_orders(kz_term:ne_binary()) ->
          {'ok', knm_gen_port_provider:orders()} | {'error', knm_gen_port_provider:error()}.
find_orders(PortRequestId) ->
    Query = [{<<"filter">>, [{<<"customer_reference">>, PortRequestId}]}
            ,{<<"include_phone_numbers">>, 'true'}
            ,{<<"page">>, [{<<"size">>, ?PAGE_SIZE}]}
            ],
    case request('get', ["porting_orders"], Query, kz_json:new()) of
        {'error', _}=Error -> Error;
        {'ok', Rep} ->
            {'ok', [to_order(Data)
                    || Data <- data_list(Rep),
                       PortRequestId =:= text(<<"customer_reference">>, Data)
                   ]}
    end.

-spec fetch_order(kz_term:ne_binary()) ->
          {'ok', knm_gen_port_provider:order()} | {'error', knm_gen_port_provider:error()}.
fetch_order(OrderId) ->
    order_request('get', order_path(OrderId), kz_json:new()).

-spec create_orders(kz_json:object(), kz_term:ne_binaries()) ->
          {'ok', knm_gen_port_provider:orders()} | {'error', knm_gen_port_provider:error()}.
create_orders(PortRequest, Numbers) ->
    Body = kz_json:from_list([{<<"phone_numbers">>, Numbers}
                             ,{<<"customer_reference">>, kz_doc:id(PortRequest)}
                             ]),
    case request('post', ["porting_orders"], [], Body) of
        {'error', _}=Error -> Error;
        {'ok', Rep} -> with_numbers([to_order(Data) || Data <- data_list(Rep)], [])
    end.

%% The reply to a new order does not have to say which numbers are in it.
-spec with_numbers(knm_gen_port_provider:orders(), knm_gen_port_provider:orders()) ->
          {'ok', knm_gen_port_provider:orders()} | {'error', knm_gen_port_provider:error()}.
with_numbers([], Acc) -> {'ok', lists:reverse(Acc)};
with_numbers([Order|Orders], Acc) ->
    case kz_json:get_list_value(<<"numbers">>, Order) of
        [_|_] -> with_numbers(Orders, [Order|Acc]);
        _ ->
            case fetch_order(kz_doc:id(Order)) of
                {'ok', Fetched} -> with_numbers(Orders, [Fetched|Acc]);
                {'error', _}=Error -> Error
            end
    end.

%%------------------------------------------------------------------------------
%% @doc Telnyx deletes a document that is not on an order within 30 minutes, so
%% they are uploaded right before.
%% @end
%%------------------------------------------------------------------------------
-spec update_orders(kz_json:object(), knm_gen_port_provider:documents(), kz_time:api_seconds(), knm_gen_port_provider:orders()) ->
          {'ok', knm_gen_port_provider:orders()} | {'error', knm_gen_port_provider:error()}.
update_orders(PortRequest, Documents, Date, Orders) ->
    case upload([{<<"loa">>, 'loa'}, {<<"invoice">>, 'bill'}], kz_doc:id(PortRequest), Documents, []) of
        {'error', _}=Error -> Error;
        {'ok', DocumentIds} ->
            Details = kz_json:set_value(<<"documents">>, kz_json:from_list(DocumentIds), details(PortRequest)),
            update_each(Orders, Details, Date, [])
    end.

-spec upload([{kz_term:ne_binary(), atom()}], kz_term:ne_binary(), knm_gen_port_provider:documents(), kz_term:proplist()) ->
          {'ok', kz_term:proplist()} | {'error', knm_gen_port_provider:error()}.
upload([], _PortRequestId, _Documents, Acc) -> {'ok', Acc};
upload([{Key, Type}|Types], PortRequestId, Documents, Acc) ->
    case maps:get(Type, Documents, 'undefined') of
        'undefined' -> upload(Types, PortRequestId, Documents, Acc);
        {Name, Contents} ->
            Body = kz_json:from_list([{<<"file">>, base64:encode(Contents)}
                                     ,{<<"filename">>, Name}
                                     ,{<<"customer_reference">>, PortRequestId}
                                     ]),
            case request('post', ["documents"], [], Body) of
                {'error', _}=Error -> Error;
                {'ok', Rep} ->
                    upload(Types, PortRequestId, Documents, [{Key, text([<<"data">>, <<"id">>], Rep)}|Acc])
            end
    end.

-spec update_each(knm_gen_port_provider:orders(), kz_json:object(), kz_time:api_seconds(), knm_gen_port_provider:orders()) ->
          {'ok', knm_gen_port_provider:orders()} | {'error', knm_gen_port_provider:error()}.
update_each([], _Details, _Date, Acc) -> {'ok', lists:reverse(Acc)};
update_each([Order|Orders], Details, Date, Acc) ->
    Body = add_date(Details, first_date(Order, Date)),
    case order_request('patch', order_path(kz_doc:id(Order)), Body) of
        {'error', _}=Error -> Error;
        {'ok', Updated} -> update_each(Orders, Details, Date, [add_missing(Updated)|Acc])
    end.

%%------------------------------------------------------------------------------
%% @doc What the customer cleared has to be `null': what is left out stays as
%% Telnyx has it.
%% @end
%%------------------------------------------------------------------------------
-spec details(kz_json:object()) -> kz_json:object().
details(PortRequest) ->
    Bill = kz_json:get_json_value(<<"bill">>, PortRequest, kz_json:new()),
    Admin = [{<<"entity_name">>, text(<<"name">>, Bill)}
            ,{<<"auth_person_name">>, text(<<"signee_name">>, PortRequest)}
            ,{<<"billing_phone_number">>, e164(text(<<"btn">>, Bill))}
            ,{<<"account_number">>, text(<<"account_number">>, Bill)}
            ,{<<"pin_passcode">>, text(<<"pin">>, Bill)}
            ],
    Location = [{<<"street_address">>, street(Bill)}
               ,{<<"extended_address">>, text(<<"extended_address">>, Bill)}
               ,{<<"locality">>, text(<<"locality">>, Bill)}
               ,{<<"administrative_area">>, text(<<"region">>, Bill)}
               ,{<<"postal_code">>, text(<<"postal_code">>, Bill)}
               ,{<<"country_code">>, text(<<"country">>, Bill)}
               ],
    EndUser = kz_json:from_list([{<<"admin">>, with_nulls(Admin)}
                                ,{<<"location">>, with_nulls(Location)}
                                ]),
    kz_json:from_list([{<<"end_user">>, EndUser}
                      ,{<<"misc">>, misc(PortRequest)}
                      ,{<<"phone_number_configuration">>, number_configuration()}
                      ]).

%% What happens to the numbers of the account that stay.
-spec misc(kz_json:object()) -> kz_json:object().
misc(PortRequest) ->
    case kz_json:get_list_value(<<"remaining_numbers">>, PortRequest, []) of
        [] ->
            with_nulls([{<<"type">>, <<"full">>}
                       ,{<<"remaining_numbers_action">>, 'undefined'}
                       ,{<<"new_billing_phone_number">>, 'undefined'}
                       ]);
        [_|_] ->
            with_nulls([{<<"type">>, <<"partial">>}
                       ,{<<"remaining_numbers_action">>, <<"keep">>}
                       ,{<<"new_billing_phone_number">>, e164(text(<<"remaining_btn">>, PortRequest))}
                       ])
    end.

%% So that calls and messages come here from the moment the numbers move.
-spec number_configuration() -> kz_json:object().
number_configuration() ->
    knm_telnyx2_util:maybe_add_messaging_profile(knm_telnyx2_util:maybe_add_connection(kz_json:new())).

-spec street(kz_json:object()) -> kz_term:api_ne_binary().
street(Bill) ->
    Keys = [<<"street_number">>, <<"street_pre_dir">>, <<"street_address">>, <<"street_type">>, <<"street_post_dir">>],
    case [Part || Key <- Keys, Part <- [text(Key, Bill)], Part =/= 'undefined'] of
        [] -> 'undefined';
        Parts -> kz_binary:join(Parts, <<" ">>)
    end.

-spec e164(kz_term:api_ne_binary()) -> kz_term:api_ne_binary().
e164('undefined') -> 'undefined';
e164(Number) ->
    %% it is typed as it is on the bill, such as "(415) 555-0101"
    case re:replace(Number, <<"[^0-9+]">>, <<>>, ['global', {'return', 'binary'}]) of
        <<>> -> Number;
        Digits -> knm_converters:normalize(Digits)
    end.

-spec with_nulls(kz_term:proplist()) -> kz_json:object().
with_nulls(Props) ->
    kz_json:from_list([{Key, null_if_undefined(Value)} || {Key, Value} <- Props]).

null_if_undefined('undefined') -> 'null';
null_if_undefined(Value) -> Value.

%%------------------------------------------------------------------------------
%% @doc Telnyx only takes a date within the windows it offers. Without one that
%% fits it is left to Telnyx, and whoever submits the order can choose another.
%% @end
%%------------------------------------------------------------------------------
-spec first_date(knm_gen_port_provider:order(), kz_time:api_seconds()) -> kz_time:api_seconds().
first_date(_Order, 'undefined') -> 'undefined';
first_date(Order, Date) ->
    case available_dates(Order) of
        {'ok', Windows} -> knm_port_carriers:first_date(Windows, Date);
        {'error', _Reason} ->
            lager:info("no dates for telnyx order ~s: ~p", [kz_doc:id(Order), _Reason]),
            'undefined'
    end.

-spec add_date(kz_json:object(), kz_time:api_seconds()) -> kz_json:object().
add_date(Details, 'undefined') -> Details;
add_date(Details, Date) ->
    kz_json:set_value([<<"activation_settings">>, <<"foc_datetime_requested">>], kz_time:iso8601(Date), Details).

%% Names what Telnyx only has the number of on the order itself.
-spec add_missing(knm_gen_port_provider:order()) -> knm_gen_port_provider:order().
add_missing(Order) ->
    Path = order_path(kz_doc:id(Order)) ++ ["requirements"],
    case request('get', Path, [{<<"page">>, [{<<"size">>, ?PAGE_SIZE}]}], kz_json:new()) of
        {'error', _Reason} -> Order;
        {'ok', Rep} ->
            Missing = [Name
                       || Requirement <- data_list(Rep),
                          kz_json:is_true(<<"missing">>, Requirement),
                          Name <- [text([<<"requirement_type">>, <<"name">>], Requirement)],
                          Name =/= 'undefined'
                      ],
            kz_json:set_value(<<"missing">>, Missing, Order)
    end.

%%------------------------------------------------------------------------------
%% @doc An order that was refused may be taken up again as soon as it is
%% corrected. Telnyx does not say when it has to be confirmed again, so that
%% depends on what has become of it.
%% @end
%%------------------------------------------------------------------------------
-spec submit_order(knm_gen_port_provider:order()) ->
          {'ok', knm_gen_port_provider:order()} | {'error', knm_gen_port_provider:error()}.
submit_order(Order) ->
    Id = kz_doc:id(Order),
    case fetch_order(Id) of
        {'error', _}=Error -> Error;
        {'ok', Current} ->
            case lists:member(kz_json:get_ne_binary_value(<<"status">>, Current), [?ORDER_DRAFT, ?ORDER_EXCEPTION]) of
                'true' -> order_request('post', order_path(Id) ++ ["actions", "confirm"], kz_json:new());
                'false' -> {'ok', Current}
            end
    end.

-spec cancel_order(knm_gen_port_provider:order()) ->
          {'ok', knm_gen_port_provider:order()} | {'error', knm_gen_port_provider:error()}.
cancel_order(Order) ->
    order_request('post', order_path(kz_doc:id(Order)) ++ ["actions", "cancel"], kz_json:new()).

-spec delete_order(knm_gen_port_provider:order()) -> 'ok' | {'error', knm_gen_port_provider:error()}.
delete_order(Order) ->
    case request('delete', order_path(kz_doc:id(Order)), [], kz_json:new()) of
        {'ok', _} -> 'ok';
        {'error', {'not_found', _}} -> 'ok';
        {'error', _}=Error -> Error
    end.

-spec available_dates(knm_gen_port_provider:order()) ->
          {'ok', kz_json:objects()} | {'error', knm_gen_port_provider:error()}.
available_dates(Order) ->
    case request('get', order_path(kz_doc:id(Order)) ++ ["allowed_foc_windows"], [], kz_json:new()) of
        {'error', _}=Error -> Error;
        {'ok', Rep} ->
            {'ok', [kz_json:from_list([{<<"start">>, Start}, {<<"end">>, End}])
                    || Window <- data_list(Rep),
                       Start <- [timestamp(<<"started_at">>, Window)],
                       End <- [timestamp(<<"ended_at">>, Window)],
                       is_integer(Start),
                       is_integer(End)
                   ]}
    end.

-spec comments(knm_gen_port_provider:order()) ->
          {'ok', kz_json:objects()} | {'error', knm_gen_port_provider:error()}.
comments(Order) ->
    Query = [{<<"page">>, [{<<"size">>, ?PAGE_SIZE}]}],
    case request('get', order_path(kz_doc:id(Order)) ++ ["comments"], Query, kz_json:new()) of
        {'error', _}=Error -> Error;
        {'ok', Rep} ->
            {'ok', [kz_json:from_list([{<<"author">>, comment_author(text(<<"user_type">>, Comment))}
                                      ,{<<"content">>, text(<<"body">>, Comment)}
                                      ,{<<"timestamp">>, timestamp(<<"created_at">>, Comment)}
                                      ])
                    || Comment <- data_list(Rep)
                   ]}
    end.

-spec comment_author(kz_term:api_ne_binary()) -> kz_term:ne_binary().
comment_author(<<"user">>) -> <<"us">>;
comment_author(_AdminOrSystem) -> <<"carrier">>.

-spec add_comment(knm_gen_port_provider:order(), kz_term:ne_binary()) ->
          'ok' | {'error', knm_gen_port_provider:error()}.
add_comment(Order, Content) ->
    Body = kz_json:from_list([{<<"body">>, Content}]),
    case request('post', order_path(kz_doc:id(Order)) ++ ["comments"], [], Body) of
        {'ok', _} -> 'ok';
        {'error', _}=Error -> Error
    end.

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec to_order(kz_json:object()) -> knm_gen_port_provider:order().
to_order(Data) ->
    Status = status(text([<<"status">>, <<"value">>], Data)),
    kz_json:from_list([{<<"id">>, text(<<"id">>, Data)}
                      ,{<<"reference">>, text(<<"support_key">>, Data)}
                      ,{<<"status">>, Status}
                      ,{<<"numbers">>, numbers(Data)}
                      ,{<<"requested_date">>, timestamp([<<"activation_settings">>, <<"foc_datetime_requested">>], Data)}
                      ,{<<"scheduled_date">>, timestamp([<<"activation_settings">>, <<"foc_datetime_actual">>], Data)}
                      ,{<<"problems">>, problems(Status, kz_json:get_list_value([<<"status">>, <<"details">>], Data, []))}
                      ]).

%% A status that is not known yet is of an order that is under way: it must not
%% be taken for one that can be changed, or for one that is done.
-spec status(kz_term:api_ne_binary()) -> kz_term:ne_binary().
status(<<"draft">>) -> ?ORDER_DRAFT;
status(<<"in-process">>) -> ?ORDER_SUBMITTED;
status(<<"submitted">>) -> ?ORDER_SUBMITTED;
status(<<"exception">>) -> ?ORDER_EXCEPTION;
status(<<"foc-date-confirmed">>) -> ?ORDER_SCHEDULED;
status(<<"activation-in-progress">>) -> ?ORDER_ACTIVATING;
status(<<"ported">>) -> ?ORDER_PORTED;
status(<<"cancel-pending">>) -> ?ORDER_CANCELING;
status(<<"cancelled">>) -> ?ORDER_CANCELED;
status(_Status) ->
    lager:warning("telnyx order has unknown status ~p", [_Status]),
    ?ORDER_SUBMITTED.

-spec numbers(kz_json:object()) -> kz_term:ne_binaries() | 'undefined'.
numbers(Data) ->
    case [Number
          || PhoneNumber <- kz_json:get_list_value(<<"phone_numbers">>, Data, []),
             Number <- [text(<<"phone_number">>, PhoneNumber)],
             Number =/= 'undefined'
         ]
    of
        [] -> 'undefined';
        Numbers -> lists:usort(Numbers)
    end.

%% The details of an order that was not refused are no problems.
-spec problems(kz_term:ne_binary(), kz_json:objects()) -> kz_json:objects().
problems(?ORDER_EXCEPTION, Details) ->
    [kz_json:from_list([{<<"code">>, text(<<"code">>, Detail)}
                       ,{<<"message">>, text(<<"description">>, Detail)}
                       ,{<<"action">>, text([<<"remediation">>, <<"action">>], Detail)}
                       ])
     || Detail <- Details
    ];
problems(_Status, _Details) -> [].

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec order_path(kz_term:ne_binary()) -> [nonempty_string()].
order_path(OrderId) ->
    ["porting_orders", kz_term:to_list(kz_http_util:urlencode(OrderId))].

-spec order_request(atom(), [nonempty_string()], kz_json:object()) ->
          {'ok', knm_gen_port_provider:order()} | {'error', knm_gen_port_provider:error()}.
order_request(Method, Path, Body) ->
    case request(Method, Path, [], Body) of
        {'ok', Rep} -> {'ok', to_order(kz_json:get_json_value(<<"data">>, Rep, kz_json:new()))};
        {'error', _}=Error -> Error
    end.

%% A suggestion is for an address of its own, and there is no field to put it in.
-spec request(atom(), [nonempty_string()], kz_term:proplist(), kz_json:object()) ->
          {'ok', kz_json:object()} | {'error', knm_gen_port_provider:error()}.
request(Method, Path, Query, Body) ->
    case knm_telnyx2_util:try_req(Method, Path, Query, Body) of
        {'ok', _}=Ok -> Ok;
        {'error', {'suggestion', Suggested}} ->
            Fields = [<<Key/binary, ": ", (kz_term:to_binary(Value))/binary>>
                          || {Key, Value} <- kz_json:to_proplist(Suggested)
                     ],
            {'error', {'unprocessable_entity', <<"Telnyx suggests ", (kz_binary:join(Fields, <<", ">>))/binary>>}};
        {'error', _}=Error -> Error
    end.

-spec data_list(kz_json:object()) -> kz_json:objects().
data_list(Rep) ->
    case kz_json:get_value(<<"data">>, Rep) of
        Data when is_list(Data) -> Data;
        Data -> [Data || kz_json:is_json_object(Data)]
    end.

-spec text(kz_json:get_key(), kz_json:object()) -> kz_term:api_ne_binary().
text(Key, JObj) ->
    knm_telnyx2_util:text(Key, JObj).

-spec timestamp(kz_json:get_key(), kz_json:object()) -> kz_time:api_seconds().
timestamp(Key, JObj) ->
    knm_port_order:timestamp(text(Key, JObj)).
