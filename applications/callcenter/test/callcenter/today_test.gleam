//// Today's totals: what each way a passage can end adds to them, the months
//// they are read from, and how long a count is kept.

import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import kazoo/doc.{type Value}
import kazoo/kazoo
import kazoo/modb

import callcenter/today.{Target, Totals}

/// 1 January 2027, 00:00 UTC, in Gregorian seconds.
const new_year = 63_965_980_800

const target = Target(answer_within: 20, goal: 80, ignore_abandoned_within: 5)

fn passage(fields: List(#(String, Value))) -> Value {
  doc.object([
    #("value", doc.object([#("joined", doc.Int(new_year)), ..fields])),
  ])
}

fn answered(after: Int) -> Value {
  passage([#("answered", doc.Int(new_year + after))])
}

fn left(after: Int, reason: String) -> Value {
  passage([
    #("cancelled", doc.Int(new_year + after)),
    #("cancel_reason", doc.String(reason)),
  ])
}

fn count(rows: List(Value), target: today.Target) -> today.Totals {
  let assert Ok(totals) =
    today.count(fn(_, _) { Ok(rows) }, "q1", target, new_year, new_year + 60)
  totals
}

pub fn the_constant_is_new_year_test() {
  assert modb.year_month(new_year) == #(2027, 1)
  assert modb.year_month(new_year - 1) == #(2026, 12)
}

pub fn a_day_without_calls_test() {
  assert count([], target) == today.none
}

/// Exactly on the limit is in time.
pub fn answered_in_time_and_late_test() {
  assert count([answered(0), answered(20), answered(21)], target)
    == Totals(..today.none, answered: 3, wait_s: 41, counted: 3, in_time: 2)
}

/// The caller an agent answered is answered whatever came after.
pub fn a_finished_call_is_an_answered_one_test() {
  let finished =
    passage([
      #("answered", doc.Int(new_year + 9)),
      #("ended", doc.Int(new_year + 300)),
    ])
  assert count([finished], target)
    == Totals(..today.none, answered: 1, wait_s: 9, counted: 1, in_time: 1)
}

/// Both are abandoned, and only one of them is anybody's fault.
pub fn a_short_abandon_is_not_held_against_the_queue_test() {
  assert count([left(5, "hangup"), left(6, "hangup")], target)
    == Totals(..today.none, abandoned: 2, counted: 1)
  let every = Target(..target, ignore_abandoned_within: 0)
  assert count([left(0, "hangup"), left(6, "hangup")], every)
    == Totals(..today.none, abandoned: 2, counted: 2)
}

/// Callers nobody answered count against the queue, and ones the call
/// center moved or dropped itself are in no number.
pub fn the_other_ways_out_test() {
  let gave_up = ["timeout", "no_agent_timeout", "exit_key"]
  assert count(list.map(gave_up, left(1, _)), target)
    == Totals(..today.none, left: 3, counted: 3)
  let moved = ["transfer", "queue_deleted", "quarantined"]
  assert count(list.map(moved, left(60, _)), target) == today.none
}

pub fn a_waiting_caller_is_not_counted_yet_test() {
  assert count([passage([]), doc.object([])], target) == today.none
}

/// A clock that is behind the one that stamped the joining.
pub fn a_wait_is_never_negative_test() {
  assert count([answered(-2)], target)
    == Totals(..today.none, answered: 1, wait_s: 0, counted: 1, in_time: 1)
}

// --- Reading -------------------------------------------------------------------

/// The instants the months were read at, and the keys of the last read.
fn reads(from: Int, now: Int) -> List(#(kazoo.ViewOptions, Int)) {
  let log = process.new_subject()
  let read = fn(options, at) {
    process.send(log, #(options, at))
    Ok([answered(1)])
  }
  let assert Ok(_) = today.count(read, "q1", target, from, now)
  drain(log, [])
}

fn drain(log: process.Subject(a), taken: List(a)) -> List(a) {
  case process.receive(log, 0) {
    Ok(one) -> drain(log, [one, ..taken])
    Error(Nil) -> list.reverse(taken)
  }
}

pub fn a_day_is_read_from_its_month_test() {
  let now = new_year + 7200
  let assert [#(options, at)] = reads(new_year, now)
  assert at == now
  assert options.start_key
    == Some(doc.List([doc.String("q1"), doc.Int(new_year)]))
  assert options.end_key == Some(doc.List([doc.String("q1"), doc.Int(now)]))
  assert options.limit == None
}

/// Evening of the 31st in New York is the 1st in UTC, and the day's calls
/// are in both months' databases.
pub fn a_day_over_the_end_of_a_month_is_read_from_both_test() {
  let from = new_year - 68_400
  let now = new_year + 7200
  assert list.map(reads(from, now), fn(read) { read.1 }) == [from, now]
  let assert Ok(totals) =
    today.count(fn(_, _) { Ok([answered(1)]) }, "q1", target, from, now)
  assert totals.answered == 2
}

/// Half a day is not an answer.
pub fn a_month_that_cannot_be_read_is_an_error_test() {
  let from = new_year - 68_400
  let read = fn(_, at) {
    case at == from {
      True -> Ok([answered(1)])
      False -> Error(kazoo.Unavailable)
    }
  }
  assert today.count(read, "q1", target, from, new_year + 7200)
    == Error(kazoo.Unavailable)
}

/// The screens showing one queue all ask when a call ends, and one of them
/// is counted for. A queue whose target was just changed is counted again.
pub fn a_count_is_kept_for_a_moment_test() {
  let log = process.new_subject()
  let read = fn(_, _) {
    process.send(log, Nil)
    Ok([answered(15)])
  }
  let ask = fn(target) {
    let assert Ok(totals) =
      today.totals(read, "a1", "kept", target, new_year, new_year + 60)
    totals
  }
  assert ask(target).in_time == 1
  assert ask(target).in_time == 1
  assert list.length(drain(log, [])) == 1
  assert ask(Target(..target, answer_within: 10)).in_time == 0
  assert list.length(drain(log, [])) == 1
}

/// Two accounts can have a queue with the same ID, and neither is shown the
/// other's calls.
pub fn a_count_is_kept_for_its_own_account_test() {
  let ask = fn(account_id, rows) {
    let assert Ok(totals) =
      today.totals(
        fn(_, _) { Ok(rows) },
        account_id,
        "shared",
        target,
        new_year,
        new_year + 60,
      )
    totals.answered
  }
  assert ask("a1", [answered(1)]) == 1
  assert ask("a2", [answered(1), answered(2)]) == 2
}

pub fn an_error_is_not_kept_test() {
  let ask = fn(answer) {
    today.totals(
      fn(_, _) { answer },
      "a1",
      "failed",
      target,
      new_year,
      new_year + 60,
    )
  }
  assert ask(Error(kazoo.Unavailable)) == Error(kazoo.Unavailable)
  let assert Ok(totals) = ask(Ok([answered(1)]))
  assert totals.answered == 1
}

// --- The answer ----------------------------------------------------------------

pub fn a_queue_saved_before_the_setting_has_its_defaults_test() {
  assert today.target(doc.object([])) == target
  assert today.target(
      doc.object([
        #(
          "service_level",
          doc.object([
            #("answer_within", doc.Int(30)),
            #("goal", doc.Int(90)),
            #("ignore_abandoned_within", doc.Int(0)),
          ]),
        ),
      ]),
    )
    == Target(30, 90, 0)
}

fn api(totals: today.Totals) -> Value {
  today.to_api("q1", today.Day(new_year, "Etc/UTC"), target, totals)
}

/// Rounded down, so a goal is never shown as met when it was missed.
pub fn shares_are_rounded_down_test() {
  let answer =
    api(
      Totals(..today.none, answered: 2, wait_s: 39, counted: 1000, in_time: 799),
    )
  assert doc.get_int(answer, ["average_wait_s"]) == Ok(19)
  assert doc.get_int(answer, ["wait_time_s"]) == Ok(39)
  assert doc.get_int(answer, ["service_level", "percent"]) == Ok(79)
}

/// Nobody called is neither nought percent nor a hundred.
pub fn a_share_of_nothing_is_null_test() {
  let answer = api(today.none)
  assert doc.get(answer, ["average_wait_s"]) == Ok(doc.Null)
  assert doc.get(answer, ["service_level", "percent"]) == Ok(doc.Null)
  assert doc.get_int(answer, ["answered"]) == Ok(0)
}
