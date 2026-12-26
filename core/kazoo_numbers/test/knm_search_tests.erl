%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Tests for how a number search reads the prefix it is given.
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_search_tests).

-include_lib("eunit/include/eunit.hrl").

national_prefix_test_() ->
    [?_assertEqual(<<"800">>, knm_search:national_prefix(<<"+1">>, <<"800">>))
    ,?_assertEqual(<<"800">>, knm_search:national_prefix(<<"+1">>, <<"+1800">>))
    ,?_assertEqual(<<"20">>, knm_search:national_prefix(<<"+44">>, <<"+4420">>))
     %% another country's prefix is not ours to cut
    ,?_assertEqual(<<"+4420">>, knm_search:national_prefix(<<"+1">>, <<"+4420">>))
     %% a dialcode can have the area code in it, which leaves nothing
    ,?_assertEqual(<<"+1809">>, knm_search:national_prefix(<<"+1809">>, <<"+1809">>))
    ].

e164_prefix_test_() ->
    [?_assertEqual(<<"+1800">>, knm_search:e164_prefix(<<"+1">>, <<"800">>))
    ,?_assertEqual(<<"+1800">>, knm_search:e164_prefix(<<"+1">>, <<"+1800">>))
    ,?_assertEqual(<<"+4420">>, knm_search:e164_prefix(<<"+1">>, <<"+4420">>))
    ].

check_prefix_test_() ->
    [{lists:flatten(io_lib:format("~s in ~s", [Prefix, Country]))
     ,?_assertEqual(Expected, is_accepted(Country, Prefix))
     }
     || {Expected, Country, Prefix} <- [{'true', <<"US">>, <<"800">>}
                                       ,{'true', <<"US">>, <<"+1800">>}
                                       ,{'true', <<"US">>, <<"+1415555">>}
                                       ,{'true', <<"GB">>, <<"+4420">>}
                                       ,{'true', <<"FR">>, <<"+331">>}
                                       ,{'true', <<"DO">>, <<"+1809">>}
                                        %% area codes that are not in the country's dialcode
                                       ,{'true', <<"DO">>, <<"+1829">>}
                                       ,{'true', <<"PR">>, <<"+1939">>}
                                       ,{'true', <<"PR">>, <<"+1800">>}
                                       ,{'true', <<"KZ">>, <<"+7701">>}
                                        %% nothing to compare with
                                       ,{'true', <<"XX">>, <<"+4420">>}
                                       ,{'false', <<"US">>, <<"+4420">>}
                                       ,{'false', <<"GB">>, <<"+1800">>}
                                       ,{'false', <<"FR">>, <<"+4420">>}
                                       ,{'false', <<"US">>, <<"+18">>}
                                       ,{'false', <<"PR">>, <<"+180">>}
                                       ]
    ].

is_accepted(Country, Prefix) ->
    'ok' =:= knm_search:check_prefix(knm_util:prefix_for_country(Country), Prefix).

normalized_prefix_test_() ->
    [?_assertEqual(<<"+1800">>, knm_search:normalized_prefix([{'dialcode', <<"+1">>}, {'prefix', Prefix}]))
     || Prefix <- [<<"800">>, <<"+1800">>]
    ].
