%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(cb_user_auth_tests).

-include_lib("eunit/include/eunit.hrl").

%% An impersonation token names the one who logged in, however many users
%% they went through to get it.
original_auth_test_() ->
    LoggedIn = [{<<"account_id">>, <<"admin_account">>}
               ,{<<"owner_id">>, <<"admin">>}
               ],
    Impersonating = [{<<"account_id">>, <<"sub_account">>}
                    ,{<<"owner_id">>, <<"sub_admin">>}
                    ,{<<"original_account_id">>, <<"admin_account">>}
                    ,{<<"original_owner_id">>, <<"admin">>}
                    ],
    ByApiKey = [{<<"account_id">>, <<"sub_account">>}
               ,{<<"owner_id">>, <<"sub_admin">>}
               ,{<<"original_account_id">>, <<"admin_account">>}
               ],
    [{"a login stands for itself"
     ,?_assertEqual({<<"admin_account">>, <<"admin">>}, original_auth(LoggedIn))
     }
    ,{"a second impersonation still names the one who logged in"
     ,?_assertEqual({<<"admin_account">>, <<"admin">>}, original_auth(Impersonating))
     }
    ,{"an account that came in with its API key has no user to name, and gets nobody else's"
     ,?_assertEqual({<<"admin_account">>, 'undefined'}, original_auth(ByApiKey))
     }
    ].

original_auth(Claims) ->
    AuthDoc = kz_json:from_list(Claims),
    AccountId = kz_json:get_ne_binary_value(<<"account_id">>, AuthDoc),
    cb_user_auth:original_auth(cb_context:set_auth_doc(cb_context:set_auth_account_id(cb_context:new(), AccountId), AuthDoc)).

-define(ACCOUNT_ID, <<"c959c8f96db9891f99e6f655d1aeb503">>).
-define(USER_ID, <<"0f3b1e3c0a5d4d0f8d1c2b3a49586776">>).

%% A password reset ends in a cb_user_auth token, so a user another application
%% signs in gets none.
reset_test_() ->
    Elsewhere = [{<<"ui_metadata">>, kz_json:from_list([{<<"origin">>, <<"example">>}])}],
    OtherOrigin = [{<<"ui_metadata">>, kz_json:from_list([{<<"origin">>, <<"voip">>}])}],
    mocked([{"a user gets a reset", ?_assertEqual({'found', 'found'}, reset([], [<<"cb_example_auth">>]))}
           ,{"one another application signs in does not", ?_assertEqual({'not_found', 'not_found'}, reset(Elsewhere, [<<"cb_example_auth">>]))}
           ,{"an origin that signs nobody in does not matter", ?_assertEqual({'found', 'found'}, reset(OtherOrigin, [<<"cb_example_auth">>]))}
           ,{"nor does one whose method is not listed", ?_assertEqual({'found', 'found'}, reset(Elsewhere, []))}
           ]).

%% A disabled user cannot sign in, and a reset must not be a way around that.
%% The one used may have been sent before the user was disabled.
reset_disabled_test_() ->
    Enabled = [{<<"enabled">>, 'true'}],
    Disabled = [{<<"enabled">>, 'false'}],
    mocked([{"an enabled user gets a reset", ?_assertEqual({'found', 'found'}, reset(Enabled, []))}
           ,{"a disabled one does not", ?_assertEqual({'not_found', 'not_found'}, reset(Disabled, []))}
           ,{"nor do they learn that the user exists", ?_assertEqual(asked_response([]), asked_response([disabled_user()]))}
           ,{"and a reset they use is answered as one that was never sent"
            ,fun() ->
                     ResetId = reset_id(),
                     NeverSent = used_response(ResetId, {'error', 'not_found'}),
                     ?assertMatch({'error', 400, _}, NeverSent),
                     ?assertEqual(NeverSent, used_response(ResetId, sent()))
             end
            }
           ]).

disabled_user() -> user([{<<"enabled">>, 'false'}]).

%% Anybody can ask for a reset and say where its link leads.
reset_ui_url_test_() ->
    Allowed = [<<"https://ui.example.com">>, <<"https://portal.example.com/admin/">>],
    Leads = fun(UIURLs, URL) ->
                    put('ui_urls', UIURLs),
                    Context = cb_context:setters(cb_context:new()
                                                ,[{fun cb_context:set_req_data/2, kz_json:from_list([{<<"ui_url">>, URL}])}
                                                 ,{fun cb_context:set_resp_status/2, 'success'}
                                                 ]
                                                ),
                    Checked = cb_user_auth:check_ui_url(Context),
                    {cb_context:resp_status(Checked), cb_context:resp_error_code(Checked)}
            end,
    mocked([{"a link may lead to " ++ binary_to_list(URL), ?_assertMatch({'success', _}, Leads(Allowed, URL))}
            || URL <- [<<"https://ui.example.com">>
                      ,<<"https://ui.example.com/">>
                      ,<<"https://ui.example.com/#/login">>
                      ,<<"https://ui.example.com?lang=en">>
                      ,<<"https://portal.example.com/admin">>
                      ,<<"https://portal.example.com/admin/users">>
                      ]
           ]
           ++ [{"but not to " ++ binary_to_list(URL), ?_assertEqual({'error', 400}, Leads(Allowed, URL))}
               || URL <- [<<"https://attacker.net/">>
                         ,<<"https://ui.example.com.attacker.net/">>
                         ,<<"https://ui.example.com@attacker.net/">>
                         ,<<"https://ui.example.com:pw@attacker.net/">>
                         ,<<"https://ui.example.com\\@attacker.net/">>
                         ,<<"https://attacker.net/https://ui.example.com">>
                         ,<<"http://ui.example.com/">>
                         ,<<"https://portal.example.com/">>
                         ]
              ]
           ++ [{"nor anywhere while no UI is set", ?_assertEqual({'error', 400}, Leads([], <<"https://ui.example.com">>))}]
          ).

%% A system that set whitelabel domains has said there where its UIs are. An
%% account may set any domain, so its domain is only for its own users and those
%% of the accounts under it.
reset_whitelabel_test_() ->
    UIURL = <<"https://portal.reseller.com/#/login">>,
    Reseller = <<"5b2f0a6c1d3e4f708192a3b4c5d6e7f8">>,
    Under = account([{<<"pvt_tree">>, [<<"0a1b2c3d4e5f60718293a4b5c6d7e8f9">>, Reseller]}]),
    Sent = fun(URL, DomainOwners, Account) ->
                   put('ui_urls', []),
                   put('domains', [{<<"portal.reseller.com">>, DomainOwners}]),
                   put('account', Account),
                   answer_with([user([])], user([]), sent(), []),
                   Data = kz_json:from_list([{<<"ui_url">>, URL}
                                            ,{<<"username">>, <<"ann">>}
                                            ,{<<"account_id">>, ?ACCOUNT_ID}
                                            ]),
                   Context = cb_context:setters(cb_context:new()
                                               ,[{fun cb_context:set_req_data/2, Data}
                                                ,{fun cb_context:set_doc/2, Data}
                                                ,{fun cb_context:set_resp_status/2, 'success'}
                                                ]
                                               ),
                   Checked = cb_user_auth:check_ui_url(Context),
                   %% without a database no email is sent
                   {cb_context:resp_status(Checked), cb_context:db_name(Checked) =/= 'undefined'}
           end,
    mocked([{"the account's own domain", ?_assertEqual({'success', 'true'}, Sent(UIURL, [?ACCOUNT_ID], account([])))}
           ,{"that of an account above it", ?_assertEqual({'success', 'true'}, Sent(UIURL, [Reseller], Under))}
           ,{"whatever its case", ?_assertEqual({'success', 'true'}, Sent(<<"https://Portal.Reseller.com">>, [Reseller], Under))}
           ,{"also when an unrelated account has it too"
            ,?_assertEqual({'success', 'true'}, Sent(UIURL, [<<"unrelated">>, Reseller], Under))
            }
           ,{"for an unrelated account's no email is sent, and the answer does not say so"
            ,?_assertEqual({'success', 'false'}, Sent(UIURL, [Reseller], account([])))
            }
           ]
           ++ [{"but not " ++ binary_to_list(URL), ?_assertEqual({'error', 'false'}, Sent(URL, [Reseller], Under))}
               || URL <- [<<"http://portal.reseller.com/">>
                         ,<<"https://portal.reseller.com.attacker.net/">>
                         ,<<"https://portal.reseller.com@attacker.net/">>
                         ,<<"https://portal.reseller.com\\@attacker.net/">>
                         ,<<"https://attacker.net/portal.reseller.com">>
                         ,<<"https://">>
                         ]
              ]
          ).

%% Nor must it be a way around the checks a login makes on the account and on
%% where the request comes from.
reset_account_test_() ->
    Refused = {'not_found', 'not_found'},
    Expired = [{<<"pvt_trial_expires">>, 1}],
    Proxies = [{<<"allowed_proxy_ips">>, [<<"10.0.0.1">>]}],
    mocked([{"a user of a disabled account gets no reset"
            ,?_assertEqual(Refused, reset_in(account([{<<"pvt_enabled">>, 'false'}]), [], []))
            }
           ,{"nor does one of an expired account", ?_assertEqual(Refused, reset_in(account(Expired), [], []))}
           ,{"nor does one whose account does not allow the proxy"
            ,?_assertEqual(Refused, reset_in(account(Proxies), [], [<<"10.0.0.2">>]))
            }
           ,{"nor does one who does not allow it", ?_assertEqual(Refused, reset_in(account([]), Proxies, [<<"10.0.0.2">>]))}
           ,{"one who comes through an allowed proxy does"
            ,?_assertEqual({'found', 'found'}, reset_in(account(Proxies), Proxies, [<<"10.0.0.1">>]))
            }
           ]).

%% The link is in an email, and must not keep giving out tokens.
reset_once_test_() ->
    NotFound = fun() -> response(use(reset_id())) end,
    mocked([{"a reset gives a token, and is deleted"
            ,?_assertMatch({'success', {_, <<"1-reset">>}, _}, token([], {'ok', kz_json:new()}))
            }
           ,{"one that another request used first does not"
            ,[fun() ->
                      _ = token([], Deleted),
                      Context = get('answer'),
                      ?assertEqual({'error', 'undefined'}, {cb_context:resp_status(Context), cb_context:auth_token(Context)})
              end
              || Deleted <- [{'ok', kz_json:from_list([{<<"error">>, <<"conflict">>}])}
                            ,{'error', 'conflict'}
                            ,{'error', 'not_found'}
                            ,{'error', 'timeout'}
                            ,'failed'
                            ]
             ]
            }
           ,{"one whose user has a second factor gives none without it, and still works"
            ,fun() ->
                     put('second_factor', 'missing'),
                     {Status, Deleted, _} = token([], {'ok', kz_json:new()}),
                     erase('second_factor'),
                     ?assertEqual({'error', 'undefined'}, {Status, Deleted}),
                     ?assertEqual(401, cb_context:resp_error_code(get('answer')))
             end
            }
           ,{"a reset does not ask to skip the second factor"
            ,fun() ->
                     _ = token([], {'ok', kz_json:new()}),
                     ?assertEqual('undefined', cb_context:fetch(get('answer'), 'bypass_multi_factor'))
             end
            }
           ,{"a user who only allows some proxies gets a token for those"
            ,fun() ->
                     {'success', _, Claims} = token([{<<"allowed_proxy_ips">>, [<<"10.0.0.1">>]}], {'ok', kz_json:new()}),
                     ?assert(kz_json:is_true(<<"should_check_originating_proxy">>, Claims))
             end
            }
           ,{"one who allows any gets a token for any"
            ,fun() ->
                     {'success', _, Claims} = token([], {'ok', kz_json:new()}),
                     ?assertNot(kz_json:is_true(<<"should_check_originating_proxy">>, Claims))
             end
            }
           ,{"the answer to a used one is that of one never sent"
            ,fun() ->
                     answer_with([], user([]), {'error', 'not_found'}, []),
                     NeverSent = NotFound(),
                     put('reset', sent()),
                     put('deleted', {'error', 'conflict'}),
                     {_, _, Message} = NeverSent,
                     Used = cb_user_auth:post(use(reset_id()), <<"recovery">>),
                     ?assertMatch({'error', 400, _}, response(Used)),
                     ?assertEqual(without_reset_id(Message), without_reset_id(cb_context:response(Used)))
             end
            }
           ]).

%% Each reset_id is random, and is in the answer.
without_reset_id({'error', {Code, Message, Errors}}) ->
    {Code, Message, kz_json:delete_key([<<"user">>, <<"not_found">>, <<"cause">>], Errors)}.

%% Uses a reset, given what deleting it answers: the status, the reset that was
%% deleted, and the claims of the token if there is one.
token(UserProps, Deleted) ->
    answer_with([], user(UserProps), sent(), []),
    put('proxy_ips', [<<"10.0.0.1">>]),
    put('deleted', Deleted),
    _ = [erase(Key) || Key <- ['account', 'deleted_reset', 'claims']],
    Context = cb_user_auth:post(use(reset_id()), <<"recovery">>),
    put('answer', Context),
    {cb_context:resp_status(Context), get('deleted_reset'), get('claims')}.

account(Props) ->
    kz_json:from_list([{<<"_id">>, ?ACCOUNT_ID}
                      ,{<<"pvt_account_db">>, kzs_util:format_account_db(?ACCOUNT_ID)}
                       | Props
                      ]).

reset_in(Account, UserProps, ProxyIPs) ->
    put('account', Account),
    put('proxy_ips', ProxyIPs),
    reset(UserProps, []).

%% Asks for a reset, then uses one that was sent.
reset(UserProps, Methods) ->
    User = user(UserProps),
    answer_with([User], User, sent(), Methods),
    {asked(), used()}.

%% What the caller is told when these users have the username.
asked_response(Users) ->
    answer_with(Users, 'undefined', sent(), []),
    Context = ask(),
    {response(Context), cb_context:db_name(Context)}.

%% What the caller is told when a disabled user uses a reset, given what the
%% lookup of its id finds.
used_response(ResetId, Reset) ->
    User = disabled_user(),
    answer_with([User], User, Reset, []),
    response(use(ResetId)).

response(Context) ->
    {cb_context:resp_status(Context)
    ,cb_context:resp_error_code(Context)
    ,cb_context:response(Context)
    }.

user(Props) ->
    kz_json:from_list([{<<"_id">>, ?USER_ID}
                      ,{<<"pvt_type">>, <<"user">>}
                      ,{<<"username">>, <<"ann">>}
                       | Props
                      ]).

sent() ->
    {'ok', kz_json:from_list([{<<"_id">>, reset_id()}
                             ,{<<"_rev">>, <<"1-reset">>}
                             ,{<<"pvt_userid">>, ?USER_ID}
                             ,{<<"pvt_created">>, kz_time:now_s()}
                             ])}.

%% Making the mocks takes seconds on a slow machine, and a test may take five.
%% So they are made once for all the tests, outside of them, and answer with
%% what the test that calls them has put in its process dictionary.
mocked(Tests) ->
    {'setup', fun mock/0, fun(_) -> meck:unload() end, Tests}.

mock() ->
    meck:new(['kz_datamgr', 'kazoo_modb', 'crossbar_auth', 'kapps_config'], ['passthrough']),
    meck:expect('kapps_config', 'get_integer', fun(_, _, Default) -> Default end),
    meck:expect('kapps_config', 'get_ne_binaries', fun(_, <<"password_reset_ui_urls">>, []) -> get('ui_urls') end),
    meck:expect('crossbar_auth', 'external_auth_methods', fun() -> get('methods') end),
    meck:expect('crossbar_auth', 'log_failed_auth', fun(_, _, _, _) -> 'ok' end),
    meck:expect('crossbar_auth', 'log_failed_auth', fun(_, _, _, _, _) -> 'ok' end),
    meck:expect('kz_datamgr', 'get_results'
               ,fun(_, <<"accounts/list_by_whitelabel_domain">>, [{'key', Domain}]) ->
                        {'ok', [kz_json:from_list([{<<"value">>, kz_json:from_list([{<<"account_id">>, Id}])}])
                                || Id <- props:get_value(Domain, domains(), [])
                               ]};
                   (_, _, _) -> {'ok', [kz_json:from_list([{<<"doc">>, User}]) || User <- get('users')]}
                end
               ),
    meck:expect('kz_datamgr', 'open_cache_doc', fun(_, Id) -> open(Id) end),
    meck:expect('kz_datamgr', 'open_cache_doc', fun(_, Id, _) -> open(Id) end),
    meck:expect('kz_datamgr', 'save_doc', fun(_, Doc) -> {'ok', Doc} end),
    meck:expect('kz_datamgr', 'del_doc'
               ,fun(MoDb, Doc) ->
                        put('deleted_reset', {MoDb, kz_doc:revision(Doc)}),
                        get('deleted')
                end
               ),
    meck:expect('crossbar_auth', 'create_auth_token'
               ,fun(Context, 'cb_user_auth') ->
                        put('claims', kz_json:get_json_value(<<"Claims">>, cb_context:doc(Context))),
                        case get('second_factor') of
                            'missing' -> cb_context:add_system_error(401, 'invalid_credentials', kz_json:new(), Context);
                            _ -> cb_context:set_auth_token(Context, <<"token">>)
                        end
                end
               ),
    meck:expect('kazoo_modb', 'open_doc', fun(_, _) -> get('reset') end).

domains() ->
    case get('domains') of
        'undefined' -> [];
        Domains -> Domains
    end.

open(?ACCOUNT_ID) ->
    case get('account') of
        'undefined' -> {'ok', account([])};
        Account -> {'ok', Account}
    end;
open(_UserId) -> {'ok', get('user')}.

%% The users with the username, the user a reset is for, what the lookup of the
%% reset finds, and the methods other applications sign users in with.
answer_with(Users, User, Reset, Methods) ->
    put('users', Users),
    put('user', User),
    put('reset', Reset),
    put('methods', Methods).

asked() ->
    Context = ask(),
    'success' = cb_context:resp_status(Context),
    %% without a database no email is sent, and the response does not say so
    case cb_context:db_name(Context) of
        'undefined' -> 'not_found';
        ?ACCOUNT_ID -> 'found'
    end.

ask() ->
    Req = kz_json:from_list([{<<"username">>, <<"ann">>}]),
    Context = cb_context:set_proxy_ips(cb_context:set_doc(cb_context:new(), Req), proxy_ips()),
    cb_user_auth:maybe_load_user_doc_by_username(?ACCOUNT_ID, Context).

proxy_ips() ->
    case get('proxy_ips') of
        'undefined' -> [];
        ProxyIPs -> ProxyIPs
    end.

used() ->
    case cb_context:resp_status(use(reset_id())) of
        'success' -> 'found';
        'error' -> 'not_found'
    end.

use(ResetId) ->
    Context = cb_context:setters(cb_context:new()
                                ,[{fun cb_context:set_req_nouns/2, [{<<"user_auth">>, [<<"recovery">>]}]}
                                 ,{fun cb_context:set_req_data/2, kz_json:from_list([{<<"reset_id">>, ResetId}])}
                                 ,{fun cb_context:set_proxy_ips/2, proxy_ips()}
                                 ,{fun cb_context:set_resp_status/2, 'success'}
                                 ]
                                ),
    cb_user_auth:maybe_load_user_doc_via_reset_id(Context).

reset_id() ->
    cb_user_auth:reset_id(kazoo_modb:get_modb(?ACCOUNT_ID, 2026, 12)).
