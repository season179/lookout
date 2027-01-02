# Lookout

Lookout is a local Mac monitor for [T3 Code](worker-monitor/README.md) workers and standalone disk usage.

The worker job checks active T3 Code threads and subagents every 15 seconds using local rules. It surfaces stalled, looping, or approval-blocked runs in a menu bar icon and status output.

The disk job runs on its own without T3 Code or any model. It watches macOS Data volume free space, sudden drops, developer cache growth, and stalled Clove worktree removals every 5 minutes, with macOS notifications and saved alert reports.

Lookout is an open-source preview and an independent project. It is not affiliated with T3 Code, Anomaly (Blood), Nace (Drex), Clove, or OrbStack. By default, neither background job deletes files, kills processes, unmounts volumes, interrupts work, or answers prompts. Optional [OrbStack test cleanup](#orbstack-test-cleanup), [T3 guidance](worker-monitor/README.md#send-guidance-in-t3), decision models, and the separate [investigation tools](investigation/README.md) stay off unless you enable them.

## Quick start

Run a dry run first to check this Mac without changing anything, then install the local worker monitor and menu bar icon.

```sh
./install.sh --dry-run worker
./install.sh worker
```

Replace `worker` with `disk` or `all` to install standalone disk monitoring or both.

| Choice | What it installs | How to inspect |
| --- | --- | --- |
| `worker` | Local rules-only worker monitor (`local.t3-worker-monitor`) and menu bar icon (`local.lookout.menu`) | Menu bar icon, `./worker-monitor/service.sh status`, or `~/.local/bin/t3-worker-monitor --status` (no `lookout` CLI needed) |
| `disk` | `~/Applications/Lookout.app` (opens to ask for notification permission), `~/.local/bin/lookout`, `~/.local/bin/lookout-disk`, and the disk job (`local.lookout.disk`) | `lookout` / `lookout disk` / `lookout alerts` (or `~/.local/bin/lookout`) and `Lookout.app` |
| `all` | Both `worker` and `disk` | Menu bar icon, `lookout` CLI, and `Lookout.app` |

Fresh installs start with local rules only, no network calls, and no T3 guidance. Any job that is already loaded keeps its current version and settings, including any model or `--steer` configuration you previously set. In a source checkout, `--dry-run` checks prerequisites and job state, while comparing existing installed monitor binaries against the newly compiled output happens after the build step.

Keep this folder so you can stop or inspect any part with its service script. Stopping one job leaves the others running.

```sh
./worker-monitor/service.sh stop
./menu-bar/service.sh stop
./service.sh stop
```

Replace `stop` with `status` to inspect a job.

## Prerequisites

Lookout targets an Apple silicon Mac running macOS 15 or later, logged into a desktop session for per-user LaunchAgents.

- **Blood 0.0.23** builds the worker and disk monitors. Download it from the [Blood releases](https://github.com/anomalyco/blood/releases) page.
- **Xcode command line tools** (`xcode-select --install`) build the Swift apps—the menu bar icon, `Lookout.app`, and the optional T3 guidance helper (`lookout-steer`). Running `./monitor` manually in `worker-monitor/` does not need Swift.
- **No Rust for the monitors.** A current Rust toolchain is needed only if you build the optional [investigation tools](investigation/README.md) from a source checkout.
- **T3 Code 0.1.17 (worker monitoring only).** The worker monitor reads `~/.t3/userdata/statev2.sqlite` in safe read-only mode, including committed WAL data. It relies on T3 Code's private internal projection schema, verified against 0.1.17, so recheck after T3 updates. Disk monitoring works without T3 Code.
- **Optional OrbStack and Clove.** Neither is required. When `~/.orbstack/run/docker.sock` exists, disk scans track Docker build cache, compare Docker growth on drops, and inspect running containers for stalled worktree removals. When `~/.clove` and a Homebrew Clove binary (`/opt/homebrew/bin/clove` or `/usr/local/bin/clove`) exist, disk inventory measures Clove storage with writes and network blocked, and the disk job tracks worktrees waiting for Clove removal.

## Local data, models, and T3 guidance

Fresh installs run locally with no network requests, no hosted models, and no Full Disk Access. Lookout writes private (`0700`) state under `~/.local/state/` (`t3-worker-monitor`, `lookout`, `lookout-menu`, `lookout-app`, plus `lookout-investigation` if installed), binaries under `~/.local/bin/`, `~/Applications/Lookout.app`, and LaunchAgents in `~/Library/LaunchAgents/`.

Worker reports omit prompts, briefs, excerpts, commands, and output. Before an optional model call, Lookout filters common credential patterns, though it cannot guarantee total redaction of every secret format. Disk drop new-file scans read file attributes only, never contents, and skip private user folders.

Drex or a custom model runs only if you explicitly start the worker monitor with `drex` (using `NACE_API_KEY` or Keychain service `local.t3-worker-monitor.nace`) or a custom adapter—see [Choose a decision model](worker-monitor/README.md#choose-a-decision-model)—or when you enable and run the optional [investigation tools](investigation/README.md). T3 guidance is sent only after you sign in with `./worker-monitor/service.sh login` and start the worker job with `--steer`—see [Send guidance in T3](worker-monitor/README.md#send-guidance-in-t3). Manual scans and replays never send messages.

## CLI commands

`./install.sh disk` and `./install.sh all` install `~/.local/bin/lookout`. Worker-only installs do not need it and can use the menu bar icon, `./worker-monitor/service.sh status`, or `~/.local/bin/t3-worker-monitor --status`.

```sh
lookout             # Worker signals, disk inventory and waiting worktrees
lookout disk        # Disk report with guidance for each item
lookout alerts      # Worker signals, recent disk alerts and waiting worktrees
lookout fallbacks   # Why the last 100 failed model checks used local rules
lookout cleanup     # Waiting worktrees, applications and open references
lookout orbstack    # Optional cleanup of labeled test containers and volumes
lookout --json      # All three snapshots with freshness flags
lookout scan        # Take the next disk sample now, using the usual inventory rules
```

When an optional decision model fails, `lookout` and `lookout alerts` show the task, model, and reason. Run `lookout fallbacks` to inspect past failures even after the model recovers. This works with Drex and custom adapters.

## Menu bar

Click the binoculars to see which T3 tasks Lookout is watching, when it last scanned, and when Nace Drex last answered (if enabled). The menu reads the local worker report every five seconds. Opening it makes no network requests.

Each task shows its T3 title, the latest progress estimate or reason to check it, and how recently T3 recorded activity. This includes lead threads and their workers. A task may stay visible after reporting a result if commands are still open. The menu lists up to 200 tasks, puts those needing attention first, and counts any remaining tasks.

When Drex is enabled, each task shows the interval Drex chose and the time remaining. For example, **Drex chose 75s · in 42s** means 33 seconds have passed since the assessment. The interval can change with every answer. **Drex intervals** groups current tasks by their chosen interval, shortest first. It excludes local decisions, retries, and deferred checks.

Lookout picks up due tasks on the next 15-second scan. A change in the task's warning can bring the check forward. Local rules handle clear problems such as handoffs and missed starts. Drex skips unchanged evidence. If a request fails, the menu shows when Lookout will retry.

- An open command is one T3 has yet to mark finished. A long test run can have several.
- Drex may have too little evidence to judge progress. The next assessment can change that estimate.
- A request for input, a repeated command, or a long pause can flag a task for review. Check the task in T3 before intervening.

| Binoculars | Meaning |
| --- | --- |
| Filled | At least one task is using a Drex answer and none are using fallback. Lookout can reuse an answer for up to 315 seconds. |
| Outline | The scan is fresh, but no task is using a Drex answer (the normal state in local-only mode). Open the menu to see why. |
| Warning triangle | At least one task is using local rules because a Drex request failed. This takes priority over filled binoculars. |
| Clock | The report is stale. Lookout expects a new scan within a minute. |
| X | The report is missing, unreadable, invalid, or dated in the future. |

The last answer time reflects the most recent Drex decision the menu has seen since it started. It stays visible when no workers are active. Local checks run on every scan, even when Drex supplies the decision.

To manage the menu bar icon on its own, run `./menu-bar/service.sh start` (builds and starts it at login), `./menu-bar/service.sh status`, or `./menu-bar/service.sh stop`. **Quit Lookout Menu** hides it until the next login or start. Stop and start again to install a new build. Run `./menu-bar/verify.sh` to check the menu without changing installed jobs.

## Disk

The disk job samples the Data volume every five minutes while the Mac is awake. It runs an inventory on the first sample, after 24 hours, on a sudden drop, or on entry into a worse pressure level. A scan resets the 24-hour timer. The first inventory establishes a baseline.

| Trigger | Response |
| --- | --- |
| Below 10% of volume capacity, capped at 200 GB free | Warning (falls back to 200 GB if volume capacity is unknown) |
| Below 5% of volume capacity, capped at 100 GB free | Critical warning (falls back to 100 GB if volume capacity is unknown) |
| Free space falls at least 10 GB between successive samples up to 15 minutes apart | Check for a spike. Consecutive spikes share one warning. |
| A measured item grows by at least 5 GB since the last inventory | Flag the item by name. |

For example, a 500 GB volume warns below 50 GB and goes critical below 25 GB, while a 2 TB or larger volume stays capped at 200 GB and 100 GB.

Lookout groups new disk alerts in one macOS notification per scan. Click it to open that alert's report in `Lookout.app`. Choose **Disk Alerts…** in the menu to browse saved alerts. Notifications need permission for Lookout in System Settings. With T3 guidance enabled, the app also shows when [a lead may not know about a worker's approval](worker-monitor/README.md#when-the-lead-may-not-know). The local history keeps the last 50 alerts even if delivery fails. Use `lookout alerts` for the reason behind each worker flag and the delivery status when guidance is enabled.

Amounts use decimal GB. Growth is a positive change between two successful measurements. Missing and inaccessible items have no baseline. An absent or sleeping service can miss short bursts. Small consecutive drops may only surface at the next inventory. The `lookout` command marks worker data stale after a minute and disk data after eleven minutes.

### Alert reports

Each report shows free space before and after, then three kinds of evidence. Each has its own period, so the amounts may not add up to the drop.

- **Docker growth** compares two consecutive five-minute checks of local OrbStack (when installed). Lookout asks for images, build cache, and volumes separately. It also checks each running container's writable files independently and lists up to 10 that grew. The report names failed checks and keeps the results that came back. A missing measurement leaves a gap until there are two readings to compare.
- **New files by folder** appears only for a new alert after a sudden drop. It uses macOS file-event history to find files created between the two samples in your home and temporary folders. It lists up to 10 folders within a 5-second budget and reads file attributes, never contents.
- **Growth since the previous inventory** covers the sources below. It can start up to a day before the drop. For example, a cache that grew overnight can appear here even if it stayed the same during the five-minute drop.

Docker has its own measurement period because the checks take time. Lookout matches containers by ID. A new container counts from zero. An older container that was stopped or could not be measured at the previous check has no comparable size. Docker totals can share layers and macOS can allocate space differently—do not add them together. The inventory also tracks build cache over its longer period.

Each Docker request has three seconds. Lookout checks up to 100 containers per scan, rotates the starting point, and reports skipped checks. A gap of more than 15 minutes starts a fresh comparison. The report groups Docker with the drop only when both ends of the measurement period are within 30 seconds of the corresponding free-space readings.

The new-file search skips Desktop, Documents, Downloads, Movies, Music, Pictures, Trash, and Library folders that hold private app data, such as Mail, Messages, Containers, and CloudStorage. This avoids privacy prompts but can miss the cause. It also leaves out deleted files, growth of older files, swap, snapshots, and other volumes. The report says when it knows the list is incomplete. Exclusions and limits are fixed in `disk-app/Recent.swift`; change them there and run `./disk-app/install.sh` again.

Alerts saved by older versions stay in the list. They show their original text and free space, with a note that no other evidence was saved.

### Inventory and storage

The inventory covers 25 sources including developer caches, browser data, T3 scratch folders and worktrees, Orca bot runs, Hermes cache, local OrbStack build cache, and Clove storage. Lookout asks Docker for the build cache total directly. The pnpm row counts package files without links or indexes. Lookout runs Clove's disk report with writes and network access blocked; if macOS cannot apply those restrictions, Clove usage shows as unavailable. The inventory gives its commands a combined 100-second budget, and a timeout shows as unavailable. Growth comparisons restart after any missing or unavailable reading.

Sizes are leads for manual review. APFS can share blocks and Docker can retain space inside its VM—do not add the rows to estimate recoverable space. A cache can still serve an active job, and a stopped container can hold the only copy of a failed test. Lookout leaves ownership, expiry, and deletion to the tools and people responsible for the data. The one exception is the optional [OrbStack test cleanup](#orbstack-test-cleanup), which acts only on items you labeled for it.

The disk job stores the latest report and bounded event history together under `~/.local/state/lookout/latest.json`. A nonblocking lock excludes overlapping writes, and a failed capacity check leaves the last report in place. If the file is damaged, stop the disk job, preserve the damaged file under another name, and start the job for a fresh baseline.

> **Rolling back to an older disk monitor:** stop the disk job (`./service.sh stop`), then preserve and move `~/.local/state/lookout/latest.json` to a unique path without overwriting an earlier backup (for example, `mv -i ~/.local/state/lookout/latest.json ~/.local/state/lookout/latest.json.before-rollback`) before starting the older build. Older builds use fixed 200 GB / 100 GB thresholds and may reject reports saved with scaled pressure levels.

## Worktree cleanup

When Clove is installed (or an earlier cleanup report exists), choose **Worktree Cleanup…** from the menu or run `lookout cleanup`. The disk job checks every five minutes while the Mac is awake. It looks for a removal Clove has already requested or repeated failures to eject a clone. A merged pull request alone never starts a timer.

| Observed wait | What happens |
| --- | --- |
| Under 30 minutes | Lookout gives Clove time to retry quietly. |
| 30 minutes | The worktree appears in the report and menu count. |
| 6 hours | A stable background process that appears to have kept only its working directory can trigger an alert. |
| 24 hours | Other unresolved cases can trigger an alert, including ones where Lookout cannot identify the holder. |

Evidence of ongoing work pauses alerts and resets the quiet period. Gaps over eleven minutes do not count toward the wait. Lookout groups newly due cases in one notification and alerts once per incident. You can snooze an upcoming alert for a day or undo the snooze. Clicking a notification opens the current list. Resolved worktrees leave the list quietly.

The report shows what Lookout could see. An open editor may still contain unsaved work. A service can hold a folder as its working directory even when no container uses it. Start shared services from your home directory, then run project commands in the worktree—for example, `(cd "$HOME" && orb start)`. For temporary project services, arrange for the task that started them to release them when it finishes.

Lookout reads local Clove state and new entries in the PR watcher's log. It checks open files, T3 activity, and running containers through local Docker sockets, including OrbStack. A file open for writing counts as possible ongoing work even if the process is idle. Other users' processes, remote engines, and activity inside a VM may be invisible. Lookout never stops a process, unmounts a volume, or runs a cleanup command. Clove owns removal and retries.

Current incidents and log position live in `~/.local/state/lookout/cleanup.json`. The first check starts at the end of the log. Without a pending request, Lookout needs eject failures on separate checks and drops the case after two hours of successful checks without another failure. A failed check leaves the previous evidence available. If the report contains damaged data, Lookout keeps a copy beside it and starts the timers over.

## OrbStack test cleanup

Tests that crash or get killed can leave containers and scratch volumes behind. Lookout can remove the ones you labeled as disposable, once a day, after they have been unused for 24 hours. This is a fallback for a test's own teardown. It is off by default, and nothing without a label is ever removed.

```sh
lookout orbstack preview          # What a check would remove, keep and skip now. Changes nothing.
lookout orbstack enable           # Turn on the daily check for this OrbStack engine
lookout orbstack status           # The setting, your holds and recent checks, without contacting Docker
lookout orbstack keep container NAME
lookout orbstack unkeep container NAME
lookout orbstack disable
```

Run `preview` before `enable`. The first check runs with the next disk scan, which can be within minutes.

### Label a test run

The examples name Docker's `orbstack` context, so they never reach another engine. Check once that this context is the OrbStack on this Mac:

```sh
docker context inspect orbstack --format '{{.Endpoints.docker.Host}}'   # Must be unix://, with your ~/.orbstack/run/docker.sock
```

If the answer is different, stop: the examples would act on another engine.

**Most tests need no label.** With `--rm` and a volume without a name, Docker removes both when the container stops:

```sh
docker --context orbstack run --rm \
  --mount type=volume,dst=/scratch \
  IMAGE COMMAND
```

**Label a test when you want to look at it afterwards.** The container and its named scratch volume then stay when it ends, and Lookout removes them later. Give every run its own UUID and never use it again. Put the labels on the container and the volume themselves:

```sh
run=$(uuidgen) &&
docker --context orbstack volume create \
  --label local.lookout.volume=single-use-scratch \
  --label "local.lookout.run=$run" \
  "scratch-$run" &&
docker --context orbstack run --name "test-$run" \
  --label local.lookout.container=disposable-test \
  --label "local.lookout.run=$run" \
  --mount "type=volume,src=scratch-$run,dst=/scratch" \
  IMAGE COMMAND
```

The container goes at the first daily check that finds it stopped for 24 hours. The volume follows about two days later, because the checks must first see it unused for a day.

- Do not add a script step that always removes the volume by name. `docker volume create` also succeeds when a volume with that name already exists, so such a step can delete data that the script did not create.
- Lookout leaves a container with `--rm` to Docker. A named volume stays after `--rm`.
- When Lookout removes a container, all its volumes stay, including ones without a name, which then have no owner. Use `--rm`, or named and labeled scratch volumes.
- A killed test can leave its container running. Lookout never stops a container, so that one stays, and so do the other items of its run.

The volume label is a promise: only this run uses the volume, and nobody needs it afterwards. Never put it on a database or a shared cache. Leave it off when a run spans more than a day with pauses in which no container uses the volume.

### Keep something for debugging

To keep a run, leave out `--rm` and use a debug label in place of the disposable ones:

```sh
run=$(uuidgen) &&
docker --context orbstack volume create \
  --label local.lookout.debug=1 --label "local.lookout.run=$run" \
  "debug-$run" &&
docker --context orbstack run --name "debug-$run" \
  --label local.lookout.debug=1 --label "local.lookout.run=$run" \
  --mount "type=volume,src=debug-$run,dst=/scratch" \
  IMAGE COMMAND
```

`local.lookout.keep` works the same way. Any value protects, even `false`. These labels and holds only stop Lookout. Docker still removes a `--rm` container, and your own scripts still do what they do.

Docker labels cannot change after creation. For something that already exists, use a hold:

```sh
lookout orbstack keep container test-NAME   # Also accepts: volume NAME, or run UUID
```

A label or a hold on any container or volume protects its whole test run. A kept volume also protects every container that uses it, from any run: by name, through a bind mount of its files, or through another volume that points to them. Holds stay until you run `unkeep`, also while cleanup is off. If OrbStack is not running when you first hold a container or volume, Lookout cannot read its run. The rest of that run is then protected for as long as the held item exists. Repeat the command when OrbStack runs to add the run. Repeating `keep` never removes a protection: if a new volume with a kept name belongs to another run, Lookout keeps both runs. `unkeep` ends all of it.

After `keep` or `disable` returns, Lookout sends no new removal for what they cover. Docker can still finish a request that it already received, for example from a check that was killed.

### What has to be true

| Item | Removed only when |
| --- | --- |
| Container | It has both labels, with a UUID as the run. It stopped at least 24 hours ago by Docker's own finish time. It has no restart policy. No other container uses its network, process, or IPC namespace, its volumes through `--volumes-from`, or a link to it. It uses no kept volume. Its image is still there and has no Lookout container, run, keep, or debug label. Every other container of the run also qualifies, and no volume of the run is kept. |
| Volume | It has exactly the two labels, and its name contains the run UUID and no other UUID. It is plain local storage of the engine, at least 24 hours old. No container uses it, including stopped and never-started ones and bind mounts of its files, and no container of its run remains. The daily checks saw this same volume unused for at least 24 hours, and never saw a container of another run use it. |
| Image | Never. Docker does not record when an image was last used, so Lookout cannot prove that it is idle. `preview` lists images labeled `local.lookout.image=disposable-test` as skipped. Creation dates, tag dates, and Docker's short event history are not proof. |

Images pass their labels to every container, and `docker commit` copies container labels to the new image. A label that the image also has therefore marks nothing. Never put these labels in a Dockerfile.

A bind mount of `~/OrbStack/docker/volumes`, or of any folder above it, counts as use of every volume. That includes your whole home folder: a development container that mounts it protects all volumes that exist at that time for good. Mount only the project folder to avoid this.

Lookout keeps every volume with two or more UUIDs in its name, such as `scratch-RUN1-RUN2`. If Docker gives no volume list, only the name shows whose volume a container uses, and such a name does not tell that.

Once Lookout has seen another run use a volume, that volume stays for good, also after a disable, a clock change, or a new volume with the same name. Every volume from before a certain moment also stays for good if Lookout then loses its record, if its list of 500 volumes is full of shared ones, or if Docker twice gives no volume list while a container uses a volume or a folder above all volumes. Remove those yourself.

`preview` also lists stopped containers and unused volumes without any Lookout label. Review those once by hand, one at a time. An unused volume can be the only copy of a database. Lookout never removes them and does not count them as space to recover.

### How a check works

The five-minute disk job runs `lookout scan`. When cleanup is on and a day has passed, the scan ends with a cleanup check, after the disk report, notifications, and worktree check. **A `lookout scan` that you run yourself does the same**, so it can also remove items. A failed cleanup check never fails the scan, and it sends no notification.

Lookout only uses `~/.orbstack/run/docker.sock`. It ignores Docker contexts and variables such as `DOCKER_HOST`, never starts or restarts OrbStack, and stops if the engine is not the one you enabled. `preview` uses the same reading, saved record, and limits as the check, so it shows nothing as ready that a check would refuse.

Right before each removal, Lookout reads all containers and volumes again, then the details of the run, and the item itself last. It saves what it is about to do, checks that these readings are at most 10 seconds old, and sends one request without force. Docker itself then refuses a running container or a mounted volume.

- **Incomplete answers:** nothing goes unless Docker's container count, container list, and volume lists agree. If Docker lists a container but says that it does not exist, Lookout reads everything again, up to three times. If that does not help, the containers that it could need stay, and the result is partial.
- **Limits:** a check removes up to 50 items and starts no request after 45 seconds. The rest wait a day. With more than 500 containers, no container goes.
- **Trouble:** an error or a lost reply ends the check. Lookout looks up the item and never repeats the request. If the answer is not clear, the result stays `unknown` until a later check. The next check starts from the beginning a day later, or an hour later if OrbStack was not available.
- **Interruptions and sleep:** an interrupted check waits for the next day and then looks up its last request. A Mac that sleeps during a check ends it.
- **Clocks and records:** if the clock changes, or Lookout's record is missing or damaged, it removes nothing for a day. It cannot see a clock change that happens together with a restart of the Mac.

**What can still go wrong:** Docker cannot remove an item "only if unchanged", so a short gap stays between the last reading and the removal. In that gap, a container can start and exit again, and its new output is lost. Another program can also remove a volume and create a new one with the same name, or bind-mount its files, and Docker does not refuse that. A UUID that you never use again makes this very unlikely.

Lookout compares bind mounts by their paths only. It ignores letter case in Mac paths, and it knows that `/mnt/mac` and `/System/Volumes/Data` lead to the same Mac files. It cannot see a symbolic link, on the Mac or inside OrbStack, that leads to a volume. Do not mount a volume's files through such a link.

Results are in `lookout orbstack status`. They include why labeled items stayed. Docker's size estimate and the change in the Mac's free space are separate numbers. OrbStack can return space later, and other programs change free space too. Settings and results are private files, `orbstack-policy.json` and `orbstack-state.json`, in `~/.local/state/lookout/`. Cleanup refuses to run if `~/Applications`, `~/.local`, or a folder below them on the way to the app or these files is a link.

### Use it from a script

`preview --json` and `status --json` print one JSON object. In a preview, `status` is `complete`, `partial`, or `unavailable`. A container, volume, or image list that Docker did not give is `null`, and an empty list is `[]`. Each item has an `action` (`remove`, `wait`, `protect`, `review`, or `skip`), a short `code`, and a `reason`. An item without a `bytes` field has an unknown size. While `enabled` is `false`, `remove` means that a check would remove the item if you turned cleanup on.

| Exit code | Meaning |
| --- | --- |
| 0 | Done. For a preview, the answer is complete, even if it is empty. |
| 1 | The command failed, or a saved file is damaged or missing. |
| 3 | The preview is partial, or a check would refuse to remove anything, for example because you turned cleanup on for another OrbStack engine. See `problems`. |
| 64 | Wrong arguments. |
| 69 | OrbStack is not available, or the engine at its socket is not a local OrbStack engine. |

### Build cache

Docker has its own cleanup for the build cache, so Lookout only reports it and never changes or starts a builder. `preview` shows the cache of the engine's built-in builder. Docker's limits count unshared data. Data shared with images is extra and does not go away with the cache.

15 GB is a reasonable target for a Mac that builds test images. This is a separate choice, and it affects every project that builds in OrbStack. First check that you look at the local engine and its own builder. Both commands only read, as long as you leave out `--bootstrap`:

```sh
docker context inspect orbstack --format '{{.Endpoints.docker.Host}}'   # Must be unix://, with your ~/.orbstack/run/docker.sock
docker --context orbstack buildx inspect orbstack                       # Must say: Driver: docker, Endpoint: orbstack
```

Naming both the context and the builder matters. Without them, Docker uses the current ones, which can be remote. If either answer is different, stop: these settings are not for that builder. Otherwise, to change the rules, edit the engine configuration in OrbStack's Docker settings:

```json
{
  "builder": {
    "gc": {
      "enabled": true,
      "policy": [
        { "all": true, "filter": ["until=720h"] },
        { "all": true, "maxUsedSpace": "15000000000" }
      ]
    }
  }
}
```

- A `policy` list replaces all existing rules. Keep any age rule you still want as its own entry, such as the 30-day rule above. With `"all": true`, a rule also covers Docker's internal and frontend images.
- Write bytes for a decimal limit. Docker reads `15GB` as 15 GiB, which is about 16.1 GB.
- `maxUsedSpace` is a target, not a hard cap. A running build and shared data can exceed it. `reservedSpace` is the opposite, an amount that Docker always keeps.
- A smaller cache frees space but makes some builds slower, because they start again from the source.
- The change needs an engine restart, which stops running containers. Pick a quiet moment.

## Services, upgrades, and packaging

The [worker monitor guide](worker-monitor/README.md) covers the independent 15-second T3 job, local rules, optional `--steer` guidance, and optional decision models. The [investigation guide](investigation/README.md) covers the optional source-only Rust tools. In a source checkout, the [review helper](review/README.md) prepares code reviews and tracks their checks.

### Managing and upgrading installed parts

- **Disk app (`Lookout.app`)**: quit `Lookout.app` before upgrading so an open copy does not stay on the old version, then run `./disk-app/install.sh`. It builds and ad-hoc signs `~/Applications/Lookout.app` on this Mac and opens it to check notification permission. It refuses to replace an app it did not install or that has changed. To build without installing, run `./disk-app/build.sh OUTPUT.app` with a new path.
- **Disk command and monitor in an existing installation**: `./service.sh start` installs `~/.local/bin/lookout`, `~/.local/bin/lookout-disk`, and `local.lookout.disk` (refusing conflicting binaries, existing jobs, or a missing `Lookout.app`). To update a recognized earlier installation (from commits `70720c4`, `ea05dae`, `27011f2`, `fc651e0`, or `2a64cce`) while leaving the disk job loaded, build `disk-monitor/lookout-disk`, update the app, and run:
  ```sh
  ./disk-app/install.sh
  ./disk-app/upgrade-command.sh --with-disk
  ```
  Omit `--with-disk` to update only the `lookout` command. `upgrade-command.sh` refuses unknown versions and exits if a scan is running.
- **Menu bar**: run `./menu-bar/service.sh stop` then `./menu-bar/service.sh start` to build and install a new version.
- **Worker monitor**: stop with `./worker-monitor/service.sh stop`, rebuild `monitor` in `worker-monitor/`, and start again with `./worker-monitor/service.sh start ...`.

### Local testing archive (`package.sh`)

To bundle the Mac monitors, menu bar app, `Lookout.app`, `lookout-steer` helper, install/service scripts, and notices into a self-contained archive for **local testing only**:

```sh
./package.sh OUTPUT.tar.gz
```

- Requires an Apple silicon Mac with Blood 0.0.23 and the Xcode command line tools; targets macOS 15.0+.
- Installs and uploads nothing.
- Binaries are ad-hoc signed and **not notarized**.
- Includes `investigation/README.md` for reference, but contains no Rust code or investigation binaries (the tools themselves stay source-only).

### Verification

With Blood 0.0.23, the Xcode command line tools, and standard macOS tools installed, build the monitors and run each component's checks independently:

```sh
(cd disk-monitor && blood test && blood check && blood lint && blood build -o lookout-disk && ./verify.sh)
./check-service.sh
./verify-install.sh
(cd disk-app/tests/docker && blood test && blood check && blood lint)
./disk-app/verify.sh
./menu-bar/verify.sh
(cd worker-monitor && blood test && blood check && blood lint && blood build -o monitor && ./verify.sh && ./verify-guidance.sh && ./verify-steering.sh && ./verify-service.sh)
```

`check-service.sh`, `verify-install.sh`, and `disk-app/verify.sh` accept a part name for a focused run. For the OrbStack cleanup, run `./disk-app/verify.sh orbstack` and `./check-service.sh orbstack`. They use a temporary home and a fake engine, never your own OrbStack. The fake engine is a small Blood program in `disk-app/tests/docker`. The checks that need it build it in a temporary folder.

For the optional Rust investigation suite, see [investigation/README.md#verification](investigation/README.md#verification).

## License and third-party notices

Lookout is released under the [MIT License](LICENSE). Third-party license notices—including Blood 0.0.23 notices and dependency notes for the optional Rust investigation tools—are in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
