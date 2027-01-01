#!/bin/bash
# Synthetic tests of guidance signals through the monitor command.
# Usage: ./verify-guidance.sh [--only rules|background|leads|judged|cache|repeated] [/absolute/path/to/monitor]
# Needs only macOS bash 3.2 and sqlite3 (3.38+). Reads no real sessions and calls no real model.
set -u
here=$(cd "$(dirname "$0")" && pwd)
only=all
if [ "${1:-}" = --only ]; then only=${2:-}; shift 2 || exit 2; fi
case $only in all|rules|background|leads|judged|cache|repeated) ;; *) echo 'use --only rules, background, leads, judged, cache or repeated' >&2; exit 2 ;; esac
bin=${1:-$here/monitor}
[ -x "$bin" ] || { echo "not executable: $bin" >&2; exit 2; }
tmp=$(mktemp -d "${TMPDIR:-/tmp}/worker-guidance.XXXXXX") || exit 2
trap 'rm -rf "$tmp"' EXIT
export HOME=$tmp/home
unset NACE_API_KEY
mkdir "$HOME"
saved=$HOME/.local/state/t3-worker-monitor/latest.json
out=$tmp/out.json passed=0 failed=0 label=setup

pass() { passed=$((passed + 1)); }
fail() { failed=$((failed + 1)); echo "FAIL: $*" >&2; }
q() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"; }
# HH:MM:SS on the test day, or -N seconds from now -> SQL timestamp; empty -> NULL.
t() {
  case $1 in
    '') printf NULL ;;
    -*) printf "strftime('%%Y-%%m-%%dT%%H:%%M:%%fZ','now','%s seconds')" "$1" ;;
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
CREATE TABLE orchestration_v2_projection_provider_threads(provider_thread_id TEXT, thread_id TEXT,
  last_run_ordinal INTEGER, payload_json TEXT, updated_at TEXT);
SQL
}
# thread ID PARENT CREATED [PROJECT]: PARENT '' makes a lead.
thread() {
  relation=NULL; [ -z "$2" ] || relation="'subagent'"
  parent=NULL; [ -z "$2" ] || parent=$(q "$2")
  echo "INSERT INTO orchestration_v2_projection_threads VALUES($(q "$1"),$(q "$1"),$(t "$3"),$(t "$3"),NULL,NULL,
    json_object('projectId','${4:-project-1}','lineage',json_object('parentThreadId',$parent,'relationshipToParent',$relation,'rootThreadId',coalesce($parent,$(q "$1")))));"
}
# run ID ORDINAL REQUESTED STARTED ENDED STATUS [PROVIDER]
run() {
  echo "INSERT INTO orchestration_v2_projection_runs VALUES($(q "$1-r$2"),$(q "$1"),$2,'$6',$(t "$3"),$(t "$5"),
    json_object('providerInstanceId','${7:-codex}','providerThreadId','pt-$1','requestedAt',$(t "$3"),'startedAt',$(t "$4"),'completedAt',$(t "$5")));"
}
# item ID ORDINAL TYPE STATUS START END EXTRA_JSON [UPDATED] [RUN_ORDINAL]
item() {
  echo "INSERT INTO orchestration_v2_projection_turn_items VALUES($(q "$1-i$2"),$(q "$1"),$(q "$1-r${9:-1}"),$2,'$3','$4',
    $(t "${8:-${6:-$5}}"),json_patch(json_object('type','$3','startedAt',$(t "$5"),'completedAt',$(t "$6")),$(q "$7")));"
}
cmd() { item "$1" "$2" command_execution "$3" "$4" "$5" "{\"input\":\"$6\",\"output\":\"$7\"}" "${8:-}" "${9:-1}"; }
msg() { item "$1" "$2" assistant_message completed "$3" "$3" "{\"text\":\"$4\"}" '' "${5:-1}"; }
# ask ID ORDINAL TIME INTENT TEXT [SENDER]: an instruction to this thread.
ask() { item "$1" "$2" user_message completed "$3" "$3" "{\"messageId\":\"$1-m$2\",\"inputIntent\":\"$4\",\"createdBy\":\"${6:-user}\",\"text\":\"$5\"}"; }
approve() { item "$1" "$2" approval_request "$3" "$4" "$5" "{\"requestId\":\"$1-a$2\",\"requestKind\":\"command\",\"prompt\":\"PRIVATE-approval\"}"; }
# limit ID ORDINAL TIME RESET: a usage-limit failure as T3 0.1.17 records it.
limit() {
  item "$1" "$2" error failed "$3" "$3" '{"title":"Usage limit reached","failure":{"class":"usage_limit","code":"usageLimitExceeded","message":"PRIVATE-limit"}}'
  [ -z "$4" ] || echo "UPDATE orchestration_v2_projection_turn_items SET payload_json=json_set(payload_json,'\$.failure.resetAt',$(t "$4")) WHERE turn_item_id='$1-i$2';"
}
load() { sqlite3 -bail "$db" || { echo "fixture failed: $label" >&2; exit 2; }; }

json() { sqlite3 :memory: "SELECT $1 FROM (SELECT CAST(readfile('$out') AS TEXT) AS j)" 2>/dev/null; }
scan() {
  label=$1; shift
  if ! "$bin" --db "$db" "$@" --json >"$out" 2>"$tmp/err"; then
    fail "$label: exit was not 0: $(head -c 400 "$tmp/err")"; : >"$out"; return
  fi
  if [ "$(json "json_valid(j) AND json_type(j)='array'")" = 1 ]; then pass
  else fail "$label: stdout is not a JSON array: $(head -c 400 "$out")"; fi
}
at() { scan "$1" --at "2026-12-25T$1.000Z"; }
field() {
  json "(SELECT coalesce(group_concat(coalesce(json_extract(value,'\$.$2'),'<no $2>'),','),'absent')
    FROM json_each(j) WHERE json_extract(value,'\$.id')='$1')"
}
same() { if [ "$2" = "$3" ]; then pass; else fail "$label: $1: want '$3', got '$2'"; fi; }
want() { same "$1" "$(field "$1" code)" "$2"; }
# Every signal needs advice, and no private text may reach a report or saved state.
advised() { same "$1 has advice" "$([ -n "$(field "$1" advice)" ] && echo yes)" yes; }
clean() {
  same 'private text in the report' "$(grep -c PRIVATE "$out")" 0
  same 'private text in saved state' "$(grep -rl PRIVATE "$HOME" 2>/dev/null | wc -l | tr -d ' ')" 0
}

# nudge ID ORDINAL TIME: a steer that Lookout sent through MCP.
nudge() {
  item "$1" "$2" user_message completed "$3" "$3" \
    '{"messageId":"own","inputIntent":"steer","createdBy":"agent","creationSource":"mcp","text":"[Lookout] PRIVATE-nudge"}'
}

# These use their own project: a command's history covers only the project's 40 newest threads.
# claims ID TEXT: an active worker whose command still runs, and what it said last.
claims() {
  thread "$1" root 07:00:00 project-3; run "$1" 1 07:00:00 07:00:01 '' running
  cmd "$1" 1 running 07:20:00 '' "make $1" 'step 9' 07:24:50; msg "$1" 2 07:24:00 "$2"
}
# delegated ID ITEM_STATUS: a lead that assigned a task to worker ID at 07:10.
delegated() {
  closed=; [ "$2" = running ] || closed=07:20:05
  thread "$1-lead" '' 07:00:00 project-3; run "$1-lead" 1 07:00:00 07:00:01 '' running
  item "$1-lead" 1 subagent "$2" 07:10:00 "$closed" "{\"childThreadId\":\"$1\",\"origin\":\"app_owned\",\"title\":\"$1\",\"prompt\":\"PRIVATE-task\"}"
  msg "$1-lead" 2 07:24:50 working
  thread "$1" "$1-lead" 07:10:00 project-3
}
# assigned ID ITEM_STATUS CHILD_STATUS TEXT: a worker whose only run ended at 07:20.
assigned() {
  delegated "$1" "$2"; run "$1" 1 07:10:00 07:10:01 07:20:00 "$3"
  msg "$1" 1 07:19:50 "$4"
}
# awaits ID ORDINAL TIME RUN_ORDINAL: the worker asked T3 to wake it when its background work ends.
awaits() {
  item "$1" "$2" dynamic_tool completed "$3" "$3" \
    '{"toolName":"mcp__t3-code__t3_background_wait","input":{"taskIds":["b1"],"waiting":true}}' '' "$4"
}
# woken ID CHILD_STATUS TEXT: a worker that waited in its first run, then ended its second at 07:20.
woken() {
  delegated "$1" running; run "$1" 1 07:10:00 07:10:01 07:14:00 completed; awaits "$1" 1 07:13:50 1
  msg "$1" 2 07:13:55 'I will report when the suite ends.'
  run "$1" 2 07:15:00 07:15:01 07:20:00 "$2"; msg "$1" 3 07:19:50 "$3" 2
}
# reconciled ID COUNT: how many reports about this assignment, on its worker or its lead, ask to reconcile it.
reconciled() {
  same "$1 reconcile" "$(json "(SELECT count(*) FROM json_each(j) WHERE json_extract(value,'\$.code')='reconcile'
    AND json_extract(value,'\$.id') IN ('$1','$1-lead'))")" "$2"
}

rules() {
db=$tmp/rules.sqlite label='rule fixture'
{
  schema; echo 'BEGIN;'
  thread root '' 06:00:00; run root 1 06:00:00 06:00:01 '' running; msg root 1 07:24:50 working

  # Accepted without a provider start (case 02). The request itself is not a start.
  thread unstarted root 07:24:00; run unstarted 1 07:24:00 '' '' starting claudeAgent
  ask unstarted 1 07:24:00 turn_start PRIVATE-brief agent
  thread latestart root 07:20:00; run latestart 1 07:20:00 07:23:00 '' running claudeAgent
  msg latestart 1 07:24:50 working
  # A queued follow-up behind an active run is waiting its turn.
  thread queued root 07:00:00; run queued 1 07:00:00 07:00:01 '' running claudeAgent
  msg queued 1 07:24:50 working; run queued 2 07:20:00 '' '' queued claudeAgent

  # codex-a is still limited; codex-b reset at 07:10; codex-c has worked again since.
  for p in a b c; do
    thread limited$p root 07:00:00; run limited$p 1 07:00:00 07:00:01 07:05:00 failed codex-$p
    thread next$p root 07:20:00; run next$p 1 07:20:00 '' '' starting codex-$p
  done
  limit limiteda 1 07:05:00 09:00:00; limit limitedb 1 07:05:00 07:10:00; limit limitedc 1 07:05:00 09:00:00
  thread recovered root 07:12:00; run recovered 1 07:12:00 07:12:01 07:15:00 completed codex-c
  msg recovered 1 07:14:00 done
  # A limit on codex-d that only happens after the scan time.
  thread limitedd root 07:00:00; run limitedd 1 07:00:00 07:00:01 07:30:00 failed codex-d; limit limitedd 1 07:30:00 09:00:00
  thread nextd root 07:20:00; run nextd 1 07:20:00 '' '' starting codex-d

  # Permission stops (cases 03 and 10). All of them are already resolved.
  for id in friction twice spread pending; do
    thread $id root 07:00:00; run $id 1 07:00:00 07:00:01 '' running; msg $id 9 07:24:50 working
  done
  approve friction 1 completed 07:16:00 07:16:05; approve friction 2 completed 07:19:00 07:19:05; approve friction 3 completed 07:22:00 07:22:05
  approve twice 1 completed 07:19:00 07:19:05; approve twice 2 completed 07:22:00 07:22:05
  approve spread 1 completed 07:05:00 07:05:05; approve spread 2 completed 07:19:00 07:19:05; approve spread 3 completed 07:22:00 07:22:05
  approve pending 1 completed 07:16:00 07:16:05; approve pending 2 completed 07:19:00 07:19:05; approve pending 3 waiting 07:22:00 ''

  # T3 may omit the start time of a request.
  thread undated root 07:00:00; run undated 1 07:00:00 07:00:01 '' running; msg undated 9 07:24:50 working
  for n in 1 2 3; do approve undated $n completed 07:2$n:00 07:2$n:05; done
  echo "UPDATE orchestration_v2_projection_turn_items SET payload_json=json_remove(payload_json,'\$.startedAt') WHERE thread_id='undated' AND type='approval_request';"
  # Two approvals in one run and one in the next are the same friction.
  thread split root 07:00:00; run split 1 07:16:00 07:16:01 07:20:00 completed; run split 2 07:21:00 07:21:01 '' running
  approve split 1 completed 07:17:00 07:17:05; approve split 2 completed 07:18:00 07:18:05
  item split 3 approval_request completed 07:22:00 07:22:05 '{"requestId":"split-a3","requestKind":"command"}' '' 2
  msg split 4 07:24:50 working 2

  # A verdict while the command still runs is ready to read. These other openings are not verdicts.
  claims says-pass 'PASS. No findings.'
  claims says-bold '**Verdict: PASS** at abc123.'
  claims says-pending 'Verdict: PASS, pending command does not block.'
  claims says-twice 'Nothing is pending in the diff. Verdict: PASS. No questions are pending.'
  claims says-running 'Verdict: PASS. The full suite is still running in the background and does not block this verdict.'
  claims says-nonblocking 'Verdict: PASS. Background suite is still running (non-blocking).'
  claims says-merge 'Verdict: PASS. Ready to merge now. The full suite does not block.'
  claims says-handing 'Verdict: PASS. I am handing this back; full suite does not block.'
  claims later 'Verdict will follow once the tests finish.'
  claims undecided 'Verdict: pending. Waiting for the full suite.'
  claims phase 'Pass 1 is done. Running pass 2 now.'
  claims tally 'Pass: 40 of 120 files so far.'
  claims digging 'Fail in one test, I am investigating it now.'
  claims planning 'Approved the plan. Now running the tests.'

  # The worker ended but its assignment stayed open (cases 11 and 19).
  assigned done running completed 'PASS. No findings.'
  assigned broke running failed 'The provider stopped.'
  assigned rerunning running completed 'I fixed the code and started the focused unit test rerun.'
  cmd rerunning 0 running 07:12:00 '' 'make rerunning' ''
  assigned closed completed completed 'PASS. No findings.'
  # Ended its turn to wait for a background command, which will wake it.
  assigned parked running completed 'There was no failure so far. I will report the counts when the run ends.'
  assigned resumed running completed 'PASS. No findings.'
  run resumed 2 07:23:00 07:23:01 '' running; msg resumed 2 07:24:50 working 2
  assigned leftover running completed 'PASS. No findings.'; cmd leftover 0 running 07:12:00 '' 'make leftover' ''

  # Ended its turn with a command still open, but without a result.
  assigned launched running completed 'Launched the full suite (task 42); awaiting completion notification.'
  assigned i-launched running completed 'I launched the full suite (task 42).'
  assigned started running completed 'Started the full suite (task 42).'
  for id in launched i-launched started; do cmd $id 0 running 07:12:00 '' "make $id" 'step 9' 07:24:50; done
  # A wait counts only for the run that registered it.
  woken woke-done completed 'Verdict: PASS. No findings.'; woken woke-broke failed 'The provider stopped.'
  assigned registered running completed 'The suite has 40 files.'; awaits registered 0 07:19:40 1
  # A cancellation can release one task while a second task is still awaited.
  for id in cancelled partial; do
    delegated "$id" running; run "$id" 1 07:10:00 07:10:01 07:20:00 completed
    item "$id" 1 dynamic_tool completed 07:17:00 07:17:01 \
      '{"toolName":"t3_background_wait","input":{"taskIds":["b1","b2"]}}'
    item "$id" 2 dynamic_tool completed 07:18:00 07:18:01 \
      '{"toolName":"t3_background_wait","input":{"taskIds":["b1"],"waiting":false}}'
    msg "$id" 4 07:19:50 'The suite passed.'
  done
  item cancelled 3 dynamic_tool completed 07:19:00 07:19:01 \
    '{"toolName":"t3_background_wait","input":{"taskIds":["b2"],"waiting":false}}'

  # Both edits and changing results break a repeated-command streak.
  footer=$(printf 'coverage line %.0s' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25)
  for id in edited told-again looped improving footer; do
    thread $id root 07:00:00 project-3; run $id 1 07:00:00 07:00:01 '' running
    result='Tests: 3 failed, 925 passed'; [ $id != footer ] || result="$result $footer"
    cmd $id 1 failed 07:23:00 07:23:10 "test $id" "$result"
    result='Tests: 3 failed, 925 passed'
    case $id in improving|footer) result='Tests: 1 failed, 927 passed' ;; esac
    [ $id != footer ] || result="$result $footer"
    cmd $id 3 failed 07:23:40 07:23:50 "test $id" "$result"
    cmd $id 5 running 07:24:40 '' "test $id" ''
  done
  for n in 2 4; do
    item edited $n file_change completed 07:2$((n / 2 + 2)):20 07:2$((n / 2 + 2)):21 '{"fileName":"a.swift"}'
    ask told-again $n 07:2$((n / 2 + 2)):20 steer 'try again'
  done

  # A verdict sat unread while a duplicate suite ran (case 01).
  thread verdict root 07:00:00; run verdict 1 07:00:00 07:00:01 07:20:00 completed
  cmd verdict 1 running 07:06:00 '' 'npm test PRIVATE-suite' ''; msg verdict 2 07:19:50 'PRIVATE-verdict PASS.'

  # Three earlier runs of this command took 100 s each (case 07).
  thread history root 06:00:00; run history 1 06:00:00 06:00:01 06:30:00 completed
  for n in 1 2 3; do cmd history $n completed 06:0$n:00 06:0$((n + 1)):40 'make suite' ok; done
  thread stalled root 07:00:00; run stalled 1 07:00:00 07:00:01 '' running; cmd stalled 1 running 07:20:00 '' 'make suite' ''
  # Its own lead, so that the shared command is not a duplicate.
  thread chatty '' 07:00:00; run chatty 1 07:00:00 07:00:01 '' running; cmd chatty 1 running 07:15:00 '' 'make suite' 'step 9' 07:24:50
  thread unknown root 07:00:00; run unknown 1 07:00:00 07:00:01 '' running; cmd unknown 1 running 07:20:00 '' 'make novel' ''
  thread elsewhere '' 07:00:00 project-2; run elsewhere 1 07:00:00 07:00:01 '' running; cmd elsewhere 1 running 07:20:00 '' 'make suite' ''
  echo 'COMMIT;'
} | load
before=$(shasum -a 256 "$db")

at 07:24:59; want unstarted ''
at 07:25:00
want unstarted not_started; advised unstarted
want latestart ''
same 'queued follow-up' "$(field queued code | grep -c not_started)" 0
want nexta quota; advised nexta
want nextb not_started
want nextc not_started
want nextd not_started
want friction permissions; advised friction
want twice ''
want spread ''
want pending waiting_input
want split permissions
want undated permissions
for id in says-pass says-bold says-pending says-twice says-running says-nonblocking says-merge says-handing; do want $id handoff; done
for id in launched i-launched started; do want $id ''; done
for id in later undecided phase tally digging planning; do want $id ''; done
for id in done broke woke-done woke-broke cancelled; do reconciled $id 1; done
for id in closed parked resumed leftover registered partial; do reconciled $id 0; done
want leftover handoff
want rerunning check_command
want verdict handoff; advised verdict
want edited ''; want told-again ''; want improving ''; want footer ''; want looped repeat
want stalled slow; advised stalled
want chatty ''
want unknown check_command
want elsewhere check_command
want root ''
clean
# Time travel to each edge.
at 07:20:59; reconciled done 0
at 07:21:00; reconciled done 1
at 07:22:00; want latestart not_started
at 07:24:59; want stalled check_command
at 07:21:59; want stalled ''
at 07:22:00; want stalled check_command
at 07:26:00; want friction permissions
at 07:27:00; want friction ''
same 'database hash' "$(shasum -a 256 "$db")" "$before"

# One damaged old error row in another project must not stop every scan.
db=$tmp/damaged.sqlite label='damaged fixture'
{
  schema
  thread sound '' 07:00:00; run sound 1 07:00:00 07:00:01 '' running; msg sound 1 07:24:50 working
  thread waits '' 07:20:00; run waits 1 07:20:00 '' '' starting
  thread old '' 06:00:00 project-9; run old 1 06:00:00 06:00:01 06:01:00 failed; limit old 1 06:01:00 ''
  echo "UPDATE orchestration_v2_projection_turn_items SET updated_at='2026-12-01T06:01:00.000Z',payload_json='not-json' WHERE turn_item_id='old-i1';"
} | load
at 07:25:00; want sound ''; want waits not_started
}

# roster ID TIME PAYLOAD [ORDINAL] [PROVIDER_THREAD] [THREAD]: what T3 lists now as background work.
# T3 overwrites this row, so it says nothing about the past.
roster() {
  echo "INSERT INTO orchestration_v2_projection_provider_threads VALUES('${5:-pt-$1}','${6:-$1}',${4:-1},$(q "$3"),$(t "$2"));"
}
# waiter ID START END OPEN_OR_CLOSED [WAIT_STATUS] [CLOSED_AT]: a worker that ended its run while its lead is idle.
# Its launch command is already completed, as T3 records a command that moved to the background.
waiter() {
  thread "$1-lead" '' "$2"; run "$1-lead" 1 "$2" "$2" "$2" completed
  item "$1-lead" 1 subagent "$4" "$2" "${6:-}" "{\"childThreadId\":\"$1\",\"origin\":\"app_owned\",\"title\":\"$1\",\"prompt\":\"PRIVATE-task\"}"
  thread "$1" "$1-lead" "$2"; run "$1" 1 "$2" "$2" "$3" completed
  cmd "$1" 1 completed "$2" "$2" 'PRIVATE-suite' 'Command running in background with ID: b1'
  [ "${5:-}" = none ] || item "$1" 2 dynamic_tool "${5:-completed}" "$3" "$3" \
    '{"toolName":"mcp__t3-code__t3_background_wait","input":{"taskIds":["b1"],"waiting":true},"output":{"structuredContent":{"matched":["b1"],"unmatched":[]}}}'
  msg "$1" 3 "$3" 'The suite is still running, with no failures so far. I will report the counts when it ends.'
}
# parked ID CODE: one report, from the first run, that shows a background wait and came from a local rule.
parked() {
  want "$1" "$2"; same "$1 background" "$(field "$1" background)" 1
  same "$1 source" "$(field "$1" source)" rule; same "$1 run" "$(field "$1" run)" "$1-r1"
}

# On 2026-12-26 a worker waited 30 minutes for its test run, and no scan showed it.
background() {
db=$tmp/background.sqlite label='background fixture'; make_model; rm -f "$tmp/calls" "$saved"
none='{"pendingBackgroundTasks":[]}' task='{"pendingBackgroundTasks":[{"taskId":"b1","kind":"command","awaited":true}]}'
{
  schema; echo 'BEGIN;'
  waiter healthy 06:00:00 06:20:00 completed completed 07:30:00
  # The list is empty now that the work is over. A replay must not read it as history.
  roster healthy 07:30:00 "$none"
  waiter closed 06:00:00 06:20:00 completed completed 06:30:00
  waiter unregistered 06:00:00 06:20:00 running none
  waiter refused 06:00:00 06:20:00 running failed
  waiter unmatched 06:00:00 06:20:00 running
  echo "UPDATE orchestration_v2_projection_turn_items SET payload_json=json_set(payload_json,'$.output.structuredContent.matched',json('[]')) WHERE turn_item_id='unmatched-i2';"
  waiter released 06:00:00 06:20:00 running
  item released 4 dynamic_tool completed 06:20:00 06:20:00 '{"toolName":"t3_background_wait","input":{"taskIds":["b1"],"waiting":false},"output":{"structuredContent":{"matched":[],"unmatched":["b1"]}}}'
  waiter partly 06:00:00 06:20:00 running
  item partly 4 dynamic_tool completed 06:20:00 06:20:00 '{"toolName":"t3_background_wait","input":{"taskIds":["b1","b2"]}}'
  item partly 5 dynamic_tool completed 06:20:00 06:20:00 '{"toolName":"t3_background_wait","input":{"taskIds":["b1"],"waiting":false}}'
  waiter woken 06:00:00 06:20:00 running
  run woken 2 06:40:00 06:40:00 '' running; msg woken 9 06:49:50 working 2
  echo 'COMMIT;'
} | load
at 06:19:59; same 'healthy background' "$(field healthy background)" 0
at 06:21:01; parked healthy ''
at 06:50:00; parked healthy ''; parked partly ''
for id in closed unregistered refused released unmatched; do want $id absent; done
same 'woken run' "$(field woken run)" woken-r2; same 'woken background' "$(field woken background)" 0
clean
scan 'no model for a wait' --at 2026-12-25T06:50:00.000Z --provider "$tmp/model" --model fake
parked healthy ''; called 'woken '
# The limit counts from the end of the worker's turn.
at 07:19:59; parked healthy ''
at 07:20:00; parked healthy background_slow; advised healthy
for id in closed unregistered refused released; do want $id absent; done
same 'woken background' "$(field woken background)" 0
at 07:29:59; parked healthy background_slow
at 07:30:01; want healthy absent

# A live scan finds the wait by another route, and repeated scans still call no model.
unknown='norow other nofield nulled damaged oldrun otherpt otherthread stale emptied'
db=$tmp/background-live.sqlite label='live background fixture'
{
  schema
  waiter recent -2400 -1800 running; roster recent -1800 "$task"
  waiter overdue -4300 -3700 running; roster overdue -3700 "$task"
  # Only an explicit empty list for this exact run, unchanged for two minutes, shows that the work is gone.
  waiter gone -900 -180 running; roster gone -180 "$none"
  waiter fresh -900 -90 running; roster fresh -90 "$none"
  for id in $unknown; do waiter $id -900 -180 running; done
  # A list from before the turn ended is out of date. One that has just emptied may still wake the worker.
  roster stale -240 "$none"; roster emptied -60 "$none"
  roster other -180 '{"pendingBackgroundTasks":[{"taskId":"b9","kind":"monitor"}]}'
  roster nofield -180 '{}'; roster nulled -180 '{"pendingBackgroundTasks":null}'; roster damaged -180 'not-json'
  roster oldrun -180 "$none" 0; roster otherpt -180 "$none" 1 pt-else; roster otherthread -180 "$none" 1 pt-otherthread else
} | load
for n in first second; do
  scan "$n live wait" --provider "$tmp/model" --model fake --record
  parked recent ''; parked overdue background_slow; parked gone background_missing; advised gone
  for id in fresh $unknown; do parked $id ''; done
  called ''; clean
done
# The same database read as a replay must ignore the list.
scan 'replay ignores the list' --at "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"
parked gone ''; parked overdue background_slow
}

# left ID TEXT [STATUS]: a lead whose turn ended at 06:20, with a command still open that started at 06:19:20.
left() {
  thread "$1" '' 06:00:00 "project-$1"; run "$1" 1 06:00:00 06:00:01 06:20:00 "${3:-completed}"
  cmd "$1" 1 running 06:19:20 '' "make $1" ''; msg "$1" 2 06:19:50 "$2"
}
# idle ID CODE: one report from a local rule about an idle lead's open command.
idle() {
  want "$1" "$2"; same "$1 idle lead" "$(field "$1" lead_wait)" 1; same "$1 source" "$(field "$1" source)" rule
}

# On 2027-01-01 a lead ended its turn to wait for a test that never ended. No scan showed it for more than three hours.
leads() {
db=$tmp/leads.sqlite label='lead fixture'; make_model; rm -f "$tmp/calls" "$saved"
interim='Running the expanded suite. I will check the results once it finishes.'
private='{"label":"PRIVATE-label","reason":"PRIVATE-reason","url":"PRIVATE-url"}'
{
  schema; echo 'BEGIN;'
  for id in stalled long printed usual newer queued delegating delegated late settled later snoozed woken archived old stopped resumed approving asking sharing linking; do left $id "$interim"; done
  for id in failed interrupted cancelled; do left $id "$interim" $id; done
  left reported 'Done. The preview is ready on port 4947.'
  left silent ''; left finished "$interim"
  echo "UPDATE orchestration_v2_projection_turn_items SET updated_at=$(t 06:40:00),status='completed',
    payload_json=json_set(payload_json,'\$.completedAt',$(t 06:40:00)) WHERE turn_item_id='finished-i1';"
  # This command was open for the whole turn. That time does not count.
  echo "UPDATE orchestration_v2_projection_turn_items SET updated_at=$(t 06:01:00),
    payload_json=json_set(payload_json,'\$.startedAt',$(t 06:01:00)) WHERE turn_item_id='long-i1';
    UPDATE orchestration_v2_projection_turn_items SET updated_at=$(t 06:30:00) WHERE turn_item_id='printed-i1';"
  # This command usually takes ten minutes.
  thread history '' 05:00:00 project-usual; run history 1 05:00:00 05:00:01 05:30:00 completed
  cmd history 1 completed 05:10:00 05:20:00 'make usual' ok; msg history 2 05:29:00 Done.
  run newer 2 06:25:00 06:25:01 06:26:00 completed; msg newer 3 06:25:50 "$interim" 2
  run queued 2 06:25:00 '' '' queued
  for id in delegating delegated late; do
    case $id in delegating) state=running ended= ;; delegated) state=completed ended=06:10:00 ;; late) state=completed ended=06:30:00 ;; esac
    item $id 3 subagent $state 06:05:00 "$ended" "{\"childThreadId\":\"$id-child\",\"title\":\"child\",\"prompt\":\"PRIVATE-task\"}"
  done
  put() { echo "UPDATE orchestration_v2_projection_threads SET payload_json=json_set(payload_json,'\$.$2',$3) WHERE thread_id='$1';"; }
  for id in settled later; do put $id settledOverride "'settled'"; done
  put settled settledAt "$(t 06:20:30)"; put later settledAt "$(t 07:30:00)"
  put snoozed snoozedUntil "$(t 08:00:00)"; put woken snoozedUntil "$(t 06:21:00)"
  echo "UPDATE orchestration_v2_projection_threads SET archived_at=$(t 06:20:30) WHERE thread_id='archived';
    UPDATE orchestration_v2_projection_runs SET completed_at='2026-12-24T06:20:30.000Z' WHERE thread_id='old';"
  # T3 keeps a turn as completed if the stop came after its end. An earlier turn's stop says nothing about this one.
  item stopped 3 run_interrupt_request completed 06:36:00 06:36:00 '{"message":"PRIVATE-stop"}'
  run resumed 0 05:50:00 05:50:01 05:55:00 interrupted
  item resumed 3 run_interrupt_request completed 05:55:00 05:55:00 '{"message":"PRIVATE-stop"}' '' 0
  # The turn ended while T3 waited for an approval, which came at 06:40, or for an answer, which never came.
  approve approving 3 completed 06:19:55 06:40:00
  item asking 3 user_input_request waiting 06:19:55 '' '{"requestId":"asking-q","questions":"PRIVATE-question"}'
  # The same for a secret, which came at 06:40, and for a link.
  item sharing 3 secret_request completed 06:19:55 06:40:00 "$private"
  item linking 3 link_request waiting 06:19:55 '' "$private"
  # A worker that ended the same way keeps its own rule.
  thread child stalled 06:00:00 project-child; run child 1 06:00:00 06:00:01 06:20:00 completed
  cmd child 1 running 06:19:20 '' 'make child' ''; msg child 2 06:19:50 "$interim"
  busy_at() { thread "$1" '' 06:00:00 "project-$1"; run "$1" 1 06:00:00 06:00:01 '' running; msg "$1" 2 "$2" working; }
  busy_at working 06:34:50
  # Such a request changes nothing for a worker or an active lead.
  item child 3 link_request waiting 06:19:55 '' "$private"; item working 3 secret_request waiting 06:34:55 '' "$private"
  echo 'COMMIT;'
} | load
waiting='stalled long printed usual delegated later silent stopped resumed'
hidden='reported settled snoozed archived old failed interrupted cancelled delegating'
at 06:19:59; want stalled ''; same 'an active lead' "$(field stalled lead_wait)" 0
# The open command shows from the end of the turn, without a signal.
at 06:20:59; for id in $waiting newer queued finished; do idle $id ''; done
for id in $hidden late woken; do want $id absent; done
for id in approving asking sharing linking; do idle $id waiting_input; advised $id; same "$id age" "$(field $id approval_age)" 64; done
at 06:22:00; idle woken ''; same 'quiet time' "$(field stalled quiet)" 120; same 'quiet since the turn' "$(field long quiet)" 120
want child check_command; same 'worker rule' "$(field child lead_wait)" 0; same 'worker quiet' "$(field child quiet)" 160
at 06:34:59; for id in $waiting late finished; do idle $id ''; done
at 06:35:00
for id in stalled long delegated later woken silent finished stopped resumed; do idle $id lead_command; advised $id; done
# An open request comes first, however long the command has been quiet.
for id in approving asking sharing linking; do idle $id waiting_input; done
want working ''; same 'an active lead quiet' "$(field working quiet)" 10; same 'an active lead request' "$(field working approval_age)" 0
for id in printed usual late; do idle $id ''; done
for id in $hidden newer; do want $id absent; done
want queued not_started; same 'queued turn' "$(field queued lead_wait)" 0
clean
scan 'no model for an idle lead' --at 2026-12-25T06:35:00.000Z --provider "$tmp/model" --model fake
idle stalled lead_command; idle printed ''; idle asking waiting_input; idle linking waiting_input; called 'child working '
at 06:35:59; idle stopped lead_command
at 06:36:00; want stopped absent
at 06:39:59; idle approving waiting_input; idle sharing waiting_input
# The approval or the secret is activity, so the quiet time starts again.
at 06:40:01; want finished absent
for id in approving sharing; do idle $id ''; same "$id quiet" "$(field $id quiet)" 1; done
at 06:54:59; for id in approving sharing; do idle $id ''; done
at 06:55:00; for id in approving sharing; do idle $id lead_command; done
for id in asking linking; do idle $id waiting_input; done; want stopped absent; clean
# A worker's late result is activity too.
at 06:44:59; idle printed ''; idle late ''; at 06:45:00; idle printed lead_command; idle late lead_command
at 06:49:19; idle usual ''; at 06:49:20; idle usual lead_command

# An answer about the active run does not outlive its turn, and repeated scans call no model.
db=$tmp/leads-live.sqlite label='live lead fixture'; rm -f "$tmp/calls"
# Nothing but the end of the turn changes in "steady", so only its state can retire the answer.
{ schema; busy ended ''; busy steady ''; cmd steady 3 running -4 '' 'make steady' ''; msg steady 4 -2 "$interim"; } | load
answer ended overbuild 0.95; answer steady overbuild 0.95
rescan() { scan "$1" --provider "$tmp/model" --model fake --record; }
rescan 'active lead'; want ended overbuild; want steady overbuild; called 'ended steady '
{
  echo "UPDATE orchestration_v2_projection_runs SET status='completed',completed_at=$(t -1);"
  cmd ended 3 running -4 '' 'make ended' ''; msg ended 4 -2 "$interim"
} | load
for n in first second; do rescan "$n scan after the turn"; for id in ended steady; do idle $id ''; same 'streak' "$(field $id streak.steps)" 0; done; called ''; done

# The same database as it changes: a long wait, then an open approval, its answer, and a stop.
db=$tmp/leads-stop.sqlite label='stopped lead fixture'
quiet() { thread "$1" '' -2000; run "$1" 1 -2000 -1999 -1000 completed; cmd "$1" 1 running -1100 '' "make $1" ''; msg "$1" 2 -1050 "$interim"; }
{ schema; for id in halted blocked linked; do quiet $id; done; } | load
rescan 'long waits'; for id in halted blocked linked; do idle $id lead_command; done
{ approve blocked 3 waiting -5 ''; item linked 3 link_request waiting -5 '' "$private"; } | load
rescan 'open requests'; idle halted lead_command; for id in blocked linked; do idle $id waiting_input; done
echo "UPDATE orchestration_v2_projection_turn_items SET status='completed',updated_at=$(t -1),payload_json=json_set(payload_json,'\$.completedAt',$(t -1)) WHERE turn_item_id IN ('blocked-i3','linked-i3');" | load
item halted 3 run_interrupt_request completed -1 -1 '{"message":"PRIVATE-stop"}' | load
for n in first second; do rescan "$n scan after the stop"; want halted absent; for id in blocked linked; do idle $id ''; done; done
called ''; clean
}

# A fake model. It answers from answers/TASK, logs each call and keeps the evidence it was given.
make_model() {
  mkdir -p "$tmp/answers"
  cat >"$tmp/model" <<SCRIPT
#!/bin/bash
task=\$(printf '%s' "\$MONITOR_EVIDENCE" | sed -n 's/.*"task":"\([a-z0-9_-]*\)".*/\1/p')
echo "\${task:-other}" >>'$tmp/calls'
printf '%s' "\$MONITOR_EVIDENCE" >"$tmp/evidence.\${task:-other}"
cat "$tmp/answers/\${task:-other}" 2>/dev/null || echo '{"progress":"advancing","confidence":0.5,"seconds":315}'
SCRIPT
  chmod +x "$tmp/model"
}
# answer TASK LABEL CONFIDENCE [SECONDS]
answer() { printf '{"progress":"%s","confidence":%s,"seconds":%s}' "$2" "$3" "${4:-315}" >"$tmp/answers/$1"; }
called() { same 'model calls' "$(sort "$tmp/calls" 2>/dev/null | tr '\n' ' ')" "$1"; rm -f "$tmp/calls"; }
evidence() { sqlite3 :memory: "SELECT $2 FROM (SELECT CAST(readfile('$tmp/evidence.$1') AS TEXT) AS e)" 2>/dev/null; }
# told TASK FIELD TEXT: this evidence field contains the text.
told() { same "$1 $2 has $3" "$(evidence "$1" "instr(json_extract(e,'\$.$2'),'$3')>0")" 1; }
# busy ID [PARENT]: a healthy active thread with a brief.
busy() {
  thread "$1" "${2-lead}" -600; run "$1" 1 -600 -599 '' running
  ask "$1" 1 -600 turn_start "PRIVATE-brief-$1" agent; msg "$1" 2 -5 "PRIVATE-work-$1"
}

judged() {
db=$tmp/judged.sqlite label='judged fixture'
make_model; rm -f "$tmp/calls"
labels='scope overbuild enough delegation review_scope risk'
{
  schema; echo 'BEGIN;'
  busy lead ''
  # Delegation is judged on a lead, so it gets its own.
  busy delegation ''; busy weak-delegation ''
  for id in scope overbuild enough review_scope risk; do busy $id; busy weak-$id; done
  busy hidden; cmd hidden 3 running -400 '' 'make PRIVATE-target' ''
  echo "UPDATE orchestration_v2_projection_turn_items SET updated_at=$(t -400),
    payload_json=json_set(payload_json,'\$.startedAt',$(t -400),'\$.completedAt',$(t -400)) WHERE turn_item_id='hidden-i2';"
  busy steered; ask steered 3 -4 steer 'PRIVATE-new-direction'; msg steered 4 -3 PRIVATE-work-after
  busy hostile; ask hostile 3 -4 steer "\$(touch $tmp/pwned) \`touch $tmp/pwned\` '; DROP TABLE orchestration_v2_projection_runs;-- 审查"
  # Ordinary words about credentials stay readable. Values that look like credentials do not.
  for id in plain bearer parser header apikey authorization jwt urls field cut pem; do busy $id; done
  ask bearer 3 -4 steer 'Fix the bearer authentication flow in Transport.swift'
  ask bearer 4 -4 steer 'Check bearer handling and expiry in OAuth'
  ask bearer 5 -4 steer 'Verify bearer credentials validation'
  ask parser 3 -4 steer 'Refactor keyjson_helper_v2 parser'
  ask apikey 3 -4 steer 'Header Authorization: ApiKey supersecret99999999'
  ask authorization 3 -4 steer 'Header Authorization: Bearer supersecret99999999'
  ask jwt 3 -4 steer 'Use eyJhbGciOiJIUzI1NiJ9.eyJzdXBlcnNlY3JldCI6MX0.EXAMPLE_supersecret99999999 here'
  ask urls 3 -4 steer 'Compare postgres://localhost/dev with postgres://admin:supersecret9999@prod/db'
  ask plain 3 -4 steer 'Review the OAuth \"token\" handling in Transport.swift: check expiry'
  ask plain 4 -4 steer 'Rename the \"secret\" and \"password\" labels in Form.swift: use sentence case'
  ask header 3 -4 steer 'Header X-API-Key: supersecret99999999'
  item field 3 command_execution completed -4 -4 '{"input":"cat field","output":"{\"password\": \"supersecret99999999\"}"}'
  cmd cut 3 completed -4 -4 'cat cut' "token=$(printf 'supersecret%.0s' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15)"
  cmd pem 3 completed -4 -4 'cat pem' "-----BEGIN EXAMPLE----- $(printf 'supersecret%.0s' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15) -----END EXAMPLE-----"
  busy long; ask long 3 -4 steer PRIVATE-long
  echo "UPDATE orchestration_v2_projection_turn_items SET payload_json=json_set(payload_json,'\$.text',
    replace(hex(zeroblob(100000)),'00','审查')) WHERE turn_item_id IN ('long-i1','long-i3');"
  echo 'COMMIT;'
} | load
for id in $labels; do answer $id $id 0.85; answer weak-$id $id 0.84; done
answer hidden enough 1.0; answer steered invented 1.0

start=$SECONDS
scan 'guidance labels' --provider "$tmp/model" --model fake
if [ $((SECONDS - start)) -le 10 ]; then pass; else fail "$label: took $((SECONDS - start)) s"; fi
for id in $labels; do want $id $id; advised $id; want weak-$id ''; done
want hidden check_command
want steered ''; same 'invented label' "$(field steered source)" fallback
same 'one call for each thread' "$(sort "$tmp/calls" | uniq -d | wc -l | tr -d ' ')" 0
clean

for key in brief direction goal work; do
  same "evidence has $key" "$(evidence scope "json_type(e,'\$.$key')")" text
done
told scope brief PRIVATE-brief-scope
told scope goal PRIVATE-brief-lead
told scope work PRIVATE-work-scope
told steered brief PRIVATE-brief-steered
told steered direction PRIVATE-new-direction
told hostile direction 审查
told plain direction Transport.swift
told plain direction Form.swift
for text in 'Fix the bearer' 'Check bearer' 'Verify bearer'; do told bearer direction "$text"; done
told parser direction keyjson_helper_v2
for id in header apikey authorization jwt urls field cut pem; do same "$id credential in evidence" "$(grep -c supersecret "$tmp/evidence.$id")" 0; done
if [ ! -e "$tmp/pwned" ]; then pass; else fail "$label: an instruction ran as a shell command"; fi
same 'long evidence is valid JSON' "$(evidence long 'json_valid(e)')" 1
size=$(wc -c <"$tmp/evidence.long" 2>/dev/null | tr -d ' ')
if [ "${size:-999999}" -le 32768 ]; then pass; else fail "$label: evidence is ${size:-missing} bytes"; fi

# The local rules alone must never claim a judgment about scope.
rm -f "$tmp/calls"
scan 'local rules'
for id in $labels; do want $id ''; done
called ''
}

cache() {
db=$tmp/cache.sqlite label='cache fixture'
make_model; rm -f "$tmp/calls" "$saved"
{
  schema; busy lead ''; for id in changed failing idle nudged worked; do busy $id; done
  # Lookout's own steer must not look like activity to a thread that has gone quiet.
  thread ignored '' -600; run ignored 1 -600 -599 '' running; msg ignored 1 -400 working
  nudge ignored 2 -10
} | load
for id in changed failing idle nudged worked; do answer $id scope 0.95; done
rescan() { scan "$1" --provider "$tmp/model" --model fake --record; }

rescan 'first scan'
want ignored quiet
called 'changed failing idle ignored lead nudged worked '
for id in changed failing idle nudged worked; do want $id scope; done
clean
rescan 'nothing changed'
called ''
want idle scope; want changed scope

# Lookout's own steer is not a new instruction, even though a real one is.
nudge nudged 3 -1 | load
answer nudged advancing 0.9
rescan 'own steer'
called ''
want nudged scope

# New instructions or new work make the old judgment stale at once.
{
  ask changed 3 -1 steer PRIVATE-steer
  ask failing 3 -1 steer PRIVATE-steer
  msg worked 3 -1 PRIVATE-more-work
} | load
answer changed advancing 0.9; answer worked advancing 0.9
echo 'not json' >"$tmp/answers/failing"
rescan 'evidence changed'
called 'changed failing worked '
want changed ''; want worked ''
want failing ''; same 'failing source' "$(field failing source)" fallback
want idle scope
told changed direction PRIVATE-steer
clean

rescan 'settled again'
want changed ''; want worked ''; want idle scope
called ''
"$bin" --status >"$out" 2>/dev/null; label='saved status'; want idle scope; clean

# Drex answered 30s ago and its chosen 15s interval has passed. Keep the original
# answer and timestamp without another call until new evidence or the age limit.
db=$tmp/expiry.sqlite label='expiry fixture'; rm -f "$saved"
{ schema; busy healthy ''; busy unresolved ''; } | load
answer healthy advancing 0.95 15; answer unresolved overbuild 0.95 15
rescan 'before expiry'
stamp=$(($(date +%s)-30))
sqlite3 :memory: "SELECT json_group_array(json_set(value,'\$.provider','drex','\$.source','drex','\$.model','fake',
  '\$.checked',$stamp,'\$.due',$stamp+15)) FROM json_each(CAST(readfile('$saved') AS TEXT))" >"$tmp/seed" && cp "$tmp/seed" "$saved" || fail 'expiry seed'
offline 'unchanged past chosen interval'
for id in healthy unresolved; do
  same "$id assessment" "$(field $id source)" drex
  same "$id checked" "$(field $id checked)" "$stamp"
  same "$id due" "$(field $id due)" "$((stamp+315))"
done
want unresolved overbuild
msg healthy 3 -1 more-work | load
offline 'new work after chosen interval'
same 'healthy rechecked' "$(field healthy source)" fallback
same 'local key failure explained' "$(field healthy fallback_reason)" 'The Drex API key contains a line break.'
want unresolved overbuild
sqlite3 :memory: "SELECT json_group_array(json_set(value,'\$.checked',$stamp-315,'\$.due',$stamp))
  FROM json_each(CAST(readfile('$saved') AS TEXT))" >"$tmp/seed" && cp "$tmp/seed" "$saved" || fail 'age limit seed'
offline 'warning reached age limit'
same 'unresolved rechecked' "$(field unresolved source)" fallback

# New output from the same open command keeps a Drex alert until its next assessment. A new command does not.
# Drex cannot be called here: the key is invalid, so the monitor stops before the request.
db=$tmp/stream.sqlite label='stream fixture'; rm -f "$saved"
{ schema; for id in loop drift moved; do busy $id ''; cmd $id 3 running -4 '' "make $id" one; done; } | load
answer loop looping 0.95; answer drift overbuild 0.95; answer moved looping 0.95
rescan 'before streaming'
want loop investigate; want drift overbuild; want moved investigate
sqlite3 :memory: "SELECT json_group_array(json_set(value,'\$.provider','drex','\$.source','drex','\$.model','fake'))
  FROM json_each(CAST(readfile('$saved') AS TEXT))" >"$tmp/seed" && cp "$tmp/seed" "$saved" || fail "$label: cannot seed"
for n in 1 2 3; do
  {
    echo "UPDATE orchestration_v2_projection_turn_items SET updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now'),
      payload_json=json_set(payload_json,'\$.output','line $n') WHERE turn_item_id IN ('loop-i3','drift-i3');"
    [ $n != 1 ] || { echo "UPDATE orchestration_v2_projection_turn_items SET status='completed' WHERE turn_item_id='moved-i3';"; cmd moved 4 running -0 '' 'make other' ''; }
  } | load
  label="streamed line $n"
  NACE_API_KEY=$'invalid\nkey' "$bin" --db "$db" --provider drex --model fake --record --json >"$out" 2>/dev/null || fail "$label: exit was not 0"
  want loop investigate; same 'loop source' "$(field loop source)" drex
  want drift overbuild; want moved ''
done
}

# offline LABEL: a Drex scan that stops before any request, because the key is invalid.
offline() {
  label=$1
  NACE_API_KEY=$'invalid\nkey' "$bin" --db "$db" --provider drex --model fake --record --json >"$out" 2>/dev/null || fail "$label: monitor failed"
}

# age SECONDS [ID]: move the saved scan, or one row of it, into the past. `observed` stays, so this is not a pause between scans.
age() {
  sqlite3 :memory: "SELECT json_group_array(json(CASE WHEN json_extract(value,'\$.id') LIKE '${2:-%}' THEN json_replace(value,
    '\$.checked',json_extract(value,'\$.checked')-($1),'\$.due',json_extract(value,'\$.due')-($1),
    '\$.streak.first',max(0,json_extract(value,'\$.streak.first')-($1)),'\$.streak.last',max(0,json_extract(value,'\$.streak.last')-($1)),
    '\$.streak.judged',max(0,json_extract(value,'\$.streak.judged')-($1))) ELSE value END))
    FROM json_each(CAST(readfile('$saved') AS TEXT))" >"$tmp/seed" && cp "$tmp/seed" "$saved" || fail "$label: cannot age the saved scan"
}
# reseed ID FIELD SQL: set one field of a saved row. ID % means every row.
reseed() {
  sqlite3 :memory: "SELECT json_group_array(json(CASE WHEN json_extract(value,'\$.id') LIKE '$1'
    THEN json_set(value,'\$.$2',$3) ELSE value END)) FROM json_each(CAST(readfile('$saved') AS TEXT))" >"$tmp/seed" &&
    cp "$tmp/seed" "$saved" || fail "$label: cannot reseed"
}

# unseen ID SECONDS: this row's last scan was that long ago, as after sleep.
unseen() { reseed "$1" observed "json_extract(value,'\$.observed')-$2"; }

# Three weak overbuild answers in a row, as Drex gave on 2026-12-26: 0.239, 0.386 and 0.601 within 169 s.
repeated() {
db=$tmp/repeated.sqlite label='repeated fixture'; rm -f "$saved"
make_model; rm -f "$tmp/calls"
moving='match solo weak edge early mixed risky failed told hidden local short paused dozed noitem nofirst twice newrun model provider parent strong'
still='same stream talk waits'
{
  schema; busy lead ''; busy solo ''
  for id in $moving $still; do [ $id = solo ] || busy $id; done
  ask hidden 3 -4 steer 'Header X-API-Key: supersecret99999999'
  for id in same talk; do cmd $id 3 completed -4 -4 "make $id" one; done
  cmd stream 3 running -4 '' 'make stream' one
  item waits 3 subagent running -4 '' '{"childThreadId":"child","origin":"app_owned","title":"child","prompt":"PRIVATE-task"}'
} | load
# step N: every moving thread runs another command or, in step 2, edits a file. The others only talk or print more.
step() {
  {
    for id in $moving; do
      if [ $1 = 2 ]; then item $id 12 file_change completed -0 -0 '{"fileName":"PRIVATE-file"}'
      elif [ $id$1 = match0 ]; then cmd match 0 completed -0 -0 'make step-0' ok # T3 numbers items from zero.
      else cmd $id $((10 + $1)) completed -0 -0 "make step-$1" ok; fi
    done
    for id in stream talk waits; do msg $id $((10 + $1)) -0 "PRIVATE-note-$1"; done
    echo "UPDATE orchestration_v2_projection_turn_items SET updated_at=$(t -0),
      payload_json=json_set(payload_json,'\$.output','line $1') WHERE turn_item_id IN ('stream-i3','waits-i3');"
  } | load
}
rescan() { scan "$1" --provider "$tmp/model" --model fake --record; }
all() { for id in $moving $still; do answer $id overbuild "$1" 75; done; answer early overbuild 0.6; answer short overbuild "$1" 15; }

step 0; all 0.239; answer strong overbuild 0.85 75; answer twice advancing 0.6 75
rescan 'first weak answer'
for id in $moving $still; do [ $id = strong ] || want $id ''; done
want strong overbuild

age 81; age -41 short; step 1
all 0.386; answer strong advancing 0.9 75; answer mixed advancing 0.6 75; answer risky risk 0.6 75
echo 'not json' >"$tmp/answers/failed"
approve local 4 waiting -0 '' | load
rescan 'second weak answer'
for id in $moving $still; do [ $id = local ] || want $id ''; done
want local waiting_input; same 'failed source' "$(field failed source)" fallback

# A pause between scans starts the count again, even when the scan after it only reuses the answer.
rm -f "$tmp/calls"; unseen dozed 100
rescan 'cached after a pause'
called ''

age 88; age -48 short; age 60 twice; age 120 failed; unseen paused 100; unseen solo 45; step 2
for id in model provider parent; do reseed $id $id "'other'"; done
reseed noitem streak.item 0; reseed nofirst streak.first 0
{
  echo "UPDATE orchestration_v2_projection_turn_items SET status='completed' WHERE turn_item_id='local-i4';
    UPDATE orchestration_v2_projection_runs SET status='completed',completed_at=$(t -0) WHERE run_id='newrun-r1';"
  run newrun 2 -0 -0 '' running; cmd newrun 20 completed -0 -0 'make new' ok '' 2
  ask told 20 -0 steer PRIVATE-steer; cmd told 21 completed -0 -0 'make told' ok
} | load
all 0.601; answer weak overbuild 0.49 75; answer edge overbuild 0.5 75; answer strong advancing 0.9 75
rescan 'third weak answer'
for id in match solo edge; do want $id repeated_overbuild; advised $id; done
for id in $moving $still; do case $id in match|solo|edge) ;; *) want $id '' ;; esac; done
for id in match $still told short paused dozed noitem nofirst twice newrun; do same "$id was assessed" "$(field $id judgment.confidence)" 0.601; done
same 'one long answer' "$(( $(date +%s) - $(field early checked) >= 169 ))" 1
clean

rm -f "$tmp/calls"
rescan 'cached alert'
called ''
want match repeated_overbuild; want early ''; want same ''

# New work makes the alert stale at once, but the next assessment keeps its time.
stamp=$(field match checked); step 3
rescan 'new work before the next assessment'
called ''
want match ''; want solo ''; same 'match checked' "$(field match checked)" "$stamp"

# An interruption starts the count again: two answers after it are not enough.
age 80
rescan 'fourth weak answer'
want match repeated_overbuild
for id in mixed risky failed local; do want $id ''; same "$id was assessed" "$(field $id judgment.confidence)" 0.601; done

# Drex keeps an unchanged answer after its interval. New work whose assessment fails ends the alert.
reseed % provider "'drex'"; reseed % source "'drex'"; age 80
stamp=$(sqlite3 :memory: "SELECT json_extract(value,'\$.checked') FROM json_each(CAST(readfile('$saved') AS TEXT)) WHERE json_extract(value,'\$.id')='match'")
offline 'Drex alert held'
want match repeated_overbuild; same 'match source' "$(field match source)" drex; same 'match checked' "$(field match checked)" "$stamp"
for id in $still; do want $id ''; done
step 4
offline 'Drex failed'
want match ''; same 'match source' "$(field match source)" fallback
}

case $only in all|rules) rules ;; esac
case $only in all|background) background ;; esac
case $only in all|leads) leads ;; esac
case $only in all|judged) judged ;; esac
case $only in all|cache) cache ;; esac
case $only in all|repeated) repeated ;; esac
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
