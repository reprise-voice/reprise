%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc What the token restrictions let a socket ask for.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(blackhole_token_rules_tests).

-include_lib("eunit/include/eunit.hrl").

-define(ACCOUNT, <<"6f3b2a1c9d8e7f6a5b4c3d2e1f0a9b8c">>).
-define(CHILD, <<"0a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d">>).

rules() ->
    [kz_json:from_list_recursive(
       [{<<"allowed_accounts">>, [<<"{AUTH_ACCOUNT_ID}">>]}
       ,{<<"rules">>, [{<<"callcenter/call/*">>, []}
                      ,{<<"callcenter/#">>, [<<"GET">>]}
                      ,{<<"object/*">>, [<<"_">>]}
                      ,{<<"fax/#">>, [<<"PUT">>]}
                      ]}
       ])
    ].

allowed(Action, AccountId, Bindings) ->
    blackhole_token_rules:is_allowed(rules(), ?ACCOUNT, Action, AccountId, Bindings).

is_allowed_test_() ->
    [?_assert(allowed(<<"subscribe">>, ?ACCOUNT, [<<"callcenter.queue.*">>]))
    ,?_assert(allowed(<<"subscribe">>, ?ACCOUNT, [<<"callcenter.agent.*">>, <<"object.doc_edited">>]))
     %% the first rule that matches counts
    ,?_assertNot(allowed(<<"subscribe">>, ?ACCOUNT, [<<"callcenter.call.*">>]))
     %% every binding has to be allowed
    ,?_assertNot(allowed(<<"subscribe">>, ?ACCOUNT, [<<"callcenter.queue.*">>, <<"call.*.*">>]))
    ,?_assertNot(allowed(<<"subscribe">>, ?ACCOUNT, [<<"fax.status.*">>]))
    ,?_assertNot(allowed(<<"subscribe">>, ?ACCOUNT, [<<"#">>]))
    ,?_assertNot(allowed(<<"subscribe">>, ?ACCOUNT, [<<"*.queue.*">>]))
    ,?_assertNot(allowed(<<"subscribe">>, ?ACCOUNT, [1]))
    ,?_assertNot(allowed(<<"subscribe">>, ?CHILD, [<<"callcenter.queue.*">>]))
    ,?_assertNot(allowed(<<"subscribe">>, <<"*">>, [<<"callcenter.queue.*">>]))
    ,?_assert(allowed(<<"unsubscribe">>, ?ACCOUNT, [<<"call.*.*">>]))
    ,?_assert(allowed(<<"ping">>, ?ACCOUNT, []))
    ,?_assertNot(allowed(<<"api">>, ?ACCOUNT, []))
    ,?_assertNot(allowed(<<"dialog.push">>, ?ACCOUNT, []))
    ].

descendants_test() ->
    Rules = [kz_json:from_list_recursive(
               [{<<"allowed_accounts">>, [<<"{DESCENDANT_ACCOUNT_ID}">>]}
               ,{<<"rules">>, [{<<"callcenter/#">>, [<<"GET">>]}]}
               ])],
    Ask = fun(AccountId) ->
                  blackhole_token_rules:is_allowed(Rules, ?ACCOUNT, <<"subscribe">>, AccountId, [<<"callcenter.queue.*">>])
          end,
    ?assert(Ask(?CHILD)),
    ?assertNot(Ask(?ACCOUNT)).

%%% Which rules a token has. `limited' has a `blackhole' entry, `open' has
%%% rules for Crossbar only and `plain' has none.

allow_test_() ->
    {'setup'
    ,fun setup/0
    ,fun(_) -> meck:unload() end
    ,fun(_) ->
             [?_assertEqual({'true', 'false'}, asks(<<"limited">>, ?ACCOUNT))
             ,?_assertEqual({'true', 'true'}, asks(<<"open">>, ?ACCOUNT))
             ,?_assertEqual({'true', 'true'}, asks(<<"plain">>, ?ACCOUNT))
             ,{"the account's own rules replace the system's"
              ,?_assertEqual({'false', 'false'}, asks(<<"limited">>, ?CHILD))
              }
             ,{"a superduper admin's token has no rules, as in Crossbar"
              ,?_assertEqual({'true', 'true'}, asks(<<"limited">>, <<"master">>))
              }
             ,{"a socket nobody signed in to is for the other checks to refuse"
              ,?_assert(bh_context:success(blackhole_token_rules:allow(bh_context:new(), <<"ping">>, kz_json:new())))
              }
             ]
     end
    }.

asks(Method, AccountId) ->
    Claims = kz_json:from_list([{<<"account_id">>, AccountId}, {<<"method">>, Method}]),
    Context = bh_context:setters(bh_context:new()
                                ,[{fun bh_context:set_auth_account_id/2, AccountId}
                                 ,{fun bh_context:set_auth_doc/2, Claims}
                                 ]),
    Ask = fun(Binding) ->
                  Payload = kz_json:from_list_recursive([{<<"data">>, [{<<"binding">>, Binding}]}]),
                  bh_context:success(blackhole_token_rules:allow(Context, <<"subscribe">>, Payload))
          end,
    {Ask(<<"callcenter.queue.*">>), Ask(<<"call.*.*">>)}.

setup() ->
    meck:new(['kapps_config', 'kz_datamgr', 'kzd_accounts'], ['non_strict', 'no_link']),
    meck:expect('kzd_accounts', 'is_superduper_admin', fun(Id) -> Id =:= <<"master">> end),
    meck:expect('kapps_config', 'get_ne_binary', fun(_, <<"default_priv_level">>, Default) -> Default end),
    meck:expect('kapps_config', 'get_json'
               ,fun(<<"crossbar.token_restrictions">>, <<"limited">>) ->
                        kz_json:from_list([{<<"_">>, kz_json:from_list([{<<"blackhole">>, rules()}])}]);
                   (<<"crossbar.token_restrictions">>, <<"open">>) ->
                        kz_json:from_list_recursive([{<<"_">>, [{<<"_">>, [[{<<"rules">>, [{<<"#">>, []}]}]]}]}]);
                   (_, _) -> 'undefined'
                end),
    meck:expect('kapps_config', 'get_json', fun(_, <<"_">>, Default) -> Default end),
    ChildDb = kzs_util:format_account_db(?CHILD),
    meck:expect('kz_datamgr', 'open_cache_doc'
               ,fun(Db, <<"token_restrictions">>) when Db =:= ChildDb ->
                        {'ok', kz_json:from_list_recursive(
                                 [{<<"restrictions">>
                                  ,[{<<"limited">>, [{<<"_">>, [{<<"blackhole">>, [[{<<"rules">>, [{<<"#">>, []}]}]]}]}]}]
                                  }])};
                   (_, _) -> {'error', 'not_found'}
                end).
