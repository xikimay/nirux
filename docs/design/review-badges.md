# Review Badges

> **Design record:** shipped in part. The badges are in the app.\
> **Differs today:** they show on the selected row only, a pass that ran on an earlier commit is a grey `↻`, not an orange check, and section 5 (Run review pipeline) was not built.\
> **User guide:** [Pull requests](../pull-requests.md#review-badges).

Status: design validated on 2026-10-03. The badges are implemented; Run
review pipeline (section 5) is a second pull request.

Over three weeks, `/code-review` and `/premortem` were typed 52 times, and
"did we run /code-review and /premortem in that session?" was asked at least 4
times. Nirux already sees every Claude turn through its hooks, but kept no
trace of which review passes ran, nor on which commit.

**Review badges** show, per workspace, which review passes ran on the current
HEAD, going stale after a new commit.

## Decided

- **No new hook event**: the existing `UserPromptSubmit` and `PostToolUse`
  hooks are enough (section 2).
- **Adversarial review** is any prompt that says "advers…", whatever the
  spelling after it (decided with the user): only the flag is kept.
- **Run review pipeline** is a second pull request. It types the prompt
  without Return, behind the typed-prompt guard (section 5).

## Summary

| Part | What it gives | Main mechanism |
| --- | --- | --- |
| Detection | Knows a review pass started in a column | `UserPromptSubmit` and `PostToolUse` hooks |
| Record | Pass, HEAD SHA, time, per workspace | `WorkspaceState.reviewRuns`, persisted |
| Badges | `CR ✓  PM ✓  CS ·  ADV ·` on the card | One sidebar card row |
| Run pipeline | Types the review prompt into the agent | Second pull request |

## 1. Passes

| Badge | Pass | Detected by |
| --- | --- | --- |
| CR | Code review | command `code-review` |
| PM | Premortem | command `premortem` |
| CS | Code style review | command `code-style-review` |
| ADV | Adversarial review | "advers" anywhere in the prompt or skill name, any case |

A command matches on its last `:` segment, so `plugin:code-review` counts. No
settings: a list the user edits waits for a second user who asks.

## 2. Detection

Two paths reach a skill, and Nirux already receives both:

- **Typed by the user**: `UserPromptSubmit` carries the submitted text in
  `prompt` ([hooks reference][hooks]). A command counts only at the start of
  the prompt, where Claude Code expands it. Typing `/skill` bypasses
  `PreToolUse`, so this path is needed.
- **Invoked by the agent** (a handover that says "run /code-review"): the
  `Skill` tool's `PostToolUse`, with `tool_input.skill`. A failed call
  (`PostToolUseFailure`) doesn't count.

Privacy, as the README promises for transcripts: `AgentHookEvent` gains
`reviewPasses`, computed in the hook receiver. The prompt itself is never
stored, never written to `hook-events.jsonl`, never logged.

Rejected: the newer `UserPromptExpansion` event, which gives `command_name`
directly. An unknown event name makes older Claude Code ignore the whole
settings file, the reason `StopFailure` needs a version gate.

Events reach the workspace only once `AgentHookCenter` admitted them as the
column's own agent: a `claude -p` review run from a shell doesn't count.
Codex has no prompt hook: its reviews aren't seen.

## 3. Record and staleness

- As the pass starts, the hook receiver reads HEAD and its branch in the
  agent's own directory (the event's `cwd`), and the event carries them
  (`reviewedCommit`): read by the app later, HEAD may be a commit made since.
  The workspace stores, per pass, `{head, at, branch}` (no branch on a detached
  HEAD). A run counts for a pull request when it was recorded on that pull
  request's head branch, in whatever workspace of the space it ran: the Board's
  Reviews station and the Start sheet both read it so
  (`ReviewRun.counts(onBranch:)`). A run stored before the branch was kept has
  none, and counts for no pull request.
- An event older than the stored run doesn't replace it.
- The HEAD is the one the pass started on: what the review itself commits isn't
  reviewed. The heads reviewed to the end are kept too (`finishedHeads`), for
  the pull requests tasks queue ([Project Board](project-board.md), section
  3.12), whatever runs next. Claude Code runs `/code-review` as a background
  subagent (351 of 353 calls in two weeks; the other two in the foreground),
  which its SubagentStart names. The run keeps its id with the head it started
  on (`forks`), and only that subagent's SubagentStop finishes that head: one
  killed sends none, one that dies on an API error a StopFailure, and a turn's
  Stop can't tell a review's end from an Esc before it, or from a command still
  queued. A review that waits for subagents of its own stops too, then starts
  again under the same id, on its first head still. So its stop doesn't count
  while one it started (`helpers`) is at work; the others don't matter: 31 of
  768 reviews ended while an unrelated one worked. Known limits: a review in
  the foreground, one its own turn runs (a project's own `code-review` command)
  and `ultra`, in the cloud, never read as finished; one that waited for a
  background command, or for a subagent its own subagent started, would too
  early (none of the 768 started either).
- The pass names travel as strings in `hook-events.jsonl`, so an app older
  than its hook receiver skips a pass it doesn't know, not the whole event.
- **Fresh** when the stored HEAD is the workspace's current HEAD, **stale**
  otherwise. A
  review run before the commit that follows it goes stale at that commit: the
  commit isn't what was reviewed. A confirmation pass makes it fresh again.
- Persisted with the workspace in `state.json` as `reviewRuns`, keyed by the
  pass's raw value. A pass this build doesn't know is dropped on load, and a
  value it can't read drops the key, never the workspace. An older build
  drops the key after a rollback, which only loses badges.

## 4. Display

- One row on the sidebar card, under the PR rows, when the workspace has a PR
  or a recorded run: `CR ✓  PM ✓  CS ·  ADV ·`. Green: ran on HEAD. Orange:
  ran on an earlier commit. Dot: never ran.
- The tooltip says, per pass, when it ran and on which commit, or "not run".
- Built by `SidebarReviewBadgesRow`, so the card renderer, which other
  in-flight branches touch, only appends its label.
- Not on the Project Board for now.

## 5. Run review pipeline (second pull request)

Typing into an agent goes through `sendTypedPrompt`: it re-verifies a live
Claude or Codex column and refuses while a dialog is open.
The button reuses that guard and, like the board's Ask Agent to Resolve,
types the prompt **without Return**: the user reads it and submits it.

The prompt chains the passes missing on HEAD, plus the follow-up list the user
retypes (useless tests, dead code, verbose comments, code that exists in
utils, deletion-first).

[hooks]: https://code.claude.com/docs/en/hooks#userpromptsubmit-input
