//// Immutable ordered indexes for the queues and held calls. Keys here
//// are integers or pairs of integers. OTP orders pairs lexicographically.

import gleam/option.{type Option, None, Some}

pub type Index(k, v)

@external(erlang, "gb_trees", "empty")
pub fn new() -> Index(k, v)

@external(erlang, "gb_trees", "insert")
pub fn insert(key: k, value: v, index: Index(k, v)) -> Index(k, v)

@external(erlang, "gb_trees", "delete")
pub fn delete(key: k, index: Index(k, v)) -> Index(k, v)

@external(erlang, "gb_trees", "is_empty")
pub fn empty(index: Index(k, v)) -> Bool

@external(erlang, "gb_trees", "smallest")
fn smallest(index: Index(k, v)) -> #(k, v)

pub fn first(index: Index(k, v)) -> Option(#(k, v)) {
  case empty(index) {
    True -> None
    False -> Some(smallest(index))
  }
}

@external(erlang, "gb_trees", "values")
pub fn values(index: Index(k, v)) -> List(v)

@external(erlang, "gb_trees", "size")
pub fn size(index: Index(k, v)) -> Int
