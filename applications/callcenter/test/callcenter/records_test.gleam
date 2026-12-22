//// The caller's own record, read back: the only thing about a caller that
//// survives the node which was dispatching for them.

import callcenter/recording
import callcenter/records
import callcenter/types.{CallerHangup, Completed, QueueDeleted, Transferred}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import kazoo/doc
import kazoo/kazoo.{Datamgr, Invalid, Kazoo, NotFound, Unavailable}
import support/cluster

const joined_at = 63_800_000_000

fn offer(
  agent_id: String,
  at: Int,
  outcome: option.Option(String),
) -> doc.Value {
  doc.object_some([
    #("agent_id", Some(doc.String(agent_id))),
    #("at", Some(doc.Int(at))),
    #("outcome", option.map(outcome, doc.String)),
  ])
}

fn record(offers: List(doc.Value)) -> doc.Value {
  doc.object([
    #("call_id", doc.String("call-one")),
    #("queue_id", doc.String("support")),
    #("joined", doc.Int(joined_at)),
    #("offered_to", doc.List(offers)),
  ])
}

// --- The offer that never came back ----------------------------------------

/// An offer with no outcome is one nothing reported: the agent's phone may
/// still be ringing.
pub fn an_offer_in_flight_test() {
  assert records.passage(record([offer("ann", joined_at + 5, None)])).offer
    == Some(records.Offered(
      agents: ["ann"],
      at: joined_at + 5,
      leg_prefix: None,
      pickup: False,
    ))
}

/// An offer that came back is over, whatever it did.
pub fn an_offer_that_came_back_test() {
  assert records.passage(
      record([offer("ann", joined_at + 5, Some("no_answer"))]),
    ).offer
    == None
}

/// A simultaneous ring is one entry per agent at the same second, and one
/// offer.
pub fn a_simultaneous_ring_is_one_offer_test() {
  assert records.passage(
      record([
        offer("ann", joined_at + 5, None),
        offer("bob", joined_at + 5, None),
      ]),
    ).offer
    == Some(records.Offered(
      agents: ["ann", "bob"],
      at: joined_at + 5,
      leg_prefix: None,
      pickup: False,
    ))
}

/// A document whose earlier outcome was lost -- a node that died between the
/// ring and the reply -- must not report an offer that stopped ringing long
/// ago. The newest second is the offer.
pub fn the_newest_open_offer_wins_test() {
  assert records.passage(
      record([
        offer("ann", joined_at + 5, None),
        offer("bob", joined_at + 30, None),
      ]),
    ).offer
    == Some(records.Offered(
      agents: ["bob"],
      at: joined_at + 30,
      leg_prefix: None,
      pickup: False,
    ))
}

/// The offer's entries say what its legs' call ids start with, which is how
/// whoever takes the caller over tells that offer's answer from the
/// caller's next bridge. A record of the release before says nothing.
pub fn the_open_offer_names_its_legs_test() {
  let with_prefix = fn(agent_id, at) {
    doc.set(offer(agent_id, at, None), ["leg_prefix"], doc.String("c0ffee"))
  }
  assert records.passage(
      record([
        offer("ann", joined_at + 5, Some("no_answer")),
        with_prefix("bob", joined_at + 30),
        with_prefix("cat", joined_at + 30),
      ]),
    ).offer
    == Some(records.Offered(
      agents: ["bob", "cat"],
      at: joined_at + 30,
      leg_prefix: Some("c0ffee"),
      pickup: False,
    ))
}

/// A caller nobody has rung.
pub fn a_caller_never_offered_test() {
  assert records.passage(record([])).offer == None
  assert records.passage(doc.object([])).offer == None
}

// --- The rest of the passage -----------------------------------------------

pub fn an_answered_record_test() {
  let answered =
    record([offer("ann", joined_at + 5, Some("answered"))])
    |> doc.set(["agent_id"], doc.String("ann"))
    |> doc.set(["agent_call_id"], doc.String("agent-leg"))
    |> doc.set(["answered"], doc.Int(joined_at + 8))
  let passage = records.passage(answered)

  assert passage.answered == Some(joined_at + 8)
  assert passage.agent_id == Some("ann")
  assert passage.agent_call_id == Some("agent-leg")
  assert passage.ended == None
  assert passage.cancelled == None
  assert !passage.picked_up
}

/// A supervisor's pickup reads back as one, so that whoever takes the call
/// over does not count it as an agent's queue call.
pub fn a_picked_up_record_test() {
  let passage =
    records.passage(
      record([])
      |> doc.set(["agent_id"], doc.String("sup"))
      |> doc.set(["answered"], doc.Int(joined_at + 8))
      |> doc.set(["picked_up"], doc.Bool(True)),
    )
  assert passage.picked_up
  assert passage.agent_id == Some("sup")
  assert passage.answered == Some(joined_at + 8)
}

/// The supervisor's phone ringing for the caller is an open offer marked as
/// a pickup, not an agent's ring.
pub fn a_pickup_ringing_is_an_open_pickup_offer_test() {
  let ringing =
    offer("sup", joined_at + 5, None) |> doc.set(["pickup"], doc.Bool(True))
  assert records.passage(record([ringing])).offer
    == Some(records.Offered(
      agents: ["sup"],
      at: joined_at + 5,
      leg_prefix: None,
      pickup: True,
    ))
}

pub fn a_cancelled_record_test() {
  let passage =
    records.passage(
      record([]) |> doc.set(["cancelled"], doc.Int(joined_at + 40)),
    )
  assert passage.cancelled == Some(joined_at + 40)
}

// --- Closing one -----------------------------------------------------------

/// The end of the call, written once.
pub fn an_end_is_written_test() {
  let closed = records.closed(record([]), Completed, joined_at + 90)
  assert doc.get_int(closed, ["ended"]) == Ok(joined_at + 90)
  assert doc.get_string(closed, ["result"]) == Ok("completed")
}

/// A passage cancelled already keeps its second and its reason when it is
/// cancelled again -- a node taking a caller over on their way out does,
/// later, and on a branch that may not say which reason it was -- and its
/// offers are settled all the same.
pub fn a_cancel_is_not_moved_by_a_second_test() {
  let first =
    records.cancellation(
      record([offer("ann", joined_at + 5, None)]),
      types.Quarantined,
      joined_at + 30,
    )
  let again = records.cancellation(first, QueueDeleted, joined_at + 90)
  assert doc.get_int(again, ["cancelled"]) == Ok(joined_at + 30)
  assert doc.get_string(again, ["cancel_reason"]) == Ok("quarantined")
  assert again == first
}

/// A passage that ended -- an answered call -- is not cancelled after: a
/// member redelivered after the end was written is a caller the queue has
/// finished with.
pub fn an_ended_passage_is_not_cancelled_test() {
  let ended = records.closed(record([]), Completed, joined_at + 90)
  let again = records.cancellation(ended, types.Hangup, joined_at + 140)
  assert doc.get_int(again, ["cancelled"]) == Error(Nil)
  assert again == ended
}

/// A record names how its caller is reached: the passage's handoff id, and
/// the control queue their channel is commanded through when the call
/// says it -- written as they join, and again as they join again.
pub fn a_record_names_how_its_caller_is_reached_test() {
  let member =
    cluster.member("call-one", "support", 0, joined_at)
    |> cluster.with_control_queue("pid://<0.4.0>/control")
  let reached = records.reached_by(record([]), member)
  assert doc.get_string(reached, ["handoff_id"]) == Ok(member.handoff_id)
  assert doc.get_string(reached, ["control_queue"])
    == Ok("pid://<0.4.0>/control")

  let unreachable = cluster.member("call-one", "support", 0, joined_at)
  let reached = records.reached_by(record([]), unreachable)
  assert doc.get_string(reached, ["handoff_id"]) == Ok(unreachable.handoff_id)
  assert doc.get_string(reached, ["control_queue"]) |> result.is_error
}

/// A caller the dispatcher took out of a deleted queue is a cancelled
/// passage like any other, and says why: `queue_deleted`, which reads back
/// as itself. The offers made for them keep their own outcomes.
pub fn a_deleted_queue_is_a_cancel_reason_of_its_own_test() {
  let left =
    records.cancellation(
      record([offer("ann", joined_at + 5, Some("cancelled"))]),
      QueueDeleted,
      joined_at + 30,
    )
  assert doc.get_int(left, ["cancelled"]) == Ok(joined_at + 30)
  assert doc.get_string(left, ["cancel_reason"]) == Ok("queue_deleted")
  assert records.reason_from_string("queue_deleted") == QueueDeleted
  assert records.passage(left).cancelled == Some(joined_at + 30)
  let assert Ok([kept]) = doc.get_list(left, ["offered_to"])
  assert doc.get_string(kept, ["outcome"]) == Ok("cancelled")
}

/// A recorded call's record names its recording, as `media_mgr` names the
/// `call_recording` document.
pub fn a_recording_is_named_on_the_record_test() {
  let named =
    records.recording_named(
      record([]),
      recording.name("queue-one", "call-one", joined_at + 20),
    )
  assert doc.get_string(named, ["recording"])
    == Ok("queue-queue-one-call-one-" <> int.to_string(joined_at + 20))
}

/// Every reason a caller leaves for is written as its own word, and reads
/// back as itself.
pub fn every_cancel_reason_reads_back_test() {
  [
    types.Hangup,
    types.Timeout,
    types.NoAgentTimeout,
    types.ExitKey,
    types.QueueFull,
    types.Transfer,
    types.QueueDeleted,
    types.Quarantined,
  ]
  |> list.each(fn(reason) {
    assert records.reason_from_string(records.reason_to_string(reason))
      == reason
  })
  assert records.reason_to_string(types.Quarantined) == "quarantined"
}

/// Written twice it changes nothing. The dispatcher that connected a caller
/// usually closes their record, and the sweep closes the ones whose
/// dispatcher died first; a second end would move the second the call
/// finished and, with it, the talk time every report reads off it.
pub fn an_end_is_written_only_once_test() {
  let closed = records.closed(record([]), Completed, joined_at + 90)
  assert records.closed(closed, CallerHangup, joined_at + 200) == closed
}

// --- Every offer has an outcome ---------------------------------------------

fn outcomes(document: doc.Value) -> List(#(String, String, String)) {
  let assert Ok(offers) = doc.get_list(document, ["offered_to"])
  list.map(offers, fn(offer) {
    let field = fn(name) {
      case doc.get_string(offer, [name]) {
        Ok(value) -> value
        Error(Nil) -> "-"
      }
    }
    #(field("agent_id"), field("outcome"), field("reason"))
  })
}

/// An offer that failed is `failed`, and says why; the agent's earlier
/// offers keep theirs.
pub fn a_failed_offer_says_why_test() {
  let document =
    record([
      offer("ann", joined_at + 5, Some("no_answer")),
      offer("ann", joined_at + 20, None),
      offer("bob", joined_at + 20, None),
    ])
    |> records.offer_closed("ann", "failed", Some("no_endpoints"))
  assert outcomes(document)
    == [
      #("ann", "no_answer", "-"),
      #("ann", "failed", "no_endpoints"),
      #("bob", "-", "-"),
    ]
  // An agent with no offer open is nothing to close.
  assert records.offer_closed(document, "cat", "failed", Some("x")) == document
}

/// A passage closes with no offer open: whatever was still ringing when it
/// ended -- a ring whose last word nobody heard -- is `cancelled`, and the
/// outcomes written stand.
pub fn a_closed_passage_has_no_offer_open_test() {
  let open =
    record([
      offer("ann", joined_at + 5, Some("failed")),
      offer("ann", joined_at + 20, Some("answered")),
      offer("bob", joined_at + 20, None),
    ])
  let settled = [
    #("ann", "failed", "-"),
    #("ann", "answered", "-"),
    #("bob", "cancelled", "-"),
  ]
  assert outcomes(records.closed(open, Completed, joined_at + 60)) == settled
  assert outcomes(records.cancellation(open, types.Hangup, joined_at + 60))
    == settled
  // A record already closed is left alone, as `closed` leaves it.
  let ended = doc.set(open, ["ended"], doc.Int(joined_at + 30))
  assert records.closed(ended, Completed, joined_at + 60) == ended
}

// --- Reading it off the datastore ------------------------------------------

/// The document is found in the month the caller joined in, keyed by their
/// passage: call id, queue and the second they joined.
pub fn a_record_is_read_from_its_month_test() {
  let c = cluster.new([], [])
  cluster.put_record(
    c,
    0,
    cluster.record("call-one", "support", 0, [#("ann", 0, None)], None),
  )
  let member = cluster.member("call-one", "support", 0, cluster.start_of_time)

  let assert Ok(Some(passage)) = records.read(c.kz, member)
  assert passage.offer
    == Some(records.Offered(
      agents: ["ann"],
      at: cluster.start_of_time,
      leg_prefix: None,
      pickup: False,
    ))
}

/// A caller with no record at all is one nothing has happened to.
pub fn no_record_is_no_passage_test() {
  let c = cluster.new([], [])
  let member = cluster.member("call-one", "support", 0, cluster.start_of_time)
  assert records.read(c.kz, member) == Ok(None)
}

/// The datastore saying the document, or the month's database, is not there
/// is no record; anything else it says is not a record read, and a takeover
/// must not take it for none (`call/recovery`). The call id document an
/// earlier release wrote is looked for too, so a datastore that answers for
/// the passage's own id and not for that one has not been read either.
pub fn a_record_not_read_is_not_no_record_test() {
  let c = cluster.new([], [])
  let member = cluster.member("call-one", "support", 0, cluster.start_of_time)
  let answering = fn(own, legacy) {
    Kazoo(
      ..c.kz,
      datamgr: Datamgr(..c.kz.datamgr, open_doc: fn(_db, id) {
        case id == member.call_id {
          True -> Error(legacy)
          False -> Error(own)
        }
      }),
    )
  }
  let cases = [
    #(NotFound, NotFound, Ok(None)),
    #(Invalid("db_not_found"), Invalid("db_not_found"), Ok(None)),
    #(NotFound, Invalid("db_not_found"), Ok(None)),
    #(Unavailable, NotFound, Error(Unavailable)),
    #(Invalid("timeout"), NotFound, Error(Invalid("timeout"))),
    #(Invalid("econnrefused"), NotFound, Error(Invalid("econnrefused"))),
    #(NotFound, Invalid("timeout"), Error(Invalid("timeout"))),
  ]
  list.each(cases, fn(case_) {
    let #(own, legacy, read) = case_
    assert records.read(answering(own, legacy), member) == read
  })
}

/// A transfer is its own result on the wire, and reads back as itself.
pub fn a_transfer_is_a_result_of_its_own_test() {
  assert records.result_to_string(Transferred) == "transferred"
  assert records.result_from_string("transferred") == Transferred
}

/// Step 4.2: First-answer rule shared by `answered` and `picked_up`, stale
/// cancellation rejected after answer, late answer rejected after close,
/// late recording preserved, and offer outcomes keyed by original leg_prefix
/// so a delayed failure never closes a newer offer to the same agent.
pub fn passage_transitions_are_replay_safe_and_keyed_by_leg_prefix_test() {
  let member = cluster.member("call-race", "support", 0, joined_at)

  // 1. Race two answers: first winner survives, second is Rejected.
  let assert records.Committed(after_ann, [_]) =
    records.apply_answer(
      member,
      record([]),
      "ann",
      "ann-leg-1",
      joined_at + 10,
      False,
    )
  let assert records.Rejected(still_ann, "already_answered") =
    records.apply_answer(
      member,
      after_ann,
      "bob",
      "bob-leg-1",
      joined_at + 11,
      False,
    )
  assert doc.get_string(still_ann, ["agent_id"]) == Ok("ann")
  assert doc.get_string(still_ann, ["agent_call_id"]) == Ok("ann-leg-1")
  assert doc.get_int(still_ann, ["answered"]) == Ok(joined_at + 10)
  assert doc.get_bool(still_ann, ["picked_up"]) == Error(Nil)

  // Matching replay of ann returns MatchedReplay with persisted winner/time.
  let assert records.MatchedReplay(_, [_]) =
    records.apply_answer(
      member,
      after_ann,
      "ann",
      "ann-leg-1",
      joined_at + 99,
      False,
    )

  // 2. Pickup racing an existing agent answer is Rejected (leaves picked_up unset).
  let assert records.Rejected(no_pickup, "already_answered") =
    records.apply_answer(
      member,
      after_ann,
      "sup-1",
      "sup-leg-1",
      joined_at + 12,
      True,
    )
  assert doc.get_string(no_pickup, ["agent_id"]) == Ok("ann")
  assert doc.get_bool(no_pickup, ["picked_up"]) == Error(Nil)

  // Agent answer racing an existing pickup is Rejected (preserves pickup, zero agent follow-up).
  let assert records.Committed(after_pickup, []) =
    records.apply_answer(
      member,
      record([]),
      "sup-1",
      "sup-leg-1",
      joined_at + 10,
      True,
    )
  let assert records.Rejected(still_pickup, "already_answered") =
    records.apply_answer(
      member,
      after_pickup,
      "ann",
      "ann-leg-1",
      joined_at + 11,
      False,
    )
  assert doc.get_string(still_pickup, ["agent_id"]) == Ok("sup-1")
  assert doc.get_bool(still_pickup, ["picked_up"]) == Ok(True)

  // 3. Stale cancellation after a valid answer is Rejected without writing cancelled.
  let assert records.Rejected(still_answered, "already_answered") =
    records.apply_cancel(after_ann, types.Hangup, joined_at + 20)
  assert doc.get_int(still_answered, ["cancelled"]) == Error(Nil)
  assert doc.get_string(still_answered, ["cancel_reason"]) == Error(Nil)

  // 4. Late answer against an already cancelled or ended passage is Rejected.
  let assert records.Committed(cancelled_doc, []) =
    records.apply_cancel(record([]), types.Timeout, joined_at + 30)
  let assert records.Rejected(still_cancelled, "already_cancelled") =
    records.apply_answer(
      member,
      cancelled_doc,
      "ann",
      "ann-leg-1",
      joined_at + 31,
      False,
    )
  assert doc.get_int(still_cancelled, ["answered"]) == Error(Nil)
  assert doc.get_int(still_cancelled, ["cancelled"]) == Ok(joined_at + 30)

  // Late end against cancelled-unanswered passage is Rejected.
  let assert records.Rejected(_, "already_cancelled") =
    records.apply_end(member, cancelled_doc, Completed, joined_at + 35, None)

  // 5. First valid close succeeds and late recording metadata is still allowed.
  let assert records.Committed(ended_doc, [_]) =
    records.apply_end(member, after_ann, Completed, joined_at + 60, None)
  let with_recording =
    records.recording_named(ended_doc, "rec-from-prev-holder")
  assert doc.get_string(with_recording, ["recording"])
    == Ok("rec-from-prev-holder")
  assert doc.get_int(with_recording, ["ended"]) == Ok(joined_at + 60)

  // 6. Offer appends deduplicate by (agent, leg_prefix); delayed failure on an
  //    older leg_prefix never closes a newer open offer to the same agent.
  let assert records.Committed(d1, []) =
    records.apply_offer_append(
      record([]),
      "ann",
      joined_at + 1,
      "pref-1",
      False,
    )
  let assert records.MatchedReplay(d1_dup, []) =
    records.apply_offer_append(d1, "ann", joined_at + 1, "pref-1", False)
  assert d1_dup == d1
  let assert records.Committed(d2, []) =
    records.apply_offer_append(d1, "ann", joined_at + 15, "pref-2", False)

  // Close pref-1 cleanly, then deliver a delayed failure for pref-1: pref-2
  // must stay open!
  let assert records.Committed(d3, [_]) =
    records.apply_offer_outcome(
      member,
      d2,
      "ann",
      Some("pref-1"),
      "no_answer",
      None,
      True,
      joined_at + 10,
    )
  let assert records.Rejected(d4, "offer_already_closed") =
    records.apply_offer_outcome(
      member,
      d3,
      "ann",
      Some("pref-1"),
      "failed",
      Some("delayed"),
      False,
      joined_at + 20,
    )
  let p = records.passage(d4)
  assert p.offer
    == Some(records.Offered(
      agents: ["ann"],
      at: joined_at + 15,
      leg_prefix: Some("pref-2"),
      pickup: False,
    ))
}
