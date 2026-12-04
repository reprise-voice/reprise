%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc What becomes of the pending jobs a tick locks.
%%%
%%% A tick locks an account's due jobs and asks the cluster to start a worker
%%% for each. A job the cluster refused goes back to pending and is due at
%%% once. One whose command got no answer may yet be started by it, so it goes
%%% back with the wait of a job that was tried. Only a job that could not be
%%% put back is reported.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(fax_ra_action_tests).

-include_lib("eunit/include/eunit.hrl").

-define(ACCOUNT_ID, <<"account0000000000000000000000001">>).
-define(JOB_1, <<"job00000000000000000000000000001">>).
-define(JOB_2, <<"job00000000000000000000000000002">>).

process_account_test_() ->
    {'foreach'
    ,fun setup/0
    ,fun cleanup/1
    ,[{"a job goes back to pending, due on the next tick, when there is no server to take it"
      ,fun() ->
               cluster_answers({'error', 'noproc'}),
               _ = fax_ra_action:process_account(?ACCOUNT_ID),
               ?assertEqual([{<<"locked">>, 300}, {<<"pending">>, 0}], updates(?JOB_1)),
               ?assertEqual([{<<"locked">>, 300}, {<<"pending">>, 0}], updates(?JOB_2))
       end
      }
     ,{"a job the machine refused goes back to pending, due on the next tick"
      ,fun() ->
               cluster_answers({'ok', {'error', 'unknown_command'}, fax_ra:ra_node()}),
               _ = fax_ra_action:process_account(?ACCOUNT_ID),
               ?assertEqual([{<<"locked">>, 300}, {<<"pending">>, 0}], updates(?JOB_1))
       end
      }
     ,{"a job whose command timed out may yet be started by it, and goes back with the wait of a job that was tried"
      ,fun() ->
               cluster_answers({'timeout', fax_ra:ra_node()}),
               _ = fax_ra_action:process_account(?ACCOUNT_ID),
               ?assertEqual([{<<"locked">>, 300}, {<<"pending">>, 300}], updates(?JOB_1))
       end
      }
     ,{"so does a job whose command the server died holding"
      ,fun() ->
               cluster_answers({'error', 'shutdown'}),
               _ = fax_ra_action:process_account(?ACCOUNT_ID),
               ?assertEqual([{<<"locked">>, 300}, {<<"pending">>, 300}], updates(?JOB_2))
       end
      }
     ,{"a job the cluster took stays locked"
      ,fun() ->
               cluster_answers({'ok', 'ok', fax_ra:ra_node()}),
               _ = fax_ra_action:process_account(?ACCOUNT_ID),
               ?assertEqual([{<<"locked">>, 300}], updates(?JOB_1))
       end
      }
     ,{"a job the cluster already holds stays locked"
      ,fun() ->
               cluster_answers({'ok', {'error', {'exists', #{}}}, fax_ra:ra_node()}),
               _ = fax_ra_action:process_account(?ACCOUNT_ID),
               ?assertEqual([{<<"locked">>, 300}], updates(?JOB_1))
       end
      }
     ,{"the jobs reported are the ones that could not be put back"
      ,fun() ->
               put_back_fails_for(?JOB_2),
               ?assertEqual([?JOB_2], fax_ra_action:rollback_to_pending([?JOB_1, ?JOB_2], 0))
       end
      }
     ,{"nothing is reported when every job was put back"
      ,fun() ->
               ?assertEqual([], fax_ra_action:rollback_to_pending([?JOB_1, ?JOB_2], 0))
       end
      }
     ]
    }.

setup() ->
    meck:new('kz_datamgr', ['non_strict']),
    meck:expect('kz_datamgr', 'get_result_ids', fun(_Db, _View, _Options) -> {'ok', [?JOB_1, ?JOB_2]} end),
    meck:expect('kz_datamgr', 'update_doc', fun(_Db, _JobId, _Options) -> {'ok', kz_json:new()} end),
    meck:new('kapps_config', ['non_strict']),
    meck:expect('kapps_config', 'get_integer', fun(_Cat, _Key, Default) -> Default end),
    meck:new('kapps_account_config', ['non_strict']),
    meck:expect('kapps_account_config', 'get_global', fun(_AccountId, _Cat, _Key, Default) -> Default end),
    meck:new('ra', ['passthrough']),
    'ok'.

cleanup(_) ->
    meck:unload(['kz_datamgr', 'kapps_config', 'kapps_account_config', 'ra']).

cluster_answers(Answer) ->
    meck:expect('ra', 'process_command', fun(_ServerId, {'start_worker', _}) -> Answer end).

put_back_fails_for(FailingJobId) ->
    meck:expect('kz_datamgr', 'update_doc'
               ,fun(_Db, JobId, _Options) when JobId =:= FailingJobId -> {'error', 'conflict'};
                   (_Db, _JobId, _Options) -> {'ok', kz_json:new()}
                end
               ).

%% the status and retry_after written to a job, in order
updates(JobId) ->
    [{written([<<"pvt_job_status">>], Options), written([<<"retry_after">>], Options)}
     || {_Pid, {'kz_datamgr', 'update_doc', [_Db, Id, Options]}, _Result} <- meck:history('kz_datamgr'),
        Id =:= JobId
    ].

written(Path, Options) ->
    {'update', Update} = lists:keyfind('update', 1, Options),
    {Path, Value} = lists:keyfind(Path, 1, Update),
    Value.
