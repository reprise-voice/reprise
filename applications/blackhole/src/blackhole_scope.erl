%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Sockets that may do less than their account may.
%%%
%%% A socket opened with a Kazoo token may subscribe to anything of the
%%% token's account and its descendants. An application can also hand out keys
%%% of its own, for a client that should see one thing and nothing else: it
%%% binds `blackhole.scope.{KIND}' to `scope/1' of a module with the callbacks
%%% below, and a client sends `{KIND}:{KEY}' as its `auth_token'.
%%%
%%% The scope that module answers is kept on the socket, and from then on:
%%% <ul>
%%% <li>an action is refused unless `allow/3' says yes, whatever the action
%%% is, before it is validated;</li>
%%% <li>an event is dropped unless `wants/2' says yes, as the last thing
%%% before it is written to the socket;</li>
%%% <li>`refresh/1' is asked every half minute for the scope as it is now, and
%%% `gone' closes the socket. That is how a key that has been withdrawn stops
%%% working on a socket that is already open.</li>
%%% </ul>
%%%
%%% A callback that crashes refuses the action or drops the event.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(blackhole_scope).

-export([is_scoped_token/1
        ,authenticate/2
        ,allow/3
        ,wants/2
        ,start_refresh/1, refreshed/2
        ,schedule_refresh/0, schedule_refresh/2
        ]).

-include("blackhole.hrl").

-define(REFRESH_MS, 30 * ?MILLISECONDS_IN_SECOND).

-type scope() :: #{'module' := module()
                  ,'account_id' := kz_term:ne_binary()
                  ,_ => _
                  }.
-export_type([scope/0]).

%% The scope a key stands for, or why it stands for none. Bound to
%% `blackhole.scope.{KIND}' and called with everything after the kind.
-callback scope(kz_term:ne_binary()) -> {'scope', scope()} | {'error', any()}.

%% Whether a socket with this scope may ask for `Action', given its payload.
-callback allow(scope(), kz_term:ne_binary(), kz_json:object()) -> boolean().

%% Whether an event is one for this scope. The object is the event as the
%% client would get it, with its fields under `data'.
-callback wants(scope(), kz_json:object()) -> boolean().

%% The scope as it is now, or that there is none any more.
-callback refresh(scope()) -> {'ok', scope()} | 'gone'.

%%------------------------------------------------------------------------------
%% @doc Whether a token names a kind of key. A JWT has no colon in it, and
%% neither does the id of a token document.
%% @end
%%------------------------------------------------------------------------------
-spec is_scoped_token(kz_term:api_binary()) -> boolean().
is_scoped_token(<<Token/binary>>) ->
    case split(Token) of
        {_Kind, _Key} -> 'true';
        'undefined' -> 'false'
    end;
is_scoped_token(_) -> 'false'.

-spec authenticate(bh_context:context(), kz_term:ne_binary()) -> bh_context:context().
authenticate(Context, Token) ->
    {Kind, Key} = split(Token),
    Results = blackhole_bindings:map(<<"blackhole.scope.", Kind/binary>>, [Key]),
    case [Scope || {'scope', #{'module' := _, 'account_id' := _}=Scope} <- Results] of
        [#{'account_id' := AccountId}=Scope | _] ->
            lager:info("~s key is valid, authenticating account is ~s", [Kind, AccountId]),
            bh_context:setters(Context
                              ,[{fun bh_context:set_auth_account_id/2, AccountId}
                               ,{fun bh_context:set_scope/2, Scope}
                               ]);
        [] ->
            lager:info("failed to authenticate a ~s key", [Kind]),
            bh_context:add_error(Context, <<"failed to authenticate token">>)
    end.

%%------------------------------------------------------------------------------
%% @doc The context as it is when the action is allowed, or with an error.
%% @end
%%------------------------------------------------------------------------------
-spec allow(bh_context:context(), kz_term:ne_binary(), kz_json:object()) -> bh_context:context().
allow(Context, Action, Payload) ->
    case bh_context:scope(Context) of
        'undefined' -> Context;
        #{'module' := Module}=Scope ->
            case ask(Module, 'allow', [Scope, Action, Payload]) of
                'true' -> Context;
                _Else -> bh_context:add_error(Context, <<"not allowed for this token">>)
            end
    end.

%%------------------------------------------------------------------------------
%% @doc Whether a message for the client may be written to its socket. Only
%% events are weighed: a reply answers an action `allow/3' has let through.
%% @end
%%------------------------------------------------------------------------------
-spec wants(bh_context:context(), kz_json:object()) -> boolean().
wants(Context, Message) ->
    case bh_context:scope(Context) of
        'undefined' -> 'true';
        #{'module' := Module}=Scope ->
            kz_json:get_ne_binary_value(<<"action">>, Message) =:= <<"reply">>
                orelse ask(Module, 'wants', [Scope, Message]) =:= 'true'
    end.

%%------------------------------------------------------------------------------
%% @doc Read the scope again, in a process of its own: it may take a while,
%% and a socket that waits for it sends nothing meanwhile and has its events
%% dropped when too many are waiting (`blackhole_data_emitter').
%%
%% The process ends with the answer, so the socket is sent one
%% `{scope_refreshed, Ref, process, Pid, Answer}' however it ends.
%% @end
%%------------------------------------------------------------------------------
-spec start_refresh(bh_context:context()) -> 'ok'.
start_refresh(Context) ->
    case bh_context:scope(Context) of
        'undefined' -> 'ok';
        #{'module' := Module}=Scope ->
            Refresh = fun() -> exit({'answer', ask(Module, 'refresh', [Scope])}) end,
            _ = spawn_opt(Refresh, [{'monitor', [{'tag', 'scope_refreshed'}]}]),
            'ok'
    end.

%%------------------------------------------------------------------------------
%% @doc The context with the scope a refresh answered, or `gone'. A refresh
%% that crashes leaves the scope as it was: the next one is half a minute away,
%% and a datastore that is down for a moment should not close every socket.
%% @end
%%------------------------------------------------------------------------------
-spec refreshed(bh_context:context(), any()) -> {'ok', bh_context:context()} | 'gone'.
refreshed(Context, {'answer', {'ok', #{'module' := _, 'account_id' := _}=NewScope}}) ->
    {'ok', bh_context:set_scope(Context, NewScope)};
refreshed(_Context, {'answer', 'gone'}) -> 'gone';
refreshed(Context, _Else) -> {'ok', Context}.

%%------------------------------------------------------------------------------
%% @doc Start the refreshes, in the socket's own process, when an action has
%% just given the socket its scope.
%% @end
%%------------------------------------------------------------------------------
-spec schedule_refresh(bh_context:context(), bh_context:context()) -> 'ok'.
schedule_refresh(Before, After) ->
    case {bh_context:scope(Before), bh_context:scope(After)} of
        {'undefined', #{}} -> schedule_refresh();
        _ -> 'ok'
    end.

-spec schedule_refresh() -> 'ok'.
schedule_refresh() ->
    _ = erlang:send_after(?REFRESH_MS, self(), 'refresh_scope'),
    'ok'.

%%%=============================================================================
%%% Internal functions
%%%=============================================================================
-spec split(kz_term:ne_binary()) -> {kz_term:ne_binary(), kz_term:ne_binary()} | 'undefined'.
split(Token) ->
    case binary:split(Token, <<":">>) of
        [<<_, _/binary>>=Kind, <<_, _/binary>>=Key] -> {Kind, Key};
        _ -> 'undefined'
    end.

-spec ask(module(), atom(), list()) -> any().
ask(Module, Function, Args) ->
    try apply(Module, Function, Args)
    catch
        _E:_R ->
            lager:warning("~s:~s failed: ~p: ~p", [Module, Function, _E, _R]),
            'failed'
    end.
