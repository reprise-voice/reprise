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
