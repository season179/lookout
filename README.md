# Lookout

Lookout watches T3 work, disk usage and worktrees waiting for Clove to remove them on this Mac. Two independent login jobs collect the reports. The worker job can also [send guidance in T3](worker-monitor/README.md#send-guidance-in-t3) when enabled. Neither job deletes files, interrupts work or answers prompts.

The optional [investigation tools](investigation/README.md) help T3 agents choose evidence, rank candidate sources and check several questions at once. They run on demand and have a separate switch.

```sh
lookout             # Worker signals, disk inventory and waiting worktrees
lookout disk        # Disk report with guidance for each item
lookout alerts      # Worker signals, recent disk alerts and waiting worktrees
lookout fallbacks   # Why the last 100 failed model checks used local rules
lookout cleanup     # Waiting worktrees, applications and open references
lookout --json      # All three snapshots with freshness flags
lookout scan        # Take the next disk sample now, using the usual inventory rules
```

When a decision model fails, `lookout` and `lookout alerts` show the task, model and reason. Run `lookout fallbacks` to see past failures even after the model recovers. This works with Drex and custom adapters.

## Menu bar

Click the binoculars to see which T3 tasks Lookout is watching, when it last scanned and when Nace Drex last answered. The menu reads the local worker report every five seconds. Opening it makes no network requests.

Each task shows its T3 title, the latest progress estimate or reason to check it, and how recently T3 recorded activity. This includes lead threads and their workers. A task may stay visible after reporting a result if commands are still open. The menu lists up to 200 tasks, puts those needing attention first and counts any remaining tasks.

Each task shows the interval Drex chose and the time remaining. For example, **Drex chose 75s · in 42s** means 33 seconds have passed since the assessment. The interval can change with every answer. **Drex intervals** groups current tasks by their chosen interval, shortest first. It excludes local decisions, retries and deferred checks.

Lookout picks up due tasks on the next 15-second scan. A change in the task's warning can bring the check forward. Local rules handle clear problems such as handoffs and missed starts. Drex skips unchanged evidence. If a request fails, the menu shows when Lookout will retry.

- An open command is one T3 has yet to mark finished. A long test run can have several.
- Drex may have too little evidence to judge progress. The next assessment can change that estimate.
- A request for input, a repeated command or a long pause can flag a task for review. Check the task in T3 before intervening.

| Binoculars | Meaning |
| --- | --- |
| Filled | At least one task is using a Drex answer and none are using fallback. Lookout can reuse an answer for up to 315 seconds. |
| Outline | The scan is fresh, but no task is using a Drex answer. Open the menu to see why. |
| Warning triangle | At least one task is using local rules because a Drex request failed. This takes priority over filled binoculars. |
| Clock | The report is stale. Lookout expects a new scan within a minute. |
| X | The report is missing, unreadable, invalid or dated in the future. |

The last answer time reflects the most recent Drex decision the menu has seen since it started. It stays visible when no workers are active. Local checks run on every scan, even when Drex supplies the decision.

With the Xcode command line tools installed, run `./menu-bar/service.sh start` once to build the icon and start it at login. **Quit Lookout Menu** hides it until the next login or start. Use `./menu-bar/service.sh stop` to disable it, then start again to install a new build. The worker and disk jobs run independently. Run `./menu-bar/verify.sh` to check the menu without changing the installed jobs.

## Worktree cleanup

Choose **Worktree Cleanup…** from the menu or run `lookout cleanup`. The disk job checks every five minutes while the Mac is awake. It looks for a removal Clove has already requested or repeated failures to eject a clone. A merged pull request alone never starts a timer.

| Observed wait | What happens |
| --- | --- |
| Under 30 minutes | Lookout gives Clove time to retry quietly. |
| 30 minutes | The worktree appears in the report and menu count. |
| 6 hours | A stable background process that appears to have kept only its working directory can trigger an alert. |
| 24 hours | Other unresolved cases can trigger an alert, including ones where Lookout cannot identify the holder. |

Evidence of ongoing work pauses alerts and resets the quiet period. Gaps over eleven minutes do not count toward the wait. Lookout groups newly due cases in one notification and alerts once per incident. You can snooze an upcoming alert for a day or undo the snooze. Clicking a notification opens the current list. Resolved worktrees leave the list quietly.

The report shows what Lookout could see. An open editor may still contain unsaved work. A service can hold a folder as its working directory even when no container uses it. Start shared services from your home directory, then run project commands in the worktree. For example, use `(cd "$HOME" && orb start)`. For temporary project services, arrange for the task that started them to release them when it finishes.

Lookout reads local Clove state and new entries in the PR watcher's log. It checks open files, T3 activity and running containers through local Docker sockets, including OrbStack. A file open for writing counts as possible ongoing work even if the process is idle. Other users' processes, remote engines and activity inside a VM may be invisible. Lookout never stops a process, unmounts a volume or runs a cleanup command. Clove owns removal and retries.

The current incidents and log position live in `~/.local/state/lookout/cleanup.json`. The first check starts at the end of the log. Without a pending request, Lookout needs eject failures on separate checks and drops the case after two hours of successful checks without another failure. A failed check leaves the previous evidence available. If the report contains damaged data, Lookout keeps a copy beside it and starts the timers over.

## Disk

The disk job samples the Data volume every five minutes while the Mac is awake. It runs an inventory on the first sample, after 24 hours, on a sudden drop or on entry into a worse pressure level. A scan resets the 24-hour timer. The first inventory establishes a baseline.

| Trigger | Response |
| --- | --- |
| Below 200 GB free | Warning |
| Below 100 GB free | Critical warning |
| Free space falls at least 10 GB between successive samples up to 15 minutes apart | Check for a spike. Consecutive spikes share one warning. |
| A measured item grows by at least 5 GB since the last inventory | Flag the item by name. |

Lookout groups new disk alerts in one macOS notification per scan. Click it to open that alert's report in Lookout.app. Choose **Disk Alerts…** in the menu to browse saved alerts. Notifications need permission for Lookout in System Settings. The local history keeps the last 50 alerts even if delivery fails. Use `lookout alerts` for the reason behind each worker flag and the delivery status when guidance is enabled.

Amounts use decimal GB. Growth is a positive change between two successful measurements. Missing and inaccessible items have no baseline. An absent or sleeping service can miss short bursts. Small consecutive drops may only surface at the next inventory. The desktop command marks worker data stale after a minute and disk data after eleven minutes.

### Alert reports

Each report shows free space before and after, then three kinds of evidence. Each has its own period, so the amounts may not add up to the drop.

- **Docker growth** compares two consecutive five-minute checks of local OrbStack. Lookout asks for images, build cache and volumes separately. It also checks each running container's writable files independently and lists up to 10 that grew. The report names failed checks and keeps the results that came back. A missing measurement leaves a gap until there are two readings to compare.
- **New files by folder** appears only for a new alert after a sudden drop. It uses macOS file-event history to find files created between the two samples in your home and temporary folders. It lists up to 10 folders within a 5-second budget and reads file attributes, never contents.
- **Growth since the previous inventory** covers the sources below. It can start up to a day before the drop. For example, a cache that grew overnight can appear here even if it stayed the same during the five-minute drop.

Docker has its own measurement period because the checks take time. Lookout matches containers by ID. A new container counts from zero. An older container that was stopped or could not be measured at the previous check has no comparable size. The Docker totals can share layers and the Mac can allocate space differently. Don't add them together. The inventory also tracks build cache over its longer period.

Each Docker request has three seconds. Lookout checks up to 100 containers per scan, rotates the starting point and reports skipped checks. A gap of more than 15 minutes starts a fresh comparison. The report groups Docker with the drop only when both ends of the measurement period are within 30 seconds of the corresponding free-space readings.

The new-file search skips Desktop, Documents, Downloads, Movies, Music, Pictures, Trash and the Library folders that hold private app data, such as Mail, Messages, Containers and CloudStorage. This avoids privacy prompts but can miss the cause. It also leaves out deleted files, growth of older files, swap, snapshots and other volumes. The report says when it knows the list is incomplete. The exclusions and limits are fixed in `disk-app/Recent.swift`; change them there and run the installer again.

Alerts saved by older versions stay in the list. They show their original text and free space, with a note that no other evidence was saved.

### Inventory and storage

The inventory covers 25 sources including developer caches, browser data, T3 scratch folders and worktrees, Orca bot runs, Hermes cache, local OrbStack build cache and Clove storage. Lookout asks Docker for the build cache total directly. The pnpm row counts package files without links or indexes. Lookout runs Clove’s disk report with writes and network access blocked. If macOS cannot apply those restrictions, Clove usage shows as unavailable. The inventory gives its commands a combined 100-second budget. A timeout shows as unavailable. Growth comparisons restart after any missing or unavailable reading.

Sizes are leads for manual review. APFS can share blocks and Docker can retain space inside its VM. Don't add the rows to estimate recoverable space. A cache can still serve an active job. A stopped container can hold the only copy of a failed test. Lookout leaves ownership, expiry and deletion to the tools and people responsible for the data.

The disk job stores the latest report and bounded event history together under `~/.local/state/lookout/latest.json`. A nonblocking lock excludes overlapping writes. A failed capacity check leaves the last report in place. If the file is damaged, stop the disk job, preserve the damaged file under another name and start the job for a fresh baseline.

## Services and verification

The [worker guide](worker-monitor/README.md) describes the independent 15-second T3 job, local rules and optional decision models. The disk collector uses fixed rules. It needs no model, network service or Full Disk Access.

From this folder with Blood 0.0.23, the Xcode command line tools and macOS tools installed, build the monitors and check each component independently.

```sh
(cd disk-monitor && blood test && blood check && blood lint && blood build -o lookout-disk && ./verify.sh)
./check-service.sh
./disk-app/verify.sh
./menu-bar/verify.sh
(cd worker-monitor && blood test && blood check && blood lint && blood build -o monitor && ./verify.sh && ./verify-guidance.sh && ./verify-steering.sh && ./verify-service.sh)
```

For a new installation, install the app first. The disk service refuses to start without it.

```sh
./disk-app/install.sh
./service.sh start
```

`./disk-app/install.sh` builds and signs `~/Applications/Lookout.app` on this Mac, then opens it to ask for notification permission. Run it again to upgrade. It refuses to replace an app that it did not install or that has changed. Quit Lookout.app before an upgrade, because an open copy keeps running the old version. To build without installing, run `./disk-app/build.sh OUTPUT.app` with a new path.

To update the disk reports in an existing installation, build the disk monitor and update the app and command. The disk job can stay loaded.

```sh
./disk-app/install.sh
./disk-app/upgrade-command.sh --with-disk
```

`upgrade-command.sh` recognizes the command from commits `ea05dae`, `27011f2`, `fc651e0` and `2a64cce`. With `--with-disk` it also updates the original installed disk binary for the faster inventory check. It refuses to replace unknown versions and exits if a scan is running. Omit the flag to update just the command.

If the menu is already installed, restart it to build the version with **Worktree Cleanup…**.

```sh
./menu-bar/service.sh stop
./menu-bar/service.sh start
```

The root `./service.sh start` installs the command, disk binary and a per-user LaunchAgent. It refuses conflicting binaries and existing jobs. Use `./service.sh status` to inspect the disk job and `./service.sh stop` to disable it. The existing worker job has its own service script in `worker-monitor`. Stopping one leaves the other running.
