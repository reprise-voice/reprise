//// The Crossbar module `wallboard_display`: `/v2/wallboard_display`.
////
//// Where a television that nobody is signed in to gets its token
//// (`callcenter/screens`).
////
//// - `PUT` answers a code to show and a key.
//// - `POST`, with that key, answers that nobody has typed the code in yet, or
////   the television's token.
////
//// Neither needs credentials. The noun is only ever the whole path: under an
//// account it lets nobody in, so it is never a way to an account's own
//// nouns.

import gleam/option
import gleam/result
import kazoo/crossbar.{type Context}
import kazoo/doc.{type Value}
import kazoo/kazoo.{type Kazoo}

import callcenter/limit
import callcenter/screens.{Paired, Waiting}
import callcenter/system

/// How many codes one address may ask for in a minute. A television asks
/// for one every ten minutes, and a wall of them may share an address.
const codes_per_minute = 20

/// How many this node gives out in a minute, whoever asks. Each is a
/// document, so this is what somebody with many addresses can have written.
/// It is asked after the address's own limit, so that what one address is
/// refused is not taken from the others.
const codes_per_minute_in_all = 600

pub fn init() -> Nil {
  crossbar.bind("wallboard_display", [
    crossbar.AllowedMethods(allowed_methods),
    crossbar.ResourceExists(resource_exists),
    crossbar.Authenticate(is_alone),
    crossbar.Authorize(is_alone),
    crossbar.Validate(validate),
    crossbar.Put(put),
    crossbar.Post(post),
  ])
}

pub fn allowed_methods(tokens: List(String)) -> List(String) {
  case tokens {
    [] -> ["PUT", "POST"]
    _ -> []
  }
}

pub fn resource_exists(tokens: List(String)) -> Bool {
  tokens == []
}

/// The path is this noun and nothing else.
pub fn is_alone(context: Context) -> Bool {
  crossbar.req_nouns(context) == [#("wallboard_display", [])]
}

pub fn validate(context: Context, tokens: List(String)) -> Context {
  case is_alone(context), crossbar.req_verb(context), tokens {
    True, "POST", [] -> crossbar.set_resp_status_success(context)
    True, "PUT", [] -> {
      let from = crossbar.client_ip(context) |> option.unwrap("unknown")
      case
        limit.within("wallboard_display/" <> from, codes_per_minute)
        && limit.within("wallboard_display", codes_per_minute_in_all)
      {
        True -> crossbar.set_resp_status_success(context)
        False -> crossbar.add_system_error(context, "too_many_requests")
      }
    }
    False, _, _ -> crossbar.add_system_error(context, "forbidden")
    _, _, _ -> crossbar.add_system_error(context, "invalid_method")
  }
}

fn put(context: Context, _tokens: List(String)) -> Context {
  put_with(system.live(), context)
}

pub fn put_with(kz: Kazoo, context: Context) -> Context {
  case screens.ask(kz) {
    Ok(#(code, key)) ->
      crossbar.respond(
        context,
        doc.set(waiting(kz, code), ["key"], doc.String(key)),
      )
    Error(_) -> crossbar.add_system_error(context, "datastore_unreachable")
  }
}

fn waiting(kz: Kazoo, code: screens.Code) -> Value {
  doc.object([
    #("state", doc.String("waiting")),
    #("code", doc.String(screens.shown_code(code.code))),
    #("expires_in", doc.Int(screens.seconds_until(kz, code.expires))),
  ])
}

fn post(context: Context, _tokens: List(String)) -> Context {
  post_with(system.live(), context)
}

pub fn post_with(kz: Kazoo, context: Context) -> Context {
  let key =
    doc.get_string(crossbar.req_data(context), ["key"]) |> result.unwrap("")
  case screens.place(kz, key) {
    Error(screens.Unknown) ->
      crossbar.add_system_error(context, "invalid_credentials")
    Error(screens.Unreachable) ->
      crossbar.add_system_error(context, "datastore_unreachable")
    Ok(Waiting(code)) -> crossbar.respond(context, waiting(kz, code))
    Ok(Paired(account_id:, screen_id:, token:)) ->
      crossbar.respond(
        context,
        doc.object([
          #("state", doc.String("paired")),
          #("account_id", doc.String(account_id)),
          #("screen_id", doc.String(screen_id)),
          #("auth_token", doc.String(token)),
        ]),
      )
  }
}
