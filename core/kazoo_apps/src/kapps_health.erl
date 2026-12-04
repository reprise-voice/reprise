%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc The node's health listener: plain HTTP on a fixed port, for the
%%% orchestrator's probes.
%%%
%%% `GET /live' answers 200 whenever the node can answer at all. It checks
%%% nothing the node depends on: a liveness check on the broker would restart
%%% every node at once when the broker restarts.
%%%
%%% `GET /ready' answers 200 when the node can take work and 503 otherwise,
%%% with one line per reason in the body:
%%% <ul>
%%% <li>the AMQP broker connection is up;</li>
%%% <li>`kapps_controller' has chosen the applications to start (`KAZOO_APPS'
%%% or its fallbacks), the list is not empty, and every one of them has
%%% started: its start has returned and its top supervisor is alive. Started,
%%% not healthy: an application that runs but reports trouble does not make
%%% the node unready;</li>
%%% <li>each of those applications that names a readiness check in its
%%% environment, as `{ready_check, {Module, Function}}', passes it.
%%% `Module:Function()' returns `ok' or `{error, Reason}'. ecallmgr uses it to
%%% require a connected media server.</li>
%%% </ul>
%%%
%%% The checks run under a deadline, so a busy process the checks call into
%%% turns into a 503, not a probe that hangs.
%%%
%%% The port is 8090, or `KAZOO_HEALTH_PORT'; `KAZOO_HEALTH_PORT=0' turns the
%%% listener off. Two nodes on one host need a port each. It listens on every
%%% address, IPv6 and IPv4 where the host has IPv6 and IPv4 alone where it has
%%% not, since the kubelet probes the pod's address.
%%%
%%% This replaces probing with `kazoo ping': every run of `rel/nodetool' visits
%%% the node under a new name, and the node keeps each name as an atom for good.
%%% @end
%%%-----------------------------------------------------------------------------
-module(kapps_health).

-export([start_link/0
        ,stop/0
        ,port/0
        ,ready/0, ready/1
        ]).

%% cowboy handler
-export([init/2]).

-include("kazoo_apps.hrl").

-define(LISTENER, ?MODULE).
-define(DEFAULT_PORT, 8090).
-define(PORT_ENV, "KAZOO_HEALTH_PORT").
-define(READY_CHECK_KEY, 'ready_check').
%% under the probes' own timeout, so the answer is a 503 and not a timeout
-define(READY_DEADLINE_MS, 4 * ?MILLISECONDS_IN_SECOND).

-type route() :: 'live' | 'ready'.
-type result() :: 'ok' | {'error', [kz_term:ne_binary()]}.
-export_type([result/0]).

%%%=============================================================================
%%% API
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc Starts the listener for kazoo_apps' supervisor. The listener itself is
%% supervised by ranch, so this returns `ignore'. A port that cannot be bound
%% is logged and leaves the node running without the listener: its probes
%% fail, which is how it is noticed.
%% @end
%%------------------------------------------------------------------------------
-spec start_link() -> 'ignore'.
start_link() ->
    _ = case port() of
            'disabled' ->
                lager:notice("health listener disabled (~s=0)", [?PORT_ENV]);
            {'error', Value} ->
                lager:error("health listener not started: ~s=~s is not a port", [?PORT_ENV, Value]);
            Port ->
                start_listener(Port)
        end,
    'ignore'.

-spec stop() -> 'ok' | {'error', 'not_found'}.
stop() ->
    cowboy:stop_listener(?LISTENER).

%%------------------------------------------------------------------------------
%% @doc The port the listener uses, from `KAZOO_HEALTH_PORT' or the default.
%% @end
%%------------------------------------------------------------------------------
-spec port() -> inet:port_number() | 'disabled' | {'error', string()}.
port() ->
    case os:getenv(?PORT_ENV) of
        'false' -> ?DEFAULT_PORT;
        "" -> ?DEFAULT_PORT;
        Value -> parse_port(string:trim(Value))
    end.

-spec parse_port(string()) -> inet:port_number() | 'disabled' | {'error', string()}.
parse_port(Value) ->
    try list_to_integer(Value) of
        0 -> 'disabled';
        Port when Port > 0, Port < 65536 -> Port;
        _ -> {'error', Value}
    catch
        'error':'badarg' -> {'error', Value}
    end.

%%------------------------------------------------------------------------------
%% @doc Whether the node can take work; see the module documentation.
%% @end
%%------------------------------------------------------------------------------
-spec ready() -> result().
ready() ->
    ready(?READY_DEADLINE_MS).

-spec ready(timeout()) -> result().
ready(Deadline) ->
    {Pid, Ref} = erlang:spawn_monitor(fun() -> exit({'checked', checks()}) end),
    receive
        {'DOWN', Ref, 'process', Pid, {'checked', Result}} -> Result;
        {'DOWN', Ref, 'process', Pid, _Reason} ->
            lager:info("readiness checks crashed: ~p", [_Reason]),
            {'error', [<<"readiness checks crashed">>]}
    after Deadline ->
            exit(Pid, 'kill'),
            erlang:demonitor(Ref, ['flush']),
            {'error', [<<"readiness checks timed out">>]}
    end.

%%%=============================================================================
%%% cowboy handler
%%%=============================================================================

-spec init(cowboy_req:req(), route()) -> {'ok', cowboy_req:req(), route()}.
init(Req, Route) ->
    case cowboy_req:method(Req) of
        <<"GET">> -> {'ok', respond(check(Route), Req), Route};
        <<"HEAD">> -> {'ok', respond(check(Route), Req), Route};
        _Method ->
            {'ok', cowboy_req:reply(405, #{<<"allow">> => <<"GET, HEAD">>}, Req), Route}
    end.

-spec check(route()) -> result().
check('live') -> 'ok';
check('ready') -> ready().

-spec respond(result(), cowboy_req:req()) -> cowboy_req:req().
respond('ok', Req) ->
    reply(200, <<"ok\n">>, Req);
respond({'error', Reasons}, Req) ->
    reply(503, [[Reason, $\n] || Reason <- Reasons], Req).

reply(Status, Body, Req) ->
    Headers = #{<<"content-type">> => <<"text/plain; charset=utf-8">>
               ,<<"cache-control">> => <<"no-store">>
               },
    cowboy_req:reply(Status, Headers, Body, Req).

%%%=============================================================================
%%% Internal functions
%%%=============================================================================

%% IPv6 and IPv4 on one socket first; IPv4 alone where the host has no IPv6.
%% A port in use or refused is the same on either, so that is not retried.
-spec start_listener(inet:port_number()) -> 'ok' | {'error', any()}.
start_listener(Port) ->
    case start_listener(Port, ['inet6', {'ipv6_v6only', 'false'}]) of
        {'error', Reason} when Reason =/= 'eaddrinuse', Reason =/= 'eacces' ->
            lager:info("health listener has no IPv6 (~p), listening on IPv4", [Reason]),
            start_listener(Port, ['inet']);
        Result -> Result
    end.

-spec start_listener(inet:port_number(), list()) -> 'ok' | {'error', any()}.
start_listener(Port, Family) ->
    Dispatch = cowboy_router:compile([{'_', [{<<"/live">>, ?MODULE, 'live'}
                                            ,{<<"/ready">>, ?MODULE, 'ready'}
                                            ]}
                                     ]),
    TransportOpts = #{'socket_opts' => Family ++ [{'port', Port}]
                     ,'num_acceptors' => 2
                     ,'max_connections' => 64
                     },
    ProtocolOpts = #{'env' => #{'dispatch' => Dispatch}
                    ,'idle_timeout' => 10 * ?MILLISECONDS_IN_SECOND
                    ,'request_timeout' => 5 * ?MILLISECONDS_IN_SECOND
                    },
    case cowboy:start_clear(?LISTENER, TransportOpts, ProtocolOpts) of
        {'ok', _Pid} ->
            lager:info("health listener on port ~p (~p)", [Port, hd(Family)]);
        {'error', {'already_started', _Pid}} ->
            'ok';
        {'error', 'eaddrinuse'}=Error ->
            lager:critical("health listener could not listen on port ~p, which is in use;"
                           " a second node on this host needs its own ~s"
                          ,[Port, ?PORT_ENV]
                          ),
            Error;
        {'error', {{'shutdown', {'failed_to_start_child', _, {'listen_error', _, Reason}}}, _}} ->
            listen_failed(Port, Reason);
        {'error', Reason} ->
            listen_failed(Port, Reason)
    end.

-spec listen_failed(inet:port_number(), any()) -> {'error', any()}.
listen_failed(Port, Reason) ->
    lager:critical("health listener could not listen on port ~p: ~p", [Port, Reason]),
    {'error', Reason}.

-spec checks() -> result().
checks() ->
    case broker() ++ apps(kapps_controller:configured_kapps()) of
        [] -> 'ok';
        Reasons -> {'error', Reasons}
    end.

-spec broker() -> [kz_term:ne_binary()].
broker() ->
    case kz_amqp_connections:is_available() of
        'true' -> [];
        'false' -> [<<"broker: not connected">>]
    end.

%% The list kapps_controller chose when it started the node's applications,
%% so a probe reads no configuration. An empty list starts nothing, which is
%% a misconfiguration and not a node that can take work.
-spec apps(kz_term:atoms() | 'undefined') -> [kz_term:ne_binary()].
apps('undefined') ->
    [<<"kapps_controller: applications not chosen yet">>];
apps([]) ->
    [<<"kapps_controller: no applications configured">>];
apps(Apps) ->
    Running = [App || {App, _Description, _Vsn} <- application:which_applications()],
    lists:flatmap(fun(App) -> app(App, Running) end, lists:usort(Apps)).

-spec app(atom(), kz_term:atoms()) -> [kz_term:ne_binary()].
app(App, Running) ->
    case is_started(App, Running) of
        'true' -> app_ready_check(App);
        'false' -> [reason(App, <<"not started">>)]
    end.

%% Started, with its top supervisor alive. `which_applications' lists an
%% application only once its start has returned. Only then is it safe to ask
%% its application master for the supervisor: a master still running the
%% start crashes on that question, and the start with it.
-spec is_started(atom(), kz_term:atoms()) -> boolean().
is_started(App, Running) ->
    lists:member(App, Running)
        andalso is_top_supervisor_alive(App).

-spec is_top_supervisor_alive(atom()) -> boolean().
is_top_supervisor_alive(App) ->
    case application_controller:get_master(App) of
        'undefined' -> 'false';
        Master ->
            case application_master:get_child(Master) of
                {Sup, _Module} when is_pid(Sup) -> is_process_alive(Sup);
                _ -> 'false'
            end
    end.

-spec app_ready_check(atom()) -> [kz_term:ne_binary()].
app_ready_check(App) ->
    case application:get_env(App, ?READY_CHECK_KEY) of
        'undefined' -> [];
        {'ok', {Module, Function}} when is_atom(Module), is_atom(Function) ->
            run_ready_check(App, Module, Function);
        {'ok', _Other} ->
            lager:info("~s names a readiness check that is not {Module, Function}: ~p", [App, _Other]),
            [reason(App, <<"invalid ready_check">>)]
    end.

%% Whatever the check does or returns, it costs this application a line and
%% not the other reasons.
-spec run_ready_check(atom(), module(), atom()) -> [kz_term:ne_binary()].
run_ready_check(App, Module, Function) ->
    try Module:Function() of
        'ok' -> [];
        {'error', Reason} -> [reason(App, Reason)];
        _Other ->
            lager:info("~s readiness check ~s:~s/0 returned ~p", [App, Module, Function, _Other]),
            [reason(App, <<"readiness check failed">>)]
    catch
        _Class:_Error ->
            lager:info("~s readiness check ~s:~s/0 failed: ~p:~p", [App, Module, Function, _Class, _Error]),
            [reason(App, <<"readiness check failed">>)]
    end.

-spec reason(atom(), any()) -> kz_term:ne_binary().
reason(App, Reason) ->
    <<(atom_to_binary(App))/binary, ": ", (reason_text(Reason))/binary>>.

-spec reason_text(any()) -> binary().
reason_text(Reason) when is_binary(Reason) -> Reason;
reason_text(Reason) when is_atom(Reason) -> atom_to_binary(Reason);
reason_text(Reason) ->
    try unicode:characters_to_binary(Reason) of
        Text when is_binary(Text) -> Text;
        _Incomplete -> format(Reason)
    catch
        'error':'badarg' -> format(Reason)
    end.

-spec format(any()) -> binary().
format(Term) ->
    iolist_to_binary(io_lib:format("~0p", [Term])).
