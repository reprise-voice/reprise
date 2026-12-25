%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc The websocket of a wallboard screen: a television with a key of its
%%% own and nobody signed in to it.
%%%
%%% Blackhole asks this module about every token that starts `wallboard:'
%%% (`blackhole_scope'), and keeps what `scope/1' answers on the socket. A
%%% screen may subscribe to the call center's events of its own account and
%%% ping, and that is all. Of those events it is sent the ones about a queue
%%% of its board, and, where an event is about an agent and no queue, the ones
%%% about an agent on such a queue. An event is sent whole, the caller's name
%%% and number included.
%%%
%%% What the board shows is read again every half minute, so an administrator
%%% who changes it, or puts somebody on one of its queues, has it on the
%%% television within that. Removing the screen closes its socket, and so does
%%% disabling the account.
%%%
%%% No `-include', no `lager' macro and no `-behaviour': this is compiled in a
%%% gleam package, with none of blackhole on the code path. See
%%% `bh_callcenter'.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%% @end
%%%-----------------------------------------------------------------------------
-module(bh_wallboard_screens).

-export([init/0]).

%% The callbacks of `blackhole_scope'.
-export([scope/1, allow/3, wants/2, refresh/1]).

%% The same, from what the call center says of the key.
-export([to_scope/2]).

-spec init() -> any().
init() ->
    blackhole_bindings:bind(<<"blackhole.scope.wallboard">>, ?MODULE, 'scope').

-spec scope(binary()) -> {'scope', map()} | {'error', atom()}.
scope(Key) ->
    case 'callcenter@screens':scope(Key) of
        {'ok', Found} -> {'scope', to_scope(Key, Found)};
        {'error', Reason} -> {'error', Reason}
    end.

-spec to_scope(binary(), tuple()) -> map().
to_scope(Key, {'scope', AccountId, Queues, Agents}) ->
    #{'module' => ?MODULE
     ,'account_id' => AccountId
     ,'key' => Key
     ,'queues' => sets:from_list(Queues, [{'version', 2}])
     ,'agents' => sets:from_list(Agents, [{'version', 2}])
     }.

-spec allow(map(), binary(), any()) -> boolean().
allow(_Scope, <<"ping">>, _Payload) -> 'true';
allow(Scope, <<"subscribe">>, Payload) -> is_own_events(Scope, Payload);
allow(Scope, <<"unsubscribe">>, Payload) -> is_own_events(Scope, Payload);
allow(_Scope, _Action, _Payload) -> 'false'.

%% The account can be left out, and is then the socket's own. The bindings
%% are read as `bh_events' reads them: the list when there is one, whatever
%% `binding' says beside it.
-spec is_own_events(map(), any()) -> boolean().
is_own_events(#{'account_id' := AccountId}, Payload) ->
    Data = fun(Key) -> kz_json:get_value([<<"data">>, Key], Payload) end,
    Asked = [Binding || Binding <- [Data(<<"binding">>)], Binding =/= 'undefined']
        ++ case Data(<<"bindings">>) of
               'undefined' -> [];
               Bindings when is_list(Bindings) -> Bindings;
               Other -> [Other]
           end,
    lists:member(Data(<<"account_id">>), ['undefined', AccountId])
        andalso Asked =/= []
        andalso lists:all(fun is_callcenter/1, Asked).

-spec is_callcenter(any()) -> boolean().
is_callcenter(<<"callcenter.", _/binary>>) -> 'true';
is_callcenter(_Other) -> 'false'.

-spec wants(map(), any()) -> boolean().
wants(#{'account_id' := AccountId, 'queues' := Queues, 'agents' := Agents}, Event) ->
    Data = fun(Key) -> kz_json:get_value([<<"data">>, Key], Event) end,
    Data(<<"account_id">>) =:= AccountId
        andalso case {Data(<<"queue_id">>), Data(<<"agent_id">>)} of
                    {'undefined', 'undefined'} -> 'false';
                    {'undefined', AgentId} -> sets:is_element(AgentId, Agents);
                    {QueueId, _AgentId} -> sets:is_element(QueueId, Queues)
                end.

%% A disabled account's television gets no events either, and asks the API
%% why. `unreachable' is a datastore that did not answer: the socket goes on
%% with what it had.
-spec refresh(map()) -> {'ok', map()} | 'gone'.
refresh(#{'key' := Key}=Scope) ->
    case scope(Key) of
        {'scope', NewScope} -> {'ok', NewScope};
        {'error', 'unknown'} -> 'gone';
        {'error', 'disabled'} -> 'gone';
        {'error', _Reason} -> {'ok', Scope}
    end.
