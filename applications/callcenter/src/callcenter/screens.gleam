//// Wallboard screens: the televisions that show a wallboard with nobody
//// signed in to them.
////
//// A screen has a key of its own instead of a user's token. The key is not
//// one of Kazoo's: it opens `wallboard_display` and a websocket limited to
//// its board (`bh_wallboard_screens`), and nothing else takes it. It is
//// checked against the screen's document every time, so removing the
//// document is all it takes to withdraw it.
////
//// ## Pairing
////
//// 1. The television asks for a code (`ask`). It is given the code, to show,
////    and a waiting key, to ask with. The code is kept in the call center's
////    own database for `code_lifetime_s`.
//// 2. An administrator types the code in, with the board it is to show
////    (`claim`). That writes which screen the code became.
//// 3. The television asks again with its waiting key (`place`) and is
////    answered its lasting key: the same secret, with where the screen's
////    document is in front of it.
////
//// Both documents hold the secret's hash, so nothing that reads the
//// database can act as the screen.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kazoo/accounts
import kazoo/doc.{type Value}
import kazoo/kazoo.{type Error, type Kazoo}
import kazoo/modb
import kazoo/util

import callcenter/agents
import callcenter/system

/// The `pvt_type` of a screen.
pub const doc_type = "wallboard_screen"

/// The `pvt_type` of a code nobody has typed in yet.
pub const code_type = "wallboard_code"

/// What a lasting key starts with. It is also the kind of key blackhole
/// looks the scope up by, so it is the binding in `bh_wallboard_screens`.
pub const key_kind = "wallboard"

/// What the key of a television that is still showing its code starts with.
/// No websocket takes it.
pub const waiting_kind = "wallboard_code"

/// How long a code can be typed in for.
pub const code_lifetime_s = 600

/// How far apart the writes of when a screen was last seen are. A screen
/// asks every few seconds, and each of those is not worth a write.
pub const seen_every_s = 300

/// No vowels, so that a code is not a word, and nothing that reads as
/// something else across a room: no I, L, O, 0 or 1.
const code_characters = "BCDFGHJKMNPQRSTVWXYZ23456789"

const code_length = 8

/// The characters of a secret, out of 59: 252 bits.
const secret_length = 43

/// The documents of a system database by when they were last written, which
/// every system database has.
const by_age = "maintenance/listing_by_mtime"

/// The queues of an account.
pub const queues_view = "queues/crossbar_listing"

//
// Codes
//

/// A code a television is showing.
pub type Code {
  Code(code: String, expires: Int)
}

/// A new code, and the key to ask after it with.
pub fn ask(kz: Kazoo) -> Result(#(Code, String), Error) {
  sweep(kz)
  save_code(kz, 5)
}

fn save_code(kz: Kazoo, tries: Int) -> Result(#(Code, String), Error) {
  let code = random_code(kz, "")
  let secret = kz.random(secret_length)
  let now = kz.now()
  let expires = now + code_lifetime_s
  let document =
    doc.object([
      #("_id", doc.String(code_id(code))),
      #("pvt_type", doc.String(code_type)),
      #("pvt_key_hash", doc.String(util.sha256(secret))),
      #("pvt_expires", doc.Int(expires)),
      #("pvt_created", doc.Int(modb.from_unix(now))),
      #("pvt_modified", doc.Int(modb.from_unix(now))),
    ])
  case kz.datamgr.save_doc(system.category, document) {
    Ok(_) ->
      Ok(#(Code(code:, expires:), waiting_kind <> ":" <> code <> "." <> secret))
    // Another television is showing it.
    Error(kazoo.Conflict) if tries > 1 -> save_code(kz, tries - 1)
    Error(reason) -> Error(reason)
  }
}

/// The random characters that are ones a code may have, until there are
/// enough. Leaving the others out keeps the ones that stay equally likely.
fn random_code(kz: Kazoo, so_far: String) -> String {
  case string.length(so_far) >= code_length {
    True -> string.slice(so_far, 0, code_length)
    False -> random_code(kz, so_far <> only_code_characters(kz.random(32)))
  }
}

fn only_code_characters(text: String) -> String {
  text
  |> string.to_graphemes
  |> list.filter(string.contains(code_characters, _))
  |> string.concat
}

/// A code as it is kept, from however it was typed: in either case, and with
/// or without the space or hyphen it is shown with.
pub fn typed_code(text: String) -> String {
  only_code_characters(string.uppercase(text))
}

/// A code as it is shown, in two halves.
pub fn shown_code(code: String) -> String {
  string.slice(code, 0, 4) <> "-" <> string.slice(code, 4, code_length)
}

fn code_id(code: String) -> String {
  code_type <> "-" <> code
}

/// The code's document, while the code can still be typed in.
pub fn open_code(kz: Kazoo, typed: String) -> Result(Value, Error) {
  let code = typed_code(typed)
  use <- require(string.length(code) == code_length)
  use document <- result.try(read_code(kz, code))
  use <- require(doc.get_string(document, ["pvt_screen", "id"]) == Error(Nil))
  use <- require(
    result.unwrap(doc.get_int(document, ["pvt_expires"]), 0) > kz.now(),
  )
  Ok(document)
}

fn read_code(kz: Kazoo, code: String) -> Result(Value, Error) {
  use document <- result.try(kz.datamgr.open_doc(system.category, code_id(code)))
  use <- require(is(document, code_type))
  Ok(document)
}

/// Write which screen a code became. The revision that was read goes with
/// it, so of two administrators typing one code in, the second is a
/// `Conflict`.
pub fn claim(
  kz: Kazoo,
  code: Value,
  account_id: String,
  screen_id: String,
) -> Result(Nil, Error) {
  code
  |> doc.set(["pvt_screen", "account"], doc.String(account_id))
  |> doc.set(["pvt_screen", "id"], doc.String(screen_id))
  |> doc.set(["pvt_modified"], doc.Int(modb.from_unix(kz.now())))
  |> kz.datamgr.save_doc(system.category, _)
  |> result.replace(Nil)
}

/// What a new screen's document has that the request did not send.
pub fn private_fields(code: Value) -> List(#(String, Value)) {
  [
    #("pvt_type", doc.String(doc_type)),
    #(
      "pvt_key_hash",
      doc.get(code, ["pvt_key_hash"]) |> result.unwrap(doc.Null),
    ),
  ]
}

/// Remove the codes nobody came back for. Done when a code is asked for, so
/// there are never more of them than were asked for since the last one; and
/// nothing waits on it, since a code past its time is refused anyway.
fn sweep(kz: Kazoo) -> Nil {
  let before = modb.from_unix(kz.now() - 2 * code_lifetime_s)
  case
    kz.datamgr.get_results(
      system.category,
      by_age,
      kazoo.view_options()
        |> kazoo.with_range(doc.Int(0), doc.Int(before))
        |> kazoo.with_limit(50),
    )
  {
    Error(_) -> Nil
    Ok(rows) ->
      rows
      |> list.filter_map(doc.get_string(_, ["id"]))
      |> list.filter(string.starts_with(_, code_type <> "-"))
      |> list.each(kz.datamgr.del_doc(system.category, _))
  }
}

//
// Keys
//

/// A screen that has been paired, as it is now.
pub type Screen {
  Screen(account_id: String, id: String, document: Value)
}

/// Where a television has got to.
pub type Place {
  /// It is showing a code nobody has typed in yet.
  Waiting(Code)
  /// Its code has been typed in, and this is its key from now on.
  Paired(Screen, key: String)
}

pub type Refusal {
  /// No such key, or none any more.
  Unknown
  /// The key is a good one of an account that is disabled, and is good again
  /// when the account is enabled.
  Disabled
  /// The database did not answer, which says nothing about the key.
  Unreachable
}

/// Whose key this is.
pub fn place(kz: Kazoo, key: String) -> Result(Place, Refusal) {
  case string.split_once(key, ":") {
    Ok(#(kind, rest)) if kind == key_kind ->
      paired(kz, rest)
      |> result.map(fn(screen) { Paired(screen, key:) })
    Ok(#(kind, rest)) if kind == waiting_kind -> waiting(kz, rest)
    _ -> Error(Unknown)
  }
}

/// The screen a lasting key belongs to, for the key with its kind taken off.
pub fn paired(kz: Kazoo, key: String) -> Result(Screen, Refusal) {
  case string.split(key, ".") {
    [account_id, screen_id, secret] -> {
      use <- known(kazoo.is_id(account_id))
      use document <- result.try(
        kz.datamgr.open_doc(kazoo.account_db(account_id), screen_id)
        |> result.map_error(refusal),
      )
      use <- known(is(document, doc_type) && holds(document, secret))
      use account <- result.try(
        accounts.fetch(kz, account_id) |> result.map_error(refusal),
      )
      case account.enabled {
        True -> Ok(Screen(account_id:, id: screen_id, document:))
        False -> Error(Disabled)
      }
    }
    _ -> Error(Unknown)
  }
}

fn waiting(kz: Kazoo, key: String) -> Result(Place, Refusal) {
  case string.split(key, ".") {
    [code, secret] -> {
      use <- known(typed_code(code) == code)
      use document <- result.try(
        read_code(kz, code) |> result.map_error(refusal),
      )
      use <- known(holds(document, secret))
      case
        doc.get_string(document, ["pvt_screen", "account"]),
        doc.get_string(document, ["pvt_screen", "id"])
      {
        Ok(account_id), Ok(screen_id) -> {
          let key = account_id <> "." <> screen_id <> "." <> secret
          use screen <- result.map(paired(kz, key))
          Paired(screen, key: key_kind <> ":" <> key)
        }
        _, _ -> {
          let expires =
            doc.get_int(document, ["pvt_expires"]) |> result.unwrap(0)
          use <- known(expires > kz.now())
          Ok(Waiting(Code(code:, expires:)))
        }
      }
    }
    _ -> Error(Unknown)
  }
}

fn holds(document: Value, secret: String) -> Bool {
  case doc.get_string(document, ["pvt_key_hash"]) {
    Ok(hash) -> util.secure_compare(hash, util.sha256(secret))
    Error(Nil) -> False
  }
}

fn refusal(error: Error) -> Refusal {
  case error {
    kazoo.NotFound -> Unknown
    _ -> Unreachable
  }
}

fn known(
  condition: Bool,
  next: fn() -> Result(a, Refusal),
) -> Result(a, Refusal) {
  case condition {
    True -> next()
    False -> Error(Unknown)
  }
}

/// Write when the screen was last seen, when it is worth a write. A write
/// that fails is left for the next time: an administrator changing the
/// screen at the same moment is the one that has to win.
pub fn seen(kz: Kazoo, screen: Screen) -> Nil {
  let now = modb.from_unix(kz.now())
  case last_seen(screen.document) {
    Some(at) if now - at < seen_every_s -> Nil
    _ -> {
      let _ =
        kz.datamgr.save_doc(
          kazoo.account_db(screen.account_id),
          doc.set(screen.document, ["pvt_last_seen"], doc.Int(now)),
        )
      Nil
    }
  }
}

/// When a screen was last seen, in Gregorian seconds.
pub fn last_seen(document: Value) -> Option(Int) {
  doc.get_int(document, ["pvt_last_seen"]) |> option.from_result
}

//
// What a screen shows
//

/// A queue a screen shows, with its document.
pub type Queue {
  Queue(id: String, name: String, document: Value)
}

/// What a screen may see: its board, the queues on it, and the agents on
/// those queues.
pub type View {
  View(board: Option(Value), queues: List(Queue), agents: List(String))
}

/// What a screen may see now. Read afresh each time, so a board that is
/// changed, or a queue or an agent that is added, is what the next answer is
/// about.
pub fn view(kz: Kazoo, screen: Screen) -> Result(View, Error) {
  let db = kazoo.account_db(screen.account_id)
  use shown <- result.try(shown(kz, db, screen.document))
  use #(board, wanted) <- result.try(case shown {
    AllQueues -> Ok(#(None, Every))
    OneQueue(queue_id) -> Ok(#(None, These([queue_id])))
    Board(board) ->
      Ok(
        #(Some(board), case doc.strings(board, ["queues"]) {
          [] -> Every
          queue_ids -> These(queue_ids)
        }),
      )
    // The board was removed. Showing the account's other queues instead is
    // not what anybody asked for.
    NoBoard -> Ok(#(None, These([])))
  })
  use queues <- result.map(queues(kz, db, wanted))
  View(
    board:,
    queues:,
    agents: queues
      |> list.flat_map(fn(queue) { agents_of(queue.document) })
      |> list.unique,
  )
}

type Shown {
  AllQueues
  OneQueue(String)
  Board(Value)
  NoBoard
}

type Wanted {
  Every
  These(List(String))
}

fn shown(kz: Kazoo, db: String, screen: Value) -> Result(Shown, Error) {
  case
    doc.get_string(screen, ["wallboard_id"]),
    doc.get_string(screen, ["queue_id"])
  {
    Ok(wallboard_id), _ ->
      case open(kz, db, wallboard_id, "wallboard") {
        Ok(board) -> Ok(Board(board))
        Error(kazoo.NotFound) -> Ok(NoBoard)
        Error(reason) -> Error(reason)
      }
    _, Ok(queue_id) -> Ok(OneQueue(queue_id))
    _, _ -> Ok(AllQueues)
  }
}

/// The queues wanted that are there, in the order a board names them.
fn queues(kz: Kazoo, db: String, wanted: Wanted) -> Result(List(Queue), Error) {
  case wanted {
    These(queue_ids) ->
      list.try_fold(queue_ids, [], fn(found, queue_id) {
        case open(kz, db, queue_id, "queue") {
          Ok(document) -> Ok([queue(queue_id, document), ..found])
          Error(kazoo.NotFound) -> Ok(found)
          Error(reason) -> Error(reason)
        }
      })
      |> result.map(list.reverse)
    Every -> {
      use rows <- result.map(kz.datamgr.get_results(
        db,
        queues_view,
        kazoo.view_options() |> kazoo.with_docs,
      ))
      list.filter_map(rows, fn(row) {
        use document <- result.try(doc.get(row, ["doc"]))
        use queue_id <- result.map(doc.get_string(document, ["_id"]))
        queue(queue_id, document)
      })
      |> list.sort(fn(a, b) {
        string.compare(string.lowercase(a.name), string.lowercase(b.name))
      })
    }
  }
}

fn queue(id: String, document: Value) -> Queue {
  let name = doc.get_string(document, ["name"]) |> result.unwrap("")
  Queue(id:, name:, document:)
}

fn agents_of(queue: Value) -> List(String) {
  doc.get_list(queue, ["agents"])
  |> result.unwrap([])
  |> list.filter_map(doc.get_string(_, ["id"]))
}

/// A document of the account of the type named, that is not deleted.
pub fn open(
  kz: Kazoo,
  db: String,
  id: String,
  doc_type: String,
) -> Result(Value, Error) {
  use document <- result.try(kz.datamgr.open_cache_doc(db, id))
  use <- require(is(document, doc_type))
  Ok(document)
}

fn is(document: Value, doc_type: String) -> Bool {
  doc.get_string(document, ["pvt_type"]) == Ok(doc_type)
  && !agents.is_deleted(document)
}

fn require(
  condition: Bool,
  next: fn() -> Result(a, Error),
) -> Result(a, Error) {
  case condition {
    True -> next()
    False -> Error(kazoo.NotFound)
  }
}

//
// The websocket
//

/// What a websocket opened with a key is limited to: the account, the queues
/// and the agents. For `bh_wallboard_screens`, which gets the key with its
/// kind taken off.
pub type Scope {
  Scope(account_id: String, queues: List(String), agents: List(String))
}

pub fn scope(key: String) -> Result(Scope, Refusal) {
  scope_with(system.live(), key)
}

pub fn scope_with(kz: Kazoo, key: String) -> Result(Scope, Refusal) {
  use screen <- result.try(paired(kz, key))
  use view <- result.map(view(kz, screen) |> result.replace_error(Unreachable))
  seen(kz, screen)
  Scope(
    account_id: screen.account_id,
    queues: list.map(view.queues, fn(queue) { queue.id }),
    agents: view.agents,
  )
}

/// How long until an instant, for a client whose clock may be wrong.
pub fn seconds_until(kz: Kazoo, at: Int) -> Int {
  int.max(0, at - kz.now())
}
