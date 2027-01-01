%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2012-2025, 2600Hz
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(bh_events).

-export([init/0
        ,event/3
        ,validate/2
        ,subscribe/2
        ,unsubscribe/2
        ,close/1
        ,authorize/2
        ,bindings/1
        ,account_id/2
        ]).

-spec init() -> 'ok'.
init() ->
    _ = blackhole_bindings:bind(<<"blackhole.authorize.subscribe">>, ?MODULE, 'authorize'),
    _ = blackhole_bindings:bind(<<"blackhole.validate.subscribe">>, ?MODULE, 'validate'),
    _ = blackhole_bindings:bind(<<"blackhole.validate.unsubscribe">>, ?MODULE, 'validate'),
    _ = blackhole_bindings:bind(<<"blackhole.command.subscribe">>, ?MODULE, 'subscribe'),
    _ = blackhole_bindings:bind(<<"blackhole.command.unsubscribe">>, ?MODULE, 'unsubscribe'),
    _ = blackhole_bindings:bind(<<"blackhole.session.close">>, ?MODULE, 'close'),
    'ok'.

-spec bindings(kz_json:object()) -> kz_term:ne_binaries().
bindings(Payload) ->
    Bindings = case kz_json:get_ne_binary_value([<<"data">>, <<"binding">>], Payload) of
                   'undefined' -> [];
                   Binding -> [Binding]
               end,
    kz_json:get_list_value([<<"data">>, <<"bindings">>], Payload, Bindings).

%% The plain ID, also when the client gives the name of the account's database:
%% the events have the plain one.
-spec account_id(bh_context:context(), kz_json:object()) -> kz_term:api_ne_binary().
account_id(Context, Payload) ->
    case kz_json:get_ne_binary_value([<<"data">>, <<"account_id">>], Payload) of
        'undefined' -> bh_context:auth_account_id(Context);
        <<"*">> -> <<"*">>;
        AccountId -> kzs_util:format_account_id(AccountId)
    end.

-spec authorize(bh_context:context(), kz_json:object()) -> bh_context:context().
authorize(Context, Payload) ->
    AccountId = account_id(Context, Payload),
    Bindings = bindings(Payload),
    authorize(Context, AccountId, Bindings).

authorize(Context, _AccountId, []) -> Context;
authorize(Context, AccountId, [Binding | Bindings]) ->
    Ctx = authorize_binding(Binding, AccountId, Context),
    case bh_context:success(Ctx) of
        'true' -> authorize(Ctx, AccountId, Bindings);
        'false' -> Ctx
    end.

authorize_binding(Binding, AccountId, Context) ->
    [Key | Keys] = binary:split(Binding, <<".">>, ['global']),
    Event = <<"blackhole.events.authorize.", Key/binary>>,
    Map = #{account_id => AccountId
           ,key => Key
           ,keys => Keys
           },
    checked(Context, blackhole_bindings:map(Event, [Context, Map])).

%% All checks have to let the subscription through. One that crashed has not, so
%% these are not run with `fold', which goes on as if it had.
-spec checked(bh_context:context(), list()) -> bh_context:context().
checked(Context, []) -> Context;
checked(Context, [Result | Results]) ->
    case bh_context:is_context(Result)
        andalso bh_context:success(Result)
    of
        'true' -> checked(Context, Results);
        'false' -> refused(Context, Result)
    end.

-spec refused(bh_context:context(), any()) -> bh_context:context().
refused(Context, Result) ->
    case bh_context:is_context(Result) of
        'true' -> Result;
        'false' -> bh_context:add_error(Context, <<"unable to authorize subscription">>)
    end.

-spec validate(bh_context:context(), kz_json:object()) -> bh_context:context().
validate(Context, Payload) ->
    case bindings(Payload) of
        [] -> bh_context:add_error(Context, <<"empty subscription">>);
        Bindings -> validate_subscription(Context, account_id(Context, Payload), Bindings)
    end.

-spec validate_subscription(bh_context:context(), kz_term:ne_binary(), kz_term:ne_binaries()) -> bh_context:context().
validate_subscription(Context, _AccountId, []) -> Context;
validate_subscription(Context, AccountId, [Binding | Bindings]) ->
    Ctx = validate_binding(Context, AccountId, Binding),
    case bh_context:success(Ctx) of
        'true' -> validate_subscription(Ctx, AccountId, Bindings);
        'false' -> Ctx
    end.

validate_binding(Context, AccountId, Binding) ->
    [Key | Keys] = binary:split(Binding, <<".">>, ['global']),
    Event = <<"blackhole.events.validate.", Key/binary>>,
    Map = #{account_id => AccountId
           ,key => Key
           ,keys => Keys
           },
    Res = blackhole_bindings:map(Event, [Context, Map]),
    validate_result(Context, Res).

-spec validate_result(bh_context:context(), kz_term:ne_binaries()) -> bh_context:context().
validate_result(Context, []) -> Context;
validate_result(Context, Res) ->
    case blackhole_bindings:failed(Res) of
        [Ctx | _] -> Ctx;
        [] -> case blackhole_bindings:succeeded(Res) of
                  [] -> Context;
                  [Ctx | _] -> Ctx
              end
    end.

-spec subscribe(bh_context:context(), kz_json:object()) -> bh_context:context().
subscribe(Context, Payload) ->
    AccountId = account_id(Context, Payload),
    Bindings = bindings(Payload),
    case subscribe(Context, AccountId, Bindings) of
        {Ctx, EventBindings} ->
            add_event_bindings(Ctx, EventBindings);
        Ctx ->
            Ctx
    end.

subscribe(Context, AccountId, Bindings) ->
    subscribe(Context, AccountId, Bindings, []).

subscribe(Context, _AccountId, [], Acc) -> {Context, Acc};
subscribe(Context, AccountId, [Binding | Bindings], Acc) ->
    [Key | Keys] = binary:split(Binding, <<".">>, ['global']),
    Event = <<"blackhole.events.bindings.", Key/binary>>,
    Map = #{account_id => AccountId
           ,key => Key
           ,keys => Keys
           },
    MapResults = blackhole_bindings:map(Event, [Context, Map]),
    case blackhole_bindings:succeeded(MapResults) of
        [] ->
            bh_context:add_error(Context, <<"no available subscriptions to requested binding">>);
        EvtBindings ->
            subscribe(Context, AccountId, Bindings, Acc ++ EvtBindings)
    end.

-spec unsubscribe(bh_context:context(), kz_json:object()) -> bh_context:context().
unsubscribe(Context, Payload) ->
    AccountId = account_id(Context, Payload),
    Bindings = bindings(Payload),
    case unsubscribe(Context, AccountId, Bindings) of
        {Ctx, EventBindings} ->
            remove_event_bindings(Ctx, EventBindings);
        Ctx ->
            Ctx
    end.

unsubscribe(Context, AccountId, Bindings) ->
    unsubscribe(Context, AccountId, Bindings, []).

unsubscribe(Context, _AccountId, [], Acc) -> {Context, Acc};
unsubscribe(Context, AccountId, [Binding | Bindings], Acc) ->
    [Key | Keys] = binary:split(Binding, <<".">>, ['global']),
    Event = <<"blackhole.events.bindings.", Key/binary>>,
    Map = #{account_id => AccountId
           ,key => Key
           ,keys => Keys
           },
    MapResults = blackhole_bindings:map(Event, [Context, Map]),
    case blackhole_bindings:succeeded(MapResults) of
        [] ->
            bh_context:add_error(Context, <<"no available subscriptions to requested binding">>);
        EvtBindings ->
            unsubscribe(Context, AccountId, Bindings, Acc ++ EvtBindings)
    end.

-spec event(map(), kz_term:ne_binary(), kz_json:object()) -> 'ok'.
event(Binding, RK, EventJObj) ->
    kz_log:put_callid(EventJObj),
    Name = kz_api:event_name(EventJObj),
    NormJObj = kz_json:normalize_jobj(
                 kz_api:public_fields(EventJObj)
                ),
    blackhole_data_emitter:event(Binding, RK, Name, NormJObj).

add_event_bindings(Context, BindingResults) ->
    {Ctx, Subscribed} = lists:foldl(fun add_event_bindings_fold/2, {Context, []}, BindingResults),
    Data = kz_json:from_list([{<<"subscribed">>, Subscribed}
                             ,{<<"subscriptions">>, bh_context:client_bindings(Ctx)}
                             ]),
    bh_context:set_resp_data(Ctx, Data).

%% A subscription counts for all of its listeners, also for one that another
%% subscription of the session has, as each gives its listeners back.
-spec add_event_bindings_fold(map(), {bh_context:context(), kz_term:ne_binaries()}) ->
          {bh_context:context(), kz_term:ne_binaries()}.
add_event_bindings_fold(#{requested := ClientBinding
                         ,subscribed := AMQPBindings
                         ,listeners := Listeners
                         }=Binding
                       ,{Context, Subs}
                       ) ->
    case [Held || #{requested := R, subscribed := S}=Held <- bh_context:bindings(Context)
                      ,R =:= ClientBinding
                      ,S =:= AMQPBindings
         ]
    of
        [] ->
            bh_bind(Context, Binding),
            blackhole_listener:add_bindings(Listeners),
            {bh_context:add_bindings(Context, [Binding]), Subs ++ [ClientBinding]};
        _Held ->
            {Context, Subs}
    end.

%% The listeners are shared by all sessions, so only what this one has is given
%% back, and as it was when it subscribed: the module can answer with others now,
%% such as those of this month's database.
%%
%% They are given back last. When something before that fails the session ends,
%% and `close/1' gives back all that it had before this request.
-spec remove_event_bindings(bh_context:context(), [map(),...]) -> bh_context:context().
remove_event_bindings(Context, BindingResults) ->
    Removed = [Held || Held <- bh_context:bindings(Context)
                           ,lists:any(fun(Asked) -> is_same_subscription(Held, Asked) end, BindingResults)
              ],
    bh_unbind_all(Context, Removed),
    remove_listeners(Removed),
    Ctx = bh_context:remove_bindings(Context, Removed),

    Data = kz_json:from_list([{<<"unsubscribed">>, [ClientBinding || #{requested := ClientBinding} <- Removed]}
                             ,{<<"subscriptions">>, bh_context:client_bindings(Ctx)}
                             ]),
    bh_context:set_resp_data(Ctx, Data).

%% A binding can be the same for all accounts, such as `conference.command.*', and
%% is then held once, for the account it was first subscribed with.
-spec is_same_subscription(map(), map()) -> boolean().
is_same_subscription(#{requested := ClientBinding, account_id := AccountId}
                    ,#{requested := ClientBinding, account_id := AccountId}
                    ) -> 'true';
is_same_subscription(#{requested := ClientBinding, subscribed := AMQPBindings}
                    ,#{requested := ClientBinding, subscribed := AMQPBindings}
                    ) -> 'true';
is_same_subscription(_Held, _Asked) -> 'false'.

-spec remove_listeners([map()]) -> 'ok'.
remove_listeners(Bindings) ->
    lists:foreach(fun(#{listeners := Listeners}) ->
                          blackhole_listener:remove_bindings(Listeners)
                  end
                 ,Bindings
                 ).

-spec bh_bind(bh_context:context(), map()) -> 'ok'.
bh_bind(Context, Binding) ->
    lists:foreach(fun({BHBinding, Module, Payload}) ->
                          blackhole_bindings:bind(BHBinding, Module, 'event', Payload)
                  end
                 ,bh_bindings(Context, Binding)
                 ).

-spec bh_unbind_all(bh_context:context(), [map()]) -> 'ok'.
bh_unbind_all(Context, Bindings) ->
    lists:foreach(fun(Binding) -> bh_unbind(Context, Binding) end, Bindings).

-spec bh_unbind(bh_context:context(), map()) -> 'ok'.
bh_unbind(Context, Binding) ->
    lists:foreach(fun({BHBinding, Module, Payload}) ->
                          blackhole_bindings:unbind(BHBinding, Module, 'event', Payload)
                  end
                 ,bh_bindings(Context, Binding)
                 ).

-spec bh_bindings(bh_context:context(), map()) -> [{kz_term:ne_binary(), module(), map()}].
bh_bindings(Context, #{requested := ClientBinding, subscribed := AMQPBindings}=Binding) ->
    Module = maps:get('module', Binding, ?MODULE),
    [{<<"blackhole.event.", AMQPBinding/binary>>
     ,Module
     ,#{subscribed_key => ClientBinding
       ,subscription_key => AMQPBinding
       ,session_pid => bh_context:websocket_pid(Context)
       ,session_id => bh_context:websocket_session_id(Context)
       }
     }
     || AMQPBinding <- AMQPBindings
    ].

%% Nothing gives the listeners back after this, so that is done first: it does not
%% fail, and unbinding does while `kazoo_bindings' is down.
-spec close(bh_context:context()) -> bh_context:context().
close(Context) ->
    Bindings = bh_context:bindings(Context),
    remove_listeners(Bindings),
    bh_unbind_all(Context, Bindings),
    bh_context:remove_bindings(Context, Bindings).
