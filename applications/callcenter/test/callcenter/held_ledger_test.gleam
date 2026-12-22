//// Step 5.4 tests for `callcenter/held_ledger`:
//// - delivery identity, same-call re-entry, departing (`clear_member`),
//// - exact oldest-first per-account replay order and newest-first report order,
//// - one index entry per held delivery under churn,
//// - lookup cost and replay order verification at 10, 100, 500, and 1,000 calls.

import callcenter/held_ledger
import callcenter/metrics
import callcenter/types.{type Member}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import kazoo/listener.{type Delivery}
import support/cluster

@external(erlang, "callcenter_ffi", "unsettled_delivery")
fn delivery_one() -> Delivery

@external(erlang, "callcenter_ffi", "redelivered_delivery")
fn delivery_two() -> Delivery

fn make_member(account_id: String, call_id: String, joined: Int) -> Member {
  types.Member(
    ..cluster.member(call_id, "support", 0, joined),
    account_id: account_id,
  )
}

/// Preserves delivery identity, same-call re-entry, departing `clear_member`,
/// oldest-first replay order per account, and newest-first report order.
pub fn delivery_identity_reentry_departing_and_replay_order_test() {
  let d1 = delivery_one()
  let d2 = delivery_two()
  let m1 = make_member("acct-a", "call-1", 100)
  let m2 = make_member("acct-a", "call-2", 101)
  let m3 = make_member("acct-b", "call-1", 102)
  let m1_again =
    types.Member(..make_member("acct-a", "call-1", 105), delivery: d2)

  let ledger =
    held_ledger.new()
    |> held_ledger.put(#("acct-a", "call-1"), d1, "support", 100, Some(m1))
    |> held_ledger.put(#("acct-a", "call-2"), d1, "support", 101, Some(m2))
    |> held_ledger.put(#("acct-b", "call-1"), d1, "support", 102, Some(m3))

  assert held_ledger.size(ledger) == 3
  // Same call_id in different accounts stay strictly isolated!
  let assert Ok(ea) = held_ledger.find(ledger, #("acct-a", "call-1"))
  let assert Ok(eb) = held_ledger.find(ledger, #("acct-b", "call-1"))
  assert ea.joined_at == 100
  assert eb.joined_at == 102
  assert ea.delivery == d1

  // Replay order is oldest-first per account; Report order is newest-first.
  assert list.map(held_ledger.dispatchable(ledger, "acct-a"), fn(m) {
      m.call_id
    })
    == ["call-1", "call-2"]
  assert list.map(held_ledger.dispatchable(ledger, "acct-b"), fn(m) {
      m.call_id
    })
    == ["call-1"]
  assert held_ledger.call_ids(ledger) == ["call-1", "call-2", "call-1"]

  // Same-call re-entry replaces delivery and moves call-1 to newest position
  // without duplicating entries in either replay or report!
  let ledger =
    ledger
    |> held_ledger.forget(#("acct-a", "call-1"))
    |> held_ledger.put(
      #("acct-a", "call-1"),
      d2,
      "support",
      105,
      Some(m1_again),
    )

  let assert Ok(ea2) = held_ledger.find(ledger, #("acct-a", "call-1"))
  assert ea2.delivery == d2
  assert ea2.joined_at == 105
  assert held_ledger.size(ledger) == 3
  assert list.map(held_ledger.dispatchable(ledger, "acct-a"), fn(m) {
      m.call_id
    })
    == ["call-2", "call-1"]
  assert held_ledger.call_ids(ledger) == ["call-1", "call-1", "call-2"]

  // Departing clears `member` while keeping delivery held and findable.
  let ledger = held_ledger.clear_member(ledger, #("acct-a", "call-2"))
  let assert Ok(dep) = held_ledger.find(ledger, #("acct-a", "call-2"))
  assert dep.member == None
  assert dep.delivery == d1
  assert held_ledger.size(ledger) == 3
  assert list.map(held_ledger.dispatchable(ledger, "acct-a"), fn(m) {
      m.call_id
    })
    == ["call-1"]

  // Forgetting all entries reclaims all internal index lists back to 0.
  let ledger =
    ledger
    |> held_ledger.forget(#("acct-a", "call-1"))
    |> held_ledger.forget(#("acct-a", "call-2"))
    |> held_ledger.forget(#("acct-b", "call-1"))
  assert held_ledger.size(ledger) == 0
  assert held_ledger.raw_order_len(ledger) == 0
  assert held_ledger.raw_account_len(ledger, "acct-a") == 0
  assert held_ledger.raw_account_len(ledger, "acct-b") == 0
}

/// Both indexes contain only live calls after sustained churn
/// (2,000 arrivals and settlements keeping a steady window of 20 live calls).
pub fn indexes_only_retain_live_calls_under_churn_test() {
  let d = delivery_one()
  let ledger =
    int.range(from: 0, to: 2000, with: held_ledger.new(), run: fn(l, i) {
      let cid = "c-" <> int.to_string(i)
      let m = make_member("acct-churn", cid, 1000 + i)
      let l =
        held_ledger.put(
          l,
          #("acct-churn", cid),
          d,
          "support",
          1000 + i,
          Some(m),
        )
      case i >= 20 {
        True ->
          held_ledger.forget(l, #("acct-churn", "c-" <> int.to_string(i - 20)))
        False -> l
      }
    })
  assert held_ledger.size(ledger) == 20
  assert held_ledger.raw_order_len(ledger) == 20
  assert held_ledger.raw_account_len(ledger, "acct-churn") == 20
  let replayed =
    held_ledger.dispatchable(ledger, "acct-churn")
    |> list.map(fn(m) { m.call_id })
  assert list.length(replayed) == 20
  assert list.first(replayed) == Ok("c-1980")
  assert list.last(replayed) == Ok("c-1999")
}

/// Compare indexed ledger vs linear scan at 10, 100, 500, and 1,000 held calls:
/// verifies exact replay order parity at every scale and confirms O(1) lookup
/// outperforms linear scan at 1,000 held calls.
pub fn lookup_cost_and_replay_order_at_10_100_500_1000_held_calls_test() {
  let d = delivery_one()
  list.each([10, 100, 500, 1000], fn(n) {
    let #(ledger, linear) =
      int.range(from: 0, to: n, with: #(held_ledger.new(), []), run: fn(acc, i) {
        let #(l, xs) = acc
        let acct = "acct-" <> int.to_string(i % 5)
        let cid = "call-" <> int.to_string(i)
        let key = #(acct, cid)
        let m = make_member(acct, cid, 2000 + i)
        #(held_ledger.put(l, key, d, "support", 2000 + i, Some(m)), [
          #(key, m),
          ..xs
        ])
      })

    // Exact replay order parity for account 0.
    let expected_replay =
      list.reverse(linear)
      |> list.filter_map(fn(item) {
        case item.0.0 == "acct-0" {
          True -> Ok({ item.1 }.call_id)
          False -> Error(Nil)
        }
      })
    let actual_replay =
      held_ledger.dispatchable(ledger, "acct-0")
      |> list.map(fn(m) { m.call_id })
    assert actual_replay == expected_replay
    assert held_ledger.size(ledger) == n

    // Measure 500 lookups of the oldest key (worst-case for linear scan).
    let target = #("acct-0", "call-0")
    let t_idx_0 = metrics.monotonic_us()
    int.range(from: 0, to: 500, with: Nil, run: fn(_, _) {
      let assert Ok(_) = held_ledger.find(ledger, target)
      Nil
    })
    let idx_us = metrics.monotonic_us() - t_idx_0

    let t_lin_0 = metrics.monotonic_us()
    int.range(from: 0, to: 500, with: Nil, run: fn(_, _) {
      let assert Ok(_) = list.find(linear, fn(item) { item.0 == target })
      Nil
    })
    let lin_us = metrics.monotonic_us() - t_lin_0

    // At 1,000 held calls, indexed O(1) lookup must be strictly faster than linear scan.
    case n >= 1000 {
      True -> {
        assert idx_us < lin_us
      }
      False -> Nil
    }
  })
}
