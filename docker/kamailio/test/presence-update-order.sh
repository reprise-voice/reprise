#!/usr/bin/env bash
# Kamailio's presence role (presence-role.cfg) against a broker and a harness
# that plays Kazoo and a BLF watcher: a phone subscribes to a presentity, a
# call to it rings and is answered at once, and the NOTIFYs are checked.
#
#   docker/kamailio/test/presence-update-order.sh [rounds]
#
# ecallmgr publishes a call's early and confirmed dialog updates a few
# milliseconds apart. Each must reach the watcher as its own NOTIFY, in that
# order, with its own CSeq and dialog-info version. They do only when one
# AMQP worker handles every update of a presentity: with subs_db_mode 3 the
# worker reads the watcher's stored CSeq, adds one and writes it back, and
# two workers doing that at once send the same CSeq twice, the earlier state
# last. Each round (default 10) is one subscription and one such call.
#
# KAMAILIO_IMAGE (default reprise/reprise-kamailio:dev, what docker/build.sh
# builds) is the image whose binaries run; this tree's configs/kamailio and
# local.cfg.tpl are copied over it. Needs docker and the
# cloudamqp/lavinmq:2.9.3 and python:3.12-slim images. Exit status 0 means
# every round passed.
#
# PRESENCE_ORDER_DEBUG=1 raises the presence, kazoo and script logs to debug,
# and PRESENCE_ORDER_LOG=<file> keeps Kamailio's log: each line names the
# process that wrote it, which shows who handled which update.
set -euo pipefail

cd "$(dirname "$0")/../../.."
ROOT=$PWD
ROUNDS=${1:-10}
KAMAILIO_IMAGE=${KAMAILIO_IMAGE:-reprise/reprise-kamailio:dev}
BROKER_IMAGE=${BROKER_IMAGE:-cloudamqp/lavinmq:2.9.3}
PYTHON_IMAGE=${PYTHON_IMAGE:-python:3.12-slim}

RUN=presorder-$$
NET=$RUN
MQ=lavinmq
KAM=kamailio
TEST_IMAGE=reprise-kamailio-presence-test:$RUN
WORK=$(mktemp -d)

cleanup() {
  docker rm -f "$RUN-$MQ" "$RUN-$KAM" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  docker rmi "$TEST_IMAGE" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

harness() {
  docker run --rm --network "$NET" \
    -e HARNESS_BROKER_API="http://$MQ:15672/api" -e HARNESS_KAMAILIO="$KAM" \
    -v "$ROOT/docker/kamailio/test/presence_update_order_harness.py:/harness.py:ro" \
    "$PYTHON_IMAGE" python3 -I /harness.py "$@"
}

kamailio_log() { docker logs "$RUN-$KAM" 2>&1; }

# The image under test: its binaries, this tree's configuration.
mkdir -p "$WORK/ctx"
cp -R configs/kamailio/kamailio "$WORK/ctx/kamailio"
cp docker/kamailio/local.cfg.tpl "$WORK/ctx/local.cfg.tpl"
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
  --hostname kamailio.blf.test -e MY_AMQP_URL="amqp://test:test@$MQ:5672" \
  "$TEST_IMAGE" >/dev/null

# ready once its presence queue has a consumer
if ! harness ready presence-dialog-kamailio.blf.test; then
  echo "Kamailio did not start consuming presence updates" >&2
  kamailio_log | tail -60 >&2
  exit 1
fi

if [ -n "${PRESENCE_ORDER_DEBUG:-}" ]; then
  for module in presence kazoo xlog; do
    docker exec "$RUN-$KAM" kamcmd dbg.set_mod_level "$module" 3 >/dev/null
  done
  docker exec "$RUN-$KAM" kamcmd cfg.set_now_int kz.amqp log_level 3 >/dev/null
fi

STATUS=0
harness scenario "$ROUNDS" || STATUS=$?

if [ -n "${PRESENCE_ORDER_LOG:-}" ]; then
  kamailio_log >"$PRESENCE_ORDER_LOG"
fi
if [ "$STATUS" -ne 0 ]; then
  echo "== Kamailio log (warnings and errors)"
  kamailio_log | grep -E "WARNING|ERROR|CRITICAL" | tail -20 || true
  exit 1
fi
echo "every presence update reached the watcher once and in order"
