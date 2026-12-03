#!/usr/bin/env bash
# Kamailio's registrar sync (registrar-sync-role.cfg) against a broker and a
# harness that plays Kazoo: a phone registers, a restarting ecallmgr asks for
# reg_sync, and the replays and Kamailio's log are checked.
#
#   docker/kamailio/test/registrar-sync.sh
#
# KAMAILIO_IMAGE (default reprise/reprise-kamailio:dev, what docker/build.sh
# builds) is the image whose binaries run; this tree's configs/kamailio and
# local.cfg.tpl are copied over it, with usrloc's write-back timer at 20 s so a
# fresh binding is visibly missing from the table for a while. Needs docker and the cloudamqp/lavinmq:2.9.3 and
# python:3.12-slim images. Exit status 0 means every check passed.
#
# Checks:
#   - a replay of an empty table, and a full one, log no failure warning
#   - live reg_success and replay both carry Registered-At, the registration
#     time, and the replay's Proxy-Path is the live one
#   - a binding usrloc has not written back is missing from a replay, and a
#     second sync after the write-back has it (ecallmgr's second sync)
#   - a live reg_success for a surviving binding the request did not register
#     carries no Registered-At
#   - a table that cannot be read is logged as a failure, not as a complete
#     replay: db_kazoo reports some read errors as an empty result
set -euo pipefail

cd "$(dirname "$0")/../../.."
ROOT=$PWD
KAMAILIO_IMAGE=${KAMAILIO_IMAGE:-reprise/reprise-kamailio:dev}
BROKER_IMAGE=${BROKER_IMAGE:-cloudamqp/lavinmq:2.9.3}
PYTHON_IMAGE=${PYTHON_IMAGE:-python:3.12-slim}
WRITE_BACK_S=20

RUN=rsync-$$
NET=$RUN
MQ=lavinmq
KAM=kamailio
TEST_IMAGE=reprise-kamailio-sync-test:$RUN
WORK=$(mktemp -d)
FAILED=0

cleanup() {
  docker rm -f "$RUN-$MQ" "$RUN-$KAM" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  docker rmi "$TEST_IMAGE" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; FAILED=1; }

harness() {
  docker run --rm --network "$NET" \
    -e HARNESS_BROKER_API="http://$MQ:15672/api" -e HARNESS_KAMAILIO="$KAM" \
    -e HARNESS_WRITE_BACK_S="$WRITE_BACK_S" \
    -v "$ROOT/docker/kamailio/test/registrar_sync_harness.py:/harness.py:ro" \
    "$PYTHON_IMAGE" python3 -I /harness.py "$@"
}

kamailio_log() { docker logs "$RUN-$KAM" 2>&1; }

# The image under test: its binaries, this tree's configuration.
mkdir -p "$WORK/ctx"
cp -R configs/kamailio/kamailio "$WORK/ctx/kamailio"
{
  cat docker/kamailio/local.cfg.tpl
  echo "#!define REGISTRAR_SYNC_TIMER_INTERVAL $WRITE_BACK_S"
} >"$WORK/ctx/local.cfg.tpl"
cat >"$WORK/ctx/Dockerfile" <<EOF
FROM $KAMAILIO_IMAGE
USER root
COPY --chown=10001:10001 kamailio /etc/kazoo/kamailio
COPY local.cfg.tpl /local.cfg.tpl
RUN chmod +x /etc/kazoo/kamailio/db_scripts/*.sh
USER 10001:10001
EOF
# (the image's own platform: an amd64 image on an arm64 host runs emulated)
PLATFORM=$(docker image inspect -f '{{.Os}}/{{.Architecture}}' "$KAMAILIO_IMAGE")
docker build -q --platform "$PLATFORM" -t "$TEST_IMAGE" "$WORK/ctx" >/dev/null

docker network create "$NET" >/dev/null
docker run -d --name "$RUN-$MQ" --network "$NET" --network-alias "$MQ" "$BROKER_IMAGE" >/dev/null
for _ in $(seq 1 60); do
  docker exec "$RUN-$MQ" lavinmqctl status >/dev/null 2>&1 && break
  sleep 1
done
docker exec "$RUN-$MQ" sh -c 'lavinmqctl add_user test test >/dev/null &&
  lavinmqctl set_user_tags test administrator >/dev/null &&
  lavinmqctl set_permissions -p / test ".*" ".*" ".*" >/dev/null'

docker run -d --platform "$PLATFORM" --name "$RUN-$KAM" --network "$NET" --network-alias "$KAM" \
  --hostname kamailio.sync.test -e MY_AMQP_URL="amqp://test:test@$MQ:5672" \
  "$TEST_IMAGE" >/dev/null

# ready once its registrar-sync queue has a consumer
if ! harness ready registrar-sync-kamailio.sync.test; then
  echo "Kamailio did not start consuming registrar sync requests" >&2
  kamailio_log | tail -60 >&2
  exit 1
fi

harness scenario || FAILED=1

# A table that cannot be read: renamed away under the running Kamailio. The
# first query after the rename fails while reading rows, which db_kazoo
# returns as an empty result; the next fails to prepare.
DB=/etc/kazoo/kamailio/db/kazoo.db
docker exec "$RUN-$KAM" KazooDB -db "$DB" 'alter table location rename to location_away' >/dev/null
harness sync harness-sync-broken >/dev/null || true
docker exec "$RUN-$KAM" KazooDB -db "$DB" 'alter table location_away rename to location' >/dev/null

LOG=$(kamailio_log)
warnings() { grep -E "registrar sync to [^ ]*$1[^ ]* incomplete" <<<"$LOG" || true; }
replayed() { grep -E "replayed [0-9]+ of [0-9]+ location rows to [^ ]*$1" <<<"$LOG" || true; }

for name in harness-sync-empty harness-sync-early harness-sync-late; do
  if [ -n "$(replayed "$name")" ] && [ -z "$(warnings "$name")" ]; then
    pass "$name finished without a failure warning: $(replayed "$name" | sed 's/.*replayed/replayed/')"
  else
    fail "$name: $(replayed "$name") $(warnings "$name")"
  fi
done
if grep -q "replayed 0 of 0 location rows to [^ ]*harness-sync-empty" <<<"$LOG"; then
  pass "the empty table replayed 0 of 0"
else
  fail "the empty table did not replay 0 of 0"
fi
if [ -n "$(warnings harness-sync-broken)" ]; then
  pass "a table that cannot be read is logged as a failure:"
  warnings harness-sync-broken | sed 's/.*registrar sync/       registrar sync/'
else
  fail "a table that cannot be read was not logged as a failure: $(replayed harness-sync-broken)"
fi

if [ "$FAILED" -ne 0 ]; then
  echo "== Kamailio log (registrar sync lines)"
  grep -E "registrar sync|replayed|replay registration" <<<"$LOG" | tail -40
  exit 1
fi
echo "all registrar sync checks passed"
