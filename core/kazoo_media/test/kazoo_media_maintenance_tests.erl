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
-define(NO_AUDIO, kz_json:from_list([{<<"_id">>, ?ID}
                                    ,{<<"_rev">>, <<"1-a">>}
                                    ,{<<"prompt_id">>, <<"vm-test">>}
                                    ])).
-define(WITH_AUDIO(Key), kz_json:set_value([Key, <<"vm-test.wav">>, <<"length">>], 4, ?NO_AUDIO)).

import_prompt_test_() ->
    {'foreach'
    ,fun setup/0
    ,fun cleanup/1
    ,[fun failed_upload_keeps_audio_in_the_database/1
     ,fun failed_upload_keeps_audio_in_external_storage/1
     ,fun failed_lookup_keeps_the_prompt/1
     ,fun failed_upload_removes_a_prompt_with_no_audio/1
     ,fun external_storage_is_a_success/1
     ,fun database_storage_is_a_success/1
     ]
    }.

failed_upload_keeps_audio_in_the_database(Path) ->
    failed_upload(Path, {'ok', ?WITH_AUDIO(<<"_attachments">>)}, 0).

failed_upload_keeps_audio_in_external_storage(Path) ->
    failed_upload(Path, {'ok', ?WITH_AUDIO(<<"pvt_attachments">>)}, 0).

failed_lookup_keeps_the_prompt(Path) ->
    failed_upload(Path, {'error', 'timeout'}, 0).

failed_upload_removes_a_prompt_with_no_audio(Path) ->
    failed_upload(Path, {'ok', ?NO_AUDIO}, 1).

external_storage_is_a_success(Path) ->
    ?_assertEqual('ok', import(Path, {'ok', ?NO_AUDIO}, {'ok', ?NO_AUDIO, [{'attachment', []}]})).

database_storage_is_a_success(Path) ->
    ?_assertEqual('ok', import(Path, {'ok', ?NO_AUDIO}, {'ok', ?NO_AUDIO})).

failed_upload(Path, Lookup, Deletes) ->
    Result = import(Path, Lookup, {'error', 'forbidden'}),
    [{"the failure is reported", ?_assertEqual({'error', 'forbidden'}, Result)}
    ,{"documents deleted", ?_assertEqual(Deletes, deletes())}
    ].

import(Path, Lookup, Upload) ->
    meck:expect('kz_datamgr', 'open_doc', fun(_Db, ?ID) -> Lookup end),
    meck:expect('kz_datamgr', 'put_attachment', fun(_Db, ?ID, <<"vm-test.wav">>, _Contents, _Options) -> Upload end),
    kazoo_media_maintenance:import_prompt(Path, <<"en-us">>).

deletes() ->
    meck:num_calls('kz_datamgr', 'del_doc', '_').

setup() ->
    meck:new('kz_datamgr', ['passthrough']),
    meck:expect('kz_datamgr', 'db_create', fun(_Db) -> 'true' end),
    meck:expect('kz_datamgr', 'update_doc', fun(_Db, ?ID, _Update) -> {'ok', ?NO_AUDIO} end),
    meck:expect('kz_datamgr', 'del_doc', fun(_Db, ?ID) -> {'ok', ?NO_AUDIO} end),
    Dir = filename:join(["/tmp", kz_binary:rand_hex(8)]),
    Path = filename:join(Dir, "vm-test.wav"),
    'ok' = filelib:ensure_dir(Path),
    'ok' = file:write_file(Path, <<"RIFF">>),
    Path.

cleanup(Path) ->
    _ = file:delete(Path),
    _ = file:del_dir(filename:dirname(Path)),
    meck:unload('kz_datamgr').
