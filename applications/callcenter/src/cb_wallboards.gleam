//// The Crossbar module `wallboards`: `/v2/accounts/{id}/wallboards`.
////
//// A wallboard is the settings of a screen that shows live queues to a
//// room: which queues, which numbers, and the limits at which a number
//// changes colour. It is an ordinary account document. The client drawing
//// the board reads it, and takes the numbers themselves from `queues`,
//// `agents` and the blackhole events. A television with nobody signed in to
//// it is answered both by `cb_wallboard_display`.
////
//// Who may do what is as it is for a queue (`cb_queues`): anybody with a
//// token for the account reads the boards, and only an account
//// administrator, or a superduper administrator, writes one.
////
//// The queues a board names are not looked up. A queue can be removed after
//// the board that shows it was saved, so a client has to pass over one that
//// is not there whatever is checked here.

import gleam/list
import gleam/option.{Some}
import gleam/string
import kazoo/crossbar.{type Context}
import kazoo/doc.{type Value}

import callcenter/permission

/// The `pvt_type` of a wallboard document, which is what keeps this noun
/// from reading another one's documents.
pub const doc_type = "wallboard"

/// The schema the body is checked against, for every verb that has one.
pub const schema = "wallboards"

/// The listing, in the wallboards' own design document.
pub const listing = "wallboards/crossbar_listing"

pub fn init() -> Nil {
  crossbar.bind("wallboards", [
    crossbar.AllowedMethods(allowed_methods),
    crossbar.ResourceExists(resource_exists),
    crossbar.Validate(validate),
    crossbar.Put(save),
    crossbar.Post(save),
    crossbar.Patch(save),
    crossbar.Delete(delete),
  ])
}

pub fn allowed_methods(tokens: List(String)) -> List(String) {
  case tokens {
    [] -> ["GET", "PUT"]
    [_wallboard_id] -> ["GET", "POST", "PATCH", "DELETE"]
    _ -> []
  }
}

pub fn resource_exists(tokens: List(String)) -> Bool {
  allowed_methods(tokens) != []
}

//
// Validation
//

/// A read is anybody's with a token for the account; every other verb is an
/// administrator's, and that is asked before anything else about the
/// request.
pub fn validate(context: Context, tokens: List(String)) -> Context {
  case crossbar.req_verb(context), tokens {
    "GET", [] ->
      summarised(crossbar.load_view(context, view: listing, options: paging()))
    "GET", [wallboard_id] -> load(context, wallboard_id)
    verb, _ -> {
      use <- permission.admin_only(context)
      case verb, tokens {
        "PUT", [] -> checked(context, typed)
        "POST", [wallboard_id] -> replace(context, wallboard_id)
        "PATCH", [wallboard_id] -> patch(context, wallboard_id)
        "DELETE", [wallboard_id] -> load(context, wallboard_id)
        _, _ -> crossbar.add_system_error(context, "invalid_method")
      }
    }
  }
}

fn paging() -> Value {
  doc.object([#("should_paginate", doc.Bool(True))])
}

/// The rows of the listing as the values they hold; see `cb_queues`.
fn summarised(context: Context) -> Context {
  case crossbar.is_success(context), crossbar.resp_data(context) {
    True, doc.List(rows) ->
      crossbar.set_resp_data(context, doc.List(list.map(rows, value_of)))
    _, _ -> context
  }
}

fn value_of(row: Value) -> Value {
  case doc.get(row, ["value"]) {
    Ok(doc.Object(_) as value) -> value
    _ -> row
  }
}

fn load(context: Context, wallboard_id: String) -> Context {
  crossbar.load_doc(context, wallboard_id, kind: Some(doc_type))
}

fn replace(context: Context, wallboard_id: String) -> Context {
  use context <- checked(context)
  context
  |> typed
  |> crossbar.load_merge(wallboard_id, kind: Some(doc_type))
}

/// A patch arrives with the stored board loaded and the body applied to it,
/// or with the load's error.
fn patch(context: Context, wallboard_id: String) -> Context {
  crossbar.patch_and_validate(context, wallboard_id, fn(wallboard_id, context) {
    case crossbar.is_success(context) {
      False -> context
      True -> replace(context, wallboard_id)
    }
  })
}

/// `next` for a body the schema and then `problems` have passed.
fn checked(context: Context, next: fn(Context) -> Context) -> Context {
  crossbar.validate_request_data(schema, context, fn(context) {
    case problems(crossbar.doc(context)) {
      [] -> next(context)
      found ->
        list.fold(found, context, fn(context, problem) {
          crossbar.add_validation_error(
            context,
            problem.property,
            problem.code,
            problem.message,
          )
        })
    }
  })
}

pub type Problem {
  Problem(property: List(String), code: String, message: String)
}

/// What is wrong with a board that the schema has no way to say: the
/// `agents` layout shows one queue, and a number is amber before it is red.
pub fn problems(board: Value) -> List(Problem) {
  list.append(
    queue_problems(board),
    list.flat_map(["waiting", "longest_wait"], limit_problems(board, _)),
  )
}

fn queue_problems(board: Value) -> List(Problem) {
  let queues = case doc.get_list(board, ["queues"]) {
    Ok(queues) -> queues
    Error(Nil) -> []
  }
  case doc.get_string(board, ["layout"]), queues {
    Ok("agents"), [_one] -> []
    Ok("agents"), [] -> [
      Problem(
        ["queues"],
        "minItems",
        "The agents layout shows one queue, and none is given",
      ),
    ]
    Ok("agents"), _ -> [
      Problem(
        ["queues"],
        "maxItems",
        "The agents layout shows one queue, and more are given",
      ),
    ]
    _, _ -> []
  }
}

fn limit_problems(board: Value, number: String) -> List(Problem) {
  let warn = doc.get_int(board, ["limits", number, "warn"])
  let bad = doc.get_int(board, ["limits", number, "bad"])
  case warn, bad {
    Ok(warn), Ok(bad) if warn >= bad -> [
      Problem(
        ["limits", number, "warn"],
        "maximum",
        string.append(number, " has to reach warn before it reaches bad"),
      ),
    ]
    _, _ -> []
  }
}

/// A wallboard document says what it is, so that nothing else can read it
/// back out of this noun and this noun cannot read anything else.
fn typed(context: Context) -> Context {
  crossbar.set_doc(
    context,
    doc.set(crossbar.doc(context), ["pvt_type"], doc.String(doc_type)),
  )
}

//
// The verbs
//

fn save(context: Context, _tokens: List(String)) -> Context {
  crossbar.save_doc(context)
}

fn delete(context: Context, _tokens: List(String)) -> Context {
  crossbar.delete_doc(context)
}
