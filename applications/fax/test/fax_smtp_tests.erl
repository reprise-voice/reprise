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
-define(RCPT, <<"5551234567@", ?FAXBOX_DOMAIN/binary>>).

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

send_from(From, Domain, Entries) ->
    faxbox_allows(Entries),
    {'ok', State} = fax_smtp:handle_MAIL(From, new_session()),
    fax_smtp:handle_RCPT(<<"5551234567@", Domain/binary>>, State).

new_session() ->
    {'ok', _Banner, State} = fax_smtp:init("localhost", 1, {127,0,0,1}, []),
    State.

setup() ->
    Mocked = ['kapps_config', 'knm_converters', 'kz_datamgr', 'kz_json_schema', 'kzd_fax_box'],
    [meck:new(Module, ['non_strict']) || Module <- Mocked],
    meck:expect('kapps_config', 'get_integer', fun(_Cat, _Key, Default) -> Default end),
    meck:expect('kapps_config', 'get_is_true', fun(_Cat, _Key, Default) -> Default end),
    meck:expect('knm_converters', 'is_reconcilable', fun(_Number, ?ACCOUNT_ID) -> 'true' end),
    meck:expect('knm_converters', 'normalize', fun(Number, ?ACCOUNT_ID) -> <<"+1", Number/binary>> end),
    meck:expect('kz_json_schema', 'add_defaults', fun(JObj, <<"faxes">>) -> JObj end),
    meck:expect('kzd_fax_box', 'retries', fun(_Doc, Default) -> Default end),
    meck:expect('kzd_fax_box', 'timezone', fun(_Doc) -> <<"UTC">> end),
    Mocked.

cleanup(Mocked) ->
    meck:unload(Mocked).

faxbox_allows(Entries) ->
    Faxbox = kz_json:from_list([{<<"_id">>, <<"faxbox1">>}
                               ,{<<"pvt_account_id">>, ?ACCOUNT_ID}
                               ,{<<"pvt_reseller_id">>, ?ACCOUNT_ID}
                               ,{<<"smtp_permission_list">>, Entries}
                               ]),
    ByEntry = [kz_json:from_list([{<<"key">>, kz_term:to_lower_binary(Entry)}, {<<"doc">>, Faxbox}])
               || Entry <- Entries
              ],
    meck:expect('kz_datamgr', 'get_results'
               ,fun(_Db, <<"faxbox/email_address">>, [{'key', ?FAXBOX_DOMAIN} | _]) ->
                        {'ok', [kz_json:from_list([{<<"doc">>, Faxbox}])]};
                   (_Db, <<"faxbox/email_address">>, _Options) -> {'ok', []};
                   (_Db, <<"accounts/listing_by_realm">>, [{'key', ?REALM}]) ->
                        {'ok', [kz_json:from_list([{<<"id">>, ?ACCOUNT_ID}])]};
                   (_Db, <<"users/list_by_email">>, _Options) -> {'ok', []};
                   (_Db, <<"faxbox/email_permissions">>, _Options) -> {'ok', ByEntry}
                end
               ).
