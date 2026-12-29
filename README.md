# Lookout

Lookout is a local Mac monitor for [T3 Code](worker-monitor/README.md) workers and standalone disk usage.

- **Local T3 worker monitoring**: checks active T3 Code threads and subagents every 15 seconds using local rules, showing status in a menu bar icon and CLI so stalled, looping, or approval-blocked runs surface early.
- **Standalone disk monitoring**: watches macOS Data volume free space, sudden drops, and developer cache growth every 5 minutes—with macOS notifications, saved alert reports, and optional Clove worktree cleanup—without requiring T3 Code or any model.

Lookout is an open-source preview and an independent project. It is not affiliated with T3 Code, Anomaly (Blood), Nace (Drex), Clove, or OrbStack.

Two independent per-user login jobs collect local reports. Neither job deletes files, kills processes, unmounts volumes, interrupts work, or answers prompts. Optional [T3 guidance](worker-monitor/README.md#send-guidance-in-t3), external decision models, and the separate source-only [investigation tools](investigation/README.md) (available in a source checkout, not included in a monitor-only archive from `package.sh`) stay off unless you explicitly enable them.

## Quick start

Run a dry run first to check this Mac and see what will be installed without changing anything, then install the parts you want:

```sh
# Local T3 worker monitor + menu bar icon
./install.sh --dry-run worker
./install.sh worker

# Standalone disk monitoring: Lookout.app (prompts for notifications) + lookout CLI + disk job
./install.sh --dry-run disk
./install.sh disk

# Both worker monitoring and disk monitoring
./install.sh --dry-run all
./install.sh all
```

- `worker` builds and starts the local rules-only T3 worker monitor (`local.t3-worker-monitor`) and the menu bar icon (`local.lookout.menu`). Worker-only installs do not need the standalone `lookout` CLI: inspect status from the menu bar icon, `./worker-monitor/service.sh status`, or `~/.local/bin/t3-worker-monitor --status`.
- `disk` installs `~/Applications/Lookout.app` (and opens it so you can allow macOS notifications), installs `~/.local/bin/lookout` and `~/.local/bin/lookout-disk`, and starts the 5-minute disk job (`local.lookout.disk`). It works on its own without T3 Code.
- `all` installs both.

`install.sh` is intended for fresh installs and for adding components that are not yet loaded. Any job that is already loaded keeps its current version and settings. Before installing, `install.sh` checks for conflicting binaries or unloaded job files and exits without changes if anything needs attention.

Keep this checkout folder so you can check status or stop individual parts with their existing service scripts:

```sh
./worker-monitor/service.sh stop   # Stop the T3 worker job
./menu-bar/service.sh stop         # Stop the menu bar icon
./service.sh stop                  # Stop the disk job
```

Stopping one job leaves the others running. Replace `stop` with `status` to inspect any job. If `~/.local/bin` is not in your `PATH`, run `~/.local/bin/lookout`.

## Prerequisites

- **Apple silicon Mac running macOS 15 or later**, logged into a desktop session (Lookout runs as per-user LaunchAgents).
- **Blood 0.0.23** to build the worker and disk monitors—available from the [Blood releases](https://github.com/anomalyco/blood/releases) page.
- **Xcode command line tools** (`xcode-select --install`) to build the Swift apps: the menu bar icon, `Lookout.app`, and the optional T3 guidance helper (`lookout-steer`). Running the standalone `./monitor` CLI in `worker-monitor/` does not require Swift.
- **No Rust required for the monitors**: a current Rust toolchain is needed only if you build the optional [investigation tools](investigation/README.md) from a source checkout (not included in monitor-only `package.sh` archives).
- **T3 Code 0.1.17 (for worker monitoring only)**: the worker monitor reads `~/.t3/userdata/statev2.sqlite` in safe read-only mode (including committed WAL data) and depends on T3 Code's private internal projection schema, verified against T3 Code 0.1.17. Recheck after T3 updates. Disk monitoring runs standalone without T3 Code.
- **Optional integrations** (neither is required):
  - **OrbStack**: when `~/.orbstack/run/docker.sock` is present, disk scans include Docker build cache in the inventory, compare Docker images, build cache, volumes, and running containers across sudden drops, and inspect running containers during worktree cleanup checks.
  - **Clove**: when `~/.clove` and a Homebrew Clove binary (`/opt/homebrew/bin/clove` or `/usr/local/bin/clove`) are present, disk inventory measures Clove storage (with writes and network blocked) and the 5-minute disk job tracks worktrees waiting for Clove removal.

## Local data, models, and T3 guidance

- **Local by default**: installing `worker`, `disk`, or `all` makes no network requests, calls no hosted models, and requires no Full Disk Access.
- **Where Lookout writes**: private (`0700`) state directories under `~/.local/state/` (`t3-worker-monitor`, `lookout`, `lookout-menu`, `lookout-app`, plus `lookout-investigation` if installed), binaries under `~/.local/bin/`, `~/Applications/Lookout.app`, and per-user LaunchAgents in `~/Library/LaunchAgents/`.
- **Data boundaries**: worker reports omit prompts, briefs, excerpts, commands, and command output, and redact credential-like patterns before any optional model call. Disk drop new-file scans read file attributes only, never file contents, and skip private user folders.
- **When Drex or custom models are used**: only if you explicitly start the worker monitor with `drex` (configured via `NACE_API_KEY` or macOS Keychain service `local.t3-worker-monitor.nace`) or a custom adapter script—see [Choose a decision model](worker-monitor/README.md#choose-a-decision-model)—or when you enable and run the optional [investigation tools](investigation/README.md) from a source checkout.
- **When T3 guidance is sent**: only if you explicitly sign in with `./worker-monitor/service.sh login` and start the worker job with `--steer`—see [Send guidance in T3](worker-monitor/README.md#send-guidance-in-t3). Manual scans and replays never send messages.

## CLI commands

The `lookout` command is installed by `./install.sh disk` or `./install.sh all` (into `~/.local/bin/lookout`). If you only installed `worker`, use the menu bar icon, `./worker-monitor/service.sh status`, or `~/.local/bin/t3-worker-monitor --status` instead—no `lookout` CLI is required.

```sh
lookout             # Worker signals, disk inventory and waiting worktrees
lookout disk        # Disk report with guidance for each item
lookout alerts      # Worker signals, recent disk alerts and waiting worktrees
lookout fallbacks   # Why the last 100 failed model checks used local rules
lookout cleanup     # Waiting worktrees, applications and open references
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

Lookout groups new disk alerts in one macOS notification per scan. Click it to open that alert's report in `Lookout.app`. Choose **Disk Alerts…** in the menu to browse saved alerts. Notifications need permission for Lookout in System Settings. The local history keeps the last 50 alerts even if delivery fails. Use `lookout alerts` for the reason behind each worker flag and the delivery status when guidance is enabled.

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

Sizes are leads for manual review. APFS can share blocks and Docker can retain space inside its VM—do not add the rows to estimate recoverable space. A cache can still serve an active job, and a stopped container can hold the only copy of a failed test. Lookout leaves ownership, expiry, and deletion to the tools and people responsible for the data.

The disk job stores the latest report and bounded event history together under `~/.local/state/lookout/latest.json`. A nonblocking lock excludes overlapping writes, and a failed capacity check leaves the last report in place. If the file is damaged, stop the disk job, preserve the damaged file under another name, and start the job for a fresh baseline.

> **Rolling back to an older disk monitor:** stop the disk job (`./service.sh stop`), then preserve and move `~/.local/state/lookout/latest.json` aside (for example, `mv ~/.local/state/lookout/latest.json ~/.local/state/lookout/latest.json.bak`) before starting the older build. Older builds use fixed 200 GB / 100 GB thresholds and may reject reports saved with scaled pressure levels.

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

## Services, upgrades, and packaging

The [worker monitor guide](worker-monitor/README.md) covers the independent 15-second T3 job, local rules, optional `--steer` guidance, and optional decision models. In a source checkout, the [investigation guide](investigation/README.md) covers the optional source-only Rust tools (omitted from monitor-only `package.sh` archives).

### Managing and upgrading installed parts

- **Disk app (`Lookout.app`)**: quit `Lookout.app` before upgrading so an open copy does not stay on the old version, then run `./disk-app/install.sh`. It builds and ad-hoc signs `~/Applications/Lookout.app` on this Mac and opens it to check notification permission. It refuses to replace an app it did not install or that has changed. To build without installing, run `./disk-app/build.sh OUTPUT.app` with a new path.
- **Disk command and monitor in an existing installation**: `./service.sh start` installs `~/.local/bin/lookout`, `~/.local/bin/lookout-disk`, and `local.lookout.disk` (refusing conflicting binaries, existing jobs, or a missing `Lookout.app`). To update a recognized earlier installation (from commits `ea05dae`, `27011f2`, `fc651e0`, or `2a64cce`) while leaving the disk job loaded, build `disk-monitor/lookout-disk`, update the app, and run:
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
- Contains no Rust code or binaries (the optional investigation tools remain source-only).

### Verification

With Blood 0.0.23, the Xcode command line tools, and standard macOS tools installed, build the monitors and run each component's checks independently:

```sh
(cd disk-monitor && blood test && blood check && blood lint && blood build -o lookout-disk && ./verify.sh)
./check-service.sh
./disk-app/verify.sh
./menu-bar/verify.sh
(cd worker-monitor && blood test && blood check && blood lint && blood build -o monitor && ./verify.sh && ./verify-guidance.sh && ./verify-steering.sh && ./verify-service.sh)
```

## License and third-party notices

Lookout is released under the [MIT License](LICENSE). Third-party license notices—including Blood 0.0.23 notices and dependency notes for the optional Rust investigation tools—are in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
