#!/bin/bash
# Tests the OrbStack cleanup. verify.sh orbstack runs this. It uses the real app and the real lookout command in a sandbox,
# with a temporary HOME and a fake engine on a Unix socket there. The sandbox blocks the real home and all other sockets.
# Usage: tests/orbstack.sh rules | tests/orbstack.sh app BUILT.app
set -euo pipefail
cd "$(dirname "$0")/.."
realhome=$HOME
tmp=$(cd "$(mktemp -d)" && pwd -P)
server=
trap '[[ -z "$server" ]] || { kill "$server"; wait "$server"; } 2>/dev/null || true; rm -rf "$tmp"' EXIT
failed=0 passed=0
check() { # check LABEL COMMAND...
  local label=$1; shift
  if "$@" >/dev/null 2>&1; then passed=$((passed + 1)); else failed=$((failed + 1)); echo "FAIL: $label" >&2; fi
}

if [[ ${1-} == rules ]]; then
  build() { # build FOLDER OPTION...
    local dir=$1; shift
    swiftc "$@" -parse-as-library "$dir/OrbstackPolicy.swift" "$dir/OrbstackRun.swift" tests/OrbstackTests.swift -o "$dir/tests"
  }
  mkdir "$tmp/real"
  cp OrbstackPolicy.swift OrbstackRun.swift "$tmp/real/"
  build "$tmp/real" -O -warnings-as-errors
  ORBSTACK_SEED=${ORBSTACK_SEED:-$(od -An -N4 -tu4 /dev/urandom | tr -d ' ')}
  export ORBSTACK_SEED
  jobs=()
  for parts in orders 'crashes generated' 'times plain ages protections refusals answers replies limits volumes'; do
    # Word splitting builds the argument list.
    # shellcheck disable=SC2086
    "$tmp/real/tests" $parts & jobs+=($!)
  done
  for job in "${jobs[@]}"; do check "rules: the policy tests pass (seed $ORBSTACK_SEED)" wait "$job"; done

  # Each copy breaks one rule. The named part must notice. The first copy changes only a text, so it must still pass.
  broken() { # broken NAME PART WANTED_EXIT FILE FROM TO
    local dir="$tmp/$1" code=0
    mkdir "$dir"
    cp OrbstackPolicy.swift OrbstackRun.swift "$dir/"
    FROM=$5 TO=$6 perl -0pi -e 's/\Q$ENV{FROM}\E/$ENV{TO}/ or die "no match"' "$dir/$4" || return 9
    build "$dir" 2>/dev/null || return 8
    timeout -k 1 100 "$dir/tests" "$2" > "$dir/out" || code=$?
    [[ $code == "$3" ]]
  }
  names=() jobs=()
  try() {
    # Four compilers at once keep the Mac usable.
    if (( ${#jobs[@]} >= 4 )); then wait "${jobs[${#jobs[@]} - 4]}" 2>/dev/null || true; fi
    names+=("$1"); broken "$@" & jobs+=($!)
  }
  P=OrbstackPolicy.swift R=OrbstackRun.swift
  try harmless plain 0 $P 'Every check passed.' 'All checks passed.'
  try age ages 1 $P 'static let day = 86400' 'static let day = 82800'
  try image-label protections 1 $P 'OrbstackLabel.own(image).subtracting([OrbstackLabel.image]).isEmpty' 'image.count >= 0'
  try sibling protections 1 $P 'where other.Id != row.Id && sameRun(other.run, row.run)' 'where other.Id == "none"'
  try volume-users protections 1 $P 'return rows.filter { row in' 'return rows.filter { row in row.State == "running" &&'
  try late-hold orders 1 $R 'inventory.holds = settings.keep' '_ = settings.keep'
  try last-look orders 1 $R 'guard detail == fresh.details[row.Id] else' 'guard detail.Id == row.Id else'
  try late-sibling orders 1 $R 'inventory.rows = try list().rows' '_ = try list().rows'
  try unsaved plain 1 $R 'try host.save(state)
                stop = send(&action)' 'stop = send(&action)'
  try after-trouble replies 1 $R 'if let stop { throw OrbstackProblem.stop(stop) }' '_ = stop'
  for i in "${!jobs[@]}"; do check "broken copy: ${names[$i]}" wait "${jobs[$i]}"; done
  echo "OrbStack rule checks: $passed passed, $failed failed"
  [[ $failed == 0 ]]
  exit
fi
[[ ${1-} == app && -d ${2-} ]] || { echo 'Usage: tests/orbstack.sh rules | app BUILT.app' >&2; exit 2; }

HOME="$tmp/o"  # Socket paths must stay short.
export HOME
mkdir -p "$HOME/Applications" "$HOME/.orbstack/run" "$HOME/bin" "$HOME/Library/LaunchAgents"
chmod 700 "$HOME" "$HOME/.orbstack" "$HOME/.orbstack/run"
cp -R "$2" "$HOME/Applications/Lookout.app"
cp ../lookout tests/orbstack-engine.py "$HOME/bin/"
touch "$HOME/Library/LaunchAgents/local.lookout.disk.plist"
cat > "$HOME/bin/lookout-disk" <<'SH'
#!/bin/bash
printf '{"now":%s,"scanned":%s,"free":400000000000,"level":"ok","alerts":[],"items":[]}' "$(date +%s)" "$(date +%s)"
SH
chmod 700 "$HOME/bin/lookout" "$HOME/bin/lookout-disk"
cat > "$tmp/profile" <<END
(version 1)(allow default)(deny network*)(allow network-outbound (literal "$HOME/.orbstack/run/docker.sock"))
(deny process-exec (literal "/bin/launchctl") (literal "/usr/bin/open") (literal "/usr/bin/osascript") (subpath "/usr/local") (subpath "/opt/homebrew"))
(deny mach-lookup (global-name-prefix "com.apple.usernotifications"))
(deny file-read* (subpath "$realhome"))
(deny file-write*)(allow file-write* (subpath "$tmp") (literal "/dev/null"))
END
state="$HOME/.local/state/lookout" log="$HOME/api.log"
box() { (cd "$HOME" && timeout -k 1 "${limit:-40}" /usr/bin/sandbox-exec -f "$tmp/profile" "$@"); }
lookout() { box "$HOME/bin/lookout" "$@"; }
orb() { lookout orbstack "$@"; }
daily() { box "$HOME/Applications/Lookout.app/Contents/MacOS/Lookout" --orbstack-check; }
exits() { local want=$1 code=0; shift; "$@" > "$HOME/out" 2> "$HOME/err" || code=$?; [[ $code == "$want" ]]; }
json() { jq -e "$1" "$HOME/out"; }
saved() { jq -e "$1" "$state/orbstack-state.json"; }
says() { grep -F -- "$1" "$HOME/out"; }
warns() { grep -F -- "$1" "$HOME/err"; }
none() { if "$@"; then return 1; fi; }
asked() { [[ $(grep -c "^$1" "$log" || true) == "$2" ]]; } # asked PATTERN TIMES
due() { jq '.due = 0' "$state/orbstack-state.json" > "$tmp/due"; cp "$tmp/due" "$state/orbstack-state.json"; : > "$log"; }
rules() { printf '%s' "${1:-[]}" > "$HOME/rules.new"; mv "$HOME/rules.new" "$HOME/rules.json"; }
id() { printf '%064d' "$1"; }
ago() { date -u -v "-$1M" +%Y-%m-%dT%H:%M:%SZ; } # Minutes.
run1=0B1E6A52-5C1B-4A39-9A53-0F3C5C1D7A01 run2=0B1E6A52-5C1B-4A39-9A53-0F3C5C1D7A02 run3=0B1E6A52-5C1B-4A39-9A53-0F3C5C1D7A03
marked() { printf '{"local.lookout.container":"disposable-test","local.lookout.run":"%s"}' "$1"; }
one() { # one NUMBER NAME LABELS STATE MINUTES_SINCE_STOP [VOLUME]
  jq -nc --arg id "$(id "$1")" --arg name "$2" --argjson labels "$3" --arg state "$4" --arg finished "$(ago "$5")" --arg volume "${6-}" \
    '{$id,$name,$labels,$state,$finished,started:"2026-01-01T00:00:00.5Z",image:("sha256:"+"a"*64),volumes:[$volume|select(.!="")]}'
}
store() { jq -nc --arg name "$1" --argjson labels "$2" --arg created "$(ago "$3")" '{$name,$labels,$created}'; }
engine() { # engine CONTAINERS VOLUMES. Each is a list of JSON lines.
  jq -nc --slurpfile c <(printf '%s' "$1") --slurpfile v <(printf '%s' "$2") '{containers:$c,volumes:$v,images:{}}' > "$HOME/engine.new"
  mv "$HOME/engine.new" "$HOME/engine.json"
}
left() { [[ $(jq -r '[.containers[].name, .volumes[].name] | join(" ")' "$HOME/engine.json") == "$1" ]]; }
start() {
  rm -f "$HOME/.orbstack/run/docker.sock"
  (cd "$HOME" && exec /usr/bin/python3 -I bin/orbstack-engine.py) >/dev/null 2>&1 & server=$!
  for (( n = 0; n < 50; n++ )); do [[ ! -S "$HOME/.orbstack/run/docker.sock" ]] || break; sleep 0.1; done
}
fresh() { # Two old containers in separate runs, and work that must stay.
  engine "$(one 1 job "$(marked $run1)" exited 1500; one 2 second "$(marked $run2)" exited 1500; one 3 recent "$(marked $run3)" exited 1430
    one 4 server '{}' running 1 database; one 5 old '{}' exited 9000)" "$(store database null 9000; store detached-database '{}' 9000)"
  rules
}
private() { [[ $(stat -f %Lp "$state/$1") == 600 ]]; }

# Nothing answers. That is not the same as nothing to clean.
check 'preview: a missing engine has its own exit code' exits 69 orb preview --json
check 'preview: a missing engine gives no lists' json '.status=="unavailable" and .containers==null and .volumes==null and (.problems|length)==1'
check 'preview: the text says that nothing is known' exits 69 orb preview
check 'preview: the text says unavailable' says 'UNAVAILABLE. This does not mean that there is nothing to clean.'
check 'enable: it needs the engine' exits 69 orb enable
check 'preview: these commands create no state' test ! -e "$HOME/.local"
engine '' ''; rules; : > "$log"
start
check 'the fake engine started' test -S "$HOME/.orbstack/run/docker.sock"
check 'preview: an empty engine is complete' exits 0 orb preview --json
check 'preview: an empty engine has empty lists' json '.status=="complete" and .containers==[] and .volumes==[] and .images==[] and .problems==[]'

# Off by default.
fresh; : > "$log"
check 'off: a scan succeeds' lookout scan
check 'off: a scan sends no cleanup request' none grep -q /v1.52 "$log"
check 'off: a scan saves no cleanup state' test -z "$(find "$state" -name 'orbstack*')"
check 'off: the check itself does nothing' exits 0 daily
check 'off: the check sends no request' none grep -q /v1.52 "$log"
check 'off: status works' exits 0 orb status --json
check 'off: status says so' json '.enabled==false and .settings=="none" and .results==[]'

# The preview only reads, and gives a reason for each item.
cp "$HOME/engine.json" "$HOME/before"
check 'preview: it is complete' exits 0 orb preview --json
check 'preview: each container has the right decision' json '[.containers[]|{(.name):.code}]|add==
  {job:"eligible",second:"eligible",recent:"recent",server:"active",old:"unmarked"}'
check 'preview: each volume has the right decision' json '[.volumes[]|{(.name):.code}]|add=={database:"referenced","detached-database":"unmarked"}'
check 'preview: estimates and full IDs are there' json ".containers[0]|.bytes==120000000 and .id==\"$(id 1)\" and .run==\"$run1\""
check 'preview: the build cache is only advice' json '.builder|.unsharedBytes==16000000000 and .sharedBytes==1000000000 and .overTarget and .targetBytes==15000000000'
check 'preview: secrets stay out' none grep -q secret "$HOME/out"
check 'preview: the text works' exits 0 orb preview
for text in 'complete. Nothing was changed.' 'Ready to remove: 2. Docker'"'"'s estimate: 0.24 GB' 'For you to review once: 1 container' 'not free space on the Mac'; do
  check "preview: the text says: $text" says "$text"
done
check 'preview: it only reads' none grep -Evq '^(DONE )?GET ' "$log"
check 'preview: it changes nothing' cmp "$HOME/before" "$HOME/engine.json"
check 'preview: it saves nothing' test -z "$(find "$state" -name 'orbstack*')"
sha=$(printf 'a%.0s' {1..64})
jq --arg sha "sha256:$sha" '.images[$sha]={"local.lookout.container":"disposable-test"} | .marked=[{Id:$sha,RepoTags:["test:1"],Size:5,Labels:{"local.lookout.image":"disposable-test"}}]' \
  "$HOME/before" > "$HOME/engine.json"
check 'preview: images are read' exits 0 orb preview --json
check 'preview: a label from the image marks nothing' json '[.containers[]|select(.code=="inherited")|.name]==["job","second","recent"]'
check 'preview: a marked image is skipped with a reason' json '.images|length==1 and .[0].action=="skip" and .[0].code=="no-last-use"'
fresh

# Only the user's own socket counts.
for variable in DOCKER_HOST=tcp://127.0.0.1:1 DOCKER_CONTEXT=other ALL_PROXY=http://127.0.0.1:1 http_proxy=http://127.0.0.1:1 CURL_HOME=/x; do
  : > "$log"
  check "socket: $variable changes nothing" exits 0 env "$variable" /bin/bash -c 'cd "$HOME" && /usr/bin/sandbox-exec -f "$1" bin/lookout orbstack preview' _ "$tmp/profile"
  check "socket: $variable still uses the pinned socket" grep -q 'GET /v1.52/info' "$log"
done
for args in 'preview --host x' 'preview x' 'status --json x' 'enable now' 'keep' 'keep image x' 'keep container' 'check' 'preview --json --json'; do
  # shellcheck disable=SC2086
  check "arguments: '$args' is refused" exits 64 orb $args
done
check 'arguments: other commands still take one' exits 2 lookout status extra
check 'arguments: help works' exits 0 orb
check 'arguments: help lists the commands' says 'preview [--json]'
: > "$log"
mv "$HOME/.orbstack/run" "$HOME/moved"; ln -s "$HOME/moved" "$HOME/.orbstack/run"
check 'socket: a linked folder is refused' exits 69 orb preview
rm "$HOME/.orbstack/run"; mv "$HOME/moved" "$HOME/.orbstack/run"
mv "$HOME/.orbstack/run/docker.sock" "$HOME/.orbstack/run/real"; ln -s real "$HOME/.orbstack/run/docker.sock"
check 'socket: a linked socket is refused' exits 69 orb preview
rm "$HOME/.orbstack/run/docker.sock"; mv "$HOME/.orbstack/run/real" "$HOME/.orbstack/run/docker.sock"
chmod 777 "$HOME/.orbstack/run"
check 'socket: a folder that others can change is refused' exits 69 orb preview
chmod 700 "$HOME/.orbstack/run"
check 'socket: a refused socket gets no request' test ! -s "$log"
jq '.info={Name:"docker-desktop"}' "$HOME/engine.json" > "$HOME/engine.new"; mv "$HOME/engine.new" "$HOME/engine.json"
check 'engine: another engine is refused' exits 69 orb preview
check 'engine: another engine cannot be enabled' exits 69 orb enable
fresh

# Partial answers.
rules '[{"match":"containers/json","status":500}]'
check 'partial: a failed container list has its own exit code' exits 3 orb preview --json
check 'partial: a failed container list is not an empty one' json '.status=="partial" and .containers==null and .volumes==null and (.problems|length)>0'
rules '[{"match":"type=volume","body":"{\"VolumeUsage\":{\"TotalCount\":2,\"Items\":[]}}"}]'
check 'partial: a short volume list is partial' exits 3 orb preview --json
check 'partial: other lists stay' json '.status=="partial" and .volumes==null and (.containers|length)==5'
rules '[{"match":"type=build-cache","status":500}]'
check 'partial: a missing cache size is partial' exits 3 orb preview
check 'partial: the text says so' says 'PARTIAL. Some answers are missing'
rules

# A hold before the check, then the first check from the real scan.
check 'keep: a name works' exits 0 orb keep container second
check 'keep: the reply has the way back' says "lookout orbstack unkeep container $(id 2)"
check 'keep: an unknown container is refused' exits 1 orb keep container nothing
check 'keep: a hold alone does not turn cleanup on' exits 0 orb status --json
check 'keep: the hold has the full ID and run' json ".enabled==false and .keep[0].id==\"$(id 2)\" and .keep[0].run==\"$run2\""
check 'enable: it succeeds' exits 0 orb enable
check 'enable: it explains a manual scan' says 'A manual lookout scan also runs the check when it is due.'
check 'enable: a second time changes nothing' exits 0 orb enable
check 'enable: it says so' says 'already on'
for name in orbstack-policy.json orbstack-state.json orbstack.lock; do check "enable: $name is private" private "$name"; done
: > "$log"
check 'check: the scan succeeds' exits 0 lookout scan
check 'check: only the marked, old, free container is gone' left 'second recent server old database detached-database'
check 'check: one exact request' test "$(grep '^DELETE' "$log")" = "DELETE /v1.52/containers/$(id 1)?v=false&force=false&link=false"
check 'check: nothing else changes the engine' none grep -Eq '^(POST|PUT|HEAD)' "$log"
check 'check: the disk report is saved too' test -s "$state/latest.json"
check 'check: status works' exits 0 orb status --json
check 'check: status reports the result' json '.results[-1]|.outcome=="complete" and .problems==[] and (.actions|length)==1 and
  (.actions[0]|.status=="removed" and .name=="job" and .bytes==120000000) and (.freeBefore|type)=="number" and (.freeAfter|type)=="number"'
check 'check: the status text works' exits 0 orb status
check 'check: free space is separate from the estimate' says 'Free space on the Mac:'
: > "$log"
check 'check: a second scan is not due' exits 0 lookout scan
check 'check: a scan that is not due sends no cleanup request' none grep -q /v1.52 "$log"
due
check 'keep: a check with a hold succeeds' exits 0 daily
check 'keep: the held container stays' asked DELETE 0
check 'unkeep: a name works' exits 0 orb unkeep container second
check 'unkeep: a second time is refused' exits 1 orb unkeep container second
due
check 'unkeep: the next check succeeds' exits 0 daily
check 'unkeep: the container is gone' left 'recent server old database detached-database'

# A restart, or a new finish, after the plan. The first four reads are for the plan and the size.
for edit in '{"state":"running"}' "{\"finished\":\"$(ago 1)\"}"; do
  for skip in 1 2 3; do
    fresh; due
    rules "[{\"match\":\"GET .*/$(id 1)/json\",\"skip\":$skip,\"edit\":{\"$(id 1)\":$edit}}]"
    check "race: a check with $edit at read $skip succeeds" exits 0 daily
    check "race: the container stays after $edit at read $skip" left 'job recent server old database detached-database'
    check "race: no request is sent after $edit at read $skip" none grep -q "^DELETE.*$(id 1)" "$log"
  done
done
fresh; due
rules "[{\"match\":\"^DELETE.*$(id 1)\",\"edit\":{\"$(id 1)\":{\"state\":\"running\"}}}]"
check 'race: a restart just before the request is safe' exits 0 daily
check 'race: Docker refuses without force' left 'job recent server old database detached-database'
check 'race: the refusal is reported' saved '[.results[-1].actions[]|.status]==["kept","removed"]'

# Lost and slow replies.
fresh; due; rules '[{"match":"^DELETE","drop":true}]'
check 'reply: a lost reply is not a success' exits 1 daily
check 'reply: a lost reply is settled by a read' saved '.results[-1]|.outcome=="partial" and [.actions[].status]==["gone"]'
check 'reply: a lost reply is not repeated, and stops the check' asked DELETE 1
fresh; due; rules '[{"match":"^DELETE","status":500}]'
check 'reply: an error is not a success' exits 1 daily
check 'reply: an error keeps the item on record' saved '[.results[-1].actions[].status]==["failed"]'
check 'reply: an error is not repeated' asked DELETE 1
fresh; due; rules '[{"match":"/v1.52/info","hang":8}]'; SECONDS=0
check 'reply: a hung engine fails the check' exits 1 daily
check 'reply: a hung engine is given up' test "$SECONDS" -lt 8
check 'reply: a hung engine is not asked again at once' saved '.results[-1].outcome=="unavailable" and .due > now + 3000'
: > "$log"
check 'reply: the next scan does not ask again' exits 0 lookout scan
check 'reply: the next scan sends no cleanup request' none grep -q /v1.52 "$log"

# A disable waits for the request in progress. After it returns, no request follows.
fresh; due; rules '[{"match":"^DELETE","hang":2}]'
daily >/dev/null 2>&1 & job=$!
for (( n = 0; n < 100; n++ )); do ! grep -q '^DELETE' "$log" || break; sleep 0.05; done
check 'overlap: a second check ends at once' exits 0 daily
check 'overlap: status shows the check' exits 0 orb status --json
check 'overlap: status says running' json '.running and .results[-1].outcome=="running" and .results[-1].actions[0].status=="requested"'
check 'overlap: a disable succeeds' exits 0 orb disable
check 'overlap: the request ended before the disable returned' asked 'DONE DELETE' 1
wait "$job" || true
check 'overlap: no request follows a disable' asked DELETE 1
check 'overlap: the other container stays' left 'second recent server old database detached-database'
check 'disable: a second time is not an error' exits 0 orb disable
: > "$log"
check 'disable: a scan succeeds' exits 0 lookout scan
check 'disable: a scan sends no cleanup request' none grep -q /v1.52 "$log"

# A check that is killed during a request.
fresh; check 'crash: cleanup is on again' exits 0 orb enable
: > "$log"; rules '[{"match":"^DELETE","hang":2}]'
# sandbox-exec becomes the app, so this is the process ID of the app.
(cd "$HOME" && exec /usr/bin/sandbox-exec -f "$tmp/profile" Applications/Lookout.app/Contents/MacOS/Lookout --orbstack-check) >/dev/null 2>&1 & job=$!
for (( n = 0; n < 100; n++ )); do ! grep -q '^DELETE' "$log" || break; sleep 0.05; done
kill -9 "$job"
wait "$job" 2>/dev/null || true
check 'crash: status works' exits 0 orb status --json
check 'crash: status says interrupted, with an open request' json '(.running|not) and .results[-1].outcome=="interrupted" and .results[-1].actions[0].status=="requested"'
# The engine still finishes the request of the killed check.
for (( n = 0; n < 100; n++ )); do ! grep -q '^DONE DELETE' "$log" || break; sleep 0.05; done
check 'crash: the engine finished the request' asked 'DONE DELETE' 1
: > "$log"
check 'crash: the next scan succeeds' exits 0 lookout scan
check 'crash: the next scan does not start again' none grep -q /v1.52 "$log"
due; rules
check 'crash: the next day succeeds' exits 0 daily
check 'crash: the old request is settled and not repeated' saved '.results[-2].outcome=="interrupted" and .results[-2].actions[0].status=="gone" and
  [.results[-1].actions[].name]==["second"]'

# Records that are missing, damaged or from another clock.
for problem in missing damaged future clock; do
  fresh; due
  case $problem in
    missing) rm "$state/orbstack-state.json" ;;
    damaged) echo '{' > "$state/orbstack-state.json" ;;
    future) jq '.due = now + 9e6 | .due |= floor' "$tmp/due" > "$state/orbstack-state.json" ;;
    clock) jq '.clock.wall -= 90000' "$tmp/due" > "$state/orbstack-state.json" ;;
  esac
  check "record: $problem is reported" exits 1 daily
  check "record: $problem sends no request" test ! -s "$log"
  check "record: $problem waits a day" saved '.results[-1].outcome=="skipped" and .due > now + 86000 and .volumes==[]'
done
check 'record: damaged data is kept' test "$(cat "$state"/orbstack-state.json.damaged-*)" = '{'
cp "$state/orbstack-policy.json" "$tmp/policy"
for problem in damaged link; do
  fresh; due
  case $problem in
    damaged) echo '{"version":1}' > "$state/orbstack-policy.json" ;;
    link) ln -s "$tmp/policy" "$state/orbstack-policy.json" ;;
  esac
  check "settings: $problem stops the check" exits 1 daily
  check "settings: $problem does not fail the scan" exits 0 lookout scan
  check "settings: $problem sends no cleanup request" none grep -q /v1.52 "$log"
  check "settings: $problem is not replaced" exits 1 orb enable
  check "settings: $problem makes the preview partial" exits 3 orb preview --json
  check "settings: $problem leaves nothing ready to remove" json '[.containers[],.volumes[]|select(.action=="remove")]==[]'
  rm "$state/orbstack-policy.json"
done
cp "$tmp/policy" "$state/orbstack-policy.json"

# A scratch volume. The record of its first unused day is moved back in time.
name="scratch-$run3"
volumes() { store "$name" "{\"local.lookout.volume\":\"single-use-scratch\",\"local.lookout.run\":\"$run3\"}" "${1:-3000}"; store detached-database '{}' 9000; }
unused() { due; jq --argjson age "$1" '.volumes |= map(.unusedSince = ((now|floor) - $age))' "$tmp/due" > "$state/orbstack-state.json"; }
engine '' "$(volumes)"; due
check 'volume: the first sight succeeds' exits 0 daily
check 'volume: the first sight only records it' saved ".volumes|length==1 and .[0].name==\"$name\" and (now - .[0].unusedSince) < 60"
unused 86000
check 'volume: a shorter time succeeds' exits 0 daily
check 'volume: a shorter time removes nothing' asked DELETE 0
unused 86401
engine "$(one 6 late '{}' created 1 "$name")" "$(volumes)"
check 'volume: a new user succeeds' exits 0 daily
check 'volume: a new user protects it, and for good' saved '.volumes[0]|.shared and .unusedSince==null'
engine '' "$(volumes 2999)"; due # Created again.
check 'volume: a new volume with the same name starts again' exits 0 daily
check 'volume: the old record does not count' saved '.volumes[0]|(.shared|not) and (now - .unusedSince) < 60'
unused 86401
check 'volume: the time has passed' exits 0 daily
check 'volume: only the scratch volume is gone' left detached-database
check 'volume: one exact request' test "$(grep '^DELETE' "$log")" = "DELETE /v1.52/volumes/$name?force=false"

check 'end: no temporary file is left' test -z "$(find "$state" -name '.orbstack-*')"
check 'end: no secret was saved' none grep -rq secret "$state"
echo "OrbStack app checks: $passed passed, $failed failed"
[[ $failed == 0 ]]
