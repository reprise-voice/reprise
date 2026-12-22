//// The one process that commands a queued caller.
////
//// One actor per call of an account, on the node holding the account's
//// shard, started by the shard's `calls` (`callcenter/call/calls`) when the
//// dispatcher first says the caller has joined, and ended when there is
//// nothing left to do for the call. It covers every passage of the call
//// through the account's queues: a caller sent from one queue into another
//// is the same actor.
////
//// Every decision is `callcenter/call/core`'s, a pure step from the call
//// and one input to the call after and a list of effects. This is the
//// shell around it: it turns what arrives -- the dispatcher's messages,
//// the switch's events, `ecallmgr`'s and the callflow action's answers --
//// into inputs, takes the step, performs the effects in order from this
//// one process, and sleeps until the next input or the call's next
//// deadline, whichever is first. So what the caller's channel is sent is
//// decided by one process only, one message at a time, and the first
//// message handled of an answer, a key and a call-off is the one that
//// stands.
////
//// **What it publishes** it does not publish itself. A process that
//// publishes is given an AMQP channel of its own for the rest of its life,
//// and an actor per queued call would be a channel per queued call. Every
//// command to the caller, the offer's `originate_req`, the legs' hangups,
//// `member_continue` and `callflow.resume` is handed, in the order it was
//// decided, to the one publisher of the node's pool that the call id
//// hashes to (`callcenter/call/publishers`), which sends it on its own
//// channel. One sender, one publisher and one channel keep the order. What
//// is addressed to a process -- the dispatcher's replies, the shard's word
//// that the caller left -- the actor sends itself, so that it reaches the
//// dispatcher before the actor's own end does.
////
//// **What it hears.** The caller's events and each of its offers' legs'
//// arrive through `kz_events:bind_call_id`, bound from here, in this
//// process's mailbox as `{kapi, Msg}`. The answers to what it asks come to
//// its own address, `pid://<actor>/<queue>` on the node's reply listener
//// (`callcenter/call/replies`), in the same shape. The dispatcher's
//// messages come on its subject.
////
//// **The effects' reach.** Everything outside the process goes through
//// `Io`, which is the node on a node and a recorder in the tests: the
//// clocks, the queue document, the agents' endpoints, the bindings,
//// `perform`, which carries out one of `core`'s effects, and `once_sent`,
//// which waits for what was handed to the call's publisher to go out.

import callcenter/announce
import callcenter/call/core
import callcenter/call/originate
import callcenter/call/publishers
import callcenter/call/recovery
import callcenter/call/snapshots
import callcenter/call/survey_limiter
import callcenter/member as member_message
import callcenter/metrics
import callcenter/ownership.{type Token}
import callcenter/recording
import callcenter/records
import callcenter/stall
import callcenter/system
import callcenter/types.{
  type CancelReason, type Member, type OfferId, type OfferReply,
  type OfferRequest,
}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/set.{type Set}
import kazoo/amqp
import kazoo/call.{type Call}
import kazoo/doc.{type Value}
import kazoo/events
import kazoo/kazoo.{type Kazoo}
import kazoo/modb

/// What the actor is sent.
pub type Message {
  /// The dispatcher: the caller joined one of the account's queues.
  /// `resumed` is a caller it was handed without seeing them join -- the
  /// broker handed them out again, their last actor ended, or the
  /// dispatcher is new -- and waits to be told where they stand.
  Join(member: Member, resumed: Bool, reply_to: Subject(#(OfferId, OfferReply)))
  /// The dispatcher: a call a node that died had connected, to be watched
  /// to its end under the offer `offer`.
  Adopt(
    member: Member,
    offer: OfferId,
    agent_id: String,
    leg: String,
    answered_at: Int,
    reply_to: Subject(#(OfferId, OfferReply)),
  )
  /// The dispatcher: ring these agents for the caller.
  Ring(request: OfferRequest)
  /// The call's publisher dropped a pickup originate whose cutoff expired
  /// before the command went out.
  OriginateExpired(offer: OfferId)
  /// The call's publisher failed to send a bounded pickup originate (channel
  /// loss, rejection, or stale fence).
  OriginateFailed(offer: OfferId, reason: String)
  /// The dispatcher: call this offer off.
  CallOff(offer: OfferId)
  /// The dispatcher: the caller's queue has been deleted.
  QueueGone
  /// The dispatcher: where the caller stands.
  Positioned(
    position: Option(Int),
    waiting: Option(Int),
    agents_available: Option(Int),
  )
  /// Anything that came in as `{kapi, Msg}`: an event of the caller or of
  /// a leg, `ecallmgr`'s answer to an originate or a command, the callflow
  /// action's answer to a hand-back.
  Heard(Value)
  /// What the survey of a caller being recovered found, correlated with the
  /// survey ticket and ownership token that started it.
  Surveyed(ticket: Reference, token: Token, survey: recovery.Survey)
  Subscribe(
    ticket: Reference,
    token: Token,
    legs: List(String),
    ready: Subject(Bool),
  )
  /// The call ids an audit found on no switch.
  Audited(gone: List(String))
  /// The call's own deadline, of the generation that set it.
  Wake(generation: Int)
  /// A `{kapi, Msg}` this actor could not read.
  Unreadable
  /// Stop now, without touching the call: the shard is going.
  Stop(done: Subject(Nil))
  /// The shard is being handed over: answer once the call is steady
  /// (`core.steady`) and its publisher barrier has completed or been cancelled.
  Steady(done: Subject(publishers.BarrierResult))
  /// Identified form used by `calls.quiesce_of`: tags the reply with `ref` and
  /// this actor's own PID so each actor transitions at most once.
  SteadyTracked(ref: Reference, done: Subject(SteadyReply))
}

/// Identified quiesce reply carrying the caller's request reference, the
/// responding call actor's own PID, and its barrier outcome so `calls.quiesce`
/// can correlate each actor's terminal signal at most once.
pub type SteadyReply {
  SteadyReply(ref: Reference, pid: Pid, result: publishers.BarrierResult)
}

/// What the effects of one step are performed with: the call as the actor
/// knows it at the moment.
pub type Context {
  Context(
    account_id: String,
    call_id: String,
    /// The member of the passage the caller is in, or was in last.
    member: Option(Member),
    /// The caller's call, which commands go to.
    caller: Option(Call),
    /// Where the dispatcher hears about offers.
    reply_to: Option(Subject(#(OfferId, OfferReply))),
    /// This actor's own address, for the answers to what it asks.
    address: Option(String),
    /// The dispatcher's request the step is answering, if it is one.
    request: Option(OfferRequest),
    /// How much longer than its ring timeout a ring is waited for.
    grace_s: Int,
    now: Int,
    /// When the actor started, in the VM's monotonic milliseconds: what the
    /// call's publisher drops its work by once the node has stood still
    /// since (`callcenter/stall`).
    since: Int,
    /// Captured shard ownership token for this call actor's lifetime.
    token: Token,
    /// The member of every passage the actor has had, by the passage's
    /// handoff id: the one whose departure is over (`HandedBack`) may not be
    /// the one the caller is in now.
    members: Dict(String, Member),
    /// Callback invoked by the publisher when a pickup originate expires before
    /// sending, so the actor resets `Offering` -> `Waiting` and replies
    /// `Failed("too_late")` without originating any leg.
    on_originate_expired: fn(OfferId) -> Nil,
    /// Callback invoked by the publisher when a bounded pickup originate fails
    /// to publish (channel loss, broker rejection, or stale fence).
    on_originate_failed: fn(OfferId, String) -> Nil,
    /// Clock used for pre-send pickup cutoff checks inside the publisher.
    monotonic_ms: fn() -> Int,
    /// Whether this actor's shard ownership is still fresh (`stall.fresh`).
    fresh: fn() -> Bool,
    /// Bounded originate sender (acquires channel within deadline, rechecks
    /// deadline + freshness, sends via `publish_on`, returns error on failure).
    publish_originate_bounded: fn(Value, Int, fn() -> Int, fn() -> Bool) ->
      Result(Nil, String),
  )
}

/// What the actor tells the caller's shard.
pub type Shard {
  Shard(
    /// The caller left the queue and is nothing more of its: settle their
    /// member, and tell their dispatcher.
    left: fn(Member, CancelReason) -> Nil,
    /// The caller is leaving on a branch the actor hands them back on: tell
    /// their dispatcher, and keep their member.
    departing: fn(Member, CancelReason) -> Nil,
    /// The caller has been handed back, or is gone: settle the member kept.
    handed_back: fn(Member) -> Nil,
  )
}

/// Everything the actor reaches outside itself.
pub type Io {
  Io(
    /// Gregorian seconds.
    now: fn() -> Int,
    /// The VM's monotonic milliseconds.
    monotonic_ms: fn() -> Int,
    /// A queue's document, for what a caller waiting in it is asked.
    queue: fn(String, String) -> Result(Value, String),
    /// The endpoints an offer rings, named with the prefix given.
    endpoints: fn(OfferRequest, String) -> List(Value),
    /// `offer_grace_s`: how much longer than its ring timeout a ring is
    /// waited for.
    grace_s: Int,
    /// Hear a call id's events from now on.
    bind: fn(String) -> Nil,
    /// A caller's record and the account's channels, for finding out where
    /// a caller handed over stands. Run in a process of its own.
    channels: fn(String) -> Option(events.Channels),
    record: fn(Member) -> recovery.Recorded,
    /// Which of these call ids every switch says it does not carry. Run in
    /// a process of its own.
    audit: fn(List(String)) -> List(String),
    /// This actor's address, when the node's reply listener has one.
    address: fn() -> Option(String),
    /// Carry out one effect.
    perform: fn(Context, core.Effect) -> Nil,
    /// Run a function once everything already performed for a call id under
    /// `token` has gone out, reporting `Delivered` or `Cancelled(reason)`.
    once_sent: fn(String, Token, fn(publishers.BarrierResult) -> Nil) -> Nil,
    /// Whether an actor started at this monotonic millisecond may still act
    /// for its shard: `stall.fresh` on a node.
    fresh: fn(Int) -> Bool,
    /// Capture the shard ownership token when this call actor starts.
    capture_token: fn(Int) -> Token,
  )
}

/// How an effect's publishing is handed over: the function that publishes,
/// given the final `is_valid` ownership predicate right before `publish_on/3`.
pub type Publish =
  fn(fn(fn() -> Bool) -> Result(Nil, String)) -> Nil

/// Like `Publish`, plus an `on_dropped(reason)` callback invoked once when the
/// publisher rejects the submission before running it.
pub type PublishWithDrop =
  fn(fn(fn() -> Bool) -> Result(Nil, String), fn(String) -> Nil) -> Nil

type State {
  State(
    call: core.Call,
    io: Io,
    self: Subject(Message),
    member: Option(Member),
    caller: Option(Call),
    reply_to: Option(Subject(#(OfferId, OfferReply))),
    /// The offers this actor has originated, by the prefix their
    /// `originate_req` was sent under, which its answer echoes.
    originates: Dict(String, OfferId),
    /// The call ids this actor hears.
    bound: Set(String),
    /// The generation of the one wake-up that counts.
    generation: Int,
    timer: Option(process.Timer),
    /// Started after the call's actors crashed `quarantine_after` times:
    /// whatever the caller joins for, they are handed back.
    quarantined: Bool,
    /// Whoever is waiting for the call to be steady.
    steadying: List(fn(publishers.BarrierResult) -> Nil),
    /// When the actor started, in the VM's monotonic milliseconds.
    since: Int,
    /// Captured shard consumer lifetime token.
    token: Token,
    /// The member of every passage the actor has had and not handed back,
    /// by the passage's handoff id.
    members: Dict(String, Member),
    /// Whether the node has stood still since then, and the actor stopped
    /// acting for the call (`callcenter/stall`).
    fenced: Bool,
    /// Active survey limiter ticket, if a recovery survey is in flight or queued.
    active_survey: Option(Reference),
  )
}

/// How many crashes of a call's actors before the next is quarantined
/// (`callcenter/call/calls`).
pub const quarantine_after = 3

// --- Starting --------------------------------------------------------------

/// Start the actor for one call of an account, whose actors have crashed
/// `strikes` times lately.
pub fn start(
  io: Io,
  account_id: String,
  call_id: String,
  strikes: Int,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  actor.new_with_initialiser(5000, fn(self) {
    let since = io.monotonic_ms()
    let token = io.capture_token(since)
    let state =
      State(
        call: core.new(account_id, call_id),
        io: io,
        self: self,
        member: None,
        caller: None,
        reply_to: None,
        originates: dict.new(),
        bound: set.new(),
        generation: 0,
        timer: None,
        quarantined: strikes >= quarantine_after,
        steadying: [],
        since: since,
        token: token,
        fenced: False,
        members: dict.new(),
        active_survey: None,
      )
      |> bind(call_id)
    actor.initialised(state)
    |> actor.selecting(
      process.new_selector()
      |> process.select(self)
      |> process.select_record(atom.create("kapi"), 1, fn(message) {
        case kapi_payload(message) {
          Ok(payload) -> Heard(doc.from_dynamic(payload))
          Error(Nil) -> Unreadable
        }
      }),
    )
    |> actor.returning(self)
    |> Ok
  })
  |> actor.on_message(handle)
  |> actor.start
}

// --- The loop --------------------------------------------------------------

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  let valid = ownership.valid_with(state.token, state.io.fresh)
  case message, state.fenced || !valid {
    Stop(_), _ -> {
      cancel_active_survey(state)
      cancel_steadying(state.steadying, "stopped")
      act(State(..state, steadying: [], active_survey: None), message)
    }
    _, False -> act(state, message)
    Steady(done), True -> {
      cancel_active_survey(state)
      process.send(done, publishers.Cancelled("fenced"))
      cancel_steadying(state.steadying, "fenced")
      actor.continue(
        State(..state, fenced: True, steadying: [], active_survey: None),
      )
    }
    SteadyTracked(ref, done), True -> {
      cancel_active_survey(state)
      process.send(
        done,
        SteadyReply(
          ref: ref,
          pid: process.self(),
          result: publishers.Cancelled("fenced"),
        ),
      )
      cancel_steadying(state.steadying, "fenced")
      actor.continue(
        State(..state, fenced: True, steadying: [], active_survey: None),
      )
    }
    // The node stood still or lost the shard's consumer generation since this
    // actor started: drop everything and cancel any pending steady barriers.
    _, True -> {
      cancel_active_survey(state)
      cancel_steadying(state.steadying, "fenced")
      case state.fenced {
        True -> Nil
        False ->
          system.log(
            "call "
            <> state.call.call_id
            <> ": ownership revoked or node stalled since its actor started:"
            <> " the actor does nothing more for it",
          )
      }
      actor.continue(
        State(..state, fenced: True, steadying: [], active_survey: None),
      )
    }
  }
}

fn cancel_active_survey(state: State) -> Nil {
  case state.active_survey {
    Some(ticket) -> survey_limiter.cancel_if_started(ticket)
    None -> Nil
  }
}

fn cancel_steadying(
  waiting: List(fn(publishers.BarrierResult) -> Nil),
  reason: String,
) -> Nil {
  list.each(waiting, fn(reply) { reply(publishers.Cancelled(reason)) })
}

/// What the actor does with a message while it may still act for the call.
fn act(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Stop(done) -> {
      cancel_active_survey(state)
      process.send(done, Nil)
      actor.stop()
    }
    Unreadable -> actor.continue(state)
    Steady(done) ->
      actor.continue(steadied(
        State(..state, steadying: [
          fn(result) { process.send(done, result) },
          ..state.steadying
        ]),
      ))
    SteadyTracked(ref, done) -> {
      let actor_pid = process.self()
      actor.continue(steadied(
        State(..state, steadying: [
          fn(result) {
            process.send(
              done,
              SteadyReply(ref: ref, pid: actor_pid, result: result),
            )
          },
          ..state.steadying
        ]),
      ))
    }
    Wake(generation) if generation != state.generation -> actor.continue(state)
    _ -> {
      let now = state.io.now()
      let clock = core.Clock(now: now, now_ms: state.io.monotonic_ms())
      let #(state, input, request) = input_of(state, message)
      case input {
        None -> actor.continue(state)
        Some(input) -> {
          let #(call, effects) = core.step(state.call, input, clock)
          let state = State(..state, call: call)
          let context = context(state, request, now)
          let state =
            list.fold(effects, state, fn(acc, effect) {
              carry_out(acc, context, clock, effect)
            })
          // A passage handed back is settled, and its member forgotten.
          let state =
            State(
              ..state,
              members: list.fold(effects, state.members, fn(members, effect) {
                case effect {
                  core.HandedBack(id) -> dict.delete(members, id)
                  _ -> members
                }
              }),
            )
          let state = steadied(state)
          case core.finished(call) {
            True -> {
              publishers.retire_node_call(state.call.call_id, state.token)
              cancel_active_survey(state)
              actor.stop()
            }
            False -> actor.continue(sleep(state, clock))
          }
        }
      }
    }
  }
}

/// Tell whoever is waiting for the call to be steady that it is, if it is,
/// once what the actor has handed its publisher so far has gone out: a
/// shard handed over on the word of a call whose last marks were still
/// waiting at the publisher could have the next holder read the caller's
/// channel before they land.
fn steadied(state: State) -> State {
  case state.steadying, core.steady(state.call) {
    [], _ | _, False -> state
    waiting, True -> {
      list.each(waiting, fn(reply) {
        state.io.once_sent(state.call.call_id, state.token, reply)
      })
      State(..state, steadying: [])
    }
  }
}

/// What a message is to the call: the input, the state it leaves the shell
/// in, and the request the step answers when it is one.
fn input_of(
  state: State,
  message: Message,
) -> #(State, Option(core.Input), Option(OfferRequest)) {
  case message {
    Join(member, resumed, reply_to) -> {
      let state = joined(state, member, reply_to)
      let joining = joining(state, member)
      let input = case state.quarantined, resumed {
        True, _ -> core.Quarantine(joining)
        False, False -> core.Joined(joining)
        False, True ->
          core.Rejoined(
            joining,
            types.OfferId(call_id: member.call_id, serial: reference.new()),
          )
      }
      #(state, Some(input), None)
    }
    Adopt(member, offer, agent_id, leg, answered_at, reply_to) -> {
      // Only an actor with no passage going takes an adoption; one that has
      // is that passage's, and keeps the member, the caller and the replies
      // it has. Taken as its own, the sweep's rebuilt member -- no delivery
      // -- was what a caller's end was settled with, and settled nothing.
      let state = case core.takes_adoption(state.call) {
        True -> {
          let state = joined(state, member, reply_to)
          case leg {
            "" -> state
            leg -> bind(state, leg)
          }
        }
        False -> state
      }
      #(
        state,
        Some(
          core.Adopt(core.Adoption(
            joining: joining(state, member),
            offer: offer,
            agent_id: agent_id,
            leg: leg,
            answered_at: answered_at,
          )),
        ),
        None,
      )
    }
    Ring(request) -> {
      case is_expired(request.deadline_ms, state.io.monotonic_ms()) {
        True -> {
          process.send(request.reply_to, #(
            request.id,
            types.Failed(core.too_late_reason),
          ))
          #(state, None, None)
        }
        False -> {
          let prefix = originate.leg_prefix(request.id)
          let endpoints = state.io.endpoints(request, prefix)
          // Recheck immediately after endpoint construction: building
          // endpoints reads device/user docs and may have pushed us past the
          // pickup deadline.
          case is_expired(request.deadline_ms, state.io.monotonic_ms()) {
            True -> {
              process.send(request.reply_to, #(
                request.id,
                types.Failed(core.too_late_reason),
              ))
              #(state, None, None)
            }
            False -> {
              let state =
                list.fold(dict.keys(originate.legs_of(endpoints)), state, bind)
              let state =
                State(
                  ..state,
                  reply_to: Some(request.reply_to),
                  originates: dict.insert(state.originates, prefix, request.id),
                )
              #(
                state,
                Some(
                  core.Ring(core.RingRequest(
                    offer: request.id,
                    agents: request.agents,
                    endpoints: endpoints,
                    ring_timeout_s: request.settings.ring_timeout_s,
                    grace_s: state.io.grace_s,
                    record: request.settings.record,
                    pickup: option.is_some(request.devices),
                  )),
                ),
                Some(request),
              )
            }
          }
        }
      }
    }
    OriginateExpired(offer) -> #(
      state,
      Some(core.OriginateExpired(offer)),
      None,
    )
    OriginateFailed(offer, reason) -> #(
      state,
      Some(core.OriginateFailed(offer, reason)),
      None,
    )
    CallOff(offer) -> #(state, Some(core.CallOff(offer)), None)
    QueueGone -> #(state, Some(core.QueueGone), None)
    Positioned(position, waiting, available) -> #(
      state,
      Some(core.Positioned(position, waiting, available)),
      None,
    )
    Heard(value) -> heard(state, value)
    Subscribe(ticket, token, legs, ready) -> {
      let valid =
        state.active_survey == Some(ticket)
        && token == state.token
        && ownership.valid_with(token, state.io.fresh)
      let state = case valid {
        True -> list.fold(legs, state, bind)
        False -> state
      }
      process.send(ready, valid)
      #(state, None, None)
    }
    Surveyed(ticket, token, survey) ->
      case
        state.active_survey == Some(ticket)
        && token == state.token
        && ownership.valid_with(token, state.io.fresh)
      {
        False -> #(state, None, None)
        True -> {
          let state = State(..state, active_survey: None)
          case survey.channels {
            None | Some(events.Channels(_, False)) ->
              metrics.inc(metrics.recovery_retries)
            Some(events.Channels(_, True)) -> Nil
          }
          #(state, Some(core.Surveyed(survey)), None)
        }
      }
    Audited(gone) -> #(state, Some(core.Audited(gone)), None)
    Wake(_) -> #(state, Some(core.Tick), None)
    Unreadable | Stop(_) | Steady(_) | SteadyTracked(_, _) -> #(
      state,
      None,
      None,
    )
  }
}

/// What something heard is: an originate's answer for one of this actor's
/// offers, the callflow's answer to a hand-back, a switch's answer to a
/// command -- which says nothing to the call, and is only logged when it is
/// a refusal -- or an event.
fn heard(
  state: State,
  value: Value,
) -> #(State, Option(core.Input), Option(OfferRequest)) {
  case kind_of(value) {
    OriginateAnswer(prefix) ->
      case dict.get(state.originates, prefix) {
        Ok(offer) -> #(
          State(..state, originates: dict.delete(state.originates, prefix)),
          Some(core.Originated(offer, value)),
          None,
        )
        Error(Nil) -> #(state, None, None)
      }
    ContinuingAnswer(handoff_id) -> #(
      state,
      Some(core.Continuing(handoff_id)),
      None,
    )
    CommandAnswer -> {
      case doc.get_string(value, ["Error-Message"]) {
        Ok(error) ->
          system.log_error(
            "call "
            <> state.call.call_id
            <> ": the switch refused a command: "
            <> error,
          )
        Error(Nil) -> Nil
      }
      #(state, None, None)
    }
    CallEvent -> #(state, Some(core.Event(value)), None)
  }
}

/// What a message in from the bus is.
pub type Kind {
  /// `ecallmgr`'s answer to an `originate_req` sent under this prefix.
  OriginateAnswer(prefix: String)
  /// The callflow action has the caller back.
  ContinuingAnswer(handoff_id: String)
  /// `ecallmgr`'s answer to a command sent through a switch's node.
  CommandAnswer
  /// Anything else: an event of a call this actor hears.
  CallEvent
}

pub fn kind_of(value: Value) -> Kind {
  case
    doc.get_string(value, ["Event-Category"]),
    doc.get_string(value, ["Event-Name"])
  {
    _, Ok("originate_resp") ->
      OriginateAnswer(doc.get_string(value, ["Msg-ID"]) |> result.unwrap(""))
    Ok("callcenter"), Ok("member_continuing") ->
      ContinuingAnswer(
        doc.get_string(value, ["Handoff-ID"]) |> result.unwrap(""),
      )
    Ok("switch_event"), _ | Ok("switch"), _ -> CommandAnswer
    _, _ -> CallEvent
  }
}

/// The caller as the dispatcher last described them.
fn joined(
  state: State,
  member: Member,
  reply_to: Subject(#(OfferId, OfferReply)),
) -> State {
  State(
    ..state,
    member: Some(member),
    caller: Some(call.from_value(member.call)),
    reply_to: Some(reply_to),
    members: dict.insert(state.members, member.handoff_id, member),
  )
}

/// A passage as the call's core takes it: the queue's settings read now,
/// and where the callflow waits for the caller back.
fn joining(state: State, member: Member) -> core.Joining {
  let language =
    doc.get_string(member.call, ["Language"]) |> result.unwrap("en-us")
  let queue = case state.io.queue(member.account_id, member.queue_id) {
    Ok(queue) -> queue
    Error(reason) -> {
      system.log_error(
        "call "
        <> member.call_id
        <> ": queue "
        <> member.queue_id
        <> " could not be read ("
        <> reason
        <> "): waiting with the defaults",
      )
      doc.object([])
    }
  }
  core.Joining(
    queue_id: member.queue_id,
    joined: member.joined,
    handoff: handoff(member),
    settings: core.settings(queue, language),
  )
}

/// Where the callflow that sent a member waits for the caller back.
pub fn handoff(member: Member) -> core.Handoff {
  core.Handoff(
    id: member.handoff_id,
    reply_to: member_message.controller_queue(member.call) |> option.unwrap(""),
    branches: member.branches,
  )
}

/// Discover the legs, subscribe in the actor (never in this worker), then
/// confirm their state. An answer or hangup between discovery and binding
/// will be in the second sample. Later events are buffered by Recovering.
/// A newly discovered leg requires another attempt under the same deadline.
fn survey(
  io: Io,
  member: Member,
  subscribe: fn(List(String)) -> Bool,
) -> recovery.Survey {
  let sample = fn() {
    recovery.Survey(
      ..recovery.nothing(),
      channels: io.channels(member.account_id),
    )
  }
  let first = sample()
  let legs = recovery.leg_ids(first, member.call_id)
  let current = case legs {
    [] -> first
    _ ->
      case subscribe(legs) {
        False -> recovery.nothing()
        True -> {
          let checked = sample()
          case
            list.all(recovery.leg_ids(checked, member.call_id), fn(id) {
              list.contains(legs, id)
            })
          {
            True -> checked
            False -> recovery.nothing()
          }
        }
      }
  }
  case current.channels, legs {
    None, [_, ..] -> recovery.nothing()
    _, _ -> recovery.Survey(..current, record: io.record(member))
  }
}

/// Carry out one effect. The survey and the audit are this process's own
/// to start: each runs beside the actor, which goes on hearing the caller
/// meanwhile, and its answer comes back here as a message.
fn carry_out(
  state: State,
  context: Context,
  clock: core.Clock,
  effect: core.Effect,
) -> State {
  case effect, state.member {
    core.Survey, Some(member) -> {
      cancel_active_survey(state)
      let io = state.io
      let self = state.self
      let owner = process.self()
      let ticket = reference.new()
      let token = state.token
      let deadline_ms = clock.now_ms + core.recover_ms
      let _ =
        process.spawn_unlinked(fn() {
          let result =
            survey_limiter.run_if_started(
              ticket,
              member.account_id,
              owner,
              deadline_ms,
              io.monotonic_ms,
              fn() {
                metrics.inc(metrics.recovery_surveys)
                metrics.add_gauge(metrics.gauge_surveys_in_flight, 1)
                let surveyed =
                  metrics.time(metrics.hist_recovery_survey_us, fn() {
                    survey(io, member, fn(legs) {
                      let ready = process.new_subject()
                      process.send(self, Subscribe(ticket, token, legs, ready))
                      process.receive(
                        ready,
                        int.max(0, deadline_ms - io.monotonic_ms()),
                      )
                      == Ok(True)
                    })
                  })
                metrics.add_gauge(metrics.gauge_surveys_in_flight, -1)
                surveyed
              },
            )
          case result {
            Ok(surveyed) ->
              process.send(self, Surveyed(ticket, token, surveyed))
            Error("cancelled") | Error("limiter_stopped") -> Nil
            Error(reason) ->
              process.send(
                self,
                Surveyed(
                  ticket,
                  token,
                  recovery.Survey(
                    channels: None,
                    record: recovery.RecordUnreadable(reason),
                  ),
                ),
              )
          }
        })
      State(..state, active_survey: Some(ticket))
    }
    core.Survey, None -> {
      cancel_active_survey(state)
      let ticket = reference.new()
      process.send(
        state.self,
        Surveyed(ticket, state.token, recovery.nothing()),
      )
      State(..state, active_survey: Some(ticket))
    }
    core.Audit(call_ids), _ -> {
      let io = state.io
      let self = state.self
      let _ =
        process.spawn_unlinked(fn() {
          process.send(self, Audited(io.audit(call_ids)))
        })
      state
    }
    _, _ -> {
      state.io.perform(context, effect)
      state
    }
  }
}

fn bind(state: State, call_id: String) -> State {
  case set.contains(state.bound, call_id) {
    True -> state
    False -> {
      state.io.bind(call_id)
      State(..state, bound: set.insert(state.bound, call_id))
    }
  }
}

fn is_expired(deadline_ms: Option(Int), now_ms: Int) -> Bool {
  case deadline_ms {
    Some(deadline) -> now_ms > deadline
    None -> False
  }
}

fn context(state: State, request: Option(OfferRequest), now: Int) -> Context {
  let self = state.self
  let since = state.since
  let token = state.token
  let fresh_fn = state.io.fresh
  Context(
    account_id: state.call.account_id,
    call_id: state.call.call_id,
    member: state.member,
    caller: state.caller,
    reply_to: state.reply_to,
    address: state.io.address(),
    request: request,
    grace_s: state.io.grace_s,
    now: now,
    since: since,
    token: token,
    members: state.members,
    on_originate_expired: fn(offer) {
      process.send(self, OriginateExpired(offer))
    },
    on_originate_failed: fn(offer, reason) {
      process.send(self, OriginateFailed(offer, reason))
    },
    monotonic_ms: state.io.monotonic_ms,
    fresh: fn() { ownership.valid_with(token, fresh_fn) },
    publish_originate_bounded: fn(payload, deadline, now_ms, is_fresh) {
      publishers.publish_originate_bounded(
        payload:,
        deadline_ms: deadline,
        now_ms:,
        fresh: is_fresh,
      )
    },
  )
}

/// Sleep until the call's next deadline: one timer, and a wake-up of an
/// older generation is ignored when it lands anyway.
fn sleep(state: State, clock: core.Clock) -> State {
  case state.timer {
    Some(timer) -> {
      let _ = process.cancel_timer(timer)
      Nil
    }
    None -> Nil
  }
  let generation = state.generation + 1
  let timer =
    process.send_after(
      state.self,
      core.wait_ms(state.call, clock),
      Wake(generation),
    )
  State(..state, generation: generation, timer: Some(timer))
}

// --- The node ----------------------------------------------------------------

/// The actor's reach on a node (unbound shard token; use `live_on_shard` for
/// shard-owned call actors).
pub fn live(kz: Kazoo, shard: Shard) -> Io {
  live_with_token(kz, shard, ownership.Unbound)
}

/// The actor's reach on a specific shard: captures the shard's current
/// confirmed consumer generation when each call actor starts.
pub fn live_on_shard(kz: Kazoo, shard_id: Int, shard: Shard) -> Io {
  live_with_token(kz, shard, fn(_since) {
    ownership.current(shard_id) |> option.unwrap(ownership.Revoked)
  })
}

fn live_with_token(
  kz: Kazoo,
  shard: Shard,
  capture_token: fn(Int) -> Token,
) -> Io {
  Io(
    now: modb.now,
    monotonic_ms: monotonic_ms,
    queue: fn(account_id, queue_id) {
      kz.datamgr.open_cache_doc(kazoo.account_db(account_id), queue_id)
      |> result.map_error(kazoo.error_to_string)
    },
    endpoints: fn(request, prefix) {
      originate.endpoints(
        call: request.member.call,
        account_id: request.member.account_id,
        agents: request.agents,
        devices: request.devices,
        settings: request.settings,
        prefix: prefix,
      )
    },
    grace_s: kz.config.get_int("offer_grace_s", 5),
    bind: bind_call,
    channels: snapshots.refresh,
    record: fn(member) { records.read(kz, member) |> recovery.record },
    audit: fn(call_ids) {
      list.filter(call_ids, fn(call_id) {
        events.channel_status(app: system.category, call_id: call_id) == Ok([])
      })
    },
    address: fn() { reply_address() |> option.from_result },
    perform: fn(context: Context, effect) {
      perform_with_drop(
        context,
        effect,
        shard,
        publishers.of_call_token_with_drop(
          context.call_id,
          context.token,
          context.fresh,
        ),
      )
    },
    once_sent: fn(call_id, token, then) {
      publishers.barrier_of_call_token(call_id, token, fn() { True })(then)
    },
    fresh: stall.fresh,
    capture_token: capture_token,
  )
}

/// Carry out one effect on a node. What it publishes is handed to
/// `publish`, in the order the effects come; what it sends to a process is
/// sent from the calling one, the actor.
pub fn perform(
  context: Context,
  effect: core.Effect,
  shard: Shard,
  publish: Publish,
) -> Nil {
  perform_with_drop(context, effect, shard, fn(run, _on_dropped) {
    publish(run)
  })
}

/// Carry out one effect on a node, invoking `on_dropped` if a deadline-bounded
/// pickup submission is dropped before execution (unavailable channel, revoked,
/// or missing publisher).
pub fn perform_with_drop(
  context: Context,
  effect: core.Effect,
  shard: Shard,
  publish_with_drop: PublishWithDrop,
) -> Nil {
  let publish = fn(run) { publish_with_drop(run, fn(_) { Nil }) }
  case effect, context.caller {
    core.Play(media), Some(caller) ->
      publish(fn(is_valid) {
        run_guarded_call(caller, is_valid, fn(guarded) {
          call.play(guarded, media)
        })
      })
    core.Announce([]), Some(_caller) -> Nil
    core.Announce(items), Some(caller) ->
      publish(fn(is_valid) {
        run_guarded_call(caller, is_valid, fn(guarded) {
          announce.play(guarded, items)
        })
      })
    core.Hold(moh), Some(caller) ->
      publish(fn(is_valid) {
        run_guarded_call(caller, is_valid, fn(guarded) {
          announce.resume_hold(guarded, moh)
        })
      })
    core.Bridge(leg), Some(caller) ->
      publish(fn(is_valid) { bridge(context, caller, leg, is_valid) })
    core.Mark(vars), Some(caller) ->
      publish(fn(is_valid) { command(context, caller, set_now(vars), is_valid) })
    core.Confirm(msg_id), Some(caller) ->
      publish(fn(is_valid) {
        command(context, caller, noop(msg_id, "now"), is_valid)
      })
    core.Record(agent_id, at), Some(caller) ->
      case context.member {
        Some(member) -> {
          let recorded =
            recording.of_answer(
              caller,
              member.account_id,
              member.queue_id,
              member.call_id,
              agent_id,
              at,
            )
          publish(fn(is_valid) {
            run_guarded_call(caller, is_valid, fn(guarded) {
              call.start_recording(guarded, recorded)
            })
          })
          records.recorded(
            member,
            recording.name(member.queue_id, member.call_id, at),
          )
        }
        None -> Nil
      }
    core.HangUpCaller, Some(caller) ->
      publish(fn(is_valid) {
        run_guarded_call(caller, is_valid, fn(guarded) { call.hangup(guarded) })
      })
    core.Barrier(msg_id), Some(caller) ->
      publish(fn(is_valid) {
        command(context, caller, noop(msg_id, "flush"), is_valid)
      })
    core.Probe(msg_id), Some(caller) ->
      publish(fn(is_valid) {
        command(context, caller, noop(msg_id, "now"), is_valid)
      })
    core.Originate(offer, endpoints, _ring_timeout_s), _ ->
      case context.request {
        Some(types.OfferRequest(deadline_ms: Some(deadline), agents: agents, ..)) ->
          publish_with_drop(
            fn(is_valid) {
              case originate_payload(context, endpoints) {
                None -> {
                  context.on_originate_failed(offer, "missing_request")
                  Error("missing_request")
                }
                Some(payload) ->
                  case
                    context.publish_originate_bounded(
                      payload,
                      deadline,
                      context.monotonic_ms,
                      fn() { context.fresh() && is_valid() },
                    )
                  {
                    Ok(Nil) -> {
                      case context.reply_to {
                        Some(reply_to) ->
                          process.send(reply_to, #(
                            offer,
                            types.OfferRinging(agents),
                          ))
                        None -> Nil
                      }
                      Ok(Nil)
                    }
                    Error(reason) if reason == core.too_late_reason -> {
                      context.on_originate_expired(offer)
                      Error(reason)
                    }
                    Error(reason) -> {
                      system.log_error(
                        "call "
                        <> context.call_id
                        <> ": bounded pickup originate failed ("
                        <> int.to_string(list.length(endpoints))
                        <> " endpoint(s)): "
                        <> reason,
                      )
                      context.on_originate_failed(offer, reason)
                      Error(reason)
                    }
                  }
              }
            },
            fn(reason) {
              case context.monotonic_ms() > deadline {
                True -> context.on_originate_expired(offer)
                False -> context.on_originate_failed(offer, reason)
              }
            },
          )
        _no_deadline ->
          publish(fn(is_valid) { originate_legs(context, endpoints, is_valid) })
      }
    core.HangUpLegs(legs), _ ->
      publish(fn(is_valid) {
        list.fold(legs, Ok(Nil), fn(acc, leg) {
          case hang_up_leg(context, leg, is_valid) {
            Ok(Nil) -> acc
            Error(reason) -> Error(reason)
          }
        })
      })
    core.Tell(offer, types.OfferRinging(_) as reply), _ ->
      case context.request {
        // For deadline-bounded pickups, `OfferRinging` is sent from the
        // publisher closure only after the pre-send cutoff check passes.
        Some(types.OfferRequest(deadline_ms: Some(_), ..)) -> Nil
        _ ->
          case context.reply_to {
            Some(reply_to) -> process.send(reply_to, #(offer, reply))
            None -> Nil
          }
      }
    core.Tell(offer, reply), _ ->
      case context.reply_to {
        Some(reply_to) -> process.send(reply_to, #(offer, reply))
        None -> Nil
      }
    core.Present(offer, presence), _ ->
      case context.reply_to {
        Some(reply_to) ->
          process.send(reply_to, #(
            option.lazy_unwrap(offer, fn() {
              types.OfferId(call_id: context.call_id, serial: reference.new())
            }),
            types.Present(presence),
          ))
        None -> Nil
      }
    // The actor starts the survey and the audit itself (`carry_out`).
    core.Survey, _ | core.Audit(_), _ -> Nil
    // The member of the passage left, which one joined since -- held while
    // the caller was being found out about -- may have replaced in the
    // context.
    core.Left(id, reason), _ ->
      case dict.get(context.members, id) {
        Ok(member) -> {
          shard.left(member, reason)
          // The dispatcher hears of the caller leaving from the shard, and
          // of this actor ending from the actor itself, which is one hop
          // less. Told here too, it knows the end that follows is no
          // caller left with nothing commanding them.
          case context.reply_to {
            Some(reply_to) ->
              process.send(reply_to, #(
                types.OfferId(call_id: context.call_id, serial: reference.new()),
                types.Present(types.PresentLeft(id)),
              ))
            None -> Nil
          }
        }
        // Every passage the actor has joined is among its members until it
        // is handed back. One that is not is not settled here, rather than
        // another passage's member settled in its place: the member stays
        // held, and the actor that takes the caller on next finds them gone
        // and settles it, or the shard gives it back to the broker.
        Error(Nil) ->
          system.log_error(
            "call "
            <> context.call_id
            <> " left passage "
            <> id
            <> ", whose member its actor does not hold: not settled here",
          )
      }
    // The member of the passage leaving, which a passage joined since --
    // one held while the caller was being found out about -- may have
    // replaced in the context.
    core.Departing(id, reason), _ ->
      case dict.get(context.members, id) {
        Ok(member) -> shard.departing(member, reason)
        Error(Nil) -> Nil
      }
    // The member of the passage the departure was out of, which the one
    // they have just joined may have replaced in the context.
    core.HandedBack(id), _ ->
      case dict.get(context.members, id) {
        Ok(member) -> shard.handed_back(member)
        Error(Nil) -> Nil
      }
    core.Continue(handoff, branch), _ ->
      publish(fn(is_valid) { continue(context, handoff, branch, is_valid) })
    core.Resume(handoff, branch), _ ->
      publish(fn(is_valid) { resume(context, handoff, branch, is_valid) })
    core.Log(message), _ -> system.log(message)
    core.LogError(message), _ -> system.log_error(message)
    // A command for a caller this actor never had the call of: nothing to
    // send it to.
    _, None -> Nil
  }
}

/// Bridge the caller to a leg that answered and is parked, on the caller's
/// control queue: flush what the caller hears, then `connect_leg` run at
/// once, so that it does not wait behind anything and nothing waits behind
/// it.
///
/// `Park-After-Pickup` is what makes the caller park -- not hang up -- when
/// the agent's leg goes, so that the actor says how the call ended. It is
/// set by `ecallmgr` on both channels through the switch's API before the
/// bridge, which is the only time it can be: a `set` of the caller's
/// variable sent after the bridge is an application, and a channel in a
/// bridge runs none. The agent's
/// leg parks too when the caller hangs up, and the actor hangs it up then,
/// as it does at the end of every call.
fn bridge(
  context: Context,
  caller: Call,
  leg: String,
  is_valid: fn() -> Bool,
) -> Result(Nil, String) {
  use Nil <- result.try(command(
    context,
    caller,
    noop("callcenter-flush-" <> leg, "flush"),
    is_valid,
  ))
  command(
    context,
    caller,
    doc.object([
      #("Application-Name", doc.String("connect_leg")),
      #("Target-Call-ID", doc.String(leg)),
      #("Insert-At", doc.String("now")),
      #("Continue-On-Fail", doc.Bool(True)),
      #("Continue-On-Cancel", doc.Bool(True)),
      #("Park-After-Pickup", doc.Bool(True)),
      #("Hangup-After-Pickup", doc.Bool(False)),
      #("Publish-Usurp", doc.Bool(False)),
    ]),
    is_valid,
  )
}

/// A `noop` with a known `Msg-ID`: its completion names it.
fn noop(msg_id: String, insert_at: String) -> Value {
  doc.object([
    #("Application-Name", doc.String("noop")),
    #("Msg-ID", doc.String(msg_id)),
    #("Insert-At", doc.String(insert_at)),
  ])
}

/// A `set` of the caller's variables, run at once rather than queued: a
/// mark that waits behind the hold would be thrown away by the next flush.
/// "At once" is the switch's next look at the channel, not `ecallmgr`
/// taking it, and a flush before then throws it away all the same, so a
/// mark that has to survive one is followed by `core.Confirm`.
fn set_now(vars: List(#(String, Value))) -> Value {
  doc.object([
    #("Application-Name", doc.String("set")),
    #("Custom-Channel-Vars", doc.object(vars)),
    #("Custom-Call-Vars", doc.object([])),
    #("Export-All", doc.Bool(False)),
    #("Insert-At", doc.String("now")),
  ])
}

fn command(
  context: Context,
  caller: Call,
  command: Value,
  is_valid: fn() -> Bool,
) -> Result(Nil, String) {
  case send_command_guarded(caller, doc.to_string(command), is_valid) {
    Ok(Nil) -> Ok(Nil)
    Error(reason) -> {
      system.log_error(
        "call "
        <> context.call_id
        <> ": could not send "
        <> doc.get_string(command, ["Application-Name"]) |> result.unwrap("")
        <> ": "
        <> reason,
      )
      Error(reason)
    }
  }
}

fn originate_payload(
  context: Context,
  endpoints: List(Value),
) -> Option(Value) {
  case context.request {
    None -> None
    Some(request) -> {
      let member = request.member
      let ring =
        originate.Ring(
          account_id: member.account_id,
          queue_id: member.queue_id,
          call_id: member.call_id,
          switch: switch_of(member),
          joined: member.joined,
          prefix: originate.leg_prefix(request.id),
          ring_timeout_s: request.settings.ring_timeout_s,
          deadline: context.now
            + request.settings.ring_timeout_s
            + context.grace_s,
          owner: system.node_name(),
          pickup: option.is_some(request.devices),
          caller_id_name: member.caller_id_name,
          caller_id_number: member.caller_id_number,
          cid_prefix: request.settings.cid_prefix,
          server_id: context.address,
        )
      Some(doc.merge(
        amqp.default_headers(
          app: system.category,
          category: "resource",
          name: "originate_req",
        ),
        originate.request(ring, endpoints),
      ))
    }
  }
}

/// One `originate_req` for the offer being rung.
fn originate_legs(
  context: Context,
  endpoints: List(Value),
  is_valid: fn() -> Bool,
) -> Result(Nil, String) {
  case originate_payload(context, endpoints) {
    None -> Ok(Nil)
    Some(payload) ->
      case
        publishers.publish_guarded(
          module: "resource",
          function: "originate_req",
          payload:,
          valid: is_valid,
        )
      {
        Ok(Nil) -> Ok(Nil)
        Error(reason) -> {
          let err = amqp.error_to_string(reason)
          system.log_error(
            "call "
            <> context.call_id
            <> ": could not ring "
            <> int.to_string(list.length(endpoints))
            <> " endpoint(s): "
            <> err,
          )
          Error(err)
        }
      }
  }
}

/// Hang one leg up by name on the caller's switch.
fn hang_up_leg(
  context: Context,
  leg: String,
  is_valid: fn() -> Bool,
) -> Result(Nil, String) {
  let node = case context.member {
    Some(member) -> switch_of(member)
    None -> None
  }
  let payload =
    doc.merge(
      amqp.default_headers(
        app: system.category,
        category: "switch_event",
        name: "command",
      ),
      doc.object_some([
        #("Command", Some(doc.String("call_command"))),
        #(
          "Args",
          Some(
            doc.object([
              #("Application-Name", doc.String("hangup")),
              #("Call-ID", doc.String(leg)),
              #("Hangup-Cause", doc.String("ORIGINATOR_CANCEL")),
            ]),
          ),
        ),
        #("Call-ID", Some(doc.String(leg))),
        #("FreeSWITCH-Node", option.map(node, doc.String)),
        #(
          "Server-ID",
          Some(
            doc.String(option.unwrap(context.address, "callcenter-no-reply")),
          ),
        ),
      ]),
    )
  case
    publishers.publish_guarded(
      module: "switch",
      function: "fs_command",
      payload:,
      valid: is_valid,
    )
  {
    Ok(Nil) -> Ok(Nil)
    Error(reason) -> {
      let err = amqp.error_to_string(reason)
      system.log_error(
        "call "
        <> context.call_id
        <> ": could not hang up leg "
        <> leg
        <> ": "
        <> err,
      )
      Error(err)
    }
  }
}

fn switch_of(member: Member) -> Option(String) {
  case doc.get_string(member.call, ["Switch-Nodename"]) {
    Ok("") | Error(Nil) -> None
    Ok(node) -> Some(node)
  }
}

/// Hand the caller back to the callflow action: `member_continue` at its
/// Controller-Queue, answered at this actor's address.
fn continue(
  context: Context,
  handoff: core.Handoff,
  branch: String,
  is_valid: fn() -> Bool,
) -> Result(Nil, String) {
  case handoff.reply_to, context.member {
    "", _ | _, None -> {
      system.log_error(
        "call "
        <> context.call_id
        <> ": no callflow to hand back to on "
        <> branch,
      )
      Error("no_callflow")
    }
    reply_to, Some(member) -> {
      let payload =
        doc.merge(
          amqp.default_headers(
            app: system.category,
            category: system.category,
            name: "member_continue",
          ),
          doc.object_some([
            #("Account-ID", Some(doc.String(member.account_id))),
            #("Queue-ID", Some(doc.String(member.queue_id))),
            #("Call-ID", Some(doc.String(member.call_id))),
            #("Handoff-ID", Some(doc.String(handoff.id))),
            #("Branch", Some(doc.String(branch))),
            #("Reply-To", option.map(context.address, doc.String)),
          ]),
        )
      case
        publishers.publish_to_guarded(
          target: reply_to,
          module: system.category,
          function: "member_continue",
          payload: payload,
          valid: is_valid,
        )
      {
        Ok(Nil) -> Ok(Nil)
        Error(reason) -> {
          let err = amqp.error_to_string(reason)
          system.log_error(
            "call "
            <> member.call_id
            <> ": could not hand it back on "
            <> branch
            <> ": "
            <> err,
          )
          Error(err)
        }
      }
    }
  }
}

/// The flow a caller is resumed at on a branch: the branch's own, or the
/// callflow's default child, which is where the action would have gone on
/// a branch it has no child for.
pub fn resume_flow(branches: Value, branch: String) -> Option(Value) {
  case doc.get(branches, [branch]), doc.get(branches, ["_"]) {
    Ok(flow), _ -> Some(flow)
    Error(Nil), Ok(flow) -> Some(flow)
    Error(Nil), Error(Nil) -> None
  }
}

/// What a caller is resumed with: the `callcenter_departed` action, which
/// marks the channel `Queue-Departed` for the passage as the queue's action
/// would have -- so that a node taking the caller over later finds them
/// handed back already, and does not hand them back twice, and so that this
/// actor, watching the channel (`core.Resumed`), sees the resume was taken
/// -- and goes on to its one child, the branch's flow. `None` when the
/// branch has nowhere to go.
pub fn resumed_flow(handoff: core.Handoff, branch: String) -> Option(Value) {
  resume_flow(handoff.branches, branch)
  |> option.map(fn(flow) {
    doc.object([
      #("module", doc.String("callcenter_departed")),
      #("data", doc.object([#("handoff_id", doc.String(handoff.id))])),
      #("children", doc.object([#("_", flow)])),
    ])
  })
}

/// The callflow action's node is gone: the caller goes on at the branch on
/// whichever callflow node takes the resume. A branch with nowhere to go is
/// the end of the callflow, which hangs up. The core publishes this again
/// while it does not see the resume taken; the hang-up here ends the watch
/// with the channel.
fn resume(
  context: Context,
  handoff: core.Handoff,
  branch: String,
  is_valid: fn() -> Bool,
) -> Result(Nil, String) {
  case context.member, resumed_flow(handoff, branch) {
    None, _ -> Ok(Nil)
    Some(member), None -> {
      system.log(
        "call "
        <> member.call_id
        <> " has nowhere to go on "
        <> branch
        <> ": hanging up",
      )
      case context.caller {
        Some(caller) ->
          run_guarded_call(caller, is_valid, fn(guarded) {
            call.hangup(guarded)
          })
        None -> Ok(Nil)
      }
    }
    Some(member), Some(flow) -> {
      let payload =
        doc.merge(
          amqp.default_headers(
            app: system.category,
            category: "callflow",
            name: "resume",
          ),
          doc.object([
            #("Call", member.call),
            #("Flow", flow),
            #("Call-ID", doc.String(member.call_id)),
          ]),
        )
      case
        publishers.publish_guarded(
          module: "callflow",
          function: "resume",
          payload:,
          valid: is_valid,
        )
      {
        Ok(Nil) -> Ok(Nil)
        Error(reason) -> {
          let err = amqp.error_to_string(reason)
          system.log_error(
            "call "
            <> member.call_id
            <> ": could not resume it on "
            <> branch
            <> ": "
            <> err,
          )
          Error(err)
        }
      }
    }
  }
}

@external(erlang, "callcenter_ffi", "monotonic_ms")
fn monotonic_ms() -> Int

@external(erlang, "callcenter_ffi", "bind_call")
fn bind_call(call_id: String) -> Nil

@external(erlang, "callcenter_ffi", "kapi_payload")
fn kapi_payload(message: Dynamic) -> Result(Dynamic, Nil)

@external(erlang, "callcenter_ffi", "reply_address")
fn reply_address() -> Result(String, Nil)

@external(erlang, "callcenter_ffi", "send_command_guarded")
fn send_command_guarded(
  caller: Call,
  json: String,
  valid: fn() -> Bool,
) -> Result(Nil, String)

@external(erlang, "callcenter_ffi", "run_guarded_call")
fn run_guarded_call(
  caller: Call,
  valid: fn() -> Bool,
  action: fn(Call) -> a,
) -> Result(Nil, String)
