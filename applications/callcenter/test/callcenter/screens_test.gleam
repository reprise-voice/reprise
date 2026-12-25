//// Pairing a television with an account, and the token it is given.

import gleam/list
import gleam/option.{Some}
import gleam/string
import kazoo/doc
import kazoo/kazoo
import kazoo/modb
import kazoo/testing/fake

import callcenter/screens.{Paired, Unknown, Unreachable, Waiting}
import callcenter/system
import support/screen_store.{account, screen}

pub fn a_code_can_be_read_across_a_room_test() {
  let kz = fake.kazoo(screen_store.new())
  let assert Ok(#(code, key)) = screens.ask(kz)
  assert string.length(code.code) == 8
  assert code.expires == kz.now() + screens.code_lifetime_s
  assert string.starts_with(key, code.code <> ".")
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
  assert fake.minted(store) == []

  let key = screen_store.pair(kz)
  let assert Ok(Paired(account_id:, screen_id:, token:)) =
    screens.place(kz, key)
  assert #(account_id, screen_id) == #(account, screen)
  // What Crossbar finds the rules by, and what the token is signed with.
  assert fake.minted(store)
    == [
      #(
        token,
        doc.object(screen_store.claims(kz, screen, screens.token_lifetime_s)),
      ),
    ]
}

/// The answer may be lost on its way, so asking again works, for a while.
pub fn the_token_can_be_asked_for_again_test() {
  let store = screen_store.new()
  let kz = fake.kazoo(store)
  let key = screen_store.pair(kz)
  let start = kz.now()
  let assert Ok(Paired(..)) = screens.place(kz, key)
  fake.set_now(store, start + 2 * screens.code_lifetime_s - 1)
  let assert Ok(Paired(..)) = screens.place(kz, key)
  fake.set_now(store, start + 2 * screens.code_lifetime_s)
  assert screens.place(kz, key) == Error(Unknown)
}

pub fn the_key_is_not_kept_test() {
  let store = screen_store.new()
  let kz = fake.kazoo(store)
  let assert Ok(#(_, secret)) = string.split_once(screen_store.pair(kz), ".")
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
  let key = screen_store.pair(kz)
  list.each(
    ["", ".", "BCDF2345", "BCDF2345.x", key <> "x", string.drop_end(key, 1)],
    fn(wrong) {
      assert screens.place(kz, wrong) == Error(Unknown)
    },
  )
}

/// Crossbar removes a document by marking it.
pub fn a_screen_that_was_removed_gets_no_token_test() {
  let store = screen_store.new()
  let kz = fake.kazoo(store)
  let key = screen_store.pair(kz)
  let db = kazoo.account_db(account)
  let assert Ok(document) = kz.datamgr.open_doc(db, screen)
  fake.put_doc(store, db, doc.set(document, ["pvt_deleted"], doc.Bool(True)))
  assert screens.place(kz, key) == Error(Unknown)
}

/// Its secret is what a screen's token is signed with, and a removed
/// document is still there to be read.
pub fn removing_a_screen_changes_its_secret_test() {
  let kz = fake.kazoo(screen_store.new())
  let secret = fn(document) {
    doc.get_string(document, ["pvt_signature_secret"])
  }
  let document = doc.object([#("pvt_signature_secret", doc.String("old"))])
  let assert Ok(new) = secret(screens.withdrawn(kz, document))
  assert new != "old"
  assert string.length(new) == 32
}

/// A television told that its key was a bad one would throw it away.
pub fn a_database_that_is_down_is_not_a_bad_key_test() {
  let kz = fake.kazoo(screen_store.new())
  let key = screen_store.pair(kz)
  let down =
    kazoo.Kazoo(
      ..kz,
      datamgr: kazoo.Datamgr(..kz.datamgr, open_doc: fn(_, _) {
        Error(kazoo.Unavailable)
      }),
    )
  assert screens.place(down, key) == Error(Unreachable)
}

pub fn a_token_is_due_at_half_its_time_test() {
  let kz = fake.kazoo(screen_store.new())
  let half = screens.token_lifetime_s / 2
  let due = fn(left) {
    screens.is_due(kz, doc.object(screen_store.claims(kz, screen, left)))
  }
  assert !due(half)
  assert due(half - 1)
}

pub fn a_token_is_one_screens_own_test() {
  let kz = fake.kazoo(screen_store.new())
  let claims = doc.object(screen_store.claims(kz, screen, 60))
  assert screens.is_token_of(claims, screen)
  assert !screens.is_token_of(claims, "another")
  assert !screens.is_token_of(
    doc.set(claims, ["method"], doc.String("cb_user_auth")),
    screen,
  )
  assert !screens.is_token_of(doc.object([]), screen)
}

pub fn last_seen_is_written_now_and_then_test() {
  let store = screen_store.new()
  let kz = fake.kazoo(store)
  let _ = screen_store.pair(kz)
  let seen = fn() {
    let read = fn() {
      let assert Ok(document) =
        kz.datamgr.open_doc(kazoo.account_db(account), screen)
      document
    }
    screens.seen(kz, account, read())
    screens.last_seen(read())
  }
  let start = kz.now()
  let at = fn(after) { Some(modb.from_unix(start + after)) }
  assert seen() == at(0)
  fake.set_now(store, start + screens.seen_every_s - 1)
  assert seen() == at(0)
  fake.set_now(store, start + screens.seen_every_s)
  assert seen() == at(screens.seen_every_s)
}
