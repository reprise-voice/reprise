%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, 2600Hz
%%% @doc A worker converts the document of a fax before it calls anybody.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(fax_worker_tests).

-include_lib("eunit/include/eunit.hrl").

-define(JOB_ID, <<"job1">>).

prepare_test_() ->
    {'foreach'
    ,fun setup/0
    ,fun cleanup/1
    ,[{"a job is prepared before it is sent", fun prepared_first/0}
     ,{"a converted job is sent", fun converted/0}
     ,{"a job that cannot be converted is tried again", fun not_converted/0}
     ,{"a job that cannot be converted fails after its last attempt", fun last_attempt/0}
     ]
    }.

prepared_first() ->
    _State = acquire(job(0)),
    ?assertEqual('prepare', next_cast()).

converted() ->
    meck:expect('kz_fax_attachment', 'convert_original', fun(<<"faxes">>, Job) -> {'ok', Job} end),
    prepare(job(0)),
    ?assertEqual('send', next_cast()).

not_converted() ->
    prepare(job(0)),
    ?assertEqual('stop', next_cast()),
    ?assertEqual(<<"pending">>, props:get_value(<<"pvt_job_status">>, updates())).

last_attempt() ->
    prepare(job(3)),
    ?assertEqual('stop', next_cast()),
    ?assertEqual(<<"failed">>, props:get_value(<<"pvt_job_status">>, updates())),
    ?assertEqual(<<"the document could not be converted to a fax">>
                ,kz_json:get_value(<<"result_text">>, props:get_value(<<"tx_result">>, updates()))
                ).

prepare(Job) ->
    State = acquire(Job),
    'prepare' = next_cast(),
    {'noreply', _} = fax_worker:handle_cast('prepare', State).

acquire(Job) ->
    meck:expect('kz_datamgr', 'open_doc', fun(<<"faxes">>, ?JOB_ID) -> {'ok', Job} end),
    {'ok', State} = fax_worker:init([<<"account1">>, ?JOB_ID]),
    {'noreply', NewState} = fax_worker:handle_cast('attempt_transmission', State),
    NewState.

next_cast() ->
    receive {'$gen_cast', Cast} -> Cast after 0 -> 'none' end.

updates() ->
    Options = meck:capture('last', 'kz_datamgr', 'update_doc', [<<"faxes">>, ?JOB_ID, '_'], 3),
    props:get_value('update', Options).

job(Attempts) ->
    kz_json:from_list([{<<"_id">>, ?JOB_ID}
                      ,{<<"attempts">>, Attempts}
                      ,{<<"retries">>, 3}
                      ,{<<"pvt_created">>, kz_time:now_s()}
                      ]).

setup() ->
    Mocked = ['kapi_fax', 'kapps_config', 'kz_datamgr', 'kz_fax_attachment'],
    [meck:new(Module, ['non_strict']) || Module <- Mocked],
    meck:expect('kapi_fax', 'publish_status', fun(_Status) -> 'ok' end),
    meck:expect('kapps_config', 'get_json', fun(_Cat, _Key, Default) -> Default end),
    meck:expect('kapps_config', 'get_integer', fun(_Cat, _Key, Default) -> Default end),
    meck:expect('kz_datamgr', 'update_doc', fun(<<"faxes">>, ?JOB_ID, _Options) -> {'ok', kz_json:new()} end),
    meck:expect('kz_fax_attachment', 'convert_original', fun(<<"faxes">>, _Job) -> {'error', <<"convert command failed">>} end),
    Mocked.

cleanup(Mocked) ->
    meck:unload(Mocked).
