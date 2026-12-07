%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc The supervisor of a node's handover listener, under a stand-in for
%%% the supervisor it is a child of, and with a listener that is a process
%%% and nothing more.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(ecallmgr_handover_sup_tests).

-include_lib("eunit/include/eunit.hrl").

-export([init/1]).

-define(PARENT, 'ecallmgr_call_sup').
-define(SUP, 'ecallmgr_handover_sup').

handover_sup_test_() ->
    {'setup'
    ,fun setup/0
    ,fun cleanup/1
    ,fun(Parent) ->
             [{"a listener that fails is started again", fun a_listener_that_fails_is_started_again/0}
             ,{"a listener that keeps failing is given up on, and nothing else is"
              ,fun() -> a_listener_that_keeps_failing_is_given_up_on(Parent) end
              }
             ,{"and can be started again", fun the_listener_can_be_started_again/0}
             ]
     end
    }.

setup() ->
    _ = (catch meck:unload('ecallmgr_handover_listener')),
    meck:new('ecallmgr_handover_listener', ['non_strict', 'no_link']),
    meck:expect('ecallmgr_handover_listener', 'start_link', fun listener/0),
    {'ok', Parent} = supervisor:start_link({'local', ?PARENT}, ?MODULE, 'parent'),
    Parent.

cleanup(Parent) ->
    unlink(Parent),
    Ref = monitor('process', Parent),
    exit(Parent, 'shutdown'),
    receive {'DOWN', Ref, 'process', Parent, _} -> 'ok' after 5000 -> 'ok' end,
    meck:unload('ecallmgr_handover_listener').

init('parent') ->
    {'ok', {{'one_for_one', 1, 60}
           ,[{?SUP, {?SUP, 'start_link', []}, 'transient', 'infinity', 'supervisor', [?SUP]}]
           }}.

listener() ->
    {'ok', spawn_link(fun() -> receive 'stop' -> 'ok' end end)}.

a_listener_that_fails_is_started_again() ->
    First = the_listener(),
    fail(First),
    ?assert(is_pid(the_listener())),
    ?assertNotEqual(First, the_listener()).

a_listener_that_keeps_failing_is_given_up_on(Parent) ->
    Sup = whereis(?SUP),
    Ref = monitor('process', Sup),
    fail_until_given_up_on(Ref, 20),
    ?assertEqual('undefined', whereis(?SUP)),
    ?assert(is_process_alive(Parent)),
    ?assertMatch([{?SUP, 'undefined', 'supervisor', _}], supervisor:which_children(?PARENT)).

the_listener_can_be_started_again() ->
    ?assertEqual('ok', ecallmgr_handover_sup:restart()),
    ?assert(is_pid(the_listener())),
    ?assertEqual({'error', 'running'}, ecallmgr_handover_sup:restart()).

the_listener() ->
    [{_Id, Listener, _Type, _Modules}] = supervisor:which_children(?SUP),
    Listener.

fail(Listener) ->
    Ref = monitor('process', Listener),
    exit(Listener, 'kill'),
    receive {'DOWN', Ref, 'process', Listener, _} -> 'ok' after 1000 -> 'ok' end.

fail_until_given_up_on(_Ref, 0) -> ?assert('false');
fail_until_given_up_on(Ref, Tries) ->
    receive
        {'DOWN', Ref, 'process', _Sup, Reason} -> ?assertEqual('shutdown', Reason)
    after 0 ->
            _ = (catch fail(the_listener())),
            timer:sleep(10),
            fail_until_given_up_on(Ref, Tries - 1)
    end.
