# T3 worker monitor

This Mac utility observes T3 Code 0.1.17 in shadow mode. It never sends a chat message, answers an approval, interrupts work or changes T3 settings. A signal asks for investigation. It does not prove time was wasted.

## Use

Run from the directory containing this guide. Blood 0.0.23 and macOS system tools are sufficient.

```sh
blood build -o monitor
./monitor
./monitor --json
./monitor --at 2026-12-25T07:23:00.000Z
./monitor --at 2026-12-25T08:30:00.000Z
```

The default input is the T3 database at `~/.t3/userdata/statev2.sqlite`. Override it with `--db PATH`. The reader uses the macOS SQLite CLI in safe, read-only mode including committed WAL data. It depends on T3's internal projection schema. Recheck on T3 updates. Historical scans reconstruct visible work using recorded starts and ends. Intermediate output, past process state and overwritten titles cannot be recovered. Run historical scans locally unless explicitly evaluating a provider.

## Background operation

```sh
./service.sh start local
./service.sh status
./monitor --status | jq '.[] | {name,code,source,judgment,checked,due}'
./service.sh stop
```

Start installs the compiled binary under ~/.local/bin and a per-user LaunchAgent. Stop unloads the job and moves its plist out of LaunchAgents. A different pre-existing binary is never overwritten. The job runs at login and every 15 seconds while awake, with no concurrent instances. It saves the latest JSON array and 60 rotating minute slots under ~/.local/state/t3-worker-monitor. Empty arrays mean no observed work. Check the latest file's modification time and launchd's last exit code if the job seems inactive. Stop before changing provider. A one-off scan ignores the cache unless run with --record.

Each sweep checks facts even if a model assessment is cached. A reported result with a pending command or an open input request takes priority. Other signals include three consecutive identical commands, possible duplicates in related runs, two minutes of quiet with a pending command, or three minutes without visible activity. Local process matches are approximate. The monitor cannot identify every shell wrapper, remote job or Docker process. Check the actual test log before acting. For multiple outstanding commands it compares one representative command between runs. A result flag does not establish that a review passed.

## Choose a decision model

The local default is a small rules-based decision tree. It sets the next delay and abstains on semantic progress. With Drex, both the progress assessment and next delay come from one [Nace request](https://console.nace.ai/docs/drex/quickstart). The adapter uses the system curl. The default model is pinned to drex-max-v2.5.

For an approved live run use `./monitor --provider drex --json` with NACE_API_KEY set. For the background job, store a generic password in macOS Keychain with service `local.t3-worker-monitor.nace` and your short username as account. Then use `./service.sh start drex drex-max-v2.5`. Check source in the recorded results. A missing key, timeout or invalid response is marked fallback. The service never selects another hosted provider.

Choose another decision model with `./service.sh start /absolute/path/to/adapter model-name`. The adapter receives MONITOR_MODEL and MONITOR_EVIDENCE in a minimal environment. The latter is JSON containing the task title, role, recent activity excerpts (newest first), signal, quiet times, pending counts, process matches and previous assessment. Exit zero and write a single JSON object on stdout.

```json
{"progress":"waiting","seconds":90,"confidence":0.93}
```

Valid labels are advancing, waiting, looping, blocked and unknown. Confidence ranges from 0 to 1. Drex can choose 15, 30, 45, 75, 120, 195 or 315 seconds directly on each assessment. It can jump from 315 to 15 and back. Other adapters may return any whole number of seconds from 15 through 315. The monitor checks each due time on the next 15-second sweep. A change of signal, provider or model invalidates the previous decision. Looping or blocked at confidence 0.85 or above produces an investigation signal. This is a starting threshold, not a measured accuracy guarantee. A provider cannot clear a rule signal.

An adapter has five seconds. After seven seconds of assessment work no more calls start in this sweep. Deferred jobs keep priority in the next sweep. Sleep and overload may delay assessments. The recorded source distinguishes rule, local, drex, external adapter path, fallback and deferred.

## Verify

```sh
blood test
blood check
blood lint
blood build -o monitor
./verify.sh
```

The shell checks use synthetic SQLite histories and model executables. Blood tests cover the provider contract, Drex wire format, diagnostic boundaries and a bounded scheduler simulation with six workers over 64 sweeps. They do not measure hosted model quality.
