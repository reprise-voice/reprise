//// The timers: the per-agent delay after a miss, the wrap-up after a call,
//// the ceiling on an offer that never came back, and the tick that looks at
//// all three.
////
//// Nothing ticks while nothing is waiting on the clock. The actor maps the
//// tick into its own mailbox as `Tick`, and `tick` is what it does then.

import callcenter/activity
import callcenter/dispatcher/offers
import callcenter/dispatcher/pickup
import callcenter/dispatcher/state.{type Offer, type State, State}
import callcenter/system
import gleam/dict
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string

/// How often the timers are looked at while anything is waiting. One second
/// is finer than any of them needs and cheap: only an account with a caller
/// in it has a dispatcher at all.
const tick_ms = 1000

/// Everything that happens because time passed.
pub fn tick(state: State) -> State {
  let now = state.config.now()
  state
  |> expire_delays(now)
  |> expire_stand_downs(now)
  |> expire_wrapups(now)
  |> expire_offers(now)
}

/// Whether anything here is waiting on the clock: a caller, an offer, a
/// wrap-up, or an agent's delay after a miss. Nothing is, on an account with
/// nobody in it, and then nothing ticks: the next message is the next thing
/// that happens.
fn timed(state: State) -> Bool {
  !{
    dict.is_empty(state.waiting)
    && dict.is_empty(state.offers)
    && dict.is_empty(state.wrapup)
    && dict.is_empty(state.delayed)
    && dict.is_empty(state.stood_down)
  }
}

fn expire_delays(state: State, now: Int) -> State {
  State(
    ..state,
    delayed: dict.filter(state.delayed, fn(_agent_id, until) { until > now }),
  )
}

/// A stand-down whose `agent_availability` was never heard: the write failed,
/// or its event went nowhere. The agent is let go after
/// `offers.stand_down_hold_s` all the same, to whatever their document says
/// now, rather than held back for ever by a mark nothing will clear.
fn expire_stand_downs(state: State, now: Int) -> State {
  let #(over, held) =
    dict.to_list(state.stood_down)
    |> list.partition(fn(entry) { entry.1 <= now })
  list.each(over, fn(entry) {
    system.log(
      "agent "
      <> entry.0
      <> " was stood down and no availability change was heard for it: "
      <> "going by the document again",
    )
  })
  case over {
    [] -> state
    _ -> State(..state, stood_down: dict.from_list(held))
  }
}

fn expire_wrapups(state: State, now: Int) -> State {
  let over =
    dict.filter(state.wrapup, fn(_agent_id, ends) { ends <= now })
    |> dict.keys
  list.each(over, fn(agent_id) {
    activity.clear(state.config.account_id, agent_id)
  })
  State(
    ..state,
    wrapup: dict.filter(state.wrapup, fn(_agent_id, ends) { ends > now }),
  )
}

/// Replies and DOWN signals from a monitored actor arrive in order. A tick
/// queued before both may already see a dead pid. Let DOWN close any offer
/// still open after its replies, including connected calls. The extra minute
/// bounds a live actor that failed to report the end of its ring.
const actor_slack_s = 60

fn expire_offers(state: State, now: Int) -> State {
  let stuck =
    dict.values(state.offers)
    |> list.filter(fn(offer) {
      offer.connected == None
      && offer.ceiling <= now
      && case offer.pid {
        None -> True
        Some(pid) ->
          offer.ceiling + actor_slack_s <= now && process.is_alive(pid)
      }
    })
  list.fold(stuck, state, fn(state, offer) {
    use <- unless_pickup(state, offer, now)
    case offer.pid {
      Some(_unresponsive) -> offers.lost(state, offer, "gone past its ceiling")
      None -> {
        system.log_error(
          "offer for call "
          <> offer.member.call_id
          <> " never came back: releasing "
          <> string.join(offer.agents, ", "),
        )
        let ringing = case offer.ringing {
          [] -> offer.agents
          ringing -> ringing
        }
        case offer.called_off {
          True -> offers.give_up(state, offer)
          False -> offers.missed(state, offer, ringing, "no_answer")
        }
      }
    }
  })
}

/// A supervisor's pickup is nobody's miss and nobody's call to count: one
/// with nothing left watching it is closed by `dispatcher/pickup`.
fn unless_pickup(
  state: State,
  offer: Offer,
  now: Int,
  otherwise: fn() -> State,
) -> State {
  case pickup.is_pickup(state, offer) {
    True -> pickup.expired(state, offer, now)
    False -> otherwise()
  }
}

/// The next tick, if one is already on its way or there is anything to
/// time. A dispatcher with nothing to time sits on its mailbox and costs
/// nothing a second: it is not stopped, because stopping it is what put a
/// caller's cancel and a dispatcher's own exit in a race, and an actor per
/// account that has had a caller since the shard was taken is cheap.
pub fn schedule(state: State) -> State {
  case state.ticking, timed(state) {
    True, _ | False, False -> state
    False, True -> {
      let _ = process.send_after(state.ticks, tick_ms, Nil)
      State(..state, ticking: True)
    }
  }
}
