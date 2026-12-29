# Lookout investigations and Drex tools

Optional standalone Rust CLI and read-only MCP server (`lookout-investigation`) for T3 agents. It helps gather evidence for a failed test, CI run, blocked merge, or release, rank candidate sources, and check several questions at once before deciding what needs fixing.

A lead can always request more evidence. The tool never declares a case solved, runs tests, changes a project, approves a request, or retries a job.

This component is optional, source-only (not bundled in `package.sh` archives), and independent of the Blood monitors, menu bar icon, disk job, and worker delegation. See the [Lookout overview](../README.md) for the Mac monitors.

## Prerequisites and data scope

- **Target and toolchain**: Apple silicon Mac on macOS 15+ (uses macOS system `curl` and Keychain) and a current Rust toolchain. This is the only part of Lookout that requires Rust.
- **When Drex is called**: only when enabled via `lookout-control` and explicitly invoked via MCP or CLI, using the existing macOS Keychain entry (`local.t3-worker-monitor.nace`) or `NACE_API_KEY`. A timeout, invalid reply, or missing key falls back locally (`method=fallback` for the planner, `method=unavailable` for `--rank`/`--decide`).
- **No logging**: prompts, file contents, and results are not logged by this helper.

## Choose a tool

Use these tools when judgment could reduce follow-up work. Skip them when a lookup, rule, or known error location already answers the question. Check the source before acting. No score grants permission or replaces a required check.

| Need | MCP name | Command flag |
| --- | --- | --- |
| Prioritize several plausible logs, files, or search results | `drex_rank` | `--rank` |
| Check several conditions in the same evidence | `drex_decide` | `--decide` |
| Choose the next independent reads and keep track of missing evidence | `lookout_investigate` | `--plan` |
| Read bounded excerpts from the current project | Shell only | `--local 'question'` |

Each command accepts standard input. Use `--tools` for the current tool names and JSON schemas. The examples below make one request each to Drex Max v2.5 when enabled. Use already authorized access. If a call would require a user approval prompt, skip it and continue with ordinary tools.

Ranking and decisions both allow 32,000 characters of text for context or state. For an object, the state limit applies after JSON encoding. The complete request, including question instructions and JSON escaping, must fit in 48,000 encoded characters. Oversized requests are rejected before a call.

### Rank candidates

Give each candidate a short ID and put its path or description in the value. Use 2–32 candidates of up to 600 characters each. Add optional `context` for shared evidence. Every candidate comes back with its own probability of relevance. Ties preserve input order.

```sh
printf '%s\n' '{"question":"Which file could explain an expired cached price?","candidates":{"render":"Format a price","ttl":"Set cache expiration","sort":"Sort results"}}' |
  ~/.local/state/lookout-investigation/lookout-investigation --rank
```

### Judge several things at once

Send text or a JSON object as `state` and 1–16 named questions. Keep IDs and labels to letters, digits, underscores, and hyphens, starting with a letter or digit. Start with a small excerpt.

```sh
~/.local/state/lookout-investigation/lookout-investigation --decide <<'JSON'
{
  "state": "Unit tests passed. The API test got a 502 instead of 200. No retry was attempted.",
  "questions": {
    "retried": {"type":"noul","instructions":"Was there a retry?"},
    "area": {"type":"choice","instructions":"Which check failed?","criteria":{"api":"API test","unit":"Unit tests","unknown":"Unclear"}},
    "impact": {"type":"score","instructions":"How did this affect the check?","criteria":["passed","warning","failed"]}
  }
}
JSON
```

Read `noul` as the probability of yes. A confident no has a low `noul`. Inspect competing labels for close choices. A score is the expected index of an ordered level, starting at zero. See the [question formats](https://console.nace.ai/docs/drex/guides/questions) and [answer guide](https://console.nace.ai/docs/drex/guides/reading-answers).

Both commands return the method, elapsed milliseconds, and token counts when supplied. A failed request gives `method=unavailable` and a short reason, with no predictions. CLI exit 3 and MCP `isError` signal unavailability. Use normal tools to proceed. Invalid CLI input exits 2 before a request. The tools never retry automatically.

## Investigate a failure

For local failures, start in the authorized project directory. Give the command a short excerpt of an existing failure. It reads likely source and test files in groups of at most three. It returns numbered excerpts, unread alternatives, and unavailable paths. The shell keeps its existing permissions.

```sh
printf '%s\n' 'tests/test_orders.py:32 expected 1500, received 1600 in src/orders.py:73' |
  ~/.local/state/lookout-investigation/lookout-investigation --local 'Why did the proration test fail?'
```

Local discovery is bounded and can miss files. It skips links, binary files, and excluded paths. It does not apply project ignore files. For large logs the command searches the first and last 32 MiB. It keeps the beginning, the end, and excerpts around likely errors, up to 80,000 characters. When `input_truncated` is true, check the original log for missing frames. Use normal tools to inspect missing or incomplete evidence.

For a remote run, send JSON to the command below. The optional read-only MCP tool `lookout_investigate` takes the same arguments when registered. Neither interface to the planner opens project files or calls the forge. Fetch the suggested evidence with the tools and permissions already available in that project. Pass observations back when another ranking would help. The planner has no session state.

```sh
printf '%s\n' '{"scope":"merge","question":"Why is the current head blocked?"}' |
  ~/.local/state/lookout-investigation/lookout-investigation --plan
```

Use `test`, `ci`, `merge`, or `release` for built-in catalogs. Choose the scope explicitly when investigating a blocker. A merge investigation prioritizes the current revision, checks, and merge rules. A release investigation requires the workflow. A test investigation keeps its test evidence even if the question mentions a recent merge. Read logs for every failed or cancelled check. If a log indicates an HTTP outage, verify service recovery before recommending a retry.

An ID in `observations` means the caller supplied text, which still needs verification. Put failed lookups in `unavailable`. A gap can remain even when no further reads are ready. If a required policy is absent from a custom catalog, `outside_catalog` lists it separately. Check that evidence directly before concluding what blocked the run.

Use `custom` to choose among named read-only sources. Keep the question, choices, and required IDs across calls. Update observations with the actual evidence on each call. The example unlocks the log only after the job list has been read.

```json
{
  "scope": "custom",
  "question": "Why was the job interrupted?",
  "choices": [
    {"id":"jobs","description":"Check conclusions"},
    {"id":"logs","description":"Failed job output","requires":["jobs"]},
    {"id":"events","description":"Runner termination history"},
    {"id":"resources","description":"Memory and CPU history"},
    {"id":"history","description":"Earlier runs"}
  ],
  "observations":[{"id":"jobs","text":"simulation failed with signal 9"}],
  "required":["logs"]
}
```

## Decisions

Rules handle small groups, exact local frames, and essential prerequisites. When there is room for additional evidence and more than three choices, Drex Max v2.5 ranks ready reads. Scores can change their order only. The local command re-ranks with the results of each group for up to four groups. A timeout, invalid reply, or missing key switches to local ranking. Check the returned method to distinguish `rules`, `drex`, and `fallback`.

When the planner calls Drex it reports elapsed milliseconds. A successful ranking reports `selection_changed` when comparing the chosen read set with the local ranking after including all mandatory items. Reordering the same parallel reads counts as unchanged. This measures a difference in selection. Time saved and answer quality require separate comparison. A failed request reports a reason alongside the local fallback.

## Setup, upgrades, and rollback

Build in this folder with a current Rust toolchain. Only the compiled `lookout-investigation` runtime is installed into `~/.local/state/lookout-investigation/`. The separate `lookout-control` binary manages installation, the runtime switch, and optional agent profile edits from this checkout.

### Plain setup (tools only, no profile edits)

```sh
cargo build --release --locked
target/release/lookout-control install
target/release/lookout-control start
target/release/lookout-control status
```

Plain `start` enables the tools without opening or modifying any agent instruction files (`status` reports `Enabled (tools only)`). Run `target/release/lookout-control stop` to disable the tools (`status` reports `Disabled`); when started without `--profiles`, plain `stop` leaves profile files untouched (unless an enabled legacy integration or prior profile record is present).

### Optional agent profile integration (`start --profiles`)

If you want `lookout-control` to add Drex and lead investigation instructions to your agent profiles, run:

```sh
target/release/lookout-control start --profiles
target/release/lookout-control status
```

`start --profiles` explicitly edits three existing regular files (not symlinks):

- `~/AGENTS.md`
- `~/.claude/CLAUDE.md`
- `~/.gemini/GEMINI.md`

Each of the three files must already exist and contain **exactly one** line starting with `- **Orchestrator only.**` (ending with a newline). `lookout-control` inserts the Drex tools line before that anchor and the Lookout investigations lead line after it, and `status` reports `Enabled (3/3 lead profiles, 3/3 Drex profiles)`. If any file is missing, is a symlink, does not contain that single anchor prefix, or has an edited Lookout rule, `start --profiles` refuses before changing any file (and rolls back on partial failure).

Running `target/release/lookout-control stop` disables the tools and removes unmodified Lookout instructions from those three files while keeping other profile edits intact.

If an older release left unmarked Lookout rules behind in those profile files (for example, after it was already stopped or without a profile record), run `target/release/lookout-control stop --profiles` to explicitly clean them up. Plain `stop` handles enabled legacy integrations and `--profiles` runs, and otherwise avoids opening profile files.

### Upgrading an existing integration

1. Run `target/release/lookout-control stop` first (`install` refuses while enabled). `stop` recognizes both current and earlier Lookout instruction lines and leaves other profile text intact; an edited instruction is left untouched for manual reconciliation. Never replace an entire profile to fix a single rule.
2. Keep the previous release outside `~/.local/state/lookout-investigation/` until you verify the new build.
3. Build and install the new binary:
   ```sh
   cargo build --release --locked
   target/release/lookout-control install
   ```
4. Start the mode you want:
   - `target/release/lookout-control start` for tools only (no profile edits), or
   - `target/release/lookout-control start --profiles` to re-enable an existing profile integration (check `status` for `3/3 lead profiles, 3/3 Drex profiles`).

### Registering the MCP server in T3 Code

In T3 Code, use `t3_mcp_server_update` to register `lookout-investigation` with the absolute path to `~/.local/state/lookout-investigation/lookout-investigation` and one argument, `--mcp`. Check the server list and all three tool names (`drex_rank`, `drex_decide`, `lookout_investigate`) in a new session. Existing sessions may retain a previously launched server. Use the CLI flags if MCP registration is unavailable.

### Stopping and rolling back

Run `target/release/lookout-control stop` to disable the tools (and remove managed instructions from an active `--profiles` or enabled legacy integration). Use `target/release/lookout-control stop --profiles` when you also want to explicitly clean up old unmarked profile remnants. The server checks the switch on each call; a read or request already in progress can finish. To return to an earlier release, reinstall its saved runtime (and profile instructions if used) and update the T3 MCP registration to match. Worker delegation and the Blood monitors are independent of this switch.

## Verification

Run from this folder:

```sh
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
```

The suite uses temporary profiles and simulated model responses. No live model request is required.

Requests are bounded at 8 MiB and replies from Drex at 64 KiB. Use strings for identifiers beyond 64-bit integer range. Duplicate object fields, invalid Unicode, excessively deep nesting, and unrepresentable numbers are rejected. The server can process the next request after a malformed line.

## License

Released under the [MIT License](../LICENSE). See [THIRD-PARTY-NOTICES.md](../THIRD-PARTY-NOTICES.md) for Rust crate license notes.
