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
