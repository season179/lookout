#!/bin/bash
# The launch agent runs one scan at a time. Delivery is explicitly opt-in.
set -euo pipefail
umask 077
label=local.t3-worker-monitor
domain=gui/$(id -u)
plist="$HOME/Library/LaunchAgents/$label.plist"
app="$HOME/.local/bin/t3-worker-monitor"
state="$HOME/.local/state/t3-worker-monitor"
cd "$(dirname "$0")"

usage() {
  echo 'Usage: service.sh start [--steer] [local|drex|/absolute/adapter] [model] | login | status | stop' >&2
  exit 2
}

build_helper() {
  # An archive from package.sh holds the built helper in place of the sources.
  if [[ -f lookout-steer && ! -f Steering.swift ]]; then
    cp lookout-steer "$1"
    chmod 700 "$1"
  else
    swiftc -O -parse-as-library -warnings-as-errors Transport.swift Steering.swift -o "$1"
  fi
}

case ${1-} in
  stop)
    [[ $# == 1 ]] || usage
    launchctl bootout "$domain/$label"
    mv "$plist" "$state/disabled.plist"
    exit ;;
  status)
    [[ $# == 1 ]] || usage
    launchctl print "$domain/$label"
    cat "$state/latest.json"
    exit ;;
  login)
    [[ $# == 1 ]] || usage
    scratch=$(mktemp -d)
    trap 'rm -f "$scratch/lookout-steer"; rmdir "$scratch"' EXIT
    build_helper "$scratch/lookout-steer"
    "$scratch/lookout-steer" login
    exit ;;
  start) shift ;;
  *) usage ;;
esac
steer=false
if [[ ${1-} == --steer ]]; then steer=true; shift; fi
[[ $# -le 2 ]] || usage
provider=${1:-local}
model=${2:-drex-max-v2.5}
case "$provider" in
  local) model=local ;;
  drex) /usr/bin/security find-generic-password -s local.t3-worker-monitor.nace -a "$(id -un)" >/dev/null ;;
  /*) [[ -x "$provider" ]] || exit 2 ;;
  *) usage ;;
esac
if launchctl print "$domain/$label" >/dev/null 2>&1 || [[ -e "$plist" || -L "$plist" ]]; then
  echo 'Existing job found. Stop it first.' >&2
  exit 1
fi
[[ -x monitor && ! -L "$state" ]] || { echo 'Check the compiled monitor and state directory.' >&2; exit 1; }
mkdir -p "$HOME/.local/bin" "$HOME/Library/LaunchAgents" "$state"
[[ -O "$state" ]] || exit 1
chmod 700 "$state"
# Keep a previously installed command intact when upgrading a stopped job.
if [[ -e "$app" && -f "$state/disabled.plist" ]] && ! cmp -s monitor "$app"; then
  app="$state/monitor-$(shasum -a 256 monitor | cut -c1-16)"
fi
if [[ -e "$app" || -L "$app" ]]; then
  [[ -f "$app" && ! -L "$app" && -x "$app" ]] && cmp -s monitor "$app" || { echo "A different binary exists at $app" >&2; exit 1; }
else
  install -m 700 monitor "$app"
fi
args=("$app" --record --provider "$provider" --model "$model")
tmp=$(mktemp "$state/job.XXXXXXXX")
trap 'rm -f "$tmp"' EXIT
if $steer; then
  helper="$state/lookout-steer"
  build_helper "$tmp"
  mv -f "$tmp" "$helper"
  # Only a successful, live recorded sweep may trigger delivery. Pass arguments
  # literally, including paths and model names that contain shell characters.
  args=(/bin/bash -c '"$1" --record --provider "$2" --model "$3" && exec "$4" deliver' lookout "$app" "$provider" "$model" "$helper")
fi
plutil -create xml1 "$tmp"
plutil -insert Label -string "$label" "$tmp"
plutil -insert ProgramArguments -array "$tmp"
n=0
for arg in "${args[@]}"; do
  plutil -insert "ProgramArguments.$n" -string "$arg" "$tmp"
  n=$((n+1))
done
plutil -insert RunAtLoad -bool true "$tmp"
plutil -insert StartInterval -integer 15 "$tmp"
plutil -insert Umask -integer 63 "$tmp"
plutil -lint "$tmp"
mv "$tmp" "$plist"
trap - EXIT
if ! launchctl bootstrap "$domain" "$plist"; then
  # Settings saved by an earlier stop stay as they are. ln never replaces a file, and -h never follows a link.
  saved="$state/disabled.plist"
  if [[ ! -e "$saved" && ! -L "$saved" ]]; then ln -h "$plist" "$saved" || true; fi
  rm -f "$plist"
  echo 'macOS did not start the job. Run the same command to try again.' >&2
  exit 1
fi
