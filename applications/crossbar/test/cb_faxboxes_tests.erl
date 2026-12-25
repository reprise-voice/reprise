%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(cb_faxboxes_tests).

-include_lib("eunit/include/eunit.hrl").

-define(ACCOUNT_ID, <<"c959c8f96db9891f99e6f655d1aeb503">>).
-define(OTHER_ID, <<"0f3b1e3c0a5d4d0f8d1c2b3a49586776">>).
-define(DOMAIN, <<"fax.example.com">>).

%% Email to a faxbox's custom domain goes to the faxbox, whoever the domain
%% belongs to. The records are as inet_res gives them.
custom_domain_test_() ->
    Mine = [[binary_to_list(?ACCOUNT_ID)]],
    Tests = [{"a domain whose record names the account is taken", 'success', ?DOMAIN, 'undefined', Mine}
            ,{"in capitals too", 'success', <<"Fax.Example.com">>, 'undefined', Mine}
            ,{"and one whose record is in two strings"
             ,'success', ?DOMAIN, 'undefined', [["c959c8f96db9891f", "99e6f655d1aeb503"]]
             }
            ,{"and one that also has another record", 'success', ?DOMAIN, 'undefined', [["something else"] | Mine]}
            ,{"a domain without a record is not", 'error', ?DOMAIN, 'undefined', []}
            ,{"nor one that names another account", 'error', ?DOMAIN, 'undefined', [[binary_to_list(?OTHER_ID)]]}
            ,{"the domain a faxbox has already is not asked about", 'success', ?DOMAIN, <<"FAX.example.com">>, []}
            ,{"another one is", 'error', ?DOMAIN, <<"old.example.com">>, []}
            ,{"a faxbox needs no custom domain", 'success', 'undefined', 'undefined', []}
            ],
    {'setup'
    ,fun() ->
             meck:new(['kz_datamgr', 'kz_network_utils'], ['passthrough']),
             meck:expect('kz_datamgr', 'get_results', fun(_, <<"faxbox/email_address">>, _) -> {'ok', []} end)
     end
    ,fun(_) -> meck:unload() end
    ,[{Name, fun() -> ?assertEqual(Status, status(Domain, Current, Records)) end}
      || {Name, Status, Domain, Current, Records} <- Tests
     ]
    }.

%% The error has the record, so that a client can show it.
missing_record_test_() ->
    {'setup'
    ,fun() ->
             meck:new(['kz_datamgr', 'kz_network_utils'], ['passthrough']),
             meck:expect('kz_datamgr', 'get_results', fun(_, <<"faxbox/email_address">>, _) -> {'ok', []} end)
     end
    ,fun(_) -> meck:unload() end
    ,fun() ->
             {'error', {400, _, Errors}} = cb_context:response(validate(?DOMAIN, 'undefined', [])),
             Error = kz_json:get_value([<<"custom_smtp_email_address">>, <<"forbidden">>], Errors),
             ?assertEqual(<<"_reprise-fax.fax.example.com">>, kz_json:get_value(<<"txt_name">>, Error)),
             ?assertEqual(?ACCOUNT_ID, kz_json:get_value(<<"txt_value">>, Error))
     end
    }.

status(Domain, Current, Records) ->
    cb_context:resp_status(validate(Domain, Current, Records)).

validate(Domain, Current, Records) ->
    meck:expect('kz_network_utils', 'lookup_dns', fun(<<"_reprise-fax.fax.example.com">>, 'txt') -> {'ok', Records} end),
    cb_faxboxes:validate_email_address(
      cb_context:setters(cb_context:new()
                        ,[{fun cb_context:set_account_id/2, ?ACCOUNT_ID}
                         ,{fun cb_context:set_doc/2, faxbox(Domain)}
                         ,{fun cb_context:store/3, <<"faxbox">>, faxbox(Current)}
                         ,{fun cb_context:set_resp_status/2, 'success'}
                         ]
                        )).

faxbox(Domain) ->
    kz_json:from_list(props:filter_undefined([{<<"_id">>, <<"faxbox1">>}, {<<"custom_smtp_email_address">>, Domain}])).
