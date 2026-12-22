//// Several nodes' placements against one broker, in one VM: where the shards
//// settle, and what moves when a node dies, comes back, freezes, or cannot
//// take shards at all.
////
//// The broker is an actor that knows which nodes are members, who consumes
//// each shard's queue, and which shards are too busy to answer being given
//// up; it passes a
//// want to the member it is addressed to, as the member's own queue would.
//// Each node is a real placement actor whose hooks talk to it. Nothing
//// ticks on its own: every look is sent by hand, so a run is the same every
//// time.

import callcenter/metrics
import callcenter/ownership
import callcenter/placement
import callcenter/records
import callcenter/shards
import callcenter/types
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/erlang/reference
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/set.{type Set}
import kazoo/doc
import support/cluster
import support/flag

const count = 64

// --- The broker -------------------------------------------------------------

type World {
  World(
    /// The names `kz_nodes` lists, as each node sees them.
    listed: Dict(String, List(String)),
    /// The members, each with its placement: whoever consumes its own
    /// queue.
    present: Dict(String, Subject(placement.Message)),
    /// The nodes whose shard count is not the cluster's.
    disagreeing: Set(String),
    /// The nodes whose every take fails.
    broken: Set(String),
    /// Who consumes each shard's member queue, and the tree doing it.
    owners: Dict(Int, #(String, Pid)),
    /// The shards too busy to answer being given up.
    stuck: Set(Int),
    /// How long a shard takes to answer whether it will give itself up.
    give_up_ms: Int,
    /// The clock, in milliseconds.
    now: Int,
    /// Every take, newest first: the shard and the node.
    takes: List(#(Int, String)),
  )
}

type Ask {
  Agreed(node: String, done: Subject(Bool))
  Join(node: String, inbox: Subject(placement.Message), done: Subject(Nil))
  Leave(node: String)
  Members(node: String, known: List(String), done: Subject(List(String)))
  Probe(shard: Int, done: Subject(Int))
  Take(node: String, shard: Int, done: Subject(Result(Pid, String)))
  Adopt(node: String, shard: Int, done: Subject(Result(Pid, Nil)))
  GiveUp(node: String, shard: Int, tree: Pid, done: Subject(Bool))
  Release(node: String, shard: Int, tree: Pid)
  Want(from: String, to: String, shards: List(Int), done: Subject(Nil))
  Now(done: Subject(Int))
  Change(change: fn(World) -> World, done: Subject(Nil))
  Get(done: Subject(World))
}

fn world() -> Subject(Ask) {
  let assert Ok(started) =
    actor.new(
      World(
        listed: dict.new(),
        present: dict.new(),
        disagreeing: set.new(),
        broken: set.new(),
        owners: dict.new(),
        stuck: set.new(),
        give_up_ms: 0,
        now: 1_000_000,
        takes: [],
      ),
    )
    |> actor.on_message(serve)
    |> actor.start
  started.data
}

fn serve(w: World, ask: Ask) -> actor.Next(World, Ask) {
  case ask {
    Agreed(node, done) -> {
      process.send(done, !set.contains(w.disagreeing, node))
      actor.continue(w)
    }
    Join(node, inbox, done) -> {
      process.send(done, Nil)
      actor.continue(World(..w, present: dict.insert(w.present, node, inbox)))
    }
    Leave(node) ->
      actor.continue(World(..w, present: dict.delete(w.present, node)))
    // As `members.now` asks: the names `kz_nodes` lists and the members
    // the node saw at its last look.
    Members(node, known, done) -> {
      let listed = dict.get(w.listed, node) |> option_list
      process.send(
        done,
        [node, ..list.append(listed, known)]
          |> list.unique
          |> list.filter(fn(name) { dict.has_key(w.present, name) }),
      )
      actor.continue(w)
    }
    Probe(shard, done) -> {
      process.send(done, case dict.has_key(w.owners, shard) {
        True -> 1
        False -> 0
      })
      actor.continue(w)
    }
    // The broker's exclusive consumer: the first to ask has it.
    Take(node, shard, done) ->
      case dict.has_key(w.owners, shard), set.contains(w.broken, node) {
        _, True -> {
          process.send(done, Error("this node cannot take anything"))
          actor.continue(w)
        }
        True, False -> {
          process.send(done, Error("in exclusive use"))
          actor.continue(w)
        }
        False, False -> {
          let tree = process.spawn_unlinked(fn() { process.sleep_forever() })
          process.send(done, Ok(tree))
          actor.continue(
            World(
              ..w,
              owners: dict.insert(w.owners, shard, #(node, tree)),
              takes: [#(shard, node), ..w.takes],
            ),
          )
        }
      }
    Adopt(node, shard, done) -> {
      process.send(done, case dict.get(w.owners, shard) {
        Ok(#(owner, tree)) if owner == node -> Ok(tree)
        _ -> Error(Nil)
      })
      actor.continue(w)
    }
    GiveUp(node, shard, tree, done) ->
      case set.contains(w.stuck, shard) {
        True -> {
          process.send(done, False)
          actor.continue(w)
        }
        False -> {
          process.send(done, True)
          actor.continue(free(w, node, shard, tree))
        }
      }
    Release(node, shard, tree) -> actor.continue(free(w, node, shard, tree))
    Want(from, to, asked, done) -> {
      case dict.get(w.present, to) {
        Ok(inbox) -> process.send(inbox, placement.Wanted(from, asked))
        Error(Nil) -> Nil
      }
      process.send(done, Nil)
      actor.continue(w)
    }
    Now(done) -> {
      process.send(done, w.now)
      actor.continue(w)
    }
    Change(change, done) -> {
      process.send(done, Nil)
      actor.continue(change(w))
    }
    Get(done) -> {
      process.send(done, w)
      actor.continue(w)
    }
  }
}

fn option_list(listed: Result(List(String), Nil)) -> List(String) {
  case listed {
    Ok(listed) -> listed
    Error(Nil) -> []
  }
}

/// The shard's consumer goes, if it is that node's and matches `expected`:
/// its tree ends. Never touches a replacement tree.
fn free(w: World, node: String, shard: Int, expected: Pid) -> World {
  case dict.get(w.owners, shard) {
    Ok(#(owner, tree)) if owner == node && tree == expected -> {
      process.kill(tree)
      World(..w, owners: dict.delete(w.owners, shard))
    }
    _ -> w
  }
}

fn change(w: Subject(Ask), how: fn(World) -> World) -> Nil {
  process.call(w, 1000, Change(how, _))
}

fn seen(w: Subject(Ask)) -> World {
  process.call(w, 1000, Get)
}

// --- The nodes --------------------------------------------------------------

type Node {
  Node(name: String, pid: Pid, to: Subject(placement.Message))
}

fn hooks(w: Subject(Ask), name: String) -> placement.Hooks {
  placement.Hooks(
    node: name,
    agreed: fn() { Ok(process.call(w, 1000, Agreed(name, _))) },
    join: fn(inbox) {
      process.call(w, 1000, Join(name, inbox, _))
      Ok(fn() { process.send(w, Leave(name)) })
    },
    members: fn(known) { Ok(process.call(w, 1000, Members(name, known, _))) },
    probe: fn(shard) { Ok(#(0, process.call(w, 1000, Probe(shard, _)))) },
    take: fn(shard) { process.call(w, 1000, Take(name, shard, _)) },
    adopt: fn(shard) { process.call(w, 1000, Adopt(name, shard, _)) },
    give_up: fn(shard, tree) {
      process.sleep(seen(w).give_up_ms)
      process.call(w, 1000, GiveUp(name, shard, tree, _))
    },
    release: fn(shard, tree) { process.send(w, Release(name, shard, tree)) },
    want: fn(to, asked) { process.call(w, 1000, Want(name, to, asked, _)) },
    now_ms: fn() { process.call(w, 1000, Now) },
    // Nothing ticks on its own here: every look is sent by hand.
    tick_ms: 3_600_000,
    jitter_ms: 0,
    pass_timeout_ms: 5000,
  )
}

/// A node, which `kz_nodes` on every node lists from now on.
fn node(w: Subject(Ask), name: String) -> Node {
  change(w, fn(w) {
    World(
      ..w,
      listed: dict.map_values(w.listed, fn(_node, listed) {
          list.unique([name, ..listed])
        })
        |> dict.insert(name, dict.keys(w.listed) |> list.prepend(name)),
    )
  })
  start(w, name)
}

fn start(w: Subject(Ask), name: String) -> Node {
  let assert Ok(started) = placement.start(count, hooks(w, name), False)
  // The test's process must not go down with a node that is killed.
  process.unlink(started.pid)
  let node = Node(name: name, pid: started.pid, to: started.data)
  // Its first look is its own, on start; wait for it to settle.
  quiet(node, 500)
  node
}

/// A node dies: its placement, its trees and its connection all go, so its
/// consumers do, and it is no member. `kz_nodes` goes on listing it.
fn kill(w: Subject(Ask), node: Node) -> Nil {
  process.kill(node.pid)
  change(w, fn(w) {
    let owners =
      dict.filter(w.owners, fn(_shard, owner) {
        case owner.0 == node.name {
          True -> {
            process.kill(owner.1)
            False
          }
          False -> True
        }
      })
    World(..w, owners: owners, present: dict.delete(w.present, node.name))
  })
}

fn report(node: Node) -> placement.Seen {
  process.call(node.to, 5000, placement.Report)
}

/// Every node looks once, in turn, and then answers once every want sent to
/// it during the round has been dealt with and every shard it was asking
/// has answered.
fn round(nodes: List(Node)) -> Nil {
  list.each(nodes, fn(node) {
    process.send(node.to, placement.Look)
    quiet(node, 500)
  })
  list.each(nodes, fn(node) { quiet(node, 500) })
}

fn quiet(node: Node, attempts: Int) -> Nil {
  let state = report(node)
  case state.probing, state.taking, state.handing, state.wanting, attempts {
    False, [], [], 0, _ -> Nil
    _, _, _, _, 0 -> panic as "placement never settled"
    _, _, _, _, _ -> {
      process.sleep(5)
      quiet(node, attempts - 1)
    }
  }
}

fn wait_until(predicate: fn() -> Bool, attempts: Int) -> Nil {
  case predicate(), attempts {
    True, _ -> Nil
    False, 0 -> panic as "condition was never met"
    False, _ -> {
      process.sleep(5)
      wait_until(predicate, attempts - 1)
    }
  }
}

fn rounds(nodes: List(Node), times: Int) -> Nil {
  case times {
    0 -> Nil
    _ -> {
      round(nodes)
      rounds(nodes, times - 1)
    }
  }
}

fn held(w: Subject(Ask), name: String) -> List(Int) {
  seen(w).owners
  |> dict.to_list
  |> list.filter_map(fn(owner) {
    case owner.1.0 == name {
      True -> Ok(owner.0)
      False -> Error(Nil)
    }
  })
}

fn takes(w: Subject(Ask)) -> List(#(Int, String)) {
  seen(w).takes
}

fn forget_takes(w: Subject(Ask)) -> Nil {
  change(w, fn(w) { World(..w, takes: []) })
}

/// Every shard is held, and by the node it is assigned to among `members`.
fn settled_as_assigned(w: Subject(Ask), members: List(String)) -> Bool {
  let assigned = shards.assign(count, members)
  let owners = seen(w).owners
  dict.size(owners) == count
  && dict.to_list(assigned)
  |> list.all(fn(assignment) {
    case dict.get(owners, assignment.0) {
      Ok(#(owner, _tree)) -> owner == assignment.1
      Error(Nil) -> False
    }
  })
}

/// No shard was taken twice in the takes kept, and none by a node that had
/// it before: each moved at most once.
fn each_moved_at_most_once(w: Subject(Ask)) -> Bool {
  let shards_taken = list.map(takes(w), fn(take) { take.0 })
  list.length(shards_taken) == list.length(list.unique(shards_taken))
}

fn stop(nodes: List(Node)) -> Nil {
  list.each(nodes, fn(node) { process.kill(node.pid) })
}

const a = "kazoo_apps@a"

const b = "kazoo_apps@b"

const c = "kazoo_apps@c"

// --- The tests --------------------------------------------------------------

/// Two nodes starting together settle on half each, every shard where it is
/// assigned, and nothing taken twice.
pub fn two_nodes_hold_half_each_test() {
  let w = world()
  let node_a = node(w, a)
  let node_b = node(w, b)
  rounds([node_a, node_b], 3)
  assert settled_as_assigned(w, [a, b])
  assert list.length(held(w, a)) == 32
  assert list.length(held(w, b)) == 32
  // Whatever a took before b was a member went to b once, and no more.
  assert each_moved_at_most_once_after_the_first(w)
  stop([node_a, node_b])
}

/// The first take of every shard is the cold start's; after it, each moved
/// at most once.
fn each_moved_at_most_once_after_the_first(w: Subject(Ask)) -> Bool {
  let taken = list.map(takes(w), fn(take) { take.0 })
  list.all(list.unique(taken), fn(shard) {
    list.count(taken, fn(other) { other == shard }) <= 2
  })
}

/// A node is killed: the dead node is still listed by `kz_nodes`, but it
/// is no member, and the survivor takes every shard it held in one look.
pub fn a_dead_nodes_shards_are_taken_in_one_look_test() {
  let w = world()
  let node_a = node(w, a)
  let node_b = node(w, b)
  rounds([node_a, node_b], 3)
  let theirs = held(w, b)
  assert list.length(theirs) == 32

  kill(w, node_b)
  round([node_a])
  assert list.length(held(w, a)) == 64
  stop([node_a])
}

/// The give-back: the node that died comes back, asks for its
/// shards, and has each back once; the survivor takes nothing back.
pub fn a_node_that_returns_is_given_its_shards_back_once_test() {
  let w = world()
  let node_a = node(w, a)
  let node_b = node(w, b)
  rounds([node_a, node_b], 3)
  kill(w, node_b)
  round([node_a])
  assert list.length(held(w, a)) == 64

  forget_takes(w)
  let node_b = start(w, b)
  rounds([node_a, node_b], 3)
  assert settled_as_assigned(w, [a, b])
  assert list.length(held(w, b)) == 32
  // Only b took anything, and each shard once.
  assert list.all(takes(w), fn(take) { take.1 == b })
  assert list.length(takes(w)) == 32
  assert each_moved_at_most_once(w)

  // And it stays put.
  forget_takes(w)
  rounds([node_a, node_b], 5)
  assert takes(w) == []
  stop([node_a, node_b])
}

/// The flap: a node that comes back is one name
/// with two lives, and the survivor's `kz_nodes` drops the name when the
/// first life's entry runs out -- after the second life's queue is consumed
/// and before its heartbeat is heard. The returned node stays a member all
/// the same, since the broker still says its queue is consumed, and its
/// shards move to it once and never back.
pub fn a_returned_node_kz_nodes_forgets_stays_a_member_test() {
  let w = world()
  let node_a = node(w, a)
  let node_b = node(w, b)
  rounds([node_a, node_b], 3)
  kill(w, node_b)
  round([node_a])
  assert list.length(held(w, a)) == 64

  forget_takes(w)
  let node_b = start(w, b)
  round([node_a, node_b])
  assert report(node_a).members == [a, b]

  // The first life's entry runs out on a.
  change(w, fn(w) { World(..w, listed: dict.insert(w.listed, a, [a])) })
  rounds([node_a, node_b], 3)
  assert report(node_a).members == [a, b]
  assert settled_as_assigned(w, [a, b])
  assert list.all(takes(w), fn(take) { take.1 == b })
  assert list.length(takes(w)) == 32

  // The second life's heartbeat is heard, and nothing moves.
  change(w, fn(w) { World(..w, listed: dict.insert(w.listed, a, [a, b])) })
  forget_takes(w)
  rounds([node_a, node_b], 3)
  assert takes(w) == []
  stop([node_a, node_b])
}

/// A node that stops is dropped at once, however long it was a member: the
/// broker says its queue has no consumer.
pub fn a_member_that_stops_is_no_member_at_once_test() {
  let w = world()
  let node_a = node(w, a)
  let node_b = node(w, b)
  rounds([node_a, node_b], 3)
  change(w, fn(w) { World(..w, listed: dict.insert(w.listed, a, [a])) })
  round([node_a])
  assert report(node_a).members == [a, b]
  kill(w, node_b)
  round([node_a])
  assert report(node_a).members == [a]
  assert list.length(held(w, a)) == 64
  stop([node_a])
}

/// A node whose shard count is not the cluster's is no member: it takes
/// nothing and is given nothing, however long it asks.
pub fn a_node_with_the_wrong_count_takes_nothing_and_is_given_nothing_test() {
  let w = world()
  change(w, fn(w) { World(..w, disagreeing: set.from_list([b])) })
  let node_a = node(w, a)
  let node_b = node(w, b)
  rounds([node_a, node_b], 4)
  assert list.length(held(w, a)) == 64
  assert held(w, b) == []
  assert report(node_b).members == []
  stop([node_a, node_b])
}

/// A shard too busy to answer being given up stays where it is when its node
/// is asked for it, until the patience runs out: then it moves all the same.
pub fn a_shard_that_does_not_answer_moves_after_the_patience_test() {
  let w = world()
  let node_a = node(w, a)
  round([node_a])
  assert list.length(held(w, a)) == 64

  let assigned = shards.assign(count, [a, b])
  let assert Ok(#(stuck, _b)) =
    dict.to_list(assigned) |> list.find(fn(assigned) { assigned.1 == b })
  change(w, fn(w) { World(..w, stuck: set.from_list([stuck])) })
  let node_b = node(w, b)
  rounds([node_a, node_b], 3)
  assert list.length(held(w, b)) == 31
  assert list.contains(held(w, a), stuck)

  change(w, fn(w) { World(..w, now: w.now + placement.patience_ms) })
  rounds([node_a, node_b], 2)
  assert settled_as_assigned(w, [a, b])
  stop([node_a, node_b])
}

/// A member that cannot take the shards it is assigned leaves them free,
/// and the other takes them once they have been free for `orphan_ms`, and
/// not before.
pub fn a_shard_nobody_takes_is_taken_as_an_orphan_test() {
  let w = world()
  change(w, fn(w) { World(..w, broken: set.from_list([b])) })
  let node_a = node(w, a)
  let node_b = node(w, b)
  rounds([node_a, node_b], 3)
  assert list.length(held(w, a)) == 32
  assert held(w, b) == []

  change(w, fn(w) { World(..w, now: w.now + placement.orphan_ms - 1) })
  round([node_a])
  assert list.length(held(w, a)) == 32

  change(w, fn(w) { World(..w, now: w.now + 1) })
  round([node_a])
  assert list.length(held(w, a)) == 64
  stop([node_a, node_b])
}

/// Shards asked for are handed over from processes of their own: a node
/// whose shards are slow to give themselves up goes on answering, and every
/// one of them is handed over in the time one takes.
pub fn a_slow_hand_over_does_not_hold_the_placement_up_test() {
  let w = world()
  let node_a = node(w, a)
  round([node_a])
  assert list.length(held(w, a)) == 64

  change(w, fn(w) { World(..w, give_up_ms: 300) })
  let node_b = node(w, b)
  // a sees b on its next look, and hears b's next want.
  process.send(node_a.to, placement.Look)
  quiet(node_a, 500)
  process.send(node_b.to, placement.Look)
  quiet(node_b, 500)
  wait_until(fn() { list.length(report(node_a).handing) == 32 }, 200)
  assert list.length(report(node_a).handing) == 32
  quiet(node_a, 200)
  assert list.length(held(w, a)) == 32
  stop([node_a, node_b])
}

/// A want for a shard the holder sees assigned to itself, or to somebody
/// other than the asker, is not the holder's to give.
pub fn a_want_for_a_shard_assigned_elsewhere_is_refused_test() {
  let w = world()
  let node_a = node(w, a)
  let node_b = node(w, b)
  rounds([node_a, node_b], 3)
  let theirs = held(w, a)
  forget_takes(w)
  process.send(node_a.to, placement.Wanted(b, theirs))
  process.send(node_a.to, placement.Wanted(c, theirs))
  let _ = report(node_a)
  assert held(w, a) == theirs
  assert takes(w) == []
  stop([node_a, node_b])
}

/// Two nodes that see different members -- b has not heard of c yet -- move
/// nothing between them that they do not agree on: nothing moves twice, and
/// once b hears of c every shard is where all three say.
pub fn nodes_that_see_different_members_move_nothing_twice_test() {
  let w = world()
  let node_a = node(w, a)
  let node_b = node(w, b)
  rounds([node_a, node_b], 3)
  forget_takes(w)

  // c starts; a hears of it at once, b does not.
  change(w, fn(w) {
    World(
      ..w,
      listed: w.listed
        |> dict.insert(a, [a, b, c])
        |> dict.insert(b, [a, b])
        |> dict.insert(c, [a, b, c]),
    )
  })
  let node_c = start(w, c)
  rounds([node_a, node_b, node_c], 4)
  assert each_moved_at_most_once(w)
  assert dict.size(seen(w).owners) == count

  change(w, fn(w) { World(..w, listed: dict.insert(w.listed, b, [a, b, c])) })
  rounds([node_a, node_b, node_c], 4)
  assert settled_as_assigned(w, [a, b, c])
  assert each_moved_at_most_once(w)
  stop([node_a, node_b, node_c])
}

/// A placement its supervisor restarted finds the trees it was running and
/// watches them again, and takes nothing twice.
pub fn a_restarted_placement_adopts_its_trees_test() {
  let w = world()
  let node_a = node(w, a)
  let node_b = node(w, b)
  rounds([node_a, node_b], 3)
  let ours = held(w, a)
  forget_takes(w)

  process.kill(node_a.pid)
  let node_a = start(w, a)
  assert report(node_a).held == list.sort(ours, int.compare)
  rounds([node_a, node_b], 2)
  assert takes(w) == []
  stop([node_a, node_b])
}

// --- Step 3: Responsiveness, worker isolation, stale-pass & handover fencing

type DriverState {
  DriverState(
    agreed: Result(Bool, Nil),
    members: Result(List(String), String),
    now: Int,
    joins: Int,
    leaves: Int,
    passes: Int,
    probed: List(Int),
    takes: List(Int),
    wants: List(#(String, List(Int))),
    releases: List(#(Int, Pid)),
    probe_fn: fn(Int, Int) -> Result(#(Int, Int), String),
    take_fn: fn(Int) -> Result(Pid, String),
    give_up_fn: fn(Int, Pid) -> Bool,
  )
}

type DriverMsg {
  DAgreed(Subject(Result(Bool, Nil)))
  DJoin(Subject(Nil))
  DLeave
  DMembers(Subject(#(Int, Result(List(String), String))))
  DProbeConfig(Int, Subject(fn(Int, Int) -> Result(#(Int, Int), String)))
  DTakeConfig(Int, Subject(fn(Int) -> Result(Pid, String)))
  DGiveUpConfig(Subject(fn(Int, Pid) -> Bool))
  DRelease(Int, Pid)
  DWant(String, List(Int))
  DNow(Subject(Int))
  DUpdate(fn(DriverState) -> DriverState, Subject(Nil))
  DSnapshot(Subject(DriverState))
}

fn new_driver(initial_members: List(String)) -> Subject(DriverMsg) {
  let assert Ok(started) =
    actor.new(
      DriverState(
        agreed: Ok(True),
        members: Ok(initial_members),
        now: 1_000_000,
        joins: 0,
        leaves: 0,
        passes: 0,
        probed: [],
        takes: [],
        wants: [],
        releases: [],
        probe_fn: fn(_pass, _shard) { Ok(#(0, 0)) },
        take_fn: fn(_shard) {
          Ok(process.spawn_unlinked(fn() { process.sleep_forever() }))
        },
        give_up_fn: fn(_shard, tree) {
          process.kill(tree)
          True
        },
      ),
    )
    |> actor.on_message(fn(state, msg) {
      case msg {
        DAgreed(done) -> {
          process.send(done, state.agreed)
          actor.continue(state)
        }
        DJoin(done) -> {
          process.send(done, Nil)
          actor.continue(DriverState(..state, joins: state.joins + 1))
        }
        DLeave -> actor.continue(DriverState(..state, leaves: state.leaves + 1))
        DMembers(done) -> {
          let pass = state.passes + 1
          process.send(done, #(pass, state.members))
          actor.continue(DriverState(..state, passes: pass))
        }
        DProbeConfig(shard_id, done) -> {
          process.send(done, state.probe_fn)
          actor.continue(
            DriverState(..state, probed: [shard_id, ..state.probed]),
          )
        }
        DTakeConfig(shard_id, done) -> {
          process.send(done, state.take_fn)
          actor.continue(DriverState(..state, takes: [shard_id, ..state.takes]))
        }
        DGiveUpConfig(done) -> {
          process.send(done, state.give_up_fn)
          actor.continue(state)
        }
        DRelease(shard_id, tree) ->
          actor.continue(
            DriverState(..state, releases: [#(shard_id, tree), ..state.releases]),
          )
        DWant(to, asked) ->
          actor.continue(
            DriverState(..state, wants: [#(to, asked), ..state.wants]),
          )
        DNow(done) -> {
          process.send(done, state.now)
          actor.continue(state)
        }
        DUpdate(f, done) -> {
          process.send(done, Nil)
          actor.continue(f(state))
        }
        DSnapshot(done) -> {
          process.send(done, state)
          actor.continue(state)
        }
      }
    })
    |> actor.start
  started.data
}

fn driver_update(
  d: Subject(DriverMsg),
  f: fn(DriverState) -> DriverState,
) -> Nil {
  process.call(d, 1000, DUpdate(f, _))
}

fn driver_get(d: Subject(DriverMsg)) -> DriverState {
  process.call(d, 1000, DSnapshot)
}

fn driver_hooks(
  d: Subject(DriverMsg),
  name: String,
  pass_timeout_ms: Int,
) -> placement.Hooks {
  // Pass number is remembered per worker via a small helper closure around
  // `DMembers`; each pass invokes `members` once before `probe`.
  placement.Hooks(
    node: name,
    agreed: fn() { process.call(d, 5000, DAgreed) },
    join: fn(_inbox) {
      process.call(d, 5000, DJoin)
      Ok(fn() { process.send(d, DLeave) })
    },
    members: fn(_known) {
      let #(_pass, res) = process.call(d, 5000, DMembers)
      res
    },
    probe: fn(shard_id) {
      let pass = driver_get(d).passes
      let probe_fn = process.call(d, 5000, DProbeConfig(shard_id, _))
      probe_fn(pass, shard_id)
    },
    take: fn(shard_id) {
      let take_fn = process.call(d, 5000, DTakeConfig(shard_id, _))
      take_fn(shard_id)
    },
    adopt: fn(_shard_id) { Error(Nil) },
    give_up: fn(shard_id, tree) {
      let give_up_fn = process.call(d, 5000, DGiveUpConfig)
      give_up_fn(shard_id, tree)
    },
    release: fn(shard_id, tree) { process.send(d, DRelease(shard_id, tree)) },
    want: fn(to, asked) { process.send(d, DWant(to, asked)) },
    now_ms: fn() { process.call(d, 5000, DNow) },
    tick_ms: 3_600_000,
    jitter_ms: 0,
    pass_timeout_ms: pass_timeout_ms,
  )
}

fn wait_gate(notify: Subject(Subject(a))) -> a {
  let reply = process.new_subject()
  process.send(notify, reply)
  let assert Ok(value) = process.receive(reply, 5000)
  value
}

fn start_custom(
  shard_count: Int,
  d: Subject(DriverMsg),
  name: String,
  pass_timeout_ms: Int,
) -> Node {
  let assert Ok(started) =
    placement.start(shard_count, driver_hooks(d, name, pass_timeout_ms), False)
  process.unlink(started.pid)
  Node(name: name, pid: started.pid, to: started.data)
}

/// During application shutdown the writer and publishers must still be
/// available while all the shard trees are stopping.
pub fn parent_shutdown_fences_and_releases_held_trees_together_test() {
  let tree = process.self()
  let ready = process.new_subject()
  let hooks =
    placement.Hooks(
      ..driver_hooks(new_driver([a]), a, 1000),
      adopt: fn(_) { Ok(tree) },
      release: fn(shard, pid) {
        let done = process.new_subject()
        process.send(ready, #(shard, pid, ownership.is_consuming(shard), done))
        let _ = process.receive(done, 3000)
        Nil
      },
    )
  let assert Some(_) = ownership.confirm(0, tree, tree, None, 0)
  let assert Some(_) = ownership.confirm(1, tree, tree, None, 0)
  let assert Ok(started) = placement.start(2, hooks, False)
  process.unlink(started.pid)
  process.send_abnormal_exit(started.pid, "parent stopping")
  let assert Ok(#(first, p1, False, done1)) = process.receive(ready, 1000)
  let assert Ok(#(second, p2, False, done2)) = process.receive(ready, 1000)
  assert first != second && p1 == tree && p2 == tree
  assert process.is_alive(started.pid)
  process.send(done1, Nil)
  process.send(done2, Nil)
  wait_until(fn() { !process.is_alive(started.pid) }, 200)
}

/// Failure to reach the broker retains the prior view. A subsequent
/// successful membership read with a missing peer must let us take its shards.
pub fn membership_error_keeps_ownership_until_a_confirmed_departure_test() {
  metrics.start()
  metrics.set_enabled(True)
  metrics.reset()
  let d = new_driver([a, b])
  let node = start_custom(4, d, a, 5000)
  quiet(node, 500)
  let before = report(node)
  assert before.members == [a, b]
  assert list.length(before.held) == 2

  driver_update(d, fn(s) { DriverState(..s, members: Error("timeout")) })
  process.send(node.to, placement.Look)
  quiet(node, 500)
  assert report(node).members == before.members
  assert report(node).held == before.held
  assert metrics.counter(metrics.placement_membership_errors) == 1
  assert metrics.counter(metrics.placement_probe_err) == 0

  // The normal tick is an hour away. A fresh pass must run on its own.
  driver_update(d, fn(s) { DriverState(..s, members: Ok([a])) })
  wait_until(fn() { list.length(report(node).held) == 4 }, 400)
  quiet(node, 500)
  assert report(node).members == [a]
  assert list.length(report(node).held) == 4
  assert metrics.counter(metrics.placement_membership_errors) == 1
  stop([node])
  metrics.stop()
}

// The tick is an hour away. Only a fresh probe after the peer lets go can
// take these shards. No release acknowledgement is assumed.
pub fn a_handover_does_not_wait_for_the_next_tick_test() {
  let d = new_driver([a, b])
  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(pass, _shard) {
      case pass {
        1 -> Ok(#(0, 1))
        _ -> Ok(#(0, 0))
      }
    })
  })
  let node = start_custom(4, d, a, 5000)
  wait_until(fn() { list.length(report(node).held) == 2 }, 400)
  quiet(node, 500)
  let assert [#(peer, requested)] = driver_get(d).wants
  assert peer == b
  assert list.sort(requested, int.compare) == report(node).held
  assert driver_get(d).passes == 2
  stop([node])
}

pub fn the_last_handover_probe_takes_free_shards_without_requesting_more_test() {
  let d = new_driver([a, b])
  let assert Ok(#(released, _)) =
    dict.to_list(shards.assign(4, [a, b]))
    |> list.find(fn(entry) { entry.1 == a })
  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(pass, shard) {
      case pass == 4 && shard == released {
        True -> Ok(#(0, 0))
        False -> Ok(#(0, 1))
      }
    })
  })
  let node = start_custom(4, d, a, 5000)
  wait_until(fn() { driver_get(d).passes >= 4 }, 700)
  quiet(node, 500)
  assert report(node).held == [released]
  assert list.length(driver_get(d).wants) == 3
  stop([node])
}

pub fn retries_recheck_assignment_and_share_a_bound_with_membership_errors_test() {
  let d = new_driver([a, b])
  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(_, _) { Ok(#(0, 1)) })
  })
  let node = start_custom(4, d, a, 5000)
  quiet(node, 500)
  driver_update(d, fn(s) { DriverState(..s, members: Error("unavailable")) })
  wait_until(fn() { driver_get(d).passes >= 2 }, 400)
  quiet(node, 500)
  driver_update(d, fn(s) { DriverState(..s, members: Ok([a, b])) })
  wait_until(fn() { driver_get(d).passes >= 4 }, 700)
  quiet(node, 500)
  process.sleep(300)
  assert driver_get(d).passes == 4
  // Passes 1 and 3 ask, 2 failed membership and the last is probe-only.
  assert list.length(driver_get(d).wants) == 2
  assert driver_get(d).takes == []

  // A later explicit look starts its own budget. The previously requested
  // shards become free but this node no longer owns them.
  process.send(node.to, placement.Look)
  quiet(node, 500)
  driver_update(d, fn(s) {
    DriverState(..s, members: Ok([b]), probe_fn: fn(_, _) { Ok(#(0, 0)) })
  })
  wait_until(fn() { report(node).members == [b] }, 400)
  quiet(node, 500)
  assert driver_get(d).takes == []
  stop([node])
}

pub fn repeated_membership_failures_stop_retrying_until_the_next_look_test() {
  let d = new_driver([a, b])
  let node = start_custom(4, d, a, 5000)
  quiet(node, 500)
  let before = report(node)
  let first = driver_get(d).passes
  driver_update(d, fn(s) { DriverState(..s, members: Error("unavailable")) })
  process.send(node.to, placement.Look)
  wait_until(fn() { driver_get(d).passes >= first + 4 }, 700)
  quiet(node, 500)
  process.sleep(300)
  assert driver_get(d).passes == first + 4
  assert report(node).members == before.members
  assert report(node).held == before.held
  stop([node])
}

/// Blocking a probe must not block `Report` or a valid `Wanted` handover:
/// both complete while the probe is still blocked.
pub fn blocked_probe_allows_report_and_wanted_to_complete_test() {
  let shard_count = 4
  let assigned_ab = shards.assign(shard_count, [a, b])
  let assert Ok(#(b_shard, _)) =
    dict.to_list(assigned_ab) |> list.find(fn(e) { e.1 == b })

  let d = new_driver([a])
  let node_a = start_custom(shard_count, d, a, 5000)
  quiet(node_a, 500)
  assert list.length(report(node_a).held) == shard_count

  // Introduce `b` so `b_shard` is assigned to `b`, and drop one other shard so
  // the next pass will probe it.
  let probe_started = process.new_subject()
  // First pass with `[a, b]` updates `node_a`'s assignment while holding all 4.
  driver_update(d, fn(s) { DriverState(..s, members: Ok([a, b])) })
  process.send(node_a.to, placement.Look)
  quiet(node_a, 500)
  assert report(node_a).members == [a, b]

  // Hand over a DIFFERENT b-shard first so at least one shard is unheld and
  // gets probed on the next pass, while `b_shard` stays held on `a`.
  let assert Ok(#(other_b_shard, _)) =
    dict.to_list(assigned_ab)
    |> list.find(fn(e) { e.1 == b && e.0 != b_shard })
  process.send(node_a.to, placement.Wanted(b, [other_b_shard]))
  quiet(node_a, 500)
  assert !list.contains(report(node_a).held, other_b_shard)
  assert list.contains(report(node_a).held, b_shard)

  // Block the probe on `other_b_shard`.
  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(_pass, shard_id) {
      case shard_id == other_b_shard {
        True -> {
          let Nil = wait_gate(probe_started)
          Ok(#(0, 1))
        }
        False -> Ok(#(0, 1))
      }
    })
  })

  process.send(node_a.to, placement.Look)
  let assert Ok(release_probe) = process.receive(probe_started, 2000)

  // `Report` answers immediately while the probe is blocked.
  assert report(node_a).probing == True

  // A valid `Wanted` completes completely BEFORE the blocked probe is released.
  process.send(node_a.to, placement.Wanted(b, [b_shard]))
  wait_until(
    fn() {
      let s = report(node_a)
      !list.contains(s.held, b_shard) && s.handing == []
    },
    200,
  )
  // Probe is still blocked!
  assert report(node_a).probing == True

  // Now release the blocked probe and verify the pass completes cleanly.
  process.send(release_probe, Nil)
  quiet(node_a, 500)
  assert report(node_a).probing == False
  stop([node_a])
}

/// Pause after sampling a shard as `free`, mutate it locally (take + exit back
/// to its original unheld state), then deliver that same pass's stale `free`
/// observation. Require no orphan timer change, spurious want, take or release;
/// untouched shards still progress and a fresh pass acts on the mutated shard.
pub fn stale_free_observation_after_local_mutation_is_ignored_test() {
  let shard_count = 4
  let assigned = shards.assign(shard_count, [a, b])
  let a_shards =
    dict.to_list(assigned)
    |> list.filter_map(fn(e) {
      case e.1 == a {
        True -> Ok(e.0)
        False -> Error(Nil)
      }
    })
  let b_shards =
    dict.to_list(assigned)
    |> list.filter_map(fn(e) {
      case e.1 == b {
        True -> Ok(e.0)
        False -> Error(Nil)
      }
    })
  let assert [u_mine, s_mine_occ] = a_shards
  let assert [s_mut, s_gate] = b_shards

  let d = new_driver([a, b])
  // Pass 1: `s_mut` is free (records orphan timer t0); others occupied.
  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(_pass, shard_id) {
      case shard_id == s_mut {
        True -> Ok(#(0, 0))
        False -> Ok(#(0, 1))
      }
    })
  })
  let node_a = start_custom(shard_count, d, a, 5000)
  quiet(node_a, 500)
  let t0 = driver_get(d).now
  assert dict.get(report(node_a).unowned, s_mut) == Ok(t0)

  // Pass 2: advance past `orphan_ms`, hold `take(s_mut)` on a gate so it stays
  // in flight when pass 3 starts.
  let take_started = process.new_subject()
  driver_update(d, fn(s) {
    DriverState(..s, now: t0 + placement.orphan_ms, take_fn: fn(shard_id) {
      case shard_id == s_mut {
        True -> wait_gate(take_started)
        False -> Ok(process.spawn_unlinked(fn() { process.sleep_forever() }))
      }
    })
  })
  process.send(node_a.to, placement.Look)
  let assert Ok(release_take) = process.receive(take_started, 2000)
  wait_until(fn() { report(node_a).probing == False }, 200)
  assert report(node_a).taking == [s_mut]

  // Pass 3: samples `u_mine` as free (untouched!) and `s_mut` as free (stale!),
  // then pauses after sampling `s_mut`.
  let mut_sampled = process.new_subject()
  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(_pass, shard_id) {
      case shard_id == u_mine {
        True -> Ok(#(0, 0))
        False ->
          case shard_id == s_mut {
            True -> {
              let Nil = wait_gate(mut_sampled)
              Ok(#(0, 0))
            }
            False ->
              case shard_id == s_mine_occ || shard_id == s_gate {
                True -> Ok(#(0, 1))
                False -> Ok(#(0, 1))
              }
          }
      }
    })
  })

  process.send(node_a.to, placement.Look)
  let assert Ok(release_pass3) = process.receive(mut_sampled, 2000)

  // While pass 3 is paused after sampling `s_mut` as free:
  // 1) Complete `take(s_mut)` -> `s_mut` is now held (clears `unowned[s_mut]`,
  //    marks `s_mut` in `mutated`).
  let tree_mut = process.spawn_unlinked(fn() { process.sleep_forever() })
  process.send(release_take, Ok(tree_mut))
  wait_until(fn() { list.contains(report(node_a).held, s_mut) }, 200)
  // 2) Kill `tree_mut` -> `s_mut` returns to its original unheld state, while
  //    remaining marked in `mutated`!
  process.kill(tree_mut)
  wait_until(fn() { !list.contains(report(node_a).held, s_mut) }, 200)
  assert dict.get(report(node_a).unowned, s_mut) == Error(Nil)

  // Reset recorded takes/wants/releases before releasing pass 3.
  driver_update(d, fn(s) {
    DriverState(..s, takes: [], wants: [], releases: [])
  })

  // Deliver pass 3's stale `free` observation for `s_mut` + untouched `u_mine`.
  process.send(release_pass3, Nil)
  quiet(node_a, 500)

  let after_pass3 = report(node_a)
  let d_after3 = driver_get(d)
  // `s_mut` had NO orphan timer change, NO take, NO release, NO want!
  assert dict.get(after_pass3.unowned, s_mut) == Error(Nil)
  assert !list.contains(d_after3.takes, s_mut)
  assert !list.contains(after_pass3.held, s_mut)
  assert d_after3.releases == []
  assert !list.any(d_after3.wants, fn(w) { list.contains(w.1, s_mut) })
  // Untouched shard `u_mine` DID progress and was taken!
  assert list.contains(after_pass3.held, u_mine)

  // A fresh pass (pass 4) CAN act on `s_mut` and records its orphan timer!
  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(_pass, shard_id) {
      case shard_id == s_mut {
        True -> Ok(#(0, 0))
        False -> Ok(#(0, 1))
      }
    })
  })
  process.send(node_a.to, placement.Look)
  quiet(node_a, 500)
  assert dict.get(report(node_a).unowned, s_mut) == Ok(t0 + placement.orphan_ms)
  stop([node_a])
}

/// Separate test for stale `occupied` observations after local mutation:
/// require no orphan timer clearing, no spurious want, take or release;
/// untouched shards still progress and a fresh pass acts cleanly.
pub fn stale_occupied_observation_after_local_mutation_is_ignored_test() {
  let shard_count = 4
  let assigned = shards.assign(shard_count, [a, b])
  let a_shards =
    dict.to_list(assigned)
    |> list.filter_map(fn(e) {
      case e.1 == a {
        True -> Ok(e.0)
        False -> Error(Nil)
      }
    })
  let b_shards =
    dict.to_list(assigned)
    |> list.filter_map(fn(e) {
      case e.1 == b {
        True -> Ok(e.0)
        False -> Error(Nil)
      }
    })
  let assert [s_mine, _a2] = a_shards
  let assert [s_other, u_other] = b_shards

  let d = new_driver([a, b])
  let mine_take_started = process.new_subject()
  let other_take_started = process.new_subject()

  // Pass 1: `s_other` is free (records orphan timer t0); `s_mine` is free
  // (starts async take held on `mine_take_started`); others occupied.
  driver_update(d, fn(s) {
    DriverState(
      ..s,
      probe_fn: fn(_pass, shard_id) {
        case shard_id == s_other || shard_id == s_mine {
          True -> Ok(#(0, 0))
          False -> Ok(#(0, 1))
        }
      },
      take_fn: fn(shard_id) {
        case shard_id == s_mine {
          True -> wait_gate(mine_take_started)
          False ->
            case shard_id == s_other {
              True -> wait_gate(other_take_started)
              False ->
                Ok(process.spawn_unlinked(fn() { process.sleep_forever() }))
            }
        }
      },
    )
  })
  let node_a = start_custom(shard_count, d, a, 5000)
  let assert Ok(release_mine_take) = process.receive(mine_take_started, 2000)
  wait_until(fn() { report(node_a).probing == False }, 200)
  let t0 = driver_get(d).now
  assert dict.get(report(node_a).unowned, s_other) == Ok(t0)

  // Pass 2: advance past `orphan_ms` so `s_other` launches an async orphan take
  // held on `other_take_started` (preserving `unowned[s_other] == t0`).
  driver_update(d, fn(s) { DriverState(..s, now: t0 + placement.orphan_ms) })
  process.send(node_a.to, placement.Look)
  let assert Ok(release_other_take) = process.receive(other_take_started, 2000)
  wait_until(fn() { report(node_a).probing == False }, 200)
  assert dict.get(report(node_a).unowned, s_other) == Ok(t0)

  // Pass 3: samples `s_mine` and `s_other` as OCCUPIED (`consumers = 1`) and
  // untouched `u_other` as FREE (`consumers = 0`), pausing after sampling.
  let paused = process.new_subject()
  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(_pass, shard_id) {
      case shard_id == s_other {
        True -> {
          let Nil = wait_gate(paused)
          Ok(#(0, 1))
        }
        False ->
          case shard_id == u_other {
            True -> Ok(#(0, 0))
            False -> Ok(#(0, 1))
          }
      }
    })
  })
  process.send(node_a.to, placement.Look)
  let assert Ok(release_pass3) = process.receive(paused, 2000)

  // Mutate both `s_other` (failed take -> marks mutated, preserves `unowned[s_other] == t0`)
  // and `s_mine` (succeed take then kill -> returns to unheld, stays marked in `mutated`).
  process.send(release_other_take, Error("busy"))
  let tree_mine = process.spawn_unlinked(fn() { process.sleep_forever() })
  process.send(release_mine_take, Ok(tree_mine))
  wait_until(
    fn() {
      let s = report(node_a)
      s.taking == [] && list.contains(s.held, s_mine)
    },
    200,
  )
  process.kill(tree_mine)
  wait_until(fn() { !list.contains(report(node_a).held, s_mine) }, 200)

  driver_update(d, fn(s) {
    DriverState(..s, takes: [], wants: [], releases: [])
  })

  // Release pass 3 to deliver stale `occupied` for `s_mine` and `s_other`.
  process.send(release_pass3, Nil)
  quiet(node_a, 500)

  let after_pass3 = report(node_a)
  let d_after3 = driver_get(d)
  // Stale `occupied` MUST NOT clear `s_other`'s orphan timer!
  assert dict.get(after_pass3.unowned, s_other) == Ok(t0)
  // Stale `occupied` MUST NOT send a spurious `want` for `s_mine`!
  assert !list.any(d_after3.wants, fn(w) { list.contains(w.1, s_mine) })
  assert d_after3.takes == []
  assert d_after3.releases == []
  // Untouched `u_other` DID progress (its orphan timer was recorded)!
  assert dict.get(after_pass3.unowned, u_other) == Ok(t0 + placement.orphan_ms)

  // A fresh pass (pass 4) CAN act: clears `unowned[s_other]` and wants `s_mine`!
  driver_update(d, fn(s) {
    DriverState(..s, wants: [], probe_fn: fn(_pass, _shard_id) { Ok(#(0, 1)) })
  })
  process.send(node_a.to, placement.Look)
  quiet(node_a, 500)
  assert dict.get(report(node_a).unowned, s_other) == Error(Nil)
  assert list.any(driver_get(d).wants, fn(w) { list.contains(w.1, s_mine) })
  stop([node_a])
}

/// If the probe worker crashes, placement clears the worker, keeps the
/// membership listener under its long-lived owner (no re-join), and runs the
/// next pass cleanly.
pub fn worker_crash_clears_worker_and_preserves_membership_owner_test() {
  let d = new_driver([a])
  // Pass 1 crashes on probe 0; pass 2 succeeds.
  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(pass, _shard_id) {
      case pass == 1 {
        True -> panic as "simulated worker crash"
        False -> Ok(#(0, 0))
      }
    })
  })
  let node_a = start_custom(4, d, a, 5000)
  quiet(node_a, 500)
  assert report(node_a).held == []
  assert driver_get(d).joins == 1
  assert driver_get(d).leaves == 0

  process.send(node_a.to, placement.Look)
  quiet(node_a, 500)
  assert list.length(report(node_a).held) == 4
  // Long-lived member owner kept the membership alive across the worker crash!
  assert driver_get(d).joins == 1
  assert driver_get(d).leaves == 0
  stop([node_a])
}

/// Overall pass deadline kills a stuck worker, runs a coalesced pending look,
/// and ignores any late reply from the expired pass.
pub fn pass_timeout_aborts_stuck_worker_ignores_late_reply_and_runs_pending_test() {
  let d = new_driver([a])
  let pass1_started = process.new_subject()
  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(pass, _shard_id) {
      case pass == 1 {
        True -> {
          process.send(pass1_started, Nil)
          process.sleep(10_000)
          Ok(#(0, 0))
        }
        False -> Ok(#(0, 0))
      }
    })
  })
  let node_a = start_custom(4, d, a, 60)
  let assert Ok(Nil) = process.receive(pass1_started, 2000)
  // Queue a coalesced look while pass 1 is stuck.
  process.send(node_a.to, placement.Look)
  // Pass 1 times out after 60 ms -> pass 2 runs automatically and takes all 4!
  wait_until(
    fn() {
      let s = report(node_a)
      !s.probing && list.length(s.held) == 4
    },
    300,
  )
  assert driver_get(d).passes == 2

  // A late reply from an expired pass must be ignored completely.
  process.send(
    node_a.to,
    placement.PassDone(reference.new(), placement.PassDisagreed),
  )
  assert report(node_a).members == [a]
  assert list.length(report(node_a).held) == 4
  stop([node_a])
}

/// Multiple `Look` and `Tick` requests while a pass is active coalesce into at
/// most one follow-up pass.
pub fn repeated_looks_coalesce_into_one_followup_pass_test() {
  let d = new_driver([a])
  let pass1_started = process.new_subject()
  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(pass, shard_id) {
      case pass == 1 && shard_id == 0 {
        True -> {
          let Nil = wait_gate(pass1_started)
          Ok(#(0, 1))
        }
        False -> Ok(#(0, 1))
      }
    })
  })
  let node_a = start_custom(4, d, a, 5000)
  let assert Ok(release_pass1) = process.receive(pass1_started, 2000)

  // Fire 5 Looks and 3 Ticks while pass 1 is still running.
  process.send(node_a.to, placement.Look)
  process.send(node_a.to, placement.Look)
  process.send(node_a.to, placement.Look)
  process.send(node_a.to, placement.Look)
  process.send(node_a.to, placement.Look)
  process.send(node_a.to, placement.Tick)
  process.send(node_a.to, placement.Tick)
  process.send(node_a.to, placement.Tick)

  process.send(release_pass1, Nil)
  quiet(node_a, 500)
  assert driver_get(d).passes == 2
  stop([node_a])
}

/// Shard-count disagreement leaves membership through the long-lived owner and
/// clears the node's member/assignment view.
pub fn membership_disagreement_leaves_via_owner_and_clears_state_test() {
  let d = new_driver([a])
  let node_a = start_custom(4, d, a, 5000)
  quiet(node_a, 500)
  assert driver_get(d).joins == 1
  assert driver_get(d).leaves == 0
  assert report(node_a).members == [a]

  driver_update(d, fn(s) { DriverState(..s, agreed: Ok(False)) })
  process.send(node_a.to, placement.Look)
  quiet(node_a, 500)
  assert driver_get(d).leaves == 1
  assert report(node_a).members == []
  assert report(node_a).assigned == []
  stop([node_a])
}

/// A delayed `GaveUp` (agreed or refused past `patience_ms`) from an earlier
/// tree and handover attempt cannot remove or force-release a replacement tree.
pub fn delayed_give_up_cannot_remove_or_release_replacement_tree_test() {
  let shard_count = 4
  let assigned = shards.assign(shard_count, [a, b])
  let assert Ok(#(s, _)) =
    dict.to_list(assigned) |> list.find(fn(e) { e.1 == b })

  let d = new_driver([a])
  let tree_box = process.new_subject()
  driver_update(d, fn(st) {
    DriverState(..st, take_fn: fn(shard_id) {
      let tree = process.spawn_unlinked(fn() { process.sleep_forever() })
      case shard_id == s {
        True -> process.send(tree_box, tree)
        False -> Nil
      }
      Ok(tree)
    })
  })
  let node_a = start_custom(shard_count, d, a, 5000)
  quiet(node_a, 500)
  let assert Ok(tree_1) = process.receive(tree_box, 1000)
  assert list.contains(report(node_a).held, s)

  // Now `b` joins so `s` is assigned to `b`, and `give_up` blocks on a gate.
  let give_up_started = process.new_subject()
  driver_update(d, fn(st) {
    DriverState(..st, members: Ok([a, b]), give_up_fn: fn(_shard, _tree) {
      wait_gate(give_up_started)
    })
  })
  process.send(node_a.to, placement.Look)
  quiet(node_a, 500)

  // Start handover of `tree_1` to `b`.
  process.send(node_a.to, placement.Wanted(b, [s]))
  let assert Ok(release_give_up) = process.receive(give_up_started, 2000)
  assert report(node_a).handing == [s]

  // While `give_up(s, tree_1)` is blocked, `tree_1` dies, `b` leaves, and
  // `node_a` takes `s` again with replacement `tree_2`.
  process.kill(tree_1)
  wait_until(fn() { !list.contains(report(node_a).held, s) }, 200)
  driver_update(d, fn(st) { DriverState(..st, members: Ok([a])) })
  process.send(node_a.to, placement.Look)
  quiet(node_a, 500)
  let assert Ok(tree_2) = process.receive(tree_box, 1000)
  assert tree_2 != tree_1
  assert list.contains(report(node_a).held, s)

  // Advance clock past `patience_ms` and release the delayed `give_up` for
  // `tree_1` returning `False`, plus inject stale `GaveUp` messages directly.
  driver_update(d, fn(st) {
    DriverState(..st, now: st.now + placement.patience_ms, releases: [])
  })
  process.send(release_give_up, False)
  process.send(node_a.to, placement.GaveUp(s, reference.new(), tree_1, b, True))
  process.send(
    node_a.to,
    placement.GaveUp(s, reference.new(), tree_1, b, False),
  )
  // Let all messages drain.
  quiet(node_a, 500)

  // Replacement `tree_2` must remain alive, held, and never released!
  assert process.is_alive(tree_2)
  assert list.contains(report(node_a).held, s)
  assert driver_get(d).releases == []
  stop([node_a])
}

/// Locally assigned unheld shards are probed before shards assigned to other
/// nodes.
pub fn locally_assigned_shards_are_probed_before_other_shards_test() {
  let shard_count = 16
  let assigned = shards.assign(shard_count, [a, b])
  let d = new_driver([a, b])
  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(_pass, _shard_id) { Ok(#(0, 1)) })
  })
  let node_a = start_custom(shard_count, d, a, 5000)
  quiet(node_a, 500)

  let order = list.reverse(driver_get(d).probed)
  assert list.length(order) == shard_count
  let flags =
    list.map(order, fn(shard_id) { dict.get(assigned, shard_id) == Ok(a) })
  // All `True` (assigned to `a`) must precede all `False` (assigned to `b`).
  let #(_mine, rest) = list.split_while(flags, fn(is_mine) { is_mine })
  assert list.all(rest, fn(is_mine) { !is_mine })
  stop([node_a])
}

/// When a pass fails mid-way, probed shards before the failure still progress
/// while unprobed shards are treated as unknown (preserving existing orphan
/// timers).
pub fn incomplete_pass_treats_unprobed_shards_as_unknown_test() {
  let shard_count = 4
  let assigned = shards.assign(shard_count, [a, b])
  let a_shards =
    dict.to_list(assigned)
    |> list.filter_map(fn(e) {
      case e.1 == a {
        True -> Ok(e.0)
        False -> Error(Nil)
      }
    })
  let b_shards =
    dict.to_list(assigned)
    |> list.filter_map(fn(e) {
      case e.1 == b {
        True -> Ok(e.0)
        False -> Error(Nil)
      }
    })
  let assert [b1, b2] = b_shards

  let d = new_driver([a, b])
  // Pass 1: all `b` shards free (record orphan timers t0); `a` shards occupied.
  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(_pass, shard_id) {
      case shard_id == b1 || shard_id == b2 {
        True -> Ok(#(0, 0))
        False -> Ok(#(0, 1))
      }
    })
  })
  let node_a = start_custom(shard_count, d, a, 5000)
  quiet(node_a, 500)
  let t0 = driver_get(d).now
  assert dict.get(report(node_a).unowned, b1) == Ok(t0)
  assert dict.get(report(node_a).unowned, b2) == Ok(t0)

  // Pass 2: `a` shards are free (probed first -> taken!), then probing `b1`
  // fails with a broker error so neither `b1` nor `b2` is observed.
  driver_update(d, fn(s) {
    DriverState(
      ..s,
      now: t0 + placement.orphan_ms,
      probe_fn: fn(_pass, shard_id) {
        case list.contains(a_shards, shard_id) {
          True -> Ok(#(0, 0))
          False -> Error("broker timeout")
        }
      },
    )
  })
  process.send(node_a.to, placement.Look)
  quiet(node_a, 500)

  let after = report(node_a)
  // Both locally assigned shards progressed and were taken!
  assert list.all(a_shards, fn(s) { list.contains(after.held, s) })
  // Unprobed shards `b1` and `b2` were treated as unknown: orphan timers stayed
  // at `t0` and neither was taken!
  assert dict.get(after.unowned, b1) == Ok(t0)
  assert dict.get(after.unowned, b2) == Ok(t0)
  assert !list.contains(after.held, b1)
  assert !list.contains(after.held, b2)
  stop([node_a])
}

@external(erlang, "callcenter_messages", "suspend_process")
fn suspend_process(pid: Pid) -> Nil

@external(erlang, "callcenter_messages", "resume_process")
fn resume_process(pid: Pid) -> Nil

/// A restarted registered placement must never accept a previous instance's
/// worker result, pass timeout, or recurring tick; killing the first placement
/// stops its linked worker too.
pub fn registered_placement_restart_ignores_prior_pass_timeout_and_tick_test() {
  let d1 = new_driver([a])
  let pass1_started = process.new_subject()
  driver_update(d1, fn(s) {
    DriverState(..s, probe_fn: fn(_pass, _shard_id) {
      let Nil = wait_gate(pass1_started)
      Ok(#(0, 0))
    })
  })
  let hooks1 =
    placement.Hooks(..driver_hooks(d1, a, 120), tick_ms: 80, jitter_ms: 0)
  let assert Ok(started1) = placement.start(4, hooks1, True)
  process.unlink(started1.pid)
  let assert Ok(_release1) = process.receive(pass1_started, 2000)

  // Kill the first registered placement and start a replacement with a long
  // tick interval and a 5s pass budget whose first pass pauses on occupied.
  process.kill(started1.pid)
  wait_until(fn() { !process.is_alive(started1.pid) }, 200)

  let d2 = new_driver([a])
  let pass2_started = process.new_subject()
  driver_update(d2, fn(s) {
    DriverState(..s, probe_fn: fn(_pass, shard_id) {
      case shard_id == 0 {
        True -> {
          let Nil = wait_gate(pass2_started)
          Ok(#(0, 1))
        }
        False -> Ok(#(0, 1))
      }
    })
  })
  let hooks2 =
    placement.Hooks(..driver_hooks(d2, a, 5000), tick_ms: 600_000, jitter_ms: 0)
  let assert Ok(started2) = placement.start(4, hooks2, True)
  process.unlink(started2.pid)
  let node2 = Node(name: a, pid: started2.pid, to: started2.data)
  let assert Ok(release2) = process.receive(pass2_started, 2000)

  // Sleep past the old 80ms tick and 120ms pass timeout; the replacement's
  // pass must remain active (not killed by old timeout) and take nothing.
  process.sleep(180)
  assert report(node2).probing == True
  assert report(node2).held == []
  assert driver_get(d2).passes == 1

  // Release the replacement's pass; only 1 pass ran (no old tick fired).
  process.send(release2, Nil)
  quiet(node2, 500)
  assert report(node2).held == []
  assert driver_get(d2).passes == 1
  stop([node2])
}

/// A `PassDone` queued in a suspended placement mailbox past its absolute
/// monotonic deadline is rejected at application time and never triggers takes.
pub fn queued_pass_result_past_deadline_in_suspended_mailbox_is_ignored_test() {
  let d = new_driver([a])
  let pass1_started = process.new_subject()
  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(pass, shard_id) {
      case pass == 1 && shard_id == 0 {
        True -> {
          let Nil = wait_gate(pass1_started)
          Ok(#(0, 0))
        }
        False -> Ok(#(0, 0))
      }
    })
  })
  let node_a = start_custom(4, d, a, 80)
  let assert Ok(release_pass1) = process.receive(pass1_started, 2000)

  // Suspend placement, let pass 1 complete and queue `PassDone` ahead of
  // `PassTimeout`, then wait past the 80 ms deadline before resuming.
  suspend_process(node_a.pid)
  process.send(release_pass1, Nil)
  process.sleep(130)
  resume_process(node_a.pid)

  quiet(node_a, 500)
  // Expired result must not have triggered any takes!
  assert report(node_a).held == []
  assert driver_get(d).takes == []
  stop([node_a])
}

/// A live local tree registered after startup adoption is reconciled before
/// acting on unheld observations, monitored, and available for cooperative
/// handover.
pub fn late_local_tree_is_adopted_and_handover_succeeds_test() {
  let shard_count = 4
  let assigned = shards.assign(shard_count, [a, b])
  let assert Ok(#(b_shard, _)) =
    dict.to_list(assigned) |> list.find(fn(e) { e.1 == b })

  // Start placement with no local trees at startup.
  let adopted_tree = process.new_subject()
  let d = new_driver([a, b])
  let stand_in = process.spawn_unlinked(fn() { process.sleep_forever() })
  let adopt_box =
    actor.new(dict.new())
    |> actor.on_message(fn(trees: Dict(Int, Pid), msg) {
      case msg {
        #(0, s, reply) -> {
          process.send(reply, dict.get(trees, s))
          actor.continue(trees)
        }
        #(1, s, _reply) -> actor.continue(dict.insert(trees, s, stand_in))
        _ -> actor.continue(trees)
      }
    })
    |> actor.start
  let assert Ok(adopt_actor) = adopt_box
  let _ = adopted_tree

  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(_pass, _shard_id) { Ok(#(0, 1)) })
  })
  let base_hooks = driver_hooks(d, a, 5000)
  let custom_hooks =
    placement.Hooks(..base_hooks, adopt: fn(shard_id) {
      process.call(adopt_actor.data, 1000, fn(reply) { #(0, shard_id, reply) })
    })
  let assert Ok(started) = placement.start(shard_count, custom_hooks, False)
  process.unlink(started.pid)
  let node_a = Node(name: a, pid: started.pid, to: started.data)
  quiet(node_a, 500)
  assert report(node_a).held == []

  // Now simulate a late take registering `stand_in` after startup scan.
  process.send(adopt_actor.data, #(1, b_shard, process.new_subject()))
  process.send(node_a.to, placement.Look)
  quiet(node_a, 500)
  assert report(node_a).held == [b_shard]

  // Cooperative handover of the adopted tree must succeed!
  process.send(node_a.to, placement.Wanted(b, [b_shard]))
  quiet(node_a, 500)
  assert report(node_a).held == []
  assert !process.is_alive(stand_in)
  stop([node_a])
}

/// A timed-out take attempt whose worker finishes late fails `ClaimTaken` and
/// releases only its own tree, leaving any replacement tree untouched.
pub fn timed_out_take_releases_only_its_own_tree_test() {
  let d = new_driver([a])
  let take_started = process.new_subject()
  let late_tree = process.spawn_unlinked(fn() { process.sleep_forever() })
  driver_update(d, fn(s) {
    DriverState(
      ..s,
      probe_fn: fn(_pass, shard_id) {
        case shard_id == 0 {
          True -> Ok(#(0, 0))
          False -> Ok(#(0, 1))
        }
      },
      take_fn: fn(shard_id) {
        case shard_id == 0 {
          True -> {
            let Nil = wait_gate(take_started)
            Ok(late_tree)
          }
          False -> Ok(process.spawn_unlinked(fn() { process.sleep_forever() }))
        }
      },
    )
  })
  let node_a = start_custom(4, d, a, 70)
  let assert Ok(_release_take) = process.receive(take_started, 2000)

  // Wait for the stuck take to time out and clear `taking`.
  wait_until(fn() { report(node_a).taking == [] }, 200)
  assert report(node_a).held == []

  // After unblocking take hook, the next look recovers shard 0 cleanly.
  driver_update(d, fn(s) {
    DriverState(..s, take_fn: fn(_shard_id) {
      Ok(process.spawn_unlinked(fn() { process.sleep_forever() }))
    })
  })
  process.send(node_a.to, placement.Look)
  quiet(node_a, 500)
  assert report(node_a).held == [0]
  process.kill(late_tree)
  stop([node_a])
}

/// A single permanently failing queue does not starve healthy shards in the
/// same pass, and a repeating slow prefix rotates so healthy shards still
/// receive observations and orphan checks.
pub fn faulty_queue_does_not_starve_healthy_shards_test() {
  let d = new_driver([a])
  // Shard 0 always fails with a queue-specific error; shards 1..3 are free.
  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(_pass, shard_id) {
      case shard_id == 0 {
        True -> Error("queue_corrupt")
        False -> Ok(#(0, 0))
      }
    })
  })
  let node_a = start_custom(4, d, a, 5000)
  quiet(node_a, 500)
  // Healthy shards 1, 2, 3 were all observed and taken on the very first pass!
  assert report(node_a).held == [1, 2, 3]
  stop([node_a])

  // Repeating timeout on shard 0: cursor rotation lets pass 2 probe 1..3 first!
  let d2 = new_driver([a])
  driver_update(d2, fn(s) {
    DriverState(..s, probe_fn: fn(_pass, shard_id) {
      case shard_id == 0 {
        True -> {
          process.sleep(300)
          Ok(#(0, 0))
        }
        False -> Ok(#(0, 0))
      }
    })
  })
  let node_b = start_custom(4, d2, a, 70)
  // Pass 1 starts at shard 0 and times out; pass 2 rotates to shard 1 first.
  wait_until(fn() { !report(node_b).probing }, 200)
  process.send(node_b.to, placement.Look)
  wait_until(
    fn() {
      let held = report(node_b).held
      list.contains(held, 1) && list.contains(held, 2) && list.contains(held, 3)
    },
    300,
  )
  assert report(node_b).held == [1, 2, 3]
  stop([node_b])
}

/// Blocked want publications coalesce per peer (at most one active worker per
/// peer across repeated passes) and drain cleanly once unblocked.
pub fn blocked_wants_coalesce_per_peer_and_recover_test() {
  let d = new_driver([a, b])
  let want_started = process.new_subject()
  let base_hooks = driver_hooks(d, a, 5000)
  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(_pass, _shard_id) { Ok(#(0, 1)) })
  })
  let custom_hooks =
    placement.Hooks(..base_hooks, want: fn(to, asked) {
      process.send(d, DWant(to, asked))
      let Nil = wait_gate(want_started)
      Nil
    })
  let assert Ok(started) = placement.start(4, custom_hooks, False)
  process.unlink(started.pid)
  let node_a = Node(name: a, pid: started.pid, to: started.data)

  // First pass spawns one want worker for `b` and blocks on `want_started`.
  let assert Ok(release_want1) = process.receive(want_started, 2000)

  // Run 4 more passes while the first want to `b` is still blocked.
  list.each([1, 2, 3, 4], fn(_) {
    process.send(node_a.to, placement.Look)
    wait_until(fn() { !report(node_a).probing }, 200)
  })
  // Only ONE want worker was spawned for `b` (no unbounded accumulation)!
  assert list.length(driver_get(d).wants) == 1
  // Report remains immediately responsive.
  assert report(node_a).wanting == 2

  // Unblocking the first want dispatches ONE coalesced follow-up batch for `b`.
  process.send(release_want1, Nil)
  let assert Ok(release_want2) = process.receive(want_started, 2000)
  process.send(release_want2, Nil)
  quiet(node_a, 500)
  assert list.length(driver_get(d).wants) == 2
  assert report(node_a).wanting == 0
  stop([node_a])
}

/// Review Finding 8 regression test: a buffered partial observation from a
/// timed-out pass whose actor was suspended past the pass deadline is
/// discarded (neither `pass_progress` nor `pass_timeout` takes the shard), and
/// a subsequent valid pass acquires the shard normally.
pub fn expired_pass_discards_buffered_partial_and_next_pass_recovers_test() {
  let d = new_driver([a])
  let shard0_done = process.new_subject()
  let shard1_block = process.new_subject()
  let first_pass = flag.new(True)
  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(_pass, shard_id) {
      case flag.get(first_pass), shard_id {
        True, 0 -> {
          process.send(shard0_done, Nil)
          Ok(#(0, 0))
        }
        True, 1 -> {
          let Nil = wait_gate(shard1_block)
          Ok(#(0, 0))
        }
        _, _ -> Ok(#(0, 0))
      }
    })
  })
  let hooks = driver_hooks(d, a, 150)
  let assert Ok(started) = placement.start(2, hooks, False)
  process.unlink(started.pid)
  let node_a = Node(name: a, pid: started.pid, to: started.data)

  // Suspend the placement actor immediately after pass 1 finishes shard 0 so
  // PassProgress(0) and PassTimeout both queue in its mailbox past 150ms.
  sys_suspend(node_a.pid)
  let assert Ok(Nil) = process.receive(shard0_done, 2000)
  let assert Ok(_release_s1) = process.receive(shard1_block, 2000)
  process.sleep(250)
  flag.set(first_pass, False)
  sys_resume(node_a.pid)
  wait_until(fn() { !report(node_a).probing }, 200)

  // Expired pass MUST NOT have taken shard 0!
  assert report(node_a).held == []

  // A valid next pass acquires both shards normally.
  process.send(node_a.to, placement.Look)
  wait_until(fn() { list.length(report(node_a).held) == 2 }, 300)
  assert report(node_a).held == [0, 1]
  stop([node_a])
}

/// Review Finding I regression test: 64 unheld shards startup + first pass
/// performs O(S) local tree lookups (not O(S^2) = 4,288).
pub fn pass_progress_reconciles_single_shard_in_linear_lookups_test() {
  let d = new_driver([a, b])
  driver_update(d, fn(s) {
    DriverState(..s, probe_fn: fn(_pass, _shard_id) { Ok(#(0, 1)) })
  })
  let assert Ok(counter) =
    actor.new(0)
    |> actor.on_message(fn(count, msg: option.Option(process.Subject(Int))) {
      case msg {
        None -> actor.continue(count + 1)
        Some(reply) -> {
          process.send(reply, count)
          actor.continue(count)
        }
      }
    })
    |> actor.start
  let base_hooks = driver_hooks(d, a, 5000)
  let hooks =
    placement.Hooks(..base_hooks, adopt: fn(_shard_id) {
      process.send(counter.data, None)
      Error(Nil)
    })
  let assert Ok(started) = placement.start(64, hooks, False)
  process.unlink(started.pid)
  let node_a = Node(name: a, pid: started.pid, to: started.data)
  quiet(node_a, 500)
  let lookups = process.call(counter.data, 1000, Some)
  // Startup + start_pass + 64 progress + pass_done should be ~256 (O(S)), NOT 4,288 (O(S^2))!
  assert lookups <= 300
  stop([node_a])
}

@external(erlang, "sys", "suspend")
fn sys_suspend(pid: process.Pid) -> Nil

@external(erlang, "sys", "resume")
fn sys_resume(pid: process.Pid) -> Nil

/// The supervisor can stop the writer as soon as placement exits. A
/// dispatcher may have published its result with the close still queued.
pub fn parent_shutdown_waits_for_the_last_dispatched_close_test() {
  let c = cluster.new([], [])
  let t = cluster.start_of_time
  let m = cluster.member("last", "support", 0, t)
  let tree = process.self()
  let blocked = process.new_subject()
  let hooks =
    placement.Hooks(
      ..driver_hooks(new_driver([a]), a, 1000),
      adopt: fn(_) { Ok(tree) },
      release: fn(_, _) {
        records.send_to(
          records.name(),
          records.ChangePassage(m, False, fn(existing) {
            let resume = process.new_subject()
            process.send(blocked, resume)
            let _ = process.receive(resume, 3000)
            let assert Some(p) = existing
            p
          }),
        )
        records.ended(m, types.Completed, t + 9)
      },
    )
  let stopped_early =
    cluster.writing_records(c, fn() {
      records.joined(m)
      records.send_to(records.name(), records.offered_edit(m, "ann", t, "p"))
      records.answered_for(m, "ann", "p-1", Some("p"), t + 1, None)
      records.flush()
      let assert Ok(started) = placement.start(1, hooks, False)
      process.unlink(started.pid)
      let monitor = process.monitor(started.pid)
      process.send_abnormal_exit(started.pid, "parent stopping")
      let assert Ok(resume) = process.receive(blocked, 1000)
      let stopped =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(_) { Nil })
      let early = process.selector_receive(stopped, 100) == Ok(Nil)
      process.send(resume, Nil)
      wait_until(fn() { !process.is_alive(started.pid) }, 300)
      process.demonitor_process(monitor)
      early
    })
  assert !stopped_early
  let assert Ok(saved) = cluster.stored_record(c, 0, records.passage_id(m))
  assert doc.get_int(saved, ["ended"]) == Ok(t + 9)
}
