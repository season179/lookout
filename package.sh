#!/bin/bash
# Builds an archive that installs without compilers. Installs and uploads nothing.
# For local testing. macOS blocks a downloaded copy until it has Developer ID signing and notarization.
set -euo pipefail
umask 022
blood=$(command -v blood || echo "$HOME/.blood/bin/blood")
export PATH=/usr/bin:/bin
if (( $# != 1 )) || [[ $1 != ?*.tar.gz ]]; then echo 'Usage: package.sh OUTPUT.tar.gz' >&2; exit 2; fi
case $1 in /*) out=$1 ;; *) out=$PWD/$1 ;; esac
cd "$(dirname "$0")"
fail() { echo "$1" >&2; exit 1; }
[[ ! -e "$out" && ! -L "$out" ]] || fail "Refusing to overwrite $out"
[[ -d "${out%/*}" ]] || fail "Missing folder ${out%/*}"
[[ $(uname -m) == arm64 ]] || fail 'Build the archive on a Mac with Apple silicon.'
xcode-select -p >/dev/null 2>&1 || fail 'The Xcode command line tools are missing. Run: xcode-select --install'
[[ -x "$blood" ]] || fail 'Blood is missing. Install Blood 0.0.23 from https://github.com/anomalyco/blood/releases'
# Blood links its runtime into the programs, so the notices in licenses/blood fit one version only.
version=$("$blood" --version) || fail "Cannot read the version of $blood."
[[ $version == 'blood 0.0.23' || $version == 'blood 0.0.23 '* ]] ||
  fail "The license notices in this archive cover Blood 0.0.23, but $blood is: $version. Install 0.0.23, or update licenses/blood and this check together."

# Only files on this list enter the archive.
files=(
  LICENSE THIRD-PARTY-NOTICES.md
  licenses/blood/LICENSE licenses/blood/UNICODE-LICENSE.txt licenses/blood/THIRD-PARTY-NOTICES.md
  README.md install.sh service.sh lookout
  disk-app/install.sh disk-app/upgrade-command.sh
  menu-bar/service.sh worker-monitor/service.sh worker-monitor/README.md
  investigation/README.md # The main guide links to it. The tools themselves stay out.
)
for file in "${files[@]}"; do
  [[ -f "$file" && ! -L "$file" && -s "$file" ]] || fail "Missing or empty: $file"
done

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
name=lookout-macos-arm64
root="$tmp/$name"
mkdir -p "$root/disk-monitor"
for file in "${files[@]}"; do
  mkdir -p "$root/$(dirname "$file")"
  cp "$file" "$root/$file"
done

# The oldest macOS that Blood programs support. Swift would otherwise require the version of this Mac.
export MACOSX_DEPLOYMENT_TARGET=15.0
target=arm64-apple-macos$MACOSX_DEPLOYMENT_TARGET
(cd disk-monitor && "$blood" build -o "$root/disk-monitor/lookout-disk")
(cd worker-monitor && "$blood" build -o "$root/worker-monitor/monitor")
disk-app/build.sh "$root/disk-app/Lookout.app"
(cd menu-bar && swiftc -target "$target" -O -warnings-as-errors Status.swift main.swift -o "$root/menu-bar/lookout-menu")
(cd worker-monitor && swiftc -target "$target" -O -parse-as-library -warnings-as-errors \
  Transport.swift Steering.swift -o "$root/worker-monitor/lookout-steer")

for program in disk-monitor/lookout-disk worker-monitor/monitor worker-monitor/lookout-steer \
  menu-bar/lookout-menu disk-app/Lookout.app/Contents/MacOS/Lookout; do
  [[ $(vtool -show-build "$root/$program" | awk '$1 == "minos" {print $2}') == "$MACOSX_DEPLOYMENT_TARGET" ]] ||
    fail "$program does not target macOS $MACOSX_DEPLOYMENT_TARGET."
  libraries=$(otool -L "$root/$program" | awk 'NR > 1 {print $1}')
  if grep -Ev '^(/usr/lib|/System/Library)/' <<< "$libraries"; then
    fail "$program needs a library that other Macs may not have."
  fi
done
# Search the raw bytes, so that paths inside the programs count too.
if LC_ALL=C grep -rlF -e /Users/ -e "$HOME/" -e "$PWD/" -e "$tmp/" "$root"; then
  fail 'The files above contain a private path from this Mac.'
fi

# Leave out the user name and extended attributes of this Mac.
COPYFILE_DISABLE=1 tar --no-xattrs --no-mac-metadata --uid 0 --gid 0 --uname '' --gname '' \
  -czf "$tmp/archive" -C "$tmp" "$name"
[[ ! -e "$out" && ! -L "$out" ]] || fail "Refusing to overwrite $out"
mv "$tmp/archive" "$out"
echo "Built $out for local testing"
shasum -a 256 "$out"
