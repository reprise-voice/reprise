%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2027, Vonix LLC
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(cb_quickcall_tests).

-include_lib("eunit/include/eunit.hrl").
-include("crossbar.hrl").

-define(ACCOUNT_ID, <<"account0000000000000000000000001">>).
-define(ENDPOINT_ID, <<"endpoint000000000000000000000001">>).
-define(NUMBER, <<"+14155550100">>).

%% A quickcall rings a phone and then calls any number on the account's bill.
%% None of the modules in its path may let a request in by itself: the token
%% decides, as it does everywhere else in the account.
no_auth_bindings_test_() ->
    {'setup'
    ,fun() ->
             _ = meck:new('crossbar_bindings', ['passthrough']),
             meck:expect('crossbar_bindings', 'bind', fun(_, _, _) -> 'ok' end)
     end
    ,fun(_) -> meck:unload() end
    ,fun(_) ->
             [{atom_to_list(Module) ++ " does not authenticate or authorize"
              ,?_assertEqual([], auth_bindings(Module))
              }
              || Module <- ['cb_users', 'cb_devices', 'cb_quickcall']
             ]
     end
    }.

auth_bindings(Module) ->
    meck:reset('crossbar_bindings'),
    _ = Module:init(),
    Bound = [Binding
             || {_, {'crossbar_bindings', 'bind', [Binding | _]}, _} <- meck:history('crossbar_bindings')
            ],
    ?assertNotEqual([], Bound),
    [Binding
     || Binding <- Bound,
        binary:match(Binding, [<<"authenticate">>, <<"authorize">>]) =/= 'nomatch'
    ].

%% The check of the module itself, for a request that got past the others
%% without a token, as all do when cb_noauthn is loaded.
without_a_token_test_() ->
    {'setup'
    ,fun setup/0
    ,fun(_) -> meck:unload() end
    ,fun(_) ->
             [[{Title ++ " is refused without a token"
               ,?_assertEqual({'refused', 401}, request(Type, Verb, 'undefined', 'default'))
               }
              ,{Title ++ " is refused without a token when its document would allow it"
               ,?_assertEqual({'refused', 401}, request(Type, Verb, 'undefined', 'default', [{<<"allow_anonymous_quickcalls">>, 'true'}]))
               }
              ,{Title ++ " is let through with a token"
               ,?_assertEqual('allowed', request(Type, Verb, kz_json:new(), 'default'))
               }
              ,{Title ++ " is let through without a token when the system allows it"
               ,?_assertEqual('allowed', request(Type, Verb, 'undefined', 'true'))
               }
              ]
              || Type <- [<<"users">>, <<"devices">>],
                 Verb <- [?HTTP_GET, ?HTTP_POST],
                 Title <- [binary_to_list(<<Verb/binary, " ", Type/binary>>)]
             ]
     end
    }.

%% A GET makes the call while it is validated. Without endpoints that ends in
%% an `unspecified_fault', which shows that it got that far.
request(Type, Verb, AuthDoc, Setting) ->
    request(Type, Verb, AuthDoc, Setting, []).

request(Type, Verb, AuthDoc, Setting, DocProps) ->
    meck:expect('crossbar_doc', 'load'
               ,fun(Id, Context, _) ->
                        Doc = kz_json:from_list([{<<"_id">>, Id} | DocProps]),
                        cb_context:setters(Context
                                          ,[{fun cb_context:set_doc/2, Doc}
                                           ,{fun cb_context:set_resp_status/2, 'success'}
                                           ])
                end
               ),
    meck:expect('kapps_config', 'get_is_true'
               ,fun(?CONFIG_CAT, <<"default_allow_anonymous_quickcalls">>, Default) ->
                        case Setting of
                            'default' -> Default;
                            Value -> Value
                        end
                end
               ),
    meck:reset('kz_endpoint'),
    meck:reset('kz_attributes'),
    Nouns = [{<<"quickcall">>, [?NUMBER]}
            ,{Type, [?ENDPOINT_ID]}
            ,{<<"accounts">>, [?ACCOUNT_ID]}
            ],
    Setters = [{fun cb_context:set_req_nouns/2, Nouns}
              ,{fun cb_context:set_req_verb/2, Verb}
              ,{fun cb_context:set_account_id/2, ?ACCOUNT_ID}
               | [{fun cb_context:set_auth_doc/2, AuthDoc} || AuthDoc =/= 'undefined']
              ],
    Context = cb_quickcall:validate(cb_context:setters(cb_context:new(), Setters), ?NUMBER),
    case {cb_context:resp_error_code(Context), originated()} of
        {401, 'false'} -> {'refused', 401};
        {500, 'true'} when Verb =:= ?HTTP_GET -> 'allowed';
        {_, 'false'} when Verb =:= ?HTTP_POST -> 'allowed';
        Other -> Other
    end.

originated() ->
    meck:called('kz_endpoint', 'build', '_')
        orelse meck:called('kz_attributes', 'owned_by', '_').

setup() ->
    _ = meck:new('kapps_config', ['passthrough']),
    _ = meck:new('cb_modules_util', ['passthrough']),
    meck:expect('cb_modules_util', 'token_cost', fun(_, _, _) -> 1 end),
    meck:expect('cb_modules_util', 'consume_tokens', fun(Context, _) -> {'true', Context} end),
    _ = meck:new('crossbar_doc', ['passthrough']),
    _ = meck:new('kzd_accounts', ['passthrough']),
    meck:expect('kzd_accounts', 'fetch_realm', fun(_) -> <<"realm.example.com">> end),
    _ = meck:new('kz_endpoint', ['passthrough']),
    meck:expect('kz_endpoint', 'build', fun(_, _, _) -> {'error', 'not_found'} end),
    _ = meck:new('kz_attributes', ['passthrough']),
    meck:expect('kz_attributes', 'owned_by', fun(_, _, _) -> [] end).
