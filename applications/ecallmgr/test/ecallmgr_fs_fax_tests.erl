%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc A received fax answers on G.711: the codecs are limited before the
%%% answer, whatever the T.38 settings.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(ecallmgr_fs_fax_tests).

-include_lib("eunit/include/eunit.hrl").

-define(UUID, <<"fax-call">>).

apps(JObj) ->
    [element(1, App) || App <- ecallmgr_fs_fax:receive_fax('node', ?UUID, JObj)].

codecs_are_limited_before_answer_test_() ->
    Apps = ecallmgr_fs_fax:receive_fax('node', ?UUID, kz_json:new()),
    Names = [element(1, App) || App <- Apps],
    [?_assertEqual([<<"kz_multiset_encoded">>, <<"set">>, <<"answer">>, <<"playback">>, <<"rxfax">>]
                  ,Names
                  )
    ,?_assertEqual(<<"absolute_codec_string=PCMU,PCMA">>
                  ,props:get_value(<<"set">>, Apps)
                  )
    ].

t38_settings_do_not_change_the_order_test_() ->
    JObj = kz_json:from_list([{<<"Enable-T38-Fax">>, 'true'}
                             ,{<<"Enable-T38-Passthrough">>, 'true'}
                             ]),
    [?_assertEqual(apps(kz_json:new()), apps(JObj))].
