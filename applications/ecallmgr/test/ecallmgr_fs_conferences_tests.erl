%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, 2600Hz
%%% @doc What a node's answer to "conference xml_list" is taken for. A sync
%%% removes every cached conference and participant the node did not list,
%%% so an answer that is not a list must never be read as an empty one.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(ecallmgr_fs_conferences_tests).

-include_lib("eunit/include/eunit.hrl").
-include("ecallmgr.hrl").

-define(NODE, 'freeswitch@fs.test').

a_node_with_no_conferences_lists_none_test_() ->
    [?_assertEqual({'ok', []}, ecallmgr_fs_conferences:listed_conferences(Answer, ?NODE))
     || Answer <- [<<"<conferences></conferences>">>
                  ,<<"<?xml version=\"1.0\"?>\n<conferences>\n</conferences>\n">>
                  ,<<"<conferences/>">>
                  ]
    ].

an_answer_that_is_not_a_list_is_an_error_test_() ->
    [?_assertMatch({'error', _}, ecallmgr_fs_conferences:listed_conferences(Answer, ?NODE))
     || Answer <- [<<"-ERR conference Command not found!">>
                  ,<<>>
                  ,<<"<error>no reply</error>">>
                  ,<<"<conferences><conference name=\"cut off">>
                  ,'timeout'
                  ]
    ].

a_node_with_a_conference_lists_it_and_its_members_test_() ->
    {'setup'
    ,fun() ->
             meck:new('ecallmgr_fs_nodes', ['non_strict', 'no_link']),
             meck:expect('ecallmgr_fs_nodes', 'sip_url', fun(_Node) -> <<"sip:fs.test:11000">> end),
             meck:expect('ecallmgr_fs_nodes', 'sip_external_ip', fun(_Node) -> <<"192.0.2.1">> end)
     end
    ,fun(_) -> meck:unload('ecallmgr_fs_nodes') end
    ,fun(_) ->
             Xml = <<"<conferences>"
                     "<conference name=\"conf-one\" uuid=\"uuid-one\" member-count=\"1\" running=\"true\">"
                     "<members><member type=\"caller\"><uuid>call-one</uuid></member></members>"
                     "</conference>"
                     "</conferences>">>,
             {'ok', Listed} = ecallmgr_fs_conferences:listed_conferences(Xml, ?NODE),
             [?_assertMatch([#conference{uuid = <<"uuid-one">>, name = <<"conf-one">>, node=?NODE}]
                           ,[C || #conference{}=C <- Listed]
                           )
             ,?_assertMatch([#participant{uuid = <<"call-one">>, conference_uuid = <<"uuid-one">>}]
                           ,[P || #participant{}=P <- Listed]
                           )
             ]
     end
    }.
