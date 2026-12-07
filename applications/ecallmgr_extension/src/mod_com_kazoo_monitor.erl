%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2012-2026, 2600Hz
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(mod_com_kazoo_monitor).

-behaviour(gen_server).

-export([start_link/0]).

-export([monitor/0]).
-export([broker_returned/0]).

-ifdef(TEST).
-export([note_heartbeat/4
        ,broker_returned/1
        ,resynced/4
        ,resync_due/3
        ,sync_ended/4
        ,due/4
        ]).
-endif.

-export([init/1
        ,handle_call/3
        ,handle_cast/2
        ,handle_info/2
        ,terminate/2
        ,code_change/3
        ]).

-include("ecallmgr_extension.hrl").

-type state() :: map().

%% How many times a media server is synced once it is known to have been out
%% of touch: at its next heartbeat, at the one after, and once more a while
%% later. FreeSWITCH keeps its heartbeat and its call events on separate
%% broker connections, so the first heartbeat back does not say its events
%% are flowing again, and a channel that ended between the first sync and
%% the events' return would be missed by one sync alone.
-define(RESYNC_PASSES, 3).

%% What a marked server is marked with: the syncs left to make, and when
%% the next may be made, `now' or no sooner than a monotonic millisecond.
-define(MARKED, {?RESYNC_PASSES, 'now'}).

%% How long after the sync before it the last sync is made, at the soonest.
%% The first two are a heartbeat apart, which covers an event connection
%% that returns within seconds of the heartbeat's. One that takes longer
%% loses the CHANNEL_DESTROY of every call that ends meanwhile, and nothing
%% but another sync finds those: this one is for them.
-define(LAST_RESYNC_AFTER_MS, 30 * ?MILLISECONDS_IN_SECOND).

%% A media server whose heartbeats stopped for more than this fraction of
%% the time it takes to expire was out of touch, and is synced. FreeSWITCH
%% advertises every five seconds and expires after forty-five, so this is
%% three heartbeats missed. A server that advertises more slowly than that
%% is judged by its own pace as well (`due/4').
-define(MISSED_HEARTBEATS_DIVISOR, 3).

%% Two heartbeats closer together than this are one, told twice: the gap
%% between them says nothing of how often the server advertises.
-define(REPEATED_HEARTBEAT_MS, ?MILLISECONDS_IN_SECOND).

%%%=============================================================================
%%% API
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec start_link() -> kz_types:startlink_ret().
start_link() ->
    gen_server:start_link({'local', ?MODULE}, ?MODULE, [], []).


%%%=============================================================================
%%% gen_server callbacks
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc Initializes the server
%%
%% @end
%%------------------------------------------------------------------------------
-spec init(list()) -> {'ok', state()}.
init([]) ->
    kz_log:put_callid(?MODULE),
    lager:info("starting new fs amqp monitor"),
    _ = kz_nodes:notify_new(),
    _ = kz_nodes:notify_expire(),
    _ = kz_nodes:notify_heartbeat(),
    {'ok', #{zone => kz_nodes:local_zone()
            ,nodes => #{}
            ,heard => #{}
            ,resync => #{}
            ,resyncing => #{}
            }}.

-spec handle_call(any(), kz_term:pid_ref(), state()) -> kz_types:handle_call_ret_state(state()).
handle_call(_Request, _From, State) ->
    {'reply', {'error', 'not_implemented'}, State}.

-spec handle_cast(any(), state()) -> kz_types:handle_cast_ret_state(state()).
handle_cast({'kz_nodes', {'new', #kz_node{zone = Zone} = Node}}, #{zone := Zone} = State) ->
    {'noreply', handle_heartbeat(Node, State)};
handle_cast({'kz_nodes',{'heartbeat', #kz_node{zone = Zone} = Node}}, #{zone := Zone} = State) ->
    {'noreply', handle_heartbeat(Node, State)};
handle_cast({'kz_nodes',{'expire', #kz_node{zone = Zone} = Node}}, #{zone := Zone} = State) ->
    {'noreply', handle_expired(Node, State)};
handle_cast({'kz_nodes', _Node}, State) ->
    {'noreply', State};
handle_cast('broker_returned', State) ->
    {'noreply', broker_returned(State)};
handle_cast({'resynced', Nodename, Result}, State) ->
    {'noreply', resynced(Nodename, Result, erlang:monotonic_time('millisecond'), State)};
handle_cast(monitor_kz_nodes, State) ->
    _ = kz_nodes:notify_new(),
    _ = kz_nodes:notify_expire(),
    _ = kz_nodes:notify_heartbeat(),
    {'noreply', State};
handle_cast(_Cast, State) ->
    lager:debug("unhandled cast: ~p", [_Cast]),
    {'noreply', State}.

-spec handle_info(any(), state()) -> kz_types:handle_info_ret_state(state()).
handle_info({'DOWN', Ref, 'process', Pid, Reason}, State) ->
    {'noreply', sync_ended(Pid, Ref, Reason, State)};
handle_info(_Info, State) ->
    lager:debug("unhandled message: ~p", [_Info]),
    {'noreply', State}.

%%------------------------------------------------------------------------------
%% @doc This function is called by a gen_server when it is about to
%% terminate. It should be the opposite of Module:init/1 and do any
%% necessary cleaning up. When it returns, the gen_server terminates
%% with Reason. The return value is ignored.
%%
%% @end
%%------------------------------------------------------------------------------
-spec terminate(any(), state()) -> 'ok'.
terminate(_Reason, _State) ->
    lager:debug("fs amqp monitor termination: ~p", [ _Reason]).

%%------------------------------------------------------------------------------
%% @doc Convert process state when code is changed
%%
%% @end
%%------------------------------------------------------------------------------
-spec code_change(any(), state(), any()) -> {'ok', state()}.
code_change(_OldVsn, State, _Extra) ->
    {'ok', with_sync_keys(State)}.

-spec node_name(kz_types:kz_node()) -> atom().
node_name(#kz_node{node = Node}) -> Node.

-spec core_uuid(kz_types:kz_node()) -> atom().
core_uuid(#kz_node{runtime=Runtime}) ->
    kz_term:to_atom(kz_json:get_value(<<"Core-UUID">>, Runtime), 'true').

-spec is_media_server(kz_types:kz_node()) -> boolean().
is_media_server(#kz_node{kapps=Apps}) ->
    props:is_defined(<<"freeswitch">>, Apps).

-spec is_local_zone(kz_types:kz_node()) -> boolean().
is_local_zone(#kz_node{zone=Zone}) ->
    Zone =:= kz_nodes:local_zone().

-spec should_handle_heartbeat(kz_types:kz_node()) -> boolean().
should_handle_heartbeat(Node) ->
    Funs = [fun is_media_server/1
           ,fun is_local_zone/1
           ],
    lists:all(fun(F) -> F(Node) end, Funs).

-spec handle_heartbeat(kz_types:kz_node(), state()) -> state().
handle_heartbeat(Node, State) ->
    handle_heartbeat(should_handle_heartbeat(Node), Node, State).

-spec handle_heartbeat(boolean(), kz_types:kz_node(), state()) -> state().
handle_heartbeat(false, _Node, State) -> State;
handle_heartbeat(true, #kz_node{expires=Expires}=Node, State) ->
    CoreUUID = core_uuid(Node),
    Nodename = node_name(Node),
    Now = erlang:monotonic_time('millisecond'),
    Heard = note_heartbeat(Nodename, Expires, Now, State),
    maybe_resync(Nodename, Now, handle_heartbeat(Node, CoreUUID, Nodename, Heard)).

-spec handle_heartbeat(kz_types:kz_node(), atom(), atom(), state()) -> state().
handle_heartbeat(Node, CoreUUID, Nodename, #{nodes := Nodes} = State) ->
    Context = #{core_uuid => CoreUUID
               ,nodes => Nodes
               ,node => Node
               ,nodename => Nodename
               },
    Routines = [fun instance_id/1
               ,fun is_node_up/1
               ,fun is_node/1
               ,fun node_supervisor/1
               ,fun node_server/1
               ,fun update_nodes/1
               ,fun maybe_update_code/1
               ,fun maybe_node_up/1
               ,fun maybe_node_sync/1
               ,fun maybe_node_run/1
               ],
    try
        #{nodes := NewNodes} = kz_maps:exec(Routines, Context),
        State#{nodes => NewNodes}
    catch
        _Exception:_Error:_Stack ->
            State
    end.

instance_id(#{nodename := Nodename} = Context) ->
    Context#{node_uuid => ecallmgr_fs_nodes:instance_uuid(Nodename)}.

is_node_up(#{nodename := Nodename} = Context) ->
    Context#{node_up => ecallmgr_fs_nodes:is_node_up(Nodename)}.

is_node(#{nodename := Nodename} = Context) ->
    Context#{is_node => ecallmgr_fs_nodes:is_node(Nodename)}.

node_supervisor(#{nodename := NodeName} = Context) ->
    Context#{node_supervisor => ecallmgr_fs_sup:find_node(NodeName)}.

node_server(#{node_supervisor := Supervisor} = Context) ->
    Context#{node_server => ecallmgr_fs_node_sup:node_srv(Supervisor)}.

update_nodes(#{core_uuid := CoreUUID
              ,nodename := Nodename
              ,nodes := CurrentNodes
              } = Context) ->
    Nodes = maybe_remove_older_uuid(CoreUUID, Nodename, CurrentNodes),
    Context#{nodes => Nodes#{CoreUUID => #{name => Nodename}
                            ,Nodename => #{uuid => CoreUUID}
                            }}.

maybe_remove_older_uuid(CoreUUID, Nodename, Nodes) ->
    case maps:get(Nodename, Nodes, 'undefined') of
        'undefined' -> Nodes;
        #{uuid := CoreUUID} -> Nodes;
        #{uuid := OtherUUID} -> maps:without([OtherUUID], Nodes)
    end.

maybe_update_code(#{nodes := Nodes} = Context) ->
    Props = [{K, Name} || {K, #{name := Name}} <- maps:to_list(Nodes)],
    _ = maybe_update_code(Nodes, lists:any(fun is_code_not_handled/1, Props)),
    Context.

maybe_update_code(Nodes, 'true') -> update_code(Nodes);
maybe_update_code(_Nodes, 'false') -> 'ok'.

maybe_node_up(#{is_node := 'true'
               ,node_up := 'true'
               } = Context) ->
    Context;
maybe_node_up(#{is_node := 'true'
               ,node_up := 'false'
               ,nodename := Nodename
               } = Context) ->
    lager:info("notifying node ~s is up", [Nodename]),
    ecallmgr_fs_nodes:nodeup(Nodename, 'heartbeat'),
    Context;
maybe_node_up(#{is_node := 'false'
               ,nodename := Nodename
               } = Context) ->
    lager:info("adding new node ~s", [Nodename]),
    'ok' = ecallmgr_fs_nodes:add(Nodename, erlang:get_cookie(), [{'connect_strategy', 'heartbeat'}]),
    Context.

maybe_node_sync(#{node_server := 'undefined'} = Context) -> Context;
maybe_node_sync(#{is_node := 'true'
                 ,core_uuid := CoreUUID
                 ,node_server := Server
                 } = Context) ->
    case node_instance_uuid(Server) of
        CoreUUID -> Context;
        OtherUUID -> node_restarted(Context#{node_core_uuid => OtherUUID})
    end;
maybe_node_sync(Context) -> Context.

%% The switch came back with a new Core-UUID faster than kz_nodes expires
%% its advertise (a service restart or a reboot inside the 30 s window), so
%% ecallmgr never saw it leave. Everything keyed by the old UUID is stale:
%% the fetch bindings, the command queue, channel and conference state, the
%% node commands. Take the node down exactly as an expired advertise would
%% (the node supervisor tree goes away) and let the next heartbeat bring it
%% up through the normal path: maybe_node_up -> ecallmgr_fs_nodes:nodeup ->
%% a fresh tree initialized against the new instance.
node_restarted(#{core_uuid := CoreUUID
                ,node_core_uuid := NodeCoreUUID
                ,nodename := Nodename
                } = Context) ->
    lager:notice("node ~s restarted (core uuid ~s -> ~s), re-initializing it", [Nodename, NodeCoreUUID, CoreUUID]),
    _ = ecallmgr_fs_nodes:nodedown(Nodename),
    Context.

node_instance_uuid(Nodename) ->
    kz_term:to_atom(ecallmgr_fs_node:instance_uuid(Nodename), 'true').

maybe_node_run(#{node_server := 'undefined'} = Context) -> Context;
maybe_node_run(#{is_node := 'true'
                ,nodename := Nodename
                ,node := #kz_node{modules=Modules}
                ,node_server := Server
                } = Context) ->
    Loaded = kz_json:get_list_value(<<"loaded">>, Modules),
    case not lists:member(<<"mod_sofia">>, Loaded)
        andalso should_run_cmds()
    of
        'false' ->
            Context;
        'true' ->
            lager:info("starting node commands for ~s", [Nodename]),
            run_node(Server, Nodename),
            Context
    end.

run_node(Server, Nodename) ->
    handle_run_node_result(ecallmgr_fs_node:node_restart(Server), Nodename).

handle_run_node_result({'error', 'invalid_node'}, Nodename) ->
    lager:error("how did this happened? node ~s disapeared from fs nodes", [Nodename]);
handle_run_node_result('ok', _Nodename) -> 'ok'.

should_run_cmds() ->
    kz_nodes:whapp_oldest_node(?APP) =:= node().

-spec handle_expired(kz_types:kz_node(), state()) -> state().
handle_expired(Node, State) ->
    CoreUUID = core_uuid(Node),
    Nodename = node_name(Node),
    handle_expired(is_media_server(Node), CoreUUID, Nodename, State).

-spec handle_expired(boolean(), atom(), atom(), state()) -> state().
handle_expired('false', _CoreUUID, _Nodename, State) -> State;
handle_expired('true', CoreUUID, Nodename, #{nodes := Nodes} = State) ->
    lager:critical("received node down notice for ~s / ~s", [CoreUUID, Nodename]),
    NewNodes = maps:without([CoreUUID, Nodename], Nodes),
    _ = update_code(NewNodes),
    _ = ecallmgr_fs_nodes:nodedown(Nodename),
    %% a server that comes back is started afresh, and that syncs it
    #{heard := Heard, resync := Resync, resyncing := Resyncing} = with_sync_keys(State),
    State#{nodes => NewNodes
          ,heard => maps:remove(Nodename, Heard)
          ,resync => maps:remove(Nodename, Resync)
          ,resyncing => forget_sync(Nodename, Resyncing)
          }.

is_code_not_handled({CoreUUID, NodeName}) ->
    freeswitch:mod(NodeName) =/= 'mod_com_kazoo'
        orelse mod_com_kazoo:core_uuid(NodeName) =/= CoreUUID.

update_code(Nodes) ->
    lager:info("mod_com_kazoo code out of sync, updating."),
    Props = [{K, Name} || {K, #{name := Name}} <- maps:to_list(Nodes)],
    FSCode = freeswitch_code(Props),
    MODCode = mod_com_kazoo_code(Props),
    meta:replace_function('mod', 1, FSCode, 'freeswitch'),
    meta:replace_function('core_uuid', 1, MODCode, 'mod_com_kazoo').

freeswitch_code(Props) ->
    {'function',1,'mod',1,
     [{'clause',1, [{'atom',1, V}], [], [{'atom',1,'mod_com_kazoo'}]} || {_K, V} <- Props]
     ++ [{'clause',1, [{'var',1,'_'}], [], [{'atom',1,'mod_kazoo'}]}]
    }.

mod_com_kazoo_code(Props) ->
    {'function',1,'core_uuid',1,
     [{'clause',1,[{'atom',1,V}], [], [{'atom',1,K}]} || {K,V} <- Props]
     ++ [{'clause',1, [{'var',1,'X'}], [[{'call',1,{'atom',1,'is_atom'},[{'var',1,'X'}]}]], [{'var',1,'X'}]}]
     ++ [{'clause',1, [{'var',1,'_'}], [], [{'atom',1,'error_not_found'}]}]
    }.

-spec monitor() -> ok.
monitor() ->
    gen_server:cast(?MODULE, monitor_kz_nodes).

%%%=============================================================================
%%% Syncing a media server that was out of touch
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc This node's broker channel was lost and has been replaced.
%%
%% Whatever the media servers published meanwhile was not heard, and nothing
%% publishes it again: a CHANNEL_DESTROY missed is a channel the cache lists
%% for ever. The call centre found this out the hard way. A caller who hung
%% up while the broker restarted was still listed afterwards, so the queue
%% took them for waiting and rang its agents for nobody, ahead of the
%% callers who were there.
%%
%% So every media server heard from is marked, and synced when it is next
%% heard from: its heartbeat says both ends are on the broker again, which
%% this node's own channel coming back does not.
%%
%% Every listener of this node says so when its own channel is replaced,
%% five of them for one broker restart. The ones after the first find every
%% server marked already and change nothing.
%% @end
%%------------------------------------------------------------------------------
-spec broker_returned() -> 'ok'.
broker_returned() ->
    gen_server:cast(?MODULE, 'broker_returned').

-spec broker_returned(state()) -> state().
broker_returned(State0) ->
    #{heard := Heard, resync := Resync}=State = with_sync_keys(State0),
    case [Nodename
          || Nodename <- maps:keys(Heard),
             maps:get(Nodename, Resync, 'undefined') =/= ?MARKED
         ]
    of
        [] -> State;
        Nodenames ->
            lager:info("the broker channel was replaced: syncing ~p when next heard from", [Nodenames]),
            State#{resync => lists:foldl(fun mark/2, Resync, Nodenames)}
    end.

-spec mark(atom(), map()) -> map().
mark(Nodename, Resync) -> Resync#{Nodename => ?MARKED}.

%%------------------------------------------------------------------------------
%% @doc Record a media server's heartbeat, and mark the server for a sync
%% when the heartbeats before this one were missed.
%%
%% A media server that loses the broker and finds it again inside the time
%% it takes to expire is never taken down, so nothing else would notice it
%% had been away. `Expires' is the node's, as `kz_nodes' keeps it.
%%
%% Kept for each server: when it was last heard from, and the gap before
%% that, which is how often it advertises as far as anybody here can tell.
%% @end
%%------------------------------------------------------------------------------
-spec note_heartbeat(atom(), non_neg_integer() | 'undefined', integer(), state()) -> state().
note_heartbeat(Nodename, Expires, Now, State0) ->
    #{heard := Heard, resync := Resync}=State = with_sync_keys(State0),
    {Last, Usual} = maps:get(Nodename, Heard, {'undefined', 'undefined'}),
    Missed = due(Last, Usual, Expires, Now),
    _ = Missed
        andalso lager:info("~s was not heard from for ~b ms: syncing it", [Nodename, Now - Last]),
    State#{heard => Heard#{Nodename => {Now, usual(Last, Usual, Now, Missed)}}
          ,resync => case Missed of
                         'true' -> mark(Nodename, Resync);
                         'false' -> Resync
                     end
          }.

%% Whether a heartbeat at `Now' comes after a silence that was an outage.
%%
%% It was when the silence was longer than a third of the server's expiry,
%% and longer than twice the gap between its heartbeats before. Without the
%% second, a server that advertises more slowly than a third of its expiry
%% was out of touch at every heartbeat it sent, and was synced three times
%% after each, for as long as it ran. Until two heartbeats have been heard
%% the gap is not known and the expiry decides alone, which costs such a
%% server one needless sync at its second heartbeat.
-spec due(integer() | 'undefined', integer() | 'undefined', non_neg_integer() | 'undefined', integer()) ->
          boolean().
due('undefined', _Usual, _Expires, _Now) -> 'false';
due(_Last, _Usual, Expires, _Now) when not is_integer(Expires); Expires =< 0 -> 'false';
due(Last, Usual, Expires, Now) when is_integer(Usual) ->
    Now - Last > erlang:max(Expires div ?MISSED_HEARTBEATS_DIVISOR, 2 * Usual);
due(Last, _Usual, Expires, Now) ->
    Now - Last > Expires div ?MISSED_HEARTBEATS_DIVISOR.

%% The gap between a server's heartbeats, as of the one at `Now'.
%%
%% A silence that was judged an outage is not the server's pace. Taken for
%% it, the next silence had to be twice as long to be seen: a server silent
%% for 40 s, heard once and silent for 40 s again was not marked the second
%% time. Such a silence counts for no more than twice the pace before it.
%% It still counts for something, because a server that really has slowed
%% down looks the same at first, and has to stop being marked: its pace is
%% reached in a few heartbeats, each doubling. A server whose silences come
%% one straight after another, with a single heartbeat between, is told
%% from a slow one for as many of them as that takes and no longer.
-spec usual(integer() | 'undefined', integer() | 'undefined', integer(), boolean()) ->
          integer() | 'undefined'.
usual('undefined', Usual, _Now, _Missed) -> Usual;
usual(Last, Usual, Now, _Missed) when Now - Last < ?REPEATED_HEARTBEAT_MS -> Usual;
usual(Last, Usual, Now, 'true') when is_integer(Usual) -> erlang:min(Now - Last, 2 * Usual);
usual(Last, _Usual, Now, _Missed) -> Now - Last.

%% Sync a marked media server whose next sync is due, one sync of it at a
%% time. A server that is not up here is left to its own start, which syncs
%% it.
%%
%% The sync runs in a process of its own, which is watched: one that ended
%% without saying how it went would otherwise stand as the server's sync in
%% progress for as long as this server runs, and the server would never be
%% synced again (`sync_ended/4').
-spec maybe_resync(atom(), integer(), state()) -> state().
maybe_resync(Nodename, Now, State0) ->
    #{resync := Resync, resyncing := Resyncing}=State = with_sync_keys(State0),
    case {resync_due(Nodename, Now, State), maps:is_key(Nodename, Resyncing)} of
        {'false', _} -> State;
        {'true', 'true'} -> State;
        {'true', 'false'} ->
            case ecallmgr_fs_nodes:is_node_up(Nodename) of
                'true' ->
                    PidRef = kz_process:spawn_monitor(fun resync/2, [self(), Nodename]),
                    State#{resyncing => Resyncing#{Nodename => PidRef}};
                'false' ->
                    State#{resync => maps:remove(Nodename, Resync)}
            end
    end.

%% Whether a server is marked and its next sync may be made at `Now'.
-spec resync_due(atom(), integer(), state()) -> boolean().
resync_due(Nodename, Now, State) ->
    case maps:get(Nodename, maps:get('resync', State, #{}), 'undefined') of
        {_Left, 'now'} -> 'true';
        {_Left, NotBefore} -> Now >= NotBefore;
        'undefined' -> 'false'
    end.

-spec resync(pid(), atom()) -> 'ok'.
resync(Monitor, Nodename) ->
    kz_log:put_callid(Nodename),
    Result = try ecallmgr_fs_node:resync(Nodename)
             catch _E:R -> {'error', R}
             end,
    gen_server:cast(Monitor, {'resynced', Nodename, Result}).

%% A sync that could not be done -- the server did not list its channels --
%% leaves the server marked, and is tried again at its next heartbeat. One
%% that was done leaves one fewer to make, and the last of them waits
%% (`?LAST_RESYNC_AFTER_MS').
-spec resynced(atom(), 'ok' | {'error', any()}, integer(), state()) -> state().
resynced(Nodename, 'ok', Now, State0) ->
    #{resync := Resync, resyncing := Resyncing}=State = with_sync_keys(State0),
    {Marked, _NotBefore} = maps:get(Nodename, Resync, {1, 'now'}),
    Left = Marked - 1,
    lager:info("asked for a sync of ~s, ~b more to come", [Nodename, erlang:max(Left, 0)]),
    State#{resyncing => forget_sync(Nodename, Resyncing)
          ,resync => case Left of
                         1 -> Resync#{Nodename => {1, Now + ?LAST_RESYNC_AFTER_MS}};
                         _ when Left > 1 -> Resync#{Nodename => {Left, 'now'}};
                         _ -> maps:remove(Nodename, Resync)
                     end
          };
resynced(Nodename, {'error', _Reason}, _Now, State0) ->
    #{resyncing := Resyncing}=State = with_sync_keys(State0),
    lager:warning("~s could not be synced, trying again at its next heartbeat: ~p", [Nodename, _Reason]),
    State#{resyncing => forget_sync(Nodename, Resyncing)}.

%% A sync's process ended. One that said how it went is no longer watched
%% (`forget_sync/2'), so this is one that did not: killed, or its word lost.
%% The server stays marked and is synced at its next heartbeat.
-spec sync_ended(pid(), reference(), any(), state()) -> state().
sync_ended(Pid, Ref, Reason, State0) ->
    #{resyncing := Resyncing}=State = with_sync_keys(State0),
    case [Nodename || {Nodename, PidRef} <- maps:to_list(Resyncing), PidRef =:= {Pid, Ref}] of
        [] -> State;
        [Nodename | _] ->
            lager:warning("the sync of ~s ended without saying how it went (~p), trying again at its next heartbeat"
                         ,[Nodename, Reason]
                         ),
            State#{resyncing => maps:remove(Nodename, Resyncing)}
    end.

%% Stop watching a server's sync and take it out of the syncs in progress.
-spec forget_sync(atom(), map()) -> map().
forget_sync(Nodename, Resyncing) ->
    _ = case maps:get(Nodename, Resyncing, 'undefined') of
            {_Pid, Ref} when is_reference(Ref) -> erlang:demonitor(Ref, ['flush']);
            _ -> 'true'
        end,
    maps:remove(Nodename, Resyncing).

%% The state with the keys the syncing keeps in it. A server started on code
%% from before they existed, and running this code since a hot load, has
%% none of them, and would end on its next heartbeat without this.
-spec with_sync_keys(state()) -> state().
with_sync_keys(State) ->
    maps:merge(#{'heard' => #{}, 'resync' => #{}, 'resyncing' => #{}}, State).
