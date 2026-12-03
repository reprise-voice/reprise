#!/usr/bin/env bash
# Regression tests for route[DISPATCHER_SYNC] in dispatcher-role-6.1.cfg: the
# route, cut from the role file, runs in the Kamailio image on its own timer
# (dispatcher-sync.cfg) against a throwaway dispatcher table. Each case starts
# a fresh container.
#
#   docker/kamailio/test/dispatcher-sync.sh [role-file]
#
# KAMAILIO_IMAGE (default reprise/reprise-kamailio:dev, what docker/build.sh
# builds) is the image to run, and KAMAILIO_PLATFORM (default linux/amd64)
# its platform. role-file defaults to
# configs/kamailio/kamailio/dispatcher-role-6.1.cfg.
#
# Media servers: Kamailio answers OPTIONS on 127.0.0.1:5071-5074 itself, so a
# destination there turns active at its first ping; nothing listens on 5079,
# so one there stays inactive. Failures are injected without touching the
# route: the dispatcher table is renamed away, or the list call is pointed at
# a method that does not exist. The first query after the rename fails inside
# sqlite3_step, which db_kazoo returns as an empty result rather than an
# error; the queries after it fail outright (sql_xquery below 0). A case
# with the table renamed sees both.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
ROLE=${1:-$ROOT/configs/kamailio/kamailio/dispatcher-role-6.1.cfg}
IMAGE=${KAMAILIO_IMAGE:-reprise/reprise-kamailio:dev}
PLATFORM=${KAMAILIO_PLATFORM:-linux/amd64}
NAME=dispatcher-sync-test-$$
TICK=2 # the harness's sync interval (dispatcher-sync.cfg)

A=sip:127.0.0.1:5071
B=sip:127.0.0.1:5072
X1=sip:127.0.0.1:5073
X2=sip:127.0.0.1:5074
DEAD=sip:127.0.0.1:5079

WORK=$(mktemp -d)
FAILED=0
CASE=
MARK=0
SAMPLER=

cleanup() {
  stop_sampler
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

# --- setup ------------------------------------------------------------------

# the route as the role file has it, with the list call's method read from
# $shv(ds_list_method) so a case can make dispatcher.list fail
awk '/^route\[DISPATCHER_SYNC\]/{p=1} p{print} p && /^}/{exit}' "$ROLE" \
  | sed 's/"method": "dispatcher.list"/"method": "$shv(ds_list_method)"/' \
  >"$WORK/sync-route.cfg"
if ! grep -q 'shv(ds_list_method)' "$WORK/sync-route.cfg"; then
  echo "no route[DISPATCHER_SYNC] with a dispatcher.list call in $ROLE" >&2
  exit 2
fi
cp "$HERE/dispatcher-sync.cfg" "$WORK/"
cat >"$WORK/schema.sql" <<'EOF'
CREATE TABLE version (
    id INTEGER PRIMARY KEY NOT NULL,
    table_name VARCHAR(32) NOT NULL,
    table_version INTEGER DEFAULT 0 NOT NULL,
    CONSTRAINT version_table_name_idx UNIQUE (table_name)
);
INSERT INTO version (table_name, table_version) values ('version','1');
CREATE TABLE dispatcher (
    id INTEGER PRIMARY KEY NOT NULL,
    setid INTEGER DEFAULT 0 NOT NULL,
    destination VARCHAR(192) DEFAULT '' NOT NULL,
    flags INTEGER DEFAULT 0 NOT NULL,
    priority INTEGER DEFAULT 0 NOT NULL,
    attrs VARCHAR(128) DEFAULT '' NOT NULL,
    description VARCHAR(64) DEFAULT '' NOT NULL
);
INSERT INTO version (table_name, table_version) values ('dispatcher','4');
EOF
# the container runs as an unprivileged user
chmod 755 "$WORK"
chmod 644 "$WORK"/*

# --- helpers ----------------------------------------------------------------

kc() { docker exec "$NAME" kamcmd -s unix:/tmp/kamailio_ctl "$@"; }
sql() { echo "$1" | docker exec -i "$NAME" KazooDB -db /tmp/kazoo.db; }
row() { echo "insert into dispatcher (setid, destination, flags) values ($1, '$2', 9);"; }
logs() { docker logs "$NAME" 2>&1; }
mark() { MARK=$(logs | wc -l); }
since() { logs | tail -n +$((MARK + 1)); }
count_since() { since | grep -F -c -- "$1" || true; }
sync_now() { kc pv.shvSet dispatcher_sync int 1 >/dev/null; }
sync_flag() { kc pv.shvGet dispatcher_sync | awk '$1 == "value:" {print $2}'; }
table_down() { sql "alter table dispatcher rename to dispatcher_down;"; }
table_up() { sql "alter table dispatcher_down rename to dispatcher;"; }

# "<setid> <uri> <flags>" per destination in memory, sorted; EMPTY when the
# dispatcher has none; nothing when it could not be asked
state() {
  local out
  # (kamcmd exits 0 on an RPC fault too, so its output says which it was)
  out=$(kc dispatcher.list 2>&1) || return 0
  if grep -q 'No Destination Sets' <<<"$out"; then
    echo EMPTY
  elif grep -q 'NRSETS' <<<"$out"; then
    awk '$1 == "ID:" {id = $2} $1 == "URI:" {uri = $2} $1 == "FLAGS:" {print id, uri, $2}' <<<"$out" | sort
  fi
}

# start <sql rows>: a fresh Kamailio with the dispatcher table holding them
start() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  printf '%s\n' "$@" >"$WORK/rows.sql"
  chmod 644 "$WORK/rows.sql"
  docker run -d --name "$NAME" --platform "$PLATFORM" -v "$WORK:/test:ro" \
    --entrypoint sh "$IMAGE" -c \
    'cat /test/schema.sql /test/rows.sql | KazooDB -db /tmp/kazoo.db && exec kamailio -DD -E -f /test/dispatcher-sync.cfg' \
    >/dev/null
  wait_for 30 "Kamailio to answer" kc core.uptime
}

# wait_for <seconds> <what> <command...>
wait_for() {
  local deadline=$((SECONDS + $1)) what=$2
  shift 2
  until "$@" >/dev/null 2>&1; do
    if [ $SECONDS -ge $deadline ]; then
      fail "timed out waiting for $what"
      return 1
    fi
    sleep 0.3
  done
}

state_is() { [ "$(state)" = "$(printf '%s\n' "$@" | sort)" ]; }
flag_clear() { [ "$(sync_flag)" = 0 ]; }

# every state() sample until stop_sampler, one per block, into $WORK/samples
start_sampler() {
  : >"$WORK/samples"
  (while :; do
    s=$(state)
    [ -n "$s" ] && printf '%s\n--\n' "$s" >>"$WORK/samples"
    sleep 0.2
  done) &
  SAMPLER=$!
}
stop_sampler() {
  if [ -n "$SAMPLER" ]; then
    kill "$SAMPLER" 2>/dev/null || true
    wait "$SAMPLER" 2>/dev/null || true
    SAMPLER=
  fi
}

# every sample had A and B active
peers_stayed_up() {
  local n bad
  n=$(grep -c '^--$' "$WORK/samples" || true)
  bad=$(awk -v a="1 $A AP" -v b="1 $B AP" '
    $0 == "--" { if (!(ha && hb)) bad++; ha = hb = 0; next }
    $0 == a { ha = 1 } $0 == b { hb = 1 }
    END { print bad + 0 }' "$WORK/samples")
  if [ "$n" -eq 0 ]; then
    fail "no samples of the dispatcher were taken"
  elif [ "$bad" -ne 0 ]; then
    fail "$A or $B was not active in $bad of $n samples"
    grep -v "AP$" "$WORK/samples" | sort | uniq -c | sed 's/^/      /' >&2
  fi
}

no_duplicates() {
  local dup
  dup=$(state | awk '{print $1, $2}' | sort | uniq -d)
  [ -z "$dup" ] || fail "in memory more than once: $dup"
}

expect_state() {
  local want got
  want=$(printf '%s\n' "$@" | sort)
  got=$(state)
  [ "$got" = "$want" ] || fail "dispatcher is
$(sed 's/^/      /' <<<"$got")
    expected
$(sed 's/^/      /' <<<"$want")"
}

expect_count() { # <pattern> <op> <n> <what>
  local n
  n=$(count_since "$1")
  [ "$n" "$2" "$3" ] || fail "$4 (\"$1\" logged $n times)"
}

begin() {
  CASE=$1
  CASE_FAILED=0
  echo "--- $CASE"
}
fail() {
  echo "    FAIL: $*" >&2
  CASE_FAILED=1
}
end() {
  stop_sampler
  if [ "$CASE_FAILED" -eq 0 ]; then
    echo "    ok"
  else
    FAILED=$((FAILED + 1))
    echo "    route log:" >&2
    since | grep '<script>' | sed 's/^/      /' >&2 || true
  fi
}

both_up() { state_is "1 $A AP" "1 $B AP"; }

# --- cases ------------------------------------------------------------------

# A table that cannot be read for several ticks: nothing is removed, the
# sync keeps trying, and it settles with nothing changed once it can read.
case_table_unreadable() {
  begin "table unreadable for several ticks: healthy destinations stay"
  start "$(row 1 $A)" "$(row 1 $B)"
  wait_for 20 "$A and $B active" both_up || { end; return; }
  mark
  table_down
  start_sampler
  sync_now
  sleep $((TICK * 4 + 1))
  expect_count "removed " -eq 0 "a destination was removed while the table could not be read"
  expect_count "could not read the dispatcher table" -ge 2 "the unread table was not retried"
  table_up
  wait_for $((TICK * 3)) "the sync to settle" flag_clear
  stop_sampler
  peers_stayed_up
  expect_state "1 $A AP" "1 $B AP"
  expect_count "added " -eq 0 "a destination was added"
  end
}

# A server leaving (two rows, two ticks), with the table unreadable between
# the first removal and the second: only the leaving server's destinations go.
case_table_unreadable_mid_leave() {
  begin "table unreadable while a server leaves: only its destinations go"
  start "$(row 1 $A)" "$(row 1 $B)" "$(row 1 $X1)" "$(row 2 $X2)"
  wait_for 20 "four destinations active" state_is "1 $A AP" "1 $B AP" "1 $X1 AP" "2 $X2 AP" || { end; return; }
  mark
  start_sampler
  sql "delete from dispatcher where destination in ('$X1', '$X2');"
  sync_now
  wait_for $((TICK * 3)) "the first removal" sh -c "docker logs $NAME 2>&1 | tail -n +$((MARK + 1)) | grep -q 'removed sip:127.0.0.1:507[34]'" || { end; return; }
  table_down
  sleep $((TICK * 3 + 1))
  table_up
  wait_for $((TICK * 4)) "the sync to settle" flag_clear
  stop_sampler
  peers_stayed_up
  expect_count "removed $A" -eq 0 "$A was removed"
  expect_count "removed $B" -eq 0 "$B was removed"
  expect_state "1 $A AP" "1 $B AP"
  end
}

# dispatcher.list failing while the table reads: nothing is added, so no
# destination ends up in memory twice. First the call fails; then it answers
# 200 with something that is not a dispatcher list (core.uptime's reply).
case_list_unreadable() {
  begin "dispatcher.list failing: nothing is added twice"
  start "$(row 1 $A)" "$(row 1 $B)"
  wait_for 20 "$A and $B active" both_up || { end; return; }
  mark
  local first=$MARK
  kc pv.shvSet ds_list_method str dispatcher.nosuchmethod >/dev/null
  start_sampler
  sync_now
  sleep $((TICK * 3 + 1))
  expect_count "could not list the dispatcher" -ge 2 "the failed list was not retried"
  mark
  kc pv.shvSet ds_list_method str core.uptime >/dev/null
  sleep $((TICK * 3 + 1))
  expect_count "could not list the dispatcher" -ge 2 "a 200 reply with no dispatcher list was not retried"
  MARK=$first
  expect_count "added " -eq 0 "a destination was added while memory could not be listed"
  kc pv.shvSet ds_list_method str dispatcher.list >/dev/null
  wait_for $((TICK * 3)) "the sync to settle" flag_clear
  stop_sampler
  peers_stayed_up
  no_duplicates
  expect_state "1 $A AP" "1 $B AP"
  end
}

# The normal path: a joining server comes in inactive and probing, turns
# active only once its pings answer, and the others stay active throughout.
case_join() {
  begin "a server joins: it starts inactive and probing, the others stay up"
  start "$(row 1 $A)" "$(row 1 $B)"
  wait_for 20 "$A and $B active" both_up || { end; return; }
  mark
  start_sampler
  sql "$(row 1 $X1) $(row 1 $DEAD)"
  sync_now
  wait_for $((TICK * 4)) "both new destinations" sh -c "docker exec $NAME kamcmd -s unix:/tmp/kamailio_ctl dispatcher.list | grep -q 5079 && docker exec $NAME kamcmd -s unix:/tmp/kamailio_ctl dispatcher.list | grep -q 5073"
  wait_for 10 "$X1 active" state_is "1 $A AP" "1 $B AP" "1 $X1 AP" "1 $DEAD IP"
  wait_for $((TICK * 2)) "the sync to settle" flag_clear
  stop_sampler
  peers_stayed_up
  no_duplicates
  # the destination that never answers shows the state an added one starts
  # in (inactive, probing); the sampler can miss it on one that answers
  expect_state "1 $A AP" "1 $B AP" "1 $X1 AP" "1 $DEAD IP"
  end
}

# The last server leaving: a table with no rows is read and empty, so the
# dispatcher is emptied and the sync settles instead of retrying forever.
case_last_leaves() {
  begin "the last server leaves: the dispatcher empties and the sync settles"
  start "$(row 1 $A)" "$(row 2 $X2)"
  wait_for 20 "$A and $X2 active" state_is "1 $A AP" "2 $X2 AP" || { end; return; }
  mark
  sql "delete from dispatcher;"
  sync_now
  wait_for $((TICK * 4)) "an empty dispatcher" state_is EMPTY || { end; return; }
  wait_for $((TICK * 2)) "the sync to settle" flag_clear
  sleep $((TICK * 2 + 1))
  flag_clear || fail "the sync did not settle once the dispatcher was empty"
  expect_count "could not" -eq 0 "an empty table or an empty dispatcher was taken for a failure"
  expect_state EMPTY
  end
}

# The first server joining an empty dispatcher: "No Destination Sets" is an
# empty memory, not an unread one.
case_first_join() {
  begin "the first server joins an empty dispatcher"
  start
  wait_for 10 "an empty dispatcher" state_is EMPTY || { end; return; }
  mark
  sql "$(row 1 $A) $(row 1 $B)"
  sync_now
  wait_for $((TICK * 4 + 5)) "$A and $B active" both_up
  wait_for $((TICK * 2)) "the sync to settle" flag_clear
  no_duplicates
  expect_state "1 $A AP" "1 $B AP"
  expect_count "could not" -eq 0 "an empty dispatcher was taken for a failure"
  end
}

echo "route from $ROLE, image $IMAGE"
# (called as part of an || list, a case runs without set -e: a wait that
# times out is recorded by fail and the case goes on to report it)
for c in case_join case_table_unreadable case_table_unreadable_mid_leave \
  case_list_unreadable case_last_leaves case_first_join; do
  "$c" || true
done

if [ "$FAILED" -ne 0 ]; then
  echo "$FAILED case(s) failed"
  exit 1
fi
echo "all cases passed"
