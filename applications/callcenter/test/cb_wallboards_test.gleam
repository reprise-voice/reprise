//// The wallboards API: the paths it claims, who may write to them, and
//// what it refuses that the schema has no way to.

import gleam/list
import kazoo/crossbar
import kazoo/doc

import cb_wallboards

const account = "4b1f0c2d7e8a9b0c1d2e3f4051627384"

const board = "9d2c4e6f8a0b1c3d5e7f9a1b3c5d7e9f"

pub fn allowed_methods_test() {
  assert cb_wallboards.allowed_methods([]) == ["GET", "PUT"]
  assert cb_wallboards.allowed_methods([board])
    == ["GET", "POST", "PATCH", "DELETE"]
  assert cb_wallboards.allowed_methods([board, "status"]) == []
}

pub fn resource_exists_test() {
  assert cb_wallboards.resource_exists([])
  assert cb_wallboards.resource_exists([board])
  assert !cb_wallboards.resource_exists([board, "status"])
}

// --- What the schema cannot say ----------------------------------------------

fn problems(
  board: List(#(String, doc.Value)),
) -> List(#(List(String), String)) {
  cb_wallboards.problems(doc.object(board))
  |> list.map(fn(problem) { #(problem.property, problem.code) })
}

fn queues(ids: List(String)) -> #(String, doc.Value) {
  #("queues", doc.List(list.map(ids, doc.String)))
}

fn limits(number: String, limit: List(#(String, doc.Value))) {
  #("limits", doc.object([#(number, doc.object(limit))]))
}

/// A board of every queue names none, and one of some names any number.
pub fn a_queues_board_shows_any_number_test() {
  let layout = #("layout", doc.String("queues"))
  assert problems([]) == []
  assert problems([layout]) == []
  assert problems([layout, queues([])]) == []
  assert problems([layout, queues(["q1", "q2"])]) == []
}

pub fn an_agents_board_shows_one_queue_test() {
  let layout = #("layout", doc.String("agents"))
  assert problems([layout, queues(["q1"])]) == []
  assert problems([layout]) == [#(["queues"], "minItems")]
  assert problems([layout, queues([])]) == [#(["queues"], "minItems")]
  assert problems([layout, queues(["q1", "q2"])]) == [#(["queues"], "maxItems")]
}

/// Either limit may be left out. Both have to be in the order they are met.
pub fn a_number_warns_before_it_is_bad_test() {
  let warn = fn(n) { #("warn", doc.Int(n)) }
  let bad = fn(n) { #("bad", doc.Int(n)) }
  assert problems([limits("waiting", [])]) == []
  assert problems([limits("waiting", [warn(3)])]) == []
  assert problems([limits("waiting", [bad(6)])]) == []
  assert problems([limits("waiting", [warn(3), bad(6)])]) == []
  assert problems([limits("waiting", [warn(6), bad(6)])])
    == [#(["limits", "waiting", "warn"], "maximum")]
  assert problems([limits("longest_wait", [warn(120), bad(60)])])
    == [#(["limits", "longest_wait", "warn"], "maximum")]
}

// --- The verbs ----------------------------------------------------------------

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

/// A request about `document`. Outside a release a load answers the context
/// it was given, so one holding a document stands for a load that found it.
fn request(admin: Bool, verb: String, document: doc.Value) -> crossbar.Context {
  context_as(account, admin, False)
  |> with_verb(verb)
  |> crossbar.set_doc(document)
  |> crossbar.set_resp_status_success
}

fn found() -> doc.Value {
  doc.object([#("_id", doc.String(board)), #("name", doc.String("Floor"))])
}

/// Every write that has a body.
fn saves() -> List(#(String, List(String))) {
  [#("PUT", []), #("POST", [board]), #("PATCH", [board])]
}

pub fn a_user_reads_and_does_not_write_test() {
  assert crossbar.is_success(
    cb_wallboards.validate(request(False, "GET", found()), []),
  )
  assert crossbar.is_success(
    cb_wallboards.validate(request(False, "GET", found()), [board]),
  )
  list.each([#("DELETE", [board]), ..saves()], fn(write) {
    let #(verb, tokens) = write
    let answer = cb_wallboards.validate(request(False, verb, found()), tokens)
    assert system_error(answer) == Ok("forbidden")
    assert !crossbar.is_success(answer)
    assert crossbar.doc(answer) == found()
  })
}

/// What an administrator saves is marked a wallboard.
pub fn an_administrator_saves_a_wallboard_test() {
  list.each(saves(), fn(write) {
    let #(verb, tokens) = write
    let answer = cb_wallboards.validate(request(True, verb, found()), tokens)
    assert crossbar.is_success(answer)
    assert doc.get_string(crossbar.doc(answer), ["pvt_type"]) == Ok("wallboard")
  })
}

/// A board with a problem is an error on the property, and Crossbar runs no
/// verb after one, so it is not saved.
pub fn a_board_with_a_problem_is_refused_test() {
  let wrong = doc.set(found(), ["layout"], doc.String("agents"))
  list.each(saves(), fn(write) {
    let #(verb, tokens) = write
    let answer = cb_wallboards.validate(request(True, verb, wrong), tokens)
    assert !crossbar.is_success(answer)
    assert validation_errors(answer) == [#(["queues"], "minItems")]
  })
}

/// The rows of the listing are answered as the values they hold.
pub fn the_listing_is_unwrapped_test() {
  let summary = doc.object([#("id", doc.String(board))])
  let answer =
    request(False, "GET", doc.object([]))
    |> crossbar.set_resp_data(
      doc.List([doc.object([#("id", doc.String(board)), #("value", summary)])]),
    )
    |> cb_wallboards.validate([])
  assert crossbar.resp_data(answer) == doc.List([summary])
}
