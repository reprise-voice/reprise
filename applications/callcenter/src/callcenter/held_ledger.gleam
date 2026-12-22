//// Indexed held-call ledger for `callcenter/shard`.
////
//// Lookups use the call key. Replay and reporting use sequence indexes
//// so a replacement takes its new position and leaves no stale entries.
//// Updates take O(log N). Replaying an account reads only its own calls.

import callcenter/ordered.{type Index}
import callcenter/types
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import kazoo/listener.{type Delivery}

/// What a member is held under: its account, then its call id.
pub type Key =
  #(String, String)

/// One member held: its key, monotonic insertion sequence, the delivery that
/// settles it, which passage through which queue it is, and the caller as
/// their dispatcher was handed them (`None` when held but not dispatched).
pub type Entry {
  Entry(
    key: Key,
    seq: Int,
    delivery: Delivery,
    queue_id: String,
    joined_at: Int,
    member: Option(types.Member),
  )
}

/// Indexed ledger of unsettled deliveries on one shard.
pub opaque type Ledger {
  Ledger(
    by_key: Dict(Key, Entry),
    /// Per-account sequence of `#(seq, call_id)` newest-first.
    by_account: Dict(String, Index(Int, String)),
    order: Index(Int, String),
    next_seq: Int,
  )
}

pub fn new() -> Ledger {
  Ledger(dict.new(), dict.new(), ordered.new(), 1)
}

/// Number of live held deliveries in O(1).
pub fn size(ledger: Ledger) -> Int {
  dict.size(ledger.by_key)
}

/// Look up a held delivery by `(account_id, call_id)` in O(1).
pub fn find(ledger: Ledger, key: Key) -> Result(Entry, Nil) {
  dict.get(ledger.by_key, key)
}

/// Insert or replace a held delivery, assigning a new monotonic sequence
/// number so same-call re-entry moves to the newest position cleanly.
pub fn put(
  ledger: Ledger,
  key: Key,
  delivery: Delivery,
  queue_id: String,
  joined_at: Int,
  member: Option(types.Member),
) -> Ledger {
  let #(account_id, call_id) = key
  let ledger = forget(ledger, key)
  let seq = ledger.next_seq
  let entry = Entry(key, seq, delivery, queue_id, joined_at, member)
  let calls =
    dict.get(ledger.by_account, account_id) |> result.unwrap(ordered.new())
  Ledger(
    by_key: dict.insert(ledger.by_key, key, entry),
    by_account: dict.insert(
      ledger.by_account,
      account_id,
      ordered.insert(seq, call_id, calls),
    ),
    order: ordered.insert(-seq, call_id, ledger.order),
    next_seq: seq + 1,
  )
}

/// Remove a held delivery without settling it.
pub fn forget(ledger: Ledger, key: Key) -> Ledger {
  case find(ledger, key) {
    Error(Nil) -> ledger
    Ok(entry) -> {
      let assert Ok(calls) = dict.get(ledger.by_account, key.0)
      let calls = ordered.delete(entry.seq, calls)
      let by_account = case ordered.empty(calls) {
        True -> dict.delete(ledger.by_account, key.0)
        False -> dict.insert(ledger.by_account, key.0, calls)
      }
      Ledger(
        ..ledger,
        by_key: dict.delete(ledger.by_key, key),
        by_account:,
        order: ordered.delete(-entry.seq, ledger.order),
      )
    }
  }
}

/// Clear `member` on a departing call while keeping its delivery held, in O(1).
pub fn clear_member(ledger: Ledger, key: Key) -> Ledger {
  case dict.get(ledger.by_key, key) {
    Error(Nil) -> ledger
    Ok(entry) ->
      Ledger(
        ..ledger,
        by_key: dict.insert(ledger.by_key, key, Entry(..entry, member: None)),
      )
  }
}

/// Every caller of `account_id` held for dispatching, oldest first, scanning
/// only that account's replay sequence (O(N_account)).
pub fn dispatchable(ledger: Ledger, account_id: String) -> List(types.Member) {
  case dict.get(ledger.by_account, account_id) {
    Error(Nil) -> []
    Ok(entries) -> {
      use call_id <- list.filter_map(ordered.values(entries))
      let assert Ok(entry) = find(ledger, #(account_id, call_id))
      case entry.member {
        Some(member) -> Ok(member)
        None -> Error(Nil)
      }
    }
  }
}

/// Every held call ID on the shard, newest first (matching shard.Report).
pub fn call_ids(ledger: Ledger) -> List(String) {
  ordered.values(ledger.order)
}

@internal
pub fn raw_order_len(ledger: Ledger) -> Int {
  ordered.size(ledger.order)
}

@internal
pub fn raw_account_len(ledger: Ledger, account_id: String) -> Int {
  case dict.get(ledger.by_account, account_id) {
    Ok(entries) -> ordered.size(entries)
    Error(Nil) -> 0
  }
}
