#!/bin/bash
# Synthetic end-to-end test. Usage: ./verify.sh [--only core|provider|intervals] [/absolute/path/to/monitor]
# Needs only macOS bash 3.2 and sqlite3 (3.38+). Reads no real sessions or databases.
set -u
here=$(cd "$(dirname "$0")" && pwd)
only=all
if [ "${1:-}" = --only ]; then only=${2:-}; shift 2 || exit 2; fi
case $only in all|core|provider|intervals) ;; *) echo 'use --only core, provider or intervals' >&2; exit 2 ;; esac
bin=${1:-$here/monitor}
[ -x "$bin" ] || { echo "not executable: $bin" >&2; exit 2; }
tmp=$(mktemp -d "${TMPDIR:-/tmp}/worker-monitor.XXXXXX") || exit 2
writer=
cleanup() {
  exec 9>&-
  [ -z "$writer" ] || wait "$writer" 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT
# Saved state must stay in the temporary directory. The key is fake.
export HOME=$tmp/home NACE_API_KEY=fake-key-for-test
mkdir "$HOME"
db=$tmp/state.sqlite out=$tmp/out.json passed=0 failed=0

pass() { passed=$((passed + 1)); }
fail() { failed=$((failed + 1)); echo "FAIL: $*" >&2; }
q() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"; }
# HH:MM:SS[.mmm] on the test day, or -N seconds from now -> SQL timestamp; empty -> NULL.
t() {
  case $1 in
    '') printf NULL ;;
    -*) printf "strftime('%%Y-%%m-%%dT%%H:%%M:%%fZ','now','%s seconds')" "$1" ;;
    *.*) printf "'2026-12-25T%sZ'" "$1" ;;
    *) printf "'2026-12-25T%s.000Z'" "$1" ;;
  esac
}

schema() {
  cat <<'SQL'
CREATE TABLE orchestration_v2_projection_threads(thread_id TEXT, title TEXT, created_at TEXT,
  updated_at TEXT, archived_at TEXT, deleted_at TEXT, payload_json TEXT);
CREATE TABLE orchestration_v2_projection_runs(run_id TEXT, thread_id TEXT, ordinal INTEGER, status TEXT,
  requested_at TEXT, completed_at TEXT, payload_json TEXT);
CREATE TABLE orchestration_v2_projection_turn_items(turn_item_id TEXT, thread_id TEXT, run_id TEXT,
  ordinal INTEGER, type TEXT, status TEXT, updated_at TEXT, payload_json TEXT);
SQL
}
# worker ID START END RUN_STATUS [TITLE]
worker() {
  echo "INSERT INTO orchestration_v2_projection_threads VALUES($(q "$1"),$(q "${5:-$1}"),$(t "$2"),$(t "${3:-$2}"),NULL,NULL,
    json_object('projectId','project-1','lineage',json_object('parentThreadId','root','relationshipToParent','subagent')));"
  run "$1" 1 "$2" "$3" "$4"
}
# run ID ORDINAL START END STATUS
run() {
  echo "INSERT INTO orchestration_v2_projection_runs VALUES($(q "$1-r$2"),$(q "$1"),$2,'$5',$(t "$3"),$(t "$4"),
    json_object('providerInstanceId','codex','requestedAt',$(t "$3"),'startedAt',$(t "$3"),'completedAt',$(t "$4")));"
}
# item ID ORDINAL TYPE STATUS START END EXTRA_JSON [UPDATED] [RUN_ORDINAL]
item() {
  echo "INSERT INTO orchestration_v2_projection_turn_items VALUES($(q "$1-i$2"),$(q "$1"),$(q "$1-r${9:-1}"),$2,'$3','$4',
    $(t "${8:-${6:-$5}}"),json_patch(json_object('type','$3','startedAt',$(t "$5"),'completedAt',$(t "$6")),$(q "$7")));"
}
cmd() { item "$1" "$2" command_execution "$3" "$4" "$5" "{\"input\":\"$6\",\"output\":\"$7\"}" "${8:-}" "${9:-1}"; }
msg() { item "$1" "$2" assistant_message completed "$3" "$3" "{\"text\":\"$4\"}" '' "${5:-1}"; }

fixtures() {
  schema; echo 'BEGIN;'
  # Verdict given and run finished, but a duplicate of an ended command still runs.
  worker handoff 07:00:00 07:20:00 completed
  cmd handoff 1 completed 07:01:00 07:05:00 'npm test' ok
  cmd handoff 2 running 07:06:00 '' 'npm test' ''
  msg handoff 3 07:19:50 'Verdict: PASS. No findings.'
  # Same, but the command ended at 07:22.
  worker ended 07:00:00 07:20:00 completed
  cmd ended 1 completed 07:06:00 07:22:00 'npm test' ok
  msg ended 2 07:19:50 'Verdict: PASS. No findings.'
  # A step that starts with the verdict does not cancel it. A later step does.
  worker tied 07:00:00 07:20:00 completed
  msg tied 1 07:19:50 'Verdict: PASS. No findings.'
  cmd tied 2 running 07:19:50 '' 'npm test' ''
  worker resumed 07:00:00 07:20:00 completed
  msg resumed 1 07:19:50 'Verdict: PASS. No findings.'
  cmd resumed 2 running 07:19:51 '' 'npm test' ''
  # Finished with nothing outstanding.
  worker finished 07:00:00 07:20:00 completed
  cmd finished 1 completed 07:06:00 07:10:00 'npm test' ok
  msg finished 2 07:19:50 'Verdict: PASS. No findings.'
  # A silent command blocks the next phase.
  worker silent 07:00:00 '' running
  msg silent 1 07:21:50 'Next I will commit, after this check.'
  cmd silent 2 running 07:22:00 '' 'make check' ''
  # An old command that still produces output.
  worker streaming 07:00:00 '' running
  cmd streaming 1 running 07:10:00 '' 'make build' 'step 9' 07:24:40
  # An old run with recent progress.
  worker progress 06:00:00 '' running
  cmd progress 1 completed 06:01:00 07:24:30 'make all' ok
  msg progress 2 07:24:50 'Build passed. I am editing the parser.'
  # A follow-up run is active; the first run left nothing behind.
  worker followup 07:00:00 07:10:00 completed
  cmd followup 1 completed 07:01:00 07:05:00 'npm test' ok
  msg followup 2 07:09:50 'Verdict: FAIL.'
  run followup 2 07:24:00 '' running
  msg followup 3 07:24:30 'I am checking the fix.' 2
  worker quiet 07:00:00 '' running
  msg quiet 1 07:22:00 'I am thinking.'
  worker approval 07:00:00 '' waiting
  item approval 1 approval_request waiting 07:15:00 '' '{"requestId":"a1","requestKind":"command","prompt":"Allow?"}'
  worker approved 07:00:00 '' running
  item approved 1 approval_request completed 07:15:00 07:24:30 '{"requestId":"a2","requestKind":"command","prompt":"Allow?"}'
  # Six identical failures against six different commands.
  worker repeat 07:00:00 '' running
  worker varied 07:00:00 '' running
  for n in 1 2 3 4 5 6; do
    cmd repeat $n failed 07:24:${n}0 07:24:${n}5 'cat missing.txt' 'No such file'
    cmd varied $n completed 07:24:${n}0 07:24:${n}5 "cat file$n.txt" "content $n"
  done | sed 's/07:24:6/07:24:5/g'
  worker future 07:30:00 '' running
  for id in archived deleted; do
    worker $id 07:00:00 '' running
    msg $id 1 07:24:50 working
    echo "UPDATE orchestration_v2_projection_threads SET ${id}_at=$(t 07:20:00) WHERE thread_id='$id';"
  done
  # An active top-level thread is observed too.
  worker root 07:00:00 '' running
  msg root 1 07:24:50 'I am coordinating.'
  echo "UPDATE orchestration_v2_projection_threads SET payload_json=
    '{\"projectId\":\"project-1\",\"lineage\":{\"parentThreadId\":null,\"relationshipToParent\":null}}' WHERE thread_id='root';"
  n=0
  for title in "${titles[@]}"; do
    n=$((n + 1))
    worker "title$n" 07:00:00 '' running "$title"
    msg "title$n" 1 07:24:50 working
  done
  echo 'COMMIT;'
}
titles=(
  "O'Brien \"quoted\" \\ back\\slash"
  $'two\nlines\tand tab | pipe'
  $'\e[31mred\e[0m \x01 control'
  '审查 🧪 é'
  "'); DROP TABLE orchestration_v2_projection_threads;--"
  "\$(touch $tmp/pwned) \`touch $tmp/pwned\` %s %n"
  ' '
)

json() { sqlite3 :memory: "SELECT $1 FROM (SELECT CAST(readfile('$out') AS TEXT) AS j)" 2>/dev/null; }
# scan LABEL ARGS...: one --json scan; output must be a JSON array.
scan() {
  label=$1; shift
  if ! "$bin" --db "$@" --json >"$out" 2>"$tmp/err"; then
    fail "$label: exit was not 0: $(head -c 400 "$tmp/err")"; : >"$out"; return
  fi
  if [ "$(json "json_valid(j) AND json_type(j)='array'")" = 1 ]; then pass
  else fail "$label: stdout is not a JSON array: $(head -c 400 "$out")"; fi
}
at() { scan "$1" "$db" --at "2026-12-25T${1}Z"; }
# field ID PATH: this value from every row with the ID, or 'absent' for no row.
field() {
  json "(SELECT coalesce(group_concat(coalesce(json_extract(value,'\$.$2'),'<no $2>'),','),'absent')
    FROM json_each(j) WHERE json_extract(value,'\$.id')='$1')"
}
# same WHAT GOT WANT
same() { if [ "$2" = "$3" ]; then pass; else fail "$label: $1: want '$3', got '$2'"; fi; }
# want ID CODE: exactly one row with this code ('' is healthy, 'absent' is no row).
want() { same "$1" "$(field "$1" code)" "$2"; }
snapshot() { (cd "$tmp" && ls state.sqlite* && shasum -a 256 state.sqlite); }

core() {
fixtures | sqlite3 -bail "$db" || { echo 'fixture setup failed' >&2; exit 2; }
before=$(snapshot)

at 07:25:00.000
want handoff handoff
want ended absent
want tied handoff
want resumed check_command
want finished absent
want silent check_command
want streaming ''
want progress ''
want followup ''
want quiet quiet
want approval waiting_input
want approved ''
want repeat repeat
want varied ''
want future absent
want archived absent
want deleted absent
want root ''
n=0; for title in "${titles[@]}"; do n=$((n + 1)); want "title$n" ''; done

# Time travel, before and after each limit or event.
at 07:23:59.999; want silent ''
at 07:24:00.000; want silent check_command
at 07:24:59.999; want quiet ''
# Earlier runs of this command took four minutes, so twelve silent minutes or more are slow.
at 07:19:00.000; want handoff slow; want ended slow
at 07:21:00.000; want handoff handoff; want ended handoff; want finished absent
at 07:22:00.001; want handoff handoff; want ended absent
at 06:59:00.000; want handoff absent; want silent absent; want progress check_command

if "$bin" --db "$db" --at 2026-12-25T07:25:00.000Z >"$tmp/text" 2>&1 && [ -s "$tmp/text" ]; then pass
else fail 'text mode: want exit 0 and some output'; fi
if [ ! -e "$tmp/pwned" ]; then pass; else fail 'a title ran as a shell command'; fi
if [ "$(snapshot)" = "$before" ]; then pass; else fail 'the scan changed the database or left files beside it'; fi

if "$bin" --db "$tmp/missing.sqlite" --json >/dev/null 2>&1; then fail 'missing database: want a nonzero exit'; else pass; fi
if [ ! -e "$tmp/missing.sqlite" ]; then pass; else fail 'missing database: the scan created it'; fi

# Four long runs must finish well inside the monitor's 12 s limit on the query.
db=$tmp/long.sqlite
{
  schema; echo 'BEGIN;'
  for id in long1 long2 long3 long4; do
    worker $id 06:00:00 '' running
    echo "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<3000)
      INSERT INTO orchestration_v2_projection_turn_items SELECT '$id-i'||i,'$id','$id-r1',i,kind,'completed',at,
        json_object('startedAt',at,'completedAt',at,'input','make target'||i,'output',i||hex(zeroblob(1000)),'text','work goes on','exitCode',0)
      FROM (SELECT i,CASE i%2 WHEN 0 THEN 'command_execution' ELSE 'assistant_message' END AS kind,
        strftime('%Y-%m-%dT%H:%M:%fZ','2026-12-25T06:30:00Z','+'||i||' seconds') AS at FROM n);"
  done
  echo 'COMMIT;'
} | sqlite3 -bail "$db" || { echo 'long fixture failed' >&2; exit 2; }
at 07:20:30.000
for id in long1 long2 long3 long4; do want $id ''; same "$id name" "$(field $id name)" $id; done

# Current time, with a writer connected and rows only in the WAL.
db=$tmp/live.sqlite
mkfifo "$tmp/sql"
sqlite3 "$db" <"$tmp/sql" >/dev/null & writer=$!
exec 9>"$tmp/sql"
{
  echo 'PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;'
  schema
  worker live 00:00:00 '' running
  msg live 1 00:00:00 working
  now="strftime('%Y-%m-%dT%H:%M:%fZ','now')"
  echo "UPDATE orchestration_v2_projection_threads SET created_at=$now, updated_at=$now;"
  echo "UPDATE orchestration_v2_projection_runs SET requested_at=$now,
    payload_json=json_set(payload_json,'\$.requestedAt',$now,'\$.startedAt',$now);"
  echo "UPDATE orchestration_v2_projection_turn_items SET updated_at=$now,
    payload_json=json_set(payload_json,'\$.startedAt',$now,'\$.completedAt',$now);"
  echo ".shell touch '$tmp/ready'"
} >&9
for n in $(seq 50); do [ -e "$tmp/ready" ] && break; sleep 0.1; done
[ -e "$tmp/ready" ] || { echo 'WAL writer was not ready after 5 s' >&2; exit 2; }
before=$(shasum -a 256 "$db" "$db-wal")
scan 'live WAL' "$db"
want live ''
if [ "$(shasum -a 256 "$db" "$db-wal")" = "$before" ]; then pass; else fail 'live WAL: the scan changed the database'; fi

}

# judged ID SOURCE PROGRESS SECONDS CONFIDENCE: the decision and the due time it sets.
judged() {
  same "$1 source" "$(field "$1" source)" "$2"
  same "$1 progress" "$(field "$1" judgment.progress)" "$3"
  same "$1 seconds" "$(field "$1" judgment.seconds)" "$4"
  same "$1 confidence" "$(field "$1" judgment.confidence)" "$5"
  same "$1 due" "$(( $(field "$1" due) - $(field "$1" checked) ))" "$4"
}
# fell_back ID: the bad answer is gone and a safe local interval replaces it.
fell_back() {
  same "$1 source" "$(field "$1" source)" fallback
  same "$1 progress" "$(field "$1" judgment.progress)" unknown
  same "$1 confidence" "$(field "$1" judgment.confidence)" 0.0
  s=$(field "$1" judgment.seconds)
  if [ "${s:-0}" -ge 15 ] 2>/dev/null && [ "$s" -le 315 ]; then pass; else fail "$label: $1: unsafe interval '$s'"; fi
}
# make_provider NAME: an executable that answers from NAME.d/TASK and logs each call.
make_provider() {
  mkdir "$tmp/$1.d"
  cat >"$tmp/$1" <<SCRIPT
#!/bin/bash
task=\$(printf '%s' "\$MONITOR_EVIDENCE" | sed -n 's/.*"task":"\([a-z0-9_-]*\)".*/\1/p')
echo "\${task:-other}" >>'$tmp/calls'
printf '%s' "\$MONITOR_EVIDENCE" >"$tmp/evidence.\${task:-other}"
printf '%s' "\$MONITOR_MODEL" >'$tmp/model'
env >'$tmp/env'
echo 'RAW-STDERR sk-secret' >&2
[ "\$task" != hang ] || exec sleep 30
cat "$tmp/$1.d/\${task:-other}" 2>/dev/null || echo '{"progress":"advancing","confidence":0.5,"seconds":60}'
[ "\$task" != exits ]
SCRIPT
  chmod +x "$tmp/$1"
}
answer() { printf '%s' "$3" >"$tmp/$1.d/$2"; }
# called WANT: the tasks sent to a provider since the last check, sorted.
called() { same 'provider calls' "$(sort "$tmp/calls" 2>/dev/null | tr '\n' ' ')" "$1"; rm -f "$tmp/calls"; }
active() { worker "$1" -600 '' running "${2:-$1}"; msg "$1" 1 -5 working; }
# reason ID TEXT: the saved reason is one short sentence that contains TEXT and nothing from the adapter or its evidence.
reason() {
  r=$(field "$1" fallback_reason)
  case $r in *"$2"*.) pass ;; *) fail "$label: $1: want a reason with '$2', got '$r'" ;; esac
  case $r in *RAW-*|*sk-secret*|*fake-key*|*"$tmp"*) fail "$label: $1: unsafe reason '$r'" ;; *) pass ;; esac
  if [ ${#r} -le 120 ]; then pass; else fail "$label: $1: the reason has ${#r} characters"; fi
}
# past_is EXPRESSION WANT: a JSON query on the saved list of fallbacks.
past_is() {
  same "history $1" "$(sqlite3 :memory: "WITH h AS (SELECT key, value FROM json_each(CAST(readfile('$past') AS TEXT))) SELECT $1 FROM h" 2>&1)" "$2"
}
# later SECONDS: move the saved scan into the past instead of waiting.
later() {
  sqlite3 :memory: "SELECT json_group_array(json_set(value,'\$.checked',json_extract(value,'\$.checked')-$1,
    '\$.due',json_extract(value,'\$.due')-$1)) FROM json_each(CAST(readfile('$saved') AS TEXT))" >"$tmp/moved" &&
    [ -s "$tmp/moved" ] && cp "$tmp/moved" "$saved" || fail "$label: cannot move the saved scan"
}

provider() {
saved=$HOME/.local/state/t3-worker-monitor/latest.json past=$HOME/.local/state/t3-worker-monitor/fallbacks.json
make_provider one; make_provider two
one=$tmp/one two=$tmp/two hostile="O'Brien \"\$(touch $tmp/pwned2)\" 审查"
db=$tmp/judge.sqlite
{
  schema; echo 'BEGIN;'
  active fast; active normal; active slow; active loop; active hostile "$hostile"
  worker stuck -900 '' running
  cmd stuck 1 running -600 '' 'make private-target' ''
  worker verdict -900 -60 completed
  cmd verdict 1 running -600 '' 'npm run private-suite' ''
  msg verdict 2 -61 'Verdict: PASS.'
  worker approval -900 '' waiting
  item approval 1 approval_request waiting -600 '' '{"requestId":"a1","requestKind":"command","prompt":"Allow?"}'
  echo 'COMMIT;'
} | sqlite3 -bail "$db" || { echo 'provider fixture failed' >&2; exit 2; }
before=$(shasum -a 256 "$db")
answer one fast '{"progress":"waiting","confidence":0.93,"seconds":30}'
answer one normal '{"progress":"waiting","confidence":0.7,"seconds":90}'
answer one slow '{"progress":"advancing","confidence":0.8,"seconds":180}'
answer one loop '{"progress":"looping","confidence":0.99,"seconds":45}'
# These answers try to hide a hard signal.
for id in stuck verdict approval; do answer one $id '{"progress":"advancing","confidence":1.0,"seconds":180}'; done
everyone='fast loop normal other slow stuck '

scan 'one interval per worker' "$db" --provider "$one" --model model-a
judged fast "$one" waiting 30 0.93
judged normal "$one" waiting 90 0.7
judged slow "$one" advancing 180 0.8
want fast ''; want slow ''
same 'fast name' "$(field fast name)" fast
want loop investigate
want stuck check_command
same 'stuck signal' "$(field stuck signal)" check_command
want verdict handoff; same 'verdict source' "$(field verdict source)" rule
want approval waiting_input; same 'approval source' "$(field approval source)" rule
for id in fast stuck verdict; do same "$id reason" "$(field $id fallback_reason)" ''; done
called "$everyone"
same 'model name' "$(cat "$tmp/model")" model-a
same 'hostile task' "$(sqlite3 :memory: "SELECT json_extract(CAST(readfile('$tmp/evidence.other') AS TEXT),'\$.task')")" "$hostile"
same 'signal in evidence' "$(sqlite3 :memory: "SELECT json_extract(CAST(readfile('$tmp/evidence.stuck') AS TEXT),'\$.signal')")" check_command
same 'key in provider environment' "$(grep -c fake-key "$tmp/env")" 0
if [ ! -e "$tmp/pwned2" ]; then pass; else fail 'a title ran as a shell command'; fi
if [ ! -e "$saved" ]; then pass; else fail 'a scan without --record saved state'; fi

scan 'first recorded scan' "$db" --provider "$one" --model model-a --record
called "$everyone"
checked=$(field slow checked)
if [ -s "$saved" ]; then pass; else fail 'the recorded scan saved nothing'; fi
same 'private commands in saved state' "$(grep -rl 'private-' "$HOME" | wc -l | tr -d ' ')" 0
scan 'cached scan' "$db" --provider "$one" --model model-a --record
called ''
judged fast "$one" waiting 30 0.93
judged slow "$one" advancing 180 0.8
same 'slow checked' "$(field slow checked)" "$checked"
want loop investigate; want verdict handoff
later 60
scan '60 s later' "$db" --provider "$one" --model model-a --record
called 'fast loop other '
later 100
scan '160 s later' "$db" --provider "$one" --model model-a --record
called 'fast loop normal other '

scan 'other model' "$db" --provider "$one" --model model-b --record
called "$everyone"
same 'model name' "$(cat "$tmp/model")" model-b
answer two fast '{"progress":"advancing","confidence":0.6,"seconds":120}'
scan 'other executable' "$db" --provider "$two" --model model-b --record
called "$everyone"
judged fast "$two" advancing 120 0.6
want loop ''
same 'database hash' "$(shasum -a 256 "$db")" "$before"

# A new hard signal must not wait for the cached interval.
{
  echo "UPDATE orchestration_v2_projection_runs SET status='completed', completed_at=$(t -1) WHERE thread_id='slow';"
  cmd slow 2 running -400 '' 'npm test' ''
  echo "UPDATE orchestration_v2_projection_turn_items SET updated_at=$(t -300),
    payload_json=json_set(payload_json,'\$.startedAt',$(t -300),'\$.completedAt',$(t -300)) WHERE thread_id='normal';"
} | sqlite3 -bail "$db" || fail 'cannot add new signals'
scan 'new signals' "$db" --provider "$two" --model model-b --record
want slow handoff; same 'slow source' "$(field slow source)" rule
want normal quiet
called 'normal '

rm -f "$saved"
if "$bin" --db "$db" --provider "$one" --record --at 2026-12-25T07:25:00.000Z --json >/dev/null 2>&1; then
  fail '--record with --at: want a nonzero exit'; else pass; fi
if [ ! -e "$saved" ]; then pass; else fail '--record with --at saved state'; fi
label='--record with --at'; called ''
scan 'missing executable' "$db" --provider "$tmp/no-such-provider"
fell_back fast; reason fast 'could not start'
want slow handoff; same 'slow reason' "$(field slow fallback_reason)" ''
scan 'local rules' "$db" --provider local --record
same 'local reason' "$(field fast fallback_reason)" ''; same 'local progress' "$(field fast judgment.progress)" unknown
if [ ! -e "$past" ]; then pass; else fail 'a scan without a recorded fallback saved a history'; fi
rm -f "$saved"

# One bad answer per worker; "good" shows that a bad neighbour does not matter.
db=$tmp/bad.sqlite
bad='notjson empty prose nofield low high fraction textual negative over nan label nulls array exits limited code'
answer one notjson '{"progress":"waiting",'
answer one empty ''
answer one limited '{"failure":"http_429"}'
answer one code '{"failure":"RAW-CODE sk-secret"}'
answer one prose 'RAW-OUTPUT sk-secret {"progress":"waiting","confidence":0.9,"seconds":90}'
answer one nofield '{"progress":"waiting","confidence":0.9}'
answer one low '{"progress":"waiting","confidence":0.9,"seconds":14}'
answer one high '{"progress":"waiting","confidence":0.9,"seconds":316}'
answer one fraction '{"progress":"waiting","confidence":0.9,"seconds":90.5}'
answer one textual '{"progress":"waiting","confidence":0.9,"seconds":"90"}'
answer one negative '{"progress":"waiting","confidence":-0.1,"seconds":90}'
answer one over '{"progress":"waiting","confidence":1.01,"seconds":90}'
answer one nan '{"progress":"waiting","confidence":NaN,"seconds":90}'
answer one label '{"progress":"RAW-LABEL","confidence":0.9,"seconds":90}'
answer one nulls '{"progress":null,"confidence":null,"seconds":null}'
answer one array '[{"progress":"waiting","confidence":0.9,"seconds":90}]'
answer one exits '{"progress":"waiting","confidence":0.9,"seconds":90}'
answer one good '{"progress":"waiting","confidence":0.9,"seconds":90}'
{ schema; for id in $bad good hang; do active $id; done; } | sqlite3 -bail "$db" || exit 2
start=$SECONDS
scan 'bad answers' "$db" --provider "$one"
if [ $((SECONDS - start)) -le 15 ]; then pass; else fail "a hung provider held the scan for $((SECONDS - start)) s"; fi
for id in $bad hang; do fell_back $id; want $id ''; done
judged good "$one" waiting 90 0.9; same 'good reason' "$(field good fallback_reason)" ''
for id in notjson empty prose nofield fraction textual nulls array; do reason $id 'invalid JSON'; done
reason low delay; reason high delay; reason negative confidence; reason over confidence; reason label 'progress label'
reason exits 'exit code 1'; reason hang 'timed out'; reason limited 'HTTP 429'; reason code 'unknown failure code'; reason nan ''
same 'different reasons' "$(for id in notjson low over label exits hang limited code; do field $id fallback_reason; echo; done | sed '/^$/d' | sort -u | wc -l | tr -d ' ')" 8
if [ ! -e "$past" ]; then pass; else fail 'a scan without --record saved a history'; fi

# The history holds one entry for each failed attempt, oldest first, and survives a recovery.
db=$tmp/history.sqlite
{ schema; active limited; active good; } | sqlite3 -bail "$db" || exit 2
again() { scan "$1" "$db" --provider "$one" --model model-a --record; }
rm -f "$tmp/calls"
again 'first failure'; fell_back limited; called 'good limited '
first=$(field limited fallback_reason)
past_is 'count(*)' 1
past_is "group_concat((SELECT group_concat(key) FROM (SELECT key FROM json_each(h.value) ORDER BY key)))" checked,fallback_reason,id,model,name,provider,run
past_is "json_extract(value,'\$.id','\$.run','\$.name','\$.model','\$.provider','\$.fallback_reason','\$.checked')" \
  "[\"limited\",\"limited-r1\",\"limited\",\"model-a\",\"$one\",\"$first\",$(field limited checked)]"
again 'cached failure'; called ''; same 'cached reason' "$(field limited fallback_reason)" "$first"; past_is 'count(*)' 1
sqlite3 :memory: "SELECT json_group_array(json_remove(value,'\$.fallback_reason')) FROM json_each(CAST(readfile('$saved') AS TEXT))" >"$tmp/moved"
cp "$tmp/moved" "$saved"
again 'older fallback'; called ''; reason limited 'older scan'; past_is 'count(*)' 1
answer one limited '{"failure":"http_503"}'
later 400
again 'second failure'; called 'good limited '; reason limited 'HTTP 503'
past_is "group_concat(json_extract(value,'\$.fallback_reason') LIKE '%HTTP 503%')" 0,1
answer one limited '{"progress":"waiting","confidence":0.9,"seconds":90}'
later 400
again recovery; judged limited "$one" waiting 90 0.9
same 'recovered reason' "$(field limited fallback_reason)" ''; past_is 'count(*)' 2
sqlite3 :memory: "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<100) SELECT json_group_array(json_object('id','old'||i,
  'run','r','name','n','model','m','provider','p','checked',i,'fallback_reason','x')) FROM n" >"$past"
answer one limited '{"failure":"http_429"}'
later 400
again 'full history'
past_is "count(*)||' '||json_extract(max(CASE key WHEN 0 THEN value END),'\$.id')||' '||json_extract(max(CASE key WHEN 99 THEN value END),'\$.id')" '100 old2 limited'
}

# The provider may choose any whole second from 15 to 315.
intervals() {
saved=$HOME/.local/state/t3-worker-monitor/latest.json
rm -f "$saved" "$tmp/calls"
make_provider pace
pace=$tmp/pace db=$tmp/pace.sqlite
seconds='15 16 30 45 75 100 120 195 314 315'
{
  schema
  for n in $seconds; do active every$n; done
  active jump; active steady; active finishing; active asking; active silent
} | sqlite3 -bail "$db" || { echo 'interval fixture failed' >&2; exit 2; }
choose() { answer pace "$1" "{\"progress\":\"advancing\",\"confidence\":0.8,\"seconds\":$2}"; }
rescan() { scan "$1" "$db" --provider "$pace" --model model-a --record; }
for n in $seconds; do choose every$n $n; done
for id in jump steady finishing asking silent; do choose $id 315; done

rescan 'every interval'
for n in $seconds; do judged every$n "$pace" advancing $n 0.8; done
judged jump "$pace" advancing 315 0.8
rm -f "$tmp/calls"

# The other workers leave, so that only the workers below can call the provider.
sqlite3 "$db" "UPDATE orchestration_v2_projection_threads SET archived_at=$(t -1) WHERE thread_id LIKE 'every%'"
choose jump 15
later 290
rescan '290 s into 315 s'
called ''
judged jump "$pace" advancing 315 0.8
later 25
rescan '315 s expired'
called 'asking finishing jump silent steady '
judged jump "$pace" advancing 15 0.8
judged steady "$pace" advancing 315 0.8
choose jump 315
later 15
rescan '15 s expired'
called 'jump '
judged jump "$pace" advancing 315 0.8

# Hard signals arrive while the 315 s interval is still cached.
choose silent 15
{
  echo "UPDATE orchestration_v2_projection_runs SET status='completed', completed_at=$(t -1) WHERE thread_id='finishing';"
  cmd finishing 2 running -400 '' 'npm test' ''
  item asking 2 approval_request waiting -1 '' '{"requestId":"a1","requestKind":"command","prompt":"Allow?"}'
  echo "UPDATE orchestration_v2_projection_turn_items SET updated_at=$(t -300),
    payload_json=json_set(payload_json,'\$.startedAt',$(t -300),'\$.completedAt',$(t -300)) WHERE thread_id='silent';"
} | sqlite3 -bail "$db" || fail 'cannot add new signals'
rescan 'signals during 315 s'
want finishing handoff; same 'finishing source' "$(field finishing source)" rule
want asking waiting_input; same 'asking source' "$(field asking source)" rule
want silent quiet; judged silent "$pace" advancing 15 0.8
want steady ''; judged steady "$pace" advancing 315 0.8
called 'silent '
}

case $only in all|core) core ;; esac
case $only in all|provider) provider ;; esac
case $only in all|intervals) intervals ;; esac
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
