#!/bin/bash
# Builds and signs the disk report app at a new path. Installs nothing.
set -euo pipefail
export PATH=/usr/bin:/bin
if (( $# != 1 )) || [[ $1 != ?*.app ]]; then echo 'Usage: build.sh OUTPUT.app' >&2; exit 2; fi
case $1 in /*) out=$1 ;; *) out=$PWD/$1 ;; esac
cd "$(dirname "$0")"

# mkdir refuses any existing path, so cleanup removes only what this run made.
mkdir "$out"
trap 'rm -rf "$out"' EXIT
mkdir -p "$out/Contents/MacOS"
cp Info.plist "$out/Contents/Info.plist"
# package.sh sets an older macOS target. Without one, the app is built for this Mac.
swiftc ${MACOSX_DEPLOYMENT_TARGET:+-target "arm64-apple-macos$MACOSX_DEPLOYMENT_TARGET"} \
  -O -warnings-as-errors ./*.swift -o "$out/Contents/MacOS/Lookout"
codesign --force --sign - "$out"
codesign --verify --strict "$out"
trap - EXIT
