//// The account's channels, asked of the switches once for many callers.
////
//// A node taking a shard over meets every caller of it at once, and each
//// caller's actor wants the account's channels to find its legs
//// (`callcenter/call/recovery`). Asked by each, that is every `ecallmgr`
//// listing every channel of the account once per caller, all in the same
//// second. So the node's actors ask here instead: one question per account
//// is in flight at a time, everybody who asks while it is gets its answer,
//// and an answer is handed out again for `fresh_ms` after it was asked for.
//// A snapshot that old still finds every leg that was ringing when the
//// node that died went: legs ring for tens of seconds.

import callcenter/ask
import callcenter/metrics
import callcenter/system
import gleam/dict.{type Dict}
import gleam/erlang/process.{
  type Monitor, type Name, type Pid, type Subject, type Timer,
}
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/supervision.{type ChildSpecification}
import gleam/result
import kazoo/events
import kazoo/util

/// How long an answer is handed out again after it was asked for.
pub const fresh_ms = 2000

/// How long an actor waits here for an answer: the question gives the
/// switches two seconds, and it may be queued behind one already asked.
const wait_ms = 6000

/// Maximum time an in-flight switch query may remain active before expiring.
pub const default_query_timeout_ms = 5000

pub type Message {
  /// The account's channels: `None` when no switch answered.
  Channels(account_id: String, done: Subject(Option(events.Channels)))
  /// Recovery needs a sample begun after caller/leg subscriptions.
  Refresh(account_id: String, done: Subject(Option(events.Channels)))
  /// Private internal worker/timer notification, delivered only over this
  /// actor incarnation's private PID-addressed `reply_inbox`.
  Private(Internal)
}

/// Opaque internal messages received only on this actor incarnation's private
/// reply subject, preventing an old killed actor's workers from supplying
/// answers to a restarted actor under the same registered name.
pub opaque type Internal {
  Flush(account_id: String)
  /// A question asked at `asked_ms` under `query_ref` came back.
  Answered(
    account_id: String,
    query_ref: Reference,
    asked_ms: Int,
    worker: Pid,
    answer: Option(events.Channels),
  )
  /// An in-flight query exceeded `query_timeout_ms`.
  QueryTimeout(account_id: String, query_ref: Reference)
  /// A spawned query worker exited before replying.
  WorkerDown(worker: Pid)
}

type InFlight {
  InFlight(
    query_ref: Reference,
    worker: Pid,
    asked_ms: Int,
    monitor: Monitor,
    timer: Timer,
  )
}

type State {
  State(
    reply_inbox: Subject(Internal),
    query: fn(String) -> Option(events.Channels),
    now_ms: fn() -> Int,
    query_timeout_ms: Int,
    /// Account to everybody waiting for the question in flight.
    waiting: Dict(String, List(Subject(Option(events.Channels)))),
    /// Refresh requests queued for the next query, never the current one.
    pending: Dict(String, List(Subject(Option(events.Channels)))),
    /// Account to its sole active in-flight query incarnation.
    in_flight: Dict(String, InFlight),
    /// Worker pid -> account_id for O(1) crash cleanup.
    worker_account: Dict(Pid, String),
    /// Account to the last answer and when it was asked for.
    last: Dict(String, #(Int, Option(events.Channels))),
  )
}

fn name() -> Name(Message) {
  util.name("callcenter_call_snapshots")
}

/// The node's snapshots, asking the switches.
pub fn supervised() -> ChildSpecification(Subject(Message)) {
  supervision.worker(fn() { start(Some(name()), query, monotonic_ms) })
}

fn query(account_id: String) -> Option(events.Channels) {
  events.query_account_channels(app: system.category, account_id: account_id)
  |> option.from_result
}

/// Start one: named on a node, anonymous with a test's `query` and clock.
pub fn start(
  name: Option(Name(Message)),
  query: fn(String) -> Option(events.Channels),
  now_ms: fn() -> Int,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  start_with_timeout(name, query, now_ms, default_query_timeout_ms)
}

/// Start one with an explicit in-flight query timeout (useful in tests).
pub fn start_with_timeout(
  name: Option(Name(Message)),
  query: fn(String) -> Option(events.Channels),
  now_ms: fn() -> Int,
  query_timeout_ms: Int,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  let timeout = int.max(1, query_timeout_ms)
  let builder =
    actor.new_with_initialiser(1000, fn(self) {
      let public_inbox = case name {
        Some(n) -> process.named_subject(n)
        None -> self
      }
      let reply_inbox = process.new_subject()
      actor.initialised(State(
        reply_inbox: reply_inbox,
        query: query,
        now_ms: now_ms,
        query_timeout_ms: timeout,
        waiting: dict.new(),
        pending: dict.new(),
        in_flight: dict.new(),
        worker_account: dict.new(),
        last: dict.new(),
      ))
      |> actor.selecting(
        process.new_selector()
        |> process.select(public_inbox)
        |> process.select_map(reply_inbox, Private)
        |> process.select_monitors(fn(down) {
          case down {
            process.ProcessDown(_monitor, pid, _reason) ->
              Private(WorkerDown(pid))
            process.PortDown(_, _, _) -> Private(WorkerDown(process.self()))
          }
        }),
      )
      |> actor.returning(public_inbox)
      |> Ok
    })
    |> actor.on_message(handle)
  case name {
    Some(n) -> actor.named(builder, n)
    None -> builder
  }
  |> actor.start
}

fn start_query(
  state: State,
  account_id: String,
  listeners: List(Subject(Option(events.Channels))),
  now: Int,
) -> actor.Next(State, Message) {
  metrics.inc(metrics.snapshot_misses)
  let reply_inbox = state.reply_inbox
  let query = state.query
  let query_ref = reference.new()
  let worker =
    process.spawn_unlinked(fn() {
      process.send(
        reply_inbox,
        Answered(account_id, query_ref, now, process.self(), query(account_id)),
      )
    })
  let monitor = process.monitor(worker)
  let timer =
    process.send_after(
      reply_inbox,
      state.query_timeout_ms,
      QueryTimeout(account_id, query_ref),
    )
  actor.continue(
    State(
      ..state,
      waiting: dict.insert(state.waiting, account_id, listeners),
      in_flight: dict.insert(
        state.in_flight,
        account_id,
        InFlight(
          query_ref: query_ref,
          worker: worker,
          asked_ms: now,
          monitor: monitor,
          timer: timer,
        ),
      ),
      worker_account: dict.insert(state.worker_account, worker, account_id),
    ),
  )
}

// One batch per account. Waiters arriving during a query need the *next*
// sample, even if the current query has not returned to this process yet.
fn schedule(state: State, account_id: String) -> Nil {
  let _ = process.send_after(state.reply_inbox, 25, Flush(account_id))
  Nil
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Refresh(account_id, done) -> {
      let next = dict.get(state.pending, account_id) |> result.unwrap([])
      case next {
        [] -> schedule(state, account_id)
        _ -> Nil
      }
      actor.continue(
        State(
          ..state,
          pending: dict.insert(state.pending, account_id, [done, ..next]),
        ),
      )
    }
    Private(Flush(account_id)) -> {
      case
        dict.get(state.pending, account_id),
        dict.has_key(state.in_flight, account_id)
      {
        Error(_), _ -> actor.continue(state)
        Ok(_), True -> {
          schedule(state, account_id)
          actor.continue(state)
        }
        Ok(listeners), False ->
          start_query(
            State(..state, pending: dict.delete(state.pending, account_id)),
            account_id,
            listeners,
            state.now_ms(),
          )
      }
    }
    Channels(account_id, done) -> {
      let now = state.now_ms()
      case
        dict.get(state.last, account_id),
        dict.get(state.waiting, account_id)
      {
        Ok(#(asked, answer)), _ if now - asked < fresh_ms -> {
          metrics.inc(metrics.snapshot_hits)
          process.send(done, answer)
          actor.continue(state)
        }
        _, Ok(waiting) -> {
          metrics.inc(metrics.snapshot_hits)
          actor.continue(
            State(
              ..state,
              waiting: dict.insert(state.waiting, account_id, [done, ..waiting]),
            ),
          )
        }
        _, Error(Nil) -> {
          start_query(state, account_id, [done], now)
        }
      }
    }

    Private(Answered(account_id, query_ref, asked, worker, answer)) ->
      // Require exact match on active worker, unique query_ref, account, and
      // asked_ms before waking waiters or caching.
      case dict.get(state.in_flight, account_id) {
        Ok(InFlight(
          query_ref: active_ref,
          worker: active_worker,
          asked_ms: active_asked,
          monitor: monitor,
          timer: timer,
        ))
          if active_ref == query_ref
          && active_worker == worker
          && active_asked == asked
        -> {
          let _ = process.cancel_timer(timer)
          process.demonitor_process(monitor)
          case answer {
            Some(events.Channels(_, False)) | None ->
              metrics.inc(metrics.snapshot_incomplete)
            Some(events.Channels(_, True)) -> Nil
          }
          dict.get(state.waiting, account_id)
          |> result.unwrap([])
          |> list.each(fn(done) { process.send(done, answer) })
          actor.continue(
            State(
              ..state,
              waiting: dict.delete(state.waiting, account_id),
              in_flight: dict.delete(state.in_flight, account_id),
              worker_account: dict.delete(state.worker_account, worker),
              last: dict.insert(state.last, account_id, #(asked, answer)),
            ),
          )
        }
        _stale -> actor.continue(state)
      }

    Private(QueryTimeout(account_id, query_ref)) ->
      case dict.get(state.in_flight, account_id) {
        Ok(InFlight(query_ref: active_ref, worker: worker, monitor: monitor, ..))
          if active_ref == query_ref
        -> {
          process.demonitor_process(monitor)
          process.kill(worker)
          metrics.inc(metrics.snapshot_incomplete)
          dict.get(state.waiting, account_id)
          |> result.unwrap([])
          |> list.each(fn(done) { process.send(done, None) })
          actor.continue(
            State(
              ..state,
              waiting: dict.delete(state.waiting, account_id),
              in_flight: dict.delete(state.in_flight, account_id),
              worker_account: dict.delete(state.worker_account, worker),
            ),
          )
        }
        _stale -> actor.continue(state)
      }

    Private(WorkerDown(worker)) ->
      case dict.get(state.worker_account, worker) {
        Error(Nil) -> actor.continue(state)
        Ok(account_id) ->
          case dict.get(state.in_flight, account_id) {
            Ok(InFlight(
              worker: active_worker,
              asked_ms: asked,
              monitor: monitor,
              timer: timer,
              ..,
            ))
              if active_worker == worker
            -> {
              let _ = process.cancel_timer(timer)
              process.demonitor_process(monitor)
              metrics.inc(metrics.snapshot_incomplete)
              dict.get(state.waiting, account_id)
              |> result.unwrap([])
              |> list.each(fn(done) { process.send(done, None) })
              actor.continue(
                State(
                  ..state,
                  waiting: dict.delete(state.waiting, account_id),
                  in_flight: dict.delete(state.in_flight, account_id),
                  worker_account: dict.delete(state.worker_account, worker),
                  last: dict.insert(state.last, account_id, #(asked, None)),
                ),
              )
            }
            _stale ->
              actor.continue(
                State(
                  ..state,
                  worker_account: dict.delete(state.worker_account, worker),
                ),
              )
          }
      }
  }
}

/// Read after subscribing to events. A cached or already-running query could
/// predate a missed answer or hangup. Keep normal status reads cached.
pub fn refresh(account_id: String) -> Option(events.Channels) {
  ask.call(process.named_subject(name()), wait_ms, Refresh(account_id, _))
  |> result.unwrap(None)
}

/// The account's channels, through the node's snapshots: `None` when no
/// switch answered, or there are no snapshots to ask.
pub fn channels(account_id: String) -> Option(events.Channels) {
  channels_of(process.named_subject(name()), account_id)
}

/// The account's channels through the node's snapshots when the snapshot actor
/// is running, falling back to `fallback(account_id)` when no snapshot actor
/// is started on this node.
pub fn channels_or(
  account_id: String,
  fallback: fn(String) -> Option(events.Channels),
) -> Option(events.Channels) {
  case process.named(name()) {
    Ok(_pid) -> channels_of(process.named_subject(name()), account_id)
    Error(Nil) -> fallback(account_id)
  }
}

/// The account's channels, through these snapshots.
pub fn channels_of(
  snapshots: Subject(Message),
  account_id: String,
) -> Option(events.Channels) {
  ask.call(snapshots, wait_ms, Channels(account_id, _))
  |> result.unwrap(None)
}

@external(erlang, "callcenter_ffi", "monotonic_ms")
fn monotonic_ms() -> Int
