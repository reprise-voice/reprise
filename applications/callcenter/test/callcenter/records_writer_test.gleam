//// The record writer through a datastore that goes away: nothing it was
//// asked to write is lost or written twice, and each document's changes
//// are made in the order they were asked for.

import callcenter/metrics
import callcenter/records.{type Edit, Account, Change, ChangePassage, Month}
import callcenter/records/backlog
import callcenter/types
import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import kazoo/doc.{type Value}
import kazoo/util
import support/cluster
import support/fake_store.{AnswerLost, Raced}
import support/rng

const account_id = "account0000000000000000000000001"

fn answered(agent_id: String) -> Edit {
  records.counting(account_id, agent_id, fn(counters) {
    records.Counters(..counters, calls_answered: counters.calls_answered + 1)
  })
}

fn agent_doc(fake: fake_store.Fake, agent_id: String) -> Value {
  let assert Ok(document) =
    fake_store.get(
      fake,
      Account(account_id),
      records.agent_document_id(agent_id),
    )
  document
}

fn calls_answered(fake: fake_store.Fake, agent_id: String) -> Int {
  records.counters(agent_doc(fake, agent_id)).calls_answered
}

fn started() -> #(fake_store.Fake, records.Writer) {
  let fake = fake_store.new()
  #(fake, records.writer(fake_store.store(fake), "w-"))
}

/// With the datastore there, a write is made at once and nothing is held.
pub fn a_write_is_made_at_once_test() {
  let #(fake, writer) = started()
  let writer = records.write(writer, answered("ann"), 0)
  assert records.held(writer) == 0
  assert records.retry_in(writer) == None
  assert calls_answered(fake, "ann") == 1
  assert doc.strings(agent_doc(fake, "ann"), [backlog.stamps_field]) == ["w-0"]
}

/// While the datastore is away, writes are held -- tried once, and the rest
/// not tried at all -- and written, all of them, once it is back.
pub fn writes_are_held_while_the_datastore_is_away_test() {
  let #(fake, writer) = started()
  fake_store.down(fake, True)
  let writer =
    [answered("ann"), answered("ann"), answered("bob"), answered("ann")]
    |> list.fold(writer, fn(writer, edit) { records.write(writer, edit, 0) })
  assert records.held(writer) == 4
  assert fake_store.tries(fake) == 1
  assert records.retry_in(writer) == Some(backlog.first_retry_ms)

  // A round is over at the first write not taken.
  let writer = records.retry(writer, 1000)
  assert records.held(writer) == 4
  assert fake_store.tries(fake) == 2
  assert records.retry_in(writer) == Some(backlog.first_retry_ms * 2)

  fake_store.down(fake, False)
  let writer = records.retry(writer, 3000)
  assert records.held(writer) == 0
  assert records.retry_in(writer) == None
  assert calls_answered(fake, "ann") == 3
  assert calls_answered(fake, "bob") == 1

  // And the writer writes at once again.
  let writer = records.write(writer, answered("bob"), 4000)
  assert records.held(writer) == 0
  assert calls_answered(fake, "bob") == 2
}

/// A write whose answer was lost had landed: tried again, it is found in
/// the document and not made twice.
pub fn a_write_whose_answer_was_lost_is_not_made_twice_test() {
  let #(fake, writer) = started()
  let doc_id = records.agent_document_id("ann")
  fake_store.next(fake, Account(account_id), doc_id, AnswerLost)
  let writer = records.write(writer, answered("ann"), 0)
  assert records.held(writer) == 1
  assert calls_answered(fake, "ann") == 1

  let writer = records.retry(writer, 1000)
  assert records.held(writer) == 0
  assert calls_answered(fake, "ann") == 1

  let writer = records.write(writer, answered("ann"), 2000)
  assert calls_answered(fake, "ann") == 2
  assert records.held(writer) == 0
}

/// A write that lost a race with another node's is read and made again at
/// once, over the other node's change.
pub fn a_write_that_lost_a_race_is_made_again_test() {
  let #(fake, writer) = started()
  let doc_id = records.agent_document_id("ann")
  let writer = records.write(writer, answered("ann"), 0)
  fake_store.next(fake, Account(account_id), doc_id, Raced)
  let writer = records.write(writer, answered("ann"), 1)
  assert records.held(writer) == 0
  assert calls_answered(fake, "ann") == 2
  assert doc.get_int(agent_doc(fake, "ann"), ["others"]) == Ok(1)
}

/// A write the datastore refuses is given up, not held.
pub fn a_refused_write_is_given_up_test() {
  let #(fake, writer) = started()
  fake_store.refuse(fake, Account(account_id), records.agent_document_id("ann"))
  let writer = records.write(writer, answered("ann"), 0)
  assert records.held(writer) == 0
  assert records.retry_in(writer) == None
  let writer = records.write(writer, answered("bob"), 1)
  assert records.held(writer) == 0
  assert calls_answered(fake, "bob") == 1
}

/// One document the datastore cannot reach keeps no other back for more
/// than a round: it goes to the back of the next.
pub fn one_document_away_keeps_no_other_back_test() {
  let #(fake, writer) = started()
  let ann = records.agent_document_id("ann")
  fake_store.doc_down(fake, Account(account_id), ann, True)
  let writer = records.write(writer, answered("ann"), 0)
  let writer = records.write(writer, answered("bob"), 0)
  assert records.held(writer) == 2

  let writer = records.retry(writer, 1000)
  let writer = records.retry(writer, 3000)
  assert records.held(writer) == 1
  assert calls_answered(fake, "bob") == 1
  assert fake_store.get(fake, Account(account_id), ann) == Error(Nil)
}

/// A write held for longer than the longest is given up.
pub fn a_write_held_too_long_is_given_up_test() {
  let #(fake, writer) = started()
  fake_store.down(fake, True)
  let writer = records.write(writer, answered("ann"), 0)
  let writer = records.retry(writer, backlog.oldest_ms - 1)
  assert records.held(writer) == 1
  fake_store.down(fake, False)
  let writer = records.retry(writer, backlog.oldest_ms + 1)
  assert records.held(writer) == 0
  assert fake_store.get(
      fake,
      Account(account_id),
      records.agent_document_id("ann"),
    )
    == Error(Nil)
}

/// A caller's passage the datastore could not read is not taken for one
/// with no document: the change waits, and is made over what is there.
pub fn a_passage_not_read_is_not_a_new_one_test() {
  let #(fake, writer) = started()
  let member = cluster.member("call-one", "support", 0, cluster.start_of_time)
  let writer = records.write(writer, appended(Passage(member), 1), 0)
  fake_store.down(fake, True)
  let writer = records.write(writer, appended(Passage(member), 2), 1)
  assert records.held(writer) == 1
  fake_store.down(fake, False)
  let writer = records.retry(writer, 1000)
  assert records.held(writer) == 0
  assert logged(fake, Passage(member)) == [1, 2]
}

/// The writer's process tries again by itself.
pub fn the_writer_tries_again_by_itself_test() {
  let fake = fake_store.new()
  let assert Ok(started) =
    records.start_with(None, fake_store.store(fake), "w-", monotonic_ms)
  fake_store.down(fake, True)
  process.send(started.data, records.Write(answered("ann")))
  let _ = process.call(started.data, 1000, records.Flush)
  fake_store.down(fake, False)
  process.sleep(backlog.first_retry_ms + 300)
  assert calls_answered(fake, "ann") == 1
  let _ = process.call(started.data, 1000, records.Stop)
  Nil
}

// --- Any outage --------------------------------------------------------------

/// A document of the property: an agent's or a caller's.
type Target {
  Agent(String)
  Passage(types.Member)
}

fn targets() -> List(Target) {
  [
    Agent("ann"),
    Agent("bob"),
    Passage(cluster.member("call-one", "support", 0, cluster.start_of_time)),
  ]
}

fn where_of(target: Target) -> #(records.Where, String) {
  case target {
    Agent(agent_id) -> #(
      Account(account_id),
      records.agent_document_id(agent_id),
    )
    Passage(member) -> #(
      records.Month(member.account_id, member.joined),
      records.passage_id(member),
    )
  }
}

/// A change that appends `n` to the document's log.
fn appended(target: Target, n: Int) -> Edit {
  let append = fn(existing) {
    let document = option.unwrap(existing, doc.object([]))
    let log = doc.get_list(document, ["log"]) |> result.unwrap([])
    doc.set(document, ["log"], doc.List(list.append(log, [doc.Int(n)])))
  }
  case target {
    Agent(agent_id) ->
      Change(
        Account(account_id),
        records.agent_document_id(agent_id),
        records.agent_type,
        append,
      )
    Passage(member) -> ChangePassage(member, False, append)
  }
}

fn logged(fake: fake_store.Fake, target: Target) -> List(Int) {
  let #(where, doc_id) = where_of(target)
  case fake_store.get(fake, where, doc_id) {
    Ok(document) ->
      doc.get_list(document, ["log"])
      |> result.unwrap([])
      |> list.filter_map(fn(value) {
        case value {
          doc.Int(n) -> Ok(n)
          _ -> Error(Nil)
        }
      })
    Error(Nil) -> []
  }
}

/// Whatever the datastore does -- goes down, loses a document's database,
/// loses the answer to a write that landed, takes another writer's change
/// first -- once it is back every change asked for is in its document once,
/// in the order it was asked for.
pub fn nothing_is_lost_or_doubled_by_an_outage_test() {
  rng.upto(200)
  |> list.each(fn(seed) {
    let fake = fake_store.new()
    let writer = records.writer(fake_store.store(fake), "w-")
    let #(writer, sent, _rng) =
      rng.upto(40)
      |> list.fold(#(writer, dict.new(), rng.seeded(seed)), fn(acc, step) {
        let #(writer, sent, rng) = acc
        let now = step * 700
        let #(kind, rng) = rng.below(rng, 100)
        let #(target, rng) = rng.pick(rng, targets())
        let #(where, doc_id) = where_of(target)
        case kind {
          _ if kind < 50 -> {
            let n = step
            let sent =
              dict.upsert(sent, doc_id, fn(before) {
                list.append(option.unwrap(before, []), [n])
              })
            #(records.write(writer, appended(target, n), now), sent, rng)
          }
          _ if kind < 60 -> {
            fake_store.down(fake, True)
            #(writer, sent, rng)
          }
          _ if kind < 70 -> {
            fake_store.down(fake, False)
            #(writer, sent, rng)
          }
          _ if kind < 75 -> {
            let #(down, rng) = rng.chance(rng, 50)
            fake_store.doc_down(fake, where, doc_id, down)
            #(writer, sent, rng)
          }
          _ if kind < 82 -> {
            fake_store.next(fake, where, doc_id, AnswerLost)
            #(writer, sent, rng)
          }
          _ if kind < 88 -> {
            fake_store.next(fake, where, doc_id, Raced)
            #(writer, sent, rng)
          }
          _ -> #(records.retry(writer, now), sent, rng)
        }
      })

    fake_store.down(fake, False)
    list.each(targets(), fn(target) {
      let #(where, doc_id) = where_of(target)
      fake_store.doc_down(fake, where, doc_id, False)
    })
    let writer = drain(writer, 40 * 700, 10)
    assert records.held(writer) == 0

    list.each(targets(), fn(target) {
      let #(_where, doc_id) = where_of(target)
      let asked = dict.get(sent, doc_id) |> result.unwrap([])
      case logged(fake, target) == asked {
        True -> Nil
        False ->
          panic as {
            "seed "
            <> int.to_string(seed)
            <> ": "
            <> doc_id
            <> " logged "
            <> string_of(logged(fake, target))
            <> ", asked "
            <> string_of(asked)
          }
      }
    })
  })
}

fn drain(writer: records.Writer, now: Int, left: Int) -> records.Writer {
  case records.held(writer), left {
    0, _ -> writer
    _, 0 -> writer
    _, _ -> drain(records.retry(writer, now + 1000), now + 1000, left - 1)
  }
}

fn string_of(ns: List(Int)) -> String {
  "[" <> list.map(ns, int.to_string) |> string_join <> "]"
}

fn string_join(parts: List(String)) -> String {
  case parts {
    [] -> ""
    [one] -> one
    [one, ..rest] -> one <> "," <> string_join(rest)
  }
}

@external(erlang, "callcenter_ffi", "monotonic_ms")
fn monotonic_ms() -> Int

fn agent_counters(fake: fake_store.Fake, agent_id: String) -> records.Counters {
  case
    fake_store.get(
      fake,
      Account(account_id),
      records.agent_document_id(agent_id),
    )
  {
    Ok(doc) -> records.counters(doc)
    Error(Nil) -> records.no_counters()
  }
}

/// Step 4.3: Two writers with different prefixes sharing one store — conflict
/// retry, committed save with lost reply, replay repair, conflicting winner,
/// pickup, adopted call, distinct eligible misses vs replay, login counter
/// reset race, ambiguous legacy offer, and writer-stop loss reporting.
pub fn two_writers_deduplicate_counters_and_guard_transitions_test() {
  metrics.start()
  metrics.set_enabled(True)
  metrics.reset()

  let fake = fake_store.new()
  let store = fake_store.store(fake)
  let w1 = records.writer(store, "node-a-")
  let w2 = records.writer(store, "node-b-")
  let t0 = cluster.start_of_time
  let member =
    types.Member(
      ..cluster.member("call-dedup", "support", 0, t0),
      account_id: account_id,
    )
  let passage_where = Month(account_id, t0)
  let pid = records.passage_id(member)
  let ann_doc_id = records.agent_document_id("ann")

  // 1. Two distinct eligible misses on pref-1 and pref-2 -> 2 increments;
  //    replay of pref-1 from w2 -> still 2 (never 3); ineligible miss -> 0.
  let w1 =
    records.write(w1, records.offered_edit(member, "ann", t0 + 1, "p1"), 100)
  let w1 =
    records.write(w1, records.offered_edit(member, "ann", t0 + 5, "p2"), 200)
  let w1 =
    records.write(w1, records.offered_edit(member, "ann", t0 + 8, "p3"), 250)
  let w1 =
    records.write(
      w1,
      records.offer_outcome_edit(
        member,
        "ann",
        Some("p1"),
        "no_answer",
        None,
        True,
        t0 + 4,
      ),
      300,
    )
  // Replay p1 miss from second writer w2 (different prefix): deterministic ID
  // `miss:<passage>:p1` deduplicates cleanly.
  let w2 =
    records.write(
      w2,
      records.offer_outcome_edit(
        member,
        "ann",
        Some("p1"),
        "no_answer",
        None,
        True,
        t0 + 4,
      ),
      350,
    )
  // Second distinct eligible miss (p2) increments to 2.
  let w1 =
    records.write(
      w1,
      records.offer_outcome_edit(
        member,
        "ann",
        Some("p2"),
        "busy",
        None,
        True,
        t0 + 7,
      ),
      400,
    )
  // Ineligible miss (count_miss = False) on p3 adds 0.
  let w1 =
    records.write(
      w1,
      records.offer_outcome_edit(
        member,
        "ann",
        Some("p3"),
        "no_answer",
        None,
        False,
        t0 + 9,
      ),
      450,
    )
  assert agent_counters(fake, "ann").missed == 2

  // 2. Answer with conflict + lost reply on agent doc -> repaired on replay
  //    from second writer w2; conflicting winner bob gets 0 increments.
  let w1 =
    records.write(w1, records.offered_edit(member, "ann", t0 + 9, "p4"), 475)
  fake_store.next(fake, passage_where, pid, Raced)
  fake_store.next(fake, Account(account_id), ann_doc_id, AnswerLost)
  let w1 =
    records.write(
      w1,
      records.answered_edit(member, "ann", "ann-leg", t0 + 10),
      500,
    )
  // Agent doc save landed despite lost reply; w1 holds retry, and w2 replays
  // the same passage answer -> still exactly 1 calls_answered for ann.
  let w2 =
    records.write(
      w2,
      records.answered_edit(member, "ann", "ann-leg", t0 + 15),
      550,
    )
  let w1 = drain(w1, 1000, 5)
  assert agent_counters(fake, "ann").calls_answered == 1

  // Conflicting winner bob from w2 must be Rejected and credit 0.
  let w2 =
    records.write(
      w2,
      records.answered_edit(member, "bob", "bob-leg", t0 + 12),
      600,
    )
  assert agent_counters(fake, "bob").calls_answered == 0

  // 3. Adopted call ended by w2 and replayed by w1 with different timestamp:
  //    talk time added once from persisted timestamps, last_call_end monotonic.
  let w2 =
    records.write(
      w2,
      records.ended_edit(member, types.Completed, t0 + 40, None),
      700,
    )
  let w1 =
    records.write(
      w1,
      records.ended_edit(member, types.AgentHangup, t0 + 99, None),
      750,
    )
  let c_ann = agent_counters(fake, "ann")
  assert c_ann.calls_answered == 1
  assert c_ann.talk_time_s == 30
  assert c_ann.last_call_end == Some(t0 + 40)

  // 4. Supervisor pickup credits zero queue agents on answer and end.
  let pickup_member =
    types.Member(
      ..cluster.member("call-pickup", "support", 0, t0 + 50),
      account_id: account_id,
    )
  let w1 =
    records.write(
      w1,
      records.picked_up_edit(pickup_member, "bob", "sup-leg", t0 + 52),
      800,
    )
  let w2 =
    records.write(
      w2,
      records.ended_edit(pickup_member, types.Completed, t0 + 70, None),
      850,
    )
  assert agent_counters(fake, "bob").calls_answered == 0
  assert agent_counters(fake, "bob").talk_time_s == 0

  // 5. Login reset race:
  //    (a) Prior-login counter edit arriving AFTER login at t0+100 does NOT
  //        increment new login's counters.
  //    (b) New-login call answered at t0+105 is NOT wiped by a delayed async
  //        reset_counters_edit(t0+100).
  let w1 =
    records.write(
      w1,
      records.reset_counters_edit(account_id, "ann", t0 + 100),
      900,
    )
  assert agent_counters(fake, "ann") == records.no_counters()

  let prior_member =
    types.Member(
      ..cluster.member("call-prior-shift", "support", 0, t0 + 80),
      account_id: account_id,
    )
  let w2 =
    records.write(
      w2,
      records.answered_edit(prior_member, "ann", "old-leg", t0 + 85),
      950,
    )
  assert agent_counters(fake, "ann").calls_answered == 0

  let new_member =
    types.Member(
      ..cluster.member("call-new-shift", "support", 0, t0 + 104),
      account_id: account_id,
    )
  let w1 =
    records.write(
      w1,
      records.answered_edit(new_member, "ann", "new-leg", t0 + 105),
      1000,
    )
  assert agent_counters(fake, "ann").calls_answered == 1
  // Delayed duplicate async reset for the same login at t0+100 must NOT wipe it.
  let w2 =
    records.write(
      w2,
      records.reset_counters_edit(account_id, "ann", t0 + 100),
      1050,
    )
  assert agent_counters(fake, "ann").calls_answered == 1

  // 6. Ambiguous legacy offer (two open legacy entries with no leg_prefix)
  //    flags unresolved and increments no agent counter.
  let unresolved_before = metrics.counter(metrics.records_unresolved)
  let leg_member =
    types.Member(
      ..cluster.member("call-legacy-ambig", "support", 0, t0 + 200),
      account_id: account_id,
    )
  let legacy_doc =
    doc.object([
      #("call_id", doc.String("call-legacy-ambig")),
      #("queue_id", doc.String("support")),
      #("joined", doc.Int(t0 + 200)),
      #(
        "offered_to",
        doc.List([
          doc.object([
            #("agent_id", doc.String("ann")),
            #("at", doc.Int(t0 + 201)),
          ]),
          doc.object([
            #("agent_id", doc.String("ann")),
            #("at", doc.Int(t0 + 205)),
          ]),
        ]),
      ),
    ])
  let _ =
    store.save(
      Month(account_id, t0 + 200),
      records.passage_id(leg_member),
      records.queue_call_type,
      legacy_doc,
    )
  let _w2 =
    records.write(
      w2,
      records.offer_outcome_edit(
        leg_member,
        "ann",
        None,
        "no_answer",
        None,
        True,
        t0 + 206,
      ),
      1100,
    )
  assert metrics.counter(metrics.records_unresolved) > unresolved_before
  assert agent_counters(fake, "ann").missed == 0

  // 7. Lost pending edit on writer Stop is explicitly reported in metrics.
  let lost_before = metrics.counter(metrics.records_lost_on_stop)
  fake_store.down(fake, True)
  let assert Ok(actor_started) =
    records.start_with(None, store, "stop-test-", monotonic_ms)
  process.send(actor_started.data, records.Write(answered("cat")))
  let _ = process.call(actor_started.data, 1000, records.Flush)
  let _ = process.call(actor_started.data, 1000, records.Stop)
  assert metrics.counter(metrics.records_lost_on_stop) == lost_before + 1
  fake_store.down(fake, False)

  let _ = w1
  Nil
}

/// Step 4.3: Delayed replay just before, at, and after stamp eviction for
/// each retention limit (8, 32, and 64):
/// - Just before eviction (limit - 1 intervening writes): deduplicated cleanly
///   with zero unresolved flags.
/// - At eviction (limit intervening writes) and after eviction (limit + 5):
///   provable floor prevents double-counting and flags unresolved.
pub fn stamp_retention_limits_8_32_64_prevent_double_count_at_and_after_eviction_test() {
  metrics.start()
  metrics.set_enabled(True)
  let t0 = cluster.start_of_time

  list.each([8, 32, 64], fn(limit) {
    metrics.reset()
    let fake = fake_store.new()
    let store = fake_store.store(fake)
    let w1 = records.writer_with_agent_stamps(store, "wa-", limit)
    let w2 = records.writer_with_agent_stamps(store, "wb-", limit)

    let first_member =
      types.Member(
        ..cluster.member("evict-0", "support", 0, t0),
        account_id: account_id,
      )
    let first_edit = records.agent_answered_edit(first_member, "ann", t0 + 1)
    let w1 = records.write(w1, first_edit, 10)
    assert agent_counters(fake, "ann").calls_answered == 1

    // Apply `limit - 1` intervening writes -> first stamp is JUST BEFORE eviction.
    let w1 =
      int.range(from: 1, to: limit, with: w1, run: fn(w, i) {
        let m =
          types.Member(
            ..cluster.member("evict-" <> int.to_string(i), "support", 0, t0 + i),
            account_id: account_id,
          )
        records.write(
          w,
          records.agent_answered_edit(m, "ann", t0 + 1 + i),
          10 + i,
        )
      })
    assert agent_counters(fake, "ann").calls_answered == limit
    // Replay from second writer w2 just before eviction -> cleanly deduplicated!
    let w2 = records.write(w2, first_edit, 500)
    assert agent_counters(fake, "ann").calls_answered == limit
    assert metrics.counter(metrics.records_unresolved) == 0

    // One more write pushes `first_edit` OUT of `pvt_callcenter_writes` (AT eviction).
    let at_evict_m =
      types.Member(
        ..cluster.member("evict-at", "support", 0, t0 + limit),
        account_id: account_id,
      )
    let w1 =
      records.write(
        w1,
        records.agent_answered_edit(at_evict_m, "ann", t0 + 1 + limit),
        600,
      )
    assert agent_counters(fake, "ann").calls_answered == limit + 1
    // Replay `first_edit` AT eviction: must NOT double-count, and MUST flag unresolved.
    let w2 = records.write(w2, first_edit, 650)
    assert agent_counters(fake, "ann").calls_answered == limit + 1
    assert metrics.counter(metrics.records_unresolved) == 1

    // Five more writes (AFTER eviction): replay still must NOT double-count,
    // while a genuinely newer event applies normally!
    let w1 =
      int.range(from: 1, to: 6, with: w1, run: fn(w, i) {
        let m =
          types.Member(
            ..cluster.member(
              "evict-after-" <> int.to_string(i),
              "support",
              0,
              t0 + limit + i,
            ),
            account_id: account_id,
          )
        records.write(
          w,
          records.agent_answered_edit(m, "ann", t0 + 1 + limit + i),
          700 + i,
        )
      })
    assert agent_counters(fake, "ann").calls_answered == limit + 6
    let _w2 = records.write(w2, first_edit, 800)
    assert agent_counters(fake, "ann").calls_answered == limit + 6
    assert metrics.counter(metrics.records_unresolved) == 2
    let _ = w1
    Nil
  })
}

/// Review Findings 1, 2, and 5 regression test:
/// - Competing answers (two agents, two legs for one agent, pickup vs answer)
///   commit winner + sole winning offer row atomically and reject losing
///   `offer_outcome("answered")` and losing close attempts (never locking a
///   premature failed-bridge end at T+3 over the winner's real T+30 close).
/// - Ineligible miss replayed with `count_miss=True` adds 0 misses.
/// - Fallback close (`ConnectedClose` on passage lacking `answered`) persists
///   fallback inputs so lost-reply retry regenerates `agent_call_ended_edit`.
/// - Cross-login & same-second login resets never leak prior-login talk time
///   into the new login.
/// - Eviction ambiguity writes a durable `callcenter_repair` doc, fails
///   `Barrier` with `unresolved_writes`, and `reconcile_passage_counters`
///   reconciles and marks it resolved.
pub fn review_findings_1_2_5_atomic_answer_verified_close_login_and_repair_test() {
  metrics.start()
  metrics.set_enabled(True)
  metrics.reset()

  let fake = fake_store.new()
  let store = fake_store.store(fake)
  let t0 = cluster.start_of_time
  let m1 =
    types.Member(
      ..cluster.member("f1-call", "support", 0, t0),
      account_id: account_id,
    )

  let w1 = records.writer(store, "node-a-")
  let w2 = records.writer(store, "node-b-")

  // Setup login-1 for ann and bob.
  let login_ann_1 = records.new_login_id(t0)
  let login_bob_1 = records.new_login_id(t0)
  let w1 =
    records.write(
      w1,
      records.reset_counters_edit_for(account_id, "ann", t0, Some(login_ann_1)),
      10,
    )
  let w1 =
    records.write(
      w1,
      records.reset_counters_edit_for(account_id, "bob", t0, Some(login_bob_1)),
      15,
    )

  // Offer to both ann and bob.
  let w1 = records.write(w1, records.joining(m1, False), 20)
  let w1 =
    records.write(w1, records.offered_edit(m1, "ann", t0 + 1, "p-ann"), 25)
  let w1 =
    records.write(w1, records.offered_edit(m1, "bob", t0 + 1, "p-bob"), 30)

  // 1a. Competing answers: ann wins on leg-ann-1 at t0+2; bob (different agent),
  //     ann on leg-ann-2 (different leg), and supervisor pickup all lose.
  let w1 =
    records.write(
      w1,
      records.answered_edit_for(
        m1,
        "ann",
        "leg-ann-1",
        Some("p-ann"),
        t0 + 2,
        Some(login_ann_1),
      ),
      40,
    )
  let w2 =
    records.write(
      w2,
      records.answered_edit_for(
        m1,
        "bob",
        "leg-bob-1",
        Some("p-bob"),
        t0 + 2,
        Some(login_bob_1),
      ),
      45,
    )
  // Standalone offer_outcome("answered") for loser bob MUST be rejected.
  let w2 =
    records.write(
      w2,
      records.offer_outcome_edit_for(
        m1,
        "bob",
        Some("p-bob"),
        "answered",
        None,
        False,
        t0 + 2,
        Some(login_bob_1),
      ),
      46,
    )
  // Same agent ann on a second leg-ann-2 MUST be rejected.
  let w2 =
    records.write(
      w2,
      records.answered_edit_for(
        m1,
        "ann",
        "leg-ann-2",
        Some("p-ann"),
        t0 + 2,
        Some(login_ann_1),
      ),
      47,
    )
  // Competing supervisor pickup MUST be rejected.
  let w2 =
    records.write(
      w2,
      records.picked_up_edit_for(m1, "sup", "leg-sup-1", Some("p-sup"), t0 + 2),
      48,
    )

  // 1b. Losing agent's failed bridge at t0+3 MUST NOT close winner ann's passage!
  let w2 =
    records.write(
      w2,
      records.ended_edit_target(
        m1,
        types.FailedBridge,
        t0 + 3,
        records.ConnectedClose(
          agent_id: "bob",
          agent_call_id: "leg-bob-1",
          leg_prefix: Some("p-bob"),
          answered_at: t0 + 2,
          login_id: Some(login_bob_1),
        ),
      ),
      50,
    )
  // Unconnected close MUST also be rejected on answered passage.
  let w2 =
    records.write(
      w2,
      records.ended_edit_target(
        m1,
        types.FailedBridge,
        t0 + 4,
        records.UnconnectedClose,
      ),
      55,
    )

  // Real winner close at t0+30 MUST commit and credit 28s talk time (not 1s)!
  let w1 =
    records.write(
      w1,
      records.ended_edit_target(
        m1,
        types.Completed,
        t0 + 30,
        records.ConnectedClose(
          agent_id: "ann",
          agent_call_id: "leg-ann-1",
          leg_prefix: Some("p-ann"),
          answered_at: t0 + 2,
          login_id: Some(login_ann_1),
        ),
      ),
      60,
    )
  let assert Ok(p1_doc) =
    store.read(Month(account_id, t0), records.passage_id(m1))
  assert doc.get_string(p1_doc, ["agent_id"]) == Ok("ann")
  assert doc.get_string(p1_doc, ["agent_call_id"]) == Ok("leg-ann-1")
  assert doc.get_int(p1_doc, ["ended"]) == Ok(t0 + 30)
  assert doc.get_string(p1_doc, ["result"]) == Ok("completed")
  let answered_rows =
    doc.get_list(p1_doc, ["offered_to"])
    |> result.unwrap([])
    |> list.filter(fn(row) {
      doc.get_string(row, ["outcome"]) == Ok("answered")
    })
  assert list.length(answered_rows) == 1
  assert agent_counters(fake, "ann").calls_answered == 1
  assert agent_counters(fake, "ann").talk_time_s == 28
  assert agent_counters(fake, "bob").calls_answered == 0
  assert agent_counters(fake, "bob").talk_time_s == 0

  // 2a. Ineligible miss replayed with count_miss=True adds ZERO misses.
  let m2 =
    types.Member(
      ..cluster.member("f2-miss", "support", 0, t0 + 40),
      account_id: account_id,
    )
  let w1 = records.write(w1, records.joining(m2, False), 100)
  let w1 =
    records.write(w1, records.offered_edit(m2, "bob", t0 + 41, "p-m2"), 105)
  let w1 =
    records.write(
      w1,
      records.offer_outcome_edit_for(
        m2,
        "bob",
        Some("p-m2"),
        "no_answer",
        None,
        False,
        t0 + 45,
        Some(login_bob_1),
      ),
      110,
    )
  let w2 =
    records.write(
      w2,
      records.offer_outcome_edit_for(
        m2,
        "bob",
        Some("p-m2"),
        "no_answer",
        None,
        True,
        t0 + 50,
        Some(login_bob_1),
      ),
      115,
    )
  assert agent_counters(fake, "bob").missed == 0

  // 2b. Fallback end on passage lacking `answered`: save commits, reply lost,
  //     retry MUST regenerate `agent_call_ended_edit` and credit bob!
  let m3 =
    types.Member(
      ..cluster.member("f2-fallback", "support", 0, t0 + 60),
      account_id: account_id,
    )
  let w1 = records.write(w1, records.joining(m3, False), 120)
  let fallback_end =
    records.ended_edit_target(
      m3,
      types.Completed,
      t0 + 75,
      records.ConnectedClose(
        agent_id: "bob",
        agent_call_id: "leg-fb-1",
        leg_prefix: Some("p-fb"),
        answered_at: t0 + 65,
        login_id: Some(login_bob_1),
      ),
    )
  // First save commits passage doc only, then simulate lost reply by calling
  // `fake_store.lose_next` before writing via w1, then retrying!
  fake_store.next(
    fake,
    Month(account_id, t0 + 60),
    records.passage_id(m3),
    fake_store.AnswerLost,
  )
  let w1 = records.write(w1, fallback_end, 130)
  assert records.held(w1) == 1
  assert agent_counters(fake, "bob").talk_time_s == 0
  let w1 = drain(w1, 200, 5)
  assert records.held(w1) == 0
  assert agent_counters(fake, "bob").talk_time_s == 10

  // 2c. Cross-login & same-second login reset:
  //     Answer at t0+102 under login_a, reset at t0+105 (login_b), end at t0+110 ->
  //     login_b MUST have 0 answers and 0 talk time!
  let login_a = records.new_login_id(t0 + 100)
  let w1 =
    records.write(
      w1,
      records.reset_counters_edit_for(
        account_id,
        "cal",
        t0 + 100,
        Some(login_a),
      ),
      250,
    )
  let m4 =
    types.Member(
      ..cluster.member("f2-cross-login", "support", 0, t0 + 101),
      account_id: account_id,
    )
  let w1 = records.write(w1, records.joining(m4, False), 255)
  let w1 =
    records.write(w1, records.offered_edit(m4, "cal", t0 + 101, "p-cal-1"), 256)
  let w1 =
    records.write(
      w1,
      records.answered_edit_for(
        m4,
        "cal",
        "leg-cal-1",
        Some("p-cal-1"),
        t0 + 102,
        Some(login_a),
      ),
      260,
    )
  assert agent_counters(fake, "cal").calls_answered == 1
  let login_b = records.new_login_id(t0 + 105)
  let w1 =
    records.write(
      w1,
      records.reset_counters_edit_for(
        account_id,
        "cal",
        t0 + 105,
        Some(login_b),
      ),
      265,
    )
  assert agent_counters(fake, "cal") == records.no_counters()
  let w1 =
    records.write(
      w1,
      records.ended_edit_target(
        m4,
        types.Completed,
        t0 + 110,
        records.ConnectedClose(
          agent_id: "cal",
          agent_call_id: "leg-cal-1",
          leg_prefix: Some("p-cal-1"),
          answered_at: t0 + 102,
          login_id: Some(login_a),
        ),
      ),
      270,
    )
  assert agent_counters(fake, "cal").calls_answered == 0
  assert agent_counters(fake, "cal").talk_time_s == 0

  // Same-second login reset at t0+105 (login_b -> login_c in the exact same second!):
  let m5 =
    types.Member(
      ..cluster.member("f2-same-sec-old", "support", 0, t0 + 105),
      account_id: account_id,
    )
  let w1 = records.write(w1, records.joining(m5, False), 275)
  let w1 =
    records.write(w1, records.offered_edit(m5, "cal", t0 + 105, "p-s1"), 276)
  let w1 =
    records.write(
      w1,
      records.answered_edit_for(
        m5,
        "cal",
        "leg-cal-s1",
        Some("p-s1"),
        t0 + 105,
        Some(login_b),
      ),
      280,
    )
  assert agent_counters(fake, "cal").calls_answered == 1
  let login_c = records.new_login_id(t0 + 105)
  let w1 =
    records.write(
      w1,
      records.reset_counters_edit_for(
        account_id,
        "cal",
        t0 + 105,
        Some(login_c),
      ),
      285,
    )
  assert agent_counters(fake, "cal") == records.no_counters()
  // End of login_b's same-second call MUST NOT leak into login_c!
  let w1 =
    records.write(
      w1,
      records.ended_edit_target(
        m5,
        types.Completed,
        t0 + 105,
        records.ConnectedClose(
          agent_id: "cal",
          agent_call_id: "leg-cal-s1",
          leg_prefix: Some("p-s1"),
          answered_at: t0 + 105,
          login_id: Some(login_b),
        ),
      ),
      290,
    )
  assert agent_counters(fake, "cal").calls_answered == 0
  assert agent_counters(fake, "cal").talk_time_s == 0
  // New call in login_c at the same second t0+105 DOES credit login_c!
  let m6 =
    types.Member(
      ..cluster.member("f2-same-sec-new", "support", 0, t0 + 105),
      account_id: account_id,
    )
  let w1 = records.write(w1, records.joining(m6, False), 295)
  let w1 =
    records.write(w1, records.offered_edit(m6, "cal", t0 + 105, "p-s2"), 296)
  let w1 =
    records.write(
      w1,
      records.answered_edit_for(
        m6,
        "cal",
        "leg-cal-s2",
        Some("p-s2"),
        t0 + 105,
        Some(login_c),
      ),
      300,
    )
  assert agent_counters(fake, "cal").calls_answered == 1

  // 5. Durable repair marker on PastWindow eviction + reconciliation against
  //    passage document marks repair resolved and restores missing credit.
  let m_rep =
    types.Member(
      ..cluster.member("f5-repair", "support", 0, t0 + 200),
      account_id: account_id,
    )
  // Save passage doc directly (simulating crash between passage save & agent counter write)
  let _ =
    store.save(
      Month(account_id, t0 + 200),
      records.passage_id(m_rep),
      records.queue_call_type,
      doc.object([
        #("call_id", doc.String("f5-repair")),
        #("queue_id", doc.String("support")),
        #("joined", doc.Int(t0 + 200)),
        #("agent_id", doc.String("dan")),
        #("agent_call_id", doc.String("leg-dan")),
        #("answered", doc.Int(t0 + 201)),
        #("ended", doc.Int(t0 + 211)),
        #("result", doc.String("completed")),
      ]),
    )
  // Evict stamps on dan's agent doc with limit 8 so t0+201 is past floor!
  let w_small = records.writer_with_agent_stamps(store, "small-", 8)
  let w_small =
    int.range(from: 0, to: 9, with: w_small, run: fn(w, i) {
      let mx =
        types.Member(
          ..cluster.member(
            "dan-fill-" <> int.to_string(i),
            "support",
            0,
            t0 + 205 + i,
          ),
          account_id: account_id,
        )
      records.write(
        w,
        records.agent_answered_edit(mx, "dan", t0 + 205 + i),
        400 + i,
      )
    })
  // Attempt late counter write for m_rep -> PastWindow -> durable repair doc + unresolved > 0!
  let op_id = records.answer_op_id(m_rep)
  let w_small =
    records.write(
      w_small,
      records.agent_answered_edit(m_rep, "dan", t0 + 201),
      500,
    )
  assert records.unresolved(w_small) == 1
  let repair_id =
    records.repair_document_id(records.agent_document_id("dan"), op_id)
  let assert Ok(rep_doc) = store.read(Account(account_id), repair_id)
  assert doc.get_bool(rep_doc, ["resolved"]) == Ok(False)
  // Single-passage repair MUST refuse to blindly increment a PastWindow marker!
  assert records.reconcile_passage_counters(store, m_rep, "dan", Some(op_id))
    == Error("ambiguous_past_window")
  let assert Ok(rep_still_open) = store.read(Account(account_id), repair_id)
  assert doc.get_bool(rep_still_open, ["resolved"]) == Ok(False)
  assert agent_counters(fake, "dan").calls_answered == 9
  // Authoritative per-login rebuild over ALL passages for dan's login restores
  // the exact total (10 answered, 10s talk) idempotently and resolves marker!
  let assert Ok(m_rep_doc) =
    store.read(Month(account_id, t0 + 200), records.passage_id(m_rep))
  let fill_passages =
    int.range(from: 0, to: 9, with: [], run: fn(acc, i) {
      [
        doc.object([
          #("call_id", doc.String("dan-fill-" <> int.to_string(i))),
          #("queue_id", doc.String("support")),
          #("joined", doc.Int(t0 + 205 + i)),
          #("agent_id", doc.String("dan")),
          #("answered", doc.Int(t0 + 205 + i)),
        ]),
        ..acc
      ]
    })
  let assert Ok(dan_doc) =
    store.read(Account(account_id), records.agent_document_id("dan"))
  let dan_rev = doc.get_string(dan_doc, ["_rev"]) |> option.from_result
  let dan_login = records.agent_login_id(dan_doc)
  let assert Ok(rebuilt) =
    records.reconcile_login_counters(
      store,
      account_id,
      "dan",
      dan_login,
      dan_rev,
      [m_rep_doc, ..fill_passages],
      [op_id],
    )
  assert rebuilt.calls_answered == 10
  assert rebuilt.talk_time_s == 10
  let assert Ok(rep_after) = store.read(Account(account_id), repair_id)
  assert doc.get_bool(rep_after, ["resolved"]) == Ok(True)
  assert agent_counters(fake, "dan").calls_answered == 10
  assert agent_counters(fake, "dan").talk_time_s == 10
  let _ = #(w1, w2)
  Nil
}

/// Step 5.1: Same-document batching for a 5-agent `ring_all` call drops
/// logical saves from 14/15 to 6 (join, offered_batch, answered_with_losers,
/// agent_answered, ended_connected, agent_call_ended) while producing the exact
/// same final passage history and agent counters as unbatched writes.
pub fn step5_ring_all_five_agents_batching_saves_six_edits_and_matches_unbatched_test() {
  let agents = ["a1", "a2", "a3", "a4", "a5"]
  let losers = ["a1", "a2", "a4", "a5"]
  let t0 = cluster.start_of_time
  let member =
    types.Member(
      ..cluster.member("step5-ring-all", "support", 0, t0),
      account_id: account_id,
    )
  let login = Some(records.new_login_id(t0 - 10))
  let prefix = "offer-ringall-1"

  // --- Batched path ---
  let #(fake_b, wb) = started()
  let wb = records.write(wb, records.joining(member, False), 1)
  let wb =
    records.write(
      wb,
      records.offered_batch_edit(member, agents, t0 + 1, prefix),
      2,
    )
  // Crash-between-batches check: before the answer lands, all 5 offers are
  // persisted open so takeover can identify every ringing leg!
  let assert Ok(mid_doc) =
    fake_store.get(fake_b, Month(account_id, t0), records.passage_id(member))
  let mid_offers = doc.get_list(mid_doc, ["offered_to"]) |> result.unwrap([])
  assert list.length(mid_offers) == 5
  assert list.all(mid_offers, fn(row) {
    doc.get_string(row, ["outcome"]) == Error(Nil)
  })
  // 2 logical edits (joined + offered_batch) = 3 DB ops (1 read + 2 saves).
  assert fake_store.tries(fake_b) == 3

  let wb =
    records.write(
      wb,
      records.answered_with_losers_edit(
        member,
        "a3",
        "leg-a3",
        Some(prefix),
        t0 + 4,
        login,
        losers,
      ),
      3,
    )
  let wb =
    records.write(
      wb,
      records.ended_edit_target(
        member,
        types.Completed,
        t0 + 14,
        records.ConnectedClose(
          agent_id: "a3",
          agent_call_id: "leg-a3",
          leg_prefix: Some(prefix),
          answered_at: t0 + 4,
          login_id: login,
        ),
      ),
      4,
    )
  assert records.held(wb) == 0
  // 6 logical edits (join, offered_batch, answered_with_losers, agent_answered,
  // ended_connected, agent_call_ended) = 11 DB ops (5 reads + 6 saves).
  assert fake_store.tries(fake_b) == 11

  // --- Unbatched path (for exact equivalence comparison) ---
  let #(fake_u, wu) = started()
  let wu = records.write(wu, records.joining(member, False), 1)
  let wu =
    list.fold(agents, wu, fn(w, a) {
      records.write(w, records.offered_edit(member, a, t0 + 1, prefix), 2)
    })
  let wu =
    records.write(
      wu,
      records.answered_edit_for(
        member,
        "a3",
        "leg-a3",
        Some(prefix),
        t0 + 4,
        login,
      ),
      3,
    )
  let wu =
    list.fold(losers, wu, fn(w, other) {
      records.write(
        w,
        records.offer_outcome_edit_for(
          member,
          other,
          Some(prefix),
          "cancelled",
          None,
          False,
          t0 + 4,
          None,
        ),
        3,
      )
    })
  let wu =
    records.write(
      wu,
      records.ended_edit_target(
        member,
        types.Completed,
        t0 + 14,
        records.ConnectedClose(
          agent_id: "a3",
          agent_call_id: "leg-a3",
          leg_prefix: Some(prefix),
          answered_at: t0 + 4,
          login_id: login,
        ),
      ),
      4,
    )
  // Unbatched: 14 logical edits = 27 DB ops (13 reads + 14 saves).
  assert fake_store.tries(fake_u) == 27

  let assert Ok(doc_b) =
    fake_store.get(fake_b, Month(account_id, t0), records.passage_id(member))
  let assert Ok(doc_u) =
    fake_store.get(fake_u, Month(account_id, t0), records.passage_id(member))
  assert doc.get_string(doc_b, ["agent_id"]) == Ok("a3")
  assert doc.get_string(doc_b, ["agent_call_id"]) == Ok("leg-a3")
  assert doc.get_int(doc_b, ["answered"]) == Ok(t0 + 4)
  assert doc.get_int(doc_b, ["ended"]) == Ok(t0 + 14)
  let offers_b = doc.get_list(doc_b, ["offered_to"]) |> result.unwrap([])
  let offers_u = doc.get_list(doc_u, ["offered_to"]) |> result.unwrap([])
  assert list.map(offers_b, fn(row) {
      #(
        doc.get_string(row, ["agent_id"]),
        doc.get_string(row, ["outcome"]),
        doc.get_string(row, ["leg_prefix"]),
      )
    })
    == list.map(offers_u, fn(row) {
      #(
        doc.get_string(row, ["agent_id"]),
        doc.get_string(row, ["outcome"]),
        doc.get_string(row, ["leg_prefix"]),
      )
    })
  assert agent_counters(fake_b, "a3") == agent_counters(fake_u, "a3")
  assert agent_counters(fake_b, "a3").calls_answered == 1
  assert agent_counters(fake_b, "a3").talk_time_s == 10
  let _ = #(wb, wu)
  Nil
}

/// Step 5.1 failure modes: partial misses before answer, conflict retry,
/// lost-reply replay, cancellation, pickup, and multi-agent batched misses
/// preserve already-settled outcomes and exact agent counters.
pub fn step5_batched_edits_preserve_partial_misses_conflicts_replays_and_cancellations_test() {
  let t0 = cluster.start_of_time
  let fake = fake_store.new()
  let store = fake_store.store(fake)
  let w1 = records.writer(store, "b1-")
  let w2 = records.writer(store, "b2-")
  let login1 = Some(records.new_login_id(t0))

  // Case 1: Partial miss on a2 before a1 answers + conflict + lost-reply replay!
  let m1 =
    types.Member(
      ..cluster.member("batch-partial-miss", "support", 0, t0),
      account_id: account_id,
    )
  let pid1 = records.passage_id(m1)
  let w1 = records.write(w1, records.joining(m1, False), 1)
  fake_store.next(fake, Month(account_id, t0), pid1, Raced)
  let w1 =
    records.write(
      w1,
      records.offered_batch_edit(m1, ["a1", "a2", "a3"], t0 + 1, "p1"),
      2,
    )
  // Duplicate replay of offered_batch must NOT duplicate rows!
  let w2 =
    records.write(
      w2,
      records.offered_batch_edit(m1, ["a1", "a2", "a3"], t0 + 1, "p1"),
      3,
    )
  // a2 rejects early (counts as miss).
  let w1 =
    records.write(
      w1,
      records.offer_outcomes_batch_edit(m1, [
        records.OfferOutcome(
          agent_id: "a2",
          leg_prefix: Some("p1"),
          outcome: "reject",
          reason: None,
          count_miss: True,
          at: t0 + 2,
          login_id: login1,
        ),
      ]),
      4,
    )
  // a1 answers with lost reply on first attempt, then retries!
  fake_store.next(fake, Month(account_id, t0), pid1, AnswerLost)
  let w1 =
    records.write(
      w1,
      records.answered_with_losers_edit(
        m1,
        "a1",
        "leg-a1",
        Some("p1"),
        t0 + 5,
        login1,
        ["a2", "a3"],
      ),
      5,
    )
  let w1 = records.retry(w1, 1005)
  // Replay from second writer with same winner must not double-count or overwrite a2's reject!
  let w2 =
    records.write(
      w2,
      records.answered_with_losers_edit(
        m1,
        "a1",
        "leg-a1",
        Some("p1"),
        t0 + 5,
        login1,
        ["a2", "a3"],
      ),
      1010,
    )
  let assert Ok(d1) = fake_store.get(fake, Month(account_id, t0), pid1)
  let rows1 = doc.get_list(d1, ["offered_to"]) |> result.unwrap([])
  assert list.length(rows1) == 3
  assert list.map(rows1, fn(r) {
      #(doc.get_string(r, ["agent_id"]), doc.get_string(r, ["outcome"]))
    })
    == [
      #(Ok("a1"), Ok("answered")),
      #(Ok("a2"), Ok("reject")),
      #(Ok("a3"), Ok("cancelled")),
    ]
  assert agent_counters(fake, "a1").calls_answered == 1
  assert agent_counters(fake, "a2").missed == 1
  assert agent_counters(fake, "a3").missed == 0

  // Case 2: Multi-agent batched miss (some eligible, some not) + replay!
  let m2 =
    types.Member(
      ..cluster.member("batch-misses", "support", 0, t0 + 20),
      account_id: account_id,
    )
  let w1 = records.write(w1, records.joining(m2, False), 1100)
  let w1 =
    records.write(
      w1,
      records.offered_batch_edit(m2, ["b1", "b2", "b3"], t0 + 21, "p2"),
      1101,
    )
  let miss_batch = [
    records.OfferOutcome(
      agent_id: "b1",
      leg_prefix: Some("p2"),
      outcome: "no_answer",
      reason: None,
      count_miss: True,
      at: t0 + 30,
      login_id: login1,
    ),
    records.OfferOutcome(
      agent_id: "b2",
      leg_prefix: Some("p2"),
      outcome: "no_answer",
      reason: None,
      count_miss: False,
      at: t0 + 30,
      login_id: login1,
    ),
    records.OfferOutcome(
      agent_id: "b3",
      leg_prefix: Some("p2"),
      outcome: "no_answer",
      reason: None,
      count_miss: True,
      at: t0 + 30,
      login_id: login1,
    ),
  ]
  let tries_before = fake_store.tries(fake)
  let w1 =
    records.write(w1, records.offer_outcomes_batch_edit(m2, miss_batch), 1102)
  // 1 passage save + 2 agent miss counter saves (b1 and b3, NOT b2!) = 3 logical
  // edits = 6 DB ops (3 reads + 3 saves)!
  assert fake_store.tries(fake) - tries_before == 6
  assert agent_counters(fake, "b1").missed == 1
  assert agent_counters(fake, "b2").missed == 0
  assert agent_counters(fake, "b3").missed == 1
  // Replay with flipped count_miss on b2 must still respect persisted count_miss=False!
  let w2 =
    records.write(
      w2,
      records.offer_outcomes_batch_edit(m2, [
        records.OfferOutcome(
          agent_id: "b2",
          leg_prefix: Some("p2"),
          outcome: "no_answer",
          reason: None,
          count_miss: True,
          at: t0 + 99,
          login_id: login1,
        ),
      ]),
      1105,
    )
  assert agent_counters(fake, "b2").missed == 0

  // Case 3: Cancellation and pickup against batched offers.
  let m3 =
    types.Member(
      ..cluster.member("batch-pickup", "support", 0, t0 + 40),
      account_id: account_id,
    )
  let w1 = records.write(w1, records.joining(m3, False), 1200)
  let w1 =
    records.write(
      w1,
      records.offered_batch_edit(m3, ["c1", "c2"], t0 + 41, "p3"),
      1201,
    )
  // Batched cancel on c1 & c2 when supervisor takes over:
  let w1 =
    records.write(
      w1,
      records.offer_outcomes_batch_edit(m3, [
        records.OfferOutcome(
          "c1",
          Some("p3"),
          "cancelled",
          None,
          False,
          t0 + 42,
          None,
        ),
        records.OfferOutcome(
          "c2",
          Some("p3"),
          "cancelled",
          None,
          False,
          t0 + 42,
          None,
        ),
      ]),
      1202,
    )
  let w1 =
    records.write(
      w1,
      records.pickup_offered_edit(m3, "sup-1", t0 + 43, "pick-1"),
      1203,
    )
  let w1 =
    records.write(
      w1,
      records.picked_up_edit_for(
        m3,
        "sup-1",
        "leg-sup",
        Some("pick-1"),
        t0 + 44,
      ),
      1204,
    )
  let assert Ok(d3) =
    fake_store.get(fake, Month(account_id, t0 + 40), records.passage_id(m3))
  assert doc.get_bool(d3, ["picked_up"]) == Ok(True)
  assert doc.get_string(d3, ["agent_id"]) == Ok("sup-1")
  assert agent_counters(fake, "c1").calls_answered == 0
  let _ = #(w1, w2)
  Nil
}

/// Review Findings C, D, E regression tests:
/// - C: settled miss + answer for the same attempt is rejected (no contradictory
///   history or dual credit); offer append after answer is rejected; retry to
///   same agent with a new prefix succeeds; adopted call without offer succeeds.
/// - D: delayed older same-second login reset cannot erase a newer login's
///   answers; duplicate repair of an already-credited evicted answer does NOT
///   double-credit (single-passage repair rejects PastWindow; authoritative
///   per-login rebuild stays at 1).
/// - E: killing a named writer while holding an edit preserves the edit in the
///   node-local ETS WAL so the replacement writer flushes it exactly once and
///   rotates `records_writer_incarnation`.
pub fn review_findings_c_d_e_attempt_consistency_login_safety_and_wal_recovery_test() {
  let t0 = cluster.start_of_time
  let fake = fake_store.new()
  let store = fake_store.store(fake)
  let w = records.writer(store, "cde-")
  let login1 = records.new_login_id(t0)

  // --- Finding C: settled miss -> answer on same prefix MUST be rejected ---
  let mc =
    types.Member(
      ..cluster.member("fc-miss-then-answer", "support", 0, t0),
      account_id: account_id,
    )
  let w = records.write(w, records.joining(mc, False), 1)
  let w = records.write(w, records.offered_edit(mc, "ann", t0 + 1, "p-1"), 2)
  let w =
    records.write(
      w,
      records.offer_outcome_edit_for(
        mc,
        "ann",
        Some("p-1"),
        "no_answer",
        None,
        True,
        t0 + 5,
        Some(login1),
      ),
      3,
    )
  // Late answer for the SAME already-missed prefix p-1 must be REJECTED!
  let w =
    records.write(
      w,
      records.answered_with_losers_edit(
        mc,
        "ann",
        "leg-ann-1",
        Some("p-1"),
        t0 + 6,
        Some(login1),
        [],
      ),
      4,
    )
  let assert Ok(dc) =
    fake_store.get(fake, Month(account_id, t0), records.passage_id(mc))
  assert doc.get_int(dc, ["answered"]) == Error(Nil)
  assert agent_counters(fake, "ann").missed == 1
  assert agent_counters(fake, "ann").calls_answered == 0

  // Missing prefix (no matching offer row) is also rejected!
  let w =
    records.write(
      w,
      records.answered_edit_for(
        mc,
        "ann",
        "leg-ann-ghost",
        Some("p-missing"),
        t0 + 7,
        Some(login1),
      ),
      5,
    )
  let assert Ok(dc_missing) =
    fake_store.get(fake, Month(account_id, t0), records.passage_id(mc))
  assert doc.get_int(dc_missing, ["answered"]) == Error(Nil)

  // Retry to the SAME agent with a NEW prefix p-2 succeeds, and any offer
  // appended AFTER answer is rejected!
  let w = records.write(w, records.offered_edit(mc, "ann", t0 + 8, "p-2"), 6)
  let w =
    records.write(
      w,
      records.answered_edit_for(
        mc,
        "ann",
        "leg-ann-2",
        Some("p-2"),
        t0 + 9,
        Some(login1),
      ),
      7,
    )
  let w = records.write(w, records.offered_edit(mc, "bob", t0 + 10, "p-3"), 8)
  let assert Ok(dc_after) =
    fake_store.get(fake, Month(account_id, t0), records.passage_id(mc))
  assert doc.get_string(dc_after, ["agent_id"]) == Ok("ann")
  assert list.length(
      doc.get_list(dc_after, ["offered_to"]) |> result.unwrap([]),
    )
    == 2
  assert agent_counters(fake, "ann").calls_answered == 1

  // Genuinely adopted call without an offer row uses `adopted_answered_edit`.
  let ma =
    types.Member(
      ..cluster.member("fc-adopted", "support", 0, t0 + 15),
      account_id: account_id,
    )
  let w = records.write(w, records.joining(ma, False), 9)
  let w =
    records.write(
      w,
      records.adopted_answered_edit(
        ma,
        "eva",
        "leg-eva",
        t0 + 16,
        False,
        Some(login1),
      ),
      10,
    )
  let assert Ok(da) =
    fake_store.get(fake, Month(account_id, t0 + 15), records.passage_id(ma))
  assert doc.get_string(da, ["agent_id"]) == Ok("eva")
  assert agent_counters(fake, "eva").calls_answered == 1

  // --- Finding D1: delayed older same-second login reset MUST NOT wipe newer login ---
  let old_login = records.new_login_id(t0 + 50)
  let new_login = records.new_login_id(t0 + 50)
  let w =
    records.write(
      w,
      records.reset_counters_edit_for(
        account_id,
        "fay",
        t0 + 50,
        Some(new_login),
      ),
      20,
    )
  let mf =
    types.Member(
      ..cluster.member("fd-new-login-call", "support", 0, t0 + 50),
      account_id: account_id,
    )
  let w = records.write(w, records.joining(mf, False), 21)
  let w = records.write(w, records.offered_edit(mf, "fay", t0 + 50, "pf-1"), 22)
  let w =
    records.write(
      w,
      records.answered_edit_for(
        mf,
        "fay",
        "leg-fay",
        Some("pf-1"),
        t0 + 50,
        Some(new_login),
      ),
      23,
    )
  assert agent_counters(fake, "fay").calls_answered == 1
  // Deliver delayed reset for `old_login` at the EXACT same second t0+50!
  let w =
    records.write(
      w,
      records.reset_counters_edit_for(
        account_id,
        "fay",
        t0 + 50,
        Some(old_login),
      ),
      24,
    )
  assert agent_counters(fake, "fay").calls_answered == 1
  assert records.agent_login_id(agent_doc(fake, "fay")) == Some(new_login)

  // --- Finding D2: already-credited answer evicted by 65 misses MUST NOT double-credit on repair ---
  let mg =
    types.Member(
      ..cluster.member("fd-dup-repair", "support", 0, t0 + 60),
      account_id: account_id,
    )
  let login_g = records.new_login_id(t0 + 59)
  let w =
    records.write(
      w,
      records.reset_counters_edit_for(account_id, "gus", t0 + 59, Some(login_g)),
      30,
    )
  let w = records.write(w, records.joining(mg, False), 31)
  let w = records.write(w, records.offered_edit(mg, "gus", t0 + 60, "pg-1"), 32)
  let w =
    records.write(
      w,
      records.answered_edit_for(
        mg,
        "gus",
        "leg-gus",
        Some("pg-1"),
        t0 + 61,
        Some(login_g),
      ),
      33,
    )
  assert agent_counters(fake, "gus").calls_answered == 1
  // Evict answer stamp with 65 distinct misses (default agent_stamps_kept = 64).
  let w =
    int.range(from: 0, to: 65, with: w, run: fn(acc, i) {
      let mx =
        types.Member(
          ..cluster.member(
            "gus-m-" <> int.to_string(i),
            "support",
            0,
            t0 + 70 + i,
          ),
          account_id: account_id,
        )
      records.write(
        acc,
        records.agent_missed_edit_for(
          mx,
          "gus",
          "pm-" <> int.to_string(i),
          t0 + 70 + i,
          Some(login_g),
        ),
        100 + i,
      )
    })
  // Replay answer -> PastWindow -> repair marker created, counter stays 1!
  let op_g = records.answer_op_id(mg)
  let w =
    records.write(
      w,
      records.agent_answered_edit_for(mg, "gus", t0 + 61, Some(login_g)),
      200,
    )
  assert agent_counters(fake, "gus").calls_answered == 1
  // Single-passage repair refuses ambiguous PastWindow!
  assert records.reconcile_passage_counters(store, mg, "gus", Some(op_g))
    == Error("ambiguous_past_window")
  assert agent_counters(fake, "gus").calls_answered == 1
  // Authoritative per-login rebuild preserves exact 1 answer (never 2)!
  let assert Ok(mg_doc) =
    fake_store.get(fake, Month(account_id, t0 + 60), records.passage_id(mg))
  let assert Ok(gus_doc) =
    store.read(Account(account_id), records.agent_document_id("gus"))
  let gus_rev = doc.get_string(gus_doc, ["_rev"]) |> option.from_result
  let gus_login = records.agent_login_id(gus_doc)
  let assert Ok(rebuilt_g) =
    records.reconcile_login_counters(
      store,
      account_id,
      "gus",
      gus_login,
      gus_rev,
      [mg_doc],
      [op_g],
    )
  assert rebuilt_g.calls_answered == 1
  assert agent_counters(fake, "gus").calls_answered == 1
  let _ = w

  // --- Finding E: killed named writer recovers held edit from WAL exactly once ---
  let wal_fake = fake_store.new()
  let wal_store = fake_store.store(wal_fake)
  let writer_name = util.name("callcenter_records_wal_finding_e_test")
  fake_store.down(wal_fake, True)
  let assert Ok(w_a) =
    records.start_with(Some(writer_name), wal_store, "wa-", fn() { 1000 })
  process.unlink(w_a.pid)
  let me =
    types.Member(
      ..cluster.member("fe-crash-recover", "support", 0, t0 + 300),
      account_id: account_id,
    )
  process.send(w_a.data, records.Write(records.joining(me, False)))
  let assert Error("held_writes:1") =
    process.call(w_a.data, 2000, records.Barrier)

  // Kill writer A abruptly (Stop never runs), restore store, start replacement B!
  process.kill(w_a.pid)
  process.sleep(30)
  fake_store.down(wal_fake, False)

  let assert Ok(w_b) =
    records.start_with(Some(writer_name), wal_store, "wb-", fn() { 2000 })
  process.unlink(w_b.pid)
  // Replacement writer B reloads the held edit from ETS WAL and writes it once!
  let assert Ok(Nil) = process.call(w_b.data, 2000, records.Barrier)
  let assert Ok(recovered_doc) =
    fake_store.get(
      wal_fake,
      Month(account_id, t0 + 300),
      records.passage_id(me),
    )
  assert doc.get_string(recovered_doc, ["call_id"]) == Ok("fe-crash-recover")
  let _ = process.call(w_b.data, 2000, records.Stop)
  Nil
}

/// Recheck Findings 1, 7, and 9:
/// - Finding 1a: killing a named writer mid-follow-up with another join queued
///   via `send_to` loses NEITHER the follow-up agent counter NOR the queued join,
///   and replacement replays idempotently (exactly 1 calls_answered).
/// - Finding 1b: a detached submission keeps `unresolved_writes:1` across
///   TWO successive restarts (not consumed once).
/// - Finding 7: `reconcile_login_counters` stamps incorporated ops so immediate
///   replay does NOT double `calls_answered`, and preserves talk_time_s +
///   last_call_end from fallback-only `ConnectedClose` passages.
/// - Finding 9: 500 distinct failed joins on a named writer use per-op O(1)
///   ETS journaling instead of quadratic full-backlog copies.
pub fn recheck_findings_1_7_9_journal_wal_rebuild_and_scaling_test() {
  let t0 = cluster.start_of_time
  // --- Finding 1a: kill between passage save & blocked follow-up + queued join ---
  let fake = fake_store.new()
  let base_store = fake_store.store(fake)
  let blocked_agent = process.new_subject()
  let gate_flag = process.spawn_unlinked(fn() { process.sleep_forever() })
  let intercept_store =
    records.Store(read: base_store.read, save: fn(where, doc_id, kind, value) {
      case kind == "callcenter_agent" && process.is_alive(gate_flag) {
        True -> {
          process.send(blocked_agent, Nil)
          process.sleep(5000)
          base_store.save(where, doc_id, kind, value)
        }
        False -> base_store.save(where, doc_id, kind, value)
      }
    })
  let wname = util.name("callcenter_recheck_f1a_writer")
  records.reset_wal_for_test(wname)
  let assert Ok(w1) =
    records.start_with(Some(wname), intercept_store, "f1a-", fn() { 1000 })
  process.unlink(w1.pid)

  let m1 =
    types.Member(
      ..cluster.member("f1a-ans", "support", 0, t0 + 400),
      account_id: account_id,
    )
  let m2 =
    types.Member(
      ..cluster.member("f1a-queued", "support", 0, t0 + 405),
      account_id: account_id,
    )
  records.send_to(wname, records.joining(m1, False))
  records.send_to(wname, records.offered_edit(m1, "ann", t0 + 401, "p1"))
  let assert Ok(Nil) = process.call(w1.data, 2000, records.Barrier)

  // Submit answered passage: passage commits, follow-up agent save blocks!
  records.send_to(
    wname,
    records.answered_edit_for(m1, "ann", "leg-1", Some("p1"), t0 + 402, None),
  )
  let assert Ok(Nil) = process.receive(blocked_agent, 2000)
  // Submit m2 join BEFORE writer 1 can dequeue it, then kill writer 1!
  records.send_to(wname, records.joining(m2, False))
  process.kill(gate_flag)
  process.kill(w1.pid)
  process.sleep(30)

  // Start replacement writer 2 over healthy base_store.
  let assert Ok(w2) =
    records.start_with(Some(wname), base_store, "f1b-", fn() { 2000 })
  process.unlink(w2.pid)
  let assert Ok(Nil) = process.call(w2.data, 2000, records.Barrier)
  // Both follow-up agent doc (1 answer, never 0 or 2) AND queued m2 MUST exist!
  assert agent_counters(fake, "ann").calls_answered == 1
  let assert Ok(m2_doc) =
    fake_store.get(fake, Month(account_id, t0 + 405), records.passage_id(m2))
  assert doc.get_string(m2_doc, ["call_id"]) == Ok("f1a-queued")

  // --- Finding 1b: detached drop persists across TWO successive restarts ---
  process.kill(w2.pid)
  process.sleep(30)
  let m3 =
    types.Member(
      ..cluster.member("f1b-detached", "support", 0, t0 + 410),
      account_id: account_id,
    )
  records.send_to(wname, records.joining(m3, False))

  let assert Ok(w3) =
    records.start_with(Some(wname), base_store, "f1c-", fn() { 3000 })
  process.unlink(w3.pid)
  let assert Error("unresolved_writes:1") =
    process.call(w3.data, 2000, records.Barrier)
  process.kill(w3.pid)
  process.sleep(30)

  let assert Ok(w4) =
    records.start_with(Some(wname), base_store, "f1d-", fn() { 4000 })
  process.unlink(w4.pid)
  // Second restart MUST STILL report unresolved_writes:1!
  let assert Error("unresolved_writes:1") =
    process.call(w4.data, 2000, records.Barrier)
  let _ = process.call(w4.data, 2000, records.Stop)

  // --- Finding 7: rebuild stamps incorporated ops & preserves fallback close ---
  let f7 = fake_store.new()
  let f7_store = fake_store.store(f7)
  let m_ans =
    types.Member(
      ..cluster.member("f7-ans", "support", 0, t0 + 500),
      account_id: account_id,
    )
  let m_fb =
    types.Member(
      ..cluster.member("f7-fb", "support", 0, t0 + 510),
      account_id: account_id,
    )
  let w = records.writer(f7_store, "f7-")
  let w = records.write(w, records.joining(m_ans, False), 100)
  let w =
    records.write(w, records.offered_edit(m_ans, "eve", t0 + 501, "p1"), 110)
  let w =
    records.write(
      w,
      records.answered_edit_for(
        m_ans,
        "eve",
        "leg-eve",
        Some("p1"),
        t0 + 502,
        None,
      ),
      120,
    )
  // Fallback-only close passage (no top-level `answered`/`agent_id`).
  let w = records.write(w, records.joining(m_fb, False), 130)
  let w =
    records.write(
      w,
      records.ended_edit_target(
        m_fb,
        types.Completed,
        t0 + 520,
        records.ConnectedClose(
          agent_id: "eve",
          agent_call_id: "leg-fb",
          leg_prefix: None,
          answered_at: t0 + 513,
          login_id: None,
        ),
      ),
      140,
    )
  assert agent_counters(f7, "eve").calls_answered == 1
  assert agent_counters(f7, "eve").talk_time_s == 7
  assert agent_counters(f7, "eve").last_call_end == Some(t0 + 520)

  let assert Ok(p_ans) =
    fake_store.get(f7, Month(account_id, t0 + 500), records.passage_id(m_ans))
  let assert Ok(p_fb) =
    fake_store.get(f7, Month(account_id, t0 + 510), records.passage_id(m_fb))
  let assert Ok(eve_doc) =
    f7_store.read(Account(account_id), records.agent_document_id("eve"))
  let eve_rev = doc.get_string(eve_doc, ["_rev"]) |> option.from_result
  let eve_login = records.agent_login_id(eve_doc)
  let assert Ok(rebuilt) =
    records.reconcile_login_counters(
      f7_store,
      account_id,
      "eve",
      eve_login,
      eve_rev,
      [p_ans, p_fb],
      [],
    )
  assert rebuilt.calls_answered == 1
  assert rebuilt.talk_time_s == 7
  assert rebuilt.last_call_end == Some(t0 + 520)

  // Immediately replaying the exact answer & fallback close MUST NOT double-count!
  let w =
    records.write(
      w,
      records.answered_edit_for(
        m_ans,
        "eve",
        "leg-eve",
        Some("p1"),
        t0 + 502,
        None,
      ),
      150,
    )
  let _w =
    records.write(
      w,
      records.ended_edit_target(
        m_fb,
        types.Completed,
        t0 + 520,
        records.ConnectedClose(
          agent_id: "eve",
          agent_call_id: "leg-fb",
          leg_prefix: None,
          answered_at: t0 + 513,
          login_id: None,
        ),
      ),
      160,
    )
  assert agent_counters(f7, "eve").calls_answered == 1
  assert agent_counters(f7, "eve").talk_time_s == 7
  assert agent_counters(f7, "eve").last_call_end == Some(t0 + 520)

  // --- Finding 9: 500 distinct failed joins on named writer stay fast (linear) ---
  let f9 = fake_store.new()
  fake_store.down(f9, True)
  let f9_name = util.name("callcenter_recheck_f9_writer")
  records.reset_wal_for_test(f9_name)
  let assert Ok(w9) =
    records.start_with(Some(f9_name), fake_store.store(f9), "f9-", fn() { 1000 })
  process.unlink(w9.pid)
  int.range(from: 1, to: 501, with: Nil, run: fn(_, i) {
    let m =
      types.Member(
        ..cluster.member("f9-" <> int.to_string(i), "support", 0, t0 + 600 + i),
        account_id: account_id,
      )
    records.send_to(f9_name, records.joining(m, False))
  })
  let _ = process.call(w9.data, 2000, records.Flush)
  let assert Error("held_writes:500") =
    process.call(w9.data, 2000, records.Barrier)
  let _ = process.call(w9.data, 2000, records.Stop)
  Nil
}

/// Verification Findings C, F, and H:
/// - C: An edit appended to the ETS journal whose sender disappeared before
///   notifying the writer MUST be adopted and written by `Barrier` without
///   restarting the writer.
/// - F: A concurrent second answer arriving before `reconcile_login_counters`
///   saves MUST cause `Error("conflict_stale_snapshot")` and preserve both
///   answers, while `reconcile_login_counters_with` reloads fresh passages.
/// - H: Draining 2,000 distinct documents in `backlog` stays O(N) with exact
///   `oldest_since_ms` tracking.
pub fn verification_findings_c_f_h_unannounced_wal_concurrent_rebuild_and_linear_drain_test() {
  let t0 = cluster.start_of_time

  // --- Finding C: unannounced WAL entry adopted by Barrier without restart ---
  let fake_c = fake_store.new()
  let store_c = fake_store.store(fake_c)
  let wname_c = util.name("callcenter_verify_fc_writer")
  records.reset_wal_for_test(wname_c)
  let assert Ok(wc) =
    records.start_with(Some(wname_c), store_c, "fc-", fn() { 1000 })
  process.unlink(wc.pid)

  let mc =
    types.Member(
      ..cluster.member("fc-unannounced", "support", 0, t0 + 700),
      account_id: account_id,
    )
  // Simulate a sender that appended to ETS WAL and crashed BEFORE process.send!
  let _op_seq =
    wal_append_ffi(
      "callcenter_verify_fc_writer",
      records.joining(mc, False),
      monotonic_ms_ffi(),
    )
  let assert Ok(Nil) = process.call(wc.data, 2000, records.Barrier)
  let assert Ok(saved_c) =
    fake_store.get(fake_c, Month(account_id, t0 + 700), records.passage_id(mc))
  assert doc.get_string(saved_c, ["call_id"]) == Ok("fc-unannounced")
  let _ = process.call(wc.data, 2000, records.Stop)

  // --- Finding F: concurrent answer during rebuild aborts instead of erasing ---
  let fake_f = fake_store.new()
  let base_f = fake_store.store(fake_f)
  let m1 =
    types.Member(
      ..cluster.member("ff-ans-1", "support", 0, t0 + 800),
      account_id: account_id,
    )
  let m2 =
    types.Member(
      ..cluster.member("ff-ans-2", "support", 0, t0 + 805),
      account_id: account_id,
    )
  let wf = records.writer(base_f, "ff-")
  let wf = records.write(wf, records.joining(m1, False), 100)
  let wf =
    records.write(wf, records.offered_edit(m1, "zoe", t0 + 801, "p1"), 110)
  let wf =
    records.write(
      wf,
      records.answered_edit_for(m1, "zoe", "leg-1", Some("p1"), t0 + 802, None),
      120,
    )
  let wf = records.write(wf, records.joining(m2, False), 130)
  let wf =
    records.write(wf, records.offered_edit(m2, "zoe", t0 + 806, "p2"), 140)
  let assert Ok(p1_doc) =
    fake_store.get(fake_f, Month(account_id, t0 + 800), records.passage_id(m1))

  // Intercept the first save of `reconcile_login_counters` to commit `m2`
  // concurrently right before the stale 1-passage rebuild saves!
  let race_fired = process.spawn_unlinked(fn() { process.sleep_forever() })
  let racing_store =
    records.Store(read: base_f.read, save: fn(where, doc_id, kind, value) {
      case kind == "callcenter_agent" && process.is_alive(race_fired) {
        True -> {
          process.kill(race_fired)
          let _ =
            records.write(
              wf,
              records.answered_edit_for(
                m2,
                "zoe",
                "leg-2",
                Some("p2"),
                t0 + 807,
                None,
              ),
              150,
            )
          base_f.save(where, doc_id, kind, value)
        }
        False -> base_f.save(where, doc_id, kind, value)
      }
    })
  // Stale 1-passage rebuild MUST abort with conflict_stale_snapshot and leave
  // calls_answered == 2 intact (never overwrite to 1)!
  let assert Ok(zoe_doc_before) =
    base_f.read(Account(account_id), records.agent_document_id("zoe"))
  let zoe_rev_before =
    doc.get_string(zoe_doc_before, ["_rev"]) |> option.from_result
  let zoe_login_before = records.agent_login_id(zoe_doc_before)
  assert records.reconcile_login_counters(
      racing_store,
      account_id,
      "zoe",
      zoe_login_before,
      zoe_rev_before,
      [p1_doc],
      [],
    )
    == Error("conflict_stale_snapshot")
  assert agent_counters(fake_f, "zoe").calls_answered == 2

  // Fresh-snapshot loader via `reconcile_login_counters_with` preserves 2!
  let assert Ok(p2_doc) =
    fake_store.get(fake_f, Month(account_id, t0 + 805), records.passage_id(m2))
  let assert Ok(rebuilt_f) =
    records.reconcile_login_counters_with(
      base_f,
      account_id,
      "zoe",
      fn(_, _) { Ok([p1_doc, p2_doc]) },
      [],
    )
  assert rebuilt_f.calls_answered == 2
  assert agent_counters(fake_f, "zoe").calls_answered == 2

  // --- Finding H: O(1) amortized backlog drain over 2,000 distinct documents ---
  let b =
    int.range(from: 1, to: 2001, with: backlog.new(), run: fn(acc, i) {
      let key = "doc-" <> int.to_string(i)
      let p = backlog.Pending(id: key, write: i, since_ms: 1000 + i)
      let #(next_b, dropped) = backlog.add(acc, key, p, backlog.most)
      assert dropped == []
      next_b
    })
  assert backlog.size(b) == 2000
  assert backlog.oldest_since_ms(b) == Some(1001)
  let drained = drain_backlog_all(b, 0)
  assert backlog.size(drained) == 0
  assert backlog.oldest_since_ms(drained) == None
}

/// Follow-up Findings 2 & 7 regression tests:
/// - 2a: Append `Offer` directly to WAL (omitting mailbox send), then send
///   matching `Answer` via `send_to` -> `Answer` drains the older WAL offer
///   first, persists the answer, credits the agent once, and survives a late
///   duplicate notification for the offer.
/// - 2b: Append an unannounced edit directly to WAL while writer is quiet and
///   healthy -> periodic `WalSweep` recovers and persists it without needing
///   `Barrier` or `Retry`.
/// - 2c: Answer with a genuinely missing prerequisite (`offer_not_found`, never
///   written to WAL) fails `Barrier` visibly (`unresolved_writes:1`).
/// - 7: Capturing `(login, rev)` + 1 passage, crediting a second answer BEFORE
///   calling `reconcile_login_counters`, MUST return `conflict_stale_snapshot`
///   and preserve 2 answers (never overwrite to 1).
pub fn followup_findings_2_7_interrupted_offer_idle_sweep_and_precomputed_repair_test() {
  let t0 = 63_900_000_000
  // --- 2a: Interrupted offer in WAL before answer -> answer persists & credits ---
  let fake2a = fake_store.new()
  let store2a = fake_store.store(fake2a)
  let name2a = util.name("callcenter_records_f2a_interrupted_offer")
  records.reset_wal_for_test(name2a)
  let assert Ok(started2a) =
    records.start_with(Some(name2a), store2a, "f2a-", fn() { 1000 })
  let m2a =
    types.Member(
      ..cluster.member("call-f2a", "support", 0, t0 + 900),
      account_id: account_id,
    )
  // Join normally.
  records.send_to(name2a, records.joining(m2a, False))
  let join_bar = process.new_subject()
  process.send(started2a.data, records.Barrier(join_bar))
  assert process.receive(join_bar, 2000) == Ok(Ok(Nil))

  // Append offer directly to WAL (simulating crash between append and send).
  let offer_edit = records.offered_edit(m2a, "mia", t0 + 901, "pref-mia")
  let offer_seq =
    wal_append_ffi(
      "callcenter_records_f2a_interrupted_offer",
      offer_edit,
      monotonic_ms_ffi(),
    )
  // Now send matching answer normally!
  records.send_to(
    name2a,
    records.answered_edit_for(
      m2a,
      "mia",
      "leg-mia",
      Some("pref-mia"),
      t0 + 902,
      None,
    ),
  )
  let ans_bar = process.new_subject()
  process.send(started2a.data, records.Barrier(ans_bar))
  assert process.receive(ans_bar, 2000) == Ok(Ok(Nil))
  let assert Ok(saved_doc) =
    fake_store.get(fake2a, Month(account_id, t0 + 900), records.passage_id(m2a))
  assert doc.get_string(saved_doc, ["agent_id"]) == Ok("mia")
  assert doc.get_int(saved_doc, ["answered"]) == Ok(t0 + 902)
  assert agent_counters(fake2a, "mia").calls_answered == 1

  // Late duplicate mailbox notification for the already-applied offer is a no-op!
  process.send(started2a.data, records.WriteJournaled(offer_seq, offer_edit, 0))
  let dup_bar = process.new_subject()
  process.send(started2a.data, records.Barrier(dup_bar))
  assert process.receive(dup_bar, 2000) == Ok(Ok(Nil))
  assert agent_counters(fake2a, "mia").calls_answered == 1

  // --- 2b: Quiet healthy writer independently recovers unannounced WAL op ---
  let m2b =
    types.Member(
      ..cluster.member("call-f2b-idle", "support", 0, t0 + 910),
      account_id: account_id,
    )
  let _ =
    wal_append_ffi(
      "callcenter_records_f2a_interrupted_offer",
      records.joining(m2b, False),
      monotonic_ms_ffi(),
    )
  // Do NOT send any mailbox message or Barrier: wait for idle WalSweep!
  process.sleep(250)
  let assert Ok(idle_doc) =
    fake_store.get(fake2a, Month(account_id, t0 + 910), records.passage_id(m2b))
  assert doc.get_string(idle_doc, ["call_id"]) == Ok("call-f2b-idle")

  // --- 2c: Truly missing prerequisite (`offer_not_found`) fails drain visibly ---
  let m2c =
    types.Member(
      ..cluster.member("call-f2c-missing-offer", "support", 0, t0 + 920),
      account_id: account_id,
    )
  records.send_to(name2a, records.joining(m2c, False))
  records.send_to(
    name2a,
    records.answered_edit_for(
      m2c,
      "mia",
      "leg-missing",
      Some("never-offered"),
      t0 + 922,
      None,
    ),
  )
  let miss_bar = process.new_subject()
  process.send(started2a.data, records.Barrier(miss_bar))
  let assert Ok(Error("unresolved_writes:1")) = process.receive(miss_bar, 2000)
  let stop2a = process.new_subject()
  process.send(started2a.data, records.Stop(stop2a))
  let _ = process.receive(stop2a, 1000)

  // --- 7: Precomputed repair snapshot after earlier concurrent credit rejects ---
  let fake7 = fake_store.new()
  let store7 = fake_store.store(fake7)
  let w7 = records.writer(store7, "f7-")
  let m7a =
    types.Member(
      ..cluster.member("call-f7-1", "support", 0, t0 + 950),
      account_id: account_id,
    )
  let m7b =
    types.Member(
      ..cluster.member("call-f7-2", "support", 0, t0 + 955),
      account_id: account_id,
    )
  let w7 =
    w7
    |> records.write(records.joining(m7a, False), 100)
    |> records.write(records.offered_edit(m7a, "nina", t0 + 951, "p1"), 110)
    |> records.write(
      records.answered_edit_for(
        m7a,
        "nina",
        "leg-1",
        Some("p1"),
        t0 + 952,
        None,
      ),
      120,
    )
  assert agent_counters(fake7, "nina").calls_answered == 1
  // Capture passage 1 AND agent (login, rev) BEFORE second answer commits!
  let assert Ok(p7a_doc) =
    fake_store.get(fake7, Month(account_id, t0 + 950), records.passage_id(m7a))
  let assert Ok(nina_doc_v1) =
    store7.read(Account(account_id), records.agent_document_id("nina"))
  let nina_rev_v1 = doc.get_string(nina_doc_v1, ["_rev"]) |> option.from_result
  let nina_login_v1 = records.agent_login_id(nina_doc_v1)

  // Now a second answer commits BEFORE `reconcile_login_counters` is invoked!
  let _w7 =
    w7
    |> records.write(records.joining(m7b, False), 130)
    |> records.write(records.offered_edit(m7b, "nina", t0 + 956, "p2"), 140)
    |> records.write(
      records.answered_edit_for(
        m7b,
        "nina",
        "leg-2",
        Some("p2"),
        t0 + 957,
        None,
      ),
      150,
    )
  assert agent_counters(fake7, "nina").calls_answered == 2

  // Calling `reconcile_login_counters` with the pre-second-answer snapshot MUST
  // abort with `conflict_stale_snapshot` and leave calls_answered == 2 intact!
  assert records.reconcile_login_counters(
      store7,
      account_id,
      "nina",
      nina_login_v1,
      nina_rev_v1,
      [p7a_doc],
      [],
    )
    == Error("conflict_stale_snapshot")
  assert agent_counters(fake7, "nina").calls_answered == 2

  // Fresh loader API restores and preserves exact 2 answers!
  let assert Ok(p7b_doc) =
    fake_store.get(fake7, Month(account_id, t0 + 955), records.passage_id(m7b))
  let assert Ok(rebuilt7) =
    records.reconcile_login_counters_with(
      store7,
      account_id,
      "nina",
      fn(_, _) { Ok([p7a_doc, p7b_doc]) },
      [],
    )
  assert rebuilt7.calls_answered == 2
  assert agent_counters(fake7, "nina").calls_answered == 2
}

fn drain_backlog_all(
  b: backlog.Backlog(Int),
  seen: Int,
) -> backlog.Backlog(Int) {
  case backlog.next(b) {
    None -> {
      assert seen == 2000
      b
    }
    Some(#(key, pending)) -> {
      assert backlog.oldest_since_ms(b) == Some(pending.since_ms)
      drain_backlog_all(backlog.done(b, key), seen + 1)
    }
  }
}

@external(erlang, "callcenter_ffi", "records_wal_append")
fn wal_append_ffi(scope: String, edit: Edit, since_ms: Int) -> Int

@external(erlang, "callcenter_ffi", "monotonic_ms")
fn monotonic_ms_ffi() -> Int

@external(erlang, "callcenter_ffi", "records_wal_unclaimed")
fn unclaimed(scope: String) -> List(#(Int, Edit, Int))

@external(erlang, "callcenter_ffi", "records_wal_pending_ops")
fn journal(scope: String) -> List(#(Int, Edit, Int))

/// Held operations remain recoverable but are absent from the index used on
/// every write. Losing the table owner must preserve both sets and the writer.
pub fn journal_owner_loss_preserves_held_and_unannounced_writes_test() {
  let scope = "callcenter_records_owner_recovery"
  let name = util.name(scope)
  records.reset_wal_for_test(name)
  let fake = fake_store.new()
  fake_store.down(fake, True)
  let assert Ok(w) =
    records.start_with(Some(name), fake_store.store(fake), "owner-", fn() {
      1000
    })
  records.send_to(name, answered("held"))
  let _ = process.call(w.data, 2000, records.Flush)
  assert list.length(journal(scope)) == 1
  assert list.is_empty(unclaimed(scope))
  let _ = wal_append_ffi(scope, answered("unannounced"), monotonic_ms_ffi())
  let assert Ok(owner) =
    process.named(util.name("callcenter_records_wal_owner"))
  let mon = process.monitor(owner)
  process.kill(owner)
  let assert Ok(_) =
    process.selector_receive(
      process.new_selector()
        |> process.select_specific_monitor(mon, fn(_) { Nil }),
      2000,
    )
  assert list.length(journal(scope)) == 2
  fake_store.down(fake, False)
  assert process.call(w.data, 2000, records.Barrier) == Ok(Nil)
  assert calls_answered(fake, "held") == 1
  assert calls_answered(fake, "unannounced") == 1
  records.send_to(name, answered("next"))
  assert process.call(w.data, 2000, records.Barrier) == Ok(Nil)
  assert calls_answered(fake, "next") == 1
  assert list.is_empty(journal(scope))
  assert list.is_empty(unclaimed(scope))
  // An empty replacement journal without our registration cannot certify drain.
  records.reset_wal_for_test(name)
  assert process.call(w.data, 2000, records.Barrier)
    == Error("journal_unavailable")
  let _ = process.call(w.data, 2000, records.Stop)
}

pub fn rebuild_preserves_escaped_miss_ids_test() {
  let fake = fake_store.new()
  let store = fake_store.store(fake)
  let t = 63_800_000_000
  let m = types.Member(..cluster.member("cust:%1", "q", 0, t), account_id:)
  let miss =
    records.offer_outcome_edit(
      m,
      "ann",
      Some("leg:%"),
      "no_answer",
      None,
      True,
      t + 2,
    )
  let w =
    records.writer(store, "before")
    |> records.write(records.joining(m, False), 0)
    |> records.write(records.offered_edit(m, "ann", t + 1, "leg:%"), 1)
    |> records.write(miss, 2)
  assert records.unresolved(w) == 0
  let assert Ok(passage) =
    store.read(Month(account_id, t), records.passage_id(m))
  let rebuild = fn(rows) {
    records.reconcile_login_counters_with(
      store,
      account_id,
      "ann",
      fn(_, _) { Ok(rows) },
      [],
    )
  }
  let incomplete = passage |> doc.delete(["_id"]) |> doc.delete(["call_id"])
  assert rebuild([passage, incomplete]) == Error("missing_passage_id")
  let assert Ok(total) = rebuild([passage, passage])
  assert total.missed == 1
  let _ = records.write(records.writer(store, "after"), miss, 3)
  assert agent_counters(fake, "ann").missed == 1
}

pub fn ambiguous_counters_are_repaired_per_agent_test() {
  let fake = fake_store.new()
  let store = fake_store.store(fake)
  let t = 63_800_000_000
  let m = types.Member(..cluster.member("ring", "q", 0, t), account_id:)
  let op = records.miss_op_id(m, "legs")
  let marker = fn(agent) {
    records.repair_document_id(records.agent_document_id(agent), op)
  }
  let read_marker = fn(agent) {
    let assert Ok(d) = store.read(Account(account_id), marker(agent))
    assert doc.get_string(d, ["target_doc_id"])
      == Ok(records.agent_document_id(agent))
    doc.get_bool(d, ["resolved"])
  }
  list.each(["ann", "bob"], fn(agent) {
    let w =
      records.writer(store, agent)
      |> records.write(
        records.reset_counters_edit_for(account_id, agent, t, Some("now")),
        0,
      )
      |> records.write(
        records.agent_missed_edit_for(m, agent, "legs", t, Some("previous")),
        1,
      )
    assert records.unresolved(w) == 0
    let w = records.write(w, records.agent_missed_edit(m, agent, "legs", t), 2)
    assert records.unresolved(w) == 1
    assert agent_counters(fake, agent).missed == 0
  })
  assert read_marker("ann") == Ok(False)
  assert read_marker("bob") == Ok(False)
  let passage = fn(row) {
    doc.object([
      #("_id", doc.String(records.passage_id(m))),
      #("offered_to", doc.List([row])),
    ])
  }
  let row =
    doc.object([
      #("agent_id", doc.String("ann")),
      #("leg_prefix", doc.String("legs")),
      #("outcome_at", doc.Int(t)),
      #("count_miss", doc.Bool(True)),
    ])
  let rebuild = fn(row) {
    records.reconcile_login_counters_with(
      store,
      account_id,
      "ann",
      fn(_, _) { Ok([passage(row)]) },
      [op],
    )
  }
  assert rebuild(row) == Error("ambiguous_login")
  assert read_marker("ann") == Ok(False)
  let assert Ok(total) = rebuild(doc.set(row, ["login_id"], doc.String("now")))
  assert total.missed == 1
  assert read_marker("ann") == Ok(True)
  assert read_marker("bob") == Ok(False)
}

pub fn healthy_journal_restart_does_not_fill_the_retry_backlog_test() {
  let scope = "restart_large_wal"
  let name = util.name(scope)
  records.reset_wal_for_test(name)
  let fake = fake_store.new()
  let edit = answered("burst")
  let now = monotonic_ms_ffi()
  int.range(from: 0, to: backlog.most + 1, with: Nil, run: fn(_, _) {
    let _ = wal_append_ffi(scope, edit, now)
    Nil
  })
  let assert Ok(w) =
    records.start_with(
      Some(name),
      fake_store.store(fake),
      "burst",
      monotonic_ms_ffi,
    )
  assert process.call(w.data, 30_000, records.Barrier) == Ok(Nil)
  assert calls_answered(fake, "burst") == backlog.most + 1
  assert list.is_empty(journal(scope))
  let _ = process.call(w.data, 2000, records.Stop)
}

pub fn fresh_join_conflict_preserves_existing_offers_and_lost_reply_is_idempotent_test() {
  let #(fake, w) = started()
  let at = cluster.start_of_time
  let m = types.Member(..cluster.member("joined", "sales", 0, at), account_id:)
  let where = Month(account_id, at)
  let id = records.passage_id(m)
  fake_store.next(fake, where, id, AnswerLost)
  let w = records.write(w, records.joining(m, False), 0)
  assert records.held(w) == 1
  assert fake_store.tries(fake) == 1
  let assert Ok(first) = fake_store.get(fake, where, id)
  let w = records.retry(w, 1000)
  assert records.held(w) == 0
  assert fake_store.get(fake, where, id) == Ok(first)
  let _ =
    records.write(
      w,
      records.offered_batch_edit(m, ["ann"], at + 1, "offer"),
      1001,
    )
  let other = records.writer(fake_store.store(fake), "another-")
  let other = records.write(other, records.joining(m, False), 1002)
  assert records.held(other) == 0
  let assert Ok(saved) = fake_store.get(fake, where, id)
  let assert Ok([offer]) = doc.get_list(saved, ["offered_to"])
  assert doc.get_string(offer, ["agent_id"]) == Ok("ann")
}

pub fn a_swept_write_counts_queue_age_once_even_if_notification_is_late_test() {
  metrics.start()
  metrics.set_enabled(True)
  metrics.reset()
  let scope = "queue_age_wal"
  let name = util.name(scope)
  records.reset_wal_for_test(name)
  let fake = fake_store.new()
  let assert Ok(w) =
    records.start_with(
      Some(name),
      fake_store.store(fake),
      "age-",
      monotonic_ms_ffi,
    )
  let edit = answered("swept")
  let seq = wal_append_ffi(scope, edit, monotonic_ms_ffi() - 100)
  assert process.call(w.data, 2000, records.Barrier) == Ok(Nil)
  let age = metrics.histogram(metrics.hist_records_queue_age_us)
  assert age.count == 1
  assert age.max_us >= 100_000
  process.send(w.data, records.WriteJournaled(seq, edit, 0))
  assert process.call(w.data, 2000, records.Barrier) == Ok(Nil)
  assert metrics.histogram(metrics.hist_records_queue_age_us) == age
  assert calls_answered(fake, "swept") == 1
  let _ = process.call(w.data, 2000, records.Stop)
  metrics.stop()
}

/// The passage was durable when the old holder disappeared, but its offer
/// was still in flight. The surviving dispatcher knows the exact device leg.
pub fn a_verified_bridge_repairs_a_lost_offer_and_credits_once_test() {
  let #(fake, w) = started()
  let t = cluster.start_of_time
  let m =
    types.Member(
      ..cluster.member("bridge", "support", 0, t),
      account_id: account_id,
    )
  let prefix = "0123456789abcdef01234567"
  let leg = prefix <> "-2"
  let db = Month(account_id, t)
  let w = records.write(w, records.joining(m, False), 0)
  let edit =
    records.bridge_edit(
      m,
      "ann",
      leg,
      Some(prefix),
      t + 2,
      None,
      [],
      Some(t + 1),
    )
  let w = records.write(w, edit, 1)
  let assert Ok(saved) = fake_store.get(fake, db, records.passage_id(m))
  assert doc.get_string(saved, ["agent_call_id"]) == Ok(leg)
  let assert Ok([row]) = doc.get_list(saved, ["offered_to"])
  assert doc.get_string(row, ["outcome"]) == Ok("answered")
  assert doc.get_string(row, ["leg_prefix"]) == Ok(prefix)
  assert records.unresolved(w) == 0
  let w2 = records.writer(fake_store.store(fake), "next-")
  let w2 = records.write(w2, edit, 2)
  let close =
    records.ended_edit_target(
      m,
      types.Completed,
      t + 10,
      records.ConnectedClose("ann", leg, Some(prefix), t + 2, None),
    )
  let _ = records.write(w2, close, 3)
  let _ = records.write(w, close, 4)
  assert calls_answered(fake, "ann") == 1
  assert agent_counters(fake, "ann").talk_time_s == 8
}

/// Crash between committing the winner document and the counter follow-up.
/// The closing writer has only the persisted answer and end of the call.
pub fn closing_replays_the_persisted_answer_after_writer_loss_test() {
  let #(fake, w) = started()
  let t = cluster.start_of_time
  let m =
    types.Member(
      ..cluster.member("credit", "support", 0, t),
      account_id: account_id,
    )
  let w = records.write(w, records.joining(m, False), 0)
  let _ = records.write(w, records.offered_edit(m, "ann", t, "ring"), 1)
  fake_store.doc_down(
    fake,
    Account(account_id),
    records.agent_document_id("ann"),
    True,
  )
  let w =
    records.write(
      w,
      records.answered_edit_for(m, "ann", "ring-1", Some("ring"), t + 1, None),
      2,
    )
  assert records.held(w) == 1
  fake_store.doc_down(
    fake,
    Account(account_id),
    records.agent_document_id("ann"),
    False,
  )
  let next = records.writer(fake_store.store(fake), "new-")
  let close =
    records.ended_edit_target(m, types.Completed, t + 9, records.AdoptedClose)
  let next = records.write(next, close, 3)
  assert calls_answered(fake, "ann") == 1
  let _ = records.write(next, close, 4)
  let _ = drain(w, 1000, 4)
  assert calls_answered(fake, "ann") == 1
  assert agent_counters(fake, "ann").talk_time_s == 8
}

pub fn a_bridge_cannot_replace_a_different_attempt_or_closed_passage_test() {
  let #(fake, w) = started()
  let t = cluster.start_of_time
  let m =
    types.Member(
      ..cluster.member("stale", "support", 0, t),
      account_id: account_id,
    )
  let prefix = "0123456789abcdef01234567"
  let db = Month(account_id, t)
  let w = records.write(w, records.joining(m, False), 0)
  let assert Ok(empty) = fake_store.get(fake, db, records.passage_id(m))
  let apply = fn(leg, prefix, document) {
    let assert records.TransitionPassage(_, _, transition) =
      records.bridge_edit(
        m,
        "ann",
        leg,
        Some(prefix),
        t + 2,
        None,
        [],
        Some(t + 1),
      )
    let assert records.Rejected(unchanged, _) = transition(Some(document))
    assert unchanged == document
  }
  apply(prefix <> "-0", prefix, empty)
  apply(prefix <> "-01", prefix, empty)
  apply(prefix <> "x-1", prefix, empty)
  let bad = "+123456789abcdef01234567"
  apply(bad <> "-1", bad, empty)
  let leg = prefix <> "-1"
  apply(leg, prefix, doc.set(empty, ["joined"], doc.Int(t - 1)))
  apply(leg, prefix, doc.set(empty, ["ended"], doc.Int(t + 1)))
  apply(leg, prefix, doc.set(empty, ["cancelled"], doc.Int(t + 1)))
  let _ = records.write(w, records.offered_edit(m, "ann", t, "another"), 1)
  let assert Ok(offered) = fake_store.get(fake, db, records.passage_id(m))
  apply(leg, prefix, offered)
}

pub fn closing_cannot_recredit_an_answer_after_login_reset_test() {
  let #(fake, w) = started()
  let t = cluster.start_of_time
  let m =
    types.Member(
      ..cluster.member("reset", "support", 0, t),
      account_id: account_id,
    )
  let w = records.write(w, records.joining(m, False), 0)
  let w =
    records.write(
      w,
      records.reset_counters_edit_for(
        account_id,
        "ann",
        t + 3,
        Some(records.new_login_id(t + 3)),
      ),
      1,
    )
  let assert records.TransitionPassage(_, _, transition) =
    records.ended_edit_target(m, types.Completed, t + 9, records.AdoptedClose)
  let assert Ok(doc) =
    fake_store.get(fake, Month(account_id, t), records.passage_id(m))
  let bridged =
    doc
    |> doc.set(["agent_id"], doc.String("ann"))
    |> doc.set(["answered"], doc.Int(t + 1))
  let assert records.Committed(_, [credit]) = transition(Some(bridged))
  let _ = records.write(w, credit, 2)
  assert calls_answered(fake, "ann") == 0
  assert agent_counters(fake, "ann").talk_time_s == 0
}

/// A pod dies after it closes the passage but before the talk credit lands.
/// No open-call sweep can see the closed passage. The next answer can.
pub fn the_next_answer_recovers_a_missing_end_credit_once_test() {
  let #(fake, w) = started()
  let t = cluster.start_of_time
  let m =
    types.Member(
      ..cluster.member("prior-connected", "support", 0, t),
      account_id: account_id,
    )
  let w = records.write(w, records.joining(m, False), 0)
  let w = records.write(w, records.offered_edit(m, "ann", t, "attempt"), 1)
  let w =
    records.write(
      w,
      records.answered_edit_for(
        m,
        "ann",
        "attempt-1",
        Some("attempt"),
        t + 1,
        None,
      ),
      2,
    )
  fake_store.doc_down(
    fake,
    Account(account_id),
    records.agent_document_id("ann"),
    True,
  )
  let close =
    records.ended_edit_target(m, types.Completed, t + 9, records.AdoptedClose)
  let w = records.write(w, close, 3)
  assert records.held(w) == 1
  let assert Ok(saved) =
    fake_store.get(fake, Month(account_id, t), records.passage_id(m))
  assert doc.get_int(saved, ["ended"]) == Ok(t + 9)
  fake_store.doc_down(
    fake,
    Account(account_id),
    records.agent_document_id("ann"),
    False,
  )
  let next = records.writer(fake_store.store(fake), "new-")
  let later = types.Member(..m, call_id: "later", joined: t + 20)
  let credit = records.agent_answered_edit(later, "ann", t + 21)
  let next = records.write(next, credit, 4)
  assert agent_counters(fake, "ann").talk_time_s == 8
  assert agent_counters(fake, "ann").last_call_end == Some(t + 9)
  let _ = records.write(next, credit, 5)
  let _ = drain(w, 1000, 4)
  assert calls_answered(fake, "ann") == 2
  assert agent_counters(fake, "ann").talk_time_s == 8
}

pub fn interrupted_end_requires_the_prior_winner_and_original_login_test() {
  let t = cluster.start_of_time
  let m =
    types.Member(
      ..cluster.member("prior", "support", 0, t),
      account_id: account_id,
    )
  let later = types.Member(..m, call_id: "later", joined: t + 20)
  list.each(["open", "other", "pickup", "timestamp", "reset"], fn(scenario) {
    let #(fake, w) = started()
    let w = records.write(w, records.joining(m, False), 0)
    let w = records.write(w, records.agent_answered_edit(m, "ann", t + 1), 1)
    let prior =
      ChangePassage(m, False, fn(found) {
        let assert Some(p) = found
        let p =
          p
          |> doc.set(["agent_id"], doc.String("ann"))
          |> doc.set(["answered"], doc.Int(t + 1))
        let closed = doc.set(p, ["ended"], doc.Int(t + 9))
        case scenario {
          "open" -> p
          "other" -> doc.set(closed, ["agent_id"], doc.String("bob"))
          "pickup" -> doc.set(closed, ["picked_up"], doc.Bool(True))
          "timestamp" -> doc.set(closed, ["answered"], doc.Int(t + 2))
          _ -> closed
        }
      })
    let w = records.write(w, prior, 2)
    let w = case scenario {
      "reset" ->
        records.write(
          w,
          records.reset_counters_edit_for(
            account_id,
            "ann",
            t + 11,
            Some(records.new_login_id(t + 11)),
          ),
          3,
        )
      _ -> w
    }
    let _ =
      records.write(w, records.agent_answered_edit(later, "ann", t + 21), 4)
    assert agent_counters(fake, "ann").talk_time_s == 0 as scenario
    assert agent_counters(fake, "ann").last_call_end == None as scenario
  })
}
