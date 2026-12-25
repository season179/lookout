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
# The command from commit ea05dae, the only version this script replaces.
previous=01aec3249b690d8c8897453c791068a01e1dedc1d64d2dc41220e533f9076fb8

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
[[ $(shasum -a 256 < "$dest") == "$previous  -" ]] || fail "Refusing to overwrite $dest"

# A rename leaves a command that is already running on the old file.
tmp=$(mktemp "$bin/.lookout.XXXXXXXX")
trap 'rm -f "$tmp"' EXIT
cat lookout > "$tmp"
chmod 700 "$tmp"
mv -f "$tmp" "$dest"
trap - EXIT
echo "Updated $dest"
