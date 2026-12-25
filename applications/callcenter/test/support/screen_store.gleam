//// An account with a queue and a saved wallboard, and a television paired
//// with it.

import gleam/list
import kazoo/doc.{type Value}
import kazoo/kazoo.{type Kazoo}
import kazoo/testing/fake.{type Fake}

import callcenter/screens

pub const account = "4b1f0c2d7e8a9b0c1d2e3f4051627384"

pub const support = "37139638ff5b68f155d8445178524df1"

pub const support_board = "9d2c4e6f8a0b1c3d5e7f9a1b3c5d7e9f"

pub const screen = "1c3e5a7b9d0f2a4c6e8b0d1f3a5c7e90"

pub fn new() -> Fake {
  let store =
    fake.new_with_views([
      fake.View(
        "maintenance/listing_by_mtime",
        screens.code_type,
        doc.get(_, ["pvt_modified"]),
      ),
    ])
  fake.put_account(store, account, "one.example.com", [])
  put(store, support, "queue", "Support")
  put(store, support_board, "wallboard", "Board")
  store
}

pub fn put(store: Fake, id: String, kind: String, name: String) -> Nil {
  fake.put_doc(store, kazoo.account_db(account), document(id, kind, name))
}

fn document(id: String, kind: String, name: String) -> Value {
  doc.object([
    #("_id", doc.String(id)),
    #("pvt_type", doc.String(kind)),
    #("name", doc.String(name)),
  ])
}

/// Set a private field of the account's document.
pub fn set_account(store: Fake, field: String, value: Bool) -> Nil {
  let db = kazoo.account_db(account)
  let assert Ok(document) = fake.lookup(store, db, account)
  fake.put_doc(store, db, doc.set(document, [field], doc.Bool(value)))
}

/// A television whose code has been typed in: the key it asks with.
pub fn pair(kz: Kazoo) -> String {
  let assert Ok(#(code, key)) = screens.ask(kz)
  let assert Ok(typed) = screens.open_code(kz, code.code)
  let assert Ok(Nil) = screens.claim(kz, typed, account, screen)
  let assert Ok(_) =
    kz.datamgr.save_doc(
      kazoo.account_db(account),
      document(screen, screens.doc_type, "Lobby"),
    )
  key
}

/// The claims of a screen's token that is good for `left` more seconds.
pub fn claims(
  kz: Kazoo,
  screen_id: String,
  left: Int,
) -> List(#(String, Value)) {
  list.flatten([
    [
      #("account_id", doc.String(account)),
      #("device_id", doc.String(screen_id)),
    ],
    [#("method", doc.String(screens.auth_method))],
    [#("exp", doc.Int(kz.now() + left))],
  ])
}
