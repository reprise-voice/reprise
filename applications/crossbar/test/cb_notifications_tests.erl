%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2010-2023, 2600Hz
%%% @doc
%%% @author James Aimonetti
%%% @author Karl Anderson
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(cb_notifications_tests).

-include_lib("eunit/include/eunit.hrl").

-define(ACCOUNT_ID, <<"c959c8f96db9891f99e6f655d1aeb503">>).
-define(USER_ID, <<"0f3b1e3c0a5d4d0f8d1c2b3a49586776">>).

%% The caller writes the text of a preview, so it goes to them and nobody else.
preview_recipient_test_() ->
    {'setup'
    ,fun() -> meck:new('kz_datamgr', ['passthrough']) end
    ,fun(_) -> meck:unload('kz_datamgr') end
    ,[{"a preview goes to the user who asks for it"
      ,?_assertEqual({'success', <<"ann@example.com">>}, recipient(?USER_ID, {'ok', kz_json:from_list([{<<"email">>, <<"ann@example.com">>}])}))
      }
     ,{"one without an email address gets none"
      ,?_assertEqual({'error', 'undefined'}, recipient(?USER_ID, {'ok', kz_json:new()}))
      }
     ,{"nor does a token that is no user's"
      ,?_assertEqual({'error', 'undefined'}, recipient('undefined', {'error', 'not_found'}))
      }
     ]
    }.

recipient(UserId, Opened) ->
    meck:expect('kz_datamgr', 'open_cache_doc', fun(_, ?USER_ID) -> Opened end),
    AuthDoc = kz_json:from_list(props:filter_undefined([{<<"account_id">>, ?ACCOUNT_ID}, {<<"owner_id">>, UserId}])),
    Context = cb_context:setters(cb_context:new()
                                ,[{fun cb_context:set_auth_account_id/2, ?ACCOUNT_ID}
                                 ,{fun cb_context:set_auth_doc/2, AuthDoc}
                                 ,{fun cb_context:set_resp_status/2, 'success'}
                                 ]
                                ),
    Validated = cb_notifications:validate_preview_recipient(Context),
    {cb_context:resp_status(Validated), cb_context:fetch(Validated, 'preview_recipient')}.

preview_payload_test_() ->
    Stranger = <<"stranger@example.net">>,
    Request = kz_json:from_list([{<<"id">>, <<"password_recovery">>}
                                ,{<<"to">>, kz_json:from_list([{<<"type">>, <<"original">>}, {<<"email_addresses">>, [Stranger]}])}
                                ,{<<"To">>, Stranger}
                                ,{<<"cc">>, kz_json:from_list([{<<"email_addresses">>, [Stranger]}])}
                                ,{<<"Bcc">>, Stranger}
                                ,{<<"Preview">>, 'false'}
                                ,{<<"preview">>, 'false'}
                                ,{<<"subject">>, <<"hello">>}
                                ]),
    API = cb_notifications:build_preview(cb_context:set_doc(cb_context:new(), Request), <<"password_recovery">>, <<"ann@example.com">>),
    To = props:get_value(<<"To">>, API),
    [?_assertEqual([<<"ann@example.com">>], kz_json:get_value(<<"email_addresses">>, To))
    ,?_assertEqual(<<"specified">>, kz_json:get_value(<<"type">>, To))
    ,?_assertEqual(1, length(props:get_all_values(<<"To">>, API)))
    ,?_assertEqual(['true'], props:get_all_values(<<"Preview">>, API))
    ,?_assertNot(props:is_defined(<<"Cc">>, API))
    ,?_assertNot(props:is_defined(<<"Bcc">>, API))
    ,?_assertEqual(<<"hello">>, props:get_value(<<"Subject">>, API))
    ].

merge_available_test_() ->
    Available = kz_json:decode(<<"[{\"id\":\"o1\",\"k1\":\"v1\"},{\"id\":\"o2\",\"k2\":\"v2\"},{\"id\":\"o3\",\"k3\":\"v3\"}]">>),
    AccountAvailable = kz_json:decode(<<"[{\"id\":\"o1\",\"k1\":\"a1\"},{\"id\":\"o2\",\"k2\":\"a2\"}]">>),

    Merged = cb_notifications:merge_available(AccountAvailable, Available),

    [?_assertEqual(<<"a1">>, kz_json:get_value([2,<<"k1">>], Merged))
    ,?_assertEqual(<<"a2">>, kz_json:get_value([1,<<"k2">>], Merged))
    ,?_assertEqual(<<"v3">>, kz_json:get_value([3,<<"k3">>], Merged))
    ].
