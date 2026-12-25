//// An account with two queues, an agent on each and two saved wallboards,
//// and a television paired with it.

import gleam/list
import gleam/string
import kazoo/doc.{type Value}
import kazoo/kazoo.{type Kazoo}
import kazoo/testing/fake.{type Fake}

import callcenter/screens

pub const account = "4b1f0c2d7e8a9b0c1d2e3f4051627384"

pub const support = "37139638ff5b68f155d8445178524df1"

pub const sales = "8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d"

/// On Support.
pub const jane = "f2a1c66b6d2e1f6a4dcd6fa2b45c5a91"

/// On Sales.
pub const john = "8bd2ec3c8c8c9b58f7db4c9d1b2e6d3a"

/// Shows Support, and its agents without their names.
pub const support_board = "9d2c4e6f8a0b1c3d5e7f9a1b3c5d7e9f"

/// Names no queue, and so shows every one.
pub const every_board = "0f1e2d3c4b5a69788796a5b4c3d2e1f0"

pub fn new() -> Fake {
  let store =
    fake.new_with_views([
      fake.View(screens.queues_view, "queue", doc.get(_, ["_id"])),
      fake.View(
        "maintenance/listing_by_mtime",
        screens.code_type,
        doc.get(_, ["pvt_modified"]),
      ),
    ])
  fake.put_account(store, account, "one.example.com", [])
  put_queue(store, support, "Support", [jane])
  put_queue(store, sales, "Sales", [john])
  put_user(store, jane, "Jane", "Doe")
  put_user(store, john, "John", "Roe")
  put_board(store, support_board, [
    #("queues", doc.List([doc.String(support)])),
    #("show_agent_names", doc.Bool(False)),
  ])
  put_board(store, every_board, [#("queues", doc.List([]))])
  store
}

fn put(store: Fake, id: String, kind: String, fields: List(#(String, Value))) {
  fake.put_doc(
    store,
    kazoo.account_db(account),
    doc.object([
      #("_id", doc.String(id)),
      #("pvt_type", doc.String(kind)),
      ..fields
    ]),
  )
}

pub fn put_queue(
  store: Fake,
  id: String,
  name: String,
  agents: List(String),
) -> Nil {
  put(store, id, "queue", [
    #("name", doc.String(name)),
    #(
      "agents",
      doc.List(
        list.map(agents, fn(agent) { doc.object([#("id", doc.String(agent))]) }),
      ),
    ),
  ])
}

fn put_user(store: Fake, id: String, first: String, last: String) -> Nil {
  put(store, id, "user", [
    #("first_name", doc.String(first)),
    #("last_name", doc.String(last)),
    #("username", doc.String(string.lowercase(first))),
    #("email", doc.String(string.lowercase(first) <> "@example.com")),
  ])
}

fn put_board(store: Fake, id: String, fields: List(#(String, Value))) -> Nil {
  put(store, id, "wallboard", [#("name", doc.String("Board")), ..fields])
}

/// Disable the account, or enable it again.
pub fn enable(store: Fake, enabled: Bool) -> Nil {
  let db = kazoo.account_db(account)
  let assert Ok(document) = fake.lookup(store, db, account)
  fake.put_doc(store, db, doc.set(document, ["pvt_enabled"], doc.Bool(enabled)))
}

/// A television paired with the account, showing what `shows` says: the
/// screen's id and its key.
pub fn pair(kz: Kazoo, shows: List(#(String, Value))) -> #(String, String) {
  let assert Ok(#(code, waiting)) = screens.ask(kz)
  let assert Ok(document) = screens.open_code(kz, code.code)
  let id = "1c3e5a7b9d0f2a4c6e8b0d1f3a5c7e90"
  let assert Ok(Nil) = screens.claim(kz, document, account, id)
  let assert Ok(_) =
    kz.datamgr.save_doc(
      kazoo.account_db(account),
      doc.object(
        list.flatten([
          [#("_id", doc.String(id)), #("name", doc.String("Lobby"))],
          shows,
          screens.private_fields(document),
        ]),
      ),
    )
  let assert Ok(screens.Paired(_, key:)) = screens.place(kz, waiting)
  #(id, key)
}

/// A lasting key as blackhole hands it on, with its kind taken off.
pub fn bare(key: String) -> String {
  let assert Ok(#("wallboard", bare)) = string.split_once(key, ":")
  bare
}
