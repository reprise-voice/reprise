%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2027, Vonix LLC
%%% @doc A notification reaches the sockets of its own account only.
%%%
%%% All notifications of a kind are published with the same routing key, so
%%% these go through the subscription and the delivery as they are.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(bh_notifications_tests).

-include_lib("eunit/include/eunit.hrl").

-define(ACCOUNT, <<"6f3b2a1c9d8e7f6a5b4c3d2e1f0a9b8c">>).
-define(OTHER, <<"0a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d">>).
-define(ROUTING_KEY, <<"notifications.sip.missed_call">>).

delivery_test_() ->
    {'setup'
    ,fun setup/0
    ,fun cleanup/1
    ,fun(_) ->
             [{"its own, and no other account's"
              ,?_assertEqual([?ACCOUNT], received(?ACCOUNT, ?ROUTING_KEY))
              }
             ,{"the same when the account is given as its database"
              ,[?_assertEqual([?ACCOUNT], received(kzs_util:format_account_id(?ACCOUNT, Format), ?ROUTING_KEY))
                || Format <- ['encoded', 'unencoded']
               ]
              }
             ,{"the same for all events of a category"
              ,?_assertEqual([?ACCOUNT], received(?ACCOUNT, <<"notifications.sip.*">>))
              }
             ,{"all of them for a superduper admin who asked for all accounts"
              ,?_assertEqual([?ACCOUNT, ?OTHER, 'undefined'], received(<<"*">>, ?ROUTING_KEY))
              }
             ,{"nothing after unsubscribing"
              ,?_assertEqual([], received_after_unsubscribe(?ACCOUNT, ?ROUTING_KEY))
              }
             ]
     end
    }.

setup() ->
    {'ok', Sup} = kazoo_bindings_sup:start_link(),
    meck:new('kapps_config', ['passthrough']),
    meck:expect('kapps_config', 'get_ne_binaries', fun(_, _, Default) -> Default end),
    meck:expect('kapps_config', 'get_integer', fun(_, _, Default) -> Default end),
    meck:expect('kapps_config', 'set_default', fun(_, _, _) -> {'ok', kz_json:new()} end),
    wait_for_table(50),
    bh_notifications:init(),
    Sup.

cleanup(Sup) ->
    meck:unload(),
    unlink(Sup),
    Ref = monitor('process', Sup),
    exit(Sup, 'shutdown'),
    receive {'DOWN', Ref, 'process', Sup, _} -> 'ok' end.

%% The table is given to `kazoo_bindings' after it has started.
wait_for_table(0) -> error('no_table');
wait_for_table(Tries) ->
    case ets:info(kazoo_bindings:table_id(), 'owner') =:= whereis('kazoo_bindings') of
        'true' -> 'ok';
        'false' ->
            timer:sleep(20),
            wait_for_table(Tries - 1)
    end.

%% The accounts whose missed calls a socket gets after subscribing.
received(AccountId, Binding) ->
    Payload = payload(AccountId, Binding),
    Context = bh_events:subscribe(context(), Payload),
    publish(),
    Accounts = accounts(),
    _ = bh_events:unsubscribe(Context, Payload),
    Accounts.

received_after_unsubscribe(AccountId, Binding) ->
    Payload = payload(AccountId, Binding),
    Context = bh_events:subscribe(context(), Payload),
    _ = bh_events:unsubscribe(Context, Payload),
    publish(),
    accounts().

context() ->
    bh_context:setters(bh_context:new()
                      ,[{fun bh_context:set_auth_account_id/2, ?ACCOUNT}
                       ,{fun bh_context:set_websocket_pid/2, self()}
                       ]).

payload(AccountId, Binding) ->
    kz_json:from_list_recursive([{<<"data">>, [{<<"account_id">>, AccountId}
                                              ,{<<"binding">>, Binding}
                                              ]}
                                ]).

publish() ->
    lists:foreach(fun(AccountId) ->
                          blackhole_listener:handle_amqp_event(missed_call(AccountId), [], ?ROUTING_KEY)
                  end
                 ,[?ACCOUNT, ?OTHER, 'undefined']
                 ).

missed_call(AccountId) ->
    kz_json:from_list([{<<"Event-Category">>, <<"notification">>}
                      ,{<<"Event-Name">>, <<"missed_call">>}
                      ,{<<"Account-ID">>, AccountId}
                      ,{<<"Call-ID">>, <<"call@example.com">>}
                      ]).

%% `handle_amqp_event' returns when the event is with every socket.
accounts() ->
    receive
        {'send_data', Event} ->
            [kz_json:get_value([<<"data">>, <<"account_id">>], Event) | accounts()]
    after 0 -> []
    end.
