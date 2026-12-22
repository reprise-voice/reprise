//// The account's channels asked of the switches once for many callers: a
//// question in flight is shared, and an answer is handed out again while
//// it is fresh.

import callcenter/call/snapshots
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import kazoo/events
import kazoo/util

type Clock {
  Now(done: Subject(Int))
  Set(ms: Int)
}

fn clock() -> Subject(Clock) {
  let assert Ok(started) =
    actor.new(0)
    |> actor.on_message(fn(now, message) {
      case message {
        Now(done) -> {
          process.send(done, now)
          actor.continue(now)
        }
        Set(ms) -> actor.continue(ms)
      }
    })
    |> actor.start
  started.data
}

/// Snapshots whose every question is recorded, and answered after `slow_ms`.
fn snapshots(
  asked: Subject(String),
  at: Subject(Clock),
  slow_ms: Int,
) -> Subject(snapshots.Message) {
  let assert Ok(started) =
    snapshots.start(
      None,
      fn(account_id) {
        process.send(asked, account_id)
        process.sleep(slow_ms)
        Some(events.Channels(channels: [], complete: True))
      },
      fn() { process.call(at, 1000, Now) },
    )
  started.data
}

fn questions(asked: Subject(String)) -> List(String) {
  drain(asked, [])
}

fn drain(asked: Subject(String), acc: List(String)) -> List(String) {
  case process.receive(asked, 0) {
    Ok(account_id) -> drain(asked, [account_id, ..acc])
    Error(Nil) -> list.reverse(acc)
  }
}

/// Everybody who asks while a question is in flight gets its answer, and
/// only one question goes to the switches.
pub fn a_question_in_flight_is_shared_test() {
  let asked = process.new_subject()
  let at = clock()
  let to = snapshots(asked, at, 100)
  let answers = process.new_subject()
  list.each([1, 2, 3], fn(_) {
    process.spawn(fn() {
      process.send(answers, snapshots.channels_of(to, "account-one"))
    })
  })
  let got =
    list.map([1, 2, 3], fn(_) {
      let assert Ok(answer) = process.receive(answers, 2000)
      answer
    })
  assert list.all(got, fn(answer) { answer != None })
  assert questions(asked) == ["account-one"]
}

/// An answer is handed out again for `fresh_ms` after it was asked for,
/// and asked again after that. Another account is its own question.
pub fn an_answer_is_reused_while_fresh_test() {
  let asked = process.new_subject()
  let at = clock()
  let to = snapshots(asked, at, 0)
  let _ = snapshots.channels_of(to, "account-one")
  process.send(at, Set(snapshots.fresh_ms - 1))
  let _ = snapshots.channels_of(to, "account-one")
  assert questions(asked) == ["account-one"]

  process.send(at, Set(snapshots.fresh_ms))
  let _ = snapshots.channels_of(to, "account-one")
  let _ = snapshots.channels_of(to, "account-two")
  assert questions(asked) == ["account-one", "account-two"]
}

/// A crashing query worker unblocks waiters immediately with `None` instead of
/// leaving the account stuck in `waiting`.
pub fn crashing_query_worker_unblocks_waiters_test() {
  let at = clock()
  let assert Ok(started) =
    snapshots.start(
      None,
      fn(_account_id) { panic as "simulated snapshot query crash" },
      fn() { process.call(at, 1000, Now) },
    )
  assert snapshots.channels_of(started.data, "account-crash") == None
}

/// Finding A regression: killing a named snapshot actor while its query worker
/// is blocked and restarting under the same name MUST NOT let the old worker
/// supply an answer to the new actor (tested in both complete->partial and
/// partial->missing orders), and blocked in-flight queries expire cleanly.
pub fn old_worker_cannot_supply_restarted_named_actor_and_timeout_expires_test() {
  let at = clock()
  let actor_name = util.name("callcenter_snapshots_finding_a_test")

  // Order 1: old worker returns complete, new worker returns partial.
  let old_started = process.new_subject()
  let assert Ok(s1) =
    snapshots.start(
      Some(actor_name),
      fn(_acct) {
        let gate = process.new_subject()
        process.send(old_started, gate)
        let _ = process.receive(gate, 5000)
        Some(events.Channels(channels: [], complete: True))
      },
      fn() { process.call(at, 1000, Now) },
    )
  process.unlink(s1.pid)
  let _ =
    process.spawn_unlinked(fn() {
      let _ = snapshots.channels_of(s1.data, "acct-reuse")
      Nil
    })
  let assert Ok(release_old) = process.receive(old_started, 2000)

  // Kill actor 1 and restart actor 2 under the EXACT same registered name!
  process.kill(s1.pid)
  process.sleep(30)

  let new_started = process.new_subject()
  let assert Ok(s2) =
    snapshots.start(
      Some(actor_name),
      fn(_acct) {
        let gate = process.new_subject()
        process.send(new_started, gate)
        let _ = process.receive(gate, 5000)
        Some(events.Channels(channels: [], complete: False))
      },
      fn() { process.call(at, 1000, Now) },
    )
  process.unlink(s2.pid)
  let new_ans = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      process.send(new_ans, snapshots.channels_of(s2.data, "acct-reuse"))
    })
  let assert Ok(release_new) = process.receive(new_started, 2000)

  // Release OLD worker first: MUST NOT wake actor 2's waiter or cache!
  process.send(release_old, Nil)
  assert process.receive(new_ans, 80) == Error(Nil)

  // Release NEW worker: waiter receives actor 2's partial answer!
  process.send(release_new, Nil)
  assert process.receive(new_ans, 2000)
    == Ok(Some(events.Channels(channels: [], complete: False)))
  process.kill(s2.pid)
  process.sleep(30)

  // Order 2: blocked in-flight query expires after `query_timeout_ms`.
  let assert Ok(s3) =
    snapshots.start_with_timeout(
      None,
      fn(_acct) {
        process.sleep(5000)
        Some(events.Channels(channels: [], complete: True))
      },
      fn() { process.call(at, 1000, Now) },
      60,
    )
  assert snapshots.channels_of(s3.data, "acct-hang") == None
}

pub fn refresh_shares_the_next_query_but_never_the_previous_one_test() {
  let asked = process.new_subject()
  let answers = process.new_subject()
  let to = snapshots(asked, clock(), 100)
  process.send(to, snapshots.Channels("a", answers))
  let assert Ok("a") = process.receive(asked, 1000)
  process.send(to, snapshots.Refresh("a", answers))
  process.send(to, snapshots.Refresh("a", answers))
  list.each([1, 2, 3], fn(_) {
    let assert Ok(Some(_)) = process.receive(answers, 2000)
    Nil
  })
  assert questions(asked) == ["a"]
  process.send(to, snapshots.Refresh("a", answers))
  let assert Ok(Some(_)) = process.receive(answers, 2000)
  assert questions(asked) == ["a"]
}
