# Review helper

`lookout-review.mjs` prepares a code change for an independent reviewer, runs each needed check once, and says what still blocks the change. A lead agent or a person runs it before asking for a review.

Example: a reviewer asks for one fix in a 19-file change, and the fix touches two test files. If the evidence holds, the helper writes a brief for only those two files, the open finding and the files that use them. It also keeps the check results that the fix cannot affect.

It works on this machine only. It never approves a change, cancels a review, pushes, or sends a message. It runs only the commands in your plan, and never one from the candidate, a log or a saved case. It is not part of the install or the release archive.

**Needs:** Git and Node.js, with no packages to install. Tested with Node 24 on macOS. It should work on Linux and WSL, but nobody has tested that yet.

## Use it

### 1. Write a plan

Keep the plan outside the repository, so a candidate cannot change its commands. You write it once per project.

```json
{
  "schema": 1,
  "aliases": { "@/": "src/" },
  "risk": [{ "reason": "shared API", "paths": ["src/api/**"] }],
  "areas": [
    {
      "id": "price-oracle",
      "kind": "checks",
      "paths": ["oracles/price.*"],
      "witness": { "file": "vitest.config.ts", "contains": "oracles/**/*.oracle.ts" },
      "evidence": "Only the test runner loads these files.",
      "covers": ["prices"]
    }
  ],
  "checks": [
    {
      "id": "price-tests",
      "stage": "focused",
      "argv": ["pnpm", "exec", "vitest", "run", "src/price.test.ts"],
      "inputs": ["src/price.test.ts"],
      "covers": ["prices"],
      "environment": { "commands": [["node", "--version"]], "files": ["node_modules/.pnpm/lock.yaml"], "env": [] }
    },
    {
      "id": "price-faults",
      "stage": "focused",
      "argv": ["pnpm", "exec", "oracle-gaps", "--package", ".", "--only", "late-price,early-price", "--out", "{report}"],
      "report": "oracle-gaps",
      "suite": "prices",
      "targeted": true,
      "inputs": ["oracles/price.*", "src/price.ts"],
      "environment": { "commands": [["node", "--version"]], "files": ["node_modules/.pnpm/lock.yaml"], "env": [] }
    },
    { "id": "all-tests", "stage": "final", "argv": ["pnpm", "test"] },
    { "id": "all-faults", "stage": "final", "argv": ["pnpm", "exec", "oracle-gaps", "--package", ".", "--out", "{report}"], "report": "oracle-gaps", "suite": "prices" }
  ]
}
```

| Field | Meaning |
| --- | --- |
| `stage` | `focused` checks run while you edit. `final` checks run after approval. |
| `inputs` | Files that the check reads. The helper adds their JavaScript and TypeScript imports, and shared settings such as lockfiles. Without `inputs` and `environment`, every file counts. |
| `environment` | Tool versions, files and variables that can change the result. A check gets no other variables, except basics such as `PATH` and `HOME`. |
| `covers` | A name for a rule. A change in an area with that name selects every check with the same name. |
| `areas` | Files whose effect you can show to be contained. `checks` areas hold tests. For a `code` area, list the files that may use it in `callers`. |
| `witness` | A file and a text that prove the evidence still holds, for example the pattern that finds the tests. |
| `risk` | Shared files. A change to one always gets a full review. |
| `report`, `suite`, `targeted` | How to read the outcome of each fault. `targeted` marks a check that tries only some faults. |
| `retired` | `{ "suite": { "fault": "reason" } }` for a fault that you removed on purpose. |

In `argv`, the helper fills in `{base}`, `{head}` and `{report}`.

### 2. Edit and check

```sh
R="node /path/to/lookout/review/lookout-review.mjs"
COMMON="--repo . --task price-fix --plan ~/plans/shop.json --base BASE_SHA"

$R select $COMMON   # show the affected checks, run nothing
$R run $COMMON      # run them, or reuse results on the same inputs
```

These examples need Bash. In zsh, write `${=COMMON}` and `${=R}`.

### 3. Ask for a review

Commit first. The helper refuses uncommitted work and branch names.

```sh
$R handoff $COMMON --contributor anthropic:claude-opus --reviewer google:gemini-pro
```

Name everyone who wrote part of the candidate. The reviewer must come from another company. The command prints the folder with `brief.md`, `full.patch`, `delta.patch` (for a repair) and `handoff.json`. Give `brief.md` to a new reviewer as its task text, for example in `delegate_task` with the role `review`. Use `--inline` if the reviewer cannot read the patch files.

Save the reviewer's reply with the model that really ran, not the one you asked for:

```sh
$R record --repo . --task price-fix --handoff HANDOFF_ID --executed google:gemini-pro --result reply.md
```

The helper reads only the `lookout-verdict` block. If the block is missing, ask the same reviewer for it. If you stopped the review or sent it a newer commit, save `--cancelled REASON` and write a new handoff.

### 4. Finish

```sh
$R run $COMMON --stage final --background
$R status $COMMON   # exit 0 means ready, 3 means something still blocks it
```

Final checks start only after the focused checks pass and an independent reviewer approves. `status` lists every blocker.

## What a review covers

The first review covers the full diff. After a repair, the next one covers **only the change** if all of these hold:

- An earlier review on the same base is complete and independent, and its commit is in the history of the candidate.
- Every review behind it holds too, back to a full one. The helper computes each saved hash again.
- Every changed file is in an area with confirmed evidence, and a check for that area passed.
- That check tried every fault that an earlier run caught, and none was lost.
- Every file that uses the change is expected.
- The change touches no shared file, permission, timing or recovery rule. This word search does not apply to `checks` areas, because tests cannot change the product.

Otherwise the next review covers the full diff, and the brief says why. `--full` always asks for one. A reviewer can ask for one too, with `needsFull`.

A review of a change must answer every open finding and name every caller that it read. If something is missing, the helper saves it as partial, and it approves nothing. Findings stay open until a complete review closes them. Use `--explain ID=TEXT` to tell the next reviewer why you disagree with a finding.

Approved content is not reviewed again. A new commit with the same base and the same diff keeps its review.

## When a result counts

A result belongs to a command, the content of its inputs, and its environment. A new commit alone does not repeat it. It stops counting when an input, a tool version, the machine or a declared variable changes, after 12 hours (`maxAgeHours`), or when its time is in the future.

- **One owner:** if several agents ask for the same work in one task, one runs it and the others see `already running`.
- **Failures:** a failed check does not run again on the same inputs unless you give `--retry REASON`. A passed check repeats only if you also name it with `--only`.
- **Faults:** the helper compares faults one by one. A lost fault blocks the change even if the total is better. Exit code 0 from `oracle-gaps` does not count as a pass.
- **Crashes:** if a worker dies, the work is free again after its last child process ends.

For a check on another machine, `claim --check ID --worker LABEL` reserves it and prints the command and an answer form. `finish --job JOB --result FILE` saves the answer, and `release` gives the reservation back. The helper trusts that answer and marks it as reported.

To check a handoff folder later or in another clone, run `verify --repo DIR --bundle FOLDER`. It fails if the commit moved, a patch changed, or the reviews behind it no longer hold.

## Learn from past work

```sh
$R replay review/cases/schedule.json review/cases/dashboard.json
```

`replay` measures a saved case and gives one recommendation with its evidence. It shows time to the first revision, review, repairs and checks, and counts parallel work once. It also applies the current rules to each review in the case.

| Case | Recommendation | What the rules show |
| --- | --- | --- |
| `schedule` | Wait for the focused fault check before the review. | One review was cancelled after 9.8 minutes. A later one got the full diff, but 3.4 minutes of waiting would have made a review of two files enough. |
| `dashboard` | List all states of "failure recovery" and test them together. | Five of six reviews found a new blocking problem there. |

Both cases come from real work. Their paths, checks and findings are selected, renamed and incomplete, so they do not prove that a change could merge. Waiting time was not recorded.

## Limits

- The search for callers reads text. It can miss dynamic loading and effects at run time. That is why a small review also needs an area, a witness and a check.
- The plan is trusted. If its evidence or inputs are wrong, the decisions are wrong.
- A lockfile does not prove that the installed packages are intact. Declare more files if that matters.
- A targeted fault check that skips known faults leads to a full review.
- Work that started on another machine stays reserved until you release it.

State is in `~/.local/state/lookout-review`, or in `LOOKOUT_REVIEW_STATE`. It holds briefs, patches and logs, and only your user can read it. Delete a task folder when you no longer need it.

## Tests

```sh
cd review && node --test test/*.test.mjs
```

The tests use temporary repositories and the public commands. They need no network and do not touch your projects. To repeat a random case, set `SEED`.
