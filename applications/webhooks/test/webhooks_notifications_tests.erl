%%%-----------------------------------------------------------------------------
%%% @doc A notifications hook is not sent what signs a user in.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(webhooks_notifications_tests).

-include_lib("eunit/include/eunit.hrl").
-include("webhooks.hrl").

secrets_test_() ->
    Reset = [{<<"Event-Name">>, <<"password_recovery">>}
            ,{<<"Email">>, <<"ann@example.com">>}
            ,{<<"Password-Reset-Link">>, <<"http://example.com/?recovery=secret">>}
            ],
    NewUser = [{<<"Event-Name">>, <<"new_user">>}
              ,{<<"User-ID">>, <<"ann">>}
              ,{<<"Password">>, <<"secret">>}
              ],
    [{"a v1 hook gets the reset without its link", ?_assertEqual({<<"ann@example.com">>, 'undefined'}, fields(v1(Reset), <<"email">>, <<"password_reset_link">>))}
    ,{"so does a v2 hook", ?_assertEqual({<<"ann@example.com">>, 'undefined'}, fields(v2(Reset), <<"email">>, <<"password_reset_link">>))}
    ,{"a v1 hook gets the new user without the password", ?_assertEqual({<<"ann">>, 'undefined'}, fields(v1(NewUser), <<"user_id">>, <<"password">>))}
    ,{"so does a v2 hook", ?_assertEqual({<<"ann">>, 'undefined'}, fields(v2(NewUser), <<"user_id">>, <<"password">>))}
    ].

fields(JObj, Kept, Removed) ->
    {kz_json:get_value(Kept, JObj), kz_json:get_value(Removed, JObj)}.

v1(Props) ->
    {V1, _} = fired(Props),
    V1.

v2(Props) ->
    {_, V2} = fired(Props),
    kz_json:get_json_value(<<"data">>, V2).

%% What a notification hands to the hooks of its account, in both versions.
fired(Props) ->
    Notification = kz_json:from_list([{<<"Event-Category">>, <<"notification">>}
                                     ,{<<"Account-ID">>, <<"account0000000000000000000000001">>}
                                     ,{<<"App-Name">>, <<"crossbar">>}
                                     ,{<<"App-Version">>, <<"5.0.0">>}
                                     ,{<<"Msg-ID">>, <<"msg">>}
                                     ,{<<"Server-ID">>, <<>>}
                                      | Props
                                     ]),
    Self = self(),
    meck:new('webhooks_util', ['passthrough']),
    meck:expect('webhooks_util', 'find_webhooks', fun(_, _) -> [#webhook{hook_event = <<"notifications">>}] end),
    meck:expect('webhooks_util', 'fire_hooks', fun(V1, V2, _) -> Self ! {'fired', V1, V2}, 'ok' end),
    try 'ok' = webhooks_notifications:handle_event(Notification, []),
         receive {'fired', V1, V2} -> {V1, V2} after 0 -> 'error' end
    after meck:unload()
    end.
