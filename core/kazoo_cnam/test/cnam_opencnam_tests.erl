%%%-----------------------------------------------------------------------------
%%% @doc Lookups carry the API credentials and callers' numbers, so they must
%%% only go to a server with a valid certificate.
%%% @end
%%%-----------------------------------------------------------------------------
-module(cnam_opencnam_tests).

-include_lib("eunit/include/eunit.hrl").

certificate_test_() ->
    {'setup'
    ,fun kz_tls_test_util:setup/0
    ,fun kz_tls_test_util:cleanup/1
    ,fun(#{'valid' := Valid, 'unknown_ca' := UnknownCA, 'wrong_host' := WrongHost}) ->
             [{"accepts a valid certificate"
              ,?_assertMatch({{'ok', 200, _, _}, 1}, lookup(Valid))
              }
             ,{"refuses an unknown CA"
              ,?_assertMatch({{'error', {'failed_connect', {'tls_alert', {'unknown_ca', _}}}}, 0}
                            ,lookup(UnknownCA)
                            )
              }
             ,{"refuses another host's certificate"
              ,fun() ->
                       {{'error', {'failed_connect', {'tls_alert', {_, Alert}}}}, 0} = lookup(WrongHost),
                       ?assertNotEqual('nomatch', string:find(Alert, "hostname_check_failed"))
               end
              }
             ]
     end
    }.

%% A lookup that crashes keeps the call waiting for its time limit.
no_ca_bundle_test_() ->
    {'setup'
    ,fun() ->
             meck:new(['kapps_config', 'cnam'], ['passthrough']),
             meck:expect('kapps_config', 'get_binary', fun(_, _, Default) -> Default end),
             meck:expect('kapps_config', 'get_integer', fun(_, _, Default) -> Default end),
             meck:expect('cnam', 'render', fun(_, _) -> {'ok', <<"https://localhost:1/">>} end),
             public_key:cacerts_clear(),
             application:set_env('public_key', 'cacerts_path', "/does/not/exist")
     end
    ,fun(_) ->
             application:unset_env('public_key', 'cacerts_path'),
             meck:unload()
     end
    ,?_assertEqual('undefined', cnam_opencnam:request(<<"+14155550100">>, kz_json:new()))
    }.

%% The answer, and how many requests the server got to see.
lookup(ServerConfig) ->
    #{'port' := Port} = Server = kz_tls_test_util:start_https_server(ServerConfig),
    URL = "https://localhost:" ++ integer_to_list(Port) ++ "/v2/phone/+14155550100",
    Response = kz_http:get(URL, [], cnam_opencnam:get_http_options(URL)),
    Requests = kz_tls_test_util:requests(Server),
    kz_tls_test_util:stop_server(Server),
    {Response, Requests}.
