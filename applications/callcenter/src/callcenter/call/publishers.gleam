//// The node's call publishers: what every call actor and dispatcher publishes
//// goes out through one of these, and none of it from the actor directly.
////
//// **Ownership and channel fencing (Step 4.1).** Every queued command carries
//// the shard consumer lifetime `ownership.Token` (plus optional caller-provided
//// `fresh` predicate) captured when its actor or dispatcher started.
////
//// 1. Before waiting for a channel, the publisher checks ownership; revoked or
////    stalled work is dropped immediately without acquiring a channel.
//// 2. If the publisher has no live channel, acquisition is bounded and
////    interruptible on revocation. During an outage the publisher backs off
////    briefly (`outage_backoff_ms`) instead of blocking for every command.
//// 3. Immediately after channel acquisition, ownership is checked again before
////    `run_guarded`, and again inside the guarded AMQP helper right before
////    `kz_amqp_channel:publish_on/3` on that resolved channel. Channel loss is
////    treated as an explicit send error and never blindly resent on reconnect.
//// 4. Local ordering barriers (`Barrier`) require no channel: they complete
////    with `Delivered` after prior work finishes, or `Cancelled(reason)` on
////    revocation, prior dropped work, missing publisher, or publisher death.

import callcenter/metrics
import callcenter/ownership.{type Token}
import callcenter/system
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Name, type Pid, type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision.{type ChildSpecification}
import kazoo/amqp
import kazoo/doc.{type Value}
import kazoo/kazoo.{type Kazoo}
import kazoo/util

/// Outcome of a local `once_sent` ordering barrier.
pub type BarrierResult {
  /// All prior work for this call/token completed without drop or revocation.
  Delivered
  /// The barrier was cancelled because ownership was revoked/stalled, prior
  /// work was dropped, or the publisher was unavailable or died.
  Cancelled(reason: String)
}

/// Outcome of bounded, interruptible channel acquisition.
pub type ChannelState {
  /// A live AMQP channel is ready for `publish_on`.
  Ready
  /// Acquisition was interrupted because ownership was revoked or stalled.
  Revoked
  /// No channel could be acquired within the command budget.
  Unavailable(reason: String)
}

/// The live call actor owns its reservations. A replacement can use the
/// same call ID on the same lease while the old worker drains its mailbox.
/// Standalone pools also support a shared, explicitly managed caller.
pub opaque type CallKey {
  ActorCall(id: String, owner: Pid)
  SharedCall(id: String)
}

fn call_key(pool: Pool, id: String) -> CallKey {
  case pool.prefix == node_prefix {
    True -> ActorCall(id, process.self())
    False -> SharedCall(id)
  }
}

/// What a publisher is sent.
pub type Message {
  /// Run `run` from the publisher's process, after everything sent before, for
  /// `call_id`, guarded by `token` and optional extra `guard`. If the command
  /// is dropped before `run` executes (revoked, unavailable channel, or
  /// missing publisher), `on_dropped` is called once with the reason.
  Run(
    call_id: CallKey,
    token: Token,
    seq: Int,
    guard: fn() -> Bool,
    enqueued_us: Int,
    run: fn(fn() -> Bool) -> Result(Nil, String),
    on_dropped: fn(String) -> Nil,
  )
  /// Retire call state in mailbox order, after its final commands and barriers.
  RetireCall(call_id: CallKey, token_key: String)
  /// Fire-and-forget event publication (e.g. dispatcher events that never use
  /// call barriers): checks ownership and channel without touching barrier
  /// tracking state or ETS tables.
  RunEvent(
    key: String,
    guard: fn() -> Bool,
    enqueued_us: Int,
    run: fn(fn() -> Bool) -> Result(Nil, String),
  )
  /// Local ordering barrier (`once_sent`): requires no channel, completes with
  /// `Delivered` or `Cancelled(reason)`. Carries tracker incarnation, explicit
  /// barrier identity, and covered sequence boundary.
  Barrier(
    call_id: CallKey,
    token: Token,
    tracker_id: Reference,
    barrier_ref: Reference,
    expected_seq: Int,
    guard: fn() -> Bool,
    reply: fn(BarrierResult) -> Nil,
  )
  /// Ask for the publisher's channel: sent to itself as it starts.
  Connect
  /// Anything else in its mailbox: `kz_amqp_assignments` notices or returned
  /// mandatory messages.
  Ignored
}

/// A pool: the prefix its publishers are registered under, and how many
/// there are.
pub type Pool {
  Pool(prefix: String, count: Int)
}

/// What a publisher reaches outside itself.
pub type Io {
  Io(
    /// Non-blocking check for whether this process currently holds a live channel.
    has_channel: fn() -> Bool,
    /// Acquire a live channel within `timeout_ms`, checking `valid()` during
    /// waits so revocation interrupts promptly.
    acquire_channel: fn(Int, fn() -> Bool) -> ChannelState,
    /// Whether work tagged with `token` is still authorized to go out.
    valid: fn(Token) -> Bool,
    /// Monotonic clock in milliseconds (for outage backoff).
    now_ms: fn() -> Int,
  )
}

/// `system_config/callcenter.call_publishers` when it is not set.
pub const default_count = 16

/// The most a node runs, whatever the configuration says.
pub const most = 256

/// Bounded channel acquisition timeout on startup (`Connect`) and per command,
/// kept well below the three-second quiescence budget.
pub const connect_timeout_ms = 500

pub const command_channel_timeout_ms = 500

/// Backoff after a channel acquisition failure so an outage does not trigger a
/// fresh blocking wait for every queued command.
pub const outage_backoff_ms = 250

const pool_term = "call_publishers"

const node_prefix = "callcenter_call_publisher_"

/// How many publishers the node runs: `call_publishers`, from one to `most`.
pub fn count(kz: Kazoo) -> Int {
  kz.config.get_int("call_publishers", default_count)
  |> int.clamp(min: 1, max: most)
}

/// Build an `Io` from simple channel/freshness callbacks (convenience for
/// tests that only control `channel` and `fresh`).
pub fn simple_io(
  channel channel: fn() -> Bool,
  fresh fresh: fn(Int) -> Bool,
) -> Io {
  Io(
    has_channel: fn() { True },
    acquire_channel: fn(_timeout, valid) {
      case valid() {
        False -> Revoked
        True ->
          case channel() {
            True -> Ready
            False -> Unavailable("no_channel")
          }
      }
    },
    valid: fn(token) { ownership.valid_with(token, fresh) },
    now_ms: monotonic_ms,
  )
}

/// Live node `Io` backed by `callcenter_ffi` interruptible channel acquisition
/// and `ownership.valid`.
pub fn live_io() -> Io {
  Io(
    has_channel: has_channel_ffi,
    acquire_channel: acquire_channel_ffi,
    valid: ownership.valid,
    now_ms: monotonic_ms,
  )
}

/// The node's publishers, for its supervision tree.
pub fn supervised(kz: Kazoo) -> ChildSpecification(Nil) {
  supervision.supervisor(fn() {
    let pool = Pool(prefix: node_prefix, count: count(kz))
    put_node_term(pool_term, pool.count)
    start(pool, live_io())
  })
  |> supervision.map_data(fn(_supervisor) { Nil })
}

/// Start a pool's publishers under a supervisor.
pub fn start(
  pool: Pool,
  io: Io,
) -> Result(actor.Started(supervisor.Supervisor), actor.StartError) {
  int.range(
    from: 0,
    to: pool.count,
    with: supervisor.new(supervisor.OneForOne),
    run: fn(tree, index) {
      supervisor.add(
        tree,
        supervision.worker(fn() {
          start_publisher(pool.prefix, name(pool, index), io)
        }),
      )
    },
  )
  |> supervisor.start
}

/// The publisher a call's work goes to: the same one for every message of
/// the call, for as long as the pool runs.
pub fn index(call_id: String, count: Int) -> Int {
  phash2(call_id, int.max(count, 1))
}

/// The registered name of a pool's publisher.
pub fn name(pool: Pool, index: Int) -> Name(Message) {
  util.name(pool.prefix <> int.to_string(index))
}

/// Hand `run` to the call's publisher (legacy `since`-only wrapper).
pub fn send(pool: Pool, call_id: String, since: Int, run: fn() -> Nil) -> Nil {
  send_token(pool, call_id, ownership.Unbound(since), fn() { True }, fn(_) {
    run()
    Ok(Nil)
  })
}

/// Hand `run` to the call's publisher guarded by `token` and `guard`.
pub fn send_token(
  pool: Pool,
  call_id: String,
  token: Token,
  guard: fn() -> Bool,
  run: fn(fn() -> Bool) -> Result(Nil, String),
) -> Nil {
  send_token_with_drop(pool, call_id, token, guard, run, fn(_) { Nil })
}

/// Hand `run` to the call's publisher guarded by `token` and `guard`, calling
/// `on_dropped(reason)` once if the submission is rejected before `run` runs
/// (missing publisher, revocation, or channel unavailability).
pub fn send_token_with_drop(
  pool: Pool,
  call_id: String,
  token: Token,
  guard: fn() -> Bool,
  run: fn(fn() -> Bool) -> Result(Nil, String),
  on_dropped: fn(String) -> Nil,
) -> Nil {
  let index = index(call_id, pool.count)
  let name = name(pool, index)
  let tk = token_key_str(token)
  let key = call_key(pool, call_id)
  case process.named(name) {
    Ok(pid) ->
      case pub_track_send(pool.prefix, key, tk, pid) {
        Ok(#(_tracker_id, seq)) ->
          process.send(
            process.unsafely_create_subject(pid, name_tag(name)),
            Run(key, token, seq, guard, metrics.monotonic_us(), run, on_dropped),
          )
        Error(reason) -> {
          metrics.inc(metrics.publisher_dropped_err)
          system.log_error(
            "call " <> call_id <> ": publisher tracker failed: " <> reason,
          )
          let _ = run_guarded(fn() { on_dropped(reason) })
          Nil
        }
      }
    Error(Nil) -> {
      pub_track_missing(pool.prefix, key, tk)
      metrics.inc(metrics.publisher_dropped_err)
      system.log_error(
        "call "
        <> call_id
        <> ": call publisher "
        <> int.to_string(index)
        <> " is not running: what the call sent now is lost",
      )
      let _ = run_guarded(fn() { on_dropped("publisher_not_running") })
      Nil
    }
  }
}

/// Queue a local ordering barrier guarded by `token` and `guard`. Completes
/// with `Delivered` after prior work finishes on the same worker incarnation,
/// or `Cancelled(reason)` on revocation, prior drop, worker replacement,
/// missing publisher, history overflow, or publisher death.
pub fn send_barrier_token(
  pool: Pool,
  call_id: String,
  token: Token,
  guard: fn() -> Bool,
  reply: fn(BarrierResult) -> Nil,
) -> Nil {
  let index = index(call_id, pool.count)
  let name = name(pool, index)
  let tk = token_key_str(token)
  let key = call_key(pool, call_id)
  case process.named(name) {
    Ok(pid) ->
      case pub_track_barrier(pool.prefix, key, tk, pid) {
        Ok(#(tracker_id, barrier_ref, expected_seq)) ->
          dispatch_monitored_barrier(
            pool.prefix,
            pid,
            name,
            key,
            token,
            tracker_id,
            barrier_ref,
            expected_seq,
            guard,
            reply,
          )
        Error(reason) -> {
          metrics.inc(metrics.publisher_barrier_cancelled)
          let _ = run_guarded(fn() { reply(Cancelled(reason)) })
          Nil
        }
      }
    Error(Nil) -> {
      pub_track_missing(pool.prefix, key, tk)
      metrics.inc(metrics.publisher_barrier_cancelled)
      system.log_error(
        "call "
        <> call_id
        <> ": call publisher "
        <> int.to_string(index)
        <> " is not running: barrier cancelled",
      )
      let _ = run_guarded(fn() { reply(Cancelled("publisher_not_running")) })
      Nil
    }
  }
}

/// Monitor the target publisher while a barrier is queued so publisher death
/// before reaching the barrier promptly reports `Cancelled("publisher_died")`.
/// Also monitors the caller and bounds the setup handshake so a setup timeout
/// never leaks an unlinked waiter process or double-invokes `reply`.
fn dispatch_monitored_barrier(
  pool_prefix: String,
  pid: Pid,
  name: Name(Message),
  call_id: CallKey,
  token: Token,
  tracker_id: Reference,
  barrier_ref: Reference,
  expected_seq: Int,
  guard: fn() -> Bool,
  reply: fn(BarrierResult) -> Nil,
) -> Nil {
  let tk = token_key_str(token)
  let caller = process.self()
  let ready = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let caller_mon = process.monitor(caller)
      let mon = process.monitor(pid)
      let waiter = process.new_subject()
      let armed = process.new_subject()
      process.send(ready, #(waiter, armed))
      // Wait boundedly for the caller to confirm it enqueued the barrier. If
      // the caller timed out or died before sending `armed`, exit cleanly
      // without invoking `reply` (the caller already cancelled locally).
      let arm_selector =
        process.new_selector()
        |> process.select_map(armed, fn(_) { Ok(Nil) })
        |> process.select_specific_monitor(caller_mon, fn(_down) { Error(Nil) })
      case process.selector_receive(arm_selector, 1500) {
        Error(Nil) | Ok(Error(Nil)) -> {
          process.demonitor_process(mon)
          process.demonitor_process(caller_mon)
          Nil
        }
        Ok(Ok(Nil)) -> {
          process.demonitor_process(caller_mon)
          let selector =
            process.new_selector()
            |> process.select_map(waiter, Ok)
            |> process.select_specific_monitor(mon, fn(_down) {
              Error("publisher_died")
            })
          let outcome = case process.selector_receive_forever(selector) {
            Ok(res) -> {
              process.demonitor_process(mon)
              res
            }
            Error(reason) -> {
              pub_track_barrier_aborted(
                pool_prefix,
                call_id,
                tk,
                pid,
                tracker_id,
                #(barrier_ref, expected_seq),
              )
              metrics.inc(metrics.publisher_barrier_cancelled)
              Cancelled(reason)
            }
          }
          let _ = run_guarded(fn() { reply(outcome) })
          Nil
        }
      }
    })
  case process.receive(ready, 1000) {
    Ok(#(waiter, armed)) -> {
      process.send(
        process.unsafely_create_subject(pid, name_tag(name)),
        Barrier(
          call_id,
          token,
          tracker_id,
          barrier_ref,
          expected_seq,
          guard,
          fn(res) { process.send(waiter, res) },
        ),
      )
      process.send(armed, Nil)
    }
    Error(Nil) -> {
      pub_track_barrier_aborted(pool_prefix, call_id, tk, pid, tracker_id, #(
        barrier_ref,
        expected_seq,
      ))
      metrics.inc(metrics.publisher_barrier_cancelled)
      let _ = run_guarded(fn() { reply(Cancelled("barrier_setup_timeout")) })
      Nil
    }
  }
}

/// Token-aware local ordering barrier for a call actor on this node.
pub fn barrier_of_call_token(
  call_id: String,
  token: Token,
  guard: fn() -> Bool,
) -> fn(fn(BarrierResult) -> Nil) -> Nil {
  case node_pool() {
    Some(pool) -> send_barrier_token(pool, call_id, token, guard, _)
    None -> fn(reply) {
      case ownership.valid(token) && guard() {
        True -> reply(Delivered)
        False -> {
          metrics.inc(metrics.publisher_barrier_cancelled)
          reply(Cancelled("revoked"))
        }
      }
    }
  }
}

/// Number of overflow evictions recorded for `pool` when bounded failure
/// tracking spilled an affected generation.
pub fn track_overflow_count(pool: Pool) -> Int {
  pub_track_overflows(pool.prefix)
}

/// Retire the tracking state and loss records for a revoked generation.
pub fn retire_token(pool: Pool, token: Token) -> Nil {
  pub_track_retire_token(pool.prefix, token_key_str(token))
}

/// Retire `token` on the node's publisher pool if running.
pub fn retire_node_token(token: Token) -> Nil {
  case node_pool() {
    Some(pool) -> retire_token(pool, token)
    None -> Nil
  }
}

/// Actor retirement is ordered after its own commands. Shared callers
/// retire synchronously so the cleanup cannot trail a later reservation.
pub fn retire_call(pool: Pool, call_id: String, token: Token) -> Nil {
  let tk = token_key_str(token)
  let key = call_key(pool, call_id)
  let worker_name = name(pool, index(call_id, pool.count))
  case key, process.named(worker_name) {
    ActorCall(..), Ok(pid) ->
      process.send(
        process.unsafely_create_subject(pid, name_tag(worker_name)),
        RetireCall(key, tk),
      )
    _, _ -> pub_track_retire_call(pool.prefix, key, tk)
  }
}

pub fn retire_node_call(call_id: String, token: Token) -> Nil {
  case node_pool() {
    Some(pool) -> retire_call(pool, call_id, token)
    None -> Nil
  }
}

/// The node's pool, while it runs one.
pub fn node_pool() -> Option(Pool) {
  case node_term(pool_term) {
    Ok(count) if count > 0 -> Some(Pool(prefix: node_prefix, count: count))
    _ -> None
  }
}

/// How a call's actor on this node publishes (legacy `since`-only wrapper).
pub fn of_call(call_id: String, since: Int) -> fn(fn() -> Nil) -> Nil {
  case node_pool() {
    Some(pool) -> send(pool, call_id, since, _)
    None -> fn(run) { run() }
  }
}

/// Token-aware publisher for a call actor on this node. Passes the final
/// `is_valid` predicate into the closure so the underlying `publish_on/3`
/// rechecks ownership immediately before writing to the channel.
pub fn of_call_token(
  call_id: String,
  token: Token,
  guard: fn() -> Bool,
) -> fn(fn(fn() -> Bool) -> Result(Nil, String)) -> Nil {
  let publish = of_call_token_with_drop(call_id, token, guard)
  fn(run) { publish(run, fn(_) { Nil }) }
}

/// Token-aware publisher with an `on_dropped(reason)` callback invoked once if
/// the submission is rejected before `run` executes.
pub fn of_call_token_with_drop(
  call_id: String,
  token: Token,
  guard: fn() -> Bool,
) -> fn(fn(fn() -> Bool) -> Result(Nil, String), fn(String) -> Nil) -> Nil {
  case node_pool() {
    Some(pool) -> fn(run, on_dropped) {
      send_token_with_drop(pool, call_id, token, guard, run, on_dropped)
    }
    None -> fn(run, on_dropped) {
      let check = fn() { ownership.valid(token) && guard() }
      case check() {
        True -> {
          let _ = run(check)
          Nil
        }
        False -> {
          record_dropped_ownership(token)
          let _ = run_guarded(fn() { on_dropped("revoked") })
          Nil
        }
      }
    }
  }
}

/// Send a fire-and-forget event on `pool` without entering barrier/sequence
/// tracking tables (used by dispatcher events that never request barriers).
pub fn send_event(
  pool: Pool,
  key: String,
  guard: fn() -> Bool,
  run: fn(fn() -> Bool) -> Result(Nil, String),
) -> Nil {
  case guard() {
    False -> {
      metrics.inc(metrics.publisher_dropped_revoked)
      Nil
    }
    True -> {
      let worker_index = index(key, pool.count)
      let worker_name = name(pool, worker_index)
      case process.named(worker_name) {
        Ok(_pid) ->
          process.send(
            process.named_subject(worker_name),
            RunEvent(
              key: key,
              guard: guard,
              enqueued_us: metrics.monotonic_us(),
              run: run,
            ),
          )
        Error(Nil) -> {
          metrics.inc(metrics.publisher_dropped_err)
          Nil
        }
      }
    }
  }
}

/// Number of entries currently retained in the node-wide publisher tracking
/// ETS table for `pool` (for bounded-storage verification in tests).
pub fn track_table_size(pool: Pool) -> Int {
  pub_track_size(pool.prefix)
}

/// Publish a dispatcher event through the node's publisher pool guarded by
/// `fresh` (which carries the dispatcher's shard generation token), falling
/// back to guarded inline `system.publish` when no pool runs (tests).
pub fn send_dispatcher_event(
  key: String,
  event: String,
  payload: Value,
  fresh: fn() -> Bool,
) -> Nil {
  case fresh() {
    False -> {
      metrics.inc(metrics.publisher_dropped_revoked)
      Nil
    }
    True ->
      case node_pool() {
        Some(pool) -> {
          let full_payload =
            doc.merge(
              amqp.default_headers(system.category, "callcenter", event),
              payload,
            )
          send_event(pool, key, fresh, fn(is_valid) {
            case
              publish_guarded(
                module: "callcenter",
                function: event,
                payload: full_payload,
                valid: is_valid,
              )
            {
              Ok(Nil) -> Ok(Nil)
              Error(err) -> Error(amqp.error_to_string(err))
            }
          })
        }
        None ->
          case fresh() {
            True -> system.publish(event, payload)
            False -> metrics.inc(metrics.publisher_dropped_revoked)
          }
      }
  }
}

/// Publish through the guarded `publish_on/3` path from this process.
pub fn publish(
  module module: String,
  function function: String,
  payload payload: Value,
) -> Result(Nil, amqp.Error) {
  publish_guarded(module:, function:, payload:, valid: fn() { True })
}

/// Guarded publish through `publish_on/3` checking `valid()` before channel
/// acquisition and again immediately before sending on the resolved channel.
pub fn publish_guarded(
  module module: String,
  function function: String,
  payload payload: Value,
  valid valid: fn() -> Bool,
) -> Result(Nil, amqp.Error) {
  case
    publish_guarded_ffi(module, function, None, doc.to_string(payload), valid)
  {
    Ok(Nil) -> {
      metrics.inc(metrics.publisher_sent)
      Ok(Nil)
    }
    Error(reason) -> Error(to_error(reason))
  }
}

/// Targeted publish through the guarded `publish_on/3` path from this process.
pub fn publish_to(
  target target: String,
  module module: String,
  function function: String,
  payload payload: Value,
) -> Result(Nil, amqp.Error) {
  publish_to_guarded(target:, module:, function:, payload:, valid: fn() { True })
}

/// Guarded targeted publish through `publish_on/3` (resolving `consumer://`
/// routes and rechecking `valid()` right before sending).
pub fn publish_to_guarded(
  target target: String,
  module module: String,
  function function: String,
  payload payload: Value,
  valid valid: fn() -> Bool,
) -> Result(Nil, amqp.Error) {
  case
    publish_guarded_ffi(
      module,
      function,
      Some(target),
      doc.to_string(payload),
      valid,
    )
  {
    Ok(Nil) -> {
      metrics.inc(metrics.publisher_sent)
      Ok(Nil)
    }
    Error(reason) -> Error(to_error(reason))
  }
}

/// Acquire a channel within `deadline_ms` (interruptible on revocation),
/// prepare `originate_req`, recheck deadline and ownership/stall freshness,
/// and send on that exact channel via `kz_amqp_channel:publish_on/3`.
pub fn publish_originate_bounded(
  payload payload: Value,
  deadline_ms deadline_ms: Int,
  now_ms now_ms: fn() -> Int,
  fresh fresh: fn() -> Bool,
) -> Result(Nil, String) {
  case
    publish_originate_bounded_ffi(
      doc.to_string(payload),
      deadline_ms,
      now_ms,
      fresh,
    )
  {
    Ok(Nil) -> {
      metrics.inc(metrics.publisher_sent)
      Ok(Nil)
    }
    Error(reason) -> Error(reason)
  }
}

fn to_error(reason: String) -> amqp.Error {
  case reason {
    "unavailable" -> amqp.Unavailable
    other -> amqp.Failed(other)
  }
}

// --- A publisher -------------------------------------------------------------

fn start_publisher(
  pool_prefix: String,
  name: Name(Message),
  io: Io,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  actor.new_with_initialiser(1000, fn(self) {
    process.send(self, Connect)
    actor.initialised(Publisher(
      pool_prefix: pool_prefix,
      io: io,
      dropping: None,
      channel_retry_at_ms: None,
    ))
    |> actor.selecting(
      process.new_selector()
      |> process.select(self)
      |> process.select_other(fn(_anything) { Ignored }),
    )
    |> actor.returning(self)
    |> Ok
  })
  |> actor.named(name)
  |> actor.on_message(handle)
  |> actor.start
}

type Publisher {
  Publisher(
    pool_prefix: String,
    io: Io,
    dropping: Option(String),
    /// Inactive (`None`) until an actual channel acquisition fails; set to
    /// `Some(deadline)` only on failure so negative Erlang monotonic clocks
    /// never trigger a spurious backoff.
    channel_retry_at_ms: Option(Int),
  )
}

fn token_key_str(token: Token) -> String {
  case token {
    ownership.Lease(shard:, generation:, ..) ->
      "L:" <> int.to_string(shard) <> ":" <> int.to_string(generation)
    ownership.Unbound(since:) -> "U:" <> int.to_string(since)
    ownership.Revoked -> "R"
  }
}

fn mark_dropped(
  publisher: Publisher,
  call_id: CallKey,
  token: Token,
  seq: Int,
) -> Publisher {
  let tk = token_key_str(token)
  let _ =
    pub_track_failed(publisher.pool_prefix, call_id, tk, process.self(), seq)
  publisher
}

fn record_dropped_ownership(token: Token) -> Nil {
  case token {
    ownership.Lease(shard:, generation:, ..) ->
      case ownership.generation_valid(shard, generation) {
        False -> metrics.inc(metrics.publisher_dropped_revoked)
        True -> metrics.inc(metrics.publisher_dropped_stale)
      }
    ownership.Revoked -> metrics.inc(metrics.publisher_dropped_revoked)
    ownership.Unbound(_) -> metrics.inc(metrics.publisher_dropped_stale)
  }
}

fn handle(
  publisher: Publisher,
  message: Message,
) -> actor.Next(Publisher, Message) {
  let io = publisher.io
  case message {
    Connect -> {
      let state =
        metrics.time(metrics.hist_publisher_channel_us, fn() {
          io.acquire_channel(connect_timeout_ms, fn() { True })
        })
      let retry_at = case state {
        Ready -> None
        Revoked | Unavailable(_) -> Some(io.now_ms() + outage_backoff_ms)
      }
      actor.continue(Publisher(..publisher, channel_retry_at_ms: retry_at))
    }

    RunEvent(key, guard, enqueued_us, run) -> {
      case guard() {
        False -> {
          metrics.inc(metrics.publisher_dropped_revoked)
          actor.continue(publisher)
        }
        True ->
          case ensure_ready_for(publisher, guard) {
            #(Ready, publisher) ->
              case guard() {
                False -> {
                  metrics.inc(metrics.publisher_dropped_revoked)
                  actor.continue(publisher)
                }
                True -> {
                  metrics.observe(
                    metrics.hist_publisher_enqueue_to_send_us,
                    metrics.monotonic_us() - enqueued_us,
                  )
                  case run_guarded(fn() { run(guard) }) {
                    Ok(Nil) -> actor.continue(publisher)
                    Error("revoked") | Error("stale") -> {
                      metrics.inc(metrics.publisher_dropped_revoked)
                      actor.continue(publisher)
                    }
                    Error(reason) -> {
                      metrics.inc(metrics.publisher_dropped_err)
                      system.log_error(
                        "event " <> key <> ": publishing failed: " <> reason,
                      )
                      actor.continue(publisher)
                    }
                  }
                }
              }
            #(Revoked, publisher) -> {
              metrics.inc(metrics.publisher_dropped_revoked)
              actor.continue(publisher)
            }
            #(Unavailable(reason), publisher) -> {
              metrics.inc(metrics.publisher_dropped_err)
              system.log_error(
                "event " <> key <> ": no channel available: " <> reason,
              )
              actor.continue(publisher)
            }
          }
      }
    }

    RetireCall(call_id, tk) -> {
      pub_track_retire_call(publisher.pool_prefix, call_id, tk)
      actor.continue(publisher)
    }

    Run(call_id, token, seq, guard, enqueued_us, run, on_dropped) -> {
      let tk = token_key_str(token)
      let is_valid = fn() { io.valid(token) && guard() }
      case is_valid() {
        False -> {
          let _ = run_guarded(fn() { on_dropped("revoked") })
          actor.continue(drop_revoked(publisher, call_id, token, seq))
        }
        True ->
          case ensure_ready_for(publisher, is_valid) {
            #(Ready, publisher) ->
              // Recheck ownership immediately after any channel acquisition
              // wait, before executing `run_guarded`.
              case is_valid() {
                False -> {
                  let _ = run_guarded(fn() { on_dropped("revoked") })
                  actor.continue(drop_revoked(publisher, call_id, token, seq))
                }
                True -> {
                  metrics.observe(
                    metrics.hist_publisher_enqueue_to_send_us,
                    metrics.monotonic_us() - enqueued_us,
                  )
                  case run_guarded(fn() { run(is_valid) }) {
                    Ok(Nil) -> {
                      // The tracker retains an uncertain completion as a loss.
                      let _ =
                        pub_track_complete(
                          publisher.pool_prefix,
                          call_id,
                          tk,
                          process.self(),
                          seq,
                        )
                      actor.continue(Publisher(..publisher, dropping: None))
                    }
                    Error("revoked") | Error("stale") ->
                      actor.continue(drop_revoked(
                        publisher,
                        call_id,
                        token,
                        seq,
                      ))
                    Error(reason) -> {
                      metrics.inc(metrics.publisher_dropped_err)
                      system.log_error(
                        "call "
                        <> call_id.id
                        <> ": publishing failed: "
                        <> reason,
                      )
                      let publisher =
                        mark_dropped(publisher, call_id, token, seq)
                      actor.continue(Publisher(..publisher, dropping: None))
                    }
                  }
                }
              }
            #(Revoked, publisher) -> {
              let _ = run_guarded(fn() { on_dropped("revoked") })
              actor.continue(drop_revoked(publisher, call_id, token, seq))
            }
            #(Unavailable(reason), publisher) -> {
              metrics.inc(metrics.publisher_dropped_err)
              system.log_error(
                "call " <> call_id.id <> ": no channel available: " <> reason,
              )
              let _ = run_guarded(fn() { on_dropped(reason) })
              let publisher = mark_dropped(publisher, call_id, token, seq)
              actor.continue(Publisher(..publisher, dropping: None))
            }
          }
      }
    }

    Barrier(call_id, token, tracker_id, barrier_ref, expected_seq, guard, reply) -> {
      // Local ordering barrier: requires no channel and never waits for one.
      // Always disarm the waiter. The tracker also checks loss records
      // retained independently of worker and tracker restarts.
      let tk = token_key_str(token)
      let track_verdict =
        pub_track_barrier_done(
          publisher.pool_prefix,
          call_id,
          tk,
          process.self(),
          tracker_id,
          #(barrier_ref, expected_seq),
        )
      case io.valid(token) && guard(), track_verdict {
        False, _ -> {
          metrics.inc(metrics.publisher_barrier_cancelled)
          let _ = run_guarded(fn() { reply(Cancelled("revoked")) })
          actor.continue(Publisher(..publisher, dropping: Some(call_id.id)))
        }
        True, Error(reason) -> {
          metrics.inc(metrics.publisher_barrier_cancelled)
          let _ = run_guarded(fn() { reply(Cancelled(reason)) })
          actor.continue(Publisher(..publisher, dropping: None))
        }
        True, Ok(Nil) -> {
          let _ = run_guarded(fn() { reply(Delivered) })
          actor.continue(Publisher(..publisher, dropping: None))
        }
      }
    }

    Ignored -> actor.continue(publisher)
  }
}

fn ensure_ready_for(
  publisher: Publisher,
  is_valid: fn() -> Bool,
) -> #(ChannelState, Publisher) {
  let io = publisher.io
  case io.has_channel() {
    True -> #(Ready, Publisher(..publisher, channel_retry_at_ms: None))
    False -> {
      let in_backoff = case publisher.channel_retry_at_ms {
        None -> False
        Some(retry_at) -> io.now_ms() < retry_at
      }
      case in_backoff {
        True -> #(Unavailable("channel_backoff"), publisher)
        False -> {
          let acquired =
            metrics.time(metrics.hist_publisher_channel_us, fn() {
              io.acquire_channel(command_channel_timeout_ms, is_valid)
            })
          case acquired {
            Ready -> #(Ready, Publisher(..publisher, channel_retry_at_ms: None))
            Revoked -> #(Revoked, publisher)
            Unavailable(reason) -> #(
              Unavailable(reason),
              Publisher(
                ..publisher,
                channel_retry_at_ms: Some(io.now_ms() + outage_backoff_ms),
              ),
            )
          }
        }
      }
    }
  }
}

fn drop_revoked(
  publisher: Publisher,
  call_id: CallKey,
  token: Token,
  seq: Int,
) -> Publisher {
  record_dropped_ownership(token)
  case publisher.dropping == Some(call_id.id) {
    True -> Nil
    False ->
      system.log(
        "call "
        <> call_id.id
        <> ": dropping work after ownership revocation or stall",
      )
  }
  let publisher = mark_dropped(publisher, call_id, token, seq)
  Publisher(..publisher, dropping: Some(call_id.id))
}

@external(erlang, "erlang", "phash2")
fn phash2(term: String, range: Int) -> Int

@external(erlang, "gleam_stdlib", "identity")
fn name_tag(name: Name(Message)) -> Dynamic

@external(erlang, "callcenter_ffi", "has_channel")
fn has_channel_ffi() -> Bool

@external(erlang, "callcenter_ffi", "acquire_channel_interruptible")
fn acquire_channel_ffi(timeout_ms: Int, valid: fn() -> Bool) -> ChannelState

@external(erlang, "callcenter_ffi", "monotonic_ms")
fn monotonic_ms() -> Int

@external(erlang, "callcenter_ffi", "run_guarded")
fn run_guarded(run: fn() -> a) -> Result(Nil, String)

@external(erlang, "callcenter_ffi", "publish_guarded")
fn publish_guarded_ffi(
  module: String,
  function: String,
  target: Option(String),
  json: String,
  valid: fn() -> Bool,
) -> Result(Nil, String)

@external(erlang, "callcenter_ffi", "publish_originate_bounded")
fn publish_originate_bounded_ffi(
  json: String,
  deadline_ms: Int,
  now_ms: fn() -> Int,
  fresh: fn() -> Bool,
) -> Result(Nil, String)

@external(erlang, "callcenter_ffi", "put_node_term")
fn put_node_term(name: String, value: Int) -> Nil

@external(erlang, "callcenter_ffi", "node_term")
fn node_term(name: String) -> Result(Int, Nil)

@external(erlang, "callcenter_ffi", "pub_track_send")
fn pub_track_send(
  pool_prefix: String,
  call_id: CallKey,
  token_key: String,
  worker: Pid,
) -> Result(#(Reference, Int), String)

@external(erlang, "callcenter_ffi", "pub_track_missing")
fn pub_track_missing(
  pool_prefix: String,
  call_id: CallKey,
  token_key: String,
) -> Nil

@external(erlang, "callcenter_ffi", "pub_track_complete")
fn pub_track_complete(
  pool_prefix: String,
  call_id: CallKey,
  token_key: String,
  worker: Pid,
  seq: Int,
) -> Result(Nil, String)

@external(erlang, "callcenter_ffi", "pub_track_failed")
fn pub_track_failed(
  pool_prefix: String,
  call_id: CallKey,
  token_key: String,
  worker: Pid,
  seq: Int,
) -> Result(Nil, String)

@external(erlang, "callcenter_ffi", "pub_track_barrier")
fn pub_track_barrier(
  pool_prefix: String,
  call_id: CallKey,
  token_key: String,
  current: Pid,
) -> Result(#(Reference, Reference, Int), String)

@external(erlang, "callcenter_ffi", "pub_track_barrier_done")
fn pub_track_barrier_done(
  pool_prefix: String,
  call_id: CallKey,
  token_key: String,
  worker: Pid,
  tracker_id: Reference,
  barrier_info: #(Reference, Int),
) -> Result(Nil, String)

@external(erlang, "callcenter_ffi", "pub_track_barrier_aborted")
fn pub_track_barrier_aborted(
  pool_prefix: String,
  call_id: CallKey,
  token_key: String,
  worker: Pid,
  tracker_id: Reference,
  barrier_info: #(Reference, Int),
) -> Nil

@external(erlang, "callcenter_ffi", "pub_track_size")
fn pub_track_size(pool_prefix: String) -> Int

@external(erlang, "callcenter_ffi", "pub_track_overflows")
fn pub_track_overflows(pool_prefix: String) -> Int

@external(erlang, "callcenter_ffi", "pub_track_retire_token")
fn pub_track_retire_token(pool_prefix: String, token_key: String) -> Nil

@external(erlang, "callcenter_ffi", "pub_track_retire_call")
fn pub_track_retire_call(
  pool_prefix: String,
  call_id: CallKey,
  token_key: String,
) -> Nil
