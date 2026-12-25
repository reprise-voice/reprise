%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc A socket opened with an application's own key: what it may ask for,
%%% which events it gets, and what happens when the key is withdrawn.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(blackhole_scope_tests).

-behaviour(blackhole_scope).

-export([scope/1, allow/3, wants/2, refresh/1]).

-include_lib("eunit/include/eunit.hrl").

-define(ACCOUNT_ID, <<"6f3b2a1c9d8e7f6a5b4c3d2e1f0a9b8c">>).

%%% The callbacks of an application that hands out keys.

scope(<<"good">>) -> {'scope', a_scope(<<"mine">>)};
scope(<<"with:colon">>) -> {'scope', a_scope(<<"colon">>)};
scope(<<"broken">>) -> {'scope', #{'module' => ?MODULE}};
scope(_) -> {'error', 'not_found'}.

allow(#{'wanted' := <<"crash">>}, _Action, _Payload) -> error('crash');
allow(_Scope, <<"subscribe">>, Payload) ->
    kz_json:get_value([<<"data">>, <<"binding">>], Payload) =:= <<"mine.*">>;
allow(_Scope, _Action, _Payload) -> 'false'.

wants(#{'wanted' := <<"crash">>}, _Event) -> error('crash');
wants(#{'wanted' := Wanted}, Event) ->
    kz_json:get_value([<<"data">>, <<"owner">>], Event) =:= Wanted.

refresh(#{'wanted' := <<"gone">>}) -> 'gone';
refresh(#{'wanted' := <<"crash">>}) -> error('crash');
refresh(#{'wanted' := <<"killed">>}) -> exit(self(), 'kill'), timer:sleep('infinity');
refresh(#{'wanted' := <<"slow">>}=Scope) ->
    receive 'go_on' -> {'ok', Scope#{'wanted' => <<"changed">>}} end;
refresh(Scope) -> {'ok', Scope#{'wanted' => <<"changed">>}}.

a_scope(Wanted) ->
    #{'module' => ?MODULE, 'account_id' => ?ACCOUNT_ID, 'wanted' => Wanted}.

scoped(Wanted) ->
    bh_context:set_scope(bh_context:new(), a_scope(Wanted)).

subscribe(Binding) ->
    kz_json:from_list_recursive([{<<"data">>, [{<<"binding">>, Binding}]}]).

event(Owner) ->
    kz_json:from_list_recursive([{<<"action">>, <<"event">>}
                                ,{<<"data">>, [{<<"owner">>, Owner}]}
                                ]).

%%% Which tokens are keys.

is_scoped_token_test_() ->
    [?_assert(blackhole_scope:is_scoped_token(<<"kind:key">>))
    ,?_assert(blackhole_scope:is_scoped_token(<<"kind:key:more">>))
    ,?_assertNot(blackhole_scope:is_scoped_token(<<"eyJhbGciOiJSUzI1NiJ9.eyJpc3MiOiJrYXpvbyJ9.c2ln">>))
    ,?_assertNot(blackhole_scope:is_scoped_token(<<"kind:">>))
    ,?_assertNot(blackhole_scope:is_scoped_token(<<":key">>))
    ,?_assertNot(blackhole_scope:is_scoped_token(<<>>))
    ,?_assertNot(blackhole_scope:is_scoped_token('undefined'))
    ].

%%% Signing in with one.

authenticate_test_() ->
    {'setup'
    ,fun() ->
             Table = kazoo_bindings:table_id(),
             Table = ets:new(Table, kazoo_bindings:table_options()),
             {'ok', Pid} = kazoo_bindings:start_link(),
             'true' = ets:give_away(Table, Pid, kazoo_bindings:gift_data()),
             _ = blackhole_bindings:bind(<<"blackhole.scope.test">>, ?MODULE, 'scope'),
             Pid
     end
    ,fun(Pid) ->
             'true' = unlink(Pid),
             gen_server:stop(Pid)
     end
    ,[{"a good key signs in to its account, with its scope"
      ,fun() ->
               Context = authenticate(<<"test:good">>),
               ?assert(bh_context:success(Context)),
               ?assert(bh_context:is_authenticated(Context)),
               ?assertEqual(?ACCOUNT_ID, bh_context:auth_account_id(Context)),
               ?assertEqual(a_scope(<<"mine">>), bh_context:scope(Context))
       end
      }
     ,{"everything after the first colon is the key"
      ,fun() ->
               ?assertEqual(a_scope(<<"colon">>)
                           ,bh_context:scope(authenticate(<<"test:with:colon">>))
                           )
       end
      }
     ,{"an unknown key, an unknown kind and a scope of no account do not"
      ,fun() ->
               [begin
                    Context = authenticate(Token),
                    ?assertNot(bh_context:success(Context)),
                    ?assertNot(bh_context:is_authenticated(Context)),
                    ?assertEqual('undefined', bh_context:scope(Context))
                end
                || Token <- [<<"test:bad">>, <<"other:good">>, <<"test:broken">>]
               ]
       end
      }
     ]
    }.

authenticate(Token) ->
    Payload = kz_json:from_list([{<<"auth_token">>, Token}]),
    bh_token_auth:authenticate(bh_context:from_json(Payload), Payload).

%%% What it may ask for.

allow_test_() ->
    Allowed = fun(Context, Action, Payload) ->
                      bh_context:success(blackhole_scope:allow(Context, Action, Payload))
              end,
    [{"a socket with a Kazoo token is not limited"
     ,?_assert(Allowed(bh_context:new(), <<"api">>, kz_json:new()))
     }
    ,{"what the module allows"
     ,?_assert(Allowed(scoped(<<"mine">>), <<"subscribe">>, subscribe(<<"mine.*">>)))
     }
    ,{"another binding"
     ,?_assertNot(Allowed(scoped(<<"mine">>), <<"subscribe">>, subscribe(<<"call.*.*">>)))
     }
    ,{"another action"
     ,?_assertNot(Allowed(scoped(<<"mine">>), <<"api">>, subscribe(<<"mine.*">>)))
     }
    ,{"a crash refuses"
     ,?_assertNot(Allowed(scoped(<<"crash">>), <<"subscribe">>, subscribe(<<"mine.*">>)))
     }
    ].

%%% What is written to the socket.

send(Context, Data) ->
    blackhole_socket_handler:websocket_info({'send_data', Data}, Context).

send_data_test_() ->
    Reply = kz_json:from_list([{<<"action">>, <<"reply">>}]),
    Mine = event(<<"mine">>),
    Theirs = event(<<"theirs">>),
    [?_assertMatch({'reply', {'text', _}, _}, send(bh_context:new(), Theirs))
    ,?_assertMatch({'reply', {'text', _}, _}, send(scoped(<<"mine">>), Mine))
    ,?_assertMatch({'ok', _}, send(scoped(<<"mine">>), Theirs))
    ,?_assertMatch({'reply', {'text', _}, _}, send(scoped(<<"mine">>), Reply))
    ,?_assertMatch({'ok', _}, send(scoped(<<"crash">>), Mine))
    ].

%%% Withdrawn and changed keys.

refresh_test_() ->
    Refresh = fun(Wanted) ->
                      Context = scoped(Wanted),
                      {'ok', Context} = blackhole_socket_handler:websocket_info('refresh_scope', Context),
                      blackhole_socket_handler:websocket_info(answer(), Context)
              end,
    [{"the scope is replaced by the one there is now"
     ,fun() ->
              {'ok', Context} = Refresh(<<"mine">>),
              ?assertEqual(a_scope(<<"changed">>), bh_context:scope(Context))
      end
     }
    ,{"a crash leaves it"
     ,fun() ->
              {'ok', Context} = Refresh(<<"crash">>),
              ?assertEqual(a_scope(<<"crash">>), bh_context:scope(Context))
      end
     }
    ,{"so does one that is killed"
     ,fun() ->
              {'ok', Context} = Refresh(<<"killed">>),
              ?assertEqual(a_scope(<<"killed">>), bh_context:scope(Context))
      end
     }
    ,{"a slow one does not hold the socket up"
     ,fun() ->
              Context = scoped(<<"slow">>),
              {'monitors', Before} = process_info(self(), 'monitors'),
              {'ok', Context} = blackhole_socket_handler:websocket_info('refresh_scope', Context),
              {'monitors', After} = process_info(self(), 'monitors'),
              ?assertMatch({'reply', {'text', _}, _}, send(Context, event(<<"slow">>))),
              [{'process', Pid}] = After -- Before,
              Pid ! 'go_on',
              {'ok', NewContext} = blackhole_socket_handler:websocket_info(answer(), Context),
              ?assertEqual(a_scope(<<"changed">>), bh_context:scope(NewContext))
      end
     }
    ,{"a withdrawn key closes the socket"
     ,?_assertMatch({'reply', {'close', 1008, _}, _}, Refresh(<<"gone">>))
     }
    ].

answer() ->
    receive Answer when element(1, Answer) =:= 'scope_refreshed' -> Answer
    after 5000 -> error('no_answer')
    end.
