%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%% @end
%%%-----------------------------------------------------------------------------
%% Included after the module's records by the TEST build only.
registration_state_test_() ->
    [fun() ->
         registration_test_setup(),
         try Test() after registration_test_cleanup(ok) end
     end || Test <- [fun invalid_registration_preserves_row/0,
                     fun wildcard_unregister_is_valid/0,
                     fun a_replaced_contacts_unregister_is_ignored/0,
                     fun multiple_aors_do_not_crash/0,
                     fun refresh_repairs_missing_identity/0,
                     fun refresh_auth_failure_stays_unroutable/0,
                     fun refresh_keeps_complete_identity/0,
                     fun password_proxy_preserves_aor/0,
                     fun token_proxy_preserves_aor/0,
                     fun proxy_identity_stays_in_account/0,
                     fun a_moved_phone_keeps_the_later_sbc_in_either_order/0,
                     fun a_late_replay_does_not_replace_a_live_registration/0,
                     fun the_same_sbc_keeps_its_later_time/0,
                     fun a_phone_moving_back_is_followed/0,
                     fun a_report_without_registered_at_is_inserted/0,
                     fun the_same_sbc_without_registered_at_keeps_its_time/0,
                     fun a_second_sync_follows_the_first/0,
                     fun reconnects_leave_one_second_sync/0,
                     fun a_lost_queue_cancels_the_second_sync/0]].

registration_test_setup() ->
    ets:new(?MODULE, [named_table, set, {keypos, #registration.id}]),
    register(?MODULE, self()),
    meck:new(kz_cache, [passthrough]),
    meck:expect(kz_cache, peek_local, fun(_, _) ->
        {ok, kz_json:from_list([{<<"Custom-Channel-Vars">>,
            kz_json:from_list([{<<"Account-ID">>, <<"0123456789abcdef0123456789abcdef">>},
                               {<<"Authorizing-ID">>, <<"device">>}])}])}
    end),
    ok.

registration_test_cleanup(_) ->
    meck:unload(kz_cache),
    unregister(?MODULE),
    ets:delete(?MODULE),
    registration_test_drain().

registration_test_drain() ->
    receive {'$gen_cast', _} -> registration_test_drain() after 0 -> ok end.

registration_test_event() ->
    kz_json:from_list([{<<"Event-Category">>, <<"directory">>},
                      {<<"Event-Name">>, <<"reg_success">>},
                      {<<"Msg-ID">>, <<"registration-test">>}, {<<"App-Name">>, <<"test">>}, {<<"App-Version">>, <<"1">>},
                      {<<"Event-Timestamp">>, 1}, {<<"Expires">>, 900},
                      {<<"Realm">>, <<"realm.invalid">>}, {<<"Username">>, <<"phone">>},
                      {<<"Contact">>, <<"sip:phone@192.0.2.1:5060">>},
                      {<<"Proxy-Path">>, <<"sip:192.0.2.2:5060">>}]).

invalid_registration_preserves_row() ->
    Reg = #registration{id={<<"phone">>, <<"realm.invalid">>}, contact= <<"old">>},
    ets:insert(?MODULE, Reg),
    lists:foreach(fun(Field) ->
        lists:foreach(fun(Value) ->
            Event = kz_json:set_value(Field, Value, registration_test_event()),
            ?assertMatch({error, _}, validate_registration(Event)),
            handle_reg_success(Event, []),
            ?assertEqual([Reg], ets:lookup(?MODULE, Reg#registration.id)),
            receive {'$gen_cast', _} -> ?assert(false) after 0 -> ok end
        end, [<<"<null>">>, <<>>, <<"sip:a@b,sip:c@d">>, 17, <<"tel:1234">>])
    end, [<<"Contact">>, <<"Original-Contact">>, <<"Proxy-Path">>]),
    ?assertEqual(ok, validate_registration(registration_test_event())).

wildcard_unregister_is_valid() ->
    Event = kz_json:set_values([{<<"Contact">>, <<"*">>}, {<<"Expires">>, 0}], registration_test_event()),
    ?assertEqual(ok, validate_registration(Event)),
    ?assertEqual(undefined, bridge_uri(<<"*">>, <<"sip:proxy.invalid">>, <<"phone">>, <<"realm.invalid">>)),
    ?assertMatch({error, _}, validate_registration(kz_json:set_value(<<"Expires">>, 900, Event))).

a_replaced_contacts_unregister_is_ignored() ->
    Reg = #registration{id={<<"phone">>, <<"realm.invalid">>}, username= <<"phone">>, realm= <<"realm.invalid">>,
                        account_id= <<"0123456789abcdef0123456789abcdef">>, authorizing_id= <<"device">>,
                        contact= <<"sip:phone@192.0.2.1:5060">>, expires=900, initial=false},
    ets:insert(?MODULE, Reg),
    Unregister = fun(Contact) ->
        kz_json:set_values([{<<"Contact">>, Contact}, {<<"Expires">>, 0}], registration_test_event())
    end,
    %% the late unregister of the contact this one replaced: the row stays and nothing is cast
    handle_reg_success(Unregister(<<"<sip:phone@192.0.2.1:5062>;expires=0">>), []),
    ?assertEqual([Reg], ets:lookup(?MODULE, Reg#registration.id)),
    receive {'$gen_cast', _} -> ?assert(false) after 0 -> ok end,
    %% the held contact's own unregister, as the SBC sends it, deletes
    handle_reg_success(Unregister(<<"<sip:phone@192.0.2.1:5060>;expires=0">>), []),
    receive {'$gen_cast', {delete_registration, _}} -> ok after 0 -> ?assert(false) end,
    %% so does a wildcard
    handle_reg_success(Unregister(<<"*">>), []),
    receive {'$gen_cast', {delete_registration, _}} -> ok after 0 -> ?assert(false) end,
    %% a user this node does not hold is deleted as before, for the notice
    ets:delete(?MODULE, Reg#registration.id),
    handle_reg_success(Unregister(<<"<sip:phone@192.0.2.1:5062>;expires=0">>), []),
    receive {'$gen_cast', {delete_registration, _}} -> ok after 0 -> ?assert(false) end.

multiple_aors_do_not_crash() ->
    A = #registration{id={<<"old">>, <<"realm.invalid">>}, username= <<"old">>, realm= <<"realm.invalid">>, account_id= <<"0123456789abcdef0123456789abcdef">>,
                      authorizing_id= <<"device">>, proxy= <<"sip:proxy.invalid">>},
    B = A#registration{id={<<"new">>, <<"realm.invalid">>}, username= <<"new">>},
    ets:insert(?MODULE, [A, B]),
    ?assertEqual({error, not_found}, lookup_proxy_path(<<"0123456789abcdef0123456789abcdef">>, <<"device">>)),
    ?assertEqual({error, not_found}, lookup_endpoint(<<"device">>, <<"0123456789abcdef0123456789abcdef">>)),
    ets:delete(?MODULE, B#registration.id),
    ?assertMatch({ok, <<"sip:proxy.invalid">>, _}, lookup_proxy_path(<<"0123456789abcdef0123456789abcdef">>, <<"device">>)),
    ?assertEqual({ok, []}, lookup_endpoint(<<"device">>, <<"0123456789abcdef0123456789abcdef">>)).

refresh_repairs_missing_identity() ->
    Reg = #registration{id={<<"phone">>, <<"realm.invalid">>}, username= <<"phone">>,
                        realm= <<"realm.invalid">>, contact= <<"sip:phone@192.0.2.1">>, expires=900, initial=false},
    insert_registration(Reg),
    ?assert(meck:called(kz_cache, peek_local, ['_', '_'])),
    receive {'$gen_cast', {insert_registration, Reg}} -> ok after 0 -> ?assert(false) end,
    receive {'$gen_cast', {update_registration, _, Props}} ->
        ?assertEqual(<<"0123456789abcdef0123456789abcdef">>, props:get_value(#registration.account_id, Props)),
        ?assertEqual(<<"device">>, props:get_value(#registration.authorizing_id, Props))
    after 0 -> ?assert(false) end.

refresh_keeps_complete_identity() ->
    Reg = #registration{id={<<"phone">>, <<"realm.invalid">>}, username= <<"phone">>, realm= <<"realm.invalid">>,
                        account_id= <<"0123456789abcdef0123456789abcdef">>, authorizing_id= <<"device">>, contact= <<"sip:phone@192.0.2.1">>,
                        expires=900, initial=false},
    insert_registration(Reg),
    ?assertNot(meck:called(kz_cache, peek_local, ['_', '_'])).

refresh_auth_failure_stays_unroutable() ->
    meck:expect(kz_cache, peek_local, fun(_, _) -> {error, not_found} end),
    meck:new(kz_amqp_worker, [passthrough]),
    meck:expect(kz_amqp_worker, call, fun(_, _, _) -> {error, timeout} end),
    Reg = #registration{id={<<"phone">>, <<"realm.invalid">>}, username= <<"phone">>, realm= <<"realm.invalid">>,
                        from_user= <<"phone">>, from_host= <<"realm.invalid">>,
                        to_user= <<"phone">>, to_host= <<"realm.invalid">>,
                        contact= <<"sip:phone@192.0.2.1">>, expires=900, initial=false},
    try
        insert_registration(Reg),
        ?assert(meck:called(kz_amqp_worker, call, ['_', '_', '_'])),
        receive {'$gen_cast', {insert_registration, Reg}} ->
            handle_cast({insert_registration, Reg}, test)
        after 0 -> ?assert(false) end,
        receive {'$gen_cast', {update_registration, _, _}} -> ?assert(false) after 0 -> ok end,
        ?assertEqual({error, not_found}, lookup_proxy_path(<<"0123456789abcdef0123456789abcdef">>, <<"device">>))
    after meck:unload(kz_amqp_worker) end.

password_proxy_preserves_aor() ->
    Props = proxy_vars([{<<"AOR">>, <<"sip:phone@realm.invalid">>}], #{}),
    ?assertEqual(<<"sip:phone@realm.invalid">>, props:get_value(<<"SIP-Invite-To-URI">>, Props)).

token_proxy_preserves_aor() ->
    Props = proxy_vars([{<<"AOR">>, <<"sip:phone@realm.invalid">>}], #{token_registration => true}),
    ?assertEqual(<<"sip:phone@realm.invalid">>, props:get_value(<<"SIP-Invite-To-URI">>, Props)),
    ?assertEqual(<<"sip:phone@realm.invalid">>, props:get_value(<<"KAZOO-AOR">>, Props)).

proxy_identity_stays_in_account() ->
    Reg = #registration{id={<<"phone">>, <<"realm.invalid">>}, username= <<"phone">>,
                        realm= <<"realm.invalid">>, account_id= <<"account-a">>,
                        authorizing_id= <<"device">>, proxy= <<"sip:proxy.invalid">>},
    ets:insert(?MODULE, Reg),
    {ok, <<"sip:proxy.invalid">>, Props} = lookup_proxy_path(<<"account-a">>, <<"device">>),
    ?assertEqual({error, not_found}, lookup_proxy_path(<<"account-b">>, <<"device">>)),
    ?assertEqual(<<"sip:phone@realm.invalid">>, props:get_value(<<"SIP-Invite-To-URI">>, Props)).

%% Two SBCs answering one reg_sync for a phone that moved from A to B: A
%% still holds the binding until it expires there.
sbc_a() -> <<"sip:192.0.2.10:7000;transport=udp">>.
sbc_b() -> <<"sip:192.0.2.20:7000;transport=udp">>.

sbc_report(ProxyPath, RegisteredAt) ->
    CCVs = kz_json:from_list([{<<"Account-ID">>, <<"0123456789abcdef0123456789abcdef">>},
                              {<<"Authorizing-ID">>, <<"device">>}]),
    Event = kz_json:set_values([{<<"Proxy-Path">>, ProxyPath},
                                {<<"First-Registration">>, false},
                                {<<"Custom-Channel-Vars">>, CCVs}],
                               registration_test_event()),
    case RegisteredAt of
        undefined -> Event;
        _ -> kz_json:set_value(<<"Registered-At">>, RegisteredAt, Event)
    end.

%% The casts the handlers sent, applied by the server in the order they came.
apply_casts() ->
    receive {'$gen_cast', Msg} -> handle_cast(Msg, test), apply_casts()
    after 0 -> ok
    end.

routed_via() ->
    case lookup_proxy_path(<<"0123456789abcdef0123456789abcdef">>, <<"device">>) of
        {ok, Proxy, _} -> Proxy;
        Else -> Else
    end.

held_registered_at() ->
    [#registration{registered_at=At}] = ets:lookup(?MODULE, {<<"phone">>, <<"realm.invalid">>}),
    At.

a_moved_phone_keeps_the_later_sbc_in_either_order() ->
    A = sbc_report(sbc_a(), 1000),
    B = sbc_report(sbc_b(), 1600),
    lists:foreach(fun(Order) ->
        ets:delete_all_objects(?MODULE),
        %% both handlers read the table before either insert lands, as when
        %% two SBCs answer one sync at once
        _ = [handle_reg_success(Event, []) || Event <- Order],
        apply_casts(),
        ?assertEqual(sbc_b(), routed_via()),
        ?assertEqual(1600, held_registered_at())
    end, [[A, B], [B, A]]).

a_late_replay_does_not_replace_a_live_registration() ->
    handle_reg_success(sbc_report(sbc_b(), 2000), []),
    apply_casts(),
    handle_reg_success(sbc_report(sbc_a(), 1000), []),
    apply_casts(),
    ?assertEqual(sbc_b(), routed_via()).

%% A replay reads the SBC's write-back table, which can lag the live event
%% the same SBC sent: the row takes the replay but keeps the later time, so
%% the other SBC's older binding still loses.
the_same_sbc_keeps_its_later_time() ->
    handle_reg_success(sbc_report(sbc_b(), 2000), []),
    apply_casts(),
    [#registration{expires=LiveExpires}] = ets:lookup(?MODULE, {<<"phone">>, <<"realm.invalid">>}),
    handle_reg_success(kz_json:set_value(<<"Expires">>, 600, sbc_report(sbc_b(), 1995)), []),
    apply_casts(),
    [#registration{expires=ReplayExpires}] = ets:lookup(?MODULE, {<<"phone">>, <<"realm.invalid">>}),
    ?assertNotEqual(LiveExpires, ReplayExpires),
    ?assertEqual(2000, held_registered_at()),
    handle_reg_success(sbc_report(sbc_a(), 1998), []),
    apply_casts(),
    ?assertEqual(sbc_b(), routed_via()).

a_phone_moving_back_is_followed() ->
    handle_reg_success(sbc_report(sbc_b(), 2000), []),
    apply_casts(),
    handle_reg_success(sbc_report(sbc_a(), 2100), []),
    apply_casts(),
    ?assertEqual(sbc_a(), routed_via()).

%% FreeSWITCH and SBCs on older configs send none: inserted as before.
a_report_without_registered_at_is_inserted() ->
    handle_reg_success(sbc_report(sbc_b(), 2000), []),
    apply_casts(),
    handle_reg_success(sbc_report(sbc_a(), undefined), []),
    apply_casts(),
    ?assertEqual(sbc_a(), routed_via()).

%% An SBC on an older config sends a refresh without Registered-At: the row
%% keeps the time it held, so the other SBC's older binding still loses.
the_same_sbc_without_registered_at_keeps_its_time() ->
    handle_reg_success(sbc_report(sbc_b(), 2000), []),
    apply_casts(),
    handle_reg_success(sbc_report(sbc_b(), undefined), []),
    apply_casts(),
    ?assertEqual(2000, held_registered_at()),
    handle_reg_success(sbc_report(sbc_a(), 1000), []),
    apply_casts(),
    ?assertEqual(sbc_b(), routed_via()).

%% The second request goes out through the worker pool, as registrar_sync
%% does, so a failed publish cannot take down the server that owns the table.
with_sync_mocks(DelayMs, Test) ->
    meck:new(kapi_registration, [passthrough]),
    meck:expect(kapi_registration, publish_sync, fun(_) -> ok end),
    meck:new(kz_amqp_worker, [passthrough]),
    meck:expect(kz_amqp_worker, cast, fun(Req, PubFun) -> PubFun(Req) end),
    meck:new(kapps_config, [passthrough]),
    meck:expect(kapps_config, get_integer, fun(_, <<"registrar_resync_delay_ms">>, _) -> DelayMs;
                                              (App, Key, Default) -> meck:passthrough([App, Key, Default])
                                           end),
    try Test()
    after
        meck:unload(kapps_config),
        meck:unload(kz_amqp_worker),
        meck:unload(kapi_registration)
    end.

consuming(IsConsuming, State) ->
    {noreply, State1} = handle_cast({gen_listener, {is_consuming, IsConsuming}}, State),
    State1.

%% Fires the pending second request, if any, within Ms.
fire_resync(Ms, State) ->
    receive {timeout, _, registrar_resync}=Msg ->
        {noreply, State1} = handle_info(Msg, State),
        fire_resync(0, State1)
    after Ms -> State
    end.

syncs() -> meck:num_calls(kapi_registration, publish_sync, '_').

last_sync_queue() ->
    props:get_value(<<"Server-ID">>, meck:capture(last, kapi_registration, publish_sync, '_', 1)).

%% A phone that registered just before the queue started consuming has no
%% row in the SBC's table yet, so the first replay misses it; the second
%% request, after the write-back timer, gets it.
a_second_sync_follows_the_first() ->
    with_sync_mocks(10, fun() ->
        State = consuming(true, #state{queue = <<"registrar-queue">>}),
        ?assertEqual(1, syncs()),
        _ = fire_resync(1000, State),
        ?assertEqual(2, syncs()),
        ?assert(meck:called(kz_amqp_worker, cast, ['_', '_'])),
        ?assertEqual(<<"registrar-queue">>, last_sync_queue())
    end),
    %% 0 turns the second request off
    with_sync_mocks(0, fun() ->
        State = consuming(true, #state{queue = <<"registrar-queue">>}),
        _ = fire_resync(50, State),
        ?assertEqual(1, syncs())
    end).

%% A broker that flaps sends is_consuming again and again: each sync asks
%% once, and one second request is left, not one per reconnect.
reconnects_leave_one_second_sync() ->
    with_sync_mocks(30, fun() ->
        State = lists:foldl(fun(_, S) -> consuming(true, S) end
                           ,#state{queue = <<"registrar-queue">>}
                           ,lists:seq(1, 5)
                           ),
        ?assertEqual(5, syncs()),
        _ = fire_resync(500, State),
        ?assertEqual(6, syncs())
    end).

%% A queue lost before the second request is due cancels it: it would name
%% the old queue. The new queue's own sync asks again, with its own name.
a_lost_queue_cancels_the_second_sync() ->
    with_sync_mocks(30, fun() ->
        S1 = consuming(true, #state{queue = <<"old-queue">>}),
        S2 = consuming(false, S1),
        _ = fire_resync(100, S2),
        ?assertEqual(1, syncs()),
        {noreply, S3} = handle_cast({gen_listener, {created_queue, <<"new-queue">>}}, S2),
        S4 = consuming(true, S3),
        _ = fire_resync(500, S4),
        ?assertEqual(3, syncs()),
        ?assertEqual(<<"new-queue">>, last_sync_queue())
    end).
