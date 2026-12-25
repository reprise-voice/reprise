//// Adding a television with its code, and changing what it shows.

import gleam/list
import gleam/result
import gleam/string
import kazoo/crossbar.{type Context}
import kazoo/doc.{type Value}
import kazoo/kazoo.{type Kazoo}
import kazoo/testing/fake

import callcenter/screens
import cb_wallboard_screens
import support/screen_store.{account, screen, support}

@external(erlang, "crossbar_context_ffi", "context")
fn context_as(
  account_id: String,
  account_admin: Bool,
  superduper_admin: Bool,
) -> Context

@external(erlang, "crossbar_context_ffi", "with_verb")
fn with_verb(context: Context, verb: String) -> Context

@external(erlang, "crossbar_context_ffi", "validation_errors")
fn validation_errors(context: Context) -> List(#(List(String), String))

@external(erlang, "crossbar_context_ffi", "with_auth_doc")
fn with_auth_doc(context: Context, claims: String) -> Context

@external(erlang, "crossbar_context_ffi", "error_code")
fn error_code(context: Context) -> Result(Int, Nil)

/// An administrator's request. Outside a release the schema passes the
/// document the context has, which is what the body would have become.
fn ask(kz: Kazoo, verb: String, body: List(#(String, Value))) -> Context {
  context_as(account, True, False)
  |> with_verb(verb)
  |> crossbar.set_doc(doc.object([#("name", doc.String("Lobby")), ..body]))
  |> crossbar.set_resp_status_success
  |> cb_wallboard_screens.validate_with(kz, _, case verb {
    "PUT" -> []
    _ -> [screen]
  })
}

pub fn allowed_methods_test() {
  assert cb_wallboard_screens.allowed_methods([]) == ["GET", "PUT"]
  assert cb_wallboard_screens.allowed_methods([screen])
    == ["GET", "POST", "PATCH", "DELETE"]
  assert !cb_wallboard_screens.resource_exists([screen, "key"])
}

pub fn a_screen_is_added_with_its_code_test() {
  let kz = fake.kazoo(screen_store.new())
  let assert Ok(#(code, key)) = screens.ask(kz)
  let typed = string.lowercase(screens.shown_code(code.code))
  let checked =
    ask(kz, "PUT", [
      #("code", doc.String(typed)),
      #("queue_id", doc.String(support)),
    ])
  assert crossbar.is_success(checked)
  let document = crossbar.doc(checked)
  assert doc.get(document, ["code"]) == Error(Nil)
  assert doc.get_string(document, ["pvt_type"]) == Ok(screens.doc_type)
  assert kazoo.is_id(doc.get_string(document, ["_id"]) |> result.unwrap(""))

  // Outside a release Crossbar saves nothing, so it is saved here.
  let _ = cb_wallboard_screens.put_with(kz, checked)
  let assert Ok(_) = kz.datamgr.save_doc(kazoo.account_db(account), document)
  let assert Ok(screens.Paired(screen_id: paired, ..)) = screens.place(kz, key)
  assert Ok(paired) == doc.get_string(document, ["_id"])
}

pub fn a_screen_is_not_added_without_a_good_code_test() {
  let kz = fake.kazoo(screen_store.new())
  let refused = fn(body) { validation_errors(ask(kz, "PUT", body)) }
  assert refused([]) == [#(["code"], "required")]
  assert refused([#("code", doc.String("BCDF-2345"))])
    == [#(["code"], "not_found")]
  assert refused([#("code", doc.String("nonsense"))])
    == [#(["code"], "not_found")]
}

/// Two administrators, one code: both were checked before either was saved.
pub fn the_second_to_type_a_code_in_is_refused_test() {
  let kz = fake.kazoo(screen_store.new())
  let assert Ok(#(code, _)) = screens.ask(kz)
  let body = [#("code", doc.String(code.code))]
  let one = ask(kz, "PUT", body)
  let two = ask(kz, "PUT", body)
  assert validation_errors(cb_wallboard_screens.put_with(kz, one)) == []
  assert validation_errors(cb_wallboard_screens.put_with(kz, two))
    == [#(["code"], "not_found")]
}

pub fn what_a_screen_shows_has_to_be_there_test() {
  let kz = fake.kazoo(screen_store.new())
  let board = #("wallboard_id", doc.String(screen_store.support_board))
  let queue = #("queue_id", doc.String(support))
  list.each(["POST", "PATCH"], fn(verb) {
    let refused = fn(body) { validation_errors(ask(kz, verb, body)) }
    assert refused([]) == []
    assert refused([board]) == []
    assert refused([queue]) == []
    assert refused([board, queue]) == [#(["queue_id"], "disallowed")]
    assert refused([#("queue_id", doc.String("gone"))])
      == [#(["queue_id"], "not_found")]
    // A queue is not a wallboard.
    assert refused([#("wallboard_id", doc.String(support))])
      == [#(["wallboard_id"], "not_found")]
  })
}

/// Its token would be held to no rules.
pub fn the_master_account_has_no_screens_test() {
  let store = screen_store.new()
  screen_store.set_account(store, "pvt_superduper_admin", True)
  let kz = fake.kazoo(store)
  let assert Ok(#(code, _)) = screens.ask(kz)
  let refused = ask(kz, "PUT", [#("code", doc.String(code.code))])
  assert error_code(refused) == Ok(403)
}

pub fn removing_a_screen_changes_its_secret_test() {
  let kz = fake.kazoo(screen_store.new())
  let removed = ask(kz, "DELETE", [])
  let assert Ok(_) =
    doc.get_string(crossbar.doc(removed), ["pvt_signature_secret"])
}

// --- The television reading its own screen -----------------------------------

fn read(kz: Kazoo, claims: List(#(String, Value))) -> Context {
  let assert Ok(document) =
    kz.datamgr.open_doc(kazoo.account_db(account), screen)
  context_as(account, False, False)
  |> with_verb("GET")
  |> with_auth_doc(doc.to_string(doc.object(claims)))
  |> crossbar.set_doc(document)
  |> crossbar.set_resp_data(doc.object([#("name", doc.String("Lobby"))]))
  |> crossbar.set_resp_status_success
  |> cb_wallboard_screens.validate_with(kz, _, [screen])
}

fn token_in(context: Context) -> Result(String, Nil) {
  doc.get_string(crossbar.resp_data(context), ["auth_token"])
}

pub fn a_television_is_given_a_new_token_when_it_is_due_one_test() {
  let store = screen_store.new()
  let kz = fake.kazoo(store)
  let _ = screen_store.pair(kz)
  let fresh = screen_store.claims(kz, screen, screens.token_lifetime_s)
  assert token_in(read(kz, fresh)) == Error(Nil)
  assert fake.minted(store) == []
  let old = screen_store.claims(kz, screen, screens.token_lifetime_s / 3)
  let answer = read(kz, old)
  let assert [#(token, claims)] = fake.minted(store)
  assert token_in(answer) == Ok(token)
  assert claims == doc.object(fresh)
}

/// Somebody signed in, and another television.
pub fn nobody_else_is_given_its_token_test() {
  let store = screen_store.new()
  let kz = fake.kazoo(store)
  let _ = screen_store.pair(kz)
  list.each(
    [
      [],
      [#("method", doc.String("cb_user_auth"))],
      screen_store.claims(kz, "another", 60),
    ],
    fn(claims) {
      let answer = read(kz, claims)
      assert crossbar.is_success(answer)
      assert token_in(answer) == Error(Nil)
    },
  )
  assert fake.minted(store) == []
}

pub fn a_television_is_told_the_account_is_disabled_test() {
  let store = screen_store.new()
  let kz = fake.kazoo(store)
  let _ = screen_store.pair(kz)
  screen_store.set_account(store, "pvt_enabled", False)
  let answer = read(kz, screen_store.claims(kz, screen, 60))
  assert error_code(answer) == Ok(403)
  assert fake.minted(store) == []
}
