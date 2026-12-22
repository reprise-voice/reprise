//// Step 5.3 tests for `callcenter/call/survey_limiter`:
//// - concurrency bounding at 8, 16, and 32 permits vs unbounded (0),
//// - round-robin fairness across accounts,
//// - automatic permit release on worker crash/exit,
//// - cancellation of obsolete work (explicit cancel and dead owner),
//// - queue wait time counted inside recovery deadlines.

import callcenter/call/survey_limiter
import gleam/erlang/process.{type Subject}
import gleam/erlang/reference
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/result
import kazoo/util

@external(erlang, "callcenter_ffi", "monotonic_ms")
fn monotonic_ms() -> Int

type PeakMsg {
  Enter(reply: Subject(Int))
  Leave
  Max(reply: Subject(Int))
}

fn peak_tracker() -> Subject(PeakMsg) {
  let assert Ok(started) =
    actor.new(#(0, 0))
    |> actor.on_message(fn(state, msg) {
      let #(cur, peak) = state
      case msg {
        Enter(reply) -> {
          let next = cur + 1
          let next_peak = int.max(peak, next)
          process.send(reply, next)
          actor.continue(#(next, next_peak))
        }
        Leave -> actor.continue(#(int.max(0, cur - 1), peak))
        Max(reply) -> {
          process.send(reply, peak)
          actor.continue(state)
        }
      }
    })
    |> actor.start
  started.data
}

fn measure_peak(permits: Int, jobs: Int) -> Int {
  let assert Ok(started) = survey_limiter.start(None, permits, monotonic_ms)
  let limiter = started.data
  let tracker = peak_tracker()
  let done = process.new_subject()
  let owner = process.self()
  let deadline = monotonic_ms() + 10_000

  int.range(from: 0, to: jobs, with: Nil, run: fn(_, i) {
    let acct = "acct-" <> int.to_string(i % 4)
    let _ =
      process.spawn_unlinked(fn() {
        let res =
          survey_limiter.run_on(
            limiter,
            acct,
            owner,
            deadline,
            monotonic_ms,
            fn() {
              let _ = process.call(tracker, 1000, Enter)
              process.sleep(15)
              process.send(tracker, Leave)
              i
            },
          )
        process.send(done, res)
      })
    Nil
  })

  int.range(from: 0, to: jobs, with: Nil, run: fn(_, _) {
    let assert Ok(Ok(_)) = process.receive(done, 5000)
    Nil
  })
  let peak = process.call(tracker, 1000, Max)
  let assert Ok(stats) = survey_limiter.stats(limiter)
  assert stats.in_flight == 0
  assert stats.queued == 0
  survey_limiter.stop(limiter)
  peak
}

/// Compare 8, 16, and 32 permits against unbounded (0): each bounded cap
/// strictly enforces peak concurrency while completing every survey cleanly.
pub fn permits_bound_concurrency_at_8_16_32_vs_unbounded_test() {
  let peak_8 = measure_peak(8, 48)
  let peak_16 = measure_peak(16, 48)
  let peak_32 = measure_peak(32, 48)
  let peak_unbounded = measure_peak(0, 48)

  assert peak_8 <= 8
  assert peak_8 >= 1
  assert peak_16 <= 16
  assert peak_16 > 8
  assert peak_32 <= 32
  assert peak_32 > 16
  assert peak_unbounded > 32
}

/// Round-robin fairness across accounts: a quiet account arriving behind a
/// burst of queued surveys for a busy account is served interleaved, not
/// starved behind the busy account's backlog.
pub fn round_robin_fairness_across_accounts_test() {
  let assert Ok(started) = survey_limiter.start(None, 1, monotonic_ms)
  let limiter = started.data
  let owner = process.self()
  let deadline = monotonic_ms() + 10_000

  // Occupy the sole permit with a gated holder.
  let gate_entered = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let _ =
        survey_limiter.run_on(
          limiter,
          "blocker",
          owner,
          deadline,
          monotonic_ms,
          fn() {
            let release_gate = process.new_subject()
            process.send(gate_entered, release_gate)
            let _ = process.receive(release_gate, 5000)
            Nil
          },
        )
      Nil
    })
  let assert Ok(release_gate) = process.receive(gate_entered, 2000)

  // Queue 6 surveys for busy account A in deterministic order, then 2 for quiet account B.
  let order = process.new_subject()
  let enqueue_job = fn(acct: String, label: String, expected_queued: Int) {
    let _ =
      process.spawn_unlinked(fn() {
        let _ =
          survey_limiter.run_on(
            limiter,
            acct,
            owner,
            deadline,
            monotonic_ms,
            fn() {
              process.send(order, label)
              process.sleep(5)
            },
          )
        Nil
      })
    wait_queued(limiter, expected_queued, 100)
  }
  enqueue_job("acct-busy", "a1", 1)
  enqueue_job("acct-busy", "a2", 2)
  enqueue_job("acct-busy", "a3", 3)
  enqueue_job("acct-busy", "a4", 4)
  enqueue_job("acct-busy", "a5", 5)
  enqueue_job("acct-busy", "a6", 6)
  enqueue_job("acct-quiet", "b1", 7)
  enqueue_job("acct-quiet", "b2", 8)

  // Release the blocker and collect execution order.
  process.send(release_gate, Nil)
  let executed =
    int.range(from: 0, to: 8, with: [], run: fn(acc, _) {
      let assert Ok(label) = process.receive(order, 2000)
      [label, ..acc]
    })
    |> list.reverse

  // Round-robin alternates busy and quiet: a1, b1, a2, b2, a3..a6!
  // Quiet account B's first survey must run within the first 2 slots, and both
  // of B's surveys must complete before A's backlog finishes.
  assert list.take(executed, 4) == ["a1", "b1", "a2", "b2"]
  survey_limiter.stop(limiter)
}

/// A crashing survey worker releases its permit automatically via monitor so
/// queued work proceeds immediately with zero permit leaks.
pub fn crashing_worker_releases_permit_immediately_test() {
  let assert Ok(started) = survey_limiter.start(None, 1, monotonic_ms)
  let limiter = started.data
  let owner = process.self()
  let deadline = monotonic_ms() + 10_000

  let entered = process.new_subject()
  let crasher =
    process.spawn_unlinked(fn() {
      let _ =
        survey_limiter.run_on(
          limiter,
          "acct-1",
          owner,
          deadline,
          monotonic_ms,
          fn() {
            process.send(entered, Nil)
            process.sleep(5000)
          },
        )
      Nil
    })
  let assert Ok(Nil) = process.receive(entered, 2000)

  // Queue a second survey behind the crasher.
  let done = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let res =
        survey_limiter.run_on(
          limiter,
          "acct-2",
          owner,
          deadline,
          monotonic_ms,
          fn() { "recovered" },
        )
      process.send(done, res)
    })
  wait_queued(limiter, 1, 100)

  // Kill the active holder; monitor releases permit and waiter runs!
  process.kill(crasher)
  let assert Ok(Ok("recovered")) = process.receive(done, 2000)
  let assert Ok(stats) = survey_limiter.stats(limiter)
  assert stats.in_flight == 0
  assert stats.queued == 0
  survey_limiter.stop(limiter)
}

/// Obsolete work is cancelled before executing: explicit cancel, dead owner,
/// and recovery deadline expiry (including queue wait time) all skip `work()`.
pub fn obsolete_and_expired_queued_surveys_are_cancelled_without_running_test() {
  let assert Ok(started) = survey_limiter.start(None, 1, monotonic_ms)
  let limiter = started.data
  let owner = process.self()
  let long_deadline = monotonic_ms() + 10_000

  // Hold the single permit.
  let entered = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let _ =
        survey_limiter.run_on(
          limiter,
          "blocker",
          owner,
          long_deadline,
          monotonic_ms,
          fn() {
            let release_gate = process.new_subject()
            process.send(entered, release_gate)
            let _ = process.receive(release_gate, 5000)
            Nil
          },
        )
      Nil
    })
  let assert Ok(release_gate) = process.receive(entered, 2000)

  let ran = process.new_subject()

  // 1. Explicitly cancelled queued ticket never runs `work()`.
  let ticket_cancel = reference.new()
  let cancel_res = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let res =
        survey_limiter.run_with_ticket(
          limiter,
          ticket_cancel,
          "acct-cancel",
          owner,
          long_deadline,
          monotonic_ms,
          fn() {
            process.send(ran, "cancelled-should-not-run")
            Nil
          },
        )
      process.send(cancel_res, res)
    })
  wait_queued(limiter, 1, 100)
  survey_limiter.cancel(limiter, ticket_cancel)
  let assert Ok(Error("cancelled")) = process.receive(cancel_res, 2000)

  // 2. Short recovery deadline expires while waiting in queue (queue time is
  //    included in the recovery deadline) and never runs `work()`.
  let timeout_res = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let short_deadline = monotonic_ms() + 40
      let res =
        survey_limiter.run_on(
          limiter,
          "acct-timeout",
          owner,
          short_deadline,
          monotonic_ms,
          fn() {
            process.send(ran, "timed-out-should-not-run")
            Nil
          },
        )
      process.send(timeout_res, res)
    })
  let assert Ok(Error("survey_queue_timeout")) =
    process.receive(timeout_res, 2000)

  // 3. Dead owner: waiter is discarded when permit frees up without running `work()`.
  let short_owner = process.spawn_unlinked(fn() { process.sleep(5000) })
  let dead_owner_res = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let res =
        survey_limiter.run_on(
          limiter,
          "acct-dead-owner",
          short_owner,
          long_deadline,
          monotonic_ms,
          fn() {
            process.send(ran, "dead-owner-should-not-run")
            Nil
          },
        )
      process.send(dead_owner_res, res)
    })
  wait_queued(limiter, 1, 100)
  process.kill(short_owner)
  process.sleep(20)

  // Release blocker -> dead-owner waiter gets cancelled, none of the 3 ran!
  process.send(release_gate, Nil)
  let assert Ok(Error("survey_obsolete")) =
    process.receive(dead_owner_res, 2000)
  assert process.receive(ran, 50) == Error(Nil)

  let assert Ok(stats) = survey_limiter.stats(limiter)
  assert stats.in_flight == 0
  assert stats.queued == 0
  survey_limiter.stop(limiter)
}

/// Finding B regression: cancelling an ACTIVE ticket does NOT free its permit
/// while the worker is still running, so real simultaneous concurrency inside
/// `work()` never exceeds `max_permits` (1).
pub fn cancelling_active_ticket_retains_permit_until_worker_finishes_test() {
  let assert Ok(started) = survey_limiter.start(None, 1, monotonic_ms)
  let limiter = started.data
  let tracker = peak_tracker()
  let owner = process.self()
  let deadline = monotonic_ms() + 10_000

  let active_ticket = reference.new()
  let entered = process.new_subject()
  let first_done = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let res =
        survey_limiter.run_with_ticket(
          limiter,
          active_ticket,
          "acct-1",
          owner,
          deadline,
          monotonic_ms,
          fn() {
            let _ = process.call(tracker, 1000, Enter)
            let gate = process.new_subject()
            process.send(entered, gate)
            let _ = process.receive(gate, 5000)
            process.send(tracker, Leave)
            "first"
          },
        )
      process.send(first_done, res)
    })
  let assert Ok(release_first) = process.receive(entered, 2000)

  // Queue a second job while job 1 is active.
  let second_entered = process.new_subject()
  let second_done = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let res =
        survey_limiter.run_on(
          limiter,
          "acct-2",
          owner,
          deadline,
          monotonic_ms,
          fn() {
            let _ = process.call(tracker, 1000, Enter)
            process.send(second_entered, Nil)
            process.sleep(20)
            process.send(tracker, Leave)
            "second"
          },
        )
      process.send(second_done, res)
    })
  wait_queued(limiter, 1, 100)

  // Cancel the ACTIVE ticket: permit MUST remain held until worker 1 finishes!
  survey_limiter.cancel(limiter, active_ticket)
  assert process.receive(second_entered, 80) == Error(Nil)
  let assert Ok(st_mid) = survey_limiter.stats(limiter)
  assert st_mid.in_flight == 1
  assert st_mid.queued == 1

  // Once worker 1 finishes and releases, worker 2 runs and peak concurrency stays 1!
  process.send(release_first, Nil)
  let assert Ok(Ok("first")) = process.receive(first_done, 2000)
  let assert Ok(Ok("second")) = process.receive(second_done, 2000)
  assert process.call(tracker, 1000, Max) == 1
  survey_limiter.stop(limiter)
}

/// Recheck Finding 8: killing and restarting a named survey limiter while a
/// worker is still active recovers that active permit BEFORE granting any
/// replacement, so real concurrency never exceeds `max_permits`. During the
/// registration gap while the named limiter is absent, `run_if_started_named`
/// waits / fails closed rather than bypassing limits.
pub fn recheck_finding_8_restarted_limiter_preserves_active_permits_and_blocks_gap_test() {
  let lname = util.name("callcenter_recheck_f8_survey_limiter")
  let assert Ok(l1) = survey_limiter.start(Some(lname), 1, monotonic_ms)
  process.unlink(l1.pid)
  let tracker = peak_tracker()
  let owner = process.self()
  let long_deadline = monotonic_ms() + 10_000

  let first_entered = process.new_subject()
  let first_done = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let res =
        survey_limiter.run_if_started_named(
          lname,
          reference.new(),
          "acct-1",
          owner,
          long_deadline,
          monotonic_ms,
          fn() {
            let _ = process.call(tracker, 1000, Enter)
            let gate = process.new_subject()
            process.send(first_entered, gate)
            let _ = process.receive(gate, 5000)
            process.send(tracker, Leave)
            "first"
          },
        )
      process.send(first_done, res)
    })
  let assert Ok(release_first) = process.receive(first_entered, 2000)

  // Kill limiter abruptly while worker 1 is still active inside work()!
  process.kill(l1.pid)
  process.sleep(30)

  // During registration gap (no registered limiter), short-deadline caller MUST
  // fail closed (`survey_limiter_unavailable`) instead of running unbounded!
  let gap_res =
    survey_limiter.run_if_started_named(
      lname,
      reference.new(),
      "acct-gap",
      owner,
      monotonic_ms() + 30,
      monotonic_ms,
      fn() {
        let _ = process.call(tracker, 1000, Enter)
        process.send(tracker, Leave)
        "gap-should-not-run"
      },
    )
  assert gap_res == Error("survey_limiter_unavailable")

  // Restart named limiter: it MUST recover worker 1's active permit!
  let assert Ok(l2) = survey_limiter.start(Some(lname), 1, monotonic_ms)
  process.unlink(l2.pid)
  let assert Ok(st_recovered) = survey_limiter.stats(l2.data)
  assert st_recovered.in_flight == 1

  // Submit worker 2: MUST stay queued until worker 1 finishes!
  let second_entered = process.new_subject()
  let second_done = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let res =
        survey_limiter.run_if_started_named(
          lname,
          reference.new(),
          "acct-2",
          owner,
          long_deadline,
          monotonic_ms,
          fn() {
            let _ = process.call(tracker, 1000, Enter)
            process.send(second_entered, Nil)
            process.sleep(20)
            process.send(tracker, Leave)
            "second"
          },
        )
      process.send(second_done, res)
    })
  wait_queued(l2.data, 1, 100)
  assert process.receive(second_entered, 80) == Error(Nil)

  // Release worker 1 -> worker 2 runs, peak concurrency stayed strictly 1!
  process.send(release_first, Nil)
  let assert Ok(Ok("first")) = process.receive(first_done, 2000)
  let assert Ok(Ok("second")) = process.receive(second_done, 2000)
  assert process.call(tracker, 1000, Max) == 1
  survey_limiter.stop(l2.data)
}

fn wait_queued(
  limiter: Subject(survey_limiter.Message),
  target: Int,
  tries: Int,
) -> Nil {
  case tries <= 0 {
    True -> Nil
    False ->
      case survey_limiter.stats(limiter) |> result.map(fn(s) { s.queued }) {
        Ok(q) if q >= target -> Nil
        _ -> {
          process.sleep(5)
          wait_queued(limiter, target, tries - 1)
        }
      }
  }
}
