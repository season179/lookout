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
  for parts in orders 'crashes generated' 'times plain ages protections refusals answers replies limits volumes late hidden names' 'shared cutoffs'; do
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
  try sibling protections 1 $P 'for other in members where other.Id != row.Id {' 'for other in members where other.Id == "none" {'
  try run-volumes protections 1 $P 'if let reason = veto(run: row.run) { return reason }' ''
  try used-volumes protections 1 $P 'if let reason = veto(volume), uses(' 'if let reason = veto(volume), labels.isEmpty, uses('
  try kept-bind protections 1 $P 'if let reason = veto(volume), uses(row, volume.Name)' 'if let reason = veto(volume), row.Mounts.contains(where: { $0.Name == volume.Name })'
  try kept-alias protections 1 $P 'devices[other].map { overlaps($0, name) } == true' 'false'
  try gone-needs answers 1 $R '{ missing = row.name }' '{ needs[row.Id] = [] }'
  try bind-mounts protections 1 $P 'return mount.Type == "bind" &&' 'return mount.Type == "none" &&'
  try needs protections 1 $P 'if needs.contains(where: {' 'if rows.isEmpty, needs.contains(where: {'
  try stranger names 1 $P 'users.contains(where: { !sameRun($0.run, run) }) || ' ''
  try new-label names 1 $P '!sameRun(next[index].run, run) { next[index].shared = true }' '!sameRun(next[index].run, run) { next[index].unusedSince = nil }'
  try two-ids names 1 $P 'guard Self.hasOneID(name) else {' 'guard Self.hasOneID(name) || true else {'
  try overlap names 1 $P 'name.indices.filter { UUID(uuidString: String(name[$0...].prefix(36))) != nil }.count == 1' 'name.matches(of: #/[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}/#).count == 1'
  try mac-record hidden 1 $P 'folds ? !macNames.contains(name.lowercased()) : !names' '!names'
  try late-case hidden 1 $R '$0.anyCase == true ? $0.name + " in any case" : $0.name' '$0.name'
  try linux-case hidden 1 $P '$0.shared && $0.anyCase == true' '$0.shared'
  try relative-root refusals 1 $R 'guard found.hasClearRoot else' 'guard true else'
  try other-root refusals 1 $R '$0.Driver != "local" || $0.Mountpoint' 'true || $0.Mountpoint'
  try new-start shared 1 $R 'shared: $0.shared, anyCase' 'shared: false, anyCase'
  try alias protections 1 $P '{ $0.key != name && overlaps(' '{ $0.key == "" && overlaps('
  try dots protections 1 $P 'if part == ".." { _ = parts.popLast() }' 'if part == ".." { _ = parts.last }'
  try full-record shared 1 $R 'Array((shared + seen.filter { !$0.shared }).prefix' 'Array(seen.prefix'
  try short-list answers 1 $R 'guard fits else { continue }' '_ = fits'
  try late-hold orders 1 $R 'steadily(try consent().keep, more)' 'steadily(try consent().keep.filter { _ in false }, more)'
  try late-sibling orders 1 $R 'try inspect(members + ' 'fresh.details = plan.details; try inspect('
  try late-use orders 1 $R 'let verdict = fresh.verdict(volume: volume)' 'let verdict = plan.verdict(volume: volume)'
  try late-name orders 1 $R 'guard same == volume,' 'guard same?.Name == volume.Name,'
  try unsaved plain 1 $R 'try save()
            // The Mac can sleep' '// The Mac can sleep'
  try old-readings late 1 $R 'if let late {' 'if let late, late.isEmpty {'
  try half-answer late 1 $R 'found.Name == action.id, OrbstackTime(found.CreatedAt) != nil' '!found.CreatedAt.isEmpty'
  try mac-folder protections 1 $P ' || folder?.starts(with: mac) == true' ''
  try no-list-parent hidden 1 $P 'place(mount.Source ?? "")?.below?.isEmpty == true' 'mount.Source == nil'
  try mac-case hidden 1 $P 'var path = parts.map { $0.lowercased() }' 'var path = parts.map { $0 == "OrbStack" ? "orbstack" : $0 }'
  try name-case hidden 1 $P ' || sharedOnMac.contains(name.lowercased())' ''
  try bad-name late 1 $P 'func orbstackIsName(_ text: String) -> Bool {' 'func orbstackIsName(_ text: String) -> Bool { if text == "(name not shown)" { return true }'
  try empty-run hidden 1 $P 'return UUID(uuidString: a) != nil' 'return true'
  try host-folder cutoffs 1 $P 'let mac = Self.mac(parts), folder' 'let any = Self.mac(parts), mac = any.firstIndex(of: "orbstack").map { ["users", "x"] + any[$0...] } ?? any, folder'
  try no-list hidden 1 $R 'if hidden {' 'if hidden, time < 0 {'
  try engine-clock cutoffs 1 $R 'time + Self.skew' 'time'
  try late-cutoff cutoffs 1 $R 'state.trustedFrom != trusted || ' ''
  try clock-back late 1 $R 'moved ? "The Mac clock' 'moved || settings.since > clock.wall ? "The Mac clock'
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
check 'disable: it works before the first use' exits 0 orb disable
check 'disable: it says already off' says 'already off'
check 'preview: these commands create no state' test ! -e "$HOME/.local"
engine '' ''; rules; : > "$log"
start
check 'the fake engine started' test -S "$HOME/.orbstack/run/docker.sock"
check 'preview: an empty engine is complete' exits 0 orb preview --json
check 'preview: an empty engine has empty lists' json '.status=="complete" and .containers==[] and .volumes==[] and .images==[] and .problems==[]'

# Off by default.
fresh; : > "$log"
check 'off: a scan succeeds' lookout scan
check 'off: a scan sends no cleanup request' asked '[A-Z]* /v1.52' 0
check 'off: a scan saves no cleanup state' test -z "$(find "$state" -name 'orbstack*')"
check 'off: the check itself does nothing' exits 0 daily
check 'off: the check sends no request' asked '[A-Z]* /v1.52' 0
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
for text in 'complete. Nothing was changed.' 'Ready to remove: 2. Docker'"'"'s estimate: 0.24 GB' 'Cleanup is off, so nothing removes these. To turn it on: lookout orbstack enable' \
  'Protected: 1: 1 running or paused.' 'For you to review once: 1 container' 'docker --context orbstack container inspect NAME' 'not free space on the Mac'; do
  check "preview: the text says: $text" says "$text"
done
check 'preview: it only reads' none grep -Evq '^(DONE )?GET ' "$log"
check 'preview: it changes nothing' cmp "$HOME/before" "$HOME/engine.json"
check 'status: it works without files' exits 0 orb status
check 'preview: preview and status save nothing' test -z "$(find "$state" -name 'orbstack*')"
check 'disable: it works without a setting' exits 0 orb disable
check 'disable: it creates no setting' test ! -e "$state/orbstack-policy.json" -a ! -e "$state/orbstack-state.json"
sha=$(printf 'a%.0s' {1..64})
jq --arg sha "sha256:$sha" '.images[$sha]={"local.lookout.container":"disposable-test"} | .marked=[{Id:$sha,RepoTags:["test:1"],Size:5,Labels:{"local.lookout.image":"disposable-test"}},
  {Id:$sha,RepoTags:[],Labels:{"local.lookout.image":"disposable-test"}},{Id:$sha,RepoTags:["no:1"],Size:5,Labels:{"local.lookout.image":"false"}}]' \
  "$HOME/before" > "$HOME/engine.json"
check 'preview: images are read' exits 0 orb preview --json
check 'preview: a label from the image marks nothing' json '[.containers[]|select(.code=="inherited")|.name]==["job","second","recent"]'
check 'preview: a marked image is skipped with a reason' json '.images|map([.name,.bytes,.action,.code])==[["test:1",5,"skip","no-last-use"],["(no tag)",null,"skip","no-last-use"]]'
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
for value in '(name not shown)' 'a b' '../x' ''; do
  for kind in container volume run; do
    check "arguments: keep $kind '$value' is refused" exits 1 orb keep $kind "$value"
    check "arguments: unkeep $kind '$value' is refused" exits 1 orb unkeep $kind "$value"
  done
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
for root in null '""' '"var/lib/docker"' '"/"' '"/var/lib/docker/"'; do
  jq --argjson root "$root" '.info={DockerRootDir:$root}' "$HOME/engine.json" > "$HOME/engine.new"; mv "$HOME/engine.new" "$HOME/engine.json"
  check "engine: the data folder $root is refused" exits 69 orb preview
done
twoids() { store "scratch-$run1-$run2" "{\"local.lookout.volume\":\"single-use-scratch\",\"local.lookout.run\":\"$run2\"}" 4000; }
engine '' "$(twoids)"
check 'names: a volume with two UUIDs in its name can be previewed' exits 0 orb preview
check 'names: the preview says why it stays' says 'more than one UUID'
fresh

# A member that must stay protects its whole run, also when only a volume says so.
keeper() { store "scratch-$run1" "{\"local.lookout.volume\":\"single-use-scratch\",\"local.lookout.run\":\"$run1\",\"local.lookout.keep\":\"1\"}" 4000; }
for volume in "scratch-$run1" ''; do
  engine "$(one 1 job "$(marked $run1)" exited 2200 "$volume")" "$(keeper)"; rules
  check "veto: a preview succeeds (mounted: ${volume:-no})" exits 0 orb preview --json
  check "veto: a kept volume protects the container (mounted: ${volume:-no})" json '[.containers[0],.volumes[0]|.action]==["protect","protect"]'
  for place in 'v1.52/volumes$' 'v1.52/volumes.filters' 'type=volume'; do
    rules "[{\"match\":\"$place\",\"status\":500,\"times\":99}]"
    check "veto: a preview without $place is partial" exits 3 orb preview --json
    check "veto: nothing is ready without $place" json '[.containers[],.volumes[]?|select(.action=="remove")]==[]'
  done
done
# The kept volume belongs to another run, and the container reaches its files by path.
binder() { one 1 job "$(marked $run1)" exited 2200 | jq -c --arg path "/var/lib/docker/volumes/$1/_data" '.binds=[$path]'; }
keptelsewhere() { store "scratch-$run2" "{\"local.lookout.run\":\"$run2\",\"local.lookout.keep\":\"1\"}" 4000; }
engine "$(binder "scratch-$run2")" "$(keptelsewhere)"; rules
check 'veto: a preview with a bind mount succeeds' exits 0 orb preview --json
check 'veto: a bind mount of a kept volume protects' json '[.containers[0],.volumes[0]|[.action,.code]]==[["protect","keep-label"],["protect","keep-label"]]'
# The fixture has no such folder. Only the path matters.
for folder in OrbStack OrbStack/docker OrbStack/docker/volumes src/OrbStack; do
  [[ $folder == src* ]] && want=remove || want=protect
  engine "$(binder x | jq -c --arg path "$HOME/$folder" '.binds=[$path]')" "$(keptelsewhere)"
  check "veto: a preview with a bind mount of ~/$folder succeeds" exits 0 orb preview --json
  check "veto: a bind mount of ~/$folder gives $want" json ".containers[0].action==\"$want\""
done
fresh; rules '[{"match":"type=volume","status":500}]'
check 'sizes: a preview without volume sizes is partial' exits 3 orb preview --json
check 'sizes: an unknown size is left out' json '(.volumes|map(has("bytes")))==[false,false] and [.volumes[].code]==["referenced","unmarked"]'
rules '[{"match":"size=1","status":500,"times":9}]'
check 'sizes: the text works' exits 0 orb preview
check 'sizes: the text says unknown' says 'Ready to remove: 2. Size unknown.'
engine "$(for n in {1..53}; do one "$n" "job$n" "$(marked "$(uuidgen)")" exited 1500; done)" ''; rules
check 'cap: a preview succeeds' exits 0 orb preview --json
check 'cap: a preview has the limit of a check' json '[.containers[].code]|group_by(.)|map(length)==[50,3] and map(.[0])==["eligible","next-check"]'
fresh

# Partial answers.
rules '[{"match":"containers/json","status":500}]'
check 'partial: a failed container list has its own exit code' exits 3 orb preview --json
check 'partial: a failed container list is not an empty one' json '.status=="partial" and .containers==null and .volumes==null and (.problems|length)>0'
rules '[{"match":"/volumes$","times":3,"body":"{\"Volumes\":[],\"Warnings\":null}"}]'
check 'partial: a short volume list is partial' exits 3 orb preview --json
check 'partial: a short volume list is not an empty one' json '.status=="partial" and .volumes==null and (.problems|length)>0'
rules '[{"match":"/volumes$","status":500}]'
check 'partial: a volume list that fails once is read again' exits 0 orb preview --json
rules '[{"match":"/volumes$","status":500,"times":9}]'
check 'partial: a failed volume list is partial' exits 3 orb preview --json
check 'partial: other lists stay' json '.status=="partial" and .volumes==null and (.containers|length)==5 and all(.containers[]; .action!="remove")'
rules '[{"match":"type=build-cache","status":500}]'
check 'partial: a missing cache size is partial' exits 3 orb preview
check 'partial: the text says so' says 'PARTIAL. Read the problems below'
rules

# A hold before the check, then the first check from the real scan.
check 'keep: a name works' exits 0 orb keep container second
check 'keep: the reply has the way back' says "lookout orbstack unkeep container $(id 2)"
check 'keep: an unknown container is refused' exits 1 orb keep container nothing
for run in $run3 $(tr A-F a-f <<<"$run3"); do check "keep: run $run works" exits 0 orb keep run "$run"; done
check 'keep: status works' exits 0 orb status --json
check 'keep: one run has one hold' json '[.keep[]|select(.kind=="run")]|length==1'
check 'unkeep: a run works in any case' exits 0 orb unkeep run $run3
check 'keep: a hold alone does not turn cleanup on' exits 0 orb status --json
check 'keep: the hold has the full ID and run' json ".enabled==false and .keep[0].id==\"$(id 2)\" and .keep[0].run==\"$run2\""
check 'enable: it succeeds' exits 0 orb enable
check 'enable: it explains a manual scan' says 'A manual lookout scan also runs the check when it is due.'
check 'enable: a second time changes nothing' exits 0 orb enable
check 'enable: it says so' says 'already on'
check 'agree: a preview succeeds' exits 0 orb preview --json
jq -c '[(.containers[]|"container-"+.code),(.volumes[]|"volume-"+.code)]|group_by(.)|map({(.[0]):length})|add' "$HOME/out" > "$tmp/planned"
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
check 'check: the text says why items stayed' says 'Containers that stayed: 1 kept by you, 1 running or paused, 1 too recent, 1 without a Lookout label.'
check 'check: the text names a marked item' says 'container · second · You told Lookout to keep it.'
check 'agree: the check decided the same as the preview' test "$(jq -cS '.results[-1].counts' "$state/orbstack-state.json")" = "$(jq -cS . "$tmp/planned")"
: > "$log"
check 'check: a second scan is not due' exits 0 lookout scan
check 'check: a scan that is not due sends no cleanup request' asked '[A-Z]* /v1.52' 0
due
check 'keep: a check with a hold succeeds' exits 0 daily
check 'keep: the held container stays' asked DELETE 0
check 'unkeep: a name works' exits 0 orb unkeep container second
check 'unkeep: a second time is refused' exits 1 orb unkeep container second
due
check 'unkeep: the next check succeeds' exits 0 daily
check 'unkeep: the container is gone' left 'recent server old database detached-database'

# A restart, or a new finish, after the plan. The first two reads are for the plan and the size, the third is the last one.
for edit in '{"state":"running"}' "{\"finished\":\"$(ago 1)\"}"; do
  for skip in 1 2; do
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

# Docker lists a container that needs the job, but says once or always that it does not exist.
dependent() { one 2 dependent '{}' created 1 | jq -c --arg pid "container:$(id 1)" '.pid=$pid'; }
for times in 1 99; do
  engine "$(one 1 job "$(marked $run1)" exited 1500; dependent)" ''; due
  [[ $times == 1 ]] && want=0 text='complete protect referenced' || want=3 text='partial protect unchecked'
  gone="[{\"match\":\"GET .*/$(id 2)/json\",\"status\":404,\"times\":$times}]"
  rules "$gone"
  check "missing: a preview after $times answers without the container" exits $want orb preview --json
  check "missing: the job stays in a preview after $times" test "$(jq -r '[.status,.containers[0].action,.containers[0].code]|join(" ")' "$HOME/out")" = "$text"
  rules; rules "$gone"
  check "missing: a check after $times ends" exits $(( want > 0 )) daily
  check "missing: a check after $times sends no removal" asked DELETE 0
done
engine "$(one 1 job "$(marked $run1)" exited 1500)" ''; rules; due
check 'missing: a check after the other container is gone succeeds' exits 0 daily
check 'missing: the job is gone too' left ''
# A hold on a volume by its name also covers a bind mount.
engine "$(binder detached-database)" "$(store detached-database '{}' 9000)"; due
check 'held: a hold on a volume succeeds' exits 0 orb keep volume detached-database
check 'held: a check succeeds' exits 0 daily
check 'held: the container with the bind mount stays' saved '.results[-1].counts=={"container-held":1,"volume-held":1}'
check 'held: an unkeep succeeds' exits 0 orb unkeep volume detached-database

# A second keep never weakens a hold, also without the engine or when another run took the name.
holds() { jq -c '.keep' "$state/orbstack-policy.json"; }
older() { jq -c '.keep[].since = 1700000000' "$state/orbstack-policy.json" > "$tmp/older"; cp "$tmp/older" "$state/orbstack-policy.json"; }
offline() { mv "$HOME/.orbstack/run/docker.sock" "$HOME/away"; }
online() { mv "$HOME/away" "$HOME/.orbstack/run/docker.sock"; }
cache() { store cache "{\"local.lookout.run\":\"$1\"}" 4000; }
jobs() { one 1 job "$(marked $run1)" exited 1500; one 2 sibling "$(marked "${1:-$run1}")" exited 1500; }
actions() { json "[.containers[]|{(.name):.code}]|add==$1"; }
for kind in container volume; do
  [[ $kind == container ]] && item=$(id 1) text=job || item=cache text=cache
  engine "$(jobs)" "$(cache $run1)"; due
  check "again: a hold on a $kind succeeds" exits 0 orb keep $kind $text
  older; want="[{\"id\":\"$item\",\"kind\":\"$kind\",\"name\":\"$text\",\"run\":\"$run1\",\"since\":1700000000}]"
  check "again: the hold on a $kind has the run" test "$(jq -cS '.keep' "$state/orbstack-policy.json")" = "$want"
  before=$(holds)
  offline
  for turn in 1 2; do
    check "again: the $kind can be kept without the engine ($turn)" exits 0 orb keep $kind "$item"
    check "again: the hold on a $kind is the same ($turn)" test "$(holds)" = "$before"
    check "again: the reply names the $kind and its run ($turn)" says "Kept: $kind $text and test run $run1."
    check "again: the reply has no wrong warning for a $kind ($turn)" none says 'could not read the test run'
  done
  check "again: a name that needs the engine changes no hold ($kind)" exits 69 orb keep container job
  check "again: the words for a bad name are refused without the engine ($kind)" exits 1 orb keep volume '(name not shown)'
  check "again: a bad name changes no hold ($kind)" test "$(holds)" = "$before"
  online
  check "again: the $kind can be kept with the engine" exits 0 orb keep $kind "$text"
  check "again: the hold on a $kind is still the same" test "$(holds)" = "$before"
  [[ $kind == container ]] && engine "$(one 2 sibling "$(marked $run1)" exited 1500)" '' || engine "$(jobs)" ''
  check "again: a $kind that is gone cannot be kept" exits 1 orb keep $kind "$item"
  check "again: its hold stays ($kind)" test "$(holds)" = "$before"
  check "again: a preview without the held $kind succeeds" exits 0 orb preview --json
  check "again: the run of the held $kind stays" json '(.containers|length)>0 and all(.containers[]; .action=="protect" and .code=="held")'
  : > "$log"
  check "again: a check without the held $kind succeeds" exits 0 daily
  check "again: a check without the held $kind removes nothing" asked DELETE 0
  [[ $kind == volume ]] || check "again: an unkeep of a $kind succeeds" exits 0 orb unkeep $kind "$item"
done
# Another run now uses the name of the kept volume.
engine "$(jobs $run2)" "$(cache $run2)"
offline
check 'reused: a keep without the engine succeeds' exits 0 orb keep volume cache
check 'reused: a keep without the engine changes nothing' test "$(holds)" = "$before"
online
check 'reused: a keep succeeds' exits 0 orb keep volume cache
check 'reused: the reply says that the old run stays' says 'That run stays protected too.'
check 'reused: the reply names both runs' says "Kept: volume cache and test runs $run1, $run2."
check 'reused: both runs are on record' test "$(jq -r '[.keep[]|.id,.run]|join(" ")' "$state/orbstack-policy.json")" = "cache $run1 cache $run2"
before=$(holds)
check 'reused: a second keep succeeds' exits 0 orb keep volume cache
engine "$(jobs $run2)" "$(store cache null 9000)"
check 'reused: a keep of a volume without a run succeeds' exits 0 orb keep volume cache
offline; check 'reused: a last keep without the engine succeeds' exits 0 orb keep volume cache; online
check 'reused: the holds are the same' test "$(holds)" = "$before"
engine "$(jobs $run2)" ''
check 'reused: a preview without the volume succeeds' exits 0 orb preview --json
check 'reused: both runs stay' actions '{job:"held",sibling:"held"}'
check 'reused: status works' exits 0 orb status
check 'reused: status names the old run' says "volume · cache · cache · run $run1"
check 'reused: an unkeep succeeds' exits 0 orb unkeep volume cache
check 'reused: an unkeep names what it ends' says "It also covered test runs $run1, $run2."
check 'reused: a preview after the unkeep succeeds' exits 0 orb preview --json
check 'reused: only the holds protected the runs' actions '{job:"eligible",sibling:"eligible"}'
# The first hold is made without the engine. A later keep adds what was not known.
offline
check 'first: a keep without the engine succeeds' exits 0 orb keep container "$(id 1)"
check 'first: the reply warns about the run' says 'could not read the test run'
online; older
check 'first: a keep with the engine succeeds' exits 0 orb keep container job
check 'first: the hold has the name, the run and its first time' test "$(jq -r '.keep[]|[.name,.run,.since]|join(" ")' "$state/orbstack-policy.json")" = "job $run1 1700000000"
check 'first: an unkeep succeeds' exits 0 orb unkeep container job

# The other container of the run ends again at the last container list, or a bind mount appears at the last volume list.
engine "$(one 1 job "$(marked $run1)" exited 1500; one 2 helper "$(marked $run1)" exited 1500)" ''; due
rules "[{\"match\":\"GET /v1.52/containers/json\",\"skip\":1,\"edit\":{\"$(id 2)\":{\"finished\":\"$(ago 1)\"}}}]"
check 'race: a check with a sibling that ended again succeeds' exits 0 daily
check 'race: the whole run stays' left 'job helper'
name="scratch-$run3"
volumes() { store "$name" "{\"local.lookout.volume\":\"single-use-scratch\",\"local.lookout.run\":\"$run3\"}" "${1:-3000}"; store detached-database '{}' 9000; }
engine "$(one 5 old '{}' exited 9000)" "$(volumes)"; rules; due
check 'race: a first sight succeeds' exits 0 daily
due; jq '.volumes |= map(.unusedSince = ((now|floor) - 90000))' "$tmp/due" > "$state/orbstack-state.json"
rules "[{\"match\":\"GET /v1.52/volumes.filters\",\"skip\":1,\"edit\":{\"$(id 5)\":{\"binds\":[\"/var/lib/docker/volumes/$name/_data\"]}}}]"
check 'race: a check with a late bind mount succeeds' exits 0 daily
check 'race: the volume stays' asked DELETE 0
check 'race: the bind mount is on record' saved '.volumes|length==1 and .[0].shared and .[0].unusedSince==null'

# Lost and slow replies.
fresh; due; rules '[{"match":"^DELETE","drop":true}]'
check 'reply: a lost reply is not a success' exits 1 daily
check 'reply: a lost reply is settled by a read' saved '.results[-1]|.outcome=="partial" and [.actions[].status]==["gone"]'
check 'reply: a lost reply is not repeated, and stops the check' asked DELETE 1
for body in '{' '{}' '{\"CreatedAt\":123}'; do
  fresh; due; jq '.results=[]' "$tmp/due" > "$state/orbstack-state.json"  # No earlier request to look up.
  rules "[{\"match\":\"^DELETE\",\"drop\":true},{\"match\":\"GET .*/$(id 1)/json\",\"skip\":3,\"times\":9,\"status\":200,\"body\":\"$body\"}]"
  check "reply: a lost reply and then $body is not a success" exits 1 daily
  check "reply: $body does not say what happened" saved '[.results[-1].actions[].status]==["unknown"]'
done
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
check 'reply: the next scan sends no cleanup request' asked '[A-Z]* /v1.52' 0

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
before=$(stat -f '%i %Fm' "$state/orbstack-policy.json")
check 'disable: a second time is not an error' exits 0 orb disable
check 'disable: a second time says so' says 'already off'
check 'disable: a second time writes nothing' test "$(stat -f '%i %Fm' "$state/orbstack-policy.json")" = "$before"
: > "$log"
check 'disable: a scan succeeds' exits 0 lookout scan
check 'disable: a scan sends no cleanup request' asked '[A-Z]* /v1.52' 0

# The setting goes off during a request. A disable then still waits for that request before it says that cleanup is off.
fresh; check 'disable: cleanup is on again' exits 0 orb enable
: > "$log"; rules '[{"match":"^DELETE","hang":2}]'
daily >/dev/null 2>&1 & job=$!
for (( n = 0; n < 100; n++ )); do ! grep -q '^DELETE' "$log" || break; sleep 0.05; done
jq -c '.enabled=false' "$state/orbstack-policy.json" > "$tmp/off"; cp "$tmp/off" "$state/orbstack-policy.json"
check 'disable: it works during a request' exits 0 orb disable
check 'disable: the request ended before it says already off' asked 'DONE DELETE' 1
wait "$job" || true
check 'disable: no request follows' asked DELETE 1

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
check 'crash: the next scan does not start again' asked '[A-Z]* /v1.52' 0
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
  [[ $problem == clock || $problem == future ]] && word=ok want=0 || word=$problem want=1
  check "record: status works when it is $problem" exits $want orb status --json
  check "record: status says $word" json ".state==\"$word\" and (.problems|length)==$want"
  check "record: $problem makes the preview partial" exits 3 orb preview --json
  check "record: $problem leaves nothing ready to remove" json '[.containers[],.volumes[]|select(.action=="remove")]==[] and ([.containers[]|select(.code=="start-over")]|length)==2'
  : > "$log"
  check "record: $problem is reported" exits 1 daily
  check "record: $problem sends no request" test ! -s "$log"
  check "record: $problem waits a day" saved '.results[-1].outcome=="skipped" and .due > now + 86000 and .volumes==[]'
done
# The saved parts of a request path, and numbers that are too large.
fresh; due
for change in '.results[-1].actions=[{kind:"run",id:"x",name:"x",created:"",status:"unknown",detail:""}]' \
  '.results[-1].actions=[{kind:"volume",id:"x/../y",name:"x",created:"",status:"unknown",detail:""}]' \
  '.results[-1].actions=[{kind:"volume",id:"(name not shown)",name:"x",created:"",status:"unknown",detail:""}]' '.volumes=[{name:"(name not shown)",run:"",created:"",shared:false}]' '.clock.steady=-9223372036854775807'; do
  jq "$change" "$tmp/due" > "$state/orbstack-state.json"
  check "record: $change is damage" exits 1 orb status --json
  check "record: status says so after $change" json '.state=="damaged"'
done
jq '.results[-1].actions=[range(2)|{kind:"volume",id:"x",name:"x",created:"",bytes:9223372036854775807,status:"removed",detail:""}]' "$tmp/due" > "$state/orbstack-state.json"
check 'record: a sum of saved sizes that is too large does not stop status' exits 0 orb status
cp "$tmp/due" "$state/orbstack-state.json"
# A link above the private folder can lead to files of somebody else.
for folder in .local .local/state; do
  mv "$HOME/$folder" "$HOME/elsewhere"; ln -s "$HOME/elsewhere" "$HOME/$folder"; : > "$log"
  check "folders: a linked $folder stops the check" exits 1 daily
  check "folders: a linked $folder sends no request" test ! -s "$log"
  check "folders: enable refuses a linked $folder" exits 1 orb enable
  check "folders: enable names the linked $folder" warns "$folder."
  check "folders: a keep refuses a linked $folder" exits 1 orb keep container job
  check "folders: status refuses a linked $folder" exits 1 orb status --json
  mv "$state/orbstack-policy.json" "$tmp/away"
  check "folders: without a setting, a linked $folder does not matter" exits 0 daily
  check "folders: a scan with a linked $folder succeeds" exits 0 lookout scan
  check "folders: a scan with a linked $folder says nothing about OrbStack" none warns OrbStack
  mv "$tmp/away" "$state/orbstack-policy.json"
  rm "$HOME/$folder"; mv "$HOME/elsewhere" "$HOME/$folder"
done
check 'record: damaged data is kept' test "$(cat "$state"/orbstack-state.json.damaged-*)" = '{'
cp "$state/orbstack-policy.json" "$tmp/policy"
for problem in damaged link; do
  fresh; due
  [[ $problem == link ]] && word=unreadable || word=damaged
  case $problem in
    damaged) echo '{"version":1}' > "$state/orbstack-policy.json" ;;
    link) ln -s "$tmp/policy" "$state/orbstack-policy.json" ;;
  esac
  check "settings: $problem stops the check" exits 1 daily
  check "settings: $problem does not fail the scan" exits 0 lookout scan
  check "settings: $problem sends no cleanup request" asked '[A-Z]* /v1.52' 0
  check "settings: $problem is not replaced" exits 1 orb enable
  check "settings: status reports $problem" exits 1 orb status --json
  check "settings: status names $problem" json ".settings==\"$word\""
  check "settings: $problem makes the preview partial" exits 3 orb preview --json
  check "settings: $problem leaves nothing ready to remove" json '[.containers[],.volumes[]|select(.action=="remove")]==[]'
  rm "$state/orbstack-policy.json"
done
cp "$tmp/policy" "$state/orbstack-policy.json"

# Consent is for one engine.
fresh; due; jq '.info={ID:"7d5f3c1e-0000-4000-8000-000000000002"}' "$HOME/engine.json" > "$HOME/engine.new"; mv "$HOME/engine.new" "$HOME/engine.json"
check 'consent: a preview of another engine is partial' exits 3 orb preview --json
check 'consent: nothing is ready on another engine' json '[.containers[],.volumes[]|select(.action=="remove")]==[] and ([.containers[]|select(.code=="other-engine")]|length)==2'
check 'consent: a check of another engine fails' exits 1 daily
check 'consent: another engine gets no removal' asked DELETE 0
check 'consent: a disable succeeds' exits 0 orb disable
check 'consent: a preview still names the other engine' exits 3 orb preview --json
check 'consent: nothing is ready after a disable' json '[.containers[]|select(.action=="remove")]==[]'
fresh; check 'consent: an enable for the first engine succeeds' exits 0 orb enable

# A scratch volume. The record of its first unused day is moved back in time.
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
engine '' "$(volumes)"; rules
check 'volume: a disable succeeds' exits 0 orb disable
check 'volume: an enable succeeds' exits 0 orb enable
check 'volume: a new start keeps the evidence' saved '.volumes[0].shared'
unused 90000
check 'volume: a later check succeeds' exits 0 daily
check 'volume: the volume of another run stays' asked DELETE 0
check 'volume: the preview says why' exits 0 orb preview --json
check 'volume: the code is shared' json '[.volumes[].code]==["shared","unmarked"]'
due; jq '.clock.wall -= 90000' "$tmp/due" > "$state/orbstack-state.json"
check 'volume: a changed clock starts over' exits 1 daily
check 'volume: a changed clock keeps the evidence' saved '.volumes[0].shared'
engine '' "$(store detached-database '{}' 9000)"; due
check 'volume: a check without the volume succeeds' exits 0 daily
check 'volume: the record ends with the volume' saved '.volumes==[]'
engine '' "$(volumes)"; due
check 'volume: a new volume is watched' exits 0 daily
unused 86401
check 'volume: a check after a lost record succeeds' exits 0 daily
check 'volume: a lost record protects what existed before it' saved '.results[-1].counts=={"volume-history":1,"volume-unmarked":1} and .trustedFrom>0'
unused 86401; jq '.trustedFrom=0' "$state/orbstack-state.json" > "$tmp/due"; cp "$tmp/due" "$state/orbstack-state.json"
check 'volume: the time has passed' exits 0 daily
check 'volume: only the scratch volume is gone' left detached-database
check 'volume: one exact request' test "$(grep '^DELETE' "$log")" = "DELETE /v1.52/volumes/$name?force=false"

check 'end: no temporary file is left' test -z "$(find "$state" -name '.orbstack-*')"
check 'end: no secret was saved' none grep -rq secret "$state"
echo "OrbStack app checks: $passed passed, $failed failed"
[[ $failed == 0 ]]
