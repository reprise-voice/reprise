%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2010-2024, 2600Hz
%%% @doc Execute call commands
%%% @author James Aimonetti
%%% @author Karl Anderson
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(ecallmgr_call_command_tests).

-include_lib("eunit/include/eunit.hrl").

all_conference_flags_test() ->
    JObj = conf_join_options([{<<"Mute">>, 'true'}
                             ,{<<"Deaf">>, 'true'}
                             ,{<<"Moderator">>, 'true'}
                             ,{<<"End-Conference">>, 'true'}
                             ]),
    ?assertEqual(<<"+flags{mute|moderator|deaf}">>, ecallmgr_call_command:get_conference_flags(JObj)).

two_conference_flags_test() ->
    JObj = conf_join_options([{<<"Mute">>, 'true'}
                             ,{<<"Moderator">>, 'true'}
                             ]),
    ?assertEqual(<<"+flags{mute|moderator}">>, ecallmgr_call_command:get_conference_flags(JObj)).

one_conference_flag_test() ->
    JObj = conf_join_options([{<<"Mute">>, 'true'}]),
    ?assertEqual(<<"+flags{mute}">>, ecallmgr_call_command:get_conference_flags(JObj)).

no_conference_flags_test() ->
    JObj = kz_json:new(),
    ?assertEqual(<<>>, ecallmgr_call_command:get_conference_flags(JObj)).

tones_test() ->
    Tones =
        [kz_json:from_list([{<<"Frequencies">>, [1000, <<"2000">>]}
                           ,{<<"Duration-ON">>, 30000}
                           ,{<<"Duration-OFF">>, <<"1000">>}
                           ]
                          )
        ,kz_json:from_list([{<<"Frequencies">>, [1000, <<"2000">>, 3000, <<"4000">>]}
                           ,{<<"Duration-ON">>, <<"30000">>}
                           ,{<<"Duration-OFF">>, 1000}
                           ,{<<"Volume">>, 25}
                           ,{<<"Repeat">>, 3}
                           ]
                          )
        ],
    ?assertEqual({<<"playback">>
                 ,"tone_stream://%(30000,1000,1000,2000);v=25;l=3;%(30000,1000,1000,2000,3000,4000)"
                 }
                ,ecallmgr_call_command:tones_app(Tones)
                ).

conf_join_options(Props) ->
    kz_json:from_list([{<<"Join-Options">>, kz_json:from_list(Props)}]).

%%------------------------------------------------------------------------------
%% Cluster channel status: the replies that came when one ecallmgr is silent
%%------------------------------------------------------------------------------

status_resp(CallId, Status) ->
    kz_json:from_list([{<<"Call-ID">>, CallId}
                      ,{<<"Status">>, Status}
                      ,{<<"Switch-Nodename">>, <<"freeswitch@fs.example.invalid">>}
                      ,{<<"Msg-ID">>, <<"msg-1">>}
                       | kz_api:default_headers(<<"channel">>, <<"channel_status_resp">>, <<"ecallmgr">>, <<"1.0">>)
                      ]).

%% call_collect ends in {timeout, Replies} when one ecallmgr does not answer;
%% the replies that came are used, not a crash
status_timeout_uses_replies_test() ->
    Active = status_resp(<<"target">>, <<"active">>),
    ?assert(kapi_call:channel_status_resp_v(Active)),
    {'ok', Replies} = ecallmgr_call_command:channel_status_replies({'timeout', [Active]}),
    ?assertEqual({'ok', Active}, ecallmgr_call_command:prepare_app_status_filter(Replies)).

status_timeout_without_replies_is_not_found_test() ->
    {'ok', Replies} = ecallmgr_call_command:channel_status_replies({'timeout', []}),
    ?assertEqual({'error', 'not_found'}, ecallmgr_call_command:prepare_app_status_filter(Replies)).

status_replies_test_() ->
    Active = status_resp(<<"target">>, <<"active">>),
    [?_assertEqual({'ok', [Active]}, ecallmgr_call_command:channel_status_replies({'ok', [Active]}))
    ,?_assertEqual({'ok', [Active]}, ecallmgr_call_command:channel_status_replies({'ok', Active}))
    ,?_assertEqual({'error', 'returned'}
                  ,ecallmgr_call_command:channel_status_replies({'returned', Active, kz_json:new()})
                  )
    ,?_assertEqual({'error', 'timeout'}, ecallmgr_call_command:channel_status_replies({'error', 'timeout'}))
    ].
