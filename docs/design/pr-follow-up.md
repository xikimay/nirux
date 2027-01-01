# PR Auto Follow-up

> **Design record:** shipped in two parts: the decision (#651), then the setting, the wiring and the row.\
> **Differs today:** nothing known.\
> **User guide:** [Pull requests](../pull-requests.md#automatic-follow-up).

Status: approved by the user on 2026-11-19, from the review of "A look inside
the factory" (a local daemon owns each pull request until it merges). Lane 2:
Nirux types into a terminal.

Once a task has pushed its pull request, three things can still keep it from
merging: new review feedback, failed checks, a conflict with the base. Nirux
already shows each one and waits for a click (Address, Ask Agent Why CI
Failed, "Conflicts with main"). The follow-up types the matching prompt itself
while the task's Claude sits idle, three rounds per pull request at most, then
hands the pull request to the user.

## Setting

Space Settings › Defaults, "Follow up on pull requests", per space, **on by
default** (the user's call, 2026-11-19): `prFollowUp` nil is on, only an
explicit false turns it off (the switch writes false, and nothing for on).
A value this build can't read counts as off, like the Lead's switches. A
space that never set it counts as turned on at the first launch that
follows a pull request (`firstLaunchAt`, kept in `pr-follow-up.json`), as
switching it on would: feedback from before is cut, so an upgrade doesn't sweep in old
feedback across every task; failed checks still red stay eligible, one round
at a time across tasks.

## Which agent

Tasks only, never the main checkout or a Lead: the task's Claude in the pull
request's checkout, running with Nirux's hooks. Its prompt must take a Mission
message (`isPromptFree`: not working, no dialog, no draft, no failed turn, no
turn end being read, a prompt taken since it started), its turn must not have
ended on a question to the user, no Mission question or message of the task
waits, its last turn ended 30 s ago or more, and the user isn't on its
terminal (its column in front, Nirux active). A round is judged on the
agent it was typed into; when that agent is gone, the round is over. A
Claude resumed after a relaunch takes no round until it has taken a prompt,
as with Mission messages.

## When a round goes

After each read of the pull request and each turn end of that agent:

- **Not at all** while a running merge queue holds the pull request (it reruns
  checks and stops on its own), or auto-merge is on (a round's commit would
  merge unseen).
- **The checkout first:** its HEAD is the pull request's head (no push in
  flight, nothing unpushed), and no tracked file changed, read just before
  typing. Untracked files don't count.
- **Kinds, in order.** A kind that must wait lets the next one go: a check that
  never ends must not hold feedback.
  1. **Conflict:** `mergeable` CONFLICTING (UNKNOWN never counts), with a plain
     base name and a remote of the checkout for the pull request's repository.
     Without them, nothing goes: no other round's checks would run.
  2. **CI:** a red check of the pull request's own Actions runs that ended on
     FAILURE or TIMED_OUT (a cancelled job, or one that never started, isn't
     the branch's doing), once its workflows' runs are over (another
     workflow's job waiting on an approval holds nothing), the triage has spoken, and
     the failure is 2 minutes old (the user's own Rerun or Why Failed goes
     first). Only those runs' logs go into the prompt. A likely flake starts
     nothing: its rerun stays the user's. A failure the user's Why Failed
     took is theirs.
  3. **Feedback:** review threads whose last comment isn't ours, and what
     people (not bots) write besides an approval, posted since Nirux started
     following the pull request (or since the setting was last turned on),
     never handed before, outdated threads left out, the newest 3 minutes old
     (bots post over a minute or two).

## Prompts

Each ends on "(Nirux follow-up, round n of 3.)".

- Conflict: "PR #N conflicts with `base`. Run `git fetch <remote> <base>`,
  merge `<remote>/<base>` into this branch, resolve the conflicts, run the
  checks, commit and push." Never a rebase: a pushed branch only moves
  fast-forward.
- CI: the `gh run view … --log-failed` commands of Why Failed, then "find why
  it failed, fix it, run the checks, commit and push. If this branch didn't
  cause it, say so and push nothing."
- Feedback: Address's `/receiving-code-review` prompt with the new items, then
  "Commit and push the fixes."

## Rounds and stops

- A round is recorded when decided, so that no other read types it again, and
  dropped if typing fails. Three per pull request, all kinds together.
- A round is judged once its turn ended (or 2 hours after it was typed: Esc
  sends no Stop), its agent rests, and reads came after it (of feedback too,
  for a feedback round). While GitHub computes `mergeable` or a run goes,
  nothing is judged for 10 minutes; after that the round settles without a
  stop (a job waiting on an approval stays pending).
- **Stops**, each a "Needs you" with its reason:
  - another round was due after three;
  - a round pushed nothing and its signal is still there (still conflicting,
    still a fixable failure, one of its items still listed and unanswered);
  - 10 minutes after a round, the checkout still isn't at the pull request's
    head (commits not pushed, or a push from elsewhere not pulled).
- A stop holds until the pull request's head moves or what stopped it goes
  away; while that isn't known, it holds.
- `pr-follow-up.json` in the state directory (0600) keeps each pull request's
  rounds, handed feedback and stop, by URL: the count survives a relaunch and
  a workspace opened again. An entry goes once its pull request reads merged
  or closed, or after 30 days with no change unless it holds a stop or its
  pull request is open in a workspace. What another build wrote differently
  is read on the side of typing less: an unknown round still counts, an
  unreadable stop holds (while the head it names is the pull request's, else
  until it closes), an unreadable entry goes alone.

## An agent that waits for its checks

Added 2026-12-27. Agents waited for CI awake: four hours of a busy day, each
wait's end reading a whole conversation again. An agent now asks to be told
and ends its turn. Waking every idle agent at every green head was weighed
and left out: it costs a turn each time, also for agents with nothing left
to do.

- **Asking:** `ci_status` with `wait`, on a pull request whose checks are
  pending, hands the wait to the app and answers at once. The ask
  (`ChecksAsk`) sits in the pull request's entry, so it outlives a relaunch.
  Refused (an agent whose prompt takes no Mission message), the call says why
  at once. While Nirux is closed, busy or starting, the call waits and asks it
  again at each read; for an agent outside Nirux's terminals, it only waits.
- **Nothing takes an ask back,** a later push's replaces it: a script or a
  subagent calls with its agent's identity, and one that read the end may not
  pass it on. An agent that read it itself hears it once more, which costs
  less than one never woken.
- **Who:** any agent of a workspace whose prompt takes Mission messages
  (Claude Code, Codex, Antigravity), a Lead included, whether or not the
  space follows its pull requests.
- **Which pull requests:** any `ci_status` reads. A workspace on it reads it.
  Without one (a merge train's own, one just opened, a task archived since),
  Nirux reads it by its url, and gives it up as it does a run
  (`PRFollowUpCenter.reads`). Until 2026-12-30 it refused those, and a Lead
  stayed awake for its trains.
- **Every ask ends in one line:** how the checks ended, passed or failed; that
  none started after 5 minutes; that the pull request merged or closed; or,
  after 3 hours, that Nirux hasn't seen them end (one never does, GitHub
  can't be read, or it merged under a checkout with uncommitted changes, which
  Nirux doesn't read as merged). Told nothing: an agent whose column closed,
  whose task was archived, or in another conversation (promoted to Lead, it
  gets a prompt).
- **When they ended:** no check of the pull request's head runs or waits for a
  runner, those a label's skipped run hides included, and the last one ended
  30 s before the read: GitHub lists a job that needs others only once those
  ended. The commit just pushed counts, not the head GitHub still shows; a
  head that moved since is waited for in turn. A cancelled check, with none
  failed and no conflict, waits 3 minutes: a rerun or a new run often takes
  its place.
- **Held,** on disk, until the agent can take it: its turn over and its prompt
  free, its task within its week budget, and no merge queue holding the pull
  request.
- **One message for one failure:** a CI round goes once the failing workflow is
  over, as without an ask, and ends the ask of its agent, as does the user's
  Why Failed; no round goes on a failure its agent was told of.
- **Shown:** its turn over, its row says "Waits for its checks · #39" and
  `list_tasks` says the same, not that it is done, while the conversation that
  asked is there. A failure already read stays red; a cancelled check doesn't
  turn it red.
- Its pull request is read as one a merge wait follows, away from Nirux and
  on battery too; the Mac stays awake for it as for running checks; a
  relaunch resumes the agent as one a Mission message waits for.

### A run

Added 2026-12-28. A flake gate or a nightly belongs to no pull request's
checks, and agents watched them awake. `ci_status` takes a `run`, and its ask
follows the rules above, but:

- **Which runs:** named by url or id, never as the newest of a workflow, which
  may be someone else's. `gh` reads with the user's account, outside the
  agent's sandbox: only a repository that a remote of the agent's folder, or
  of a repository of its space, names is read, also by the name it had before
  GitHub renamed it. The rest is refused, with why.
- **Kept** by the run's url beside the pull requests (`PRFollowUpStore.runs`).
  What GitHub last said of it stays in memory: a relaunch reads it again. No
  workspace has to be on its commit, and one read serves every agent that
  waits for it.
- **When it ended:** at the first read that shows it over. Cancelled, or failed
  without a job that failed once started (no runner took it), it waits 3
  minutes: a rerun keeps the run's id, and its new attempt is waited for in
  turn. Once nothing but an approval is left, which may take days, it isn't
  waited for: the answer or the line says so.
- **Given up** after 3 hours, but only once a read started since then doesn't
  show it over, or GitHub answered none for 10 minutes: it may have ended
  while the Mac slept or Nirux was closed. A line held longer goes on being
  read, more slowly, and says how the run stands when it is told.
- **The line** has the run's id, attempt, commit and counts, never a name from
  GitHub: a pull request from a fork chooses its workflows' and jobs' names.
  The row shows the workflow's name, on screen only.
- **Held** while a merge queue has the agent's own pull request.
- **A line each:** an agent that waits for a run and for its pull request's
  checks is told of both, one turn each, so that a pass hides no failure. One
  that names a run of its own pull request's checks may hear of the failure
  again in a CI round.

## Wiring

Each read of the pull request or of its feedback, and each turn end, runs
the decision. When everything but the checkout says go, Nirux reads the
checkout's HEAD and tracked changes off the main thread, decides again with
them, and types through the Mission typing path (Enter only when nothing was
typed meanwhile, and again while the prompt still shows the line).

- The row: `Auto follow-up 1/3 · failed checks` while a round's turn runs;
  `Needs you · #52 still fails its checks: the automatic round pushed
  nothing` (and the task's attention mark) once stopped, until a prompt goes
  into one of its agents (the user's, or a Mission message) or the user
  dismisses it, kept in the entry across relaunches. Either way the stop
  still holds.
- Without an agent to type into, the decision still runs: it settles rounds
  and clears stops.
- The decisions go to the log category `followUp`, once per change.

Rules:

- End a round only on `finishedTurn(afterTypingAt:)` with no failed turn.
- Read the tracked changes (`GitDetect.hasTrackedChanges(at:)`) off the main
  thread just before typing (nil, git couldn't say, waits); date `readAt` and
  `feedbackReadAt` from when each read started.
- Why Failed records `PRFollowUp.failureSignature` in `userFailures`, Address
  its items in `handedFeedback`.
- When the setting turns on, the space's entries follow from then (`since`),
  and so does a pull request first seen later (`spacesOnSince`): feedback
  that came while it was off is the user's.
- A merge queue holds a pull request while any of its entries isn't done or
  stopped.
- At most one automatic round in flight across all tasks: a round counts
  while its pull request is a followed task's.
- A round left in the prompt unsent, or cut, counts and the user hears of
  it, but no turn of the agent is its: it holds no other task and is never
  judged. One none of which went in is dropped.
- Entries of pull requests open in any workspace outlive a quiet month.
