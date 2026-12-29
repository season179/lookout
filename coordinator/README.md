# Lookout coordinator trial

A lead can give one group of independent jobs to this local T3 provider. Each worker finishes in its own delegated thread. The coordinator collects the results and returns one report. Single jobs and dependent steps can still use ordinary delegation.

## Trial setup

Use a local ACP provider named `lookout-coordinator`, model `default`. Run Python 3 with `-EsB` and the absolute path to `provider.py`. Keep `decision.py` beside it. Turn on the trial only for leads. The existing worker monitor and menu app run independently.

For each ready group of two to eight jobs the lead calls `delegate_task` once with the coordinator target, async mode, shared isolation and inherited permissions. The entire task is a JSON object with a `jobs` array. Each job needs a distinct title, a task and a target with both `providerInstanceId` and `model`. Each job retains its own role, model options and workspace isolation. Keep machine and project identifiers in the job target. Never send the same work through both routes.

Use a fresh coordinator task for each group. After a lost launch reply, the coordinator looks up its request in its own T3 activity. It never resends an ambiguous launch after a restart. If no record is available, check T3 before retrying. A restart during early alert delivery may repeat that alert. Use T3's normal task cancellation to stop the group. Turning off the trial still allows accepted groups to finish.

When one result arrives early, obvious problems go to the lead immediately. For other reports Drex Max v2.5 decides whether attention can wait. A missing key, an invalid response or low confidence triggers an alert. A hold changes the timing of delivery only. The original report is still part of the combined result. The lead remains responsible for acceptance, verification and decisions.

Local questions and approval requests can arrive through Lookout's existing worker monitor. The coordinator checks T3 for the named worker before alerting the lead. It never answers requests. This depends on the monitor sending guidance. Without a notification the coordinator can remain waiting. Check the worker thread if an expected result is missing.

If T3 cannot confirm a final result, the waiting report includes previously received reports. Treat any unverified activity as provisional. Send a status request to the same coordinator thread to reconcile the results without repeating the assignments.

The decision request uses the existing Lookout Keychain entry `local.t3-worker-monitor.nace` or `NACE_API_KEY`. The coordinator stores jobs and reports under `~/.local/state/lookout-coordinator/threads` to resume interrupted work. The `ENABLED` file in the parent directory admits new batches. Remove it and revert the trial's lead instructions to stop new work. Leave the provider registered for existing batches.

## Evaluation

Run `python3 measure.py --start ACTUAL_UTC_START` to compare the trial against the previous seven days. Use an ISO timestamp with a time zone. If a trial has paused, add `--trial-state /path/to/trial.json`. Its first `activated_at` must match the start time. Each item in `pauses` has a `paused_at` timestamp and an optional `resumed_at` timestamp. Direct launches during a pause are excluded.

Compare groups of the same size, lead model and worker location. The report groups overlapping assignments sent within two minutes of the first dispatch and excludes groups larger than eight from timing comparisons. Report how many groups matched, any lost or duplicate results, interruptions and time to last delivery. A quiet day or a different task mix can obscure regressions. Inspect the actual work before attributing a change to the coordinator.

Run the offline checks from this directory with `python3 -B -m unittest discover`.
