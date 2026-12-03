%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc A caller who has not been answered hears a ringback only when one is
%%% configured; a caller already answered always does.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(ecallmgr_ringback_tests).

-include_lib("eunit/include/eunit.hrl").
-include("../src/ecallmgr.hrl").

-define(TONE, <<"%(2000,4000,440,480)">>).
-define(CUSTOM, <<"%(1000,4000,425)">>).
-define(TRANSFER, <<"local_stream://hold">>).
%% A call's own ringback: a route's Ringback-Media and Transfer-Media, and a
%% bridge's Ringback.
-define(EARLY_MEDIA, <<"tone_stream://%(1000,4000,425)">>).
-define(TRANSFER_MEDIA, <<"tone_stream://%(500,500,600)">>).
-define(BRIDGE_MEDIA, <<"tone_stream://%(250,250,600)">>).

%% Each case is the stored settings, then what each function answers.
settings_test_() ->
    {'foreach'
    ,fun setup/0
    ,fun cleanup/1
    ,[{Title, fun() -> check(Stored, Ringback, Transfer) end}
      || {Title, Stored, Ringback, Transfer} <-
             [{"a new cluster plays no ringback to a caller not answered, and the tone to one answered"
              ,[], 'undefined', ?TONE
              }
             ,{"a cluster that stored Kazoo's default keeps playing it to both"
              ,[{<<"default_ringback">>, ?TONE}], ?TONE, ?TONE
              }
             ,{"a stored custom default_ringback is what an answered caller hears too"
              ,[{<<"default_ringback">>, ?CUSTOM}], ?CUSTOM, ?CUSTOM
              }
             ,{"default_transfer_ringback wins for an answered caller"
              ,[{<<"default_ringback">>, ?CUSTOM}, {<<"default_transfer_ringback">>, ?TRANSFER}], ?CUSTOM, ?TRANSFER
              }
             ,{"an empty default_ringback is no ringback"
              ,[{<<"default_ringback">>, <<>>}], 'undefined', ?TONE
              }
             ]
     ]
    }.

check(Stored, Ringback, Transfer) ->
    stored(Stored),
    ?assertEqual(Ringback, ecallmgr_util:default_ringback()),
    ?assertEqual(Transfer, ecallmgr_util:default_transfer_ringback()).

bridge_exports_test_() ->
    [{"with no ringback for a caller not answered, a bridge exports only the transfer ringback"
     ,?_assertEqual([<<"transfer_ringback=", ?TONE/binary>>]
                   ,ecallmgr_fs_bridge:default_ringback_exports('undefined', ?TONE, [])
                   )
     }
    ,{"with one, a bridge exports both"
     ,?_assertEqual([<<"ringback=", ?CUSTOM/binary>>, <<"transfer_ringback=", ?TONE/binary>>]
                   ,ecallmgr_fs_bridge:default_ringback_exports(?CUSTOM, ?TONE, [])
                   )
     }
    ,{"one the route has set is exported to the bridge's legs only"
     ,?_assertEqual([<<"nolocal:ringback=", ?CUSTOM/binary>>, <<"transfer_ringback=", ?TONE/binary>>]
                   ,ecallmgr_fs_bridge:default_ringback_exports(?CUSTOM, ?TONE, [<<"ringback">>])
                   )
     }
    ,{"transfer_ringback keeps its own name when exported"
     ,?_assertEqual({<<"transfer_ringback">>, ?TONE}
                   ,ecallmgr_util:get_fs_key_and_value(<<"transfer_ringback">>, ?TONE, <<"uuid">>)
                   )
     }
    ].

%% What the route response's dialplan sets: FreeSWITCH's ringback, played to
%% a caller not answered yet, and transfer_ringback, played to one already
%% answered. Each case is the stored settings, the route response, then the
%% two values.
route_test_() ->
    {'foreach'
    ,fun setup/0
    ,fun cleanup/1
    ,[{Title, fun() -> stored(Stored), ?assertEqual(Expected, route_sets(Route)) end}
      || {Title, Stored, Route, Expected} <-
             [{"a new cluster sets no ringback, and the tone for a caller already answered"
              ,[], [], {'undefined', <<"transfer_ringback=", ?TONE/binary>>}
              }
             ,{"a cluster that stored Kazoo's default sets it for both"
              ,[{<<"default_ringback">>, ?TONE}], []
              ,{<<"ringback=", ?TONE/binary>>, <<"transfer_ringback=", ?TONE/binary>>}
              }
             ,{"a route's Ringback-Media is for a caller not answered yet only"
              ,[], [{<<"Ringback-Media">>, ?EARLY_MEDIA}]
              ,{<<"ringback=", ?EARLY_MEDIA/binary>>, <<"transfer_ringback=", ?TONE/binary>>}
              }
             ,{"Ringback-Media takes the place of a stored default_ringback"
              ,[{<<"default_ringback">>, ?CUSTOM}], [{<<"Ringback-Media">>, ?EARLY_MEDIA}]
              ,{<<"ringback=", ?EARLY_MEDIA/binary>>, <<"transfer_ringback=", ?CUSTOM/binary>>}
              }
             ,{"Ringback-Media leaves a caller already answered default_transfer_ringback"
              ,[{<<"default_transfer_ringback">>, ?TRANSFER}], [{<<"Ringback-Media">>, ?EARLY_MEDIA}]
              ,{<<"ringback=", ?EARLY_MEDIA/binary>>, <<"transfer_ringback=", ?TRANSFER/binary>>}
              }
             ,{"Transfer-Media is for a caller already answered"
              ,[{<<"default_transfer_ringback">>, ?TRANSFER}]
              ,[{<<"Ringback-Media">>, ?EARLY_MEDIA}, {<<"Transfer-Media">>, ?TRANSFER_MEDIA}]
              ,{<<"ringback=", ?EARLY_MEDIA/binary>>, <<"transfer_ringback=", ?TRANSFER_MEDIA/binary>>}
              }
             ]
     ]
    }.

%% What a bridge exports, from the stored settings and what the route
%% response set on the channel (its channel record's custom channel vars),
%% unless it has a Ringback of its own, which is played to its caller answered
%% or not. A default the route has set the variable over goes to the bridge's
%% legs only (nolocal:), so the caller keeps the route's ringback.
bridge_test_() ->
    {'foreach'
    ,fun setup/0
    ,fun cleanup/1
    ,[{Title, fun() ->
                      stored(Stored),
                      ?assertEqual(ecallmgr_util:fs_args_to_binary(Expected)
                                  ,bridge_exports(Route, Bridge)
                                  )
              end}
      || {Title, Stored, Route, Bridge, Expected} <-
             [{"on a new cluster a bridge exports only the transfer ringback"
              ,[], [], [], [<<"transfer_ringback=", ?TONE/binary>>]
              }
             ,{"on a cluster that stored Kazoo's default a bridge exports it for both"
              ,[{<<"default_ringback">>, ?TONE}], [], []
              ,[<<"ringback=", ?TONE/binary>>, <<"transfer_ringback=", ?TONE/binary>>]
              }
             ,{"a bridge exports default_transfer_ringback for a caller already answered"
              ,[{<<"default_transfer_ringback">>, ?TRANSFER}], [], []
              ,[<<"transfer_ringback=", ?TRANSFER/binary>>]
              }
             ,{"a bridge leaves the caller the route's Ringback-Media over a stored default_ringback"
              ,[{<<"default_ringback">>, ?TONE}], [{<<"Ringback-Media">>, ?EARLY_MEDIA}], []
              ,[<<"nolocal:ringback=", ?TONE/binary>>, <<"transfer_ringback=", ?TONE/binary>>]
              }
             ,{"on a new cluster, a route's Ringback-Media needs nothing left alone"
              ,[], [{<<"Ringback-Media">>, ?EARLY_MEDIA}], []
              ,[<<"transfer_ringback=", ?TONE/binary>>]
              }
             ,{"a bridge leaves the caller the route's Transfer-Media"
              ,[{<<"default_transfer_ringback">>, ?TRANSFER}], [{<<"Transfer-Media">>, ?TRANSFER_MEDIA}], []
              ,[<<"nolocal:transfer_ringback=", ?TRANSFER/binary>>]
              }
             ,{"a bridge leaves the caller both of the route's ringbacks"
              ,[{<<"default_ringback">>, ?TONE}]
              ,[{<<"Ringback-Media">>, ?EARLY_MEDIA}, {<<"Transfer-Media">>, ?TRANSFER_MEDIA}]
              ,[]
              ,[<<"nolocal:ringback=", ?TONE/binary>>, <<"nolocal:transfer_ringback=", ?TONE/binary>>]
              }
             ,{"a bridge's own Ringback is exported for both, whatever is stored or the route set"
              ,[{<<"default_ringback">>, ?TONE}, {<<"default_transfer_ringback">>, ?TRANSFER}]
              ,[{<<"Ringback-Media">>, ?EARLY_MEDIA}, {<<"Transfer-Media">>, ?TRANSFER_MEDIA}]
              ,[{<<"Ringback">>, ?BRIDGE_MEDIA}]
              ,[<<"ringback=", ?BRIDGE_MEDIA/binary>>, <<"transfer_ringback=", ?BRIDGE_MEDIA/binary>>]
              }
             ,{"a Ringback in the bridge's channel vars is its own too"
              ,[], [], [{<<"Custom-Channel-Vars">>, kz_json:from_list([{<<"Ringback">>, ?BRIDGE_MEDIA}])}]
              ,[<<"ringback=", ?BRIDGE_MEDIA/binary>>, <<"transfer_ringback=", ?BRIDGE_MEDIA/binary>>]
              }
             ]
     ]
    }.

%% The custom channel vars a route response sets mark which ringbacks are the
%% call's own.
route_ccvs_test_() ->
    [{Title, ?_assertEqual(Expected, route_marks(Route))}
     || {Title, Route, Expected} <-
            [{"a route with no ringback of its own marks none", [], {'false', 'false'}}
            ,{"Ringback-Media marks ringback", [{<<"Ringback-Media">>, ?EARLY_MEDIA}], {'true', 'false'}}
            ,{"Transfer-Media marks transfer_ringback", [{<<"Transfer-Media">>, ?TRANSFER_MEDIA}], {'false', 'true'}}
            ,{"both mark both"
             ,[{<<"Ringback-Media">>, ?EARLY_MEDIA}, {<<"Transfer-Media">>, ?TRANSFER_MEDIA}]
             ,{'true', 'true'}
             }
            ]
    ].

route_response(Route) ->
    kz_json:from_list([{<<"Msg-ID">>, <<"msg">>}
                      ,{<<"App-Name">>, <<"callflow">>}
                      ,{<<"Node">>, <<"callflow@probe.invalid">>}
                      | Route
                      ]).

%% Whether the route response's kz_multiset_encoded sets each mark.
route_marks(Route) ->
    #xmlElement{attributes=Attributes} = ecallmgr_fs_xml:route_resp_ccvs(route_response(Route)),
    [Data] = [kz_term:to_binary(Value) || #xmlAttribute{name='data', value=Value} <- Attributes],
    {binary:match(Data, <<"|ecallmgr_Route-Ringback=true">>) =/= 'nomatch'
    ,binary:match(Data, <<"|ecallmgr_Route-Transfer-Ringback=true">>) =/= 'nomatch'
    }.

%% The kz_export a bridge adds, on a channel whose record holds the custom
%% channel vars the route response set (as FreeSWITCH reports them, without
%% the ecallmgr_ prefix).
bridge_exports(Route, Bridge) ->
    #xmlElement{attributes=Attributes} = ecallmgr_fs_xml:route_resp_ccvs(route_response(Route)),
    [Data] = [kz_term:to_binary(Value) || #xmlAttribute{name='data', value=Value} <- Attributes],
    CCVs = [{K, V} || <<"ecallmgr_", KV/binary>> <- binary:split(Data, <<"|">>, ['global']),
                      [K, V] <- [binary:split(KV, <<"=">>)]
           ],
    Channel = #channel{uuid = <<"uuid">>, ccvs = kz_json:from_list(CCVs)},
    [{"application", <<"kz_export ", Args/binary>>}] =
        ecallmgr_fs_bridge:handle_ringback([], node(), <<"uuid">>, Channel, kz_json:from_list(Bridge)),
    Args.

%% The real kapps_config reads the settings from a mocked document. Its test
%% build applies the system_config schema's defaults to what it reads, from
%% crossbar's schemas, which are not on ecallmgr's path; a production build
%% takes the document as stored, as here.
setup() ->
    meck:new('kz_datamgr', ['non_strict']),
    meck:new('kapps_config_doc', ['passthrough']),
    meck:expect('kapps_config_doc', 'config_with_default_node', fun(JObj) -> JObj end).

cleanup(_) ->
    meck:unload(['kapps_config_doc', 'kz_datamgr']).

%% The settings are read by the real kapps_config, from a
%% system_config/ecallmgr document holding Stored as its defaults.
stored(Stored) ->
    Doc = kz_json:from_list([{<<"_id">>, ?APP_NAME}
                            ,{<<"default">>, kz_json:from_list(Stored)}
                            ]),
    Open = fun(<<"system_config">>, ?APP_NAME) -> {'ok', Doc};
              (_, _) -> {'error', 'not_found'}
           end,
    meck:expect('kz_datamgr', 'open_cache_doc', fun(Db, Id, _Options) -> Open(Db, Id) end),
    meck:expect('kz_datamgr', 'open_doc', Open).

route_sets(Route) ->
    JObj = kz_json:from_list([{<<"Msg-ID">>, <<"msg">>} | Route]),
    {set_data(ecallmgr_fs_xml:route_resp_ringback(JObj))
    ,set_data(ecallmgr_fs_xml:route_resp_transfer_ringback(JObj))
    }.

%% The data of a <action application="set"/> element.
set_data('undefined') -> 'undefined';
set_data(#xmlElement{name='action', attributes=Attributes}) ->
    Values = [{Name, kz_term:to_binary(Value)} || #xmlAttribute{name=Name, value=Value} <- Attributes],
    ?assertEqual(<<"set">>, props:get_value('application', Values)),
    props:get_value('data', Values).
