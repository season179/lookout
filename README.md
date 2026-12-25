# Lookout

Lookout watches T3 work and disk usage on this Mac. Two independent Blood programs run under separate login jobs. The command combines their reports. Neither job deletes files, interrupts work, answers prompts or sends chat messages.

```sh
lookout             # Current worker signals, free space and inventory
lookout disk        # Disk report with guidance for each item
lookout alerts      # Current worker signals and the last 50 disk alert events
lookout --json      # Both snapshots with freshness flags
lookout scan        # Take the next disk sample now, using the usual inventory rules
```

## Disk

The disk job samples the Data volume every five minutes while the Mac is awake. It runs an inventory on the first sample, after 24 hours, on a sudden drop or on entry into a worse pressure level. A scan resets the 24-hour timer. The first inventory establishes a baseline.

| Trigger | Response |
| --- | --- |
| Below 200 GB free | Warning |
| Below 100 GB free | Critical warning |
| Free space falls at least 10 GB between successive samples up to 15 minutes apart | Check for a spike. Consecutive spikes share one warning. |
| A measured item grows by at least 5 GB since the last inventory | Flag the item by name. |

Lookout groups new disk alerts in one macOS notification per scan. Delivery depends on notification settings. The local history keeps the report even if delivery fails. Worker signals remain available through the command in shadow mode.

Amounts use decimal GB. Growth is a positive change between two successful measurements. Missing and inaccessible items have no baseline. An absent or sleeping service can miss short bursts. Small consecutive drops may only surface at the next inventory. The desktop command marks worker data stale after a minute and disk data after eleven minutes.

The inventory covers 25 sources including developer caches, browser data, T3 scratch folders and worktrees, Orca bot runs, Hermes cache, local OrbStack build cache and Clove storage. Docker images, containers and volumes are outside the build cache total. The pnpm row counts package files without links or indexes. Lookout runs Clove’s disk report with writes and network access blocked. If macOS cannot apply those restrictions, Clove usage shows as unavailable. The inventory gives its commands a combined 100-second budget. A timeout shows as unavailable. Growth comparisons restart after any missing or unavailable reading.

Sizes are leads for manual review. APFS can share blocks and Docker can retain space inside its VM. Don't add the rows to estimate recoverable space. A cache can still serve an active job. A stopped container can hold the only copy of a failed test. Lookout leaves ownership, expiry and deletion to the tools and people responsible for the data.

The disk job stores the latest report and bounded event history together under `~/.local/state/lookout/latest.json`. A nonblocking lock excludes overlapping writes. A failed capacity check leaves the last report in place. If the file is damaged, stop the disk job, preserve the damaged file under another name and start the job for a fresh baseline.

## Services and verification

The [worker guide](worker-monitor/README.md) describes the independent 15-second T3 job, local rules and optional decision models. The disk collector uses fixed rules. It needs no model, network service or Full Disk Access.

From this folder with Blood 0.0.23 and macOS tools installed, build the disk monitor and check the two components independently.

```sh
(cd disk-monitor && blood test && blood check && blood lint && blood build -o lookout-disk && ./verify.sh)
./check-service.sh
(cd worker-monitor && blood test && blood check && blood lint && blood build -o monitor && ./verify.sh)
```

The root `./service.sh start` installs the command, disk binary and a per-user LaunchAgent. It refuses conflicting binaries and existing jobs. Use `./service.sh status` to inspect the disk job and `./service.sh stop` to disable it. The existing worker job has its own service script in `worker-monitor`. Stopping one leaves the other running.
