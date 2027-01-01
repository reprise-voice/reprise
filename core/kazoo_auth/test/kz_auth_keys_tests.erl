%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(kz_auth_keys_tests).

-include_lib("eunit/include/eunit.hrl").
-include("kazoo_auth.hrl").

-define(ISSUER, <<"https://idp.example">>).
-define(DISCOVERY_URL, <<"https://idp.example/.well-known/openid-configuration">>).
-define(JWKS_URL, <<"https://idp.example/jwks">>).
-define(KID, <<"idp-key-1">>).
-define(ACCOUNT_ID, <<"account0000000000000000000000001">>).

-define(DISCOVERY_DOC, kz_json:from_list([{<<"issuer">>, ?ISSUER}
                                         ,{<<"jwks_uri">>, ?JWKS_URL}
                                         ])).

-define(PROVIDER_DOC, kz_json:from_list([{<<"_id">>, <<"idp">>}
                                        ,{<<"pvt_type">>, <<"provider">>}
                                        ,{<<"issuer_domain">>, ?ISSUER}
                                        ,{<<"discovery">>, ?DISCOVERY_URL}
                                        ])).

%% A token an outside issuer signed with its own key, offering that key
%% through OIDC discovery. It is trusted only when the issuer is registered.
issuer_discovery_test_() ->
    {'setup'
    ,fun setup/0
    ,fun kz_auth_test_util:cleanup/1
    ,fun({Key, JWT}) ->
             [{"an issuer with no registered provider gets no discovery and fails"
              ,?_test(unregistered_issuer_rejected(JWT))
              }
             ,{"an unregistered issuer fails the identity check on its own"
              ,?_test(unregistered_issuer_identity())
              }
             ,{"a token with no issuer fails the identity check"
              ,?_test(no_issuer_identity())
              }
             ,{"a registered provider's discovery still verifies the token"
              ,?_test(registered_issuer_verified(Key, JWT))
              }
             ]
     end
    }.

setup() ->
    kz_auth_test_util:setup(),
    Key = kz_auth_test_util:rsa_key(),
    _ = meck:new('kz_auth_util', ['passthrough']),
    meck:expect('kz_auth_util', 'get_json_from_url'
               ,fun(?DISCOVERY_URL) -> {'ok', ?DISCOVERY_DOC};
                   (?JWKS_URL) -> {'ok', kz_auth_test_util:jwks(Key, ?KID)};
                   (_) -> {'error', 'not_found'}
                end
               ),
    {Key, sign(Key)}.

sign(Key) ->
    Header = [{<<"alg">>, <<"RS256">>}
             ,{<<"typ">>, <<"JWT">>}
             ,{<<"kid">>, ?KID}
             ],
    Payload = [{<<"iss">>, ?ISSUER}
              ,{<<"account_id">>, ?ACCOUNT_ID}
              ,{<<"exp">>, kz_auth_test_util:unix_now() + 3600}
              ],
    kz_auth_test_util:sign_jwt(Key, Header, Payload).

unregistered_issuer_rejected(JWT) ->
    meck:reset('kz_auth_util'),
    meck:expect('kz_datamgr', 'get_single_result', fun(_, _, _) -> {'error', 'not_found'} end),

    ?assertMatch({'error', _}, kz_auth:validate_token(JWT)),
    ?assertEqual(0, meck:num_calls('kz_auth_util', 'get_json_from_url', '_')).

unregistered_issuer_identity() ->
    Token = #{auth_provider => {'error', 'not_found'}
             ,payload => #{<<"iss">> => ?ISSUER, <<"account_id">> => ?ACCOUNT_ID}
             },
    ?assertMatch(#{identify_verified := 'false'
                  ,identity_error := 'issuer_not_registered'
                  }
                ,kz_auth_identity:token(Token)
                ).

no_issuer_identity() ->
    Token = #{payload => #{<<"account_id">> => ?ACCOUNT_ID}},
    ?assertMatch(#{identify_verified := 'false'
                  ,identity_error := 'issuer_not_registered'
                  }
                ,kz_auth_identity:token(Token)
                ).

registered_issuer_verified(_Key, JWT) ->
    meck:reset('kz_auth_util'),
    Row = kz_json:from_list([{<<"key">>, ?ISSUER}
                            ,{<<"doc">>, ?PROVIDER_DOC}
                            ]),
    meck:expect('kz_datamgr', 'get_single_result'
               ,fun(?KZ_AUTH_DB, <<"auth/issuer_domain">>, _Options) -> {'ok', Row};
                   (_, _, _) -> {'error', 'not_found'}
                end
               ),

    {'ok', Claims} = kz_auth:validate_token(JWT),

    ?assertEqual(?ACCOUNT_ID, kz_json:get_value(<<"account_id">>, Claims)),
    ?assert(meck:called('kz_auth_util', 'get_json_from_url', [?DISCOVERY_URL])),
    ?assert(meck:called('kz_auth_util', 'get_json_from_url', [?JWKS_URL])).

%% What is logged in place of a token when there is no key for it. Whoever sent
%% the token chose what is in it.
key_source_test_() ->
    [?_assertEqual(Expected, lists:flatten(kz_auth_keys:key_source(Token)))
     || {Expected, Token} <-
            [{"issuer <<\"idp\">> key id <<\"k1\">>"
             ,#{header => #{<<"kid">> => <<"k1">>}, payload => #{<<"iss">> => <<"idp">>}, original => <<"h.p.s">>}
             }
            ,{"issuer undefined key id undefined", #{}}
            ,{"issuer undefined key id undefined", #{header => #{}, payload => #{}}}
             | [{"issuer undefined key id undefined", #{header => Part, payload => Part}}
                || Part <- [[], [1], 1, <<"text">>, 'null', 'true']
               ]
            ]
    ].

-define(MISSING_KEY_ID, <<"no-such-key">>).
-define(OTHER_DOC_ID, <<"not-a-key">>).
-define(EMPTY_KEY_ID, <<"empty-key">>).
-define(STORED_KEY_ID, <<"stored-key">>).
-define(UNREADABLE_KEY_ID, <<"unreadable-key">>).

%% The key id in a token is whatever its sender put there. Checking a token
%% may read keys, and makes and saves none; minting a token does.
unknown_key_id_test_() ->
    {'setup'
    ,fun setup_stored_key/0
    ,fun kz_auth_test_util:cleanup/1
    ,fun(Key) ->
             [{"a key id with no document is refused, and no key is made for it"
              ,?_test(refused_without_a_write(Key, ?MISSING_KEY_ID))
              }
             ,{"a key document that holds no key is refused, and gets none"
              ,?_test(refused_without_a_write(Key, ?EMPTY_KEY_ID))
              }
             ,{"a document that is not a key is refused, and its attachments are not read"
              ,?_test(refused_without_an_attachment(Key, ?OTHER_DOC_ID))
              }
             ,{"a key id that cannot be that of a document is refused without a look"
              ,[?_test(refused_without_a_read(Key, KeyId))
                || KeyId <- [<<"_all_docs">>, <<"_design/auth">>, <<>>, 1, 'true', [], [<<"a">>], kz_json:new()]
               ]
              }
             ,{"a key that cannot be read is refused, and is not replaced"
              ,?_test(refused_without_a_write(Key, ?UNREADABLE_KEY_ID))
              }
             ,{"a stored key is found"
              ,?_assertEqual({'ok', kz_auth_keys:get_public_key_from_private_key(Key)}
                            ,kz_auth_keys:from_token(kazoo_token(Key, ?STORED_KEY_ID))
                            )
              }
             ,{"minting makes the key that is missing"
              ,?_test(made_when_minting(?MISSING_KEY_ID, 1))
              }
             ,{"minting makes the key of a document that holds none"
              ,?_test(made_when_minting(?EMPTY_KEY_ID, 0))
              }
             ,{"minting does not replace a key that cannot be read"
              ,?_test(not_replaced_when_minting())
              }
             ]
     end
    }.

setup_stored_key() ->
    kz_auth_test_util:setup(),
    Key = kz_auth_test_util:rsa_key(),
    Pem = kz_auth_keys:to_pem(Key),
    meck:expect('kz_datamgr', 'open_cache_doc'
               ,fun(?KZ_AUTH_DB, ?MISSING_KEY_ID) -> {'error', 'not_found'};
                   (?KZ_AUTH_DB, ?OTHER_DOC_ID) -> {'ok', stored_doc(?OTHER_DOC_ID, <<"app">>)};
                   (?KZ_AUTH_DB, <<KeyId/binary>>) -> {'ok', stored_doc(KeyId, <<"system_key">>)}
                end
               ),
    meck:expect('kz_datamgr', 'fetch_attachment'
               ,fun(?KZ_AUTH_DB, ?STORED_KEY_ID, ?SYSTEM_KEY_ATTACHMENT_NAME) -> {'ok', Pem};
                   (?KZ_AUTH_DB, ?UNREADABLE_KEY_ID, ?SYSTEM_KEY_ATTACHMENT_NAME) -> {'error', 'timeout'};
                   (?KZ_AUTH_DB, _, ?SYSTEM_KEY_ATTACHMENT_NAME) -> {'error', 'not_found'}
                end
               ),
    meck:expect('kz_datamgr', 'save_doc', fun(?KZ_AUTH_DB, JObj) -> {'ok', JObj} end),
    meck:expect('kz_datamgr', 'put_attachment', fun(?KZ_AUTH_DB, _, _, _, _) -> {'ok', kz_json:new()} end),
    Key.

stored_doc(Id, Type) ->
    kz_json:from_list([{<<"_id">>, Id}, {<<"pvt_type">>, Type}]).

kazoo_jwt(Key, KeyId) ->
    Header = [{<<"alg">>, <<"RS256">>}
             ,{<<"typ">>, <<"JWT">>}
             ,{<<"kid">>, KeyId}
             ],
    Payload = [{<<"iss">>, <<"kazoo">>}
              ,{<<"account_id">>, ?ACCOUNT_ID}
              ,{<<"exp">>, kz_auth_test_util:unix_now() + 3600}
              ],
    kz_auth_test_util:sign_jwt(Key, Header, Payload).

kazoo_token(Key, KeyId) ->
    {'ok', #{auth_provider := #{name := <<"kazoo">>}}=Token} = kz_auth_jwt:parse(kazoo_jwt(Key, KeyId)),
    Token.

refused_without_a_write(Key, KeyId) ->
    meck:reset('kz_datamgr'),
    meck:reset('kz_cache'),

    ?assertEqual({'error', 'not_found'}, kz_auth_keys:from_token(kazoo_token(Key, KeyId))),
    ?assertEqual({'error', 'invalid_jwt_signature'}, kz_auth:validate_token(kazoo_jwt(Key, KeyId))),
    ?assertEqual(0, meck:num_calls('kz_datamgr', 'save_doc', '_')),
    ?assertEqual(0, meck:num_calls('kz_datamgr', 'put_attachment', '_')),
    ?assertEqual(0, meck:num_calls('kz_cache', 'store_local', [?PK_CACHE, '_', '_', '_'])).

refused_without_an_attachment(Key, KeyId) ->
    refused_without_a_write(Key, KeyId),
    ?assertEqual(0, meck:num_calls('kz_datamgr', 'fetch_attachment', '_')).

refused_without_a_read(Key, KeyId) ->
    refused_without_an_attachment(Key, KeyId),
    ?assertEqual(0, meck:num_calls('kz_datamgr', 'open_cache_doc', '_')).

made_when_minting(KeyId, Documents) ->
    meck:reset('kz_datamgr'),

    ?assertMatch({'ok', #'RSAPrivateKey'{}}, kz_auth_keys:private_key(KeyId)),
    ?assertEqual(Documents, meck:num_calls('kz_datamgr', 'save_doc', '_')),
    ?assertEqual(1, meck:num_calls('kz_datamgr', 'put_attachment', [?KZ_AUTH_DB, KeyId, '_', '_', '_'])).

not_replaced_when_minting() ->
    meck:reset('kz_datamgr'),

    ?assertEqual({'error', 'timeout'}, kz_auth_keys:private_key(?UNREADABLE_KEY_ID)),
    ?assertEqual(0, meck:num_calls('kz_datamgr', 'put_attachment', '_')).

%% The key cache is an ETS table here, so that what one token leaves in it is
%% there for the next. Two providers, which use the same key id.
-define(CACHE, 'kz_auth_keys_tests_cache').

provider_keys_test_() ->
    {'foreach'
    ,fun setup_providers/0
    ,fun cleanup_providers/1
    ,[fun(Keys) -> {"a key is only used for the provider it came from", ?_test(key_of_its_own_provider(Keys))} end
     ,fun(Keys) -> {"unknown key ids do not fetch the key set again", ?_test(key_set_fetched_once(Keys))} end
     ,fun(Keys) -> {"a provider that does not answer is not asked for every token", ?_test(failure_kept(Keys))} end
     ,fun(Keys) -> {"a new key is found once the key set has expired", ?_test(new_key_after_expiry(Keys))} end
     ,fun(Keys) -> {"what another process is fetching is waited for", ?_test(fetched_by_another(Keys))} end
     ]
    }.

setup_providers() ->
    kz_auth_test_util:setup(),
    ?CACHE = ets:new(?CACHE, ['named_table', 'public']),
    Peek = fun(?PK_CACHE, Key) ->
                   case ets:lookup(?CACHE, Key) of
                       [{_, Value, _}] -> {'ok', Value};
                       [] -> {'error', 'not_found'}
                   end;
              (_, _) -> {'error', 'not_found'}
           end,
    meck:expect('kz_cache', 'peek_local', Peek),
    meck:expect('kz_cache', 'fetch_local', Peek),
    meck:expect('kz_cache', 'store_local'
               ,fun(?PK_CACHE, Key, Value, Options) ->
                        ets:insert(?CACHE, {Key, Value, props:get_value('expires', Options)}),
                        'ok';
                   (_, _, _, _) -> 'ok'
                end
               ),
    Keys = {KeyA, KeyB} = {kz_auth_test_util:rsa_key(), kz_auth_test_util:rsa_key()},
    _ = meck:new('kz_auth_util', ['passthrough']),
    answer([{<<"a">>, [{?KID, KeyA}]}, {<<"b">>, [{?KID, KeyB}]}]),
    Keys.

cleanup_providers(_) ->
    ets:delete(?CACHE),
    meck:unload().

%% Each provider answers with its keys.
answer(Providers) ->
    Answers = [{url(Name, Path), JObj}
               || {Name, Keys} <- Providers,
                  {Path, JObj} <- [{<<"discovery">>, kz_json:from_list([{<<"jwks_uri">>, url(Name, <<"jwks">>)}])}
                                  ,{<<"jwks">>, key_set(Keys)}
                                  ]
              ],
    meck:expect('kz_auth_util', 'get_json_from_url'
               ,fun(Url) ->
                        case props:get_value(Url, Answers) of
                            'undefined' -> {'error', 'timeout'};
                            JObj -> {'ok', JObj}
                        end
                end
               ).

key_set(Keys) ->
    kz_json:from_list([{<<"keys">>
                       ,lists:append([kz_json:get_value(<<"keys">>, kz_auth_test_util:jwks(Key, Kid)) || {Kid, Key} <- Keys])
                       }]).

url(Name, Path) -> <<"https://", Name/binary, ".example/", Path/binary>>.

provider_token(Name, KeyId) ->
    #{header => #{<<"kid">> => KeyId}
     ,payload => #{<<"iss">> => Name}
     ,auth_provider => #{name => Name, discovery => url(Name, <<"discovery">>)}
     }.

public(Key) -> kz_auth_keys:get_public_key_from_private_key(Key).

fetches() -> meck:num_calls('kz_auth_util', 'get_json_from_url', '_').

key_of_its_own_provider({KeyA, KeyB}) ->
    ?assertEqual({'ok', public(KeyA)}, kz_auth_keys:from_token(provider_token(<<"a">>, ?KID))),
    ?assertEqual({'ok', public(KeyB)}, kz_auth_keys:from_token(provider_token(<<"b">>, ?KID))),

    Kazoo = #{header => #{<<"kid">> => ?KID}, payload => #{}, auth_provider => #{name => <<"kazoo">>}},
    ?assertEqual({'error', 'not_found'}, kz_auth_keys:from_token(Kazoo)),
    Unregistered = Kazoo#{auth_provider => {'error', 'not_found'}},
    ?assertEqual({'error', 'not_found'}, kz_auth_keys:from_token(Unregistered)),

    %% and it is not fetched again
    Fetches = fetches(),
    ?assertEqual({'ok', public(KeyA)}, kz_auth_keys:from_token(provider_token(<<"a">>, ?KID))),
    ?assertEqual(Fetches, fetches()).

key_set_fetched_once({KeyA, _KeyB}) ->
    [?assertEqual({'error', 'not_found'}, kz_auth_keys:from_token(provider_token(<<"a">>, kz_binary:rand_hex(8))))
     || _ <- lists:seq(1, 5)
    ],
    ?assertEqual({'ok', public(KeyA)}, kz_auth_keys:from_token(provider_token(<<"a">>, ?KID))),
    ?assertEqual(2, fetches()),
    %% the two documents and the key: nothing for the ids that do not exist
    ?assertEqual(3, ets:info(?CACHE, 'size')),
    %% reading them must not make them live longer
    ?assertEqual(0, meck:num_calls('kz_cache', 'fetch_local', [?PK_CACHE, {'url', '_'}])).

failure_kept(_Keys) ->
    answer([]),
    [?assertEqual({'error', 'not_found'}, kz_auth_keys:from_token(provider_token(<<"a">>, ?KID)))
     || _ <- lists:seq(1, 5)
    ],
    ?assertEqual(1, fetches()),
    ?assertMatch([{_, {'error', 'timeout'}, 10}], ets:tab2list(?CACHE)).

new_key_after_expiry({KeyA, KeyB}) ->
    {'ok', _} = kz_auth_keys:from_token(provider_token(<<"a">>, ?KID)),
    answer([{<<"a">>, [{?KID, KeyA}, {<<"new">>, KeyB}]}]),
    ?assertEqual({'error', 'not_found'}, kz_auth_keys:from_token(provider_token(<<"a">>, <<"new">>))),

    ?assertEqual(2, ets:select_delete(?CACHE, [{{{'url', '_'}, '_', 60}, [], ['true']}])),
    ?assertEqual({'ok', public(KeyB)}, kz_auth_keys:from_token(provider_token(<<"a">>, <<"new">>))).

fetched_by_another({KeyA, _KeyB}) ->
    Answers = [{url(<<"a">>, <<"discovery">>), kz_json:from_list([{<<"jwks_uri">>, url(<<"a">>, <<"jwks">>)}])}
              ,{url(<<"a">>, <<"jwks">>), key_set([{?KID, KeyA}])}
              ],
    meck:expect('kz_cache', 'mitigate_stampede_local', fun(_, _, _) -> 'error' end),
    meck:expect('kz_cache', 'wait_for_stampede_local'
               ,fun(?PK_CACHE, {'url', Url}) -> {'ok', {'ok', props:get_value(Url, Answers)}} end
               ),
    ?assertEqual({'ok', public(KeyA)}, kz_auth_keys:from_token(provider_token(<<"a">>, ?KID))),

    meck:expect('kz_cache', 'wait_for_stampede_local', fun(_, _) -> {'error', 'timeout'} end),
    ?assertEqual({'error', 'not_found'}, kz_auth_keys:from_token(provider_token(<<"a">>, <<"new">>))),
    ?assertEqual(0, fetches()).
