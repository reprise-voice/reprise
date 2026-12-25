%%%-----------------------------------------------------------------------------
%%% @doc Carrier requests carry API credentials and customers' addresses, so
%%% they must only ever go to a server that proves it is the carrier.
%%%
%%% Each carrier's own HTTP options are used against local TLS servers, with a
%%% throwaway CA loaded in place of the system's bundle.
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_carrier_tls_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").

-define(HOST, "localhost").
-define(OTHER_HOST, "carrier.example.com").

%%------------------------------------------------------------------------------
%% @doc What every carrier module hands to `kz_http'.
%% @end
%%------------------------------------------------------------------------------
carriers() ->
    [{"bandwidth", fun knm_bandwidth:http_options/0}
    ,{"bandwidth2", fun knm_bandwidth2:http_options/0}
    ,{"dash_e911", fun knm_dash_e911:http_options/0}
    ,{"simwood", fun knm_simwood:http_options/0}
    ,{"telnyx", fun knm_telnyx_util:http_options/0}
    ,{"telnyx2", fun knm_telnyx2_util:http_options/0}
    ,{"voip_innovations", fun knm_voip_innovations:http_options/0}
    ,{"voxbone", fun knm_voxbone_util:default_http_options/0}
     %% vitelity, other and bandwidth2's searches pass no `ssl' option
    ,{"no ssl option", fun() -> [] end}
    ].

carrier_tls_test_() ->
    {'setup'
    ,fun setup/0
    ,fun cleanup/1
    ,fun(#{valid := Valid, unknown_ca := UnknownCA, wrong_host := WrongHost}) ->
             [{Name
              ,[{"accepts a valid certificate", ?_test(accepted(Valid, Options()))}
               ,{"refuses an unknown CA", ?_test(refused(UnknownCA, Options(), "Unknown CA"))}
               ,{"refuses another host's certificate"
                ,?_test(refused(WrongHost, Options(), "hostname_check_failed"))
                }
               ]
              }
              || {Name, Options} <- carriers()
             ]
     end
    }.

accepted(Server, Options) ->
    Before = requests(Server),
    ?assertMatch({'ok', 200, _, _}, request(Server, Options)),
    ?assertEqual(Before + 1, requests(Server)).

%% The reason tells a refused certificate from any other failure to connect.
refused(Server, Options, Reason) ->
    Before = requests(Server),
    {'error', {'failed_connect', {'tls_alert', {_, Alert}}}} = request(Server, Options),
    ?assertNotEqual({'nomatch', Alert}, {string:find(Alert, Reason), Alert}),
    ?assertEqual(Before, requests(Server)).

request(#{port := Port}, Options) ->
    URL = "https://" ?HOST ":" ++ integer_to_list(Port) ++ "/",
    kz_http:post(URL, [{"Authorization", "Bearer secret"}], <<"address">>, Options).

%%------------------------------------------------------------------------------
%% Local TLS servers
%%------------------------------------------------------------------------------
setup() ->
    {'ok', _} = application:ensure_all_started('ssl'),
    {'ok', _} = application:ensure_all_started('inets'),

    {CA, Valid} = certificate(?HOST),
    {_UnknownCA, Unknown} = certificate(?HOST),
    {OtherCA, WrongHost} = certificate(?OTHER_HOST),
    trust([CA, OtherCA]),

    #{valid => start_server(Valid)
     ,unknown_ca => start_server(Unknown)
     ,wrong_host => start_server(WrongHost)
     }.

cleanup(Servers) ->
    _ = [begin
             unlink(Pid),
             exit(Pid, 'kill')
         end
         || #{pid := Pid} <- maps:values(Servers)
        ],
    %% the system's bundle is loaded again when next asked for
    public_key:cacerts_clear().

%% @doc A certificate for the host, and the new CA that signed it.
certificate(Host) ->
    SubjectAltName = #'Extension'{extnID = ?'id-ce-subjectAltName'
                                 ,extnValue = [{'dNSName', Host}]
                                 ,critical = 'false'
                                 },
    Opts = [{'digest', 'sha256'}, {'key', {'namedCurve', 'secp256r1'}}],
    #{server_config := ServerConfig
     ,client_config := ClientConfig
     } =
        public_key:pkix_test_data(#{server_chain =>
                                        #{root => Opts
                                         ,intermediates => []
                                         ,peer => [{'extensions', [SubjectAltName]} | Opts]
                                         }
                                   ,client_chain =>
                                        #{root => Opts
                                         ,intermediates => []
                                         ,peer => Opts
                                         }
                                   }),
    [CA | _] = props:get_value('cacerts', ClientConfig),
    {CA, ServerConfig}.

trust(CAs) ->
    File = filename:join(filename:basedir('user_cache', "knm_carrier_tls_tests")
                        ,"cacerts-" ++ os:getpid() ++ ".pem"
                        ),
    'ok' = filelib:ensure_dir(File),
    PEM = public_key:pem_encode([{'Certificate', CA, 'not_encrypted'} || CA <- CAs]),
    'ok' = file:write_file(File, PEM),
    'ok' = public_key:cacerts_load(File),
    'ok' = file:delete(File).

start_server(ServerConfig) ->
    Requests = counters:new(1, []),
    Self = self(),
    Pid = spawn_link(fun() ->
                             {'ok', Listen} = ssl:listen(0, [{'active', 'false'}
                                                            ,{'mode', 'binary'}
                                                            ,{'log_level', 'none'}
                                                             | ServerConfig
                                                            ]),
                             {'ok', {_, Port}} = ssl:sockname(Listen),
                             Self ! {self(), Port},
                             serve(Listen, Requests)
                     end),
    receive {Pid, Port} -> #{pid => Pid, port => Port, requests => Requests}
    after 5000 -> error('no_server')
    end.

serve(Listen, Requests) ->
    {'ok', Accepted} = ssl:transport_accept(Listen),
    _ = case ssl:handshake(Accepted, 5000) of
            {'ok', Socket} -> answer(Socket, Requests);
            {'error', _Refused} -> 'ok'
        end,
    serve(Listen, Requests).

answer(Socket, Requests) ->
    case ssl:recv(Socket, 0, 5000) of
        {'ok', _Request} ->
            counters:add(Requests, 1, 1),
            'ok' = ssl:send(Socket, <<"HTTP/1.1 200 OK\r\n"
                                      "Content-Length: 2\r\n"
                                      "Connection: close\r\n\r\n"
                                      "ok"
                                    >>);
        {'error', _} -> 'ok'
    end,
    ssl:close(Socket).

requests(#{requests := Requests}) ->
    counters:get(Requests, 1).
