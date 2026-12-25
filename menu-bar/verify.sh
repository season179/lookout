#!/bin/bash
# Test the menu icon without real jobs, the real HOME or the network. Usage: verify.sh [status|service|build]
set -euo pipefail
cd "$(dirname "$0")"
part=${1:-all}
case $part in all|status|service|build) ;; *) echo 'use status, service or build' >&2; exit 2 ;; esac
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
if [[ $part == all || $part == status ]]; then
  swiftc -parse-as-library -warnings-as-errors Status.swift tests/assess.swift -o "$tmp/status"
  "$tmp/status"
fi
if [[ $part == all || $part == build ]]; then
  # The same command as service.sh. The app is built but never opened.
  swiftc -O -warnings-as-errors Status.swift main.swift -o "$tmp/lookout-menu"
  echo 'Menu build passed'
fi
if [[ $part == all || $part == service ]]; then tests/service.sh; fi
