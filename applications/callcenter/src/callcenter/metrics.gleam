//// Lightweight node telemetry for the call center: lock-free counters,
//// fixed-bucket latency histograms, live gauges, bounded ownership
//// transitions, and non-blocking mailbox and BEAM sampling.
////
//// Account IDs and call IDs are never stored here. Telemetry can be toggled
//// live (`set_enabled`) so fixed-load benchmarks can compare instrumentation
//// on and off. Exporting a snapshot reads counters, atomics and
//// `process_info(Pid, message_queue_len)` directly without messaging shards
//// or dispatchers.

import callcenter/system
import gleam/erlang/process.{type Name, type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/otp/actor
import gleam/otp/supervision
import kazoo/doc.{type Value}
import kazoo/util

// --- Counter slots (1..72) -------------------------------------------------

pub const admission_total = 1

pub const admission_admitted = 2

pub const admission_queue_full = 3

pub const admission_no_agents = 4

pub const admission_status_req = 5

pub const admission_status_timeout = 6

pub const admission_status_unknown = 7

pub const admission_publish_ok = 8

pub const admission_publish_err = 9

pub const status_resp_total = 10

pub const status_resp_bytes = 11

pub const status_busy = 12

pub const pickup_req_total = 13

pub const pickup_deadline_missed = 14

pub const passes_total = 15

pub const offers_sent = 16

pub const offers_answered = 17

pub const offers_missed = 18

pub const offers_failed = 19

pub const placement_ticks = 20

pub const placement_probe_ok = 21

pub const placement_probe_err = 22

pub const shard_taken = 23

pub const shard_give_up = 24

pub const shard_retake = 25

pub const shard_consumer_lost = 26

pub const recovery_surveys = 27

pub const recovery_retries = 28

pub const snapshot_hits = 29

pub const snapshot_misses = 30

pub const snapshot_incomplete = 31

pub const reconcile_scans = 32

pub const reconcile_accounts_scanned = 33

pub const reconcile_channel_queries = 34

pub const reconcile_account_queries = 35

pub const records_enqueued = 36

pub const records_saved = 37

pub const records_retries = 38

pub const records_conflicts = 39

pub const records_drops = 40

pub const records_reads = 41

pub const records_writes = 42

pub const records_edit_joined = 43

pub const records_edit_offered = 44

pub const records_edit_offer_outcome = 45

pub const records_edit_answered = 46

pub const records_edit_ended = 47

pub const records_edit_cancelled = 48

pub const records_edit_agent_counter = 49

pub const records_edit_status_change = 50

pub const reconcile_cold_scans = 51

pub const publisher_sent = 52

pub const publisher_dropped_stale = 53

pub const publisher_dropped_err = 54

pub const publisher_barrier_cancelled = 55

pub const stall_fenced = 56

pub const publisher_dropped_revoked = 57

pub const records_unresolved = 58

pub const records_repaired = 59

pub const records_rejected = 60

pub const records_lost_on_stop = 61

pub const reconcile_warm_scans = 62

pub const surveys_cancelled = 63

pub const surveys_queued_total = 64

pub const publisher_track_overflow = 65

pub const placement_membership_errors = 66

pub const queue_status_no_reply = 67

// --- Histogram slots (1..18, values in microseconds) -----------------------

pub const hist_admission_decision_us = 1

pub const hist_admission_publish_us = 2

pub const hist_status_req_us = 3

pub const hist_pickup_req_us = 4

pub const hist_pass_duration_us = 5

pub const hist_eligibility_to_offer_us = 6

pub const hist_placement_tick_us = 7

pub const hist_placement_probe_us = 8

pub const hist_shard_unowned_us = 9

pub const hist_reconcile_scan_us = 10

pub const hist_recovery_survey_us = 11

pub const hist_records_save_us = 12

pub const hist_records_queue_age_us = 13

pub const hist_publisher_channel_us = 14

pub const hist_publisher_enqueue_to_send_us = 15

pub const hist_survey_queue_wait_us = 16

pub const hist_queue_status_us = 17

pub const hist_queue_status_rpc_us = 18

// --- Gauge slots (1..32) ---------------------------------------------------

pub const gauge_shards_assigned = 1

pub const gauge_shards_consuming = 2

pub const gauge_shards_handing = 3

pub const gauge_shards_unowned = 4

pub const gauge_held_deliveries = 5

pub const gauge_dispatchers_active = 6

pub const gauge_calls_waiting = 7

pub const gauge_calls_ringing = 8

pub const gauge_calls_connected = 9

pub const gauge_records_pending = 10

pub const gauge_records_oldest_pending_ms = 11

pub const gauge_surveys_in_flight = 12

pub const gauge_placement_last_pass_ms = 13

pub const gauge_surveys_queued = 14

pub const gauge_members_count = 15

pub const gauge_publisher_track_entries = 16

/// Histogram summary read from the lock-free bucket counters.
pub type HistogramSummary {
  HistogramSummary(
    count: Int,
    sum_us: Int,
    max_us: Int,
    p50_us: Int,
    p95_us: Int,
    p99_us: Int,
    buckets: List(Int),
  )
}

/// Bucket upper bounds in microseconds matching `callcenter_metrics_ffi.erl`.
const bucket_bounds_us = [
  1000, 2000, 5000, 10_000, 25_000, 50_000, 100_000, 250_000, 500_000, 1_000_000,
  3_000_000,
]

// --- Lifecycle -------------------------------------------------------------

/// The transition table's owner, started first in the application tree.
pub fn supervised() -> supervision.ChildSpecification(Nil) {
  supervision.worker(start_owner)
  |> supervision.map_data(fn(_owner) { Nil })
}

pub fn start_owner() -> Result(actor.Started(Subject(Nil)), actor.StartError) {
  actor.new_with_initialiser(5000, fn(self) {
    create()
    actor.initialised(Nil)
    |> actor.returning(self)
    |> Ok
  })
  |> actor.on_message(fn(state, _nothing) { actor.continue(state) })
  |> actor.named(owner_name())
  |> actor.start
}

pub fn owner_name() -> Name(Nil) {
  util.name("callcenter_metrics_owner")
}

/// Create the transition table owned by the calling process (for tests).
pub fn start() -> Nil {
  create()
}

/// Drop the transition table (for tests).
pub fn stop() -> Nil {
  delete()
}

// --- Recording API ---------------------------------------------------------

pub fn inc(slot: Int) -> Nil {
  inc_by(slot, 1)
}

pub fn inc_by(slot: Int, delta: Int) -> Nil {
  ffi_inc(slot, delta)
}

pub fn observe(hist: Int, value_us: Int) -> Nil {
  ffi_observe(hist, value_us)
}

/// Run `f` and record its monotonic elapsed microseconds in `hist`.
pub fn time(hist: Int, f: fn() -> a) -> a {
  case is_enabled() {
    False -> f()
    True -> {
      let started = monotonic_us()
      let result = f()
      ffi_observe(hist, monotonic_us() - started)
      result
    }
  }
}

pub fn set_gauge(slot: Int, value: Int) -> Nil {
  ffi_set_gauge(slot, value)
}

pub fn add_gauge(slot: Int, delta: Int) -> Nil {
  ffi_add_gauge(slot, delta)
}

pub fn transition(kind: String, shard: Int, detail: Int) -> Nil {
  ffi_record_transition(kind, shard, detail)
}

pub fn is_enabled() -> Bool {
  ffi_is_enabled()
}

/// The atomics outlive the application in the same VM. Forced shutdown can
/// skip the final decrements. Begin a fresh occupancy epoch only before the
/// application tree starts, preserving counters and latency history.
@external(erlang, "callcenter_metrics_ffi", "reset_delta_gauges")
pub fn begin_application() -> Nil

pub fn epoch() -> Int {
  ffi_epoch()
}

pub fn set_enabled(enabled: Bool) -> Nil {
  ffi_set_enabled(enabled)
}

pub fn reset() -> Nil {
  ffi_reset()
}

pub fn wall_ms() -> Int {
  ffi_wall_ms()
}

pub fn record_dispatcher_gauges(
  waiting: Int,
  ringing: Int,
  connected: Int,
) -> Nil {
  ffi_record_dispatcher_gauges(waiting, ringing, connected)
}

pub fn clear_dispatcher_gauges() -> Nil {
  ffi_clear_dispatcher_gauges()
}

pub fn reconcile_live_gauges() -> Nil {
  ffi_reconcile_live_gauges()
}

pub fn monotonic_us() -> Int {
  ffi_monotonic_us()
}

pub fn mailbox_len(pid: Pid) -> Int {
  ffi_mailbox_len(pid)
}

// --- Reading & snapshot ----------------------------------------------------

pub fn counter(slot: Int) -> Int {
  ffi_get_counter(slot)
}

pub fn gauge(slot: Int) -> Int {
  case slot == gauge_publisher_track_entries {
    True -> publisher_tracking().0
    False -> ffi_get_gauge(slot)
  }
}

pub fn histogram(slot: Int) -> HistogramSummary {
  let #(count, sum_us, max_us, buckets) = ffi_get_histogram(slot)
  HistogramSummary(
    count: count,
    sum_us: sum_us,
    max_us: max_us,
    p50_us: quantile_us(buckets, count, max_us, 50),
    p95_us: quantile_us(buckets, count, max_us, 95),
    p99_us: quantile_us(buckets, count, max_us, 99),
    buckets: buckets,
  )
}

/// Nearest-rank bucket upper-bound estimate in microseconds for percentile `p`.
pub fn quantile_us(buckets: List(Int), count: Int, max_us: Int, p: Int) -> Int {
  case count <= 0 {
    True -> 0
    False -> {
      let target = { count * p + 99 } / 100
      let target = case target < 1 {
        True -> 1
        False -> target
      }
      walk_buckets(buckets, bucket_bounds_us, 0, target, max_us)
    }
  }
}

fn walk_buckets(
  buckets: List(Int),
  bounds: List(Int),
  seen: Int,
  target: Int,
  max_us: Int,
) -> Int {
  case buckets, bounds {
    [], _ -> max_us
    [n, ..rest_b], [bound, ..rest_u] -> {
      let seen = seen + n
      case seen >= target {
        True -> int.min(bound, max_us)
        False -> walk_buckets(rest_b, rest_u, seen, target, max_us)
      }
    }
    [_, ..], [] -> max_us
  }
}

/// Bounded per-node telemetry snapshot as JSON (`kazoo/doc.Value`), read
/// without calling shards or dispatchers.
pub fn snapshot(shard_count: Int, publisher_count: Int) -> Value {
  let #(procs, run_queue, mem_total, mem_procs, mem_bin, mem_ets, schedulers) =
    ffi_sample_beam()
  let named_mailboxes =
    ffi_sample_named_mailboxes([
      "callcenter_placement",
      "callcenter_records",
      "callcenter_activity",
      "callcenter_reconcile",
      "callcenter_status",
      "callcenter_pickup",
      "callcenter_stall",
      "callcenter_call_snapshots",
    ])
  let #(shard_alive, shard_max, shard_sum) =
    ffi_sample_prefix_mailboxes("callcenter_shard_", shard_count)
  let #(pub_alive, pub_max, pub_sum) =
    ffi_sample_prefix_mailboxes("callcenter_call_publisher_", publisher_count)
  let transitions =
    ffi_transitions()
    |> list.map(fn(t) {
      let #(kind, shard, detail, wall_ms) = t
      doc.object([
        #("kind", doc.String(kind)),
        #("shard", doc.Int(shard)),
        #("detail", doc.Int(detail)),
        #("wall_ms", doc.Int(wall_ms)),
      ])
    })

  doc.object([
    #("node", doc.String(system.node_name())),
    #("collected_at_ms", doc.Int(ffi_wall_ms())),
    #("enabled", doc.Bool(is_enabled())),
    #(
      "records_writer_pid",
      doc.String(ffi_registered_pid("callcenter_records")),
    ),
    #(
      "records_writer_incarnation",
      doc.String(ffi_records_wal_incarnation("callcenter_records")),
    ),
    #("counters", counters_doc()),
    #("histograms", histograms_doc()),
    #("gauges", gauges_doc()),
    #(
      "mailboxes",
      doc.object(
        list.append(
          list.map(named_mailboxes, fn(pair) { #(pair.0, doc.Int(pair.1)) }),
          [
            #(
              "shards",
              doc.object([
                #("alive", doc.Int(shard_alive)),
                #("max_len", doc.Int(shard_max)),
                #("sum_len", doc.Int(shard_sum)),
              ]),
            ),
            #(
              "publishers",
              doc.object([
                #("alive", doc.Int(pub_alive)),
                #("max_len", doc.Int(pub_max)),
                #("sum_len", doc.Int(pub_sum)),
              ]),
            ),
          ],
        ),
      ),
    ),
    #(
      "beam",
      doc.object([
        #("processes", doc.Int(procs)),
        #("run_queue", doc.Int(run_queue)),
        #("mem_total", doc.Int(mem_total)),
        #("mem_processes", doc.Int(mem_procs)),
        #("mem_binary", doc.Int(mem_bin)),
        #("mem_ets", doc.Int(mem_ets)),
        #("schedulers", doc.Int(schedulers)),
      ]),
    ),
    #("transitions", doc.List(transitions)),
  ])
}

fn counters_doc() -> Value {
  doc.object([
    #("admission_total", doc.Int(counter(admission_total))),
    #("admission_admitted", doc.Int(counter(admission_admitted))),
    #("admission_queue_full", doc.Int(counter(admission_queue_full))),
    #("admission_no_agents", doc.Int(counter(admission_no_agents))),
    #("admission_status_req", doc.Int(counter(admission_status_req))),
    #("admission_status_timeout", doc.Int(counter(admission_status_timeout))),
    #("admission_status_unknown", doc.Int(counter(admission_status_unknown))),
    #("admission_publish_ok", doc.Int(counter(admission_publish_ok))),
    #("admission_publish_err", doc.Int(counter(admission_publish_err))),
    #("status_resp_total", doc.Int(counter(status_resp_total))),
    #("status_resp_bytes", doc.Int(counter(status_resp_bytes))),
    #("status_busy", doc.Int(counter(status_busy))),
    #("pickup_req_total", doc.Int(counter(pickup_req_total))),
    #("pickup_deadline_missed", doc.Int(counter(pickup_deadline_missed))),
    #("passes_total", doc.Int(counter(passes_total))),
    #("offers_sent", doc.Int(counter(offers_sent))),
    #("offers_answered", doc.Int(counter(offers_answered))),
    #("offers_missed", doc.Int(counter(offers_missed))),
    #("offers_failed", doc.Int(counter(offers_failed))),
    #(
      "placement_membership_errors",
      doc.Int(counter(placement_membership_errors)),
    ),
    #("placement_ticks", doc.Int(counter(placement_ticks))),
    #("placement_probe_ok", doc.Int(counter(placement_probe_ok))),
    #("placement_probe_err", doc.Int(counter(placement_probe_err))),
    #("shard_taken", doc.Int(counter(shard_taken))),
    #("shard_give_up", doc.Int(counter(shard_give_up))),
    #("shard_retake", doc.Int(counter(shard_retake))),
    #("shard_consumer_lost", doc.Int(counter(shard_consumer_lost))),
    #("recovery_surveys", doc.Int(counter(recovery_surveys))),
    #("recovery_retries", doc.Int(counter(recovery_retries))),
    #("snapshot_hits", doc.Int(counter(snapshot_hits))),
    #("snapshot_misses", doc.Int(counter(snapshot_misses))),
    #("snapshot_incomplete", doc.Int(counter(snapshot_incomplete))),
    #("reconcile_scans", doc.Int(counter(reconcile_scans))),
    #("reconcile_cold_scans", doc.Int(counter(reconcile_cold_scans))),
    #("reconcile_warm_scans", doc.Int(counter(reconcile_warm_scans))),
    #(
      "reconcile_accounts_scanned",
      doc.Int(counter(reconcile_accounts_scanned)),
    ),
    #("reconcile_channel_queries", doc.Int(counter(reconcile_channel_queries))),
    #("reconcile_account_queries", doc.Int(counter(reconcile_account_queries))),
    #("records_enqueued", doc.Int(counter(records_enqueued))),
    #("records_saved", doc.Int(counter(records_saved))),
    #("records_retries", doc.Int(counter(records_retries))),
    #("records_conflicts", doc.Int(counter(records_conflicts))),
    #("records_drops", doc.Int(counter(records_drops))),
    #("records_reads", doc.Int(counter(records_reads))),
    #("records_writes", doc.Int(counter(records_writes))),
    #("records_edit_joined", doc.Int(counter(records_edit_joined))),
    #("records_edit_offered", doc.Int(counter(records_edit_offered))),
    #(
      "records_edit_offer_outcome",
      doc.Int(counter(records_edit_offer_outcome)),
    ),
    #("records_edit_answered", doc.Int(counter(records_edit_answered))),
    #("records_edit_ended", doc.Int(counter(records_edit_ended))),
    #("records_edit_cancelled", doc.Int(counter(records_edit_cancelled))),
    #(
      "records_edit_agent_counter",
      doc.Int(counter(records_edit_agent_counter)),
    ),
    #(
      "records_edit_status_change",
      doc.Int(counter(records_edit_status_change)),
    ),
    #("publisher_sent", doc.Int(counter(publisher_sent))),
    #("publisher_dropped_stale", doc.Int(counter(publisher_dropped_stale))),
    #("publisher_dropped_err", doc.Int(counter(publisher_dropped_err))),
    #(
      "publisher_barrier_cancelled",
      doc.Int(counter(publisher_barrier_cancelled)),
    ),
    #("stall_fenced", doc.Int(counter(stall_fenced))),
    #("publisher_dropped_revoked", doc.Int(counter(publisher_dropped_revoked))),
    #("records_unresolved", doc.Int(counter(records_unresolved))),
    #("records_repaired", doc.Int(counter(records_repaired))),
    #("records_rejected", doc.Int(counter(records_rejected))),
    #("records_lost_on_stop", doc.Int(counter(records_lost_on_stop))),
    #("surveys_cancelled", doc.Int(counter(surveys_cancelled))),
    #("surveys_queued_total", doc.Int(counter(surveys_queued_total))),
    #("queue_status_no_reply", doc.Int(counter(queue_status_no_reply))),
    #("publisher_track_overflow", doc.Int(counter(publisher_track_overflow))),
  ])
}

fn histograms_doc() -> Value {
  doc.object([
    #("admission_decision_us", hist_doc(hist_admission_decision_us)),
    #("admission_publish_us", hist_doc(hist_admission_publish_us)),
    #("queue_status_us", hist_doc(hist_queue_status_us)),
    #("queue_status_rpc_us", hist_doc(hist_queue_status_rpc_us)),
    #("status_req_us", hist_doc(hist_status_req_us)),
    #("pickup_req_us", hist_doc(hist_pickup_req_us)),
    #("pass_duration_us", hist_doc(hist_pass_duration_us)),
    #("eligibility_to_offer_us", hist_doc(hist_eligibility_to_offer_us)),
    #("placement_tick_us", hist_doc(hist_placement_tick_us)),
    #("placement_probe_us", hist_doc(hist_placement_probe_us)),
    #("shard_unowned_us", hist_doc(hist_shard_unowned_us)),
    #("reconcile_scan_us", hist_doc(hist_reconcile_scan_us)),
    #("recovery_survey_us", hist_doc(hist_recovery_survey_us)),
    #("records_save_us", hist_doc(hist_records_save_us)),
    #("records_queue_age_us", hist_doc(hist_records_queue_age_us)),
    #("publisher_channel_us", hist_doc(hist_publisher_channel_us)),
    #(
      "publisher_enqueue_to_send_us",
      hist_doc(hist_publisher_enqueue_to_send_us),
    ),
    #("survey_queue_wait_us", hist_doc(hist_survey_queue_wait_us)),
  ])
}

fn hist_doc(slot: Int) -> Value {
  let h = histogram(slot)
  doc.object([
    #("count", doc.Int(h.count)),
    #("sum_us", doc.Int(h.sum_us)),
    #("max_us", doc.Int(h.max_us)),
    #("p50_us", doc.Int(h.p50_us)),
    #("p95_us", doc.Int(h.p95_us)),
    #("p99_us", doc.Int(h.p99_us)),
  ])
}

@external(erlang, "callcenter_ffi", "pub_track_stats")
fn publisher_tracking() -> #(Int, Int, Int, Int)

fn gauges_doc() -> Value {
  let #(entries, loss_records, pending, oldest_gap_ms) = publisher_tracking()
  ffi_reconcile_live_gauges()
  doc.object([
    #("shards_assigned", doc.Int(gauge(gauge_shards_assigned))),
    #("shards_consuming", doc.Int(gauge(gauge_shards_consuming))),
    #("shards_handing", doc.Int(gauge(gauge_shards_handing))),
    #("shards_unowned", doc.Int(gauge(gauge_shards_unowned))),
    #("held_deliveries", doc.Int(gauge(gauge_held_deliveries))),
    #("dispatchers_active", doc.Int(gauge(gauge_dispatchers_active))),
    #("calls_waiting", doc.Int(gauge(gauge_calls_waiting))),
    #("calls_ringing", doc.Int(gauge(gauge_calls_ringing))),
    #("calls_connected", doc.Int(gauge(gauge_calls_connected))),
    #("records_pending", doc.Int(gauge(gauge_records_pending))),
    #(
      "records_oldest_pending_ms",
      doc.Int(gauge(gauge_records_oldest_pending_ms)),
    ),
    #("surveys_in_flight", doc.Int(gauge(gauge_surveys_in_flight))),
    #("surveys_queued", doc.Int(gauge(gauge_surveys_queued))),
    #("placement_last_pass_ms", doc.Int(gauge(gauge_placement_last_pass_ms))),
    #("members_count", doc.Int(gauge(gauge_members_count))),
    #("publisher_track_entries", doc.Int(entries)),
    #("publisher_loss_records", doc.Int(loss_records)),
    #("publisher_pending_sequences", doc.Int(pending)),
    #("publisher_oldest_gap_ms", doc.Int(oldest_gap_ms)),
  ])
}

// --- FFI -------------------------------------------------------------------

@external(erlang, "callcenter_metrics_ffi", "create")
fn create() -> Nil

@external(erlang, "callcenter_metrics_ffi", "delete")
fn delete() -> Nil

@external(erlang, "callcenter_metrics_ffi", "is_enabled")
fn ffi_is_enabled() -> Bool

@external(erlang, "callcenter_metrics_ffi", "set_enabled")
fn ffi_set_enabled(enabled: Bool) -> Nil

@external(erlang, "callcenter_metrics_ffi", "epoch")
fn ffi_epoch() -> Int

@external(erlang, "callcenter_metrics_ffi", "inc")
fn ffi_inc(slot: Int, delta: Int) -> Nil

@external(erlang, "callcenter_metrics_ffi", "observe")
fn ffi_observe(hist: Int, value_us: Int) -> Nil

@external(erlang, "callcenter_metrics_ffi", "set_gauge")
fn ffi_set_gauge(slot: Int, value: Int) -> Nil

@external(erlang, "callcenter_metrics_ffi", "add_gauge")
fn ffi_add_gauge(slot: Int, delta: Int) -> Nil

@external(erlang, "callcenter_metrics_ffi", "get_counter")
fn ffi_get_counter(slot: Int) -> Int

@external(erlang, "callcenter_metrics_ffi", "get_gauge")
fn ffi_get_gauge(slot: Int) -> Int

@external(erlang, "callcenter_metrics_ffi", "get_histogram")
fn ffi_get_histogram(slot: Int) -> #(Int, Int, Int, List(Int))

@external(erlang, "callcenter_metrics_ffi", "record_transition")
fn ffi_record_transition(kind: String, shard: Int, detail: Int) -> Nil

@external(erlang, "callcenter_metrics_ffi", "transitions")
fn ffi_transitions() -> List(#(String, Int, Int, Int))

@external(erlang, "callcenter_metrics_ffi", "reset")
fn ffi_reset() -> Nil

@external(erlang, "callcenter_metrics_ffi", "monotonic_us")
fn ffi_monotonic_us() -> Int

@external(erlang, "callcenter_metrics_ffi", "wall_ms")
fn ffi_wall_ms() -> Int

@external(erlang, "callcenter_metrics_ffi", "sample_beam")
fn ffi_sample_beam() -> #(Int, Int, Int, Int, Int, Int, Int)

@external(erlang, "callcenter_metrics_ffi", "sample_named_mailboxes")
fn ffi_sample_named_mailboxes(names: List(String)) -> List(#(String, Int))

@external(erlang, "callcenter_metrics_ffi", "sample_prefix_mailboxes")
fn ffi_sample_prefix_mailboxes(prefix: String, count: Int) -> #(Int, Int, Int)

@external(erlang, "callcenter_metrics_ffi", "mailbox_len")
fn ffi_mailbox_len(pid: Pid) -> Int

@external(erlang, "callcenter_metrics_ffi", "registered_pid")
fn ffi_registered_pid(name: String) -> String

@external(erlang, "callcenter_ffi", "records_wal_incarnation")
fn ffi_records_wal_incarnation(scope: String) -> String

@external(erlang, "callcenter_metrics_ffi", "record_dispatcher_gauges")
fn ffi_record_dispatcher_gauges(
  waiting: Int,
  ringing: Int,
  connected: Int,
) -> Nil

@external(erlang, "callcenter_metrics_ffi", "clear_dispatcher_gauges")
fn ffi_clear_dispatcher_gauges() -> Nil

@external(erlang, "callcenter_metrics_ffi", "reconcile_live_gauges")
fn ffi_reconcile_live_gauges() -> Nil
