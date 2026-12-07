%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, 2600Hz
%%% @doc What a node's answer to "show channels as json" is taken for. A sync
%%% removes every cached channel the node did not list, so an answer that is
%%% not a list must never be read as an empty one.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(ecallmgr_fs_node_tests).

-include_lib("eunit/include/eunit.hrl").

a_node_with_channels_lists_them_test() ->
    Bin = <<"{\"row_count\":2,\"rows\":[{\"uuid\":\"call-one\",\"direction\":\"inbound\"}"
            ",{\"uuid\":\"call-two\",\"direction\":\"outbound\"}]}">>,
    ?assertEqual({'ok', [<<"call-one">>, <<"call-two">>]}, ecallmgr_fs_node:listed_uuids(Bin)).

%% FreeSWITCH leaves `rows' out when it has no channels
a_node_with_no_channels_lists_none_test() ->
    ?assertEqual({'ok', []}, ecallmgr_fs_node:listed_uuids(<<"{\"row_count\":0}">>)).

a_row_with_no_uuid_is_left_out_test() ->
    Bin = <<"{\"row_count\":2,\"rows\":[{\"uuid\":\"\"},{\"uuid\":\"call-one\"}]}">>,
    ?assertEqual({'ok', [<<"call-one">>]}, ecallmgr_fs_node:listed_uuids(Bin)).

an_answer_that_is_not_a_list_is_an_error_test_() ->
    [?_assertMatch({'error', _}, ecallmgr_fs_node:listed_uuids(Answer))
     || Answer <- [<<"-ERR no reply">>
                  ,<<>>
                  ,<<"{}">>
                  ,<<"[]">>
                  ,<<"{\"rows\":[{\"uuid\":\"call-one\"}]}">>
                  ,'timeout'
                  ]
    ].
