//// What a television is answered.

import gleam/list
import gleam/option.{None, Some}
import gleam/result
import kazoo/amqp
import kazoo/crossbar.{type Context}
import kazoo/doc.{type Value}
import kazoo/kazoo.{type Kazoo}
import kazoo/testing/fake

import cb_wallboard_display.{Sources}
import support/screen_store.{account, jane, john, sales, support}

@external(erlang, "crossbar_context_ffi", "context")
fn context_as(
  account_id: String,
  account_admin: Bool,
  superduper_admin: Bool,
) -> Context

@external(erlang, "crossbar_context_ffi", "with_verb")
fn with_verb(context: Context, verb: String) -> Context

@external(erlang, "crossbar_context_ffi", "with_nouns")
fn with_nouns(context: Context, nouns: List(#(String, List(String)))) -> Context

@external(erlang, "crossbar_context_ffi", "with_req_header")
fn with_req_header(context: Context, name: String, value: String) -> Context

@external(erlang, "crossbar_context_ffi", "system_error")
fn system_error(context: Context) -> Result(String, Nil)

@external(erlang, "crossbar_context_ffi", "error_code")
fn error_code(context: Context) -> Result(Int, Nil)

fn request(verb: String, key: String) -> Context {
  crossbar.new()
  |> with_nouns([#("wallboard_display", [])])
  |> with_verb(verb)
  |> with_req_header(cb_wallboard_display.key_header, key)
}

/// What the dispatcher says of both queues: Jane on a call from Support, and
/// one caller waiting there.
fn live() -> List(Value) {
  let queue = fn(id, waiting, agents) {
    doc.object([
      #("Queue-ID", doc.String(id)),
      #("Waiting", doc.List(waiting)),
      #("Agents", doc.List(agents)),
    ])
  }
  [
    doc.object([
      #(
        "Queues",
        doc.List([
          queue(
            support,
            [
              doc.object([
                #("Call-ID", doc.String("c1")),
                #("Caller-ID-Name", doc.String("Ann Caller")),
                #("Caller-ID-Number", doc.String("+15550100")),
              ]),
            ],
            [
              doc.object([
                #("Agent-ID", doc.String(jane)),
                #("Activity", doc.String("on_call")),
              ]),
            ],
          ),
          queue(sales, [], []),
        ]),
      ),
    ]),
  ]
}

fn show(kz: Kazoo, key: String) -> Context {
  show_from(kz, key, Ok(live()))
}

fn show_from(
  kz: Kazoo,
  key: String,
  status: Result(List(Value), amqp.Error),
) -> Context {
  let sources =
    Sources(status: fn(_, _) { status }, today: fn(_) { fn(_, _) { Ok([]) } })
  cb_wallboard_display.validate_with(kz, sources, request("GET", key), [])
}

fn text(value: Value, path: List(String)) -> String {
  doc.get_string(value, path) |> result.unwrap("")
}

fn each(value: Value, key: String) -> List(Value) {
  doc.get_list(value, [key]) |> result.unwrap([])
}

pub fn the_noun_is_the_whole_path_test() {
  assert cb_wallboard_display.allowed_methods([]) == ["GET", "PUT"]
  assert cb_wallboard_display.resource_exists([])
  assert !cb_wallboard_display.resource_exists(["queues"])
  assert cb_wallboard_display.authenticate(request("GET", ""))
  let nested =
    context_as(account, True, True)
    |> with_nouns([#("wallboard_display", []), #("accounts", [account])])
  assert !cb_wallboard_display.authenticate(nested)
  assert !cb_wallboard_display.is_alone(nested)
}

/// From asking for a code to showing the board, over the API alone.
pub fn a_television_is_answered_a_code_and_then_waits_test() {
  let kz = fake.kazoo(screen_store.new())
  let asked =
    crossbar.resp_data(cb_wallboard_display.put_with(kz, request("PUT", "")))
  assert text(asked, ["state"]) == "waiting"
  assert doc.get_int(asked, ["expires_in"]) == Ok(600)
  let waiting = crossbar.resp_data(show(kz, text(asked, ["key"])))
  assert text(waiting, ["state"]) == "waiting"
  assert text(waiting, ["code"]) == text(asked, ["code"])
  assert doc.get(waiting, ["queues"]) == Error(Nil)
}

pub fn a_screen_is_answered_its_board_test() {
  let kz = fake.kazoo(screen_store.new())
  let #(id, key) =
    screen_store.pair(kz, [
      #("wallboard_id", doc.String(screen_store.support_board)),
    ])
  let answer = show(kz, key)
  assert crossbar.is_success(answer)
  let board = crossbar.resp_data(answer)
  assert text(board, ["state"]) == "paired"
  assert text(board, ["key"]) == key
  assert text(board, ["screen", "id"]) == id
  assert text(board, ["screen", "name"]) == "Lobby"
  assert doc.get(board, ["screen", "pvt_key_hash"]) == Error(Nil)
  assert text(board, ["wallboard", "id"]) == screen_store.support_board
  assert doc.get(board, ["wallboard", "pvt_type"]) == Error(Nil)
  assert text(board, ["account", "id"]) == account

  // Sales is not on the board, whatever the dispatcher answered.
  let assert [queue] = each(board, "queues")
  assert text(queue, ["id"]) == support
  assert text(queue, ["name"]) == "Support"
  assert doc.get_int(queue, ["stats", "answered"]) == Ok(0)
  let assert Ok([caller]) = doc.get_list(queue, ["status", "waiting"])
  assert text(caller, ["caller_id_name"]) == "Ann Caller"
  assert text(caller, ["caller_id_number"]) == "+15550100"

  // The board says not to name its agents.
  let assert [agent] = each(board, "agents")
  assert text(agent, ["id"]) == jane
  assert text(agent, ["activity"]) == "on_call"
  assert text(agent, ["availability"]) == "logged_out"
  assert doc.get(agent, ["first_name"]) == Error(Nil)
}

/// Named, and with nothing else about them a board has no use for.
pub fn an_agent_is_named_and_no_more_test() {
  let kz = fake.kazoo(screen_store.new())
  let #(_, key) = screen_store.pair(kz, [#("queue_id", doc.String(support))])
  let board = crossbar.resp_data(show(kz, key))
  assert doc.get(board, ["wallboard"]) == Ok(doc.Null)
  let assert [agent] = each(board, "agents")
  assert text(agent, ["first_name"]) == "Jane"
  list.each(["email", "username", "presence_id"], fn(field) {
    assert doc.get(agent, [field]) == Error(Nil)
  })
}

/// Nobody waiting, as a queue's own status says of a dispatcher that is
/// restarting; but no broker at all is an error, and not an empty queue.
pub fn a_dispatcher_that_does_not_answer_test() {
  let kz = fake.kazoo(screen_store.new())
  let #(_, key) = screen_store.pair(kz, [])
  let quiet = show_from(kz, key, Ok([]))
  assert crossbar.is_success(quiet)
  let queues = each(crossbar.resp_data(quiet), "queues")
  assert list.map(queues, text(_, ["name"])) == ["Sales", "Support"]
  assert list.map(queues, fn(queue) {
      doc.get_list(queue, ["status", "waiting"])
    })
    == [Ok([]), Ok([])]
  assert system_error(show_from(kz, key, Error(amqp.Unavailable)))
    == Ok("datastore_unreachable")
}

/// A 403 and not a 401, which has the television forget its key.
pub fn a_disabled_account_is_not_a_bad_key_test() {
  let store = screen_store.new()
  let kz = fake.kazoo(store)
  let #(_, key) = screen_store.pair(kz, [])
  screen_store.enable(store, False)
  let refused = show(kz, key)
  assert system_error(refused) == Ok("account_disabled")
  assert error_code(refused) == Ok(403)
  screen_store.enable(store, True)
  assert crossbar.is_success(show(kz, key))
}

/// A user who was deleted is left out. One who could not be read is not, or
/// the board would look whole without them.
pub fn an_agent_who_cannot_be_read_test() {
  let store = screen_store.new()
  let kz = fake.kazoo(store)
  let #(_, key) = screen_store.pair(kz, [])
  let without_jane = fn(reason) {
    let open = fn(db, id) {
      case id == jane {
        True -> Error(reason)
        False -> kz.datamgr.open_cache_doc(db, id)
      }
    }
    let datamgr = kazoo.Datamgr(..kz.datamgr, open_cache_doc: open)
    show(kazoo.Kazoo(..kz, datamgr:), key)
  }
  let answer = without_jane(kazoo.NotFound)
  assert crossbar.is_success(answer)
  assert list.map(each(crossbar.resp_data(answer), "agents"), text(_, ["id"]))
    == [john]
  assert system_error(without_jane(kazoo.Unavailable))
    == Ok("datastore_unreachable")
}

/// An agent on the board can be on a call from a queue that is not.
pub fn a_call_from_another_queue_is_not_told_test() {
  let on_call_from = fn(queue_id) {
    [
      doc.object([
        #(
          "Queues",
          doc.List([
            doc.object([
              #("Queue-ID", doc.String(support)),
              #(
                "Agents",
                doc.List([
                  doc.object([
                    #("Agent-ID", doc.String(jane)),
                    #("Activity", doc.String("on_call")),
                    #("Call-ID", doc.String("c1")),
                    #("Queue-ID", doc.String(queue_id)),
                    #("Connected", doc.Bool(True)),
                  ]),
                ]),
              ),
            ]),
          ]),
        ),
      ]),
    ]
  }
  let jane_on = fn(shows, queue_id) {
    let kz = fake.kazoo(screen_store.new())
    let #(_, key) = screen_store.pair(kz, shows)
    let board =
      crossbar.resp_data(show_from(kz, key, Ok(on_call_from(queue_id))))
    let assert Ok(queue) =
      list.find(each(board, "queues"), fn(queue) {
        text(queue, ["id"]) == support
      })
    let assert Ok([agent]) = doc.get_list(queue, ["status", "agents"])
    assert text(agent, ["activity"]) == "on_call"
    #(doc.get(agent, ["call_id"]), doc.get(agent, ["queue_id"]))
  }
  let only_support = [#("queue_id", doc.String(support))]
  assert jane_on(only_support, sales) == #(Ok(doc.Null), Ok(doc.Null))
  assert jane_on(only_support, support)
    == #(Ok(doc.String("c1")), Ok(doc.String(support)))
  assert jane_on([], sales) == #(Ok(doc.String("c1")), Ok(doc.String(sales)))
}

pub fn a_key_that_is_not_one_is_refused_test() {
  let kz = fake.kazoo(screen_store.new())
  list.each(["", "wallboard:a.b.c", "eyJhbGciOiJSUzI1NiJ9.e30.c2ln"], fn(key) {
    assert system_error(show(kz, key)) == Ok("invalid_credentials")
  })
}

pub fn under_an_account_it_answers_nobody_test() {
  let kz = fake.kazoo(screen_store.new())
  let #(_, key) = screen_store.pair(kz, [])
  let sources =
    Sources(status: fn(_, _) { Ok([]) }, today: fn(_) { fn(_, _) { Ok([]) } })
  let nested =
    request("GET", key)
    |> with_nouns([#("wallboard_display", []), #("accounts", [account])])
  assert system_error(
      cb_wallboard_display.validate_with(kz, sources, nested, []),
    )
    == Ok("forbidden")
  assert crossbar.req_header(nested, cb_wallboard_display.key_header)
    == Some(key)
  assert crossbar.client_ip(nested) == None
}
