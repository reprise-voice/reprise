%%%-----------------------------------------------------------------------------
%%% @doc Local TLS servers for tests of clients that must check certificates.
%%%
%%% `setup/0' makes the certificates and loads a throwaway CA in place of the
%%% system's bundle, so a client is tested with the options it really uses.
%%% @end
%%%-----------------------------------------------------------------------------
-module(kz_tls_test_util).

-export([setup/0, cleanup/1
        ,start_https_server/1, stop_server/1
        ,requests/1
        ]).

-include_lib("public_key/include/public_key.hrl").

-export_type([certificates/0, server/0]).

%% Options for a TLS server. A client must accept `valid' on `localhost' and
%% `valid_ip' on 127.0.0.1. It must refuse the others, because it does not know
%% the CA or because the certificate names another host.
-type certificates() :: #{'valid' := [ssl:tls_server_option()]
                         ,'valid_ip' := [ssl:tls_server_option()]
                         ,'unknown_ca' := [ssl:tls_server_option()]
                         ,'wrong_host' := [ssl:tls_server_option()]
                         }.

-type server() :: #{'pid' := pid()
                   ,'port' := inet:port_number()
                   ,'requests' := counters:counters_ref()
                   }.

-define(HOST, "localhost").
-define(IP, {127, 0, 0, 1}).
-define(OTHER_HOST, "other.example.com").

-spec setup() -> certificates().
setup() ->
    {'ok', _} = application:ensure_all_started('ssl'),
    {'ok', _} = application:ensure_all_started('inets'),

    Host = {'dNSName', ?HOST},
    IP = {'iPAddress', list_to_binary(tuple_to_list(?IP))},
    {HostCAs, Valid} = certificate([Host]),
    {IPCAs, ValidIP} = certificate([IP]),
    {_UnknownCAs, Unknown} = certificate([Host, IP]),
    {OtherCAs, WrongHost} = certificate([{'dNSName', ?OTHER_HOST}]),
    trust(HostCAs ++ IPCAs ++ OtherCAs),

    #{'valid' => Valid
     ,'valid_ip' => ValidIP
     ,'unknown_ca' => Unknown
     ,'wrong_host' => WrongHost
     }.

%% @doc The system's bundle is loaded again when it is next asked for.
-spec cleanup(any()) -> boolean().
cleanup(_) -> public_key:cacerts_clear().

%% A certificate for the names behind an intermediate CA, as public CAs issue
%% them, and the root CAs a client needs to trust.
certificate(Names) ->
    SubjectAltName = #'Extension'{extnID = ?'id-ce-subjectAltName'
                                 ,extnValue = Names
                                 ,critical = 'false'
                                 },
    Opts = [{'digest', 'sha256'}, {'key', {'namedCurve', 'secp256r1'}}],
    Chain = #{'root' => Opts, 'intermediates' => [Opts], 'peer' => Opts},
    #{'server_config' := ServerConfig
     ,'client_config' := ClientConfig
     } =
        public_key:pkix_test_data(#{'server_chain' => Chain#{'peer' => [{'extensions', [SubjectAltName]} | Opts]}
                                   ,'client_chain' => Chain
                                   }),
    Roots = [CA || CA <- props:get_value('cacerts', ClientConfig)
                       ,public_key:pkix_is_self_signed(CA)
            ],
    {Roots, ServerConfig}.

trust(CAs) ->
    File = filename:join(filename:basedir('user_cache', "kz_tls_test_util")
                        ,"cacerts-" ++ os:getpid() ++ ".pem"
                        ),
    'ok' = filelib:ensure_dir(File),
    PEM = public_key:pem_encode([{'Certificate', CA, 'not_encrypted'} || CA <- CAs]),
    'ok' = file:write_file(File, PEM),
    'ok' = public_key:cacerts_load(File),
    'ok' = file:delete(File).

%% @doc Answers every request with a 200.
-spec start_https_server([ssl:tls_server_option()]) -> server().
start_https_server(ServerConfig) ->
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
    receive {Pid, Port} -> #{'pid' => Pid, 'port' => Port, 'requests' => Requests}
    after 5000 -> error('no_server')
    end.

-spec stop_server(server()) -> 'true'.
stop_server(#{'pid' := Pid}) ->
    unlink(Pid),
    exit(Pid, 'kill').

%% @doc How many requests got through to the server.
-spec requests(server()) -> non_neg_integer().
requests(#{'requests' := Requests}) ->
    counters:get(Requests, 1).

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
