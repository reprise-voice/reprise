//// Pairing a television with an account, its key, and what the key lets it
//// see.

import gleam/list
import gleam/option.{None, Some}
import gleam/string
import kazoo/accounts
import kazoo/doc.{type Value}
import kazoo/kazoo.{type Kazoo}
import kazoo/modb
import kazoo/testing/fake

import callcenter/screens.{Disabled, Paired, Unknown, Unreachable, Waiting}
import callcenter/system
import support/screen_store.{account, jane, john, sales, support}

fn paired_key(kz: Kazoo, shows: List(#(String, Value))) -> String {
  screen_store.pair(kz, shows).1
}

pub fn a_code_can_be_read_across_a_room_test() {
  let kz = fake.kazoo(screen_store.new())
  let assert Ok(#(code, key)) = screens.ask(kz)
  assert string.length(code.code) == 8
  assert code.expires == kz.now() + screens.code_lifetime_s
  assert string.starts_with(key, "wallboard_code:" <> code.code <> ".")
  assert screens.typed_code(code.code) == code.code
}

/// However it is typed, it is the code on the screen.
pub fn a_code_is_read_as_it_is_typed_test() {
  assert screens.shown_code("BCDF2345") == "BCDF-2345"
  assert screens.typed_code("BCDF-2345") == "BCDF2345"
  assert screens.typed_code(" bcdf 2345 ") == "BCDF2345"
}

pub fn a_screen_waits_until_its_code_is_typed_in_test() {
  let store = screen_store.new()
  let kz = fake.kazoo(store)
  let assert Ok(#(code, key)) = screens.ask(kz)
  assert screens.place(kz, key) == Ok(Waiting(code))

  let assert Ok(document) = screens.open_code(kz, code.code)
  let id = "1c3e5a7b9d0f2a4c6e8b0d1f3a5c7e90"
  assert screens.claim(kz, document, account, id) == Ok(Nil)
  fake.put_doc(
    store,
    kazoo.account_db(account),
    doc.object([
      #("_id", doc.String(id)),
      #("name", doc.String("Lobby")),
      ..screens.private_fields(document)
    ]),
  )

  let assert Ok(Paired(screen, key: lasting)) = screens.place(kz, key)
  assert screen.id == id
  assert string.starts_with(lasting, "wallboard:" <> account <> "." <> id)
  let assert Ok(Paired(again, key: same)) = screens.place(kz, lasting)
  assert again.id == id
  assert same == lasting
  // The answer may have been lost on its way, so asking again still works.
  let assert Ok(Paired(_, key: repeated)) = screens.place(kz, key)
  assert repeated == lasting
}

/// Neither document can be used as the key.
pub fn the_secret_is_not_kept_test() {
  let store = screen_store.new()
  let kz = fake.kazoo(store)
  let key = paired_key(kz, [])
  let assert Ok(secret) = string.split(key, ".") |> list.last
  list.each([system.category, kazoo.account_db(account)], fn(db) {
    list.each(fake.all_docs(store, db), fn(document) {
      assert !string.contains(doc.to_string(document), secret)
    })
  })
}

pub fn a_code_is_typed_in_once_test() {
  let kz = fake.kazoo(screen_store.new())
  let assert Ok(#(code, _key)) = screens.ask(kz)
  let assert Ok(first) = screens.open_code(kz, code.code)
  let assert Ok(second) = screens.open_code(kz, code.code)
  assert screens.claim(kz, first, account, "one") == Ok(Nil)
  // Read before the first was written, and after.
  assert screens.claim(kz, second, account, "two") == Error(kazoo.Conflict)
  assert screens.open_code(kz, code.code) == Error(kazoo.NotFound)
}

pub fn a_code_expires_test() {
  let store = screen_store.new()
  let kz = fake.kazoo(store)
  let assert Ok(#(code, key)) = screens.ask(kz)
  fake.set_now(store, code.expires - 1)
  let assert Ok(_) = screens.open_code(kz, code.code)
  let assert Ok(Waiting(_)) = screens.place(kz, key)
  fake.set_now(store, code.expires)
  assert screens.open_code(kz, code.code) == Error(kazoo.NotFound)
  assert screens.place(kz, key) == Error(Unknown)
}

/// The ones nobody came back for go when another is asked for.
pub fn old_codes_are_removed_test() {
  let store = screen_store.new()
  let kz = fake.kazoo(store)
  let codes = fn() { list.length(fake.all_docs(store, system.category)) }
  let assert Ok(#(code, _)) = screens.ask(kz)
  fake.set_now(store, code.expires)
  let assert Ok(_) = screens.ask(kz)
  assert codes() == 2
  fake.set_now(store, code.expires + screens.code_lifetime_s)
  let assert Ok(_) = screens.ask(kz)
  assert codes() == 2
}

pub fn a_key_that_is_not_one_test() {
  let kz = fake.kazoo(screen_store.new())
  let key = paired_key(kz, [])
  let assert Ok(#(_, bare)) = string.split_once(key, ":")
  list.each(
    [
      "",
      "wallboard:",
      "wallboard_code:",
      "wallboard:a.b.c",
      "wallboard:" <> account <> "." <> support <> ".secret",
      "wallboard_code:" <> bare,
      "other:" <> bare,
      bare,
      key <> "x",
      string.drop_end(key, 1),
    ],
    fn(wrong) {
      assert screens.place(kz, wrong) == Error(Unknown)
    },
  )
}

/// Crossbar removes a document by marking it.
pub fn removing_a_screen_withdraws_its_key_test() {
  let store = screen_store.new()
  let kz = fake.kazoo(store)
  let #(id, key) = screen_store.pair(kz, [])
  let db = kazoo.account_db(account)
  let assert Ok(document) = kz.datamgr.open_doc(db, id)
  fake.put_doc(store, db, doc.set(document, ["pvt_deleted"], doc.Bool(True)))
  assert screens.place(kz, key) == Error(Unknown)
  assert screens.scope_with(kz, screen_store.bare(key)) == Error(Unknown)
}

/// A disabled account's key opens nothing, and is not said to be a bad one:
/// it is good again when the account is enabled.
pub fn disabling_the_account_suspends_its_keys_test() {
  let store = screen_store.new()
  let kz = fake.kazoo(store)
  let key = paired_key(kz, [])
  let bare = screen_store.bare(key)
  let enable = fn(enabled) { screen_store.enable(store, enabled) }
  enable(False)
  assert screens.place(kz, key) == Error(Disabled)
  assert screens.scope_with(kz, bare) == Error(Disabled)
  // Only to somebody who has the key.
  assert screens.place(kz, key <> "x") == Error(Unknown)
  enable(True)
  let assert Ok(Paired(..)) = screens.place(kz, key)
  let assert Ok(_) = screens.scope_with(kz, bare)
}

/// A database that is down has not said the key is a bad one, and a
/// television told that it was would throw its key away.
pub fn a_database_that_is_down_is_not_a_bad_key_test() {
  let kz = fake.kazoo(screen_store.new())
  let key = paired_key(kz, [])
  let down =
    kazoo.Kazoo(
      ..kz,
      datamgr: kazoo.Datamgr(..kz.datamgr, open_doc: fn(_, _) {
        Error(kazoo.Unavailable)
      }),
    )
  assert screens.place(down, key) == Error(Unreachable)
  assert screens.scope_with(down, screen_store.bare(key)) == Error(Unreachable)
}

// --- What a screen may see ---------------------------------------------------

fn scope(shows: List(#(String, Value))) -> #(List(String), List(String)) {
  let kz = fake.kazoo(screen_store.new())
  let key = paired_key(kz, shows)
  let assert Ok(scope) = screens.scope_with(kz, screen_store.bare(key))
  assert scope.account_id == account
  #(scope.queues, scope.agents)
}

pub fn a_screen_with_no_board_sees_every_queue_test() {
  assert scope([]) == #([sales, support], [john, jane])
}

pub fn a_screen_of_one_queue_sees_that_queue_test() {
  assert scope([#("queue_id", doc.String(support))]) == #([support], [jane])
  assert scope([#("queue_id", doc.String("gone"))]) == #([], [])
}

pub fn a_screen_of_a_board_sees_the_boards_queues_test() {
  let shows = fn(id) { [#("wallboard_id", doc.String(id))] }
  assert scope(shows(screen_store.support_board)) == #([support], [jane])
  assert scope(shows(screen_store.every_board))
    == #([sales, support], [john, jane])
}

/// Not every queue, which is what no board at all is.
pub fn a_screen_whose_board_was_removed_sees_nothing_test() {
  assert scope([#("wallboard_id", doc.String("gone"))]) == #([], [])
  // Nor another document that happens to have the id.
  assert scope([#("wallboard_id", doc.String(support))]) == #([], [])
}

/// An agent added to a queue is one the next answer has.
pub fn what_a_screen_sees_is_read_afresh_test() {
  let store = screen_store.new()
  let kz = fake.kazoo(store)
  let key = paired_key(kz, [#("queue_id", doc.String(support))])
  screen_store.put_queue(store, support, "Support", [jane, john])
  let assert Ok(scope) = screens.scope_with(kz, screen_store.bare(key))
  assert scope.agents == [jane, john]
}

// --- Last seen ---------------------------------------------------------------

pub fn last_seen_is_written_now_and_then_test() {
  let store = screen_store.new()
  let kz = fake.kazoo(store)
  let #(id, key) = screen_store.pair(kz, [])
  let ask = fn() {
    let assert Ok(_) = screens.scope_with(kz, screen_store.bare(key))
    let assert Ok(document) = kz.datamgr.open_doc(kazoo.account_db(account), id)
    screens.last_seen(document)
  }
  let start = kz.now()
  let at = fn(after) { Some(modb.from_unix(start + after)) }
  assert ask() == at(0)
  fake.set_now(store, start + screens.seen_every_s - 1)
  assert ask() == at(0)
  fake.set_now(store, start + screens.seen_every_s)
  assert ask() == at(screens.seen_every_s)
  let assert Ok(accounts.Account(name: name, ..)) = accounts.fetch(kz, account)
  assert name != None
}
