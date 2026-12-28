%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc What a prompt import leaves in `system_media' when an upload fails.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(kazoo_media_maintenance_tests).

-include_lib("eunit/include/eunit.hrl").

-define(ID, <<"en-us/vm-test">>).
-define(STORED, kz_json:from_list([{<<"_id">>, ?ID}
                                  ,{<<"_rev">>, <<"1-a">>}
                                  ,{<<"prompt_id">>, <<"vm-test">>}
                                  ])).

import_prompt_test_() ->
    {'foreach'
    ,fun setup/0
    ,fun cleanup/1
    ,[fun failed_upload_keeps_a_stored_prompt/1
     ,fun failed_lookup_keeps_the_prompt/1
     ,fun failed_upload_removes_a_new_prompt/1
     ,fun external_storage_is_a_success/1
     ,fun database_storage_is_a_success/1
     ]
    }.

failed_upload_keeps_a_stored_prompt(Path) ->
    Result = import(Path, {'ok', ?STORED}, {'error', 'forbidden'}),
    [{"the failure is reported", ?_assertEqual({'error', 'forbidden'}, Result)}
    ,{"the prompt is not deleted", ?_assertEqual(0, deletes())}
    ].

failed_lookup_keeps_the_prompt(Path) ->
    Result = import(Path, {'error', 'timeout'}, {'error', 'forbidden'}),
    [{"the failure is reported", ?_assertEqual({'error', 'forbidden'}, Result)}
    ,{"the prompt is not deleted", ?_assertEqual(0, deletes())}
    ].

failed_upload_removes_a_new_prompt(Path) ->
    Result = import(Path, {'error', 'not_found'}, {'error', 'forbidden'}),
    [{"the failure is reported", ?_assertEqual({'error', 'forbidden'}, Result)}
    ,{"a document with no audio is not left behind", ?_assertEqual(1, deletes())}
    ].

external_storage_is_a_success(Path) ->
    ?_assertEqual('ok', import(Path, {'ok', ?STORED}, {'ok', ?STORED, [{'attachment', []}]})).

database_storage_is_a_success(Path) ->
    ?_assertEqual('ok', import(Path, {'ok', ?STORED}, {'ok', ?STORED})).

import(Path, Lookup, Upload) ->
    meck:expect('kz_datamgr', 'open_doc', fun(_Db, ?ID) -> Lookup end),
    meck:expect('kz_datamgr', 'put_attachment', fun(_Db, ?ID, <<"vm-test.wav">>, _Contents, _Options) -> Upload end),
    kazoo_media_maintenance:import_prompt(Path, <<"en-us">>).

deletes() ->
    meck:num_calls('kz_datamgr', 'del_doc', '_').

setup() ->
    meck:new('kz_datamgr', ['passthrough']),
    meck:expect('kz_datamgr', 'db_create', fun(_Db) -> 'true' end),
    meck:expect('kz_datamgr', 'update_doc', fun(_Db, ?ID, _Update) -> {'ok', ?STORED} end),
    meck:expect('kz_datamgr', 'del_doc', fun(_Db, ?ID) -> {'ok', ?STORED} end),
    Dir = filename:join(["/tmp", kz_binary:rand_hex(8)]),
    Path = filename:join(Dir, "vm-test.wav"),
    'ok' = filelib:ensure_dir(Path),
    'ok' = file:write_file(Path, <<"RIFF">>),
    Path.

cleanup(Path) ->
    _ = file:delete(Path),
    _ = file:del_dir(filename:dirname(Path)),
    meck:unload('kz_datamgr').
