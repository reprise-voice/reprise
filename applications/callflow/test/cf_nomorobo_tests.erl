%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2014-2023, 2600Hz
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(cf_nomorobo_tests).

-include_lib("eunit/include/eunit.hrl").

nomorobo_branch_test_() ->
    ScoreBranch = [{  0, <<"0">>}
                  ,{ 1, <<"0">>}
                  ,{ 2, <<"0">>}
                  ,{ 3, <<"3">>}
                  ,{ 4, <<"3">>}
                  ,{ 5, <<"3">>}
                  ,{ 6, <<"6">>}
                  ,{ 7, <<"6">>}
                  ,{ 8, <<"6">>}
                  ,{ 9, <<"6">>}
                  ,{10, <<"10">>}
                  ],
    Keys = cf_nomorobo:nomorobo_branches({'branch_keys', [<<"0">>, <<"10">>, <<"3">>, <<"6">>]}),

    [?_assertEqual(Branch, cf_nomorobo:nomorobo_branch(Score, Keys))
     || {Score, Branch} <- ScoreBranch
    ].

%% The request carries the credentials and the caller's number.
certificate_test_() ->
    {'setup'
    ,fun kz_tls_test_util:setup/0
    ,fun kz_tls_test_util:cleanup/1
    ,fun(#{'valid' := Valid, 'unknown_ca' := UnknownCA, 'wrong_host' := WrongHost}) ->
             [{"accepts a valid certificate"
              ,?_assertMatch({{'ok', 200, _, _}, 1}, check(Valid))
              }
             ,{"refuses an unknown CA"
              ,?_assertMatch({{'error', {'failed_connect', {'tls_alert', {'unknown_ca', _}}}}, 0}
                            ,check(UnknownCA)
                            )
              }
             ,{"refuses another host's certificate"
              ,fun() ->
                       {{'error', {'failed_connect', {'tls_alert', {_, Alert}}}}, 0} = check(WrongHost),
                       ?assertNotEqual('nomatch', string:find(Alert, "hostname_check_failed"))
               end
              }
             ]
     end
    }.

%% The answer, and how many requests the server got to see.
check(ServerConfig) ->
    #{'port' := Port} = Server = kz_tls_test_util:start_https_server(ServerConfig),
    URL = <<"https://localhost:", (integer_to_binary(Port))/binary, "/v1/check">>,
    Data = kz_json:from_list([{<<"username">>, <<"user">>}, {<<"password">>, <<"secret">>}]),
    Response = cf_nomorobo:nomorobo_req(URL, Data),
    Requests = kz_tls_test_util:requests(Server),
    kz_tls_test_util:stop_server(Server),
    {Response, Requests}.
