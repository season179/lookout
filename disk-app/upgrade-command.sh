#!/bin/bash
# Updates an installed ~/.local/bin/lookout. Run this after install.sh. Jobs stay as they are.
# --with-disk also updates ~/.local/bin/lookout-disk from disk-monitor/lookout-disk. Build that first.
set -euo pipefail
umask 077
export PATH=/usr/bin:/bin
case "$HOME/" in
  /|//*|*//*|*/./*|*/../*) echo 'Invalid HOME' >&2; exit 1 ;;
  /*) [[ -d "$HOME" && ! -L "$HOME" ]] || { echo 'Invalid HOME' >&2; exit 1; } ;;
  *) echo 'Invalid HOME' >&2; exit 1 ;;
esac
with_disk=
if [[ $# == 1 && $1 == --with-disk ]]; then with_disk=1
elif (( $# != 0 )); then echo 'Usage: upgrade-command.sh [--with-disk]' >&2; exit 2; fi
cd "$(dirname "$0")/.."
bin="$HOME/.local/bin"
dest="$bin/lookout"
disk="disk-monitor/lookout-disk"
disk_dest="$bin/lookout-disk"
dir="$HOME/.local/state/lookout"
app="$HOME/Applications/Lookout.app"
# Only replace known copies from 70720c4, 2a64cce, ea05dae, 27011f2 and fc651e0.
before_orbstack=c5ac199190451f2a2e8c4779a51b2a75dfcb8c49de3bfc507d6b73227b1057c1
installed=191a827bc02d6f12c27019695a3b36366995eba9b050f0e134541fe41b300294
disk_reports=5f7d9e01c554b046312288191bc5d83cc2359134cadedfa746898606fc947c58
previous=01aec3249b690d8c8897453c791068a01e1dedc1d64d2dc41220e533f9076fb8
prior=504a8a40f475b17277e1b798e3e5e5d60b3cdc109a0161da5b011eb3978924f7
# Only replace the known disk binary built from main.
old_disk=7d3da57f0670011cd3e2c4a10437564953dd41fe3beadd82f3a49eb0e74cc71f

fail() { echo "$1" >&2; exit 1; }
[[ -f lookout && ! -L lookout ]] || fail 'The new command is missing.'
if [[ $with_disk ]]; then
  [[ ! -L disk-monitor && -f $disk && ! -L $disk && -x $disk ]] || fail "Build $disk first."
fi
program="$app/Contents/MacOS/Lookout"
[[ -d "$app" && ! -L "$app" && ! -L "$program" && -f "$program" && -x "$program" ]] ||
  fail 'Run disk-app/install.sh first.'
[[ -d "$bin" && ! -L "$bin" && -O "$bin" ]] || fail "Unexpected directory at $bin"
[[ -d "$dir" && ! -L "$dir" && -O "$dir" && ! -L "$dir/lock" ]] || fail "Unexpected state at $dir"
exec 9>>"$dir/lock"
lockf -s -t 0 9 || { echo 'A Lookout scan is running. Try again when it ends.' >&2; exit 75; }

# Prints the digest of an installed file that is safe to replace.
installed_digest() {
  [[ -f "$1" && ! -L "$1" && -O "$1" && $(stat -f %l "$1") == 1 ]] || fail "Unexpected file at $1"
  shasum -a 256 < "$1"
}
# Check every target before changing any.
digest=$(installed_digest "$dest")
cmp -s lookout "$dest" ||
  [[ $digest == "$before_orbstack  -" || $digest == "$installed  -" || $digest == "$previous  -" || $digest == "$prior  -" || $digest == "$disk_reports  -" ]] ||
  fail "Refusing to overwrite $dest"
if [[ $with_disk ]]; then
  digest=$(installed_digest "$disk_dest")
  cmp -s "$disk" "$disk_dest" || [[ $digest == "$old_disk  -" ]] || fail "Refusing to overwrite $disk_dest"
fi

tmp=
trap 'rm -f "$tmp"' EXIT
# A rename leaves a program that is already running on the old file.
replace() {
  if cmp -s "$1" "$2"; then
    chmod 700 "$2"
    echo "Already current: $2"
    return
  fi
  tmp=$(mktemp "$bin/.lookout.XXXXXXXX")
  cat "$1" > "$tmp"
  chmod 700 "$tmp"
  mv -f "$tmp" "$2"
  echo "Updated $2"
}
if [[ $with_disk ]]; then replace "$disk" "$disk_dest"; fi
replace lookout "$dest"
