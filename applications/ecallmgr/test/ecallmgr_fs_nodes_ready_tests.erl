%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc ecallmgr's readiness check: at least one media server connected.
%%%
%%% The node registry is stood in for by a process registered under its name
%%% that answers the one call the check makes.
%%% @end
%%%-----------------------------------------------------------------------------
-module(ecallmgr_fs_nodes_ready_tests).

-include_lib("eunit/include/eunit.hrl").

-define(REGISTRY, 'ecallmgr_fs_nodes').

ready_test_() ->
    [{"no media server connected"
     ,?_assertEqual({'error', <<"no media server connected">>}, ready_with([]))
     }
    ,{"one media server connected"
     ,?_assertEqual('ok', ready_with(['freeswitch@fs-1.example.internal']))
     }
    ,{"one of two media servers connected"
     ,?_assertEqual('ok', ready_with(['freeswitch@fs-1.example.internal'
                                     ,'freeswitch@fs-2.example.internal'
                                     ]))
     }
    ,{"the registry does not answer within its bound"
     ,{'timeout', 10
      ,?_assertEqual({'error', <<"media server registry not answering">>}, ready_with('silent'))
      }
     }
    ,{"the registry is not running"
     ,?_assertEqual({'error', <<"media server registry not running">>}, ecallmgr_fs_nodes:ready())
     }
    ].

%% kapps_health finds the check in ecallmgr's environment.
ready_check_declared_test() ->
    _ = application:load('ecallmgr'),
    ?assertEqual({'ok', {'ecallmgr_fs_nodes', 'ready'}}
                ,application:get_env('ecallmgr', 'ready_check')
                ).

ready_with(Connected) ->
    Registry = spawn(fun() -> registry(Connected) end),
    'true' = register(?REGISTRY, Registry),
    try ecallmgr_fs_nodes:ready()
    after
        exit(Registry, 'kill'),
        wait_unregistered()
    end.

registry('silent') ->
    receive _ -> registry('silent') end;
registry(Connected) ->
    receive
        {'$gen_call', From, {'connected_nodes', 'false'}} ->
            gen_server:reply(From, Connected),
            registry(Connected)
    end.

wait_unregistered() ->
    case whereis(?REGISTRY) of
        'undefined' -> 'ok';
        _ ->
            timer:sleep(1),
            wait_unregistered()
    end.
