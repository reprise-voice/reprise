%%%-----------------------------------------------------------------------------
%%% @doc The metadata of an account response: which tokens are given the
%%% account's API key, and who its reseller is.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(cb_accounts_tests).

-include_lib("eunit/include/eunit.hrl").
-include("cb_token_restrictions_test.hrl").

-define(THE_KEY, <<"the-api-key">>).
-define(REVISION, <<"5-c0ffee">>).

-define(ACCOUNT_RULE, {?ARGS_SINGLE, ?HTTP_GET_ONLY}).
-define(API_KEY_RULE(Verbs), {<<"*/api_key">>, Verbs}).

api_key_metadata_test_() ->
    WithoutRule = restrictions([?ACCOUNT_RULE]),
    WithRule = restrictions([?ACCOUNT_RULE, ?API_KEY_RULE(?HTTP_GET_ONLY)]),
    PutOnly = restrictions([?ACCOUNT_RULE, ?API_KEY_RULE([?HTTP_PUT])]),
    NoAccounts = kz_json:from_list([{<<"devices">>, [endpoint(?ACCOUNTS_ANY, [{?ARGS_ANY, ?HTTP_ANY}])]}]),

    Tokens = [{"unrestricted token gets the key", 'undefined', ?THE_KEY}
             ,{"token with the api_key rule gets the key", WithRule, ?THE_KEY}
             ,{"token allowed everything gets the key", ?ALLOW_ALL_RULE_RESTRICTIONS, ?THE_KEY}
             ,{"token without the api_key rule gets no key", WithoutRule, 'undefined'}
             ,{"token that can only PUT api_key gets no key", PutOnly, 'undefined'}
             ,{"token without an accounts endpoint gets no key", NoAccounts, 'undefined'}
             ],
    [asked_for_assertions(Token) || Token <- Tokens].

asked_for_assertions({Label, Restrictions, Expected}) ->
    ByParameter = [{<<"include_api_key">>, <<"true">>}],
    [{Label ++ ", include_api_key"
     ,with_expose_api_key('false', ?_assertEqual(Expected, api_key(Restrictions, ByParameter)))
     }
    ,{Label ++ ", expose_api_key"
     ,with_expose_api_key('true', ?_assertEqual(Expected, api_key(Restrictions, [])))
     }
    ].

not_asked_for_test_() ->
    with_expose_api_key('false'
                       ,[{"an unrestricted token gets no key unless it is asked for"
                         ,?_assertEqual('undefined', api_key('undefined', []))
                         }
                        ,{"nor does a token with the api_key rule"
                         ,?_assertEqual('undefined', api_key(restrictions([?API_KEY_RULE(?HTTP_ANY)]), []))
                         }
                        ]
                       ).

%% The rules that count are the ones for the account whose key it is, whatever
%% account and verb the request itself has.
judged_by_the_accounts_key_path_test_() ->
    Rules = [?ACCOUNT_RULE, ?API_KEY_RULE(?HTTP_GET_ONLY)],
    OwnOnly = accounts_endpoint([endpoint(?ACCOUNTS_AUTH, Rules)
                                ,endpoint(?ACCOUNTS_DESCENDANT, [?ACCOUNT_RULE])
                                ]),
    DescendantsOnly = accounts_endpoint([endpoint(?ACCOUNTS_AUTH, [?ACCOUNT_RULE])
                                        ,endpoint(?ACCOUNTS_DESCENDANT, Rules)
                                        ]),
    Query = [{<<"include_api_key">>, <<"true">>}],
    Setters = [{fun cb_context:set_account_id/2, ?AUTH_ACCOUNT_ID}
              ,{fun cb_context:set_req_verb/2, ?HTTP_PUT}
              ,{fun cb_context:set_req_nouns/2, [{<<"accounts">>, [?AUTH_ACCOUNT_ID]}]}
              ],
    with_expose_api_key('false'
                       ,[?_assertEqual('undefined', api_key(OwnOnly, Query, Setters))
                        ,?_assertEqual(?THE_KEY, api_key(DescendantsOnly, Query, Setters))
                        ]
                       ).

%% A response with the key and one without it must not share an ETag, or a cached
%% copy of one is served for the other. Neither may have the bare revision when
%% the key was asked for: that is the ETag of every response before this was so.
etag_test_() ->
    Allowed = restrictions([?API_KEY_RULE(?HTTP_GET_ONLY)]),
    Denied = restrictions([?ACCOUNT_RULE]),
    Asked = [{<<"include_api_key">>, <<"true">>}],
    With = <<?REVISION/binary, "-with-api-key">>,
    Without = <<?REVISION/binary, "-without-api-key">>,
    [with_expose_api_key('false'
                        ,[{"asked for and allowed", ?_assertEqual(With, etag(Allowed, Asked, ?REVISION))}
                         ,{"asked for and denied", ?_assertEqual(Without, etag(Denied, Asked, ?REVISION))}
                         ,{"asked for by an unrestricted token", ?_assertEqual(With, etag('undefined', Asked, ?REVISION))}
                         ,{"not asked for", ?_assertEqual(?REVISION, etag(Allowed, [], ?REVISION))}
                         ,{"not asked for and denied", ?_assertEqual(?REVISION, etag(Denied, [], ?REVISION))}
                         ,{"no ETag to change", ?_assertEqual('undefined', etag(Allowed, Asked, 'undefined'))}
                         ,{"generated from the response", ?_assertEqual('automatic', etag(Allowed, Asked, 'automatic'))}
                         ]
                        )
    ,with_expose_api_key('true'
                        ,[{"exposed and allowed", ?_assertEqual(With, etag(Allowed, [], ?REVISION))}
                         ,{"exposed and denied", ?_assertEqual(Without, etag(Denied, [], ?REVISION))}
                         ]
                        )
    ].

%% PATCH compares `If-Match' with the ETag set by `set_api_key_etag/1'.
patch_etag_is_the_get_etag_test_() ->
    [with_expose_api_key('true'
                        ,?_assertEqual(etag(Restrictions, [], ?REVISION)
                                      ,cb_context:resp_etag(
                                         cb_accounts:set_api_key_etag(
                                           context(Restrictions
                                                  ,[]
                                                  ,[{fun cb_context:set_req_verb/2, ?HTTP_PATCH}
                                                   ,{fun cb_context:set_resp_etag/2, ?REVISION}
                                                   ]
                                                  )))
                                      )
                        )
     || Restrictions <- ['undefined'
                        ,restrictions([?ACCOUNT_RULE])
                        ,restrictions([?API_KEY_RULE(?HTTP_GET_ONLY)])
                        ]
    ].

etag(Restrictions, Query, ETag) ->
    Context = context(Restrictions, Query, [{fun cb_context:set_resp_etag/2, ETag}]),
    cb_context:resp_etag(cb_accounts:add_metadata_api_key(Context)).

%% The check is made on a copy of the context: the request being handled keeps
%% its own account, verb and nouns.
request_is_unchanged_test_() ->
    Context = context(restrictions([?API_KEY_RULE(?HTTP_GET_ONLY)])
                     ,[{<<"include_api_key">>, <<"true">>}]
                     ,[{fun cb_context:set_req_verb/2, ?HTTP_PATCH}]
                     ),
    Request = fun(C) -> {cb_context:account_id(C), cb_context:req_verb(C), cb_context:req_nouns(C)} end,
    with_expose_api_key('false'
                       ,?_assertEqual(Request(Context), Request(cb_accounts:add_metadata_api_key(Context)))
                       ).

-define(MASTER_ID, <<"00000000000000000000000000000001">>).
-define(TELCO_ID, <<"00000000000000000000000000000002">>).
-define(GROUP_ID, <<"00000000000000000000000000000003">>).
-define(OFFICE_ID, <<"00000000000000000000000000000004">>).
-define(DIRECT_ID, <<"00000000000000000000000000000005">>).
-define(BRANCH_ID, <<"00000000000000000000000000000006">>).

%% The reseller is the nearest one above the account, however many accounts are
%% between them, and the master account when there is none.
reseller_name_test_() ->
    {'setup'
    ,fun() ->
             meck:new('kz_datamgr', ['passthrough']),
             meck:expect('kz_datamgr', 'open_cache_doc', fun(_Db, Id) -> reseller_doc(Id) end),
             meck:expect('kz_datamgr', 'open_cache_doc', fun(_Db, Id, _Options) -> reseller_doc(Id) end),
             meck:new('kapps_util', ['passthrough']),
             meck:expect('kapps_util', 'get_master_account_id', fun() -> {'ok', ?MASTER_ID} end)
     end
    ,fun(_) -> meck:unload(['kapps_util', 'kz_datamgr']) end
    ,[{Label, ?_assertEqual({ResellerId, Name}, reseller(AccountId))}
      || {Label, AccountId, ResellerId, Name} <-
             [{"the parent is a reseller", ?GROUP_ID, ?TELCO_ID, <<"Example Telecom">>}
             ,{"the parent is not a reseller, the account above it is", ?OFFICE_ID, ?TELCO_ID, <<"Example Telecom">>}
             ,{"no account above is a reseller", ?BRANCH_ID, ?MASTER_ID, <<"Master">>}
             ,{"a reseller is not its own", ?TELCO_ID, ?MASTER_ID, <<"Master">>}
             ]
     ]
    }.

%% Accounts and their services documents: both have the same id, and only the
%% keys each reader looks for matter here.
reseller_doc(?MASTER_ID) -> reseller_doc(?MASTER_ID, <<"Master">>, [], 'false');
reseller_doc(?TELCO_ID) -> reseller_doc(?TELCO_ID, <<"Example Telecom">>, [?MASTER_ID], 'true');
reseller_doc(?GROUP_ID) -> reseller_doc(?GROUP_ID, <<"Group">>, [?MASTER_ID, ?TELCO_ID], 'false');
reseller_doc(?OFFICE_ID) -> reseller_doc(?OFFICE_ID, <<"Office">>, [?MASTER_ID, ?TELCO_ID, ?GROUP_ID], 'false');
reseller_doc(?DIRECT_ID) -> reseller_doc(?DIRECT_ID, <<"Direct">>, [?MASTER_ID], 'false');
reseller_doc(?BRANCH_ID) -> reseller_doc(?BRANCH_ID, <<"Branch">>, [?MASTER_ID, ?DIRECT_ID], 'false').

reseller_doc(Id, Name, Tree, IsReseller) ->
    {'ok', kz_json:set_value(kzd_services:path_is_reseller()
                            ,IsReseller
                            ,kz_json:from_list([{<<"_id">>, Id}, {<<"name">>, Name}, {<<"pvt_tree">>, Tree}])
                            )}.

reseller(AccountId) ->
    Context = cb_accounts:validate_resource(cb_context:new(), AccountId),
    Metadata = cb_context:get_metadata(cb_accounts:add_metadata_reseller_id(Context, AccountId)),
    {kz_json:get_value(<<"reseller_id">>, Metadata), kz_json:get_value(<<"reseller_name">>, Metadata)}.

api_key(Restrictions, Query) ->
    api_key(Restrictions, Query, []).

api_key(Restrictions, Query, Setters) ->
    Context = cb_accounts:add_metadata_api_key(context(Restrictions, Query, Setters)),
    kz_json:get_value(<<"api_key">>, cb_context:get_metadata(Context)).

context(Restrictions, Query, Setters) ->
    AccountDoc = kzd_accounts:set_api_key(kz_doc:set_id(kz_json:new(), ?ACCOUNT_ID), ?THE_KEY),
    AuthDoc = kz_json:from_list([{<<"restrictions">>, Restrictions}]),
    cb_context:setters(cb_context:new()
                      ,[{fun cb_context:set_auth_account_id/2, ?AUTH_ACCOUNT_ID}
                       ,{fun cb_context:set_account_id/2, ?ACCOUNT_ID}
                       ,{fun cb_context:set_req_verb/2, ?HTTP_GET}
                       ,{fun cb_context:set_req_nouns/2, [{<<"accounts">>, [?ACCOUNT_ID]}]}
                       ,{fun cb_context:set_query_string/2, kz_json:from_list(Query)}
                       ,{fun cb_context:set_auth_doc/2, AuthDoc}
                       ,{fun cb_context:set_doc/2, AccountDoc}
                       | Setters
                       ]
                      ).

restrictions(Rules) ->
    accounts_endpoint([endpoint(?ACCOUNTS_ANY, Rules)]).

accounts_endpoint(Endpoints) ->
    kz_json:from_list([{<<"accounts">>, Endpoints}]).

endpoint(AllowedAccounts, Rules) ->
    kz_json:from_list([{<<"allowed_accounts">>, AllowedAccounts}
                      ,{<<"rules">>, kz_json:from_list(Rules)}
                      ]).

with_expose_api_key(Expose, Tests) ->
    {'setup'
    ,fun() ->
             _ = meck:new('kapps_config', []),
             meck:expect('kapps_config', 'get_is_true'
                        ,fun(<<"crossbar.accounts">>, <<"expose_api_key">>, 'false') -> Expose end
                        )
     end
    ,fun(_) -> meck:unload('kapps_config') end
    ,Tests
    }.
