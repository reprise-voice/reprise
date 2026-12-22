//// Bounded, fair per-node permit limiter for recovery surveys (record reads
//// and switch channel queries).
////
//// Under mass shard redelivery a node can receive hundreds of recovering calls
//// at once. Bounding concurrent surveys prevents saturating CouchDB or
//// `ecallmgr` while scheduling fairly round-robin across accounts so one busy
//// tenant cannot starve quieter tenants.
////
//// Every granted permit monitors its worker process and releases automatically
//// on crash or exit. Waiters carry the caller's recovery deadline so queue
//// wait time is counted inside the recovery budget, and obsolete work (call
//// stopped, fenced, or superseded) is cancelled before running.

import callcenter/ask
import callcenter/metrics
import callcenter/ordered.{type Index}
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Name, type Pid, type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/supervision.{type ChildSpecification}
import kazoo/kazoo.{type Kazoo}
import kazoo/util

/// Default concurrent survey permits per node.
pub const default_permits = 16

/// Read the configured permit limit (`survey_permits`). `0` disables bounding
/// (unbounded mode, matching pre-Step-5 behavior).
pub fn configured_permits(kz: Kazoo) -> Int {
  let raw = kz.config.get_int("survey_permits", default_permits)
  case raw < 0 {
    True -> default_permits
    False -> raw
  }
}

pub type GrantResult {
  Granted(permit: Reference)
  Cancelled(reason: String)
}

pub type Stats {
  Stats(in_flight: Int, queued: Int, max_permits: Int)
}

pub type Message {
  Acquire(
    ticket: Reference,
    account_id: String,
    holder: Pid,
    owner: Pid,
    deadline_ms: Int,
    enqueued_us: Int,
    reply: Subject(GrantResult),
  )
  Release(permit: Reference)
  Cancel(ticket: Reference)
  HolderDown(monitor: Monitor)
  Snapshot(reply: Subject(Stats))
  Stop(done: Subject(Nil))
}

type Waiter {
  Waiter(
    ticket: Reference,
    account_id: String,
    holder: Pid,
    owner: Pid,
    deadline_ms: Int,
    enqueued_us: Int,
    reply: Subject(GrantResult),
  )
}

type Queue {
  Queue(turn: Int, waiters: Index(Int, Waiter))
}

type Active {
  Active(permit: Reference, monitor: Monitor)
}

type State {
  State(
    max_permits: Int,
    now_ms: fn() -> Int,
    scope: Option(String),
    active: Dict(Reference, Active),
    by_monitor: Dict(Monitor, Reference),
    queues: Dict(String, Queue),
    order: Index(Int, String),
    tickets: Dict(Reference, #(Int, Waiter)),
    serial: Int,
  )
}

pub fn name() -> Name(Message) {
  util.name("callcenter_survey_limiter")
}

/// Supervised per-node survey limiter.
pub fn supervised(kz: Kazoo) -> ChildSpecification(Nil) {
  supervision.worker(fn() {
    start(Some(name()), configured_permits(kz), monotonic_ms)
  })
  |> supervision.map_data(fn(_) { Nil })
}

/// Start a survey limiter: named on a node, anonymous in tests.
/// `max_permits <= 0` runs unbounded (grants immediately).
/// Named limiters recover any still-alive active workers from node-local ETS
/// before accepting new grants so restarts never exceed `max_permits`.
pub fn start(
  actor_name: Option(Name(Message)),
  max_permits: Int,
  now_ms: fn() -> Int,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  let scope = option.map(actor_name, name_to_scope)
  let builder =
    actor.new_with_initialiser(1000, fn(self) {
      let #(active, by_monitor) = case scope {
        None -> #(dict.new(), dict.new())
        Some(s) ->
          list.fold(
            survey_active_start(s),
            #(dict.new(), dict.new()),
            fn(acc, entry) {
              let #(act, by_mon) = acc
              let #(ticket, holder_pid) = entry
              case process.is_alive(holder_pid) {
                False -> {
                  survey_active_remove(s, ticket)
                  acc
                }
                True -> {
                  let mon = process.monitor(holder_pid)
                  #(
                    dict.insert(act, ticket, Active(ticket, mon)),
                    dict.insert(by_mon, mon, ticket),
                  )
                }
              }
            },
          )
      }
      let state =
        State(
          max_permits: max_permits,
          now_ms: now_ms,
          scope: scope,
          active: active,
          by_monitor: by_monitor,
          queues: dict.new(),
          order: ordered.new(),
          tickets: dict.new(),
          serial: 0,
        )
      actor.initialised(state)
      |> actor.selecting(
        process.new_selector()
        |> process.select(self)
        |> process.select_monitors(fn(down) {
          case down {
            process.ProcessDown(monitor, _pid, _reason) -> HolderDown(monitor)
            process.PortDown(monitor, _port, _reason) -> HolderDown(monitor)
          }
        }),
      )
      |> actor.returning(self)
      |> Ok
    })
    |> actor.on_message(handle)
  case actor_name {
    Some(n) -> actor.named(builder, n)
    None -> builder
  }
  |> actor.start
}

/// Stop an anonymous or named limiter cleanly.
pub fn stop(limiter: Subject(Message)) -> Nil {
  let _ = ask.call(limiter, 2000, Stop)
  Nil
}

/// Inspect current in-flight and queued counts.
pub fn stats(limiter: Subject(Message)) -> Result(Stats, ask.Failure) {
  ask.call(limiter, 2000, Snapshot)
}

/// Cancel a queued or active survey ticket on the node's limiter if running.
pub fn cancel_if_started(ticket: Reference) -> Nil {
  case process.named(name()) {
    Ok(_pid) -> process.send(process.named_subject(name()), Cancel(ticket))
    Error(Nil) -> Nil
  }
}

/// Cancel a specific ticket on a given limiter.
pub fn cancel(limiter: Subject(Message), ticket: Reference) -> Nil {
  process.send(limiter, Cancel(ticket))
}

/// Run `work` under the node's survey limiter if it is running.
///
/// If a named limiter has ever been started on this node and is temporarily
/// absent (e.g. during a supervisor restart registration gap), waits up to
/// `deadline_ms` for the replacement limiter instead of running unbounded.
/// Only executes directly when no named limiter was ever started on this node
/// (isolated unit tests).
pub fn run_if_started(
  ticket: Reference,
  account_id: String,
  owner: Pid,
  deadline_ms: Int,
  now_ms: fn() -> Int,
  work: fn() -> a,
) -> Result(a, String) {
  run_if_started_named(
    name(),
    ticket,
    account_id,
    owner,
    deadline_ms,
    now_ms,
    work,
  )
}

/// Same as `run_if_started`, parameterized by limiter name for testing
/// crash/restart and registration-gap behavior.
pub fn run_if_started_named(
  limiter_name: Name(Message),
  ticket: Reference,
  account_id: String,
  owner: Pid,
  deadline_ms: Int,
  now_ms: fn() -> Int,
  work: fn() -> a,
) -> Result(a, String) {
  case process.named(limiter_name) {
    Ok(_pid) ->
      run_with_ticket(
        process.named_subject(limiter_name),
        ticket,
        account_id,
        owner,
        deadline_ms,
        now_ms,
        work,
      )
    Error(Nil) ->
      case survey_active_was_started(name_to_scope(limiter_name)) {
        True ->
          wait_for_restarted_limiter(
            limiter_name,
            ticket,
            account_id,
            owner,
            deadline_ms,
            now_ms,
            work,
          )
        False ->
          case now_ms() >= deadline_ms || !process.is_alive(owner) {
            True -> {
              metrics.inc(metrics.surveys_cancelled)
              Error("survey_obsolete")
            }
            False -> Ok(work())
          }
      }
  }
}

fn wait_for_restarted_limiter(
  limiter_name: Name(Message),
  ticket: Reference,
  account_id: String,
  owner: Pid,
  deadline_ms: Int,
  now_ms: fn() -> Int,
  work: fn() -> a,
) -> Result(a, String) {
  let remaining = deadline_ms - now_ms()
  case remaining <= 0 || !process.is_alive(owner) {
    True -> {
      metrics.inc(metrics.surveys_cancelled)
      Error("survey_limiter_unavailable")
    }
    False ->
      case process.named(limiter_name) {
        Ok(_pid) ->
          run_with_ticket(
            process.named_subject(limiter_name),
            ticket,
            account_id,
            owner,
            deadline_ms,
            now_ms,
            work,
          )
        Error(Nil) -> {
          process.sleep(int.min(remaining, 5))
          wait_for_restarted_limiter(
            limiter_name,
            ticket,
            account_id,
            owner,
            deadline_ms,
            now_ms,
            work,
          )
        }
      }
  }
}

/// Acquire a permit from `limiter`, run `work`, and always release the permit
/// on completion (or automatically via process monitor on crash). Queue wait
/// time is bounded by `deadline_ms - now_ms()`.
pub fn run_on(
  limiter: Subject(Message),
  account_id: String,
  owner: Pid,
  deadline_ms: Int,
  now_ms: fn() -> Int,
  work: fn() -> a,
) -> Result(a, String) {
  run_with_ticket(
    limiter,
    reference.new(),
    account_id,
    owner,
    deadline_ms,
    now_ms,
    work,
  )
}

/// Same as `run_on`, using a caller-supplied `ticket` so the owner can cancel
/// the queued wait asynchronously if the call stops or becomes obsolete.
pub fn run_with_ticket(
  limiter: Subject(Message),
  ticket: Reference,
  account_id: String,
  owner: Pid,
  deadline_ms: Int,
  now_ms: fn() -> Int,
  work: fn() -> a,
) -> Result(a, String) {
  let remaining = deadline_ms - now_ms()
  case remaining <= 0 || !process.is_alive(owner) {
    True -> {
      metrics.inc(metrics.surveys_cancelled)
      Error("survey_deadline_expired")
    }
    False -> {
      let reply = process.new_subject()
      let enqueued_us = metrics.monotonic_us()
      process.send(
        limiter,
        Acquire(
          ticket: ticket,
          account_id: account_id,
          holder: process.self(),
          owner: owner,
          deadline_ms: deadline_ms,
          enqueued_us: enqueued_us,
          reply: reply,
        ),
      )
      case process.receive(reply, remaining) {
        Ok(Granted(permit)) -> {
          // Recheck deadline & owner after waking from queue before touching
          // CouchDB or switches.
          case now_ms() >= deadline_ms || !process.is_alive(owner) {
            True -> {
              process.send(limiter, Release(permit))
              metrics.inc(metrics.surveys_cancelled)
              Error("survey_obsolete")
            }
            False -> {
              let value = work()
              process.send(limiter, Release(permit))
              Ok(value)
            }
          }
        }
        Ok(Cancelled(reason)) -> Error(reason)
        Error(Nil) -> {
          // Timed out in the queue: cancel ticket and release any racing grant.
          process.send(limiter, Cancel(ticket))
          case process.receive(reply, 0) {
            Ok(Granted(permit)) -> process.send(limiter, Release(permit))
            _ -> Nil
          }
          metrics.inc(metrics.surveys_cancelled)
          Error("survey_queue_timeout")
        }
      }
    }
  }
}

// --- Actor loop ------------------------------------------------------------

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Acquire(ticket, account_id, holder, owner, deadline_ms, enqueued_us, reply) -> {
      let now = state.now_ms()
      case
        now >= deadline_ms
        || !process.is_alive(holder)
        || !process.is_alive(owner)
      {
        True -> {
          metrics.inc(metrics.surveys_cancelled)
          process.send(reply, Cancelled("survey_obsolete"))
          actor.continue(state)
        }
        False -> {
          let has_capacity =
            state.max_permits <= 0
            || dict.size(state.active) < state.max_permits
          case has_capacity {
            True -> {
              let next = grant(state, ticket, holder, enqueued_us, reply)
              actor.continue(next)
            }
            False -> {
              let waiter =
                Waiter(
                  ticket: ticket,
                  account_id: account_id,
                  holder: holder,
                  owner: owner,
                  deadline_ms: deadline_ms,
                  enqueued_us: enqueued_us,
                  reply: reply,
                )
              metrics.inc(metrics.surveys_queued_total)
              let next = enqueue(state, waiter)
              update_queued_gauge(next)
              actor.continue(next)
            }
          }
        }
      }
    }

    Release(permit) -> {
      let next = release_permit(state, permit) |> dispatch_next
      update_queued_gauge(next)
      actor.continue(next)
    }

    Cancel(ticket) -> {
      // Cancel queued waiters immediately; for an active worker, RETAIN the
      // permit and monitor until the worker finishes (`Release`) or exits
      // (`HolderDown`) so real concurrency never exceeds `max_permits`.
      let next = case dict.has_key(state.active, ticket) {
        True -> state
        False -> cancel_queued(state, ticket)
      }
      update_queued_gauge(next)
      actor.continue(next)
    }

    HolderDown(monitor) ->
      case dict.get(state.by_monitor, monitor) {
        Error(Nil) -> actor.continue(state)
        Ok(permit) -> {
          let next = release_permit(state, permit) |> dispatch_next
          update_queued_gauge(next)
          actor.continue(next)
        }
      }

    Snapshot(reply) -> {
      process.send(
        reply,
        Stats(
          in_flight: dict.size(state.active),
          queued: dict.size(state.tickets),
          max_permits: state.max_permits,
        ),
      )
      actor.continue(state)
    }

    Stop(done) -> {
      // Cancel all waiting callers cleanly before stopping.
      dict.each(state.tickets, fn(_, entry) {
        process.send(entry.1.reply, Cancelled("limiter_stopped"))
      })
      case state.scope {
        Some(s) -> survey_active_clear(s)
        None -> Nil
      }
      metrics.set_gauge(metrics.gauge_surveys_queued, 0)
      process.send(done, Nil)
      actor.stop()
    }
  }
}

fn grant(
  state: State,
  ticket: Reference,
  holder: Pid,
  enqueued_us: Int,
  reply: Subject(GrantResult),
) -> State {
  let wait_us = int.max(0, metrics.monotonic_us() - enqueued_us)
  metrics.observe(metrics.hist_survey_queue_wait_us, wait_us)
  let monitor = process.monitor(holder)
  case state.scope {
    Some(s) -> survey_active_add(s, ticket, holder)
    None -> Nil
  }
  process.send(reply, Granted(ticket))
  State(
    ..state,
    active: dict.insert(state.active, ticket, Active(ticket, monitor)),
    by_monitor: dict.insert(state.by_monitor, monitor, ticket),
  )
}

fn release_permit(state: State, permit: Reference) -> State {
  case state.scope {
    Some(s) -> survey_active_remove(s, permit)
    None -> Nil
  }
  case dict.get(state.active, permit) {
    Error(Nil) -> state
    Ok(Active(_, monitor)) -> {
      process.demonitor_process(monitor)
      State(
        ..state,
        active: dict.delete(state.active, permit),
        by_monitor: dict.delete(state.by_monitor, monitor),
      )
    }
  }
}

fn enqueue(state: State, waiter: Waiter) -> State {
  let key = waiter.account_id
  let seq = state.serial
  let #(queue, order) = case dict.get(state.queues, key) {
    Ok(q) -> #(q, state.order)
    Error(Nil) -> #(
      Queue(seq, ordered.new()),
      ordered.insert(seq, key, state.order),
    )
  }
  let q = Queue(..queue, waiters: ordered.insert(seq, waiter, queue.waiters))
  State(
    ..state,
    queues: dict.insert(state.queues, key, q),
    order:,
    tickets: dict.insert(state.tickets, waiter.ticket, #(seq, waiter)),
    serial: seq + 1,
  )
}

/// A grant rotates the account. Cancelling a queued ticket preserves its
/// account's turn unless the account has no more waiters.
fn remove_waiter(
  state: State,
  seq: Int,
  waiter: Waiter,
  rotate: Bool,
) -> State {
  let key = waiter.account_id
  let assert Ok(q) = dict.get(state.queues, key)
  let rest = ordered.delete(seq, q.waiters)
  let state = State(..state, tickets: dict.delete(state.tickets, waiter.ticket))
  case ordered.empty(rest), rotate {
    True, _ ->
      State(
        ..state,
        queues: dict.delete(state.queues, key),
        order: ordered.delete(q.turn, state.order),
      )
    False, False ->
      State(
        ..state,
        queues: dict.insert(state.queues, key, Queue(q.turn, rest)),
      )
    False, True ->
      State(
        ..state,
        queues: dict.insert(state.queues, key, Queue(state.serial, rest)),
        order: ordered.insert(
          state.serial,
          key,
          ordered.delete(q.turn, state.order),
        ),
        serial: state.serial + 1,
      )
  }
}

fn cancel_queued(state: State, ticket: Reference) -> State {
  case dict.get(state.tickets, ticket) {
    Error(Nil) -> state
    Ok(#(seq, waiter)) -> {
      metrics.inc(metrics.surveys_cancelled)
      process.send(waiter.reply, Cancelled("cancelled"))
      remove_waiter(state, seq, waiter, False)
    }
  }
}

/// Round-robin dispatch across accounts with queued waiters, skipping any
/// expired or dead waiters without consuming a permit.
fn dispatch_next(state: State) -> State {
  case state.max_permits > 0 && dict.size(state.active) >= state.max_permits {
    True -> state
    False ->
      case pop_fair(state) {
        None -> state
        Some(#(waiter, next)) -> {
          let now = next.now_ms()
          case
            now >= waiter.deadline_ms
            || !process.is_alive(waiter.holder)
            || !process.is_alive(waiter.owner)
          {
            True -> {
              metrics.inc(metrics.surveys_cancelled)
              process.send(waiter.reply, Cancelled("survey_obsolete"))
              dispatch_next(next)
            }
            False ->
              grant(
                next,
                waiter.ticket,
                waiter.holder,
                waiter.enqueued_us,
                waiter.reply,
              )
              |> dispatch_next
          }
        }
      }
  }
}

fn pop_fair(state: State) -> Option(#(Waiter, State)) {
  use #(_, account) <- option.map(ordered.first(state.order))
  let assert Ok(q) = dict.get(state.queues, account)
  let assert Some(#(seq, w)) = ordered.first(q.waiters)
  #(w, remove_waiter(state, seq, w, True))
}

fn update_queued_gauge(state: State) -> Nil {
  metrics.set_gauge(metrics.gauge_surveys_queued, dict.size(state.tickets))
}

@external(erlang, "callcenter_ffi", "monotonic_ms")
fn monotonic_ms() -> Int

@external(erlang, "erlang", "atom_to_binary")
fn name_to_scope(name: Name(Message)) -> String

@external(erlang, "callcenter_ffi", "survey_active_start")
fn survey_active_start(scope: String) -> List(#(Reference, Pid))

@external(erlang, "callcenter_ffi", "survey_active_add")
fn survey_active_add(scope: String, ticket: Reference, holder: Pid) -> Nil

@external(erlang, "callcenter_ffi", "survey_active_remove")
fn survey_active_remove(scope: String, ticket: Reference) -> Nil

@external(erlang, "callcenter_ffi", "survey_active_clear")
fn survey_active_clear(scope: String) -> Nil

@external(erlang, "callcenter_ffi", "survey_active_was_started")
fn survey_active_was_started(scope: String) -> Bool
