#!/bin/bash
# Builds and runs the menu icon as its own login job. Other Lookout jobs are independent.
set -euo pipefail
umask 077
export PATH=/usr/bin:/bin
case "$HOME/" in
  /|//*|*//*|*/./*|*/../*) echo 'Invalid HOME' >&2; exit 1 ;;
  /*) [[ -d "$HOME" && ! -L "$HOME" ]] || { echo 'Invalid HOME' >&2; exit 1; } ;;
  *) echo 'Invalid HOME' >&2; exit 1 ;;
esac
usage='Usage: service.sh start | status | stop'
if (( $# != 1 )); then echo "$usage" >&2; exit 2; fi
cd "$(dirname "$0")"
label=local.lookout.menu
job=gui/$(id -u)/$label
state="$HOME/.local/state/lookout-menu"
app="$HOME/.local/bin/lookout-menu"
plist="$HOME/Library/LaunchAgents/$label.plist"

fail() { echo "$1" >&2; exit 1; }
own_file() { [[ -f "$1" && ! -L "$1" && -O "$1" && $(stat -f %l "$1") == 1 ]]; }
digest() { shasum -a 256 < "$1"; }

# Sets info and succeeds when the job is loaded. Refuses a job that runs another program.
loaded() {
  info=$(launchctl print "$job" 2>/dev/null) || {
    [[ $? == 113 ]] && return 1
    fail "Cannot inspect $label."
  }
  grep -Fqx $'\t'"program = $app" <<< "$info" || fail "Job $label runs a different program."
}
running() { grep -q $'^\tpid = ' <<< "$info"; }
check_plist() {
  [[ -e "$plist" || -L "$plist" ]] || return 0
  own_file "$plist" &&
    [[ $(plutil -extract Label raw -o - "$plist" 2>/dev/null) == "$label" ]] &&
    ! plutil -type Program "$plist" >/dev/null 2>&1 &&
    [[ $(plutil -extract ProgramArguments raw -o - "$plist" 2>/dev/null) == 1 ]] &&
    [[ $(plutil -extract ProgramArguments.0 raw -o - "$plist" 2>/dev/null) == "$app" ]] ||
    fail "Unexpected file at $plist"
}

case $1 in
  status)
    if ! loaded; then echo 'Lookout menu: stopped'; exit 1; fi
    if running; then echo 'Lookout menu: running'; else echo 'Lookout menu: loaded, not running'; fi
    exit ;;
  stop)
    check_plist
    if loaded; then
      launchctl bootout "$job" || true
      for (( n = 0; n < 50; n++ )); do
        loaded || break
        sleep 0.2
      done
      if loaded; then fail 'The menu job did not stop.'; fi
    fi
    rm -f "$plist"
    echo 'Lookout menu: stopped'
    exit ;;
  start) ;;
  *) echo "$usage" >&2; exit 2 ;;
esac

check_plist
if loaded; then
  if running; then
    echo 'Lookout menu: already running. Stop it first to install a new build.'
  else
    launchctl kickstart "$job"
    echo 'Lookout menu: started'
  fi
  exit
fi

[[ ! -L "$state" ]] || fail "Unexpected link at $state"
mkdir -p "$state" "${app%/*}" "${plist%/*}"
[[ -O "$state" ]] || fail "Unexpected owner of $state"
chmod 700 "$state"
tmp=$(mktemp -d "$state/build.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
# An archive from package.sh holds the built program in place of the sources.
if [[ -f lookout-menu && ! -f main.swift ]]; then
  cp lookout-menu "$tmp/lookout-menu"
else
  /usr/bin/swiftc -O -warnings-as-errors Status.swift main.swift -o "$tmp/lookout-menu"
fi
chmod 700 "$tmp/lookout-menu"

# Replace only a binary that this script installed, or one identical to this build.
if [[ -e "$app" || -L "$app" ]]; then
  own_file "$app" || fail "Unexpected installation target $app"
  cmp -s "$tmp/lookout-menu" "$app" ||
    { own_file "$state/installed.sha256" && [[ $(digest "$app") == "$(cat "$state/installed.sha256")" ]]; } ||
    fail "Refusing to overwrite $app"
fi

job_file="$tmp/job.plist"
plutil -create xml1 "$job_file"
plutil -insert Label -string "$label" "$job_file"
plutil -insert ProgramArguments -array "$job_file"
plutil -insert ProgramArguments.0 -string "$app" "$job_file"
plutil -insert RunAtLoad -bool true "$job_file"
plutil -insert LimitLoadToSessionType -string Aqua "$job_file"
plutil -insert ProcessType -string Interactive "$job_file"
# A crash restarts the icon. A clean Quit leaves it closed until the next login or start.
plutil -insert KeepAlive -dictionary "$job_file"
plutil -insert KeepAlive.SuccessfulExit -bool false "$job_file"
plutil -insert Umask -integer 63 "$job_file"
plutil -lint -s "$job_file"

digest "$tmp/lookout-menu" > "$tmp/installed.sha256"
mv -f "$tmp/lookout-menu" "$app"
mv -f "$tmp/installed.sha256" "$state/installed.sha256"
mv -f "$job_file" "$plist"
if ! launchctl bootstrap "${job%/*}" "$plist"; then
  rm -f "$plist"
  exit 1
fi
echo 'Lookout menu: started'
