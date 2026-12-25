//// Wallboard screens: the televisions that show a wallboard with nobody
//// signed in to them.
////
//// A screen has an ordinary Kazoo token. Its method is `cb_wallboard_auth`,
//// and what it may read, over the API and the websocket, is the ruleset for
//// that method in `priv/token_restrictions.cb_wallboard_auth.json`: the
//// queues, agents and wallboards of its account, and nothing it could write.
////
//// The token names the screen's document as its `device_id`, so it is signed
//// with a secret kept on that document. Removing the screen replaces the
//// secret (`withdrawn`), which ends its token and no other.
////
//// ## Pairing
////
//// 1. The television asks for a code (`ask`). It is given the code, to show,
////    and a key, to ask with. The code is kept in the call center's own
////    database for `code_lifetime_s`, with the key's hash.
//// 2. An administrator types the code in, with the board it is to show
////    (`claim`). That writes which screen the code became.
//// 3. The television asks again with its key (`place`) and is answered its
////    token.
////
//// The token lasts `token_lifetime_s`. The television reads its own document
//// now and then, and is given a new token there when it is due one.

import gleam/int
import gleam/list
import gleam/option.{type Option, Some}
import gleam/result
import gleam/string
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

/// The method in a screen's token, which its ruleset goes by.
pub const auth_method = "cb_wallboard_auth"

/// How long a code can be typed in for.
pub const code_lifetime_s = 600

/// How long a television can be off and still show its board when it is
/// turned on again.
pub const token_lifetime_s = 2_592_000

/// How far apart the writes of when a screen was last seen are. A screen
/// asks all day long, and each of those is not worth a write.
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
    Ok(_) -> Ok(#(Code(code:, expires:), code <> "." <> secret))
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
// Tokens
//

/// Where a television has got to.
pub type Place {
  /// It is showing a code nobody has typed in yet.
  Waiting(Code)
  /// Its code has been typed in.
  Paired(account_id: String, screen_id: String, token: String)
}

pub type Refusal {
  /// No such key, or none any more.
  Unknown
  /// It could not be found out, which says nothing about the key.
  Unreachable
}

/// Where the television with this key has got to. The answer with the token
/// may be lost on its way, so it can be asked for again, for as long after
/// the code expired as the code was good for.
pub fn place(kz: Kazoo, key: String) -> Result(Place, Refusal) {
  case string.split(key, ".") {
    [code, secret] -> {
      use <- known(typed_code(code) == code)
      use document <- result.try(
        read_code(kz, code) |> result.map_error(refusal),
      )
      use <- known(holds(document, secret))
      let expires = doc.get_int(document, ["pvt_expires"]) |> result.unwrap(0)
      case
        doc.get_string(document, ["pvt_screen", "account"]),
        doc.get_string(document, ["pvt_screen", "id"])
      {
        Ok(account_id), Ok(screen_id) -> {
          use <- known(expires + code_lifetime_s > kz.now())
          use _ <- result.try(
            open(kz, kazoo.account_db(account_id), screen_id, doc_type)
            |> result.map_error(refusal),
          )
          token(kz, account_id, screen_id)
          |> result.map(Paired(account_id:, screen_id:, token: _))
          |> result.replace_error(Unreachable)
        }
        _, _ -> {
          use <- known(expires > kz.now())
          Ok(Waiting(Code(code:, expires:)))
        }
      }
    }
    _ -> Error(Unknown)
  }
}

/// A new token for a screen. There is none while its ruleset is missing:
/// Crossbar lets a token whose method has no rules do anything.
pub fn token(
  kz: Kazoo,
  account_id: String,
  screen_id: String,
) -> Result(String, Error) {
  case rules_installed() {
    False -> Error(kazoo.Unavailable)
    True ->
      kz.auth.create_token([
        #("account_id", doc.String(account_id)),
        #("device_id", doc.String(screen_id)),
        #("method", doc.String(auth_method)),
        #("exp", doc.Int(kz.now() + token_lifetime_s)),
      ])
  }
}

/// Whether a token with these claims is the screen's own.
pub fn is_token_of(claims: Value, screen_id: String) -> Bool {
  doc.get_string(claims, ["method"]) == Ok(auth_method)
  && doc.get_string(claims, ["device_id"]) == Ok(screen_id)
}

/// Whether a token with these claims has used up half its time.
pub fn is_due(kz: Kazoo, claims: Value) -> Bool {
  let expires = doc.get_int(claims, ["exp"]) |> result.unwrap(0)
  expires - kz.now() < token_lifetime_s / 2
}

/// The document of a screen that is being removed. Crossbar marks a document
/// as deleted and leaves it there, secret and all, so the secret is changed.
pub fn withdrawn(kz: Kazoo, document: Value) -> Value {
  doc.set(document, ["pvt_signature_secret"], doc.String(kz.random(32)))
}

@external(erlang, "callcenter_api_ffi", "token_rules_installed")
fn rules_installed() -> Bool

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

//
// Screens
//

/// Write when the screen was last seen, when it is worth a write. A write
/// that fails is left for the next time: an administrator changing the
/// screen at the same moment is the one that has to win.
pub fn seen(kz: Kazoo, account_id: String, document: Value) -> Nil {
  let now = modb.from_unix(kz.now())
  case last_seen(document) {
    Some(at) if now - at < seen_every_s -> Nil
    _ -> {
      let _ =
        kz.datamgr.save_doc(
          kazoo.account_db(account_id),
          doc.set(document, ["pvt_last_seen"], doc.Int(now)),
        )
      Nil
    }
  }
}

/// When a screen was last seen, in Gregorian seconds.
pub fn last_seen(document: Value) -> Option(Int) {
  doc.get_int(document, ["pvt_last_seen"]) |> option.from_result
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

/// How long until an instant, for a client whose clock may be wrong.
pub fn seconds_until(kz: Kazoo, at: Int) -> Int {
  int.max(0, at - kz.now())
}
