//// A supervisor's pickup: a waiting caller rung through to the supervisor's
//// own phone, from inside the dispatcher that holds the caller.
////
//// It is an offer like an agent's, made with the same machinery -- the
//// caller's actor rings the supervisor's phones on legs of their own, named
//// before they ring, while the caller hears their hold music, and bridges
//// the caller to the one that answers -- and held in `State.offers` like
//// one, which is what keeps every agent off the
//// caller while the supervisor's phone rings: the pass offers nobody a
//// caller who has an offer. `State.pickups` says which offers are a
//// supervisor's, and their replies come here instead of to `offers`.
////
//// What is different is what the replies mean, because the supervisor is
//// not an agent of the queue, or is one who did not take this caller from
//// it:
////
//// - The caller is settled when the call ends, as for an agent, and
////   `member_connected` goes to the exchange.
////   The record's `agent_id` is whoever answered and `picked_up` says it was
////   a pickup. No agent counter moves, no `agent_answered` or
////   `agent_wrapup` is published, no wrap-up starts, the login lamp is left
////   alone and no strategy is told anything.
//// - A supervisor who does not answer, is busy, rejects, or whose ring could
////   not start has missed nothing: no miss, no delay. The offer is dropped
////   and the caller is back to waiting, offered to the next agent free on
////   the pass that follows.
//// - A caller who hangs up while the supervisor's phone rings leaves, as
////   they do from an agent's ring.
////
//// The ring is not started unless the caller is waiting in the queue the
//// request named, is not being rung for already, and the supervisor is not
//// already ringing for or talking to a caller of this account. Every one of
//// those is answered to Crossbar, so that a `202` means the phone is ringing
//// and nothing else does.
////
//// A ring that starts is answered for only once the actor says what came of
//// it: `OfferRinging`, its originate out, is `Ringing`; a `Failed` before
//// that is `NotStarted` with the actor's reason -- the phones built to no
//// endpoint on the caller's call (`no_endpoints`: on do not disturb,
//// disabled, `exclude_from_queues`, or the caller's own), a caller not
//// waiting. An actor that ends without a word is `NotStarted` too, and a
//// caller who leaves first is `NotWaiting`. A ring that goes out after the
//// deadline the question came with has nobody to tell: it is called off at
//// once, which leaves the caller waiting as a supervisor who did not answer
//// does.

import callcenter/call/originate
import callcenter/closed
import callcenter/dispatcher/offers
import callcenter/dispatcher/publish
import callcenter/dispatcher/settings
import callcenter/dispatcher/state.{
  type Offer, type State, type Wait, Offer, Pickup, State, is_pickup_offer,
}
import callcenter/metrics
import callcenter/records
import callcenter/system
import callcenter/types.{
  type EndResult, type OfferId, type OfferReply, Answered, Busy, Completed,
  Ended, Failed, FailedBridge, OfferId, OfferNoAnswer, OfferRequest,
  OfferRinging, OfferSettings, Rejected,
}
import gleam/dict
import gleam/erlang/process.{type Pid, type Subject}
import gleam/erlang/reference
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kazoo/doc

/// How long the supervisor's phones ring before the caller goes back to
/// waiting for an agent.
pub const ring_timeout_s = 30

/// What Crossbar asks the dispatcher: ring these phones of the supervisor
/// for this caller.
pub type Request {
  Request(
    queue_id: String,
    call_id: String,
    /// Who answers: the supervisor's user id, or the owner of the device
    /// they named, or the device itself when nobody owns it. It is the
    /// `Agent-ID` the phones are rung with and the record's `agent_id`.
    supervisor_id: String,
    /// What the request named, `device` or `user`, and its id.
    target_type: String,
    target_id: String,
    /// The phones to ring: the device named, or every device the user
    /// owns that Crossbar found would ring.
    device_ids: List(String),
  )
}

/// What the dispatcher did about it.
pub type Answer {
  /// The supervisor's phones are ringing for the caller, for this long.
  Ringing(ring_timeout_s: Int)
  /// Nobody with that call id is waiting in that queue here.
  NotWaiting
  /// The caller is being rung for already: an agent's phone, or another
  /// supervisor's.
  BeingOffered
  /// The supervisor is ringing for, or talking to, another caller of the
  /// account already.
  SupervisorBusy
  /// The ring could not be started.
  NotStarted(reason: String)
  /// The question arrived after whoever asked had stopped waiting for the
  /// answer, and nothing was done.
  TooLate
}

// --- Starting --------------------------------------------------------------

/// Ring the supervisor for the caller, if the caller can be rung for, and
/// tell `done` what came of it: at once when nothing was started, and when
/// the offer has said so otherwise. `answer_by` is the monotonic millisecond
/// past which nobody is waiting for the answer.
pub fn start(
  state: State,
  request: Request,
  now: Int,
  answer_by: Int,
  done: Subject(Answer),
) -> State {
  let call_id = request.call_id
  let refuse = fn(answer) {
    process.send(done, answer)
    state
  }
  case dict.get(state.waiting, call_id) {
    Ok(wait) if wait.member.queue_id == request.queue_id ->
      case
        dict.has_key(state.offers, call_id),
        offers.in_offer(state, request.supervisor_id),
        request.device_ids
      {
        True, _, _ -> refuse(BeingOffered)
        _, True, _ -> refuse(SupervisorBusy)
        _, _, [] -> refuse(NotStarted("no_devices"))
        False, False, _devices ->
          ring(state, wait, request, now, answer_by, done)
      }
    _elsewhere -> refuse(NotWaiting)
  }
}

/// What `done` is told, from what the offer said: `Ok` with the ring's
/// timeout is ringing; `Error` is why not, and a caller who left is not
/// waiting.
fn teller(done: Subject(Answer)) -> fn(Result(Int, String)) -> Nil {
  fn(result) {
    process.send(done, case result {
      Ok(ring_timeout_s) -> Ringing(ring_timeout_s)
      Error(reason) if reason == not_waiting -> NotWaiting
      Error(reason) if reason == too_late -> TooLate
      Error(reason) -> NotStarted(reason)
    })
  }
}

/// Why nothing rang, when the caller left before the ring was out.
const not_waiting = "not_waiting"

/// Why nothing rang, when the caller's actor ended without a word.
pub const offer_down = "offer_down"

/// Why nothing rang, when the pickup cutoff expired in registry, actor or
/// publisher before the originate was sent.
pub const too_late = "too_late"

fn ring(
  state: State,
  wait: Wait,
  request: Request,
  now: Int,
  answer_by: Int,
  done: Subject(Answer),
) -> State {
  let member = wait.member
  let queue = settings.for_queue(state.config, member.queue_id)
  let id = OfferId(call_id: member.call_id, serial: reference.new())
  let asked =
    OfferRequest(
      member: member,
      id: id,
      agents: [request.supervisor_id],
      settings: OfferSettings(
        ring_timeout_s: ring_timeout_s,
        cid_prefix: queue.cid_prefix,
        record: queue.record,
        outbound_caller_id_name: queue.outbound_caller_id_name,
        outbound_caller_id_number: queue.outbound_caller_id_number,
        hold_media: queue.hold_media,
      ),
      reply_to: state.replies,
      devices: Some(request.device_ids),
      deadline_ms: Some(answer_by),
    )
  // Check the cutoff again immediately before starting the ring: reading the
  // queue settings above may have pushed us past the requester's deadline.
  case monotonic_ms() > answer_by {
    True -> {
      process.send(done, TooLate)
      state
    }
    False ->
      case state.start_offer(asked) |> result.map(offers.monitored) {
        Error(reason) if reason == too_late -> {
          process.send(done, TooLate)
          state
        }
        Error(reason) -> {
          system.log_error(
            "could not ring supervisor "
            <> request.supervisor_id
            <> " for call "
            <> member.call_id
            <> ": "
            <> reason,
          )
          process.send(done, NotStarted(reason))
          state
        }
        Ok(pid) -> {
          system.log(
            "ringing supervisor "
            <> request.supervisor_id
            <> " ("
            <> request.target_type
            <> " "
            <> request.target_id
            <> ") for call "
            <> member.call_id
            <> " in queue "
            <> member.queue_id,
          )
          records.pickup_offered(member, request.supervisor_id, now, id)
          let offer =
            Offer(
              id: id,
              queue_id: member.queue_id,
              member: member,
              agents: [request.supervisor_id],
              ringing: [request.supervisor_id],
              started_at: now,
              ceiling: now + ring_timeout_s + state.config.offer_grace_s,
              connected: None,
              pid: Some(pid),
              rung: False,
              called_off: False,
              leg_prefix: Some(originate.leg_prefix(id)),
              logins: dict.new(),
            )
          State(
            ..state,
            offers: dict.insert(state.offers, member.call_id, offer),
            busy: offers.hold(state, id, [request.supervisor_id]),
            pickups: dict.insert(
              state.pickups,
              member.call_id,
              Pickup(
                id: id,
                target_type: request.target_type,
                target_id: request.target_id,
                tell: Some(teller(done)),
                answer_by: answer_by,
              ),
            ),
          )
        }
      }
  }
}

/// Tell whoever asked for a pickup an explicit `Answer` once.
fn tell_answer(state: State, id: OfferId, answer: Answer) -> State {
  case dict.get(state.pickups, id.call_id) {
    Ok(Pickup(tell: Some(tell), ..) as pickup) if pickup.id == id -> {
      case answer {
        Ringing(timeout) -> tell(Ok(timeout))
        NotWaiting -> tell(Error(not_waiting))
        NotStarted(reason) -> tell(Error(reason))
        TooLate -> tell(Error(too_late))
        BeingOffered | SupervisorBusy -> tell(Error(too_late))
      }
      State(
        ..state,
        pickups: dict.insert(
          state.pickups,
          id.call_id,
          Pickup(..pickup, tell: None),
        ),
      )
    }
    _told_or_gone -> state
  }
}

/// Tell whoever asked for a pickup what came of it, once: nothing when they
/// have been told already, or the pickup is gone.
fn tell(state: State, id: OfferId, result: Result(Int, String)) -> State {
  case dict.get(state.pickups, id.call_id) {
    Ok(Pickup(tell: Some(tell), ..) as pickup) if pickup.id == id -> {
      tell(result)
      State(
        ..state,
        pickups: dict.insert(
          state.pickups,
          id.call_id,
          Pickup(..pickup, tell: None),
        ),
      )
    }
    _told_or_gone -> state
  }
}

/// The offer says its bridge is out. Whoever asked is told the phones are
/// ringing -- unless the deadline they asked with has passed, when nobody is
/// listening and Crossbar has answered that nothing rang. That is the
/// `True`: the ring is to be called off, and ends as a supervisor's who did
/// not answer.
fn out(state: State, offer: Offer) -> #(State, Bool) {
  case dict.get(state.pickups, offer.member.call_id) {
    Ok(Pickup(tell: Some(_), answer_by: answer_by, ..) as pickup)
      if pickup.id == offer.id
    ->
      case monotonic_ms() > answer_by {
        False -> #(tell(state, offer.id, Ok(ring_timeout_s)), False)
        True -> {
          system.log_error(
            "the pickup of call "
            <> offer.member.call_id
            <> " was out after its requester stopped waiting: calling it off",
          )
          #(tell_nobody(state, offer.id), True)
        }
      }
    _told_or_gone -> #(state, False)
  }
}

/// Forget whoever asked without telling them: they stopped waiting.
fn tell_nobody(state: State, id: OfferId) -> State {
  case dict.get(state.pickups, id.call_id) {
    Ok(pickup) if pickup.id == id ->
      State(
        ..state,
        pickups: dict.insert(
          state.pickups,
          id.call_id,
          Pickup(..pickup, tell: None),
        ),
      )
    _gone -> state
  }
}

@external(erlang, "callcenter_ffi", "monotonic_ms")
fn monotonic_ms() -> Int

// --- Which offers are pickups -----------------------------------------------

/// Whether a reply naming this offer is a pickup's.
pub fn holds(state: State, id: OfferId) -> Bool {
  is_pickup_offer(state, id)
}

/// Whether an offer this dispatcher holds is a pickup.
pub fn is_pickup(state: State, offer: Offer) -> Bool {
  holds(state, offer.id)
}

/// Make an offer this dispatcher holds a pickup: one that a node that died
/// left ringing or answered, which `dispatcher/arrival` took over from the
/// caller's record. Its replies come here from now on, so it ends as a
/// pickup and not as an agent's queue call. Who asked for it went with that
/// node, so the target is only the supervisor it names.
pub fn adopt(state: State, offer: Offer) -> State {
  State(
    ..state,
    pickups: dict.insert(
      state.pickups,
      offer.member.call_id,
      // Nobody here asked for it, so nobody waits to be told how it went
      // and no deadline applies to its ring.
      Pickup(
        id: offer.id,
        target_type: "",
        target_id: supervisor_of(offer),
        tell: None,
        answer_by: 0,
      ),
    ),
  )
}

/// Forget the pickups whose offer has gone some other way: the caller left
/// and `offers` gave the ring up, or the queue was deleted. Whoever is still
/// waiting to hear about one hears that the caller is not waiting.
pub fn prune(state: State) -> State {
  let #(kept, gone) =
    dict.to_list(state.pickups)
    |> list.partition(fn(entry) {
      let #(call_id, pickup) = entry
      case dict.get(state.offers, call_id) {
        Ok(offer) -> offer.id == pickup.id
        Error(Nil) -> False
      }
    })
  list.each(gone, fn(entry) {
    case entry.1.tell {
      Some(tell) -> tell(Error(not_waiting))
      None -> Nil
    }
  })
  State(..state, pickups: dict.from_list(kept))
}

// --- Replies ---------------------------------------------------------------

/// What the caller's actor said about a pickup. A reply to a pickup this
/// dispatcher no longer holds is dropped, as `offers.replied` drops one.
pub fn replied(state: State, id: OfferId, reply: OfferReply) -> State {
  case dict.get(state.offers, id.call_id) {
    Ok(offer) if offer.id == id ->
      case reply {
        OfferRinging(_supervisor) -> {
          let #(state, late) = out(state, offer)
          rung(state, offer, late)
        }
        // An answer to a ring this dispatcher has called off stands, as for
        // an agent's (`offers.replied`): the actor bridged the caller before
        // the call-off reached it.
        Answered(_named, agent_call_id, at) ->
          tell(state, id, Ok(ring_timeout_s))
          |> answered(offer, agent_call_id, at)
        // A ring called off ends in whatever the switch says a cancelled
        // bridge ends in, an end included when it crossed an answer.
        Ended(_result, _at) if offer.called_off && offer.connected == None ->
          unanswered(state, offer, "cancelled")
        OfferNoAnswer(_) ->
          tell(state, id, Error("no_answer"))
          |> unanswered(offer, "no_answer")
        Busy(_) -> tell(state, id, Error("busy")) |> unanswered(offer, "busy")
        Rejected(_) ->
          tell(state, id, Error("reject")) |> unanswered(offer, "reject")
        Failed(reason) if reason == too_late -> {
          system.log_error(
            "the pickup of call "
            <> id.call_id
            <> " expired before originating: clearing reservation",
          )
          // Preserve `TooLate` for the requester while settling the recorded
          // supervisor offer and closing any superseded passage so recovery
          // never sees an open supervisor offer.
          tell_answer(state, id, TooLate)
          |> failed(offer, reason)
        }
        Failed(reason) -> {
          system.log_error(
            "the pickup of call " <> id.call_id <> " failed: " <> reason,
          )
          tell(state, id, Error(reason)) |> failed(offer, reason)
        }
        Ended(result, at) -> ended(state, offer, result, at)
        // Routed to `arrival.present` before a pickup's replies are.
        types.Present(_) -> state
      }
    _gone -> {
      system.log_debug(
        "dropping a reply to a pickup of call "
        <> id.call_id
        <> " that is not held: "
        <> string.inspect(reply),
      )
      state
    }
  }
}

/// The ring is out. Whoever watches the call hears that somebody is ringing
/// for the caller, as for an agent. One out after its requester stopped
/// waiting (`late`) is called off now, as a release calls one off.
fn rung(state: State, offer: Offer, late: Bool) -> State {
  let ringing = Offer(..offer, rung: True)
  let state =
    State(
      ..state,
      offers: dict.insert(state.offers, offer.member.call_id, ringing),
    )
  case offer.called_off, offer.rung, late {
    True, _, _ -> state
    False, _, True -> offers.call_off_once(state, ringing)
    False, _, False -> {
      publish.call_for(
        state.config.fresh,
        state.config.account_id,
        "member_offer",
        offer.member,
        [
          #("Agent-IDs", doc.List(list.map(offer.agents, doc.String))),
          #("Offer-Timeout", doc.Int(ring_timeout_s)),
        ],
      )
      state
    }
  }
}

/// The supervisor has the caller. Nothing an agent's answer counts is
/// counted, and the member is settled when the call ends, as an agent's
/// is.
fn answered(
  state: State,
  offer: Offer,
  agent_call_id: String,
  at: Int,
) -> State {
  let member = offer.member
  let supervisor = supervisor_of(offer)
  // The delivery the shard holds now, which a caller delivered again while
  // the supervisor's phone rang has replaced, kept for the end; the records
  // stay the offer's.
  let delivery = offers.held(state, member).delivery
  records.picked_up_for(member, supervisor, agent_call_id, offer.leg_prefix, at)
  offers.close_if_superseded(state, offer, answered: True)
  let base_conn = [
    #("Agent-ID", doc.String(supervisor)),
    #("Agent-Call-ID", doc.String(agent_call_id)),
    #("Answered-Timestamp", doc.Int(at)),
    #("Timestamp-Ms", doc.Int(metrics.wall_ms())),
  ]
  let conn_fields = case offer.leg_prefix {
    Some(prefix) if prefix != "" -> [
      #("Offer-ID", doc.String(prefix)),
      ..base_conn
    ]
    _ -> base_conn
  }
  publish.call_for(
    state.config.fresh,
    state.config.account_id,
    "member_connected",
    member,
    conn_fields,
  )
  system.log(
    "supervisor " <> supervisor <> " picked up call " <> member.call_id,
  )
  State(
    ..state,
    waiting: dict.delete(state.waiting, member.call_id),
    offers: dict.insert(
      state.offers,
      member.call_id,
      Offer(
        ..offer,
        member: types.Member(..member, delivery: delivery),
        ringing: [],
        connected: Some(#(supervisor, agent_call_id, at)),
      ),
    ),
  )
}

/// The supervisor's phone came back without them: the caller is waiting as
/// they were, and nobody missed anything.
fn unanswered(state: State, offer: Offer, outcome: String) -> State {
  records.offer_outcome_for(
    offer.member,
    supervisor_of(offer),
    offer.leg_prefix,
    outcome,
    False,
    state.config.now(),
  )
  offers.close_if_superseded(state, offer, answered: False)
  forget(state, offer)
}

/// The supervisor's phone never rang, or its ring broke: the same, with the
/// offer `failed` and why, as an agent's is.
fn failed(state: State, offer: Offer, reason: String) -> State {
  records.offer_failed_for(
    offer.member,
    supervisor_of(offer),
    offer.leg_prefix,
    reason,
  )
  offers.close_if_superseded(state, offer, answered: False)
  forget(state, offer)
}

/// The picked-up call is over: the record closed and `member_result`
/// published, with no agent counters and no wrap-up.
fn ended(state: State, offer: Offer, result: EndResult, at: Int) -> State {
  let member = offer.member
  state.config.settle(member)
  case offer.connected {
    Some(#(supervisor, agent_call_id, answered_at)) ->
      records.ended_connected(
        member,
        result,
        at,
        supervisor,
        agent_call_id,
        offer.leg_prefix,
        answered_at,
        None,
      )
    None -> records.ended_unconnected(member, result, at)
  }
  closed.note(member, result, at)
  publish.call_for(
    state.config.fresh,
    state.config.account_id,
    "member_result",
    member,
    [
      #("Result", doc.String(records.result_to_string(result))),
      #("Ended-Timestamp", doc.Int(at)),
      #("Timestamp-Ms", doc.Int(metrics.wall_ms())),
      #("Agent-ID", doc.String(supervisor_of(offer))),
    ],
  )
  forget(state, offer)
}

/// The pickup is over, one way or another: out of the offers, the
/// supervisor free, and not a pickup any more.
fn forget(state: State, offer: Offer) -> State {
  let call_id = offer.member.call_id
  let supervisor = supervisor_of(offer)
  // Whoever asked has been told by now on every way here but a ring the
  // supervisor's release let go before it was out.
  let state = tell(state, offer.id, Error("called_off"))
  State(
    ..state,
    offers: dict.delete(state.offers, call_id),
    busy: offers.release(state, offer.id, [supervisor]),
    pickups: dict.delete(state.pickups, call_id),
  )
}

fn supervisor_of(offer: Offer) -> String {
  case offer.agents {
    [supervisor, ..] -> supervisor
    [] -> ""
  }
}

// --- A pickup nobody is answering for --------------------------------------

/// A pickup's actor has ended. Nothing when no pickup was held under it,
/// which is for `offers.down`.
pub fn down(state: State, pid: Pid, reason: String) -> Result(State, Nil) {
  case
    dict.values(state.offers)
    |> list.find(fn(offer) { offer.pid == Some(pid) && is_pickup(state, offer) })
  {
    Error(Nil) -> Error(Nil)
    Ok(offer) -> {
      system.log_error(
        "the pickup of call "
        <> offer.member.call_id
        <> " by "
        <> supervisor_of(offer)
        <> " ended without a reply: "
        <> reason,
      )
      tell(state, offer.id, Error(offer_down))
      |> closed_unwatched(offer, state.config.now())
      |> Ok
    }
  }
}

/// A pickup whose actor is gone without its last word, found by the tick
/// past its ceiling: what `down` does, for the one whose monitor was lost.
pub fn expired(state: State, offer: Offer, now: Int) -> State {
  system.log_error(
    "the pickup of call "
    <> offer.member.call_id
    <> " by "
    <> supervisor_of(offer)
    <> " has nothing watching it: closing it",
  )
  tell(state, offer.id, Error(offer_down))
  |> closed_unwatched(offer, now)
}

/// Before an answer the ring still going is called off, once, and the
/// caller waits on; after one the call is closed as one whose end was lost.
fn closed_unwatched(state: State, offer: Offer, now: Int) -> State {
  case offer.connected {
    None -> failed(state, offer, offer_down)
    Some(_answered) -> ended(state, offer, FailedBridge, now)
  }
}

/// `release_agent` for a supervisor whose pickup this dispatcher holds: a
/// ring still going is called off as an agent's is (`offers.call_off_once`)
/// and held until the actor says it is over, one with
/// nothing left to say is dropped, and a call is ended. Nothing when the
/// agent is in no pickup, which is for `offers.release_agent`.
pub fn release(state: State, agent_id: String) -> Result(State, Nil) {
  case offers.offer_of(state, agent_id) {
    Ok(offer) ->
      case is_pickup(state, offer) {
        False -> Error(Nil)
        True ->
          Ok(case offer.connected, running(offer) {
            None, True -> offers.call_off_once(state, offer)
            None, False -> unanswered(state, offer, "cancelled")
            Some(_), _ -> ended(state, offer, Completed, state.config.now())
          })
      }
    Error(Nil) -> Error(Nil)
  }
}

fn running(offer: Offer) -> Bool {
  case offer.pid {
    Some(pid) -> process.is_alive(pid)
    None -> False
  }
}
