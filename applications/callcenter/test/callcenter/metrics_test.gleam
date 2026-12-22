//// Tests for `callcenter/metrics`: lock-free counters, latency histograms,
//// gauges, bounded ownership transitions, live toggle, and bounded JSON
//// snapshot output.

import callcenter/metrics
import gleam/erlang/process
import gleam/list
import gleam/result
import gleam/string
import kazoo/doc

pub fn queue_status_timers_are_independent_of_the_holder_and_epoch_test() {
  metrics.start()
  metrics.set_enabled(True)
  metrics.reset()
  let epoch = metrics.epoch()
  metrics.observe(metrics.hist_queue_status_us, 5000)
  metrics.observe(metrics.hist_queue_status_rpc_us, 3000)
  metrics.inc(metrics.queue_status_no_reply)
  assert metrics.histogram(metrics.hist_queue_status_us).max_us == 5000
  assert metrics.histogram(metrics.hist_queue_status_rpc_us).max_us == 3000
  assert metrics.histogram(metrics.hist_status_req_us).count == 0
  assert metrics.epoch() == epoch
  metrics.reset()
  assert metrics.counter(metrics.queue_status_no_reply) == 0
  assert metrics.histogram(metrics.hist_queue_status_rpc_us).count == 0
  metrics.stop()
}

pub fn restarting_only_the_application_discards_abandoned_occupancy_test() {
  metrics.start()
  metrics.set_enabled(True)
  metrics.reset()
  let before = metrics.epoch()
  metrics.inc(metrics.admission_total)
  metrics.observe(metrics.hist_queue_status_us, 45)
  // Other tests can have live dispatchers. Reconciliation must preserve
  // their contribution and discard only the abandoned increments.
  let waiting = metrics.gauge(metrics.gauge_calls_waiting)
  let ringing = metrics.gauge(metrics.gauge_calls_ringing)
  let connected = metrics.gauge(metrics.gauge_calls_connected)
  metrics.add_gauge(metrics.gauge_held_deliveries, 3)
  metrics.add_gauge(metrics.gauge_calls_waiting, 1)
  metrics.add_gauge(metrics.gauge_calls_connected, 1)
  metrics.add_gauge(metrics.gauge_calls_ringing, 1)
  metrics.begin_application()
  assert metrics.epoch() > before
  assert metrics.gauge(metrics.gauge_held_deliveries) == 0
  assert metrics.gauge(metrics.gauge_calls_waiting) == waiting
  assert metrics.gauge(metrics.gauge_calls_connected) == connected
  assert metrics.gauge(metrics.gauge_calls_ringing) == ringing
  assert metrics.counter(metrics.admission_total) == 1
  assert metrics.histogram(metrics.hist_queue_status_us).count == 1
  metrics.stop()
}

pub fn counters_histograms_and_gauges_test() {
  metrics.start()
  metrics.set_enabled(True)
  metrics.reset()

  metrics.inc(metrics.admission_total)
  metrics.inc_by(metrics.admission_total, 4)
  assert metrics.counter(metrics.admission_total) == 5

  metrics.observe(metrics.hist_pass_duration_us, 800)
  metrics.observe(metrics.hist_pass_duration_us, 4500)
  metrics.observe(metrics.hist_pass_duration_us, 12_000)
  let h = metrics.histogram(metrics.hist_pass_duration_us)
  assert h.count == 3
  assert h.sum_us == 17_300
  assert h.max_us == 12_000
  assert h.p50_us == 5000
  assert h.p99_us == 12_000

  metrics.set_gauge(metrics.gauge_shards_consuming, 22)
  assert metrics.gauge(metrics.gauge_shards_consuming) == 22
  metrics.set_gauge(metrics.gauge_members_count, 3)
  metrics.set_gauge(metrics.gauge_surveys_queued, 7)
  assert metrics.gauge(metrics.gauge_members_count) == 3
  assert metrics.gauge(metrics.gauge_surveys_queued) == 7

  metrics.reset()
  assert metrics.counter(metrics.admission_total) == 0
  assert metrics.histogram(metrics.hist_pass_duration_us).count == 0
  // Live gauges survive reset.
  assert metrics.gauge(metrics.gauge_shards_consuming) == 22

  metrics.stop()
}

pub fn telemetry_toggle_stops_recording_test() {
  metrics.start()
  metrics.set_enabled(True)
  metrics.reset()

  metrics.set_enabled(False)
  assert !metrics.is_enabled()
  metrics.inc(metrics.passes_total)
  metrics.observe(metrics.hist_pass_duration_us, 5000)
  metrics.transition("shard_taken", 7, 1)
  assert metrics.counter(metrics.passes_total) == 0
  assert metrics.histogram(metrics.hist_pass_duration_us).count == 0

  metrics.set_enabled(True)
  assert metrics.is_enabled()
  metrics.inc(metrics.passes_total)
  assert metrics.counter(metrics.passes_total) == 1

  metrics.reset()
  metrics.stop()
}

pub fn transitions_are_bounded_and_snapshot_is_valid_json_test() {
  metrics.start()
  metrics.set_enabled(True)
  metrics.reset()

  list.repeat(Nil, 150)
  |> list.index_map(fn(_, i) { metrics.transition("shard_taken", i % 64, i) })

  let snap = metrics.snapshot(64, 16)
  let transitions = doc.get_list(snap, ["transitions"]) |> result.unwrap([])
  assert list.length(transitions) == 128

  let encoded = doc.to_string(snap)
  assert string.contains(encoded, "\"counters\"")
  assert string.contains(encoded, "\"histograms\"")
  assert string.contains(encoded, "\"gauges\"")
  assert string.contains(encoded, "\"mailboxes\"")
  assert string.contains(encoded, "\"beam\"")

  metrics.reset()
  metrics.stop()
}

pub fn reset_and_reenable_clear_delta_occupancy_gauges_test() {
  metrics.start()
  metrics.set_enabled(True)
  metrics.reset()

  metrics.set_gauge(metrics.gauge_shards_consuming, 12)
  metrics.add_gauge(metrics.gauge_calls_waiting, 7)
  metrics.add_gauge(metrics.gauge_held_deliveries, 4)
  assert metrics.gauge(metrics.gauge_calls_waiting) == 7
  assert metrics.gauge(metrics.gauge_held_deliveries) == 4

  // Reset clears delta occupancy gauges while keeping level gauges.
  metrics.reset()
  assert metrics.gauge(metrics.gauge_calls_waiting) == 0
  assert metrics.gauge(metrics.gauge_held_deliveries) == 0
  assert metrics.gauge(metrics.gauge_shards_consuming) == 12

  // Re-enabling after a disabled window clears stale delta occupancy gauges.
  metrics.add_gauge(metrics.gauge_calls_ringing, 3)
  metrics.set_enabled(False)
  metrics.set_enabled(True)
  assert metrics.gauge(metrics.gauge_calls_ringing) == 0

  metrics.reset()
  metrics.stop()
}

/// Review Findings 5 & 10: live dispatcher gauges survive `metrics.reset()`
/// for quiet running dispatchers, dead dispatchers are pruned automatically,
/// and `snapshot` exports `records_writer_pid`.
pub fn live_gauge_reconciliation_and_writer_pid_in_snapshot_test() {
  metrics.start()
  metrics.set_enabled(True)
  metrics.reset()

  let before = metrics.snapshot(4, 2)
  let base_active =
    doc.get_int(before, ["gauges", "dispatchers_active"]) |> result.unwrap(0)
  let base_waiting =
    doc.get_int(before, ["gauges", "calls_waiting"]) |> result.unwrap(0)
  let base_ringing =
    doc.get_int(before, ["gauges", "calls_ringing"]) |> result.unwrap(0)
  let base_connected =
    doc.get_int(before, ["gauges", "calls_connected"]) |> result.unwrap(0)

  let ready = process.new_subject()
  let alive_pid =
    process.spawn_unlinked(fn() {
      metrics.record_dispatcher_gauges(2, 1, 3)
      process.send(ready, Nil)
      process.sleep_forever()
    })
  let assert Ok(Nil) = process.receive(ready, 1000)

  let dead_pid =
    process.spawn_unlinked(fn() {
      metrics.record_dispatcher_gauges(5, 4, 1)
      process.send(ready, Nil)
    })
  let assert Ok(Nil) = process.receive(ready, 1000)
  process.sleep(20)

  // Reset must preserve the quiet living dispatcher and prune the dead one.
  metrics.reset()
  let snap = metrics.snapshot(4, 2)
  assert doc.get_int(snap, ["gauges", "dispatchers_active"])
    == Ok(base_active + 1)
  assert doc.get_int(snap, ["gauges", "calls_waiting"]) == Ok(base_waiting + 2)
  assert doc.get_int(snap, ["gauges", "calls_ringing"]) == Ok(base_ringing + 1)
  assert doc.get_int(snap, ["gauges", "calls_connected"])
    == Ok(base_connected + 3)
  assert result.is_ok(doc.get_string(snap, ["records_writer_pid"]))

  // Killing the living dispatcher prunes it on the next reconciliation.
  process.kill(alive_pid)
  process.sleep(20)
  let snap2 = metrics.snapshot(4, 2)
  assert doc.get_int(snap2, ["gauges", "dispatchers_active"]) == Ok(base_active)
  assert doc.get_int(snap2, ["gauges", "calls_waiting"]) == Ok(base_waiting)
  let _ = dead_pid
  metrics.reset()
  metrics.stop()
}
