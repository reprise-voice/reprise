//// What the record writer holds while the datastore will not take it:
//// every write it has not managed yet, by the document it is for, oldest
//// first.
////
//// A write the datastore could not take used to be logged and dropped. For
//// a `queue_call` record that is survivable -- the sweep closes a record
//// left open -- but an agent's counter increment dropped during an outage
//// is gone for good, and nothing counts it again. So the writer keeps what it could
//// not write and tries again, and this module is what it keeps it in and
//// the rules it keeps it by. Nothing here reads or writes a document.
////
//// Three things matter, and each is a rule here:
////
//// - **Order, per document.** Two changes to one document are made in the
////   order they were asked for: `offered` before `offer_outcome`, an answer
////   before an end. So while a document has a write waiting, every later
////   write to it waits behind it, even one the datastore would take. Writes
////   to different documents keep no order between them; none needs one.
//// - **Once.** A write whose answer never came back may have landed. Tried
////   again blindly, an increment counts twice. So every write carries an id,
////   and the document it makes carries the ids of the last few writes that
////   made it (`stamps_field`). A write tried again first reads the
////   document, and one whose id is already there is done.
//// - **Bounded.** A node that holds writes for an outage that does not end
////   holds them in memory. At most `most` are held and none longer than
////   `oldest_ms`; beyond either the oldest is given up and logged.
////
//// What a node that stops holds is lost with it. That is the limit of
//// keeping it in memory, and it is no worse than dropping it at once.

import callcenter/ordered.{type Index}
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import kazoo/doc.{type Value}
import kazoo/kazoo.{type Error, Conflict, Invalid, NotFound, Unavailable}

/// The first wait before a write the datastore did not take is tried again.
pub const first_retry_ms = 1000

/// The longest wait between two tries: what a write waits at most after the
/// datastore is back, once an outage has gone on long enough for the waits
/// to grow to it.
pub const longest_retry_ms = 10_000

/// How long a write is held before it is given up: an hour.
pub const oldest_ms = 3_600_000

/// How many writes are held at most. A busy node writes a few a second, so
/// this is well over an hour of them.
pub const most = 20_000

/// How many times a write that lost a race -- the document changed between
/// its read and its write -- is read and made again at once before it waits
/// with the rest.
pub const races = 3

/// The field every document the writer writes carries the ids of the last
/// writes that made it in. Private (`pvt_`), so no API answers with it and
/// no view emits it.
pub const stamps_field = "pvt_callcenter_writes"

/// Parallel map of `stamp_id -> event_at` (Gregorian seconds) for retained
/// stamps that carry an event timestamp, used to advance `stamps_floor_field`
/// when a stamp is evicted or trimmed by an older writer.
pub const stamp_times_field = "pvt_callcenter_write_times"

/// Maximum `event_at` of any stamp ever evicted from `stamps_field` on this
/// document. An incoming counter operation whose `event_at <= floor` and whose
/// id is no longer in `stamps_field` is older than the provable deduplication
/// window and must be flagged for reconciliation rather than blindly applied.
pub const stamps_floor_field = "pvt_callcenter_writes_floor"

/// How many ids non-agent documents keep.
pub const stamps_kept = 8

/// How many ids `callcenter_agent` documents keep by default so busy agents
/// retain operation evidence across retries without early eviction.
pub const agent_stamps_kept = 64

/// Result of checking a write id against a document's stamp history and
/// provable eviction watermark.
pub type StampCheck {
  /// The id is present in `pvt_callcenter_writes`: provably already applied.
  AlreadyApplied
  /// Not present and within the provable window (safe to apply).
  WithinWindow
  /// Not present, and `event_at <= floor`: an earlier eviction (or older-writer
  /// trim) prevents proving whether this write was already applied.
  PastWindow(floor: Int)
}

/// Why the datastore did not take a write.
pub type Failure {
  /// The document changed between the read and the write: read it again
  /// and make the change again.
  Raced
  /// The datastore did not answer, or not in time, or not usefully: it is
  /// down, restarting or unreachable. Try again later.
  Away
  /// The datastore answered that it will not take this write, and it will
  /// answer the same again: give it up.
  Refused
}

/// What an error from the datastore means for the write that met it.
///
/// Most spellings of an outage reach here as `Invalid`, not `Unavailable`:
/// `kazoo_gleam` names three (`unavailable`, `timeout`, `db_not_reachable`)
/// and passes the rest through, and a stopped CouchDB answers
/// `connect_timeout` or `econnrefused`. So anything not known to be final
/// is taken as the datastore being away, and it is the write's age that
/// ends a failure nobody foresaw. What is final is a missing database, a
/// refusal, and any 4xx the datastore gave (`400: bad_request`).
pub fn failure(error: Error) -> Failure {
  case error {
    Conflict -> Raced
    Unavailable -> Away
    NotFound -> Refused
    Invalid(reason) ->
      case is_final(reason) {
        True -> Refused
        False -> Away
      }
  }
}

fn is_final(reason: String) -> Bool {
  case reason {
    "db_not_found"
    | "client_error"
    | "forbidden"
    | "illegal_database_name"
    | "invalid_db_name" -> True
    _ -> string.starts_with(reason, "4") && string.contains(reason, ": ")
  }
}

// --- Stamps ------------------------------------------------------------------

/// Whether a write already made the document: its id is among the last
/// writes it carries.
pub fn stamped(document: Option(Value), id: String) -> Bool {
  case document {
    Some(document) -> list.contains(stamps(document), id)
    None -> False
  }
}

/// Check `id` (with optional `event_at`) against the document's retained
/// stamps and provable watermark. Also detects timestamps whose stamp id was
/// trimmed out of `stamps_field` by an older writer keeping only 8 entries.
pub fn check_stamp(
  document: Option(Value),
  id: String,
  event_at: Option(Int),
) -> StampCheck {
  case document {
    None -> WithinWindow
    Some(doc) -> {
      let retained = stamps(doc)
      case list.contains(retained, id) {
        True -> AlreadyApplied
        False ->
          case event_at {
            Some(at) if at > 0 -> {
              let floor = effective_floor(doc, retained)
              case floor > 0 && at <= floor {
                True -> PastWindow(floor)
                False -> WithinWindow
              }
            }
            _ -> WithinWindow
          }
      }
    }
  }
}

/// The document a write makes, carrying its id after the ids the document
/// it replaces carried, the last `stamps_kept` of them.
pub fn stamp(written: Value, existing: Option(Value), id: String) -> Value {
  stamp_with_limit(written, existing, id, None, stamps_kept)
}

/// Remove all stamp history fields (`write_ids`, `write_id_times`,
/// `write_id_floor`) from `document` before stamping a fresh authoritative
/// rebuild snapshot so no unverified concurrent stamp is retained alongside
/// replaced totals (Finding F).
pub fn clear_stamps(document: Value) -> Value {
  document
  |> doc.delete([stamps_field])
  |> doc.delete([stamp_times_field])
  |> doc.delete([stamps_floor_field])
}

/// Stamp `written` with `id` (and optional `event_at`), retaining at most
/// `limit` ids and advancing `stamps_floor_field` whenever a timestamped id
/// is evicted (or was trimmed out by an older writer).
pub fn stamp_with_limit(
  written: Value,
  existing: Option(Value),
  id: String,
  event_at: Option(Int),
  limit: Int,
) -> Value {
  let limit = int.max(limit, 1)
  let #(before, before_times, base_floor) = case existing {
    Some(document) -> {
      let ids = stamps(document)
      #(ids, stamp_times(document), effective_floor(document, ids))
    }
    None -> #([], dict.new(), 0)
  }
  let times = case event_at {
    Some(at) if at > 0 -> dict.insert(before_times, id, at)
    _ -> before_times
  }
  let appended = case list.contains(before, id) {
    True -> before
    False -> list.append(before, [id])
  }
  let drop_count = int.max(list.length(appended) - limit, 0)
  let #(evicted, kept) = list.split(appended, drop_count)
  let floor =
    list.fold(evicted, base_floor, fn(acc, evicted_id) {
      case dict.get(times, evicted_id) {
        Ok(at) -> int.max(acc, at)
        Error(Nil) -> acc
      }
    })
  let kept_times =
    list.filter_map(kept, fn(kept_id) {
      case dict.get(times, kept_id) {
        Ok(at) -> Ok(#(kept_id, doc.Int(at)))
        Error(Nil) -> Error(Nil)
      }
    })
  let written =
    doc.set(written, [stamps_field], doc.List(list.map(kept, doc.String)))
  let written = case kept_times {
    [] -> doc.delete(written, [stamp_times_field])
    entries -> doc.set(written, [stamp_times_field], doc.object(entries))
  }
  case floor > 0 {
    True -> doc.set(written, [stamps_floor_field], doc.Int(floor))
    False -> doc.delete(written, [stamps_floor_field])
  }
}

/// The current provable eviction floor on `document` (0 if nothing evicted).
pub fn stamps_floor(document: Value) -> Int {
  effective_floor(document, stamps(document))
}

fn effective_floor(document: Value, retained: List(String)) -> Int {
  let stored = case doc.get_int(document, [stamps_floor_field]) {
    Ok(v) if v > 0 -> v
    _ -> 0
  }
  // If an older writer trimmed `stamps_field` without updating
  // `stamp_times_field`, any entry in `stamp_times_field` missing from
  // `retained` was evicted and advances the provable floor.
  dict.fold(stamp_times(document), stored, fn(acc, stamp_id, at) {
    case list.contains(retained, stamp_id) {
      True -> acc
      False -> int.max(acc, at)
    }
  })
}

fn stamp_times(document: Value) -> Dict(String, Int) {
  case doc.get(document, [stamp_times_field]) {
    Ok(obj) ->
      doc.members(obj)
      |> list.filter_map(fn(pair) {
        case pair.1 {
          doc.Int(at) if at > 0 -> Ok(#(pair.0, at))
          _ -> Error(Nil)
        }
      })
      |> dict.from_list
    Error(Nil) -> dict.new()
  }
}

fn stamps(document: Value) -> List(String) {
  doc.strings(document, [stamps_field])
}

// --- The backlog -------------------------------------------------------------

/// One write held: its id, the write, and when it was first asked for.
pub type Pending(w) {
  Pending(id: String, write: w, since_ms: Int)
}

/// Only document heads compete for eviction. Retry order can change
/// without changing age, and promoting a tail preserves its original age.
type Queue(w) {
  Queue(turn: Int, head: Pending(w), seq: Int, tail: Index(Int, Pending(w)))
}

/// An outage starts with a burst of inserts. Keep the minima for gauges
/// and eviction, and build each ordered index once at the first removal.
/// After that, updates stay incremental until the backlog empties.
type Heads(k) {
  Collecting(first: Option(#(k, String)), entries: List(#(k, String)))
  Indexed(Index(k, String))
}

fn insert(key: k, doc_id: String, heads: Heads(k)) -> Heads(k) {
  case heads {
    Indexed(tree) -> Indexed(ordered.insert(key, doc_id, tree))
    Collecting(first, entries) -> {
      let entry = #(key, doc_id)
      let min = case first {
        None -> entry
        Some(head) -> smaller(entry, head)
      }
      Collecting(Some(min), [entry, ..entries])
    }
  }
}

fn first(heads: Heads(k)) -> Option(#(k, String)) {
  case heads {
    Collecting(min, _) -> min
    Indexed(tree) -> ordered.first(tree)
  }
}

fn remove(key: k, heads: Heads(k)) -> Heads(k) {
  let tree = case heads {
    Collecting(_, entries) -> from_sorted(sort_entries(entries))
    Indexed(tree) -> tree
  }
  case ordered.size(tree) {
    1 -> Collecting(None, [])
    _ -> Indexed(ordered.delete(key, tree))
  }
}

// Use the same integer and pair ordering as OTP's gb_trees.
@external(erlang, "erlang", "min")
fn smaller(a: a, b: a) -> a

@external(erlang, "lists", "sort")
fn sort_entries(entries: List(#(k, String))) -> List(#(k, String))

@external(erlang, "gb_trees", "from_orddict")
fn from_sorted(entries: List(#(k, String))) -> Index(k, String)

pub opaque type Backlog(w) {
  Backlog(
    waiting: Dict(String, Queue(w)),
    order: Heads(Int),
    age: Heads(#(Int, Int)),
    next_seq: Int,
    count: Int,
  )
}

pub fn new() -> Backlog(w) {
  Backlog(dict.new(), Collecting(None, []), Collecting(None, []), 1, 0)
}

pub fn size(backlog: Backlog(w)) -> Int {
  backlog.count
}

pub fn oldest_since_ms(backlog: Backlog(w)) -> Option(Int) {
  option.map(first(backlog.age), fn(entry) { entry.0.0 })
}

pub fn holds(backlog: Backlog(w), key: String) -> Bool {
  dict.has_key(backlog.waiting, key)
}

pub fn add(
  b: Backlog(w),
  key: String,
  pending: Pending(w),
  most: Int,
) -> #(Backlog(w), List(Pending(w))) {
  let seq = b.next_seq
  let #(q, order, age) = case dict.get(b.waiting, key) {
    Ok(q) -> #(
      Queue(..q, tail: ordered.insert(seq, pending, q.tail)),
      b.order,
      b.age,
    )
    Error(Nil) -> #(
      Queue(seq, pending, seq, ordered.new()),
      insert(seq, key, b.order),
      insert(#(pending.since_ms, seq), key, b.age),
    )
  }
  let b =
    Backlog(dict.insert(b.waiting, key, q), order, age, seq + 1, b.count + 1)
  case b.count > most {
    False -> #(b, [])
    True -> {
      let assert Some(#(_, key)) = first(b.age)
      let assert Ok(q) = dict.get(b.waiting, key)
      #(done(b, key), [q.head])
    }
  }
}

pub fn next(b: Backlog(w)) -> Option(#(String, Pending(w))) {
  use #(_, key) <- option.map(first(b.order))
  let assert Ok(q) = dict.get(b.waiting, key)
  #(key, q.head)
}

/// Remove the exact turn and age when the last edit leaves. Re-adding
/// the same document gets a fresh turn, even after non-head eviction.
pub fn done(b: Backlog(w), key: String) -> Backlog(w) {
  case dict.get(b.waiting, key) {
    Error(Nil) -> b
    Ok(q) -> {
      let age = remove(#(q.head.since_ms, q.seq), b.age)
      case ordered.first(q.tail) {
        None ->
          Backlog(
            ..b,
            waiting: dict.delete(b.waiting, key),
            order: remove(q.turn, b.order),
            age:,
            count: b.count - 1,
          )
        Some(#(seq, head)) -> {
          let q = Queue(q.turn, head, seq, ordered.delete(seq, q.tail))
          Backlog(
            ..b,
            waiting: dict.insert(b.waiting, key, q),
            age: insert(#(head.since_ms, seq), key, age),
            count: b.count - 1,
          )
        }
      }
    }
  }
}

pub fn later(b: Backlog(w), key: String) -> Backlog(w) {
  case dict.get(b.waiting, key) {
    Error(Nil) -> b
    Ok(q) ->
      Backlog(
        ..b,
        waiting: dict.insert(b.waiting, key, Queue(..q, turn: b.next_seq)),
        order: insert(b.next_seq, key, remove(q.turn, b.order)),
        next_seq: b.next_seq + 1,
      )
  }
}

pub fn expire(
  b: Backlog(w),
  now_ms: Int,
  oldest_ms: Int,
) -> #(Backlog(w), List(Pending(w))) {
  expire_before(b, now_ms - oldest_ms, [])
}

fn expire_before(
  b: Backlog(w),
  cutoff: Int,
  expired: List(Pending(w)),
) -> #(Backlog(w), List(Pending(w))) {
  case first(b.age) {
    Some(#(#(since, _), key)) if since < cutoff -> {
      let assert Ok(q) = dict.get(b.waiting, key)
      expire_before(done(b, key), cutoff, [q.head, ..expired])
    }
    _ -> #(b, list.reverse(expired))
  }
}

/// The wait after a round the datastore did not finish: twice the last,
/// up to `longest_retry_ms`.
pub fn backoff(delay_ms: Int) -> Int {
  int.min(delay_ms * 2, longest_retry_ms)
}
