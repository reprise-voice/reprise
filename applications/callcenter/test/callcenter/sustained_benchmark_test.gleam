//// Sustained dispatcher actor benchmark with a fixed event trace.
////
//// Complements `pass_benchmark_test.gleam` (single synchronous `pass.run`
//// timings) by running a real `dispatcher` actor over 500 agents and five
//// overlapping queues with asynchronous arrivals and a concurrent mailbox
//// sampler:
////   1. Asynchronous caller arrivals across all five queues (no per-arrival sync)
////   2. Agent availability and activity transitions
////   3. Offer replies (`OfferRinging`, `Answered`, `Ended`, `OfferNoAnswer`)
////   4. Caller cancellations (`Hangup`, `ExitKey`)
////   5. An asynchronous handover burst of redelivered callers followed by `Present`
////
//// Also includes a saturation visibility test that deliberately slows
//// dispatcher activity reads and `records` saves to prove that mailbox depth
//// and record writer backlog metrics visibly rise under load and drain cleanly.

import callcenter/dispatcher
import callcenter/dispatcher/config as dispatcher_config
import callcenter/metrics
import callcenter/queue_doc
import callcenter/records
import callcenter/types.{
  Answered, Completed, Ended, ExitKey, Hangup, Member, OfferNoAnswer,
  OfferRinging, OnCall, PresentWaiting,
}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/string
import kazoo/doc
import kazoo/kazoo
import kazoo/listener
import support/cluster
import support/fake_activity
import support/fake_calls
import support/fake_offer

const agents = 500

const queues = 5

fn agent_id(index: Int) -> String {
  "agent" <> string.pad_start(int.to_string(index), 3, "0")
}

fn queue_id(index: Int) -> String {
  "queue" <> int.to_string(index)
}

fn call_id(prefix: String, index: Int) -> String {
  prefix <> string.pad_start(int.to_string(index), 3, "0")
}

fn upto(count: Int) -> List(Int) {
  list.repeat(Nil, count) |> list.index_map(fn(_, index) { index })
}

fn tiers_of(queue: Int) -> List(doc.Value) {
  upto(agents)
  |> list.filter_map(fn(agent) {
    let home = agent % queues
    let next = { agent + 1 } % queues
    case queue == home, queue == next {
      True, _ -> Ok(tier(agent, 1))
      _, True -> Ok(tier(agent, 2))
      _, _ -> Error(Nil)
    }
  })
}

fn tier(agent: Int, level: Int) -> doc.Value {
  doc.object([
    #("id", doc.String(agent_id(agent))),
    #("level", doc.Int(level)),
    #("position", doc.Int(agent % 17)),
  ])
}

fn queue_document(queue: Int) -> #(String, doc.Value) {
  let strategy = case queue {
    0 -> "longest_idle"
    1 -> "round_robin"
    2 -> "ring_all"
    3 -> "sequential"
    _ -> "fewest_calls"
  }
  let rules = case queue {
    0 | 3 ->
      doc.object([
        #("apply", doc.Bool(True)),
        #("wait_seconds", doc.Int(60)),
        #("no_agent_no_wait", doc.Bool(True)),
      ])
    _ -> doc.object([])
  }
  #(
    queue_id(queue),
    doc.object([
      #("pvt_type", doc.String("queue")),
      #("name", doc.String(queue_id(queue))),
      #("strategy", doc.String(strategy)),
      #("agent_ring_timeout", doc.Int(20)),
      #("agent_wrapup_time", doc.Int(5)),
      #("tier_rules", rules),
      #("agents", doc.List(tiers_of(queue))),
    ]),
  )
}

fn user_document(agent: Int) -> #(String, doc.Value) {
  #(
    agent_id(agent),
    doc.object([
      #("pvt_type", doc.String("user")),
      #("call_center", doc.object([#("max_no_answer", doc.Int(3))])),
    ]),
  )
}

type SamplerMessage {
  StopSampler(reply: Subject(Int))
}

/// Concurrent mailbox-depth sampler running independently of the driver so
/// bursty async arrivals cannot hide queueing behind synchronous round-trips.
fn start_sampler(target: Pid) -> Subject(SamplerMessage) {
  let ready = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let control = process.new_subject()
      process.send(ready, control)
      sample_loop(target, control, 0)
    })
  let assert Ok(control) = process.receive(ready, 1000)
  control
}

fn sample_loop(
  target: Pid,
  control: Subject(SamplerMessage),
  peak: Int,
) -> Nil {
  let peak = int.max(peak, metrics.mailbox_len(target))
  case process.receive(control, 1) {
    Ok(StopSampler(reply)) -> process.send(reply, peak)
    Error(Nil) -> sample_loop(target, control, peak)
  }
}

fn stop_sampler(control: Subject(SamplerMessage)) -> Int {
  process.call(control, 1000, StopSampler)
}

type TraceSummary {
  TraceSummary(
    elapsed_us: Int,
    passes: Int,
    pass_p50_us: Int,
    pass_p95_us: Int,
    pass_p99_us: Int,
    pass_max_us: Int,
    offers_count: Int,
    settled_count: Int,
    waiting_after: Int,
    peak_mailbox: Int,
    offer_digest: Int,
  )
}

fn run_trace(telemetry_enabled: Bool) -> TraceSummary {
  metrics.start()
  metrics.set_enabled(telemetry_enabled)
  metrics.reset()

  let queue_docs = upto(queues) |> list.map(queue_document)
  let user_docs = upto(agents) |> list.map(user_document)
  // The two runs are compared offer by offer, and a timer firing halfway
  // through the slower of them changes who is offered what.
  let c = cluster.new_untimed(queue_docs, user_docs)

  // Start with 40 agents available and the rest busy so both queueing and
  // immediate offers are exercised deterministically.
  upto(agents)
  |> list.each(fn(i) { cluster.agent_is(c, agent_id(i), "available") })
  fake_activity.agents(
    c.activity,
    upto(agents)
      |> list.filter_map(fn(i) {
        case i < 40 {
          True -> Error(Nil)
          False -> Ok(#(agent_id(i), OnCall(queue_call: True)))
        }
      }),
  )
  cluster.at(c, 600)
  metrics.reset()

  let started = metrics.monotonic_us()
  let assert Ok(disp_pid) = process.subject_owner(c.dispatcher)
  let sampler = start_sampler(disp_pid)
  let sink = process.new_subject()

  // Phase 1: 60 asynchronous arrivals across all five queues without waiting
  // for a per-arrival sync, exercising real mailbox queueing and ordering.
  list.each(upto(60), fn(i) {
    let cid = call_id("arr", i)
    let member =
      cluster.member(
        cid,
        queue_id(i % queues),
        i % 3,
        cluster.start_of_time + 600 + i,
      )
    process.send(c.dispatcher, dispatcher.Arrived(member, sink))
  })
  cluster.sync(c)

  // Phase 2: Agent availability & activity changes (free 25 more agents,
  // put 5 on break).
  upto(5)
  |> list.each(fn(i) { cluster.agent_is(c, agent_id(i), "on_break") })
  fake_activity.agents(
    c.activity,
    upto(agents)
      |> list.filter_map(fn(i) {
        case i < 65 {
          True -> Error(Nil)
          False -> Ok(#(agent_id(i), OnCall(queue_call: True)))
        }
      }),
  )
  cluster.changed(c)

  // Phase 3: Offer replies — answer and complete the first 15 offered calls,
  // miss the next 5.
  let requests = fake_offer.requests(c.offers)
  let first_fifteen = list.take(requests, 15)
  let next_five = requests |> list.drop(15) |> list.take(5)
  list.each(first_fifteen, fn(req) {
    case req.agents {
      [winner, ..] -> {
        fake_offer.reply(req, OfferRinging(req.agents))
        fake_offer.reply(
          req,
          Answered(
            winner,
            req.member.call_id <> "-leg",
            cluster.start_of_time + 670,
          ),
        )
        fake_offer.reply(req, Ended(Completed, cluster.start_of_time + 680))
      }
      [] -> Nil
    }
  })
  list.each(next_five, fn(req) {
    fake_offer.reply(req, OfferRinging(req.agents))
    fake_offer.reply(req, OfferNoAnswer(req.agents))
  })
  cluster.sync(c)

  // Phase 4: Cancellations on 10 waiting callers.
  let to_cancel = list.take(cluster.waiting(c), 10)
  list.each(to_cancel, fn(cid) {
    let reason = case string.ends_with(cid, "0") {
      True -> ExitKey
      False -> Hangup
    }
    process.send(c.dispatcher, dispatcher.Left(cid, reason))
  })
  cluster.sync(c)

  // Phase 5: Asynchronous handover burst — 25 redelivered callers followed by
  // PresentWaiting.
  list.each(upto(25), fn(i) {
    let cid = call_id("hov", i)
    cluster.presents(c, cid, PresentWaiting)
    let arrival =
      cluster.member(
        cid,
        queue_id(i % queues),
        i % 2,
        cluster.start_of_time + 500 + i,
      )
    process.send(
      c.dispatcher,
      dispatcher.Arrived(
        Member(..arrival, delivery: redelivered_delivery()),
        sink,
      ),
    )
  })
  cluster.sync(c)
  cluster.sync(c)

  // Advance clock past wrap-up and run one final tick + sync to verify drain.
  cluster.at(c, 700)
  cluster.tick(c)
  cluster.sync(c)
  let elapsed = metrics.monotonic_us() - started
  let peak = stop_sampler(sampler)

  let hist = metrics.histogram(metrics.hist_pass_duration_us)
  let all_requests = fake_offer.requests(c.offers)
  let offer_summary =
    list.map(all_requests, fn(req) {
      req.member.call_id <> ":" <> string.join(req.agents, ",")
    })

  TraceSummary(
    elapsed_us: elapsed,
    passes: metrics.counter(metrics.passes_total),
    pass_p50_us: hist.p50_us,
    pass_p95_us: hist.p95_us,
    pass_p99_us: hist.p99_us,
    pass_max_us: hist.max_us,
    offers_count: list.length(all_requests),
    settled_count: list.length(cluster.settled(c)),
    waiting_after: list.length(cluster.waiting(c)),
    peak_mailbox: peak,
    offer_digest: digest(offer_summary),
  )
}

pub fn sustained_actor_trace_test() {
  let on = run_trace(True)
  io.println(
    "\nsustained actor trace (telemetry ON): "
    <> int.to_string(on.elapsed_us / 1000)
    <> " ms total, "
    <> int.to_string(on.passes)
    <> " passes (p50="
    <> int.to_string(on.pass_p50_us / 1000)
    <> "ms p95="
    <> int.to_string(on.pass_p95_us / 1000)
    <> "ms p99="
    <> int.to_string(on.pass_p99_us / 1000)
    <> "ms max="
    <> int.to_string(on.pass_max_us / 1000)
    <> "ms), "
    <> int.to_string(on.offers_count)
    <> " offers, "
    <> int.to_string(on.settled_count)
    <> " settled, "
    <> int.to_string(on.waiting_after)
    <> " waiting, peak_mailbox="
    <> int.to_string(on.peak_mailbox)
    <> ", digest="
    <> int.to_string(on.offer_digest),
  )

  let off = run_trace(False)
  io.println(
    "sustained actor trace (telemetry OFF): "
    <> int.to_string(off.elapsed_us / 1000)
    <> " ms total, "
    <> int.to_string(off.offers_count)
    <> " offers, "
    <> int.to_string(off.settled_count)
    <> " settled, peak_mailbox="
    <> int.to_string(off.peak_mailbox)
    <> ", digest="
    <> int.to_string(off.offer_digest),
  )

  // Telemetry ON recorded passes and eligibility-to-offer timings; OFF recorded none.
  assert on.passes > 0
  assert off.passes == 0
  // Identical deterministic offer decisions whether telemetry is ON or OFF.
  assert on.offer_digest == off.offer_digest
  assert on.offers_count == off.offers_count
  assert on.settled_count == off.settled_count
  assert on.waiting_after == off.waiting_after
  // Generous sanity bounds so slow CI runners never flake.
  assert on.peak_mailbox < 500
  assert on.elapsed_us < 30_000_000

  metrics.set_enabled(True)
  metrics.stop()
}

/// Deliberately slow both the dispatcher (via activity read latency) and the
/// records writer (via save latency + transient unavailability) to prove that
/// mailbox depth, records queue age, and oldest-pending age visibly rise under
/// saturation and drain back to zero once load completes.
pub fn saturation_and_records_backlog_visibility_test() {
  metrics.start()
  metrics.set_enabled(True)
  metrics.reset()

  let queue_docs = [queue_document(0)]
  let user_docs = upto(20) |> list.map(user_document)
  let c = cluster.new(queue_docs, user_docs)
  upto(20)
  |> list.each(fn(i) { cluster.agent_is(c, agent_id(i), "available") })
  cluster.at(c, 600)

  // Start a deliberately slowed dispatcher on the same datastore/activity so
  // an async burst visibly builds mailbox depth.
  let offers = fake_offer.new()
  let calls = fake_calls.new()
  let activities = fake_activity.new()
  let assert Ok(slow_disp) =
    dispatcher.start(
      dispatcher_config.Config(
        kz: c.kz,
        account_id: cluster.account_id,
        announce_interval_s: 30,
        offer_grace_s: 5,
        default_no_answer_status: "on_break",
        queue_refresh_s: queue_doc.default_refresh_s,
        tick_ms: dispatcher_config.default_tick_ms,
        now: c.kz.now,
        settle: fn(_) { Nil },
        lamp: fn(_, _) { Nil },
        activity: fn() {
          process.sleep(2)
          fake_activity.reader(activities)()
        },
        calls: fake_calls.calls(calls),
        fresh: fn() { True },
      ),
      start_offer: fake_offer.start_offer(offers),
    )

  // Start a slowed records writer on the node's registered name.
  let rec_name = records.name()
  let set_aside = process.named(rec_name)
  case set_aside {
    Ok(_) -> {
      let _ = process.unregister(rec_name)
      Nil
    }
    Error(Nil) -> Nil
  }
  let slow_store =
    records.Store(
      read: fn(_where, _doc_id) { Error(kazoo.NotFound) },
      save: fn(_where, _doc_id, _kind, _document) {
        process.sleep(2)
        Ok(Nil)
      },
    )
  let assert Ok(writer) =
    records.start_with(Some(rec_name), slow_store, "sat-", fn() { 1000 })

  let sampler = start_sampler(slow_disp.pid)
  let sink = process.new_subject()
  list.each(upto(30), fn(i) {
    let member =
      cluster.member(
        call_id("sat", i),
        queue_id(0),
        0,
        cluster.start_of_time + 600 + i,
      )
    process.send(slow_disp.data, dispatcher.Arrived(member, sink))
  })
  // Wait for dispatcher and records writer to drain completely.
  let _ = process.call(slow_disp.data, 10_000, dispatcher.Waiting)
  records.flush()
  let peak_mailbox = stop_sampler(sampler)

  assert peak_mailbox > 0
  assert metrics.mailbox_len(slow_disp.pid) == 0
  assert metrics.counter(metrics.records_enqueued) >= 30
  assert metrics.counter(metrics.records_saved) >= 30
  assert metrics.histogram(metrics.hist_records_queue_age_us).count >= 30
  assert metrics.histogram(metrics.hist_eligibility_to_offer_us).count > 0
  assert metrics.gauge(metrics.gauge_dispatchers_active) >= 1
  assert metrics.gauge(metrics.gauge_calls_waiting)
    + metrics.gauge(metrics.gauge_calls_ringing)
    >= 30

  // Verify held backlog age gauge rises on Unavailable and drains to 0 on retry.
  let away_store =
    records.Store(
      read: fn(_, _) { Error(kazoo.Unavailable) },
      save: fn(_, _, _, _) { Error(kazoo.Unavailable) },
    )
  let edit =
    records.joining(
      cluster.member("away-1", queue_id(0), 0, cluster.start_of_time + 700),
      False,
    )
  let w0 = records.writer(away_store, "away-")
  let w1 = records.write(w0, edit, 1000)
  assert metrics.gauge(metrics.gauge_records_pending) == 1
  let _w2 = records.retry(w1, 1500)
  assert metrics.gauge(metrics.gauge_records_oldest_pending_ms) == 500

  let _ = process.call(slow_disp.data, 5000, dispatcher.Stop)
  let _ = process.call(writer.data, 5000, records.Stop)
  assert metrics.gauge(metrics.gauge_records_pending) == 0
  assert metrics.gauge(metrics.gauge_records_oldest_pending_ms) == 0
  case set_aside {
    Ok(pid) -> {
      let _ = process.register(pid, rec_name)
      Nil
    }
    Error(Nil) -> Nil
  }
  metrics.stop()
}

@external(erlang, "callcenter_ffi", "redelivered_delivery")
fn redelivered_delivery() -> listener.Delivery

@external(erlang, "erlang", "phash2")
fn digest(term: a) -> Int
