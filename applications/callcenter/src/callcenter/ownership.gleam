//// Local shard consumer lifetime generations.
////
//// Each confirmed exclusive consumer of a shard mints a fresh local
//// generation tied to the shard's supervisor tree, shard actor, and member
//// listener incarnation. Every dispatcher, call actor, and queued publisher
//// command captures that `Token` and checks it alongside `stall.fresh(since)`
//// before acting or sending on AMQP.
////
//// - **Unexpected loss** (consumer cancelled, channel lost, process death,
////   stall, or crash) revokes the generation immediately.
//// - **Planned handover** (`begin_handover`) stops new status/pickup lookups
////   immediately (`is_consuming` becomes `False`) while keeping the matching
////   generation valid through dispatcher shutdown and bounded call quiescence,
////   then revokes it before releasing the tree.
//// - **Stale cleanups** match on `{shard, generation}` (or tree/listener pid),
////   so an old tree or listener can never revoke a newer generation.

import callcenter/stall
import gleam/erlang/process.{type Pid}
import gleam/option.{type Option, None, Some}

/// Captured shard ownership token carried across dispatchers, call actors,
/// and queued publisher commands.
pub type Token {
  /// Bound to a specific confirmed consumer lifetime on `shard`.
  Lease(shard: Int, generation: Int, since: Int)
  /// Unsharded callers (tests without a shard tree): gated only by stall watch.
  Unbound(since: Int)
  /// Explicitly invalid token.
  Revoked
}

/// Confirm a new consumer lifetime for `shard`, bound to `tree`, `actor`,
/// and optional `listener`. Returns `Some(Lease(...))` if all bound processes
/// are alive and `tree` matches the registered shard tree, otherwise `None`.
pub fn confirm(
  shard: Int,
  tree: Pid,
  actor: Pid,
  listener: Option(Pid),
  since: Int,
) -> Option(Token) {
  case ffi_confirm(shard, tree, actor, listener, since) {
    Some(gen) -> Some(Lease(shard:, generation: gen, since:))
    None -> None
  }
}

/// Begin planned handover for `token`: `is_consuming(shard)` immediately
/// returns `False` so lookups fail silent, while `valid(token)` stays `True`
/// so bounded call quiescence and publisher barriers can finish before
/// `revoke(token)` runs.
pub fn begin_handover(token: Token) -> Nil {
  case token {
    Lease(shard:, generation:, ..) -> ffi_begin_handover(shard, generation)
    Unbound(_) | Revoked -> Nil
  }
}

/// Revoke `token` immediately. Matches only the exact `{shard, generation}`,
/// so a stale cleanup can never revoke a newer generation.
pub fn revoke(token: Token) -> Nil {
  case token {
    Lease(shard:, generation:, ..) -> ffi_revoke_generation(shard, generation)
    Unbound(_) | Revoked -> Nil
  }
}

/// Revoke any generation belonging to `tree` on `shard`.
pub fn revoke_tree(shard: Int, tree: Pid) -> Nil {
  ffi_revoke_tree(shard, tree)
}

/// Revoke any generation belonging to `listener` on `shard`.
pub fn revoke_listener(shard: Int, listener: Pid) -> Nil {
  ffi_revoke_listener(shard, listener)
}

/// Current confirmed, non-handing-over token for `shard`, if any.
pub fn current(shard: Int) -> Option(Token) {
  case ffi_current(shard) {
    Some(#(gen, since)) -> Some(Lease(shard:, generation: gen, since:))
    None -> None
  }
}

/// Whether `shard` currently has a live confirmed consumer not handing over.
pub fn is_consuming(shard: Int) -> Bool {
  ffi_is_consuming(shard)
}

/// Whether the generation recorded in ETS for `(shard, generation)` is still
/// active (not revoked and all bound processes alive). Does not check stall.
pub fn generation_valid(shard: Int, generation: Int) -> Bool {
  ffi_generation_valid(shard, generation)
}

/// Whether `token` is still authorized to act and publish: generation is
/// active (for `Lease`) AND no VM stall has occurred since `since`.
pub fn valid(token: Token) -> Bool {
  case token {
    Revoked -> False
    Unbound(since:) -> stall.fresh(since)
    Lease(shard:, generation:, since:) ->
      ffi_generation_valid(shard, generation) && stall.fresh(since)
  }
}

/// Same as `valid`, using a caller-supplied `fresh` predicate (for tests).
pub fn valid_with(token: Token, fresh: fn(Int) -> Bool) -> Bool {
  case token {
    Revoked -> False
    Unbound(since:) -> fresh(since)
    Lease(shard:, generation:, since:) ->
      ffi_generation_valid(shard, generation) && fresh(since)
  }
}

@external(erlang, "callcenter_ffi", "ownership_confirm")
fn ffi_confirm(
  shard: Int,
  tree: Pid,
  actor: Pid,
  listener: Option(Pid),
  since: Int,
) -> Option(Int)

@external(erlang, "callcenter_ffi", "ownership_begin_handover")
fn ffi_begin_handover(shard: Int, generation: Int) -> Nil

@external(erlang, "callcenter_ffi", "ownership_revoke_generation")
fn ffi_revoke_generation(shard: Int, generation: Int) -> Nil

@external(erlang, "callcenter_ffi", "ownership_revoke_tree")
fn ffi_revoke_tree(shard: Int, tree: Pid) -> Nil

@external(erlang, "callcenter_ffi", "ownership_revoke_listener")
fn ffi_revoke_listener(shard: Int, listener: Pid) -> Nil

@external(erlang, "callcenter_ffi", "ownership_generation_valid")
fn ffi_generation_valid(shard: Int, generation: Int) -> Bool

@external(erlang, "callcenter_ffi", "ownership_current")
fn ffi_current(shard: Int) -> Option(#(Int, Int))

@external(erlang, "callcenter_ffi", "shard_is_consuming")
fn ffi_is_consuming(shard: Int) -> Bool
