//// The Crossbar module `wallboard_display`: `/v2/wallboard_display`.
////
//// What a television asks, which has nobody signed in to it.
////
//// - `PUT`, with no credentials, answers a code to show and a key.
//// - `GET`, with that key as `X-Wallboard-Key`, answers that nobody has typed
////   the code in yet; or the screen's lasting key and everything its board
////   shows. With the lasting key, it answers the board again.
////
//// The noun authenticates its own requests, because the key is not one of
//// Kazoo's (`callcenter/screens`). It is only ever the whole path: under an
//// account it lets nobody in, so it is never a way to an account's own
//// nouns.
////
//// A screen reads its own board's queues, and the names and state of the
//// agents on them. An agent's email address and username are left out, and
//// their name too when the board does not show names. The callers' names and
//// numbers are in the queues' status, as they are for a user.

import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kazoo/accounts
import kazoo/amqp
import kazoo/crossbar.{type Context}
import kazoo/doc.{type Value}
import kazoo/kazoo.{type Kazoo}
import kazoo/modb

import callcenter/agents
import callcenter/limit
import callcenter/screens.{type Screen, type View, Paired, Waiting}
import callcenter/status_query
import callcenter/system
import callcenter/today
import cb_agents

/// Where the key travels. Not in `X-Auth-Token`, which Crossbar reads as one
/// of Kazoo's tokens and writes to the log when it is not.
pub const key_header = "x-wallboard-key"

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
    crossbar.Authenticate(authenticate),
    crossbar.Authorize(is_alone),
    crossbar.Validate(validate),
    crossbar.Put(put),
  ])
}

pub fn allowed_methods(tokens: List(String)) -> List(String) {
  case tokens {
    [] -> ["GET", "PUT"]
    _ -> []
  }
}

pub fn resource_exists(tokens: List(String)) -> Bool {
  tokens == []
}

/// The path is this noun and nothing else. Whether the key is a good one is
/// for `validate`, which can say that the database did not answer; a plain
/// no here is always a 401, which tells a television to start again.
pub fn authenticate(context: Context) -> Bool {
  is_alone(context)
}

pub fn is_alone(context: Context) -> Bool {
  crossbar.req_nouns(context) == [#("wallboard_display", [])]
}

pub fn validate(context: Context, tokens: List(String)) -> Context {
  validate_with(system.live(), sources(), context, tokens)
}

/// Where the live state and today's totals come from, for a test to stand
/// in for.
pub type Sources {
  Sources(
    status: fn(String, option.Option(String)) -> Result(List(Value), amqp.Error),
    today: fn(String) -> today.Read,
  )
}

fn sources() -> Sources {
  Sources(status: status_query.ask, today: today.live)
}

pub fn validate_with(
  kz: Kazoo,
  sources: Sources,
  context: Context,
  tokens: List(String),
) -> Context {
  case is_alone(context), crossbar.req_verb(context), tokens {
    True, "GET", [] -> show(kz, sources, context)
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

fn show(kz: Kazoo, sources: Sources, context: Context) -> Context {
  let key = crossbar.req_header(context, key_header) |> option.unwrap("")
  case screens.place(kz, key) {
    Error(screens.Unknown) ->
      crossbar.add_system_error(context, "invalid_credentials")
    // Not a 401, which would have the television forget a key that is good
    // again as soon as the account is.
    Error(screens.Disabled) ->
      crossbar.add_error(
        context,
        403,
        "account_disabled",
        "The account is disabled",
      )
    Error(screens.Unreachable) ->
      crossbar.add_system_error(context, "datastore_unreachable")
    Ok(Waiting(code)) -> crossbar.respond(context, waiting(kz, code))
    Ok(Paired(screen, key:)) -> {
      screens.seen(kz, screen)
      case board(kz, sources, screen) {
        Error(Nil) ->
          crossbar.add_system_error(context, "datastore_unreachable")
        Ok(board) ->
          crossbar.respond(context, doc.set(board, ["key"], doc.String(key)))
      }
    }
  }
}

/// Everything the screen's board shows, now.
fn board(kz: Kazoo, sources: Sources, screen: Screen) -> Result(Value, Nil) {
  let account_id = screen.account_id
  use view <- result.try(screens.view(kz, screen) |> result.replace_error(Nil))
  use answers <- result.try(live(sources, account_id, view))
  let activities = status_query.activities(answers)
  use agents <- result.map(agents_shown(kz, account_id, view, activities))
  let shown = list.map(view.queues, fn(queue) { queue.id })
  let now = modb.from_unix(kz.now())
  let day = today.day(account_id, now)
  doc.object([
    #("state", doc.String("paired")),
    #("account", account(kz, account_id)),
    #("screen", screen_shown(screen)),
    #("wallboard", case view.board {
      Some(board) -> public(board)
      None -> doc.Null
    }),
    #(
      "queues",
      doc.List(
        list.map(view.queues, queue(
          sources,
          account_id,
          day,
          now,
          answers,
          shown,
          _,
        )),
      ),
    ),
    #("agents", doc.List(agents)),
  ])
}

/// What the node dispatching the account says of its queues. One question
/// covers them all, and one queue is asked about alone. A node that does not
/// answer in time is one with nobody waiting, as it is on `queues/{id}/status`.
fn live(
  sources: Sources,
  account_id: String,
  view: View,
) -> Result(List(Value), Nil) {
  let asked = case view.queues {
    [] -> Ok([])
    [queue] -> sources.status(account_id, Some(queue.id))
    _ -> sources.status(account_id, None)
  }
  case asked {
    Ok(answers) -> Ok(answers)
    Error(amqp.Unavailable) -> Error(Nil)
    Error(_) -> Ok([])
  }
}

fn queue(
  sources: Sources,
  account_id: String,
  day: today.Day,
  now: Int,
  answers: List(Value),
  shown: List(String),
  queue: screens.Queue,
) -> Value {
  let target = today.target(queue.document)
  let read = sources.today(account_id)
  doc.object([
    #("id", doc.String(queue.id)),
    #("name", doc.String(queue.name)),
    #("status", case status_query.queue(answers, queue.id) {
      Some(entry) -> status_query.to_api(only_calls_of(entry, shown))
      None -> status_query.empty(queue.id)
    }),
    // A month that could not be read is a number the board leaves blank, and
    // no reason to take the callers waiting off it.
    #(
      "stats",
      case today.totals(read, account_id, queue.id, target, day.from, now) {
        Ok(totals) -> today.to_api(queue.id, day, target, totals)
        Error(_) -> doc.Null
      },
    ),
  ])
}

/// A queue's live state without the calls its agents are on from a queue the
/// screen does not show.
fn only_calls_of(entry: Value, shown: List(String)) -> Value {
  let agents =
    doc.get_list(entry, ["Agents"])
    |> result.unwrap([])
    |> list.map(fn(agent) {
      case doc.get_string(agent, ["Queue-ID"]) {
        Ok(queue_id) ->
          case list.contains(shown, queue_id) {
            True -> agent
            False ->
              list.fold(
                ["Call-ID", "Queue-ID", "Connected"],
                agent,
                fn(agent, key) { doc.delete(agent, [key]) },
              )
          }
        Error(Nil) -> agent
      }
    })
  doc.set(entry, ["Agents"], doc.List(agents))
}

/// The agents of the queues shown. One who was deleted is left out. One who
/// could not be read is an error, as a queue is: a board with some of its
/// agents missing looks like any other.
fn agents_shown(
  kz: Kazoo,
  account_id: String,
  view: View,
  activities: Dict(String, String),
) -> Result(List(Value), Nil) {
  let named = shows_names(view)
  list.try_fold(view.agents, [], fn(found, user_id) {
    case agents.fetch(kz, account_id, user_id) {
      Ok(user) -> Ok([agent(kz, account_id, named, activities, user), ..found])
      Error(kazoo.NotFound) -> Ok(found)
      Error(_) -> Error(Nil)
    }
  })
  |> result.map(list.reverse)
}

fn agent(
  kz: Kazoo,
  account_id: String,
  named: Bool,
  activities: Dict(String, String),
  user: Value,
) -> Value {
  let entry = cb_agents.summary(kz, account_id, user, activities)
  let names = case named {
    True -> ["first_name", "last_name"]
    False -> []
  }
  ["id", "enabled", "availability", "activity", "timestamp", ..names]
  |> list.map(fn(field) {
    #(field, doc.get(entry, [field]) |> result.unwrap(doc.Null))
  })
  |> doc.object
}

/// Whether the board shows its agents by name, which is what one does that
/// does not say, and a screen with no saved board.
fn shows_names(view: View) -> Bool {
  case view.board {
    Some(board) ->
      doc.get_bool(board, ["show_agent_names"]) |> result.unwrap(True)
    None -> True
  }
}

fn account(kz: Kazoo, account_id: String) -> Value {
  let name = case accounts.fetch(kz, account_id) {
    Ok(accounts.Account(name: Some(name), ..)) -> doc.String(name)
    _ -> doc.Null
  }
  doc.object([#("id", doc.String(account_id)), #("name", name)])
}

fn screen_shown(screen: Screen) -> Value {
  doc.set(public(screen.document), ["id"], doc.String(screen.id))
}

/// A document as the API answers one: `id`, and none of its private fields.
fn public(document: Value) -> Value {
  let id = doc.get(document, ["_id"]) |> result.unwrap(doc.Null)
  doc.members(document)
  |> list.filter(fn(member) {
    !string.starts_with(member.0, "_") && !string.starts_with(member.0, "pvt_")
  })
  |> doc.object
  |> doc.set(["id"], id)
}
