#!/bin/bash
# macOS launchd only. The compiled Blood application owns all monitoring decisions.
set -eu
umask 077
label=local.t3-worker-monitor
domain=gui/$(id -u)
plist="$HOME/Library/LaunchAgents/$label.plist"
app="$HOME/.local/bin/t3-worker-monitor"
state="$HOME/.local/state/t3-worker-monitor"
case ${1-} in
  stop)
    launchctl bootout "$domain/$label"
    mv "$plist" "$state/disabled.plist"
    exit ;;
  status)
    launchctl print "$domain/$label"
    "$app" --status
    exit ;;
  start) shift ;;
  *) echo 'Usage: service.sh start [local|drex|/absolute/adapter] [model] | status | stop' >&2; exit 2 ;;
esac
provider=${1:-local}
model=${2:-drex-max-v2.5}
case "$provider" in
  local) model=local ;;
  drex) /usr/bin/security find-generic-password -s local.t3-worker-monitor.nace -a "$(id -un)" >/dev/null ;;
  /*) [ -x "$provider" ] || exit 2 ;;
  *) exit 2 ;;
esac
if launchctl print "$domain/$label" >/dev/null 2>&1 || [ -e "$plist" ] || [ -L "$plist" ]; then
  echo 'Existing job found. Stop it first.' >&2
  exit 1
fi
cd "$(dirname "$0")"
mkdir -p "$HOME/.local/bin" "$HOME/Library/LaunchAgents" "$state"
if [ -e "$app" ] || [ -L "$app" ]; then
  cmp -s monitor "$app" || { echo "A different binary exists at $app" >&2; exit 1; }
else
  install -m 700 monitor "$app"
fi
tmp=$(mktemp "$state/job.XXXXXXXX")
plutil -create xml1 "$tmp"
plutil -insert Label -string "$label" "$tmp"
plutil -insert ProgramArguments -array "$tmp"
n=0
for arg in "$app" --record --provider "$provider" --model "$model"; do
  plutil -insert "ProgramArguments.$n" -string "$arg" "$tmp"
  n=$((n+1))
done
plutil -insert RunAtLoad -bool true "$tmp"
plutil -insert StartInterval -integer 15 "$tmp"
plutil -insert Umask -integer 63 "$tmp"
plutil -lint "$tmp"
mv "$tmp" "$plist"
if ! launchctl bootstrap "$domain" "$plist"; then
  mv "$plist" "$state/disabled.plist"
  exit 1
fi
