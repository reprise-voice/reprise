%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, 2600Hz
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(cb_faxes_tests).

-include_lib("eunit/include/eunit.hrl").

-define(ACCOUNT_ID, <<"4fe69c5b61015084f1fe5684abc6e502">>).
-define(FAXBOX_ID, <<"c0ba1fa3a4d8b0ff29a2c35ed7aba0b6">>).
-define(CREATED, 63900000000).
-define(NOW, 63900000000).
-define(EARLIER, 63800000000).
-define(USER, <<"user0000000000000000000000000001">>).
-define(OTHER, <<"user0000000000000000000000000002">>).

context() ->
    cb_context:set_account_id(cb_context:new(), ?ACCOUNT_ID).

%% `faxes/list_by_faxbox' is keyed `[faxbox_id, pvt_created]', so the
%% outgoing listing for one fax box needs array keys spanning every
%% `pvt_created' under that id.
outgoing_faxbox_keys_test_() ->
    {View, Opts} = cb_faxes:get_view_and_filter(context(), {?FAXBOX_ID, <<"faxbox">>}, 'undefined'),
    StartKey = props:get_value('startkey', Opts),
    EndKey = props:get_value('endkey', Opts),
    RowKey = [?FAXBOX_ID, ?CREATED],
    [?_assertEqual(<<"faxes/list_by_faxbox">>, View)
    ,?_assertEqual([?FAXBOX_ID], StartKey)
    ,?_assertEqual([?FAXBOX_ID, kz_json:new()], EndKey)
    ,?_assert(StartKey < RowKey)
    ,?_assert(RowKey < EndKey)
    ].

outgoing_account_keys_test_() ->
    {View, Opts} = cb_faxes:get_view_and_filter(context(), {'undefined', 'undefined'}, 'undefined'),
    [?_assertEqual(<<"faxes/list_by_account">>, View)
    ,?_assertEqual([?ACCOUNT_ID], props:get_value('startkey', Opts))
    ,?_assertEqual([?ACCOUNT_ID, kz_json:new()], props:get_value('endkey', Opts))
    ].

unread() ->
    kz_json:from_list([{<<"_id">>, <<"202612-fax">>}, {<<"folder">>, <<"inbox">>}]).

read(By) ->
    kz_json:set_values(props:filter_undefined([{<<"read_at">>, ?EARLIER}
                                              ,{<<"read_by">>, By}
                                              ])
                      ,unread()
                      ).

apply_updates(Updates, Doc) ->
    kz_json:set_values(Updates, Doc).

mark_read_test_() ->
    Updates = cb_faxes:read_state_updates(<<"mark_read">>, unread(), ?USER, ?NOW),
    Doc = apply_updates(Updates, unread()),
    [?_assertEqual(?NOW, kz_json:get_value(<<"read_at">>, Doc))
    ,?_assertEqual(?USER, kz_json:get_value(<<"read_by">>, Doc))
    ,?_assertEqual(?NOW, kz_json:get_value(<<"pvt_modified">>, Doc))
    ].

mark_read_without_user_test_() ->
    Doc = apply_updates(cb_faxes:read_state_updates(<<"mark_read">>, unread(), 'undefined', ?NOW), unread()),
    [?_assertEqual(?NOW, kz_json:get_value(<<"read_at">>, Doc))
    ,?_assertNot(kz_json:is_defined(<<"read_by">>, Doc))
    ].

mark_read_again_keeps_first_reader_test_() ->
    [?_assertEqual([], cb_faxes:read_state_updates(<<"mark_read">>, read(?USER), ?OTHER, ?NOW))
    ,?_assertEqual([], cb_faxes:read_state_updates(<<"mark_read">>, read('undefined'), ?OTHER, ?NOW))
    ].

mark_unread_test_() ->
    Updates = cb_faxes:read_state_updates(<<"mark_unread">>, read(?USER), ?OTHER, ?NOW),
    Doc = apply_updates(Updates, read(?USER)),
    [?_assertNot(kz_json:is_defined(<<"read_at">>, Doc))
    ,?_assertNot(kz_json:is_defined(<<"read_by">>, Doc))
    ,?_assertEqual(?NOW, kz_json:get_value(<<"pvt_modified">>, Doc))
    ,?_assertEqual(<<"inbox">>, kz_json:get_value(<<"folder">>, Doc))
    ].

mark_unread_when_unread_test_() ->
    [?_assertEqual([], cb_faxes:read_state_updates(<<"mark_unread">>, unread(), ?USER, ?NOW))].

mark_unread_stray_read_by_test_() ->
    Stray = kz_json:set_value(<<"read_by">>, ?USER, unread()),
    Doc = apply_updates(cb_faxes:read_state_updates(<<"mark_unread">>, Stray, ?USER, ?NOW), Stray),
    [?_assertNot(kz_json:is_defined(<<"read_by">>, Doc))].

fax_in_scope_test_() ->
    Doc = kz_json:from_list([{<<"faxbox_id">>, <<"box_a">>}, {<<"owner_id">>, ?USER}]),
    InScope = fun cb_faxes:is_fax_in_scope/2,
    [?_assert(InScope({<<"box_a">>, <<"faxbox">>}, Doc))
    ,?_assertNot(InScope({<<"box_b">>, <<"faxbox">>}, Doc))
    ,?_assertNot(InScope({<<"box_a">>, <<"faxbox">>}, unread()))
    ,?_assert(InScope({?USER, <<"user">>}, Doc))
    ,?_assertNot(InScope({?OTHER, <<"user">>}, Doc))
    ,?_assert(InScope({'undefined', 'undefined'}, Doc))
    ].

-define(MODB, <<"account%2F4f%2Fe6%2F9c5b61015084f1fe5684abc6e502-202612">>).

read_state_context(UserId) ->
    cb_context:setters(cb_context:new()
                      ,[{fun cb_context:set_db_name/2, ?MODB}
                       ,{fun cb_context:set_doc/2, unread()}
                       ,{fun cb_context:set_auth_doc/2
                        ,kz_json:from_list([{<<"_id">>, UserId}, {<<"pvt_type">>, <<"user">>}])
                        }
                       ]).

with_datamgr(Opens, Saves, Test) ->
    {'setup'
    ,fun() ->
             meck:new(kz_datamgr, ['no_link']),
             meck:expect(kz_datamgr, 'open_doc', 2, meck:seq([{'ok', D} || D <- Opens])),
             meck:expect(kz_datamgr, 'save_doc', 2, meck:seq(Saves))
     end
    ,fun(_) -> meck:unload(kz_datamgr) end
    ,fun(_) -> Test() end
    }.

%% Two consoles mark the same unread fax read at once. The second save
%% conflicts; on the retry the fax is already read, so the first reader stays
%% and nothing more is saved.
mark_read_conflict_keeps_first_reader_test_() ->
    ReadByOther = kz_json:set_value(<<"_rev">>, <<"2-b">>, read(?OTHER)),
    with_datamgr([unread(), ReadByOther]
                ,[{'error', 'conflict'}]
                ,fun() ->
                         Ctx = cb_faxes:set_read_state(read_state_context(?USER), <<"mark_read">>),
                         RespData = cb_context:resp_data(Ctx),
                         [?_assertEqual('success', cb_context:resp_status(Ctx))
                         ,?_assertEqual(?OTHER, kz_json:get_value(<<"read_by">>, RespData))
                         ,?_assertEqual(?EARLIER, kz_json:get_value(<<"read_at">>, RespData))
                         ,?_assertEqual(1, meck:num_calls(kz_datamgr, 'save_doc', '_'))
                         ]
                 end
                ).

mark_read_saves_reader_test_() ->
    with_datamgr([unread()]
                ,[meck:exec(fun(_Db, Doc) -> {'ok', Doc} end)]
                ,fun() ->
                         Ctx = cb_faxes:set_read_state(read_state_context(?USER), <<"mark_read">>),
                         RespData = cb_context:resp_data(Ctx),
                         [?_assertEqual('success', cb_context:resp_status(Ctx))
                         ,?_assertEqual(?USER, kz_json:get_value(<<"read_by">>, RespData))
                         ,?_assert(is_integer(kz_json:get_value(<<"read_at">>, RespData)))
                         ]
                 end
                ).
