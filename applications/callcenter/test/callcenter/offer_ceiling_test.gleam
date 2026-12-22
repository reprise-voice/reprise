//// The ceiling on an offer against the monitor on its process: an offer
//// whose process crashed is closed as a crash whichever the dispatcher
//// hears first.

import callcenter/dispatcher
import callcenter/records
import callcenter/types.{Answered, Completed, Ended, OfferRinging}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Pid}
import gleam/list
import kazoo/doc
import support/cluster
import support/fake_activity
import support/fake_calls
import support/fake_offer

/// Ann alone, stood down after one miss into `logged_out`, so that "was she
/// charged a miss" is a question her document answers.
fn strict() -> cluster.Cluster {
  let c =
    cluster.new(
      [
        #(
          "support",
          doc.object([
            #("pvt_type", doc.String("queue")),
            #("name", doc.String("Support")),
            #("strategy", doc.String("longest_idle")),
            #("agent_ring_timeout", doc.Int(20)),
            #("agent_no_answer_status", doc.String("logged_out")),
            #("agents", doc.List([doc.object([#("id", doc.String("ann"))])])),
          ]),
        ),
      ],
      [
        #(
          "ann",
          doc.object([
            #("pvt_type", doc.String("user")),
            #("call_center", doc.object([#("max_no_answer", doc.Int(1))])),
          ]),
        ),
      ],
    )
  cluster.agent_is(c, "ann", "available")
  c
}

/// The caller's actor crashes with its ring out, past its ceiling, and the
/// tick is handled before the monitor's word for it. The tick closes it as
/// the monitor would: a failure, and Ann is not charged a miss for it. There
/// is no actor left to call the ring off. The monitor's word, heard after,
/// finds nothing to do.
pub fn a_crashed_offer_past_its_ceiling_is_a_crash_and_not_a_miss_test() {
  let c = strict()
  cluster.arrive(c, "call-one", "support", 0, 0)
  cluster.reply(c, "call-one", OfferRinging(["ann"]))
  // Twenty seconds of ring timeout plus five of grace.
  cluster.at(c, 26)

  let assert Ok(pid) = process.subject_owner(c.dispatcher)
  let _ = suspend(pid)
  process.send(c.dispatcher, dispatcher.Tick)
  // Dead now, and its `Down` is queued behind the tick.
  fake_offer.died(c.offers)
  let _ = resume(pid)
  cluster.sync(c)

  assert cluster.called_off(c) == []
  assert cluster.availability_becomes(c, "ann", "logged_out") == "available"
  assert cluster.waiting(c) == ["call-one"]
  assert cluster.alive(c)
}

@external(erlang, "sys", "suspend")
fn suspend(pid: Pid) -> Dynamic

@external(erlang, "sys", "resume")
fn resume(pid: Pid) -> Dynamic

/// A tick can be ahead of the final reply in the mailbox even when the
/// actor that sent the reply has already exited.
pub fn a_queued_tick_cannot_overtake_the_terminal_reply_test() {
  let c = strict()
  let member = cluster.member("queued", "support", 0, cluster.start_of_time)
  cluster.writing_records(c, fn() {
    cluster.arrive_as(c, member)
    cluster.reply(
      c,
      "queued",
      Answered("ann", "leg", cluster.start_of_time + 1),
    )
    let assert Ok(pid) = process.subject_owner(c.dispatcher)
    let _ = suspend(pid)
    process.send(c.dispatcher, dispatcher.Tick)
    fake_offer.reply_last(c.offers, Ended(Completed, cluster.start_of_time + 9))
    fake_offer.finished(c.offers)
    let _ = resume(pid)
    cluster.sync(c)
  })
  assert cluster.settled(c) == ["queued"]
  let assert Ok(saved) = cluster.stored_record(c, 0, records.passage_id(member))
  assert doc.get_string(saved, ["result"]) == Ok("completed")
}

pub fn queued_activity_changes_share_one_pass_before_a_read_test() {
  let c = strict()
  let assert Ok(pid) = process.subject_owner(c.dispatcher)
  let _ = suspend(pid)
  let before = fake_activity.reads(c.activity)
  list.each(list.repeat(Nil, 50), fn(_) {
    process.send(c.dispatcher, dispatcher.Changed)
  })
  let _ = resume(pid)
  cluster.sync(c)
  // One pass and the read for Report.
  assert fake_activity.reads(c.activity) == before + 2
}

pub fn a_failed_join_retries_on_the_tick_without_phantom_offers_test() {
  let c = strict()
  fake_calls.refusing_joins(c.calls)
  cluster.arrive(c, "lost", "support", 0, 0)
  cluster.changed(c)
  cluster.changed(c)
  assert cluster.joined(c) == [#("lost", False)]
  assert fake_offer.count(c.offers) == 0
  cluster.tick(c)
  assert cluster.joined(c) == [#("lost", False), #("lost", True)]
  assert cluster.waiting(c) == ["lost"]
  assert fake_offer.count(c.offers) == 0
}
