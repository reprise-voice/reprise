//// What a television that nobody is signed in to is answered.

import gleam/list
import gleam/result
import kazoo/crossbar.{type Context}
import kazoo/doc.{type Value}
import kazoo/kazoo.{type Kazoo}
import kazoo/testing/fake

import cb_wallboard_display
import support/screen_store.{account, screen}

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

@external(erlang, "crossbar_context_ffi", "system_error")
fn system_error(context: Context) -> Result(String, Nil)

fn request(verb: String) -> Context {
  crossbar.new()
  |> with_nouns([#("wallboard_display", [])])
  |> with_verb(verb)
}

fn ask_with(kz: Kazoo, key: String) -> Context {
  request("POST")
  |> crossbar.set_req_data(doc.object([#("key", doc.String(key))]))
  |> cb_wallboard_display.post_with(kz, _)
}

fn text(value: Value, key: String) -> String {
  doc.get_string(value, [key]) |> result.unwrap("")
}

pub fn the_noun_is_the_whole_path_test() {
  assert cb_wallboard_display.allowed_methods([]) == ["PUT", "POST"]
  assert cb_wallboard_display.resource_exists([])
  assert !cb_wallboard_display.resource_exists(["queues"])
  assert cb_wallboard_display.is_alone(request("PUT"))
  let nested =
    context_as(account, True, True)
    |> with_nouns([#("wallboard_display", []), #("accounts", [account])])
  assert !cb_wallboard_display.is_alone(nested)
  list.each(["PUT", "POST"], fn(verb) {
    assert system_error(
        cb_wallboard_display.validate(with_verb(nested, verb), []),
      )
      == Ok("forbidden")
    assert crossbar.is_success(cb_wallboard_display.validate(request(verb), []))
  })
}

pub fn a_television_is_answered_a_code_and_then_a_token_test() {
  let store = screen_store.new()
  let kz = fake.kazoo(store)
  let asked =
    crossbar.resp_data(cb_wallboard_display.put_with(kz, request("PUT")))
  assert text(asked, "state") == "waiting"
  assert doc.get_int(asked, ["expires_in"]) == Ok(600)
  let waiting = crossbar.resp_data(ask_with(kz, text(asked, "key")))
  assert text(waiting, "state") == "waiting"
  assert text(waiting, "code") == text(asked, "code")
  assert doc.get(waiting, ["auth_token"]) == Error(Nil)

  let paired = crossbar.resp_data(ask_with(kz, screen_store.pair(kz)))
  assert text(paired, "state") == "paired"
  assert text(paired, "account_id") == account
  assert text(paired, "screen_id") == screen
  let assert [#(token, _)] = fake.minted(store)
  assert text(paired, "auth_token") == token
}

pub fn a_key_that_is_not_one_is_refused_test() {
  let kz = fake.kazoo(screen_store.new())
  assert system_error(ask_with(kz, "")) == Ok("invalid_credentials")
  assert system_error(ask_with(kz, "BCDF2345.x")) == Ok("invalid_credentials")
  assert system_error(cb_wallboard_display.post_with(kz, request("POST")))
    == Ok("invalid_credentials")
}
