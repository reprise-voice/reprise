//// The Crossbar module `wallboard_screens`:
//// `/v2/accounts/{id}/wallboard_screens`.
////
//// The televisions that show the account's wallboards with nobody signed in
//// to them (`callcenter/screens`). One is added with the code it is
//// showing, and says what it shows: a saved wallboard, one queue, or, with
//// neither, every queue of the account.
////
//// Anybody with a token for the account may read them. Only an account
//// administrator, or a superduper administrator, adds, changes or removes
//// one, as it is for a wallboard.
////
//// A television reads its own screen here too, to learn what to show. That is
//// also where it is told that the account is disabled, and given a new token
//// when it is due one.

import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kazoo/accounts.{type Account}
import kazoo/crossbar.{type Context}
import kazoo/doc.{type Value}
import kazoo/kazoo.{type Kazoo}
import kazoo/util

import callcenter/limit
import callcenter/permission
import callcenter/screens
import callcenter/system

pub const schema = "wallboard_screens"

pub const listing = "wallboard_screens/crossbar_listing"

/// How many codes one account may try in a minute.
const tries_per_minute = 20

/// Where the code's document waits between `validate` and `put`.
const stored_code = "wallboard_code"

pub fn init() -> Nil {
  crossbar.bind("wallboard_screens", [
    crossbar.AllowedMethods(allowed_methods),
    crossbar.ResourceExists(resource_exists),
    crossbar.Validate(validate),
    crossbar.Put(put),
    crossbar.Post(save),
    crossbar.Patch(save),
    crossbar.Delete(delete),
  ])
}

pub fn allowed_methods(tokens: List(String)) -> List(String) {
  case tokens {
    [] -> ["GET", "PUT"]
    [_screen_id] -> ["GET", "POST", "PATCH", "DELETE"]
    _ -> []
  }
}

pub fn resource_exists(tokens: List(String)) -> Bool {
  allowed_methods(tokens) != []
}

//
// Validation
//

pub fn validate(context: Context, tokens: List(String)) -> Context {
  validate_with(system.live(), context, tokens)
}

pub fn validate_with(
  kz: Kazoo,
  context: Context,
  tokens: List(String),
) -> Context {
  case crossbar.req_verb(context), tokens {
    "GET", [] ->
      summarised(crossbar.load_view(
        context,
        view: listing,
        options: doc.object([#("should_paginate", doc.Bool(True))]),
      ))
    "GET", [screen_id] ->
      with_last_seen(load(context, screen_id)) |> for_itself(kz, _, screen_id)
    verb, _ -> {
      use <- permission.admin_only(context)
      case verb, tokens {
        "PUT", [] -> add(kz, context)
        "POST", [screen_id] -> replace(kz, context, screen_id)
        "PATCH", [screen_id] ->
          crossbar.patch_and_validate(context, screen_id, fn(id, context) {
            case crossbar.is_success(context) {
              False -> context
              True -> replace(kz, context, id)
            }
          })
        "DELETE", [screen_id] ->
          with_doc(load(context, screen_id), screens.withdrawn(kz, _))
        _, _ -> crossbar.add_system_error(context, "invalid_method")
      }
    }
  }
}

/// The rows of the listing as the values they hold; see `cb_queues`.
fn summarised(context: Context) -> Context {
  case crossbar.is_success(context), crossbar.resp_data(context) {
    True, doc.List(rows) ->
      crossbar.set_resp_data(
        context,
        doc.List(
          list.map(rows, fn(row) {
            case doc.get(row, ["value"]) {
              Ok(doc.Object(_) as value) -> value
              _ -> row
            }
          }),
        ),
      )
    _, _ -> context
  }
}

/// When the screen was last seen is a private field, so that saving the
/// screen cannot set it, and has to be put in the answer.
fn with_last_seen(context: Context) -> Context {
  case crossbar.is_success(context), screens.last_seen(crossbar.doc(context)) {
    True, Some(at) ->
      crossbar.set_resp_data(
        context,
        doc.set(crossbar.resp_data(context), ["last_seen"], doc.Int(at)),
      )
    _, _ -> context
  }
}

/// What only the television itself is answered, by its own token: the
/// account's name, and a new token when it is due one.
fn for_itself(kz: Kazoo, context: Context, screen_id: String) -> Context {
  let claims = crossbar.auth_doc(context)
  case
    crossbar.is_success(context) && screens.is_token_of(claims, screen_id),
    crossbar.account_id(context)
  {
    True, Some(account_id) ->
      case accounts.fetch(kz, account_id) {
        Error(_) -> crossbar.add_system_error(context, "datastore_unreachable")
        // Not a 401, which would have the television forget a token that is
        // good again as soon as the account is.
        Ok(account) if !account.enabled ->
          crossbar.add_error(
            context,
            403,
            "account_disabled",
            "The account is disabled",
          )
        Ok(account) -> {
          screens.seen(kz, account_id, crossbar.doc(context))
          crossbar.respond(
            context,
            crossbar.resp_data(context)
              |> with("account_name", account.name)
              |> with("auth_token", renewed(kz, claims, account, screen_id)),
          )
        }
      }
    _, _ -> context
  }
}

/// One that cannot be made now is asked for again in a minute, and there are
/// two weeks left.
fn renewed(
  kz: Kazoo,
  claims: Value,
  account: Account,
  screen_id: String,
) -> Option(String) {
  case screens.is_due(kz, claims) {
    True -> option.from_result(screens.token(kz, account.id, screen_id))
    False -> None
  }
}

fn with(data: Value, key: String, value: Option(String)) -> Value {
  case value {
    Some(text) -> doc.set(data, [key], doc.String(text))
    None -> data
  }
}

fn load(context: Context, screen_id: String) -> Context {
  crossbar.load_doc(context, screen_id, kind: Some(screens.doc_type))
}

fn replace(kz: Kazoo, context: Context, screen_id: String) -> Context {
  use context <- checked(kz, context)
  context
  |> with_doc(doc.delete(_, ["code"]))
  |> with_doc(doc.set(_, ["pvt_type"], doc.String(screens.doc_type)))
  |> crossbar.load_merge(screen_id, kind: Some(screens.doc_type))
}

/// A new screen: the code has to be one a television is showing now. The
/// screen's id is chosen here, because the code is told it first (`put`).
fn add(kz: Kazoo, context: Context) -> Context {
  let account_id = crossbar.account_id(context) |> option.unwrap("")
  use <- within_tries(context, account_id)
  use <- below_the_master(kz, context, account_id)
  use context <- checked(kz, context)
  case doc.get_string(crossbar.doc(context), ["code"]) {
    Error(Nil) | Ok("") ->
      refuse(context, "code", "required", "The code the screen is showing")
    Ok(typed) ->
      case screens.open_code(kz, typed) {
        Error(kazoo.NotFound) -> no_such_code(context)
        Error(_) -> crossbar.add_system_error(context, "datastore_unreachable")
        Ok(code) -> {
          let id = string.slice(util.sha256(kz.random(43)), 0, 32)
          context
          |> with_doc(doc.delete(_, ["code"]))
          |> with_doc(doc.set(_, ["_id"], doc.String(id)))
          |> with_doc(doc.set(_, ["pvt_type"], doc.String(screens.doc_type)))
          |> crossbar.store(stored_code, code)
        }
      }
  }
}

fn within_tries(
  context: Context,
  account_id: String,
  next: fn() -> Context,
) -> Context {
  case limit.within("wallboard_screens/" <> account_id, tries_per_minute) {
    True -> next()
    False -> crossbar.add_system_error(context, "too_many_requests")
  }
}

/// Kazoo holds no token of a superduper administrator's account to a ruleset,
/// so a television there could do anything to any account.
fn below_the_master(
  kz: Kazoo,
  context: Context,
  account_id: String,
  next: fn() -> Context,
) -> Context {
  case accounts.fetch(kz, account_id) {
    Ok(account) if !account.superduper -> next()
    Ok(_) ->
      crossbar.add_error(
        context,
        403,
        "master_account",
        "The master account cannot have wallboard screens",
      )
    Error(_) -> crossbar.add_system_error(context, "datastore_unreachable")
  }
}

fn no_such_code(context: Context) -> Context {
  refuse(
    context,
    "code",
    "not_found",
    "No screen is showing this code, or it has expired",
  )
}

fn with_doc(context: Context, change: fn(Value) -> Value) -> Context {
  crossbar.set_doc(context, change(crossbar.doc(context)))
}

fn refuse(
  context: Context,
  property: String,
  code: String,
  message: String,
) -> Context {
  crossbar.add_validation_error(context, [property], code, message)
}

/// `next` for a body the schema passes, whose board or queue is there.
fn checked(
  kz: Kazoo,
  context: Context,
  next: fn(Context) -> Context,
) -> Context {
  crossbar.validate_request_data(schema, context, fn(context) {
    let shown = fn(key) { doc.get_string(crossbar.doc(context), [key]) }
    case shown("wallboard_id"), shown("queue_id") {
      Ok(_), Ok(_) ->
        refuse(
          context,
          "queue_id",
          "disallowed",
          "A screen shows a wallboard or a queue, not both",
        )
      Ok(id), _ -> there(kz, context, "wallboard_id", id, "wallboard", next)
      _, Ok(id) -> there(kz, context, "queue_id", id, "queue", next)
      _, _ -> next(context)
    }
  })
}

fn there(
  kz: Kazoo,
  context: Context,
  property: String,
  id: String,
  kind: String,
  next: fn(Context) -> Context,
) -> Context {
  let found = case crossbar.account_id(context) {
    None -> Error(kazoo.NotFound)
    Some(account_id) -> screens.open(kz, kazoo.account_db(account_id), id, kind)
  }
  case found {
    Ok(_) -> next(context)
    Error(kazoo.NotFound) ->
      refuse(context, property, "not_found", "The account has no such " <> kind)
    Error(_) -> crossbar.add_system_error(context, "datastore_unreachable")
  }
}

//
// The verbs
//

fn put(context: Context, _tokens: List(String)) -> Context {
  put_with(system.live(), context)
}

/// The code is written first: of two administrators typing one code in, the
/// second is told it is taken, before there is a screen of theirs that no
/// television has a token for. A screen that then fails to save is a code
/// that leads nowhere, and the television asks for another.
pub fn put_with(kz: Kazoo, context: Context) -> Context {
  let screen_id =
    doc.get_string(crossbar.doc(context), ["_id"]) |> result.unwrap("")
  case crossbar.fetch(context, stored_code), crossbar.account_id(context) {
    Some(code), Some(account_id) ->
      case screens.claim(kz, code, account_id, screen_id) {
        Ok(Nil) -> crossbar.save_doc(context)
        Error(kazoo.Conflict) -> no_such_code(context)
        Error(_) -> crossbar.add_system_error(context, "datastore_unreachable")
      }
    _, _ -> crossbar.add_system_error(context, "unspecified_fault")
  }
}

fn save(context: Context, _tokens: List(String)) -> Context {
  crossbar.save_doc(context)
}

fn delete(context: Context, _tokens: List(String)) -> Context {
  crossbar.delete_doc(context)
}
