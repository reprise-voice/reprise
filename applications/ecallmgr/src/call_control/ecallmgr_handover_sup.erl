%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Keeps the node's handover listener apart from the calls it controls.
%%%
%%% The listener takes calls other nodes hand over, and answers for the
%%% addresses those calls had. The node's own calls need neither. Were the
%%% listener a child of the supervisor that also has the control processes,
%%% a listener that could not be kept running would take that supervisor
%%% down, and every call on the node with it.
%%%
%%% So it has this supervisor to itself, which the other one does not start
%%% again once it has given up (`transient': a supervisor that gives up
%%% exits with `shutdown'). The node then goes on controlling its calls. It
%%% takes no call handed over, and the calls it had taken are no longer
%%% reached at the addresses they had before, until the listener is started
%%% again: `restart/0', which `sup ecallmgr_maintenance
%%% restart_handover_listener' runs, or a restart of the node.
%%%
%%% A supervisor that gives up says so in a report of its own, which is easy
%%% to miss, so a process that watches this one says it as an error, and
%%% `sup ecallmgr_maintenance drain_status' shows whether the listener runs.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(ecallmgr_handover_sup).
-behaviour(supervisor).

-export([start_link/0
        ,restart/0
        ]).
-export([init/1]).

-include("ecallmgr.hrl").

-define(SERVER, ?MODULE).

-define(CHILDREN, [?WORKER('ecallmgr_handover_listener')]).

%% Ten restarts in a minute: a listener that fails that often is not failing
%% over something that passes.
-define(MAX_RESTARTS, 10).
-define(RESTART_PERIOD_S, 60).

%% The supervisor this one is a child of.
-define(PARENT, 'ecallmgr_call_sup').

-spec start_link() -> kz_types:startlink_ret().
start_link() ->
    case supervisor:start_link({'local', ?SERVER}, ?MODULE, []) of
        {'ok', Sup}=Started ->
            _ = kz_process:spawn(fun() -> watch(Sup) end),
            Started;
        Other -> Other
    end.

%% Starts the supervisor again, and the listener with it, after it gave up.
-spec restart() -> 'ok' | {'error', any()}.
restart() ->
    try supervisor:restart_child(?PARENT, ?MODULE) of
        {'ok', _Sup} -> 'ok';
        {'ok', _Sup, _Info} -> 'ok';
        {'error', _Reason}=Error -> Error
    catch
        'exit':Reason -> {'error', Reason}
    end.

%% A supervisor exits with `shutdown' when it gives up and when it is told
%% to stop, which the supervisor it is a child of does as it stops itself.
%% That one answers nothing while it stops, and the question fails when it
%% has. One that answers, and has this child with no process, was left
%% running by a supervisor that gave up.
-spec watch(pid()) -> 'ok'.
watch(Sup) ->
    Ref = monitor('process', Sup),
    receive
        {'DOWN', Ref, 'process', Sup, _Reason} ->
            try lists:keyfind(?MODULE, 1, supervisor:which_children(?PARENT)) of
                {?MODULE, 'undefined', _Type, _Modules} ->
                    lager:error("the handover listener could not be kept running and was given up on:"
                                " this node takes no call another hands over, and offers no channel"
                                " when it drains, until `sup ecallmgr_maintenance"
                                " restart_handover_listener' or a restart"
                               );
                _Child -> 'ok'
            catch
                'exit':_ -> 'ok'
            end
    end.

-spec init(any()) -> kz_types:sup_init_ret().
init([]) ->
    {'ok', {{'one_for_one', ?MAX_RESTARTS, ?RESTART_PERIOD_S}, ?CHILDREN}}.
