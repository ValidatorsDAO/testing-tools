#!/usr/bin/env bash
# Runs shellcheck and the bats suite inside an Ubuntu 24.04 container, so the
# result does not depend on what the host has installed. Needs docker.
#
#   bash tools/vps_check/tests/run-in-docker.sh            # shellcheck + all tests
#   bash tools/vps_check/tests/run-in-docker.sh -f 'steal' # extra args go to bats
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
image="${VPS_CHECK_TEST_IMAGE:-ubuntu:24.04}"

if ! command -v docker >/dev/null 2>&1; then
  echo "ERROR: docker is required to run the tests." >&2
  exit 2
fi

inner='
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq bats shellcheck sysbench fio mtr-tiny jq util-linux >/dev/null
cd /w/tools/vps_check
echo "== shellcheck"
shellcheck vps_check.sh tests/run-in-docker.sh tests/helpers.bash tests/vps_check.bats
echo "shellcheck rc=0"
echo "== bats"
if [ "$#" -eq 0 ]; then set -- tests; fi
bats "$@"
'

exec docker run --rm -v "$root:/w:ro" "$image" bash -c "$inner" _ "$@"
