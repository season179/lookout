#!/bin/bash
# Installs the disk job and shared command. The T3 collector is independent.
set -euo pipefail
umask 077
export PATH=/usr/bin:/bin
case "$HOME/" in
  /|//*|*//*|*/./*|*/../*) echo 'Invalid HOME' >&2; exit 1 ;;
  /*) [[ -d "$HOME" && ! -L "$HOME" ]] || exit 1 ;;
  *) exit 1 ;;
esac
if (( $# != 1 )); then echo 'Expected one service command' >&2; exit 2; fi
cd "$(dirname "$0")"
label=local.lookout.disk
domain=gui/$(id -u)
dir="$HOME/.local/state/lookout"
bin="$HOME/.local/bin"
plist="$HOME/Library/LaunchAgents/$label.plist"
private_state() {
  [[ ! -L "$dir" ]] || exit 1
  mkdir -p "$dir"
  [[ -O "$dir" ]] || exit 1
  chmod 700 "$dir"
}
case ${1-} in
  stop)
    private_state
    [[ ! -L "$plist" && ! -L "$dir/disabled.plist" ]] || exit 1
    if launchctl print "$domain/$label" >/dev/null 2>&1; then
      launchctl bootout "$domain/$label"
    fi
    if [[ -f "$plist" ]]; then mv "$plist" "$dir/disabled.plist"; fi
    exit ;;
  status)
    launchctl print "$domain/$label"
    "$bin/lookout" status
    exit ;;
  start) ;;
  *) echo 'Usage: service.sh start | status | stop' >&2; exit 2 ;;
esac
if launchctl print "$domain/$label" >/dev/null 2>&1 || [[ -e "$plist" || -L "$plist" || -L "$dir" ]]; then
  echo 'Check existing Lookout job or state before installing.' >&2
  exit 1
fi
app="$HOME/Applications/Lookout.app"
program="$app/Contents/MacOS/Lookout"
if [[ -L "$app" || -L "$program" || ! -f "$program" || ! -x "$program" ]]; then
  echo 'Run disk-app/install.sh first. Disk alerts need Lookout.app.' >&2
  exit 1
fi
private_state
mkdir -p "$bin" "$HOME/Library/LaunchAgents"
for src in lookout disk-monitor/lookout-disk; do
  dest="$bin/${src##*/}"
  [[ -x "$src" ]] || { echo "Build or make executable first: $src" >&2; exit 1; }
  if [[ -L "$dest" || ( -e "$dest" && ( ! -f "$dest" || ! -O "$dest" ) ) ]]; then
    echo "Unexpected installation target $dest" >&2; exit 1
  fi
  if [[ -e "$dest" ]] && { [[ $(stat -f %l "$dest") != 1 ]] || ! cmp -s "$src" "$dest"; }; then
    echo "Refusing to overwrite $dest" >&2
    exit 1
  fi
done
for src in lookout disk-monitor/lookout-disk; do
  dest="$bin/${src##*/}"
  if [[ -e "$dest" ]]; then
    chmod 700 "$dest"
  else
    install -m 700 "$src" "$dest"
  fi
done
tmp=$(mktemp "$dir/job.XXXXXXXX")
trap 'rm -f "$tmp"' EXIT
plutil -create xml1 "$tmp"
plutil -insert Label -string "$label" "$tmp"
plutil -insert ProgramArguments -array "$tmp"
plutil -insert ProgramArguments.0 -string "$bin/lookout" "$tmp"
plutil -insert ProgramArguments.1 -string scan "$tmp"
plutil -insert RunAtLoad -bool true "$tmp"
plutil -insert StartInterval -integer 300 "$tmp"
plutil -insert ProcessType -string Background "$tmp"
plutil -insert LowPriorityIO -bool true "$tmp"
plutil -insert Nice -integer 15 "$tmp"
plutil -insert Umask -integer 63 "$tmp"
plutil -lint "$tmp"
mv "$tmp" "$plist"
trap - EXIT
if ! launchctl bootstrap "$domain" "$plist"; then
  # Settings saved by an earlier stop stay as they are. ln never replaces a file, and -h never follows a link.
  saved="$dir/disabled.plist"
  if [[ ! -e "$saved" && ! -L "$saved" ]]; then ln -h "$plist" "$saved" || true; fi
  rm -f "$plist"
  echo 'macOS did not start the job. Run the same command to try again.' >&2
  exit 1
fi
