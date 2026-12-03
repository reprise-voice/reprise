%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, 2600Hz
%%% @doc The event profiles served to FreeSWITCH in kazoo.conf.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(mod_com_kazoo_configuration_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("xmerl/include/xmerl.hrl").

channel_events_profile() ->
    #{event_handlers_el := Profiles} = mod_com_kazoo_configuration:build_content(),
    [Profile] = [P || P <- Profiles, attr("@name", P) =:= "channel_events"],
    Profile.

channel_sync_event() ->
    [Event] = xmerl_xpath:string("events/event[@name='CHANNEL_SYNC']", channel_events_profile()),
    Event.

attr(XPath, El) ->
    case xmerl_xpath:string(XPath, El) of
        [#xmlAttribute{value=Value}] -> Value;
        [] -> 'undefined'
    end.

%% the reply for a gone channel has no Unique-ID: its key falls back to the
%% Call-ID the request carried, so it keeps the third word ecallmgr's
%% call.CHANNEL_SYNC.* binding needs
channel_sync_routes_on_call_id_test() ->
    Event = channel_sync_event(),
    Fields = [{attr("@name", F), attr("@type", F), attr("@value", F)}
              || F <- xmerl_xpath:string("routing-key/field", Event)
             ],
    ?assertEqual([{"call", "static", "call"}
                 ,{"event", "first-of", "kazoo_event_name|Event-Subclass|Event-Name"}
                 ,{"Unique-ID", "first-of", "Unique-ID|Call-ID"}
                 ]
                ,Fields
                ),
    ?assertEqual("Unique-ID|Call-ID"
                ,attr("routing-key/param[@name='hash-event-field']/@value", Event)
                ).

%% the reply names the channel asked about and says when it is gone
channel_sync_renders_sync_fields_test() ->
    Event = channel_sync_event(),
    Fields = [{attr("@name", F), attr("@as", F)} || F <- xmerl_xpath:string("fields/field", Event)],
    ?assert(lists:member({"Call-ID", "Sync-Call-ID"}, Fields)),
    ?assert(lists:member({"Channel-Not-Found", 'undefined'}, Fields)),
    ?assert(lists:member({"Event-PID", 'undefined'}, Fields)).

%% the other events of the profile keep the profile's key
other_channel_events_keep_profile_key_test() ->
    Profile = channel_events_profile(),
    ?assertEqual([], xmerl_xpath:string("events/event[@name='DTMF']/routing-key", Profile)),
    ?assertEqual("Unique-ID", attr("routing-key/param[@name='hash-event-field']/@value", Profile)).
