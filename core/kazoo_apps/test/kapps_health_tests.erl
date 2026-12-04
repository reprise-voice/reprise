%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc The health listener: what makes a node ready, and the two routes as
%%% the kubelet sees them.
%%%
%%% The applications the checks look at are real ones this module defines and
%%% starts (it is their callback module and their top supervisor), so "started"
%%% is the application controller's answer, not a mock's. The broker and the
%%% list of applications kapps_controller chose are mocked.
%%% @end
%%%-----------------------------------------------------------------------------
-module(kapps_health_tests).

-include_lib("eunit/include/eunit.hrl").

%% the test applications' callbacks
-export([start/2, stop/1, init/1]).
%% readiness checks the test applications name
-export([check_ok/0, check_error/0, check_error_term/0, check_odd/0
        ,check_crash/0, check_hang/0
        ]).

-define(APP_A, 'kapps_health_test_a').
-define(APP_B, 'kapps_health_test_b').
%% an application whose start waits to be told to finish
-define(APP_SLOW, 'kapps_health_test_slow').
-define(SLOW_STARTER, 'kapps_health_test_slow_starter').
-define(PORT_ENV, "KAZOO_HEALTH_PORT").

%%%=============================================================================
%%% port
%%%=============================================================================

port_test_() ->
    {'foreach'
    ,fun() -> os:getenv(?PORT_ENV) end
    ,fun restore_port_env/1
    ,[?_assertEqual(8090, with_port_env('false'))
     ,?_assertEqual(8090, with_port_env(""))
     ,?_assertEqual(9123, with_port_env("9123"))
     ,?_assertEqual(9123, with_port_env(" 9123\n"))
     ,?_assertEqual('disabled', with_port_env("0"))
     ,?_assertEqual({'error', "http"}, with_port_env("http"))
     ,?_assertEqual({'error', "70000"}, with_port_env("70000"))
     ,?_assertEqual({'error', "-1"}, with_port_env("-1"))
     ]
    }.

with_port_env('false') ->
    os:unsetenv(?PORT_ENV),
    kapps_health:port();
with_port_env(Value) ->
    os:putenv(?PORT_ENV, Value),
    kapps_health:port().

restore_port_env('false') -> os:unsetenv(?PORT_ENV);
restore_port_env(Value) -> os:putenv(?PORT_ENV, Value).

%%%=============================================================================
%%% readiness
%%%=============================================================================

ready_test_() ->
    {'foreach'
    ,fun setup_apps/0
    ,fun cleanup_apps/1
    ,[fun all_started/1
     ,fun broker_down/1
     ,fun app_loaded_not_started/1
     ,fun app_still_starting/1
     ,fun apps_not_chosen_yet/1
     ,fun no_apps_configured/1
     ,fun app_stopped/1
     ,fun ready_check_passes/1
     ,fun ready_check_fails/1
     ,fun ready_check_fails_with_a_term/1
     ,fun ready_check_returns_nonsense/1
     ,fun ready_check_malformed/1
     ,fun ready_check_crashes/1
     ,fun ready_check_hangs/1
     ,fun reasons_are_all_listed/1
     ]
    }.

setup_apps() ->
    meck:new('kz_amqp_connections', ['non_strict', 'no_link']),
    meck:new('kapps_controller', ['passthrough', 'no_link']),
    meck:expect('kz_amqp_connections', 'is_available', fun() -> 'true' end),
    configure([?APP_A, ?APP_B]),
    'ok' = load_app(?APP_A),
    'ok' = load_app(?APP_B),
    'ok' = application:start(?APP_A),
    'ok' = application:start(?APP_B),
    'ok'.

cleanup_apps(_) ->
    _ = [begin
             _ = application:stop(App),
             application:unload(App)
         end
         || App <- [?APP_A, ?APP_B, ?APP_SLOW]
        ],
    meck:unload().

configure(Apps) ->
    meck:expect('kapps_controller', 'configured_kapps', fun() -> Apps end).

load_app(App) ->
    load_app(App, 'now').

load_app(App, When) ->
    application:load({'application', App
                     ,[{'description', "kapps_health test application"}
                      ,{'vsn', "1"}
                      ,{'modules', []}
                      ,{'registered', []}
                      ,{'applications', ['kernel', 'stdlib']}
                      ,{'mod', {?MODULE, When}}
                      ]
                     }).

all_started(_) ->
    ?_assertEqual('ok', kapps_health:ready()).

broker_down(_) ->
    meck:expect('kz_amqp_connections', 'is_available', fun() -> 'false' end),
    ?_assertEqual({'error', [<<"broker: not connected">>]}, kapps_health:ready()).

app_loaded_not_started(_) ->
    'ok' = application:stop(?APP_B),
    ?_assertEqual({'error', [<<"kapps_health_test_b: not started">>]}, kapps_health:ready()).

%% A probe while an application's start is still running reports it as not
%% started and leaves the start alone. Asking the application master of a
%% start in progress for its supervisor crashes the master, and the start
%% never returns.
app_still_starting(_) ->
    configure([?APP_A, ?APP_B, ?APP_SLOW]),
    'ok' = load_app(?APP_SLOW, 'when_told'),
    Self = self(),
    _ = spawn(fun() -> Self ! {'slow_started', application:start(?APP_SLOW)} end),
    Starter = wait_for_registered(?SLOW_STARTER, 100),
    DuringStart = kapps_health:ready(),
    Starter ! 'finish',
    Started = receive {'slow_started', Result} -> Result after 5000 -> 'start_never_returned' end,
    [?_assertEqual({'error', [<<"kapps_health_test_slow: not started">>]}, DuringStart)
    ,?_assertEqual('ok', Started)
    ,?_assertEqual('ok', kapps_health:ready())
    ].

apps_not_chosen_yet(_) ->
    configure('undefined'),
    ?_assertEqual({'error', [<<"kapps_controller: applications not chosen yet">>]}
                 ,kapps_health:ready()
                 ).

%% KAZOO_APPS set but empty starts nothing, which is not a node that can work.
no_apps_configured(_) ->
    configure([]),
    ?_assertEqual({'error', [<<"kapps_controller: no applications configured">>]}
                 ,kapps_health:ready()
                 ).

%% An application whose top supervisor went away is no longer started.
app_stopped(_) ->
    Sup = top_supervisor(?APP_A),
    Ref = erlang:monitor('process', Sup),
    exit(Sup, 'kill'),
    receive {'DOWN', Ref, 'process', Sup, _} -> 'ok' end,
    wait_until_stopped(?APP_A, 50),
    ?_assertEqual({'error', [<<"kapps_health_test_a: not started">>]}, kapps_health:ready()).

ready_check_passes(_) ->
    'ok' = application:set_env(?APP_A, 'ready_check', {?MODULE, 'check_ok'}),
    ?_assertEqual('ok', kapps_health:ready()).

ready_check_fails(_) ->
    'ok' = application:set_env(?APP_A, 'ready_check', {?MODULE, 'check_error'}),
    ?_assertEqual({'error', [<<"kapps_health_test_a: no media server connected">>]}
                 ,kapps_health:ready()
                 ).

ready_check_fails_with_a_term(_) ->
    'ok' = application:set_env(?APP_A, 'ready_check', {?MODULE, 'check_error_term'}),
    ?_assertEqual({'error', [<<"kapps_health_test_a: {timeout,fs_nodes}">>]}
                 ,kapps_health:ready()
                 ).

ready_check_returns_nonsense(_) ->
    'ok' = application:set_env(?APP_A, 'ready_check', {?MODULE, 'check_odd'}),
    ?_assertEqual({'error', [<<"kapps_health_test_a: readiness check failed">>]}
                 ,kapps_health:ready()
                 ).

%% A malformed setting costs its application a line, not the other reasons.
ready_check_malformed(_) ->
    meck:expect('kz_amqp_connections', 'is_available', fun() -> 'false' end),
    'ok' = application:set_env(?APP_A, 'ready_check', {?MODULE, 'check_ok', []}),
    ?_assertEqual({'error', [<<"broker: not connected">>
                            ,<<"kapps_health_test_a: invalid ready_check">>
                            ]}
                 ,kapps_health:ready()
                 ).

ready_check_crashes(_) ->
    'ok' = application:set_env(?APP_A, 'ready_check', {?MODULE, 'check_crash'}),
    ?_assertEqual({'error', [<<"kapps_health_test_a: readiness check failed">>]}
                 ,kapps_health:ready()
                 ).

ready_check_hangs(_) ->
    'ok' = application:set_env(?APP_A, 'ready_check', {?MODULE, 'check_hang'}),
    ?_assertEqual({'error', [<<"readiness checks timed out">>]}, kapps_health:ready(200)).

%% A check runs only for an application that has started: one not started is
%% reported as that, once.
reasons_are_all_listed(_) ->
    meck:expect('kz_amqp_connections', 'is_available', fun() -> 'false' end),
    'ok' = application:set_env(?APP_A, 'ready_check', {?MODULE, 'check_error'}),
    'ok' = application:set_env(?APP_B, 'ready_check', {?MODULE, 'check_error'}),
    'ok' = application:stop(?APP_B),
    ?_assertEqual({'error', [<<"broker: not connected">>
                            ,<<"kapps_health_test_a: no media server connected">>
                            ,<<"kapps_health_test_b: not started">>
                            ]}
                 ,kapps_health:ready()
                 ).

top_supervisor(App) ->
    {Sup, ?MODULE} = application_master:get_child(application_controller:get_master(App)),
    Sup.

wait_for_registered(Name, 0) -> erlang:error({'never_registered', Name});
wait_for_registered(Name, Tries) ->
    case whereis(Name) of
        'undefined' ->
            timer:sleep(10),
            wait_for_registered(Name, Tries - 1);
        Pid -> Pid
    end.

wait_until_stopped(_App, 0) -> erlang:error('still_running');
wait_until_stopped(App, Tries) ->
    case lists:keymember(App, 1, application:which_applications()) of
        'false' -> 'ok';
        'true' ->
            timer:sleep(10),
            wait_until_stopped(App, Tries - 1)
    end.

%%%=============================================================================
%%% the listener
%%%=============================================================================

http_test_() ->
    {'setup'
    ,fun setup_listener/0
    ,fun cleanup_listener/1
    ,fun(Port) ->
             [{"/live answers 200 with the broker down"
              ,?_assertMatch({200, "ok\n"}, http_get(Port, "/live"))
              }
             ,{"/ready answers 503 with its reasons"
              ,?_assertMatch({503, "broker: not connected\nkapps_health_test_a: not started\n"}
                            ,http_get(Port, "/ready")
                            )
              }
             ,{"HEAD /ready answers the status without a body"
              ,?_assertMatch({503, ""}, request('head', Port, "/ready"))
              }
             ,{"/ready answers 200 once the node is ready"
              ,?_assertMatch({200, "ok\n"}, ready_get(Port))
              }
             ,{"/live answers on IPv6 too, where the host has it"
              ,?_assertMatch({200, "ok\n"}, live_over_ipv6(Port))
              }
             ,{"anything but GET and HEAD is refused"
              ,?_assertMatch({405, _}, request('post', Port, "/live"))
              }
             ,{"other paths are not found"
              ,?_assertMatch({404, _}, http_get(Port, "/"))
              }
             ]
     end
    }.

setup_listener() ->
    {'ok', _} = application:ensure_all_started('cowboy'),
    {'ok', _} = application:ensure_all_started('inets'),
    meck:new('kz_amqp_connections', ['non_strict', 'no_link']),
    meck:new('kapps_controller', ['passthrough', 'no_link']),
    meck:expect('kz_amqp_connections', 'is_available', fun() -> 'false' end),
    configure([?APP_A]),
    Port = free_port(),
    Previous = os:getenv(?PORT_ENV),
    os:putenv(?PORT_ENV, integer_to_list(Port)),
    'ignore' = kapps_health:start_link(),
    restore_port_env(Previous),
    Port.

cleanup_listener(_Port) ->
    'ok' = kapps_health:stop(),
    _ = application:stop(?APP_A),
    _ = application:unload(?APP_A),
    meck:unload().

%% The node becomes ready: the broker connects and the application starts.
ready_get(Port) ->
    meck:expect('kz_amqp_connections', 'is_available', fun() -> 'true' end),
    'ok' = load_app(?APP_A),
    'ok' = application:start(?APP_A),
    http_get(Port, "/ready").

%% Hosts without an IPv6 loopback (some containers) listen on IPv4 alone.
live_over_ipv6(Port) ->
    case has_ipv6_loopback() of
        'true' -> get_over_ipv6(Port, "/live");
        'false' -> {200, "ok\n"}
    end.

get_over_ipv6(Port, Path) ->
    {'ok', Socket} = gen_tcp:connect({0, 0, 0, 0, 0, 0, 0, 1}, Port, ['binary', {'active', 'false'}], 5000),
    'ok' = gen_tcp:send(Socket, ["GET ", Path, " HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n\r\n"]),
    Response = recv_all(Socket, <<>>),
    [StatusLine, Rest] = binary:split(Response, <<"\r\n">>),
    [_Headers, Body] = binary:split(Rest, <<"\r\n\r\n">>),
    [_Version, Status | _] = binary:split(StatusLine, <<" ">>, ['global']),
    {binary_to_integer(Status), binary_to_list(Body)}.

recv_all(Socket, Acc) ->
    case gen_tcp:recv(Socket, 0, 5000) of
        {'ok', Data} -> recv_all(Socket, <<Acc/binary, Data/binary>>);
        {'error', 'closed'} -> Acc
    end.

has_ipv6_loopback() ->
    {'ok', Interfaces} = inet:getifaddrs(),
    lists:any(fun({_Name, Opts}) -> lists:member({'addr', {0, 0, 0, 0, 0, 0, 0, 1}}, Opts) end
             ,Interfaces
             ).

http_get(Port, Path) ->
    request('get', Port, Path).

request(Method, Port, Path) ->
    URL = "http://127.0.0.1:" ++ integer_to_list(Port) ++ Path,
    Request = case Method of
                  'post' -> {URL, [], "text/plain", ""};
                  _ -> {URL, []}
              end,
    {'ok', {{_, Status, _}, _Headers, Body}} = httpc:request(Method, Request, [{'timeout', 5000}], []),
    {Status, Body}.

free_port() ->
    {'ok', Socket} = gen_tcp:listen(0, []),
    {'ok', Port} = inet:port(Socket),
    'ok' = gen_tcp:close(Socket),
    Port.

%%%=============================================================================
%%% callbacks
%%%=============================================================================

-spec start(application:start_type(), 'now' | 'when_told') -> {'ok', pid()}.
start(_Type, 'now') ->
    supervisor:start_link(?MODULE, []);
start(_Type, 'when_told') ->
    'true' = register(?SLOW_STARTER, self()),
    receive 'finish' -> 'ok' end,
    'true' = unregister(?SLOW_STARTER),
    supervisor:start_link(?MODULE, []).

-spec stop(any()) -> 'ok'.
stop(_State) -> 'ok'.

-spec init(any()) -> {'ok', {supervisor:sup_flags(), []}}.
init([]) ->
    {'ok', {#{}, []}}.

check_ok() -> 'ok'.
check_error() -> {'error', <<"no media server connected">>}.
check_error_term() -> {'error', {'timeout', 'fs_nodes'}}.
check_odd() -> 'true'.
check_crash() -> erlang:error('boom').
check_hang() -> timer:sleep('infinity').
