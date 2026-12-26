//// Answering "what is happening in this account right now".
////
//// A `status_req` goes out on `callcenter.status.<account>`, so every node
//// running the application sees it. Exactly one of them holds the account's
//// shard, and that one answers; the rest say nothing at all. The requester
//// collects with `call_collect` and a count of one, so it gets the one real
//// answer and stops (14.6).
////
//// Holding the shard is the test, and not running a dispatcher for the
//// account. A dispatcher exists only once somebody has waited, so the node
//// that answers is often a node with nothing to report -- and an empty
//// answer given at once is the whole point: it is what keeps the first
//// caller of the day, and every live view on a quiet account, from waiting
//// out the collection's timeout for an answer nobody was going to send.
////
//// The answer goes back to the requester's own queue rather than on the
//// account's status key, because it is an answer to one question and not an
//// event: broadcasting it would hand every other subscriber a reply to
//// something they did not ask.
////
//// The work is done in a process of its own. The rule for a listener closure
//// is that it is quick, and this one would otherwise wait on a shard actor,
//// a dispatcher and a datastore read per agent while the node's whole status
//// feed stopped behind it.
////
//// The holder gives its dispatcher `holder_timeout_ms` and no more, which is
//// well under the requester's `status_query.timeout_ms`. A dispatcher busy
//// past that is answered for with what the holder knows -- the account is
//// here, and nothing about its queues -- rather than with silence, which cost
//// every caller entering the queue the requester's whole timeout for
//// nothing. An answer naming no queue is "not said" on the call path, never
//// zero (`cf_callcenter.status_of`), so a caller is never turned away by it.

import callcenter/ask
import callcenter/dispatcher
import callcenter/fields
import callcenter/metrics
import callcenter/shard
import callcenter/shards
import callcenter/status_query
import callcenter/system
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/supervision
import gleam/result
import gleam/string
import kazoo/amqp
import kazoo/doc.{type Value}
import kazoo/listener.{Limited}

/// How long the node holding the shard waits for its dispatcher, for both
/// of its questions together. A third of the requester's timeout, so that
/// the answer, busy or not, is there before the requester gives up.
pub const holder_timeout_ms = 1000

/// The listener as a supervised child.
pub fn supervised(count: Int) -> supervision.ChildSpecification(Nil) {
  responder(count)
  |> listener.supervised
  |> supervision.map_data(fn(_server) { Nil })
}

/// The listener itself, described and not started.
///
/// A transient queue named by the broker: a status question that arrived
/// while this node was down has no answer worth giving late.
pub fn responder(count: Int) -> listener.Listener {
  listener.new()
  |> listener.binding("callcenter", [
    listener.restrict_to(["status"]),
  ])
  |> listener.queue(
    name: "",
    durable: False,
    exclusive: False,
    auto_delete: True,
    ttl: Limited(60_000),
    max_length: Limited(1000),
  )
  |> listener.on_event(fn(request, _delivery) { asked(request, count) })
}

/// A question arrived. Answer it if this node is the one dispatching for the
/// account, and say nothing if it is not.
pub fn asked(request: Value, count: Int) -> Nil {
  case account_of(request), reply_to(request) {
    Some(account_id), Some(server_id) -> {
      system.log(
        "status_req for account " <> account_id <> " from " <> server_id,
      )
      let _ =
        process.spawn_unlinked(fn() {
          answer(request, account_id, server_id, count)
        })
      Nil
    }
    _incomplete, _ -> Nil
  }
}

/// What this node has to say about an account, or nothing when it is not the
/// node that would know.
///
/// Holding the shard is what makes a node the one that knows, and that is
/// not the same as running a dispatcher: a dispatcher starts on an account's
/// first waiting caller since the shard was taken, so an account nobody has
/// called yet has none. Answering only when there is one
/// leaves every first caller and every live view on a quiet account waiting
/// out the collection's whole timeout for an answer that was never coming --
/// three seconds on the way into a queue that was ready for them.
///
/// So a shard holder with no dispatcher answers as well, with the empty list
/// that says exactly what it knows: nobody is waiting here.
pub type View {
  /// This node holds the shard; here is what is happening in it, and who is
  /// on a queue call, which is what a login lamp probe answered elsewhere
  /// asks for.
  Dispatching(queues: List(Value), on_queue_call: List(String))
  /// This node holds the shard and nobody is waiting in the account at all.
  Quiet
  /// This node holds the shard, and its dispatcher did not answer within
  /// `holder_timeout_ms`. What is waiting is not known, and the answer says
  /// nothing about any queue: not said, which is not zero. It carries `Busy`
  /// so that a screen does not take it for a quiet account.
  Busy
  /// Some other node holds the shard. Nothing to say.
  Elsewhere
}

/// The `Queues` an answer carries, or nothing when there is no answer to
/// give.
pub fn queues_of(view: View) -> Option(List(Value)) {
  case view {
    Dispatching(queues, _) -> Some(queues)
    Quiet | Busy -> Some([])
    Elsewhere -> None
  }
}

/// The `On-Queue-Call` an answer carries: nobody, unless a dispatcher here
/// has somebody on a call.
pub fn on_queue_call_of(view: View) -> List(String) {
  case view {
    Dispatching(_, on_queue_call) -> on_queue_call
    Quiet | Busy | Elsewhere -> []
  }
}

fn view(request: Value, account_id: String, shard_id: Int) -> View {
  let detail = status_query.detail_of(request)
  view_with(
    fn(timeout_ms) { shard.lookup_dispatcher(shard_id, account_id, timeout_ms) },
    queue_of(request),
    detail,
    holder_timeout_ms,
    monotonic_ms,
  )
}

/// Resolve one status request under a single end-to-end budget covering both
/// the shard ownership/dispatcher lookup and the dispatcher ask(s).
pub fn view_with(
  lookup: fn(Int) -> shard.Lookup,
  queue_id: Option(String),
  detail: status_query.Detail,
  budget_ms: Int,
  now_ms: fn() -> Int,
) -> View {
  let cutoff = now_ms() + budget_ms
  case lookup(budget_ms) {
    shard.NotHeld -> Elsewhere
    shard.NotDispatched -> Quiet
    shard.TimedOut -> {
      metrics.inc(metrics.status_busy)
      system.log_error(
        "the shard did not answer a status_req within "
        <> int.to_string(budget_ms)
        <> " ms: answering that nothing is known",
      )
      Busy
    }
    shard.Found(to) -> {
      let left = cutoff - now_ms()
      case left > 0 {
        True -> ask_dispatcher_with(to, queue_id, detail, left)
        False -> {
          metrics.inc(metrics.status_busy)
          system.log_error(
            "the status_req budget expired during shard lookup: answering that nothing is known",
          )
          Busy
        }
      }
    }
  }
}

/// What a dispatcher of this node's says, within `budget_ms` for both
/// questions (full detail).
pub fn ask_dispatcher(
  to: Subject(dispatcher.Message),
  queue_id: Option(String),
  budget_ms: Int,
) -> View {
  ask_dispatcher_with(to, queue_id, status_query.Full, budget_ms)
}

/// What a dispatcher of this node's says at the requested detail level within
/// `budget_ms`.
///
/// `Counts` and `WaitingOnly` omit on-call details and do not
/// sort or render waiting or agent lists.
pub fn ask_dispatcher_with(
  to: Subject(dispatcher.Message),
  queue_id: Option(String),
  detail: status_query.Detail,
  budget_ms: Int,
) -> View {
  case budget_ms <= 0 {
    True -> {
      metrics.inc(metrics.status_busy)
      Busy
    }
    False -> {
      // Full status and its on-call list must describe the same instant.
      let ask_result = case detail {
        status_query.Full ->
          ask.call(to, budget_ms, dispatcher.Status(queue_id, _))
        status_query.Counts | status_query.WaitingOnly ->
          ask.call(to, budget_ms, dispatcher.StatusCounts(
            queue_id,
            detail == status_query.Counts,
            _,
          ))
          |> result.map(fn(queues) { #(queues, []) })
      }
      case ask_result {
        Ok(#(queues, on_call)) -> Dispatching(queues, on_call)
        Error(ask.Exited(_)) -> Quiet
        Error(ask.NoReply) -> {
          metrics.inc(metrics.status_busy)
          system.log_error(
            "the dispatcher did not answer a status_req within "
            <> int.to_string(budget_ms)
            <> " ms: answering that nothing is known",
          )
          Busy
        }
      }
    }
  }
}

@external(erlang, "callcenter_ffi", "monotonic_ms")
fn monotonic_ms() -> Int

fn answer(
  request: Value,
  account_id: String,
  server_id: String,
  count: Int,
) -> Nil {
  let started = metrics.monotonic_us()
  let shard_id = shards.of_account(account_id, count)
  let view = view(request, account_id, shard_id)
  case response(request, account_id, shard_id, view) {
    None -> Nil
    Some(payload) -> {
      case metrics.is_enabled() {
        True -> {
          metrics.inc(metrics.status_resp_total)
          metrics.inc_by(
            metrics.status_resp_bytes,
            string.byte_size(doc.to_string(payload)),
          )
          metrics.observe(
            metrics.hist_status_req_us,
            metrics.monotonic_us() - started,
          )
        }
        False -> Nil
      }
      let _ =
        amqp.publish_to(
          target: server_id,
          module: "callcenter",
          function: "status_resp",
          payload: payload,
        )
      Nil
    }
  }
}

/// The answer a view is, or nothing when there is no answer to give.
pub fn response(
  request: Value,
  account_id: String,
  shard_id: Int,
  view: View,
) -> Option(Value) {
  use queues <- option.map(queues_of(view))
  let on_queue_call = case status_query.detail_of(request) {
    status_query.Full ->
      Some(doc.List(list.map(on_queue_call_of(view), doc.String)))
    status_query.Counts | status_query.WaitingOnly -> None
  }
  doc.merge(
    amqp.default_headers(system.category, "callcenter", "status_resp"),
    doc.object_some([
      #("Account-ID", Some(doc.String(account_id))),
      #("Node", Some(doc.String(system.node_name()))),
      #("Shard", Some(doc.Int(shard_id))),
      #("Queues", Some(doc.List(queues))),
      #("On-Queue-Call", on_queue_call),
      // An empty `Queues` is a quiet account's answer too, and there it is
      // known that nobody is dispatching. This says that it is not.
      #("Busy", case view {
        Busy -> Some(doc.Bool(True))
        Dispatching(..) | Quiet | Elsewhere -> None
      }),
      // The request's own identifier, echoed. `kz_amqp_worker`
      // collects only the answers whose `Msg-ID` is the one it asked
      // with; without this the answer arrives on the requester's
      // queue and is dropped, and every live view times out empty.
      #("Msg-ID", option.map(msg_id(request), doc.String)),
    ]),
  )
}

fn msg_id(request: Value) -> Option(String) {
  fields.some_string(request, ["Msg-ID"])
}

fn account_of(request: Value) -> Option(String) {
  fields.some_string(request, ["Account-ID"])
}

fn queue_of(request: Value) -> Option(String) {
  fields.some_string(request, ["Queue-ID"])
}

fn reply_to(request: Value) -> Option(String) {
  fields.some_string(request, ["Server-ID"])
}

/// Ask the cluster about an account, for `sup` and for anything that is not
/// Crossbar.
///
/// One answer is expected, because one node is dispatching. A cluster where
/// nobody holds the account's shard answers nothing, which the timeout turns
/// into an empty list rather than an error.
pub fn ask(account_id: String, queue_id: Option(String)) -> List(Value) {
  status_query.ask(account_id, queue_id)
  |> result.unwrap([])
  |> status_query.queues
}
