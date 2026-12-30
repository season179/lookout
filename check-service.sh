#!/bin/bash
# Exercise real locking, state replacement and readout with isolated home and probes.
# Usage: check-service.sh [basics|regressions|cleanup|orbstack|docker]. Without an argument, all parts run.
# The regressions include the Docker part.
set -euo pipefail
cd "$(dirname "$0")"
part=${1:-all}
case $part in all|basics|regressions|cleanup|orbstack|docker) ;; *) echo 'use basics, regressions, cleanup, orbstack or docker' >&2; exit 2 ;; esac
root=$PWD
realhome=$HOME
testroot=$(cd "$(mktemp -d)" && pwd -P)
server=
trap '[[ -z $server ]] || kill "$server" 2>/dev/null; rm -rf "$testroot"' EXIT

if [[ $part == all || $part == basics ]]; then
export HOME="$testroot"
# HOME is isolated, so the script finds only this fake app.
cp lookout "$HOME/lookout"
cd "$HOME"
mkdir -p Applications/Lookout.app/Contents/MacOS
cat > Applications/Lookout.app/Contents/MacOS/Lookout <<'SH'
#!/bin/bash
echo "$*" >> "$HOME/notifications"
SH
chmod +x Applications/Lookout.app/Contents/MacOS/Lookout
cat > lookout-disk <<'SH'
#!/bin/bash
set -eu
[[ $1 == --sample ]]
if [[ -f fail ]]; then exit 5; fi
if [[ -f alert ]]; then
  echo '{"now":1234,"scanned":1234,"free":0,"level":"critical","alerts":["pressure","growth"],"items":[]}'
  exit
fi
printf '{"now":%s,"scanned":%s,"free":400000000000,"level":"ok","alerts":[],"items":[]}' "$(date +%s)" "$(date +%s)"
SH
chmod 700 lookout-disk
./lookout scan
state=.local/state/lookout
file="$state/latest.json"
./lookout --json | jq -e '.workers_stale and (.disk_stale|not) and .disk.events==[]' >/dev/null
jq '.events=[{now:1234,alerts:["test"]}]' "$file" > saved
cp saved "$file"
./lookout scan
./lookout alerts | grep test >/dev/null
[[ ! -f notifications ]]
jq '.events=[range(0;50) | {now:.,alerts:["test"]}]' "$file" > saved
cp saved "$file"
touch alert
./lookout scan
[[ $(cat notifications) == "--notify $(jq -r '.events[-1].id' "$file")" ]]
jq -e '(.events|length)==50 and .events[0].now==1 and .events[-1].alerts==["pressure","growth"]' "$file" >/dev/null
cp "$file" saved
touch fail
if ./lookout scan; then exit 1; else [[ $? == 5 ]]; fi
cmp "$file" saved
(
  exec 8>>"$state/lock"
  /usr/bin/lockf -s -t 0 8
  if ./lookout scan 2>/dev/null; then exit 1; else [[ $? == 75 ]]; fi
)
cmp "$file" saved
mkdir -p .local/state/t3-worker-monitor
for invalid in '[] []' '[{}]' '[' ''; do
  echo "$invalid" > .local/state/t3-worker-monitor/latest.json
  ./lookout --json 2>/dev/null | jq -e '.workers==null and .disk.level=="critical"' >/dev/null
done
printf '[{"code":"quiet","name":"example","advice":"Inspect"}]' > .local/state/t3-worker-monitor/latest.json
./lookout alerts | grep quiet >/dev/null
cat saved saved > "$file"
./lookout --json | jq -e '.disk==null and .workers[0].code=="quiet"' >/dev/null
echo '{' > "$file"
./lookout status 2>/dev/null | grep 'Disk unavailable' >/dev/null
./lookout alerts 2>/dev/null | grep quiet >/dev/null
mv "$file" malformed
ln -s saved "$file"
if ./lookout scan; then exit 1; else [[ $? == 1 ]]; fi
echo 'Service checks passed'
fi
[[ $part != basics ]] || exit 0

# Regressions. Each case has its own home. The sandbox blocks the real home, launchd,
# notifications, Docker, Clove, the network and all writes outside the test directory.
cat > "$testroot/profile" <<EOF
(version 1)(allow default)(deny network*)
(deny process-exec (literal "/bin/launchctl") (literal "/usr/bin/osascript")
  (subpath "/usr/local") (subpath "/opt/homebrew") (subpath "/Applications"))
(allow network-outbound (literal "$testroot/d/.orbstack/run/docker.sock")
  (literal "$testroot/d/moved/run/docker.sock") (literal "$testroot/d/moved/docker.sock") (literal "$testroot/d/moved"))
(deny file-read* (subpath "$realhome"))
(deny file-write*)(allow file-write* (subpath "$testroot") (literal "/dev/null"))
EOF
failed=0 passed=0
check() { # check LABEL COMMAND...
  local label=$1; shift
  if "$@" >/dev/null 2>&1; then passed=$((passed + 1)); else failed=$((failed + 1)); echo "FAIL: $label" >&2; fi
}
box() { (cd "$HOME" && /usr/bin/sandbox-exec -f "$testroot/profile" "$@"); }
refused() { if box "$@"; then return 1; fi; }
mode() { [[ $(stat -f %Lp "$2") == "$1" ]]; }
absent() { [[ ! -e $1 && ! -L $1 ]]; }
has() { grep -F -- "$1" "$2"; }

# A new home with the real scripts and a fake app. Only launchctl is redirected.
case_home() {
  export HOME="$testroot/$1"
  mkdir -p "$HOME/src/disk-monitor"
  cp "$root/lookout" "$HOME/src/lookout"
  app="$HOME/Applications/Lookout.app/Contents/MacOS/Lookout"
  mkdir -p "${app%/*}"
  sed -E "s@(/bin/)?launchctl@$HOME/launchd@g" "$root/service.sh" > "$HOME/src/service.sh"
  cat > "$app" <<'SH'
#!/bin/bash
case $1 in
  --recent)
    echo "$*" >> "$HOME/recent.log"
    if [[ -e "$HOME/recent-hangs" ]]; then trap '' TERM; while :; do sleep 1; done; fi
    cat "$HOME/recent" 2>/dev/null ;;
  --notify)
    # The event must already be saved when the app is asked to show it.
    jq -r --arg id "$2" '.events[] | select(.id == $id) | .alerts | join(" ")' \
      "$HOME/.local/state/lookout/latest.json" >> "$HOME/notifications"
    [[ ! -e "$HOME/notify-fails" ]] ;;
  --cleanup-scan)
    # Lock descriptor 9 must be closed here.
    [[ -e /dev/fd/9 ]] && lock=held || lock=free
    echo "$PWD $# $lock $(jq .now "$HOME/.local/state/lookout/latest.json") $(grep -c . "$HOME/notifications" 2>/dev/null)" >> "$HOME/cleanup.log"
    if [[ -e "$HOME/cleanup-hangs" ]]; then trap '' TERM; for (( n = 0; n < 20; n++ )); do sleep 1; done; fi
    [[ ! -e "$HOME/cleanup-fails" ]] || exit 1
    cp "$HOME/cleanup" "$HOME/.local/state/lookout/cleanup.json" ;;
  --orbstack-check)
    # The scan has finished its own work and released its own lock.
    [[ -e /dev/fd/9 ]] && fd=open || fd=closed
    exec 8>>"$HOME/.local/state/lookout/lock"
    /usr/bin/lockf -s -t 0 8 && lock=free || lock=held
    echo "$PWD $# $fd $lock $(jq .now "$HOME/.local/state/lookout/latest.json") $(grep -c . "$HOME/cleanup.log" 2>/dev/null)" >> "$HOME/orbstack.log"
    if [[ -e "$HOME/orbstack-hangs" ]]; then trap '' TERM; for (( n = 0; n < 20; n++ )); do sleep 1; done; fi
    [[ ! -e "$HOME/orbstack-fails" ]] ;;
  --orbstack)
    printf '%s\n' "$PWD" "$@" > "$HOME/orbstack.args"
    exit 3 ;;
  *) exit 64 ;;
esac
SH
  cat > "$HOME/launchd" <<'SH'
#!/bin/bash
echo "$*" >> "$HOME/launchd.log"
case $1 in
  print) [[ -e "$HOME/loaded" ]] || exit 113 ;;
  bootstrap) [[ ! -e "$HOME/loaded" && -f $3 ]] || exit 5; touch "$HOME/loaded" ;;
  bootout)
    [[ ! -e "$HOME/stuck" ]] || exit 5
    [[ -e "$HOME/loaded" ]] || { echo 'Boot-out failed: 3: No such process' >&2; exit 3; }
    rm "$HOME/loaded" ;;
  *) exit 64 ;;
esac
SH
  cat > "$HOME/src/disk-monitor/lookout-disk" <<'SH'
#!/bin/bash
cat "$HOME/sample"
SH
  chmod 700 "$app" "$HOME/launchd" "$HOME/src/lookout" "$HOME/src/service.sh" "$HOME/src/disk-monitor/lookout-disk"
  sample 400000000000 ok '[]'
  state="$HOME/.local/state/lookout"
  file="$state/latest.json"
  bin="$HOME/.local/bin"
  plist="$HOME/Library/LaunchAgents/local.lookout.disk.plist"
}
sample() { # sample FREE LEVEL ALERTS
  local now; now=$(date +%s)
  printf '{"now":%s,"scanned":%s,"free":%s,"level":"%s","alerts":%s,"items":[]}' "$now" "$now" "$1" "$2" "$3" > "$HOME/sample"
}
lookout() { box "$HOME/src/lookout" "$@"; }
service() { box "$HOME/src/service.sh" "$@"; }
event() { jq -e ".events[-1] | $1" "$file"; }

# Worktree cleanup.
if [[ $part == all || $part == cleanup ]]; then
row() { # row NAME SECONDS PENDING FAILURES SNOOZED
  jq -nc --arg name "$1" --argjson seconds "$2" --argjson pending "$3" --argjson failures "$4" --argjson snoozed "$5" '
    {id:$name,$seconds,$failures,snoozedUntil:$snoozed,observation:{id:$name,repo:"repo",$name,path:"/w/\($name)",detail:"why",
      activity:"likely",$pending,failed:false,holders:[{pid:42,app:"Editor",reference:"cwd"}]}}'
}
report() { # report AGE COMPLETE ROW...
  local age=$1 complete=$2; shift 2
  printf '%s\n' "$@" | jq -cs --argjson age "$age" --argjson complete "$complete" \
    '{now:(now|floor - $age),$complete,incidents:.,visibleCount:0}'
}
readout() { lookout "$1" > "$HOME/readout" 2>/dev/null; }
json() { readout --json && jq -e "$1" "$HOME/readout"; }
calls() { [[ $(cat "$HOME/cleanup.log" 2>/dev/null | wc -l | tr -d ' ') == "$1" ]]; }

case_home cleanup
check 'cleanup: a scan without Clove succeeds' lookout scan
check 'cleanup: nothing is asked without Clove' absent "$HOME/cleanup.log"
check 'cleanup: Clove state is not created' absent "$HOME/.clove"
check 'cleanup: no report is not an error' json '.cleanup==null and .cleanup_stale and .disk!=null'
check 'cleanup: no report is reported as unavailable' readout cleanup
check 'cleanup: the text says unavailable' has 'Worktree check unavailable' "$HOME/readout"
mkdir "$HOME/target"; ln -s "$HOME/target" "$HOME/.clove"
check 'cleanup: a scan with linked Clove state succeeds' lookout scan
check 'cleanup: linked Clove state is not checked' absent "$HOME/cleanup.log"
rm "$HOME/.clove"; mkdir "$HOME/.clove"
report 0 true "$(row waiting 1800 true 0 0)" "$(row early 1799 true 0 0)" "$(row once 7200 false 1 0)" \
  "$(row twice 7200 false 2 0)" "$(row later 7200 true 0 99999999999)" > "$HOME/cleanup"
sample 150000000000 warning '["pressure"]'
check 'cleanup: a scan with Clove succeeds' lookout scan
check 'cleanup: the app is asked once, last, from home, without the lock' \
  test "$(cat "$HOME/cleanup.log")" = "$HOME 1 free $(jq .now "$file") 1"
# jq reads its own variables here.
# shellcheck disable=SC2016
check 'cleanup: --json carries the saved report' json '.cleanup.incidents|length==5'
check 'cleanup: a new report is current' json '.cleanup_stale==false and .disk_stale==false and .workers_stale'
check 'cleanup: the command works' readout cleanup
check 'cleanup: only waiting worktrees are counted' has 'Worktrees waiting for cleanup · 3' "$HOME/readout"
for text in '"waiting" · 30 min' '"twice"' '/w/waiting' '"Editor" (42)' ' · snoozed'; do
  check "cleanup: shows $text" has "$text" "$HOME/readout"
done
for text in early once STALE INCOMPLETE 'Disk ·' 'Workers'; do check "cleanup: hides $text" refused grep -q "$text" "$HOME/readout"; done
for command in status alerts; do
  check "cleanup: $command works" readout "$command"
  check "cleanup: $command lists waiting worktrees" has 'Worktrees waiting for cleanup · 3' "$HOME/readout"
done
check 'cleanup: disk works' readout disk
check 'cleanup: disk stays about the disk' refused grep -q Worktree "$HOME/readout"

saved="$state/cleanup.json"
cp "$saved" "$HOME/saved"
printf 'not json' > "$HOME/sample"
check 'cleanup: a failed disk scan fails' refused "$HOME/src/lookout" scan
check 'cleanup: a failed disk scan does not check worktrees' calls 1
sample 400000000000 ok '[]'
touch "$HOME/cleanup-fails"
check 'cleanup: a failed check does not fail the scan' lookout scan
check 'cleanup: the failed check was attempted' calls 2
check 'cleanup: a failed check keeps the old report' cmp "$HOME/saved" "$saved"
check 'cleanup: a failed check keeps the new disk report' jq -e '.free==400000000000 and (.events|length)==1' "$file"
rm "$HOME/cleanup-fails"
# The time limit is shortened only in this copy.
sed -i '' 's/timeout -k 1 25 /timeout -k 1 1 /' "$HOME/src/lookout"
check 'cleanup: the limit was shortened for this test' refused cmp "$root/lookout" "$HOME/src/lookout"
touch "$HOME/cleanup-hangs"
SECONDS=0
# The outer limit ends this test if the command has none.
limited() { (cd "$HOME" && timeout -k 1 10 /usr/bin/sandbox-exec -f "$testroot/profile" "$HOME/src/lookout" scan); }
check 'cleanup: a hung check does not fail the scan' limited
check 'cleanup: a hung check is stopped' test "$SECONDS" -lt 8
rm "$HOME/cleanup-hangs"
check 'cleanup: the next scan is not locked out' lookout scan
mv "$HOME/.clove" "$HOME/removed"
report 0 true > "$HOME/cleanup"
check 'cleanup: a scan after Clove removal succeeds' lookout scan
check 'cleanup: a previous report is cleared' json '.cleanup.incidents==[]'
mv "$HOME/removed" "$HOME/.clove"
rm "$app"
check 'cleanup: a missing app does not fail the scan' lookout scan

report 700 false "$(row waiting 1800 true 0 0)" > "$saved"
check 'cleanup: an old partial report is readable' readout cleanup
check 'cleanup: an old partial report is marked' has 'cleanup · 1 · STALE · INCOMPLETE' "$HOME/readout"
report -3600 true > "$saved"
check 'cleanup: a report from the future is stale' json '.cleanup!=null and .cleanup_stale'
report 0 true > "$saved"
check 'cleanup: an empty report is readable' readout cleanup
check 'cleanup: an empty report counts zero' has 'Worktrees waiting for cleanup · 0' "$HOME/readout"
check 'cleanup: status with an empty report works' readout status
check 'cleanup: status does not mention an empty report' refused grep -q Worktrees "$HOME/readout"
report 0 true "$(row $'x\033[31m\ny' 1800 true 0 0)" > "$saved"
check 'cleanup: a hostile name is readable' readout cleanup
check 'cleanup: a name cannot control the terminal' refused grep -q $'\033' "$HOME/readout"
for damage in '.now="x"' '.complete=1' '.incidents={}' '.incidents[0].seconds=null' '.incidents[0].observation=1' \
  '.incidents[0].observation.holders[0].app=1' 'del(.incidents[0].observation.path)' '.,.' 'empty'; do
  jq -c "$damage" "$HOME/saved" > "$saved"
  check "cleanup: $damage does not hide the disk" json '.cleanup==null and .cleanup_stale and .disk!=null'
  check "cleanup: status works after $damage" readout status
done
rm "$saved"; ln -s "$HOME/saved" "$saved"
check 'cleanup: a linked report is not read' json '.cleanup==null and .disk!=null'
rm "$saved"; (cat "$HOME/saved"; head -c 4200000 /dev/zero | tr '\0' ' ') > "$saved"
check 'cleanup: an oversized report is not read' json '.cleanup==null and .disk!=null'
cp "$HOME/saved" "$saved"; echo '{' > "$file"
check 'cleanup: a damaged disk report does not hide worktrees' json '.disk==null and (.cleanup.incidents|length)==5'
fi
if [[ $part == cleanup ]]; then
  echo "Cleanup checks: $passed passed, $failed failed"
  [[ $failed == 0 ]]
  exit
fi

# OrbStack cleanup. disk-app/verify.sh tests the app itself. This tests how the command and the scan use it.
if [[ $part == all || $part == orbstack ]]; then
case_home orbstack
calls() { [[ $(cat "$HOME/orbstack.log" 2>/dev/null | wc -l | tr -d ' ') == "$1" ]]; }
mkdir "$HOME/.clove"
report='{"now":1,"complete":true,"incidents":[],"visibleCount":0}'
echo "$report" > "$HOME/cleanup"
check 'orbstack: a scan without a setting succeeds' lookout scan
check 'orbstack: without a setting the app is not asked' calls 0
echo '{}' > "$state/orbstack-policy.json"
check 'orbstack: a scan with a setting succeeds' lookout scan
check 'orbstack: the app is asked once, last, from home, without any scan lock' \
  test "$(cat "$HOME/orbstack.log")" = "$HOME 1 closed free $(jq .now "$file") 2"
touch "$HOME/orbstack-fails"
check 'orbstack: a failed check does not fail the scan' lookout scan
check 'orbstack: the failed check was attempted' calls 2
rm "$HOME/orbstack-fails"
touch "$HOME/cleanup-fails"
check 'orbstack: a failed worktree check does not fail the scan' lookout scan
check 'orbstack: a failed worktree check does not stop this check' calls 3
printf 'not json' > "$HOME/sample"
check 'orbstack: a failed disk scan fails' refused "$HOME/src/lookout" scan
check 'orbstack: a failed disk scan does not ask the app' calls 3
sample 400000000000 ok '[]'
# The time limit is shortened only in this copy.
sed -i '' 's/timeout -k 1 75 /timeout -k 1 1 /' "$HOME/src/lookout"
check 'orbstack: the limit was shortened for this test' refused cmp "$root/lookout" "$HOME/src/lookout"
touch "$HOME/orbstack-hangs"
SECONDS=0
check 'orbstack: a hung check does not fail the scan' lookout scan
check 'orbstack: a hung check is stopped' test "$SECONDS" -lt 8
rm "$HOME/orbstack-hangs"
rm "$state/orbstack-policy.json"; ln -s /nowhere "$state/orbstack-policy.json"
check 'orbstack: a scan with a linked setting succeeds' lookout scan
check 'orbstack: the app decides about a linked setting' calls 5

code=0; lookout orbstack preview --json 'a b' >/dev/null 2>&1 || code=$?
check 'orbstack: the exit code of the app is kept' test "$code" = 3
check 'orbstack: the arguments are kept' test "$(cat "$HOME/orbstack.args")" = "$HOME
--orbstack
preview
--json
a b"
code=0; lookout orbstack >/dev/null 2>&1 || code=$?
check 'orbstack: no argument is no argument' test "$code:$(wc -l < "$HOME/orbstack.args" | tr -d ' ')" = 3:2
check 'orbstack: another command still takes no argument' refused "$HOME/src/lookout" status --json
rm "$HOME/orbstack.args"
mv "$app" "$HOME/elsewhere"; ln -s "$HOME/elsewhere" "$app"
check 'orbstack: a linked app is refused' refused "$HOME/src/lookout" orbstack preview
rm "$app"; mv "$HOME/elsewhere" "$app"
echo '{}' > "$HOME/policy"; ln -sfn "$HOME/policy" "$state/orbstack-policy.json"
before=$(cat "$HOME/orbstack.log" | wc -l | tr -d ' ')
for folder in Contents/MacOS Contents; do
  mv "$HOME/Applications/Lookout.app/$folder" "$HOME/elsewhere"; ln -s "$HOME/elsewhere" "$HOME/Applications/Lookout.app/$folder"
  check "orbstack: a linked $folder is refused" refused "$HOME/src/lookout" orbstack preview
  check "orbstack: a scan with a linked $folder succeeds" lookout scan
  check "orbstack: a scan does not run a linked $folder" calls "$before"
  rm "$HOME/Applications/Lookout.app/$folder"; mv "$HOME/elsewhere" "$HOME/Applications/Lookout.app/$folder"
done
mv "$HOME/Applications" "$HOME/elsewhere"; ln -s "$HOME/elsewhere" "$HOME/Applications"
check 'orbstack: a linked Applications folder is refused' refused "$HOME/src/lookout" orbstack preview
check 'orbstack: a scan with a linked Applications folder succeeds' lookout scan
check 'orbstack: a scan does not run an app in a linked Applications folder' calls "$before"
rm "$HOME/Applications"; mv "$HOME/elsewhere" "$HOME/Applications"
check 'orbstack: a scan with the real app succeeds' lookout scan
check 'orbstack: the real app runs again' calls $((before + 1))
rm -f "$HOME/orbstack.args"
rm "$app"
check 'orbstack: a missing app is refused' refused "$HOME/src/lookout" orbstack preview
check 'orbstack: a refused app does not run' absent "$HOME/orbstack.args"

# The command that was installed before this feature.
case_home orbstack-upgrade
mkdir -p "$HOME/src/disk-app" "$bin" "$state"
cp "$root/disk-app/upgrade-command.sh" "$HOME/src/disk-app/"
git -C "$root" show 70720c4:lookout > "$bin/lookout"
check 'orbstack: the previous command is replaced' box "$HOME/src/disk-app/upgrade-command.sh"
check 'orbstack: the new command is installed' cmp "$root/lookout" "$bin/lookout"
check 'orbstack: the new command is 0700' mode 700 "$bin/lookout"
echo '# local edit' >> "$bin/lookout"
check 'orbstack: a changed command is not replaced' refused "$HOME/src/disk-app/upgrade-command.sh"
fi
if [[ $part == orbstack ]]; then
  echo "OrbStack command checks: $passed passed, $failed failed"
  [[ $failed == 0 ]]
  exit
fi

if [[ $part != docker ]]; then
# Installation.
case_home fresh
check 'start: a fresh install succeeds' service start
check 'start: the job is loaded' test -e "$HOME/loaded"
for name in lookout lookout-disk; do check "start: $name is 0700" mode 700 "$bin/$name"; done
check 'start: the state directory is 0700' mode 700 "$state"
check 'stop: a loaded job stops' service stop
check 'stop: the job is unloaded' absent "$HOME/loaded"
check 'stop: the plist is gone' absent "$plist"
check 'stop: a second stop succeeds' service stop
check 'stop: the second stop keeps the disabled plist' test -s "$state/disabled.plist"
check 'start: it works again after stop' service start
rm -f "$HOME/loaded"
check 'stop: it works when the job is already unloaded' service stop
check 'stop: the plist of an unloaded job is gone' absent "$plist"
check 'start: it works after an unloaded stop' service start
touch "$HOME/stuck"
check 'stop: a job that cannot be stopped is reported' refused "$HOME/src/service.sh" stop

case_home no-app
rm "$app"
check 'start: it is refused without the app' refused "$HOME/src/service.sh" start
check 'start: a refusal without the app installs nothing' absent "$bin"
check 'start: a refusal without the app loads no job' absent "$HOME/loaded"
touch "$HOME/loaded"
check 'stop: it works without the app' service stop
mkdir "$app"
check 'start: a directory cannot stand in for the app executable' refused "$HOME/src/service.sh" start

# Upgrade of an installed command.
upgrade() { box "$HOME/src/disk-app/upgrade-command.sh" "$@"; }
unchanged() { # The command, its neighbours and the loaded job are as before.
  cmp "$bin/lookout" "$HOME/before" && [[ $(cat "$bin/lookout-disk") == engine && -e "$HOME/loaded" ]] &&
    absent "$HOME/launchd.log" && [[ $(find "$bin" -mindepth 1 | wc -l) -eq 2 ]]
}
upgrade_home() {
  case_home "$1"
  mkdir -p "$HOME/src/disk-app" "$bin" "$state"
  cp "$root/disk-app/upgrade-command.sh" "$HOME/src/disk-app/"
  git -C "$root" show ea05dae:lookout > "$bin/lookout"
  echo engine > "$bin/lookout-disk"
  chmod 700 "$bin/lookout" "$bin/lookout-disk"
  cp "$bin/lookout" "$HOME/before"
  touch "$HOME/loaded"
}
upgrade_home upgrade-reports
git -C "$root" show fc651e0:lookout > "$bin/lookout"
check 'upgrade: the command from before worktree cleanup is replaced' upgrade
cp "$root/lookout" "$HOME/before"
check 'upgrade: the newer command is also the only change' unchanged
upgrade_home upgrade
check 'upgrade: the previous command is replaced' upgrade
cp "$root/lookout" "$HOME/before"
check 'upgrade: only the command changes' unchanged
check 'upgrade: the command is 0700' mode 700 "$bin/lookout"
inode=$(stat -f %i "$bin/lookout")
chmod 600 "$bin/lookout"
check 'upgrade: a second run succeeds' upgrade
check 'upgrade: an unchanged command becomes executable' mode 700 "$bin/lookout"
check 'upgrade: a second run replaces nothing' test "$(stat -f %i "$bin/lookout")" = "$inode"
for problem in argument no-app modified hard-link busy; do
  upgrade_home "upgrade-$problem"
  extra=()
  case $problem in
    argument) extra=(extra) ;;
    no-app) rm "$app" ;;
    modified) echo '# local edit' >> "$bin/lookout"; cp "$bin/lookout" "$HOME/before" ;;
    hard-link) ln "$bin/lookout" "$HOME/second-link" ;;
    busy) exec 8>>"$state/lock"; /usr/bin/lockf -s -t 0 8 ;;
  esac
  check "upgrade: $problem is refused" refused "$HOME/src/disk-app/upgrade-command.sh" ${extra[@]+"${extra[@]}"}
  check "upgrade: $problem changes nothing" unchanged
  if [[ $problem == busy ]]; then exec 8>&-; check 'upgrade: it works after the scan ends' upgrade; fi
done
upgrade_home upgrade-link
mv "$bin/lookout" "$HOME/elsewhere"
ln -s "$HOME/elsewhere" "$bin/lookout"
check 'upgrade: a symlink is refused' refused "$HOME/src/disk-app/upgrade-command.sh"
check 'upgrade: a symlink and its target stay' test -L "$bin/lookout" -a "$(shasum < "$HOME/elsewhere")" = "$(shasum < "$HOME/before")"

# The disk binary is replaced only on request, and only when its digest is known. 2a64cce is the installed command.
disk_home() { # disk_home NAME INSTALLED_ENGINE
  upgrade_home "$1"
  git -C "$root" show 2a64cce:lookout > "$bin/lookout"
  cp "$bin/lookout" "$HOME/before"
  echo "$2" > "$bin/lookout-disk"
  known_disk=$(echo engine | shasum -a 256)
  sed -i '' "s/^old_disk=.*/old_disk=${known_disk%% *}/" "$HOME/src/disk-app/upgrade-command.sh"
}
new_disk() { cmp "$HOME/src/disk-monitor/lookout-disk" "$bin/lookout-disk"; }
kept() { # Both installed programs are as before, with nothing left over.
  cmp "$bin/lookout" "$HOME/before" && [[ $(cat "$bin/lookout-disk") == "$1" ]] && absent "$HOME/launchd.log" &&
    [[ $(find "$bin" -mindepth 1 | wc -l) -eq 2 ]]
}
disk_home upgrade-installed engine
check 'upgrade: the installed command is replaced' upgrade
cp "$root/lookout" "$HOME/before"
check 'upgrade: without the option the disk binary stays' unchanged
check 'upgrade: a current command does not stop a disk upgrade' upgrade --with-disk
check 'upgrade: the known disk binary is replaced' new_disk
disk_home upgrade-disk engine
check 'upgrade: both programs are replaced together' upgrade --with-disk
check 'upgrade: the new disk binary is installed' new_disk
check 'upgrade: the new command is installed' cmp "$root/lookout" "$bin/lookout"
for name in lookout lookout-disk; do check "upgrade: $name is 0700 after a disk upgrade" mode 700 "$bin/$name"; done
check 'upgrade: a disk upgrade leaves no other file and no job change' \
  test "$(find "$bin" -mindepth 1 | wc -l | tr -d ' ')" = 2 -a ! -e "$HOME/launchd.log" -a -e "$HOME/loaded"
inodes=$(stat -f %i "$bin/lookout" "$bin/lookout-disk")
chmod 600 "$bin/lookout-disk"
check 'upgrade: a second disk upgrade succeeds' upgrade --with-disk
check 'upgrade: a second disk upgrade replaces nothing' test "$(stat -f %i "$bin/lookout" "$bin/lookout-disk")" = "$inodes"
check 'upgrade: an unchanged disk binary becomes executable' mode 700 "$bin/lookout-disk"
for problem in unknown not-built hard-link symlink modified-command extra-argument busy; do
  disk_home "upgrade-disk-$problem" engine
  extra=(--with-disk) engine=engine
  case $problem in
    unknown) engine=other; echo other > "$bin/lookout-disk" ;;
    not-built) chmod 600 "$HOME/src/disk-monitor/lookout-disk" ;;
    hard-link) ln "$bin/lookout-disk" "$HOME/second-link" ;;
    symlink) mv "$bin/lookout-disk" "$HOME/elsewhere"; ln -s "$HOME/elsewhere" "$bin/lookout-disk" ;;
    modified-command) echo '# local edit' >> "$bin/lookout"; cp "$bin/lookout" "$HOME/before" ;;
    extra-argument) extra+=(extra) ;;
    busy) exec 8>>"$state/lock"; /usr/bin/lockf -s -t 0 8 ;;
  esac
  check "upgrade: a disk upgrade with $problem is refused" refused "$HOME/src/disk-app/upgrade-command.sh" "${extra[@]}"
  check "upgrade: a disk upgrade with $problem changes neither program" kept "$engine"
  if [[ $problem == busy ]]; then exec 8>&-; fi
done

# Matching executables with unsafe modes must become 0700, or the installer must refuse.
for old in 600 777; do
  case_home "mode-$old"
  mkdir -p "$bin"
  cp "$HOME/src/lookout" "$HOME/src/disk-monitor/lookout-disk" "$bin/"
  chmod "$old" "$bin/lookout" "$bin/lookout-disk"
  if service start >/dev/null 2>&1; then
    for name in lookout lookout-disk; do check "start: an existing 0$old $name becomes 0700" mode 700 "$bin/$name"; done
  else
    check "start: a refusal of 0$old files loads no job" absent "$HOME/loaded"
  fi
done

# Extra arguments.
case_home arguments
for command in scan status disk alerts cleanup fallbacks --json; do
  check "lookout $command: an extra argument is refused" refused "$HOME/src/lookout" "$command" extra
done
check 'lookout scan extra: nothing is saved' absent "$file"
for command in start status stop; do
  check "service.sh $command: an extra argument is refused" refused "$HOME/src/service.sh" "$command" extra
done
check 'service.sh with an extra argument: launchd is not called' absent "$HOME/launchd.log"

# A state directory that others can open must become private, or the scan must refuse.
for old in 755 777; do
  case_home "state-$old"
  mkdir -p "$state"
  chmod "$old" "$state"
  if lookout scan >/dev/null 2>&1; then
    check "scan: an existing 0$old state directory becomes 0700" mode 700 "$state"
    check 'scan: the report is 0600' mode 600 "$file"
  else
    check "scan: a refusal of a 0$old state directory saves nothing" absent "$file"
  fi
done

# Alert history.
case_home history
sample 150000000000 warning '["first alert"]'
check 'history: the first alert is saved' lookout scan
touch "$HOME/notify-fails"
sample 50000000000 critical '["second alert"]'
lookout scan >/dev/null 2>&1 || true
check 'history: the failed notification was attempted' has 'second alert' "$HOME/notifications"
check 'history: a failed notification keeps old and new alerts' \
  jq -e '[.events[].alerts[0]] == ["first alert","second alert"]' "$file"
rm "$HOME/notify-fails"
for events in '{}' '{"a":1}' '"text"' 5 true null; do
  jq --argjson events "$events" '.events = $events' "$file" > "$HOME/damaged"
  cp "$HOME/damaged" "$file"
  check "history: a scan recovers from events = $events" lookout scan
  check "history: the new alert is saved after events = $events" \
    jq -e '[.events[].alerts[0]] == ["second alert"]' "$file"
  lookout --json > "$HOME/readout" 2>/dev/null || true
  check "history: the report is readable after events = $events" jq -e '.disk != null' "$HOME/readout"
done

cp "$file" "$HOME/last-good"
cat "$HOME/last-good" "$HOME/last-good" > "$HOME/sample"
check 'history: duplicate engine output fails' refused "$HOME/src/lookout" scan
check 'history: duplicate output leaves previous report intact' cmp "$HOME/last-good" "$file"

# Event snapshots.
case_home snapshot
spike() { # spike NOW FREE ALERTS
  jq -nc --argjson now "$1" --argjson free "$2" --argjson alerts "$3" '{$now,scanned:$now,$free,level:"ok",$alerts,spike:true,items:[
    {name:"cache",status:"ok",bytes:7,growth:3,comparable:true,reason:"why"},
    {name:"gone",status:"missing",bytes:0,growth:0,comparable:false,reason:""}]}' > "$HOME/sample"
}
groups='{"groups":[{"name":"~/Downloads","bytes":12000000000}],"partial":true}'
echo "$groups" > "$HOME/recent"
spike 1000 400000000000 '["first"]'
check 'snapshot: a first alert is saved' lookout scan
check 'snapshot: no prior sample gives null previous values' \
  event 'has("previousNow") and .previousNow==null and .previousFree==null and .previousScanned==null and .recent==null'
check 'snapshot: no prior sample asks for no recent files' absent "$HOME/recent.log"
jq -c '.events[0]' "$file" > "$HOME/event-1"
spike 1300 380000000000 '["second"]'
check 'snapshot: a spike alert is saved' lookout scan
check 'snapshot: previous sample is recorded' event '.previousNow==1000 and .previousFree==400000000000 and .previousScanned==1000'
check 'snapshot: items are compact' event '.spike and .items==[
  {name:"cache",status:"ok",bytes:7,growth:3,comparable:true},
  {name:"gone",status:"missing",bytes:0,growth:0,comparable:false}]'
check 'snapshot: finished is wall time' event "(.finished|type)==\"number\" and .finished <= $(date +%s) and .finished > $(date +%s) - 60"
check 'snapshot: recent files are saved' event ".recent==$groups"
check 'snapshot: the app is asked once for the exact window' test "$(cat "$HOME/recent.log")" = '--recent 1000 1300'
check 'snapshot: identifiers are unique UUIDs' jq -e \
  '[.events[].id] | length==2 and (unique|length)==2 and all(.[]; test("^[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}$"))' "$file"
spike 1600 360000000000 '[]'
check 'snapshot: a continuing spike saves no event' lookout scan
check 'snapshot: a continuing spike asks for no recent files' test "$(wc -l < "$HOME/recent.log" | tr -d ' ')" = 1
check 'snapshot: old events never change' test "$(jq -c '.events[0]' "$file")" = "$(cat "$HOME/event-1")"
sample 150000000000 warning '["pressure"]'
check 'snapshot: an alert without a spike is saved' lookout scan
check 'snapshot: an alert without a spike has no recent files' event '.spike==false and .recent==null and .previousNow==1600'
spike 1700 340000000000 '["rollback"]'
check 'snapshot: a sample after clock rollback is saved' lookout scan
check 'snapshot: a future prior sample is not used' event '.alerts==["rollback"] and .previousNow==null and .recent==null'
now=1700
for bad in '' '{' '{} {}' '{"groups":[],"partial":"no"}' '{"groups":[{"name":1,"bytes":1}],"partial":false}' \
  '{"groups":[{"name":"x","bytes":-1}],"partial":false}' '{"groups":[{"name":"x","bytes":1.5}],"partial":false}' \
  '{"groups":{},"partial":false}' "{\"groups\":[{\"name\":\"$(printf '%070000d' 0)\",\"bytes\":1}],\"partial\":false}"; do
  now=$((now + 300))
  echo "$bad" > "$HOME/recent"
  spike "$now" 300000000000 '["bad recent"]'
  check "snapshot: a scan accepts recent = ${bad:0:60}" lookout scan
  check "snapshot: recent = ${bad:0:60} becomes null" event ".now==$now and .recent==null"
done
touch "$HOME/recent-hangs"
now=$((now + 300)); spike "$now" 300000000000 '["hang"]'
SECONDS=0
check 'snapshot: a hung app does not block the report' lookout scan
check 'snapshot: a hung app is stopped within the budget' test "$SECONDS" -lt 12
check 'snapshot: a hung app gives null' event '.alerts==["hang"] and .recent==null'
rm "$app"
now=$((now + 300)); spike "$now" 300000000000 '["no app"]'
check 'snapshot: a missing app does not fail the scan' lookout scan
check 'snapshot: a missing app keeps the event' event '.alerts==["no app"] and .recent==null'
check 'snapshot: no temporary files remain' test -z "$(find "$state" -name '.sample*')"
# Events larger than the argument limit must still be saved and read.
jq '.events=[range(50) | {now:., alerts:["\("x"*40000)"]}]' "$file" > "$HOME/large"
cp "$HOME/large" "$file"
now=$((now + 300)); spike "$now" 300000000000 '["after large"]'
check 'snapshot: a scan accepts a large history' lookout scan
lookout --json > "$HOME/readout" 2>/dev/null || true
check 'snapshot: a large history stays readable' \
  jq -e '(.disk.events|length)==50 and .disk.events[0].now==1 and .disk.events[-1].alerts==["after large"]' "$HOME/readout"

fi

# Docker sizes. A fake API answers on a real socket in the test home. Socket paths must stay short.
case_home d
mkdir -p "$HOME/.orbstack/run" "$HOME/engine"
cat > "$HOME/api.py" <<'PY'
# Answers each request from one file in engine/. Each line of `trouble` changes one answer: KEY hangs|fails|gone.
import os, re, socketserver, time
from http.server import BaseHTTPRequestHandler
from urllib.parse import parse_qs, urlsplit
def key(target):
    url = urlsplit(target)
    path, query = re.sub(r"^/v1\.\d+(?=/)", "", url.path), parse_qs(url.query)
    if path == "/containers/json": return "wide" if "size" in query else "list"
    if path == "/system/df":
        return query["type"][0] if query.get("type") in (["image"], ["build-cache"], ["volume"]) else "wide"
    found = re.fullmatch(r"/containers/([0-9a-f]{64})/json", path)
    return found[1] if found and query.get("size") in (["1"], ["true"]) else "wide"
class Api(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def address_string(self): return "test"
    def log_message(self, *a): pass
    def do_GET(self):
        name = key(self.path)
        with open("api.log", "a") as f: f.write(name + "\n")
        trouble = dict(line.split() for line in open("trouble"))
        if trouble.get(name) == "hangs": time.sleep(20)
        status, body = 200, b'{"message":"secret"}'
        if trouble.get(name) == "fails": status = 500
        elif trouble.get(name) == "gone" or not os.path.exists("engine/" + name): status = 404
        else: body = open("engine/" + name, "rb").read()
        try:
            self.send_response(status)
            self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(b"%x\r\n%s\r\n0\r\n\r\n" % (len(body), body))
        except OSError: pass
class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True
    request_queue_size = 64
Server(".orbstack/run/docker.sock", Api).serve_forever()
PY
trouble() { # trouble [KEY HOW]... replaces all earlier trouble
  if (( $# )); then printf '%s %s\n' "$@" > "$HOME/trouble"; else : > "$HOME/trouble"; fi
}
trouble
(cd "$HOME" && exec /usr/bin/python3 -I api.py) >/dev/null 2>&1 &
server=$!
for (( n = 0; n < 50; n++ )); do [[ ! -S "$HOME/.orbstack/run/docker.sock" ]] || break; sleep 0.1; done
check 'docker: the fake API started' test -S "$HOME/.orbstack/run/docker.sock"
answers="$HOME/engine"
id() { printf '%064d' 0 | tr 0 "$1"; }
containers() { # containers ID:NAME:CREATED:BYTES... where ID is one hex digit
  local spec
  jq -nc '[$ARGS.positional[] | split(":") | {Id:(.[0]*64),Names:["/"+.[1]],Created:(.[2]|tonumber),
    Command:"secret",Labels:{token:"secret"}}]' --args "$@" > "$answers/list"
  for spec in "$@"; do
    printf '{"Id":"%s","SizeRw":%s,"SizeRootFs":9,"Config":{"Env":["secret"]}}' "$(id "${spec%%:*}")" "${spec##*:}" \
      > "$answers/$(id "${spec%%:*}")"
  done
}
totals() { # totals IMAGES BUILD_CACHE VOLUMES
  printf '{"ImageUsage":{"TotalSize":%s,"Items":[{"Labels":"secret"}]}}' "$1" > "$answers/image"
  printf '{"BuildCacheUsage":{"TotalSize":%s,"Reclaimable":3},"BuildCache":[{"Size":4}]}' "$2" > "$answers/build-cache"
  printf '{"VolumeUsage":{"TotalSize":%s}}' "$3" > "$answers/volume"
}
edited() { jq -c "$2" "$answers/$1" > "$HOME/edited"; cp "$HOME/edited" "$answers/$1"; }
doubled() { cat "$answers/$1" "$answers/$1" > "$HOME/edited"; cp "$HOME/edited" "$answers/$1"; }
huge() { printf '%s' "$1"; head -c 5000000 /dev/zero | tr '\0' ' '; printf '%s' "$2"; }
alert() { sample 400000000000 ok '["alert"]'; lookout scan; }
base() { jq -e ".docker | $1" "$file"; }
grew() { event ".docker | $1"; }
# The failure list of the last event, or of the saved baseline, names WORD.
gap() { event ".docker.failures | any(.[]; test(\"$1\"; \"i\"))"; }
base_gap() { base ".failures | any(.[]; test(\"$1\"; \"i\"))"; }
plain() { # Each failure is one short printable line.
  jq -e '[.docker.failures, .events[-1].docker.failures][] | type=="array" and
    all(.[]; type=="string" and length>0 and length<400 and (test("[\\x00-\\x1f\\x7f]")|not) and (test("secret")|not))' "$file"
}
rest() { # The exact growth of the categories other than FIELD.
  jq -nr --arg f "$1" '{images:1000,buildCache:200,volumes:0} | del(.[$f]) | to_entries | map(".\(.key)==\(.value)") | join(" and ")'
}
unchanged=$(rest none)
# Each case starts from the same good baseline and then grows by the same amounts.
grown() { containers a:old:5:150 b:steady:5:7; totals 6000 800 70; }
known() {
  trouble; containers a:old:5:100 b:steady:5:7; totals 5000 600 70
  check 'docker: a baseline is saved' alert
  grown
}

start=$(date +%s)
containers a:old:5:100 b:shrinks:5:900 c:same:5:7
totals 5000 600 0
check 'docker: a first sample is saved' alert
check 'docker: the first event keeps the alert' event '.alerts==["alert"]'
check 'docker: a first sample claims no growth' grew '.images==null and .buildCache==null and .volumes==null and .groups==[]'
check 'docker: a first sample cannot compare containers' grew '.containersAvailable==false'
check 'docker: a first sample says why' grew '.failures|length>0'
check 'docker: the first event has a valid period' grew '(.start|type)=="number" and (.end|type)=="number" and .start<=.end'
# jq reads its own variables here.
# shellcheck disable=SC2016
check 'docker: the baseline holds only checked fields' jq -e --argjson s "$start" '.docker |
  (keys==["buildCache","containers","end","failures","images","start","volumes"]) and .start>=$s and .end>=.start and
  .images==5000 and .buildCache==600 and .volumes==0 and .failures==[] and
  (.containers|sort_by(.id)[0])=={id:("a"*64),name:"old",created:5,bytes:100}' "$file"
check 'docker: the raw answer is not saved' refused grep -rq secret "$state"
printf '%s\n' build-cache image list volume "$(id a)" "$(id b)" "$(id c)" | sort > "$HOME/wanted"
sort "$HOME/api.log" > "$HOME/asked"
check 'docker: each measurement is asked once, on its own' cmp "$HOME/wanted" "$HOME/asked"
began=$(jq .docker.start "$file" 2>/dev/null || echo 0)

containers a:old:5:150 b:shrinks:5:100 c:same:5:7 "d:new:$(date +%s):1400000000" e:restarted:5:5000
totals 6000 500 0
check 'docker: a second sample is saved' alert
check 'docker: growth covers the same and new containers only' grew \
  '.groups==[{name:"new",bytes:1400000000},{name:"old",bytes:50}] and .containersAvailable==true'
check 'docker: a container without an earlier size is named' gap restarted
check 'docker: each category compares exactly, and a smaller one did not grow' grew '.images==1000 and .buildCache==0 and .volumes==0'
# jq reads its own variables here.
# shellcheck disable=SC2016
check 'docker: the window runs from the old reading to the new one' \
  jq -e --argjson s "$began" '.events[-1].docker.start==$s and .events[-1].docker.end==.docker.end' "$file"
sample 400000000000 ok '[]'
containers a:old:5:99999999999
sent=$(wc -l < "$HOME/notifications" || echo none)
check 'docker: growth without a disk alert is saved' lookout scan
check 'docker: growth alone makes no event' jq -e '(.events|length)==2 and .docker.containers[0].bytes==99999999999' "$file"
check 'docker: growth alone sends no notification' test "$(wc -l < "$HOME/notifications")" = "$sent"
many=()
for n in 0 1 2 3 4 5 6 7 8 9 a b; do many+=("$n:n$n:$(date +%s):$((16#$n + 1))"); done
containers # An empty list is a successful reading.
check 'docker: an empty list is saved' alert
check 'docker: an empty list compares' grew '.groups==[] and .containersAvailable==true and .failures==[]'
check 'docker: an empty list is not a failure' base '.containers==[] and .failures==[]'
containers "${many[@]}"
check 'docker: many containers are saved' alert
check 'docker: only the ten largest are kept' grew '(.groups|map(.bytes))==[range(12;2;-1)]'
containers a:zero:5:0
check 'docker: a zero size is saved' alert
check 'docker: a zero size is zero' base '.containers[0].bytes==0 and .failures==[]'

# An event from an older version stays exactly as it was saved, and an older baseline still compares its containers.
known
jq -c '.docker|={start,end,containers} | .events=[{now:5,alerts:["old"],docker:{start:1,end:2,groups:[{name:"x",bytes:3}]}},
  {now:6,alerts:["older"],docker:null},{now:7,alerts:["oldest"]}]' "$file" > "$HOME/older"
cp "$HOME/older" "$file"
check 'docker: a scan after an upgrade works' alert
# jq reads its own variables here.
# shellcheck disable=SC2016
check 'docker: old events are unchanged' jq -e --slurpfile old "$HOME/older" '(.events|length)==4 and .events[:3]==$old[0].events' "$file"
check 'docker: an old baseline compares containers only' grew '.groups==[{name:"old",bytes:50}] and .containersAvailable==true and
  .images==null and .buildCache==null and .volumes==null'
for word in image build.?cache volume; do check "docker: an old baseline names $word" gap "$word"; done

# One slow container with the real time limits.
known
containers a:old:5:150 b:slowpoke:5:7 c:third:5:1
trouble "$(id b)" hangs
SECONDS=0
check 'docker: a slow container does not stop the scan' alert
check 'docker: the real limits keep the scan short' test "$SECONDS" -lt 15
check 'docker: a slow container hides no other evidence' grew "$unchanged"' and .containersAvailable==true and .groups==[{name:"old",bytes:50}]'
check 'docker: the slow container is named' gap slowpoke
check 'docker: a slow container has no saved size' base '(.containers|map(.name)|sort)==["old","third"]'
check 'docker: the baseline names the slow container' base_gap slowpoke
check 'docker: no measured container is reported as failed' refused base_gap '\\bold\\b'
trouble
containers a:old:5:150 b:slowpoke:5:9000 c:third:5:1
check 'docker: a scan after a slow container works' alert
check 'docker: a container that failed before is not growth from zero' grew '.groups==[] and .containersAvailable==true'
check 'docker: a gap in the earlier sample is named' gap slowpoke
check 'docker: the next baseline is whole' base '.failures==[] and (.containers|length)==3'
# Two unanswered containers must not use up the time of the others.
known
containers 1:hungone:5:1 2:hungtwo:5:1 a:old:5:101 b:steady:5:7
trouble "$(id 1)" hangs "$(id 2)" hangs
check 'docker: two hung containers do not stop the scan' alert
check 'docker: containers after hung ones are measured' grew '.groups==[{name:"old",bytes:1}] and .containersAvailable==true'
for word in hungone hungtwo; do check "docker: $word is named" gap "$word"; done
# A container made while an incomplete reading ran could be one that it missed. After a complete reading it is new.
for how in complete incomplete; do
  trouble; containers a:old:5:100 b:steady:5:7; totals 5000 600 70
  if [[ $how == incomplete ]]; then trouble "$(id b)" fails; fi
  check "docker: a $how baseline is saved" alert
  trouble; containers a:old:5:100 "d:during:$(jq .docker.start "$file"):40"
  check "docker: a scan after a $how baseline works" alert
  if [[ $how == complete ]]; then check 'docker: a container made during a complete reading counts in full' grew '.groups==[{name:"during",bytes:40}]'
  else
    check 'docker: a container made during an incomplete reading is not growth' grew '.groups==[]'
    check 'docker: a container made during an incomplete reading is named' gap during
  fi
done
# A scan has a limit on containers. It counts what it leaves out, and names each measured one that it cannot compare.
known
jq -nc '[range(120) | {Id:("\(1000+.)"*16),Names:["/many\(.)"],Created:5}]' > "$answers/list"
for (( n = 1000; n < 1120; n++ )); do echo '{"SizeRw":3}' > "$answers/$(printf "$n%.0s" {1..16})"; done
check 'docker: more containers than the limit do not stop the scan' alert
check 'docker: the scan stops at 100 containers' base '.containers|length==100'
check 'docker: containers past the limit are counted' base_gap '20 not checked'
check 'docker: the event names all attempted containers without a baseline' grew \
  '([.failures[]|select(startswith("Container many"))]|unique|length)==100 and (.failures|any(.[]; test("20 not checked")))'
check 'docker: many containers leave the categories alone' grew "$unchanged"
# From here, the time limits are shortened, only in this copy.
sed -i '' -E 's/--max-time [0-9.]+/--max-time 1/g' "$HOME/src/lookout"

# Each category fails alone. The others, and the alert, must stay.
lost() { # lost LABEL FIELD WORD
  check "docker: a scan survives $1" alert
  check "docker: $1 leaves only $2 unknown" grew ".$2==null and .containersAvailable==true and .groups==[{name:\"old\",bytes:50}] and $(rest "$2")"
  check "docker: $1 names $2" gap "$3"
  check "docker: $1 saves no $2" base ".$2==null and (.failures|length==1)"
  check "docker: $1 names $2 in the baseline" base_gap "$3"
  check "docker: $1 gives plain text" plain
}
for row in 'images image ImageUsage image' 'buildCache build-cache BuildCacheUsage build.?cache' 'volumes volume VolumeUsage volume'; do
  read -r field name wrapper word <<<"$row"
  for how in hangs fails; do
    known; trouble "$name" "$how"; lost "$name $how" "$field" "$word"
  done
  trouble
  check "docker: a scan after a failed $name works" alert
  check "docker: a failed earlier $name does not compare" grew ".$field==null and .containersAvailable==true"
  check "docker: a failed earlier $name is named" gap "$word"
  check "docker: the scan after that works" alert
  check "docker: a repaired $name compares again" grew ".$field==0 and .failures==[]"
  for edit in "del(.$wrapper)" ".$wrapper=null" ".$wrapper={Reclaimable:3}" ".$wrapper.TotalSize=-1" ".$wrapper.TotalSize=1.5" ".$wrapper.TotalSize=\"1\"" \
    ".$wrapper.TotalSize=1e17" '[.]'; do
    known; edited "$name" "$edit"; lost "$name $edit" "$field" "$word"
  done
  # Docker leaves out a total of zero.
  known; edited "$name" ".$wrapper={}"
  check "docker: a scan with an omitted $name total works" alert
  check "docker: an omitted $name total is zero, not a failure" base ".$field==0 and .failures==[]"
  known; doubled "$name"; lost "$name twice" "$field" "$word"
  known; printf '{' > "$answers/$name"; lost "$name cut short" "$field" "$word"
done

# One bad container size. The other container and all categories must stay.
bad_size() { # bad_size LABEL
  check "docker: a scan survives a size with $1" alert
  check "docker: a size with $1 hides nothing else" grew "$unchanged"' and .containersAvailable==true and .groups==[{name:"old",bytes:50}]'
  check "docker: a size with $1 is named" gap steady
  check "docker: a size with $1 is not saved" base '.containers|map(.name)==["old"]'
  check "docker: a size with $1 gives plain text" plain
}
for edit in .SizeRw=-1 .SizeRw=1.5 '.SizeRw="1"' .SizeRw=1e17 'del(.SizeRw)' .SizeRw=null '[.]' '{message:"no"}'; do
  known; edited "$(id b)" "$edit"; bad_size "$edit"
done
known; trouble "$(id b)" fails; bad_size 'an HTTP error'
known; huge '{"SizeRw":1,"x":"' '"}' > "$answers/$(id b)"; bad_size 'too much text'
known; trouble "$(id b)" gone
check 'docker: a scan survives a container that stopped' alert
check 'docker: a container that stopped hides nothing else' grew "$unchanged"' and .containersAvailable==true and .groups==[{name:"old",bytes:50}]'

# Without a valid list no container can be compared, but the categories still can.
bad_list() { # bad_list LABEL
  check "docker: a scan survives a list with $1" alert
  check "docker: a list with $1 claims no container" grew "$unchanged"' and .groups==[]'
  check "docker: a list with $1 names the containers" gap container
  check "docker: a list with $1 saves no container" base '(.containers//[])==[]'
  check "docker: a list with $1 gives plain text" plain
}
for edit in '.[0].Id="abc"' '.[0].Id+="\n"' '.[0].Id="../../info"' '.[0].Names=[]' '.[0].Names=["/a/b"]' '.[0].Names=["/a\u001b"]' \
  '.[0].Created="now"' 'del(.[0].Created)' '.+.' '.[0]' '{message:"no"}'; do
  known; containers a:old:5:150; edited list "$edit"; bad_list "$edit"
done
for how in hangs fails; do
  known; trouble list "$how"; bad_list "$how"
  check "docker: a list that $how is not an empty list" base '.containers==null'
  check "docker: a list that $how cannot compare" grew '.containersAvailable==false'
  trouble
  check "docker: a scan after a list that $how works" alert
  check "docker: containers do not compare with a list that $how" grew '.containersAvailable==false and .groups==[] and .images==0'
done
known; doubled list; bad_list 'two documents'
known; echo '[{' > "$answers/list"; bad_list 'a cut answer'
known; huge '[' ']' > "$answers/list"; bad_list 'too much text'
known; containers a:old:5:150 b:future:99999999999:100
check 'docker: a scan survives a future creation time' alert
check 'docker: clock skew hides only the affected container' grew '.groups==[{name:"old",bytes:50}]'
check 'docker: clock skew stays out of the baseline' base '(.containers|map(.name))==["old"]'
check 'docker: clock skew is named' gap 'Container future'

# A damaged baseline. Only the damaged part is lost, unless the period itself is unusable.
damaged() { # damaged EDIT
  known
  jq "$1" "$file" > "$HOME/damaged"; cp "$HOME/damaged" "$file"
  check "docker: a scan survives a prior $1" alert
}
for edit in '.docker.start-=0.5' '.docker.start-=1|.docker.end-=0.5' \
  '.docker.end=99999999999' '.docker.start=.docker.end+1' '.docker.end="x"' 'del(.docker.start)' '.docker="text"' '.docker=[]' \
  '.docker=null' 'del(.docker)' '.now=99999999999' '.docker.start-=900000|.docker.end-=900000|.now-=900000'; do
  damaged "$edit"
  check "docker: a prior $edit is not compared" grew '.images==null and .buildCache==null and .volumes==null and .groups==[] and .containersAvailable==false'
  check "docker: a prior $edit gives a reason" grew '.failures|length>0'
  check "docker: a prior $edit leaves a good baseline" base '.images==6000 and .failures==[] and (.containers|length)==2'
done
# A sample is stale when more than 900 seconds passed since the last one ended.
damaged ".docker.end=$(( $(date +%s) - 880 )) | .docker.start=.docker.end"
check 'docker: a baseline of almost 15 minutes still compares' grew "$unchanged and .containersAvailable==true"
damaged ".docker.end=$(( $(date +%s) - 902 )) | .docker.start=.docker.end"
check 'docker: a baseline of more than 15 minutes does not compare' grew \
  '.images==null and .buildCache==null and .volumes==null and .groups==[] and .containersAvailable==false and (.failures|length)>0'
for field in images buildCache volumes; do
  for value in -1 1.5 '"1"' '[1]' null; do
    damaged ".docker.$field=$value"
    check "docker: a prior $field of $value is lost alone" grew ".$field==null and .containersAvailable==true and (.groups|length)==1 and $(rest "$field")"
  done
done
for edit in '.docker.containers[0].bytes=0.5' '.docker.containers=[1]' '.docker.containers="x"' '.docker.containers=null'; do
  damaged "$edit"
  check "docker: a prior $edit keeps the categories" grew "$unchanged"
  check "docker: a prior $edit names the containers" gap 'container|old|steady'
done
damaged '.docker.failures="x"'
check 'docker: damaged earlier failure text cannot reach the event' plain

# Without a usable service, every category says so and the disk alert stays.
nothing() { # nothing LABEL
  local word
  check "docker: a scan survives $1" alert
  check "docker: $1 keeps the alert" event '.alerts==["alert"]'
  check "docker: $1 claims no growth" grew '.images==null and .buildCache==null and .volumes==null and .groups==[] and .containersAvailable==false'
  check "docker: $1 saves no size" base '.images==null and .buildCache==null and .volumes==null and (.containers//[])==[]'
  for word in image build.?cache volume container; do check "docker: $1 names $word" gap "$word"; done
  check "docker: $1 gives plain text" plain
}
check 'docker: no request measures everything at once' refused grep -q wide "$HOME/api.log"
known
for link in .orbstack .orbstack/run .orbstack/run/docker.sock; do
  mv "$HOME/$link" "$HOME/moved"; ln -s "$HOME/moved" "$HOME/$link"
  : > "$HOME/api.log"
  nothing "a symlink at $link"
  check "docker: the target of a symlink at $link is never asked" test ! -s "$HOME/api.log"
  mv "$HOME/$link" "$HOME/link-${link##*/}"; mv "$HOME/moved" "$HOME/$link"
done
trouble image hangs build-cache hangs volume hangs list hangs
SECONDS=0
nothing 'a service that never answers'
check 'docker: a silent service cannot hold the scan' test "$SECONDS" -lt 15
kill "$server"; wait "$server" 2>/dev/null || true; server=
nothing 'a stopped service'
mv "$HOME/.orbstack" "$HOME/gone"
nothing 'a missing service'
check 'docker: no temporary files remain' test -z "$(find "$state" -name '.sample*')"
if [[ $part == docker ]]; then
  echo "Docker checks: $passed passed, $failed failed"
  [[ $failed == 0 ]]
  exit
fi

# A fallback shows its reason even when the run has no signal. The history does not need a disk report.
case_home fallbacks
monitor="$HOME/.local/state/t3-worker-monitor"
mkdir -p "$monitor"
check 'fallbacks: no history is not an error' lookout fallbacks
echo '{}' > "$monitor/fallbacks.json"
check 'fallbacks: reject damaged history' refused "$HOME/src/lookout" fallbacks
echo '[{"code":"","name":"task one","model":"m","advice":"","source":"fallback","fallback_reason":"Current reason."},
  {"code":"","name":"legacy","advice":"","source":"fallback","fallback_reason":""},
  {"code":"","name":"task two","advice":"","source":"local","fallback_reason":""}]' > "$monitor/latest.json"
echo '[{"id":"a","run":"a-r1","name":"task old","model":"m","provider":"drex","checked":1800000000,"fallback_reason":"Past reason."},
  {"id":"b","run":"b-r1","name":"task \u001b[31mnew","model":"m","provider":"drex","checked":1800000060,"fallback_reason":"Later reason."}]' > "$monitor/fallbacks.json"
for command in status alerts; do
  lookout "$command" > "$HOME/readout" 2>/dev/null || true
  check "$command: shows the reason without a signal" has '"task one" · "m" · "Current reason."' "$HOME/readout"
  check "$command: older report" has '"legacy" · "Unknown model" · "Reason unavailable from this scan."' "$HOME/readout"
  check "$command: a run without a fallback stays hidden" refused grep -q 'task two' "$HOME/readout"
done
check 'fallbacks: the history is readable' lookout fallbacks
lookout fallbacks > "$HOME/readout" 2>/dev/null || true
for text in 'task old' 'Past reason.' 'Later reason.' 2027-01-15T08:00:00Z; do check "fallbacks: shows $text" has "$text" "$HOME/readout"; done
check 'fallbacks: a name cannot control the terminal' refused grep -q $'\033' "$HOME/readout"

# Rounding must not hide that free space is below a limit.
case_home rounding
for pair in 199999999999:199.99 99999999999:99.99 200000000000:200; do
  sample "${pair%:*}" ok '[]'
  lookout scan >/dev/null 2>&1 || true
  for command in status disk alerts; do
    lookout "$command" > "$HOME/readout" 2>/dev/null || true
    check "$command: ${pair%:*} bytes shows ${pair#*:} GB free" has " ${pair#*:} GB free" "$HOME/readout"
  done
done

# The compiled binary reads the real free space, but measures only this home.
case_home binary
cp "$root/disk-monitor/lookout-disk" "$HOME/src/disk-monitor/lookout-disk"
engine="$HOME/src/disk-monitor/lookout-disk"
mkdir "$HOME/.npm"
head -c 1000000 /dev/zero > "$HOME/.npm/blob"
tree() { (cd "$HOME" && find . -type f -exec shasum -a 256 {} + | sort; find "$HOME" -exec stat -f '%Sp %m %N' {} + | sort); }
box "$engine" --sample > "$testroot/first" 2>/dev/null || true
check 'sample: the first run scans' jq -e '.scan and .scanned == .now and .free > 0' "$testroot/first"
check 'sample: the first run measures the test home' \
  jq -e '.items[] | select(.name == "npm cache") | .status == "ok" and .bytes >= 1000000' "$testroot/first"
check 'sample: nothing else is measured' jq -e '[.items[] | select(.status == "ok")] | length == 1' "$testroot/first"
check 'sample: absent Clove state is reported as missing' jq -e '.items[] | select(.name=="Clove clones") | .status=="missing"' "$testroot/first"
check 'sample: Clove state was never created' absent "$HOME/.clove"
mkdir "$HOME/target"
ln -s "$HOME/target" "$HOME/.clove"
box "$engine" --sample > "$testroot/linked" 2>/dev/null || true
check 'sample: linked Clove state is unavailable' jq -e '.items[] | select(.name=="Clove clones") | .status=="unavailable"' "$testroot/linked"
check 'sample: Clove symlink target stays empty' test -z "$(ls -A "$HOME/target")"
cp "$testroot/first" "$HOME/previous.json"
head -c 2000000 /dev/zero > "$HOME/.npm/blob"
before=$(tree)
box "$engine" --sample "$HOME/previous.json" > "$testroot/second" 2>/dev/null || true
# jq reads its own variable here.
# shellcheck disable=SC2016
check 'sample: the second run keeps the inventory' jq -e --slurpfile a "$testroot/first" \
  '(.scan|not) and .items == $a[0].items and .scanned == $a[0].scanned and .now >= $a[0].now' "$testroot/second"
check 'sample: the binary changes no file' test "$(tree)" = "$before"
check 'sample: an extra argument is refused' refused "$engine" --sample "$HOME/previous.json" extra
check 'sample: the first full scan works' lookout scan
scanned=$(jq .scanned "$file" 2>/dev/null || echo none)
check 'sample: the second full scan works' lookout scan
# jq reads its own variable here.
# shellcheck disable=SC2016
check 'sample: the second full scan keeps the inventory time' jq -e --argjson s "$scanned" '(.scan|not) and .scanned == $s' "$file"
alerts=$(jq '.events | length' "$file" 2>/dev/null || echo none)
sent=0; [[ ! -f "$HOME/notifications" ]] || sent=$(wc -l < "$HOME/notifications" | tr -d ' ')
check 'sample: each saved alert reached the test notifier once' test "$sent" = "$alerts"

echo "Regression checks: $passed passed, $failed failed"
[[ $failed == 0 ]]
