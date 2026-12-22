//// A caller reaching the dispatcher: a first delivery off the member queue,
//// a redelivery of one the node that was dispatching for them did not live
//// to finish, or an answered call the sweep found nobody holding.
////
//// Every caller taken in is told to their actor (`config.calls.join`), the
//// one process that commands them. A caller this dispatcher did not see
//// join -- the broker handed them out before, their actor ended, or the
//// dispatcher before this one did -- joins it `resumed`, and nobody is rung
//// for them until the actor has found out where they stand and said so
//// (`present`): waiting, phones already ringing for them, already through
//// to an agent, or not the queue's any more. What the actor finds going on
//// is taken on here as an offer like any other, under the id it names. An
//// answered call the sweep found nobody holding is adopted by the caller's
//// actor instead (`config.calls.adopt`), which watches it to its end.

import callcenter/activity
import callcenter/call/talk
import callcenter/closed
import callcenter/dispatcher/offers
import callcenter/dispatcher/pickup
import callcenter/dispatcher/state.{
  type Offer, type State, type Wait, Offer, State, Wait,
}
import callcenter/metrics
import callcenter/presence
import callcenter/records
import callcenter/system
import callcenter/types.{
  type Member, type OfferId, type Presence, Completed, Ended, Member, OfferId,
  Transfer,
}
import gleam/bool
import gleam/dict
import gleam/erlang/process.{type Pid}
import gleam/erlang/reference
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kazoo/listener

// --- Arrivals --------------------------------------------------------------

/// A caller came off the member queue.
pub fn arrived(state: State, member: Member) -> State {
  recovering(state, member, False)
}

/// A caller came off the member queue, or was handed on from a dispatcher of
/// this node that ended without being asked to (`recovered`). Either kind
/// that this dispatcher did not see join -- the second, or a redelivery --
/// joins their actor `resumed`: whatever was going on for them is still
/// going on, and the actor finds out what before anybody is rung.
pub fn recovering(state: State, member: Member, recovered: Bool) -> State {
  let resumed = recovered || listener.redelivered(member.delivery)
  // A caller joining again was handed back from any queue they were on
  // their way out of: that departure is over, and its actor settles it as
  // it begins the new passage.
  let state =
    State(..state, departing: dict.delete(state.departing, member.call_id))
  case
    dict.get(state.waiting, member.call_id),
    dict.get(state.offers, member.call_id)
  {
    // The member of a call the sweep adopted before it arrived: a node
    // taking a shard over meets the member redelivered and the shard's open
    // records at once, in either order. The adopting actor watches the call;
    // the offer takes the member's delivery, which is what its end settles.
    Error(Nil), Ok(offer) ->
      case records.same_passage(offer.member, member) {
        True -> {
          system.log(
            "call "
            <> member.call_id
            <> " arrived after the sweep adopted its call: watched as adopted",
          )
          State(
            ..state,
            offers: dict.insert(
              state.offers,
              member.call_id,
              Offer(..offer, member: member),
            ),
          )
        }
        False -> arriving(state, member, resumed)
      }
    _, _ -> arriving(state, member, resumed)
  }
}

/// A caller arriving who is not the member of a call the sweep adopted.
fn arriving(state: State, member: Member, resumed: Bool) -> State {
  case dict.get(state.waiting, member.call_id) {
    // A redelivery of somebody already here, or the same caller entering
    // the same queue again -- their callflow run again elsewhere: keep the
    // place, take the new delivery, and do not count the arrival twice. The
    // place is the older of the two joins, so that a re-entry does not put
    // the caller behind everybody who came after them, and with the older
    // join the re-entry stays the passage it continues: its document goes
    // on being the one written to. A caller now in another queue is a new
    // passage, and so is one a timeout or exit branch sent straight back
    // into this one (`kept_place`).
    Ok(wait) -> {
      let kept = kept_place(wait, member)
      let state = superseded(state, wait.member, kept)
      let wait = case records.same_passage(wait.member, kept) {
        // The passage goes on under the re-entry's handoff and control
        // queue, as the caller's actor has it: the record says so too, for
        // a node that has only the record to go by (`records.rejoined`).
        True -> {
          records.rejoined(kept)
          Wait(..wait, member: kept)
        }
        // A new passage has been told nothing of where it stands yet, and
        // is told on the next pass whether or not the number is the one the
        // passage before it was told.
        False -> Wait(..wait, member: kept, position: 0, announced_at: 0)
      }
      State(..state, waiting: dict.insert(state.waiting, member.call_id, wait))
      |> join(kept, resumed)
    }
    Error(_) -> {
      records.joined(member)
      State(
        ..state,
        waiting: dict.insert(
          state.waiting,
          member.call_id,
          Wait(member: member, position: 0, announced_at: 0, tried: []),
        ),
        eligible_us: case resumed {
          True -> dict.delete(state.eligible_us, member.call_id)
          False ->
            dict.insert(
              state.eligible_us,
              member.call_id,
              metrics.monotonic_us(),
            )
        },
      )
      |> join(member, resumed)
    }
  }
}

/// How long a caller handed over waits for their actor to say where they
/// stand before they are rung like anybody else. It has to outlast the
/// actor's tries at its survey, which take up to 64 seconds when no try
/// hears back (`core.recover_attempts` of `core.recover_ms` each): rung
/// before that, an actor still asking answers that the caller is not
/// waiting, and agents are offered a caller who may be talking already.
pub const present_wait_s = 70

/// Tell the caller's actor they joined, and watch it while they wait. An
/// actor that cannot be started is a caller nothing commands: logged, and
/// retried on a tick, without trying to offer through a missing actor.
///
/// A caller handed over is rung for by nobody until the actor says where
/// they stand, unless this dispatcher holds an offer for them already: the
/// same member delivered again, whose actor says what this dispatcher
/// knows.
fn join(state: State, member: Member, resumed: Bool) -> State {
  case state.config.calls.join(member, resumed, state.replies) {
    Ok(pid) -> {
      let _monitor = process.monitor(pid)
      let state =
        State(..state, actors: dict.insert(state.actors, member.call_id, pid))
      case resumed && !dict.has_key(state.offers, member.call_id) {
        False -> state
        True ->
          State(
            ..state,
            presenting: dict.insert(
              state.presenting,
              member.call_id,
              state.config.now() + present_wait_s,
            ),
          )
      }
    }
    Error(reason) -> {
      system.log_error(
        "call "
        <> member.call_id
        <> " joined queue "
        <> member.queue_id
        <> " with nothing to command it: "
        <> reason,
      )
      state
    }
  }
}

/// A failed join has no monitor to trigger recovery. Retry once per tick
/// and wait for the recovery survey before sending any new offer. A caller
/// who already said they left waits for the shard to settle their member.
pub fn retry_joins(state: State) -> State {
  dict.fold(state.waiting, state, fn(state, id, wait) {
    case
      dict.has_key(state.actors, id)
      || dict.has_key(state.presenting, id)
      || dict.has_key(state.offers, id)
    {
      True -> state
      False -> join(state, wait.member, True)
    }
  })
}

/// A caller's actor has ended. A caller still waiting is joined to a new
/// one, as a caller handed out again is: the one that ended may have
/// finished the passage before just as the member of this one reached it,
/// or crashed, and either way nothing commands the caller now. An actor
/// that said its caller left this passage was let go of then (`left`), and
/// its end joins nobody.
///
/// A caller on their way out whose actor `crashed` is joined to a new one
/// too, which finds them on their way out and hands them back
/// (`call/recovery`'s `Departing`): their member is still held, and nothing
/// else would ever hand them back. One whose actor ended as it should is
/// forgotten: it handed them back. An actor shut down with the shard's
/// calls is `actor_shut_down`'s.
pub fn actor_down(state: State, pid: Pid, crashed: Bool) -> State {
  let leaving =
    dict.to_list(state.departing)
    |> list.filter(fn(entry) { entry.1.1 == pid })
  let state =
    State(
      ..state,
      departing: dict.drop(
        state.departing,
        list.map(leaving, fn(entry) { entry.0 }),
      ),
    )
  let state = case crashed {
    False -> state
    True ->
      list.fold(leaving, state, fn(state, entry) {
        let #(member, _pid) = entry.1
        hand_back(state, member)
      })
  }
  let gone =
    dict.to_list(state.actors)
    |> list.filter(fn(entry) { entry.1 == pid })
    |> list.map(fn(entry) { entry.0 })
  let state =
    State(
      ..state,
      actors: dict.drop(state.actors, gone),
      presenting: dict.drop(state.presenting, gone),
    )
  list.fold(gone, state, fn(state, call_id) {
    case dict.get(state.waiting, call_id) {
      Ok(wait) -> {
        system.log(
          "the actor of call "
          <> call_id
          <> " ended while the caller waits: joining them to a new one",
        )
        join(state, wait.member, True)
      }
      Error(Nil) -> state
    }
  })
}

/// A caller's actor was shut down with its shard's calls. The calls end
/// only with the shard's whole tree, so this dispatcher is ending too, and
/// the caller's member goes back to the broker for whoever takes the shard
/// next. The actor is forgotten and the caller is joined to nothing: the
/// registry a new actor would be had from has gone already, and saying so
/// at error for every caller waiting, each time a shard was let go, was
/// noise in a log somebody reads when the broker has just restarted.
pub fn actor_shut_down(state: State, pid: Pid) -> State {
  State(
    ..state,
    departing: dict.filter(state.departing, fn(_call_id, leaving) {
      leaving.1 != pid
    }),
    actors: dict.filter(state.actors, fn(_call_id, actor) { actor != pid }),
  )
}

/// A caller on their way out whose actor crashed, joined to a new actor to
/// hand them back: it finds out where they stand and, finding them leaving,
/// finishes their departure. Watched as the one before was.
fn hand_back(state: State, member: Member) -> State {
  case state.config.calls.join(member, True, state.replies) {
    Ok(pid) -> {
      system.log(
        "the actor of call "
        <> member.call_id
        <> " ended while the caller was on their way out of queue "
        <> member.queue_id
        <> ": joining them to a new one to hand them back",
      )
      let _monitor = process.monitor(pid)
      State(
        ..state,
        departing: dict.insert(state.departing, member.call_id, #(member, pid)),
      )
    }
    Error(reason) -> {
      system.log_error(
        "call "
        <> member.call_id
        <> " is on its way out of queue "
        <> member.queue_id
        <> " with nothing to hand it back: "
        <> reason,
      )
      state
    }
  }
}

/// A member for a caller already waiting here that is not the same passage:
/// they moved on to another queue before the cancel of the first reached
/// this node, which the shard then drops as being about an earlier passage.
/// A caller who joined the same queue anew -- the callflow run again, plan
/// 4.4 -- is not one of these: `kept_place` gives them the older join, which
/// is the passage they are continuing. The new passage gets a document of
/// its own, and the one it
/// replaces is closed as a transfer so that it does not stay open for ever
/// -- unless an offer made for it is still in flight, in which case that
/// offer's outcome is written to it as usual and the offer's end closes
/// whichever of the two passages is left over: the old one if nobody
/// answered, the new one if an agent did (`offers.superseded_passage`).
///
fn superseded(state: State, was: Member, member: Member) -> State {
  case records.same_passage(was, member) {
    True -> state
    False -> {
      records.joined(member)
      // Only an offer of the passage being replaced writes to it and closes
      // it when it ends (`offers.close_if_superseded`). One of a passage
      // before that has its own to close, and this one would be left open.
      let in_flight = case dict.get(state.offers, member.call_id) {
        Ok(offer) -> records.same_passage(offer.member, was)
        Error(Nil) -> False
      }
      case in_flight {
        True -> Nil
        False -> records.cancelled(was, Transfer, state.config.now())
      }
      state
    }
  }
}

/// The new member of a caller already waiting, with the older join when it
/// is the same passage going on. A different queue is a different place in
/// line, and its join is the new one; `time_base_score: system` still keeps
/// the caller's age there, through the channel's `Queue-System-Joined`.
///
/// The same queue is the same passage going on when the callflow was run
/// again somewhere else: a caller resumed on another callflow node after
/// theirs died, which routes them into the queue they were in. It is not
/// when a timeout or exit branch sent the caller straight back into the
/// queue and the new member got here before the caller's actor said they
/// left the passage before: the same callflow node sent it, joined later.
/// That caller is a new passage and keeps the new join.
fn kept_place(held: Wait, arriving: Member) -> Member {
  case
    held.member.queue_id == arriving.queue_id && !looped_back(held, arriving)
  {
    True ->
      Member(..arriving, joined: int.min(held.member.joined, arriving.joined))
    False -> arriving
  }
}

/// Whether a member for the queue a caller is already waiting in is them
/// sent back into it by their own callflow, on the node that ran the
/// passage held: joined later, from the same callflow node. A node that
/// says nothing is not taken for the same one.
///
/// Nor is a redelivery: a message the broker has handed out before is one
/// this dispatcher has had already, and a loop-back is a member its action
/// has just published.
fn looped_back(held: Wait, arriving: Member) -> Bool {
  !listener.redelivered(arriving.delivery)
  && arriving.callflow_node != ""
  && arriving.callflow_node == held.member.callflow_node
  && arriving.joined > held.member.joined
}

// --- Where a caller handed over stands --------------------------------------

/// The caller's actor says where a caller this dispatcher was handed
/// without seeing them join stands, and the offer `id` is what anything it
/// found going on is held under from now on.
///
/// Only a caller still waiting for that word is anything to it: one who
/// has left, or whom this dispatcher already knows the state of, is left as
/// it is. What it says is taken on as the dispatcher that died would have
/// held it:
///
/// - **waiting**: the caller is rung like anybody else from now on;
/// - **ringing**: the agents are held until the ring's ceiling, under the
///   actor's offer, which says how the ring went as any offer's does; a
///   supervisor's pickup is held as the pickup it is;
/// - **connected**: the call is adopted, as a call the sweep found is
///   (`adopt`), and its end is heard from the actor;
/// - **over**: the passage was closed, or the caller was on their way out,
///   and all that is left is to settle their member.
///
/// Nothing is written and nothing is published for a ring or a call taken
/// on: the node that made them wrote and published them.
pub fn present(state: State, id: OfferId, presence: Presence) -> State {
  let call_id = id.call_id
  case
    presence,
    dict.get(state.presenting, call_id),
    dict.get(state.waiting, call_id),
    dict.get(state.actors, call_id)
  {
    types.PresentLeft(handoff_id), _, Ok(wait), Ok(_pid) ->
      left(state, wait.member, handoff_id)
    types.PresentLeft(_), _, _, _ -> state
    _, Ok(_), Ok(wait), Ok(pid) -> {
      let state =
        State(..state, presenting: dict.delete(state.presenting, call_id))
      presented(state, wait.member, id, pid, presence)
    }
    _, _, _, _ -> state
  }
}

/// A caller's actor says they have left the queue without an agent, and
/// is about to end. The shard settles their member and says so too
/// (`offers.leave`), and that is when they are taken out of the queue and
/// their document closed; all that is done here is to let go of the actor.
///
/// Its end used to arrive with the caller still waiting here, the shard's
/// word being a hop behind, and was taken for a caller nothing commanded:
/// they were joined to a new actor, which asked the switches and the
/// datastore about a caller who had gone, found them gone, and had the
/// shard cancel a member it no longer held. Nobody is rung for them
/// meanwhile, as for any caller whose standing is not known.
///
/// Only for the passage waiting here. The actor may be finishing an
/// earlier one just as this one's member reaches it, and that caller is
/// joined to a new actor when it ends (`actor_down`).
fn left(state: State, member: Member, handoff_id: String) -> State {
  case member.handoff_id == handoff_id {
    False -> state
    True ->
      State(
        ..state,
        actors: dict.delete(state.actors, member.call_id),
        presenting: dict.insert(
          state.presenting,
          member.call_id,
          state.config.now() + present_wait_s,
        ),
      )
  }
}

fn presented(
  state: State,
  member: Member,
  id: OfferId,
  pid: Pid,
  presence: Presence,
) -> State {
  case presence {
    // `present` takes these before a caller is presented.
    types.PresentWaiting | types.PresentLeft(_) -> state
    types.PresentRinging(agents, ceiling, is_pickup, leg_prefix) ->
      ringing_elsewhere(
        state,
        member,
        id,
        pid,
        agents,
        ceiling,
        is_pickup,
        leg_prefix,
      )
    types.PresentConnected(agent_id, leg, at, is_pickup) ->
      watched(state, member, id, agent_id, leg, at, pid, is_pickup)
    types.PresentLeaving -> {
      system.log(
        "call "
        <> member.call_id
        <> " in queue "
        <> member.queue_id
        <> " was handed over on its way out of the queue: its actor hands it"
        <> " back",
      )
      State(
        ..state,
        waiting: dict.delete(state.waiting, member.call_id),
        actors: dict.delete(state.actors, member.call_id),
        departing: dict.insert(state.departing, member.call_id, #(member, pid)),
      )
    }
    types.PresentOver -> {
      system.log(
        "call "
        <> member.call_id
        <> " in queue "
        <> member.queue_id
        <> " was handed over after the queue was done with it: settling it",
      )
      state.config.settle(member)
      State(
        ..state,
        waiting: dict.delete(state.waiting, member.call_id),
        actors: dict.delete(state.actors, member.call_id),
      )
    }
  }
}

/// A ring the caller's actor found going on, taken on as this dispatcher's
/// offer: its agents are held until its ceiling, as the offer that rang
/// them would have held them, and nobody else is offered them meanwhile.
fn ringing_elsewhere(
  state: State,
  member: Member,
  id: OfferId,
  pid: Pid,
  agents: List(String),
  ceiling: Int,
  is_pickup: Bool,
  leg_prefix: Option(String),
) -> State {
  let now = state.config.now()
  system.log(
    "call "
    <> member.call_id
    <> " was being offered to "
    <> string.join(agents, ", ")
    <> " when it was handed over: holding them until "
    <> int.to_string(ceiling)
    <> " and hearing the ring out",
  )
  case is_pickup {
    True -> Nil
    False ->
      list.each(agents, fn(agent_id) {
        activity.set_offering(
          state.config.account_id,
          agent_id,
          int.max(ceiling - now, 1),
        )
      })
  }
  let offer =
    Offer(
      id: id,
      queue_id: member.queue_id,
      member: member,
      agents: agents,
      ringing: agents,
      started_at: now,
      ceiling: ceiling,
      connected: None,
      pid: Some(pid),
      rung: True,
      called_off: False,
      leg_prefix: leg_prefix,
      logins: dict.new(),
    )
  State(
    ..state,
    offers: dict.insert(state.offers, member.call_id, offer),
    busy: offers.hold(state, id, agents),
  )
  |> as_pickup(offer, is_pickup)
}

/// A call the caller's actor found connected, taken on as this dispatcher's:
/// the offer that answered it is the actor's, and so is the word of its
/// end. The agent's login lamp is this node's to keep now.
fn watched(
  state: State,
  member: Member,
  id: OfferId,
  agent_id: String,
  leg: String,
  at: Int,
  pid: Pid,
  is_pickup: Bool,
) -> State {
  system.log(
    "call "
    <> member.call_id
    <> case is_pickup {
      True -> " was picked up by "
      False -> " was answered by "
    }
    <> agent_id
    <> " when it was handed over: waiting for the end",
  )
  let state =
    connected(state, id, member, agent_id, leg, at, Some(pid), is_pickup)
  case agent_id == talk.unknown_agent || agent_id == "" || is_pickup {
    True -> state
    False ->
      State(
        ..state,
        lamps: presence.connected(state.lamps, agent_id, state.config.lamp),
      )
  }
}

/// A call somebody else answered, taken on here so that its end is heard.
///
/// No event is published: the node that answered published `agent_answered`
/// and `member_connected` when it did, and a second pair would be counted
/// twice by everything watching. What is left is the end, which nothing has
/// reported and nobody else will -- and the agent's login lamp, which is
/// shown `early` again because this node now answers for it.
///
/// The caller's actor adopts the call (`config.calls.adopt`) and says when
/// it ends, as it says the end of a call it connected. A call nothing
/// watches is one nothing will ever say the end of, and its agent would be
/// held busy until the sweep's backstop, ten minutes later. So an actor
/// that cannot be had closes the call here and now, as a call its record
/// says was answered: the agent gets their wrap-up and their counters, and
/// their own channels keep them out of the next offer for as long as they
/// really are talking.
///
/// A supervisor's pickup (`picked_up`) is adopted as the pickup it is: its
/// replies are `dispatcher/pickup`'s, and its end closes the record and
/// publishes `member_result` with no counters, no wrap-up, no agent event
/// and no lamp. The lamp is not lit here either.
fn adopt(
  state: State,
  member: Member,
  agent_id: String,
  agent_call_id: String,
  at: Int,
  picked_up: Bool,
) -> State {
  let id = new_id(member)
  let watching =
    state.config.calls.adopt(
      member,
      id,
      agent_id,
      agent_call_id,
      at,
      state.replies,
    )
    |> result.map(offers.monitored)
  case watching {
    Error(reason) -> {
      system.log_error(
        "could not watch call "
        <> member.call_id
        <> ", answered by "
        <> agent_id
        <> " on the node that was dispatching for it: "
        <> reason
        <> "; closing it now",
      )
      connected(state, id, member, agent_id, agent_call_id, at, None, picked_up)
      |> close(member.call_id, state.config.now())
    }
    Ok(pid) -> {
      system.log(
        "call "
        <> member.call_id
        <> case picked_up {
          True -> " was picked up by "
          False -> " was answered by "
        }
        <> agent_id
        <> " on the node that was dispatching for it: waiting for the end",
      )
      let state =
        connected(
          state,
          id,
          member,
          agent_id,
          agent_call_id,
          at,
          Some(pid),
          picked_up,
        )
      // The lamp is this node's to keep now, and the node that lit it is
      // gone.
      case agent_id == talk.unknown_agent || picked_up {
        True -> state
        False ->
          State(
            ..state,
            lamps: presence.connected(state.lamps, agent_id, state.config.lamp),
          )
      }
    }
  }
}

/// The offer this dispatcher did not make, for a call somebody else
/// answered: a pickup's when a supervisor picked the caller up.
fn connected(
  state: State,
  id: OfferId,
  member: Member,
  agent_id: String,
  agent_call_id: String,
  at: Int,
  pid: Option(Pid),
  picked_up: Bool,
) -> State {
  let offer =
    Offer(
      id: id,
      queue_id: member.queue_id,
      member: member,
      agents: [agent_id],
      ringing: [],
      started_at: at,
      ceiling: at,
      connected: Some(#(agent_id, agent_call_id, at)),
      pid: pid,
      rung: True,
      called_off: False,
      leg_prefix: None,
      logins: dict.new(),
    )
  State(
    ..state,
    waiting: dict.delete(state.waiting, member.call_id),
    offers: dict.insert(state.offers, member.call_id, offer),
    busy: offers.hold(state, id, [agent_id]),
  )
  |> as_pickup(offer, picked_up)
}

/// The offer as a supervisor's pickup, when it is one.
fn as_pickup(state: State, offer: Offer, is_pickup: Bool) -> State {
  case is_pickup {
    True -> pickup.adopt(state, offer)
    False -> state
  }
}

/// The sweep found an answered call this node never heard of.
///
/// Held already means an offer for the same passage. One for another passage
/// of the same caller -- they were passed on to a second queue after the
/// answer, and the node that answered died before it closed the first -- is
/// left alone, and so is the orphan: the offer dictionary holds one offer a
/// caller, and the one in flight is the caller's present. The sweep comes
/// back to the orphan once it is over.
///
/// A record `picked_up` is a supervisor's pickup, adopted or closed as one:
/// see `adopt`.
pub fn orphaned(
  state: State,
  member: Member,
  agent_id: String,
  agent_call_id: String,
  answered_at: Int,
  picked_up: Bool,
  end: Option(Int),
) -> State {
  // Closed here already, its end still on its way to the document.
  use <- bool.guard(closed.again(member), state)
  // A caller of this passage held here: their member came back with the
  // shard and their actor is finding out where they stand, and says so
  // (`present`). A connected call's member is held until the call ends, so
  // a node taking a shard over meets both at once -- the member redelivered,
  // and the sweep's scan of the shard's open records -- and adopted too, the
  // call was watched twice. Then
  // the actor's word went to an offer the adoption had replaced, the
  // actor's end was taken for a lost call and closed `failed`, and the
  // member was never settled: the adoption's member has no delivery.
  //
  // A caller held here in another passage -- waiting in a queue the agent
  // passed them on to, or on their way out of one -- is left to that
  // passage too, and the orphan to the backstop's next look (every
  // `reconcile.backstop_sweeps`th sweep), as one with an offer of another
  // passage in flight is -- the scan of a shard taken does not come back: adopted, the call took the
  // caller out of the queue they are in, held their agent busy with an offer
  // nothing would ever answer, and closed `failed` when their actor ended.
  let waiting = dict.get(state.waiting, member.call_id)
  let held_here = case waiting {
    Ok(wait) ->
      case records.same_passage(wait.member, member) {
        True -> Some(wait.member)
        False -> None
      }
    Error(Nil) -> None
  }
  let has_actor = dict.has_key(state.actors, member.call_id)
  use <- bool.guard(option.is_some(held_here) && has_actor, state)
  use <- bool.lazy_guard(
    { result.is_ok(waiting) && option.is_none(held_here) }
      || dict.has_key(state.departing, member.call_id),
    fn() {
      system.log(
        "call "
        <> member.call_id
        <> " has an open record in queue "
        <> member.queue_id
        <> " while its caller is held here in another passage or on their way out: left for now",
      )
      state
    },
  )
  // One held here whose actor could not be started, which nothing will
  // ever say anything of, is adopted with the member held: its delivery is
  // what the call's end settles.
  let member = option.unwrap(held_here, member)
  case dict.get(state.offers, member.call_id), end {
    Ok(offer), _ ->
      case records.same_passage(offer.member, member), end {
        // Adopted already, and its actor will say when it ends.
        True, None -> state
        True, Some(at) -> close(state, member.call_id, at)
        False, _ -> {
          system.log(
            "call "
            <> member.call_id
            <> " has an open record in queue "
            <> member.queue_id
            <> " while an offer of another passage is in flight: left for now",
          )
          state
        }
      }
    Error(Nil), None ->
      adopt(state, member, agent_id, agent_call_id, answered_at, picked_up)
    // Nothing watches it, so nothing will reply to this id.
    Error(Nil), Some(at) ->
      connected(
        state,
        new_id(member),
        member,
        agent_id,
        agent_call_id,
        answered_at,
        None,
        picked_up,
      )
      |> close(member.call_id, at)
  }
}

/// End a call this dispatcher is holding, exactly as the reply that says it
/// ended would: the record, the counters, the events and the wrap-up -- or,
/// for a supervisor's pickup, the record and `member_result` alone, through
/// `dispatcher/pickup` as its own end would be.
fn close(state: State, call_id: String, at: Int) -> State {
  case dict.get(state.offers, call_id) {
    Error(_) -> state
    Ok(offer) ->
      case pickup.is_pickup(state, offer) {
        True -> pickup.replied(state, offer.id, Ended(Completed, at))
        False -> offers.ended(state, offer, Completed, at)
      }
  }
}

/// The id of an offer this dispatcher holds for a caller, which the replies
/// of whatever stands in for its process carry.
fn new_id(member: Member) -> OfferId {
  OfferId(call_id: member.call_id, serial: reference.new())
}
