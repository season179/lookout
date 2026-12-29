#!/bin/bash
# Builds and installs ~/Applications/Lookout.app, or upgrades it. Run this before service.sh start.
set -euo pipefail
umask 077
export PATH=/usr/bin:/bin
case "$HOME/" in
  /|//*|*//*|*/./*|*/../*) echo 'Invalid HOME' >&2; exit 1 ;;
  /*) [[ -d "$HOME" && ! -L "$HOME" ]] || { echo 'Invalid HOME' >&2; exit 1; } ;;
  *) echo 'Invalid HOME' >&2; exit 1 ;;
esac
if (( $# != 0 )); then echo 'Usage: install.sh' >&2; exit 2; fi
cd "$(dirname "$0")"
apps="$HOME/Applications"
app="$apps/Lookout.app"
state="$HOME/.local/state/lookout-app"
record="$state/installed.cdhash"

fail() { echo "$1" >&2; exit 1; }
exists() { [[ -e "$1" || -L "$1" ]]; }
# The hash covers the program and all bundle files, but only while the signature is valid.
signature() {
  codesign --verify --strict "$1" 2>/dev/null || return 1
  codesign -dvvv "$1" 2>&1 | sed -n 's/^CDHash=//p'
}

for dir in "$apps" "$state"; do
  [[ ! -L "$dir" ]] || fail "Unexpected link at $dir"
  mkdir -p "$dir"
  [[ -O "$dir" ]] || fail "Unexpected owner of $dir"
done
chmod 700 "$state"
if exists "$record"; then
  [[ -f "$record" && ! -L "$record" && -O "$record" ]] || fail "Unexpected file at $record"
fi

# Built beside the target, so that each move is a rename on one volume.
tmp=$(mktemp -d "$apps/.lookout.XXXXXXXX")
cleanup() {
  # Put the old app back if the upgrade stopped between the two moves.
  if [[ -d "$tmp/old.app" ]] && ! exists "$app"; then mv "$tmp/old.app" "$app" || return; fi
  rm -rf "$tmp"
}
trap cleanup EXIT
# An archive from package.sh holds the built app in place of the sources.
if [[ -d Lookout.app && ! -f main.swift ]]; then
  cp -R Lookout.app "$tmp/Lookout.app"
else
  ./build.sh "$tmp/Lookout.app"
fi
new=$(signature "$tmp/Lookout.app")
[[ -n "$new" ]] || fail 'Cannot read the signature of the new build.'

# Replace only an unchanged app that this script installed, or one identical to this build.
old=
if exists "$app"; then
  [[ -d "$app" && ! -L "$app" && -O "$app" ]] || fail "Unexpected installation target $app"
  old=$(signature "$app") && [[ -n "$old" ]] || fail "Refusing to overwrite $app"
  [[ "$old" == "$new" ]] || grep -Fqxs -- "$old" "$record" || fail "Refusing to overwrite $app"
fi

# Both hashes stay valid until the swap ends, so an interrupted upgrade can run again.
printf '%s\n' ${old:+"$old"} "$new" > "$tmp/record"
mv -f "$tmp/record" "$record"
if [[ "$old" != "$new" ]]; then
  if [[ -n "$old" ]]; then mv "$app" "$tmp/old.app"; fi
  mv "$tmp/Lookout.app" "$app"
fi
echo "$new" > "$tmp/record"
mv -f "$tmp/record" "$record"

# Opening the app registers it with macOS. A new instance gets --setup even if an old one is open.
/usr/bin/open -n "$app" --args --setup || fail "Installed $app, but it did not open. Run this again to set up notifications."
echo "Installed $app"
