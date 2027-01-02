# T3 worker monitor

Local Mac monitor for **T3 Code 0.1.17** workers and lead threads. By default it watches active runs every 15 seconds using local rules—with no network calls, no hosted model, and no messages sent. The optional background service can also send short guidance to a worker or lead in T3 when `--steer` is enabled. It never answers an approval, cancels a command, retries work, or changes T3 settings.

See the [Lookout overview](../README.md) for the menu bar icon and standalone disk monitoring. Lookout is an independent project, not affiliated with T3 Code, Anomaly (Blood), or Nace (Drex).

## Prerequisites and quick start

- **Target**: Apple silicon Mac running **macOS 15 or later**.
- **Blood 0.0.23** ([Blood releases](https://github.com/anomalyco/blood/releases)) and macOS system tools (`sqlite3`, `launchctl`, and `curl` if you enable Drex).
- **Optional Swift helper**: Xcode command line tools (`xcode-select --install`) are needed only if you enable [Send guidance in T3](#send-guidance-in-t3) (`./service.sh login` / `--steer`) or install the menu bar icon. No Rust toolchain is required.
- **T3 Code 0.1.17 private schema caveat**: reads `~/.t3/userdata/statev2.sqlite` (override with `--db PATH`) using the macOS SQLite CLI in safe, read-only mode including committed WAL data. It depends on T3's internal projection schema—recheck after T3 updates.

For a fresh install of the local worker monitor together with the menu bar icon from the repository root:

```sh
./install.sh --dry-run worker
./install.sh worker
```

Loaded jobs keep their current version and settings. Worker-only installs do not require the standalone `lookout` CLI: inspect status from the menu bar icon, `./worker-monitor/service.sh status`, or `~/.local/bin/t3-worker-monitor --status`. Stop anytime from the repository root with `./worker-monitor/service.sh stop` and `./menu-bar/service.sh stop`.

## Manual scans

Run from the `worker-monitor/` directory. Blood 0.0.23 and macOS system tools are sufficient.

```sh
blood build -o monitor
./monitor
./monitor --json
./monitor --at 2026-12-25T07:23:00.000Z
./monitor --at 2026-12-25T08:30:00.000Z
```

Historical scans (`--at`) reconstruct visible work using recorded starts and ends. Intermediate output, past process state, and overwritten titles cannot be recovered. Run historical scans locally unless explicitly evaluating a provider. Manual scans, including replays, never send messages in T3.

## Background operation

Run from `worker-monitor/` after building `monitor`:

```sh
./service.sh start local
./service.sh status
./monitor --status | jq '.[] | {name,code,source,judgment,checked,due}'
./service.sh stop
```

`start` installs the compiled binary under `~/.local/bin/t3-worker-monitor` and a per-user LaunchAgent (`local.t3-worker-monitor`). `stop` unloads the job and moves its plist out of `LaunchAgents` to `~/.local/state/t3-worker-monitor/disabled.plist`. A different pre-existing command stays intact. After stopping a previous job, a new build can install a versioned copy in the state directory.

The job runs at login and every 15 seconds while awake, with no concurrent instances. It saves the latest JSON array and 60 rotating minute slots under `~/.local/state/t3-worker-monitor`. Empty arrays mean no observed work. Check the latest file's modification time and launchd's last exit code if the job seems inactive. Stop before changing provider or `--steer` mode. A one-off scan ignores the cache unless run with `--record`.

## Send guidance in T3

Guidance delivery is off by default. To enable it, install the Xcode command line tools (`xcode-select --install`) so `service.sh` can build the optional Swift helper (`lookout-steer`). With T3 running, sign in once through the local approval page. Choose an access level that covers the leads to monitor: a login with less access than a lead [cannot send it anything](#access-denied). If T3 asks for a sign-in code, see **Settings → Sharing & access**. The helper saves the login in macOS Keychain. Sign in again after it expires or if T3 changes its server port.

```sh
blood build -o monitor
./service.sh login
# Stop the existing worker job first if one is running.
./service.sh start --steer local
```

For scope judgments, use `./service.sh start --steer drex drex-max-v2.5` with the model setup below. To return to observation only, stop the worker job and start it without `--steer`. Manual scans, including replays, never send messages.

Each sweep checks local facts even when a model decision is cached. It selects one concern per run. Guidance is a prompt to check the evidence—it does not establish that time was wasted.

| Observation | Who hears about it |
| --- | --- |
| Result ready with an outstanding command | The lead can read the result and check whether the command matters. |
| No start after a minute, or a finished run left its assignment open | The lead checks the last result, account recovery, and any remaining work before replacing anyone. A recent provider limit is a clue only. |
| A worker is waiting for approval, on this Mac or on a [linked machine](#workers-on-linked-machines) | The lead hears on the first eligible sweep and every two minutes until the approval clears. |
| A worker on a [linked machine](#stalled-work-on-linked-machines) shows no new progress for five minutes | The lead checks the log, process or result there. The wait can be normal. |
| A worker's question has waited a minute, or a run asked for three approvals in ten minutes, even if resolved | The lead checks for a path that is already allowed. A thread with an open request cannot receive a message. |
| Identical pending commands under one lead, overlapping assignments, or review outside scope | The lead checks ownership, the original request, and whether the issue also occurs on the base version. |
| A lead ended its turn without a result, and its command has been quiet for 15 minutes | The lead checks the command's log, process or result, once. |
| Extra work, drift, or enough evidence to answer | The worker checks the latest request and whether another step could change the answer. A concrete safety risk goes directly to the lead to explain. |
| Extra work suspected on several steps in a row | The lead decides which remaining step could change the outcome, then justifies it or wraps up. Required checks, real bug fixes, and safety work stay. |
| Repeated failures, a setup problem, or a quiet command | The worker checks what actually started, its log, prerequisites, and the last result. The lead hears about an unresolved issue after two minutes without progress. |

An active lead doing its own work gets guidance directly. Lookout can wake a normally finished lead for an outstanding assignment or, once, for [its own open command](#a-command-left-open-by-a-lead). It uses T3's steer mode for running threads and queues a turn only for an idle lead. It checks again before sending. T3 can change runs between the last check and receipt; a mismatched receipt is unconfirmed.

A command with two quiet minutes, a run with three quiet minutes, or three repeated commands can warrant a check. Lookout compares one outstanding command with recent successful runs in the same project. Three times the usual duration raises a stronger warning. The local process check includes child CPU use, so busy commands normally get more time. Missing matches, shell wrappers, and remote builds limit what it can tell. A gap in scans or several tasks going quiet together delays intervention.

Run `lookout alerts` for the advice and delivery outcome. The menu marks unfamiliar signals with a general flag. In `latest.json`, `steered` means T3 accepted guidance during a run and `notified` means it accepted a new lead turn. Neither proves the recipient acted. A held message includes the reason. If delivery is unavailable, check T3 and the login. `access denied` means that the [login has less access than the lead](#access-denied). A refusal usually means that the run changed. An uncertain send is never blindly repeated. A local record in `steering.json` limits repeated messages, including across restarts.

### Access denied

T3 rejects a message to a thread that has more access than the sender. If you approved Lookout's login with less than full access and a lead runs with full access, every message to that lead fails. T3 checks this before it stores the message, so nothing was sent. Lookout records `denied`, shows `access denied`, and tries at most three times.

It does not fix itself, and Lookout never changes access. To fix it, run `./service.sh login` again and choose an access level that covers your leads. New alerts then go out. An alert that already failed three times stays closed.

To see whether this affects you, also for workers on linked machines, which have no row in the report:

```sh
jq '[.incidents[] | select(.outcome == "denied")] | length' ~/.local/state/t3-worker-monitor/steering.json
```

T3 uses the same error code when a thread's access changes during the send. The message may have arrived then, so that outcome stays unconfirmed and is not repeated. With T3 0.1.18, earlier versions of Lookout recorded every rejection as unconfirmed.

### A command left open by a lead

A lead can start a command, end its turn and wait for the result. If that command never ends, nothing may wake the lead. The report and the menu show such a command from the end of the turn, with the time since its last activity. This is information only.

After 15 quiet minutes, the report marks it as `lead_command`. With `--steer`, Lookout then starts one turn in that thread and asks the lead to check the log, process or result. This is not proof of a stall. The message says to leave the command alone if it is still making progress, and not to start a second copy.

- **Quiet time:** It counts from the end of the turn, or from later output. If the same command has passed before in the project, it must also run for three times its usual duration. CPU use does not delay the check, because an endless loop is busy too. For a message, the Mac must have been awake, with Lookout running, for all 15 minutes.
- **What counts:** Only the latest turn of a top-level thread, if it ended normally within the last day and its last message gives no result. A newer or queued turn, an open assignment, and a settled, snoozed or archived thread all rule it out. So does a stop, also one that came after the turn ended.
- **Open requests:** If that turn still waits for an approval, an answer, a secret or a link from you, the report shows `waiting_input` instead. That request is yours, so Lookout sends nothing. The quiet time starts again once it is closed.
- **Before the message:** Lookout reads T3's records again. It sends nothing if the command ended or printed something, the turn was stopped, a request is open, background work waits for you (such as a sign-in), or you wrote to the thread. Then it asks the running T3, and sends nothing if a newer turn exists, even one that already ended, or if a subagent is pending.
- **Repeats:** A turn gets one message at most, also after a restart or an unconfirmed send. Only a send that certainly failed is tried again, up to three times.
- **Limits:** T3 can start a turn of its own just after the last check, so the message can arrive late. A command from an older turn is not shown. Claude leads may not be covered, because T3 can record their background commands as finished.

No model takes part, and the command does not affect the signals of other runs.

### Worker approvals

With `--steer`, Lookout tells the lead to deal with a worker's approval at once. The lead should use the access and evidence it already has, or replace the worker safely, and then check that the approval cleared. It should not ask you to judge a command or approve one for you. If something genuinely blocks the work, it should explain what in plain words. Lookout itself never answers or cancels the request, changes permissions, or calls a model for this.

Before each message, Lookout confirms in T3 that the same request is still open in the worker's current run. Approvals that are due together share one message. A new approval does not wait for other guidance or repeat an alert about an earlier one. Lookout stops when the request clears or the run ends. It also stops for that approval after an unconfirmed send or three failed sends in a row. It waits while the lead has an open request of its own or cannot take a message.

T3 queues a turn for a busy lead when a worker asks a question, and cancels it if the question is answered first. An alert looks past such a turn as long as an earlier run outlived it. A stopped lead still gets nothing, and other guidance still treats any cancelled turn as a stop.

An approval in a top-level thread stays with you. A worker's question still gets one message to its lead after a minute. The message names the worker and the waiting time, never the command.

### When the lead may not know

If Lookout tried to tell the lead about an approval and cannot confirm that it arrived, it shows a macOS notification on this Mac. It asks you to have the lead check on its worker. It does not ask you to judge the command. This covers workers on this Mac and on linked machines, and active and idle leads.

- **When it appears:** In the same sweep as the send that failed or was not confirmed. A message that T3 accepted never causes one. Lookout first checks again that the approval is open.
- **Repeats:** Each approval gets one notification at most for the same lead, also after a restart, or if T3 moves the worker to another lead and back. Approvals of the same lead share one, and a lead gets a new one at most every two minutes. If macOS does not confirm that it was shown, Lookout tries again every two minutes under the same ID, so a second copy replaces the first.
- **If another lead takes over the worker:** Once T3 shows that the approval is open and that the worker belongs to that lead, the old notification goes. The new lead gets a message, if it can take one and the approval has not reached its limit of messages. Otherwise you get a notification that names the new lead. After the limit, nothing more goes to T3.
- **When it goes away:** Lookout removes it once the approval is closed, even if its lead is blocked, or once the run or assignment ends. If a later message reaches the lead, it stays while the approval is open. If the app does not confirm the removal, Lookout tries again every two minutes, also after a restart. While a linked machine is offline, Lookout shows nothing about it, and removes something only if the assignment has ended.
- **What it says:** The lead's title and one fixed sentence, never the command. Clicking it opens T3 Code. It does not take focus by itself, answer or cancel anything, or send anything to T3.
- **What it needs:** The installed `Lookout.app`, with notifications allowed in System Settings. Run `./install.sh all` or `./disk-app/install.sh` from the repository root. Without the app, the report says `not shown on this Mac`.
- **Limits:** If the worker returns to a lead that already had its notification, Lookout does not show it again, even if nothing is on screen then. Lookout remembers the last eight earlier leads, so after nine other leads it can repeat one. If macOS showed a notification but did not confirm it, and the worker then goes to another lead and back, the first lead's notification can appear twice.
- **What it leaves out:** A message that Lookout only holds back, for example because the lead has an open request of its own. The report gives the reason.

T3 refuses every message to a lead that has more access than Lookout's login ([access denied](#access-denied)). If you get a notification for each approval, run `./service.sh login` and choose an access level that covers your leads.

The report adds T3's error code to an unconfirmed send, if T3 gave one. To see which approvals ended this way, with that code (`reason`) and the notification (`notice`):

```sh
jq '.incidents | map_values(select(.notice))' ~/.local/state/t3-worker-monitor/steering.json
```

### Workers on linked machines

A lead on this Mac can delegate work to a machine that you linked in T3, such as WSL on a Windows PC. T3 on the Mac stores only the open assignment, so the scan and `latest.json` never show these workers. With `--steer`, each sweep also finds those assignments and asks T3 for the worker's open approvals and for [signs that its work stopped](#stalled-work-on-linked-machines). The lead gets the same messages, even if it is idle and no worker runs on the Mac. Nothing changes without `--steer`.

- **What it reads:** Lookout uses its saved T3 login and talks only to T3 on this Mac, which forwards the read. The read marks no result as delivered. Lookout sends messages only to the lead on this Mac.
- **What counts:** T3 must show an open approval in the worker's active run, and must name this lead as the one that delegated it. T3 must also count more open requests than open questions. Lookout asks for the exact list of open questions before it looks for the approval and again after it. If the list changed or cannot be read, nothing goes out in that sweep. T3 itself passes a linked worker's questions to the lead, so Lookout does not repeat them.
- **What T3 does not show:** T3 gives no list of open approvals and does not link one to its request. An approval can stay marked as open in a run after it was dealt with. If more look open than T3 counts, Lookout reports the newest, so the waiting time can be that of another approval. If the only open approval belongs to an earlier run and an old one is still marked in the active run, the alert names the right worker but the wrong wait.
- **Before each message:** Lookout checks on this Mac that the assignment is still open and that the lead can take a message. The approval itself can be a few seconds old by then.
- **Slow or offline machines:** One sweep asks about 12 workers at most, three at a time, for about six seconds. Workers that waited longest go first. Workers of an archived or deleted lead take no turn, and neither does an assignment with a damaged run ID. A lead without linked workers does not wait. An unreadable machine sends nothing and clears nothing, and Lookout asks again in a later sweep.
- **Repeats:** An unconfirmed send or three failed sends end the reminders for that approval while the assignment is open, including after a restart, days offline, or days with the lead archived. That also holds for a follow-up that starts within a day after the assignment ended. Time asleep does not count. Once T3 shows that the worker has no open approval, Lookout forgets the record a day later.

To see when Lookout last asked about each linked worker (`tried`) and last got an answer (`read`):

```sh
jq .remote ~/.local/state/t3-worker-monitor/steering.json
```

The names there are hashes. `watch` holds the cause of a silence once it lasts two minutes (`signal`), and why the lead has no message yet (`hold`). If `read` is missing or stays behind `tried`, check the link in T3 and the login. This part was checked with T3 Code 0.1.18 on the Mac. An older T3 on the linked machine may not report who delegated the work or list the open questions, and Lookout then sends nothing.

### Stalled work on linked machines

A worker on a linked machine can hang without an error. For example, it starts a test, ends its turn to wait for the result, and the test never ends. Nothing then wakes the lead on this Mac.

Lookout already reads one page about each of these workers in turn. It compares that page with the one before. After two minutes without progress, it records the likely cause in `steering.json`. After five minutes, it tells the lead once, and wakes the lead if it is idle. The message says that the wait can be normal, and not to stop the work or start a second copy because of the time alone.

| What T3 shows | What the lead reads | What it cannot tell |
| --- | --- | --- |
| The run is active, without an open command or a new step | No new step seen | A model that thinks for a long time looks the same. |
| A command is open, without new output or another step | A command is open | Output can be buffered. T3 shows neither CPU use nor the process. |
| The turn ended normally, and T3 waits for a background command of that run | The turn ended to wait for a command | Other work that runs without such a wait is unknown, so it gets no message. |
| The run is queued or starting | No start seen | The reason, such as a provider limit. |
| The run ended or failed with nothing pending, but the assignment is open | The assignment is still open | Whether the result is usable. |
| The same command failed three times in a row, with no other step between | The same command keeps failing | Different commands that fail for one reason. Long commands are cut, so they cannot be compared. |

- **Progress:** New output, a finished command, an edit or another step. While a command is open, the worker's own messages do not count. New instructions to the worker restart the clock. If a run is silent without an open command of its own, the output or the end of a command from an earlier run counts too, because the worker can wait for it. A background command stays open while T3 lists it, also if the worker no longer waits for it. Once T3 no longer lists it, it has ended. Without a wait, the end of its own item is its end too. A command ends only once, even if T3 updates its list and the item at different times. All times come from this Mac's clock, from when Lookout first saw the state. A change to a command that Lookout already knows counts from when Lookout sees it, even if the other machine's clock went back.
- **Known durations:** If Lookout saw the same command pass before in the same project on that machine, the message waits for at least three times the usual duration. Lookout keeps only hashes and times, for 500 commands and 30 days. A command longer than about 400 characters counts as unknown.
- **When Lookout waits:** An open request, a pending subagent or monitor, work that needs you, a stopped run, and an archived, snoozed or settled worker all explain the silence. Afterwards the five minutes start again. They also start again after the Mac slept, or after the machine gave no answer for more than 90 seconds (longer with more than 24 workers). If three workers fell silent at the same moment, the message waits until ten minutes, because an outage is more likely. They also start again if the worker added more items than one page shows, or if T3 removed some, because the hidden ones can be real work.
- **Before the message:** Lookout reads that worker again, up to three pages back, also into earlier runs, and then the newest page once more. Each page must share an item with the next one. If the pages moved and do not meet, an item can be missing, so Lookout sends nothing and tries again later. Older steps that it finds there can name a better cause, such as a command that is still open, but only a recent change restarts the clock and cancels the message. A command that was open and is now hidden by newer items counts as open until this second look. An open command that Lookout no longer finds is not reported, and does not hold back a message about one that it does find. Lookout also checks on this Mac that the assignment is open, that the lead can take a message, and that you did not write to the lead since the sweep began. An idle lead is woken only directly after its latest turn, and never while it waits for you.
- **Repeats:** One wait gets one message, also if the turn ends, the lead sends a follow-up, or Lookout restarts. If T3 moves the worker to another lead, that lead hears about it once too. Another command, or silence after new work, is a new case. Silence of the same run gets a message every ten minutes at most. A run that is silent while a reported command is still open waits for that command, also in a later turn, so it gets no message. If that command is further back than the three pages, this holds until the worker's next step. Only a send that certainly failed is tried again, up to three times. If this Mac's clock goes back, these waits begin again, and take no longer than usual.
- **Cost:** Healthy workers need no extra request. The second look is for at most three workers in a sweep, and takes at most four reads for each and five seconds in all. If it leads to no message, Lookout waits one minute before the next one, then two, four and at most five. A reported command that newer items hide is looked up every five minutes at most. The wait ends when the worker does something, or when this Mac's clock changes. Approvals and all other guidance go first, and the history of these messages has its own space.

Lookout sends nothing if T3 does not show enough: a worker whose thread is missing, a background command without a run ID, or background work of an earlier run. A follow-up that has no run ID yet does not hide the run that the worker is in, but Lookout sends nothing once that run ended or if none of the worker's assignments has a run ID. It leaves a worker's own subagents to that worker. T3 does not always show that background work waits for a sign-in, so the lead can hear about such a wait too. Other ways to watch these workers are weaker. The thread list shows no open commands, its timestamps change with every message, and local process checks cannot reach the other machine.

## Choose a decision model

The local default is a small rules-based decision tree. It makes no network calls, sets the next delay, and abstains on semantic progress.

When you explicitly select Drex, it gets two choices in one [Nace request](https://console.nace.ai/docs/drex/quickstart) for each due task with new evidence:

1. What best describes progress against the request, including whether intervention would help?
2. When should Lookout check again?

Local signals take priority without a Drex call. The first answer alone supplies the confidence for intervention. A new instruction invalidates a saved judgment, and new activity invalidates old guidance. If nothing changes, Lookout retains the answer for up to 315 seconds and checks again sooner if new evidence arrives after the chosen interval. At that limit, Lookout reassesses an unresolved warning and retires a healthy answer or a repeated overbuild alert. Lookout's own messages do not count as progress.

The Drex adapter uses the system `curl`. The default model is pinned to `drex-max-v2.5`.

For a manual live run, set `NACE_API_KEY` and run `./monitor --provider drex --json`. For the background job, store a generic password in macOS Keychain with service `local.t3-worker-monitor.nace` and your short username as account, then run `./service.sh start drex drex-max-v2.5`. Check `source` in the recorded results. A missing key, timeout, or invalid response is marked `fallback`. The service never selects another hosted provider.

Choose another decision model with `./service.sh start /absolute/path/to/adapter model-name`. The adapter receives `MONITOR_MODEL` and `MONITOR_EVIDENCE` in a minimal environment. The JSON includes the title, role, original brief, recent direction, parent goal, bounded work excerpts (with credential-like patterns redacted), activity, timing, process observations, and previous assessment. Recorded reports omit the brief, excerpts, commands, and output. Exit zero and write a single JSON object on stdout:

```json
{"progress":"waiting","seconds":90,"confidence":0.93}
```

Drex labels are `advancing`, `waiting`, `looping`, `blocked`, `delegation`, `review_scope`, `overbuild`, `risk`, and `unknown`. The `overbuild` choice includes going off track and continuing after enough evidence. External adapters can also distinguish `scope` and `enough`. Confidence ranges from 0 to 1. Drex can choose 15, 30, 45, 75, 120, 195, or 315 seconds directly on each assessment, and can jump from 315 to 15 and back. Other adapters may return any whole number of seconds from 15 through 315. The monitor checks each due time on the next 15-second sweep. A change of signal, provider, or model invalidates the previous decision. A single assessment requires a score of at least 0.85 to intervene. Scope judgments also require a brief or direction and evidence of work. This is a starting threshold, not a measured accuracy guarantee. A provider cannot clear a rule signal.

Weaker `overbuild` answers can add up. Lookout reports `repeated_overbuild` after three or more in a row on different work steps, at least 120 seconds from first to last, if the latest scores at least 0.50. A step is a new command, edit, tool call, or subagent. Messages and new output from the same command do not count. New work clears the alert but keeps the count, and the next scheduled assessment can raise it again. The count resets after any other answer, a failed check, a local signal, new instructions, a new run, more than 90 seconds without a scan, or more than six minutes without an answer. After such a pause in scans, delivery also waits three minutes. It adds no model calls.

An adapter has five seconds. After seven seconds of assessment work no more calls start in this sweep. Deferred jobs keep priority in the next sweep. Sleep and overload may delay assessments. The recorded `source` distinguishes `rule`, `local`, `drex`, external adapter path, `fallback`, and `deferred`.

## Why a model check fell back

`lookout alerts` shows the current reason even when the task has no other warning. A failed call sets `source` to `fallback` and fills `fallback_reason` in the report. The next successful check clears it. Local rules, deferred checks, and valid answers of `unknown` leave it empty. A failure alone never steers a thread.

`lookout fallbacks` lists the last 100 failed attempts from recorded scans, newest first. The history in `~/.local/state/t3-worker-monitor/fallbacks.json` keeps the scan time, thread ID and title, run ID, provider, model, and reason. Cached results add no entries. Lookout omits raw replies, error output, and credentials.

A custom adapter can explain an upstream failure by exiting zero with a single object such as `{"failure":"http_429"}`. Supported codes are `missing_key`, `network`, `timeout`, `bad_response`, and `http_400` through `http_599`. Otherwise Lookout reports what it observed, such as a timeout, exit code, or invalid answer. It never repeats an unknown code.

## Verify

Run from `worker-monitor/`:

```sh
blood test
blood check
blood lint
blood build -o monitor
./verify.sh
./verify-guidance.sh
./verify-steering.sh
./verify-service.sh
```

The checks use synthetic SQLite histories, fake model executables, a loopback test server, and an isolated launch agent fixture. Blood tests cover the provider contract, Drex wire format, diagnostic boundaries, and a bounded scheduler simulation with six workers over 64 sweeps. They do not measure hosted model quality.

## License

Released under the [MIT License](../LICENSE). See [THIRD-PARTY-NOTICES.md](../THIRD-PARTY-NOTICES.md) for Blood 0.0.23 and third-party notices.
