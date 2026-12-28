%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2010-2023, 2600Hz
%%% @doc Plays an audio prompt and then continue.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(cf_audio_macro).

-behaviour(gen_cf_action).

-export([handle/2]).

-include("callflow.hrl").

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").
-endif.

%%------------------------------------------------------------------------------
%% @doc Entry point for this module
%% @end
%%------------------------------------------------------------------------------
-spec handle(kz_json:object(), kapps_call:call()) -> 'ok'.
handle(Data, Call) ->
    handle_macros(Call, get_macro(Data, Call)).

-spec handle_macros(kapps_call:call(), kapps_call_command:audio_macro_prompts()) -> 'ok'.
handle_macros(Call, []) ->
    lager:info("no audio macros were built"),
    cf_exe:continue(Call);
handle_macros(Call, Macros) ->
    NoopId = kapps_call_command:audio_macro(Macros, Call),
    case cf_util:wait_for_noop(Call, NoopId) of
        {'ok', Call1} -> cf_exe:continue(Call1);
        {'error', 'channel_hungup'} ->
            lager:info("channel hungup waiting for noop ~s", [NoopId]),
            cf_exe:stop(Call);
        {'error', _E} ->
            lager:info("waiting for noop ~s errored: ~p", [NoopId, _E]),
            cf_exe:continue(Call)
    end.

-spec get_macro(kz_json:object(), kapps_call:call()) ->
          kapps_call_command:audio_macro_prompts().
get_macro(Data, Call) ->
    {Macros, _, _} = lists:foldl(fun get_macro_entry/2
                                ,{[]
                                 ,Data
                                 ,kapps_call:account_id(Call)
                                 }
                                ,kz_json:get_list_value(<<"macros">>, Data, [])
                                ),
    lists:reverse(Macros).

-type acc() :: {kapps_call_command:audio_macro_prompts()
               ,kz_json:object()
               ,kz_term:ne_binary()
               }.

-spec get_macro_entry(kz_json:object(), acc()) -> acc().
get_macro_entry(Macro, Acc) ->
    lager:debug("building macro ~s", [kz_json:get_ne_binary_value(<<"macro">>, Macro)]),
    get_macro_entry(Macro, Acc, kz_json:get_ne_binary_value(<<"macro">>, Macro)).

-spec get_macro_entry(kz_json:object(), acc(), kz_term:ne_binary()) -> acc().
get_macro_entry(Macro, {Macros, Data, AccountId}=Acc, <<"play">>) ->
    Path = kz_json:get_ne_binary_value(<<"id">>, Macro),
    case kz_media_util:media_path(Path, AccountId) of
        'undefined' ->
            lager:info("invalid play command '~p', skipping", [Path]),
            Acc;
        Media ->
            Terminators = kz_json:find(<<"terminators">>, [Macro, Data], ?ANY_DIGIT),

            {[{'play', Media, Terminators} | Macros]
            ,Data
            ,AccountId
            }
    end;
get_macro_entry(Macro, {Macros, Data, AccountId}, <<"prompt">>) ->
    PromptId = kz_json:get_ne_binary_value(<<"id">>, Macro),
    case kz_json:find(<<"language">>, [Macro, Data]) of
        'undefined' ->
            {[{'prompt', PromptId} | Macros], Data, AccountId};
        Language ->
            {[{'prompt', PromptId, Language} | Macros], Data, AccountId}
    end;
get_macro_entry(Macro, {Macros, Data, AccountId}=Acc, <<"say">>) ->
    Say = kz_json:get_ne_binary_value(<<"text">>, Macro),
    Type = kz_json:get_ne_binary_value(<<"type">>, Macro),
    Method = kz_json:get_ne_binary_value(<<"method">>, Macro),
    Language = kz_json:find(<<"language">>, [Macro, Data]),
    Gender = kz_json:get_ne_binary_value(<<"gender">>, Macro),

    SayData = [Say, Type, Method, Language, Gender],
    case say_macro(SayData) of
        'undefined' ->
            lager:info("invalid say macro ~p", [SayData]),
            Acc;
        SayMacro ->
            {[SayMacro | Macros], Data, AccountId}
    end;
get_macro_entry(Macro, {Macros, Data, AccountId}=Acc, <<"tts">>) ->
    %% a recording of the text is played instead of having an engine speak it
    case kz_media_util:media_path(kz_json:get_ne_binary_value(<<"id">>, Macro), AccountId) of
        'undefined' -> get_tts_entry(Macro, Acc);
        Media ->
            Terminators = kz_json:find(<<"terminators">>, [Macro, Data], ?ANY_DIGIT),
            {[{'play', Media, Terminators} | Macros], Data, AccountId}
    end;
get_macro_entry(Macro, {Macros, Data, AccountId}, <<"tone">>) ->
    Tone = kz_json:delete_key(<<"macro">>, Macro),
    {[{'tones', [Tone]} | Macros], Data, AccountId}.

-spec get_tts_entry(kz_json:object(), acc()) -> acc().
get_tts_entry(Macro, {Macros, Data, AccountId}=Acc) ->
    TTSData = [kz_json:get_binary_value(<<"text">>, Macro)
              ,kz_json:get_binary_value(<<"voice">>, Macro)
              ,kz_json:find(<<"language">>, [Macro, Data])
              ,kz_json:find(<<"terminators">>, [Macro, Data], ?ANY_DIGIT)
              ],
    case tts_macro(TTSData) of
        'undefined' ->
            lager:info("invalid TTS macro ~p", [TTSData]),
            Acc;
        TTSMacro ->
            {[TTSMacro | Macros], Data, AccountId}
    end.

-spec say_macro(kz_term:api_ne_binaries()) ->
          kapps_call_command:audio_macro_prompt() | 'undefined'.
say_macro(SayArgs) ->
    macro(SayArgs, 'say').

-spec tts_macro(kz_term:api_ne_binaries()) ->
          kapps_call_command:audio_macro_prompt() | 'undefined'.
tts_macro(TTSArgs) ->
    macro(TTSArgs, 'tts').


-spec macro(kz_term:api_ne_binaries(), atom()) ->
          kapps_call_command:audio_macro_prompt() | 'undefined'.
macro(Args, Type) ->
    case lists:takewhile(fun kz_term:is_not_empty/1, Args) of
        [] -> 'undefined';
        Macro -> list_to_tuple([Type | Macro])
    end.

-ifdef(TEST).

schema_test_() ->
    Data = <<"{\"macros\":[
               {\"macro\":\"play\"
                ,\"id\":\"play_me\"
               }
            ,{\"macro\":\"tts\"
                ,\"text\":\"this can be said\"
                ,\"language\":\"en-us\"
               }
            ,{\"macro\":\"prompt\"
                ,\"id\":\"vm-enter_pin\"
               }
            ,{\"macro\":\"say\"
                ,\"text\":\"123\"
                ,\"method\":\"pronounced\"
                ,\"type\":\"number\"
               }
            ,{\"macro\":\"tone\"
                ,\"frequencies\":[400,450]
                ,\"duration_on\":400
                ,\"duration_off\":200
               }
             ]
             }">>,

    build_tests(Data).

another_schema_test_() ->
    Data = <<"{
        \"macros\": [
            {
             \"macro\": \"play\",
                \"id\": \"http://server.com/you-pressed-1.wav\",
                \"endless_playback\": false
            },
             {
              \"macro\": \"play\",
                \"id\": \"http://server.com/you-pressed-2.wav\",
                \"endless_playback\": false
            },
             {
              \"macro\": \"play\",
                \"id\": \"http://server.com/something.mp3\",
                \"endless_playback\": false
            }
             ],
             \"terminators\": [
            \"1\",
            \"2\",
            \"3\",
            \"4\",
            \"5\",
            \"6\",
            \"7\",
            \"8\",
            \"9\",
            \"*\",
            \"0\",
            \"#\"
        ]
             }">>,
    build_tests(Data).

yas_test_() ->
    Data = <<"{
  \"macros\": [
             {
              \"macro\": \"tts\",
      \"text\": \"one to 4\",
      \"language\": \"en-US\",
      \"voice\": \"male\",
      \"terminators\": [
        \"1\",
        \"2\",
        \"3\",
        \"4\",
        \"5\",
        \"6\",
        \"7\",
        \"8\",
        \"9\",
        \"*\",
        \"0\",
        \"#\"
      ]
             },
             {
              \"macro\": \"tts\",
      \"text\": \"1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28\",
      \"language\": \"en-US\",
      \"voice\": \"male\",
      \"terminators\": [
        \"1\",
        \"2\",
        \"3\",
        \"4\",
        \"5\",
        \"6\",
        \"7\",
        \"8\",
        \"9\",
        \"*\",
        \"0\",
        \"#\"
      ]
             },
             {
              \"macro\": \"tts\",
      \"text\": \"one to 4\",
      \"language\": \"en-US\",
      \"voice\": \"male\",
      \"terminators\": [
        \"1\",
        \"2\",
        \"3\",
        \"4\",
        \"5\",
        \"6\",
        \"7\",
        \"8\",
        \"9\",
        \"*\",
        \"0\",
        \"#\"
      ]
             },
             {
              \"macro\": \"tts\",
      \"text\": \"1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28\",
      \"language\": \"en-US\",
      \"voice\": \"male\",
      \"terminators\": [
        \"1\",
        \"2\",
        \"3\",
        \"4\",
        \"5\",
        \"6\",
        \"7\",
        \"8\",
        \"9\",
        \"*\",
        \"0\",
        \"#\"
      ]
             },
             {
              \"macro\": \"tts\",
      \"text\": \"one to 4\",
      \"language\": \"en-US\",
      \"voice\": \"male\",
      \"terminators\": [
        \"1\",
        \"2\",
        \"3\",
        \"4\",
        \"5\",
        \"6\",
        \"7\",
        \"8\",
        \"9\",
        \"*\",
        \"0\",
        \"#\"
      ]
             },
             {
              \"macro\": \"tts\",
      \"text\": \"1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28\",
      \"language\": \"en-US\",
      \"voice\": \"male\",
      \"terminators\": [
        \"1\",
        \"2\",
        \"3\",
        \"4\",
        \"5\",
        \"6\",
        \"7\",
        \"8\",
        \"9\",
        \"*\",
        \"0\",
        \"#\"
      ]
             },
             {
              \"macro\": \"tts\",
      \"text\": \"one to 4\",
      \"language\": \"en-US\",
      \"voice\": \"male\",
      \"terminators\": [
        \"1\",
        \"2\",
        \"3\",
        \"4\",
        \"5\",
        \"6\",
        \"7\",
        \"8\",
        \"9\",
        \"*\",
        \"0\",
        \"#\"
      ]
             },
             {
              \"macro\": \"tts\",
      \"text\": \"1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28\",
      \"language\": \"en-US\",
      \"voice\": \"male\",
      \"terminators\": [
        \"1\",
        \"2\",
        \"3\",
        \"4\",
        \"5\",
        \"6\",
        \"7\",
        \"8\",
        \"9\",
        \"*\",
        \"0\",
        \"#\"
      ]
             },
             {
              \"macro\": \"tts\",
      \"text\": \"one to 4\",
      \"language\": \"en-US\",
      \"voice\": \"male\",
      \"terminators\": [
        \"1\",
        \"2\",
        \"3\",
        \"4\",
        \"5\",
        \"6\",
        \"7\",
        \"8\",
        \"9\",
        \"*\",
        \"0\",
        \"#\"
      ]
             },
             {
              \"macro\": \"tts\",
      \"text\": \"1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28\",
      \"language\": \"en-US\",
      \"voice\": \"male\",
      \"terminators\": [
        \"1\",
        \"2\",
        \"3\",
        \"4\",
        \"5\",
        \"6\",
        \"7\",
        \"8\",
        \"9\",
        \"*\",
        \"0\",
        \"#\"
      ]
             },
             {
              \"macro\": \"tts\",
      \"text\": \"one to 4\",
      \"language\": \"en-US\",
      \"voice\": \"male\",
      \"terminators\": [
        \"1\",
        \"2\",
        \"3\",
        \"4\",
        \"5\",
        \"6\",
        \"7\",
        \"8\",
        \"9\",
        \"*\",
        \"0\",
        \"#\"
      ]
             },
             {
              \"macro\": \"tts\",
      \"text\": \"1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28\",
      \"language\": \"en-US\",
      \"voice\": \"male\",
      \"terminators\": [
        \"1\",
        \"2\",
        \"3\",
        \"4\",
        \"5\",
        \"6\",
        \"7\",
        \"8\",
        \"9\",
        \"*\",
        \"0\",
        \"#\"
      ]
             }
             ]
             }">>,
    build_tests(Data).

recorded_tts_test_() ->
    AccountId = <<"4b1f0c2d7e8a9b0c1d2e3f4051627384">>,
    MediaId = <<"0a1b2c3d4e5f60718293a4b5c6d7e8f9">>,
    Data = kz_json:from_list_recursive(
             [{<<"macros">>
              ,[[{<<"macro">>, <<"tts">>}
                ,{<<"text">>, <<"recorded">>}
                ,{<<"id">>, MediaId}
                ]
               ,[{<<"macro">>, <<"tts">>}
                ,{<<"text">>, <<"spoken">>}
                ,{<<"voice">>, <<"female">>}
                ]
               ]
              }
             ,{<<"terminators">>, [<<"1">>]}
             ]),
    Call = kapps_call:set_account_id(AccountId, kapps_call:new()),
    Media = kz_media_util:media_path(MediaId, AccountId),

    [{"a recording is played and text without one is spoken"
     ,?_assertMatch([{'play', Media, [<<"1">>]}
                    ,{'tts', <<"spoken">>, <<"female">>}
                    ]
                   ,get_macro(Data, Call)
                   )
     }
     | build_tests(kz_json:encode(Data))
    ].

build_tests(Data) ->
    lists:foldl(fun(TestF, Tests) ->
                        TestF(Data, Tests)
                end
               ,[]
               ,[fun validate/2
                ,fun build_macro_command/2
                ]
               ).

build_macro_command(DataBin, Acc) ->
    Data = kz_json:decode(DataBin),

    AudioMacros = get_macro(Data, kapps_call:new()),

    Call = kapps_call:exec([{fun kapps_call:set_call_id/2, <<"call_id">>}
                           ,{fun kapps_call:set_language/2, <<"en-us">>}
                           ]
                          ,kapps_call:new()
                          ),
    Queue = kapps_call_command:macros_to_commands(AudioMacros, Call, <<"group_id">>),

    [{"build macros from callflow data", ?_assert(is_list(AudioMacros))}
    ,{"build api queue from macros", ?_assert(kz_json:are_json_objects(Queue))}
    ,{"macros and api queue are same length", ?_assertEqual(length(AudioMacros), length(Queue))}
     | Acc
    ].

validate(Data, Acc) ->
    Validated = kz_json_schema:validate(<<"callflows.audio_macro">>, kz_json:decode(Data)),
    'error' =:= element(1, Validated)
        andalso ?LOG_DEBUG("validated: ~p", [Validated]),
    [?_assertMatch({'ok', _}, Validated) | Acc].

-endif.
