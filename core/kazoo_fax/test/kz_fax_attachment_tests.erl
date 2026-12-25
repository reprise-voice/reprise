%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Fetching the document a fax job names by URL.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(kz_fax_attachment_tests).

-include_lib("eunit/include/eunit.hrl").

-define(URL, <<"http://files.example.test/fax.pdf">>).

fetch_url_test_() ->
    {'foreach'
    ,fun setup/0
    ,fun cleanup/1
    ,[{"a document that is there is returned with its content type"
      ,fun() ->
               url_answers({'ok', 200, [{"content-type", "application/pdf; charset=binary"}], <<"%PDF">>}),
               ?assertEqual({'ok', <<"%PDF">>, <<"application/pdf">>}, kz_fax_attachment:fetch_url(job()))
       end
      }
     ,{"a URL that answers 404 is an error"
      ,fun() ->
               url_answers({'ok', 404, [], <<>>}),
               ?assertMatch({'error', <<_/binary>>}, kz_fax_attachment:fetch_url(job()))
       end
      }
     ,{"a URL that cannot be reached is an error"
      ,fun() ->
               url_answers({'error', 'econnrefused'}),
               ?assertMatch({'error', <<_/binary>>}, kz_fax_attachment:fetch_url(job()))
       end
      }
     ,{"saving a job whose URL answers 404 is an error, as crossbar expects"
      ,fun() ->
               url_answers({'ok', 404, [], <<>>}),
               ?assertMatch({'error', <<_/binary>>}
                           ,kz_fax_attachment:save_outbound(<<"faxes">>, job(), 'undefined', 'undefined')
                           )
       end
      }
     ]
    }.

setup() ->
    meck:new('kz_http', ['non_strict']),
    meck:new('kapps_config', ['non_strict']),
    meck:expect('kapps_config', 'get_is_true', fun(_Cat, _Key, Default) -> Default end),
    'ok'.

cleanup(_) ->
    meck:unload(['kz_http', 'kapps_config']).

url_answers(Answer) ->
    meck:expect('kz_http', 'req', fun('get', ?URL, _Headers, _Body) -> Answer end).

job() ->
    kz_json:from_list_recursive([{<<"_id">>, <<"job1">>}
                                ,{<<"document">>, [{<<"url">>, ?URL}]}
                                ]).

%% The document of a fax is a row {Id, Doc}, an attachment is {{Id, Name}, Content}
original_test_() ->
    {'foreach'
    ,fun setup_db/0
    ,fun cleanup_db/1
    ,[{"the original is saved without a conversion"
      ,fun() ->
               ?assertEqual('ok', save_original()),
               ?assertEqual([{<<"original_file.pdf">>, <<"%PDF">>}], attachments()),
               ?assertNot(meck:called('kz_convert', 'fax', '_'))
       end
      }
     ,{"an attachment that cannot be saved is an error, at once"
      ,fun() ->
               meck:expect('kz_datamgr', 'put_attachment', fun(_, _, _, _, _) -> {'error', 'timeout'} end),
               ?assertEqual({'error', 'timeout'}, save_original()),
               ?assertEqual(1, meck:num_calls('kz_datamgr', 'put_attachment', '_'))
       end
      }
     ,{"an error of an attachment store is an error"
      ,fun() ->
               meck:expect('kz_datamgr', 'put_attachment', fun(_, _, _, _, _) -> {'error', 'timeout', []} end),
               ?assertEqual({'error', 'timeout'}, save_original())
       end
      }
     ,{"converting adds the fax file, the PDF and the page count"
      ,fun() ->
               'ok' = save_original(),
               {'ok', Doc} = kz_fax_attachment:convert_original(<<"faxes">>, saved()),
               ?assertEqual(2, kzd_fax:pages(Doc)),
               ?assertEqual(2, kzd_fax:pages(saved())),
               ?assertEqual([{<<"fax_file.tiff">>, <<"TIFF">>}
                            ,{<<"original_file.pdf">>, <<"%PDF">>}
                            ,{<<"pdf_file.pdf">>, <<"PDF of the TIFF">>}
                            ]
                           ,attachments()
                           )
       end
      }
     ,{"a fax is converted once"
      ,fun() ->
               'ok' = save_original(),
               {'ok', Doc} = kz_fax_attachment:convert_original(<<"faxes">>, saved()),
               meck:reset('kz_convert'),
               ?assertEqual({'ok', Doc}, kz_fax_attachment:convert_original(<<"faxes">>, Doc)),
               ?assertNot(meck:called('kz_convert', 'fax', '_'))
       end
      }
     ,{"a fax without an original is left alone"
      ,fun() -> ?assertEqual({'ok', job()}, kz_fax_attachment:convert_original(<<"faxes">>, job())) end
      }
     ,{"a document that cannot be converted is an error, and stays unconverted"
      ,fun() ->
               'ok' = save_original(),
               meck:expect('kz_convert', 'fax', fun(_, _, _, _) -> {'error', <<"convert command failed">>} end),
               ?assertMatch({'error', _}, kz_fax_attachment:convert_original(<<"faxes">>, saved())),
               ?assertEqual('undefined', kzd_fax:pages(saved()))
       end
      }
     ,{"a fax file made on demand is the one that is stored"
      ,fun() ->
               'ok' = save_original(),
               {'ok', <<"TIFF">>, _, _} = kz_fax_attachment:fetch_faxable(<<"faxes">>, saved()),
               ?assertEqual(<<"TIFF">>, props:get_value(<<"fax_file.tiff">>, attachments()))
       end
      }
     ]
    }.

save_original() ->
    kz_fax_attachment:save_original(<<"faxes">>, job(), <<"%PDF">>, <<"application/pdf">>).

saved() -> ets:lookup_element(?MODULE, <<"job1">>, 2).

attachments() ->
    lists:sort([{Name, Content} || {{<<"job1">>, Name}, Content} <- ets:tab2list(?MODULE)]).

setup_db() ->
    ?MODULE = ets:new(?MODULE, ['named_table', 'public']),
    [meck:new(Module, ['non_strict']) || Module <- ['kapps_config', 'kz_convert', 'kz_datamgr']],
    meck:expect('kapps_config', 'get_is_true', fun(_Cat, _Key, Default) -> Default end),
    meck:expect('kapps_config', 'get_integer', fun(_Cat, _Key, Default) -> Default end),
    meck:expect('kz_convert', 'fax'
               ,fun(<<"application/pdf">>, <<"image/tiff">>, <<"%PDF">>, _) -> {'ok', <<"TIFF">>, [{<<"page_count">>, 2}]};
                   (<<"image/tiff">>, <<"application/pdf">>, <<"TIFF">>, _) -> {'ok', <<"PDF of the TIFF">>}
                end
               ),
    meck:expect('kz_datamgr', 'open_doc', fun(<<"faxes">>, Id) -> {'ok', ets:lookup_element(?MODULE, Id, 2)} end),
    meck:expect('kz_datamgr', 'save_doc', fun(<<"faxes">>, Doc) -> save(kz_doc:set_revision(Doc, <<"1-a">>)) end),
    meck:expect('kz_datamgr', 'fetch_attachment', fun(<<"faxes">>, Id, Name) -> {'ok', ets:lookup_element(?MODULE, {Id, Name}, 2)} end),
    meck:expect('kz_datamgr', 'put_attachment'
               ,fun(<<"faxes">>, Id, Name, Content, [{'content_type', CT}]) ->
                        ets:insert(?MODULE, {{Id, Name}, Content}),
                        Stub = kz_json:from_list([{<<"content_type">>, CT}]),
                        save(kz_json:set_value([<<"_attachments">>, Name], Stub, ets:lookup_element(?MODULE, Id, 2)))
                end
               ).

save(Doc) ->
    ets:insert(?MODULE, {kz_doc:id(Doc), Doc}),
    {'ok', Doc}.

cleanup_db(_) ->
    ets:delete(?MODULE),
    meck:unload(['kapps_config', 'kz_convert', 'kz_datamgr']).
