%%%-----------------------------------------------------------------------------
%%% @doc The relay gets the emails and its password, so with TLS on it must have
%%% a valid certificate. Emails are sent with `gen_smtp' to a local relay.
%%% @end
%%%-----------------------------------------------------------------------------
-module(teletype_smtp_tls_tests).

-include_lib("eunit/include/eunit.hrl").

-define(TIMEOUT_MS, 5000).

certificate_test_() ->
    {'setup'
    ,fun() ->
             {'ok', _} = application:ensure_all_started('gen_smtp'),
             kz_tls_test_util:setup()
     end
    ,fun kz_tls_test_util:cleanup/1
    ,fun(Certificates) ->
             [{lists:flatten(io_lib:format("~s to ~s", [Mode, Relay]))
              ,mode_tests(Mode, Relay, maps:get(Valid, Certificates), Certificates)
              }
              || Mode <- ['use_ssl', 'always', 'if_available'],
                 {Relay, Valid} <- [{"localhost", 'valid'}, {"127.0.0.1", 'valid_ip'}]
             ]
     end
    }.

mode_tests(Mode, Relay, Valid, #{'unknown_ca' := UnknownCA, 'wrong_host' := WrongHost}) ->
    Delivered = ['password_over_tls', 'email_over_tls'],
    [{"accepts a valid certificate"
     ,?_assertEqual({'sent', Delivered}, send(Mode, Relay, Valid, 'true'))
     }
    ,{"refuses an unknown CA"
     ,?_assertEqual({'not_sent', []}, send(Mode, Relay, UnknownCA, 'true'))
     }
    ,{"refuses another host's certificate"
     ,?_assertEqual({'not_sent', []}, send(Mode, Relay, WrongHost, 'true'))
     }
    ,{"accepts any certificate with verify_certificate off"
     ,[?_assertEqual({'sent', Delivered}, send(Mode, Relay, UnknownCA, 'false'))
      ,?_assertEqual({'sent', Delivered}, send(Mode, Relay, WrongHost, 'false'))
      ]
     }
    ].

no_tls_test() ->
    ?assertEqual([], teletype_util:smtp_tls_options("localhost", 'never', 'false', 'true')).

%% Whether the email was sent, and what the relay got to see.
send(Mode, Relay, Certificate, VerifyCert) ->
    {TLS, SSL} = case Mode of
                     'use_ssl' -> {'never', 'true'};
                     _ -> {Mode, 'false'}
                 end,
    {Pid, Port} = start_relay(SSL, Certificate),
    Options = [{'relay', Relay}
              ,{'port', Port}
              ,{'no_mx_lookups', 'true'}
              ,{'username', "user"}
              ,{'password', "secret"}
              ,{'auth', 'always'}
              ,{'tls', TLS}
              ,{'retries', 1}
               | teletype_util:smtp_tls_options(Relay, TLS, SSL, VerifyCert)
              ],
    Email = {<<"from@example.com">>, [<<"to@example.com">>], <<"Subject: test\r\n\r\ntest\r\n">>},
    Result = case gen_smtp_client:send_blocking(Email, Options) of
                 Receipt when is_binary(Receipt) -> 'sent';
                 {'error', _, _} -> 'not_sent'
             end,
    unlink(Pid),
    exit(Pid, 'kill'),
    {Result, seen(Pid)}.

seen(Pid) ->
    receive {Pid, 'saw', What} -> [What | seen(Pid)]
    after 0 -> []
    end.

%%------------------------------------------------------------------------------
%% A relay that takes any password and any email
%%------------------------------------------------------------------------------
start_relay(SSL, Certificate) ->
    Test = self(),
    Pid = spawn_link(fun() ->
                             {'ok', Listen} = gen_tcp:listen(0, [{'ip', {127, 0, 0, 1}} | socket_options()]),
                             {'ok', Port} = inet:port(Listen),
                             Test ! {self(), 'port', Port},
                             accept(Listen, SSL, Certificate, Test)
                     end),
    receive {Pid, 'port', Port} -> {Pid, Port}
    after ?TIMEOUT_MS -> error('no_relay')
    end.

socket_options() ->
    ['binary', {'packet', 'line'}, {'active', 'false'}].

accept(Listen, SSL, Certificate, Test) ->
    {'ok', Socket} = gen_tcp:accept(Listen),
    _ = case SSL of
            'false' -> greet(Socket, Certificate, Test);
            'true' ->
                with_tls(Socket, Certificate, fun(TLSSocket) -> greet(TLSSocket, Certificate, Test) end)
        end,
    accept(Listen, SSL, Certificate, Test).

greet(Socket, Certificate, Test) ->
    reply(Socket, "220 relay"),
    commands(Socket, Certificate, Test).

with_tls(Socket, Certificate, Fun) ->
    'ok' = inet:setopts(Socket, [{'packet', 'raw'}]),
    Options = socket_options() ++ [{'log_level', 'none'} | Certificate],
    case ssl:handshake(Socket, Options, ?TIMEOUT_MS) of
        {'ok', TLSSocket} -> Fun(TLSSocket);
        {'error', _Refused} -> 'ok'
    end.

commands(Socket, Certificate, Test) ->
    case read(Socket) of
        {'ok', <<"EHLO", _/binary>>} ->
            reply(Socket, "250-relay"),
            _ = [reply(Socket, "250-STARTTLS") || is_port(Socket)],
            reply(Socket, "250 AUTH PLAIN"),
            commands(Socket, Certificate, Test);
        {'ok', <<"STARTTLS", _/binary>>} ->
            reply(Socket, "220 go ahead"),
            with_tls(Socket, Certificate, fun(TLSSocket) -> commands(TLSSocket, Certificate, Test) end);
        {'ok', <<"AUTH", _/binary>>} ->
            Test ! {self(), 'saw', saw(Socket, 'password_over_tls', 'password_in_the_clear')},
            reply(Socket, "235 ok"),
            commands(Socket, Certificate, Test);
        {'ok', <<"DATA", _/binary>>} ->
            reply(Socket, "354 go ahead"),
            read_email(Socket),
            Test ! {self(), 'saw', saw(Socket, 'email_over_tls', 'email_in_the_clear')},
            reply(Socket, "250 queued"),
            commands(Socket, Certificate, Test);
        {'ok', <<"QUIT", _/binary>>} -> reply(Socket, "221 bye");
        {'ok', _} ->
            reply(Socket, "250 ok"),
            commands(Socket, Certificate, Test);
        {'error', _} -> 'ok'
    end.

saw(Socket, _OverTLS, InTheClear) when is_port(Socket) -> InTheClear;
saw(_TLSSocket, OverTLS, _InTheClear) -> OverTLS.

read_email(Socket) ->
    case read(Socket) of
        {'ok', <<".\r\n">>} -> 'ok';
        {'ok', _} -> read_email(Socket)
    end.

read(Socket) when is_port(Socket) -> gen_tcp:recv(Socket, 0, ?TIMEOUT_MS);
read(TLSSocket) -> ssl:recv(TLSSocket, 0, ?TIMEOUT_MS).

reply(Socket, Line) when is_port(Socket) -> gen_tcp:send(Socket, [Line, "\r\n"]);
reply(TLSSocket, Line) -> ssl:send(TLSSocket, [Line, "\r\n"]).
