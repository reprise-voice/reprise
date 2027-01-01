%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2024, 2600Hz
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(bh_notifications).

-export([init/0
        ,validate/2
        ,bindings/2
        ]).

-include("blackhole.hrl").

-define(LISTEN_TO
       ,kapps_config:get_ne_binaries(?CONFIG_CAT
                                    ,<<"notification_events">>
                                    ,[<<"missed_call">>]
                                    )
       ).

-define(BINDING_STRING(Category, Name), <<"notifications.", (Category)/binary, ".", (Name)/binary>>).

%% The routing key of a notification does not say whose it is. `blackhole_listener'
%% adds the account of the event to it, and this is the key that matches.
-define(ACCOUNT_BINDING(Binding, AccountId), <<(Binding)/binary, ".", (AccountId)/binary>>).

-spec init() -> any().
init() ->
    init_bindings(),
    _ = blackhole_bindings:bind(<<"blackhole.events.validate.notifications">>, ?MODULE, 'validate'),
    blackhole_bindings:bind(<<"blackhole.events.bindings.notifications">>, ?MODULE, 'bindings').

-spec init_bindings() -> 'ok'.
init_bindings() ->
    DefaultBindings = [kapi_definition:binding(kapi_notifications:api_definition(Evt)) || Evt <- ?LISTEN_TO],
    case kapps_config:set_default(?CONFIG_CAT, [<<"bindings">>, <<"notifications">>], DefaultBindings) of
        {'ok', _} -> lager:debug("initialized notifications bindings");
        {'error', _E} -> lager:info("failed to initialize notifications bindings: ~p", [_E])
    end.

-spec validate(bh_context:context(), map()) -> bh_context:context().
validate(Context, #{keys := [Category, <<"*">>]}) ->
    case lists:member(Category, get_categories(?LISTEN_TO)) of
        'true' -> Context;
        'false' -> bh_context:add_error(Context, <<"event category ", Category/binary, " not supported">>)
    end;
validate(Context, #{keys := [Category, Event]}) ->
    case lists:member(Event, ?LISTEN_TO)
        andalso Category =:= get_category(Event)
    of
        'true' -> Context;
        'false' -> bh_context:add_error(Context, <<"event ", Category/binary, ".", Event/binary, " not supported">>)
    end.

-spec bindings(bh_context:context(), map()) -> map().
bindings(_Context
        ,#{account_id := AccountId
          ,keys := [Category, <<"*">>]
          }=Map
        ) ->
    Requested = ?BINDING_STRING(Category, <<"*">>),
    Subscribed = [?ACCOUNT_BINDING(Binding, AccountId)
                  || Binding <- category_bindings(Category, ?LISTEN_TO)
                 ],
    Listeners = [listener(Event) || Event <- category_events(Category, ?LISTEN_TO)],
    Map#{requested => Requested
        ,subscribed => Subscribed
        ,listeners => Listeners
        };
bindings(_Context
        ,#{account_id := AccountId
          ,keys := [_Category, Event]
          }=Map
        ) ->
    Requested = kapi_definition:binding(kapi_notifications:api_definition(Event)),
    Subscribed = [?ACCOUNT_BINDING(Requested, AccountId)],
    Listeners = [listener(Event)],
    Map#{requested => Requested
        ,subscribed => Subscribed
        ,listeners => Listeners
        }.

%% Helpers

-spec get_category(kz_term:ne_binary()) -> kz_term:ne_binary().
get_category(Event) ->
    kapi_definition:category(kapi_notifications:api_definition(Event)).

%% One for each event, also for all those of a category: `blackhole_listener'
%% counts who needs a listener, and takes its routing key from the broker when
%% nobody does. Two that differ and share a key would take it from each other.
-spec listener(kz_term:ne_binary()) -> {'amqp', 'notifications', kz_term:proplist()}.
listener(Event) ->
    {'amqp'
    ,'notifications'
    ,[{'restrict_to', [kapi_definition:restrict_to(kapi_notifications:api_definition(Event))]}
     ,'federate'
     ]
    }.

%%------------------------------------------------------------------------------
%% @doc Get categories related to the provided events
%% @end
%%------------------------------------------------------------------------------
get_categories(Events) ->
    SetOfCats = lists:foldl(fun add_event_definition/2, sets:new(), Events),
    sets:to_list(SetOfCats).

add_event_definition(Event, SetOfCats) ->
    Definition = kapi_notifications:api_definition(Event),
    add_definition_category(Definition, SetOfCats).

add_definition_category(Definition, SetOfCats) ->
    sets:add_element(kapi_definition:category(Definition), SetOfCats).

%%------------------------------------------------------------------------------
%% @doc Get category bindings associated with given notification events
%% @end
%%------------------------------------------------------------------------------
-spec category_bindings(kz_term:ne_binary(), kz_term:ne_binaries()) -> kz_term:ne_binaries().
category_bindings(Category, Events) ->
    [kapi_definition:binding(kapi_notifications:api_definition(Event))
     || Event <- category_events(Category, Events)
    ].

%%------------------------------------------------------------------------------
%% @doc Get those of the given notification events that are in the category
%% @end
%%------------------------------------------------------------------------------
-spec category_events(kz_term:ne_binary(), kz_term:ne_binaries()) -> kz_term:ne_binaries().
category_events(Category, Events) ->
    [Event || Event <- Events, get_category(Event) =:= Category].
