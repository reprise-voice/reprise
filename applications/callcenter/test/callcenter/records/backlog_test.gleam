//// The rules the record writer holds writes by: what a datastore's answer
//// means, how a document says which writes made it, and the order and
//// bounds of what is held.

import callcenter/records/backlog.{Away, Pending, Raced, Refused}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import kazoo/doc
import kazoo/kazoo.{Conflict, Invalid, NotFound, Unavailable}
import support/rng

/// Everything a stopped, restarting or unreachable CouchDB answers is the
/// datastore being away; only what it will answer again is final.
pub fn what_an_answer_means_test() {
  let cases = [
    #(Conflict, Raced),
    #(Unavailable, Away),
    #(Invalid("connect_timeout"), Away),
    #(Invalid("econnrefused"), Away),
    #(Invalid("connection_timeout"), Away),
    #(Invalid("network_unreachable"), Away),
    #(Invalid("tcp_closed"), Away),
    #(Invalid("gateway_timeout"), Away),
    #(Invalid("server_timeout"), Away),
    #(Invalid("server_error"), Away),
    #(Invalid("500: unknown_error"), Away),
    #(Invalid("something nobody foresaw"), Away),
    #(NotFound, Refused),
    #(Invalid("db_not_found"), Refused),
    #(Invalid("client_error"), Refused),
    #(Invalid("forbidden"), Refused),
    #(Invalid("400: bad_request"), Refused),
    #(Invalid("413: document_too_large"), Refused),
  ]
  list.each(cases, fn(case_) {
    let #(error, meaning) = case_
    assert backlog.failure(error) == meaning
  })
}

/// A document carries the ids of the last writes that made it, taken from
/// the one it replaces even when the change built it afresh.
pub fn a_document_names_the_writes_that_made_it_test() {
  let first = backlog.stamp(doc.object([]), None, "w-1")
  assert backlog.stamped(Some(first), "w-1")
  assert !backlog.stamped(Some(first), "w-2")
  assert !backlog.stamped(None, "w-1")

  let afresh =
    backlog.stamp(
      doc.object([#("to", doc.String("ready"))]),
      Some(first),
      "w-2",
    )
  assert backlog.stamped(Some(afresh), "w-1")
  assert backlog.stamped(Some(afresh), "w-2")
}

/// Only the last `stamps_kept` ids are kept.
pub fn a_document_keeps_the_last_few_test() {
  let document =
    rng.upto(backlog.stamps_kept + 3)
    |> list.map(fn(n) { n + 1 })
    |> list.fold(None, fn(document, n) {
      Some(backlog.stamp(doc.object([]), document, "w-" <> int.to_string(n)))
    })
  let assert Some(document) = document
  assert doc.strings(document, [backlog.stamps_field])
    == list.map(rng.upto(backlog.stamps_kept), fn(n) {
      "w-" <> int.to_string(n + 4)
    })
}

fn pending(id: String, since_ms: Int) -> backlog.Pending(String) {
  Pending(id: id, write: id, since_ms: since_ms)
}

fn held(
  writes: List(#(String, backlog.Pending(String))),
) -> backlog.Backlog(String) {
  list.fold(writes, backlog.new(), fn(held, write) {
    let #(held, dropped) = backlog.add(held, write.0, write.1, 100)
    assert dropped == []
    held
  })
}

/// Everything held, in the order the rounds would write it when the
/// datastore takes every one.
fn drained(held: backlog.Backlog(String)) -> List(String) {
  case backlog.next(held) {
    None -> []
    Some(#(key, first)) -> [first.id, ..drained(backlog.done(held, key))]
  }
}

/// A document's writes come out oldest first, and a document is drained
/// before the next is started.
pub fn a_document_is_written_in_order_test() {
  let held =
    held([
      #("a", pending("a1", 1)),
      #("b", pending("b1", 2)),
      #("a", pending("a2", 3)),
      #("b", pending("b2", 4)),
      #("a", pending("a3", 5)),
    ])
  assert backlog.size(held) == 5
  assert backlog.holds(held, "a")
  assert !backlog.holds(held, "c")
  assert drained(held) == ["a1", "a2", "a3", "b1", "b2"]
}

/// A document the datastore did not take goes to the back, and keeps its
/// writes and their order.
pub fn a_document_not_taken_goes_to_the_back_test() {
  let held =
    held([
      #("a", pending("a1", 1)),
      #("b", pending("b1", 2)),
      #("a", pending("a2", 3)),
    ])
  let held = backlog.later(held, "a")
  assert drained(held) == ["b1", "a1", "a2"]
  assert backlog.later(held, "nothing held") == held
}

/// Over the most held, the oldest write held is given up.
pub fn over_the_most_the_oldest_goes_test() {
  let #(held, dropped) =
    backlog.new()
    |> backlog.add("a", pending("a1", 10), 2)
  assert dropped == []
  let #(held, dropped) = backlog.add(held, "b", pending("b1", 5), 2)
  assert dropped == []
  let #(held, dropped) = backlog.add(held, "a", pending("a2", 20), 2)
  assert list.map(dropped, fn(pending) { pending.id }) == ["b1"]
  assert backlog.size(held) == 2
  assert drained(held) == ["a1", "a2"]
}

/// A write held longer than the longest is given up, and a document's
/// later writes stay held.
pub fn a_write_held_too_long_is_given_up_test() {
  let held =
    held([
      #("a", pending("a1", 100)),
      #("a", pending("a2", 900)),
      #("b", pending("b1", 200)),
      #("c", pending("c1", 950)),
    ])
  let #(held, expired) = backlog.expire(held, 1000, 500)
  assert list.map(expired, fn(pending) { pending.id }) == ["a1", "b1"]
  assert backlog.size(held) == 2
  assert !backlog.holds(held, "b")
  assert drained(held) == ["a2", "c1"]
}

/// The wait doubles to the longest.
pub fn the_wait_grows_to_the_longest_test() {
  let waits =
    rng.upto(6)
    |> list.scan(backlog.first_retry_ms, fn(wait, _) { backlog.backoff(wait) })
  assert waits == [2000, 4000, 8000, 10_000, 10_000, 10_000]
}

/// Step 4.3: Provable stamp window tracks eviction floor across limits 8, 32,
/// and 64, and detects stamps trimmed by an older 8-stamp writer during a
/// mixed-version rollout.
pub fn stamp_window_floor_and_mixed_version_trim_detection_test() {
  list.each([8, 32, 64], fn(limit) {
    let document =
      int.range(from: 1, to: limit + 1, with: None, run: fn(existing, i) {
        Some(backlog.stamp_with_limit(
          doc.object([]),
          existing,
          "ans:p-" <> int.to_string(i),
          Some(1000 + i),
          limit,
        ))
      })
    let assert Some(full) = document
    // Just before eviction: ans:p-1 is still retained and AlreadyApplied.
    assert backlog.check_stamp(document, "ans:p-1", Some(1001))
      == backlog.AlreadyApplied
    assert backlog.stamps_floor(full) == 0

    // Next stamp evicts ans:p-1 and advances floor to 1001.
    let evicted =
      backlog.stamp_with_limit(
        doc.object([]),
        document,
        "ans:p-next",
        Some(2000),
        limit,
      )
    assert backlog.stamps_floor(evicted) == 1001
    assert backlog.check_stamp(Some(evicted), "ans:p-1", Some(1001))
      == backlog.PastWindow(1001)
    assert backlog.check_stamp(Some(evicted), "ans:p-fresh", Some(2001))
      == backlog.WithinWindow
  })

  // Mixed-version rollout: an older writer trims `pvt_callcenter_writes` from
  // 12 entries down to 8 without updating `pvt_callcenter_write_times`.
  let doc12 =
    int.range(from: 1, to: 13, with: None, run: fn(existing, i) {
      Some(backlog.stamp_with_limit(
        doc.object([]),
        existing,
        "ans:m-" <> int.to_string(i),
        Some(5000 + i),
        64,
      ))
    })
  let assert Some(doc12_val) = doc12
  let trimmed_by_old_writer =
    doc.set(
      doc12_val,
      [backlog.stamps_field],
      doc.List(
        int.range(from: 5, to: 13, with: [], run: fn(acc, i) {
          [doc.String("ans:m-" <> int.to_string(i)), ..acc]
        })
        |> list.reverse,
      ),
    )
  // Entries 1..4 (timestamps 5001..5004) disappeared from `stamps_field`, so
  // `check_stamp` detects the trim and advances the effective floor to 5004!
  assert backlog.stamps_floor(trimmed_by_old_writer) == 5004
  assert backlog.check_stamp(Some(trimmed_by_old_writer), "ans:m-2", Some(5002))
    == backlog.PastWindow(5004)
  assert backlog.check_stamp(
      Some(trimmed_by_old_writer),
      "ans:m-new",
      Some(5020),
    )
    == backlog.WithinWindow
}

/// Follow-up Finding 6 regression test:
/// - Out-of-order document ages (100, 300, 200 -> complete 100) report exact
///   oldest 200, expire 200 at cutoff 250, and evict 200 (not 300) at capacity.
/// - Equal timestamps and repeated keys preserve deterministic FIFO tie-break
///   and per-document write order.
/// - Bulk expiry clears all 20,000 entries at the configured limit.
pub fn followup_finding_6_out_of_order_ages_tie_break_and_20k_bulk_expiry_test() {
  // 1. Out-of-order ages: 100, 300, 200 -> complete 100 -> oldest is 200!
  let b =
    held([
      #("d1", pending("p1", 100)),
      #("d2", pending("p2", 300)),
      #("d3", pending("p3", 200)),
    ])
  let b = backlog.done(b, "d1")
  assert backlog.oldest_since_ms(b) == Some(200)

  // Cutoff 250 must expire d3 (200) and leave d2 (300).
  let #(b_exp, expired) = backlog.expire(b, 250, 0)
  assert list.map(expired, fn(p) { p.id }) == ["p3"]
  assert backlog.oldest_since_ms(b_exp) == Some(300)
  assert drained(b_exp) == ["p2"]

  // At capacity 2, inserting d4 (400) must evict d3 (200), leaving d2 & d4.
  let #(b_cap, dropped) = backlog.add(b, "d4", pending("p4", 400), 2)
  assert list.map(dropped, fn(p) { p.id }) == ["p3"]
  assert backlog.oldest_since_ms(b_cap) == Some(300)
  assert drained(b_cap) == ["p2", "p4"]

  // 2. Equal timestamps + repeated key re-insertion preserves FIFO tie-breaking.
  let eq =
    held([
      #("k1", pending("e1", 500)),
      #("k2", pending("e2", 500)),
      #("k1", pending("e1b", 500)),
    ])
  let eq = backlog.done(eq, "k1")
  // k2 (seq 2) was inserted before k1's second entry e1b (seq 3), so at
  // capacity 2 inserting k3 evicts k2 first!
  let #(eq_ev, eq_drop) = backlog.add(eq, "k3", pending("e3", 600), 2)
  assert list.map(eq_drop, fn(p) { p.id }) == ["e2"]
  assert drained(eq_ev) == ["e1b", "e3"]

  // 3. Bulk expiry through the full 20,000-entry limit (`backlog.most`).
  let full =
    int.range(
      from: 1,
      to: backlog.most + 1,
      with: backlog.new(),
      run: fn(acc, i) {
        let key = "bulk-" <> int.to_string(i)
        // Mix timestamps to stress the age index and bulk expiry together.
        let ts = 1000 + { i * 7 } % 500
        let #(next_b, d) = backlog.add(acc, key, pending(key, ts), backlog.most)
        assert d == []
        next_b
      },
    )
  assert backlog.size(full) == backlog.most
  let #(empty, all_expired) = backlog.expire(full, 10_000, 0)
  assert list.length(all_expired) == backlog.most
  assert backlog.size(empty) == 0
  assert backlog.oldest_since_ms(empty) == None
}

/// Eviction follows age, but retry turns follow insertion. A key that
/// returns after eviction must never inherit its original turn.
pub fn evicted_document_rejoins_at_the_back_test() {
  let b =
    held([
      #("a", pending("first", 10)),
      #("b", pending("evicted", 1)),
      #("c", pending("second", 20)),
    ])
  let assert #(b, [lost]) = backlog.add(b, "d", pending("third", 30), 3)
  assert lost.id == "evicted"
  let assert #(b, []) = backlog.add(b, "b", pending("last", 40), 4)
  assert drained(b) == ["first", "second", "third", "last"]
}
