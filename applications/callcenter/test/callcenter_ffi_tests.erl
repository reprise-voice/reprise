%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%% @end
%%%-----------------------------------------------------------------------------
%% `callcenter_ffi''s publishing for the call publishers
%% (`callcenter/call/publishers'): a `kapi' publisher called by name from the
%% calling process -- not handed to `kz_amqp_worker' -- so that what it
%% publishes is on the calling process's channel, and what the definition
%% refuses or the platform lacks comes back as the error `kazoo/amqp' would
%% have given.
%%
%% `platform_fakes' records every publish against the process that made it,
%% which is what says the message went out from here.
-module(callcenter_ffi_tests).

-include_lib("eunit/include/eunit.hrl").

-import(callcenter_messages, [full/1]).

with_platform(Tests) ->
    {'setup', fun platform_fakes:start/0, fun platform_fakes:stop/1, Tests}.

json(Props) -> iolist_to_binary(json:encode(maps:from_list(Props))).

membership_probe_test_() ->
    with_platform(
      fun() ->
              platform_fakes:clear(),
              Missing = {{shutdown, {server_initiated_close, 404, <<"NOT_FOUND - Queue">>}},
                         {gen_server, call, [self(), {call, 'queue.declare'}, infinity]}},
              platform_fakes:set(declare_result, {error, Missing}),
              platform_fakes:set(find_sequence, [stale, {error, no_channel}]),
              ?assertEqual({ok, none}, callcenter_ffi:passive_declare_queue(<<"dead">>)),
              ?assertEqual([{remove_consumer_channel, []}], platform_fakes:calls(kz_amqp_channel)),
              platform_fakes:set(declare_result, {<<"live">>, 0, 1}),
              ?assertEqual({ok, {some, {0, 1}}}, callcenter_ffi:passive_declare_queue(<<"live">>)),
              ?assertEqual([{get_channel, [5000]}, {release, []}, {find, []},
                            {find, []}, {get_channel, [5000]}],
                           platform_fakes:calls(kz_amqp_assignments)),
              platform_fakes:set(declare_result, {error, Missing}),
              ?assertEqual({error, <<"release_timeout">>},
                           callcenter_ffi:passive_declare_queue(<<"stuck">>)),
              lists:foreach(
                fun(Reason) ->
                        platform_fakes:set(declare_result, {error, Reason}),
                        ?assertMatch({error, _}, callcenter_ffi:passive_declare_queue(<<"maybe">>))
                end,
                [timeout, {{shutdown, {server_initiated_close, 406, <<"NOT_FOUND">>}},
                           {gen_server, call, []}},
                 <<"PRECONDITION_FAILED - queue '{server_initiated_close,404,...}'">>])
      end).

publish_here_test_() ->
    with_platform(
      [{"a member_continue goes out at the controller queue from the calling process, not the worker pool"
       ,fun() ->
                platform_fakes:clear(),
                ?assertEqual({'ok', 'nil'}
                            ,callcenter_ffi:publish_here_to(<<"pid://<0.1.0>/cf">>
                                                           ,<<"callcenter">>
                                                           ,<<"member_continue">>
                                                           ,json(full(<<"member_continue">>))
                                                           )
                            ),
                ?assertEqual([<<"pid://<0.1.0>/cf">>], platform_fakes:targeted()),
                ?assertEqual([], platform_fakes:calls('kz_amqp_worker'))
        end}
      ,{"a message its definition refuses is an error, and nothing goes out"
       ,fun() ->
                platform_fakes:clear(),
                NoBranch = lists:keydelete(<<"Branch">>, 1, full(<<"member_continue">>)),
                ?assertMatch({'error', _}
                            ,callcenter_ffi:publish_here_to(<<"q">>
                                                           ,<<"callcenter">>
                                                           ,<<"member_continue">>
                                                           ,json(NoBranch)
                                                           )
                            ),
                ?assertEqual([], platform_fakes:calls('kz_amqp_util'))
        end}
      ,{"a publisher the module does not have is named as such"
       ,fun() ->
                ?assertEqual({'error', <<"no_such_publisher">>}
                            ,callcenter_ffi:publish_here(<<"callcenter">>, <<"no_such_message">>, <<"{}">>)
                            ),
                %% `publish_member_continue' takes a queue: there is none of
                %% arity one.
                ?assertEqual({'error', <<"no_such_publisher">>}
                            ,callcenter_ffi:publish_here(<<"callcenter">>, <<"member_continue">>, <<"{}">>)
                            )
        end}
      ,{"a module the platform does not have is unavailable"
       ,?_assertEqual({'error', <<"unavailable">>}
                     ,callcenter_ffi:publish_here(<<"callcenter_no_such_family">>, <<"thing">>, <<"{}">>)
                     )}
      ,{"publish_guarded rechecks ownership before publish_on and resolves consumer:// routes"
       ,fun() ->
                platform_fakes:clear(),
                %% 1. Revoked right before publish_on -> nothing reaches kz_amqp_channel:publish_on.
                Ref = ets:new('valid_flip', ['set', 'private']),
                ets:insert(Ref, {'calls', 0}),
                FlipAfterAcquire = fun() ->
                                           N = ets:update_counter(Ref, 'calls', 1),
                                           N < 4
                                   end,
                ?assertEqual({'error', <<"revoked">>}
                            ,callcenter_ffi:publish_guarded(<<"callcenter">>
                                                           ,<<"member_continue">>
                                                           ,{'some', <<"pid://<0.1.0>/cf">>}
                                                           ,json(full(<<"member_continue">>))
                                                           ,FlipAfterAcquire
                                                           )
                            ),
                ets:delete(Ref),
                ?assertEqual([], platform_fakes:calls('kz_amqp_channel')),

                %% 2. consumer://<pid>/<rk> resolves to that consumer's channel and strips prefix.
                platform_fakes:clear(),
                ConsumerPid = spawn(fun() -> receive 'stop' -> 'ok' end end),
                ConsumerCh = spawn(fun() -> receive 'stop' -> 'ok' end end),
                platform_fakes:set({'assignment', {'consumer', ConsumerPid}}
                                  ,{'kz_amqp_assignment', 'undefined', 'undefined', 'undefined', 'undefined', 'undefined', ConsumerCh}
                                  ),
                Target = iolist_to_binary(["consumer://", pid_to_list(ConsumerPid), "/remote-q"]),
                ?assertEqual({'ok', 'nil'}
                            ,callcenter_ffi:publish_guarded(<<"callcenter">>
                                                           ,<<"member_continue">>
                                                           ,{'some', Target}
                                                           ,json(full(<<"member_continue">>))
                                                           ,fun() -> 'true' end
                                                           )
                            ),
                ?assertMatch([{'publish_on', [ConsumerCh, {'prepared', <<"targeted">>, <<"remote-q">>, _, _}, _]}]
                            ,platform_fakes:calls('kz_amqp_channel')
                            ),

                %% 3. Channel closing clears cached channel and returns error.
                platform_fakes:clear(),
                put('$kz_amqp_consumer_channel', ConsumerCh),
                platform_fakes:set('publish_on_result', 'closing'),
                ?assertEqual({'error', <<"channel_closing">>}
                            ,callcenter_ffi:publish_here_to(<<"pid://<0.1.0>/cf">>
                                                           ,<<"callcenter">>
                                                           ,<<"member_continue">>
                                                           ,json(full(<<"member_continue">>))
                                                           )
                            ),
                ?assertEqual('undefined', get('$kz_amqp_consumer_channel')),
                ConsumerPid ! 'stop',
                ConsumerCh ! 'stop'
        end}
      ]).

%% Outside a release there is nothing to publish with, as `kazoo/amqp' says.
without_the_platform_test() ->
    ?assertEqual({'error', <<"unavailable">>}
                ,callcenter_ffi:publish_here_to(<<"q">>
                                               ,<<"callcenter">>
                                               ,<<"member_continue">>
                                               ,json(full(<<"member_continue">>))
                                               )
                ).

run_guarded_test_() ->
    [?_assertEqual({'ok', 'nil'}, callcenter_ffi:run_guarded(fun() -> 'anything' end))
    ,?_assertMatch({'error', <<"error: ", _/binary>>}
                  ,callcenter_ffi:run_guarded(fun() -> erlang:error('boom') end)
                  )
    ,?_assertMatch({'error', <<"exit: ", _/binary>>}
                  ,callcenter_ffi:run_guarded(fun() -> exit('gone') end)
                  )
    ,?_assertMatch({'error', <<"throw: ", _/binary>>}
                  ,callcenter_ffi:run_guarded(fun() -> throw('up') end)
                  )
    ].

%% Review Finding 9: installing the guard fails explicitly when `kapps_call' is
%% missing or the call has no control queue (never returning an unguarded call).
guarded_call_errors_test_() ->
    FakeNoCtrl = {'kazoo_gleam_call', #{<<"Call-ID">> => <<"c1">>}},
    FakeWithCtrl = {'kazoo_gleam_call', #{<<"Call-ID">> => <<"c1">>, <<"Control-Queue">> => <<"q-ctrl">>}},
    [?_assertEqual({'error', <<"no_control_queue">>}
                  ,callcenter_ffi:with_guarded_call(FakeNoCtrl, fun() -> 'true' end)
                  )
    ,?_assertEqual({'error', <<"unavailable">>}
                  ,callcenter_ffi:with_guarded_call('not_a_call', fun() -> 'true' end)
                  )
    ,?_assertEqual({'error', <<"revoked">>}
                  ,callcenter_ffi:with_guarded_call(FakeWithCtrl, fun() -> 'false' end)
                  )
    ,?_assertEqual({'error', <<"no_control_queue">>}
                  ,callcenter_ffi:send_command_guarded(FakeNoCtrl, <<"{}">>, fun() -> 'true' end)
                  )
    ,?_assertEqual({'error', <<"no_control_queue">>}
                  ,callcenter_ffi:run_guarded_call(FakeNoCtrl, fun() -> 'true' end, fun(_) -> 'ok' end)
                  )
    ,?_assertEqual({'ok', 'nil'}
                  ,callcenter_ffi:run_guarded_call(FakeWithCtrl, fun() -> 'true' end, fun(_) -> 'ok' end)
                  )
    ].

%% A submission may be interrupted between reserving a sequence number and
%% sending it to the publisher. The remaining tail must be bounded even if
%% the missing submission never arrives.
publisher_gap_bound_test() ->
    Pool = <<"ffi_gap_test">>,
    Call = <<"missing_first_submission">>,
    Token = <<"U:200">>,
    Pid = self(),
    callcenter_ffi:pub_track_retire_token(Pool, Token),
    {Before, Losses, Pending, _} = callcenter_ffi:pub_track_stats(),
    {ok, {_, 1}} = callcenter_ffi:pub_track_send(Pool, Call, Token, Pid),
    Submit = fun(_) ->
        {ok, {_, I}} = callcenter_ffi:pub_track_send(Pool, Call, Token, Pid),
        {ok, nil} = callcenter_ffi:pub_track_complete(Pool, Call, Token, Pid, I)
    end,
    Submit(2),
    timer:sleep(5),
    Submit(3),
    {During, Losses, Outstanding, GapAge} = callcenter_ffi:pub_track_stats(),
    ?assertEqual(Before + 1, During),
    ?assertEqual(Pending + 1, Outstanding),
    ?assert(GapAge > 0),
    lists:foreach(Submit, lists:seq(4, 321)),
    ?assertEqual(0, callcenter_ffi:pub_track_size(Pool)),
    ?assertMatch({_, _, Pending, _}, callcenter_ffi:pub_track_stats()),
    lists:foreach(fun(_) ->
        {ok, {Id, Ref, Seq}} = callcenter_ffi:pub_track_barrier(Pool, Call, Token, Pid),
        ?assertMatch({error, _}, callcenter_ffi:pub_track_barrier_done(
                                  Pool, Call, Token, Pid, Id, {Ref, Seq}))
    end, [first, second]),
    callcenter_ffi:pub_track_retire_call(Pool, Call, Token),
    ?assertMatch({Before, Losses, Pending, _}, callcenter_ffi:pub_track_stats()).

%% Restarting the tracker between worker death and the next barrier cannot
%% make an accepted but never executed command look complete.
publisher_worker_and_tracker_restart_test() ->
    Pool = <<"ffi_restart_test">>,
    Call = <<"lost">>,
    Token = <<"U:1">>,
    Old = spawn(fun() -> receive stop -> ok end end),
    {ok, {_, 1}} = callcenter_ffi:pub_track_send(Pool, Call, Token, Old),
    {ok, _} = callcenter_ffi:pub_track_barrier(Pool, Call, Token, Old),
    lists:foreach(fun(Pid) ->
        Mon = monitor(process, Pid),
        exit(Pid, kill),
        receive {'DOWN', Mon, process, Pid, _} -> ok after 1000 -> error(timeout) end
    end, [Old, whereis(callcenter_publisher_track_owner)]),
    ?assertEqual({error, <<"publisher_replaced">>},
                 callcenter_ffi:pub_track_barrier(Pool, Call, Token, self())),
    {ok, {Id, Ref, Seq}} = callcenter_ffi:pub_track_barrier(Pool, Call, Token, self()),
    ?assertEqual({error, <<"publisher_replaced">>},
                 callcenter_ffi:pub_track_barrier_done(Pool, Call, Token, self(), Id, {Ref, Seq})),
    callcenter_ffi:pub_track_retire_token(Pool, Token),
    ?assertEqual(0, callcenter_ffi:pub_track_size(Pool)).

publisher_reentry_retirement_test() ->
    Pool = <<"ffi_reentry">>, Token = <<"U:2">>, Call = <<"loop">>,
    Worker = spawn(fun() -> receive stop -> ok end end),
    Old = {actor_call, Call, Worker},
    New = {actor_call, Call, self()},
    callcenter_ffi:pub_track_missing(Pool, Old, Token),
    {ok, {_, 1}} = callcenter_ffi:pub_track_send(Pool, New, Token, Worker),
    callcenter_ffi:pub_track_retire_call(Pool, Old, Token),
    %% Even a premature retirement of the correct key cannot erase pending work.
    callcenter_ffi:pub_track_retire_call(Pool, New, Token),
    Worker ! stop,
    ?assertEqual({error, <<"publisher_replaced">>},
                 callcenter_ffi:pub_track_barrier(Pool, New, Token, self())),
    {ok, {Id, Ref, Seq}} = callcenter_ffi:pub_track_barrier(Pool, New, Token, self()),
    ?assertEqual({error, <<"publisher_replaced">>},
                 callcenter_ffi:pub_track_barrier_done(Pool, New, Token, self(), Id, {Ref, Seq})),
    callcenter_ffi:pub_track_retire_token(Pool, Token).

survey_active_owner_exit_test() ->
    Scope = <<"ffi_survey_owner">>, Ticket = make_ref(),
    callcenter_ffi:survey_active_start(Scope),
    callcenter_ffi:survey_active_add(Scope, Ticket, self()),
    Owner = whereis(callcenter_survey_active_owner),
    Mon = monitor(process, Owner),
    exit(Owner, kill),
    receive {'DOWN', Mon, process, Owner, _} -> ok after 1000 -> error(timeout) end,
    ?assert(callcenter_ffi:survey_active_was_started(Scope)),
    ?assertEqual([{Ticket, self()}], callcenter_ffi:survey_active_start(Scope)),
    callcenter_ffi:survey_active_clear(Scope).
