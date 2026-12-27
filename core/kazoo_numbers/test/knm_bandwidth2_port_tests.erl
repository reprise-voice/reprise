%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Tests for port-in orders at Bandwidth, against what its documentation
%%% says that the API takes and answers.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_bandwidth2_port_tests).

-include_lib("eunit/include/eunit.hrl").

-define(N1, <<"+19195551234">>).
-define(N2, <<"+19195551235">>).
-define(N3, <<"+13035551236">>).
-define(TOLL_FREE, <<"+18005551237">>).
-define(PORT_ID, <<"0123456789abcdef0123456789abcdef">>).
-define(V1, "https://api.bandwidth.com/api/v1/accounts/9900/").
-define(V2, "https://api.bandwidth.com/api/v2/accounts/9900/").

port_test_() ->
    {'foreach'
    ,fun setup/0
    ,fun(_) -> meck:unload(), ets:delete('bw') end
    ,[{"a draft for each group that is ported together", fun drafts/0}
     ,{"numbers that cannot be ported are named, with the reason, and no draft is made", fun not_portable/0}
     ,{"an order gets all that the request says", fun details/0}
     ,{"a street without its number apart, and a long zip", fun address/0}
     ,{"numbers of the account that stay need a new billing number", fun partial/0}
     ,{"wireless details are left out when the losing carrier has no wireless", fun not_wireless/0}
     ,{"toll-free orders name who answers for the numbers, and no subscriber", fun toll_free/0}
     ,{"a document is sent once, and one that changed replaces the old", fun documents/0}
     ,{"what was sent before something failed is replaced, and not sent twice", fun documents_and_failure/0}
     ,{"a draft whose status is not in the reply is a draft", fun no_status/0}
     ,{"an order is submitted with all that is on it", fun submit/0}
     ,{"an order that is under way is not submitted again", fun submit_twice/0}
     ,{"only a draft is deleted", fun delete/0}
     ,{"an order that Bandwidth took a cancellation for is canceling, also when it cannot be looked up", fun cancel_unseen/0}
     ,{"what was refused, and what is missing", fun remarks/0}
     ,{"the date and the end of a port", fun dates/0}
     ,{"the orders of a port request, and of no other", fun find/0}
     ,{"notes, by us and by Bandwidth", fun notes/0}
     ]
    }.

%%% Tests

drafts() ->
    {'ok', Orders} = knm_bandwidth2_port:create_orders(port_request(), [?N1, ?N2, ?N3]),
    ?assertEqual([[?N1, ?N2], [?N3]], [value(<<"numbers">>, O) || O <- Orders]),
    ?assertEqual([<<"draft">>, <<"draft">>], [value(<<"status">>, O) || O <- Orders]),
    [Sent, _] = bodies('post', "portins"),
    ?assertEqual({<<"DRAFT">>, ?PORT_ID, 743, 303939}
                ,{value(<<"processingStatus">>, Sent), value(<<"customerOrderId">>, Sent), value(<<"subAccountId">>, Sent), value(<<"locationId">>, Sent)}
                ).

not_portable() ->
    flag('not_portable', [?N3]),
    {'error', {'not_portable', Message}} = knm_bandwidth2_port:create_orders(port_request(), [?N1, ?N3]),
    ?assertEqual(<<"Bandwidth cannot port +13035551236 (Rate center is not covered).">>, Message),
    ?assertEqual([], bodies('post', "portins")).

details() ->
    [Order] = draft([?N1]),
    flag('focDates', [{<<"2027-03-10T15:00:00.000Z">>, <<"2027-03-10T23:00:00Z">>}, {<<"2027-03-12T15:00:00Z">>, <<"2027-03-12T23:00:00Z">>}]),
    {'ok', [Updated]} = knm_bandwidth2_port:update_orders(port_request(), #{}, seconds({{2027, 3, 11}, {0, 0, 0}}), [Order]),
    [Sent] = bodies('put', "portins/ord-1"),
    ?assertEqual(<<"2027-03-12T15:00:00Z">>, value(<<"requestedFocDate">>, Sent)),
    ?assertEqual(seconds({{2027, 3, 12}, {15, 0, 0}}), value(<<"requested_date">>, Updated)),
    ?assertEqual(<<"Pat Doe">>, value(<<"loaAuthorizingPerson">>, Sent)),
    ?assertEqual(<<"+19195551234">>, value(<<"billingTelephoneNumber">>, Sent)),
    ?assertEqual({<<"123">>, <<"N Main St">>, <<"27601">>, <<"United States">>}
                ,list_to_tuple([value([<<"subscriber">>, <<"serviceAddress">>, Key], Sent)
                                || Key <- [<<"houseNumber">>, <<"streetName">>, <<"zip">>, <<"country">>]
                               ])
                ),
    ?assertEqual({<<"BUSINESS">>, <<"Acme">>}, {value([<<"subscriber">>, <<"subscriberType">>], Sent), value([<<"subscriber">>, <<"businessName">>], Sent)}),
    ?assertEqual({<<"A-1">>, <<"9999">>}, {value([<<"wirelessInfo">>, <<"accountNumber">>], Sent), value([<<"wirelessInfo">>, <<"pinNumber">>], Sent)}),
    ?assertEqual({<<"false">>, [?N1], 'undefined'}
                ,{value(<<"partialPort">>, Sent), value(<<"phoneNumbers">>, Sent), value(<<"processingStatus">>, Sent)}
                ).

address() ->
    Bill = [{[<<"bill">>, <<"street_number">>], 'null'}
           ,{[<<"bill">>, <<"street_pre_dir">>], 'null'}
           ,{[<<"bill">>, <<"street_address">>], <<"12-B Old Mill Rd">>}
           ,{[<<"bill">>, <<"street_type">>], 'null'}
           ,{[<<"bill">>, <<"postal_code">>], <<"27601-1234">>}
           ],
    Address = value([<<"subscriber">>, <<"serviceAddress">>], update(kz_json:set_values(Bill, port_request()))),
    ?assertEqual([<<"12-B">>, <<"Old Mill Rd">>, <<"27601">>, <<"1234">>]
                ,[value(Key, Address) || Key <- [<<"houseNumber">>, <<"streetName">>, <<"zip">>, <<"plusFour">>]]
                ).

partial() ->
    Fields = [{<<"remaining_numbers">>, [?N2]}, {<<"remaining_btn">>, <<"(919) 555-1235">>}],
    Sent = update(kz_json:set_values(Fields, port_request())),
    ?assertEqual({<<"true">>, ?N2}, {value(<<"partialPort">>, Sent), value(<<"newBillingTelephoneNumber">>, Sent)}).

not_wireless() ->
    [Order] = draft([?N1]),
    set(<<"ord-1">>, [{<<"losingCarrierIsWireless">>, <<"false">>}]),
    {'ok', _} = knm_bandwidth2_port:update_orders(port_request(), #{}, 'undefined', [Order]),
    ?assertEqual('undefined', value(<<"wirelessInfo">>, hd(bodies('put', "portins/ord-1")))).

toll_free() ->
    [Order] = draft([?TOLL_FREE]),
    {'ok', _} = knm_bandwidth2_port:update_orders(port_request(), #{}, 'undefined', [Order]),
    [Sent] = bodies('put', "portins/ord-1"),
    ?assertEqual({<<"JYT01">>, 'undefined', 'undefined'}
                ,{value(<<"targetRespOrgId">>, Sent), value(<<"subscriber">>, Sent), value(<<"wirelessInfo">>, Sent)}
                ).

documents() ->
    [Order] = draft([?N1]),
    Update = fun(Documents, Known) ->
                     {'ok', [Updated]} = knm_bandwidth2_port:update_orders(port_request(), Documents, 'undefined', [Known]),
                     Updated
             end,
    First = Update(#{'loa' => {<<"loa.pdf">>, <<"%PDF one">>}, 'bill' => {<<"bill.pdf">>, <<"%PDF bill">>}}, Order),
    ?assertEqual([{'post', "portins/ord-1/loas?documentType=LOA", <<"%PDF one">>}
                 ,{'post', "portins/ord-1/loas?documentType=INVOICE", <<"%PDF bill">>}
                 ]
                ,uploads()
                ),
    Again = Update(#{'loa' => {<<"loa.pdf">>, <<"%PDF one">>}}, First),
    ?assertEqual(2, length(uploads())),
    _ = Update(#{'loa' => {<<"loa.pdf">>, <<"%PDF two">>}}, Again),
    ?assertEqual({'put', "portins/ord-1/loas/file-1.pdf", <<"%PDF two">>}, lists:last(uploads())).

documents_and_failure() ->
    Orders = draft([?N1, ?N3]),
    Update = fun(Contents, Known) ->
                     knm_bandwidth2_port:update_orders(port_request(), #{'loa' => {<<"loa.pdf">>, Contents}}, 'undefined', Known)
             end,
    flag('refuse_put', <<"ord-2">>),
    {'error', {_, <<"Bad address">>}, Left} = Update(<<"%PDF one">>, Orders),
    ?assertEqual([kz_doc:id(O) || O <- Orders], [kz_doc:id(O) || O <- Left]),
    ?assertEqual(['post', 'post'], [Method || {Method, _, _} <- uploads()]),
    flag('refuse_put', 'undefined'),
    {'ok', Updated} = Update(<<"%PDF one">>, Left),
    ?assertEqual(2, length(uploads())),
    {'ok', _} = Update(<<"%PDF two">>, Updated),
    ?assertEqual(['post', 'post', 'put', 'put'], [Method || {Method, _, _} <- uploads()]),
    %% the letter went, and the bill did not
    [Other] = draft([?N2]),
    flag('refuse_bill', 'true'),
    Both = #{'loa' => {<<"loa.pdf">>, <<"%PDF one">>}, 'bill' => {<<"bill.pdf">>, <<"%PDF bill">>}},
    {'error', _, [Half]} = knm_bandwidth2_port:update_orders(port_request(), Both, 'undefined', [Other]),
    ?assertNotEqual('undefined', value([<<"provider_data">>, <<"LOA">>, <<"file">>], Half)),
    ?assertEqual('undefined', value([<<"provider_data">>, <<"INVOICE">>], Half)).

no_status() ->
    flag('short_reply', 'true'),
    [Order] = draft([?N1]),
    ?assertEqual({<<"draft">>, [?N1]}, {value(<<"status">>, Order), value(<<"numbers">>, Order)}).

submit() ->
    [Order] = draft([?N1]),
    {'ok', _} = knm_bandwidth2_port:update_orders(port_request(), #{}, 'undefined', [Order]),
    {'ok', Submitted} = knm_bandwidth2_port:submit_order(Order),
    ?assertEqual(<<"submitted">>, value(<<"status">>, Submitted)),
    [Draft, Sent] = bodies('put', "portins/ord-1"),
    ?assertEqual(<<"SUBMITTED">>, value(<<"processingStatus">>, Sent)),
    ?assert(kz_json:are_equal(Draft, kz_json:delete_key(<<"processingStatus">>, Sent))).

submit_twice() ->
    [Order] = draft([?N1]),
    set(<<"ord-1">>, [{<<"processingStatus">>, <<"SUBMITTED">>}]),
    {'ok', Submitted} = knm_bandwidth2_port:submit_order(Order),
    ?assertEqual(<<"submitted">>, value(<<"status">>, Submitted)),
    ?assertEqual([], bodies('put', "portins/ord-1")).

delete() ->
    [Order] = draft([?N1]),
    set(<<"ord-1">>, [{<<"processingStatus">>, <<"FOC">>}]),
    ?assertMatch({'error', {'conflict', _}}, knm_bandwidth2_port:delete_order(Order)),
    ?assertEqual([], calls('delete')),
    {'ok', Canceling} = knm_bandwidth2_port:cancel_order(Order),
    ?assertEqual(<<"canceling">>, value(<<"status">>, Canceling)),
    set(<<"ord-1">>, [{<<"processingStatus">>, <<"DRAFT">>}]),
    ?assertEqual('ok', knm_bandwidth2_port:delete_order(Order)),
    ets:delete('bw', {'order', <<"ord-1">>}),
    ?assertEqual('ok', knm_bandwidth2_port:delete_order(Order)).

cancel_unseen() ->
    [Order] = draft([?N1]),
    set(<<"ord-1">>, [{<<"processingStatus">>, <<"SUBMITTED">>}]),
    flag('down_after_delete', 'true'),
    {'ok', Canceling} = knm_bandwidth2_port:cancel_order(Order),
    ?assertEqual({<<"canceling">>, [?N1]}, {value(<<"status">>, Canceling), value(<<"numbers">>, Canceling)}),
    ?assertEqual(1, length(calls('delete'))),
    %% and one that it refuses is not
    ?assertMatch({'error', {'no_response', _}}, knm_bandwidth2_port:cancel_order(Order)).

remarks() ->
    _ = draft([?N1]),
    Errors = [kz_json:from_list([{<<"code">>, 7205}, {<<"description">>, <<"Address does not match">>}])],
    set(<<"ord-1">>, [{<<"processingStatus">>, <<"EXCEPTION">>}, {<<"errors">>, Errors}]),
    {'ok', Refused} = knm_bandwidth2_port:fetch_order(<<"ord-1">>),
    [Problem] = value(<<"problems">>, Refused),
    ?assertEqual({<<"exception">>, <<"7205">>, <<"Address does not match">>}
                ,{value(<<"status">>, Refused), value(<<"code">>, Problem), value(<<"message">>, Problem)}
                ),
    set(<<"ord-1">>, [{<<"processingStatus">>, <<"DRAFT">>}]),
    {'ok', Draft} = knm_bandwidth2_port:fetch_order(<<"ord-1">>),
    ?assertEqual([<<"Address does not match">>], value(<<"missing">>, Draft)),
    set(<<"ord-1">>, [{<<"processingStatus">>, <<"SOMETHING_NEW">>}]),
    {'ok', Unknown} = knm_bandwidth2_port:fetch_order(<<"ord-1">>),
    ?assertEqual(<<"submitted">>, value(<<"status">>, Unknown)).

dates() ->
    _ = draft([?N1]),
    Read = fun(Fields) ->
                   set(<<"ord-1">>, Fields),
                   {'ok', Order} = knm_bandwidth2_port:fetch_order(<<"ord-1">>),
                   {value(<<"status">>, Order), value(<<"scheduled_date">>, Order)}
           end,
    Requested = {<<"requestedFocDate">>, <<"2027-03-11T16:30:00.000Z">>},
    ?assertEqual({<<"submitted">>, 'undefined'}, Read([Requested, {<<"processingStatus">>, <<"SUBMITTED">>}])),
    ?assertEqual({<<"scheduled">>, seconds({{2027, 3, 11}, {16, 30, 0}})}, Read([{<<"processingStatus">>, <<"FOC">>}])),
    ?assertEqual({<<"scheduled">>, seconds({{2027, 3, 12}, {16, 30, 0}})}, Read([{<<"actualFocDate">>, <<"2027-03-12T16:30:00Z">>}])),
    ?assertMatch({<<"ported">>, _}, Read([{<<"processingStatus">>, <<"COMPLETE">>}])).

find() ->
    _ = draft([?N1]),
    _ = draft([?N2]),
    set(<<"ord-2">>, [{<<"customerOrderId">>, <<"another">>}]),
    flag('listed', [<<"ord-1">>, <<"ord-2">>, <<"gone">>]),
    {'ok', [Order]} = knm_bandwidth2_port:find_orders(?PORT_ID),
    ?assertEqual({<<"ord-1">>, [?N1]}, {kz_doc:id(Order), value(<<"numbers">>, Order)}),
    flag('listed', []),
    ?assertEqual({'ok', []}, knm_bandwidth2_port:find_orders(?PORT_ID)),
    flag('down', 'true'),
    ?assertMatch({'error', {'no_response', _}}, knm_bandwidth2_port:find_orders(?PORT_ID)).

notes() ->
    [Order] = draft([?N1]),
    {'ok', Comments} = knm_bandwidth2_port:comments(Order),
    ?assertEqual([{<<"us">>, <<"Please hurry">>, seconds({{2014, 11, 16}, {4, 1, 10}})}
                 ,{<<"carrier">>, <<"We do">>, seconds({{2014, 11, 17}, {4, 1, 10}})}
                 ]
                ,[{value(<<"author">>, C), value(<<"content">>, C), value(<<"timestamp">>, C)} || C <- Comments]
                ),
    ?assertEqual('ok', knm_bandwidth2_port:add_comment(Order, <<"Müller & Söhne <urgent>"/utf8>>)),
    [Body] = [Body || {'post', ?V1 "portins/ord-1/notes", _, Body} <- requests()],
    ?assertNotEqual('nomatch', binary:match(Body, <<"<Note><Description>Müller &amp; Söhne &lt;urgent&gt;</Description></Note>"/utf8>>)),
    ?assertMatch({'error', {'bad_request', _}}, knm_bandwidth2_port:add_comment(Order, binary:copy(<<"a">>, 501))).

%%% Steps

draft(Numbers) ->
    {'ok', Orders} = knm_bandwidth2_port:create_orders(port_request(), Numbers),
    Orders.

update(PortRequest) ->
    [Order] = draft([?N1]),
    {'ok', _} = knm_bandwidth2_port:update_orders(PortRequest, #{}, 'undefined', [Order]),
    hd(bodies('put', "portins/ord-1")).

port_request() ->
    Bill = [{<<"name">>, <<"Acme">>}
           ,{<<"street_number">>, <<"123">>}
           ,{<<"street_pre_dir">>, <<"N">>}
           ,{<<"street_address">>, <<"Main">>}
           ,{<<"street_type">>, <<"St">>}
           ,{<<"locality">>, <<"Raleigh">>}
           ,{<<"region">>, <<"NC">>}
           ,{<<"postal_code">>, <<"27601">>}
           ,{<<"country">>, <<"US">>}
           ,{<<"btn">>, <<"9195551234">>}
           ,{<<"account_number">>, <<"A-1">>}
           ,{<<"pin">>, <<"9999">>}
           ],
    kz_json:from_list([{<<"_id">>, ?PORT_ID}, {<<"signee_name">>, <<"Pat Doe">>}, {<<"bill">>, kz_json:from_list(Bill)}]).

value(Key, JObj) -> kz_json:get_value(Key, JObj).

seconds(DateTime) -> calendar:datetime_to_gregorian_seconds(DateTime).

flag(Key, Value) -> ets:insert('bw', {Key, Value}).
flag_of(Key, Default) -> props:get_value(Key, ets:lookup('bw', Key), Default).

requests() -> [Request || {{'request', _}, Request} <- lists:sort(ets:tab2list('bw'))].
calls(Method) -> [Url || {M, Url, _, _} <- requests(), M =:= Method].
bodies(Method, Path) ->
    [kz_json:decode(Body) || {M, Url, _, Body} <- requests(), M =:= Method, Url =:= ?V2 ++ Path].
uploads() ->
    [{Method, Url -- ?V2, Body} || {Method, Url, Headers, Body} <- requests(), props:get_value("Content-Type", Headers) =:= "application/pdf"].

%%% Bandwidth

setup() ->
    _ = ets:new('bw', ['named_table', 'public']),
    meck:new(['kapps_config', 'kz_cache', 'kz_http'], ['passthrough']),
    Settings = #{<<"account_id">> => <<"9900">>, <<"site_id">> => <<"743">>, <<"sip_peer">> => <<"303939">>},
    meck:expect('kapps_config', 'get_binary', fun(_, Key, Default) -> maps:get(Key, Settings, Default) end),
    meck:expect('kapps_config', 'get_ne_binary', fun(_, _) -> 'undefined' end),
    meck:expect('kapps_config', 'get_ne_binary', fun(_, _, Default) -> Default end),
    meck:expect('kz_cache', 'peek_local', fun(_, _) -> {'ok', <<"token">>} end),
    meck:expect('kz_http', 'req'
               ,fun(Method, Url, Headers, Body, _) ->
                        ets:insert('bw', {{'request', erlang:unique_integer(['monotonic'])}, {Method, Url, Headers, Body}}),
                        case flag_of('down', 'false') of
                            'true' -> {'error', 'timeout'};
                            'false' -> answer(Method, Url, Body)
                        end
                end).

answer('post', ?V2 "porting/portability/phoneNumbers", Body) ->
    Not = flag_of('not_portable', []),
    Numbers = value(<<"phoneNumbers">>, kz_json:decode(Body)),
    Groups = maps:values(maps:groups_from_list(fun(Number) -> binary:part(Number, 0, 5) end, Numbers -- Not)),
    json(200, [{[<<"data">>, <<"portablePhoneNumbers">>], [kz_json:from_list([{<<"phoneNumbers">>, Group}]) || Group <- lists:reverse(lists:sort(Groups))]}
              ,{[<<"data">>, <<"nonPortablePhoneNumbers">>]
               ,[kz_json:from_list([{<<"phoneNumber">>, Number}, {<<"reasons">>, [<<"Rate center is not covered">>]}]) || Number <- Not]
               }
              ]);
answer('post', ?V2 "portins", Body) ->
    Id = <<"ord-", (integer_to_binary(length(bodies('post', "portins"))))/binary>>,
    Order = kz_json:set_value(<<"orderId">>, Id, kz_json:decode(Body)),
    ets:insert('bw', {{'order', Id}, Order}),
    case flag_of('short_reply', 'false') of
        'true' -> json(201, [{<<"orderId">>, Id}]);
        'false' -> {'ok', 201, [], kz_json:encode(Order)}
    end;
answer(Method, ?V2 "portins/" ++ Path, Body) ->
    [Id | Rest] = string:split(Path, "/"),
    case ets:lookup('bw', {'order', list_to_binary(Id)}) of
        [] -> json(404, [{<<"errors">>, [kz_json:from_list([{<<"code">>, 7300}, {<<"description">>, <<"No such order">>}])]}]);
        [{Key, Order}] -> order_answer(Method, Rest, Key, Order, Body)
    end;
answer('get', ?V1 "portins?" ++ Query, _) ->
    "page=1&size=300&customerOrderId=" ++ _ = Query,
    case flag_of('listed', []) of
        [] -> {'ok', 204, [], <<>>};
        Ids ->
            Rows = [["<lnpPortInfoForGivenStatus><CountOfTNs>1</CountOfTNs><OrderId>", Id, "</OrderId></lnpPortInfoForGivenStatus>"] || Id <- Ids],
            {'ok', 200, [], iolist_to_binary(["<?xml version=\"1.0\"?><LNPResponseWrapper><TotalCount>1</TotalCount>", Rows, "</LNPResponseWrapper>"])}
    end;
answer('get', ?V1 "portins/ord-1", _) ->
    {'ok', 200, [], <<"<?xml version=\"1.0\"?><LnpOrderResponse><userId>us</userId></LnpOrderResponse>">>};
answer('get', ?V1 "portins/ord-1/notes", _) ->
    {'ok', 200, [], <<"<?xml version=\"1.0\"?><Notes>"
                      "<Note><Id>1</Id><UserId>us</UserId><Description>Please hurry</Description><LastDateModifier>2014-11-16T04:01:10.000Z</LastDateModifier></Note>"
                      "<Note><Id>2</Id><UserId>lnp</UserId><Description>We do</Description><LastDateModifier>2014-11-17T04:01:10.000Z</LastDateModifier></Note>"
                      "</Notes>">>};
answer('post', ?V1 "portins/ord-1/notes", _) -> {'ok', 201, [], <<>>}.

order_answer('get', [], _Key, Order, _) -> {'ok', 200, [], kz_json:encode(Order)};
order_answer('put', [], {'order', Id}=Key, Order, Body) ->
    case flag_of('refuse_put', 'undefined') of
        Id -> refused(<<"Bad address">>);
        _ -> put_order(Id, Key, Order, Body)
    end;
order_answer('delete', [], Key, Order, _) ->
    flag('down', flag_of('down_after_delete', 'false')),
    ets:insert('bw', {Key, kz_json:set_value(<<"processingStatus">>, <<"REQUESTED_CANCEL">>, Order)}),
    {'ok', 204, [], <<>>};
order_answer('get', ["availableFocDates"], _Key, _Order, _) ->
    json(200, [{[<<"data">>, <<"focDates">>]
               ,[kz_json:from_list([{<<"start">>, Start}, {<<"end">>, End}]) || {Start, End} <- flag_of('focDates', [])]
               }]);
order_answer('post', ["loas" ++ Query], _Key, _Order, _) ->
    case flag_of('refuse_bill', 'false')
        andalso lists:suffix("INVOICE", Query)
    of
        'true' -> refused(<<"Too large">>);
        'false' -> uploaded()
    end;
order_answer('put', ["loas/" ++ File], _Key, _Order, _) ->
    json(200, [{<<"fileName">>, list_to_binary(File)}]).

%% what is left out is cleared
put_order(Id, Key, Order, Body) ->
    Kept = [{Field, value(Field, Order)} || Field <- [<<"processingStatus">>, <<"losingCarrierIsWireless">>], value(Field, Order) =/= 'undefined'],
    New = kz_json:merge(kz_json:from_list([{<<"orderId">>, Id} | Kept]), kz_json:decode(Body)),
    ets:insert('bw', {Key, New}),
    json(200, [{<<"orderId">>, Id}]).

refused(Description) ->
    json(400, [{<<"errors">>, [kz_json:from_list([{<<"code">>, 7205}, {<<"description">>, Description}])]}]).

uploaded() ->
    json(201, [{<<"fileName">>, <<"file-", (integer_to_binary(length(uploads())))/binary, ".pdf">>}, {<<"resultCode">>, 0}]).

json(Code, Fields) -> {'ok', Code, [], kz_json:encode(kz_json:set_values(Fields, kz_json:new()))}.

set(Id, Fields) ->
    [{Key, Order}] = ets:lookup('bw', {'order', Id}),
    ets:insert('bw', {Key, kz_json:set_values(Fields, Order)}).
