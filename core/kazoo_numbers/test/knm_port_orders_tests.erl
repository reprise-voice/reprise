%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Tests for port requests that a carrier carries out, from the review to the
%%% numbers being in service.
%%%
%%% Telnyx is a table of orders here that answers the API as it is documented,
%%% another carrier is {@link knm_other_port},
%%% and the database is a table that refuses a save of an old revision.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_port_orders_tests).

-include_lib("eunit/include/eunit.hrl").
-include("../src/knm.hrl").
-include("../include/knm_port_request.hrl").

-define(ID, <<"port0000000000000000000000000001">>).
-define(N1, <<"+14155550101">>).
-define(N2, <<"+14155550102">>).
-define(TOLL_FREE, <<"+18005550103">>).

-define(WINDOW, <<"2027-03-10T15:00:00Z">>).
-define(FOC, <<"2027-03-11T16:30:00.123456Z">>).

orders_test_() ->
    Tests = review() ++ carrier() ++ trouble() ++ cancel() ++ several_nodes() ++ other_carrier() ++ several_carriers() ++ split() ++ no_drafts(),
    {'setup'
    ,fun mock/0
    ,fun(_) -> meck:unload() end
    ,{'foreach', fun setup/0, fun cleanup/1, [{Name, Test} || {Name, Test} <- Tests]}
    }.

%% A test runs in a process of its own, so what answers for Telnyx is put there.
run(Test) ->
    fun() ->
            put('telnyx2_http', fun telnyx/4),
            Test()
    end.

setup() ->
    _ = ets:new('db', ['named_table', 'public']),
    _ = ets:new('orders', ['named_table', 'public', 'ordered_set']),
    _ = ets:new('log', ['named_table', 'public', 'ordered_set']),
    _ = ets:new('flags', ['named_table', 'public']),
    _ = knm_other_port:start(),
    {'ok', _} = save(request()),
    'ok'.

cleanup(_) ->
    knm_other_port:stop(),
    [ets:delete(Table) || Table <- ['db', 'orders', 'log', 'flags']].

mock() ->
    Mocked = ['kapps_config', 'kapps_account_config', 'kapps_util', 'kz_datamgr', 'kapps_notify_publisher'
             ,'kzd_accounts', 'kzd_users', 'knm_ops', 'kz_cache'
             ],
    meck:new(Mocked, ['passthrough']),
    meck:expect('kapps_config', 'get_is_true', fun(_, _, Default) -> Default end),
    meck:expect('kapps_config', 'get_ne_binary', fun(_, <<"connection_id">>) -> <<"conn1">>; (_, _) -> 'undefined' end),
    meck:expect('kapps_account_config', 'get_from_reseller'
               ,fun(_, _, <<"port_providers">>, _) -> flag('providers', [<<"knm_telnyx2_port">>]);
                   (_, _, _, Default) -> Default
                end),
    meck:expect('kapps_util', 'get_master_account_id', fun() -> {'ok', ?MASTER_ACCOUNT_ID} end),
    meck:expect('kzd_accounts', 'fetch_name', fun(_) -> <<"Acme">> end),
    meck:expect('kzd_users', 'fetch', fun(_, _) -> {'error', 'not_found'} end),
    meck:expect('kz_datamgr', 'open_doc', fun(?KZ_PORT_REQUESTS_DB, Id) -> {'ok', doc(Id)} end),
    meck:expect('kz_datamgr', 'save_doc', fun(?KZ_PORT_REQUESTS_DB, Doc) -> save(Doc) end),
    meck:expect('kz_datamgr', 'fetch_attachment', fun(?KZ_PORT_REQUESTS_DB, ?ID, Name) -> {'ok', <<"pdf of ", Name/binary>>} end),
    meck:expect('kz_datamgr', 'get_result_keys', fun(_, _, [{'keys', Numbers}]) -> log({'reconciled', lists:sort(Numbers)}), {'ok', []} end),
    meck:expect('kapps_notify_publisher', 'cast', fun(Req, Publisher) -> log({'mail', Publisher, Req}) end),
    meck:expect('knm_ops', 'create'
               ,fun(Numbers, Options) ->
                        Module = props:get_value('port_in_module_name', Options),
                        log({'create', lists:sort(Numbers), Module}),
                        case flag('failed_module', 'undefined') of
                            Module when Module =/= 'undefined' -> #{'succeeded' => [], 'failed' => #{hd(Numbers) => kz_json:new()}};
                            _ -> #{'succeeded' => Numbers, 'failed' => flag('failed_numbers', #{})}
                        end
                end),
    meck:expect('knm_ops', 'get', fun(Numbers) -> knm_pipe:new([], [], Numbers, 'not_found') end),
    meck:expect('kz_cache', 'peek_local', fun(_, Key) -> peek(flag({'cache', Key}, 'undefined')) end),
    meck:expect('kz_cache', 'store_local', fun(_, Key, Value, _) -> flag_set({'cache', Key}, Value), 'ok' end).

peek('undefined') -> {'error', 'not_found'};
peek(Value) -> {'ok', Value}.

request() ->
    Bill = [{<<"name">>, <<"Acme, Inc.">>}
           ,{<<"account_number">>, <<"A-1">>}
           ,{<<"btn">>, <<"(415) 555-0101">>}
           ,{<<"street_number">>, <<"1">>}
           ,{<<"street_address">>, <<"Main">>}
           ,{<<"street_type">>, <<"St">>}
           ,{<<"locality">>, <<"San Francisco">>}
           ,{<<"region">>, <<"CA">>}
           ,{<<"postal_code">>, <<"94105">>}
           ,{<<"country">>, <<"US">>}
           ],
    kz_json:from_list_recursive(
      [{<<"_id">>, ?ID}
      ,{<<"pvt_type">>, ?TYPE_PORT_REQUEST}
      ,{<<"pvt_account_id">>, ?RESELLER_ACCOUNT_ID}
      ,{<<"pvt_port_state">>, ?PORT_SUBMITTED}
      ,{<<"name">>, <<"Office">>}
      ,{<<"numbers">>, [{?N1, [{<<"used_by">>, <<"callflow">>}]}, {?N2, kz_json:new()}]}
      ,{<<"bill">>, Bill}
      ,{<<"signee_name">>, <<"Pat Doe">>}
      ,{<<"transfer_date">>, wanted()}
      ,{<<"_attachments">>, [{<<"form.pdf">>, [{<<"digest">>, <<"d1">>}]}
                            ,{<<"bill.pdf">>, [{<<"digest">>, <<"d2">>}]}
                            ,{<<"notes.pdf">>, [{<<"digest">>, <<"d3">>}]}
                            ]}
      ]).

%% Noon UTC, as the port wizard saves a day.
wanted() -> calendar:datetime_to_gregorian_seconds({{2027, 3, 10}, {12, 0, 0}}).

%%% The review

review() ->
    [{"a submitted request is drafted, and nothing is ordered"
     ,run(fun() ->
                  sync(),
                  [Order] = orders(),
                  ?assertEqual(<<"draft">>, value(<<"status">>, Order)),
                  ?assertEqual([?N1, ?N2], value(<<"numbers">>, Order)),
                  ?assertEqual(?PORT_SUBMITTED, state()),
                  ?assertEqual([], requests("confirm")),
                  ?assertEqual([], mails())
          end)
     }
    ,{"the draft says what the request says"
     ,run(fun() ->
                  sync(),
                  [Body] = [B || {_, 'patch', _, B} <- ets:tab2list('log')],
                  ?assertEqual(<<"Acme, Inc.">>, value([<<"end_user">>, <<"admin">>, <<"entity_name">>], Body)),
                  ?assertEqual(<<"Pat Doe">>, value([<<"end_user">>, <<"admin">>, <<"auth_person_name">>], Body)),
                  ?assertEqual(?N1, value([<<"end_user">>, <<"admin">>, <<"billing_phone_number">>], Body)),
                  ?assertEqual('null', value([<<"end_user">>, <<"admin">>, <<"pin_passcode">>], Body)),
                  ?assertEqual(<<"1 Main St">>, value([<<"end_user">>, <<"location">>, <<"street_address">>], Body)),
                  ?assertEqual(<<"full">>, value([<<"misc">>, <<"type">>], Body)),
                  ?assertEqual(<<"conn1">>, value([<<"phone_number_configuration">>, <<"connection_id">>], Body)),
                  ?assertEqual(<<"doc-form.pdf">>, value([<<"documents">>, <<"loa">>], Body)),
                  ?assertEqual(<<"doc-bill.pdf">>, value([<<"documents">>, <<"invoice">>], Body)),
                  ?assertEqual(?WINDOW, value([<<"activation_settings">>, <<"foc_datetime_requested">>], Body)),
                  ?assert(binary:match(kz_json:encode(Body), <<"\"pin_passcode\":null">>) =/= 'nomatch')
          end)
     }
    ,{"a day that was saved as midnight where the user was is that day, and not the one before"
     ,run(fun() ->
                  [begin
                       ets:delete_all_objects('log'),
                       edit([{<<"transfer_date">>, seconds({{2027, 3, 10}, {Hour, 0, 0}})}]),
                       sync(),
                       [Body] = [B || {_, 'patch', _, B} <- ets:tab2list('log')],
                       ?assertEqual({Hour, ?WINDOW}, {Hour, value([<<"activation_settings">>, <<"foc_datetime_requested">>], Body)})
                   end
                   || Hour <- [5, 8]
                  ]
          end)
     }
    ,{"numbers that stay make it a partial port"
     ,run(fun() ->
                  edit([{<<"remaining_numbers">>, [?TOLL_FREE]}, {<<"remaining_btn">>, ?TOLL_FREE}]),
                  sync(),
                  [Body] = [B || {_, 'patch', _, B} <- ets:tab2list('log')],
                  ?assertEqual(<<"partial">>, value([<<"misc">>, <<"type">>], Body)),
                  ?assertEqual(<<"keep">>, value([<<"misc">>, <<"remaining_numbers_action">>], Body)),
                  ?assertEqual(?TOLL_FREE, value([<<"misc">>, <<"new_billing_phone_number">>], Body))
          end)
     }
    ,{"a draft is not made twice, nor sent again until the request changes"
     ,run(fun() ->
                  sync(),
                  sync(),
                  ?assertEqual(1, length(requests("patch"))),
                  edit([{<<"signee_name">>, <<"Sam Doe">>}]),
                  sync(),
                  ?assertEqual(2, length(requests("patch"))),
                  ?assertEqual(1, ets:info('orders', 'size'))
          end)
     }
    ,{"drafts that a node made before it died are used"
     ,run(fun() ->
                  {'ok', _} = knm_telnyx2_port:create_orders(doc(), [?N1, ?N2]),
                  sync(),
                  ?assertEqual(1, ets:info('orders', 'size')),
                  ?assertEqual(1, length(orders()))
          end)
     }
    ,{"a number that is added or removed is so on the drafts"
     ,run(fun() ->
                  sync(),
                  edit([{<<"numbers">>, kz_json:from_list([{?N1, kz_json:new()}, {?TOLL_FREE, kz_json:new()}])}]),
                  sync(),
                  ?assertEqual([?N1, ?TOLL_FREE], lists:sort(lists:append([value(<<"numbers">>, O) || O <- orders()]))),
                  ?assertEqual(2, ets:info('orders', 'size'))
          end)
     }
    ,{"what Telnyx finds wrong is an alert, and is not asked again until it is changed"
     ,run(fun() ->
                  flag_set('refuse_patch', 'true'),
                  sync(),
                  ?assertEqual([<<"prepare_failed">>], alert_codes()),
                  ?assertEqual([], mails()),
                  sync(),
                  ?assertEqual(1, length(requests("patch"))),
                  flag_set('refuse_patch', 'false'),
                  edit([{<<"signee_name">>, <<"Sam Doe">>}]),
                  sync(),
                  ?assertEqual([], alert_codes())
          end)
     }
    ,{"when Telnyx is out of reach it is asked again later"
     ,run(fun() ->
                  flag_set('down', 'true'),
                  sync(),
                  ?assertEqual([], orders()),
                  flag_set('down', 'false'),
                  sync(),
                  ?assertEqual([], orders()),
                  knm_port_orders:sync_request(doc(), kz_time:now_s() + 600),
                  ?assertEqual(1, length(orders()))
          end)
     }
    ,{"the carrier can be named on the request, as people call it or as its module"
     ,run(fun() ->
                  [begin
                       edit([{<<"winning_carrier">>, Name}, {<<"pvt_carrier">>, 'null'}]),
                       ets:delete_all_objects('orders'),
                       sync(),
                       ?assertEqual({Name, 1}, {Name, length(orders())})
                   end
                   || Name <- [<<"Telnyx">>, <<"telnyx2">>, <<"knm_telnyx2">>]
                  ]
          end)
     }
    ,{"a request for another carrier, or without a provider, is left to people"
     ,run(fun() ->
                  edit([{<<"winning_carrier">>, <<"Bandwidth">>}]),
                  sync(),
                  edit([{<<"winning_carrier">>, 'null'}]),
                  flag_set('providers', []),
                  sync(),
                  ?assertEqual([], ets:tab2list('orders')),
                  ?assertEqual({'error', 'invalid_state'}, submit_as_in(?PORT_PENDING)),
                  ?assertEqual('undefined', knm_port_orders:public_fields(doc()))
          end)
     }
    ,{"drafts that Telnyx no longer keeps are made again while the request waits for review"
     ,run(fun() ->
                  sync(),
                  ets:delete_all_objects('orders'),
                  sync(),
                  ?assertEqual([], orders()),
                  ?assertEqual([], alert_codes()),
                  sync(),
                  ?assertEqual(1, length(orders())),
                  ?assertEqual(1, ets:info('orders', 'size'))
          end)
     }
    ,{"and are forgotten when the request went back to the customer"
     ,run(fun() ->
                  sync(),
                  edit([{<<"pvt_port_state">>, ?PORT_REJECTED}]),
                  sync(),
                  ?assertEqual(1, length(orders())),
                  ets:delete_all_objects('orders'),
                  sync(),
                  ?assertNot(knm_port_orders:is_open(doc())),
                  ?assertEqual([], mails())
          end)
     }
    ,{"drafts of a request that somebody took further by hand are deleted"
     ,run(fun() ->
                  sync(),
                  edit([{<<"pvt_port_state">>, ?PORT_PENDING}]),
                  sync(),
                  ?assertEqual([], ets:tab2list('orders')),
                  ?assertEqual([], orders()),
                  ?assertNot(knm_port_orders:is_open(doc())),
                  ?assertEqual(?PORT_PENDING, state())
          end)
     }
    ].

%%% The carrier at work

carrier() ->
    [{"submitting makes it pending, and the customer is told"
     ,run(fun() ->
                  sync(),
                  {'ok', _} = submit(),
                  ?assertEqual(?PORT_PENDING, state()),
                  ?assertEqual([<<"submitted">>], statuses()),
                  ?assertEqual([fun kapi_notifications:publish_port_pending/1], mails()),
                  ?assert(knm_port_orders:is_ordered(doc())),
                  ?assertEqual([], alert_codes())
          end)
     }
    ,{"submitting also works before the draft was made, on the date that was chosen"
     ,run(fun() ->
                  Date = calendar:datetime_to_gregorian_seconds({{2027, 3, 12}, {17, 0, 0}}),
                  {'ok', _} = knm_port_orders:submit(doc(), Date, metadata()),
                  ?assertEqual(?PORT_PENDING, state()),
                  [Body] = [B || {_, 'patch', _, B} <- ets:tab2list('log')],
                  ?assertEqual(<<"2027-03-12T17:00:00Z">>, value([<<"activation_settings">>, <<"foc_datetime_requested">>], Body))
          end)
     }
    ,{"the date of the carrier is the date of the request, also when it changes"
     ,run(fun() ->
                  submitted(),
                  edit([{<<"schedule_on">>, kz_json:from_list([{<<"timezone">>, <<"UTC">>}, {<<"date_time">>, <<"2027-01-01 09:00">>}])}]),
                  telnyx_says(<<"foc-date-confirmed">>, ?FOC),
                  sync(),
                  ?assertEqual(?PORT_SCHEDULED, state()),
                  ?assertEqual('undefined', value(<<"schedule_on">>, doc())),
                  ?assertEqual(seconds({{2027, 3, 11}, {16, 30, 0}}), value(<<"scheduled_date">>, doc())),
                  ?assertEqual([fun kapi_notifications:publish_port_scheduled/1], mails()),
                  sync(),
                  ?assertEqual([], mails()),
                  telnyx_says(<<"foc-date-confirmed">>, <<"2027-03-15T16:30:00Z">>),
                  sync(),
                  ?assertEqual(seconds({{2027, 3, 15}, {16, 30, 0}}), value(<<"scheduled_date">>, doc())),
                  ?assertEqual([fun kapi_notifications:publish_port_scheduled/1], mails())
          end)
     }
    ,{"when Telnyx is done the numbers are in service, as numbers of Telnyx"
     ,run(fun() ->
                  submitted(),
                  telnyx_says(<<"foc-date-confirmed">>, ?FOC),
                  sync(),
                  telnyx_says(<<"activation-in-progress">>, ?FOC),
                  sync(),
                  ?assertEqual([], created()),
                  _ = mails(),
                  telnyx_says(<<"ported">>, ?FOC),
                  sync(),
                  ?assertEqual([{[?N1, ?N2], <<"knm_telnyx2">>}], created()),
                  ?assertEqual(?PORT_COMPLETED, state()),
                  ?assertEqual([fun kapi_notifications:publish_ported/1], mails()),
                  ?assert(kz_json:is_empty(kzd_port_requests:numbers(doc()))),
                  ?assertEqual(<<"callflow">>, value([<<"pvt_ported_numbers">>, ?N1, <<"used_by">>], doc())),
                  ?assertNot(knm_port_orders:is_open(doc()))
          end)
     }
    ,{"states that were missed are in the timeline all the same"
     ,run(fun() ->
                  submitted(),
                  telnyx_says(<<"ported">>, ?FOC),
                  sync(),
                  ?assertEqual(?PORT_COMPLETED, state()),
                  New = [value([<<"transition">>, <<"new">>], T) || T <- kzd_port_requests:pvt_transitions(doc(), [])],
                  ?assertEqual([?PORT_COMPLETED, ?PORT_PENDING], New)
          end)
     }
    ,{"each order puts its own numbers in service, and the last completes the request"
     ,run(fun() ->
                  edit([{[<<"numbers">>, ?TOLL_FREE], kz_json:new()}]),
                  submitted(),
                  [Local, TollFree] = telnyx_ids(),
                  telnyx_says(Local, <<"foc-date-confirmed">>, ?FOC),
                  sync(),
                  ?assertEqual(?PORT_PENDING, state()),
                  telnyx_says(TollFree, <<"foc-date-confirmed">>, <<"2027-03-20T16:00:00Z">>),
                  sync(),
                  ?assertEqual(?PORT_SCHEDULED, state()),
                  ?assertEqual(seconds({{2027, 3, 11}, {16, 30, 0}}), value(<<"scheduled_date">>, doc())),
                  telnyx_says(Local, <<"ported">>, ?FOC),
                  sync(),
                  ?assertEqual([{[?N1, ?N2], <<"knm_telnyx2">>}], created()),
                  ?assertEqual(?PORT_SCHEDULED, state()),
                  ?assertEqual([?TOLL_FREE], kz_json:get_keys(kzd_port_requests:numbers(doc()))),
                  ?assertEqual(seconds({{2027, 3, 20}, {16, 0, 0}}), value(<<"scheduled_date">>, doc())),
                  telnyx_says(TollFree, <<"ported">>, ?FOC),
                  sync(),
                  ?assertEqual([{[?TOLL_FREE], <<"knm_telnyx2">>}], created()),
                  ?assertEqual(?PORT_COMPLETED, state()),
                  ?assertEqual([?N1, ?N2, ?TOLL_FREE], lists:sort(kz_json:get_keys(kzd_port_requests:pvt_ported_numbers(doc()))))
          end)
     }
    ,{"an order that Telnyx splits later is followed too"
     ,run(fun() ->
                  submitted(),
                  [Id] = telnyx_ids(),
                  telnyx_set(Id, [{<<"phone_numbers">>, phone_numbers([?N1])}]),
                  Split = telnyx_new([?N2], ?ID),
                  telnyx_says(<<"ported">>, ?FOC),
                  telnyx_says(Split, <<"submitted">>, 'null'),
                  sync(),
                  ?assertEqual([{[?N1], <<"knm_telnyx2">>}], created()),
                  ?assertEqual([?N2], kz_json:get_keys(kzd_port_requests:numbers(doc()))),
                  ?assertNotEqual(?PORT_COMPLETED, state())
          end)
     }
    ,{"orders of another request do not count"
     ,run(fun() ->
                  submitted(),
                  Other = telnyx_new([?N1], <<?ID/binary, "x">>),
                  telnyx_says(Other, <<"ported">>, ?FOC),
                  sync(),
                  ?assertEqual([], created()),
                  ?assertEqual(1, length(orders()))
          end)
     }
    ,{"a status that is new to us is not taken for one that is done"
     ,run(fun() ->
                  submitted(),
                  telnyx_says(<<"on-the-moon">>, 'null'),
                  sync(),
                  ?assertEqual([<<"submitted">>], statuses()),
                  ?assertEqual([], created())
          end)
     }
    ].

%%% When something is wrong

trouble() ->
    [{"an order that is refused is for us to see to, and the customer is not told"
     ,run(fun() ->
                  submitted(),
                  refuse(),
                  sync(),
                  ?assertEqual(?PORT_PENDING, state()),
                  ?assertEqual([<<"ACCOUNT_NUMBER_MISMATCH">>], alert_codes()),
                  ?assertEqual([fun kapi_notifications:publish_port_comment/1], mails()),
                  [Comment] = kzd_port_requests:comments(doc()),
                  ?assert(kzd_comment:is_private(Comment)),
                  ?assertEqual(<<"Order sr_1: Wrong account number">>, kzd_comment:content(Comment)),
                  sync(),
                  ?assertEqual([], mails()),
                  ?assertEqual(1, length(kzd_port_requests:comments(doc())))
          end)
     }
    ,{"it is corrected and submitted again"
     ,run(fun() ->
                  submitted(),
                  refuse(),
                  sync(),
                  edit([{[<<"bill">>, <<"account_number">>], <<"A-2">>}]),
                  {'ok', _} = submit(),
                  ?assertEqual([<<"submitted">>], statuses()),
                  ?assertEqual([], alert_codes()),
                  Bodies = [B || {_, 'patch', _, B} <- ets:tab2list('log')],
                  ?assertEqual(<<"A-2">>, value([<<"end_user">>, <<"admin">>, <<"account_number">>], lists:last(Bodies))),
                  ?assertEqual(1, ets:info('orders', 'size'))
          end)
     }
    ,{"what the customer corrects waits for review again"
     ,run(fun() ->
                  submitted(),
                  refuse(),
                  sync(),
                  edit([{<<"pvt_port_state">>, ?PORT_SUBMITTED}, {[<<"bill">>, <<"account_number">>], <<"A-2">>}]),
                  _ = mails(),
                  sync(),
                  telnyx_set(hd(telnyx_ids()), [{<<"support_key">>, <<"sr_2">>}]),
                  sync(),
                  ?assertEqual(?PORT_SUBMITTED, state()),
                  {'ok', _} = submit(),
                  ?assertEqual(?PORT_PENDING, state())
          end)
     }
    ,{"when Telnyx does not take an order the reviewer is told why, and can try again"
     ,run(fun() ->
                  sync(),
                  flag_set('refuse_confirm', 'true'),
                  ?assertMatch({'error', {'unprocessable_entity', <<"Documents are missing">>}}, submit()),
                  ?assertEqual({?PORT_SUBMITTED, [<<"submit_failed">>], []}, {state(), alert_codes(), mails()}),
                  %% which stays until somebody does something about it
                  sync(),
                  [Alert] = value(<<"alerts">>, carrier_doc()),
                  ?assertEqual({<<"This order could not be submitted: Documents are missing">>, <<"Telnyx">>, hd(telnyx_ids())}
                              ,{value(<<"message">>, Alert), value(<<"carrier">>, Alert), value(<<"order_id">>, Alert)}
                              ),
                  [Public] = value(<<"orders">>, knm_port_orders:public_fields(doc())),
                  ?assertEqual('undefined', value(<<"failure">>, Public)),
                  flag_set('refuse_confirm', 'false'),
                  {'ok', _} = submit(),
                  ?assertEqual({?PORT_PENDING, []}, {state(), alert_codes()})
          end)
     }
    ,{"numbers that cannot be put in service are tried again, and do not complete the request"
     ,run(fun() ->
                  submitted(),
                  flag_set('failed_numbers', #{?N1 => kz_json:new()}),
                  telnyx_says(<<"ported">>, ?FOC),
                  sync(),
                  ?assertEqual(?PORT_PENDING, state()),
                  ?assertEqual([<<"not_in_service">>], alert_codes()),
                  ?assertEqual([fun kapi_notifications:publish_port_comment/1], mails()),
                  %% only the one that failed is left, and named
                  ?assertEqual({[?N2], [?N1]}, {service_numbers(), numbers_left()}),
                  [Alert] = value(<<"alerts">>, carrier_doc()),
                  ?assertEqual({'nomatch', 'match'}, {re:run(value(<<"message">>, Alert), "0102", [{'capture', 'none'}]), re:run(value(<<"message">>, Alert), "0101", [{'capture', 'none'}])}),
                  ?assertEqual([[?N2]], reconciled()),
                  sync(),
                  ?assertEqual([], mails()),
                  flag_set('failed_numbers', #{}),
                  sync(),
                  ?assertEqual(?PORT_COMPLETED, state()),
                  ?assertEqual([], alert_codes())
          end)
     }
    ,{"an order that Telnyx no longer finds is not taken for canceled: the settings can name another account"
     ,run(fun() ->
                  submitted(),
                  [Id] = telnyx_ids(),
                  Order = telnyx_order(Id),
                  ets:delete('orders', Id),
                  sync(),
                  ?assertEqual({[<<"submitted">>], [<<"missing">>], ?PORT_PENDING}, {statuses(), alert_codes(), state()}),
                  ?assert(knm_port_orders:is_open(doc())),
                  ?assertMatch([{_, _, 'false'}, {_, _, 'false'}], numbers()),
                  ets:insert('orders', {Id, Order}),
                  sync(),
                  ?assertEqual({[<<"submitted">>], []}, {statuses(), alert_codes()})
          end)
     }
    ,{"when it is gone for good, whoever sees to it cancels it"
     ,run(fun() ->
                  submitted(),
                  [Id] = telnyx_ids(),
                  ets:delete('orders', Id),
                  %% not before anybody was told
                  ?assertMatch({'error', {'not_found', _}}, knm_port_orders:cancel(doc(), Id, metadata())),
                  sync(),
                  {'ok', _} = knm_port_orders:cancel(doc(), Id, metadata()),
                  ?assertEqual({[<<"canceled">>], [<<"canceled">>]}, {statuses(), alert_codes()}),
                  ?assertMatch([{_, _, 'true'}, {_, _, 'true'}], numbers())
          end)
     }
    ,{"one that was asked to be canceled is, once it is gone"
     ,run(fun() ->
                  submitted(),
                  {'ok', _} = knm_port_orders:cancel(doc(), 'undefined', metadata()),
                  ets:delete('orders', hd(telnyx_ids())),
                  sync(),
                  ?assertEqual({[<<"canceled">>], ?PORT_CANCELED}, {statuses(), state()})
          end)
     }
    ,{"a number that was taken off the request while it was ordered is an alert"
     ,run(fun() ->
                  submitted(),
                  edit([{<<"numbers">>, kz_json:from_list([{?N1, kz_json:new()}])}]),
                  sync(),
                  ?assertEqual([<<"not_on_request">>], alert_codes()),
                  [Alert] = value(<<"alerts">>, carrier_doc()),
                  ?assertNotEqual('nomatch', binary:match(value(<<"message">>, Alert), ?N2)),
                  telnyx_says(<<"ported">>, ?FOC),
                  sync(),
                  ?assertEqual({?PORT_COMPLETED, [<<"not_on_request">>], [?N1]}, {state(), alert_codes(), service_numbers()})
          end)
     }
    ,{"a date that passed without the numbers being ported is an alert"
     ,run(fun() ->
                  submitted(),
                  telnyx_says(<<"foc-date-confirmed">>, <<"2020-03-11T16:30:00Z">>),
                  sync(),
                  ?assertEqual([<<"overdue">>], alert_codes())
          end)
     }
    ,{"a call to a number asks Telnyx, but not for every call"
     ,run(fun() ->
                  submitted(),
                  telnyx_says(<<"ported">>, ?FOC),
                  Before = length(requests("get")),
                  Stale = doc(),
                  'ok' = knm_port_orders:called(Stale, ?N1),
                  ?assertEqual(?PORT_COMPLETED, state()),
                  'ok' = knm_port_orders:called(Stale, ?N2),
                  ?assertEqual(Before + 1, length(requests("get")))
          end)
     }
    ,{"an order is looked at every five minutes, at whatever minute that is"
     ,run(fun() ->
                  submitted(),
                  Start = kz_time:now_s(),
                  Looks = fun(At) ->
                                  Before = length(requests("get")),
                                  sync(Start + At),
                                  length(requests("get")) - Before
                          end,
                  flag_set({'cache', {'knm_port_orders', 'last_look', ?ID}}, 'undefined'),
                  ?assertEqual([1, 0, 0, 1, 1, 0, 1], [Looks(At) || At <- [0, 60, 240, 300, 600, 660, 900]])
          end)
     }
    ].

%%% Canceling

cancel() ->
    [{"a port that is canceled is so once Telnyx canceled it"
     ,run(fun() ->
                  submitted(),
                  {'ok', _} = knm_port_orders:cancel(doc(), 'undefined', metadata()),
                  ?assertEqual([<<"canceling">>], statuses()),
                  ?assertEqual(?PORT_PENDING, state()),
                  telnyx_says(<<"cancelled">>, 'null'),
                  sync(),
                  ?assertEqual(?PORT_CANCELED, state()),
                  ?assertEqual([], alert_codes()),
                  ?assertEqual([fun kapi_notifications:publish_port_cancel/1], mails())
          end)
     }
    ,{"when it is too late to cancel, the port goes on"
     ,run(fun() ->
                  submitted(),
                  flag_set('refuse_cancel', 'true'),
                  ?assertMatch({'error', {'unprocessable_entity', _}}, knm_port_orders:cancel(doc(), 'undefined', metadata())),
                  ?assertEqual({[<<"cancel_failed">>], []}, {alert_codes(), mails()}),
                  telnyx_says(<<"ported">>, ?FOC),
                  sync(),
                  ?assertEqual({?PORT_COMPLETED, []}, {state(), alert_codes()})
          end)
     }
    ,{"what moved before the rest was canceled is in service, and the request is over"
     ,run(fun() ->
                  edit([{[<<"numbers">>, ?TOLL_FREE], kz_json:new()}]),
                  submitted(),
                  [Local, TollFree] = telnyx_ids(),
                  telnyx_says(Local, <<"ported">>, ?FOC),
                  sync(),
                  _ = mails(),
                  {'ok', _} = knm_port_orders:cancel(doc(), 'undefined', metadata()),
                  ?assertEqual(?PORT_PENDING, state()),
                  telnyx_says(TollFree, <<"cancelled">>, 'null'),
                  sync(),
                  ?assertEqual(?PORT_CANCELED, state()),
                  ?assertEqual({[?N1, ?N2], [?TOLL_FREE]}, {service_numbers(), numbers_left()}),
                  ?assertEqual([fun kapi_notifications:publish_port_cancel/1], mails()),
                  ?assertNot(knm_port_orders:is_open(doc()))
          end)
     }
    ,{"a request is not over while a number that moved is not in service"
     ,run(fun() ->
                  edit([{[<<"numbers">>, ?TOLL_FREE], kz_json:new()}]),
                  submitted(),
                  [Local, TollFree] = telnyx_ids(),
                  {'ok', _} = knm_port_orders:cancel(doc(), 'undefined', metadata()),
                  flag_set('failed_numbers', #{?N1 => kz_json:new()}),
                  telnyx_says(Local, <<"ported">>, ?FOC),
                  telnyx_says(TollFree, <<"cancelled">>, 'null'),
                  sync(),
                  ?assertEqual({?PORT_PENDING, [<<"not_in_service">>]}, {state(), alert_codes()}),
                  flag_set('failed_numbers', #{}),
                  sync(),
                  ?assertEqual({?PORT_CANCELED, [?TOLL_FREE]}, {state(), numbers_left()})
          end)
     }
    ,{"when all refuse to cancel, an order that was canceled before does not end the request"
     ,run(fun() ->
                  edit([{[<<"numbers">>, ?TOLL_FREE], kz_json:new()}]),
                  submitted(),
                  [Local, TollFree] = telnyx_ids(),
                  {'ok', _} = knm_port_orders:cancel(doc(), TollFree, metadata()),
                  telnyx_says(TollFree, <<"cancelled">>, 'null'),
                  sync(),
                  flag_set('refuse_cancel', 'true'),
                  {'error', _} = knm_port_orders:cancel(doc(), 'undefined', metadata()),
                  telnyx_says(Local, <<"ported">>, ?FOC),
                  sync(),
                  ?assertEqual(?PORT_PENDING, state()),
                  ?assert(lists:member(<<"canceled">>, alert_codes()))
          end)
     }
    ,{"an order that Telnyx cancels by itself is for us to see to"
     ,run(fun() ->
                  submitted(),
                  telnyx_says(<<"cancelled">>, 'null'),
                  sync(),
                  ?assertEqual(?PORT_PENDING, state()),
                  ?assert(lists:member(<<"canceled">>, alert_codes())),
                  {'ok', _} = submit(),
                  ?assertEqual([<<"submitted">>], statuses()),
                  ?assertEqual([], alert_codes()),
                  ?assertEqual(2, ets:info('orders', 'size'))
          end)
     }
    ].

%%% Several nodes

several_nodes() ->
    [{"of two nodes with the same request only one does anything"
     ,run(fun() ->
                  Stale = doc(),
                  sync(),
                  ?assertEqual({'error', 'busy'}, knm_port_orders:prepare(Stale)),
                  ?assertEqual(1, ets:info('orders', 'size'))
          end)
     }
    ,{"the numbers are created and the customer is told once"
     ,run(fun() ->
                  submitted(),
                  telnyx_says(<<"ported">>, ?FOC),
                  Stale = doc(),
                  sync(),
                  knm_port_orders:refresh(Stale),
                  ?assertEqual(1, length(created())),
                  ?assertEqual([fun kapi_notifications:publish_ported/1], mails())
          end)
     }
    ,{"a claimed request is left alone until the claim runs out"
     ,run(fun() ->
                  Now = kz_time:now_s(),
                  edit([{[<<"pvt_carrier">>, <<"claimed_until">>], Now + 60}]),
                  sync(),
                  ?assertEqual([], ets:tab2list('orders')),
                  ?assertEqual({'error', 'busy'}, submit()),
                  edit([{[<<"pvt_carrier">>, <<"claimed_until">>], Now - 600}]),
                  sync(),
                  ?assertEqual(1, length(orders()))
          end)
     }
    ,{"when a carrier takes long the request is busy, and is submitted all the same"
     ,run(fun() ->
                  sync(),
                  flag_set('slow', 50),
                  put('claim_wait_ms', 10),
                  {'ok', Busy} = submit(),
                  ?assertEqual({'true', 'true'}, {knm_port_orders:is_busy(Busy), value(<<"is_busy">>, knm_port_orders:public_fields(Busy))}),
                  ?assertEqual({'error', 'busy'}, submit()),
                  wait_until_done(),
                  ?assertEqual({?PORT_PENDING, [<<"submitted">>]}, {state(), statuses()})
          end)
     }
    ,{"what the carrier refuses after that is on the request, until it is submitted"
     ,run(fun() ->
                  sync(),
                  flag_set('slow', 50),
                  flag_set('refuse_confirm', 'true'),
                  put('claim_wait_ms', 10),
                  {'ok', _} = submit(),
                  wait_until_done(),
                  ?assertEqual({?PORT_SUBMITTED, [<<"submit_failed">>]}, {state(), alert_codes()}),
                  flag_set('refuse_confirm', 'false'),
                  {'ok', _} = submit(),
                  wait_until_done(),
                  ?assertEqual({?PORT_PENDING, []}, {state(), alert_codes()})
          end)
     }
    ,{"also when whoever submitted it is gone by then"
     ,run(fun() ->
                  sync(),
                  flag_set('slow', 50),
                  {Pid, Ref} = spawn_monitor(run(fun submit/0)),
                  timer:sleep(20),
                  exit(Pid, 'kill'),
                  receive {'DOWN', Ref, 'process', Pid, 'killed'} -> 'ok' end,
                  wait_until_done(),
                  ?assertEqual({?PORT_PENDING, [<<"submitted">>]}, {state(), statuses()})
          end)
     }
    ,{"an edit that is made meanwhile is not lost, and is sent next"
     ,run(fun() ->
                  flag_set('during_patch', fun() -> edit([{<<"signee_name">>, <<"Sam Doe">>}]) end),
                  sync(),
                  flag_set('during_patch', 'undefined'),
                  ?assertEqual(<<"Sam Doe">>, value(<<"signee_name">>, doc())),
                  ?assertEqual(1, length(orders())),
                  sync(),
                  Bodies = [B || {_, 'patch', _, B} <- ets:tab2list('log')],
                  ?assertEqual(<<"Sam Doe">>, value([<<"end_user">>, <<"admin">>, <<"auth_person_name">>], lists:last(Bodies)))
          end)
     }
    ].

%%% A carrier that works in another way

other_carrier() ->
    With = fun(Test) ->
                   run(fun() ->
                               flag_set('providers', [<<"knm_other_port">>]),
                               edit([{[<<"numbers">>, ?TOLL_FREE], kz_json:new()}]),
                               Test()
                       end)
           end,
    [{"a port runs from the review to the numbers being in service, on the orders it needs"
     ,With(fun() ->
                   sync(),
                   ?assertEqual([<<"draft">>, <<"draft">>], statuses()),
                   ?assertEqual([], knm_other_port:calls('submit')),
                   {'ok', _} = submit(),
                   ?assertEqual(?PORT_PENDING, state()),
                   [Local, TollFree] = other_ids(),
                   Date = seconds({{2027, 3, 11}, {16, 30, 0}}),
                   [knm_other_port:says(Id, <<"FOC">>, Date) || Id <- [Local, TollFree]],
                   sync(),
                   ?assertEqual({?PORT_SCHEDULED, Date}, {state(), value(<<"scheduled_date">>, doc())}),
                   knm_other_port:says(Local, <<"COMPLETE">>),
                   sync(),
                   ?assertEqual([{[?N1, ?N2], <<"knm_bandwidth2">>}], created()),
                   knm_other_port:says(TollFree, <<"COMPLETE">>),
                   sync(),
                   ?assertEqual([{[?TOLL_FREE], <<"knm_bandwidth2">>}], created()),
                   ?assertEqual(?PORT_COMPLETED, state()),
                   ?assertEqual([], ets:tab2list('orders'))
           end)
     }
    ,{"a correction that already submits the order again is all there is to do"
     ,With(fun() ->
                   submitted(),
                   [Refused|_] = other_ids(),
                   knm_other_port:says(Refused, <<"EXCEPTION">>),
                   sync(),
                   ?assertEqual([<<"7205">>], alert_codes()),
                   edit([{[<<"bill">>, <<"account_number">>], <<"A-2">>}]),
                   {'ok', _} = submit(),
                   ?assertEqual([<<"submitted">>, <<"submitted">>], statuses()),
                   ?assertEqual([], alert_codes()),
                   ?assertEqual(2, length(knm_other_port:calls('submit')))
           end)
     }
    ,{"and is not sent before somebody submits it"
     ,With(fun() ->
                   submitted(),
                   [Refused|_] = other_ids(),
                   knm_other_port:says(Refused, <<"EXCEPTION">>),
                   sync(),
                   Before = knm_other_port:calls('update'),
                   edit([{<<"pvt_port_state">>, ?PORT_SUBMITTED}, {[<<"bill">>, <<"account_number">>], <<"A-2">>}]),
                   sync(),
                   _ = knm_port_orders:prepare(doc()),
                   ?assertEqual(Before, knm_other_port:calls('update')),
                   ?assert(lists:member(<<"exception">>, statuses()))
           end)
     }
    ,{"a draft that went by itself is made again, and the other one is kept"
     ,With(fun() ->
                   sync(),
                   [Kept, Gone] = other_ids(),
                   'ok' = knm_other_port:delete_order(kz_json:from_list([{<<"id">>, Gone}])),
                   sync(),
                   sync(),
                   ?assertMatch([Kept, New] when New =/= Gone, other_ids()),
                   ?assertEqual(2, length(orders()))
           end)
     }
    ,{"also when it went right before the request is submitted"
     ,With(fun() ->
                   sync(),
                   [_, Gone] = other_ids(),
                   'ok' = knm_other_port:delete_order(kz_json:from_list([{<<"id">>, Gone}])),
                   {'ok', _} = submit(),
                   ?assertEqual([<<"submitted">>, <<"submitted">>], statuses()),
                   ?assertEqual([], alert_codes())
           end)
     }
    ,{"the dates offered are those that suit all orders, and none when the carrier does not say"
     ,With(fun() ->
                   sync(),
                   knm_other_port:flag({'dates', ?N1}, [{100, 200}, {300, 400}, {500, 500}]),
                   ?assertEqual([], dates()),
                   knm_other_port:flag({'dates', ?TOLL_FREE}, [{150, 350}, {500, 500}]),
                   ?assertEqual([{150, 200}, {300, 350}, {500, 500}], dates())
           end)
     }
    ,{"without messages there are none, and none can be sent"
     ,With(fun() ->
                   submitted(),
                   {'ok', Details} = knm_port_orders:details(doc()),
                   ?assertEqual(['false', 'false'], [value(<<"can_comment">>, Order) || Order <- value(<<"orders">>, Details)]),
                   ?assertEqual({'error', 'nothing_to_do'}, knm_port_orders:add_comment(doc(), hd(other_ids()), <<"hello">>))
           end)
     }
    ].

%%% More than one carrier

several_carriers() ->
    With = fun(Test) ->
                   run(fun() ->
                               flag_set('providers', [<<"knm_telnyx2_port">>, <<"knm_other_port">>]),
                               Test()
                       end)
           end,
    [{"a request goes to the first, or to the one it names"
     ,With(fun() ->
                   ?assertEqual([<<"Telnyx">>, <<"Bandwidth">>], value(<<"choices">>, knm_port_orders:public_fields(doc()))),
                   ?assertEqual([{?N1, <<"Telnyx">>, 'true'}, {?N2, <<"Telnyx">>, 'true'}], numbers()),
                   edit([{<<"winning_carrier">>, <<"bandwidth2">>}]),
                   sync(),
                   ?assertEqual([{?N1, <<"Bandwidth">>, 'true'}, {?N2, <<"Bandwidth">>, 'true'}], numbers()),
                   ?assertEqual({[], 1}, {ets:tab2list('orders'), length(other_ids())})
           end)
     }
    ,{"it is moved to another, whatever it names, and its drafts with it"
     ,With(fun() ->
                   edit([{<<"winning_carrier">>, <<"Telnyx">>}]),
                   sync(),
                   ?assertEqual({1, []}, {ets:info('orders', 'size'), other_ids()}),
                   {'ok', _} = knm_port_orders:prepare(doc(), <<"Bandwidth">>, 'all'),
                   sync(),
                   ?assertEqual({0, 1}, {ets:info('orders', 'size'), length(other_ids())}),
                   {'ok', _} = submit(),
                   ?assertEqual([], requests("confirm")),
                   ?assertEqual(<<"knm_bandwidth2">>, knm_port_orders:carrier_module(doc(), ?N1))
           end)
     }
    ,{"one for a carrier without an API is left to people until somebody chooses"
     ,With(fun() ->
                   edit([{<<"winning_carrier">>, <<"Lumen">>}]),
                   sync(),
                   ?assertEqual([], orders()),
                   ?assertEqual([{?N1, 'undefined', 'true'}, {?N2, 'undefined', 'true'}], numbers()),
                   ?assertNot(value(<<"can_submit">>, knm_port_orders:public_fields(doc()))),
                   {'ok', _} = knm_port_orders:prepare(doc(), <<"Telnyx">>, 'all'),
                   edit([{<<"signee_name">>, <<"Sam Doe">>}]),
                   sync(),
                   ?assertEqual(2, length(requests("patch"))),
                   ?assertEqual([{?N1, <<"Telnyx">>, 'true'}, {?N2, <<"Telnyx">>, 'true'}], numbers())
           end)
     }
    ,{"one that is ordered stays, and only carriers that are set up can be chosen"
     ,With(fun() ->
                   sync(),
                   ?assertEqual({'error', 'unknown_carrier'}, knm_port_orders:prepare(doc(), <<"Lumen">>, 'all')),
                   {'ok', _} = submit(),
                   ?assertEqual([{?N1, <<"Telnyx">>, 'false'}, {?N2, <<"Telnyx">>, 'false'}], numbers()),
                   ?assertEqual({'error', 'invalid_state'}, knm_port_orders:prepare(doc(), <<"Bandwidth">>, 'all')),
                   ?assertEqual([], other_ids())
           end)
     }
    ,{"what one carrier cannot do goes to the other without a new request"
     ,With(fun() ->
                   submitted(),
                   refuse(),
                   sync(),
                   {'ok', _} = knm_port_orders:cancel(doc(), hd(telnyx_ids()), metadata()),
                   ?assertMatch([{_, _, 'false'}, {_, _, 'false'}], numbers()),
                   telnyx_says(<<"cancelled">>, 'null'),
                   sync(),
                   ?assertEqual({?PORT_PENDING, [<<"canceled">>]}, {state(), alert_codes()}),
                   {'ok', _} = knm_port_orders:prepare(doc(), <<"Bandwidth">>, 'all'),
                   sync(),
                   ?assertEqual({[<<"draft">>], [<<"not_submitted">>]}, {statuses(), alert_codes()}),
                   {'ok', _} = submit(),
                   ?assertEqual([], alert_codes()),
                   [Id] = other_ids(),
                   knm_other_port:says(Id, <<"COMPLETE">>),
                   sync(),
                   ?assertEqual([{[?N1, ?N2], <<"knm_bandwidth2">>}], created()),
                   ?assertEqual(?PORT_COMPLETED, state())
           end)
     }
    ,{"a carrier that is no longer listed still finishes what it started"
     ,With(fun() ->
                   submitted(),
                   flag_set('providers', [<<"knm_other_port">>]),
                   telnyx_says(<<"ported">>, ?FOC),
                   sync(),
                   ?assertEqual([{[?N1, ?N2], <<"knm_telnyx2">>}], created()),
                   ?assertEqual(?PORT_COMPLETED, state())
           end)
     }
    ].

%%% A request that is split between carriers

split() ->
    With = fun(Test) ->
                   run(fun() ->
                               flag_set('providers', [<<"knm_telnyx2_port">>, <<"knm_other_port">>]),
                               edit([{[<<"numbers">>, ?TOLL_FREE], kz_json:new()}]),
                               Test()
                       end)
           end,
    Move = fun(Numbers, Name) -> knm_port_orders:prepare(doc(), Name, Numbers) end,
    ByCarrier = fun() ->
                        lists:sort([{value(<<"provider">>, O), value(<<"status">>, O), lists:sort(value(<<"numbers">>, O))} || O <- orders()])
                end,
    [{"each number goes where it was assigned, in as many orders as each carrier needs"
     ,With(fun() ->
                   sync(),
                   {'ok', _} = Move([?N2, ?TOLL_FREE], <<"Bandwidth">>),
                   ?assertEqual([{<<"knm_other_port">>, <<"draft">>, [?N2]}
                                ,{<<"knm_other_port">>, <<"draft">>, [?TOLL_FREE]}
                                ,{<<"knm_telnyx2_port">>, <<"draft">>, [?N1]}
                                ]
                               ,ByCarrier()
                               ),
                   ?assertEqual(1, ets:info('orders', 'size')),
                   ?assertEqual([], requests("confirm")),
                   Before = orders(),
                   sync(),
                   ?assertEqual(Before, orders())
           end)
     }
    ,{"one submission orders at all, and each number is in service as one of its own carrier"
     ,With(fun() ->
                   {'ok', _} = Move([?N2, ?TOLL_FREE], <<"Bandwidth">>),
                   {'ok', _} = submit(),
                   ?assertEqual([<<"submitted">>, <<"submitted">>, <<"submitted">>], statuses()),
                   ?assertEqual(?PORT_PENDING, state()),
                   First = seconds({{2027, 3, 11}, {16, 30, 0}}),
                   telnyx_says(<<"foc-date-confirmed">>, ?FOC),
                   [knm_other_port:says(Id, <<"FOC">>, First + 86400) || Id <- other_ids()],
                   sync(),
                   ?assertEqual({?PORT_SCHEDULED, First}, {state(), value(<<"scheduled_date">>, doc())}),
                   telnyx_says(<<"ported">>, ?FOC),
                   [knm_other_port:says(Id, <<"COMPLETE">>) || Id <- other_ids()],
                   sync(),
                   ?assertEqual([{[?N2, ?TOLL_FREE], <<"knm_bandwidth2">>}, {[?N1], <<"knm_telnyx2">>}], lists:sort(fun({_, A}, {_, B}) -> A =< B end, created())),
                   ?assertEqual(?PORT_COMPLETED, state())
           end)
     }
    ,{"numbers of one carrier that cannot be put in service do not hold up those of the other"
     ,With(fun() ->
                   {'ok', _} = Move([?N2, ?TOLL_FREE], <<"Bandwidth">>),
                   {'ok', _} = submit(),
                   flag_set('failed_module', <<"knm_telnyx2">>),
                   telnyx_says(<<"ported">>, ?FOC),
                   [knm_other_port:says(Id, <<"COMPLETE">>) || Id <- other_ids()],
                   sync(),
                   ?assertEqual([?N1], kz_json:get_keys(kzd_port_requests:numbers(doc()))),
                   ?assertEqual([<<"not_in_service">>], alert_codes()),
                   flag_set('failed_module', 'undefined'),
                   sync(),
                   ?assertEqual({?PORT_COMPLETED, []}, {state(), alert_codes()})
           end)
     }
    ,{"a carrier that is out of reach keeps the other from being submitted, but not from being ready"
     ,With(fun() ->
                   flag_set('down', 'true'),
                   {'error', {'no_response', _}} = Move([?N2], <<"Bandwidth">>),
                   ?assertEqual([{<<"knm_other_port">>, <<"draft">>, [?N2]}], ByCarrier()),
                   ?assertEqual([<<"prepare_failed">>], alert_codes()),
                   ?assertEqual([<<"Telnyx">>], [value(<<"carrier">>, A) || A <- value(<<"alerts">>, carrier_doc())]),
                   ?assertMatch({'error', {'no_response', _}}, submit()),
                   ?assertEqual([], knm_other_port:calls('submit')),
                   {'ok', _} = Move([?N1, ?TOLL_FREE], <<"Bandwidth">>),
                   ?assertEqual([], alert_codes()),
                   {'ok', _} = submit(),
                   ?assertEqual(?PORT_PENDING, state())
           end)
     }
    ,{"what one refuses is for us to see to, while the other goes on"
     ,With(fun() ->
                   {'ok', _} = Move([?N2, ?TOLL_FREE], <<"Bandwidth">>),
                   {'ok', _} = submit(),
                   _ = mails(),
                   [Refused, Other] = other_ids(),
                   knm_other_port:says(Refused, <<"EXCEPTION">>),
                   telnyx_says(<<"ported">>, ?FOC),
                   sync(),
                   ?assertEqual({?PORT_PENDING, [<<"7205">>]}, {state(), alert_codes()}),
                   ?assertEqual([{[?N1], <<"knm_telnyx2">>}], created()),
                   [Comment] = kzd_port_requests:comments(doc()),
                   ?assertEqual(<<"Bandwidth">>, kzd_comment:author(Comment)),
                   %% and its number goes to the first after all
                   {'ok', _} = knm_port_orders:cancel(doc(), Refused, metadata()),
                   ?assertEqual({'error', 'invalid_state'}, Move([?N2], <<"Telnyx">>)),
                   knm_other_port:says(Refused, <<"CANCELLED">>),
                   sync(),
                   ?assertNotEqual(?PORT_CANCELED, state()),
                   ?assertEqual({'error', 'invalid_state'}, Move([?N2, ?TOLL_FREE], <<"Telnyx">>)),
                   {'ok', _} = Move([?N2], <<"Telnyx">>),
                   {'ok', _} = submit(),
                   ?assertEqual([], alert_codes()),
                   ?assertEqual([{<<"knm_other_port">>, <<"submitted">>, [?TOLL_FREE]}
                                ,{<<"knm_telnyx2_port">>, <<"ported">>, [?N1]}
                                ,{<<"knm_telnyx2_port">>, <<"submitted">>, [?N2]}
                                ]
                               ,ByCarrier()
                               ),
                   ?assertEqual([Refused, Other], other_ids()),
                   ?assertEqual(1, length([Id || Id <- knm_other_port:calls('submit'), Id =:= Other]))
           end)
     }
    ,{"a number whose submission got no answer is not ordered elsewhere until the carrier says"
     ,With(fun() ->
                   edit([{<<"numbers">>, kz_json:from_list([{?N1, kz_json:new()}])}]),
                   sync(),
                   flag_set('lose_confirm', 'true'),
                   ?assertMatch({'error', {'no_response', _}}, submit()),
                   ?assertEqual([<<"submit_failed">>], alert_codes()),
                   flag_set('down', 'true'),
                   ?assertEqual([{?N1, <<"Telnyx">>, 'false'}], numbers()),
                   ?assertEqual({'error', 'invalid_state'}, Move([?N1], <<"Bandwidth">>)),
                   sync(),
                   ?assertEqual({'error', 'invalid_state'}, Move([?N1], <<"Bandwidth">>)),
                   flag_set('down', 'false'),
                   sync(),
                   ?assertEqual({?PORT_PENDING, [<<"submitted">>], []}, {state(), statuses(), alert_codes()}),
                   ?assertEqual([], other_ids())
           end)
     }
    ,{"until then nothing is taken for not ordered: not by a call, nor when the request went on by hand"
     ,With(fun() ->
                   edit([{<<"numbers">>, kz_json:from_list([{?N1, kz_json:new()}])}]),
                   sync(),
                   flag_set('lose_confirm', 'true'),
                   {'error', {'no_response', _}} = submit(),
                   ?assertEqual({'true', [<<"draft">>]}, {knm_port_orders:is_ordered(doc()), statuses()}),
                   flag_set('down', 'true'),
                   ?assertEqual('ok', called(?N1)),
                   edit([{<<"pvt_port_state">>, ?PORT_PENDING}]),
                   sync(),
                   ?assertEqual([], [Path || {_, 'delete', Path, _} <- ets:tab2list('log')]),
                   ?assertEqual({[<<"draft">>], [?N1], []}, {statuses(), numbers_left(), created()}),
                   flag_set('down', 'false'),
                   sync(),
                   ?assertEqual([<<"submitted">>], statuses())
           end)
     }
    ,{"canceling it asks the carrier first, which may have it"
     ,With(fun() ->
                   edit([{<<"numbers">>, kz_json:from_list([{?N1, kz_json:new()}])}]),
                   sync(),
                   flag_set('lose_confirm', 'true'),
                   {'error', {'no_response', _}} = submit(),
                   {'ok', _} = knm_port_orders:cancel(doc(), 'undefined', metadata()),
                   ?assertEqual([], [Path || {_, 'delete', Path, _} <- ets:tab2list('log')]),
                   ?assertEqual({[<<"canceling">>], 1}, {statuses(), length(requests("cancel"))})
           end)
     }
    ,{"a number that is ordered by hand is on no order, and the rest is ported without it"
     ,With(fun() ->
                   sync(),
                   {'ok', _} = Move([?TOLL_FREE], <<"by_hand">>),
                   {'ok', _} = submit(),
                   ?assertEqual({[<<"submitted">>], []}, {statuses(), alert_codes()}),
                   ?assertMatch([{?N1, _, 'false'}, {?N2, _, 'false'}, {?TOLL_FREE, 'undefined', 'true'}], numbers()),
                   ?assertNot(value(<<"can_submit">>, knm_port_orders:public_fields(doc()))),
                   telnyx_says(<<"ported">>, ?FOC),
                   sync(),
                   ?assertEqual({?PORT_PENDING, []}, {state(), alert_codes()}),
                   ?assertEqual([?TOLL_FREE], kz_json:get_keys(kzd_port_requests:numbers(doc()))),
                   %% somebody says that it is done
                   _ = created(),
                   {'ok', Completed} = knm_port_request:transition(doc(), metadata(), ?PORT_COMPLETED),
                   ?assertEqual(?PORT_COMPLETED, knm_port_request:current_state(Completed)),
                   ?assertEqual([{[?TOLL_FREE], 'undefined'}], created())
           end)
     }
    ,{"a call to a number that is ordered by hand puts only that one in service"
     ,With(fun() ->
                   {'ok', _} = Move([?N2, ?TOLL_FREE], <<"by_hand">>),
                   {'ok', _} = submit(),
                   _ = mails(),
                   Before = length(requests("get")),
                   ?assertEqual('ok', called(?N2)),
                   ?assertEqual({[{[?N2], 'undefined'}], Before}, {created(), length(requests("get"))}),
                   ?assertEqual({?PORT_PENDING, [?N1, ?TOLL_FREE]}, {state(), numbers_left()}),
                   telnyx_says(<<"ported">>, ?FOC),
                   ?assertEqual('ok', called(?N1)),
                   ?assertEqual({?PORT_PENDING, [?TOLL_FREE]}, {state(), numbers_left()}),
                   ?assertEqual('ok', called(?TOLL_FREE)),
                   ?assertEqual({?PORT_COMPLETED, []}, {state(), numbers_left()}),
                   ?assertEqual([fun kapi_notifications:publish_ported/1], mails())
           end)
     }
    ,{"when that fails it is tried again without another call"
     ,With(fun() ->
                   {'ok', _} = Move([?TOLL_FREE], <<"by_hand">>),
                   {'ok', _} = submit(),
                   flag_set('failed_numbers', #{?TOLL_FREE => kz_json:new()}),
                   ?assertEqual('ok', called(?TOLL_FREE)),
                   ?assertEqual({[<<"not_in_service">>], [?N1, ?N2, ?TOLL_FREE]}, {alert_codes(), numbers_left()}),
                   flag_set('failed_numbers', #{}),
                   sync(),
                   ?assertEqual({[], [?N1, ?N2]}, {alert_codes(), numbers_left()}),
                   ?assertEqual('undefined', value(<<"arrived">>, carrier_doc()))
           end)
     }
    ,{"also when no order is left"
     ,With(fun() ->
                   submitted(),
                   Cancel = fun(Id) ->
                                    {'ok', _} = knm_port_orders:cancel(doc(), Id, metadata()),
                                    telnyx_says(Id, <<"cancelled">>, 'null')
                            end,
                   lists:foreach(Cancel, telnyx_ids()),
                   sync(),
                   {'ok', _} = Move('all', <<"by_hand">>),
                   ?assertEqual([], orders()),
                   flag_set('failed_numbers', #{?N1 => kz_json:new()}),
                   ?assertEqual('ok', called(?N1)),
                   ?assertEqual({[<<"not_in_service">>], 'true'}, {alert_codes(), knm_port_orders:is_open(doc())}),
                   flag_set('failed_numbers', #{}),
                   sync(),
                   ?assertEqual({[], [?N2, ?TOLL_FREE], [?N1]}, {alert_codes(), numbers_left(), service_numbers()})
           end)
     }
    ,{"a draft that its carrier did not delete is never submitted, and is deleted later"
     ,With(fun() ->
                   sync(),
                   [Local] = [Id || Id <- telnyx_ids(), value([<<"phone_numbers">>, 1, <<"phone_number">>], telnyx_order(Id)) =/= ?TOLL_FREE],
                   [TollFree] = telnyx_ids() -- [Local],
                   telnyx_says(TollFree, <<"in-process">>, 'null'),
                   sync(),
                   flag_set('refuse_delete', 'true'),
                   {'ok', _} = Move([?N1, ?N2], <<"Bandwidth">>),
                   Seen = fun() -> [value(<<"id">>, O) || O <- value(<<"orders">>, knm_port_orders:public_fields(doc()))] end,
                   ?assertNot(lists:member(Local, Seen())),
                   sync(),
                   ?assertNot(lists:member(Local, Seen())),
                   {'ok', _} = submit(),
                   ?assertEqual([], requests("confirm")),
                   ?assertEqual({<<"draft">>, []}, {value([<<"status">>, <<"value">>], telnyx_order(Local)), alert_codes()}),
                   ?assertNot(value(<<"can_submit">>, knm_port_orders:public_fields(doc()))),
                   flag_set('refuse_delete', 'false'),
                   sync(),
                   ?assertEqual([TollFree], telnyx_ids()),
                   ?assertNot(lists:member(<<"draft">>, statuses()))
           end)
     }
    ,{"nor does it keep the request from being completed"
     ,With(fun() ->
                   edit([{<<"numbers">>, kz_json:from_list([{?N1, kz_json:new()}])}]),
                   sync(),
                   flag_set('refuse_delete', 'true'),
                   {'ok', _} = Move('all', <<"Bandwidth">>),
                   {'ok', _} = submit(),
                   ?assertEqual([], requests("confirm")),
                   [Id] = other_ids(),
                   knm_other_port:says(Id, <<"COMPLETE">>),
                   sync(),
                   ?assertEqual(?PORT_COMPLETED, state()),
                   flag_set('refuse_delete', 'false'),
                   sync(),
                   ?assertEqual({[], 'false'}, {telnyx_ids(), knm_port_orders:is_open(doc())})
           end)
     }
    ,{"a call does nothing to a request that waits for review, and one that is all by hand is with people"
     ,With(fun() ->
                   sync(),
                   ?assertEqual('not_ordered', called(?N1)),
                   {'ok', _} = Move([?TOLL_FREE], <<"by_hand">>),
                   {'ok', _} = submit(),
                   _ = created(),
                   edit([{<<"pvt_port_state">>, ?PORT_SUBMITTED}]),
                   ?assertEqual('ok', called(?TOLL_FREE)),
                   ?assertEqual({[], ?PORT_SUBMITTED}, {created(), state()})
           end)
     }
    ,{"when all are ordered by hand the drafts are gone, and it is left alone"
     ,With(fun() ->
                   sync(),
                   {'ok', _} = Move('all', <<"by_hand">>),
                   ?assertEqual({[], 0}, {orders(), ets:info('orders', 'size')}),
                   Saved = kz_doc:revision(doc()),
                   sync(),
                   ?assertEqual(Saved, kz_doc:revision(doc())),
                   ?assertEqual({'error', 'invalid_state'}, submit())
           end)
     }
    ,{"a number that is added later goes where the request goes"
     ,With(fun() ->
                   edit([{<<"numbers">>, kz_json:from_list([{?N1, kz_json:new()}])}]),
                   {'ok', _} = Move('all', <<"Bandwidth">>),
                   edit([{[<<"numbers">>, ?N2], kz_json:new()}]),
                   sync(),
                   ?assertEqual([{?N1, <<"Bandwidth">>, 'true'}, {?N2, <<"Bandwidth">>, 'true'}], numbers()),
                   ?assertEqual(0, ets:info('orders', 'size'))
           end)
     }
    ,{"canceling the request cancels at all carriers"
     ,With(fun() ->
                   {'ok', _} = Move([?N2], <<"Bandwidth">>),
                   {'ok', _} = submit(),
                   {'ok', _} = knm_port_orders:cancel(doc(), 'undefined', metadata()),
                   [telnyx_says(Id, <<"cancelled">>, 'null') || Id <- telnyx_ids()],
                   sync(),
                   ?assertNotEqual(?PORT_CANCELED, state()),
                   [knm_other_port:says(Id, <<"CANCELLED">>) || Id <- other_ids()],
                   sync(),
                   ?assertEqual(?PORT_CANCELED, state())
           end)
     }
    ,{"the dates offered suit both, and a carrier that does not say is left out"
     ,With(fun() ->
                   {'ok', _} = Move([?N2], <<"Bandwidth">>),
                   Telnyx = dates(),
                   ?assertEqual(3, length(Telnyx)),
                   {Start, _} = hd(Telnyx),
                   knm_other_port:flag({'dates', ?N2}, [{Start + 60, Start + 60}]),
                   ?assertEqual([{Start + 60, Start + 60}], dates())
           end)
     }
    ].

%%% A carrier that has no drafts

no_drafts() ->
    With = fun(Test) ->
                   run(fun() ->
                               flag_set('providers', [<<"knm_other_port">>]),
                               knm_other_port:flag('no_drafts', 'true'),
                               Test()
                       end)
           end,
    CancelLost =
        fun(IsWhole) ->
            fun() ->
                    sync(),
                    knm_other_port:flag('lose_answer', 'true'),
                    {'error', {'no_response', _}} = submit(),
                    OrderId = case IsWhole of
                                  'true' -> 'undefined';
                                  'false' -> kz_doc:id(hd(orders()))
                              end,
                    %% not while the carrier does not say
                    knm_other_port:flag('down', 'true'),
                    ?assertMatch({'error', {'no_response', _}}, knm_port_orders:cancel(doc(), OrderId, metadata())),
                    ?assertEqual({?PORT_SUBMITTED, [<<"draft">>], 'true'}, {state(), statuses(), knm_port_orders:is_ordered(doc())}),
                    knm_other_port:flag('down', 'false'),
                    {'ok', _} = knm_port_orders:cancel(doc(), OrderId, metadata()),
                    ?assertEqual([<<"canceling">>], statuses()),
                    ?assertNotEqual(?PORT_CANCELED, state()),
                    [Id] = other_ids(),
                    ?assertEqual([Id], [kz_doc:id(Order) || Order <- orders()]),
                    knm_other_port:says(Id, <<"CANCELLED">>),
                    sync(),
                    ?assertEqual({[<<"canceled">>], IsWhole}, {statuses(), state() =:= ?PORT_CANCELED})
            end
        end,
    [{"the review is the same, and the carrier hears of it when it is submitted"
     ,With(fun() ->
                   sync(),
                   sync(),
                   ?assertEqual({[<<"draft">>], []}, {statuses(), other_ids()}),
                   ?assertEqual(1, length(knm_other_port:calls('update'))),
                   {'ok', _} = submit(),
                   ?assertEqual([{['bill', 'loa'], wanted()}], [{lists:sort(D), T} || {D, T} <- knm_other_port:calls('place')]),
                   ?assertEqual({[<<"submitted">>], ?PORT_PENDING}, {statuses(), state()}),
                   ?assertEqual(other_ids(), [kz_doc:id(Order) || Order <- orders()])
           end)
     }
    ,{"an order whose answer got lost is found, and not placed twice"
     ,With(fun() ->
                   sync(),
                   knm_other_port:flag('lose_answer', 'true'),
                   ?assertMatch({'error', {'no_response', _}}, submit()),
                   knm_other_port:flag('lose_answer', 'false'),
                   _ = submit(),
                   ?assertEqual(1, length(other_ids())),
                   ?assertEqual({[<<"submitted">>], ?PORT_PENDING}, {statuses(), state()})
           end)
     }
    ,{"an order whose answer got lost is canceled at the carrier", With(CancelLost('true'))}
    ,{"also when only that order is canceled", With(CancelLost('false'))}
    ,{"one that the carrier did not get is a draft after all"
     ,With(fun() ->
                   sync(),
                   knm_other_port:flag('lose_answer', 'true'),
                   {'error', {'no_response', _}} = submit(),
                   'ok' = knm_other_port:delete_order(kz_json:from_list([{<<"id">>, hd(other_ids())}])),
                   {'ok', _} = knm_port_orders:cancel(doc(), 'undefined', metadata()),
                   ?assertEqual({?PORT_CANCELED, [<<"canceled">>]}, {state(), statuses()})
           end)
     }
    ,{"drafts of a request that is canceled are just forgotten"
     ,With(fun() ->
                   sync(),
                   {'ok', _} = knm_port_orders:cancel(doc(), 'undefined', metadata()),
                   ?assertEqual(?PORT_CANCELED, state()),
                   ?assertEqual([], other_ids())
           end)
     }
    ].

%%% Steps

%% Where each number goes, and whether it can go elsewhere.
numbers() ->
    Numbers = value(<<"numbers">>, knm_port_orders:public_fields(doc())),
    [{Number, value(<<"carrier">>, Fields), value(<<"can_move">>, Fields)} || {Number, Fields} <- lists:sort(kz_json:to_proplist(Numbers))].

other_ids() -> [Id || #{id := Id} <- knm_other_port:orders()].

dates() ->
    {'ok', Details} = knm_port_orders:details(doc()),
    [{value(<<"start">>, Window), value(<<"end">>, Window)} || Window <- value(<<"available_dates">>, Details)].


%% When orders are looked at that have no date yet.
sync() ->
    flag_set({'cache', {'knm_port_orders', 'last_look', ?ID}}, 'undefined'),
    sync(kz_time:now_s()).

sync(Now) -> knm_port_orders:sync_request(doc(), Now).

called(Number) -> knm_port_orders:called(doc(), Number).

service_numbers() -> lists:sort(kz_json:get_keys(kzd_port_requests:pvt_ported_numbers(doc(), kz_json:new()))).
numbers_left() -> lists:sort(kz_json:get_keys(kzd_port_requests:numbers(doc(), kz_json:new()))).

wait_until_done() ->
    case knm_port_orders:is_busy(doc()) of
        'false' -> 'ok';
        'true' -> timer:sleep(10), wait_until_done()
    end.

submit() -> knm_port_orders:submit(doc(), 'undefined', metadata()).

submit_as_in(State) ->
    knm_port_orders:submit(kzd_port_requests:set_pvt_port_state(doc(), State), 'undefined', metadata()).

submitted() ->
    sync(),
    {'ok', _} = submit(),
    _ = mails(),
    'ok'.

refuse() ->
    [Id] = telnyx_ids(),
    Detail = kz_json:from_list_recursive([{<<"code">>, <<"ACCOUNT_NUMBER_MISMATCH">>}
                                         ,{<<"description">>, <<"Wrong account number">>}
                                         ,{<<"remediation">>, [{<<"action">>, <<"update_order_fields">>}]}
                                         ]),
    telnyx_set(Id, [{[<<"status">>, <<"value">>], <<"exception">>}, {[<<"status">>, <<"details">>], [Detail]}]).

metadata() -> knm_port_request:transition_metadata(?MASTER_ACCOUNT_ID, 'undefined').

seconds(DateTime) -> calendar:datetime_to_gregorian_seconds(DateTime).

value(Key, JObj) -> kz_json:get_value(Key, JObj).

state() -> knm_port_request:current_state(doc()).
carrier_doc() -> kzd_port_requests:pvt_carrier(doc(), kz_json:new()).
orders() -> kz_json:get_list_value(<<"orders">>, carrier_doc(), []).
statuses() -> [value(<<"status">>, Order) || Order <- orders()].
alert_codes() -> [value(<<"code">>, Alert) || Alert <- kz_json:get_list_value(<<"alerts">>, carrier_doc(), [])].

%%% What happened

log(Entry) ->
    Key = erlang:unique_integer(['monotonic']),
    'true' = ets:insert('log', erlang:insert_element(1, Entry, Key)),
    'ok'.

mails() ->
    Mails = [{Key, Publisher} || {Key, 'mail', Publisher, _} <- ets:tab2list('log')],
    _ = [ets:delete('log', Key) || {Key, _} <- Mails],
    [Publisher || {_, Publisher} <- Mails].

created() ->
    Created = [{Key, Numbers, Module} || {Key, 'create', Numbers, Module} <- ets:tab2list('log')],
    _ = [ets:delete('log', Key) || {Key, _, _} <- Created],
    [{Numbers, Module} || {_, Numbers, Module} <- Created].

%% One lookup is for callflows and one for trunks.
reconciled() -> lists:uniq([Numbers || {_, 'reconciled', Numbers} <- ets:tab2list('log')]).

requests("get") -> [Path || {_, 'get', Path, _} <- ets:tab2list('log')];
requests("patch") -> [Path || {_, 'patch', Path, _} <- ets:tab2list('log')];
requests(Action) -> [Path || {_, 'post', Path, _} <- ets:tab2list('log'), lists:last(Path) =:= Action].

flag(Key, Default) ->
    case ets:lookup('flags', Key) of
        [{_, Value}] -> Value;
        [] -> Default
    end.
flag_set(Key, Value) -> ets:insert('flags', {Key, Value}).

%%% The database

doc() -> doc(?ID).
doc(Id) ->
    [{_, Doc}] = ets:lookup('db', Id),
    Doc.

save(Doc) ->
    Id = kz_doc:id(Doc),
    Saved = case ets:lookup('db', Id) of [] -> 'undefined'; [{_, Old}] -> kz_doc:revision(Old) end,
    case kz_doc:revision(Doc) =:= Saved of
        'false' -> {'error', 'conflict'};
        'true' ->
            %% as it would come back, so that nothing is kept that JSON cannot
            New = kz_doc:set_revision(kz_json:decode(kz_json:encode(Doc)), kz_binary:rand_hex(8)),
            ets:insert('db', {Id, New}),
            {'ok', New}
    end.

edit(Values) ->
    {'ok', _} = save(kz_json:set_values(Values, doc())).

%%% Telnyx

telnyx(Method, Path, Query, Body) ->
    log({Method, Path, Body}),
    timer:sleep(flag('slow', 0)),
    case flag('down', 'false') of
        'true' -> {'error', 'timeout'};
        'false' -> answer(Method, Path, Query, Body)
    end.

answer('post', ["porting_orders"], _, Body) ->
    Reference = value(<<"customer_reference">>, Body),
    IsTollFree = fun(<<"+1800", _/binary>>) -> 'true'; (_) -> 'false' end,
    {TollFree, Local} = lists:partition(IsTollFree, value(<<"phone_numbers">>, Body)),
    Ids = [telnyx_new(Numbers, Reference) || Numbers <- [Local, TollFree], Numbers =/= []],
    ok(201, [kz_json:delete_key(<<"phone_numbers">>, telnyx_order(Id)) || Id <- Ids]);
answer('get', ["porting_orders"], Query, _) ->
    <<_/binary>> = Reference = props:get_value(<<"customer_reference">>, props:get_value(<<"filter">>, Query)),
    %% the worst reading of the documentation: a part of it is enough
    ok(200, [Order || {_, Order} <- ets:tab2list('orders'), binary:match(value(<<"customer_reference">>, Order), Reference) =/= 'nomatch']);
answer('post', ["documents"], _, Body) ->
    <<"pdf of ", _/binary>> = base64:decode(value(<<"file">>, Body)),
    ok(201, kz_json:from_list([{<<"id">>, <<"doc-", (value(<<"filename">>, Body))/binary>>}]));
answer(Method, ["porting_orders", Id | Rest], _, Body) ->
    case ets:lookup('orders', list_to_binary(Id)) of
        [] -> refused(404, <<"Not found">>);
        [{Key, Order}] -> order_answer(Method, Rest, Body, Key, Order)
    end.

order_answer('get', [], _, _, Order) -> ok(200, Order);
order_answer('get', ["allowed_foc_windows"], _, _, _) ->
    Windows = [{<<"2027-03-09T15:00:00Z">>, <<"2027-03-09T23:00:00Z">>}
              ,{?WINDOW, <<"2027-03-10T23:00:00Z">>}
              ,{<<"2027-03-12T15:00:00Z">>, <<"2027-03-12T23:00:00Z">>}
              ],
    ok(200, [kz_json:from_list([{<<"started_at">>, S}, {<<"ended_at">>, E}]) || {S, E} <- Windows]);
order_answer('get', ["requirements"], _, _, _) ->
    ok(200, [kz_json:from_list_recursive([{<<"missing">>, 'false'}, {<<"requirement_type">>, [{<<"name">>, <<"LOA">>}]}])]);
order_answer('patch', [], Body, Key, Order) ->
    case {flag('during_patch', 'undefined'), flag('refuse_patch', 'false')} of
        {_, 'true'} -> refused(422, <<"Address is not valid">>);
        {'undefined', _} -> patched(Key, Order, Body);
        {During, _} -> During(), patched(Key, Order, Body)
    end;
order_answer('post', ["actions", "confirm"], _, Key, Order) ->
    case flag('refuse_confirm', 'false') of
        'true' -> refused(422, <<"Documents are missing">>);
        'false' ->
            telnyx_says(Key, <<"in-process">>, 'null'),
            telnyx_set(Key, [{<<"support_key">>, kz_json:get_ne_binary_value(<<"support_key">>, Order, <<"sr_1">>)}]),
            case flag('lose_confirm', 'false') of
                'true' -> {'error', 'timeout'};
                'false' -> ok(200, telnyx_order(Key))
            end
    end;
order_answer('post', ["actions", "cancel"], _, Key, _) ->
    case flag('refuse_cancel', 'false') of
        'true' -> refused(422, <<"Within 48 hours of the FOC date">>);
        'false' ->
            telnyx_says(Key, <<"cancel-pending">>, 'null'),
            ok(200, telnyx_order(Key))
    end;
order_answer('delete', [], _, Key, _) ->
    case flag('refuse_delete', 'false') of
        'true' -> refused(500, <<"Try again later">>);
        'false' ->
            ets:delete('orders', Key),
            {'ok', 204, [], <<>>}
    end.

patched(Key, Order, Body) ->
    ets:insert('orders', {Key, kz_json:merge(Order, kz_json:delete_key(<<"documents">>, Body))}),
    ok(200, telnyx_order(Key)).

ok(Code, Data) -> {'ok', Code, [], kz_json:encode(kz_json:from_list([{<<"data">>, Data}]))}.

refused(Code, Detail) ->
    Error = kz_json:from_list([{<<"title">>, <<"Refused">>}, {<<"detail">>, Detail}]),
    {'ok', Code, [], kz_json:encode(kz_json:from_list([{<<"errors">>, [Error]}]))}.

telnyx_new(Numbers, Reference) ->
    Id = <<"order", (integer_to_binary(erlang:unique_integer(['monotonic', 'positive']) + 1000000000))/binary>>,
    Order = kz_json:from_list_recursive([{<<"id">>, Id}
                                        ,{<<"customer_reference">>, Reference}
                                        ,{<<"status">>, [{<<"value">>, <<"draft">>}]}
                                        ,{<<"support_key">>, 'null'}
                                        ]),
    ets:insert('orders', {Id, kz_json:set_value(<<"phone_numbers">>, phone_numbers(Numbers), Order)}),
    Id.

phone_numbers(Numbers) -> [kz_json:from_list([{<<"phone_number">>, Number}]) || Number <- Numbers].

telnyx_ids() -> [Id || {Id, _} <- ets:tab2list('orders')].
telnyx_order(Id) -> [{_, Order}] = ets:lookup('orders', Id), Order.
telnyx_set(Id, Values) -> ets:insert('orders', {Id, kz_json:set_values(Values, telnyx_order(Id))}).

telnyx_says(Status, Date) -> telnyx_says(hd(telnyx_ids()), Status, Date).
telnyx_says(Id, Status, Date) ->
    telnyx_set(Id, [{[<<"status">>, <<"value">>], Status}
                   ,{[<<"status">>, <<"details">>], []}
                   ,{[<<"activation_settings">>, <<"foc_datetime_actual">>], Date}
                   ]).
