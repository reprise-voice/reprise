%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Carrier legs of global resources leaving through the SBCs.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(stepswitch_sbc_tests).

-include_lib("eunit/include/eunit.hrl").
-include("stepswitch.hrl").

-define(SBC_1, <<"10.142.0.5:5060">>).
-define(SBC_2, <<"10.142.0.6:5060">>).
-define(SBC_1_INTERNAL, <<"10.142.0.5:5070">>).
-define(SBC_2_INTERNAL, <<"10.142.0.6:5070">>).
-define(PROXY_1, {<<"local">>, ?SBC_1, ?SBC_1_INTERNAL}).
-define(PROXY_2, {<<"local">>, ?SBC_2, ?SBC_2_INTERNAL}).
-define(PROXIES, [?PROXY_1, ?PROXY_2]).
-define(NUMBER, <<"+15552001353">>).
-define(ROUTE, <<"sip:+15552001353@sip.carrier.invalid">>).
-define(ROUTE_B, <<"sip:+15552001353@sip.other.invalid">>).
-define(ROUTE_C, <<"sip:+15552001353@sip.third.invalid">>).

%%%=============================================================================
%%% Which SBCs there are
%%%=============================================================================

node_proxies_test_() ->
    [{"the address behind the public one, on the port carriers use"
     ,?_assertEqual([?PROXY_1], stepswitch_sbc:node_proxies([sbc(<<"10.142.0.5">>)]))
     }
    ,{"every SBC once, whatever the order"
     ,?_assertEqual(?PROXIES
                   ,stepswitch_sbc:node_proxies([sbc(<<"10.142.0.6">>), sbc(<<"10.142.0.5">>), sbc(<<"10.142.0.6">>)])
                   )
     }
    ,{"an SBC without an internal listener"
     ,?_assertEqual([{<<"local">>, ?SBC_1, 'undefined'}]
                   ,stepswitch_sbc:node_proxies([sbc([listener(<<"udp">>, <<"10.142.0.5">>, 5060)], 'undefined')])
                   )
     }
    ,{"with several addresses, the one the media servers reach"
     ,?_assertEqual([?PROXY_2]
                   ,stepswitch_sbc:node_proxies([sbc([listener(<<"udp">>, <<"10.142.0.5">>, 5060)
                                                     ,listener(<<"udp">>, <<"10.142.0.6">>, 5060)
                                                     ]
                                                    ,<<"sip:10.142.0.6:5070;transport=udp">>
                                                    )])
                   )
     }
    ,{"an SBC that takes no SIP on udp 5060 is no use"
     ,?_assertEqual([]
                   ,stepswitch_sbc:node_proxies([sbc([listener(<<"tcp">>, <<"10.142.0.5">>, 5060)
                                                     ,listener(<<"udp">>, <<"10.142.0.5">>, 5070)
                                                     ]
                                                    ,<<"sip:10.142.0.5:5070;transport=udp">>
                                                    )])
                   )
     }
    ,{"an internal listener on another transport is not one the media servers can be sent to"
     ,?_assertEqual([{<<"local">>, ?SBC_1, 'undefined'}]
                   ,stepswitch_sbc:node_proxies([sbc([listener(<<"udp">>, <<"10.142.0.5">>, 5060)]
                                                    ,<<"sip:10.142.0.5:5070;transport=tcp">>
                                                    )])
                   )
     }
    ,{"an internal listener named without its transport is on UDP"
     ,?_assertEqual([?PROXY_1]
                   ,stepswitch_sbc:node_proxies([sbc([listener(<<"udp">>, <<"10.142.0.5">>, 5060)]
                                                    ,<<"sip:10.142.0.5:5070">>
                                                    )])
                   )
     }
    ,{"a node that is no SBC"
     ,?_assertEqual([], stepswitch_sbc:node_proxies([#kz_node{zone='local', roles=[]}]))
     }
    ,{"a Kamailio tagged as taking no carrier calls"
     ,?_assertEqual([?PROXY_1]
                   ,stepswitch_sbc:node_proxies([tagged([<<"presence">>, <<"no-carriers">>], sbc(<<"10.142.0.6">>))
                                                ,tagged([<<"edge">>], sbc(<<"10.142.0.5">>))
                                                ])
                   )
     }
    ].

%%%=============================================================================
%%% Which endpoints go through them
%%%=============================================================================

route_through_test_() ->
    [A, B, C] = [endpoint([{<<"Route">>, Route}]) || Route <- [?ROUTE, ?ROUTE_B, ?ROUTE_C]],
    Emergency = emergency(A),
    [{"one attempt stays one attempt"
     ,?_assertEqual([?SBC_1], proxy_ips([A]))
     }
    ,{"the next gateway goes through the next SBC, and round again"
     ,?_assertEqual([?SBC_1, ?SBC_2, ?SBC_1], proxy_ips([A, B, C]))
     }
    ,{"an emergency gateway is tried through each, then directly"
     ,?_assertEqual([?SBC_1, ?SBC_2, 'undefined', ?SBC_2], proxy_ips([Emergency, B]))
     }
    ,{"the same route twice takes the same SBC, and uses up one"
     ,?_assertEqual([?SBC_1, ?SBC_1, ?SBC_2], proxy_ips([A, A, B]))
     }
    ,{"only the proxy is added, and the mark is gone"
     ,?_assertEqual([kz_json:set_values([{<<"Proxy-Zone">>, <<"local">>}, {<<"Proxy-IP">>, ?SBC_1}], A)]
                   ,stepswitch_sbc:route_through(marked([A]), ?PROXIES)
                   )
     }
    ,{"an endpoint left alone does not use up an SBC"
     ,?_assertEqual(['undefined', ?SBC_1]
                   ,proxy_ips([endpoint([{<<"SIP-Interface">>, <<"sipinterface_2">>}]), A])
                   )
     }
    ,{"an endpoint that is not marked is dialled directly"
     ,?_assertEqual([A], stepswitch_sbc:route_through([A], ?PROXIES))
     }
    ].

untouched_test_() ->
    [{Title, ?_assertEqual([Endpoint], stepswitch_sbc:route_through(marked([Endpoint]), ?PROXIES))}
     || {Title, Endpoint}
            <- [{"a SIP interface of its own", endpoint([{<<"SIP-Interface">>, <<"sipinterface_2">>}])}
               ,{"a path in the route", endpoint([{<<"Route">>, <<?ROUTE/binary, ";fs_path=sip:192.0.2.1">>}])}
               ,{"headers in the route", endpoint([{<<"Route">>, <<?ROUTE/binary, "?X-Trunk=1">>}])}
               ,{"a loopback route", endpoint([{<<"Route">>, <<"loopback/+15552001353">>}])}
               ,{"no route", endpoint([{<<"Route">>, 'null'}])}
               ,{"a T1 span", endpoint([{<<"Endpoint-Type">>, <<"freetdm">>}])}
               ,{"a registration", endpoint([{<<"Invite-Format">>, <<"e164">>}])}
               ]
    ].

%%%=============================================================================
%%% Carriers reached over TLS
%%%=============================================================================

tls_test_() ->
    Plain = endpoint([]),
    TLS = tls(Plain),
    [{"a TLS carrier is sent to the SBC's internal listener"
     ,?_assertEqual([?SBC_1_INTERNAL], proxy_ips([TLS]))
     }
    ,{"a UDP carrier still goes to the carriers' listener"
     ,?_assertEqual([?SBC_1], proxy_ips([Plain]))
     }
    ,{"TLS asked for in the route"
     ,?_assertEqual([?SBC_1_INTERNAL]
                   ,proxy_ips([endpoint([{<<"Route">>, <<?ROUTE/binary, ":5061;transport=TLS">>}])])
                   )
     }
    ,{"TLS among other invite parameters"
     ,?_assertEqual([?SBC_1_INTERNAL]
                   ,proxy_ips([endpoint([{<<"SIP-Invite-Parameters">>, [<<"npdi">>, <<"transport=tls">>]}])])
                   )
     }
    ,{"another transport, or a parameter that only looks like one"
     ,?_assertEqual([?SBC_1, ?SBC_2]
                   ,proxy_ips([endpoint([{<<"SIP-Invite-Parameters">>, [<<"transport=tcp">>]}])
                              ,endpoint([{<<"Route">>, ?ROUTE_B}, {<<"SIP-Invite-Parameters">>, [<<"x-transport=tls">>]}])
                              ])
                   )
     }
    ,{"a TLS carrier through an SBC with no internal listener"
     ,?_assertEqual([?SBC_1]
                   ,[kz_json:get_value(<<"Proxy-IP">>, Endpoint)
                     || Endpoint <- stepswitch_sbc:route_through(marked([TLS]), [{<<"local">>, ?SBC_1, 'undefined'}])
                    ]
                   )
     }
    ,{"the next TLS carrier goes through the next SBC"
     ,?_assertEqual([?SBC_1_INTERNAL, ?SBC_2_INTERNAL]
                   ,proxy_ips([TLS, tls(endpoint([{<<"Route">>, ?ROUTE_B}]))])
                   )
     }
    ,{"an emergency TLS carrier is tried through each internal listener, then directly"
     ,?_assertEqual([?SBC_1_INTERNAL, ?SBC_2_INTERNAL, 'undefined'], proxy_ips([emergency(TLS)]))
     }
    ,{"TLS and UDP carriers in one call share out the SBCs alike"
     ,?_assertEqual([?SBC_1_INTERNAL, ?SBC_2, ?SBC_1_INTERNAL]
                   ,proxy_ips([TLS, endpoint([{<<"Route">>, ?ROUTE_B}]), tls(endpoint([{<<"Route">>, ?ROUTE_C}]))])
                   )
     }
    ,{"only the proxy is added"
     ,?_assertEqual([kz_json:set_values([{<<"Proxy-Zone">>, <<"local">>}, {<<"Proxy-IP">>, ?SBC_1_INTERNAL}], TLS)]
                   ,stepswitch_sbc:route_through(marked([TLS]), ?PROXIES)
                   )
     }
    ].

%%%=============================================================================
%%% Switching it on and off
%%%=============================================================================

%% Every combination of the system setting and the resource's own.
setting_test_() ->
    [{lists:flatten(io_lib:format("system ~p, resource ~p", [System, Resource]))
     ,with_platform(System, [sbc(<<"10.142.0.5">>)]
                   ,fun() -> proxy_ips(stepswitch_sbc:route(stepswitch_sbc:mark([endpoint([])], Resource)), 'routed') end
                   ,[Expected]
                   )
     }
     || {System, Resource, Expected} <- [{'false', 'undefined', 'undefined'}
                                        ,{'false', 'false', 'undefined'}
                                        ,{'false', 'true', ?SBC_1}
                                        ,{'true', 'undefined', ?SBC_1}
                                        ,{'true', 'false', 'undefined'}
                                        ,{'true', 'true', ?SBC_1}
                                        ]
    ].

no_sbc_test_() ->
    {"with no SBC alive the carrier is dialled directly"
    ,with_platform('true', []
                  ,fun() -> stepswitch_sbc:route(marked([endpoint([])])) end
                  ,[endpoint([])]
                  )
    }.

%% The SBCs of another zone are known too, and are never used: not beside this
%% zone's, and not when this zone has none.
same_zone_test_() ->
    Here = sbc(<<"10.142.0.5">>),
    Elsewhere = (sbc(<<"10.200.0.5">>))#kz_node{zone='elsewhere'},
    Route = fun() -> proxy_ips(stepswitch_sbc:route(marked([emergency(endpoint([]))])), 'routed') end,
    [{"only this zone's SBC", with_platform('true', [Elsewhere, Here], Route, [?SBC_1, 'undefined'])}
    ,{"another zone's is no substitute", with_platform('true', [Elsewhere], Route, ['undefined'])}
    ].

%%%=============================================================================
%%% From the resource document to the endpoint
%%%=============================================================================

resource_test_() ->
    [{Title
     ,with_platform('true', [sbc(<<"10.142.0.5">>)]
                   ,fun() ->
                            Resource = stepswitch_resources:resource_from_jobj(resource(Props)),
                            proxy_ips(stepswitch_sbc:route(stepswitch_resources:add_resource_proxies([endpoint([])], Resource, [])), 'routed')
                    end
                   ,Expected
                   )
     }
     || {Title, Props, Expected}
            <- [{"a global resource", [], [?SBC_1]}
               ,{"a global resource that opted out", [{<<"via_sbc">>, 'false'}], ['undefined']}
               ,{"an account's resource without a dedicated IP"
                ,[{<<"Is-Global">>, 'false'}, {<<"via_sbc">>, 'true'}]
                ,['undefined']
                }
               ,{"an account's resource with a dedicated IP"
                ,[{<<"Is-Global">>, 'false'}, {<<"Proxies">>, kz_json:from_list([{<<"local">>, <<"192.0.2.9">>}])}]
                ,[<<"192.0.2.9">>]
                }
               ]
    ].

%% Both `route_by' modules, from the resources of a request to the endpoints in
%% the order they are dialled.
request_test_() ->
    Elsewhere = [{<<"_id">>, <<"other">>}, {[<<"gateways">>], [gateway(<<"sip.other.invalid">>)]}],
    First = resource([{<<"weight_cost">>, 10}]),
    Second = resource([{<<"weight_cost">>, 20} | Elsewhere]),
    Twin = resource([{<<"weight_cost">>, 20}, {<<"_id">>, <<"twin">>}]),
    Emergency = resource([{<<"weight_cost">>, 10}, {<<"emergency">>, 'true'}]),
    [{lists:flatten(io_lib:format("~s, ~s", [Title, Name]))
     ,with_platform(Setting, [sbc(<<"10.142.0.5">>), sbc(<<"10.142.0.6">>)]
                   ,fun() -> paths(Endpoints([stepswitch_resources:resource_from_jobj(JObj) || JObj <- JObjs])) end
                   ,Expected
                   )
     }
     || {Title, Setting, JObjs, Expected}
            <- [{"two carriers go through two SBCs", 'true', [First, Second]
                ,[{<<"sip.carrier.invalid">>, 'one'}, {<<"sip.other.invalid">>, 'two'}]
                }
               ,{"the same carrier twice goes through one", 'true', [First, Twin]
                ,[{<<"sip.carrier.invalid">>, 'one'}, {<<"sip.carrier.invalid">>, 'one'}]
                }
               ,{"an emergency carrier is dialled directly last", 'true', [Emergency]
                ,[{<<"sip.carrier.invalid">>, 'one'}
                 ,{<<"sip.carrier.invalid">>, 'two'}
                 ,{<<"sip.carrier.invalid">>, 'direct'}
                 ]
                }
               ,{"switched off", 'false', [First, Second]
                ,[{<<"sip.carrier.invalid">>, 'direct'}, {<<"sip.other.invalid">>, 'direct'}]
                }
               ],
        {Name, Endpoints} <- [{"by resource", fun by_resource/1}, {"by selectors", fun by_selectors/1}]
    ].

%% A gateway set up for TLS, from the resource document to the endpoint.
tls_resource_test_() ->
    TLS = resource([{<<"gateways">>, [tls_gateway(<<"sip.carrier.invalid">>)]}]),
    Plain = resource([{<<"_id">>, <<"plain">>}, {<<"weight_cost">>, 20}
                     ,{<<"gateways">>, [gateway(<<"sip.other.invalid">>)]}
                     ]),
    {"a TLS gateway goes to the internal listener, a UDP one to the carriers' listener"
    ,with_platform('true', [sbc(<<"10.142.0.5">>)]
                  ,fun() ->
                           Resources = [stepswitch_resources:resource_from_jobj(JObj) || JObj <- [TLS, Plain]],
                           [{kz_json:get_value(<<"Route">>, Endpoint), kz_json:get_value(<<"Proxy-IP">>, Endpoint)}
                            || Endpoint <- by_resource(Resources)
                           ]
                   end
                  ,[{<<"sip:", ?NUMBER/binary, "@sip.carrier.invalid:5061">>, ?SBC_1_INTERNAL}
                   ,{<<"sip:", ?NUMBER/binary, "@sip.other.invalid">>, ?SBC_1}
                   ]
                  )
    }.

by_resource(Resources) ->
    meck:expect('kz_cache', 'fetch_local', fun(_Cache, 'global_resources') -> {'ok', Resources} end),
    stepswitch_resources:endpoints(?NUMBER, offnet_req()).

%% The selectors hand over the resources last first, and the endpoints of them
%% all are turned round at the end.
by_selectors(Resources) ->
    stepswitch_util:resources_to_endpoints(lists:reverse(Resources), ?NUMBER, offnet_req()).

offnet_req() ->
    kz_json:from_list([{<<"To-DID">>, ?NUMBER}
                      ,{<<"Account-ID">>, <<"account0000000000000000000000001">>}
                      ]).

%% Which SBC comes first is up to chance, so they are named in the order met.
paths(Endpoints) ->
    Met = lists:uniq([IP || Endpoint <- Endpoints, IP <- [kz_json:get_value(<<"Proxy-IP">>, Endpoint)], IP =/= 'undefined']),
    Names = [{'undefined', 'direct'} | lists:zip(Met, lists:sublist(['one', 'two'], length(Met)))],
    [begin
         [_, Host] = binary:split(kz_json:get_value(<<"Route">>, Endpoint), <<"@">>),
         ?assertEqual('undefined', kz_json:get_value(<<"Via-SBC">>, Endpoint)),
         {Host, props:get_value(kz_json:get_value(<<"Proxy-IP">>, Endpoint), Names)}
     end
     || Endpoint <- Endpoints
    ].

schema_test() ->
    {'ok', Schema} = kz_json_schema:fload(<<"resources">>),
    ?assertMatch({'ok', _}, kz_json_schema:validate(Schema, resource([{<<"via_sbc">>, 'true'}]))),
    ?assertMatch({'error', _}, kz_json_schema:validate(Schema, resource([{<<"via_sbc">>, <<"maybe">>}]))).

%%%=============================================================================
%%% Fixtures
%%%=============================================================================

with_platform(Setting, Nodes, Fun, Expected) ->
    {'setup'
    ,fun() ->
             meck:new('kapps_config', ['passthrough']),
             meck:expect('kapps_config', 'get_is_true'
                        ,fun(<<"stepswitch">>, <<"global_resources_via_sbc">>, 'false') -> Setting;
                            (_Category, _Key, Default) -> Default
                         end),
             meck:new('kz_config', ['passthrough']),
             meck:expect('kz_config', 'zone', fun() -> 'local' end),
             meck:new('kz_cache', ['passthrough']),
             meck:new('kz_services_reseller', ['passthrough']),
             meck:expect('kz_services_reseller', 'is_reseller', fun(_) -> 'false' end),
             meck:expect('kz_services_reseller', 'get_id', fun(_) -> 'undefined' end),
             'kz_nodes_ets' = ets:new('kz_nodes_ets', ['named_table', 'public', {'keypos', #kz_node.node}]),
             ets:insert('kz_nodes_ets', Nodes)
     end
    ,fun(_) ->
             ets:delete('kz_nodes_ets'),
             meck:unload(['kapps_config', 'kz_config', 'kz_cache', 'kz_services_reseller'])
     end
    ,fun(_) -> ?_assertEqual(Expected, Fun()) end
    }.

proxy_ips(Endpoints) ->
    proxy_ips(stepswitch_sbc:route_through(marked(Endpoints), ?PROXIES), 'routed').

proxy_ips(Endpoints, 'routed') ->
    [kz_json:get_value(<<"Proxy-IP">>, Endpoint) || Endpoint <- Endpoints].

marked(Endpoints) ->
    stepswitch_sbc:mark(Endpoints, 'true').

tls(Endpoint) ->
    kz_json:set_value(<<"SIP-Invite-Parameters">>, [<<"transport=tls">>], Endpoint).

emergency(Endpoint) ->
    kz_json:set_value([<<"Custom-Channel-Vars">>, <<"Emergency-Resource">>], <<"true">>, Endpoint).

tagged(Tags, Node) ->
    Node#kz_node{runtime=kz_json:from_list([{<<"tags">>, Tags}])}.

endpoint(Props) ->
    kz_json:set_values(Props
                      ,kz_json:from_list([{<<"Endpoint-Type">>, <<"sip">>}
                                         ,{<<"Invite-Format">>, <<"route">>}
                                         ,{<<"Route">>, ?ROUTE}
                                         ])
                      ).

resource(Props) ->
    kz_json:set_values(Props
                      ,kz_json:from_list([{<<"_id">>, <<"resource">>}
                                         ,{<<"name">>, <<"Carrier">>}
                                         ,{<<"gateways">>, [gateway(<<"sip.carrier.invalid">>)]}
                                         ,{<<"rules">>, [<<"^\\+1\\d{10}$">>]}
                                         ])
                      ).

gateway(Server) ->
    kz_json:from_list([{<<"server">>, Server}, {<<"enabled">>, 'true'}]).

%% As the carrier form sets one up for TLS.
tls_gateway(Server) ->
    kz_json:set_values([{<<"port">>, 5061}
                       ,{<<"invite_parameters">>, kz_json:from_list([{<<"static">>, [<<"transport=tls">>]}])}
                       ]
                      ,gateway(Server)
                      ).

%% What an SBC advertises (nodes-role.cfg) when it has a private address, a
%% public one in front of it and a listener of its own for the media servers.
sbc(Address) ->
    sbc([listener(<<"udp">>, Address, 5060)
        ,listener(<<"udp">>, Address, 7000)
        ,listener(<<"tcp">>, Address, 5060)
        ,listener(<<"tls">>, Address, 5061)
        ,kz_json:delete_key(<<"advertise">>, listener(<<"udp">>, Address, 5070))
        ]
       ,<<"sip:", Address/binary, ":5070;transport=udp">>
       ).

sbc(Listeners, DefaultURI) ->
    Named = [{listener_name(Listener), Listener} || Listener <- Listeners],
    Role = kz_json:from_list([{<<"Listeners">>, kz_json:from_list(Named)}
                             ,{<<"proxy-default-uri">>, DefaultURI}
                             ]),
    [Name|_] = kz_json:get_keys(<<"Listeners">>, Role),
    #kz_node{node=binary_to_atom(Name), zone='local', roles=[{<<"Proxy">>, Role}]}.

listener(Proto, Address, Port) ->
    kz_json:from_list([{<<"proto">>, Proto}
                      ,{<<"address">>, Address}
                      ,{<<"port">>, Port}
                      ,{<<"advertise">>, <<Proto/binary, ":203.0.113.10:", (integer_to_binary(Port))/binary>>}
                      ]).

listener_name(Listener) ->
    kz_binary:join([kz_json:get_binary_value(Key, Listener) || Key <- [<<"proto">>, <<"address">>, <<"port">>]], <<":">>).
