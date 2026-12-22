//// Which names a node asks the broker about, and passive peer probing.

import callcenter/members
import callcenter/shards
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Pid}
import gleam/option.{None, Some}
import gleam/string
import kazoo/listener

/// `kz_nodes`'s names, then every member at the last look it has forgotten,
/// each once.
pub fn the_last_members_are_asked_about_again_test() {
  assert members.worth_asking(["a", "b"], []) == ["a", "b"]
  assert members.worth_asking(["a"], ["a", "b"]) == ["a", "b"]
  assert members.worth_asking(["a", "c"], ["b", "a"]) == ["a", "c", "b"]
}

/// Passive peer probing drops peers whose queue is absent (`Ok(None)` from
/// `404 NOT_FOUND`) or has zero consumers without creating a queue, while
/// keeping live consumers.
pub fn present_with_drops_missing_peer_without_creating_queue_test() {
  let result =
    members.present_with(["a", "dead", "idle", "b"], fn(name) {
      case name {
        "a" -> Ok(Some(#(0, 1)))
        "dead" -> Ok(None)
        "idle" -> Ok(Some(#(0, 0)))
        "b" -> Ok(Some(#(2, 1)))
        _ -> Error("unexpected")
      }
    })
  assert result == Ok(["a", "b"])
}

/// A timeout or transport error while probing any peer returns `Error` so
/// placement preserves its existing member set instead of evicting peers.
pub fn present_with_does_not_evict_peers_on_transport_error_test() {
  let result =
    members.present_with(["a", "b", "c"], fn(name) {
      case name {
        "a" -> Ok(Some(#(0, 1)))
        "b" -> Error("timeout")
        "c" -> Ok(Some(#(0, 1)))
        _ -> Error("unexpected")
      }
    })
  case result {
    Error(reason) -> {
      assert string.contains(reason, "callcenter.node.b")
      assert string.contains(reason, "timeout")
    }
    Ok(_) -> panic as "transport error must not return a partial member list"
  }
}

/// Only broker `NOT_FOUND` refusals classify a queue as confirmed absent;
/// timeouts, unavailability, precondition errors (even naming a queue that
/// contains `not_found`) and unrelated digits do not.
pub fn is_not_found_distinguishes_404_from_transport_errors_test() {
  assert shards.is_not_found("NOT_FOUND - no queue 'callcenter.node.dead'")
  assert shards.is_not_found(
    "{server_initiated_close,404,<<\"NOT_FOUND - no queue\">>}",
  )
  assert shards.is_not_found("{amqp_error,not_found,<<\"no queue\">>,none}")
  assert shards.is_not_found("not_found")
  assert !shards.is_not_found("timeout")
  assert !shards.is_not_found("unavailable")
  assert !shards.is_not_found("PRECONDITION_FAILED")
  assert !shards.is_not_found(
    "PRECONDITION_FAILED - inequivalent arg for queue 'callcenter.node.not_found'",
  )
  assert !shards.is_not_found(
    "{server_initiated_close,406,<<\"PRECONDITION_FAILED - queue 'callcenter.node.not_found'\">>}",
  )
  assert !shards.is_not_found("noproc <0.404.0>")
}

/// Decoded `listener.Other({'EXIT', Owner, Reason})` matches `is_owner_exit_info`,
/// whereas exit signals from other pids or non-exit messages do not.
pub fn listener_owner_exit_unwraps_decoded_other_info_test() {
  let owner = process.self()
  let other = process.spawn_unlinked(fn() { Nil })
  let wrapped_owner_exit = listener.decode_info(exit_signal_tuple(owner))
  let wrapped_other_exit = listener.decode_info(exit_signal_tuple(other))
  assert members.is_owner_exit_info(wrapped_owner_exit, owner)
  assert !members.is_owner_exit_info(wrapped_other_exit, owner)
  assert !members.is_owner_exit_info(listener.Consuming(True), owner)
}

@external(erlang, "callcenter_messages", "exit_signal")
fn exit_signal_tuple(pid: Pid) -> Dynamic

/// Off a release without a broker, passive probing reports `Error("unavailable")`
/// rather than `Ok(None)` so it is never confused with a confirmed missing peer.
pub fn probe_passive_without_a_release_is_unavailable_test() {
  assert shards.probe_passive(members.queue("kazoo_apps@dead"))
    == Error("unavailable")
}
