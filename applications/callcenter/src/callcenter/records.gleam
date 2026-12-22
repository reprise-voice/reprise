//// The durable record of what happened: the `queue_call` and
//// `agent_status_change` documents, and the counters on `callcenter_agent`.
////
//// Requirement 0.4 and 1.9: history is in the monthly account database as it
//// happens, never only in a process. A caller's whole passage through a
//// queue is one `queue_call` document, keyed by the passage -- call id,
//// queue and the second they joined, see `passage_id` -- and written to the
//// month they joined in, so a member redelivered to another node keeps the
//// document they already had and a caller who moves on to a second queue
//// gets a second one. Every availability change is one
//// `agent_status_change` document, which is the status log in 1.7.
////
//// All of it goes through one writer actor per node. Two reasons, and the
//// second is the important one:
////
//// - The dispatcher must not wait on a database. An offer that took 200 ms
////   because a document was slow to save is 200 ms in which no other caller
////   in that account is connected.
//// - A document is read, changed and written, and two of those interleaved
////   lose one of the changes. Serialising them on one process is the cheapest
////   version of that which does not need a conflict loop.
////
//// A write the datastore did not take is held and tried again
//// (`callcenter/records/backlog`): in order per document, once however
//// often it is tried, for up to an hour. Dispatch carries on meanwhile,
//// which is requirement 0.5's "database unavailable" row. A write that lost
//// a race with another node's -- the `callcenter_agent` document is also
//// written by `callcenter/availability` -- is read and made again at once.

import callcenter/ask
import callcenter/call/originate
import callcenter/metrics
import callcenter/records/backlog.{type Backlog, type Failure, Pending, Refused}
import callcenter/system
import callcenter/types.{
  type CancelReason, type EndResult, type Member, type OfferId, AgentHangup,
  CallerHangup, Completed, ExitKey, FailedBridge, Hangup, NoAgentTimeout,
  Quarantined, QueueDeleted, QueueFull, Timeout, Transfer, Transferred,
}
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Name, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/supervision
import gleam/result
import gleam/set
import gleam/string
import kazoo/doc.{type Value}
import kazoo/kazoo.{type Error, type Kazoo, Invalid, NotFound}
import kazoo/listener
import kazoo/modb
import kazoo/util

/// The `pvt_type` of a caller's passage through a queue.
pub const queue_call_type = "queue_call"

/// The `pvt_type` of one availability change.
pub const status_change_type = "agent_status_change"

/// The `pvt_type` of an agent's availability document.
pub const agent_type = "callcenter_agent"

/// The `pvt_type` of a durable counter-reconciliation marker document.
pub const repair_type = "callcenter_repair"

/// Document id for a durable repair marker in an account database.
pub fn repair_document_id(target: String, op_id: String) -> String {
  "callcenter_repair-"
  <> escape_op_segment(target)
  <> ":"
  <> escape_op_segment(op_id)
}

/// Where a document lives.
pub type Where {
  /// The account's database, by document id.
  Account(account_id: String)
  /// The month `at` falls in, by document id.
  Month(account_id: String, at: Int)
}

/// Result of evaluating a guarded passage transition against the latest
/// document revision (including after conflict retries).
pub type Transition {
  /// The passage document changed; save it and execute derived follow-up
  /// counter edits.
  Committed(document: Value, follow_up: List(Edit))
  /// The passage already held this exact transition (replay); skip rewriting
  /// the passage document, and execute repair follow-up edits using the
  /// persisted winner and times.
  MatchedReplay(document: Value, follow_up: List(Edit))
  /// The passage already moved to a conflicting or terminal state; leave the
  /// document unchanged and produce zero follow-up counter edits.
  Rejected(document: Value, reason: String)
}

/// One change to one document: read it, change it, write it back.
pub type Edit {
  Change(
    where: Where,
    doc_id: String,
    kind: String,
    update: fn(Option(Value)) -> Value,
  )
  /// A change with a deterministic cross-writer operation id (`op_id`) and
  /// optional event timestamp (`event_at`) for provable replay-window checks.
  /// Returning `None` from `update` skips writing (e.g. prior-login event).
  ChangeStamped(
    where: Where,
    doc_id: String,
    kind: String,
    op_id: String,
    event_at: Option(Int),
    /// Only for a close with a persisted winner. A node can die between
    /// the passage save and the separate agent answer credit.
    answer: Option(Edit),
    update: fn(Option(Value)) -> Result(Option(Value), String),
  )
  /// The first join of a new delivery has no legacy document to locate.
  /// Insert without a revision. A conflict re-enters normal read/modify/write.
  FreshJoin(member: Member, update: fn(Option(Value)) -> Value)
  /// The same for a caller's `queue_call`, which is found by its passage
  /// and, when `legacy` is set and nothing is there, by the call id alone:
  /// see `passage_id`.
  ChangePassage(
    member: Member,
    legacy: Bool,
    update: fn(Option(Value)) -> Value,
  )
  /// A guarded passage transition evaluated against the latest revision on
  /// every attempt (including conflict retries) that distinguishes committed
  /// changes, matching replays, and rejected changes, and derives follow-up
  /// counter work from the accepted passage state.
  TransitionPassage(
    member: Member,
    legacy: Bool,
    transition: fn(Option(Value)) -> Transition,
  )
}

pub type Message {
  Write(Edit)
  /// A write already recorded in the node-local ETS journal under `op_seq`
  /// before being sent to the writer's mailbox, so a crash before dequeue
  /// never loses it.
  WriteJournaled(op_seq: Int, edit: Edit, enqueued_us: Int)
  /// Try the writes held again.
  Retry
  /// Periodic bounded wake-up for named WAL-backed writers so an unannounced
  /// ETS journal entry (sender interrupted between append and mailbox send) is
  /// discovered and persisted even when the writer is quiet and healthy.
  WalSweep
  /// Answer once everything sent before this has been written, or is held
  /// for the datastore to come back: what a test and `sup` need and nothing
  /// on the call path does.
  Flush(done: Subject(Nil))
  /// Strict drain barrier: retry any held writes and answer `Ok(Nil)` only
  /// when zero held writes remain, or `Error(reason)` if work could not save.
  Barrier(done: Subject(Result(Nil, String)))
  Stop(done: Subject(Nil))
}

/// What the writer reads and writes through: the datastore on a node, a
/// map with faults in the tests.
pub type Store {
  Store(
    /// One document, by where and id.
    read: fn(Where, String) -> Result(Value, Error),
    /// One document, by where, id and `pvt_type`. The document carries its
    /// `_id`, and its `_rev` when it replaces one.
    save: fn(Where, String, String, Value) -> Result(Nil, Error),
  )
}

/// The datastore a node writes to.
pub fn live_store(kz: Kazoo) -> Store {
  Store(
    read: fn(where, doc_id) {
      case where {
        Account(account_id) ->
          kz.datamgr.open_doc(kazoo.account_db(account_id), doc_id)
        Month(account_id, at) -> modb.open_doc(account_id, doc_id, at: Some(at))
      }
    },
    save: fn(where, _doc_id, kind, document) {
      case where {
        Account(account_id) ->
          kz.datamgr.save_doc(
            kazoo.account_db(account_id),
            document
              |> doc.set(["pvt_type"], doc.String(kind))
              |> doc.set(["pvt_account_id"], doc.String(account_id)),
          )
        Month(account_id, at) ->
          modb.save_doc(account_id, document, kind: kind, at: Some(at))
      }
      |> result.replace(Nil)
    },
  )
}

pub fn name() -> Name(Message) {
  util.name("callcenter_records")
}

fn subject() -> Subject(Message) {
  process.named_subject(name())
}

fn running() -> Bool {
  case process.named(name()) {
    Ok(_pid) -> True
    Error(_) -> False
  }
}

fn send(edit: Edit) -> Nil {
  send_to(name(), edit)
}

/// Submit an edit to a named writer, journaling it into the node-local ETS
/// journal BEFORE enqueuing it to the writer's mailbox so a crash before
/// dequeue never loses accepted work. When the writer is not running after
/// having started on this node, records a persistent unresolved drop.
pub fn send_to(writer_name: Name(Message), edit: Edit) -> Nil {
  let scope = name_to_scope(writer_name)
  case process.named(writer_name) {
    Error(Nil) ->
      case records_wal_detached_drop(scope) {
        True -> {
          metrics.inc(metrics.records_drops)
          metrics.inc(metrics.records_unresolved)
          system.log_error(
            "the record writer is not running: dropped edit while detached",
          )
        }
        False -> Nil
      }
    Ok(_pid) -> {
      let op_seq = records_wal_append(scope, edit, monotonic_ms())
      metrics.inc(metrics.records_enqueued)
      process.send(
        process.named_subject(writer_name),
        WriteJournaled(op_seq, edit, metrics.monotonic_us()),
      )
    }
  }
}

/// Current monotonic incarnation identifier of the named `callcenter_records`
/// writer (`"none"` if not started). Survives PID reuse across restarts.
pub fn writer_incarnation() -> String {
  records_wal_incarnation("callcenter_records")
}

/// Clear any node-local WAL state for `name`. Intended for test harnesses that
/// swap out an unrelated registered writer for an isolated fake datastore.
pub fn reset_wal_for_test(name: Name(Message)) -> Nil {
  records_wal_reset(name_to_scope(name))
}

/// Wait until everything asked for so far has been written, or is held for
/// the datastore to come back.
///
/// Through `callcenter/ask`: a writer that is stuck on a datastore, or that
/// is restarting, is logged and waited for no longer, rather than being the
/// crash of whoever asked.
pub fn flush() -> Nil {
  case running() {
    False -> Nil
    True ->
      case ask.call(subject(), 30_000, Flush) {
        Ok(Nil) -> Nil
        Error(failure) ->
          system.log_error(
            "the record writer did not flush: " <> ask.describe(failure),
          )
      }
  }
}

/// Strict writer drain barrier bounded by `timeout_ms`: processes every queued
/// write, retries any held writes, and answers `Ok(Nil)` only when zero held
/// writes remain.
pub fn barrier(timeout_ms: Int) -> Result(Nil, String) {
  case running() {
    False -> Error("not_running")
    True ->
      case ask.call(subject(), int.max(1, timeout_ms), Barrier) {
        Ok(result) -> result
        Error(failure) -> Error(ask.describe(failure))
      }
  }
}

// --- The actor -------------------------------------------------------------

type State {
  State(
    self: Subject(Message),
    writer: Writer,
    now_ms: fn() -> Int,
    /// A `Retry` is on its way.
    retrying: Bool,
    /// Node-local ETS WAL scope for named writers. Durability contract:
    /// protects accepted writes and unresolved counts across record-writer
    /// process crashes and interrupted senders within one BEAM VM; full VM
    /// or WAL-owner loss requires external/MODB reconciliation.
    wal_scope: Option(String),
  )
}

pub fn supervised(kz: Kazoo) -> supervision.ChildSpecification(Nil) {
  supervision.worker(fn() { start(kz) })
  |> supervision.map_data(fn(_started) { Nil })
}

pub fn start(
  kz: Kazoo,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  // The ids of this writer's writes: unique to it among every writer that
  // ever wrote a document, so that a document never shows another's write
  // as this one's.
  start_with(Some(name()), live_store(kz), kz.random(12) <> "-", monotonic_ms)
}

/// Start one: named on a node, anonymous over a test's store and clock.
const wal_sweep_ms = 100

pub fn start_with(
  name: Option(Name(Message)),
  store: Store,
  prefix: String,
  now_ms: fn() -> Int,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  let wal_scope = option.map(name, name_to_scope)
  let builder =
    actor.new_with_initialiser(1000, fn(self) {
      let base_writer = writer(store, prefix)
      let init_writer = case wal_scope {
        None -> base_writer
        Some(scope) -> {
          let unresolved = records_wal_start(scope)
          process.send(self, WalSweep)
          Writer(..base_writer, wal_scope: wal_scope, unresolved: unresolved)
        }
      }
      let init_state =
        State(self:, writer: init_writer, now_ms:, retrying: False, wal_scope:)
      actor.initialised(init_state)
      |> actor.returning(self)
      |> Ok
    })
    |> actor.on_message(handle)
  case name {
    Some(name) -> actor.named(builder, name)
    None -> builder
  }
  |> actor.start
}

/// A sweep may see a whole mailbox of normal writes. Attempt them directly
/// in journal order, just like the notifications, before using retry capacity.
fn write_journal(
  writer: Writer,
  entries: List(#(Int, Edit, Int)),
  now: Int,
) -> Writer {
  let mono_now = monotonic_ms()
  list.fold(entries, writer, fn(w, entry) {
    let #(seq, edit, since) = entry
    // A sweep can get here before the corresponding mailbox notification.
    // Observe the actual start of each write, including earlier work in the batch.
    metrics.observe(
      metrics.hist_records_queue_age_us,
      int.max(0, monotonic_ms() - since) * 1000,
    )
    write_op(w, edit, Some(seq), now - int.max(0, mono_now - since))
  })
}

const sweep_batch = 128

/// Process each committed, unclaimed predecessor once, in journal order.
/// The index excludes held edits, so even during an outage a normal in-order
/// notification only checks the first unclaimed sequence. A delayed insert
/// remains discoverable because we never discard a sequence by high-water mark.
fn drain_older_wal(
  writer: Writer,
  before_seq: Option(Int),
  writer_now: Int,
) -> Writer {
  case writer.wal_scope, before_seq {
    Some(scope), Some(max_seq) ->
      write_journal(
        writer,
        records_wal_unclaimed_before(scope, max_seq),
        writer_now,
      )
    _, _ -> writer
  }
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Write(edit) -> {
      let now = state.now_ms()
      let op_seq = wal_append_opt(state.wal_scope, edit)
      let writer =
        drain_older_wal(state.writer, op_seq, now)
        |> write_op(edit, op_seq, now)
      State(..state, writer: writer)
      |> scheduled
      |> actor.continue
    }
    WriteJournaled(op_seq, edit, enqueued_us) -> {
      // Claiming a held edit and acknowledging a saved one both remove
      // its unclaimed index entry. Late mailbox notifications can be skipped.
      let already_handled = case state.wal_scope {
        Some(scope) -> !records_wal_is_unclaimed(scope, op_seq)
        None -> False
      }
      case already_handled {
        True -> actor.continue(state)
        False -> {
          let now = state.now_ms()
          let writer = drain_older_wal(state.writer, Some(op_seq), now)
          let age_us = metrics.monotonic_us() - enqueued_us
          case age_us >= 0 {
            True -> metrics.observe(metrics.hist_records_queue_age_us, age_us)
            False -> Nil
          }
          let writer = write_op(writer, edit, Some(op_seq), now)
          State(..state, writer: writer)
          |> scheduled
          |> actor.continue
        }
      }
    }
    WalSweep ->
      case state.wal_scope {
        None -> actor.continue(state)
        Some(scope) -> {
          let batch = records_wal_batch(scope, sweep_batch)
          let writer = write_journal(state.writer, batch, state.now_ms())
          case list.length(batch) == sweep_batch {
            True -> process.send(state.self, WalSweep)
            False -> {
              process.send_after(state.self, wal_sweep_ms, WalSweep)
              Nil
            }
          }
          State(..state, writer:) |> scheduled |> actor.continue
        }
      }
    Retry -> {
      let writer = retry(state.writer, state.now_ms())
      State(..state, retrying: False, writer:) |> scheduled |> actor.continue
    }
    Flush(done) -> {
      process.send(done, Nil)
      actor.continue(state)
    }
    Barrier(done) ->
      case state.wal_scope {
        Some(scope) ->
          case records_wal_attached(scope) {
            False -> {
              process.send(done, Error("journal_unavailable"))
              actor.continue(state)
            }
            True -> drain_barrier(state, done)
          }
        None -> drain_barrier(state, done)
      }
    Stop(done) -> {
      case held(state.writer) {
        0 -> Nil
        count -> {
          metrics.inc_by(metrics.records_lost_on_stop, count)
          metrics.inc_by(metrics.records_unresolved, count)
          system.log_error(
            "the record writer stopped holding "
            <> int.to_string(count)
            <> " write(s) the datastore never took; they are lost",
          )
        }
      }
      case state.wal_scope {
        Some(scope) -> records_wal_clear(scope)
        None -> Nil
      }
      metrics.set_gauge(metrics.gauge_records_pending, 0)
      metrics.set_gauge(metrics.gauge_records_oldest_pending_ms, 0)
      process.send(done, Nil)
      actor.stop()
    }
  }
}

fn drain_barrier(
  state: State,
  done: Subject(Result(Nil, String)),
) -> actor.Next(State, Message) {
  // Authoritative journal drain (Finding C): adopt any unannounced ops
  // already in the ETS journal (e.g. sender died between append and send),
  // drain them without needing a restart, and certify `Ok(Nil)` ONLY when
  // held == 0, unresolved == 0, and zero unacknowledged journal ops remain.
  let now = state.now_ms()
  let writer = case held(state.writer) > 0 {
    True -> retry(state.writer, now)
    False -> state.writer
  }
  let writer = case state.wal_scope {
    Some(scope) -> write_journal(writer, records_wal_unclaimed(scope), now)
    None -> writer
  }
  let remaining_wal = case state.wal_scope {
    Some(scope) -> list.length(records_wal_pending_ops(scope))
    None -> 0
  }
  case int.max(held(writer), remaining_wal), unresolved(writer) {
    0, 0 -> process.send(done, Ok(Nil))
    0, u -> process.send(done, Error("unresolved_writes:" <> int.to_string(u)))
    remaining, _ ->
      process.send(done, Error("held_writes:" <> int.to_string(remaining)))
  }
  State(..state, writer: writer)
  |> scheduled
  |> actor.continue
}

/// A `Retry` sent after the writer's wait, when it holds writes and none is
/// on its way.
fn scheduled(state: State) -> State {
  case state.retrying, retry_in(state.writer) {
    False, Some(wait_ms) -> {
      process.send_after(state.self, wait_ms, Retry)
      State(..state, retrying: True)
    }
    _, _ -> state
  }
}

// --- The writer ------------------------------------------------------------

type HeldOp {
  HeldOp(edit: Edit, op_seq: Option(Int))
}

/// The writer's state, apart from its process: what it writes through, the
/// writes it holds and how long it waits before trying them again. A test
/// drives it directly, with a clock of its own.
pub opaque type Writer {
  Writer(
    store: Store,
    /// Every writer-local write's id is this and a number.
    prefix: String,
    serial: Int,
    held: Backlog(HeldOp),
    /// The last write tried did not reach the datastore. Until one does,
    /// a new write is held without being tried: a writer that tried each
    /// one against a datastore that answers in its connect timeout would
    /// fall minutes behind its mailbox.
    away: Bool,
    wait_ms: Int,
    /// How many recent write ids agent documents retain (`backlog.agent_stamps_kept`
    /// by default; configurable in tests to compare 8, 32, and 64).
    agent_stamps_kept: Int,
    /// Number of dropped or past-window unresolved writes observed by this
    /// writer instance so `Barrier` cannot certify a clean drain after loss.
    unresolved: Int,
    /// Optional ETS journal scope for named writers.
    wal_scope: Option(String),
  )
}

pub fn writer(store: Store, prefix: String) -> Writer {
  writer_with_agent_stamps(store, prefix, backlog.agent_stamps_kept)
}

/// Start a writer with an explicit stamp retention limit on `callcenter_agent`
/// documents (for testing and comparing 8, 32, and 64).
pub fn writer_with_agent_stamps(
  store: Store,
  prefix: String,
  agent_stamps_kept: Int,
) -> Writer {
  Writer(
    store: store,
    prefix: prefix,
    serial: 0,
    held: backlog.new(),
    away: False,
    wait_ms: backlog.first_retry_ms,
    agent_stamps_kept: int.max(agent_stamps_kept, 1),
    unresolved: 0,
    wal_scope: None,
  )
}

fn wal_append_opt(scope: Option(String), edit: Edit) -> Option(Int) {
  case scope {
    Some(s) -> Some(records_wal_append(s, edit, monotonic_ms()))
    None -> None
  }
}

fn wal_ack_opt(scope: Option(String), op_seq: Option(Int)) -> Nil {
  case scope, op_seq {
    Some(s), Some(seq) -> records_wal_ack(s, seq)
    _, _ -> Nil
  }
}

fn wal_add_unresolved_opt(scope: Option(String), delta: Int) -> Nil {
  case scope, delta > 0 {
    Some(s), True -> records_wal_add_unresolved(s, delta)
    _, _ -> Nil
  }
}

/// How many writes are held.
pub fn held(writer: Writer) -> Int {
  backlog.size(writer.held)
}

/// How many writes this writer instance gave up on or flagged past-window.
pub fn unresolved(writer: Writer) -> Int {
  writer.unresolved
}

/// How long until the writes held are tried again; `None` when none is.
pub fn retry_in(writer: Writer) -> Option(Int) {
  case backlog.size(writer.held) {
    0 -> None
    _held -> Some(writer.wait_ms)
  }
}

/// Write one change: now, or -- when the datastore is away, or the document
/// has a write held that it must follow -- once the writes held are tried
/// again.
pub fn write(writer: Writer, edit: Edit, now_ms: Int) -> Writer {
  write_op(writer, edit, None, now_ms)
}

fn write_op(
  writer: Writer,
  edit: Edit,
  op_seq: Option(Int),
  now_ms: Int,
) -> Writer {
  let #(id, writer) = case edit {
    ChangeStamped(op_id:, ..) -> #(op_id, writer)
    _ -> #(
      writer.prefix <> int.to_string(writer.serial),
      Writer(..writer, serial: writer.serial + 1),
    )
  }
  let key = key_of(edit)
  let pending = Pending(id: id, write: HeldOp(edit, op_seq), since_ms: now_ms)
  let writer = case writer.away || backlog.holds(writer.held, key) {
    True -> hold(writer, key, pending)
    False ->
      case persist(writer, pending, now_ms) {
        Ok(saved) -> saved
        Error(reason) -> {
          system.log_error(
            "the datastore did not take a write ("
            <> reason
            <> "); holding writes and trying again",
          )
          hold(Writer(..writer, away: True), key, pending)
        }
      }
  }
  update_pending_gauges(writer, now_ms)
  writer
}

fn flag_unresolved(writer: Writer, count: Int) -> Writer {
  wal_add_unresolved_opt(writer.wal_scope, count)
  Writer(..writer, unresolved: writer.unresolved + count)
}

/// Immediate writes and retries share the same commit point. Every child
/// must finish or enter the journal before its parent can be acknowledged.
fn persist(
  writer: Writer,
  pending: backlog.Pending(HeldOp),
  now_ms: Int,
) -> Result(Writer, String) {
  let HeldOp(edit, op_seq) = pending.write
  let result =
    metrics.time(metrics.hist_records_save_us, fn() {
      attempt(writer.store, pending.id, edit, writer.agent_stamps_kept)
    })
  case result {
    Ok(#(follow_up, had_unresolved)) -> {
      metrics.inc(metrics.records_saved)
      let writer = case had_unresolved {
        True -> flag_unresolved(writer, 1)
        False -> writer
      }
      let writer =
        list.fold(follow_up, writer, fn(w, next) {
          write_op(w, next, None, now_ms)
        })
      wal_ack_opt(writer.wal_scope, op_seq)
      Ok(writer)
    }
    Error(#(Refused, reason)) -> {
      given_up(writer.store, edit, reason)
      let writer = flag_unresolved(writer, 1)
      wal_ack_opt(writer.wal_scope, op_seq)
      Ok(writer)
    }
    Error(#(_, reason)) -> Error(reason)
  }
}

fn update_pending_gauges(writer: Writer, now_ms: Int) -> Nil {
  case metrics.is_enabled() {
    False -> Nil
    True -> {
      metrics.set_gauge(
        metrics.gauge_records_pending,
        backlog.size(writer.held),
      )
      let oldest_ms = case backlog.oldest_since_ms(writer.held) {
        None -> 0
        Some(since_ms) -> int.max(0, now_ms - since_ms)
      }
      metrics.set_gauge(metrics.gauge_records_oldest_pending_ms, oldest_ms)
    }
  }
}

fn hold(
  writer: Writer,
  key: String,
  pending: backlog.Pending(HeldOp),
) -> Writer {
  // Follow-ups start without a sequence. Only journal them if deferred.
  let op = case pending.write.op_seq {
    Some(_) -> pending.write
    None ->
      HeldOp(
        pending.write.edit,
        wal_append_opt(writer.wal_scope, pending.write.edit),
      )
  }
  case writer.wal_scope, op.op_seq {
    Some(scope), Some(seq) -> records_wal_claim(scope, seq)
    _, _ -> Nil
  }
  let #(held, dropped) =
    backlog.add(writer.held, key, Pending(..pending, write: op), backlog.most)
  discard(Writer(..writer, held:), dropped, "more than the most writes held")
}

fn discard(
  writer: Writer,
  lost: List(backlog.Pending(HeldOp)),
  reason: String,
) -> Writer {
  case lost {
    [] -> writer
    _ -> {
      let writer = flag_unresolved(writer, list.length(lost))
      list.each(lost, fn(item) {
        given_up(writer.store, item.write.edit, reason)
        wal_ack_opt(writer.wal_scope, item.write.op_seq)
      })
      writer
    }
  }
}

/// Try the writes held: every document's in turn, each document's oldest
/// first, until the datastore does not take one. That document goes to
/// the back, and the round is over.
pub fn retry(writer: Writer, now_ms: Int) -> Writer {
  metrics.inc(metrics.records_retries)
  let #(held, expired) = backlog.expire(writer.held, now_ms, backlog.oldest_ms)
  let writer =
    discard(
      Writer(..writer, held:),
      expired,
      "held longer than the longest a write is held",
    )
  let writer = round(writer, backlog.size(held), now_ms)
  update_pending_gauges(writer, now_ms)
  writer
}

fn round(writer: Writer, before: Int, now_ms: Int) -> Writer {
  case backlog.next(writer.held) {
    None -> {
      // Nothing left, and nothing tried when every write held had expired:
      // the next write finds out whether the datastore is back.
      case writer.away, before {
        True, tried if tried > 0 ->
          system.log(
            "the datastore is back: "
            <> int.to_string(tried)
            <> " held write(s) done",
          )
        _, _ -> Nil
      }
      Writer(..writer, away: False, wait_ms: backlog.first_retry_ms)
    }
    Some(#(key, pending)) -> {
      // Keep children behind already queued operations while draining.
      let next =
        Writer(..writer, held: backlog.done(writer.held, key), away: True)
      case persist(next, pending, now_ms) {
        Ok(saved) -> round(saved, before, now_ms)
        Error(_) ->
          Writer(
            ..writer,
            held: backlog.later(writer.held, key),
            away: True,
            wait_ms: backlog.backoff(writer.wait_ms),
          )
      }
    }
  }
}

fn given_up(store: Store, edit: Edit, reason: String) -> Nil {
  metrics.inc(metrics.records_drops)
  metrics.inc(metrics.records_unresolved)
  let #(account_id, kind, doc_id, op_id) = case edit {
    Change(where, doc_id, kind, _update) -> #(
      account_of(where),
      kind,
      doc_id,
      kind <> ":" <> doc_id,
    )
    ChangeStamped(where, doc_id, kind, op_id, ..) -> #(
      account_of(where),
      kind,
      doc_id,
      op_id,
    )
    FreshJoin(member, _)
    | ChangePassage(member, _legacy, _update)
    | TransitionPassage(member, _legacy, _transition) -> #(
      member.account_id,
      queue_call_type,
      passage_id(member),
      "passage:" <> passage_id(member),
    )
  }
  case record_durable_repair(store, account_id, doc_id, kind, op_id, reason) {
    Ok(Nil) -> Nil
    Error(#(_, why)) ->
      system.log_error(
        "could not save repair marker for " <> doc_id <> ": " <> why,
      )
  }
  system.log_error(
    "could not write " <> kind <> " " <> doc_id <> ", given up: " <> reason,
  )
}

fn account_of(where: Where) -> String {
  case where {
    Account(account_id) | Month(account_id, _) -> account_id
  }
}

fn record_durable_repair(
  store: Store,
  account_id: String,
  target_doc_id: String,
  target_kind: String,
  op_id: String,
  reason: String,
) -> Result(Nil, #(Failure, String)) {
  let repair_id = repair_document_id(target_doc_id, op_id)
  use existing <- result.try(read_through(store, Account(account_id), repair_id))
  let repair_doc =
    doc.object([
      #("op_id", doc.String(op_id)),
      #("target_doc_id", doc.String(target_doc_id)),
      #("target_kind", doc.String(target_kind)),
      #("reason", doc.String(reason)),
      #("resolved", doc.Bool(False)),
    ])
    |> attach_id_and_rev(repair_id, existing)
  store.save(Account(account_id), repair_id, repair_type, repair_doc)
  |> result.map_error(failed)
}

/// The document a change is to, for keeping changes to one document in
/// order.
fn key_of(edit: Edit) -> String {
  case edit {
    Change(Account(account_id), doc_id, _kind, _update)
    | ChangeStamped(Account(account_id), doc_id, ..) ->
      "account/" <> account_id <> "/" <> doc_id
    Change(Month(account_id, _at), doc_id, _kind, _update)
    | ChangeStamped(Month(account_id, _at), doc_id, ..) ->
      "month/" <> account_id <> "/" <> doc_id
    FreshJoin(member, _)
    | ChangePassage(member, _legacy, _update)
    | TransitionPassage(member, _legacy, _transition) ->
      "passage/" <> member.account_id <> "/" <> passage_id(member)
  }
}

/// One write, read again and made again at once when it lost a race, up to
/// `backlog.races` times; a write that keeps losing waits with the rest.
fn attempt(
  store: Store,
  id: String,
  edit: Edit,
  agent_stamps_kept: Int,
) -> Result(#(List(Edit), Bool), #(Failure, String)) {
  attempt_racing(store, id, edit, agent_stamps_kept, backlog.races)
}

fn attempt_racing(
  store: Store,
  id: String,
  edit: Edit,
  agent_stamps_kept: Int,
  left: Int,
) -> Result(#(List(Edit), Bool), #(Failure, String)) {
  case try_once(store, id, edit, agent_stamps_kept) {
    Error(#(backlog.Raced, _reason)) if left > 1 -> {
      metrics.inc(metrics.records_conflicts)
      // An earlier write may already have landed, including one whose
      // acknowledgement was lost. Re-read its stamps and preserve its fields.
      let next = case edit {
        FreshJoin(member, update) -> ChangePassage(member, False, update)
        _ -> edit
      }
      attempt_racing(store, id, next, agent_stamps_kept, left - 1)
    }
    Error(#(backlog.Raced, reason)) -> {
      metrics.inc(metrics.records_conflicts)
      Error(#(backlog.Away, reason))
    }
    tried -> tried
  }
}

fn stamps_limit_for(kind: String, agent_stamps_kept: Int) -> Int {
  case kind == agent_type {
    True -> agent_stamps_kept
    False -> backlog.stamps_kept
  }
}

/// Read the document, and write the change unless it is already there.
fn try_once(
  store: Store,
  id: String,
  edit: Edit,
  agent_stamps_kept: Int,
) -> Result(#(List(Edit), Bool), #(Failure, String)) {
  use #(where, doc_id, kind, existing) <- result.try(found(store, edit))
  let limit = stamps_limit_for(kind, agent_stamps_kept)
  case edit {
    Change(update: update, ..)
    | ChangePassage(update: update, ..)
    | FreshJoin(update: update, ..) ->
      case backlog.stamped(existing, id) {
        True -> Ok(#([], False))
        False -> {
          let document =
            update(existing)
            |> backlog.stamp_with_limit(existing, id, None, limit)
            |> attach_id_and_rev(doc_id, existing)
          metrics.inc(metrics.records_writes)
          store.save(where, doc_id, kind, document)
          |> result.replace(#([], False))
          |> result.map_error(failed)
        }
      }

    ChangeStamped(event_at:, answer:, update:, ..) -> {
      // Check the same agent revision as the end edit, before its stamp
      // can evict anything. A missing credit goes through the ordinary
      // login and replay-window checks, including after a lost save reply.
      let repair = case answer {
        Some(ChangeStamped(op_id: op, ..) as credit) ->
          case backlog.stamped(existing, op) {
            True -> []
            False -> [credit]
          }
        _ -> []
      }
      let change = case backlog.check_stamp(existing, id, event_at) {
        backlog.AlreadyApplied -> Ok(None)
        backlog.PastWindow(floor) ->
          Error("past_window:" <> int.to_string(floor))
        backlog.WithinWindow -> update(existing)
      }
      case change {
        Ok(None) -> Ok(#(repair, False))
        Ok(Some(updated)) -> {
          let document =
            updated
            |> backlog.stamp_with_limit(existing, id, event_at, limit)
            |> attach_id_and_rev(doc_id, existing)
          metrics.inc(metrics.records_writes)
          use _ <- result.map(
            store.save(where, doc_id, kind, document)
            |> result.map_error(failed),
          )
          let follow_up = case where, doc_id, id, existing {
            Account(account),
              "callcenter_agent-" <> agent,
              "ans:" <> current,
              Some(before)
            ->
              interrupted_end(store, account, agent, current, before)
              |> result.map(fn(edit) { [edit] })
              |> result.unwrap([])
            _, _, _, _ -> repair
          }
          #(follow_up, False)
        }
        Error(reason) -> {
          // Retry transient marker failures through the ordinary writer.
          use Nil <- result.try(record_durable_repair(
            store,
            account_of(where),
            doc_id,
            kind,
            id,
            reason,
          ))
          metrics.inc(metrics.records_unresolved)
          system.log_error(
            "counter requires repair for " <> doc_id <> ": " <> reason,
          )
          Ok(#([], True))
        }
      }
    }
    TransitionPassage(transition:, ..) ->
      // Always evaluate transition guards against the latest revision read on
      // this attempt (including after conflict retries).
      case transition(existing) {
        Committed(updated, follow_up) -> {
          let document =
            updated
            |> backlog.stamp_with_limit(existing, id, None, limit)
            |> attach_id_and_rev(doc_id, existing)
          metrics.inc(metrics.records_writes)
          store.save(where, doc_id, kind, document)
          |> result.replace(#(follow_up, False))
          |> result.map_error(failed)
        }
        MatchedReplay(_doc, follow_up) -> {
          case follow_up {
            [] -> Nil
            _ -> metrics.inc(metrics.records_repaired)
          }
          Ok(#(follow_up, False))
        }
        Rejected(_doc, "offer_not_found") -> {
          // Missing prerequisite (not a legitimate stale replay): surface via
          // `records_unresolved` so a lost prerequisite fails drain visibly
          // instead of silently discarding dependent credit (Finding 2).
          metrics.inc(metrics.records_rejected)
          metrics.inc(metrics.records_unresolved)
          Ok(#([], True))
        }
        Rejected(_doc, _reason) -> {
          metrics.inc(metrics.records_rejected)
          Ok(#([], False))
        }
      }
  }
}

fn attach_id_and_rev(
  document: Value,
  doc_id: String,
  existing: Option(Value),
) -> Value {
  let document = doc.set(document, ["_id"], doc.String(doc_id))
  case
    option.then(existing, fn(existing) {
      doc.get_string(existing, ["_rev"]) |> option.from_result
    })
  {
    Some(rev) -> doc.set(document, ["_rev"], doc.String(rev))
    None -> document
  }
}

/// Where the change's document is, its id, its `pvt_type`, and what it
/// holds now.
fn found(
  store: Store,
  edit: Edit,
) -> Result(#(Where, String, String, Option(Value)), #(Failure, String)) {
  case edit {
    Change(where, doc_id, kind, _update)
    | ChangeStamped(where, doc_id, kind, ..) -> {
      use existing <- result.map(read_through(store, where, doc_id))
      #(where, doc_id, kind, existing)
    }
    FreshJoin(member, _) ->
      Ok(#(
        Month(member.account_id, member.joined),
        passage_id(member),
        queue_call_type,
        None,
      ))
    ChangePassage(member, legacy, _update)
    | TransitionPassage(member, legacy, _transition) -> {
      let where = Month(member.account_id, member.joined)
      use #(doc_id, existing) <- result.map(
        locate_through(member, legacy, read_through(store, where, _)),
      )
      #(where, doc_id, queue_call_type, existing)
    }
  }
}

/// One document, `None` when it is not there. A read over a database that
/// is not there -- a month nothing was written to yet -- is a document that
/// is not there; the write makes it.
fn read_through(
  store: Store,
  where: Where,
  doc_id: String,
) -> Result(Option(Value), #(Failure, String)) {
  metrics.inc(metrics.records_reads)
  store.read(where, doc_id)
  |> absent_as_none
  |> result.map_error(failed)
}

/// A read of one document, with the document not being there -- or its
/// database not being there, a month nothing was written to yet -- told
/// apart from the datastore not answering: the first is `Ok(None)`, and
/// anything else the datastore said is the error it was.
///
/// The writer and `read` both need the difference. A write that took a
/// datastore that did not answer for a passage with no document would
/// start the document over; a takeover that took it for a passage with no
/// record would take an answered call for a caller who hung up, and a
/// passage that is over for one to offer again.
pub fn absent_as_none(
  read: Result(Value, Error),
) -> Result(Option(Value), Error) {
  case read {
    Ok(document) -> Ok(Some(document))
    Error(NotFound) | Error(Invalid("db_not_found")) -> Ok(None)
    Error(error) -> Error(error)
  }
}

fn failed(error: Error) -> #(Failure, String) {
  #(backlog.failure(error), kazoo.error_to_string(error))
}

// --- The caller's passage through a queue ----------------------------------

/// The id of a caller's `queue_call` document: `<call id>-<queue id>-<joined>`,
/// the second they joined in Gregorian seconds, in the month they joined.
///
/// One document per passage. Everything in it is on the member message, so
/// a node that never saw the caller -- a redelivery, the sweep rebuilding an
/// answered call from its record -- addresses the same document as the node
/// that wrote it. A caller who times out of one queue into another, or is
/// sent round the same queue again, has a new `joined` and a document of
/// their own.
///
/// Releases before this one keyed the document by the call id alone, and a
/// re-entry reused it. A call id document is still read and written for the
/// passage it belongs to (`of_passage`) when the passage has none of its
/// own: a caller who was waiting, or talking, across the upgrade keeps the
/// document their passage began in. A first delivery never looks, since
/// nothing was written for it before. Once no call id document can still be
/// open -- the sweep reads the current month only, so a month after the
/// upgrade -- the fallback finds nothing and can go.
pub fn passage_id(member: Member) -> String {
  member.call_id
  <> "-"
  <> member.queue_id
  <> "-"
  <> int.to_string(member.joined)
}

/// The document a passage is in, by id, and what it holds now: its own, or
/// -- when `legacy` allows the look and there is none of its own -- the call
/// id document an earlier release wrote, if that is this passage's. Neither
/// is the passage's own id and nothing yet.
///
/// `lookup` reads one document of the passage's month by id.
pub fn locate(
  member: Member,
  legacy: Bool,
  lookup: fn(String) -> Option(Value),
) -> #(String, Option(Value)) {
  let found: Result(#(String, Option(Value)), Nil) =
    locate_through(member, legacy, fn(doc_id) { Ok(lookup(doc_id)) })
  result.unwrap(found, #(passage_id(member), None))
}

/// `locate` over a `lookup` that can fail, failing with it: the writer's and
/// `read`'s, neither of which may take a datastore that did not answer for a
/// passage with no document yet.
pub fn locate_through(
  member: Member,
  legacy: Bool,
  lookup: fn(String) -> Result(Option(Value), e),
) -> Result(#(String, Option(Value)), e) {
  let id = passage_id(member)
  use own <- result.try(lookup(id))
  case own, legacy {
    Some(document), _ -> Ok(#(id, Some(document)))
    None, False -> Ok(#(id, None))
    None, True -> {
      use earlier <- result.map(lookup(member.call_id))
      case earlier {
        Some(document) ->
          case of_passage(document, member) {
            True -> #(member.call_id, Some(document))
            False -> #(id, None)
          }
        None -> #(id, None)
      }
    }
  }
}

/// Whether two members are the same passage, and so the same document.
pub fn same_passage(one: Member, other: Member) -> Bool {
  passage_id(one) == passage_id(other)
}

/// Whether a call id document an earlier release wrote is this member's
/// passage: the same queue, joined the same second. Anything else is an
/// earlier passage of the same call, which a re-entry in that release took
/// over and left carrying the first queue's id and times.
pub fn of_passage(document: Value, member: Member) -> Bool {
  doc.get_string(document, ["queue_id"]) == Ok(member.queue_id)
  && doc.get_int(document, ["joined"]) == Ok(member.joined)
}

/// A caller entered a queue.
///
/// Written once per passage: a member redelivered to another node finds the
/// document the first node wrote, and changes only how the caller is
/// reached (`reached_by`).
pub fn joined(member: Member) -> Nil {
  metrics.inc(metrics.records_edit_joined)
  // Only a redelivery can have been written by an earlier release.
  send(joining(member, listener.redelivered(member.delivery)))
}

/// A caller entered the queue they wait in again and kept their place: the
/// same passage, going on under the re-entry's handoff and control queue
/// (`reached_by`).
///
/// The passage was written when it began -- by this release, or, for a
/// caller waiting across the upgrade, by an earlier one under the call id
/// -- and the re-entry is a fresh delivery that says nothing of which. So
/// the call id document is looked for, as it is for a redelivery: written
/// under the passage id instead, the passage would have two documents, the
/// later writes would all go to the new one, and the old one would never
/// be closed.
pub fn rejoined(member: Member) -> Nil {
  send(joining(member, True))
}

/// The change a caller's joining makes to their passage's document: made
/// with what the member knows of the caller when there is none, and naming
/// how they are reached either way. `legacy`: whether the passage may be in
/// a call id document an earlier release wrote (`locate`).
pub fn joining(member: Member, legacy: Bool) -> Edit {
  let update = fn(existing) {
    case existing {
      // Already there: this is a re-entry, not an arrival. The passage it
      // continues is the re-entry's now, as the caller's actor has it.
      Some(document) -> reached_by(document, member)
      None ->
        doc.object_some([
          #("call_id", Some(doc.String(member.call_id))),
          #("queue_id", Some(doc.String(member.queue_id))),
          #("joined", Some(doc.Int(member.joined))),
          #("caller_id_name", option.map(member.caller_id_name, doc.String)),
          #("caller_id_number", option.map(member.caller_id_number, doc.String)),
          #("offered_to", Some(doc.List([]))),
        ])
        |> reached_by(member)
    }
  }
  case legacy {
    True -> ChangePassage(member, True, update)
    False -> FreshJoin(member, update)
  }
}

/// The document as it names how the caller is reached: the passage's
/// handoff id, which is what their actor knows the passage by, and the
/// control queue the callflow commands their channel through. A node that
/// takes over an answered call whose member nobody holds any more has
/// only the record to go by (`reconcile.rebuilt`), and with these its actor
/// knows the passage it is and can hang the caller up.
pub fn reached_by(document: Value, member: Member) -> Value {
  let document =
    doc.set(document, ["handoff_id"], doc.String(member.handoff_id))
  case doc.get_string(member.call, ["Control-Queue"]) {
    Ok(queue) if queue != "" ->
      doc.set(document, ["control_queue"], doc.String(queue))
    _ -> document
  }
}

/// Deterministic cross-writer operation ID for an agent answer counter edit.
pub fn answer_op_id(member: Member) -> String {
  "ans:" <> passage_id(member)
}

/// Deterministic cross-writer operation ID for an agent missed-offer counter
/// edit, unambiguously encoding `passage_id` and `leg_prefix`.
pub fn miss_op_id(member: Member, leg_prefix: String) -> String {
  miss_id(passage_id(member), leg_prefix)
}

fn miss_id(passage: String, leg_prefix: String) -> String {
  "miss:" <> escape_op_segment(passage) <> ":" <> escape_op_segment(leg_prefix)
}

/// Deterministic operation ID for a login counter reset, uniquely identifying
/// same-second logins when `login_id` is present.
pub fn reset_op_id_for(login_at: Int, login_id: Option(String)) -> String {
  case login_id {
    Some(id) if id != "" -> "reset:" <> escape_op_segment(id)
    _ -> "reset:" <> int.to_string(login_at)
  }
}

/// Generate a unique monotonic login session identifier for `timestamp`.
@external(erlang, "callcenter_ffi", "new_login_id")
pub fn new_login_id(timestamp: Int) -> String

/// Read the active login identifier from a `callcenter_agent` document.
pub fn agent_login_id(document: Value) -> Option(String) {
  case doc.get_string(document, ["counters_login_id"]) {
    Ok(id) if id != "" -> Some(id)
    _ -> None
  }
}

fn escape_op_segment(segment: String) -> String {
  segment
  |> string.replace("%", "%25")
  |> string.replace(":", "%3A")
}

fn passage_base(member: Member, existing: Option(Value)) -> Value {
  case existing {
    Some(document) -> document
    None ->
      doc.object([
        #("call_id", doc.String(member.call_id)),
        #("queue_id", doc.String(member.queue_id)),
        #("joined", doc.Int(member.joined)),
        #("offered_to", doc.List([])),
      ])
  }
}

/// One offer outcome item inside a same-document `offer_outcomes_batch` edit.
pub type OfferOutcome {
  OfferOutcome(
    agent_id: String,
    leg_prefix: Option(String),
    outcome: String,
    reason: Option(String),
    count_miss: Bool,
    at: Int,
    login_id: Option(String),
  )
}

/// The caller is being offered to an agent, by the offer `id`. Deduplicates
/// appends by `(agent_id, leg_prefix)` and skips already-closed passages.
pub fn offered(member: Member, agent_id: String, at: Int, id: OfferId) -> Nil {
  metrics.inc(metrics.records_edit_offered)
  send(offered_edit(member, agent_id, at, originate.leg_prefix(id)))
}

/// The caller is being offered to all `agents` of one dispatcher offer in a
/// single `queue_call` document edit, preserving ring order and deduplicating
/// per `(agent_id, leg_prefix)`.
pub fn offered_batch(
  member: Member,
  agents: List(String),
  at: Int,
  id: OfferId,
  logins: Dict(String, String),
) -> Nil {
  case agents {
    [] -> Nil
    _ -> {
      metrics.inc(metrics.records_edit_offered)
      let prefix = originate.leg_prefix(id)
      send(
        transition_queue_call(member, fn(document) {
          append_offers(document, agents, at, prefix, False, logins)
        }),
      )
    }
  }
}

/// Guarded passage edit appending an agent offer keyed by `leg_prefix`.
pub fn offered_edit(
  member: Member,
  agent_id: String,
  at: Int,
  leg_prefix: String,
) -> Edit {
  offered_batch_edit(member, [agent_id], at, leg_prefix)
}

/// Guarded passage edit appending all rung agents of one offer in a single
/// passage revision, deduplicated per `(agent_id, leg_prefix)`.
pub fn offered_batch_edit(
  member: Member,
  agents: List(String),
  at: Int,
  leg_prefix: String,
) -> Edit {
  transition_queue_call(member, fn(document) {
    apply_offer_append_batch(document, agents, at, leg_prefix, False)
  })
}

/// How the last offer to an agent turned out (`leg_prefix` unspecified; legacy
/// wrapper — prefer `offer_outcome_for`).
pub fn offer_outcome(member: Member, agent_id: String, outcome: String) -> Nil {
  offer_outcome_for(member, agent_id, None, outcome, False, 0)
}

/// Record the outcome of the specific offer attempt `(agent_id, leg_prefix)`.
/// When `count_miss` is `True` and the transition commits or replays on a
/// provable `leg_prefix`, derives `agent_missed_edit` with deterministic id
/// `miss:<passage_id>:<leg_prefix>`.
pub fn offer_outcome_for(
  member: Member,
  agent_id: String,
  leg_prefix: Option(String),
  outcome: String,
  count_miss: Bool,
  at: Int,
) -> Nil {
  metrics.inc(metrics.records_edit_offer_outcome)
  send(offer_outcome_edit(
    member,
    agent_id,
    leg_prefix,
    outcome,
    None,
    count_miss,
    at,
  ))
}

/// The last offer to an agent failed (`leg_prefix` unspecified; legacy wrapper
/// — prefer `offer_failed_for`).
pub fn offer_failed(member: Member, agent_id: String, reason: String) -> Nil {
  offer_failed_for(member, agent_id, None, reason)
}

/// Record failure of the specific offer attempt `(agent_id, leg_prefix)`.
pub fn offer_failed_for(
  member: Member,
  agent_id: String,
  leg_prefix: Option(String),
  reason: String,
) -> Nil {
  metrics.inc(metrics.records_edit_offer_outcome)
  send(offer_outcome_edit_for(
    member,
    agent_id,
    leg_prefix,
    "failed",
    Some(reason),
    False,
    0,
    None,
  ))
}

/// Guarded passage edit for closing an offer attempt keyed by `(agent_id,
/// leg_prefix)` and deriving a miss counter edit when `count_miss` is `True`.
pub fn offer_outcome_edit(
  member: Member,
  agent_id: String,
  leg_prefix: Option(String),
  outcome: String,
  reason: Option(String),
  count_miss: Bool,
  at: Int,
) -> Edit {
  offer_outcome_edit_for(
    member,
    agent_id,
    leg_prefix,
    outcome,
    reason,
    count_miss,
    at,
    None,
  )
}

/// Guarded passage edit for closing an offer attempt with persisted miss
/// eligibility, event time, and login identity.
pub fn offer_outcome_edit_for(
  member: Member,
  agent_id: String,
  leg_prefix: Option(String),
  outcome: String,
  reason: Option(String),
  count_miss: Bool,
  at: Int,
  login_id: Option(String),
) -> Edit {
  let item =
    OfferOutcome(
      agent_id,
      leg_prefix,
      outcome,
      reason,
      count_miss,
      at,
      login_id,
    )
  transition_queue_call(member, fn(document) {
    apply_outcome(member, document, item)
  })
}

/// Record multiple offer outcomes from one dispatcher decision in a single
/// `queue_call` revision, preserving already-settled outcomes and deriving any
/// eligible miss counter edits.
pub fn offer_outcomes_batch(
  member: Member,
  outcomes: List(OfferOutcome),
) -> Nil {
  case outcomes {
    [] -> Nil
    _ -> {
      metrics.inc(metrics.records_edit_offer_outcome)
      send(offer_outcomes_batch_edit(member, outcomes))
    }
  }
}

/// Guarded passage edit applying a batch of offer outcomes in one revision.
pub fn offer_outcomes_batch_edit(
  member: Member,
  outcomes: List(OfferOutcome),
) -> Edit {
  transition_queue_call(member, fn(document) {
    apply_offer_outcomes_batch(member, document, outcomes)
  })
}

/// Pure guarded offer append: skips closed passages and deduplicates by
/// `(agent_id, leg_prefix, pickup)`.
pub fn apply_offer_append(
  document: Value,
  agent_id: String,
  at: Int,
  leg_prefix: String,
  is_pickup: Bool,
) -> Transition {
  apply_offer_append_batch(document, [agent_id], at, leg_prefix, is_pickup)
}

/// Pure guarded batch offer append: skips closed passages and deduplicates
/// every `(agent_id, leg_prefix, pickup)` against existing entries and within
/// the batch, preserving ring order.
pub fn apply_offer_append_batch(
  document: Value,
  agents: List(String),
  at: Int,
  leg_prefix: String,
  is_pickup: Bool,
) -> Transition {
  append_offers(document, agents, at, leg_prefix, is_pickup, dict.new())
}

fn append_offers(
  document: Value,
  agents: List(String),
  at: Int,
  leg_prefix: String,
  is_pickup: Bool,
  logins: Dict(String, String),
) -> Transition {
  case
    doc.get_int(document, ["ended"]),
    doc.get_int(document, ["cancelled"]),
    doc.get_int(document, ["answered"])
  {
    Ok(_), _, _ | _, Ok(_), _ -> Rejected(document, "passage_closed")
    _, _, Ok(_) -> Rejected(document, "passage_answered")
    Error(Nil), Error(Nil), Error(Nil) -> {
      let offers = doc.get_list(document, ["offered_to"]) |> result.unwrap([])
      let #(to_append, _seen) =
        list.fold(agents, #([], []), fn(acc, agent_id) {
          let #(added, seen) = acc
          let already_in_doc =
            list.any(offers, fn(entry) {
              doc.get_string(entry, ["agent_id"]) == Ok(agent_id)
              && doc.get_string(entry, ["leg_prefix"]) == Ok(leg_prefix)
              && { doc.get_bool(entry, ["pickup"]) |> result.unwrap(False) }
              == is_pickup
            })
          let already_in_batch = list.contains(seen, agent_id)
          case already_in_doc || already_in_batch {
            True -> acc
            False -> {
              let entry =
                doc.object([
                  #("agent_id", doc.String(agent_id)),
                  #("at", doc.Int(at)),
                  #("leg_prefix", doc.String(leg_prefix)),
                ])
              let entry = case is_pickup, dict.get(logins, agent_id) {
                True, _ -> doc.set(entry, ["pickup"], doc.Bool(True))
                False, Ok(login) ->
                  doc.set(entry, ["login_id"], doc.String(login))
                _, _ -> entry
              }
              #([entry, ..added], [agent_id, ..seen])
            }
          }
        })
      case list.reverse(to_append) {
        [] -> MatchedReplay(document, [])
        entries ->
          Committed(
            doc.set(
              document,
              ["offered_to"],
              doc.List(list.append(offers, entries)),
            ),
            [],
          )
      }
    }
  }
}

/// Pure guarded batch offer-outcome transition: applies each outcome to the
/// running revision while preserving already-settled offer rows and collecting
/// derived miss counter edits (including on matching replays).
pub fn apply_offer_outcomes_batch(
  member: Member,
  document: Value,
  outcomes: List(OfferOutcome),
) -> Transition {
  let #(final_doc, any_committed, any_replayed, last_rejection, follow_ups) =
    list.fold(outcomes, #(document, False, False, None, []), fn(acc, item) {
      let #(current, committed, replayed, rejected, edits) = acc
      case apply_outcome(member, current, item) {
        Committed(next_doc, more) -> #(
          next_doc,
          True,
          replayed,
          rejected,
          list.append(edits, more),
        )
        MatchedReplay(next_doc, more) -> #(
          next_doc,
          committed,
          True,
          rejected,
          list.append(edits, more),
        )
        Rejected(next_doc, reason) -> #(
          next_doc,
          committed,
          replayed,
          Some(reason),
          edits,
        )
      }
    })
  case any_committed, any_replayed {
    True, _ -> Committed(final_doc, follow_ups)
    False, True -> MatchedReplay(final_doc, follow_ups)
    False, False ->
      Rejected(final_doc, option.unwrap(last_rejection, "offer_not_found"))
  }
}

/// Pure guarded offer outcome transition keyed by `(agent_id, leg_prefix)`.
/// Never closes a newer offer to the same agent with a different `leg_prefix`,
/// and flags missing/ambiguous legacy identities for reconciliation.
pub fn apply_offer_outcome(
  member: Member,
  document: Value,
  agent_id: String,
  leg_prefix: Option(String),
  outcome: String,
  reason: Option(String),
  count_miss: Bool,
  at: Int,
) -> Transition {
  apply_outcome(
    member,
    document,
    OfferOutcome(agent_id, leg_prefix, outcome, reason, count_miss, at, None),
  )
}

fn apply_outcome(
  member: Member,
  document: Value,
  item: OfferOutcome,
) -> Transition {
  case
    item.outcome == "answered"
    && !matches_persisted_winner(document, item.agent_id, item.leg_prefix)
  {
    True -> Rejected(document, "answer_winner_mismatch")
    False -> apply_offer_outcome_checked(member, document, item)
  }
}

fn matches_persisted_winner(
  document: Value,
  agent_id: String,
  leg_prefix: Option(String),
) -> Bool {
  case
    doc.get_int(document, ["answered"]),
    doc.get_string(document, ["agent_id"])
  {
    Ok(_), Ok(winner) if winner == agent_id ->
      case doc.get_string(document, ["answer_leg_prefix"]), leg_prefix {
        Ok(win_prefix), Some(prefix) -> win_prefix == prefix
        _, _ -> True
      }
    _, _ -> False
  }
}

/// After takeover the new dispatcher has no in-memory session map. Use
/// only the exact attempt's durable identity, never the current login.
fn offer_login(
  offers: List(Value),
  agent: String,
  prefix: Option(String),
  fallback: Option(String),
) -> Option(String) {
  case prefix {
    None -> fallback
    Some(key) -> {
      list.find(offers, fn(row) {
        doc.get_string(row, ["agent_id"]) == Ok(agent)
        && doc.get_string(row, ["leg_prefix"]) == Ok(key)
        && doc.get_bool(row, ["pickup"]) != Ok(True)
      })
      |> result.try(fn(row) { doc.get_string(row, ["login_id"]) })
      |> option.from_result
      |> option.or(fallback)
    }
  }
}

fn apply_offer_outcome_checked(
  member: Member,
  document: Value,
  item: OfferOutcome,
) -> Transition {
  let OfferOutcome(agent_id, leg_prefix, outcome, _, count_miss, at, login_id) =
    item
  let offers = doc.get_list(document, ["offered_to"]) |> result.unwrap([])
  case leg_prefix {
    Some(prefix) -> {
      let login_id = offer_login(offers, agent_id, leg_prefix, login_id)
      let commit_follow_up = case count_miss && is_countable_agent(agent_id) {
        True -> [agent_missed_edit_for(member, agent_id, prefix, at, login_id)]
        False -> []
      }
      case
        close_newest(
          offers,
          OfferOutcome(..item, login_id:),
          ExactPrefix(prefix),
        )
      {
        Ok(updated_offers) ->
          Committed(
            doc.set(document, ["offered_to"], doc.List(updated_offers)),
            commit_follow_up,
          )
        Error(Nil) ->
          // Check whether this exact attempt already closed with the same
          // outcome (replay) vs. a different outcome / absent offer (reject).
          // On MatchedReplay, regenerate counter edits STRICTLY from the
          // persisted eligibility, timestamp, and login_id saved on the row.
          case
            list.find(list.reverse(offers), fn(entry) {
              doc.get_string(entry, ["agent_id"]) == Ok(agent_id)
              && doc.get_string(entry, ["leg_prefix"]) == Ok(prefix)
            })
          {
            Ok(entry) ->
              case doc.get_string(entry, ["outcome"]) == Ok(outcome) {
                True -> {
                  let persisted_count_miss =
                    doc.get_bool(entry, ["count_miss"]) |> result.unwrap(False)
                  let persisted_at =
                    doc.get_int(entry, ["outcome_at"]) |> result.unwrap(at)
                  let persisted_login =
                    doc.get_string(entry, ["login_id"]) |> option.from_result
                  let replay_follow_up = case
                    persisted_count_miss && is_countable_agent(agent_id)
                  {
                    True -> [
                      agent_missed_edit_for(
                        member,
                        agent_id,
                        prefix,
                        persisted_at,
                        persisted_login,
                      ),
                    ]
                    False -> []
                  }
                  MatchedReplay(document, replay_follow_up)
                }
                False -> Rejected(document, "offer_already_closed")
              }
            Error(Nil) -> Rejected(document, "offer_not_found")
          }
      }
    }
    None -> {
      // Legacy offer with no leg_prefix: only match open entries that also
      // have no leg_prefix so a legacy outcome never closes a newer prefixed
      // offer to the same agent.
      let legacy_open_count =
        list.count(offers, matches_open(_, agent_id, LegacyOnly))
      case legacy_open_count {
        0 -> Rejected(document, "offer_not_found")
        1 -> {
          case count_miss {
            True -> {
              metrics.inc(metrics.records_unresolved)
              system.log_error(
                "legacy miss for agent "
                <> agent_id
                <> " on passage "
                <> passage_id(member)
                <> " has no leg_prefix: flagged for reconciliation",
              )
            }
            False -> Nil
          }
          let assert Ok(updated) = close_newest(offers, item, LegacyOnly)
          Committed(doc.set(document, ["offered_to"], doc.List(updated)), [])
        }
        _ambiguous -> {
          metrics.inc(metrics.records_unresolved)
          system.log_error(
            "ambiguous legacy offer outcome for agent "
            <> agent_id
            <> " on passage "
            <> passage_id(member)
            <> ": multiple open legacy offers; flagged for reconciliation",
          )
          Rejected(document, "ambiguous_legacy_offer")
        }
      }
    }
  }
}

/// Compatibility helper for callers that identify only the agent.
pub fn offer_closed(
  document: Value,
  agent_id: String,
  outcome: String,
  reason: Option(String),
) -> Value {
  let offers = doc.get_list(document, ["offered_to"]) |> result.unwrap([])
  let item = OfferOutcome(agent_id, None, outcome, reason, False, 0, None)
  let updated = close_newest(offers, item, AnyPrefix) |> result.unwrap(offers)
  doc.set(document, ["offered_to"], doc.List(updated))
}

type OfferMatch {
  AnyPrefix
  LegacyOnly
  ExactPrefix(String)
}

fn matches_open(row: Value, agent: String, which: OfferMatch) -> Bool {
  doc.get_string(row, ["agent_id"]) == Ok(agent)
  && doc.get_string(row, ["outcome"]) == Error(Nil)
  && case which {
    AnyPrefix -> True
    LegacyOnly -> doc.get_string(row, ["leg_prefix"]) == Error(Nil)
    ExactPrefix(prefix) -> doc.get_string(row, ["leg_prefix"]) == Ok(prefix)
  }
}

/// Close at most one row. Only an identified leg supports counter metadata.
fn close_newest(
  offers: List(Value),
  item: OfferOutcome,
  which: OfferMatch,
) -> Result(List(Value), Nil) {
  let #(found, rows) =
    list.fold(list.reverse(offers), #(False, []), fn(acc, row) {
      let #(found, rows) = acc
      case !found && matches_open(row, item.agent_id, which) {
        False -> #(found, [row, ..rows])
        True -> {
          let closed = case which {
            ExactPrefix(_) -> stamp_offer_outcome_meta(row, item)
            _ -> stamp_offer_outcome(row, item.outcome, item.reason)
          }
          #(True, [closed, ..rows])
        }
      }
    })
  case found {
    True -> Ok(rows)
    False -> Error(Nil)
  }
}

fn stamp_offer_outcome(
  offer: Value,
  outcome: String,
  reason: Option(String),
) -> Value {
  let closed = doc.set(offer, ["outcome"], doc.String(outcome))
  case reason {
    Some(reason) -> doc.set(closed, ["reason"], doc.String(reason))
    None -> closed
  }
}

fn stamp_offer_outcome_meta(offer: Value, item: OfferOutcome) -> Value {
  let OfferOutcome(_, _, outcome, reason, count_miss, at, login_id) = item
  let closed = stamp_offer_outcome(offer, outcome, reason)
  let closed = case outcome {
    "no_answer" | "busy" | "reject" ->
      doc.set(closed, ["count_miss"], doc.Bool(count_miss))
    _ -> closed
  }
  let closed = case at > 0 {
    True -> doc.set(closed, ["outcome_at"], doc.Int(at))
    False -> closed
  }
  case login_id {
    Some(id) if id != "" -> doc.set(closed, ["login_id"], doc.String(id))
    _ -> closed
  }
}

/// Every offer the document still has open given the outcome `cancelled`:
/// whatever was ringing when the passage ended was called off with it.
pub fn offers_settled(document: Value) -> Value {
  case doc.get_list(document, ["offered_to"]) {
    Ok(offers) ->
      doc.set(
        document,
        ["offered_to"],
        doc.List(
          list.map(offers, fn(offer) {
            case doc.get_string(offer, ["outcome"]) {
              Ok(_outcome) -> offer
              Error(Nil) -> doc.set(offer, ["outcome"], doc.String("cancelled"))
            }
          }),
        ),
      )
    Error(Nil) -> document
  }
}

/// An agent answered. Enforces the shared first-answer rule and derives the
/// agent's `ans:<passage_id>` counter increment only on commit or matching
/// replay.
pub fn answered(
  member: Member,
  agent_id: String,
  agent_call_id: String,
  at: Int,
) -> Nil {
  answered_for(member, agent_id, agent_call_id, None, at, None)
}

/// An agent answered a specific offer attempt (`leg_prefix`) under `login_id`.
/// Commits the top-level winner and closes the matching offer row as
/// `"answered"` atomically in one passage revision.
pub fn answered_for(
  member: Member,
  agent_id: String,
  agent_call_id: String,
  leg_prefix: Option(String),
  at: Int,
  login_id: Option(String),
) -> Nil {
  metrics.inc(metrics.records_edit_answered)
  send(answered_edit_for(
    member,
    agent_id,
    agent_call_id,
    leg_prefix,
    at,
    login_id,
  ))
}

/// An agent answered a specific offer attempt (`leg_prefix`) under `login_id`,
/// committing the winner, marking the winner's offer row `"answered"`, and
/// cancelling any still-open `losers` offer rows for that attempt in one
/// atomic `queue_call` revision.
pub fn answered_with_losers(
  member: Member,
  agent_id: String,
  agent_call_id: String,
  leg_prefix: Option(String),
  started_at: Int,
  at: Int,
  login_id: Option(String),
  losers: List(String),
) -> Nil {
  metrics.inc(metrics.records_edit_answered)
  send(bridge_edit(
    member,
    agent_id,
    agent_call_id,
    leg_prefix,
    at,
    login_id,
    losers,
    Some(started_at),
  ))
}

/// Guarded passage edit for an agent answer, deriving `agent_answered_edit`
/// from the accepted passage transition.
pub fn answered_edit(
  member: Member,
  agent_id: String,
  agent_call_id: String,
  at: Int,
) -> Edit {
  answered_edit_for(member, agent_id, agent_call_id, None, at, None)
}

/// Guarded passage edit committing an agent answer and its matching offer row
/// atomically in one passage revision, bound to `login_id`.
pub fn answered_edit_for(
  member: Member,
  agent_id: String,
  agent_call_id: String,
  leg_prefix: Option(String),
  at: Int,
  login_id: Option(String),
) -> Edit {
  answered_with_losers_edit(
    member,
    agent_id,
    agent_call_id,
    leg_prefix,
    at,
    login_id,
    [],
  )
}

/// Guarded passage edit committing an agent answer, the winner's `"answered"`
/// offer row, and `"cancelled"` outcomes for still-open `losers` rows in one
/// atomic passage revision.
pub fn answered_with_losers_edit(
  member: Member,
  agent_id: String,
  agent_call_id: String,
  leg_prefix: Option(String),
  at: Int,
  login_id: Option(String),
  losers: List(String),
) -> Edit {
  bridge_edit(
    member,
    agent_id,
    agent_call_id,
    leg_prefix,
    at,
    login_id,
    losers,
    None,
  )
}

/// Only the dispatcher holding the matching live attempt supplies a start
/// time. A generic answer or replay must still find its prerequisite.
@internal
pub fn bridge_edit(
  member: Member,
  agent_id: String,
  agent_call_id: String,
  leg_prefix: Option(String),
  at: Int,
  login_id: Option(String),
  losers: List(String),
  started_at: Option(Int),
) -> Edit {
  transition_queue_call(member, fn(document) {
    let answer = fn(doc) {
      apply_answer_core(
        member,
        doc,
        agent_id,
        agent_call_id,
        leg_prefix,
        at,
        False,
        login_id,
        losers,
        False,
      )
    }
    case answer(document), leg_prefix, started_at {
      Rejected(_, "offer_not_found") as rejected, Some(prefix), Some(start) -> {
        // A lost first offer can be reconstructed from the live bridge.
        // Recheck the latest revision on conflicts. Never substitute for a
        // different attempt or re-open a settled row.
        case
          is_countable_agent(agent_id)
          && of_passage(document, member)
          && doc.get_string(document, ["call_id"]) == Ok(member.call_id)
          && doc.get_list(document, ["offered_to"]) == Ok([])
          && originate.named_leg(prefix, agent_call_id)
        {
          False -> rejected
          True ->
            case
              append_offers(
                document,
                [agent_id, ..losers],
                int.min(start, at),
                prefix,
                False,
                dict.new(),
              )
            {
              Committed(with_offer, _) -> answer(with_offer)
              _ -> rejected
            }
        }
      }
      transition, _, _ -> transition
    }
  })
}

/// A supervisor's phone is ringing for the caller, deduplicated by
/// `(supervisor_id, leg_prefix)`.
pub fn pickup_offered(
  member: Member,
  supervisor_id: String,
  at: Int,
  id: OfferId,
) -> Nil {
  metrics.inc(metrics.records_edit_offered)
  send(pickup_offered_edit(member, supervisor_id, at, originate.leg_prefix(id)))
}

/// Guarded passage edit appending a supervisor pickup offer keyed by
/// `leg_prefix`.
pub fn pickup_offered_edit(
  member: Member,
  supervisor_id: String,
  at: Int,
  leg_prefix: String,
) -> Edit {
  transition_queue_call(member, fn(document) {
    apply_offer_append(document, supervisor_id, at, leg_prefix, True)
  })
}

/// A supervisor picked the caller up. Shares the first-answer rule with
/// `answered` and never credits any queue agent counter.
pub fn picked_up(
  member: Member,
  supervisor_id: String,
  agent_call_id: String,
  at: Int,
) -> Nil {
  picked_up_for(member, supervisor_id, agent_call_id, None, at)
}

/// A supervisor picked the caller up on `leg_prefix`, committing the top-level
/// pickup winner and matching offer row atomically in one passage revision.
pub fn picked_up_for(
  member: Member,
  supervisor_id: String,
  agent_call_id: String,
  leg_prefix: Option(String),
  at: Int,
) -> Nil {
  metrics.inc(metrics.records_edit_answered)
  send(picked_up_edit_for(member, supervisor_id, agent_call_id, leg_prefix, at))
}

/// Guarded passage edit for a supervisor pickup (shares the first-answer rule
/// and produces zero agent counter edits).
pub fn picked_up_edit(
  member: Member,
  supervisor_id: String,
  agent_call_id: String,
  at: Int,
) -> Edit {
  picked_up_edit_for(member, supervisor_id, agent_call_id, None, at)
}

/// Guarded passage edit committing a supervisor pickup and its matching offer
/// row atomically in one passage revision.
pub fn picked_up_edit_for(
  member: Member,
  supervisor_id: String,
  agent_call_id: String,
  leg_prefix: Option(String),
  at: Int,
) -> Edit {
  transition_queue_call(member, fn(document) {
    apply_answer_core(
      member,
      document,
      supervisor_id,
      agent_call_id,
      leg_prefix,
      at,
      True,
      None,
      [],
      False,
    )
  })
}

/// Shared first-answer rule for both `answered` and `picked_up`.
pub fn apply_answer(
  member: Member,
  document: Value,
  agent_id: String,
  agent_call_id: String,
  at: Int,
  is_pickup: Bool,
) -> Transition {
  apply_answer_core(
    member,
    document,
    agent_id,
    agent_call_id,
    None,
    at,
    is_pickup,
    None,
    [],
    False,
  )
}

/// Guarded passage edit for an explicitly adopted call that has no prior
/// offer row on the passage document.
pub fn adopted_answered_edit(
  member: Member,
  agent_id: String,
  agent_call_id: String,
  at: Int,
  is_pickup: Bool,
  login_id: Option(String),
) -> Edit {
  transition_queue_call(member, fn(document) {
    apply_answer_core(
      member,
      document,
      agent_id,
      agent_call_id,
      None,
      at,
      is_pickup,
      login_id,
      [],
      True,
    )
  })
}

fn apply_answer_core(
  member: Member,
  document: Value,
  agent_id: String,
  agent_call_id: String,
  leg_prefix: Option(String),
  at: Int,
  is_pickup: Bool,
  login_id: Option(String),
  losers: List(String),
  allow_without_offer: Bool,
) -> Transition {
  case
    doc.get_int(document, ["answered"]),
    doc.get_int(document, ["ended"]),
    doc.get_int(document, ["cancelled"])
  {
    Ok(persisted_at), _, _ -> {
      let persisted_agent = doc.get_string(document, ["agent_id"])
      let persisted_call_id = doc.get_string(document, ["agent_call_id"])
      let persisted_pickup =
        doc.get_bool(document, ["picked_up"]) |> result.unwrap(False)
      let persisted_login =
        doc.get_string(document, ["answer_login_id"]) |> option.from_result
      case
        persisted_agent == Ok(agent_id)
        && persisted_call_id == Ok(agent_call_id)
        && persisted_pickup == is_pickup
      {
        True -> {
          let follow_up = case !is_pickup && is_countable_agent(agent_id) {
            True -> [
              agent_answered_edit_for(
                member,
                agent_id,
                persisted_at,
                persisted_login,
              ),
            ]
            False -> []
          }
          // If an earlier partial write left any loser rows open for this
          // attempt, close only those open rows; otherwise keep replay read-only.
          let #(repaired_doc, closed_any) =
            close_loser_offer_rows(
              document,
              agent_id,
              leg_prefix,
              persisted_at,
              losers,
            )
          case closed_any {
            True -> Committed(repaired_doc, follow_up)
            False -> MatchedReplay(document, follow_up)
          }
        }
        False -> Rejected(document, "already_answered")
      }
    }
    Error(Nil), Ok(_), _ -> Rejected(document, "already_ended")
    Error(Nil), _, Ok(_) -> Rejected(document, "already_cancelled")
    Error(Nil), Error(Nil), Error(Nil) ->
      case
        validate_answer_attempt(
          document,
          agent_id,
          leg_prefix,
          is_pickup,
          allow_without_offer,
        )
      {
        Error(reason) -> Rejected(document, reason)
        Ok(Nil) -> {
          let offers =
            doc.get_list(document, ["offered_to"]) |> result.unwrap([])
          let login_id = offer_login(offers, agent_id, leg_prefix, login_id)
          let updated =
            document
            |> doc.set(["agent_id"], doc.String(agent_id))
            |> doc.set(["agent_call_id"], doc.String(agent_call_id))
            |> doc.set(["answered"], doc.Int(at))
          let updated = case is_pickup {
            True -> doc.set(updated, ["picked_up"], doc.Bool(True))
            False -> updated
          }
          let updated = case leg_prefix {
            Some(prefix) if prefix != "" ->
              doc.set(updated, ["answer_leg_prefix"], doc.String(prefix))
            _ -> updated
          }
          let updated = case login_id {
            Some(id) if id != "" ->
              doc.set(updated, ["answer_login_id"], doc.String(id))
            _ -> updated
          }
          // Atomically mark the matching offer row `answered` and cancel any
          // still-open loser rows for this attempt in the same passage revision.
          let updated =
            close_answered_offer_row(
              updated,
              agent_id,
              leg_prefix,
              at,
              login_id,
            )
          let #(updated, _closed_any) =
            close_loser_offer_rows(updated, agent_id, leg_prefix, at, losers)
          let follow_up = case !is_pickup && is_countable_agent(agent_id) {
            True -> [agent_answered_edit_for(member, agent_id, at, login_id)]
            False -> []
          }
          Committed(updated, follow_up)
        }
      }
  }
}

fn validate_answer_attempt(
  document: Value,
  agent_id: String,
  leg_prefix: Option(String),
  is_pickup: Bool,
  allow_without_offer: Bool,
) -> Result(Nil, String) {
  case allow_without_offer {
    True -> Ok(Nil)
    False -> {
      let offers = doc.get_list(document, ["offered_to"]) |> result.unwrap([])
      case leg_prefix {
        Some(prefix) if prefix != "" -> {
          let matching =
            list.filter(offers, fn(entry) {
              doc.get_string(entry, ["agent_id"]) == Ok(agent_id)
              && doc.get_string(entry, ["leg_prefix"]) == Ok(prefix)
              && { doc.get_bool(entry, ["pickup"]) |> result.unwrap(False) }
              == is_pickup
            })
          case matching {
            [] -> Error("offer_not_found")
            rows ->
              case
                list.any(rows, fn(entry) {
                  doc.get_string(entry, ["outcome"]) == Error(Nil)
                })
              {
                True -> Ok(Nil)
                False -> Error("offer_already_settled")
              }
          }
        }
        _ -> {
          // Legacy/unprefixed answer: allow when no offers exist (legacy
          // callers/tests) or an open offer exists for this agent; reject when
          // the agent has ONLY already-settled non-answered offers.
          let agent_rows =
            list.filter(offers, fn(entry) {
              doc.get_string(entry, ["agent_id"]) == Ok(agent_id)
              && { doc.get_bool(entry, ["pickup"]) |> result.unwrap(False) }
              == is_pickup
            })
          case agent_rows {
            [] -> Ok(Nil)
            rows ->
              case
                list.any(rows, fn(entry) {
                  doc.get_string(entry, ["outcome"]) == Error(Nil)
                })
              {
                True -> Ok(Nil)
                False -> Error("offer_already_settled")
              }
          }
        }
      }
    }
  }
}

fn close_loser_offer_rows(
  document: Value,
  winner_id: String,
  leg_prefix: Option(String),
  at: Int,
  losers: List(String),
) -> #(Value, Bool) {
  list.fold(losers, #(document, False), fn(acc, loser_id) {
    let item =
      OfferOutcome(loser_id, leg_prefix, "cancelled", None, False, at, None)
    case loser_id == winner_id {
      True -> acc
      False ->
        case close_attempt(acc.0, item, LegacyOnly) {
          Ok(changed) -> #(changed, True)
          Error(Nil) -> acc
        }
    }
  })
}

fn close_answered_offer_row(
  document: Value,
  agent_id: String,
  leg_prefix: Option(String),
  at: Int,
  login_id: Option(String),
) -> Value {
  let item =
    OfferOutcome(agent_id, leg_prefix, "answered", None, False, at, login_id)
  close_attempt(document, item, AnyPrefix) |> result.unwrap(document)
}

/// An unprefixed answer can close only one unambiguous open row. For
/// its losers require a legacy row so another offer cannot be cancelled.
fn close_attempt(
  document: Value,
  item: OfferOutcome,
  fallback: OfferMatch,
) -> Result(Value, Nil) {
  let offers = doc.get_list(document, ["offered_to"]) |> result.unwrap([])
  let changed = case item.leg_prefix {
    Some(prefix) if prefix != "" ->
      close_newest(offers, item, ExactPrefix(prefix))
    _ ->
      case list.count(offers, matches_open(_, item.agent_id, fallback)) {
        1 -> close_newest(offers, item, fallback)
        _ -> Error(Nil)
      }
  }
  result.map(changed, fn(rows) {
    doc.set(document, ["offered_to"], doc.List(rows))
  })
}

/// Source identity for closing a passage so a losing leg or unconnected failure
/// can never close the winning agent's passage.
pub type CloseTarget {
  /// Closing a connected call: verified against the persisted winner's
  /// `(agent_id, agent_call_id, optional leg_prefix)` on every revision read.
  /// If the passage lacked `answered`, persists the fallback winner inputs on
  /// the passage revision so lost-reply retries regenerate the exact end edit.
  ConnectedClose(
    agent_id: String,
    agent_call_id: String,
    leg_prefix: Option(String),
    answered_at: Int,
    login_id: Option(String),
  )
  /// Closing an unconnected offer: rejected if the passage already has a winner
  /// (`answered`).
  UnconnectedClose
  /// Explicit reconciliation / adopted-call close path (e.g. `closed.again` or
  /// sweep closing an orphan passage whose winner is already persisted).
  AdoptedClose
}

/// The call finished (explicit adopted/reconciliation close path). Derives
/// `agent_call_ended` with deterministic id `end:<passage_id>` from the
/// persisted winner and timestamps.
pub fn ended(member: Member, result: EndResult, at: Int) -> Nil {
  ended_target(member, result, at, AdoptedClose)
}

/// Close a connected offer, verifying `(agent_id, agent_call_id, leg_prefix)`
/// against the persisted winner on every revision read.
pub fn ended_connected(
  member: Member,
  result: EndResult,
  at: Int,
  agent_id: String,
  agent_call_id: String,
  leg_prefix: Option(String),
  answered_at: Int,
  login_id: Option(String),
) -> Nil {
  ended_target(
    member,
    result,
    at,
    ConnectedClose(
      agent_id: agent_id,
      agent_call_id: agent_call_id,
      leg_prefix: leg_prefix,
      answered_at: answered_at,
      login_id: login_id,
    ),
  )
}

/// Close an unconnected offer (rejected if another leg won the passage).
pub fn ended_unconnected(member: Member, result: EndResult, at: Int) -> Nil {
  ended_target(member, result, at, UnconnectedClose)
}

/// Close a passage with an explicit `CloseTarget`.
pub fn ended_target(
  member: Member,
  result: EndResult,
  at: Int,
  target: CloseTarget,
) -> Nil {
  metrics.inc(metrics.records_edit_ended)
  send(ended_edit_target(member, result, at, target))
}

/// Guarded passage edit for ending a call (legacy wrapper).
pub fn ended_edit(
  member: Member,
  result: EndResult,
  at: Int,
  fallback_agent: Option(#(String, Int)),
) -> Edit {
  let target = case fallback_agent {
    Some(#(agent_id, answered_at)) ->
      ConnectedClose(
        agent_id: agent_id,
        agent_call_id: "",
        leg_prefix: None,
        answered_at: answered_at,
        login_id: None,
      )
    None -> AdoptedClose
  }
  ended_edit_target(member, result, at, target)
}

/// Guarded passage edit for ending a call with explicit close source
/// verification (`CloseTarget`).
pub fn ended_edit_target(
  member: Member,
  result: EndResult,
  at: Int,
  target: CloseTarget,
) -> Edit {
  transition_queue_call(member, fn(document) {
    apply_end_for(member, document, result, at, target)
  })
}

/// Legacy pure close helper delegating to `apply_end_for`.
pub fn apply_end(
  member: Member,
  document: Value,
  result: EndResult,
  at: Int,
  fallback_agent: Option(#(String, Int)),
) -> Transition {
  let target = case fallback_agent {
    Some(#(agent_id, answered_at)) ->
      ConnectedClose(
        agent_id: agent_id,
        agent_call_id: "",
        leg_prefix: None,
        answered_at: answered_at,
        login_id: None,
      )
    None -> AdoptedClose
  }
  apply_end_for(member, document, result, at, target)
}

/// Pure guarded close transition verifying `target` against the persisted
/// winner on every revision read, persisting accepted fallback inputs on the
/// passage revision so lost-reply retries regenerate the exact counter edit,
/// and binding talk-time credit to the call's original answer time and login.
pub fn apply_end_for(
  member: Member,
  document: Value,
  result: EndResult,
  at: Int,
  target: CloseTarget,
) -> Transition {
  let persisted_pickup =
    doc.get_bool(document, ["picked_up"]) |> result.unwrap(False)
  case
    doc.get_int(document, ["ended"]),
    doc.get_int(document, ["cancelled"]),
    doc.get_int(document, ["answered"])
  {
    Ok(persisted_end), _, persisted_ans ->
      case close_target_matches(document, target, persisted_ans) {
        False -> Rejected(document, "close_source_mismatch")
        True -> {
          let follow_up =
            end_follow_up_from_doc(
              member,
              document,
              persisted_pickup,
              persisted_end,
            )
          MatchedReplay(document, follow_up)
        }
      }

    Error(Nil), Ok(_), Error(Nil) -> Rejected(document, "already_cancelled")

    Error(Nil), _, Ok(persisted_ans) ->
      case close_target_matches(document, target, Ok(persisted_ans)) {
        False -> Rejected(document, "close_source_mismatch")
        True -> {
          let updated =
            document
            |> doc.set(["ended"], doc.Int(at))
            |> doc.set(["result"], doc.String(result_to_string(result)))
            |> offers_settled
          let follow_up =
            end_follow_up_from_doc(member, updated, persisted_pickup, at)
          Committed(updated, follow_up)
        }
      }

    Error(Nil), _, Error(Nil) ->
      case target {
        ConnectedClose(
          agent_id: agent_id,
          agent_call_id: agent_call_id,
          leg_prefix: leg_prefix,
          answered_at: answered_at,
          login_id: login_id,
        ) -> {
          let updated =
            document
            |> doc.set(["ended"], doc.Int(at))
            |> doc.set(["result"], doc.String(result_to_string(result)))
            |> doc.set(["close_agent_id"], doc.String(agent_id))
            |> doc.set(["close_answered_at"], doc.Int(answered_at))
            |> offers_settled
          let updated = case agent_call_id != "" {
            True ->
              doc.set(
                updated,
                ["close_agent_call_id"],
                doc.String(agent_call_id),
              )
            False -> updated
          }
          let updated = case leg_prefix {
            Some(prefix) if prefix != "" ->
              doc.set(updated, ["close_leg_prefix"], doc.String(prefix))
            _ -> updated
          }
          let updated = case login_id {
            Some(id) if id != "" ->
              doc.set(updated, ["close_login_id"], doc.String(id))
            _ -> updated
          }
          let follow_up =
            end_follow_up_from_doc(member, updated, persisted_pickup, at)
          Committed(updated, follow_up)
        }
        UnconnectedClose | AdoptedClose -> {
          let updated =
            document
            |> doc.set(["ended"], doc.Int(at))
            |> doc.set(["result"], doc.String(result_to_string(result)))
            |> offers_settled
          Committed(updated, [])
        }
      }
  }
}

fn close_target_matches(
  document: Value,
  target: CloseTarget,
  persisted_ans: Result(Int, Nil),
) -> Bool {
  case target {
    AdoptedClose -> True
    UnconnectedClose ->
      case persisted_ans, doc.get_string(document, ["close_agent_id"]) {
        Ok(_), _ -> False
        Error(Nil), Ok(_) -> False
        Error(Nil), Error(Nil) -> True
      }
    ConnectedClose(agent_id:, agent_call_id:, leg_prefix:, ..) -> {
      let doc_agent = case doc.get_string(document, ["agent_id"]) {
        Ok(a) -> Ok(a)
        Error(Nil) -> doc.get_string(document, ["close_agent_id"])
      }
      let doc_leg = case doc.get_string(document, ["agent_call_id"]) {
        Ok(c) -> Ok(c)
        Error(Nil) -> doc.get_string(document, ["close_agent_call_id"])
      }
      let doc_prefix = case doc.get_string(document, ["answer_leg_prefix"]) {
        Ok(p) -> Ok(p)
        Error(Nil) -> doc.get_string(document, ["close_leg_prefix"])
      }
      let agent_ok = case doc_agent {
        Ok(a) -> a == agent_id
        Error(Nil) -> False
      }
      let leg_ok = case doc_leg, agent_call_id {
        Ok(c), given if given != "" -> c == given
        _, _ -> True
      }
      let prefix_ok = case doc_prefix, leg_prefix {
        Ok(p), Some(given) if given != "" -> p == given
        _, _ -> True
      }
      agent_ok && leg_ok && prefix_ok
    }
  }
}

fn end_follow_up_from_doc(
  member: Member,
  document: Value,
  persisted_pickup: Bool,
  ended_at: Int,
) -> List(Edit) {
  case persisted_pickup {
    True -> []
    False ->
      case
        doc.get_string(document, ["agent_id"]),
        doc.get_int(document, ["answered"])
      {
        Ok(winner), Ok(ans_at) ->
          case is_countable_agent(winner) {
            True -> {
              let login_id =
                doc.get_string(document, ["answer_login_id"])
                |> option.from_result
              let assert ChangeStamped(..) as end =
                agent_call_ended_edit_for(
                  member,
                  winner,
                  int.max(0, ended_at - ans_at),
                  ans_at,
                  ended_at,
                  login_id,
                )
              [
                ChangeStamped(
                  ..end,
                  answer: Some(counter_edit(
                    member.account_id,
                    winner,
                    answer_credit(passage_id(member), ans_at, login_id),
                  )),
                ),
              ]
            }
            False -> []
          }
        _, _ ->
          case
            doc.get_string(document, ["close_agent_id"]),
            doc.get_int(document, ["close_answered_at"])
          {
            Ok(winner), Ok(ans_at) ->
              case is_countable_agent(winner) {
                True -> {
                  let login_id =
                    doc.get_string(document, ["close_login_id"])
                    |> option.from_result
                  [
                    agent_call_ended_edit_for(
                      member,
                      winner,
                      int.max(0, ended_at - ans_at),
                      ans_at,
                      ended_at,
                      login_id,
                    ),
                  ]
                }
                False -> []
              }
            _, _ -> []
          }
      }
  }
}

/// The document as the end of the call leaves it, or unchanged when it
/// already carries an end or was cancelled without being answered.
pub fn closed(document: Value, result: EndResult, at: Int) -> Value {
  case
    doc.get_int(document, ["ended"]),
    doc.get_int(document, ["cancelled"]),
    doc.get_int(document, ["answered"])
  {
    Ok(_already_closed), _, _ -> document
    Error(Nil), Ok(_), Error(Nil) -> document
    Error(Nil), _, _ ->
      document
      |> doc.set(["ended"], doc.Int(at))
      |> doc.set(["result"], doc.String(result_to_string(result)))
      |> offers_settled
  }
}

/// The caller left without being connected. Rejects stale cancellations after
/// a valid answer or close.
pub fn cancelled(member: Member, reason: CancelReason, at: Int) -> Nil {
  metrics.inc(metrics.records_edit_cancelled)
  send(cancelled_edit(member, reason, at))
}

/// Guarded passage edit for a caller cancellation.
pub fn cancelled_edit(member: Member, reason: CancelReason, at: Int) -> Edit {
  transition_queue_call(member, apply_cancel(_, reason, at))
}

/// Pure guarded cancellation transition: rejects stale cancellation after a
/// valid answer or end.
pub fn apply_cancel(
  document: Value,
  reason: CancelReason,
  at: Int,
) -> Transition {
  case
    doc.get_int(document, ["cancelled"]),
    doc.get_int(document, ["ended"]),
    doc.get_int(document, ["answered"])
  {
    _, _, Ok(_) -> Rejected(document, "already_answered")
    _, Ok(_), _ -> Rejected(offers_settled(document), "already_ended")
    Ok(_), _, _ -> MatchedReplay(offers_settled(document), [])
    Error(Nil), Error(Nil), Error(Nil) ->
      Committed(
        document
          |> doc.set(["cancelled"], doc.Int(at))
          |> doc.set(["cancel_reason"], doc.String(reason_to_string(reason)))
          |> offers_settled,
        [],
      )
  }
}

/// The document as a caller leaving without an agent leaves it: rejects stale
/// cancellations after a valid answer or end, and preserves an earlier
/// cancellation timestamp and reason.
pub fn cancellation(document: Value, reason: CancelReason, at: Int) -> Value {
  case apply_cancel(document, reason, at) {
    Committed(doc, _) | MatchedReplay(doc, _) | Rejected(doc, _) -> doc
  }
}

/// The recording of a queue call, allowed even on already-answered or closed
/// passages (late recording metadata from the previous holder).
pub fn recorded(member: Member, recording: String) -> Nil {
  change_queue_call(member, recording_named(_, recording))
}

/// The document as a recording leaves it.
pub fn recording_named(document: Value, recording: String) -> Value {
  doc.set(document, ["recording"], doc.String(recording))
}

fn is_countable_agent(agent_id: String) -> Bool {
  agent_id != "" && agent_id != "unknown"
}

fn transition_queue_call(
  member: Member,
  apply: fn(Value) -> Transition,
) -> Edit {
  TransitionPassage(member, True, fn(existing) {
    apply(passage_base(member, existing))
  })
}

fn change_queue_call(member: Member, apply: fn(Value) -> Value) -> Nil {
  send(
    ChangePassage(member, True, fn(existing) {
      apply(passage_base(member, existing))
    }),
  )
}

// --- Reading a caller's passage back ---------------------------------------

/// An offer the document remembers: everybody it rang and the second it
/// began.
///
/// A simultaneous ring is one entry per agent written at the same second, so
/// one offer is a second and the agents in it. `leg_prefix` is what that
/// offer's legs' call ids start with; a record written by the release before
/// this one does not say. `pickup` is a supervisor's phone rung for the
/// caller (`pickup_offered`), not an agent's.
pub type Offered {
  Offered(
    agents: List(String),
    at: Int,
    leg_prefix: Option(String),
    pickup: Bool,
  )
}

/// What a caller's `queue_call` document says has happened to them.
///
/// Read on a takeover and nowhere else. The document is the only thing about
/// a caller that survives the node that was dispatching for them, so it is
/// what a new holder asks before it rings anybody a second time.
pub type Passage {
  Passage(
    /// The offer that never came back: the entries with no outcome, which on
    /// a document written by a live dispatcher is the last ring and nothing
    /// else.
    offer: Option(Offered),
    /// When an agent answered, and who they were.
    answered: Option(Int),
    agent_id: Option(String),
    agent_call_id: Option(String),
    /// Whether whoever answered was a supervisor picking the caller up
    /// (`picked_up`) rather than an agent taking a queue call. Nobody's
    /// counters, wrap-up, agent events or lamp are about such a call.
    picked_up: Bool,
    /// Set once the passage is over, whichever way it went.
    ended: Option(Int),
    cancelled: Option(Int),
    /// Why a passage that was cancelled was: `exit_key`, `timeout` and the
    /// rest (`reason_to_string`).
    cancel_reason: Option(String),
  )
}

/// The document of the member's passage, read straight out of the month
/// they joined in: its own, or failing that the call id document an earlier
/// release wrote, if that is this passage's (`of_passage`).
///
/// Through the data layer rather than through the writer actor: this is a
/// read, it is on the failover path and not the call path, and the writer
/// has work of its own. It is `open_doc` and not the cached one because a
/// cache that answered with what this node believed before the failover
/// would defeat the whole point.
///
/// `Ok(None)` is a passage with no document: the datastore said it is not
/// there, or that the month's database is not (`absent_as_none`). Anything
/// else it said is an `Error`, and is not the same thing. A takeover that
/// took a datastore that did not answer for a passage with no record would
/// settle a caller whose answered call ended unwatched as a hang-up, and
/// offer again a caller whose passage the record says is over
/// (`call/recovery`).
pub fn read(kz: Kazoo, member: Member) -> Result(Option(Passage), Error) {
  let db = modb.db_name(member.account_id, at: Some(member.joined))
  use #(_doc_id, found) <- result.map(
    locate_through(member, True, fn(doc_id) {
      kz.datamgr.open_doc(db, doc_id) |> absent_as_none
    }),
  )
  option.map(found, passage)
}

/// One `queue_call` document as a `Passage`. Total: a document missing
/// everything is a caller nothing has happened to yet.
pub fn passage(document: Value) -> Passage {
  Passage(
    offer: open_offer(
      doc.get_list(document, ["offered_to"]) |> result.unwrap([]),
    ),
    answered: doc.get_int(document, ["answered"]) |> option.from_result,
    agent_id: doc.get_string(document, ["agent_id"]) |> option.from_result,
    agent_call_id: doc.get_string(document, ["agent_call_id"])
      |> option.from_result,
    picked_up: doc.get_bool(document, ["picked_up"]) |> result.unwrap(False),
    ended: doc.get_int(document, ["ended"]) |> option.from_result,
    cancelled: doc.get_int(document, ["cancelled"]) |> option.from_result,
    cancel_reason: doc.get_string(document, ["cancel_reason"])
      |> option.from_result,
  )
}

/// The offer that is still open: the newest second among the entries that
/// have no outcome, and everybody rung in it.
///
/// Entries with an outcome are offers that came back and are over. Taking
/// the newest second rather than every open entry is what keeps a document
/// whose earlier outcome was lost -- a node that died between the ring and
/// the reply -- from reporting an offer that stopped ringing long ago.
fn open_offer(offers: List(Value)) -> Option(Offered) {
  let open =
    list.filter(offers, fn(offer) {
      doc.get_string(offer, ["outcome"]) == Error(Nil)
    })
  let newest =
    list.fold(open, 0, fn(newest, offer) {
      int.max(newest, doc.get_int(offer, ["at"]) |> result.unwrap(0))
    })
  let newest_offer =
    list.filter(open, fn(offer) { doc.get_int(offer, ["at"]) == Ok(newest) })
  let agents =
    list.filter_map(newest_offer, fn(offer) {
      doc.get_string(offer, ["agent_id"])
    })
  let leg_prefix =
    list.find_map(newest_offer, fn(offer) {
      doc.get_string(offer, ["leg_prefix"])
    })
    |> option.from_result
  let pickup =
    list.any(newest_offer, fn(offer) {
      doc.get_bool(offer, ["pickup"]) == Ok(True)
    })
  case agents {
    [] -> None
    _rung ->
      Some(Offered(
        agents: agents,
        at: newest,
        leg_prefix: leg_prefix,
        pickup: pickup,
      ))
  }
}

// --- The status log --------------------------------------------------------

/// One availability change, for the status log in requirement 1.7.
///
/// The document id carries the agent and the second, so the same change
/// written twice -- two nodes acting on one event, which requirement 0.6
/// says must be safe -- is one document.
pub fn status_change(
  account_id: String,
  agent_id: String,
  from: Option(String),
  to: String,
  source: String,
  at: Int,
) -> Nil {
  metrics.inc(metrics.records_edit_status_change)
  send(
    Change(
      Month(account_id, at),
      status_change_id(agent_id, to, at),
      status_change_type,
      fn(_existing) {
        doc.object_some([
          #("agent_id", Some(doc.String(agent_id))),
          #("from", option.map(from, doc.String)),
          #("to", Some(doc.String(to))),
          #("source", Some(doc.String(source))),
          #("timestamp", Some(doc.Int(at))),
        ])
      },
    ),
  )
}

@external(erlang, "callcenter_ffi", "status_change_id")
fn status_change_id(agent_id: String, to: String, at: Int) -> String

// --- The agent's counters --------------------------------------------------

/// The counters strategies 5 and 6 will need, kept from the MVP so that
/// adding them is a module and not a data migration, and read by
/// `longest_idle` today.
pub type Counters {
  Counters(
    calls_answered: Int,
    talk_time_s: Int,
    missed: Int,
    last_call_end: Option(Int),
  )
}

pub fn no_counters() -> Counters {
  Counters(calls_answered: 0, talk_time_s: 0, missed: 0, last_call_end: None)
}

pub fn counters(document: Value) -> Counters {
  Counters(
    calls_answered: doc.get_int(document, ["counters", "calls_answered"])
      |> result.unwrap(0),
    talk_time_s: doc.get_int(document, ["counters", "talk_time_s"])
      |> result.unwrap(0),
    missed: doc.get_int(document, ["counters", "missed"]) |> result.unwrap(0),
    last_call_end: doc.get_int(document, ["counters", "last_call_end"])
      |> option.from_result,
  )
}

pub fn counters_to_value(counters: Counters) -> Value {
  doc.object_some([
    #("calls_answered", Some(doc.Int(counters.calls_answered))),
    #("talk_time_s", Some(doc.Int(counters.talk_time_s))),
    #("missed", Some(doc.Int(counters.missed))),
    #("last_call_end", option.map(counters.last_call_end, doc.Int)),
  ])
}

/// The agent answered a queue call (legacy non-passage helper).
pub fn agent_answered(account_id: String, agent_id: String) -> Nil {
  metrics.inc(metrics.records_edit_agent_counter)
  count(account_id, agent_id, fn(counters) {
    Counters(..counters, calls_answered: counters.calls_answered + 1)
  })
}

/// Deterministic counter edit for an agent answer (`ans:<passage_id>`),
/// respecting the agent's current login boundary (`counters_since`).
pub fn agent_answered_edit(member: Member, agent_id: String, at: Int) -> Edit {
  agent_answered_edit_for(member, agent_id, at, None)
}

/// Deterministic counter edit for an agent answer bound to `login_id`.
pub fn agent_answered_edit_for(
  member: Member,
  agent_id: String,
  at: Int,
  login_id: Option(String),
) -> Edit {
  metrics.inc(metrics.records_edit_agent_counter)
  counter_edit(
    member.account_id,
    agent_id,
    answer_credit(passage_id(member), at, login_id),
  )
}

/// The agent missed an offer (legacy non-passage helper).
pub fn agent_missed(account_id: String, agent_id: String) -> Nil {
  metrics.inc(metrics.records_edit_agent_counter)
  count(account_id, agent_id, fn(counters) {
    Counters(..counters, missed: counters.missed + 1)
  })
}

/// Deterministic counter edit for an eligible agent miss
/// (`miss:<passage_id>:<leg_prefix>`), respecting `counters_since`.
pub fn agent_missed_edit(
  member: Member,
  agent_id: String,
  leg_prefix: String,
  at: Int,
) -> Edit {
  agent_missed_edit_for(member, agent_id, leg_prefix, at, None)
}

/// Deterministic counter edit for an eligible agent miss bound to `login_id`.
pub fn agent_missed_edit_for(
  member: Member,
  agent_id: String,
  leg_prefix: String,
  at: Int,
  login_id: Option(String),
) -> Edit {
  metrics.inc(metrics.records_edit_agent_counter)
  counter_edit(
    member.account_id,
    agent_id,
    miss_credit(passage_id(member), leg_prefix, at, login_id),
  )
}

/// The agent's queue call ended (legacy non-passage helper). Keeps
/// `last_call_end` monotonic within a login.
pub fn agent_call_ended(
  account_id: String,
  agent_id: String,
  talk_time_s: Int,
  at: Int,
) -> Nil {
  metrics.inc(metrics.records_edit_agent_counter)
  count(account_id, agent_id, fn(counters) {
    Counters(
      ..counters,
      talk_time_s: counters.talk_time_s + int.max(0, talk_time_s),
      last_call_end: Some(monotonic_end(counters.last_call_end, at)),
    )
  })
}

/// Deterministic counter edit for an agent's completed call bound to the call's
/// original `answered_at` and `login_id`, so a call answered before a login
/// reset never leaks talk time into the new login.
pub fn agent_call_ended_edit_for(
  member: Member,
  agent_id: String,
  talk_time_s: Int,
  answered_at: Int,
  ended_at: Int,
  login_id: Option(String),
) -> Edit {
  metrics.inc(metrics.records_edit_agent_counter)
  counter_edit(
    member.account_id,
    agent_id,
    end_credit(passage_id(member), answered_at, ended_at, talk_time_s, login_id),
  )
}

fn monotonic_end(prev: Option(Int), at: Int) -> Int {
  case prev {
    Some(earlier) -> int.max(earlier, at)
    None -> at
  }
}

/// Back to zero, which is what logging in means: every counter is "since
/// login" and the strategies that read them say so.
pub fn reset_counters(account_id: String, agent_id: String) -> Nil {
  count(account_id, agent_id, fn(_counters) { no_counters() })
}

/// Deterministic edit for resetting agent counters for the login at `login_at`.
pub fn reset_counters_edit(
  account_id: String,
  agent_id: String,
  login_at: Int,
) -> Edit {
  reset_counters_edit_for(account_id, agent_id, login_at, None)
}

/// Deterministic edit for resetting agent counters for `(login_at, login_id)`.
pub fn reset_counters_edit_for(
  account_id: String,
  agent_id: String,
  login_at: Int,
  login_id: Option(String),
) -> Edit {
  ChangeStamped(
    Account(account_id),
    agent_document_id(agent_id),
    agent_type,
    reset_op_id_for(login_at, login_id),
    None,
    None,
    fn(existing) {
      let document = agent_doc_base(agent_id, existing)
      let current_since =
        doc.get_int(document, ["counters_since"]) |> result.unwrap(0)
      let current_login = agent_login_id(document)
      let already_newer = case login_id {
        Some(lid) if lid != "" ->
          current_login == Some(lid)
          || { login_at > 0 && current_since > login_at }
          || {
            login_at > 0
            && current_since == login_at
            && login_id_not_newer(lid, current_login)
          }
        _ -> login_at > 0 && current_since >= login_at
      }
      case already_newer {
        True -> Ok(None)
        False -> {
          let reset =
            document
            |> doc.set(["counters"], counters_to_value(no_counters()))
            |> doc.set(["counters_since"], doc.Int(login_at))
          let reset = case login_id {
            Some(lid) if lid != "" ->
              doc.set(reset, ["counters_login_id"], doc.String(lid))
            _ -> reset
          }
          Ok(Some(reset))
        }
      }
    },
  )
}

fn count(
  account_id: String,
  agent_id: String,
  apply: fn(Counters) -> Counters,
) -> Nil {
  send(counting(account_id, agent_id, apply))
}

/// The change to an agent's counters `apply` makes, as the writer takes it.
pub fn counting(
  account_id: String,
  agent_id: String,
  apply: fn(Counters) -> Counters,
) -> Edit {
  Change(
    Account(account_id),
    agent_document_id(agent_id),
    agent_type,
    fn(existing) {
      let document = agent_doc_base(agent_id, existing)
      doc.set(
        document,
        ["counters"],
        counters_to_value(apply(counters(document))),
      )
    },
  )
}

/// Deterministic, login-bounded change carrying `stamp_at` (for stamp window
/// provenance), `boundary_at` (original call/miss timestamp), and `login_id`
/// (exact login session identity, distinguishing same-second resets).
pub fn counting_stamped_for(
  account_id: String,
  agent_id: String,
  op_id: String,
  stamp_at: Int,
  boundary_at: Int,
  login_id: Option(String),
  apply: fn(Counters) -> Counters,
) -> Edit {
  let stamp_opt = case stamp_at > 0 {
    True -> Some(stamp_at)
    False -> None
  }
  ChangeStamped(
    Account(account_id),
    agent_document_id(agent_id),
    agent_type,
    op_id,
    stamp_opt,
    None,
    fn(existing) {
      let document = agent_doc_base(agent_id, existing)
      let login_since =
        doc.get_int(document, ["counters_since"]) |> result.unwrap(0)
      let doc_login = agent_login_id(document)
      use belongs <- result.map(belongs_to_login(
        login_id,
        boundary_at,
        doc_login,
        login_since,
      ))
      case belongs {
        False -> None
        True ->
          Some(doc.set(
            document,
            ["counters"],
            counters_to_value(apply(counters(document))),
          ))
      }
    },
  )
}

/// Reconcile a durable repair marker against its authoritative `queue_call`
/// passage document and `callcenter_agent` document.
///
/// Uses `backlog.stamp_status` (preserving the eviction floor): if an operation
/// is `PastWindow`, refuses to blindly increment or resolve the marker and
/// returns `Error("ambiguous_past_window")` — use `reconcile_login_counters`
/// for an authoritative per-login rebuild when stamps have been evicted.
pub fn reconcile_passage_counters(
  store: Store,
  member: Member,
  agent_id: String,
  repair_op_id: Option(String),
) -> Result(Bool, String) {
  let passage_doc_id = passage_id(member)
  use passage_doc <- result.try(
    store.read(Month(member.account_id, member.joined), passage_doc_id)
    |> result.map_error(kazoo.error_to_string),
  )
  let credits = passage_credits(passage_doc, passage_doc_id, agent_id)
  let edits =
    list.map(credits, fn(credit) {
      counter_edit(member.account_id, agent_id, credit)
    })
  let applied =
    list.try_fold(edits, False, fn(changed, edit) {
      case edit {
        ChangeStamped(where:, doc_id:, kind:, op_id:, event_at:, update:, ..) -> {
          use existing <- result.try(
            store.read(where, doc_id)
            |> absent_as_none
            |> result.map_error(kazoo.error_to_string),
          )
          case backlog.check_stamp(existing, op_id, event_at) {
            backlog.AlreadyApplied -> Ok(changed)
            backlog.PastWindow(_) -> Error("ambiguous_past_window")
            backlog.WithinWindow ->
              case update(existing) {
                Error(reason) -> Error(reason)
                Ok(None) -> Ok(changed)
                Ok(Some(updated)) -> {
                  let doc_to_save =
                    updated
                    |> backlog.stamp_with_limit(
                      existing,
                      op_id,
                      event_at,
                      backlog.agent_stamps_kept,
                    )
                    |> attach_id_and_rev(doc_id, existing)
                  use _ <- result.try(
                    store.save(where, doc_id, kind, doc_to_save)
                    |> result.map_error(kazoo.error_to_string),
                  )
                  Ok(True)
                }
              }
          }
        }
        _ -> Ok(changed)
      }
    })
  use did_change <- result.try(applied)
  let covered =
    list.filter_map(credits, fn(c) {
      case repair_op_id == Some(c.id) {
        True -> Ok(c.id)
        False -> Error(Nil)
      }
    })
  resolve_repair_markers(
    store,
    member.account_id,
    agent_document_id(agent_id),
    covered,
  )
  |> result.replace(did_change)
}

/// Authoritative per-login counter rebuild from a caller-supplied snapshot of
/// passage documents belonging to `agent_id`'s active login.
///
/// Safety contract (Findings F & 7): prefer `reconcile_login_counters_with`
/// for operational repair so each attempt reads the agent document before
/// loading passages. When using this precomputed-list API, callers MUST supply
/// `expected_login` and `expected_rev` captured from the agent document BEFORE
/// loading `passages`; if the live login or revision moved (either before this
/// call or during save), returns `Error("conflict_stale_snapshot")` without
/// writing so concurrent credits are never erased.
pub fn reconcile_login_counters(
  store: Store,
  account_id: String,
  agent_id: String,
  expected_login: Option(String),
  expected_rev: Option(String),
  passages: List(Value),
  repair_op_ids: List(String),
) -> Result(Counters, String) {
  reconcile_login_counters_once(
    store,
    account_id,
    agent_id,
    expected_login,
    expected_rev,
    passages,
    repair_op_ids,
  )
}

/// Same as `reconcile_login_counters`, accepting a fresh passage snapshot
/// loader `load_passages(active_login_id, counters_since)` so conflict retries
/// always re-read an authoritative up-to-date passage snapshot.
pub fn reconcile_login_counters_with(
  store: Store,
  account_id: String,
  agent_id: String,
  load_passages: fn(Option(String), Int) -> Result(List(Value), String),
  repair_op_ids: List(String),
) -> Result(Counters, String) {
  reconcile_login_counters_fresh_loop(
    store,
    account_id,
    agent_id,
    load_passages,
    repair_op_ids,
    8,
  )
}

fn reconcile_login_counters_fresh_loop(
  store: Store,
  account_id: String,
  agent_id: String,
  load_passages: fn(Option(String), Int) -> Result(List(Value), String),
  repair_op_ids: List(String),
  retries_left: Int,
) -> Result(Counters, String) {
  let doc_id = agent_document_id(agent_id)
  use existing <- result.try(
    store.read(Account(account_id), doc_id)
    |> absent_as_none
    |> result.map_error(kazoo.error_to_string),
  )
  let base = agent_doc_base(agent_id, existing)
  let login_since = doc.get_int(base, ["counters_since"]) |> result.unwrap(0)
  let active_login = agent_login_id(base)
  use passages <- result.try(load_passages(active_login, login_since))
  case
    save_reconciled_login_counters(
      store,
      account_id,
      agent_id,
      doc_id,
      existing,
      base,
      login_since,
      active_login,
      passages,
      repair_op_ids,
    )
  {
    Ok(rebuilt) -> Ok(rebuilt)
    Error("conflict_stale_snapshot") if retries_left > 0 ->
      reconcile_login_counters_fresh_loop(
        store,
        account_id,
        agent_id,
        load_passages,
        repair_op_ids,
        retries_left - 1,
      )
    Error(err) -> Error(err)
  }
}

fn reconcile_login_counters_once(
  store: Store,
  account_id: String,
  agent_id: String,
  expected_login: Option(String),
  expected_rev: Option(String),
  passages: List(Value),
  repair_op_ids: List(String),
) -> Result(Counters, String) {
  let doc_id = agent_document_id(agent_id)
  use existing <- result.try(
    store.read(Account(account_id), doc_id)
    |> absent_as_none
    |> result.map_error(kazoo.error_to_string),
  )
  let live_rev =
    option.then(existing, fn(d) {
      doc.get_string(d, ["_rev"]) |> option.from_result
    })
  let base = agent_doc_base(agent_id, existing)
  let login_since = doc.get_int(base, ["counters_since"]) |> result.unwrap(0)
  let active_login = agent_login_id(base)
  case live_rev == expected_rev && active_login == expected_login {
    False -> Error("conflict_stale_snapshot")
    True ->
      save_reconciled_login_counters(
        store,
        account_id,
        agent_id,
        doc_id,
        existing,
        base,
        login_since,
        active_login,
        passages,
        repair_op_ids,
      )
  }
}

fn save_reconciled_login_counters(
  store: Store,
  account_id: String,
  agent_id: String,
  doc_id: String,
  existing: Option(Value),
  base: Value,
  login_since: Int,
  active_login: Option(String),
  passages: List(Value),
  repair_op_ids: List(String),
) -> Result(Counters, String) {
  // Without a passage identity unrelated events would share one stamp.
  use groups <- result.try(
    list.try_map(passages, fn(p) {
      let id = passage_doc_id(p)
      case passage_credits(p, id, agent_id) {
        [_, ..] if id == "" -> Error("missing_passage_id")
        credits -> Ok(credits)
      }
    }),
  )
  use #(rebuilt, stamps_rev, seen) <- result.try(
    list.try_fold(
      list.flatten(groups),
      #(no_counters(), [], set.new()),
      fn(acc, credit) {
        let #(total, stamps, seen) = acc
        use belongs <- result.map(belongs_to_login(
          credit.login,
          credit.boundary,
          active_login,
          login_since,
        ))
        case belongs && !set.contains(seen, credit.id) {
          False -> acc
          True -> #(
            credit.apply(total),
            [#(credit.id, credit.at), ..stamps],
            set.insert(seen, credit.id),
          )
        }
      },
    ),
  )
  // Clear prior stamp fields before stamping ONLY the operations actually
  // incorporated from `passages`, then save with the exact revision read so
  // any concurrent write triggers `Conflict` and aborts instead of erasing
  // newer credits (Finding F).
  let clean_base = backlog.clear_stamps(base)
  let sorted_ops = list.sort(stamps_rev, fn(a, b) { int.compare(a.1, b.1) })
  let stamped_base =
    list.fold(sorted_ops, clean_base, fn(d, pair) {
      let #(op_id, at) = pair
      backlog.stamp_with_limit(
        d,
        Some(d),
        op_id,
        Some(at),
        backlog.agent_stamps_kept,
      )
    })
  let updated =
    stamped_base
    |> doc.set(["counters"], counters_to_value(rebuilt))
    |> attach_id_and_rev(doc_id, existing)
  case store.save(Account(account_id), doc_id, agent_type, updated) {
    Ok(Nil) -> {
      let covered =
        list.filter(repair_op_ids, fn(id) { set.contains(seen, id) })
      use Nil <- result.try(resolve_repair_markers(
        store,
        account_id,
        doc_id,
        covered,
      ))
      Ok(rebuilt)
    }
    Error(kazoo.Conflict) -> Error("conflict_stale_snapshot")
    Error(err) -> Error(kazoo.error_to_string(err))
  }
}

fn passage_doc_id(passage_doc: Value) -> String {
  case doc.get_string(passage_doc, ["_id"]) {
    Ok(id) if id != "" -> id
    _ ->
      case
        doc.get_string(passage_doc, ["call_id"]),
        doc.get_string(passage_doc, ["queue_id"]),
        doc.get_int(passage_doc, ["joined"])
      {
        Ok(call_id), Ok(queue_id), Ok(joined) ->
          call_id <> "-" <> queue_id <> "-" <> int.to_string(joined)
        _, _, _ -> ""
      }
  }
}

fn belongs_to_login(
  event_login: Option(String),
  event_at: Int,
  active_login: Option(String),
  login_since: Int,
) -> Result(Bool, String) {
  case event_login, active_login {
    Some(want), Some(have) if want != "" && have != "" -> Ok(want == have)
    _, _ if login_since > 0 && event_at == login_since ->
      Error("ambiguous_login")
    _, _ -> Ok(login_since == 0 || event_at > login_since)
  }
}

fn resolve_repair_markers(
  store: Store,
  account_id: String,
  target: String,
  op_ids: List(String),
) -> Result(Nil, String) {
  list.try_each(op_ids, fn(op_id) {
    let key = repair_document_id(target, op_id)
    // Legacy keys were shared by all agents in a ring-all offer.
    let legacy = "callcenter_repair-" <> escape_op_segment(op_id)
    list.try_each([key, legacy], fn(id) {
      case store.read(Account(account_id), id) {
        Ok(marker) ->
          case
            doc.get_string(marker, ["target_doc_id"]) == Ok(target)
            && doc.get_string(marker, ["op_id"]) == Ok(op_id)
            && doc.get_string(marker, ["target_kind"]) == Ok(agent_type)
          {
            False if id == legacy -> Ok(Nil)
            False -> Error("repair_target_mismatch")
            True ->
              store.save(
                Account(account_id),
                id,
                repair_type,
                doc.set(marker, ["resolved"], doc.Bool(True)),
              )
              |> result.map_error(kazoo.error_to_string)
          }
        Error(NotFound) -> Ok(Nil)
        Error(err) -> Error(kazoo.error_to_string(err))
      }
    })
  })
}

/// Compare two same-second login IDs (`<node>:<ts>:<monotonic_seq>`). Returns
/// `True` when `want` is NOT strictly newer than `current` (so a delayed older
/// same-second reset cannot overwrite a newer installed login).
fn login_id_not_newer(want: String, current: Option(String)) -> Bool {
  case current {
    None -> False
    Some("") -> False
    Some(have) ->
      case parse_login_id(want), parse_login_id(have) {
        Ok(#(w_node, w_seq)), Ok(#(h_node, h_seq)) if w_node == h_node ->
          w_seq <= h_seq
        _, _ -> True
      }
  }
}

fn parse_login_id(id: String) -> Result(#(String, Int), Nil) {
  case string.split(id, ":") |> list.reverse {
    [seq_str, _ts_str, ..node_rev] if node_rev != [] -> {
      use seq <- result.try(int.parse(seq_str))
      Ok(#(string.join(list.reverse(node_rev), ":"), seq))
    }
    _ -> Error(Nil)
  }
}

/// Live writes and both repair modes use identical operation identities,
/// session boundaries, and counter arithmetic.
type Credit {
  Credit(
    id: String,
    at: Int,
    boundary: Int,
    login: Option(String),
    apply: fn(Counters) -> Counters,
  )
}

fn counter_edit(account: String, agent: String, credit: Credit) -> Edit {
  counting_stamped_for(
    account,
    agent,
    credit.id,
    credit.at,
    credit.boundary,
    credit.login,
    credit.apply,
  )
}

fn answer_credit(id: String, at: Int, login: Option(String)) -> Credit {
  Credit("ans:" <> id, at, at, login, fn(c) {
    Counters(..c, calls_answered: c.calls_answered + 1)
  })
}

fn miss_credit(
  id: String,
  prefix: String,
  at: Int,
  login: Option(String),
) -> Credit {
  Credit(miss_id(id, prefix), at, at, login, fn(c) {
    Counters(..c, missed: c.missed + 1)
  })
}

fn end_credit(
  id: String,
  answered: Int,
  ended: Int,
  talk: Int,
  login: Option(String),
) -> Credit {
  Credit("end:" <> id, ended, answered, login, fn(c) {
    Counters(
      ..c,
      talk_time_s: c.talk_time_s + int.max(0, talk),
      last_call_end: Some(monotonic_end(c.last_call_end, ended)),
    )
  })
}

/// The writer may die between closing a passage and saving the end
/// credit. Closed passages are invisible to the open-call sweep. On the
/// next answer, check the retained operations for an unmatched answer.
/// At most one passage read, and none for an agent with paired stamps.
fn interrupted_end(
  store: Store,
  account: String,
  agent: String,
  current: String,
  before: Value,
) -> Result(Edit, Nil) {
  let ids = doc.strings(before, [backlog.stamps_field])
  let retained = set.from_list(ids)
  use prior <- result.try(
    list.find_map(list.reverse(ids), fn(id) {
      case id {
        "ans:" <> prior if prior != current ->
          case set.contains(retained, "end:" <> prior) {
            False -> Ok(prior)
            True -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    }),
  )
  // The last component of a passage id is its joining second, even
  // for a call which answered in a later monthly database.
  use ans <- result.try(
    doc.get_int(before, [backlog.stamp_times_field, "ans:" <> prior]),
  )
  use joined <- result.try(
    string.split(prior, "-") |> list.last |> result.try(int.parse),
  )
  case joined > 0 && joined <= ans {
    False -> Error(Nil)
    True -> {
      use p <- result.try(
        store.read(Month(account, joined), prior) |> result.replace_error(Nil),
      )
      use call <- result.try(doc.get_string(p, ["call_id"]))
      use queue <- result.try(doc.get_string(p, ["queue_id"]))
      use end <- result.try(doc.get_int(p, ["ended"]))
      case
        prior == call <> "-" <> queue <> "-" <> int.to_string(joined)
        && doc.get_int(p, ["joined"]) == Ok(joined)
        && doc.get_string(p, ["agent_id"]) == Ok(agent)
        && doc.get_int(p, ["answered"]) == Ok(ans)
        && doc.get_bool(p, ["picked_up"]) != Ok(True)
        && end >= ans
      {
        False -> Error(Nil)
        True -> {
          let login =
            doc.get_string(p, ["answer_login_id"]) |> option.from_result
          Ok(counter_edit(
            account,
            agent,
            end_credit(prior, ans, end, end - ans, login),
          ))
        }
      }
    }
  }
}

fn passage_credits(p: Value, id: String, agent: String) -> List(Credit) {
  let misses =
    doc.get_list(p, ["offered_to"])
    |> result.unwrap([])
    |> list.filter_map(fn(row) {
      case
        doc.get_string(row, ["agent_id"]) == Ok(agent)
        && doc.get_bool(row, ["count_miss"]) == Ok(True)
        && doc.get_bool(row, ["pickup"]) != Ok(True),
        doc.get_string(row, ["leg_prefix"])
      {
        True, Ok(prefix) if prefix != "" -> {
          let at =
            doc.get_int(row, ["outcome_at"])
            |> result.lazy_or(fn() { doc.get_int(row, ["at"]) })
            |> result.unwrap(0)
          Ok(miss_credit(
            id,
            prefix,
            at,
            doc.get_string(row, ["login_id"]) |> option.from_result,
          ))
        }
        _, _ -> Error(Nil)
      }
    })
  let ended = fn(at, login, rest) {
    case doc.get_int(p, ["ended"]) {
      Ok(end) -> [end_credit(id, at, end, end - at, login), ..rest]
      _ -> rest
    }
  }
  case
    doc.get_bool(p, ["picked_up"]) == Ok(True),
    doc.get_string(p, ["agent_id"]),
    doc.get_int(p, ["answered"])
  {
    True, _, _ -> misses
    False, Ok(winner), Ok(at) if winner == agent -> {
      let login = doc.get_string(p, ["answer_login_id"]) |> option.from_result
      [answer_credit(id, at, login), ..ended(at, login, misses)]
    }
    False, Ok(_), Ok(_) -> misses
    _, _, _ ->
      case
        doc.get_string(p, ["close_agent_id"]),
        doc.get_int(p, ["close_answered_at"])
      {
        Ok(winner), Ok(at) if winner == agent ->
          ended(
            at,
            doc.get_string(p, ["close_login_id"]) |> option.from_result,
            misses,
          )
        _, _ -> misses
      }
  }
}

fn agent_doc_base(agent_id: String, existing: Option(Value)) -> Value {
  case existing {
    Some(document) -> document
    None ->
      doc.object([
        #("agent_id", doc.String(agent_id)),
        #("availability", doc.String("logged_out")),
      ])
  }
}

/// The `callcenter_agent` document of a user. One per agent, by user id, so
/// that it maps to a row without difficulty when the datastore changes.
pub fn agent_document_id(agent_id: String) -> String {
  "callcenter_agent-" <> agent_id
}

// --- The wire names --------------------------------------------------------

/// The `Result` values `kapi_callcenter` validates.
pub fn result_to_string(result: EndResult) -> String {
  case result {
    Completed -> "completed"
    AgentHangup -> "agent_hangup"
    CallerHangup -> "caller_hangup"
    FailedBridge -> "failed"
    Transferred -> "transferred"
  }
}

pub fn result_from_string(name: String) -> EndResult {
  case name {
    "agent_hangup" -> AgentHangup
    "caller_hangup" -> CallerHangup
    "failed" -> FailedBridge
    "transferred" -> Transferred
    _completed -> Completed
  }
}

/// The `Reason` values `kapi_callcenter` validates.
pub fn reason_to_string(reason: CancelReason) -> String {
  case reason {
    Hangup -> "hangup"
    Timeout -> "timeout"
    NoAgentTimeout -> "no_agent_timeout"
    ExitKey -> "exit_key"
    QueueFull -> "queue_full"
    Transfer -> "transfer"
    QueueDeleted -> "queue_deleted"
    Quarantined -> "quarantined"
  }
}

pub fn reason_from_string(name: String) -> CancelReason {
  case name {
    "timeout" -> Timeout
    "no_agent_timeout" -> NoAgentTimeout
    "exit_key" -> ExitKey
    "queue_full" -> QueueFull
    "transfer" -> Transfer
    "queue_deleted" -> QueueDeleted
    "quarantined" -> Quarantined
    _hangup -> Hangup
  }
}

@external(erlang, "callcenter_ffi", "monotonic_ms")
fn monotonic_ms() -> Int

@external(erlang, "erlang", "atom_to_binary")
fn name_to_scope(name: Name(Message)) -> String

@external(erlang, "callcenter_ffi", "records_wal_start")
fn records_wal_start(scope: String) -> Int

@external(erlang, "callcenter_ffi", "records_wal_batch")
fn records_wal_batch(scope: String, count: Int) -> List(#(Int, Edit, Int))

@external(erlang, "callcenter_ffi", "records_wal_append")
fn records_wal_append(scope: String, edit: Edit, since_ms: Int) -> Int

@external(erlang, "callcenter_ffi", "records_wal_ack")
fn records_wal_ack(scope: String, op_seq: Int) -> Nil

@external(erlang, "callcenter_ffi", "records_wal_pending_ops")
fn records_wal_pending_ops(scope: String) -> List(#(Int, Edit, Int))

@external(erlang, "callcenter_ffi", "records_wal_unclaimed_before")
fn records_wal_unclaimed_before(
  scope: String,
  max_seq: Int,
) -> List(#(Int, Edit, Int))

@external(erlang, "callcenter_ffi", "records_wal_unclaimed")
fn records_wal_unclaimed(scope: String) -> List(#(Int, Edit, Int))

@external(erlang, "callcenter_ffi", "records_wal_claim")
fn records_wal_claim(scope: String, seq: Int) -> Nil

@external(erlang, "callcenter_ffi", "records_wal_attached")
fn records_wal_attached(scope: String) -> Bool

@external(erlang, "callcenter_ffi", "records_wal_is_unclaimed")
fn records_wal_is_unclaimed(scope: String, op_seq: Int) -> Bool

@external(erlang, "callcenter_ffi", "records_wal_add_unresolved")
fn records_wal_add_unresolved(scope: String, delta: Int) -> Nil

@external(erlang, "callcenter_ffi", "records_wal_clear")
fn records_wal_clear(scope: String) -> Nil

@external(erlang, "callcenter_ffi", "records_wal_reset")
fn records_wal_reset(scope: String) -> Nil

@external(erlang, "callcenter_ffi", "records_wal_detached_drop")
fn records_wal_detached_drop(scope: String) -> Bool

@external(erlang, "callcenter_ffi", "records_wal_incarnation")
fn records_wal_incarnation(scope: String) -> String
