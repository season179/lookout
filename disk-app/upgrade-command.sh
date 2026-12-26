#!/bin/bash
# Updates an installed ~/.local/bin/lookout. Run this after install.sh. The disk binary and jobs stay as they are.
set -euo pipefail
umask 077
export PATH=/usr/bin:/bin
case "$HOME/" in
  /|//*|*//*|*/./*|*/../*) echo 'Invalid HOME' >&2; exit 1 ;;
  /*) [[ -d "$HOME" && ! -L "$HOME" ]] || { echo 'Invalid HOME' >&2; exit 1; } ;;
  *) echo 'Invalid HOME' >&2; exit 1 ;;
esac
if (( $# != 0 )); then echo 'Usage: upgrade-command.sh' >&2; exit 2; fi
cd "$(dirname "$0")/.."
bin="$HOME/.local/bin"
dest="$bin/lookout"
dir="$HOME/.local/state/lookout"
app="$HOME/Applications/Lookout.app"
# Only replace known copies from ea05dae, 27011f2 and fc651e0.
disk_reports=5f7d9e01c554b046312288191bc5d83cc2359134cadedfa746898606fc947c58
previous=01aec3249b690d8c8897453c791068a01e1dedc1d64d2dc41220e533f9076fb8
prior=504a8a40f475b17277e1b798e3e5e5d60b3cdc109a0161da5b011eb3978924f7

fail() { echo "$1" >&2; exit 1; }
[[ -f lookout && ! -L lookout ]] || fail 'The new command is missing.'
program="$app/Contents/MacOS/Lookout"
[[ -d "$app" && ! -L "$app" && ! -L "$program" && -f "$program" && -x "$program" ]] ||
  fail 'Run disk-app/install.sh first.'
[[ -d "$bin" && ! -L "$bin" && -O "$bin" ]] || fail "Unexpected directory at $bin"
[[ -d "$dir" && ! -L "$dir" && -O "$dir" && ! -L "$dir/lock" ]] || fail "Unexpected state at $dir"
exec 9>>"$dir/lock"
lockf -s -t 0 9 || { echo 'A Lookout scan is running. Try again when it ends.' >&2; exit 75; }
[[ -f "$dest" && ! -L "$dest" && -O "$dest" && $(stat -f %l "$dest") == 1 ]] || fail "Unexpected file at $dest"
if cmp -s lookout "$dest"; then
  chmod 700 "$dest"
  echo "Already current: $dest"
  exit
fi
digest=$(shasum -a 256 < "$dest")
[[ $digest == "$previous  -" || $digest == "$prior  -" || $digest == "$disk_reports  -" ]] || fail "Refusing to overwrite $dest"

# A rename leaves a command that is already running on the old file.
tmp=$(mktemp "$bin/.lookout.XXXXXXXX")
trap 'rm -f "$tmp"' EXIT
cat lookout > "$tmp"
chmod 700 "$tmp"
mv -f "$tmp" "$dest"
trap - EXIT
echo "Updated $dest"
