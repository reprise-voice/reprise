%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%% @end
%%%-----------------------------------------------------------------------------
%% What a wallboard screen's websocket may ask for, and which events it is
%% sent.
-module(bh_wallboard_screens_tests).

-include_lib("eunit/include/eunit.hrl").

-define(ACCOUNT, <<"4b1f0c2d7e8a9b0c1d2e3f4051627384">>).
-define(OTHER_ACCOUNT, <<"0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e">>).

with_platform(Tests) ->
    {'setup', fun platform_fakes:start/0, fun platform_fakes:stop/1, Tests}.

screen() ->
    bh_wallboard_screens:to_scope(<<"key">>, {'scope', ?ACCOUNT, [<<"support">>], [<<"jane">>]}).

data(Props) -> {[{<<"data">>, {Props}}]}.

to_scope_test() ->
    ?assertMatch(#{'module' := 'bh_wallboard_screens', 'account_id' := ?ACCOUNT, 'key' := <<"key">>}, screen()).

init_test_() ->
    with_platform(
      fun() ->
              platform_fakes:clear(),
              _ = bh_wallboard_screens:init(),
              ?assertEqual([{'bind', [<<"blackhole.scope.wallboard">>, 'bh_wallboard_screens', 'scope']}]
                          ,platform_fakes:calls('blackhole_bindings')
                          )
      end).

allow_test_() ->
    Allow = fun(Action, Props) -> bh_wallboard_screens:allow(screen(), Action, data(Props)) end,
    One = {<<"binding">>, <<"callcenter.*.*">>},
    with_platform(
      [{"the call center's events, of its own account"
       ,fun() ->
                [begin
                     ?assert(Allow(Action, [One])),
                     ?assert(Allow(Action, [One, {<<"account_id">>, ?ACCOUNT}])),
                     ?assert(Allow(Action, [{<<"bindings">>, [<<"callcenter.queue.*">>, <<"callcenter.agent.*">>]}]))
                 end
                 || Action <- [<<"subscribe">>, <<"unsubscribe">>]
                ]
        end
       }
      ,{"not another account's, a descendant's or everybody's"
       ,fun() ->
                [?assertNot(Allow(<<"subscribe">>, [One, {<<"account_id">>, AccountId}]))
                 || AccountId <- [?OTHER_ACCOUNT, <<"*">>, <<>>, 'null']
                ]
        end
       }
      ,{"not another application's, alone or beside its own"
       ,fun() ->
                [?assertNot(Allow(<<"subscribe">>, Props))
                 || Props <- [[]
                             ,[{<<"binding">>, <<"call.CHANNEL_CREATE.*">>}]
                             ,[{<<"binding">>, <<"callcenter">>}]
                             ,[{<<"binding">>, <<"*.*.*">>}]
                             ,[{<<"bindings">>, []}]
                             ,[{<<"bindings">>, <<"callcenter.*.*">>}, {<<"binding">>, <<"object.*.user">>}]
                             ,[One, {<<"bindings">>, [<<"call.*.*">>]}]
                             ,[{<<"bindings">>, [<<"callcenter.*.*">>, <<"object.doc_edited.user">>]}]
                             ]
                ]
        end
       }
      ,{"a ping, and no other action"
       ,fun() ->
                ?assert(Allow(<<"ping">>, [])),
                [?assertNot(Allow(Action, [One]))
                 || Action <- [<<"api">>, <<"relay.publish">>, <<"dialog.push">>, <<"live">>, <<"command">>, <<>>]
                ]
        end
       }
      ]).

wants_test_() ->
    Wants = fun(Props) -> bh_wallboard_screens:wants(screen(), data(Props)) end,
    Account = {<<"account_id">>, ?ACCOUNT},
    Queue = fun(Id) -> {<<"queue_id">>, Id} end,
    Agent = fun(Id) -> {<<"agent_id">>, Id} end,
    with_platform(
      [{"an event about one of its queues, whoever the agent is"
       ,fun() ->
                ?assert(Wants([Account, Queue(<<"support">>)])),
                ?assert(Wants([Account, Queue(<<"support">>), Agent(<<"john">>)]))
        end
       }
      ,{"not one about another queue, though the agent is on one of its own"
       ,?_assertNot(Wants([Account, Queue(<<"sales">>), Agent(<<"jane">>)]))
       }
      ,{"an event about an agent of its queues and no queue"
       ,fun() ->
                ?assert(Wants([Account, Agent(<<"jane">>)])),
                ?assertNot(Wants([Account, Agent(<<"john">>)]))
        end
       }
      ,{"nothing about neither, nor of another account"
       ,fun() ->
                ?assertNot(Wants([Account])),
                ?assertNot(Wants([])),
                ?assertNot(Wants([Queue(<<"support">>)])),
                ?assertNot(Wants([{<<"account_id">>, ?OTHER_ACCOUNT}, Queue(<<"support">>)]))
        end
       }
      ]).
