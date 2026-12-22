//// Which shards this node dispatches.
////
//// Five rules, and one process per node that keeps them:
////
//// 1. The members are the nodes the broker can see running the application
////    with the cluster's shard count (`callcenter/members`).
//// 2. Every node computes the same assignment from the same members
////    (`shards.assign`): rendezvous hashing with bounded loads, so two
////    nodes hold 32 and 32 of 64, and a member leaving moves its own shards
////    and little else.
//// 3. A node takes the shards assigned to it when nobody consumes them, and
////    asks every other member for the ones somebody does (`members.want`).
//// 4. A node gives a shard up only when the member it is assigned to, as
////    this node sees the members, has asked for it. The shard agrees once
////    its callers' actors are steady, three seconds at most; one that does
////    not answer in time is asked again, and released anyway after
////    `patience_ms`.
//// 5. A shard nobody has consumed for `orphan_ms` is taken by whoever sees
////    it, assigned or not: a caller waiting in a shard nobody dispatches is
////    worse than a shard on the wrong node.
////
//// Holding a shard is still holding the exclusive consumer on its member
//// queue (`callcenter/shard`): two nodes that disagree about the members
//// may both try to take a shard, and the broker refuses the second. The
//// rules decide who tries; the broker decides who has it.
////
//// Everything happens on a tick of `tick_ms`, jittered, so that a free
//// shard is taken within a tick and a want is answered within one. All
//// broker reads run in one linked worker per node with an overall deadline
//// and a fresh per-pass reference; internal replies and timers address a
//// private PID-bound subject so a restarted registered placement never
//// receives stale replies, timeouts, or ticks from a prior incarnation. The
//// membership listener stays under a dedicated long-lived owner actor linked
//// to the placement rather than the short-lived worker.

import callcenter/ask
import callcenter/members
import callcenter/metrics
import callcenter/ownership
import callcenter/records
import callcenter/shard
import callcenter/shards
import callcenter/system
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Name, type Pid, type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/supervision
import gleam/result
import gleam/set.{type Set}
import gleam/string
import kazoo/listener
import kazoo/util

/// What the placement is told.
pub type Message {
  /// Trigger a look (external callers may send this without multiplying the
  /// internal recurring tick timer).
  Tick
  /// Internal recurring tick, correlated with this incarnation's `tick_ref`
  /// and addressed only to the private PID-bound inbox.
  ScheduledTick(tick_ref: Reference)
  RetryPass(pass_ref: Reference)
  /// Look now, between ticks: what `sup callcenter_maintenance rebalance`
  /// asks. It sets no tick.
  Look
  /// A member asked for shards it is assigned.
  Wanted(from: String, shards: List(Int))
  /// A shard asked whether it would give itself up answered: `True` when it
  /// did. Correlated with the handover attempt and tree pid so a delayed reply
  /// cannot remove or release a replacement tree.
  GaveUp(shard: Int, attempt: Reference, tree: Pid, to: String, agreed: Bool)
  /// Synchronous ownership handoff from a take worker: placement accepts and
  /// monitors `tree` (replying `True`) only if `attempt` is still active and
  /// `shard` is unheld; otherwise replies `False` so the worker releases only
  /// its own `tree`.
  ClaimTaken(shard: Int, attempt: Reference, tree: Pid, done: Subject(Bool))
  /// An asynchronous shard take failed before creating a tree.
  TakeFailed(shard: Int, attempt: Reference, reason: String)
  /// An asynchronous shard take exceeded its deadline.
  TakeTimeout(shard: Int, attempt: Reference)
  /// An asynchronous want publication to `peer` finished.
  WantsSent(peer: String, attempt: Reference)
  /// An asynchronous want publication to `peer` timed out.
  WantTimeout(peer: String, attempt: Reference)
  /// One shard observation buffered while a pass is still running so a later
  /// hung shard hitting `PassTimeout` does not discard earlier healthy probes.
  PassProgress(
    pass_ref: Reference,
    members: List(String),
    observation: Observation,
  )
  /// The probe worker finished a pass, correlated by a fresh per-pass reference.
  PassDone(pass_ref: Reference, outcome: PassOutcome)
  /// The overall deadline for `pass_ref` expired.
  PassTimeout(pass_ref: Reference)
  /// A monitored shard tree ended.
  Ended(tree: Pid, reason: String)
  /// A linked process (parent supervisor, member owner, or worker task) exited.
  TrappedExit(pid: Pid, reason: process.ExitReason)
  /// What this node sees, for `sup` and the tests.
  Report(done: Subject(Seen))
}

/// One shard queue probe observation produced by the placement worker.
pub type Observation {
  Observation(shard: Int, waiting: Int, consumers: Int)
}

/// The result of one worker pass.
pub type PassOutcome {
  /// Broker unreachable or membership join failed/timed out; preserve prior view.
  PassUnavailable
  MembershipFailed(reason: String)
  /// This node's shard count disagrees with the cluster; leave membership.
  PassDisagreed
  /// The same worker sends every successful observation before PassDone.
  /// Erlang preserves that order, so only the summary travels here.
  PassObservations(members: List(String), complete: Bool)
}

/// What a node sees: the members, the shards assigned to it, the shards
/// whose trees it runs, those of them it is handing over, whether a probe pass
/// is active, shards currently being started, pending/active want batches, and
/// unowned orphan timers.
pub type Seen {
  Seen(
    members: List(String),
    assigned: List(Int),
    held: List(Int),
    handing: List(Int),
    probing: Bool,
    taking: List(Int),
    wanting: Int,
    unowned: Dict(Int, Int),
  )
}

/// Everything the placement reaches outside itself, given rather than
/// found, so that a cluster of them can be driven in a test with no broker.
pub type Hooks {
  Hooks(
    /// This node's name, as the members are named.
    node: String,
    /// Whether this node may take shards: `Ok(True)` when its shard count
    /// is the cluster's, `Ok(False)` when the broker refused it, `Error`
    /// when there is no broker to ask.
    agreed: fn() -> Result(Bool, Nil),
    /// Make this node a member, handing the wants it hears to the subject,
    /// and answer the function that makes it one no longer.
    join: fn(Subject(Message)) -> Result(fn() -> Nil, String),
    /// The members, as the broker sees them now, the members at the last
    /// look being among those asked about (`members.worth_asking`).
    members: fn(List(String)) -> Result(List(String), String),
    /// Declare a shard's member queue and answer how many callers wait on it
    /// and how many consumers it has.
    probe: fn(Int) -> Result(#(Int, Int), String),
    /// Start a shard's tree, and answer its supervisor.
    take: fn(Int) -> Result(Pid, String),
    /// A shard's tree already running on this node: what a placement that
    /// was restarted finds where it left off.
    adopt: fn(Int) -> Result(Pid, Nil),
    /// Hand a specific shard tree over: `False` when it refused or timed out.
    give_up: fn(Int, Pid) -> Bool,
    /// Stop a specific shard tree whatever it is doing, without touching any
    /// replacement tree for that shard.
    release: fn(Int, Pid) -> Nil,
    /// Ask a member for shards.
    want: fn(String, List(Int)) -> Nil,
    now_ms: fn() -> Int,
    tick_ms: Int,
    jitter_ms: Int,
    /// Overall wall-clock deadline for one worker pass (and outbound task
    /// timeouts) before it is aborted.
    pass_timeout_ms: Int,
  )
}

/// Every few seconds: the time a free shard waits to be taken, and a
/// `queue.declare` for every shard not held here, and passive probes for
/// candidate members, per tick.
const tick_ms = 5000

const jitter_ms = 2000

/// Overall wall-clock deadline for one worker pass on a live node.
pub const default_pass_timeout_ms = 15_000

/// Consecutive probe errors before treating a broker failure as systemic and
/// stopping the remainder of the current pass early.
const max_consecutive_probe_errors = 3

/// Maximum concurrent want publication workers across peers (at most 1 per peer).
const max_concurrent_wants = 8

/// How long a shard may go with no consumer before whoever sees it takes it,
/// assigned or not. Longer than a tick and its jitter, so that the member
/// it is assigned to, taking it after a handover or a broker restart, is
/// never raced for it.
pub const orphan_ms = 30_000

/// How long a handover waits for a shard that does not answer being given
/// up. A shard agrees to every give-up (`shard.give_up_tree`) once its
/// callers' actors are steady, so one that does not answer is one too busy to:
/// past this it is released all the same, and the node taking it finds its
/// callers where they stand on the switch (*Takeover*).
pub const patience_ms = 120_000

type ActivePass {
  ActivePass(
    ref: Reference,
    pid: Pid,
    timer: process.Timer,
    started_us: Int,
    deadline_ms: Int,
    partial_wanted: List(Int),
  )
}

type TakeAttempt {
  TakeAttempt(
    ref: Reference,
    pid: Pid,
    timer: process.Timer,
    waiting: Int,
    orphan: Bool,
  )
}

type Handover {
  Handover(ref: Reference, tree: Pid, to: String, pid: Pid)
}

type WantAttempt {
  WantAttempt(ref: Reference, pid: Pid, timer: process.Timer)
}

type MemberOwnerMsg {
  EnsureJoined(done: Subject(Result(Nil, String)))
  EnsureLeft(done: Subject(Nil))
}

type MemberOwnerState {
  MemberOwnerState(
    placement: Subject(Message),
    join: fn(Subject(Message)) -> Result(fn() -> Nil, String),
    leave: Option(fn() -> Nil),
  )
}

type State {
  State(
    count: Int,
    /// Parent process (supervisor) that started this actor.
    parent: Pid,
    /// Public subject (registered when `registered: True`).
    self: Subject(Message),
    /// Private PID-bound subject for internal replies and timers so a restarted
    /// registered actor never receives stale timers or worker messages.
    inbox: Subject(Message),
    /// Correlation token for this incarnation's recurring tick chain.
    tick_ref: Reference,
    /// One retry budget shared by failed membership probes and handovers.
    pass_retry: Option(#(Reference, List(Int))),
    hooks: Hooks,
    /// Long-lived linked owner of this node's membership listener.
    member_owner: Subject(MemberOwnerMsg),
    member_owner_pid: Pid,
    /// Currently running linked broker probe worker, at most one per node.
    worker: Option(ActivePass),
    /// Rotating cursor within priority groups so a slow or failing prefix
    /// cannot starve healthy shards across passes.
    probe_cursor: Int,
    /// Whether one or more `Tick` / `Look` requests arrived while a worker was
    /// running (coalesced into a single follow-up pass).
    pending_look: Bool,
    /// Shards whose local state changed while the active pass was in flight.
    /// Kept until the next pass starts even if the shard returns to its
    /// original state before the worker replies.
    mutated: Set(Int),
    /// The members at the last look, sorted.
    members: List(String),
    /// Who each shard is assigned to, as of the last look.
    assigned: Dict(Int, String),
    /// The tree of each shard this node runs.
    trees: Dict(Int, Pid),
    /// Tree PIDs explicitly let go by this placement so local tree adoption
    /// does not re-adopt a tree currently shutting down.
    releasing: Set(Pid),
    /// Shards currently being started asynchronously.
    taking: Dict(Int, TakeAttempt),
    /// When each shard not assigned here was first seen with no consumer.
    unconsumed: Dict(Int, Int),
    /// When each shard a member asked for was first refused/timed out.
    refused: Dict(Int, Int),
    /// The shards currently being asked whether they will be given up.
    handing: Dict(Int, Handover),
    /// Coalesced latest wanted shards per peer waiting to be published.
    pending_wants: Dict(String, List(Int)),
    /// Active want publication workers, at most one per peer.
    wanting: Dict(String, WantAttempt),
  )
}

// --- Starting --------------------------------------------------------------

/// The node's placement. Nothing where there is no broker to ask: `gleam
/// run` and the test suite have the application but not the release.
pub fn supervised(
  count: Int,
  start_offer: shard.StartOffer,
) -> List(supervision.ChildSpecification(Nil)) {
  case system.broker_available() {
    False -> []
    True -> [
      supervision.worker(fn() {
        start(count, hooks(count, start_offer), registered: True)
      })
      |> supervision.map_data(fn(_started) { Nil }),
    ]
  }
}

/// The node's own hooks.
pub fn hooks(count: Int, start_offer: shard.StartOffer) -> Hooks {
  let shard_hooks = shard.hooks(count, start_offer)
  let node = system.node_name()
  Hooks(
    node: node,
    agreed: fn() {
      case shards.agreement(count) {
        shards.Agreed -> Ok(True)
        shards.Disagreed(_reason) -> Ok(False)
        shards.Unknown -> Error(Nil)
      }
    },
    join: fn(to) {
      members.listener(node, fn(from, asked) {
        process.send(to, Wanted(from, asked))
      })
      |> listener.start
      |> result.map(fn(server) { fn() { listener.stop(server) } })
    },
    members: fn(known) { members.now(node, known) },
    probe: fn(shard_id) { shards.declare(shards.member_queue(shard_id)) },
    take: fn(shard_id) { shard.take_using(shard_id, shard_hooks) },
    adopt: shard.tree,
    give_up: shard.give_up_tree,
    release: shard.release_tree_if,
    want: fn(to, asked) { members.want(to: to, from: node, shards: asked) },
    now_ms: monotonic_ms,
    tick_ms: tick_ms,
    jitter_ms: jitter_ms,
    pass_timeout_ms: default_pass_timeout_ms,
  )
}

/// A placement for `count` shards. Registered, it is the node's; several
/// unregistered ones side by side in one VM are how a cluster is tested.
pub fn start(
  count: Int,
  hooks: Hooks,
  registered registered: Bool,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  let parent = process.self()
  let builder =
    actor.new_with_initialiser(5000, fn(self) {
      // Trap exits so linked workers (probe, take, handover, want) terminate
      // automatically if this placement dies, while a worker crash is handled
      // as a message instead of taking down placement.
      process.trap_exits(True)
      case start_member_owner(self, hooks.join) {
        Error(err) ->
          Error("could not start membership owner: " <> string.inspect(err))
        Ok(#(member_owner_pid, member_owner)) -> {
          let inbox = process.new_subject()
          let tick_ref = reference.new()
          process.send(inbox, ScheduledTick(tick_ref))
          // A placement its supervisor restarted finds the trees it was
          // watching still running, and watches them again.
          let trees =
            shards.all(count)
            |> list.filter_map(fn(shard_id) {
              hooks.adopt(shard_id)
              |> result.try(fn(tree) {
                case process.is_alive(tree) {
                  True -> {
                    let _monitor = process.monitor(tree)
                    Ok(#(shard_id, tree))
                  }
                  False -> Error(Nil)
                }
              })
            })
            |> dict.from_list
          actor.initialised(State(
            count: count,
            parent: parent,
            self: self,
            inbox: inbox,
            tick_ref: tick_ref,
            pass_retry: None,
            hooks: hooks,
            member_owner: member_owner,
            member_owner_pid: member_owner_pid,
            worker: None,
            probe_cursor: 0,
            pending_look: False,
            mutated: set.new(),
            members: [],
            assigned: dict.new(),
            trees: trees,
            releasing: set.new(),
            taking: dict.new(),
            unconsumed: dict.new(),
            refused: dict.new(),
            handing: dict.new(),
            pending_wants: dict.new(),
            wanting: dict.new(),
          ))
          |> actor.selecting(
            process.new_selector()
            |> process.select(self)
            |> process.select(inbox)
            |> process.select_monitors(fn(down) {
              case down {
                process.ProcessDown(_monitor, pid, reason) ->
                  Ended(pid, string.inspect(reason))
                // Nothing here monitors a port.
                process.PortDown(_monitor, _port, reason) ->
                  Ended(process.self(), string.inspect(reason))
              }
            })
            |> process.select_trapped_exits(fn(exit) {
              TrappedExit(exit.pid, exit.reason)
            }),
          )
          |> actor.returning(self)
          |> Ok
        }
      }
    })
    |> actor.on_message(handle)
  case registered {
    True -> actor.named(builder, name())
    False -> builder
  }
  |> actor.start
}

fn start_member_owner(
  placement: Subject(Message),
  join: fn(Subject(Message)) -> Result(fn() -> Nil, String),
) -> Result(#(Pid, Subject(MemberOwnerMsg)), actor.StartError) {
  actor.new(MemberOwnerState(placement: placement, join: join, leave: None))
  |> actor.on_message(handle_member_owner)
  |> actor.start
  |> result.map(fn(started) { #(started.pid, started.data) })
}

fn handle_member_owner(
  state: MemberOwnerState,
  message: MemberOwnerMsg,
) -> actor.Next(MemberOwnerState, MemberOwnerMsg) {
  case message {
    EnsureJoined(done) ->
      case state.leave {
        Some(_leave) -> {
          process.send(done, Ok(Nil))
          actor.continue(state)
        }
        None ->
          case state.join(state.placement) {
            Ok(leave) -> {
              process.send(done, Ok(Nil))
              actor.continue(MemberOwnerState(..state, leave: Some(leave)))
            }
            Error(reason) -> {
              system.log_error(
                "could not join the call center's members: " <> reason,
              )
              process.send(done, Error(reason))
              actor.continue(state)
            }
          }
      }
    EnsureLeft(done) ->
      case state.leave {
        None -> {
          process.send(done, Nil)
          actor.continue(state)
        }
        Some(leave) -> {
          leave()
          process.send(done, Nil)
          actor.continue(MemberOwnerState(..state, leave: None))
        }
      }
  }
}

fn name() -> Name(Message) {
  util.name("callcenter_placement")
}

/// Look at every shard now rather than at the next tick.
pub fn look_now() -> Nil {
  case process.named(name()) {
    Ok(_pid) -> process.send(process.named_subject(name()), Look)
    Error(Nil) -> Nil
  }
}

/// What this node's placement sees, or nothing when it is not running or
/// did not answer within five seconds.
pub fn seen() -> Option(Seen) {
  case process.named(name()) {
    Error(Nil) -> None
    Ok(_pid) ->
      ask.call(process.named_subject(name()), 5000, Report)
      |> option.from_result
  }
}

// --- The loop --------------------------------------------------------------

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    ScheduledTick(tick_ref) ->
      case tick_ref == state.tick_ref {
        False -> actor.continue(state)
        True -> {
          let _ =
            process.send_after(
              state.inbox,
              state.hooks.tick_ms + int.random(state.hooks.jitter_ms + 1),
              ScheduledTick(state.tick_ref),
            )
          actor.continue(trigger_pass(state))
        }
      }

    RetryPass(pass_ref) ->
      case state.pass_retry, state.worker {
        Some(#(current, _)), None if current == pass_ref ->
          actor.continue(start_pass(state))
        _, _ -> actor.continue(state)
      }

    // External Tick behaves like Look and never multiplies the recurring timer.
    Tick -> actor.continue(trigger_pass(state))

    Look -> actor.continue(trigger_pass(state))

    PassProgress(pass_ref, members, obs) ->
      actor.continue(pass_progress(state, pass_ref, members, obs))

    PassDone(pass_ref, outcome) ->
      actor.continue(pass_done(state, pass_ref, outcome))

    PassTimeout(pass_ref) -> actor.continue(pass_timeout(state, pass_ref))

    Wanted(from, asked) -> actor.continue(wanted(state, from, asked))

    GaveUp(shard_id, attempt, tree, to, agreed) ->
      actor.continue(gave_up(state, shard_id, attempt, tree, to, agreed))

    ClaimTaken(shard_id, attempt, tree, done) ->
      actor.continue(claim_taken(state, shard_id, attempt, tree, done))

    TakeFailed(shard_id, attempt, reason) ->
      actor.continue(take_failed(state, shard_id, attempt, reason))

    TakeTimeout(shard_id, attempt) ->
      actor.continue(take_timeout(state, shard_id, attempt))

    WantsSent(peer, attempt) -> actor.continue(wants_sent(state, peer, attempt))

    WantTimeout(peer, attempt) ->
      actor.continue(want_timeout(state, peer, attempt))

    Ended(tree, reason) -> actor.continue(tree_ended(state, tree, reason))

    TrappedExit(pid, reason) -> trapped_exit(state, pid, reason)

    Report(done) -> {
      process.send(
        done,
        Seen(
          members: state.members,
          assigned: assigned_to(state, state.hooks.node),
          held: dict.keys(state.trees) |> list.sort(int.compare),
          handing: dict.keys(state.handing) |> list.sort(int.compare),
          probing: option.is_some(state.worker),
          taking: dict.keys(state.taking) |> list.sort(int.compare),
          wanting: dict.size(state.wanting) + dict.size(state.pending_wants),
          unowned: state.unconsumed,
        ),
      )
      actor.continue(state)
    }
  }
}

// --- Worker passes ---------------------------------------------------------

fn trigger_pass(state: State) -> State {
  // A normal tick or explicit look supersedes a delayed retry.
  let state = State(..state, pass_retry: None)
  case state.worker {
    Some(_active) -> State(..state, pending_look: True)
    None -> start_pass(state)
  }
}

fn maybe_run_pending(state: State) -> State {
  case state.pending_look {
    True -> start_pass(state)
    False -> state
  }
}

fn start_pass(state: State) -> State {
  metrics.inc(metrics.placement_ticks)
  let state = reconcile_local_trees(state)
  let pass_ref = reference.new()
  let timeout_ms = int.max(1, state.hooks.pass_timeout_ms)
  let deadline_ms = monotonic_ms() + timeout_ms
  let inbox = state.inbox
  let count = state.count
  let hooks = state.hooks
  let member_owner = state.member_owner
  let known_members = state.members
  let held_at_start = state.trees |> dict.keys |> set.from_list
  let cursor = state.probe_cursor
  let started_us = metrics.monotonic_us()
  // Linked so if this placement actor exits or restarts, the worker stops too.
  let pid =
    process.spawn(fn() {
      run_pass(
        inbox,
        pass_ref,
        count,
        hooks,
        member_owner,
        known_members,
        held_at_start,
        cursor,
        deadline_ms,
      )
    })
  let timer = process.send_after(inbox, timeout_ms, PassTimeout(pass_ref))
  State(
    ..state,
    worker: Some(
      ActivePass(
        ref: pass_ref,
        pid: pid,
        timer: timer,
        started_us: started_us,
        deadline_ms: deadline_ms,
        partial_wanted: [],
      ),
    ),
    probe_cursor: cursor + 1,
    pending_look: False,
    mutated: set.new(),
  )
}

/// Runs all broker reads for one pass in a dedicated linked worker process
/// (reusing its single AMQP channel sequentially across member and shard probes).
fn run_pass(
  inbox: Subject(Message),
  pass_ref: Reference,
  count: Int,
  hooks: Hooks,
  member_owner: Subject(MemberOwnerMsg),
  known_members: List(String),
  held_at_start: Set(Int),
  cursor: Int,
  deadline_ms: Int,
) -> Nil {
  let outcome = case hooks.agreed() {
    Error(Nil) -> PassUnavailable
    Ok(False) -> {
      let remaining = deadline_ms - monotonic_ms()
      case remaining > 0 {
        True -> {
          let _ = ask.call(member_owner, remaining, EnsureLeft)
          Nil
        }
        False -> Nil
      }
      PassDisagreed
    }
    Ok(True) -> {
      let remaining = deadline_ms - monotonic_ms()
      case remaining <= 0 {
        True -> PassUnavailable
        False ->
          case ask.call(member_owner, remaining, EnsureJoined) {
            Ok(Ok(Nil)) ->
              case deadline_ms - monotonic_ms() <= 0 {
                True -> PassUnavailable
                False ->
                  case hooks.members(known_members) {
                    Error(reason) -> {
                      metrics.inc(metrics.placement_membership_errors)
                      MembershipFailed(reason)
                    }
                    Ok(members) -> {
                      let members = list.sort(members, string.compare)
                      let assigned = shards.assign(count, members)
                      let unheld =
                        shards.all(count)
                        |> list.filter(fn(shard_id) {
                          !set.contains(held_at_start, shard_id)
                        })
                      let #(mine, others) =
                        list.partition(unheld, fn(shard_id) {
                          dict.get(assigned, shard_id) == Ok(hooks.node)
                        })
                      // Rotate within each priority group so a slow or failing
                      // prefix cannot starve healthy shards on subsequent passes.
                      let ordered =
                        list.append(
                          rotate(mine, cursor),
                          rotate(others, cursor),
                        )
                      let complete =
                        probe_all(
                          inbox,
                          pass_ref,
                          members,
                          hooks,
                          ordered,
                          deadline_ms,
                          0,
                          False,
                        )
                      PassObservations(members: members, complete: complete)
                    }
                  }
              }
            Ok(Error(_reason)) -> PassUnavailable
            Error(_timeout_or_exit) -> PassUnavailable
          }
      }
    }
  }
  case monotonic_ms() < deadline_ms {
    True -> process.send(inbox, PassDone(pass_ref, outcome))
    False -> Nil
  }
}

fn rotate(items: List(a), offset: Int) -> List(a) {
  let len = list.length(items)
  case len <= 1 {
    True -> items
    False -> {
      let shift = offset % len
      let #(head, tail) = list.split(items, shift)
      list.append(tail, head)
    }
  }
}

fn is_systemic_probe_error(reason: String) -> Bool {
  reason == "unavailable" || reason == "no_channel"
}

fn probe_all(
  inbox: Subject(Message),
  pass_ref: Reference,
  members: List(String),
  hooks: Hooks,
  remaining: List(Int),
  deadline_ms: Int,
  consecutive_errors: Int,
  had_error: Bool,
) -> Bool {
  case remaining {
    [] -> !had_error
    [shard_id, ..rest] ->
      case monotonic_ms() >= deadline_ms {
        True -> False
        False ->
          case
            metrics.time(metrics.hist_placement_probe_us, fn() {
              hooks.probe(shard_id)
            })
          {
            Error(reason) -> {
              metrics.inc(metrics.placement_probe_err)
              let next_consecutive = consecutive_errors + 1
              case
                is_systemic_probe_error(reason)
                || next_consecutive >= max_consecutive_probe_errors
              {
                // Systemic broker failure: stop probing the rest of this pass.
                True -> False
                // Queue-specific error: keep this shard unknown and continue so
                // healthy shards still get observations and orphan checks.
                False ->
                  probe_all(
                    inbox,
                    pass_ref,
                    members,
                    hooks,
                    rest,
                    deadline_ms,
                    next_consecutive,
                    True,
                  )
              }
            }
            Ok(#(waiting, consumers)) -> {
              metrics.inc(metrics.placement_probe_ok)
              let obs =
                Observation(
                  shard: shard_id,
                  waiting: waiting,
                  consumers: consumers,
                )
              case monotonic_ms() < deadline_ms {
                True ->
                  process.send(inbox, PassProgress(pass_ref, members, obs))
                False -> Nil
              }
              probe_all(
                inbox,
                pass_ref,
                members,
                hooks,
                rest,
                deadline_ms,
                0,
                had_error,
              )
            }
          }
      }
  }
}

fn pass_progress(
  state: State,
  pass_ref: Reference,
  members: List(String),
  obs: Observation,
) -> State {
  case state.worker {
    Some(active) if active.ref == pass_ref ->
      // Only act on fresh partial observations strictly before the pass
      // deadline; expired buffered messages are discarded. Wants are
      // accumulated in `partial_wanted` and dispatched once on `pass_done` so
      // a single-shard progress update never wipes peer wants.
      case monotonic_ms() < active.deadline_ms {
        False -> state
        True -> {
          // Only reconcile this single shard on progress (`start_pass` already
          // reconciled all shards once for this pass) and reuse cached
          // assignment unless membership actually changed (avoids O(S^2) work).
          let state = reconcile_local_shard(state, obs.shard)
          let state = case members == state.members {
            True -> state
            False ->
              State(
                ..state,
                members: members,
                assigned: shards.assign(state.count, members),
              )
          }
          let #(applied, wanted) =
            apply_observation(state, obs, active.partial_wanted)
          let worker = case applied.worker {
            Some(current) if current.ref == pass_ref ->
              Some(ActivePass(..current, partial_wanted: wanted))
            other -> other
          }
          State(..applied, worker: worker)
        }
      }
    _stale -> state
  }
}

fn pass_done(state: State, pass_ref: Reference, outcome: PassOutcome) -> State {
  case state.worker {
    Some(active) if active.ref == pass_ref -> {
      let _ = process.cancel_timer(active.timer)
      metrics.observe(
        metrics.hist_placement_tick_us,
        int.max(0, metrics.monotonic_us() - active.started_us),
      )
      let base = State(..state, worker: None)
      // Recheck absolute monotonic deadline at application time so a result
      // queued in a suspended mailbox past its deadline is never applied.
      case monotonic_ms() < active.deadline_ms {
        False -> {
          system.log_error(
            "placement pass result expired before application after "
            <> int.to_string(state.hooks.pass_timeout_ms)
            <> " ms",
          )
          let rotated = State(..base, pass_retry: None)
          record_gauges(rotated, False)
          maybe_run_pending(rotated)
        }
        True -> {
          let base = case outcome {
            MembershipFailed(reason) -> retry_pass(base, active, Some(reason))
            PassObservations(_, _) if active.partial_wanted != [] ->
              retry_pass(base, active, None)
            _ -> State(..base, pass_retry: None)
          }
          // Only ask a peer to relinquish when another look is due. The
          // last retry can still claim a free shard in pass_progress, but
          // issuing a new Want here could leave it idle for a whole tick.
          let wanted = case base.pass_retry, base.pending_look {
            None, False -> []
            _, _ -> active.partial_wanted
          }
          let #(next, completed) =
            apply_outcome_with_wanted(base, outcome, wanted)
          record_gauges(next, completed)
          maybe_run_pending(next)
        }
      }
    }
    // Expired or late pass reply: ignore.
    _stale -> state
  }
}

// A peer can release right after our Want. Recheck before the next periodic
// tick, without treating a sent request as ownership. Use a fresh channel,
// agreement, membership, assignment and broker probe on every attempt.
// Sharing one budget bounds even alternating probe failures and refusals.
fn retry_pass(
  state: State,
  active: ActivePass,
  reason: Option(String),
) -> State {
  let delays = case state.pass_retry {
    None -> [150, 350, 700]
    Some(#(_, remaining)) -> remaining
  }
  case delays, state.pending_look {
    [ms, ..rest], False -> {
      let delay = ms + int.random(100)
      let _ = process.send_after(state.inbox, delay, RetryPass(active.ref))
      case reason {
        None -> Nil
        Some(reason) ->
          system.log_error(
            "membership probe failed after "
            <> int.to_string(
              { metrics.monotonic_us() - active.started_us } / 1000,
            )
            <> " ms, retry in "
            <> int.to_string(delay)
            <> " ms: "
            <> reason,
          )
      }
      State(..state, pass_retry: Some(#(active.ref, rest)))
    }
    _, _ -> State(..state, pass_retry: None)
  }
}

fn pass_timeout(state: State, pass_ref: Reference) -> State {
  case state.worker {
    Some(active) if active.ref == pass_ref -> {
      process.kill(active.pid)
      metrics.observe(
        metrics.hist_placement_tick_us,
        int.max(0, metrics.monotonic_us() - active.started_us),
      )
      system.log_error(
        "placement pass timed out after "
        <> int.to_string(state.hooks.pass_timeout_ms)
        <> " ms",
      )
      // Expired pass: discard all partial observations (`start_pass` already
      // advanced `probe_cursor` by 1 so the next pass rotates to healthy shards).
      let base = State(..state, worker: None, pass_retry: None)
      record_gauges(base, False)
      maybe_run_pending(base)
    }
    _stale -> state
  }
}

/// Reconcile any live local shard trees registered outside `state.trees`
/// (for example a late take finishing just after a placement restart) so they
/// are monitored and available for cooperative handover before acting on
/// unheld observations.
fn reconcile_local_trees(state: State) -> State {
  let releasing = set.filter(state.releasing, process.is_alive)
  let state = State(..state, releasing: releasing)
  list.fold(shards.all(state.count), state, reconcile_local_shard)
}

fn reconcile_local_shard(state: State, shard_id: Int) -> State {
  case
    dict.has_key(state.trees, shard_id) || dict.has_key(state.taking, shard_id)
  {
    True -> state
    False ->
      case state.hooks.adopt(shard_id) {
        Error(Nil) -> state
        Ok(tree) ->
          case process.is_alive(tree) && !set.contains(state.releasing, tree) {
            False -> state
            True -> {
              let _monitor = process.monitor(tree)
              State(
                ..state,
                trees: dict.insert(state.trees, shard_id, tree),
                unconsumed: dict.delete(state.unconsumed, shard_id),
              )
              |> mark_mutated(shard_id)
            }
          }
      }
  }
}

fn apply_outcome_with_wanted(
  state: State,
  outcome: PassOutcome,
  wanted: List(Int),
) -> #(State, Bool) {
  // Always reconcile existing local trees before applying observations.
  let state = reconcile_local_trees(state)
  case outcome {
    PassUnavailable | MembershipFailed(_) -> #(state, False)
    PassDisagreed -> #(
      State(
        ..state,
        members: [],
        assigned: dict.new(),
        unconsumed: dict.new(),
        pending_wants: dict.new(),
      ),
      False,
    )
    PassObservations(members, complete) -> {
      case members == state.members {
        True -> Nil
        False ->
          system.log(
            "members: "
            <> string.join(members, ", ")
            <> case state.members {
              [] -> ""
              before -> " (were " <> string.join(before, ", ") <> ")"
            },
          )
      }
      let assigned = shards.assign(state.count, members)
      let state = State(..state, members: members, assigned: assigned)
      // Clean up orphan/refusal timers for untouched shards currently held here.
      let state =
        list.fold(dict.keys(state.trees), state, fn(state, shard_id) {
          case set.contains(state.mutated, shard_id) {
            True -> state
            False -> {
              let state = consumed(state, shard_id)
              case dict.get(state.assigned, shard_id) == Ok(state.hooks.node) {
                True ->
                  State(..state, refused: dict.delete(state.refused, shard_id))
                False -> state
              }
            }
          }
        })
      let state = enqueue_wants(state, members, list.reverse(wanted))
      #(state, complete)
    }
  }
}

fn apply_observation(
  state: State,
  obs: Observation,
  wanted: List(Int),
) -> #(State, List(Int)) {
  let shard_id = obs.shard
  // Any shard mutated while this pass was in flight is skipped and re-probed
  // on the next pass, even if it returned to its original local state.
  case set.contains(state.mutated, shard_id) {
    True -> #(state, wanted)
    False ->
      // Recheck live local state for untouched shards.
      case
        dict.has_key(state.trees, shard_id)
        || dict.has_key(state.taking, shard_id)
        || dict.has_key(state.handing, shard_id)
      {
        True -> #(state, wanted)
        False -> {
          let mine = dict.get(state.assigned, shard_id) == Ok(state.hooks.node)
          case obs.consumers > 0 {
            True -> {
              let state = consumed(state, shard_id)
              case mine {
                True -> #(state, [shard_id, ..wanted])
                False -> #(state, wanted)
              }
            }
            False ->
              case mine {
                True -> #(
                  start_take(state, shard_id, obs.waiting, False),
                  wanted,
                )
                False -> #(unowned(state, shard_id, obs.waiting), wanted)
              }
          }
        }
      }
  }
}

/// Coalesce latest wants per peer, drop departed peers, and dispatch bounded
/// want workers (at most one active worker per peer, capped overall).
fn enqueue_wants(
  state: State,
  members: List(String),
  wanted: List(Int),
) -> State {
  let others = members |> list.filter(fn(member) { member != state.hooks.node })
  let other_set = set.from_list(others)
  // Drop obsolete queued wants for peers no longer in the member set.
  let pending =
    dict.filter(state.pending_wants, fn(peer, _shards) {
      set.contains(other_set, peer)
    })
  let pending = case wanted {
    [] -> dict.new()
    wanted ->
      list.fold(others, pending, fn(acc, peer) {
        dict.insert(acc, peer, wanted)
      })
  }
  drain_wants(State(..state, pending_wants: pending))
}

fn drain_wants(state: State) -> State {
  case dict.size(state.wanting) >= max_concurrent_wants {
    True -> state
    False -> {
      let next_peer =
        state.pending_wants
        |> dict.to_list
        |> list.find(fn(entry) { !dict.has_key(state.wanting, entry.0) })
      case next_peer {
        Error(Nil) -> state
        Ok(#(peer, wanted)) -> {
          let attempt = reference.new()
          let inbox = state.inbox
          let want = state.hooks.want
          let timeout_ms = int.max(1, state.hooks.pass_timeout_ms)
          let pid =
            process.spawn(fn() {
              want(peer, wanted)
              process.send(inbox, WantsSent(peer, attempt))
            })
          let timer =
            process.send_after(inbox, timeout_ms, WantTimeout(peer, attempt))
          let state =
            State(
              ..state,
              pending_wants: dict.delete(state.pending_wants, peer),
              wanting: dict.insert(
                state.wanting,
                peer,
                WantAttempt(ref: attempt, pid: pid, timer: timer),
              ),
            )
          drain_wants(state)
        }
      }
    }
  }
}

fn wants_sent(state: State, peer: String, attempt: Reference) -> State {
  case dict.get(state.wanting, peer) {
    Ok(active) if active.ref == attempt -> {
      let _ = process.cancel_timer(active.timer)
      State(..state, wanting: dict.delete(state.wanting, peer))
      |> drain_wants
    }
    _stale -> state
  }
}

fn want_timeout(state: State, peer: String, attempt: Reference) -> State {
  case dict.get(state.wanting, peer) {
    Ok(active) if active.ref == attempt -> {
      process.kill(active.pid)
      system.log_error(
        "want publication to "
        <> peer
        <> " timed out after "
        <> int.to_string(state.hooks.pass_timeout_ms)
        <> " ms",
      )
      State(..state, wanting: dict.delete(state.wanting, peer))
      |> drain_wants
    }
    _stale -> state
  }
}

fn record_gauges(state: State, completed: Bool) -> Nil {
  metrics.set_gauge(metrics.gauge_members_count, list.length(state.members))
  metrics.set_gauge(
    metrics.gauge_shards_assigned,
    list.length(assigned_to(state, state.hooks.node)),
  )
  let consuming =
    dict.keys(state.trees) |> list.count(shard.confirmed_consuming)
  metrics.set_gauge(metrics.gauge_shards_consuming, consuming)
  metrics.set_gauge(metrics.gauge_shards_handing, dict.size(state.handing))
  metrics.set_gauge(metrics.gauge_shards_unowned, dict.size(state.unconsumed))
  case completed {
    True ->
      metrics.set_gauge(
        metrics.gauge_placement_last_pass_ms,
        state.hooks.now_ms(),
      )
    False -> Nil
  }
}

fn consumed(state: State, shard_id: Int) -> State {
  State(..state, unconsumed: dict.delete(state.unconsumed, shard_id))
}

fn mark_mutated(state: State, shard_id: Int) -> State {
  State(..state, mutated: set.insert(state.mutated, shard_id))
}

/// A shard assigned elsewhere that nobody consumes: taken once it has been
/// free for `orphan_ms`.
fn unowned(state: State, shard_id: Int, waiting: Int) -> State {
  let now = state.hooks.now_ms()
  case dict.get(state.unconsumed, shard_id) {
    Ok(since) if now - since >= orphan_ms ->
      start_take(state, shard_id, waiting, True)
    Ok(_since) -> state
    Error(Nil) ->
      State(..state, unconsumed: dict.insert(state.unconsumed, shard_id, now))
  }
}

fn start_take(
  state: State,
  shard_id: Int,
  waiting: Int,
  orphan: Bool,
) -> State {
  case dict.has_key(state.taking, shard_id) {
    True -> state
    False -> {
      let attempt = reference.new()
      let inbox = state.inbox
      let take_fn = state.hooks.take
      let release_fn = state.hooks.release
      let timeout_ms = int.max(1, state.hooks.pass_timeout_ms)
      // Linked so placement death stops in-flight take attempts; tree stays
      // linked to this worker until placement acknowledges its exact PID via
      // `ClaimTaken`, and otherwise only this worker's tree is released.
      let pid =
        process.spawn(fn() {
          case take_fn(shard_id) {
            Error(reason) ->
              process.send(inbox, TakeFailed(shard_id, attempt, reason))
            Ok(tree) ->
              case
                ask.call(inbox, 5000, ClaimTaken(shard_id, attempt, tree, _))
              {
                Ok(True) -> process.unlink(tree)
                _rejected_or_gone -> release_fn(shard_id, tree)
              }
          }
        })
      let timer =
        process.send_after(inbox, timeout_ms, TakeTimeout(shard_id, attempt))
      let state = mark_mutated(state, shard_id)
      State(
        ..state,
        taking: dict.insert(
          state.taking,
          shard_id,
          TakeAttempt(
            ref: attempt,
            pid: pid,
            timer: timer,
            waiting: waiting,
            orphan: orphan,
          ),
        ),
      )
    }
  }
}

fn claim_taken(
  state: State,
  shard_id: Int,
  attempt: Reference,
  tree: Pid,
  done: Subject(Bool),
) -> State {
  case dict.get(state.taking, shard_id) {
    Ok(taking) if taking.ref == attempt -> {
      let _ = process.cancel_timer(taking.timer)
      let state =
        State(..state, taking: dict.delete(state.taking, shard_id))
        |> mark_mutated(shard_id)
      case dict.has_key(state.trees, shard_id) {
        True -> {
          process.send(done, False)
          state
        }
        False -> {
          metrics.inc(metrics.shard_taken)
          case taking.orphan {
            True -> metrics.inc(metrics.shard_retake)
            False -> Nil
          }
          case dict.get(state.unconsumed, shard_id) {
            Ok(since_ms) ->
              metrics.observe(
                metrics.hist_shard_unowned_us,
                int.max(0, state.hooks.now_ms() - since_ms) * 1000,
              )
            Error(Nil) -> Nil
          }
          metrics.transition("shard_taken", shard_id, taking.waiting)
          let _monitor = process.monitor(tree)
          system.log(
            "shard "
            <> int.to_string(shard_id)
            <> " taken on "
            <> state.hooks.node
            <> " with "
            <> int.to_string(taking.waiting)
            <> " caller(s) waiting"
            <> case taking.orphan {
              True ->
                ", as an orphan: it is assigned to "
                <> result.unwrap(dict.get(state.assigned, shard_id), "nobody")
                <> " and nobody consumed it for "
                <> int.to_string(orphan_ms / 1000)
                <> " s"
              False -> ""
            },
          )
          process.send(done, True)
          State(
            ..state,
            trees: dict.insert(state.trees, shard_id, tree),
            unconsumed: dict.delete(state.unconsumed, shard_id),
            refused: dict.delete(state.refused, shard_id),
          )
        }
      }
    }
    _stale -> {
      process.send(done, False)
      state
    }
  }
}

fn take_failed(
  state: State,
  shard_id: Int,
  attempt: Reference,
  reason: String,
) -> State {
  case dict.get(state.taking, shard_id) {
    Ok(taking) if taking.ref == attempt -> {
      let _ = process.cancel_timer(taking.timer)
      system.log_error(
        "shard "
        <> int.to_string(shard_id)
        <> " could not be taken on this node: "
        <> reason,
      )
      State(..state, taking: dict.delete(state.taking, shard_id))
      |> mark_mutated(shard_id)
    }
    _stale -> state
  }
}

fn take_timeout(state: State, shard_id: Int, attempt: Reference) -> State {
  case dict.get(state.taking, shard_id) {
    Ok(taking) if taking.ref == attempt -> {
      process.kill(taking.pid)
      system.log_error(
        "shard "
        <> int.to_string(shard_id)
        <> " take timed out after "
        <> int.to_string(state.hooks.pass_timeout_ms)
        <> " ms",
      )
      State(..state, taking: dict.delete(state.taking, shard_id))
      |> mark_mutated(shard_id)
    }
    _stale -> state
  }
}

/// A member asked for shards. Each one held here and assigned to it is
/// asked to give itself up; anything else -- a shard not held here, or one
/// this node sees assigned to somebody else -- is not this node's to give,
/// and the asker asks again next tick.
///
/// Each shard is asked from a linked process of its own, correlated with
/// the attempt reference and the original tree pid so a delayed reply or
/// forced release cannot remove a replacement tree.
fn wanted(state: State, from: String, asked: List(Int)) -> State {
  list.fold(asked, state, fn(state, shard_id) {
    case
      from != state.hooks.node,
      dict.get(state.trees, shard_id),
      dict.has_key(state.handing, shard_id),
      dict.get(state.assigned, shard_id)
    {
      True, Ok(tree), False, Ok(assigned) if assigned == from -> {
        let attempt = reference.new()
        let inbox = state.inbox
        let give_up = state.hooks.give_up
        let pid =
          process.spawn(fn() {
            let agreed = give_up(shard_id, tree)
            process.send(inbox, GaveUp(shard_id, attempt, tree, from, agreed))
          })
        let state = mark_mutated(state, shard_id)
        State(
          ..state,
          handing: dict.insert(
            state.handing,
            shard_id,
            Handover(ref: attempt, tree: tree, to: from, pid: pid),
          ),
        )
      }
      _, _, _, _ -> state
    }
  })
}

fn gave_up(
  state: State,
  shard_id: Int,
  attempt: Reference,
  tree: Pid,
  to: String,
  agreed: Bool,
) -> State {
  case dict.get(state.handing, shard_id) {
    Ok(handover) if handover.ref == attempt && handover.tree == tree -> {
      let state =
        State(..state, handing: dict.delete(state.handing, shard_id))
        |> mark_mutated(shard_id)
      // Verify the original tree is still the one registered for this shard
      // before removing or releasing it so a replacement tree is never touched.
      case dict.get(state.trees, shard_id) {
        Ok(current) if current == tree ->
          case agreed {
            True -> {
              metrics.inc(metrics.shard_give_up)
              metrics.transition("shard_given_up", shard_id, 0)
              system.log(
                "shard " <> int.to_string(shard_id) <> " handed over to " <> to,
              )
              let_go(state, shard_id, tree)
            }
            False -> {
              let now = state.hooks.now_ms()
              let since =
                dict.get(state.refused, shard_id) |> result.unwrap(now)
              case now - since >= patience_ms {
                False ->
                  State(
                    ..state,
                    refused: dict.insert(state.refused, shard_id, since),
                  )
                True -> {
                  system.log_error(
                    "shard "
                    <> int.to_string(shard_id)
                    <> " handed over to "
                    <> to
                    <> " after it did not answer being given up for "
                    <> int.to_string({ now - since } / 1000)
                    <> " s: "
                    <> to
                    <> " finds its callers where they stand",
                  )
                  let release = state.hooks.release
                  let _ =
                    process.spawn_unlinked(fn() { release(shard_id, tree) })
                  let_go(state, shard_id, tree)
                }
              }
            }
          }
        _gone_or_replaced -> state
      }
    }
    // Stale or uncorrelated give-up reply: ignore.
    _stale -> state
  }
}

fn trapped_exit(
  state: State,
  pid: Pid,
  reason: process.ExitReason,
) -> actor.Next(State, Message) {
  case pid == state.parent {
    True -> {
      release_on_shutdown(state.trees, state.hooks.release)
      stop_shutdown()
      actor.stop()
    }
    False ->
      case pid == state.member_owner_pid {
        True ->
          actor.stop_abnormal(
            "placement membership owner exited: " <> string.inspect(reason),
          )
        False ->
          actor.continue(worker_exited(state, pid, string.inspect(reason)))
      }
  }
}

/// Claimed trees are monitored, not linked. On application shutdown they
/// would otherwise still be dispatching after the record writer stops.
/// Fence each exact tree and close the consumers in parallel while the
/// writer is up. A placement crash still leaves trees for its replacement.
fn release_on_shutdown(
  trees: Dict(Int, Pid),
  release: fn(Int, Pid) -> Nil,
) -> Nil {
  let held = dict.to_list(trees)
  let deadline = monotonic_ms() + 2000
  let done = process.new_subject()
  list.each(held, fn(entry) {
    let #(id, tree) = entry
    ownership.revoke_tree(id, tree)
    let _ =
      process.spawn_unlinked(fn() {
        release(id, tree)
        process.send(done, Nil)
      })
    Nil
  })
  // One shutdown budget for the whole node, even if a tree is wedged.
  list.each(held, fn(_) {
    let _ = process.receive(done, int.max(0, deadline - monotonic_ms()))
    Nil
  })
  // The supervisor can stop the writer once we exit. A dispatcher can
  // have published its final result while its passage close and agent
  // credit are still queued. Drain after the producers stop, sharing
  // the release deadline so a stalled store cannot extend shutdown.
  case records.barrier(int.max(1, deadline - monotonic_ms())) {
    Ok(Nil) | Error("not_running") -> Nil
    Error(reason) ->
      system.log_error(
        "shutdown could not drain call center records: " <> reason,
      )
  }
}

fn worker_exited(state: State, pid: Pid, reason: String) -> State {
  case state.worker {
    Some(active) if active.pid == pid -> {
      let _ = process.cancel_timer(active.timer)
      metrics.observe(
        metrics.hist_placement_tick_us,
        int.max(0, metrics.monotonic_us() - active.started_us),
      )
      case reason == "Normal" {
        True -> Nil
        False -> system.log_error("placement pass worker exited: " <> reason)
      }
      let next = State(..state, worker: None, pass_retry: None)
      record_gauges(next, False)
      maybe_run_pending(next)
    }
    _not_worker ->
      case find_taking_by_pid(state.taking, pid) {
        Ok(#(shard_id, taking)) -> {
          let _ = process.cancel_timer(taking.timer)
          case reason == "Normal" {
            True -> Nil
            False ->
              system.log_error(
                "shard "
                <> int.to_string(shard_id)
                <> " take worker exited: "
                <> reason,
              )
          }
          State(..state, taking: dict.delete(state.taking, shard_id))
          |> mark_mutated(shard_id)
        }
        Error(Nil) ->
          case find_handing_by_pid(state.handing, pid) {
            Ok(shard_id) -> {
              case reason == "Normal" {
                True -> Nil
                False ->
                  system.log_error(
                    "shard "
                    <> int.to_string(shard_id)
                    <> " handover worker exited: "
                    <> reason,
                  )
              }
              State(..state, handing: dict.delete(state.handing, shard_id))
              |> mark_mutated(shard_id)
            }
            Error(Nil) ->
              case find_wanting_by_pid(state.wanting, pid) {
                Ok(#(peer, want)) -> {
                  let _ = process.cancel_timer(want.timer)
                  State(..state, wanting: dict.delete(state.wanting, peer))
                  |> drain_wants
                }
                Error(Nil) -> state
              }
          }
      }
  }
}

fn tree_ended(state: State, tree: Pid, reason: String) -> State {
  let state = State(..state, releasing: set.delete(state.releasing, tree))
  case list.find(dict.to_list(state.trees), fn(held) { held.1 == tree }) {
    // A tree this node let go of, ending late: nothing to do.
    Error(Nil) -> state
    Ok(#(shard_id, _tree)) -> {
      let state = mark_mutated(state, shard_id)
      case dict.get(state.handing, shard_id) {
        Ok(handover) if handover.tree == tree -> {
          // Being handed over, and ending before its `GaveUp` reply arrived:
          // clear the handover now so the shard can be re-taken cleanly if
          // needed, and ignore the late `GaveUp` when it arrives.
          metrics.inc(metrics.shard_give_up)
          metrics.transition("shard_given_up", shard_id, 0)
          system.log(
            "shard "
            <> int.to_string(shard_id)
            <> " handed over to "
            <> handover.to,
          )
          State(..state, handing: dict.delete(state.handing, shard_id))
          |> let_go(shard_id, tree)
        }
        _not_handing -> {
          // Not let go of: the listener lost its channel or was refused the
          // consumer, or the actor crashed more than it may.
          metrics.transition("shard_down", shard_id, 0)
          system.log(
            "shard "
            <> int.to_string(shard_id)
            <> " has gone down on this node: "
            <> reason,
          )
          let_go(state, shard_id, tree)
        }
      }
    }
  }
}

fn find_taking_by_pid(
  taking: Dict(Int, TakeAttempt),
  pid: Pid,
) -> Result(#(Int, TakeAttempt), Nil) {
  taking
  |> dict.to_list
  |> list.find(fn(entry) { entry.1.pid == pid })
}

fn find_handing_by_pid(
  handing: Dict(Int, Handover),
  pid: Pid,
) -> Result(Int, Nil) {
  handing
  |> dict.to_list
  |> list.find_map(fn(entry) {
    case entry.1.pid == pid {
      True -> Ok(entry.0)
      False -> Error(Nil)
    }
  })
}

fn find_wanting_by_pid(
  wanting: Dict(String, WantAttempt),
  pid: Pid,
) -> Result(#(String, WantAttempt), Nil) {
  wanting
  |> dict.to_list
  |> list.find(fn(entry) { entry.1.pid == pid })
}

/// The tree's end is on its way here and is this node's doing: forgotten
/// now, so that it is not taken for a loss, and recorded in `releasing` while
/// alive so local tree reconciliation does not re-adopt it mid-shutdown.
fn let_go(state: State, shard_id: Int, tree: Pid) -> State {
  let releasing = case process.is_alive(tree) {
    True -> set.insert(state.releasing, tree)
    False -> state.releasing
  }
  State(
    ..state,
    trees: dict.delete(state.trees, shard_id),
    refused: dict.delete(state.refused, shard_id),
    releasing: releasing,
  )
}

fn assigned_to(state: State, node: String) -> List(Int) {
  state.assigned
  |> dict.to_list
  |> list.filter_map(fn(assigned) {
    case assigned.1 == node {
      True -> Ok(assigned.0)
      False -> Error(Nil)
    }
  })
  |> list.sort(int.compare)
}

@external(erlang, "callcenter_ffi", "monotonic_ms")
fn monotonic_ms() -> Int

@external(erlang, "callcenter_ffi", "stop_shutdown")
fn stop_shutdown() -> Nil
