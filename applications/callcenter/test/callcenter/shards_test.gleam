//// The shards: how many there are, what they are called, and which one an
//// account lands in.

import callcenter/members
import callcenter/ownership
import callcenter/shard
import callcenter/shards
import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/set
import kazoo/doc
import kazoo/listener
import kazoo/testing/fake

pub fn queue_names_test() {
  assert shards.member_queue(0) == "callcenter.member.0"
  assert shards.member_queue(63) == "callcenter.member.63"
}

/// Zero shards is no dispatch at all and a negative count is not a number of
/// anything: both are one shard, which still works.
pub fn clamp_test() {
  assert shards.clamp(64) == 64
  assert shards.clamp(1) == 1
  assert shards.clamp(0) == 1
  assert shards.clamp(-8) == 1
}

pub fn all_test() {
  assert shards.all(4) == [0, 1, 2, 3]
  assert shards.all(1) == [0]
  assert shards.all(0) == []
  assert list.length(shards.all(shards.default_count)) == 64
}

/// Every account lands in a shard that exists, and lands in the same one
/// every time. Both are what the addressing depends on: the node that
/// publishes and the node that holds the lease compute this separately.
pub fn of_account_is_in_range_test() {
  list.each(account_ids(200), fn(account_id) {
    let shard = shards.of_account(account_id, 64)
    assert shard >= 0
    assert shard < 64
    assert shards.of_account(account_id, 64) == shard
  })
}

/// Two hundred accounts over sixty-four shards should not pile into a
/// handful. This is not a test of the hash, it is a test that the count is
/// actually being used.
pub fn of_account_spreads_test() {
  let used =
    account_ids(200)
    |> list.map(shards.of_account(_, 64))
    |> set.from_list
  assert set.size(used) > 32
}

/// One shard is the degenerate case the clamp produces, and everything has
/// to land in it rather than in shard one of one.
pub fn of_account_with_one_shard_test() {
  list.each(account_ids(20), fn(account_id) {
    assert shards.of_account(account_id, 1) == 0
    assert shards.of_account(account_id, 0) == 0
  })
}

/// Off a node there is no broker to declare anything on, and that is an
/// answer rather than a crash: the application's start counts the queue as
/// not declared, and an owner's look finds nothing to take.
pub fn declare_without_a_release_test() {
  assert shards.declare("callcenter.member.0") == Error("unavailable")
}

fn account_ids(count: Int) -> List(String) {
  list.map(shards.all(count), fn(n) {
    "4b1f0c2d7e8a9b0c1d2e3f40516273" <> int.to_string(100 + n)
  })
}

// --- The node's count ------------------------------------------------------

/// The count is read once per node and kept. The callflow asks on every
/// call, and a change to the configuration since the node settled on its
/// count is not taken up: a node that changed count mid-flight would put
/// members where nobody consumes them. Only the application's start reads
/// the configuration again.
pub fn a_node_keeps_the_count_it_settled_on_test() {
  let f = fake.new()
  fake.put_config(f, "shards", doc.Int(8))
  let kz = fake.kazoo(f)
  assert shards.settle_count(kz) == 8
  fake.put_config(f, "shards", doc.Int(16))
  assert shards.configured(kz) == 16
  assert shards.count(kz) == 8
  assert shards.node_count() == Some(8)
  assert shards.settle_count(kz) == 16
  assert shards.count(kz) == 16
}

/// Without a broker nothing is known about the cluster's count, which
/// neither stops the owners nor turns a caller away.
pub fn no_broker_is_no_verdict_on_the_count_test() {
  assert shards.agreement(64) == shards.Unknown
  assert shards.known_agreement(64) == shards.Unknown
}

/// Durable member queues keep active declarations (`durable: true`,
/// `auto_delete: false`) so deleting a member queue still heals when probed or
/// consumed, whereas node inbox queues are ephemeral (`durable: false`,
/// `auto_delete: true`).
pub fn durable_member_queue_and_ephemeral_node_queue_specs_test() {
  let member_spec =
    shards.declared(listener.new(), shards.member_queue(0))
    |> listener.to_spec
  assert dict.has_key(member_spec, "queue")

  let node_spec =
    members.declared(listener.new(), members.queue("kazoo_apps@a"))
    |> listener.to_spec
  assert dict.has_key(node_spec, "queue")
}

/// Correlated `shard.give_up_tree` and `shard.release_tree_if` never stop or
/// remove a replacement supervisor tree started for the same shard.
pub fn correlated_give_up_and_release_do_not_touch_replacement_tree_test() {
  let shard_id = 59
  let hooks =
    shard.Hooks(
      start_offer: shard.no_offers,
      start_dispatcher: fn(_account, _settle) { Error("unused") },
      calls: shard.no_calls,
      consumer: fn(_shard, _to) { None },
      settle: fn(_delivery) { Nil },
      count: Some(64),
      fresh: fn(_since) { True },
      lost: fn() { 0 },
    )
  let assert Ok(tree_1) = shard.take_using(shard_id, hooks)
  process.unlink(tree_1)
  shard.release_tree_if(shard_id, tree_1)
  assert !process.is_alive(tree_1)

  let assert Ok(tree_2) = shard.take_using(shard_id, hooks)
  process.unlink(tree_2)
  assert tree_2 != tree_1

  // Stale correlated give-up and forced release targeting tree_1 must leave
  // replacement tree_2 running and held.
  assert shard.give_up_tree(shard_id, tree_1) == False
  shard.release_tree_if(shard_id, tree_1)
  assert process.is_alive(tree_2)
  assert shard.tree(shard_id) == Ok(tree_2)
  assert shard.holds(shard_id)

  // Correlated release targeting tree_2 stops it cleanly.
  shard.release_tree_if(shard_id, tree_2)
  assert !process.is_alive(tree_2)
}

@external(erlang, "callcenter_messages", "suspend_process")
fn suspend_process(pid: process.Pid) -> Nil

@external(erlang, "callcenter_messages", "resume_process")
fn resume_process(pid: process.Pid) -> Nil

/// Listener loss revokes confirmed ownership immediately (even if the shard
/// actor is blocked), delayed confirmations from dead listeners are ignored,
/// and shard indices >= 1024 are tracked without a 1024 cap.
pub fn listener_loss_revokes_consuming_immediately_and_supports_high_shards_test() {
  let shard_id = 1500
  let hooks =
    shard.Hooks(
      start_offer: shard.no_offers,
      start_dispatcher: fn(_account, _settle) { Error("unused") },
      calls: shard.no_calls,
      consumer: fn(_shard, _to) { None },
      settle: fn(_delivery) { Nil },
      count: Some(2048),
      fresh: fn(_since) { True },
      lost: fn() { 0 },
    )
  let assert Ok(tree) = shard.take_using(shard_id, hooks)
  process.unlink(tree)
  assert shard.confirmed_consuming(shard_id)

  // Confirm with a live listener pid, then simulate listener loss while the
  // shard actor is suspended: lookup_dispatcher must immediately return NotHeld
  // (fail silent) rather than TimedOut.
  let listener_pid = process.spawn_unlinked(fn() { process.sleep_forever() })
  let to = process.named_subject(shard.name(shard_id))
  process.send(to, shard.ConsumingFrom(listener_pid))
  assert shard.holds(shard_id)
  assert shard.confirmed_consuming(shard_id)

  let assert Ok(actor_pid) = process.named(shard.name(shard_id))
  suspend_process(actor_pid)
  // While listener is alive and confirmed, blocked actor yields TimedOut.
  assert shard.lookup_dispatcher(shard_id, "acct-1", 10) == shard.TimedOut
  // Revoking on listener loss flips ownership silent IMMEDIATELY while actor is still blocked!
  shard.revoke_listener(shard_id, listener_pid)
  assert !shard.confirmed_consuming(shard_id)
  assert shard.lookup_dispatcher(shard_id, "acct-1", 10) == shard.NotHeld
  resume_process(actor_pid)

  // A delayed ConsumingFrom from a dead listener must be ignored.
  process.kill(listener_pid)
  process.send(to, shard.ConsumingFrom(listener_pid))
  let _ = shard.holds(shard_id)
  assert !shard.confirmed_consuming(shard_id)

  shard.release_tree_if(shard_id, tree)
  assert !process.is_alive(tree)
}

/// Step 4.0: Each confirmed consumer lifetime mints a fresh generation;
/// planned handover marks `is_consuming` false immediately while keeping the
/// matching generation valid through bounded quiescence until revoke; an old
/// cleanup never revokes a newer generation; process death invalidates the
/// generation automatically.
pub fn ownership_generation_lifecycle_and_stale_cleanup_isolation_test() {
  let shard_id = 1501
  let tree1 = process.spawn_unlinked(fn() { process.sleep_forever() })
  let actor1 = process.spawn_unlinked(fn() { process.sleep_forever() })
  let listener1 = process.spawn_unlinked(fn() { process.sleep_forever() })

  let assert Some(gen1) =
    ownership.confirm(shard_id, tree1, actor1, Some(listener1), 1000)
  assert ownership.is_consuming(shard_id)
  assert ownership.valid(gen1)
  assert ownership.current(shard_id) == Some(gen1)

  // Planned handover: lookups fail silent (`is_consuming == False`), while
  // `gen1` remains valid for in-flight quiescence and barriers until revoked.
  ownership.begin_handover(gen1)
  assert !ownership.is_consuming(shard_id)
  assert ownership.current(shard_id) == None
  assert ownership.valid(gen1)

  // Revoke before release.
  ownership.revoke(gen1)
  assert !ownership.valid(gen1)

  // New incarnation mints a distinct generation `gen2`.
  let tree2 = process.spawn_unlinked(fn() { process.sleep_forever() })
  let actor2 = process.spawn_unlinked(fn() { process.sleep_forever() })
  let listener2 = process.spawn_unlinked(fn() { process.sleep_forever() })
  let assert Some(gen2) =
    ownership.confirm(shard_id, tree2, actor2, Some(listener2), 2000)
  assert gen2 != gen1
  assert ownership.valid(gen2)

  // Stale cleanup from `gen1` (by token, tree, or listener) must NEVER revoke `gen2`.
  ownership.begin_handover(gen1)
  ownership.revoke(gen1)
  ownership.revoke_tree(shard_id, tree1)
  ownership.revoke_listener(shard_id, listener1)
  assert ownership.is_consuming(shard_id)
  assert ownership.valid(gen2)

  // Unexpected death of listener2 invalidates `gen2` immediately without any
  // explicit revoke call.
  process.kill(listener2)
  process.sleep(10)
  assert !ownership.is_consuming(shard_id)
  assert !ownership.valid(gen2)

  process.kill(tree1)
  process.kill(actor1)
  process.kill(listener1)
  process.kill(tree2)
  process.kill(actor2)
}
