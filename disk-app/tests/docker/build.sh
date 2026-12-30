#!/bin/bash
# Build the small Docker API that the tests use. Usage: build.sh OUTPUT
# The build cache is temporary. `docker_tests.blood` tests the program.
set -euo pipefail
[[ $# == 1 && $1 == /* ]] || { echo 'Usage: build.sh /ABSOLUTE/OUTPUT' >&2; exit 2; }
blood=$(command -v blood || echo "$HOME/.blood/bin/blood")
[[ -x "$blood" ]] || { echo 'Blood is missing. The README names the version.' >&2; exit 1; }
cache=$(mktemp -d)
trap 'rm -rf "$cache"' EXIT
cd "$(dirname "$0")"
BLOOD_CACHE_DIR="$cache" "$blood" build -o "$1" >&2
