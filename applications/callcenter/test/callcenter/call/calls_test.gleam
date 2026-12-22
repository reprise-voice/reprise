//// A shard's call registry: one actor per call, started only by it, and
//// never one that has ended handed out.

import callcenter/call/actor
import callcenter/call/calls
import callcenter/call/core
import callcenter/call/publishers
import callcenter/call/recovery
import callcenter/ownership
import callcenter/types
import gleam/erlang/process
import gleam/erlang/reference
import gleam/list
import gleam/option.{None}
import gleam/otp/actor as otp
import gleam/otp/static_supervisor as supervisor
import gleam/result
import kazoo/doc
import support/cluster

fn io() -> actor.Io {
  actor.Io(
    now: fn() { cluster.start_of_time },
    monotonic_ms: monotonic_ms,
    queue: fn(_account_id, _queue_id) { Ok(doc.object([])) },
    endpoints: fn(_request, _prefix) { [] },
    grace_s: 5,
    bind: fn(_call) { Nil },
    channels: fn(_) { None },
    record: fn(_) { recovery.nothing().record },
    audit: fn(_call_ids) { [] },
    address: fn() { None },
    perform: fn(_context, _effect: core.Effect) { Nil },
    once_sent: fn(_call_id, _token, then) { then(publishers.Delivered) },
    fresh: fn(_since) { True },
    capture_token: ownership.Unbound,
  )
}

/// A registry whose actors are started from it and unlinked, as the
/// shard's factory -- their parent on a node -- leaves them: an actor's end
/// is not the registry's. Every start's count of crashes goes to `strikes`.
fn registry_telling(
  strikes: process.Subject(Int),
) -> process.Subject(calls.Message) {
  let assert Ok(started) =
    calls.start_registry(None, fn(account_id, call_id, count) {
      process.send(strikes, count)
      case actor.start(io(), account_id, call_id, count) {
        Ok(started) -> {
          process.unlink(started.pid)
          Ok(started)
        }
        Error(_) -> Error("could not start")
      }
    })
  started.data
}

fn registry() -> process.Subject(calls.Message) {
  registry_telling(process.new_subject())
}

/// A shard's calls give up at their first failure, which takes the shard's
/// tree down with them: started again on their own, they would end every
/// actor while the shard's dispatchers and members stayed, and a caller
/// being rung for, through to an agent or half way out of the queue would
/// be left with no actor.
pub fn the_calls_fall_with_the_shard_test() {
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.restart_tolerance(intensity: 0, period: 1)
    |> supervisor.add(calls.supervised(97, io()))
    |> supervisor.start
  process.unlink(tree.pid)
  let watching = process.monitor(tree.pid)
  let assert Ok(registry) = process.subject_owner(calls.of_shard(97))
  process.kill(registry)
  let down =
    process.new_selector()
    |> process.select_specific_monitor(watching, fn(down) { down })
    |> process.selector_receive(1000)
  assert result.is_ok(down)
}

/// A caller joining twice -- delivered again -- is the one actor.
pub fn one_actor_per_call_test() {
  let calls = registry()
  let replies = process.new_subject()
  let member = cluster.member("call-one", "support", 0, cluster.start_of_time)
  let assert Ok(first) = calls.join(calls, member, False, replies)
  let assert Ok(again) = calls.join(calls, member, True, replies)
  assert first == again
  assert calls.count(calls) == 1

  let other = cluster.member("call-two", "support", 0, cluster.start_of_time)
  let assert Ok(second) = calls.join(calls, other, False, replies)
  assert second != first
  assert calls.count(calls) == 2
}

/// Only a caller who joined has an actor to ring for them.
pub fn a_ring_needs_a_caller_who_joined_test() {
  let calls = registry()
  let request =
    types.OfferRequest(
      member: cluster.member("nobody", "support", 0, cluster.start_of_time),
      id: types.OfferId(call_id: "nobody", serial: reference.new()),
      agents: ["ann"],
      settings: types.OfferSettings(
        ring_timeout_s: 15,
        cid_prefix: None,
        record: False,
        outbound_caller_id_name: None,
        outbound_caller_id_number: None,
        hold_media: None,
      ),
      reply_to: process.new_subject(),
      devices: None,
      deadline_ms: None,
    )
  let assert Error(_) = calls.ring(calls, request)
  assert calls.count(calls) == 0
}

/// An actor that ends is forgotten, and the next caller of that call gets a
/// new one -- even when its end has not reached the registry yet.
pub fn an_ended_actor_is_never_handed_out_test() {
  let calls = registry()
  let replies = process.new_subject()
  let member = cluster.member("call-one", "support", 0, cluster.start_of_time)
  let assert Ok(first) = calls.join(calls, member, False, replies)
  process.kill(first)
  let assert Ok(second) = calls.join(calls, member, False, replies)
  assert second != first
  assert process.is_alive(second)
}

/// The call's new actor after the old one's end reached the registry late
/// is not forgotten when it does: the second caller's join finds it.
pub fn a_late_end_does_not_forget_the_new_actor_test() {
  let calls = registry()
  let replies = process.new_subject()
  let member = cluster.member("call-one", "support", 0, cluster.start_of_time)
  let assert Ok(first) = calls.join(calls, member, False, replies)
  process.kill(first)
  let assert Ok(second) = calls.join(calls, member, True, replies)
  let assert Ok(third) = calls.join(calls, member, True, replies)
  assert second == third
  assert calls.count(calls) == 1
}

/// Every crash of a call's actor counts against the call: the next actor
/// is started knowing how many, and so quarantined from
/// `actor.quarantine_after` on. From `refuse_after` on none is started.
pub fn a_call_that_keeps_crashing_its_actor_test() {
  let strikes = process.new_subject()
  let calls = registry_telling(strikes)
  let replies = process.new_subject()
  let member = cluster.member("call-one", "support", 0, cluster.start_of_time)
  let started =
    list.map(list.repeat(Nil, calls.refuse_after), fn(_) {
      let assert Ok(pid) = calls.join(calls, member, True, replies)
      let assert Ok(count) = process.receive(strikes, 1000)
      process.kill(pid)
      // The end reaches the registry before the next join: a kill is a
      // signal, and the registry's monitor hears it on its own time.
      process.sleep(20)
      let _ = calls.count(calls)
      count
    })
  assert started == [0, 1, 2, 3, 4, 5]
  let assert Error(_) = calls.join(calls, member, True, replies)

  // Another call of the account is nothing to do with it.
  let other = cluster.member("call-two", "support", 0, cluster.start_of_time)
  let assert Ok(_) = calls.join(calls, other, False, replies)
  assert process.receive(strikes, 1000) == Ok(0)
}

/// An actor that ends of its own accord is no crash.
pub fn an_actor_that_ends_is_no_strike_test() {
  let strikes = process.new_subject()
  let calls = registry_telling(strikes)
  let replies = process.new_subject()
  let member = cluster.member("call-one", "support", 0, cluster.start_of_time)
  let assert Ok(pid) = calls.join(calls, member, False, replies)
  let assert Ok(0) = process.receive(strikes, 1000)
  // A caller who hangs up while waiting ends their actor.
  calls.tell(
    calls,
    member,
    actor.Heard(
      doc.object([
        #("Event-Category", doc.String("call_event")),
        #("Event-Name", doc.String("CHANNEL_DESTROY")),
        #("Call-ID", doc.String("call-one")),
      ]),
    ),
  )
  process.sleep(50)
  assert !process.is_alive(pid)
  let _ = calls.count(calls)
  let assert Ok(_) = calls.join(calls, member, False, replies)
  assert process.receive(strikes, 1000) == Ok(0)
}

/// A shard handed over waits for its calls to be steady: callers who are
/// only waiting are, at once.
pub fn waiting_callers_are_steady_at_once_test() {
  let calls = registry()
  let replies = process.new_subject()
  let one = cluster.member("call-one", "support", 0, cluster.start_of_time)
  let two = cluster.member("call-two", "support", 0, cluster.start_of_time)
  let assert Ok(_) = calls.join(calls, one, False, replies)
  let assert Ok(_) = calls.join(calls, two, False, replies)
  assert calls.quiesce_of(calls, 1000) == 0
  // A shard with no registry running has nothing to wait for.
  assert calls.quiesce(9999, 1000) == 0
}

/// Step 4.1: When a call actor's publisher barrier cancels or the actor is
/// fenced/revoked during quiesce, `calls.quiesce_of` wakes promptly instead of
/// hanging until `within_ms` and reports the call as unsteady.
pub fn quiesce_wakes_promptly_on_cancelled_barrier_and_fencing_test() {
  // 1. Barrier cancels -> quiesce wakes immediately and reports 1 unsteady.
  let cancelled_io =
    actor.Io(..io(), once_sent: fn(_call_id, _token, then) {
      then(publishers.Cancelled("revoked"))
    })
  let assert Ok(started_cancel) =
    calls.start_registry(None, fn(account_id, call_id, count) {
      case actor.start(cancelled_io, account_id, call_id, count) {
        Ok(started) -> {
          process.unlink(started.pid)
          Ok(started)
        }
        Error(_) -> Error("could not start")
      }
    })
  let replies = process.new_subject()
  let one = cluster.member("call-cancel", "support", 0, cluster.start_of_time)
  let assert Ok(_) = calls.join(started_cancel.data, one, False, replies)
  let t0 = monotonic_ms()
  assert calls.quiesce_of(started_cancel.data, 3000) == 1
  assert monotonic_ms() - t0 < 500

  // 2. Ownership revoked before Steady -> actor fences and cancels waiter promptly.
  let shard_id = 1509
  let tree = process.spawn_unlinked(fn() { process.sleep_forever() })
  let actor_pid = process.spawn_unlinked(fn() { process.sleep_forever() })
  let assert option.Some(token) =
    ownership.confirm(shard_id, tree, actor_pid, None, monotonic_ms())
  let fenced_io = actor.Io(..io(), capture_token: fn(_since) { token })
  let assert Ok(started_fenced) =
    calls.start_registry(None, fn(account_id, call_id, count) {
      case actor.start(fenced_io, account_id, call_id, count) {
        Ok(started) -> {
          process.unlink(started.pid)
          Ok(started)
        }
        Error(_) -> Error("could not start")
      }
    })
  let two = cluster.member("call-fence", "support", 0, cluster.start_of_time)
  let assert Ok(_) = calls.join(started_fenced.data, two, False, replies)
  ownership.revoke(token)
  let t1 = monotonic_ms()
  assert calls.quiesce_of(started_fenced.data, 3000) == 1
  assert monotonic_ms() - t1 < 500

  process.kill(tree)
  process.kill(actor_pid)
}

/// Recheck Finding 2: one actor replying `Delivered` and exiting MUST NOT
/// decrement another actor's handover wait, an actor exiting before a delayed
/// publisher reply is counted once as unsteady, and failed actor discovery
/// surfaces as `Error(_)` instead of `Ok(0)`.
pub fn recheck_finding_2_quiesce_tracks_each_actor_once_and_surfaces_discovery_error_test() {
  // 1. Actor A replies Delivered and exits immediately; Actor B replies after
  //    120 ms. With a 500 ms budget, quiesce MUST wait for B (>= 100 ms) and
  //    return Ok(0), never returning early with unsteady=1.
  let b_done_at = process.new_subject()
  let spawn_pair_actor = fn(call_id: String) {
    let ready = process.new_subject()
    let pid =
      process.spawn_unlinked(fn() {
        let sub = process.new_subject()
        process.send(ready, sub)
        case wait_for_steady_tracked(sub) {
          Ok(#(ref, done)) ->
            case call_id {
              "actor-a" -> {
                process.send(
                  done,
                  actor.SteadyReply(
                    ref: ref,
                    pid: process.self(),
                    result: publishers.Delivered,
                  ),
                )
                // Exit immediately right after replying!
                Nil
              }
              _ -> {
                process.sleep(120)
                process.send(
                  done,
                  actor.SteadyReply(
                    ref: ref,
                    pid: process.self(),
                    result: publishers.Delivered,
                  ),
                )
                process.send(b_done_at, monotonic_ms())
                process.sleep(200)
              }
            }
          Error(Nil) -> Nil
        }
      })
    let assert Ok(sub) = process.receive(ready, 1000)
    Ok(otp.Started(pid: pid, data: sub))
  }
  let assert Ok(reg1) =
    calls.start_registry(None, fn(_acct, call_id, _count) {
      spawn_pair_actor(call_id)
    })
  let replies = process.new_subject()
  let ma = cluster.member("actor-a", "support", 0, cluster.start_of_time)
  let mb = cluster.member("actor-b", "support", 0, cluster.start_of_time)
  let assert Ok(_) = calls.join(reg1.data, ma, False, replies)
  let assert Ok(_) = calls.join(reg1.data, mb, False, replies)
  let t0 = monotonic_ms()
  assert calls.quiesce_of_result(reg1.data, 500) == Ok(0)
  let elapsed = monotonic_ms() - t0
  assert elapsed >= 100
  let assert Ok(_) = process.receive(b_done_at, 500)

  // 2. Actor A exits BEFORE its delayed publisher reply arrives; Actor B
  //    replies after 100 ms. Quiesce MUST wait for B and report Ok(1) (only A).
  let spawn_exit_then_reply = fn(call_id: String) {
    let ready = process.new_subject()
    let pid =
      process.spawn_unlinked(fn() {
        let sub = process.new_subject()
        process.send(ready, sub)
        case wait_for_steady_tracked(sub) {
          Ok(#(ref, done)) ->
            case call_id {
              "actor-exit-first" -> {
                let my_pid = process.self()
                // Spawn delayed publisher reply AFTER actor exits!
                let _ =
                  process.spawn_unlinked(fn() {
                    process.sleep(20)
                    process.send(
                      done,
                      actor.SteadyReply(
                        ref: ref,
                        pid: my_pid,
                        result: publishers.Delivered,
                      ),
                    )
                  })
                Nil
              }
              _ -> {
                process.sleep(100)
                process.send(
                  done,
                  actor.SteadyReply(
                    ref: ref,
                    pid: process.self(),
                    result: publishers.Delivered,
                  ),
                )
                process.sleep(100)
              }
            }
          Error(Nil) -> Nil
        }
      })
    let assert Ok(sub) = process.receive(ready, 1000)
    Ok(otp.Started(pid: pid, data: sub))
  }
  let assert Ok(reg2) =
    calls.start_registry(None, fn(_acct, call_id, _count) {
      spawn_exit_then_reply(call_id)
    })
  let mx =
    cluster.member("actor-exit-first", "support", 0, cluster.start_of_time)
  let my = cluster.member("actor-steady-b", "support", 0, cluster.start_of_time)
  let assert Ok(_) = calls.join(reg2.data, mx, False, replies)
  let assert Ok(_) = calls.join(reg2.data, my, False, replies)
  let t1 = monotonic_ms()
  assert calls.quiesce_of_result(reg2.data, 500) == Ok(1)
  assert monotonic_ms() - t1 >= 80

  // 3. Dead/failed registry discovery MUST surface Error(_) (and quiesce_of == 1).
  process.unlink(reg2.pid)
  process.kill(reg2.pid)
  process.sleep(20)
  assert result.is_error(calls.quiesce_of_result(reg2.data, 200))
  assert calls.quiesce_of(reg2.data, 200) == 1
}

fn wait_for_steady_tracked(
  sub: process.Subject(actor.Message),
) -> Result(#(reference.Reference, process.Subject(actor.SteadyReply)), Nil) {
  case process.receive(sub, 2000) {
    Ok(actor.SteadyTracked(ref, done)) -> Ok(#(ref, done))
    Ok(_) -> wait_for_steady_tracked(sub)
    Error(Nil) -> Error(Nil)
  }
}

@external(erlang, "callcenter_ffi", "monotonic_ms")
fn monotonic_ms() -> Int
