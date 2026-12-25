%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2014-2024, 2600Hz
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(fax_smtp_tests).

-include_lib("eunit/include/eunit.hrl").

-define(FROM, <<"kazoo@2600hz.com">>).
-define(DATE, <<"Fri, 21 Feb 2020 11:06:41 -0600">>).
-define(SUBJECT, <<"Test attachment unpacking and decoding">>).

-define(TEXT, <<"Please find the attached PDF">>).

decode_email_test() ->
    BaseDir = filename:join(code:lib_dir('fax'), "test"),
    {'ok', PDF} = file:read_file(filename:join([BaseDir, "pdf.pdf"])),
    Encoded = base64:encode(PDF),

    Boundary = kz_binary:rand_hex(4),

    Email = create_email(Encoded, Boundary),

    {T, S, Hs, Ps, Body} = fax_smtp:decode_data(Email),

    ?assertEqual(<<"multipart">>, T),
    ?assertEqual(<<"mixed">>, S),

    ?assertEqual(?FROM, props:get_value(<<"From">>, Hs)),
    ?assertEqual(?DATE, props:get_value(<<"Date">>, Hs)),
    ?assertEqual(?SUBJECT, props:get_value(<<"Subject">>, Hs)),

    ?assertEqual(Boundary, props:get_value(<<"boundary">>, fax_smtp:get_parameter(<<"content_type_params">>, Ps))),

    ?assertEqual(2, length(Body)),

    [{PTType, PTSubType
     ,_PTHeaders, _PTParameters
     ,PTBody
     }
    ,{PDFType, PDFSubType
     ,_PDFHeaders, _PDFParameters
     ,PDFBody
     }
    ] = Body,

    ?assertEqual(<<"text">>, PTType),
    ?assertEqual(<<"plain">>, PTSubType),
    ?assertEqual(?TEXT, PTBody),

    ?assertEqual(<<"application">>, PDFType),
    ?assertEqual(<<"pdf">>, PDFSubType),
    ?assertEqual(PDF, PDFBody).

create_email(Attachment, Boundary) ->
    Email = ["From: ", ?FROM, "\r\n"
            ,"Date: ", ?DATE, "\r\n"
            ,"Subject: ", ?SUBJECT, "\r\n"
            ,"Content-type: multipart/mixed; boundary=\"", Boundary, "\"\r\n"
            ,"\r\n"
            ,"--", Boundary, "\r\n"
            ,"Content-Type: text/plain; charset=utf-8\r\n"
            ,"Content-Disposition: inline\r\n"
            ,"\r\n"
            ,?TEXT, "\r\n"
            ,"--", Boundary, "\r\n"
            ,"Content-Type: application/pdf; charset=utf-8\r\n"
            ,"Content-Disposition: attachment; filename=\"pdf.pdf\"\r\n"
            ,"Content-Transfer-Encoding: base64\r\n"
            ,"\r\n"
            ,Attachment, "\r\n\r\n"
            ,"--", Boundary, "--\r\n"
            ],
    iolist_to_binary(Email).

%% The tests below run the callbacks in the order an SMTP session calls them,
%% with the database mocked.
-define(ACCOUNT_ID, <<"account0000000000000000000000001">>).
-define(FAXBOX_DOMAIN, <<"box.fax.example.com">>).
-define(REALM, <<"realm.example.com">>).

allowed_senders_test_() ->
    Plain = [<<"pat@example.com">>],
    Tagged = [<<"pat+fax@example.com">>],
    Pattern = [<<".*@example\\.com">>],
    Allowed = [{"a plain address", Plain, <<"PAT@Example.com">>}
              ,{"a plain address with capitals", [<<"Pat@Example.com">>], <<"pat@example.com">>}
              ,{"a plain address with a + in it", Tagged, <<"pat+fax@example.com">>}
              ,{"a pattern that covers the whole address", Pattern, <<"pat@example.com">>}
              ,{"a pattern with its own anchors", [<<"^.+@example\\.com$">>], <<"pat@example.com">>}
              ,{"either side of an alternative", [<<"pat|pat@example\\.com">>], <<"pat@example.com">>}
              ,{"a pattern after one that is not valid", [<<"*@example.com">> | Pattern], <<"pat@example.com">>}
              ],
    Refused = [{"a longer domain", Plain, <<"pat@example.com.attacker.net">>}
              ,{"a longer user", Plain, <<"notpat@example.com">>}
              ,{"another character in place of a dot", [<<"pat@mail.example.com">>], <<"pat@mailxexample.com">>}
              ,{"a + read as a repetition", Tagged, <<"pattfax@example.com">>}
              ,{"a longer domain than the pattern's", Pattern, <<"pat@example.com.attacker.net">>}
              ,{"a line break after the pattern", Pattern, <<"pat@example.com\n">>}
              ,{"part of an alternative", [<<"pat@example\\.com|sam@example\\.com">>], <<"sam@example.com.attacker.net">>}
              ,{"a pattern that closes the group around it", [<<"pat)|(?:sam">>], <<"sam@attacker.net">>}
              ,{"a pattern that is not valid", [<<"*@example.com">>], <<"pat@example.com">>}
              ,{"an empty entry", [<<>>], <<"pat@example.com">>}
              ,{"an empty entry and no sender", [<<>>], <<>>}
              ],
    {'foreach'
    ,fun setup/0
    ,fun cleanup/1
    ,[{Path ++ " allows " ++ Name, fun() -> ?assertMatch({'ok', _}, send_from(From, Domain, Entries)) end}
      || {Path, Domain} <- sender_paths(), {Name, Entries, From} <- Allowed
     ]
     ++ [{Path ++ " refuses " ++ Name, fun() -> ?assertMatch({'error', "554" ++ _, _}, send_from(From, Domain, Entries)) end}
         || {Path, Domain} <- sender_paths(), {Name, Entries, From} <- Refused
        ]
    }.

%% A faxbox is found by its own domain, or by the realm of the account and then
%% by the sender
sender_paths() ->
    [{"the faxbox", ?FAXBOX_DOMAIN}
    ,{"the realm", ?REALM}
    ].

%% A 554 makes the sender's mail server give up, and a 451 makes it try again.
lookup_failure_test_() ->
    Lookups = [{"the faxbox", ?FAXBOX_DOMAIN, <<"faxbox/email_address">>}
              ,{"the realm", ?REALM, <<"accounts/listing_by_realm">>}
              ,{"the faxboxes of the account", ?REALM, <<"faxbox/email_permissions">>}
              ],
    {'foreach'
    ,fun setup/0
    ,fun cleanup/1
    ,[{"an error looking for " ++ Name ++ " is temporary"
      ,fun() -> ?assertMatch({'error', "451" ++ _, _}, send_without(View, Domain, <<"pat@example.com">>)) end
      }
      || {Name, Domain, View} <- Lookups
     ]
     ++ [{"an error looking for the user does not matter when a rule lets the sender in"
         ,fun() -> ?assertMatch({'ok', _}, send_without(<<"users/list_by_email">>, ?REALM, <<"pat@example.com">>)) end
         }
        ,{"and is temporary when none does"
         ,fun() -> ?assertMatch({'error', "451" ++ _, _}, send_without(<<"users/list_by_email">>, ?REALM, <<"sam@example.com">>)) end
         }
        ,{"an address that is not there is refused for good"
         ,fun() -> ?assertMatch({'error', "554" ++ _, _}, send_from(<<"pat@example.com">>, <<"nobody.example.com">>, [<<"pat@example.com">>])) end
         }
        ,{"an error opening the owner is temporary for a sender who may be the owner"
         ,fun() ->
                  ?assertMatch({'error', "451" ++ _, _}, send_to_owned(<<"owner@example.com">>, {'error', 'timeout'})),
                  'ok' = meck:wait('kazoo_modb', 'save_doc', '_', 1000)
          end
         }
        ,{"but not for one who is allowed anyway"
         ,fun() -> ?assertMatch({'ok', _}, send_to_owned(<<"pat@example.com">>, {'error', 'timeout'})) end
         }
        ,{"an owner who was deleted is no error"
         ,fun() -> ?assertMatch({'error', "554" ++ _, _}, send_to_owned(<<"owner@example.com">>, {'error', 'not_found'})) end
         }
        ]
    }.

send_without(View, Domain, From) ->
    faxbox_allows([<<"pat@example.com">>], [], View),
    try_to_send(From, Domain).

send_to_owned(From, Opened) ->
    faxbox_allows([<<"pat@example.com">>], [{<<"owner_id">>, <<"owner1">>}], 'undefined'),
    meck:expect('kz_datamgr', 'open_cache_doc', fun(_Db, <<"owner1">>) -> Opened end),
    try_to_send(From, ?FAXBOX_DOMAIN).

%% Anybody can be refused, as often as they like.
refusals_logged_test_() ->
    {'foreach'
    ,fun setup/0
    ,fun cleanup/1
    ,[{"a refusal is saved while there are few", fun() -> ?assertEqual(1, logged(<<"sam@attacker.net">>, 'true')) end}
     ,{"and not once there are too many", fun() -> ?assertEqual(0, logged(<<"sam@attacker.net">>, 'false')) end}
     ,{"what goes wrong for an allowed sender always is", fun() -> ?assertEqual(1, logged(<<"pat@example.com">>, 'false')) end}
     ]
    }.

%% How many documents an email without a fax in it leaves
logged(From, FewRefused) ->
    meck:expect('kz_buckets', 'consume_tokens', fun(<<"fax">>, <<"smtp_refusals/", _/binary>>, 1) -> FewRefused end),
    case send_from(From, ?FAXBOX_DOMAIN, [<<"pat@example.com">>]) of
        {'error', "554" ++ _, _State} -> 'ok';
        {'ok', State} ->
            Email = <<"From: pat@example.com\r\nContent-Type: text/plain\r\n\r\nhello">>,
            _ = fax_smtp:handle_DATA(From, [<<"5551234567@", ?FAXBOX_DOMAIN/binary>>], Email, State)
    end,
    timer:sleep(100), %% errors are reported by another process
    meck:num_calls('kazoo_modb', 'save_doc', '_').

send_from(From, Domain, Entries) ->
    faxbox_allows(Entries),
    try_to_send(From, Domain).

try_to_send(From, Domain) ->
    {'ok', State} = fax_smtp:handle_MAIL(From, new_session()),
    fax_smtp:handle_RCPT(<<"5551234567@", Domain/binary>>, State).

%% A message is answered once its faxes are in the database, so what is there
%% when `handle_DATA' returns is what the sender was told
save_before_answer_test_() ->
    {'foreach'
    ,fun setup_faxes/0
    ,fun cleanup_faxes/1
    ,[{"a fax is saved before the message is acknowledged", fun saved_before_answer/0}
     ,{"each message of a session is faxed", fun two_messages/0}
     ,{"each recipient of a message is faxed", fun two_recipients/0}
     ,{"a refused recipient does not stop the others", fun refused_recipient/0}
     ,{"a refused sender does not stop the next message", fun refused_sender/0}
     ,{"RSET forgets the recipients", fun reset_recipients/0}
     ,{"a recipient needs a sender first", fun recipient_before_sender/0}
     ,{"a database that is away is a temporary failure", fun database_away/0}
     ,{"a crash while saving is a temporary failure", fun save_crashes/0}
     ,{"none of the recipients is faxed when one cannot be stored", fun second_not_stored/0}
     ,{"the faxes of a message become pending in one request", fun pending_at_once/0}
     ,{"none of the recipients is faxed when the request to set them to pending fails", fun none_pending/0}
     ,{"none of the recipients is faxed when one cannot be set to pending", fun second_not_pending/0}
     ,{"the end of the session saves nothing more", fun session_ends/0}
     ,{"a refused recipient is reported", fun refusal_reported/0}
     ,{"the sender is not emailed about a temporary failure", fun temporary_failure_reported/0}
     ]
    }.

saved_before_answer() ->
    {Answer, _State} = send(new_session(), [<<"5551230001">>]),
    ?assertMatch({'ok', _}, Answer),
    ?assertEqual([<<"+15551230001">>], pending_numbers()).

two_messages() ->
    {First, State} = send(new_session(), [<<"5551230001">>]),
    {Second, _} = send(State, [<<"5551230002">>]),
    ?assertMatch([{'ok', _}, {'ok', _}], [First, Second]),
    ?assertEqual([<<"+15551230001">>, <<"+15551230002">>], pending_numbers()).

two_recipients() ->
    {Answer, _State} = send(new_session(), [<<"5551230001">>, <<"5551230002">>]),
    ?assertMatch({'ok', _}, Answer),
    ?assertEqual([<<"+15551230001">>, <<"+15551230002">>], pending_numbers()).

refused_recipient() ->
    {'ok', State} = fax_smtp:handle_MAIL(?FROM, new_session()),
    {'error', "554" ++ _, State1} = fax_smtp:handle_RCPT(rcpt(<<"nobody">>), State),
    {'ok', State2} = fax_smtp:handle_RCPT(rcpt(<<"5551230001">>), State1),
    {'ok', _, _} = fax_smtp:handle_DATA(?FROM, [rcpt(<<"5551230001">>)], email(), State2),
    ?assertEqual([<<"+15551230001">>], pending_numbers()).

refused_sender() ->
    {'ok', State} = fax_smtp:handle_MAIL(<<"sam@example.com">>, new_session()),
    {'error', "554" ++ _, State1} = fax_smtp:handle_RCPT(rcpt(<<"5551230001">>), State),
    {Answer, _} = send(State1, [<<"5551230002">>]),
    ?assertMatch({'ok', _}, Answer),
    ?assertEqual([<<"+15551230002">>], pending_numbers()).

reset_recipients() ->
    {'ok', State} = fax_smtp:handle_MAIL(?FROM, new_session()),
    {'ok', State1} = fax_smtp:handle_RCPT(rcpt(<<"5551230001">>), State),
    {Answer, _} = send(fax_smtp:handle_RSET(State1), [<<"5551230002">>]),
    ?assertMatch({'ok', _}, Answer),
    ?assertEqual([<<"+15551230002">>], pending_numbers()).

recipient_before_sender() ->
    ?assertMatch({'error', "503" ++ _, _}, fax_smtp:handle_RCPT(rcpt(<<"5551230001">>), new_session())).

database_away() ->
    meck:expect('kz_fax_attachment', 'save_original', fun(_Db, _Doc, _Content, _CT) -> {'error', 'timeout'} end),
    ?assertMatch({{'error', "451" ++ _}, _}, send(new_session(), [<<"5551230001">>])),
    ?assertEqual([], ets:tab2list('fax_smtp_tests')).

save_crashes() ->
    meck:expect('kz_fax_attachment', 'save_original', fun(_Db, _Doc, _Content, _CT) -> error({'badmatch', {'error', 'timeout'}}) end),
    ?assertMatch({{'error', "451" ++ _}, _}, send(new_session(), [<<"5551230001">>])).

second_not_stored() ->
    meck:expect('kz_fax_attachment', 'save_original', fun(_Db, Doc, _Content, _CT) -> unless_second(Doc, fun store/1) end),
    {Answer, State} = send(new_session(), [<<"5551230001">>, <<"5551230002">>]),
    ?assertMatch({'error', "451" ++ _}, Answer),
    ?assertEqual([], ets:tab2list('fax_smtp_tests')),
    ?assertMatch({{'ok', _}, _}, send(State, [<<"5551230003">>])).

pending_at_once() ->
    {{'ok', _}, _} = send(new_session(), [<<"5551230001">>, <<"5551230002">>]),
    ?assertEqual(1, meck:num_calls('kz_datamgr', 'save_docs', '_')),
    ?assertMatch([_, _], meck:capture('first', 'kz_datamgr', 'save_docs', '_', 2)).

none_pending() ->
    meck:expect('kz_datamgr', 'save_docs', fun(<<"faxes">>, _Docs) -> {'error', 'timeout'} end),
    {Answer, _State} = send(new_session(), [<<"5551230001">>, <<"5551230002">>]),
    ?assertMatch({'error', "451" ++ _}, Answer),
    ?assertEqual([], ets:tab2list('fax_smtp_tests')).

second_not_pending() ->
    Save = fun(Doc) ->
                   case unless_second(Doc, fun store/1) of
                       'ok' -> saved(Doc);
                       {'error', Error} -> kz_json:from_list([{<<"id">>, kz_doc:id(Doc)}, {<<"error">>, Error}])
                   end
           end,
    meck:expect('kz_datamgr', 'save_docs', fun(<<"faxes">>, Docs) -> {'ok', [Save(Doc) || Doc <- Docs]} end),
    {Answer, _State} = send(new_session(), [<<"5551230001">>, <<"5551230002">>]),
    ?assertMatch({'error', "451" ++ _}, Answer),
    ?assertEqual([], ets:tab2list('fax_smtp_tests')).

session_ends() ->
    {_Answer, State} = send(new_session(), [<<"5551230001">>]),
    Saved = ets:tab2list('fax_smtp_tests'),
    fax_smtp:terminate('normal', State),
    timer:sleep(50),
    ?assertEqual(Saved, ets:tab2list('fax_smtp_tests')).

refusal_reported() ->
    {'ok', State} = fax_smtp:handle_MAIL(?FROM, new_session()),
    {'error', _, _} = fax_smtp:handle_RCPT(rcpt(<<"nobody">>), State),
    'ok' = meck:wait('kazoo_modb', 'save_doc', [?ACCOUNT_ID, '_'], 1000).

temporary_failure_reported() ->
    database_away(),
    'ok' = meck:wait('kz_amqp_worker', 'cast', '_', 1000),
    ?assertNot(meck:called('kapps_notify_publisher', 'cast', '_')).

send(State, Numbers) ->
    To = [rcpt(Number) || Number <- Numbers],
    {'ok', State1} = fax_smtp:handle_MAIL(?FROM, State),
    State2 = lists:foldl(fun(Rcpt, StateAcc) ->
                                 {'ok', NewState} = fax_smtp:handle_RCPT(Rcpt, StateAcc),
                                 NewState
                         end
                        ,State1
                        ,To
                        ),
    {Result, Reply, State3} = fax_smtp:handle_DATA(?FROM, To, email(), State2),
    {{Result, Reply}, State3}.

rcpt(Number) -> <<Number/binary, "@", ?FAXBOX_DOMAIN/binary>>.

email() -> create_email(base64:encode(<<"%PDF-1.4">>), <<"boundary">>).

setup_faxes() ->
    Mocked = setup(),
    meck:new('kz_fax_attachment', ['non_strict']),
    'fax_smtp_tests' = ets:new('fax_smtp_tests', ['named_table', 'public']),
    faxbox_allows([?FROM]),
    meck:expect('kz_fax_attachment', 'save_original', fun(<<"faxes">>, Doc, <<"%PDF-1.4">>, <<"application/pdf">>) -> store(Doc) end),
    meck:expect('kz_datamgr', 'open_docs'
               ,fun(<<"faxes">>, Ids) ->
                        {'ok', [kz_json:from_list([{<<"doc">>, ets:lookup_element('fax_smtp_tests', Id, 2)}]) || Id <- Ids]}
                end
               ),
    meck:expect('kz_datamgr', 'save_docs'
               ,fun(<<"faxes">>, Docs) ->
                        lists:foreach(fun store/1, Docs),
                        {'ok', [saved(Doc) || Doc <- Docs]}
                end
               ),
    meck:expect('kz_datamgr', 'del_docs'
               ,fun(<<"faxes">>, Ids) ->
                        _ = [ets:delete('fax_smtp_tests', Id) || Id <- Ids],
                        {'ok', []}
                end
               ),
    ['kz_fax_attachment' | Mocked].

cleanup_faxes(Mocked) ->
    ets:delete('fax_smtp_tests'),
    cleanup(Mocked).

store(Doc) ->
    ets:insert('fax_smtp_tests', {kz_doc:id(Doc), Doc}),
    'ok'.

saved(Doc) ->
    kz_json:from_list([{<<"ok">>, 'true'}, {<<"id">>, kz_doc:id(Doc)}]).

unless_second(Doc, Fun) ->
    case kz_json:get_value(<<"to_number">>, Doc) of
        <<"+15551230002">> -> {'error', 'timeout'};
        _Number -> Fun(Doc)
    end.

pending_numbers() ->
    lists:sort([kz_json:get_value(<<"to_number">>, Doc)
                || {_Id, Doc} <- ets:tab2list('fax_smtp_tests'),
                   <<"pending">> =:= kz_json:get_value(<<"pvt_job_status">>, Doc)
               ]).

new_session() ->
    {'ok', _Banner, State} = fax_smtp:init("localhost", 1, {127,0,0,1}, []),
    State.

setup() ->
    Mocked = ['kapps_account_config', 'kapps_config', 'kapps_notify_publisher', 'kazoo_modb'
             ,'knm_converters', 'kz_amqp_worker', 'kz_buckets', 'kz_datamgr', 'kz_json_schema', 'kzd_fax_box'
             ],
    [meck:new(Module, ['non_strict']) || Module <- Mocked],
    meck:expect('kapps_config', 'get_integer', fun(_Cat, _Key, Default) -> Default end),
    meck:expect('kapps_config', 'get_pos_integer', fun(_Cat, _Key, Default) -> Default end),
    meck:expect('kz_buckets', 'start_bucket', fun(_App, _Name, 20, 20, 'hour') -> 'exists' end),
    meck:expect('kz_buckets', 'consume_tokens', fun(_App, _Name, 1) -> 'true' end),
    meck:expect('kapps_config', 'get_is_true', fun(_Cat, _Key, Default) -> Default end),
    meck:expect('knm_converters', 'is_reconcilable', fun(_Number, ?ACCOUNT_ID) -> 'true' end),
    meck:expect('knm_converters', 'normalize', fun(Number, ?ACCOUNT_ID) -> <<"+1", Number/binary>> end),
    meck:expect('kz_json_schema', 'add_defaults', fun(JObj, <<"faxes">>) -> JObj end),
    meck:expect('kzd_fax_box', 'retries', fun(_Doc, Default) -> Default end),
    meck:expect('kzd_fax_box', 'timezone', fun(_Doc) -> <<"UTC">> end),
    meck:expect('kapps_config', 'get', fun(_Cat, _Key, Default) -> Default end),
    meck:expect('kapps_account_config', 'get_global', fun(_AccountId, _Cat, _Key, Default) -> Default end),
    meck:expect('kazoo_modb', 'get_modb', fun(AccountId) -> AccountId end),
    meck:expect('kazoo_modb', 'save_doc', fun(_AccountId, Doc) -> {'ok', Doc} end),
    meck:expect('kapps_notify_publisher', 'cast', fun(_Message, _Fun) -> 'ok' end),
    meck:expect('kz_amqp_worker', 'cast', fun(_Message, _Fun) -> 'ok' end),
    Mocked.

cleanup(Mocked) ->
    timer:sleep(20), %% errors are reported by another process
    meck:unload(Mocked).

faxbox_allows(Entries) ->
    faxbox_allows(Entries, [], 'undefined').

faxbox_allows(Entries, Props, FailingView) ->
    Faxbox = kz_json:from_list([{<<"_id">>, <<"faxbox1">>}
                               ,{<<"pvt_account_id">>, ?ACCOUNT_ID}
                               ,{<<"pvt_reseller_id">>, ?ACCOUNT_ID}
                               ,{<<"smtp_permission_list">>, Entries}
                                | Props
                               ]),
    ByEntry = [kz_json:from_list([{<<"key">>, kz_term:to_lower_binary(Entry)}, {<<"doc">>, Faxbox}])
               || Entry <- Entries
              ],
    meck:expect('kz_datamgr', 'get_results'
               ,fun(_Db, View, _Options) when View =:= FailingView -> {'error', 'timeout'};
                   (_Db, <<"faxbox/email_address">>, [{'key', ?FAXBOX_DOMAIN} | _]) ->
                        {'ok', [kz_json:from_list([{<<"doc">>, Faxbox}])]};
                   (_Db, <<"faxbox/email_address">>, _Options) -> {'ok', []};
                   (_Db, <<"accounts/listing_by_realm">>, [{'key', ?REALM}]) ->
                        {'ok', [kz_json:from_list([{<<"id">>, ?ACCOUNT_ID}])]};
                   (_Db, <<"accounts/listing_by_realm">>, _Options) -> {'ok', []};
                   (_Db, <<"users/list_by_email">>, _Options) -> {'ok', []};
                   (_Db, <<"faxbox/email_permissions">>, _Options) -> {'ok', ByEntry}
                end
               ).
