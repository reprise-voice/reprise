%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Sends the carrier legs of global resources out through the SBCs.
%%%
%%% Without this a global resource's INVITE leaves from the media server that
%%% holds the call. With it each endpoint gets an SBC as its `Proxy-IP', the
%%% same key an account's dedicated IP sets, and ecallmgr adds it to the dial
%%% string as `fs_path'. The carrier then sees the SBC's public address, and
%%% its requests in the dialog come back through the SBC.
%%%
%%% A carrier reached over TLS is sent to the SBC's internal listener instead,
%%% where the SBC has one. The SBC then record-routes twice, its public TLS
%%% address facing the carrier and its private one facing the media server, so
%%% the media server's own requests in the dialog stay on the private network.
%%%
%%% The SBCs are the ones advertising themselves in the local zone, so there is
%%% no list to keep. One that stops is forgotten when its last advertisement
%%% expires.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(stepswitch_sbc).

-export([mark/2
        ,route/1
        ]).

-ifdef(TEST).
-export([route_through/2
        ,node_proxies/1
        ]).
-endif.

-include("stepswitch.hrl").

%% The listener phones and carriers use. It advertises the SBC's public address
%% in Via and Record-Route. The listener the media servers are reached from
%% (`proxy-default-uri', port 5070) advertises nothing. A request from it to a
%% carrier over UDP leaves from that same socket, and a carrier given its
%% private address could not send a BYE back.
%%
%% Over TLS the request has to leave from the TLS listener, which advertises
%% the public address, so there the internal listener is used (see
%% `proxy_for/2').
-define(SBC_PORT, 5060).

%% On an endpoint between `mark/2' and `route/1' only, never sent to ecallmgr.
-define(MARK, <<"Via-SBC">>).

%% A Kamailio with this among its `KZ_NODE_TAGS' takes no carrier calls.
-define(TAG_NO_CARRIERS, <<"no-carriers">>).

%% An SBC: its zone, its address for carriers on UDP and TLS, and its internal
%% listener's address when it has one.
-type proxy() :: {kz_term:ne_binary(), kz_term:ne_binary(), kz_term:api_ne_binary()}.
-type proxies() :: [proxy()].

%%------------------------------------------------------------------------------
%% @doc Mark a global resource's endpoints to leave through an SBC, when the
%% resource's `via_sbc' says so or, when it says nothing, the system setting.
%% @end
%%------------------------------------------------------------------------------
-spec mark(stepswitch_resources:endpoints(), kz_term:api_boolean()) -> stepswitch_resources:endpoints().
mark(Endpoints, ViaSBC) ->
    case is_enabled(ViaSBC) of
        'false' -> Endpoints;
        'true' -> [kz_json:set_value(?MARK, 'true', Endpoint) || Endpoint <- Endpoints]
    end.

-spec is_enabled(kz_term:api_boolean()) -> boolean().
is_enabled('undefined') ->
    kapps_config:get_is_true(?SS_CONFIG_CAT, <<"global_resources_via_sbc">>, 'false');
is_enabled(ViaSBC) -> ViaSBC.

-spec is_marked(stepswitch_resources:endpoint()) -> boolean().
is_marked(Endpoint) ->
    kz_json:is_true(?MARK, Endpoint).

-spec unmark(stepswitch_resources:endpoint()) -> stepswitch_resources:endpoint().
unmark(Endpoint) ->
    kz_json:delete_key(?MARK, Endpoint).

%%------------------------------------------------------------------------------
%% @doc Give the marked endpoints an SBC each. This takes all the endpoints of
%% a call at once, in the order they are dialled, so that the next carrier is
%% tried through another SBC than the last.
%%
%% With no SBC known the endpoints are dialled directly: a call the carrier may
%% refuse is better than one that is never sent.
%% @end
%%------------------------------------------------------------------------------
-spec route(stepswitch_resources:endpoints()) -> stepswitch_resources:endpoints().
route(Endpoints) ->
    case lists:any(fun is_marked/1, Endpoints) of
        'false' -> Endpoints;
        'true' -> maybe_route_through(Endpoints, proxies())
    end.

-spec maybe_route_through(stepswitch_resources:endpoints(), proxies()) -> stepswitch_resources:endpoints().
maybe_route_through(Endpoints, []) ->
    lager:warning("no SBC is advertising in this zone, the carrier is dialled from the media server"),
    [unmark(Endpoint) || Endpoint <- Endpoints];
maybe_route_through(Endpoints, Proxies) ->
    route_through(Endpoints, kz_term:shuffle_list(Proxies)).

%%------------------------------------------------------------------------------
%% @doc An endpoint is one attempt at the carrier and goes through one SBC, so
%% no attempt is repeated. The next endpoint takes the next SBC.
%%
%% An endpoint with the route of an earlier one takes the same SBC as that one.
%% ecallmgr drops the second of two endpoints that are dialled alike, and they
%% have to stay alike for that.
%%
%% An emergency endpoint is tried through every SBC in turn and then directly.
%% An SBC that has just died is known for some seconds more, and a carrier may
%% not have allowed the SBCs. There another attempt costs less than a call that
%% fails.
%% @end
%%------------------------------------------------------------------------------
-spec route_through(stepswitch_resources:endpoints(), proxies()) -> stepswitch_resources:endpoints().
route_through(Endpoints, Proxies) ->
    route_through(Endpoints, Proxies, #{}).

-spec route_through(stepswitch_resources:endpoints(), proxies(), #{kz_term:ne_binary() => proxy()}) ->
          stepswitch_resources:endpoints().
route_through([], _Proxies, _Taken) -> [];
route_through([Marked|Endpoints], [Proxy|Others]=Proxies, Taken) ->
    Endpoint = unmark(Marked),
    Route = kz_json:get_ne_binary_value(<<"Route">>, Endpoint),
    case is_marked(Marked)
        andalso is_routable(Endpoint)
    of
        'false' ->
            [Endpoint | route_through(Endpoints, Proxies, Taken)];
        'true' ->
            case {is_emergency(Endpoint), maps:get(Route, Taken, 'undefined')} of
                {'true', _Earlier} ->
                    add_proxies(Endpoint, Proxies)
                        ++ [Endpoint | route_through(Endpoints, Others ++ [Proxy], Taken#{Route => Proxy})];
                {'false', 'undefined'} ->
                    add_proxies(Endpoint, [Proxy])
                        ++ route_through(Endpoints, Others ++ [Proxy], Taken#{Route => Proxy});
                {'false', Earlier} ->
                    add_proxies(Endpoint, [Earlier])
                        ++ route_through(Endpoints, Proxies, Taken)
            end
    end.

-spec add_proxies(stepswitch_resources:endpoint(), proxies()) -> stepswitch_resources:endpoints().
add_proxies(Endpoint, Proxies) ->
    stepswitch_resources:maybe_add_proxies([Endpoint], [proxy_for(Endpoint, Proxy) || Proxy <- Proxies], []).

%%------------------------------------------------------------------------------
%% @doc The address of an SBC an endpoint is sent to.
%%
%% The SBC record-routes with the socket the request came in on facing the
%% media server, and the media server's requests in the dialog (re-INVITEs
%% with SRTP keys among them, and the BYE) go there. On the carriers' listener
%% that is the SBC's public address, which takes them off the private network.
%%
%% A request in on the internal listener and out over TLS changes socket, so
%% the SBC writes two Record-Routes: the internal one facing the media server
%% and the public TLS one facing the carrier. Over UDP it would leave from the
%% internal listener itself, and the carrier would see its private address, so
%% only TLS goes there.
%% @end
%%------------------------------------------------------------------------------
-spec proxy_for(stepswitch_resources:endpoint(), proxy()) -> {kz_term:ne_binary(), kz_term:ne_binary()}.
proxy_for(Endpoint, {Zone, Carriers, Internal}) ->
    case Internal =/= 'undefined'
        andalso is_tls(Endpoint)
    of
        'true' -> {Zone, Internal};
        'false' -> {Zone, Carriers}
    end.

%% A gateway asks for TLS with `transport=tls' among its invite parameters,
%% which FreeSWITCH adds to the request URI.
-spec is_tls(stepswitch_resources:endpoint()) -> boolean().
is_tls(Endpoint) ->
    Parameters = kz_json:get_list_value(<<"SIP-Invite-Parameters">>, Endpoint, []),
    Route = kz_json:get_ne_binary_value(<<"Route">>, Endpoint),
    lists:any(fun is_tls_parameter/1, [Route | Parameters]).

-spec is_tls_parameter(any()) -> boolean().
is_tls_parameter(Parameter) when is_binary(Parameter) ->
    'nomatch' =/= re:run(Parameter, <<"(^|;)\\s*transport\\s*=\\s*tls\\s*(;|$)">>, ['caseless']);
is_tls_parameter(_Parameter) -> 'false'.

%% Only a plain SIP route can be given an SBC. A SIP interface of the
%% resource's own or an `fs_path' in the route is a path somebody chose. After
%% a `?' come headers, and a parameter cannot be added behind them.
-spec is_routable(stepswitch_resources:endpoint()) -> boolean().
is_routable(Endpoint) ->
    kz_json:get_ne_binary_value(<<"Endpoint-Type">>, Endpoint) =:= <<"sip">>
        andalso kz_json:get_ne_binary_value(<<"Invite-Format">>, Endpoint) =:= <<"route">>
        andalso kz_json:get_ne_binary_value(<<"SIP-Interface">>, Endpoint) =:= 'undefined'
        andalso is_routable_uri(kz_json:get_ne_binary_value(<<"Route">>, Endpoint)).

-spec is_routable_uri(kz_term:api_ne_binary()) -> boolean().
is_routable_uri(<<"sip:", URI/binary>>) ->
    binary:match(URI, [<<";fs_path=">>, <<"?">>]) =:= 'nomatch';
is_routable_uri(_Route) -> 'false'.

-spec is_emergency(stepswitch_resources:endpoint()) -> boolean().
is_emergency(Endpoint) ->
    kz_json:is_true(?CCV(<<"Emergency-Resource">>), Endpoint).

%%------------------------------------------------------------------------------
%% @doc The SBCs alive in this zone. Every Kamailio advertises the same role,
%% whatever it is there for, so one that is no SBC for carriers says so with a
%% tag.
%% @end
%%------------------------------------------------------------------------------
-spec proxies() -> proxies().
proxies() ->
    node_proxies(kz_nodes:with_role(<<"Proxy">>)).

-spec node_proxies(kz_types:kz_nodes()) -> proxies().
node_proxies(Nodes) ->
    lists:usort([{kz_term:to_binary(Zone)
                 ,<<Address/binary, ":", (integer_to_binary(?SBC_PORT))/binary>>
                 ,internal_listener(Role)
                 }
                 || #kz_node{roles=Roles, zone=Zone, runtime=Runtime} <- Nodes,
                    not lists:member(?TAG_NO_CARRIERS, node_tags(Runtime)),
                    Role <- [props:get_value(<<"Proxy">>, Roles)],
                    Address <- sbc_address(Role)
                ]).

-spec node_tags(kz_term:api_object()) -> kz_term:ne_binaries().
node_tags('undefined') -> [];
node_tags(Runtime) ->
    kz_json:get_list_value(<<"tags">>, Runtime, []).

%% The address the SBC names for its own side of the network is preferred, as
%% the one the media servers are known to reach.
-spec sbc_address(kz_term:api_object()) -> kz_term:ne_binaries().
sbc_address('undefined') -> [];
sbc_address(Role) ->
    Listeners = kz_json:get_json_value(<<"Listeners">>, Role, kz_json:new()),
    Addresses = lists:usort(kz_json:foldl(fun collect_address/3, [], Listeners)),
    Internal = internal_address(kz_json:get_ne_binary_value(<<"proxy-default-uri">>, Role)),
    case lists:member(Internal, Addresses) of
        'true' -> [Internal];
        'false' -> lists:sublist(Addresses, 1)
    end.

-spec collect_address(kz_json:key(), kz_json:object(), kz_term:ne_binaries()) -> kz_term:ne_binaries().
collect_address(_Name, Listener, Addresses) ->
    case {kz_json:get_ne_binary_value(<<"proto">>, Listener)
         ,kz_json:get_integer_value(<<"port">>, Listener)
         ,kz_json:get_ne_binary_value(<<"address">>, Listener)
         }
    of
        {_Proto, _Port, 'undefined'} -> Addresses;
        {<<"udp">>, ?SBC_PORT, Address} -> [Address | Addresses];
        _Listener -> Addresses
    end.

-spec internal_address(kz_term:api_ne_binary()) -> kz_term:api_ne_binary().
internal_address('undefined') -> 'undefined';
internal_address(URI) ->
    %% kzsip_uri:parse/1 throws on a URI with no user, as this one is
    case re:run(URI, <<"^sip:([^:;]+)">>, [{'capture', 'all_but_first', 'binary'}]) of
        {'match', [Address]} -> Address;
        'nomatch' -> 'undefined'
    end.

%% The internal listener as `address:port', when the SBC has one on UDP: the
%% address goes into the dial string as a path with no transport of its own,
%% and FreeSWITCH sends that over UDP.
-spec internal_listener(kz_term:api_object()) -> kz_term:api_ne_binary().
internal_listener('undefined') -> 'undefined';
internal_listener(Role) ->
    URI = kz_json:get_ne_binary_value(<<"proxy-default-uri">>, Role, <<>>),
    case re:run(URI
               ,<<"^sip:([^:;]+:[0-9]+)(;transport=udp)?$">>
               ,[{'capture', [1], 'binary'}, 'caseless']
               )
    of
        {'match', [Listener]} -> Listener;
        'nomatch' -> 'undefined'
    end.
