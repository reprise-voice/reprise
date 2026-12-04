%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc A member of a two-node cluster stops, loses its Ra data (a pod with no
%%% volume) and starts again, while the other member still lists it.
%%%
%%% Each test runs two nodes that start `pg' and `kz_ra_formation' the way
%%% `fax_ra_sup' does, with the formation's waits shortened.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(kz_ra_formation_tests).

-include_lib("eunit/include/eunit.hrl").

-compile({'no_auto_import', [apply/3]}).

%% the cluster's machine (a counter), and the supervisor on each node
-export([init/1, apply/3]).
%% run on the nodes
-export([start_formation/1, view/0, increment/0]).

%% the pg scope registers under its name, as a Ra server does under its own
-define(NAME, 'kz_ra_formation_test').
-define(SCOPE, 'kz_ra_formation_test_scope').
-define(APP, 'kz_ra_formation_test_app').
-define(HOST, "127.0.0.1").
-define(COOKIE, 'kz_ra_formation_tests').

%% the periodic check runs CHECK_PERIOD_MS apart, ten times after a start
-define(CHECK_PERIOD_MS, 200).
-define(CHECKS_OVER_MS, 12 * ?CHECK_PERIOD_MS).
-define(FORMATION_CONFIG, #{['ra', 'pg', 'restart_sleep_ms'] => 100
                           ,['ra', 'pg', 'max_restart_count'] => 5
                           ,['ra', 'pg', 'check_period_ms'] => ?CHECK_PERIOD_MS
                           ,['ra', 'pg', 'retry_sleep_ms'] => 300
                           }).

-define(EVENTUALLY_MS, 30 * 1000).

%%%=============================================================================
%%% Tests
%%%=============================================================================

rejoin_test_() ->
    [{"a follower back with no data, on a node the leader can reach, rejoins the leader's cluster"
     ,{'timeout', 120, fun follower_back_reachable/0}
     }
    ,{"a follower back with no data, which started a cluster of its own while out of reach, gives it up for the leader's"
     ,{'timeout', 120, fun follower_back_out_of_reach/0}
     }
    ,{"a leader back with no data and the member it left behind end up in one cluster"
     ,{'timeout', 120, fun leader_back/0}
     }
    ].

follower_back_reachable() ->
    with_cluster(fun(#{b := B} = Nodes0) ->
                         %% nothing but the formation connects the two nodes
                         Nodes = start_again(B, Nodes0),
                         assert_one_cluster(Nodes)
                 end).

follower_back_out_of_reach() ->
    with_cluster(fun(#{a := A, b := B} = Nodes0) ->
                         'true' = call(Nodes0, A, 'erlang', 'set_cookie', [node_name(B), 'unreachable']),
                         Nodes = start_again(B, Nodes0),
                         %% alone, as a first node would be, it starts a cluster
                         Alone = {'ok', [{?NAME, node_name(B)}], {?NAME, node_name(B)}},
                         eventually(fun() -> is_view(Alone, view(Nodes, B)) end),
                         ?assertMatch({'ok', [_, _], {?NAME, _}}, view(Nodes, A)),
                         timer:sleep(?CHECKS_OVER_MS),

                         'true' = call(Nodes, A, 'erlang', 'set_cookie', [node_name(B), ?COOKIE]),
                         eventually(fun() -> 'true' =:= call(Nodes, A, 'net_kernel', 'connect_node', [node_name(B)]) end),
                         assert_one_cluster(Nodes)
                 end).

leader_back() ->
    with_cluster(fun(#{a := A} = Nodes0) ->
                         Nodes = start_again(A, Nodes0),
                         assert_one_cluster(Nodes)
                 end).

%%%=============================================================================
%%% The cluster under test
%%%=============================================================================

%% `a' starts the cluster and leads it, `b' joins; both are past their periodic
%% checks, as nodes that have been up for a while are
with_cluster(Fun) ->
    Dir = filename:join(["/tmp", peer:random_name("kz_ra_formation_tests")]),
    A = #{name => peer:random_name("kz_ra_a"), dir => filename:join(Dir, "a")},
    B = #{name => peer:random_name("kz_ra_b"), dir => filename:join(Dir, "b")},
    put('peers', []),
    try
        Nodes0 = start_node(A, #{a => A, b => B}),
        Alone = {'ok', [{?NAME, node_name(A)}], {?NAME, node_name(A)}},
        eventually(fun() -> is_view(Alone, view(Nodes0, A)) end),
        Nodes = start_node(B, Nodes0),
        'true' = call(Nodes, B, 'net_kernel', 'connect_node', [node_name(A)]),
        assert_one_cluster(Nodes),
        ?assertMatch({'ok', _, {?NAME, _}}, view(Nodes, A)),
        ?assertEqual({?NAME, node_name(A)}, element(3, view(Nodes, A))),
        timer:sleep(?CHECKS_OVER_MS),
        Fun(Nodes)
    after
        _ = [catch peer:stop(Peer) || Peer <- get('peers')],
        _ = file:del_dir_r(Dir)
    end.

%% stop the node, drop its Ra data, start it under the same name
start_again(#{name := Name, dir := Dir} = Node, Nodes) ->
    'ok' = peer:stop(maps:get({'peer', Name}, Nodes)),
    'ok' = file:del_dir_r(Dir),
    start_node(Node, Nodes).

start_node(#{name := Name, dir := Dir}, Nodes) ->
    {'ok', Peer, _Node} =
        peer:start(#{name => Name
                    ,host => ?HOST
                    ,longnames => 'true'
                    ,connection => 'standard_io'
                    ,args => ["-setcookie", atom_to_list(?COOKIE), "-pa" | code_paths()]
                    }),
    put('peers', [Peer | get('peers')]),
    'ok' = call(Peer, ?MODULE, 'start_formation', [Dir]),
    Nodes#{{'peer', Name} => Peer}.

code_paths() ->
    Root = code:root_dir(),
    [Path || Path <- code:get_path(), Path =/= ".", not lists:prefix(Root, Path)].

node_name(#{name := Name}) ->
    kz_term:to_atom(Name ++ "@" ++ ?HOST, 'true').

call(Nodes, #{name := Name}, M, F, A) ->
    call(maps:get({'peer', Name}, Nodes), M, F, A).

call(Peer, M, F, A) ->
    peer:call(Peer, M, F, A, 30 * 1000).

view(Nodes, Node) ->
    call(Nodes, Node, ?MODULE, 'view', []).

%% both nodes name the same two members and the same leader, and a command
%% given to either is applied once
assert_one_cluster(#{a := A, b := B} = Nodes) ->
    Members = lists:sort([{?NAME, node_name(A)}, {?NAME, node_name(B)}]),
    eventually(fun() ->
                       case {view(Nodes, A), view(Nodes, B)} of
                           {{'ok', Members, Leader}, {'ok', Members, Leader}} -> 'true';
                           Views -> Views
                       end
               end),
    {'ok', Count, Leader} = call(Nodes, A, ?MODULE, 'increment', []),
    ?assertEqual({'ok', Count + 1, Leader}, call(Nodes, B, ?MODULE, 'increment', [])).

is_view(View, View) -> 'true';
is_view(_Expected, View) -> View.

eventually(Fun) ->
    eventually(Fun, erlang:monotonic_time('millisecond') + ?EVENTUALLY_MS).

eventually(Fun, Until) ->
    case Fun() of
        'true' -> 'ok';
        Other ->
            case erlang:monotonic_time('millisecond') > Until of
                'true' -> ?assertEqual('true', Other);
                'false' ->
                    timer:sleep(100),
                    eventually(Fun, Until)
            end
    end.

%%%=============================================================================
%%% On the nodes
%%%=============================================================================

-spec start_formation(file:filename_all()) -> 'ok'.
start_formation(DataDir) ->
    _ = logger:set_primary_config('level', 'none'),
    _ = application:load('ra'),
    'ok' = application:set_env('ra', 'data_dir', DataDir),
    'ok' = application:load({'application', ?APP
                            ,[{'description', "the application of the test's machine"}
                             ,{'vsn', "1"}
                             ,{'modules', [?MODULE]}
                             ,{'registered', []}
                             ,{'applications', ['kernel', 'stdlib']}
                             ]}),
    %% where kz_app_config looks an application's settings up
    'ok' = persistent_term:put({'kz_config', ?APP}
                              ,fun(_App, Key) -> maps:get(Key, ?FORMATION_CONFIG, 'undefined') end
                              ),
    Parent = self(),
    Pid = spawn(fun() ->
                        {'ok', _} = supervisor:start_link(?MODULE, 'supervise'),
                        Parent ! {self(), 'started'},
                        receive 'stop' -> 'ok' end
                end),
    receive {Pid, 'started'} -> 'ok' after 10 * 1000 -> exit('not_started') end.

%% what this node's server says of the cluster
-spec view() -> any().
view() ->
    case catch ra:members({?NAME, node()}, 1000) of
        {'ok', Members, Leader} -> {'ok', lists:sort(Members), Leader};
        Other -> Other
    end.

-spec increment() -> any().
increment() ->
    ra:process_command({?NAME, node()}, 'increment').

%% the supervisor, with fax_ra_sup's children and restart limits
-spec init(any()) -> any().
init('supervise') ->
    Options = #{ra_name => ?NAME
               ,pg_scope => ?SCOPE
               ,ra_system => ?SCOPE
               ,ra_machine => ?MODULE
               ,ra_tick_timeout => 1000
               ,ra_auto_leave => 'false'
               ,ra_derive_datadir => 'true'
               },
    {'ok', {#{strategy => 'one_for_one', intensity => 5, period => 10}
           ,[#{id => 'pg', start => {'pg', 'start_link', [?SCOPE]}}
            ,#{id => 'kz_ra_formation', start => {'kz_ra_formation', 'start_link', [Options]}}
            ]
           }};
%% the machine
init(_RaConfig) -> 0.

-spec apply(any(), any(), non_neg_integer()) -> {non_neg_integer(), any()}.
apply(_Meta, 'increment', Count) -> {Count + 1, Count + 1};
apply(_Meta, _Command, Count) -> {Count, 'ok'}.
