# Packaged app tests

[Build the bundle and run a first scenario](../scripts/canary/README.md). Run the commands below from the repository root on macOS with Python 3.9 or later.

## Choose a scenario

| Scenario | What it checks |
| --- | --- |
| `ghostty-monaco-restore` (default) | Write files from zsh, edit and save `README.md` in Monaco, return to Ghostty with ⌘1, quit and use both columns again after relaunch. |
| `multi-agent-routing` | Type into two simulated Claude sessions in separate spaces. Only the intended terminal receives each input. A Mission delivers its question and reply once. The permission badge includes a reason. |
| `sidebar-breakpoints` | Narrow the window from 940 to 900 to 899 pt and widen it through 900 and 939 to 940 pt. The sidebar folds at 899 and reopens at 940. Controls stay reachable and the saved preference survives a restart. Repeat with animation toggled. |

```sh
scripts/canary.sh --list-scenarios
scripts/canary.sh Nirux.app --scenario multi-agent-routing --evidence-dir /tmp/nirux-multi
scripts/canary.sh Nirux.app --scenario sidebar-breakpoints --evidence-dir /tmp/nirux-sidebar
scripts/canary.sh Nirux.app --scenario all --triage --evidence-dir /tmp/nirux-suite
```

[Scenario definitions](../scripts/canary/scenarios.py) list steps and checks. Each run verifies saved state and child process cleanup. See `steps[].invariants` and `invariantsSummary` in `report.json`.

### Select tests for a branch

```sh
git diff --no-renames --name-only -z origin/main HEAD | scripts/select-canary-scenarios.sh -z --json
scripts/canary.sh Nirux.app --diff-base origin/main --triage --evidence-dir /tmp/nirux-diff
```

The [selector](../scripts/canary/selection.py) uses `--coverage-index <path>` if supplied (one `<source_path> <scenario_id>` pair per line), then its path rules. Changes to the runner, bundle or persistence can trigger all scenarios. Unmapped runtime sources select the default. Documentation alone selects none.

## Isolation and evidence

Each run gets a private `NIRUX_STATE_DIR`, home, shell startup directory, repository without remotes, linked worktrees and a copy of the app under `/private/tmp`. The runner limits environment variables and disables hook installation and Sparkle updates. The sandbox blocks outbound IP connections and access to the checkout, SwiftPM build directories and real Nirux, Claude and Codex state.

The driver sends input only to the launched process while its window owns focus. It does not capture the desktop.

The JSON summary on stdout points to the results. A run directory contains the signed `Nirux.app.zip`, `manifest.json`, `stdout.log`, `stderr.log` and `report.json`. Failures also preserve the synthetic state, the observed README when available and matching crash reports in `crashes/`. Multiple scenarios produce `suite.json`.

| Exit | Result | What to check |
| --- | --- | --- |
| 0 | `pass` | All iterations passed. |
| 1 | `fail` | Inspect the failed step, bundle or cleanup in the report. |
| 2 | `infra_unavailable` | Check the unlocked display, window focus, Accessibility permission, Command Line Tools and bundle. |
| 4 | `nothing_selected` | No scenario ran for this diff. |
| 64 | Usage error | Check arguments and whether Git can read the base ref. |

## Replay and triage

Replay **only trusted evidence**. The runner executes the archived binary after checking its SHA-256. Pass an individual run directory containing the zip and manifest (v1 or v2). Replay restores the scenario, seed and injected failure in a fresh directory.

```sh
scripts/canary.sh Nirux.app --inject-failure monaco --evidence-dir /tmp/nirux-injection
scripts/canary.sh --replay /tmp/nirux-injection/run-001-XXXXXXXX
```

Replace the example directory with the one from your run. For automatic reproduction, use `--triage` or `--repro-runs N`. The initial attempt runs in `triage-XXXXXXXX/initial`. Only a failure triggers fresh runs of that bundle (two by default).

```sh
scripts/canary.sh Nirux.app --triage --repro-runs 2 \
  --evidence-dir /tmp/nirux-triage --history-dir /tmp/nirux-canary-history
scripts/canary.sh Nirux.app --qualify 5 --evidence-dir /tmp/nirux-qualify
```

| Triage result | Exit | Investigation bundle |
| --- | --- | --- |
| Every attempt fails at the same point with the same error and matching crash frames, if present | 1 | `regression` or `regression_with_crash` |
| Outcomes differ and at least one attempt crashes | 1 | `single_crash_observed` or `multiple_crashes_observed` |
| Outcomes differ without a crash | 3 | None |

The runner reads `.ips` files from `~/Library/Logs/DiagnosticReports` or `--crash-reports-dir`. It groups incidents by scenario, failure location, error kind and normalized stack frames. The history directory keeps `events.jsonl`, `incidents.json` and `ledger.lock`. A confirmed pass resolves an incident and a recurrence reopens it. `--qualify N` records the pass rate and step timings for N isolated runs in `qualification.json`.

## Explore with Claude

The explorer runs a hidden copy in the two spaces from `multi-agent-routing`. It requires no focus or Accessibility permission. Each episode runs `claude -p` with only the [explorer’s MCP tools](../scripts/canary/explorer_mcp.py), hooks disabled and API keys removed from the runner environment.

```sh
scripts/canary.sh Nirux.app --explore --episodes 4 --calls 50 --episode-calls 12 \
  --renders 6 --minutes 20 --model opus --evidence-dir /tmp/nirux-explore
```

Repeat `--goal TEXT` for custom goals. Use `--diff-base REF` to prioritize goals related to changed files. `budget.json` tracks calls and renders. The runner stops at the deadline.

The copy and its children run under [explore.sb](../scripts/canary/explore.sb) with access limited to macOS and temporary files and networking limited to localhost. Terminals run a simulated agent. The server blocks new terminals, malformed calls and calls over budget. [Simulated GitHub](../scripts/canary/fake_gh.py) reads pull requests, checks and sign-in from `github/world.json`, logs calls in `calls.jsonl` and rejects unsupported requests. The explorer can change pull request and check status.

The explorer checks responsiveness, permission messages, state, fatal errors, input routing, unexpected exits, surviving children and crashes. Look in the run directory for the following files.

- `report.json` records episodes, token usage, cost and findings.
- `trace.jsonl` records each call, answer and failed check.
- `findings.jsonl` records failures. Each distinct finding starts as intermittent in the incident history.
- `digest.md` contains notes for human review, separate from the history.

### Replay without a model

A finding that recurs on replay counts as a regression. Use `--reduce` to isolate the calls that reproduce it, with a fresh copy for each attempt.

```sh
run=/tmp/nirux-explore/explore-XXXXXXXX
scripts/canary.sh "$run/Nirux.app.zip" --explore --replay-trace "$run/trace.jsonl"
scripts/canary.sh "$run/Nirux.app.zip" --explore --reduce "$run/trace.jsonl" \
  --rule app-alive --evidence-dir /tmp/nirux-reduce
scripts/canary.sh Nirux.app --explore --replay-traces scripts/canary/traces
```

## GitHub Actions

- [Packaged app canary](../.github/workflows/canary.yml) runs manually. Choose triage or qualification and one scenario, all scenarios or the selection for a diff.
- [Canary traces](../.github/workflows/canary-traces.yml) replays saved traces on demand and on pull requests that change the traces or workflow.
- [Canary night](../.github/workflows/canary-night.yml) runs at 02:00 UTC on main and on demand. It checks the nightly bundle’s signature and build number, uses scripts from the nightly tag, explores with up to 50 calls and a $3 budget, then replays saved traces.

The night run keeps evidence and incident history for 14 days. The job summary lists results and replay commands. A separate job with issue access reports incidents under the `canary` label. It omits finding details and notes that may contain text from the app.

Set `RUN_ID` to the numeric ID in the Actions run URL to download the evidence.

```sh
gh run download "$RUN_ID" --repo xikimay/nirux -n "canary-night-$RUN_ID" -D canary-night
```

To enable nightly exploration, a repository administrator can generate a subscription token with `claude setup-token` and store it with `gh secret set CLAUDE_CODE_OAUTH_TOKEN --repo xikimay/nirux`. Only the exploring Claude process receives the token. Without it, saved traces still replay.

The [Tests workflow](../.github/workflows/tests.yml) runs the runner’s Python tests on pull requests. Run them locally without Xcode using the standard library.

```sh
/usr/bin/python3 -B -m unittest discover -s scripts/canary -v
```
