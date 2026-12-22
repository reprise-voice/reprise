//// The node's call publishers: every call's work runs on the one publisher
//// its call id hashes to, in the order it was handed over, and a pool holds
//// one channel per publisher however many calls publish through it.
////
//// The work handed over here is a fake publish -- a function that says
//// which call, which message and which process ran it -- and the pool's
//// `Io` records who asks for a channel instead of asking a broker.

import callcenter/call/publishers
import callcenter/ownership
import callcenter/stall
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import gleam/set
import kazoo/doc
import kazoo/testing/fake
import kazoo/util
import support/flag

/// A pool of `count` under a prefix of the test's own, whose publishers
/// tell `channels` when they ask for their channel.
fn pool(
  label: String,
  count: Int,
  channels: Subject(Pid),
) -> #(publishers.Pool, actor.Started(supervisor.Supervisor)) {
  let pool =
    publishers.Pool(
      prefix: "callcenter_test_publishers_" <> label <> "_",
      count: count,
    )
  let assert Ok(started) =
    publishers.start(
      pool,
      publishers.simple_io(
        channel: fn() {
          process.send(channels, process.self())
          True
        },
        fresh: fn(_handed_at) { True },
      ),
    )
  #(pool, started)
}

/// The pool's supervisor and every publisher under it gone, without the
/// test going with them.
fn stop(started: actor.Started(supervisor.Supervisor)) -> Nil {
  process.unlink(started.pid)
  process.kill(started.pid)
}

fn publisher_pids(pool: publishers.Pool) -> List(Pid) {
  int.range(from: 0, to: pool.count, with: [], run: fn(pids, index) {
    let assert Ok(pid) = process.named(publishers.name(pool, index))
    [pid, ..pids]
  })
  |> list.reverse
}

fn call_ids(count: Int) -> List(String) {
  int.range(from: 0, to: count, with: [], run: fn(ids, n) {
    ["call-" <> int.to_string(n), ..ids]
  })
  |> list.reverse
}

/// One call's actor, as far as the pool can tell: a process of its own that
/// hands its call's work over in order, a fake publish each.
fn actor_publishing(
  pool: publishers.Pool,
  call_id: String,
  messages: Int,
  published: Subject(#(String, Int, Pid)),
  actors: Subject(Pid),
) -> Nil {
  let _ =
    process.spawn(fn() {
      process.send(actors, process.self())
      int.range(from: 0, to: messages, with: Nil, run: fn(_, n) {
        publishers.send(pool, call_id, 0, fn() {
          process.send(published, #(call_id, n, process.self()))
        })
      })
    })
  Nil
}

fn receive_all(subject: Subject(a), count: Int, acc: List(a)) -> List(a) {
  case count {
    0 -> list.reverse(acc)
    _ -> {
      let assert Ok(one) = process.receive(subject, 2000)
      receive_all(subject, count - 1, [one, ..acc])
    }
  }
}

fn drain(subject: Subject(a), acc: List(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(one) -> drain(subject, [one, ..acc])
    Error(Nil) -> list.reverse(acc)
  }
}

// --- Order ---------------------------------------------------------------------

/// Thirty calls publishing at once through four publishers: each call's
/// messages run in the order its actor handed them over, all of them on the
/// one publisher its call id hashes to.
pub fn every_call_is_published_in_the_order_it_was_decided_test() {
  let channels = process.new_subject()
  let #(pool, started) = pool("order", 4, channels)
  let published = process.new_subject()
  let actors = process.new_subject()
  let calls = call_ids(30)
  list.each(calls, actor_publishing(pool, _, 20, published, actors))
  let records = receive_all(published, 30 * 20, [])
  let pids = publisher_pids(pool)

  list.each(calls, fn(call_id) {
    let own = list.filter(records, fn(record) { record.0 == call_id })
    assert list.map(own, fn(record) { record.1 })
      == int.range(from: 19, to: -1, with: [], run: list.prepend)
    let assert Ok(publisher) =
      list_at(pids, publishers.index(call_id, pool.count))
    assert list.all(own, fn(record) { record.2 == publisher })
  })
  stop(started)
}

// --- Channels ------------------------------------------------------------------

/// Two hundred calls through four publishers ask for four channels, one by
/// each publisher as it starts, and none by a call's actor: what the calls
/// published ran on the publishers and nowhere else.
pub fn a_pool_holds_one_channel_per_publisher_however_many_calls_test() {
  let channels = process.new_subject()
  let #(pool, started) = pool("channels", 4, channels)
  let published = process.new_subject()
  let actors = process.new_subject()
  list.each(call_ids(200), actor_publishing(pool, _, 3, published, actors))
  let records = receive_all(published, 200 * 3, [])
  let pids = set.from_list(publisher_pids(pool))
  let actor_pids = set.from_list(receive_all(actors, 200, []))

  let asked = drain(channels, [])
  assert list.length(asked) == 4
  assert set.from_list(asked) == pids
  assert set.is_disjoint(set.from_list(asked), actor_pids)
  assert set.from_list(list.map(records, fn(record) { record.2 })) == pids
  stop(started)
}

// --- What goes wrong -----------------------------------------------------------

/// A call's work that crashes is logged against the call, and the publisher
/// goes on to the work behind it, of the same call and of others, as the
/// same process.
pub fn a_crash_in_one_calls_work_loses_nothing_behind_it_test() {
  let channels = process.new_subject()
  let #(pool, started) = pool("crash", 1, channels)
  let published = process.new_subject()
  let assert [publisher] = publisher_pids(pool)
  publishers.send(pool, "call-a", 0, fn() { panic as "a publish that throws" })
  publishers.send(pool, "call-a", 0, fn() {
    process.send(published, #("call-a", process.self()))
  })
  publishers.send(pool, "call-b", 0, fn() {
    process.send(published, #("call-b", process.self()))
  })
  assert receive_all(published, 2, [])
    == [#("call-a", publisher), #("call-b", publisher)]
  assert process.named(publishers.name(pool, 0)) == Ok(publisher)
  stop(started)
}

/// Work for a publisher that is not running is dropped and logged, and the
/// actor handing it over goes on.
pub fn a_publisher_not_running_drops_the_work_test() {
  let pool =
    publishers.Pool(prefix: "callcenter_test_publishers_absent_", count: 2)
  let published = process.new_subject()
  publishers.send(pool, "call-a", 0, fn() { process.send(published, Nil) })
  assert process.receive(published, 100) == Error(Nil)
}

/// Work from an actor started before the node stood still is dropped when
/// its turn comes: the shard that started the actor may be another node's
/// by then, whose own actor has the caller (`callcenter/stall`). That goes
/// for work handed over after the stall too, by an actor that got past its
/// own fence before the node stopped and went on after. Work already going
/// out goes on, and work from an actor started after the stall goes out.
pub fn work_from_an_actor_older_than_a_stall_is_dropped_test() {
  let stalled = flag.new(None)
  let pool =
    publishers.Pool(prefix: "callcenter_test_publishers_fenced_", count: 1)
  let assert Ok(started) =
    publishers.start(
      pool,
      publishers.simple_io(channel: fn() { True }, fresh: fn(since) {
        case flag.get(stalled) {
          None -> True
          Some(at) -> since > at
        }
      }),
    )
  let ran = process.new_subject()
  let old = stall.now_ms()
  // The publisher is busy with this while the rest is handed over.
  publishers.send(pool, "call-a", old, fn() {
    process.sleep(200)
    process.send(ran, "going out")
  })
  publishers.send(pool, "call-a", old, fn() { process.send(ran, "before") })
  publishers.send(pool, "call-b", old, fn() { process.send(ran, "before") })
  process.sleep(5)
  flag.set(stalled, Some(stall.now_ms()))
  process.sleep(5)
  publishers.send(pool, "call-a", old, fn() { process.send(ran, "old after") })
  publishers.send(pool, "call-a", stall.now_ms(), fn() {
    process.send(ran, "new")
  })
  let heard = [process.receive(ran, 2000), process.receive(ran, 2000)]
  assert heard == [Ok("going out"), Ok("new")]
  assert process.receive(ran, 100) == Error(Nil)
  stop(started)
}

/// Without a pool on the node -- no broker, this suite -- an actor's work
/// is run where it is handed over.
pub fn a_node_without_a_pool_runs_the_work_in_place_test() {
  assert publishers.node_pool() == None
  let here = process.self()
  let ran = process.new_subject()
  publishers.of_call("call-a", 0)(fn() { process.send(ran, process.self()) })
  assert process.receive(ran, 0) == Ok(here)
}

// --- The pool's shape ----------------------------------------------------------

/// A call's publisher is the same for every message of the call, and one of
/// the pool's, whatever its size; a thousand calls use every publisher of
/// sixteen.
pub fn a_call_always_hashes_to_one_publisher_of_the_pool_test() {
  let calls = call_ids(1000)
  int.range(from: 1, to: 33, with: Nil, run: fn(_, count) {
    list.each(calls, fn(call_id) {
      let index = publishers.index(call_id, count)
      assert index >= 0 && index < count
      assert publishers.index(call_id, count) == index
    })
  })
  let used =
    list.map(calls, publishers.index(_, 16))
    |> set.from_list
  assert set.size(used) == 16
}

/// `call_publishers` is read from one to `most`: none set is the default,
/// nothing below one, nothing past the bound on registered names.
pub fn how_many_publishers_a_node_runs_test() {
  let cases = [
    #(None, publishers.default_count),
    #(Some(4), 4),
    #(Some(1), 1),
    #(Some(0), 1),
    #(Some(-3), 1),
    #(Some(publishers.most), publishers.most),
    #(Some(10_000), publishers.most),
  ]
  list.each(cases, fn(case_) {
    let #(configured, expected) = case_
    let f = fake.new()
    case configured {
      Some(count) -> fake.put_config(f, "call_publishers", doc.Int(count))
      None -> Nil
    }
    assert publishers.count(fake.kazoo(f)) == expected
  })
}

fn list_at(items: List(a), index: Int) -> Result(a, Nil) {
  items |> list.drop(index) |> list.first
}

/// Step 4.1: Lose the channel after Connect, pause reacquisition, revoke the
/// old shard generation, reacquire the shard with a new generation and
/// reconnect -> zero old commands sent, prompt barrier cancellation, fresh
/// commands arrive in order, and an unrelated call on the same publisher
/// progresses.
pub fn channel_loss_revocation_reacquire_drops_old_and_cancels_barrier_test() {
  let shard_id = 1502
  let tree1 = process.spawn_unlinked(fn() { process.sleep_forever() })
  let actor1 = process.spawn_unlinked(fn() { process.sleep_forever() })
  let assert Some(gen1) =
    ownership.confirm(shard_id, tree1, actor1, None, stall.now_ms())

  let channel_up = flag.new(True)
  let waiting_channel = process.new_subject()
  let sent = process.new_subject()
  let barrier_res = process.new_subject()
  let pool =
    publishers.Pool(prefix: "callcenter_test_publishers_step4_rev_", count: 1)
  let io =
    publishers.Io(
      has_channel: fn() { flag.get(channel_up) },
      acquire_channel: fn(timeout_ms, is_valid) {
        let deadline = stall.now_ms() + timeout_ms
        wait_for_channel(channel_up, waiting_channel, deadline, is_valid)
      },
      valid: fn(token) { ownership.valid_with(token, fn(_) { True }) },
      now_ms: stall.now_ms,
    )
  let assert Ok(started) = publishers.start(pool, io)
  // Let Connect complete with channel up.
  let synced = process.new_subject()
  publishers.send_barrier_token(pool, "sync", gen1, fn() { True }, fn(res) {
    process.send(synced, res)
  })
  assert process.receive(synced, 1000) == Ok(publishers.Delivered)

  // Lose channel after Connect.
  flag.set(channel_up, False)
  publishers.send_token(pool, "call-old", gen1, fn() { True }, fn(is_valid) {
    case is_valid() {
      True -> {
        process.send(sent, "old-1")
        Ok(Nil)
      }
      False -> Error("revoked")
    }
  })
  publishers.send_barrier_token(pool, "call-old", gen1, fn() { True }, fn(res) {
    process.send(barrier_res, res)
  })
  // Wait until publisher enters channel reacquisition wait, then revoke gen1.
  assert process.receive(waiting_channel, 1000) == Ok(Nil)
  ownership.revoke(gen1)

  // Barrier must cancel promptly even while channel is STILL down!
  assert process.receive(barrier_res, 1000)
    == Ok(publishers.Cancelled("revoked"))
  assert process.receive(sent, 50) == Error(Nil)

  // Reacquire shard with a fresh generation gen2 and reconnect channel.
  let tree2 = process.spawn_unlinked(fn() { process.sleep_forever() })
  let actor2 = process.spawn_unlinked(fn() { process.sleep_forever() })
  let assert Some(gen2) =
    ownership.confirm(shard_id, tree2, actor2, None, stall.now_ms())
  flag.set(channel_up, True)

  // Queue an unrelated call and fresh gen2 commands in order + a late gen1 cmd.
  publishers.send_token(pool, "call-old", gen1, fn() { True }, fn(_) {
    process.send(sent, "old-late")
    Ok(Nil)
  })
  publishers.send_token(
    pool,
    "call-other",
    ownership.Unbound(stall.now_ms()),
    fn() { True },
    fn(_) {
      process.send(sent, "unrelated")
      Ok(Nil)
    },
  )
  publishers.send_token(pool, "call-new", gen2, fn() { True }, fn(_) {
    process.send(sent, "new-1")
    Ok(Nil)
  })
  publishers.send_token(pool, "call-new", gen2, fn() { True }, fn(_) {
    process.send(sent, "new-2")
    Ok(Nil)
  })
  publishers.send_barrier_token(pool, "call-new", gen2, fn() { True }, fn(res) {
    process.send(barrier_res, res)
  })

  assert process.receive(barrier_res, 1000) == Ok(publishers.Delivered)
  assert [
      process.receive(sent, 500),
      process.receive(sent, 500),
      process.receive(sent, 500),
    ]
    == [Ok("unrelated"), Ok("new-1"), Ok("new-2")]
  assert process.receive(sent, 50) == Error(Nil)

  stop(started)
  process.kill(tree1)
  process.kill(actor1)
  process.kill(tree2)
  process.kill(actor2)
}

fn wait_for_channel(
  channel_up: flag.Flag(Bool),
  entered: Subject(Nil),
  deadline: Int,
  is_valid: fn() -> Bool,
) -> publishers.ChannelState {
  process.send(entered, Nil)
  wait_channel_loop(channel_up, deadline, is_valid)
}

fn wait_channel_loop(
  channel_up: flag.Flag(Bool),
  deadline: Int,
  is_valid: fn() -> Bool,
) -> publishers.ChannelState {
  case is_valid(), flag.get(channel_up) {
    False, _ -> publishers.Revoked
    True, True -> publishers.Ready
    True, False ->
      case stall.now_ms() >= deadline {
        True -> publishers.Unavailable("timeout")
        False -> {
          process.sleep(10)
          wait_channel_loop(channel_up, deadline, is_valid)
        }
      }
  }
}

/// Step 4.1: Losing the channel between preflight and the underlying publish
/// (or failing `publish_on`) never blindly resends and cancels the subsequent
/// barrier; killing the publisher while a barrier is queued promptly signals
/// `Cancelled("publisher_died")`.
pub fn publish_error_cancels_barrier_and_publisher_death_wakes_waiter_test() {
  let pool =
    publishers.Pool(prefix: "callcenter_test_publishers_step4_drop_", count: 1)
  let io = publishers.simple_io(channel: fn() { True }, fresh: fn(_) { True })
  let assert Ok(started) = publishers.start(pool, io)
  let token = ownership.Unbound(stall.now_ms())

  // 1. Underlying send fails with channel_down after preflight -> barrier must
  //    report Cancelled("prior_work_dropped"), never Delivered.
  let bar = process.new_subject()
  publishers.send_token(pool, "call-drop", token, fn() { True }, fn(_valid) {
    Error("channel_down")
  })
  publishers.send_barrier_token(
    pool,
    "call-drop",
    token,
    fn() { True },
    fn(res) { process.send(bar, res) },
  )
  assert process.receive(bar, 1000)
    == Ok(publishers.Cancelled("prior_work_dropped"))

  // 2. Publisher dies while a barrier is queued behind slow work -> barrier
  //    waiter wakes promptly with Cancelled("publisher_died").
  let in_work = process.new_subject()
  publishers.send_token(pool, "call-die", token, fn() { True }, fn(_) {
    process.send(in_work, Nil)
    process.sleep(5000)
    Ok(Nil)
  })
  assert process.receive(in_work, 1000) == Ok(Nil)
  let death_bar = process.new_subject()
  publishers.send_barrier_token(pool, "call-die", token, fn() { True }, fn(res) {
    process.send(death_bar, res)
  })
  let assert Ok(pub_pid) = process.named(publishers.name(pool, 0))
  process.kill(pub_pid)
  assert process.receive(death_bar, 1000)
    == Ok(publishers.Cancelled("publisher_died"))

  stop(started)
}

/// Step 4.1: Stall alone cancels queued commands/barriers cleanly, and an
/// outage backoff prevents each queued command from taking a full acquire wait
/// while still allowing barriers to complete without a channel.
pub fn stall_alone_cancels_and_outage_backoff_avoids_per_cmd_wait_test() {
  // 1. Stall alone cancels commands and barriers.
  let stalled = flag.new(False)
  let sent = process.new_subject()
  let bar = process.new_subject()
  let pool1 =
    publishers.Pool(prefix: "callcenter_test_publishers_step4_stall_", count: 1)
  let io1 =
    publishers.simple_io(channel: fn() { True }, fresh: fn(_) {
      !flag.get(stalled)
    })
  let assert Ok(started1) = publishers.start(pool1, io1)
  let token = ownership.Unbound(stall.now_ms())
  flag.set(stalled, True)
  publishers.send_token(pool1, "call-stall", token, fn() { True }, fn(_) {
    process.send(sent, "should-not-send")
    Ok(Nil)
  })
  publishers.send_barrier_token(
    pool1,
    "call-stall",
    token,
    fn() { True },
    fn(res) { process.send(bar, res) },
  )
  assert process.receive(bar, 1000) == Ok(publishers.Cancelled("revoked"))
  assert process.receive(sent, 50) == Error(Nil)
  stop(started1)

  // 2. Channel outage backoff: 5 queued commands only invoke acquire_channel
  //    once during the backoff window, and a trailing barrier cancels cleanly
  //    without calling acquire_channel.
  let attempts = process.new_subject()
  let pool2 =
    publishers.Pool(
      prefix: "callcenter_test_publishers_step4_outage_",
      count: 1,
    )
  let io2 =
    publishers.Io(
      has_channel: fn() { False },
      acquire_channel: fn(_timeout_ms, _valid) {
        process.send(attempts, Nil)
        publishers.Unavailable("down")
      },
      valid: fn(_) { True },
      now_ms: stall.now_ms,
    )
  let assert Ok(started2) = publishers.start(pool2, io2)
  // Wait for Connect's initial acquire attempt, then send 5 commands + barrier.
  assert process.receive(attempts, 1000) == Ok(Nil)
  let out_bar = process.new_subject()
  list.each([1, 2, 3, 4, 5], fn(_) {
    publishers.send_token(pool2, "call-out", token, fn() { True }, fn(_) {
      process.send(sent, "outage-send")
      Ok(Nil)
    })
  })
  publishers.send_barrier_token(
    pool2,
    "call-out",
    token,
    fn() { True },
    fn(res) { process.send(out_bar, res) },
  )
  assert process.receive(out_bar, 1000)
    == Ok(publishers.Cancelled("prior_work_dropped"))
  // During the 250ms outage backoff, none of the 5 commands triggered a fresh
  // acquire attempt (Connect already armed backoff), and none sent.
  assert process.receive(attempts, 50) == Error(Nil)
  assert process.receive(sent, 50) == Error(Nil)
  stop(started2)
}

/// Review Findings 3 & 4 regression test:
/// - Negative monotonic clocks (as on real BEAM boot, e.g. -576460750120 ms)
///   NEVER trigger spurious channel backoff after Connect succeeds; losing the
///   channel invokes `acquire_channel` and fresh work succeeds.
/// - Rejected submissions (unavailable channel or missing publisher) invoke
///   `on_dropped` exactly once (e.g. for pickup cleanup).
/// - Killing a publisher worker while work is queued, waiting for its
///   supervised replacement PID, and then submitting a barrier MUST cancel
///   (`publisher_replaced`) rather than falsely reporting `Delivered`.
pub fn review_findings_3_4_negative_clock_recovery_drop_callback_and_replacement_barrier_test() {
  // 1. Negative monotonic clock + channel loss after Connect -> reacquisition runs!
  let channel_up = flag.new(True)
  let acquire_calls = process.new_subject()
  let sent = process.new_subject()
  let pool1 =
    publishers.Pool(prefix: "callcenter_test_publishers_neg_clock_", count: 1)
  let io1 =
    publishers.Io(
      has_channel: fn() { flag.get(channel_up) },
      acquire_channel: fn(_timeout_ms, _valid) {
        flag.set(channel_up, True)
        process.send(acquire_calls, Nil)
        publishers.Ready
      },
      valid: fn(_) { True },
      // Simulate real BEAM negative monotonic clock (-576460750120 ms).
      now_ms: fn() { -576_460_750_120 },
    )
  let assert Ok(started1) = publishers.start(pool1, io1)
  // Initial Connect acquires channel.
  assert process.receive(acquire_calls, 1000) == Ok(Nil)

  // Drop channel after Connect: next command MUST call acquire_channel (not channel_backoff!)
  flag.set(channel_up, False)
  let token = ownership.Unbound(-576_460_750_120)
  let bar = process.new_subject()
  publishers.send_token(pool1, "call-neg", token, fn() { True }, fn(_) {
    process.send(sent, "recovered")
    Ok(Nil)
  })
  publishers.send_barrier_token(
    pool1,
    "call-neg",
    token,
    fn() { True },
    fn(res) { process.send(bar, res) },
  )
  assert process.receive(acquire_calls, 1000) == Ok(Nil)
  assert process.receive(sent, 1000) == Ok("recovered")
  assert process.receive(bar, 1000) == Ok(publishers.Delivered)
  stop(started1)

  // 2. Rejected submission invokes on_dropped exactly once (missing publisher
  //    AND unavailable channel).
  let dropped = process.new_subject()
  let missing_pool =
    publishers.Pool(prefix: "callcenter_test_publishers_not_started_", count: 1)
  publishers.send_token_with_drop(
    missing_pool,
    "call-missing",
    token,
    fn() { True },
    fn(_) {
      process.send(sent, "never")
      Ok(Nil)
    },
    fn(reason) { process.send(dropped, reason) },
  )
  assert process.receive(dropped, 1000) == Ok("publisher_not_running")
  assert process.receive(dropped, 50) == Error(Nil)

  // 3. Finding 4: Block one command, queue another for the same call, kill the
  //    worker, wait for supervisor replacement PID, then submit barrier ->
  //    MUST cancel (`publisher_replaced`), NEVER `Delivered`!
  let pool2 =
    publishers.Pool(prefix: "callcenter_test_publishers_replaced_", count: 1)
  let io2 = publishers.simple_io(channel: fn() { True }, fresh: fn(_) { True })
  let assert Ok(started2) = publishers.start(pool2, io2)
  let assert Ok(pid1) = process.named(publishers.name(pool2, 0))
  let entered = process.new_subject()
  publishers.send_token(pool2, "call-lost", token, fn() { True }, fn(_) {
    process.send(entered, Nil)
    process.sleep(5000)
    Ok(Nil)
  })
  assert process.receive(entered, 1000) == Ok(Nil)
  // Queue second command for the same call behind the blocked one.
  publishers.send_token(pool2, "call-lost", token, fn() { True }, fn(_) {
    process.send(sent, "lost-cmd-ran")
    Ok(Nil)
  })
  // Kill worker and wait for supervisor to register a replacement PID.
  process.kill(pid1)
  let pid2 = wait_replacement_pid(publishers.name(pool2, 0), pid1, 50)
  assert pid2 != pid1
  // Now submit barrier on the SAME call/token -> must cancel, NOT Delivered!
  let rep_bar = process.new_subject()
  publishers.send_barrier_token(
    pool2,
    "call-lost",
    token,
    fn() { True },
    fn(res) { process.send(rep_bar, res) },
  )
  assert process.receive(rep_bar, 1000)
    == Ok(publishers.Cancelled("publisher_replaced"))
  assert process.receive(sent, 50) == Error(Nil)
  stop(started2)
}

/// Review Finding F regression test:
/// - Soaking 4,500+ successful distinct call submissions without barriers +
///   500 dispatcher events + rejected dispatcher events MUST NOT exhaust
///   sequence history or grow the node-wide ETS tracking table; a fresh valid
///   call submission + barrier queued while it runs MUST return `Delivered`.
pub fn review_finding_f_soak_past_4096_keeps_barriers_working_and_table_bounded_test() {
  let pool =
    publishers.Pool(prefix: "callcenter_test_publishers_finding_f_", count: 1)
  let io = publishers.simple_io(channel: fn() { True }, fresh: fn(_) { True })
  let assert Ok(started) = publishers.start(pool, io)
  let token = ownership.Unbound(1000)

  // 1. Send 4,500 distinct successful call submissions with NO barriers.
  int.range(from: 0, to: 4500, with: Nil, run: fn(_, i) {
    publishers.send_token(
      pool,
      "call-soak-" <> int.to_string(i),
      token,
      fn() { True },
      fn(_) { Ok(Nil) },
    )
  })
  // 2. Send 200 fire-and-forget dispatcher events (including 50 rejected ones)
  //    without barriers: MUST NOT touch or grow the ETS tracking table!
  int.range(from: 0, to: 200, with: Nil, run: fn(_, i) {
    publishers.send_event(
      pool,
      "ev-" <> int.to_string(i),
      fn() { i >= 50 },
      fn(_) { Ok(Nil) },
    )
  })

  // 3. Submit a fresh valid command and queue its barrier WHILE it is running.
  let entered = process.new_subject()
  let bar = process.new_subject()
  publishers.send_token(
    pool,
    "call-fresh-after-soak",
    token,
    fn() { True },
    fn(_) {
      let gate = process.new_subject()
      process.send(entered, gate)
      let _ = process.receive(gate, 2000)
      Ok(Nil)
    },
  )
  let assert Ok(release) = process.receive(entered, 5000)
  publishers.send_barrier_token(
    pool,
    "call-fresh-after-soak",
    token,
    fn() { True },
    fn(res) { process.send(bar, res) },
  )
  process.send(release, Nil)
  assert process.receive(bar, 2000) == Ok(publishers.Delivered)

  // 4. ETS tracking table must have retired ALL completed submissions & events!
  assert publishers.track_table_size(pool) == 0
  stop(started)
}

/// Recheck Findings 3 & 4:
/// - Finding 3: an earlier barrier delivering MUST NOT erase ETS tracking for
///   newer commands queued behind it; if the worker is then killed/replaced
///   before those newer commands finish, the next barrier MUST return
///   `Cancelled("publisher_replaced")`, never `Delivered`.
/// - Finding 4: rejecting > 4,096 distinct command keys with barriers retires
///   all consumed failure state and NEVER poisons subsequent healthy barriers
///   with `history_overflow`.
pub fn recheck_findings_3_4_barrier_boundary_preservation_and_failure_soak_test() {
  // --- Finding 3: Barrier1 must not erase Cmd2/Cmd3 queued behind it ---
  let pool3 = publishers.Pool(prefix: "pub_recheck_f3_", count: 1)
  let io3 = publishers.simple_io(channel: fn() { True }, fresh: fn(_) { True })
  let assert Ok(sup3) = publishers.start(pool3, io3)
  let token = ownership.Unbound(1)
  let call_id = "call-f3-overlap"

  let blocker_entered = process.new_subject()
  let cmd2_entered = process.new_subject()
  let bar1 = process.new_subject()
  let cmd3_ran = process.new_subject()

  // Block worker on unrelated call so Cmd1, Bar1, Cmd2, Cmd3 all queue first.
  publishers.send_token(pool3, "blocker", token, fn() { True }, fn(_) {
    let gate = process.new_subject()
    process.send(blocker_entered, gate)
    let _ = process.receive(gate, 2000)
    Ok(Nil)
  })
  let assert Ok(release_blocker) = process.receive(blocker_entered, 2000)

  // Queue Cmd1, Barrier1, Cmd2 (blocks), and Cmd3 (will never run).
  publishers.send_token(pool3, call_id, token, fn() { True }, fn(_) { Ok(Nil) })
  publishers.send_barrier_token(pool3, call_id, token, fn() { True }, fn(res) {
    process.send(bar1, res)
  })
  publishers.send_token(pool3, call_id, token, fn() { True }, fn(_) {
    let gate = process.new_subject()
    process.send(cmd2_entered, gate)
    let _ = process.receive(gate, 2000)
    Ok(Nil)
  })
  publishers.send_token(pool3, call_id, token, fn() { True }, fn(_) {
    process.send(cmd3_ran, Nil)
    Ok(Nil)
  })

  // Unblock: Cmd1 runs, Barrier1 delivers, Cmd2 enters and blocks!
  process.send(release_blocker, Nil)
  assert process.receive(bar1, 2000) == Ok(publishers.Delivered)
  let assert Ok(_cmd2_gate) = process.receive(cmd2_entered, 2000)

  // Kill the worker during Cmd2 so Cmd3 never runs, wait for replacement.
  let worker_name = publishers.name(pool3, 0)
  let assert Ok(old_pid) = process.named(worker_name)
  process.kill(old_pid)
  let new_pid = wait_replacement_pid(worker_name, old_pid, 100)
  assert new_pid != old_pid
  assert process.receive(cmd3_ran, 50) == Error(Nil)

  // Barrier2 on the replacement worker MUST detect the lost Cmd2/Cmd3!
  let bar2 = process.new_subject()
  publishers.send_barrier_token(pool3, call_id, token, fn() { True }, fn(res) {
    process.send(bar2, res)
  })
  assert process.receive(bar2, 2000)
    == Ok(publishers.Cancelled("publisher_replaced"))
  assert publishers.track_table_size(pool3) == 0
  // Clearing the sequence row must not erase the loss for the next waiter.
  publishers.send_barrier_token(pool3, call_id, token, fn() { True }, fn(res) {
    process.send(bar2, res)
  })
  assert process.receive(bar2, 2000)
    == Ok(publishers.Cancelled("publisher_replaced"))
  publishers.retire_token(pool3, token)
  stop(sup3)

  // --- Finding 4: 4,100 failed command keys + barriers never trigger overflow ---
  let pool4 = publishers.Pool(prefix: "pub_recheck_f4_", count: 1)
  let io4 = publishers.simple_io(channel: fn() { True }, fresh: fn(_) { True })
  let assert Ok(sup4) = publishers.start(pool4, io4)
  int.range(from: 1, to: 4101, with: Nil, run: fn(_, i) {
    let cid = "fail-call-" <> int.to_string(i)
    let done = process.new_subject()
    publishers.send_token(pool4, cid, token, fn() { True }, fn(_) {
      Error("channel_down")
    })
    publishers.send_barrier_token(pool4, cid, token, fn() { True }, fn(res) {
      process.send(done, res)
    })
    let assert Ok(publishers.Cancelled("prior_work_dropped")) =
      process.receive(done, 2000)
    Nil
  })
  assert publishers.track_table_size(pool4) == 0

  // Two subsequent healthy commands MUST both deliver cleanly!
  list.each(["healthy-1", "healthy-2"], fn(cid) {
    let done = process.new_subject()
    publishers.send_token(pool4, cid, token, fn() { True }, fn(_) { Ok(Nil) })
    publishers.send_barrier_token(pool4, cid, token, fn() { True }, fn(res) {
      process.send(done, res)
    })
    assert process.receive(done, 2000) == Ok(publishers.Delivered)
  })
  assert publishers.track_table_size(pool4) == 0
  stop(sup4)
}

/// Verification Findings A & B:
/// - A1: Two concurrent barriers queued over one rejected command MUST BOTH
///   cancel with `prior_work_dropped` (second must never report `Delivered`).
/// - A3: Restarting ONLY the tracker after a rejected command MUST NOT let the
///   live publisher report `Delivered` for pre-restart work, while fresh
///   healthy work under the new tracker still delivers `Delivered`.
/// - B: Pausing ONLY the tracker bounds `send_token_with_drop` well below the
///   3,000 ms quiesce budget, does NOT run the command closure, drops cleanly,
///   and cancels any subsequent barrier without leaving zombie pending entries.
pub fn verification_findings_a_b_concurrent_barriers_tracker_restart_and_timeout_test() {
  let token = ownership.Unbound(1)

  // --- A1: two concurrent barriers over one rejected command ---
  let pool_a1 = publishers.Pool(prefix: "pub_verify_a1_", count: 1)
  let io = publishers.simple_io(channel: fn() { True }, fresh: fn(_) { True })
  let assert Ok(sup_a1) = publishers.start(pool_a1, io)
  let blocker_entered = process.new_subject()
  publishers.send_token(pool_a1, "blocker", token, fn() { True }, fn(_) {
    let gate = process.new_subject()
    process.send(blocker_entered, gate)
    let _ = process.receive(gate, 2000)
    Ok(Nil)
  })
  let assert Ok(release) = process.receive(blocker_entered, 2000)
  publishers.send_token(pool_a1, "call-dual", token, fn() { True }, fn(_) {
    Error("channel_down")
  })
  let b1 = process.new_subject()
  let b2 = process.new_subject()
  publishers.send_barrier_token(
    pool_a1,
    "call-dual",
    token,
    fn() { True },
    fn(r) { process.send(b1, r) },
  )
  publishers.send_barrier_token(
    pool_a1,
    "call-dual",
    token,
    fn() { True },
    fn(r) { process.send(b2, r) },
  )
  process.send(release, Nil)
  assert process.receive(b1, 2000)
    == Ok(publishers.Cancelled("prior_work_dropped"))
  assert process.receive(b2, 2000)
    == Ok(publishers.Cancelled("prior_work_dropped"))
  assert publishers.track_table_size(pool_a1) == 0
  stop(sup_a1)

  // --- A3: restart ONLY the tracker after a rejected command ---
  let pool_a3 = publishers.Pool(prefix: "pub_verify_a3_", count: 1)
  let assert Ok(sup_a3) = publishers.start(pool_a3, io)
  let ran_fail = process.new_subject()
  publishers.send_token(
    pool_a3,
    "call-pre-restart",
    token,
    fn() { True },
    fn(_) {
      process.send(ran_fail, Nil)
      Error("channel_down")
    },
  )
  let assert Ok(Nil) = process.receive(ran_fail, 2000)
  process.sleep(20)
  // Kill ONLY the tracker owner process (publisher stays alive!).
  let assert Ok(tracker_pid) =
    process.named(util.name("callcenter_publisher_track_owner"))
  process.kill(tracker_pid)
  process.sleep(30)
  let bar_pre = process.new_subject()
  publishers.send_barrier_token(
    pool_a3,
    "call-pre-restart",
    token,
    fn() { True },
    fn(r) { process.send(bar_pre, r) },
  )
  assert process.receive(bar_pre, 2000)
    == Ok(publishers.Cancelled("prior_work_dropped"))

  // Fresh healthy command under the restarted tracker MUST still deliver!
  let bar_post = process.new_subject()
  publishers.send_token(
    pool_a3,
    "call-post-restart",
    token,
    fn() { True },
    fn(_) { Ok(Nil) },
  )
  publishers.send_barrier_token(
    pool_a3,
    "call-post-restart",
    token,
    fn() { True },
    fn(r) { process.send(bar_post, r) },
  )
  assert process.receive(bar_post, 2000) == Ok(publishers.Delivered)
  stop(sup_a3)

  // --- B: pausing ONLY the tracker bounds send_token_with_drop (< 1000 ms) ---
  let pool_b = publishers.Pool(prefix: "pub_verify_b_", count: 1)
  let assert Ok(sup_b) = publishers.start(pool_b, io)
  // Ensure tracker is alive, then suspend it.
  let assert Ok(tpid) =
    process.named(util.name("callcenter_publisher_track_owner"))
  let _ = suspend_process(tpid)
  let dropped = process.new_subject()
  let ran = process.new_subject()
  let t0 = monotonic_ms()
  publishers.send_token_with_drop(
    pool_b,
    "call-stalled-tracker",
    token,
    fn() { True },
    fn(_) {
      process.send(ran, Nil)
      Ok(Nil)
    },
    fn(reason) { process.send(dropped, reason) },
  )
  let elapsed = monotonic_ms() - t0
  let _ = resume_process(tpid)
  assert elapsed < 1000
  assert process.receive(dropped, 100) == Ok("pub_track_timeout")
  assert process.receive(ran, 50) == Error(Nil)
  // Subsequent barrier MUST cancel (never Delivered), and no zombie entry remains.
  let bar_b = process.new_subject()
  publishers.send_barrier_token(
    pool_b,
    "call-stalled-tracker",
    token,
    fn() { True },
    fn(r) { process.send(bar_b, r) },
  )
  assert process.receive(bar_b, 2000)
    == Ok(publishers.Cancelled("pub_track_timeout"))
  assert publishers.track_table_size(pool_b) == 0
  stop(sup_b)
}

/// Follow-up Findings 1 & 3 regression tests:
/// - 1a: Reject call A, restart ONLY tracker, then reject unrelated call B on
///   the same worker -> A's first barrier MUST cancel (never Delivered).
/// - 1b: Fail command 1 while tracker is paused (370 ms), resume tracker, then
///   send a successful command 2 for the same call -> barrier MUST cancel.
/// - 1c: Time out submission tracking (`pub_track_send`), arm TWO waiters
///   before worker resumes -> BOTH MUST cancel.
/// - 1d & 3: Overflow 16,385 rejected keys without barriers -> overflow counter
///   increments, evicted key followed by a successful send STILL cancels,
///   a healthy tail of 5,000+ successful distinct keys retains ZERO extra ETS
///   entries, a fresh healthy generation delivers cleanly on BOTH first and
///   immediate repeat barriers, and `retire_token` reclaims old generation state.
pub fn followup_findings_1_3_tracker_interleavings_contiguous_and_bounded_memory_test() {
  let token = ownership.Unbound(10)
  let io = publishers.simple_io(channel: fn() { True }, fresh: fn(_) { True })

  // --- 1a: Reject A, restart tracker only, reject unrelated B -> A cancels ---
  let pool_1a = publishers.Pool(prefix: "pub_f1a_", count: 1)
  let assert Ok(sup_1a) = publishers.start(pool_1a, io)
  publishers.send_token(pool_1a, "call-a", token, fn() { True }, fn(_) {
    Error("down")
  })
  // Synchronize via unrelated healthy call barrier so call-a has run.
  let sync_1a = process.new_subject()
  publishers.send_barrier_token(pool_1a, "sync", token, fn() { True }, fn(r) {
    process.send(sync_1a, r)
  })
  assert process.receive(sync_1a, 2000) == Ok(publishers.Delivered)
  // Kill ONLY the tracker process.
  let tracker_name = util.name("callcenter_publisher_track_owner")
  let assert Ok(tpid1) = process.named(tracker_name)
  process.kill(tpid1)
  process.sleep(20)
  // Reject unrelated B on the SAME worker under the new tracker incarnation!
  publishers.send_token(pool_1a, "call-b", token, fn() { True }, fn(_) {
    Error("down-b")
  })
  let bar_a = process.new_subject()
  publishers.send_barrier_token(pool_1a, "call-a", token, fn() { True }, fn(r) {
    process.send(bar_a, r)
  })
  let assert Ok(publishers.Cancelled(_)) = process.receive(bar_a, 2000)
  stop(sup_1a)

  // --- 1b: Command fails while tracker paused 370 ms, then success cmd runs ---
  let pool_1b = publishers.Pool(prefix: "pub_f1b_", count: 1)
  let assert Ok(sup_1b) = publishers.start(pool_1b, io)
  let entered_1b = process.new_subject()
  publishers.send_token(pool_1b, "call-gap", token, fn() { True }, fn(_) {
    let gate = process.new_subject()
    process.send(entered_1b, gate)
    let _ = process.receive(gate, 2000)
    Error("failed-while-paused")
  })
  let assert Ok(gate_1b) = process.receive(entered_1b, 2000)
  let assert Ok(tpid_1b) = process.named(tracker_name)
  let _ = suspend_process(tpid_1b)
  process.send(gate_1b, Nil)
  // Hold tracker paused > 250 ms so `pub_track_failed` times out & expires.
  process.sleep(370)
  let _ = resume_process(tpid_1b)
  // Send a second command for the SAME call that succeeds!
  publishers.send_token(pool_1b, "call-gap", token, fn() { True }, fn(_) {
    Ok(Nil)
  })
  let bar_1b = process.new_subject()
  publishers.send_barrier_token(
    pool_1b,
    "call-gap",
    token,
    fn() { True },
    fn(r) { process.send(bar_1b, r) },
  )
  let assert Ok(publishers.Cancelled(_)) = process.receive(bar_1b, 2000)
  // An expired acknowledgement must not hold a growing out-of-order tail.
  assert publishers.track_table_size(pool_1b) == 0
  publishers.retire_token(pool_1b, token)
  stop(sup_1b)

  // --- 1c: Timeout submission tracking, arm TWO waiters before worker resumes ---
  let pool_1c = publishers.Pool(prefix: "pub_f1c_", count: 1)
  let assert Ok(sup_1c) = publishers.start(pool_1c, io)
  // Block the worker so both waiters queue before it resumes.
  let blk_1c = process.new_subject()
  publishers.send_token(pool_1c, "blocker-1c", token, fn() { True }, fn(_) {
    let gate = process.new_subject()
    process.send(blk_1c, gate)
    let _ = process.receive(gate, 3000)
    Ok(Nil)
  })
  let assert Ok(rel_1c) = process.receive(blk_1c, 2000)
  let assert Ok(tpid_1c) = process.named(tracker_name)
  let _ = suspend_process(tpid_1c)
  let dropped_1c = process.new_subject()
  publishers.send_token_with_drop(
    pool_1c,
    "call-two-waiters",
    token,
    fn() { True },
    fn(_) { Ok(Nil) },
    fn(reason) { process.send(dropped_1c, reason) },
  )
  let _ = resume_process(tpid_1c)
  assert process.receive(dropped_1c, 500) == Ok("pub_track_timeout")
  let w1 = process.new_subject()
  let w2 = process.new_subject()
  publishers.send_barrier_token(
    pool_1c,
    "call-two-waiters",
    token,
    fn() { True },
    fn(r) { process.send(w1, r) },
  )
  publishers.send_barrier_token(
    pool_1c,
    "call-two-waiters",
    token,
    fn() { True },
    fn(r) { process.send(w2, r) },
  )
  process.send(rel_1c, Nil)
  assert process.receive(w1, 2000)
    == Ok(publishers.Cancelled("pub_track_timeout"))
  assert process.receive(w2, 2000)
    == Ok(publishers.Cancelled("pub_track_timeout"))
  stop(sup_1c)

  // --- 1d & 3: Overflow 16,385 rejected keys without barriers, verify evicted
  // key + subsequent send still cancels, healthy tail retains 0 extra entries,
  // fresh generation delivers on repeated barriers, and retire_token cleans up ---
  let pool_3 = publishers.Pool(prefix: "pub_f3_overflow_", count: 1)
  let assert Ok(sup_3) = publishers.start(pool_3, io)
  let token_old = ownership.Unbound(100)
  let token_new = ownership.Unbound(200)

  int.range(from: 1, to: 16_386, with: Nil, run: fn(_, i) {
    publishers.send_token(
      pool_3,
      "rej-" <> int.to_string(i),
      token_old,
      fn() { True },
      fn(_) { Error("outage") },
    )
  })
  // Synchronize worker completion under token_new so all 16,385 failures ran.
  let sync_3 = process.new_subject()
  publishers.send_barrier_token(
    pool_3,
    "sync-after-outage",
    token_new,
    fn() { True },
    fn(r) { process.send(sync_3, r) },
  )
  assert process.receive(sync_3, 15_000) == Ok(publishers.Delivered)
  assert publishers.track_overflow_count(pool_3) > 0
  let size_after_overflow = publishers.track_table_size(pool_3)
  assert size_after_overflow <= 16_384

  // Check both the last spilled loss and an unrelated key on the SAME lease.
  // Neither result should be consumed by the first barrier.
  list.each([1, 2], fn(_) {
    list.each(
      [
        #("rej-16385", publishers.Cancelled("prior_work_lost")),
        #("same-lease-healthy", publishers.Delivered),
      ],
      fn(check) {
        let done = process.new_subject()
        publishers.send_barrier_token(
          pool_3,
          check.0,
          token_old,
          fn() { True },
          fn(r) { process.send(done, r) },
        )
        assert process.receive(done, 2000) == Ok(check.1)
      },
    )
  })

  // 1d: Send a successful command for retained key `rej-1` under `token_old`:
  // its barrier MUST still cancel with `prior_work_lost`!
  publishers.send_token(pool_3, "rej-1", token_old, fn() { True }, fn(_) {
    Ok(Nil)
  })
  let bar_evicted = process.new_subject()
  publishers.send_barrier_token(
    pool_3,
    "rej-1",
    token_old,
    fn() { True },
    fn(r) { process.send(bar_evicted, r) },
  )
  assert process.receive(bar_evicted, 2000)
    == Ok(publishers.Cancelled("prior_work_lost"))

  // 3: Prolonged healthy tail (5,000 distinct successful commands under both
  // old and new tokens) MUST retain ZERO extra entries!
  int.range(from: 1, to: 2501, with: Nil, run: fn(_, i) {
    publishers.send_token(
      pool_3,
      "ok-old-" <> int.to_string(i),
      token_old,
      fn() { True },
      fn(_) { Ok(Nil) },
    )
    publishers.send_token(
      pool_3,
      "ok-new-" <> int.to_string(i),
      token_new,
      fn() { True },
      fn(_) { Ok(Nil) },
    )
  })
  // Fresh healthy key under `token_new`: BOTH first AND immediate repeat
  // barriers MUST deliver cleanly!
  publishers.send_token(pool_3, "fresh-repeat", token_new, fn() { True }, fn(_) {
    Ok(Nil)
  })
  let rep1 = process.new_subject()
  let rep2 = process.new_subject()
  publishers.send_barrier_token(
    pool_3,
    "fresh-repeat",
    token_new,
    fn() { True },
    fn(r) { process.send(rep1, r) },
  )
  assert process.receive(rep1, 10_000) == Ok(publishers.Delivered)
  publishers.send_barrier_token(
    pool_3,
    "fresh-repeat",
    token_new,
    fn() { True },
    fn(r) { process.send(rep2, r) },
  )
  assert process.receive(rep2, 2000) == Ok(publishers.Delivered)
  // Zero growth over the 5,000-command healthy tail!
  assert publishers.track_table_size(pool_3) <= size_after_overflow

  // Retiring the old overflowed generation reclaims all retained entries!
  publishers.retire_token(pool_3, token_old)
  assert publishers.track_table_size(pool_3) == 0
  stop(sup_3)
}

@external(erlang, "erlang", "suspend_process")
fn suspend_process(pid: process.Pid) -> Bool

@external(erlang, "erlang", "resume_process")
fn resume_process(pid: process.Pid) -> Bool

@external(erlang, "callcenter_ffi", "monotonic_ms")
fn monotonic_ms() -> Int

fn wait_replacement_pid(
  name: process.Name(publishers.Message),
  old_pid: process.Pid,
  left: Int,
) -> process.Pid {
  case process.named(name) {
    Ok(pid) if pid != old_pid -> pid
    _ if left <= 0 -> old_pid
    _ -> {
      process.sleep(10)
      wait_replacement_pid(name, old_pid, left - 1)
    }
  }
}

/// The caller must be able to record a lost command even when neither
/// publisher nor tracker can take messages. A later call may reuse the key.
pub fn missing_publisher_while_tracker_is_paused_test() {
  let pool = publishers.Pool(prefix: "pub_missing_paused_", count: 1)
  let token = ownership.Unbound(1000)
  publishers.retire_token(pool, token)
  let assert Ok(tracker) =
    process.named(util.name("callcenter_publisher_track_owner"))
  let dropped = process.new_subject()
  let _ = suspend_process(tracker)
  publishers.send_token_with_drop(
    pool,
    "c",
    token,
    fn() { True },
    fn(_) { panic },
    fn(reason) { process.send(dropped, reason) },
  )
  let _ = resume_process(tracker)
  assert process.receive(dropped, 1000) == Ok("publisher_not_running")
  let io = publishers.simple_io(channel: fn() { True }, fresh: fn(_) { True })
  let assert Ok(sup) = publishers.start(pool, io)
  let barrier = fn(tk) {
    let reply = process.new_subject()
    publishers.send_barrier_token(pool, "c", tk, fn() { True }, fn(result) {
      process.send(reply, result)
    })
    process.receive(reply, 2000)
  }
  assert barrier(token) == Ok(publishers.Cancelled("prior_work_lost"))
  publishers.send_token(pool, "c", token, fn() { True }, fn(_) { Ok(Nil) })
  assert barrier(token) == Ok(publishers.Cancelled("prior_work_lost"))
  assert barrier(ownership.Unbound(1001)) == Ok(publishers.Delivered)
  publishers.retire_call(pool, "c", token)
  assert barrier(token) == Ok(publishers.Delivered)
  stop(sup)
}
