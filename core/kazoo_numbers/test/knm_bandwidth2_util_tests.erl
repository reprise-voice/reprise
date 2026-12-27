%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Tests for how requests to Bandwidth are signed in.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_bandwidth2_util_tests).

-include_lib("eunit/include/eunit.hrl").

-define(TOKEN_URL, "https://api.bandwidth.com/api/v1/oauth2/token").

sign_in_test_() ->
    {'foreach'
    ,fun setup/0
    ,fun(_) -> meck:unload(), ets:delete('bw') end
    ,[{"the ID and secret get a token, and the token goes with each request", fun token/0}
     ,{"a token is used until shortly before it runs out", fun reuse/0}
     ,{"a token that is refused is replaced once", fun revoked/0}
     ,{"a wrong ID or secret is not tried for ever", fun wrong_secret/0}
     ,{"what Bandwidth says is wrong is passed on, from JSON and XML", fun errors/0}
     ]
    }.

setup() ->
    _ = ets:new('bw', ['named_table', 'public', 'ordered_set']),
    meck:new(['kapps_config', 'kz_cache', 'kz_http'], ['passthrough']),
    meck:expect('kapps_config', 'get_binary'
               ,fun(_, <<"account_id">>, _) -> <<"9900">>;
                   (_, <<"client_id">>, _) -> <<"ID">>;
                   (_, <<"client_secret">>, _) -> <<"SECRET">>
                end),
    meck:expect('kz_cache', 'peek_local', fun(_, Key) -> peek(ets:lookup('bw', Key)) end),
    meck:expect('kz_cache', 'store_local', fun(_, Key, Value, Options) -> ets:insert('bw', {Key, Value, Options}), 'ok' end),
    meck:expect('kz_cache', 'erase_local', fun(_, Key) -> ets:delete('bw', Key), 'ok' end),
    meck:expect('kz_http', 'post', fun(Url, Headers, Body, Options) -> give_token(Url, Headers, Body, Options) end),
    reply(200, <<"{}">>).

peek([{_, Value, _}]) -> {'ok', Value};
peek([]) -> {'error', 'not_found'}.

give_token(?TOKEN_URL, Headers, <<"grant_type=client_credentials">>, Options) ->
    "application/x-www-form-urlencoded" = props:get_value("Content-Type", Headers),
    {<<"ID">>, <<"SECRET">>} = props:get_value('basic_auth', Options),
    Token = <<"token-", (integer_to_binary(tokens() + 1))/binary>>,
    Reply = kz_json:from_list([{<<"access_token">>, Token}, {<<"expires_in">>, 3600}, {<<"token_type">>, <<"Bearer">>}]),
    {'ok', 200, [], kz_json:encode(Reply)}.

tokens() -> meck:num_calls('kz_http', 'post', '_').

reply(Code, Body) ->
    meck:expect('kz_http', 'req', fun(_, _, _, _, _) -> {'ok', Code, [], Body} end).

requests() ->
    [{Method, Url, props:get_value("Authorization", Headers)}
     || {_, {'kz_http', 'req', [Method, Url, Headers, _, _]}, _} <- meck:history('kz_http')
    ].

token() ->
    ?assertMatch({'ok', _}, knm_bandwidth2_util:json('get', "portins/1")),
    ?assertEqual([{'get', "https://api.bandwidth.com/api/v2/accounts/9900/portins/1", "Bearer token-1"}], requests()).

reuse() ->
    _ = knm_bandwidth2_util:json('get', "portins/1"),
    _ = knm_bandwidth2_util:xml('get', "sites"),
    ?assertEqual(1, tokens()),
    ?assertMatch([_, {'get', "https://api.bandwidth.com/api/v1/accounts/9900/sites", "Bearer token-1"}], requests()),
    [{_, _, [{'expires', ExpiresS}]}] = ets:tab2list('bw'),
    ?assertEqual(3540, ExpiresS).

revoked() ->
    _ = knm_bandwidth2_util:json('get', "portins/1"),
    meck:expect('kz_http', 'req'
               ,fun(_, _, Headers, _, _) ->
                        case props:get_value("Authorization", Headers) of
                            "Bearer token-1" -> {'ok', 401, [], <<>>};
                            _ -> {'ok', 200, [], <<"{\"a\":1}">>}
                        end
                end),
    {'ok', JObj} = knm_bandwidth2_util:json('get', "portins/1"),
    ?assertEqual(1, kz_json:get_value(<<"a">>, JObj)),
    ?assertEqual(2, tokens()).

wrong_secret() ->
    meck:expect('kz_http', 'post', fun(_, _, _, _) -> {'ok', 400, [], <<"{\"error\":\"invalid_client\"}">>} end),
    ?assertMatch({'error', {'unauthenticated', <<"Bandwidth does not accept", _/binary>>}}, knm_bandwidth2_util:json('get', "portins/1")),
    ?assertEqual([], requests()),
    ?assertEqual(2, tokens()).

errors() ->
    reply(400, <<"{\"errors\":[{\"code\":7107,\"description\":\"No address\"}],\"status\":{\"code\":400,\"description\":\"See the list\"}}">>),
    ?assertEqual({'error', {'bad_request', <<"No address">>}}, knm_bandwidth2_util:json('get', "portins/1")),
    reply(404, <<"<?xml version=\"1.0\"?><R><ResponseStatus><ErrorCode>1</ErrorCode><Description>No such order</Description></ResponseStatus></R>">>),
    ?assertEqual({'error', {'not_found', <<"No such order">>}}, knm_bandwidth2_util:xml('get', "portins/1")),
    reply(502, <<"<html>">>),
    ?assertEqual({'error', {'server_error', <<"server_error">>}}, knm_bandwidth2_util:json('get', "portins/1")),
    meck:expect('kz_http', 'req', fun(_, _, _, _, _) -> {'error', {'failed_connect', 'x'}} end),
    ?assertMatch({'error', {'no_response', _}}, knm_bandwidth2_util:json('get', "portins/1")).
