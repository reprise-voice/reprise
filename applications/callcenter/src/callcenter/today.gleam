//// What a queue has done since the account's day began: the calls answered
//// and abandoned, the average wait and the service level.
////
//// Nothing keeps these numbers. They are counted from the `queue_call`
//// documents, one per passage, which say when the caller joined and how the
//// passage ended, so a node that restarts loses none of them and every node
//// answers the same.
////
//// A passage belongs to the day its caller joined on. A caller still waiting
//// is in none of the numbers until they are answered or leave.
////
//// ## Service level
////
//// The share of callers an agent answered within the queue's
//// `service_level.answer_within` seconds, out of the callers who were there
//// to be answered. Those are the ones who were answered, however late, the
//// ones who hung up, and the ones who left on a timeout or on an exit key.
//// Left out are callers who hung up within `ignore_abandoned_within` seconds,
//// before an agent had a fair chance, and passages that ended for a reason of
//// the call center's own: the caller was put in another queue, or the queue
//// was deleted.
////
//// A caller turned away at the door, because the queue was full or had nobody
//// to take them, never joined it. `cf_callcenter` sends them on without a
//// passage, so they are in none of the numbers.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import kazoo/cache
import kazoo/doc.{type Value}
import kazoo/kazoo
import kazoo/modb

/// The month database view of a queue's passages, keyed by
/// `[queue_id, joined]`.
pub const view = "callcenter/queue_calls_by_queue"

/// How long a node answers with a count it has already made. A busy queue
/// has thousands of passages in a day, and every wallboard showing it asks
/// at the same moment, when a call ends.
pub const fresh_ms = 5000

const table = "callcenter_today"

/// The most counts a node keeps. One is replaced where it is while a queue
/// is being watched, so this only bounds the queues nobody asks about now.
const keep = 1000

/// When a queue is doing well, from its `service_level`.
pub type Target {
  Target(answer_within: Int, goal: Int, ignore_abandoned_within: Int)
}

pub type Day {
  Day(from: Int, timezone: String)
}

pub type Totals {
  Totals(
    answered: Int,
    /// The caller hung up.
    abandoned: Int,
    /// The caller left on a timeout or an exit key.
    left: Int,
    /// Seconds waited by the callers who were answered, added up.
    wait_s: Int,
    /// The callers the service level is a share of.
    counted: Int,
    /// Those of them who were answered in time.
    in_time: Int,
  )
}

pub const none = Totals(0, 0, 0, 0, 0, 0)

/// The schema's defaults, which a queue saved before it had them lacks.
pub fn target(queue: Value) -> Target {
  let setting = fn(key, default) {
    doc.get_int(queue, ["service_level", key]) |> result.unwrap(default)
  }
  Target(
    answer_within: setting("answer_within", 20),
    goal: setting("goal", 80),
    ignore_abandoned_within: setting("ignore_abandoned_within", 5),
  )
}

/// The day `now` falls in, where the account is.
pub fn day(account_id: String, now: Int) -> Day {
  let #(from, timezone) = day_start(account_id, now)
  Day(from:, timezone:)
}

@external(erlang, "callcenter_today_ffi", "day_start")
fn day_start(account_id: String, now: Int) -> #(Int, String)

/// A view over the month an instant falls in: `modb.get_results`, or a
/// test's own.
pub type Read =
  fn(kazoo.ViewOptions, Int) -> Result(List(Value), kazoo.Error)

pub fn live(account_id: String) -> Read {
  fn(options, at) {
    modb.get_results(account_id, view:, options:, at: Some(at))
  }
}

/// The totals of one queue, counted at most `fresh_ms` ago on this node. A
/// month that could not be read is an error and not a day with no calls in
/// it, and is not kept.
pub fn totals(
  read: Read,
  account_id: String,
  queue_id: String,
  target: Target,
  from: Int,
  now: Int,
) -> Result(Totals, kazoo.Error) {
  let key = key_of(account_id, queue_id, target, from)
  case cache.get_fresh(table, key, fresh_ms) {
    Ok(totals) -> Ok(totals)
    Error(Nil) -> {
      use totals <- result.map(count(read, queue_id, target, from, now))
      cache.put_fresh(table, key, totals)
      case cache.size(table) > keep {
        True -> cache.sweep(table, fresh_ms, keep)
        False -> 0
      }
      totals
    }
  }
}

/// What a count depends on. The account is in it because a queue's ID is only
/// its own within one: `allow_onboarding_setting_id` lets a client choose it.
/// The goal is not: it is what the count is compared with.
fn key_of(
  account_id: String,
  queue_id: String,
  target: Target,
  from: Int,
) -> String {
  account_id
  <> "/"
  <> queue_id
  <> "/"
  <> int.to_string(from)
  <> "/"
  <> int.to_string(target.answer_within)
  <> "/"
  <> int.to_string(target.ignore_abandoned_within)
}

pub fn count(
  read: Read,
  queue_id: String,
  target: Target,
  from: Int,
  now: Int,
) -> Result(Totals, kazoo.Error) {
  let options =
    kazoo.view_options()
    |> kazoo.with_range(
      doc.List([doc.String(queue_id), doc.Int(from)]),
      doc.List([doc.String(queue_id), doc.Int(now)]),
    )
  use totals, at <- list.try_fold(months(from, now), none)
  use rows <- result.map(read(options, at))
  list.fold(rows, totals, fn(totals, row) { add(totals, row, target) })
}

/// The months are UTC's and the day is the account's, so the first and last
/// days of a month are in two of them.
fn months(from: Int, now: Int) -> List(Int) {
  case modb.year_month(from) == modb.year_month(now) {
    True -> [now]
    False -> [from, now]
  }
}

fn add(totals: Totals, row: Value, target: Target) -> Totals {
  let at = fn(key) { doc.get_int(row, ["value", key]) }
  case at("joined"), at("answered"), at("cancelled") {
    Ok(joined), Ok(answered), _ -> {
      let wait = int.max(answered - joined, 0)
      Totals(
        ..totals,
        answered: totals.answered + 1,
        wait_s: totals.wait_s + wait,
        counted: totals.counted + 1,
        in_time: case wait <= target.answer_within {
          True -> totals.in_time + 1
          False -> totals.in_time
        },
      )
    }
    Ok(joined), Error(Nil), Ok(cancelled) ->
      case doc.get_string(row, ["value", "cancel_reason"]) {
        Ok("hangup") -> {
          let ignored =
            target.ignore_abandoned_within > 0
            && cancelled - joined <= target.ignore_abandoned_within
          Totals(
            ..totals,
            abandoned: totals.abandoned + 1,
            counted: case ignored {
              True -> totals.counted
              False -> totals.counted + 1
            },
          )
        }
        Ok("timeout") | Ok("no_agent_timeout") | Ok("exit_key") ->
          Totals(..totals, left: totals.left + 1, counted: totals.counted + 1)
        _ -> totals
      }
    // Still waiting, or a row that is not a passage.
    _, _, _ -> totals
  }
}

/// The counts beside each share, so that a client showing several queues
/// can add them up: an average of averages is not one.
pub fn to_api(
  queue_id: String,
  day: Day,
  target: Target,
  totals: Totals,
) -> Value {
  doc.object([
    #("queue_id", doc.String(queue_id)),
    #("from", doc.Int(day.from)),
    #("timezone", doc.String(day.timezone)),
    #("answered", doc.Int(totals.answered)),
    #("abandoned", doc.Int(totals.abandoned)),
    #("left", doc.Int(totals.left)),
    #("wait_time_s", doc.Int(totals.wait_s)),
    #("average_wait_s", or_null(share(totals.wait_s, totals.answered))),
    #(
      "service_level",
      doc.object([
        #("calls", doc.Int(totals.counted)),
        #("in_time", doc.Int(totals.in_time)),
        #("percent", or_null(share(totals.in_time * 100, totals.counted))),
        #("answer_within", doc.Int(target.answer_within)),
        #("goal", doc.Int(target.goal)),
        #("ignore_abandoned_within", doc.Int(target.ignore_abandoned_within)),
      ]),
    ),
  ])
}

/// Rounded down, so that 79.9% is not shown as a goal of 80 being met.
fn share(part: Int, whole: Int) -> Option(Int) {
  case whole {
    0 -> None
    _ -> Some(part / whole)
  }
}

fn or_null(number: Option(Int)) -> Value {
  case number {
    Some(number) -> doc.Int(number)
    None -> doc.Null
  }
}
