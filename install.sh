#!/bin/bash
# Sets up Lookout from a source checkout or from an archive made by package.sh.
# Checks everything first, then runs the service script of each part. A loaded job is never changed.
set -euo pipefail
umask 077
blood=$(command -v blood || echo "${HOME-}/.blood/bin/blood")
export PATH=/usr/bin:/bin
usage='Usage: ./install.sh [--dry-run] worker|disk|all

  worker  Watch T3 work with local rules and show the menu bar icon.
  disk    Watch disk space and waiting worktrees. Installs Lookout.app and the lookout command.
  all     Both.

  --dry-run  Check this Mac and show the plan. Changes nothing.

Jobs that are already loaded keep their version and settings.'
case "${HOME-}/" in
  /|//*|*//*|*/./*|*/../*) echo 'Invalid HOME' >&2; exit 1 ;;
  /*) [[ -d "$HOME" && ! -L "$HOME" ]] || { echo 'Invalid HOME' >&2; exit 1; } ;;
  *) echo 'Invalid HOME' >&2; exit 1 ;;
esac
dry=
if [[ ${1-} == --dry-run ]]; then dry=1; shift; fi
choice=${1-}
if [[ $# == 1 && ( $choice == --help || $choice == -h ) ]]; then echo "$usage"; exit; fi
if (( $# != 1 )); then echo "$usage" >&2; exit 2; fi
worker='' menu='' disk=''
case $choice in
  worker) worker=1 menu=1 ;;
  disk) disk=1 ;;
  all) worker=1 menu=1 disk=1 ;;
  *) echo "$usage" >&2; exit 2 ;;
esac
cd "$(dirname "$0")"
# An archive holds built programs in place of the sources.
packaged=
[[ -f disk-monitor/main.blood ]] || packaged=1
domain=gui/$(id -u)
bin="$HOME/.local/bin"
state="$HOME/.local/state"
agents="$HOME/Library/LaunchAgents"

problems=0
problem() { echo "Problem: $1" >&2; problems=$((problems + 1)); }
stop_on_problems() {
  (( problems == 0 )) && return
  echo "$1 Fix the problems above, then run ./install.sh $choice again." >&2
  exit 1
}
exists() { [[ -e "$1" || -L "$1" ]]; }

# Succeeds when a part still needs an install.
wanted() { # wanted LABEL NAME
  local code=0 plist="$agents/$1.plist"
  launchctl print "$domain/$1" >/dev/null 2>&1 || code=$?
  case $code in
    0) echo "$2: already installed. It keeps its version and settings."; return 1 ;;
    113) ;;
    *) problem "macOS cannot report the state of $1 (launchctl error $code)." ;;
  esac
  # The file can hold custom settings or belong to another program, even if its label matches.
  if exists "$plist"; then
    problem "$2 is not running, but a job file exists at $plist. Setup leaves it unchanged because it may hold your settings or belong to another program. Check the file. If you do not need it, move it aside: mv -i \"$plist\" \"$plist.old\""
  fi
  echo "$2: will be installed."
}
# The service scripts refuse to replace a different program. Find that before anything is installed.
unclaimed() { # unclaimed SOURCE INSTALLED
  exists "$2" || return 0
  [[ -f "$2" && ! -L "$2" && -O "$2" ]] && cmp -s "$1" "$2" ||
    problem "A different program exists at $2. If you no longer need it, move it aside: mv -i \"$2\" \"$2.old\""
}
check_monitors() {
  if [[ $disk ]]; then unclaimed disk-monitor/lookout-disk "$bin/lookout-disk"; fi
  # After a stop, the worker script installs a new version beside the old one.
  if [[ $worker && ! -f "$state/t3-worker-monitor/disabled.plist" ]]; then
    unclaimed worker-monitor/monitor "$bin/t3-worker-monitor"
  fi
}
check_app() {
  local app="$HOME/Applications/Lookout.app" hash
  exists "$app" || return 0
  hash=$(codesign --verify --strict "$app" 2>/dev/null && codesign -dvvv "$app" 2>&1 | sed -n 's/^CDHash=//p') || hash=
  [[ ! -L "$app" && -n "$hash" ]] && grep -Fqxs -- "$hash" "$state/lookout-app/installed.cdhash" ||
    problem "$app was not installed by Lookout or has changed. Move it aside: mv -i \"$app\" \"$app.old\""
}
check_menu() {
  local app="$bin/lookout-menu" record="$state/lookout-menu/installed.sha256"
  exists "$app" || return 0
  if [[ $packaged ]] && cmp -s menu-bar/lookout-menu "$app"; then return; fi
  [[ -f "$app" && ! -L "$app" && -f "$record" && $(shasum -a 256 < "$app") == "$(cat "$record")" ]] ||
    problem "A different program exists at $app. If you no longer need it, move it aside: mv -i \"$app\" \"$app.old\""
}
check_archive() {
  local file marks
  # macOS would block a marked program later, inside a login job, where nobody sees why.
  marks=$(xattr -r . 2>/dev/null) || true
  if [[ $marks == *com.apple.quarantine* ]]; then
    problem 'macOS blocks this downloaded archive because Apple has not notarized it. It is for local testing until it has Developer ID signing and notarization. Keep the macOS protection on and install Lookout from its source instead.'
  fi
  for file in ${worker:+worker-monitor/monitor worker-monitor/lookout-steer} ${menu:+menu-bar/lookout-menu} \
    ${disk:+disk-monitor/lookout-disk disk-app/Lookout.app}; do
    codesign --verify --strict "$file" 2>/dev/null ||
      problem "$file is missing or damaged. Unpack the archive again."
  done
}
check_tools() {
  # Without this check, macOS opens a dialog when a script calls swiftc.
  xcode-select -p >/dev/null 2>&1 || problem 'The Xcode command line tools are missing. Run: xcode-select --install'
  if [[ ( $worker || $disk ) && ! -x "$blood" ]]; then
    problem 'Blood is missing. Install Blood 0.0.23 from https://github.com/anomalyco/blood/releases or use a Lookout archive, which needs no compilers.'
  fi
}

if (( $(id -u) == 0 )); then echo 'Run this as yourself, without sudo.' >&2; exit 1; fi
[[ $(uname -m) == arm64 ]] || problem 'Lookout needs a Mac with Apple silicon.'
version=$(sw_vers -productVersion)
(( ${version%%.*} >= 15 )) || problem "Lookout needs macOS 15 or later. This Mac has $version."
launchctl print "$domain" >/dev/null 2>&1 || problem 'Log in at the desktop of this Mac first. Lookout runs as login jobs.'
if [[ $worker ]] && ! wanted local.t3-worker-monitor 'Worker monitor'; then worker=''; fi
if [[ $menu ]] && ! wanted local.lookout.menu 'Menu bar icon'; then menu=''; fi
if [[ $disk ]] && ! wanted local.lookout.disk 'Disk monitor and Lookout.app'; then disk=''; fi
if [[ ! $worker$menu$disk ]]; then stop_on_problems 'Nothing was changed.'; exit; fi

for dir in ${worker:+t3-worker-monitor} ${menu:+lookout-menu} ${disk:+lookout lookout-app}; do
  [[ ! -L "$state/$dir" ]] || problem "$state/$dir is a link. Lookout needs a real folder there."
done
if [[ $menu ]]; then check_menu; fi
if [[ $disk ]]; then check_app; unclaimed lookout "$bin/lookout"; fi
if [[ $packaged ]]; then check_archive; check_monitors; else check_tools; fi
if [[ $worker && ! -f "$HOME/.t3/userdata/statev2.sqlite" ]]; then
  echo 'Note: T3 Code has no data on this Mac yet. Worker reports begin after T3 Code runs.'
fi
stop_on_problems 'Nothing was changed.'
if [[ $dry ]]; then
  later=
  if [[ ! $packaged ]]; then
    if [[ $disk ]] && exists "$bin/lookout-disk"; then later="$bin/lookout-disk"; fi
    if [[ $worker && ! -f "$state/t3-worker-monitor/disabled.plist" ]] && exists "$bin/t3-worker-monitor"; then
      later="${later:+$later and }$bin/t3-worker-monitor"
    fi
  fi
  if [[ $later ]]; then
    echo "Not checked yet: $later already exists. Setup compares it with the new build and stops before installing anything if it differs."
    echo 'No other problems found. This check changed nothing.'
  else
    echo 'Ready. This check changed nothing.'
  fi
  exit
fi

step() { # step NAME COMMAND...
  local name=$1; shift
  echo "$name..."
  "$@" || {
    echo "Stopped at: $name. Finished parts stay installed. Fix the message above, then run ./install.sh $choice again." >&2
    exit 1
  }
}
build() { (cd "$1" && "$blood" build -o "$2"); }
if [[ ! $packaged ]]; then
  if [[ $worker ]]; then step 'Building the worker monitor' build worker-monitor monitor; fi
  if [[ $disk ]]; then step 'Building the disk monitor' build disk-monitor lookout-disk; fi
  check_monitors
  stop_on_problems 'Nothing was installed.'
fi
if [[ $worker ]]; then step 'Starting the worker monitor' ./worker-monitor/service.sh start local; fi
if [[ $menu ]]; then step 'Starting the menu bar icon' ./menu-bar/service.sh start; fi
if [[ $disk ]]; then
  step 'Installing Lookout.app' ./disk-app/install.sh
  step 'Starting the disk monitor' ./service.sh start
fi
echo 'Lookout is set up. Keep this folder. To stop a part, run its script here:'
if [[ $worker ]]; then echo '  ./worker-monitor/service.sh stop'; fi
if [[ $menu ]]; then echo '  ./menu-bar/service.sh stop'; fi
if [[ $disk ]]; then
  echo '  ./service.sh stop'
  echo "To read the report, run: $bin/lookout"
fi
