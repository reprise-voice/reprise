%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2027, Vonix LLC
%%% @doc What a socket gives back when it unsubscribes or closes.
%%%
%%% The listeners are shared by all the sockets of a node, and the broker stops
%%% sending the events of one when nobody is left that counts for it. So a
%%% socket has to give back what it took, and nothing else.
%%%
%%% The subscriptions are to `test.{WHAT}', which this module answers for.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(bh_events_tests).

-export([bindings/2, event/3]).

-include_lib("eunit/include/eunit.hrl").

-define(ACCOUNT, <<"6f3b2a1c9d8e7f6a5b4c3d2e1f0a9b8c">>).
-define(OTHER, <<"0a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d">>).
-define(TABLE, 'bh_events_tests').

unsubscribe_test_() ->
    {'foreach'
    ,fun setup/0
    ,fun cleanup/1
    ,[{"another socket's subscription stays", fun others_subscription/0}
     ,{"one the socket does not have is no error", fun not_subscribed/0}
     ,{"the same binding for another account stays", fun other_account/0}
     ,{"a listener stays while another subscription of the socket needs it", fun shared_listener/0}
     ,{"subscribing twice is one subscription", fun subscribed_twice/0}
     ,{"what a binding stands for may have changed since", fun changed_binding/0}
     ,{"a binding that is the same for all accounts is one subscription", fun same_for_all_accounts/0}
     ,{"the account may be given as its database", fun account_db/0}
     ,{"a module's own event handler is removed", fun own_handler/0}
     ,{"closing gives everything back", fun closing/0}
     ,{"and the listeners also when unbinding fails", fun closing_without_bindings/0}
     ,{"once, when it was unsubscribing that failed", fun failed_unsubscribe/0}
     ]
    }.

authorize_test_() ->
    {'foreach'
    ,fun setup_checks/0
    ,fun cleanup/1
    ,[{"all checks let it through", ?_assertEqual([], refused(?ACCOUNT, <<"conference.event.add-member.1.*">>))}
     ,{"the first check refuses"
      ,?_assertEqual([<<"unauthorized account id">>], refused(?OTHER, <<"conference.event.add-member.1.*">>))
      }
     ,{"the second check refuses"
      ,?_assertEqual([<<"unauthorized wildcard for conference id">>]
                    ,refused(?ACCOUNT, <<"conference.event.add-member.*.*">>)
                    )
      }
     ,{"the account cannot be checked", fun failed_account_check/0}
     ,{"a superduper admin cannot be told", fun failed_admin_check/0}
     ]
    }.

failed_account_check() ->
    meck:expect('kzd_accounts', 'is_in_account_hierarchy', fun(_, _, _) -> exit('noproc') end),
    ?assertEqual([<<"unable to authorize subscription">>], refused(?OTHER, <<"call.*.*">>)).

failed_admin_check() ->
    meck:expect('kzd_accounts', 'is_superduper_admin', fun(_) -> error('badarg') end),
    ?assertEqual([<<"unable to authorize subscription">>], refused(?ACCOUNT, <<"conference.command.1">>)).

others_subscription() ->
    _Socket = subscribe(socket(<<"1">>), ?OTHER, <<"test.a">>),
    _ = unsubscribe(socket(<<"2">>), ?OTHER, <<"test.a">>),
    ?assertEqual(1, count(?OTHER, <<"a">>)),
    ?assertEqual([<<"1">>], receivers(?OTHER, <<"a">>)).

not_subscribed() ->
    Socket = unsubscribe(socket(<<"1">>), ?ACCOUNT, <<"test.a">>),
    ?assert(bh_context:success(Socket)),
    ?assertEqual([], kz_json:get_value(<<"unsubscribed">>, bh_context:resp_data(Socket))),
    ?assertEqual(0, count(?ACCOUNT, <<"a">>)).

other_account() ->
    Socket1 = subscribe(socket(<<"1">>), ?ACCOUNT, <<"test.a">>),
    Socket2 = subscribe(Socket1, ?OTHER, <<"test.a">>),
    Socket3 = unsubscribe(Socket2, ?ACCOUNT, <<"test.a">>),
    ?assertEqual([<<"test.a">>], bh_context:client_bindings(Socket3)),
    ?assertEqual({0, 1}, {count(?ACCOUNT, <<"a">>), count(?OTHER, <<"a">>)}),
    ?assertEqual({[], [<<"1">>]}, {receivers(?ACCOUNT, <<"a">>), receivers(?OTHER, <<"a">>)}).

shared_listener() ->
    Socket1 = subscribe(socket(<<"1">>), ?ACCOUNT, <<"test.*">>),
    Socket2 = subscribe(Socket1, ?ACCOUNT, <<"test.a">>),
    Socket3 = unsubscribe(Socket2, ?ACCOUNT, <<"test.a">>),
    ?assertEqual({1, 1}, {count(?ACCOUNT, <<"a">>), count(?ACCOUNT, <<"b">>)}),
    _ = unsubscribe(Socket3, ?ACCOUNT, <<"test.*">>),
    ?assertEqual({0, 0}, {count(?ACCOUNT, <<"a">>), count(?ACCOUNT, <<"b">>)}).

subscribed_twice() ->
    Socket1 = subscribe(socket(<<"1">>), ?ACCOUNT, <<"test.a">>),
    Socket2 = subscribe(Socket1, ?ACCOUNT, <<"test.a">>),
    ?assertEqual([<<"test.a">>], bh_context:client_bindings(Socket2)),
    ?assertEqual(1, count(?ACCOUNT, <<"a">>)),
    Socket3 = unsubscribe(Socket2, ?ACCOUNT, <<"test.a">>),
    ?assertEqual([], bh_context:client_bindings(Socket3)),
    ?assertEqual(0, count(?ACCOUNT, <<"a">>)).

%% As with the monthly databases, which are others after a month.
changed_binding() ->
    Socket1 = subscribe(socket(<<"1">>), ?ACCOUNT, <<"test.a">>),
    set('month', <<"2">>),
    Socket2 = unsubscribe(Socket1, ?ACCOUNT, <<"test.a">>),
    ?assertEqual([], bh_context:client_bindings(Socket2)),
    ?assertEqual({0, 0}, {count(?ACCOUNT, <<"a">>, <<"1">>), count(?ACCOUNT, <<"a">>, <<"2">>)}),
    ?assertEqual([], receivers(?ACCOUNT, <<"a">>, <<"1">>)).

same_for_all_accounts() ->
    Socket1 = subscribe(socket(<<"1">>), ?ACCOUNT, <<"test.all">>),
    Socket2 = subscribe(Socket1, ?OTHER, <<"test.all">>),
    ?assertEqual([<<"test.all">>], bh_context:client_bindings(Socket2)),
    Socket3 = unsubscribe(Socket2, ?OTHER, <<"test.all">>),
    ?assertEqual([<<"test.all">>], kz_json:get_value(<<"unsubscribed">>, bh_context:resp_data(Socket3))),
    ?assertEqual([], bh_context:client_bindings(Socket3)),
    ?assertEqual({0, []}, {count(?OTHER, <<"all">>), receivers(?OTHER, <<"all">>)}).

account_db() -> lists:foreach(fun account_as/1, ['raw', 'encoded', 'unencoded']).

account_as(Format) ->
    AccountId = kzs_util:format_account_id(?OTHER, Format),
    Socket1 = subscribe(socket(<<"1">>), AccountId, <<"test.a">>),
    ?assertEqual([<<"1">>], receivers(?OTHER, <<"a">>)),
    Socket2 = unsubscribe(Socket1, ?OTHER, <<"test.a">>),
    ?assertEqual([], bh_context:client_bindings(Socket2)).

own_handler() ->
    set('module', ?MODULE),
    Socket = subscribe(socket(<<"1">>), ?ACCOUNT, <<"test.a">>),
    ?assertEqual([<<"1">>], receivers(?ACCOUNT, <<"a">>)),
    _ = unsubscribe(Socket, ?ACCOUNT, <<"test.a">>),
    ?assertEqual([], receivers(?ACCOUNT, <<"a">>)).

closing() ->
    _Other = subscribe(socket(<<"2">>), ?ACCOUNT, <<"test.a">>),
    Socket = lists:foldl(fun({Module, AccountId, Binding}, Acc) ->
                                 set('module', Module),
                                 subscribe(Acc, AccountId, Binding)
                         end
                        ,socket(<<"1">>)
                        ,[{'bh_events', ?ACCOUNT, <<"test.*">>}
                         ,{'bh_events', ?ACCOUNT, <<"test.a">>}
                         ,{?MODULE, ?OTHER, <<"test.b">>}
                         ]
                        ),
    Closed = bh_events:close(Socket),
    ?assertEqual([], bh_context:client_bindings(Closed)),
    ?assertEqual({1, 0, 0}, {count(?ACCOUNT, <<"a">>), count(?ACCOUNT, <<"b">>), count(?OTHER, <<"b">>)}),
    ?assertEqual({[<<"2">>], [], []}
                ,{receivers(?ACCOUNT, <<"a">>), receivers(?ACCOUNT, <<"b">>), receivers(?OTHER, <<"b">>)}
                ).

closing_without_bindings() ->
    Socket1 = subscribe(socket(<<"1">>), ?ACCOUNT, <<"test.*">>),
    Socket2 = subscribe(Socket1, ?OTHER, <<"test.a">>),
    fail_unbinding(),
    ?assertExit('noproc', bh_events:close(Socket2)),
    ?assertEqual({0, 0, 0}, {count(?ACCOUNT, <<"a">>), count(?ACCOUNT, <<"b">>), count(?OTHER, <<"a">>)}).

%% The websocket ends, and is closed with what it had before the request.
failed_unsubscribe() ->
    _Other = subscribe(socket(<<"2">>), ?ACCOUNT, <<"test.a">>),
    Socket = subscribe(socket(<<"1">>), ?ACCOUNT, <<"test.a">>),
    fail_unbinding(),
    ?assertExit('noproc', unsubscribe(Socket, ?ACCOUNT, <<"test.a">>)),
    ?assertExit('noproc', bh_events:close(Socket)),
    ?assertEqual(1, count(?ACCOUNT, <<"a">>)).

%% As while `kazoo_bindings' is down.
fail_unbinding() ->
    meck:expect('blackhole_bindings', 'unbind', fun(_, _, _, _) -> exit('noproc') end).

%%%=============================================================================
%%% The module that answers for `test.{WHAT}'
%%%=============================================================================

bindings(_Context, #{account_id := AccountId, keys := [What]}=Map) ->
    Month = setting('month'),
    Whats = case What of
                <<"*">> -> [<<"a">>, <<"b">>];
                _ -> [What]
            end,
    Map#{requested => <<"test.", What/binary>>
        ,subscribed => [key(AccountId, W, Month) || W <- Whats]
        ,listeners => [listener(AccountId, W, Month) || W <- Whats]
        ,module => setting('module')
        }.

event(_Binding, _RK, _EventJObj) -> 'ok'.

%% `all' does not say which account it is for, as with `conference.command.{ID}'.
key(_AccountId, <<"all">>, Month) -> <<"test.all.", Month/binary>>;
key(AccountId, What, Month) -> kz_binary:join([<<"test">>, AccountId, What, Month], <<".">>).

listener(AccountId, What, Month) -> {'amqp', 'test', [{'key', key(AccountId, What, Month)}]}.

%%%=============================================================================
%%% Helpers
%%%=============================================================================

setup() ->
    {'ok', Sup} = kazoo_bindings_sup:start_link(),
    wait_for_table(50),
    'ok' = blackhole_bindings:bind(<<"blackhole.events.bindings.test">>, ?MODULE, 'bindings'),
    ?TABLE = ets:new(?TABLE, ['named_table', 'public']),
    set('month', <<"1">>),
    set('module', 'bh_events'),
    meck:new('blackhole_bindings', ['passthrough']),
    meck:new('blackhole_listener', ['passthrough']),
    meck:expect('blackhole_listener', 'add_bindings', fun(Listeners) -> add_counts(Listeners, 1) end),
    meck:expect('blackhole_listener', 'remove_bindings', fun(Listeners) -> add_counts(Listeners, -1) end),
    Sup.

%% With the checks that Blackhole has, and nobody a superduper admin.
setup_checks() ->
    Sup = setup(),
    meck:new('kapps_config', ['passthrough']),
    meck:expect('kapps_config', 'set_default', fun(_, _, _) -> {'ok', kz_json:new()} end),
    meck:new('kzd_accounts', ['passthrough']),
    meck:expect('kzd_accounts', 'is_superduper_admin', fun(_) -> 'false' end),
    meck:expect('kzd_accounts', 'is_in_account_hierarchy', fun(Auth, Account, 'true') -> Auth =:= Account end),
    bh_authz_subscribe:init(),
    bh_conference:init(),
    Sup.

cleanup(Sup) ->
    meck:unload(),
    ets:delete(?TABLE),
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

%% What `bindings/2' answers with. The tests run in another process than `setup/0'.
set(Key, Value) -> ets:insert(?TABLE, {Key, Value}).

setting(Key) -> ets:lookup_element(?TABLE, Key, 2).

add_counts(Listeners, N) ->
    lists:foreach(fun(Listener) -> ets:update_counter(?TABLE, Listener, N, {Listener, 0}) end, Listeners).

%% How many subscriptions count for the listener.
count(AccountId, What) -> count(AccountId, What, <<"1">>).

count(AccountId, What, Month) ->
    case ets:lookup(?TABLE, listener(AccountId, What, Month)) of
        [] -> 0;
        [{_, Count}] -> Count
    end.

%% The sockets an event would go to.
receivers(AccountId, What) -> receivers(AccountId, What, <<"1">>).

receivers(AccountId, What, Month) ->
    Key = <<"blackhole.event.", (key(AccountId, What, Month))/binary>>,
    Parent = self(),
    Filter = fun(Binding, _Module, 'event', #{session_id := SessionId}) when Binding =:= Key ->
                     Parent ! {'receiver', SessionId},
                     'true';
                (_, _, _, _) -> 'true'
             end,
    blackhole_bindings:filter(Filter),
    _ = sys:get_state('kazoo_bindings'),
    lists:usort(flush_receivers()).

flush_receivers() ->
    receive {'receiver', SessionId} -> [SessionId | flush_receivers()]
    after 0 -> []
    end.

socket(SessionId) ->
    bh_context:setters(bh_context:new(self(), SessionId)
                      ,[{fun bh_context:set_auth_account_id/2, ?ACCOUNT}]
                      ).

subscribe(Socket, AccountId, Binding) ->
    bh_events:subscribe(Socket, payload(AccountId, Binding)).

%% The errors a socket of `?ACCOUNT' gets for asking.
refused(AccountId, Binding) ->
    bh_context:errors(bh_events:authorize(socket(<<"1">>), payload(AccountId, Binding))).

unsubscribe(Socket, AccountId, Binding) ->
    bh_events:unsubscribe(Socket, payload(AccountId, Binding)).

payload(AccountId, Binding) ->
    kz_json:from_list_recursive([{<<"data">>, [{<<"account_id">>, AccountId}
                                              ,{<<"binding">>, Binding}
                                              ]}
                                ]).
