//// Asking the cluster what is happening right now.
////
//// Waiting callers and the agents being tried are not in a database: they
//// are in the node that holds the account's shard. `status_req` asks, and
//// only that node answers -- every other node answers nothing at all -- so
//// one answer is the whole picture and the collection stops at the first.
////
//// The answer comes back in the wire's own spelling, `Queue-ID` and
//// `Joined-Timestamp`, because that is what the schema and the WebSocket
//// carry. Crossbar answers in the API's, so the rendering here is the
//// translation and the only place it happens.

import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import kazoo/amqp
import kazoo/doc.{type Value}

/// How long Crossbar waits for the node that holds the shard. One node
/// answers; the rest are silent, so this is a round trip and not a sweep.
pub const timeout_ms = 3000

/// Ask about an account, or about one of its queues.
pub fn ask(
  account_id: String,
  queue_id: Option(String),
) -> Result(List(Value), amqp.Error) {
  amqp.call_collect(
    module: "callcenter",
    function: "status_req",
    payload: request(account_id, queue_id),
    until: amqp.Count(1),
    timeout: timeout_ms,
  )
}

/// How much detail a `status_req` asks the shard holder to return.
pub type Detail {
  /// Full waiting and agent lists plus `On-Queue-Call` (UI, lamps, maintenance).
  Full
  /// Counts only (`Waiting-Count` and, when vouched, `Agents-Available`);
  /// skips sorting/rendering waiting and agent lists and skips `On-Queue-Call`.
  Counts
  /// Waiting count only (`Waiting-Count`); also skips reading agent activity
  /// and agent availability documents.
  WaitingOnly
}

/// Wire spelling of `Detail` in `kapi.callcenter.status_req`.
pub fn detail_to_string(detail: Detail) -> String {
  case detail {
    Full -> "full"
    Counts -> "counts"
    WaitingOnly -> "waiting"
  }
}

/// Parse the wire spelling of `Detail`, defaulting unknown/omitted values to
/// `Full` so older requesters keep receiving full responses.
pub fn detail_from_string(value: String) -> Detail {
  case value {
    "counts" -> Counts
    "waiting" -> WaitingOnly
    _full -> Full
  }
}

/// Read the requested detail out of a `status_req` payload.
pub fn detail_of(request: Value) -> Detail {
  doc.get_string(request, ["Detail"])
  |> result.map(detail_from_string)
  |> result.unwrap(Full)
}

/// The request, as `kapi.callcenter.status_req` validates it (full detail).
pub fn request(account_id: String, queue_id: Option(String)) -> Value {
  request_with(account_id, queue_id, Full)
}

/// The request with an explicit detail level. `Full` omits `Detail` so the
/// wire shape stays identical to older releases.
pub fn request_with(
  account_id: String,
  queue_id: Option(String),
  detail: Detail,
) -> Value {
  let detail_field = case detail {
    Full -> None
    Counts | WaitingOnly -> Some(doc.String(detail_to_string(detail)))
  }
  doc.merge(
    amqp.default_headers("callcenter", "callcenter", "status_req"),
    doc.object_some([
      #("Account-ID", Some(doc.String(account_id))),
      #("Queue-ID", option.map(queue_id, doc.String)),
      #("Detail", detail_field),
    ]),
  )
}

/// Every queue any answer described. A node that does not hold the shard
/// answers nothing and a holder with no dispatcher for the account answers
/// an empty list, so this is a flatten and not a merge.
pub fn queues(answers: List(Value)) -> List(Value) {
  list.flat_map(answers, fn(answer) {
    doc.get_list(answer, ["Queues"]) |> result.unwrap([])
  })
}

/// One queue's live state, or nothing when nobody is dispatching it.
pub fn queue(answers: List(Value), queue_id: String) -> Option(Value) {
  queues(answers)
  |> list.filter(fn(entry) {
    doc.get_string(entry, ["Queue-ID"]) == Ok(queue_id)
  })
  |> list.first
  |> option.from_result
}

/// Whether the node holding the account's shard answered that nobody is
/// dispatching the account. Not so when nobody answered at all, nor when the
/// holder answered for a dispatcher too busy to (`Busy`): there may be
/// callers waiting and agents on calls then, and nothing is known of them.
pub fn quiet(answers: List(Value)) -> Bool {
  answers != []
  && queues(answers) == []
  && !list.any(answers, fn(answer) {
    doc.get_bool(answer, ["Busy"]) == Ok(True)
  })
}

/// The call ids of the callers waiting in one queue, as the node dispatching
/// it listed them. A queue nobody described has nobody waiting in it.
pub fn waiting_calls(answers: List(Value), queue_id: String) -> List(String) {
  case queue(answers, queue_id) {
    None -> []
    Some(entry) ->
      doc.get_list(entry, ["Waiting"])
      |> result.unwrap([])
      |> list.filter_map(fn(waiting) { doc.get_string(waiting, ["Call-ID"]) })
  }
}

/// What each agent is doing, across every queue in the answers. Activity is
/// per user and not per queue, so the first mention of an agent is as good
/// as any other.
pub fn activities(answers: List(Value)) -> Dict(String, String) {
  queues(answers)
  |> list.flat_map(fn(entry) {
    doc.get_list(entry, ["Agents"]) |> result.unwrap([])
  })
  |> list.fold(dict.new(), fn(seen, agent) {
    case
      doc.get_string(agent, ["Agent-ID"]),
      doc.get_string(agent, ["Activity"])
    {
      Ok(agent_id), Ok(activity) -> dict.insert(seen, agent_id, activity)
      _, _ -> seen
    }
  })
}

/// The agents the answering node has on a queue call: answered, and not yet
/// ended. Nobody when nobody answered, which is what a cluster where nobody
/// holds the account's shard says.
pub fn on_queue_call(answers: List(Value)) -> List(String) {
  answers
  |> list.flat_map(fn(answer) { doc.strings(answer, ["On-Queue-Call"]) })
  |> list.unique
}

/// One queue's live state as the API answers it: the wire's capitals and
/// hyphens become the API's own names.
pub fn to_api(entry: Value) -> Value {
  doc.object([
    #("queue_id", doc.get(entry, ["Queue-ID"]) |> result.unwrap(doc.Null)),
    #(
      "waiting",
      doc.List(
        doc.get_list(entry, ["Waiting"])
        |> result.unwrap([])
        |> list.map(waiting_to_api),
      ),
    ),
    #(
      "agents",
      doc.List(
        doc.get_list(entry, ["Agents"])
        |> result.unwrap([])
        |> list.map(agent_to_api),
      ),
    ),
  ])
}

fn waiting_to_api(waiting: Value) -> Value {
  renamed(waiting, [
    #("Call-ID", "call_id"),
    #("Caller-ID-Name", "caller_id_name"),
    #("Caller-ID-Number", "caller_id_number"),
    #("Joined-Timestamp", "joined_timestamp"),
    #("Media-Node", "media_node"),
    #("Offered-To", "offered_to"),
    #("Position", "position"),
  ])
}

/// An agent whose activity nobody knows has a `null` activity and none of the
/// three fields of a queue call: a `null` `call_id` says there is no call,
/// and that is not known either.
fn agent_to_api(agent: Value) -> Value {
  let call = case doc.get(agent, ["Activity"]) {
    Ok(_known) -> [
      #("Call-ID", "call_id"),
      #("Connected", "connected"),
      #("Queue-ID", "queue_id"),
    ]
    Error(Nil) -> []
  }
  renamed(agent, [
    #("Activity", "activity"),
    #("Agent-ID", "agent_id"),
    #("Answered", "answered"),
    #("Availability", "availability"),
    #("Last-Call-End", "last_call_end"),
    #("Missed", "missed"),
    #("Tier-Level", "tier_level"),
    #("Tier-Position", "tier_position"),
    #("Tier-State", "tier_state"),
    ..call
  ])
}

/// The named fields, under their API names, with a `null` for the ones the
/// answer left out so that a client sees the same shape every time.
fn renamed(value: Value, names: List(#(String, String))) -> Value {
  doc.object(
    list.map(names, fn(pair) {
      let #(from, to) = pair
      #(to, doc.get(value, [from]) |> result.unwrap(doc.Null))
    }),
  )
}
