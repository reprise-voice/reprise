%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Port numbers in through port-in orders of the Bandwidth API v2.
%%%
%%% An order takes numbers of one losing carrier and rate center, so the numbers
%%% are divided the way that Bandwidth's own check groups them. The orders are
%%% told apart from those of other port requests by `customerOrderId', which is
%%% the ID of the port request.
%%%
%%% The search for orders and the notes are only documented for `v1', in XML, so
%%% these are asked for there.
%%%
%%% The numbers go to the sub-account and location that numbers are ordered to,
%%% `site_id' and `sip_peer' in `number_manager.bandwidth2'.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_bandwidth2_port).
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

-define(CONFIG_CAT, <<(?KNM_CONFIG_CAT)/binary, ".bandwidth2">>).

%% Who has to answer for toll-free numbers once they are Bandwidth's.
-define(RESP_ORG_ID, kapps_config:get_ne_binary(?CONFIG_CAT, <<"resp_org_id">>, <<"JYT01">>)).

%% Only for accounts that have these packages.
-define(VOICE_PACKAGE_ID, kapps_config:get_ne_binary(?CONFIG_CAT, <<"voice_configuration_package_id">>)).

-define(PAGE_SIZE, 300).
-define(MAX_NOTE_LENGTH, 500).

%% What can be changed on an order. A change clears what it leaves out, so all of
%% it goes along each time.
-define(ORDER_FIELDS, [<<"billingTelephoneNumber">>
                      ,<<"customerOrderId">>
                      ,<<"loaAuthorizingPerson">>
                      ,<<"locationId">>
                      ,<<"newBillingTelephoneNumber">>
                      ,<<"partialPort">>
                      ,<<"phoneNumbers">>
                      ,<<"requestedFocDate">>
                      ,<<"subAccountId">>
                      ,<<"subscriber">>
                      ,<<"targetRespOrgId">>
                      ,<<"voiceConfigurationPackageId">>
                      ,<<"wirelessInfo">>
                      ]).

-type error() :: {'error', knm_gen_port_provider:error()}.
-type orders_ret() :: {'ok', knm_gen_port_provider:orders()} | error().
-type order_ret() :: {'ok', knm_gen_port_provider:order()} | error().

-spec name() -> kz_term:ne_binary().
name() -> <<"Bandwidth">>.

-spec carrier_module() -> kz_term:ne_binary().
carrier_module() -> <<"knm_bandwidth2">>.

%%%=============================================================================
%%% Looking up
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc The list does not have the numbers, so each order is looked up.
%% @end
%%------------------------------------------------------------------------------
-spec find_orders(kz_term:ne_binary()) -> orders_ret().
find_orders(PortRequestId) ->
    Query = kz_http_util:props_to_querystring([{<<"page">>, 1}
                                              ,{<<"size">>, ?PAGE_SIZE}
                                              ,{<<"customerOrderId">>, PortRequestId}
                                              ]),
    case knm_bandwidth2_util:xml('get', ["portins?", Query]) of
        {'error', {'not_found', _}} -> {'ok', []};
        {'error', _}=Error -> Error;
        {'ok', 'undefined'} -> {'ok', []};
        {'ok', Xml} -> fetch_found(texts("//lnpPortInfoForGivenStatus/OrderId", Xml), PortRequestId, [])
    end.

-spec fetch_found(kz_term:ne_binaries(), kz_term:ne_binary(), knm_gen_port_provider:orders()) -> orders_ret().
fetch_found([], _PortRequestId, Acc) -> {'ok', lists:reverse(Acc)};
fetch_found([Id|Ids], PortRequestId, Acc) ->
    case fetch(Id) of
        {'error', {'not_found', _}} -> fetch_found(Ids, PortRequestId, Acc);
        {'error', _}=Error -> Error;
        {'ok', Data} ->
            case text(<<"customerOrderId">>, Data) of
                PortRequestId -> fetch_found(Ids, PortRequestId, [to_order(Id, Data)|Acc]);
                _Other -> fetch_found(Ids, PortRequestId, Acc)
            end
    end.

-spec fetch_order(kz_term:ne_binary()) -> order_ret().
fetch_order(OrderId) ->
    case fetch(OrderId) of
        {'ok', Data} -> {'ok', to_order(OrderId, Data)};
        {'error', _}=Error -> Error
    end.

-spec fetch(kz_term:ne_binary()) -> {'ok', kz_json:object()} | error().
fetch(OrderId) ->
    knm_bandwidth2_util:json('get', order_path(OrderId)).

%%%=============================================================================
%%% Drafts
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc One draft for each group that Bandwidth would port together. Numbers it
%% cannot port are for whoever oversees the request to give to another carrier.
%% @end
%%------------------------------------------------------------------------------
-spec create_orders(kz_json:object(), kz_term:ne_binaries()) -> orders_ret().
create_orders(PortRequest, Numbers) ->
    Body = kz_json:from_list([{<<"phoneNumbers">>, Numbers}]),
    case knm_bandwidth2_util:json('post', "porting/portability/phoneNumbers", Body) of
        {'error', _}=Error -> Error;
        {'ok', Rep} ->
            Groups = [Group
                      || Item <- kz_json:get_list_value([<<"data">>, <<"portablePhoneNumbers">>], Rep, []),
                         Group <- [kz_json:get_list_value(<<"phoneNumbers">>, Item, [])],
                         Group =/= []
                     ],
            case Numbers -- lists:append(Groups) of
                [] -> create_drafts(PortRequest, Groups, []);
                NotPortable -> {'error', {'not_portable', not_portable(NotPortable, Rep)}}
            end
    end.

-spec not_portable(kz_term:ne_binaries(), kz_json:object()) -> kz_term:ne_binary().
not_portable(Numbers, Rep) ->
    Reasons = [{text(<<"phoneNumber">>, Item), kz_binary:join(kz_json:get_list_value(<<"reasons">>, Item, []), <<", ">>)}
               || Item <- kz_json:get_list_value([<<"data">>, <<"nonPortablePhoneNumbers">>], Rep, [])
              ],
    Texts = [case props:get_ne_binary_value(Number, Reasons) of
                 'undefined' -> Number;
                 Reason -> <<Number/binary, " (", Reason/binary, ")">>
             end
             || Number <- Numbers
            ],
    <<"Bandwidth cannot port ", (kz_binary:join(Texts, <<", ">>))/binary, ".">>.

-spec create_drafts(kz_json:object(), [kz_term:ne_binaries()], knm_gen_port_provider:orders()) -> orders_ret().
create_drafts(_PortRequest, [], Acc) -> {'ok', lists:reverse(Acc)};
create_drafts(PortRequest, [Numbers|Groups], Acc) ->
    Draft = [{<<"processingStatus">>, <<"DRAFT">>} | destination(PortRequest, Numbers)],
    case knm_bandwidth2_util:json('post', "portins", kz_json:from_list(Draft)) of
        {'error', _}=Error -> Error;
        {'ok', Rep} ->
            case text(<<"orderId">>, Rep) of
                'undefined' -> {'error', {'server_error', <<"Bandwidth did not say which order it made.">>}};
                Id ->
                    Order = kz_json:set_value(<<"numbers">>, Numbers, to_order(Id, as_draft(Rep))),
                    create_drafts(PortRequest, Groups, [Order|Acc])
            end
    end.

%% The reply may not repeat that it is a draft. Without a status an order counts as
%% one that is under way.
-spec as_draft(kz_json:object()) -> kz_json:object().
as_draft(Rep) ->
    case text(<<"processingStatus">>, Rep) of
        'undefined' -> kz_json:set_value(<<"processingStatus">>, <<"DRAFT">>, Rep);
        _Status -> Rep
    end.

%% Which numbers, for whom, and where they go.
-spec destination(kz_json:object(), kz_term:ne_binaries()) -> kz_term:proplist().
destination(PortRequest, Numbers) ->
    props:filter_undefined([{<<"customerOrderId">>, kz_doc:id(PortRequest)}
                           ,{<<"phoneNumbers">>, Numbers}
                           ,{<<"subAccountId">>, id(knm_bandwidth2_util:site_id())}
                           ,{<<"locationId">>, id(knm_bandwidth2_util:sip_peer())}
                           ,{<<"voiceConfigurationPackageId">>, ?VOICE_PACKAGE_ID}
                           | [{<<"targetRespOrgId">>, ?RESP_ORG_ID} || is_toll_free(Numbers)]
                           ]).

-spec id(binary()) -> kz_term:api_integer().
id(<<>>) -> 'undefined';
id(Id) -> kz_term:to_integer(Id).

-spec is_toll_free(kz_term:ne_binaries()) -> boolean().
is_toll_free(Numbers) ->
    lists:any(fun(<<"+1", NPA:3/binary, _/binary>>) -> ?IS_US_TOLLFREE(NPA);
                 (_) -> 'false'
              end
             ,Numbers
             ).

%%------------------------------------------------------------------------------
%% @doc The documents go first: a refused order is taken up again with the change
%% of the order itself. When something fails, what was uploaded by then is still
%% on the orders, so that it is replaced the next time and not added again.
%% @end
%%------------------------------------------------------------------------------
-spec update_orders(kz_json:object(), knm_gen_port_provider:documents(), kz_time:api_seconds(), knm_gen_port_provider:orders()) ->
          {'ok', knm_gen_port_provider:orders()} |
          {'error', knm_gen_port_provider:error(), knm_gen_port_provider:orders()}.
update_orders(PortRequest, Documents, Date, Orders) ->
    update_each(PortRequest, Documents, Date, Orders, []).

update_each(_PortRequest, _Documents, _Date, [], Acc) -> {'ok', lists:reverse(Acc)};
update_each(PortRequest, Documents, Date, [Order|Orders], Acc) ->
    case update_order(PortRequest, Documents, Date, Order) of
        {'ok', Updated} -> update_each(PortRequest, Documents, Date, Orders, [Updated|Acc]);
        {'error', Reason, Left} -> {'error', Reason, lists:reverse(Acc, [Left|Orders])}
    end.

-spec update_order(kz_json:object(), knm_gen_port_provider:documents(), kz_time:api_seconds(), knm_gen_port_provider:order()) ->
          {'ok', knm_gen_port_provider:order()} |
          {'error', knm_gen_port_provider:error(), knm_gen_port_provider:order()}.
update_order(PortRequest, Documents, Date, Order) ->
    Id = kz_doc:id(Order),
    {Result, Uploaded} = upload(Id, [{<<"LOA">>, 'loa'}, {<<"INVOICE">>, 'bill'}], Documents, uploaded(Order)),
    case Result =:= 'ok'
        andalso change(Id, fun(Known) -> details(PortRequest, Order, first_date(Order, Date), Known) end)
    of
        'false' ->
            {'error', Reason} = Result,
            {'error', Reason, set_uploaded(Order, Uploaded)};
        {'error', Reason} -> {'error', Reason, set_uploaded(Order, Uploaded)};
        {'ok', Updated} -> {'ok', set_uploaded(Updated, Uploaded)}
    end.

%%------------------------------------------------------------------------------
%% @doc Bandwidth keeps every document it is sent, so one that it has is not sent
%% again, and one that changed takes the place of the old. Answers with what it has
%% now, also when one could not be sent.
%% @end
%%------------------------------------------------------------------------------
-spec upload(kz_term:ne_binary(), [{kz_term:ne_binary(), atom()}], knm_gen_port_provider:documents(), kz_json:object()) ->
          {'ok' | error(), kz_json:object()}.
upload(_Id, [], _Documents, Uploaded) -> {'ok', Uploaded};
upload(Id, [{DocumentType, Type}|Types], Documents, Uploaded) ->
    {_Name, Contents} = maps:get(Type, Documents, {'undefined', <<>>}),
    Digest = kz_binary:md5(Contents),
    case Contents =:= <<>>
        orelse Digest =:= kz_json:get_ne_binary_value([DocumentType, <<"digest">>], Uploaded)
    of
        'true' -> upload(Id, Types, Documents, Uploaded);
        'false' ->
            case send_document(Id, DocumentType, kz_json:get_ne_binary_value([DocumentType, <<"file">>], Uploaded), Contents) of
                {'error', _}=Error -> {Error, Uploaded};
                {'ok', File} ->
                    Sent = kz_json:from_list([{<<"digest">>, Digest}, {<<"file">>, File}]),
                    upload(Id, Types, Documents, kz_json:set_value(DocumentType, Sent, Uploaded))
            end
    end.

-spec uploaded(knm_gen_port_provider:order()) -> kz_json:object().
uploaded(Order) ->
    kz_json:get_json_value(<<"provider_data">>, Order, kz_json:new()).

-spec set_uploaded(knm_gen_port_provider:order(), kz_json:object()) -> knm_gen_port_provider:order().
set_uploaded(Order, Uploaded) ->
    kz_json:set_value(<<"provider_data">>, Uploaded, Order).

-spec send_document(kz_term:ne_binary(), kz_term:ne_binary(), kz_term:api_ne_binary(), binary()) ->
          {'ok', kz_term:api_ne_binary()} | error().
send_document(Id, DocumentType, 'undefined', Contents) ->
    send_file('post', [order_path(Id), "/loas?documentType=", DocumentType], Contents, 'undefined');
send_document(Id, _DocumentType, File, Contents) ->
    send_file('put', [order_path(Id), "/loas/", kz_http_util:urlencode(File)], Contents, File).

%% One that takes the place of another keeps its name.
-spec send_file(atom(), iodata(), binary(), kz_term:api_ne_binary()) -> {'ok', kz_term:api_ne_binary()} | error().
send_file(Method, Path, Contents, File) ->
    case knm_bandwidth2_util:upload(Method, Path, "application/pdf", Contents) of
        {'ok', Rep} -> {'ok', first_known([text(<<"fileName">>, Rep), File])};
        {'error', _}=Error -> Error
    end.

%%------------------------------------------------------------------------------
%% @doc Everything that Bandwidth is told about an order.
%% @end
%%------------------------------------------------------------------------------
-spec details(kz_json:object(), knm_gen_port_provider:order(), kz_time:api_seconds(), kz_json:object()) -> kz_json:object().
details(PortRequest, Order, Date, Known) ->
    Bill = kz_json:get_json_value(<<"bill">>, PortRequest, kz_json:new()),
    Numbers = kz_json:get_list_value(<<"numbers">>, Order, []),
    Common = [{<<"loaAuthorizingPerson">>, text(<<"signee_name">>, PortRequest)}
             ,{<<"requestedFocDate">>, date(Date)}
             | destination(PortRequest, Numbers)
             ],
    Local = [{<<"billingTelephoneNumber">>, e164(text(<<"btn">>, Bill))}
            ,{<<"subscriber">>, subscriber(Bill)}
            ,{<<"wirelessInfo">>, wireless_info(Bill, Known)}
            | partial_port(PortRequest)
            ],
    kz_json:from_list(Common ++ [Field || not is_toll_free(Numbers), Field <- Local]).

date('undefined') -> 'undefined';
date(Date) -> kz_time:iso8601(Date).

-spec subscriber(kz_json:object()) -> kz_json:object().
subscriber(Bill) ->
    {HouseNumber, Street} = street(Bill),
    {Zip, PlusFour} = zip(text(<<"postal_code">>, Bill)),
    Address = [{<<"houseNumber">>, HouseNumber}
              ,{<<"streetName">>, Street}
              ,{<<"addressLine2">>, text(<<"extended_address">>, Bill)}
              ,{<<"city">>, text(<<"locality">>, Bill)}
              ,{<<"stateCode">>, text(<<"region">>, Bill)}
              ,{<<"zip">>, Zip}
              ,{<<"plusFour">>, PlusFour}
              ,{<<"country">>, country(text(<<"country">>, Bill))}
              ],
    kz_json:from_list([{<<"subscriberType">>, <<"BUSINESS">>}
                      ,{<<"businessName">>, text(<<"name">>, Bill)}
                      ,{<<"serviceAddress">>, kz_json:from_list(Address)}
                      ]).

%% Bandwidth has the house number apart from the street, and not every request
%% does.
-spec street(kz_json:object()) -> {kz_term:api_ne_binary(), kz_term:api_ne_binary()}.
street(Bill) ->
    Keys = [<<"street_pre_dir">>, <<"street_address">>, <<"street_type">>, <<"street_post_dir">>],
    Street = kz_binary:join([Part || Key <- Keys, Part <- [text(Key, Bill)], Part =/= 'undefined'], <<" ">>),
    case {text(<<"street_number">>, Bill), re:run(Street, <<"^(\\d\\S*)\\s+(.+)$">>, [{'capture', 'all_but_first', 'binary'}])} of
        {'undefined', {'match', [Number, Name]}} -> {Number, Name};
        {Number, _} when Street =:= <<>> -> {Number, 'undefined'};
        {Number, _} -> {Number, Street}
    end.

-spec zip(kz_term:api_ne_binary()) -> {kz_term:api_ne_binary(), kz_term:api_ne_binary()}.
zip(<<Zip:5/binary, "-", PlusFour:4/binary>>) -> {Zip, PlusFour};
zip(Zip) -> {Zip, 'undefined'}.

-spec country(kz_term:api_ne_binary()) -> kz_term:api_ne_binary().
country(<<"US">>) -> <<"United States">>;
country(<<"CA">>) -> <<"Canada">>;
country(Country) -> Country.

%% The account number is only taken for wireless numbers. When Bandwidth does not
%% say whether they are, it gets what the bill has.
-spec wireless_info(kz_json:object(), kz_json:object()) -> kz_term:api_object().
wireless_info(Bill, Known) ->
    Info = kz_json:from_list([{<<"accountNumber">>, text(<<"account_number">>, Bill)}
                             ,{<<"pinNumber">>, text(<<"pin">>, Bill)}
                             ]),
    case kz_json:is_empty(Info)
        orelse kz_json:is_false(<<"losingCarrierIsWireless">>, Known)
    of
        'true' -> 'undefined';
        'false' -> Info
    end.

%% What happens to the numbers of the account that stay.
-spec partial_port(kz_json:object()) -> kz_term:proplist().
partial_port(PortRequest) ->
    case kz_json:get_list_value(<<"remaining_numbers">>, PortRequest, []) of
        [] -> [{<<"partialPort">>, <<"false">>}];
        [_|_] ->
            [{<<"partialPort">>, <<"true">>}
            ,{<<"newBillingTelephoneNumber">>, e164(text(<<"remaining_btn">>, PortRequest))}
            ]
    end.

-spec e164(kz_term:api_ne_binary()) -> kz_term:api_ne_binary().
e164('undefined') -> 'undefined';
e164(Number) ->
    case re:replace(Number, <<"[^0-9+]">>, <<>>, ['global', {'return', 'binary'}]) of
        <<>> -> Number;
        Digits -> knm_converters:normalize(Digits)
    end.

%% A date that Bandwidth does not offer is not asked for. When it does not say
%% what it offers, it is, and Bandwidth can refuse it.
-spec first_date(knm_gen_port_provider:order(), kz_time:api_seconds()) -> kz_time:api_seconds().
first_date(_Order, 'undefined') -> 'undefined';
first_date(Order, Date) ->
    case available_dates(Order) of
        {'ok', [_|_]=Windows} -> knm_port_carriers:first_date(Windows, Date);
        _ -> Date
    end.

%%------------------------------------------------------------------------------
%% @doc Change an order, given what Bandwidth has of it. The reply does not have
%% all of it, so the order is looked up again.
%% @end
%%------------------------------------------------------------------------------
-spec change(kz_term:ne_binary(), fun((kz_json:object()) -> kz_json:object())) -> order_ret().
change(Id, Fun) ->
    case fetch(Id) of
        {'error', _}=Error -> Error;
        {'ok', Known} ->
            case knm_bandwidth2_util:json('put', order_path(Id), Fun(Known)) of
                {'error', _}=Error -> Error;
                {'ok', _} -> fetch_order(Id)
            end
    end.

%%%=============================================================================
%%% Submitting and canceling
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc An order that was refused is under way again once it is corrected, so only
%% a draft is submitted.
%% @end
%%------------------------------------------------------------------------------
-spec submit_order(knm_gen_port_provider:order()) -> order_ret().
submit_order(Order) ->
    Id = kz_doc:id(Order),
    case fetch_order(Id) of
        {'error', _}=Error -> Error;
        {'ok', Current} ->
            case kz_json:get_ne_binary_value(<<"status">>, Current) of
                ?ORDER_DRAFT -> change(Id, fun submission/1);
                _Status -> {'ok', Current}
            end
    end.

-spec submission(kz_json:object()) -> kz_json:object().
submission(Known) ->
    Fields = [{Key, Value} || Key <- ?ORDER_FIELDS, Value <- [kz_json:get_value(Key, Known)], Value =/= 'undefined', Value =/= 'null'],
    kz_json:from_list([{<<"processingStatus">>, <<"SUBMITTED">>} | Fields]).

-spec cancel_order(knm_gen_port_provider:order()) -> order_ret().
cancel_order(Order) ->
    case knm_bandwidth2_util:json('delete', order_path(kz_doc:id(Order))) of
        {'error', _}=Error -> Error;
        {'ok', _} -> {'ok', canceled_order(Order)}
    end.

%% Bandwidth took the cancellation, also when it cannot be asked what came of it.
-spec canceled_order(knm_gen_port_provider:order()) -> knm_gen_port_provider:order().
canceled_order(Order) ->
    case fetch_order(kz_doc:id(Order)) of
        {'ok', Current} -> Current;
        {'error', {'not_found', _}} -> knm_port_order:set_status(Order, ?ORDER_CANCELED);
        {'error', _Reason} ->
            lager:info("could not look up canceled order ~s: ~p", [kz_doc:id(Order), _Reason]),
            knm_port_order:set_status(Order, ?ORDER_CANCELING)
    end.

%%------------------------------------------------------------------------------
%% @doc The same request cancels an order that was submitted, which must not
%% happen to one that is only taken for a draft here.
%% @end
%%------------------------------------------------------------------------------
-spec delete_order(knm_gen_port_provider:order()) -> 'ok' | error().
delete_order(Order) ->
    Path = order_path(kz_doc:id(Order)),
    case fetch_order(kz_doc:id(Order)) of
        {'error', {'not_found', _}} -> 'ok';
        {'error', _}=Error -> Error;
        {'ok', Current} ->
            case kz_json:get_ne_binary_value(<<"status">>, Current) =:= ?ORDER_DRAFT
                andalso knm_bandwidth2_util:json('delete', Path)
            of
                'false' -> {'error', {'conflict', <<"Bandwidth has this order as submitted.">>}};
                {'ok', _} -> 'ok';
                {'error', {'not_found', _}} -> 'ok';
                {'error', _}=Error -> Error
            end
    end.

-spec available_dates(knm_gen_port_provider:order()) -> {'ok', kz_json:objects()} | error().
available_dates(Order) ->
    case knm_bandwidth2_util:json('get', [order_path(kz_doc:id(Order)), "/availableFocDates"]) of
        {'error', _}=Error -> Error;
        {'ok', Rep} ->
            {'ok', [kz_json:from_list([{<<"start">>, Start}, {<<"end">>, End}])
                    || Window <- kz_json:get_list_value([<<"data">>, <<"focDates">>], Rep, []),
                       Start <- [timestamp(<<"start">>, Window)],
                       End <- [timestamp(<<"end">>, Window)],
                       is_integer(Start),
                       is_integer(End)
                   ]}
    end.

%%%=============================================================================
%%% Notes
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc A note has the user that wrote it. Ours are by the one that made the
%% order.
%% @end
%%------------------------------------------------------------------------------
-spec comments(knm_gen_port_provider:order()) -> {'ok', kz_json:objects()} | error().
comments(Order) ->
    Path = order_path(kz_doc:id(Order)),
    case knm_bandwidth2_util:xml('get', [Path, "/notes"]) of
        {'error', _}=Error -> Error;
        {'ok', 'undefined'} -> {'ok', []};
        {'ok', Xml} ->
            Us = our_user(Path),
            {'ok', [kz_json:from_list([{<<"author">>, author(kz_xml:get_value("UserId/text()", Note), Us)}
                                      ,{<<"content">>, kz_xml:get_value("Description/text()", Note)}
                                      ,{<<"timestamp">>, knm_port_order:timestamp(kz_xml:get_value("LastDateModifier/text()", Note))}
                                      ])
                    || Note <- xmerl_xpath:string("//Note", Xml)
                   ]}
    end.

-spec our_user(iodata()) -> kz_term:api_binary().
our_user(Path) ->
    case knm_bandwidth2_util:xml('get', Path) of
        {'ok', Xml} when Xml =/= 'undefined' -> kz_xml:get_value("//userId/text()", Xml);
        _ -> 'undefined'
    end.

author(Us, Us) when Us =/= 'undefined' -> <<"us">>;
author(_User, _Us) -> <<"carrier">>.

-spec add_comment(knm_gen_port_provider:order(), kz_term:ne_binary()) -> 'ok' | error().
add_comment(Order, Content) ->
    case string:length(Content) > ?MAX_NOTE_LENGTH of
        'true' ->
            {'error', {'bad_request', <<"Bandwidth takes no more than ", (integer_to_binary(?MAX_NOTE_LENGTH))/binary, " characters.">>}};
        'false' ->
            Note = {'Note', [{'Description', [unicode:characters_to_list(Content)]}]},
            Body = unicode:characters_to_binary(xmerl:export_simple([Note], 'xmerl_xml')),
            case knm_bandwidth2_util:xml('post', [order_path(kz_doc:id(Order)), "/notes"], Body) of
                {'ok', _} -> 'ok';
                {'error', _}=Error -> Error
            end
    end.

%%%=============================================================================
%%% What an order is here
%%%=============================================================================

-spec to_order(kz_term:ne_binary(), kz_json:object()) -> knm_gen_port_provider:order().
to_order(Id, Data) ->
    Status = status(text(<<"processingStatus">>, Data)),
    Requested = timestamp(<<"requestedFocDate">>, Data),
    kz_json:from_list([{<<"id">>, Id}
                      ,{<<"reference">>, Id}
                      ,{<<"status">>, Status}
                      ,{<<"numbers">>, numbers(Data)}
                      ,{<<"requested_date">>, Requested}
                      ,{<<"scheduled_date">>, scheduled_date(Status, Data, Requested)}
                      | remarks(Status, Data)
                      ]).

%% A status that is not known yet is of an order that is under way: it must not
%% be taken for one that can be changed, or for one that is done.
-spec status(kz_term:api_ne_binary()) -> kz_term:ne_binary().
status(<<"DRAFT">>) -> ?ORDER_DRAFT;
status(<<"VALIDATE_DRAFT_TFNS">>) -> ?ORDER_DRAFT;
status(<<"VALID_DRAFT_TFNS">>) -> ?ORDER_DRAFT;
status(<<"INVALID_DRAFT_TFNS">>) -> ?ORDER_DRAFT;
status(<<"SUBMITTED">>) -> ?ORDER_SUBMITTED;
status(<<"VALIDATE_TFNS">>) -> ?ORDER_SUBMITTED;
status(<<"PENDING_CARRIER_APPROVAL">>) -> ?ORDER_SUBMITTED;
status(<<"REQUESTED_SUPP">>) -> ?ORDER_SUBMITTED;
status(<<"EXCEPTION">>) -> ?ORDER_EXCEPTION;
status(<<"INVALID_TFNS">>) -> ?ORDER_EXCEPTION;
status(<<"MISSING_REQUIREMENTS">>) -> ?ORDER_EXCEPTION;
status(<<"PENDING_DOCUMENTS">>) -> ?ORDER_EXCEPTION;
status(<<"FOC">>) -> ?ORDER_SCHEDULED;
status(<<"COMPLETE">>) -> ?ORDER_PORTED;
status(<<"REQUESTED_CANCEL">>) -> ?ORDER_CANCELING;
status(<<"CANCELLED">>) -> ?ORDER_CANCELED;
status(_Status) ->
    lager:warning("bandwidth order has unknown status ~p", [_Status]),
    ?ORDER_SUBMITTED.

-spec numbers(kz_json:object()) -> kz_term:ne_binaries() | 'undefined'.
numbers(Data) ->
    case kz_json:get_list_value(<<"phoneNumbers">>, Data, []) of
        [] -> 'undefined';
        Numbers -> lists:usort([knm_converters:normalize(Number) || Number <- Numbers])
    end.

%% The documentation of `v2' does not name the date that was confirmed. It is
%% `ActualFocDate' in `v1' and in the notifications.
-spec scheduled_date(kz_term:ne_binary(), kz_json:object(), kz_time:api_seconds()) -> kz_time:api_seconds().
scheduled_date(?ORDER_SCHEDULED, Data, Requested) ->
    first_known([actual_date(Data), Requested]);
scheduled_date(_Status, Data, _Requested) ->
    actual_date(Data).

actual_date(Data) ->
    first_known([timestamp(<<"actualFocDate">>, Data), timestamp(<<"actualFOCDate">>, Data)]).

first_known(Values) ->
    hd([Value || Value <- Values, Value =/= 'undefined'] ++ ['undefined']).

%% What is wrong with an order is why it was refused, or what a draft lacks.
-spec remarks(kz_term:ne_binary(), kz_json:object()) -> kz_term:proplist().
remarks(?ORDER_DRAFT, Data) ->
    Checking = [<<"the check of the toll-free numbers">> || text(<<"processingStatus">>, Data) =:= <<"VALIDATE_DRAFT_TFNS">>],
    [{<<"missing">>, Checking ++ [Text || {_Code, Text} <- found_wrong(Data)]}];
remarks(?ORDER_EXCEPTION, Data) ->
    [{<<"problems">>, [kz_json:from_list([{<<"code">>, Code}, {<<"message">>, Text}]) || {Code, Text} <- found_wrong(Data)]}];
remarks(_Status, _Data) -> [].

-spec found_wrong(kz_json:object()) -> [{kz_term:ne_binary(), kz_term:ne_binary()}].
found_wrong(Data) ->
    Requirements = kz_json:get_list_value(<<"missingRequirements">>, Data, []),
    [{kz_term:to_binary(kz_json:get_value(CodeKey, Item, <<"refused">>)), Text}
     || {CodeKey, Items} <- [{<<"requirement">>, Requirements}, {<<"code">>, errors(Data)}],
        Item <- Items,
        Text <- [text(<<"description">>, Item)],
        Text =/= 'undefined'
    ].

%% The toll-free checks have a list of their own.
-spec errors(kz_json:object()) -> kz_json:objects().
errors(Data) ->
    lists:append([case kz_json:get_value(Key, Data) of
                      List when is_list(List) -> List;
                      Error -> [Error || kz_json:is_json_object(Error)]
                  end
                  || Key <- [<<"errors">>
                            ,[<<"tollFreeValidationErrors">>, <<"errorList">>]
                            ,<<"tollFreeValidationErrors">>
                            ]
                 ]).

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec order_path(kz_term:ne_binary()) -> iodata().
order_path(OrderId) -> ["portins/", kz_http_util:urlencode(OrderId)].

-spec texts(string(), kz_types:xml_el()) -> kz_term:ne_binaries().
texts(XPath, Xml) ->
    [Text || El <- xmerl_xpath:string(XPath, Xml), Text <- [kz_xml:get_value("text()", El)], Text =/= 'undefined'].

-spec text(kz_json:get_key(), kz_json:object()) -> kz_term:api_ne_binary().
text(Key, JObj) ->
    case kz_json:get_value(Key, JObj) of
        ?NE_BINARY=Text -> Text;
        _ -> 'undefined'
    end.

-spec timestamp(kz_json:get_key(), kz_json:object()) -> kz_time:api_seconds().
timestamp(Key, JObj) ->
    knm_port_order:timestamp(text(Key, JObj)).
