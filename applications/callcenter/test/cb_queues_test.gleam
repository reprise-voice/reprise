//// The queues API: the paths it claims, and who may write to them.

import gleam/list
import gleam/option.{None, Some}
import gleam/result
import kazoo/amqp
import kazoo/crossbar
import kazoo/doc
import kazoo/events
import kazoo/kazoo
import kazoo/testing/fake

import callcenter/agent_state
import callcenter/records
import callcenter/today
import callcenter/types.{Available}
import cb_agents
import cb_queues

pub fn allowed_methods_test() {
  assert cb_queues.allowed_methods([]) == ["GET", "PUT"]
  assert cb_queues.allowed_methods(["q1"]) == ["GET", "POST", "PATCH", "DELETE"]
  assert cb_queues.allowed_methods(["q1", "status"]) == ["GET"]
  assert cb_queues.allowed_methods(["q1", "stats"]) == ["GET"]
  assert cb_queues.allowed_methods(["q1", "eavesdrop"]) == ["PUT"]
  assert cb_queues.allowed_methods(["q1", "pickup"]) == ["PUT"]

  // The tiers are not here: `agents` is a noun of its own, so Crossbar hands
  // `/queues/{id}/agents` to `cb_agents` and this module never sees it.
  assert cb_queues.allowed_methods(["q1", "agents"]) == []

  // Anything else is a 405 before a 404.
  assert cb_queues.allowed_methods(["q1", "wallboard"]) == []
  assert cb_queues.allowed_methods(["q1", "status", "u1"]) == []
}

/// A path that allows no method is a path this module does not serve.
pub fn resource_exists_test() {
  assert cb_queues.resource_exists([])
  assert cb_queues.resource_exists(["q1", "status"])
  assert !cb_queues.resource_exists(["q1", "wallboard"])
  assert !cb_queues.resource_exists(["q1", "agents"])
}

// --- Who may write -----------------------------------------------------------

const account = "4b1f0c2d7e8a9b0c1d2e3f4051627384"

const queue = "37139638ff5b68f155d8445178524df1"

@external(erlang, "crossbar_context_ffi", "context")
fn context_as(
  account_id: String,
  account_admin: Bool,
  superduper_admin: Bool,
) -> crossbar.Context

@external(erlang, "crossbar_context_ffi", "with_verb")
fn with_verb(context: crossbar.Context, verb: String) -> crossbar.Context

@external(erlang, "crossbar_context_ffi", "system_error")
fn system_error(context: crossbar.Context) -> Result(String, Nil)

@external(erlang, "crossbar_context_ffi", "validation_errors")
fn validation_errors(context: crossbar.Context) -> List(#(List(String), String))

/// Who is asking.
type Who {
  Admin
  Superduper
  User
}

/// The document the request is about, as the request found it. It has no
/// `pvt_type` yet, so a validation that ran leaves a mark on it.
fn found() -> doc.Value {
  doc.object([#("_id", doc.String(queue)), #("name", doc.String("Sales"))])
}

/// A request by `who`. Outside a release `load_doc`, `load_merge` and
/// `load_view` answer the context they were given, so a context that
/// arrives holding the document with a success status stands for a load
/// that found it, and what `validate` does around the load is what is seen.
fn request(who: Who, verb: String) -> crossbar.Context {
  let #(admin, superduper) = case who {
    Admin -> #(True, False)
    Superduper -> #(False, True)
    User -> #(False, False)
  }
  context_as(account, admin, superduper)
  |> with_verb(verb)
  |> crossbar.set_req_data(doc.object([#("name", doc.String("Sales"))]))
  |> crossbar.set_doc(found())
  |> crossbar.set_resp_status_success
}

/// Every write to a queue document, with the path it is sent to.
fn writes() -> List(#(String, List(String))) {
  [#("PUT", []), #("POST", [queue]), #("PATCH", [queue]), #("DELETE", [queue])]
}

/// Anybody with a token for the account reads the queues.
pub fn anybody_reads_a_queue_test() {
  let answer = cb_queues.validate(request(User, "GET"), [])
  assert crossbar.is_success(answer)
  assert system_error(answer) == Error(Nil)

  let answer = cb_queues.validate(request(User, "GET"), [queue])
  assert crossbar.is_success(answer)
  assert system_error(answer) == Error(Nil)
  assert crossbar.doc(answer) == found()
}

/// Anybody else is a 403 on every write, before anything about the request
/// is looked at: no validation error, the document as it was found, and a
/// status Crossbar runs no verb after, so nothing is saved or removed.
pub fn a_user_may_not_change_a_queue_test() {
  list.each(writes(), fn(write) {
    let #(verb, tokens) = write
    let answer = cb_queues.validate(request(User, verb), tokens)
    assert system_error(answer) == Ok("forbidden")
    assert !crossbar.is_success(answer)
    assert validation_errors(answer) == []
    assert crossbar.doc(answer) == found()
  })

  // Eavesdrop and pickup are writes too, and are refused here before
  // `supervisor_actions` is reached.
  let answer = cb_queues.validate(request(User, "PUT"), [queue, "eavesdrop"])
  assert system_error(answer) == Ok("forbidden")
  let answer = cb_queues.validate(request(User, "PUT"), [queue, "pickup"])
  assert system_error(answer) == Ok("forbidden")
}

/// An account administrator, or a superduper administrator, creates,
/// changes and removes queues.
pub fn an_administrator_changes_a_queue_test() {
  list.each([Admin, Superduper], fn(who) {
    list.each(writes(), fn(write) {
      let #(verb, tokens) = write
      let answer = cb_queues.validate(request(who, verb), tokens)
      assert crossbar.is_success(answer)
      assert system_error(answer) == Error(Nil)
    })

    // Creating and replacing type the document, which is the validation
    // having run.
    let answer = cb_queues.validate(request(who, "PUT"), [])
    assert doc.get_string(crossbar.doc(answer), ["pvt_type"]) == Ok("queue")
    let answer = cb_queues.validate(request(who, "POST"), [queue])
    assert doc.get_string(crossbar.doc(answer), ["pvt_type"]) == Ok("queue")
    let answer = cb_queues.validate(request(who, "PATCH"), [queue])
    assert doc.get_string(crossbar.doc(answer), ["pvt_type"]) == Ok("queue")
  })
}

// --- Today's totals -----------------------------------------------------------

const noon = 63_965_332_800

fn day() -> today.Day {
  today.Day(from: noon - 43_200, timezone: "Etc/UTC")
}

/// The queue's own service level is what its calls are held to.
pub fn stats_answer_the_queue_as_it_is_set_test() {
  let queue =
    doc.set(found(), ["service_level", "answer_within"], doc.Int(10))
    |> doc.set(["service_level", "goal"], doc.Int(90))
  let row =
    doc.object([
      #(
        "value",
        doc.object([
          #("joined", doc.Int(noon)),
          #("answered", doc.Int(noon + 15)),
        ]),
      ),
    ])
  let answer =
    request(User, "GET")
    |> crossbar.set_doc(queue)
    |> cb_queues.stats_with(
      fn(_, _) { Ok([row]) },
      _,
      "a1",
      "set",
      day(),
      noon + 60,
    )
  assert crossbar.is_success(answer)
  let data = crossbar.resp_data(answer)
  assert doc.get_int(data, ["answered"]) == Ok(1)
  assert doc.get_int(data, ["service_level", "percent"]) == Ok(0)
  assert doc.get_int(data, ["service_level", "goal"]) == Ok(90)
}

/// A database that did not answer is an error, not a day without calls.
pub fn stats_that_could_not_be_read_are_an_error_test() {
  let answer =
    cb_queues.stats_with(
      fn(_, _) { Error(kazoo.Unavailable) },
      request(User, "GET"),
      "a1",
      "unread",
      day(),
      noon,
    )
  assert system_error(answer) == Ok("datastore_unreachable")
  assert !crossbar.is_success(answer)
}

// --- Live state ---------------------------------------------------------------

const jane = "jane"

const john = "john"

const bob = "bob"

/// The account's agents, by id, as `callcenter_account.json` emits them.
fn agents_view() -> fake.View {
  fake.Valued(
    name: "callcenter/agents",
    doc_type: "callcenter_agent",
    key: fn(d) { doc.get_string(d, ["agent_id"]) |> result.map(doc.String) },
    value: fn(d) { d },
  )
}

/// Three agents on the queue, in two levels: Jane and John chose to be
/// available, John's user has been disabled since, and Bob never logged in.
fn staffed() -> #(kazoo.Kazoo, crossbar.Context) {
  let f = fake.new_with_views([agents_view()])
  let db = kazoo.account_db(account)
  let user = fn(id, fields) {
    fake.put_doc(
      f,
      db,
      doc.object([
        #("_id", doc.String(id)),
        #("pvt_type", doc.String("user")),
        ..fields
      ]),
    )
  }
  user(jane, [])
  user(john, [])
  user(bob, [])
  let kz = fake.kazoo(f)
  list.each([jane, john], fn(id) {
    let assert Ok(_) =
      agent_state.set(kz, account, id, to: Available, source: agent_state.ui)
  })
  user(john, [#("enabled", doc.Bool(False))])

  let document =
    doc.set(
      found(),
      ["agents"],
      doc.List([
        cb_agents.tier(bob, 2, 1),
        cb_agents.tier(john, 1, 2),
        cb_agents.tier(jane, 1, 1),
      ]),
    )
  #(kz, request(User, "GET") |> crossbar.set_doc(document))
}

/// A `status_resp` from the node holding the shard.
fn holder(queues: List(doc.Value)) -> doc.Value {
  doc.object([#("Queues", doc.List(queues))])
}

fn agents_shown(answer: crossbar.Context) -> List(#(String, String)) {
  let assert Ok(agents) = doc.get_list(crossbar.resp_data(answer), ["agents"])
  list.map(agents, fn(agent) {
    let assert Ok(id) = doc.get_string(agent, ["agent_id"])
    let assert Ok(availability) = doc.get_string(agent, ["availability"])
    #(id, availability)
  })
}

/// Every switch answered: Jane is on nothing, Bob on a call of his own.
fn switches() -> Result(events.Channels, amqp.Error) {
  Ok(events.Channels([on_a_call(bob)], complete: True))
}

fn on_a_call(agent_id: String) -> events.Channel {
  events.Channel(
    call_id: "leg-" <> agent_id,
    account_id: Some(account),
    owner_id: Some(agent_id),
    authorizing_id: None,
    authorizing_type: None,
    other_leg: None,
    answered: True,
    bridge_id: None,
    media_node: None,
    elapsed_s: None,
    doc: doc.object([]),
  )
}

fn activities_shown(answer: crossbar.Context) -> List(#(String, doc.Value)) {
  let assert Ok(agents) = doc.get_list(crossbar.resp_data(answer), ["agents"])
  list.map(agents, fn(agent) {
    let assert Ok(id) = doc.get_string(agent, ["agent_id"])
    let assert Ok(activity) = doc.get(agent, ["activity"])
    #(id, activity)
  })
}

/// No dispatcher runs until an account's first caller, and the node holding
/// the shard then names no queue. The agents are there all the same, in tier
/// order, with what they chose and what the switches have them on. One whose
/// user is disabled is logged out, as a dispatcher shows them.
pub fn a_quiet_queue_shows_its_agents_test() {
  let #(kz, loaded) = staffed()
  let answer =
    cb_queues.status_with(
      kz,
      loaded,
      account,
      queue,
      Ok([holder([])]),
      switches,
    )
  assert crossbar.is_success(answer)
  let data = crossbar.resp_data(answer)
  assert doc.get_string(data, ["queue_id"]) == Ok(queue)
  assert doc.get_list(data, ["waiting"]) == Ok([])
  assert agents_shown(answer)
    == [#(jane, "available"), #(john, "logged_out"), #(bob, "logged_out")]
  assert activities_shown(answer)
    == [
      #(jane, doc.String("idle")),
      #(john, doc.String("idle")),
      #(bob, doc.String("on_call")),
    ]

  let assert Ok([first, ..]) = doc.get_list(data, ["agents"])
  assert doc.get_int(first, ["tier_level"]) == Ok(1)
  assert doc.get_int(first, ["tier_position"]) == Ok(1)
  assert doc.get_int(first, ["answered"]) == Ok(0)
  // A dispatcher's to say, so there and null.
  assert doc.get(first, ["tier_state"]) == Ok(doc.Null)
  assert doc.get(first, ["call_id"]) == Ok(doc.Null)
}

/// A switch that did not answer may have an agent on a call: only the agents
/// the others named are known to be doing anything.
pub fn an_agent_no_switch_vouches_for_is_not_idle_test() {
  let #(kz, loaded) = staffed()
  let shown = fn(channels) {
    cb_queues.status_with(kz, loaded, account, queue, Ok([holder([])]), fn() {
      channels
    })
    |> activities_shown
  }
  assert shown(Ok(events.Channels([on_a_call(bob)], complete: False)))
    == [#(jane, doc.Null), #(john, doc.Null), #(bob, doc.String("on_call"))]
  assert shown(Error(amqp.NoAnswer))
    == [#(jane, doc.Null), #(john, doc.Null), #(bob, doc.Null)]
}

/// A dispatcher too busy to answer, or nobody answering at all, is not a
/// quiet account: an agent may be on a queue call, so nothing is said about
/// their phones or their call, and the switches are not asked.
pub fn a_busy_dispatcher_leaves_the_activity_unsaid_test() {
  let #(kz, loaded) = staffed()
  let busy = doc.set(holder([]), ["Busy"], doc.Bool(True))
  list.each([Ok([busy]), Ok([]), Error(amqp.NoAnswer)], fn(answered) {
    let answer =
      cb_queues.status_with(kz, loaded, account, queue, answered, fn() {
        panic as "the switches were asked"
      })
    assert crossbar.is_success(answer)
    assert agents_shown(answer)
      == [#(jane, "available"), #(john, "logged_out"), #(bob, "logged_out")]
    let assert Ok([first, ..]) =
      doc.get_list(crossbar.resp_data(answer), ["agents"])
    assert doc.get(first, ["activity"]) == Ok(doc.Null)
    assert doc.get(first, ["tier_state"]) == Ok(doc.Null)
    // Left out and not null, which would say that there is no call.
    assert doc.get(first, ["call_id"]) == Error(Nil)
    assert doc.get(first, ["queue_id"]) == Error(Nil)
    assert doc.get(first, ["connected"]) == Error(Nil)
  })
}

/// Availability nobody could read is an error, not a queue of agents who are
/// all logged out.
pub fn agents_that_could_not_be_read_are_an_error_test() {
  let #(kz, loaded) = staffed()
  let unread =
    kazoo.Kazoo(
      ..kz,
      datamgr: kazoo.Datamgr(..kz.datamgr, get_results: fn(_, _, _) {
        Error(kazoo.Unavailable)
      }),
    )
  let answer =
    cb_queues.status_with(
      unread,
      loaded,
      account,
      queue,
      Ok([holder([])]),
      switches,
    )
  assert system_error(answer) == Ok("datastore_unreachable")
  assert !crossbar.is_success(answer)
}

/// The agents are read together: one who never logged in has no document,
/// which nothing caches, and is not looked for on every poll.
pub fn an_agent_who_never_logged_in_is_not_looked_for_test() {
  let #(kz, loaded) = staffed()
  let watched =
    kazoo.Kazoo(
      ..kz,
      datamgr: kazoo.Datamgr(..kz.datamgr, open_cache_doc: fn(db, id) {
        assert id != records.agent_document_id(bob)
        kz.datamgr.open_cache_doc(db, id)
      }),
    )
  assert cb_queues.status_with(
      watched,
      loaded,
      account,
      queue,
      Ok([holder([])]),
      switches,
    )
    |> crossbar.is_success
}

/// What a dispatcher says about the queue is the answer, and nothing is
/// added to it from the database.
pub fn a_dispatchers_answer_is_the_answer_test() {
  let #(kz, loaded) = staffed()
  let entry =
    doc.object([
      #("Queue-ID", doc.String(queue)),
      #("Waiting", doc.List([])),
      #(
        "Agents",
        doc.List([
          doc.object([
            #("Agent-ID", doc.String(jane)),
            #("Availability", doc.String("on_break")),
          ]),
        ]),
      ),
    ])
  let answer =
    cb_queues.status_with(
      kz,
      loaded,
      account,
      queue,
      Ok([holder([entry])]),
      switches,
    )
  assert agents_shown(answer) == [#(jane, "on_break")]
}

/// A broker that is not there is an error, not a queue with nobody waiting.
pub fn status_without_a_broker_is_an_error_test() {
  let #(kz, loaded) = staffed()
  let answer =
    cb_queues.status_with(
      kz,
      loaded,
      account,
      queue,
      Error(amqp.Unavailable),
      switches,
    )
  assert system_error(answer) == Ok("datastore_unreachable")
}
