#!/bin/bash
# Synthetic tests of the delivery policy. Sends nothing and reads no real T3 data. Usage: verify-steering.sh [SEED | approvals | leads | notices | owners | stalls]
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# The same command as service.sh. It builds while the tests build.
swiftc -O -parse-as-library -warnings-as-errors Transport.swift Steering.swift -o "$tmp/lookout-steer" &
build=$!
result=0
swiftc -parse-as-library -warnings-as-errors -D STEERING_TESTS Steering.swift SteeringTests.swift NoticeTests.swift -o "$tmp/tests" &&
  TMPDIR=$tmp "$tmp/tests" "$@" || result=1
wait "$build" || { echo 'FAIL: the helper does not build' >&2; exit 1; }
code=0
"$tmp/lookout-steer" send 2>/dev/null || code=$?
[[ $code == 2 ]] || { echo 'FAIL: an unknown argument must stop with exit code 2' >&2; exit 1; }
echo 'Steering build passed'
swiftc -parse-as-library -warnings-as-errors -D STEERING_TESTS Transport.swift Steering.swift TransportTests.swift -o "$tmp/transport-tests"
"$tmp/transport-tests"
exit "$result"
