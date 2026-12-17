#!/usr/bin/env bash
# Tests for tls-carrier.cfg, the client TLS profiles toward carriers: the file
# runs in the Kamailio image with the tls.cfg profiles and a minimal script
# (tls-carrier-harness.sh), against openssl s_server stand-ins for carriers,
# with no network. A throwaway CA joins the system ones. Kamailio runs with
# about the SBC's number of processes and the entrypoint's options (-m 64
# -M 16 -x tlsf), since every process has its own TLS contexts: a profile that
# loads too much at startup fails here as it would on an SBC.
#
#   docker/kamailio/test/tls-carrier.sh [config-dir]
#
# KAMAILIO_IMAGE (default reprise/reprise-kamailio:dev, what docker/build.sh
# builds) is the image to run, and KAMAILIO_PLATFORM (default linux/amd64)
# its platform. config-dir defaults to configs/kamailio/kamailio.
#
# Cases, one stand-in each:
#   5061  a carrier by name with a matching certificate: connects
#   5063  a carrier by a name its certificate does not hold: refused
#   5065  a carrier by address, name learned from 5061: connects
#   5067  an address that is no carrier (a phone): the default profile, as before
#   5069  a carrier by address, nothing learned, untrusted certificate: refused
#   5071  a carrier by name, in a request Kamailio makes itself, untrusted
#         certificate: refused, so these requests get the carrier profile
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
CFG=${1:-$ROOT/configs/kamailio/kamailio}
IMAGE=${KAMAILIO_IMAGE:-reprise/reprise-kamailio:dev}
PLATFORM=${KAMAILIO_PLATFORM:-linux/amd64}

docker run --rm --platform "$PLATFORM" --network none --user root \
  --entrypoint bash \
  -v "$HERE/tls-carrier-harness.sh":/t/harness.sh:ro \
  -v "$CFG":/cfg:ro \
  "$IMAGE" /t/harness.sh
