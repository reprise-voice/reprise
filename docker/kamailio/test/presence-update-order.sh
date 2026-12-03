#!/usr/bin/env bash
# Kamailio's presence role (presence-role.cfg) against a broker and a harness
# that plays Kazoo and BLF watchers: phones subscribe to a presentity, calls
# and refreshes happen, and the NOTIFYs are checked.
#
#   docker/kamailio/test/presence-update-order.sh [rounds] [updates|refresh|all]
#
# Every NOTIFY of a subscription must carry its own CSeq and dialog-info
# version, in increasing order. With subs_db_mode 3 the sender reads the
# dialog's stored CSeq, adds one and writes it back, so two processes sending
# on one dialog at once send the same CSeq twice. The role has one notifier
# process send them all; it visits each dialog once a second and merges the
# changes of that second into one NOTIFY.
#
# updates: two watchers subscribe; ecallmgr publishes a call's early and
# confirmed dialog updates a few milliseconds apart, then terminated. Each
# watcher must see ringing then the answer (merged or not, never early after
# confirmed) and be left on the call's last state. That holds only when one
# AMQP worker handles every update of a presentity: two workers storing early
# and confirmed at once can store early last. Each round (default 10) is one
# presentity and one such call.
#
# refresh: the watcher refreshes its subscription (an in-dialog SUBSCRIBE,
# handled by a SIP worker) while an update for the same presentity is being
# handled by an AMQP worker. Both call for a NOTIFY in the subscription's
# dialog. Each round is one subscription and HARNESS_REFRESH_PAIRS (default 5)
# such refresh-and-update pairs. Each update starts a call of its own, and a
# NOTIFY after the refresh must show that call in the state published, so a
# lost update fails the round. The call ends before the next pair.
#
# all (the default) runs updates, then refresh.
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
SCENARIO=${2:-all}
case $SCENARIO in
  updates | refresh) SCENARIOS=$SCENARIO ;;
  all) SCENARIOS="updates refresh" ;;
  *) echo "unknown scenario $SCENARIO (updates, refresh or all)" >&2; exit 2 ;;
esac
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
    -e HARNESS_REFRESH_PAIRS="${HARNESS_REFRESH_PAIRS:-5}" \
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
for scenario in $SCENARIOS; do
  harness scenario "$ROUNDS" "$scenario" || STATUS=1
done

if [ -n "${PRESENCE_ORDER_LOG:-}" ]; then
  kamailio_log >"$PRESENCE_ORDER_LOG"
fi
if [ "$STATUS" -ne 0 ]; then
  echo "== Kamailio log (warnings and errors)"
  kamailio_log | grep -E "WARNING|ERROR|CRITICAL" | tail -20 || true
  exit 1
fi
echo "every presence update reached the watcher once and in order"
