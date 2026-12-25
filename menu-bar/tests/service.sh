#!/bin/bash
# Exercise menu-bar/service.sh with a fake launchctl, a fake compiler and a new HOME for each case.
# The sandbox blocks the real home, the real launchctl, app launches and the network.
set -euo pipefail
source=$(cd "$(dirname "$0")/.." && pwd -P)
service=${LOOKOUT_MENU_SERVICE:-$source/service.sh}
label=local.lookout.menu
realhome=$HOME
testroot=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$testroot"' EXIT
[[ -f $service ]] || { echo "Missing $service" >&2; exit 2; }

cat > "$testroot/profile" <<PROFILE
(version 1)(allow default)(deny network*)
(deny process-exec (literal "/bin/launchctl") (literal "/usr/bin/open") (literal "/usr/bin/osascript") (literal "/usr/bin/swiftc"))
(deny file-read* (subpath "$realhome"))
(deny file-write*)(allow file-write* (subpath "$testroot") (literal "/dev/null"))
PROFILE
/usr/bin/sandbox-exec -f "$testroot/profile" /usr/bin/true || {
  echo 'Menu service checks require a working sandbox-exec.' >&2
  exit 1
}
passed=0 failed=0
check() { # check LABEL COMMAND...
  local name=$1; shift
  if "$@" >/dev/null 2>&1; then passed=$((passed + 1)); else failed=$((failed + 1)); echo "FAIL: $name" >&2; fi
}
service() { (cd "$HOME" && /usr/bin/sandbox-exec -f "$testroot/profile" "$HOME/src/service.sh" "$@"); }
refused() { if "$@"; then return 1; fi; }
absent() { [[ ! -e $1 && ! -L $1 ]]; }
value() { plutil -extract "$1" raw -o - "$plist"; }
others() { (cd "$HOME/Library/LaunchAgents" && shasum -a 256 local.lookout.disk.plist local.t3-worker-monitor.plist); }
only_menu() { [[ -s "$HOME/launchd.log" ]] && ! grep -v -F "$label" "$HOME/launchd.log"; }

case_home() {
  export HOME="$testroot/$1"
  agents="$HOME/Library/LaunchAgents" plist="$HOME/Library/LaunchAgents/$label.plist" app="$HOME/.local/bin/lookout-menu"
  mkdir -p "$HOME/src" "$agents" "$HOME/.local/bin"
  sed -E "s@(/bin/)?launchctl@$HOME/launchd@g; s@(/usr/bin/)?swiftc@$HOME/compiler@g" "$service" > "$HOME/src/service.sh"
  echo one > "$HOME/version"
  cat > "$HOME/compiler" <<'SH'
#!/bin/bash
[[ ! -e "$HOME/no-build" ]] || exit 1
{ echo '#!/bin/bash'; echo "# $(cat "$HOME/version")"; } > "${!#}"
SH
  # The file "loaded" holds the program of the job. "pid" marks a live process. "lag" delays an unload.
  cat > "$HOME/launchd" <<'SH'
#!/bin/bash
echo "$*" >> "$HOME/launchd.log"
if [[ -e "$HOME/lag" && $1 == print ]]; then
  n=$(($(cat "$HOME/lag") - 1)); echo "$n" > "$HOME/lag"
  (( n > 0 )) || rm "$HOME/lag" "$HOME/loaded"
fi
case $1 in
  print)
    [[ ! -e "$HOME/print-error" ]] || exit 5
    [[ -e "$HOME/loaded" ]] || exit 113
    printf '%s = {\n\tprogram = %s\n' "$2" "$(cat "$HOME/loaded")"
    [[ ! -e "$HOME/pid" ]] || printf '\tpid = 42\n'
    echo '}' ;;
  bootstrap)
    [[ ! -e "$HOME/broken" && ! -e "$HOME/loaded" ]] || exit 5
    plutil -extract ProgramArguments.0 raw -o "$HOME/loaded" "$3" && touch "$HOME/pid" ;;
  kickstart) [[ -e "$HOME/loaded" ]] || exit 113; touch "$HOME/pid" ;;
  bootout)
    [[ ! -e "$HOME/stuck" && -e "$HOME/loaded" ]] || exit 5
    rm -f "$HOME/pid"
    if [[ -e "$HOME/slow" ]]; then mv "$HOME/slow" "$HOME/lag"; else rm "$HOME/loaded"; fi ;;
  *) exit 64 ;;
esac
SH
  chmod 700 "$HOME/launchd" "$HOME/compiler" "$HOME/src/service.sh"
  echo disk > "$agents/local.lookout.disk.plist"
  echo worker > "$agents/local.t3-worker-monitor.plist"
  before=$(others)
}
says() { local want=$1; shift; "$@" > "$HOME/out" 2>&1 || true; grep -F -- "$want" "$HOME/out"; }
calls() { grep -c "^$1 " "$HOME/launchd.log"; }

case_home lifecycle
check 'status: a missing job fails' refused service status
check 'start: a fresh install succeeds' service start
check 'start: the job is loaded' test -e "$HOME/loaded"
check 'start: the label is correct' test "$(value Label 2>/dev/null)" = "$label"
check 'start: the job runs at login' test "$(value RunAtLoad 2>/dev/null)" = true
check 'start: a clean Quit stays closed' test "$(value KeepAlive.SuccessfulExit 2>/dev/null)" = false
check 'start: the job runs the installed app' test "$(value ProgramArguments.0 2>/dev/null)" = "$app" -a -x "$app"
check 'start: the app is private' test "$(stat -f %Lp "$app" 2>/dev/null)" = 700
check 'start: launchd uses the login domain' grep -Fx "bootstrap gui/$(id -u) $plist" "$HOME/launchd.log"
check 'start: no build files remain' test -z "$(find "$HOME/.local/state/lookout-menu" -name 'build.*')"
check 'status: a live job is running' says 'menu: running' service status
saved=$(shasum "$plist" "$app" 2>/dev/null || true)
echo two > "$HOME/version"
check 'start: a second start succeeds' service start
check 'start: the second start loads no second job' test "$(calls bootstrap)" = 1
check 'start: the second start changes no file' test "$(shasum "$plist" "$app" 2>/dev/null)" = "$saved"
rm -f "$HOME/pid"
check 'status: a closed icon is not running' says 'not running' service status
check 'start: a closed icon opens again' service start
check 'start: the closed icon is live' test -e "$HOME/pid"
echo 3 > "$HOME/slow"
check 'stop: a slow unload succeeds' service stop
check 'stop: the job is unloaded' absent "$HOME/loaded"
check 'stop: the plist is gone' absent "$plist"
check 'stop: a second stop succeeds' service stop
check 'start: a new build replaces the old build' service start
check 'start: the new build is installed' grep -F two "$app"
rm -f "$HOME/loaded" "$HOME/pid"
check 'stop: an unloaded job can stop' service stop
check 'stop: the plist of an unloaded job is gone' absent "$plist"
check 'all commands: launchd sees only the menu job' only_menu
check 'all commands: the other jobs keep their plists' test "$(others)" = "$before"

case_home failures
touch "$HOME/no-build"
check 'start: a build failure is reported' refused service start
check 'start: a build failure installs nothing' absent "$app"
rm "$HOME/no-build"; touch "$HOME/broken"
check 'start: a launchd failure is reported' refused service start
check 'start: a launchd failure leaves no plist' absent "$plist"
rm "$HOME/broken"
check 'start: it recovers after a launchd failure' service start
touch "$HOME/print-error"
check 'stop: a lookup error is not an unloaded job' refused service stop
check 'stop: a lookup error keeps the plist' test -f "$plist"
rm "$HOME/print-error"
plutil -insert Program -string "$HOME/other" "$plist"
check 'stop: a different Program takes precedence over arguments' refused service stop
check 'stop: a different Program stays loaded' test -e "$HOME/loaded"
plutil -remove Program "$plist"
plutil -insert ProgramArguments.1 -string extra "$plist"
check 'stop: another job with extra arguments is left alone' refused service stop
plutil -remove ProgramArguments.1 "$plist"
touch "$HOME/stuck"
check 'stop: a job that cannot stop is reported' refused service stop
check 'stop: a failed stop keeps the plist' test -f "$plist"

case_home foreign
echo "$HOME/other" > "$HOME/loaded"
for command in start status stop; do check "$command: a job with another program is refused" refused service "$command"; done
check 'a job with another program stays loaded' test "$(cat "$HOME/loaded")" = "$HOME/other"
rm "$HOME/loaded"
echo keep > "$app"
check 'start: an unknown binary is refused' refused service start
check 'start: the unknown binary is unchanged' grep -Fx keep "$app"
rm "$app"
echo keep > "$HOME/target"
for path in "$plist" "$app"; do
  ln -sf "$HOME/target" "$path"
  check "start: a link at ${path##*/} is refused" refused service start
  check "start: the target of ${path##*/} is unchanged" grep -Fx keep "$HOME/target"
  rm -f "$path"
done
echo keep > "$plist"
for command in start stop; do check "$command: an unknown plist is refused" refused service "$command"; done
check 'the unknown plist is unchanged' grep -Fx keep "$plist"
check 'refused files load no job' absent "$HOME/loaded"

case_home arguments
check 'no argument is refused' refused service
check 'an unknown command is refused' refused service restart
for command in start status stop; do check "$command: an extra argument is refused" refused service "$command" extra; done
check 'bad arguments never reach launchd' absent "$HOME/launchd.log"

echo "Menu service checks: $passed passed, $failed failed"
[[ $failed == 0 ]]
