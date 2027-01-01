# Project Board

> **Design record:** implemented through B3b, including the Journal and Ask Agent to Resolve. The board, its config and the merge queue are in the app.\
> **Differs today:** The app calls a project a space. The Board uses the layout in [Board Stages](board-stages.md).\
> **User guide:** [Pull requests](../pull-requests.md#the-board).

Status: design, validated by the user on 2026-09-27. B4 (the config), B1 (the
read-only board), B2 (the merge queue's engine) and B3a (starting, following
and stopping the queue) are implemented, along with B3b’s Journal and Ask Agent
to Resolve. What B1, B2 and B3a decided along the way is in sections 2.1, 3.7
and 3.8. Since S12 ([spaces](spaces.md)), a space with several
repositories has a section, a config and a merge queue per repository
(sections 2.2 and 5.1).

The table of section 2 was replaced by [Board Stages](board-stages.md): one
line per task, on four stations. Section 2's rows are what the stages are
made of; its columns, buttons and queue line are gone. The merge queue
doesn't change.

On the night of 2026-09-26, one Claude session coordinated about fifteen
parallel pull requests by hand:

- it launched worktree workspaces, each with a handover;
- it followed their agents, pull requests and CI;
- it merged one pull request at a time: update the branch, wait for `test`,
  merge, wait for the nightly, then the next one, stopping at the first problem;
- it noticed agents stuck on a permission prompt or an API error;
- it cleaned up merged worktrees.

Nirux already knows most of that state, spread over sidebar cards, the Pilot
panel (since removed) and `gh` calls typed by an agent. This document proposes
a **Project Board**: one table per project, and a **merge queue** that runs the
merge routine above after one click.

It builds on [Projects](projects.md): it is the "Project view" of section 7,
brought forward, and its "Finish" action is the worktree cleanup shipped in #46.

## Decided

- **A board column**, not an evolution of Pilot Mode (section 1). A running
  queue belongs to the app, not to the column (section 3.6).
- **A conflict stops the queue**, and the Journal offers "Ask Agent to Resolve"
  (section 3.3). The agent merges `main` into its branch: a rebase would need a
  force push.
- **Checks that aren't required:** a red one blocks the merge; a pending one
  doesn't (section 3.2).
- **A post-merge run cancelled by a push from outside the queue stops the
  queue**, which reports what moved the base branch (section 3.4).
- **A PR whose agent is working, or waiting on a dialog such as a permission,
  can't join the queue** (section 3.2).
- **No cap** on the number of merges after one Start. Stop is the brake.
- **The config lives in its own `board.json`** per project, not in
  `projects.json` (section 5).
- **Order: config (B4), read-only board (B1), engine (B2), queue UI (B3)**, and
  a CI change keeping more dated nightlies lands before B3 (section 8).

## Summary

| Part | What it gives | Main mechanism |
| --- | --- | --- |
| Board column | One table per project: branches, agents, PRs, checks, last nightly | New column type; existing git, PR and agent state |
| Merge queue | Merge a confirmed list of PRs one at a time, stop at the first problem | Pure state machine driving `gh`, owned by the app |
| Guardrails | Nothing runs without a click; only confirmed heads merge; every merge and branch update is pinned to a SHA | Confirmation sheet, Stop, journal |
| Config | Repository, required checks, post-merge workflow, merge method per project | `<state dir>/projects/<id>/board.json` |

## 1. Shape

**A new column type, "Project Board".** `docs/design/projects.md` already decided that
the Project view is a dedicated column type.

- It opens from the command palette ("Open Board") or Space › Board (⌃⌘B),
  listed once the space's team has a task or its Lead,
  in the current workspace, usually the project's main checkout, next to the
  agent that coordinates the work.
- It shows the space of its workspace, and follows that workspace to another
  space ([Board Stages](board-stages.md), section 8). There is no menu to pick
  another, and no "all projects" view.
- A space has at most one board. Opening a second one focuses the existing
  board; one whose workspace moves to a space that has its board closes, and
  that space's comes to the front.
- Like any column, it is on screen only while its workspace is active. A
  running queue therefore also shows in the status bar (section 3.6).
- Persistence: `ColumnKind` gains `projectBoard`. An older nightly decodes an
  unknown kind as a terminal (`PersistedColumn` falls back to `.terminal`), so a
  rollback turns the board into a shell in the workspace's folder. Updating
  again doesn't bring the board back: reopen it. That is harmless.

Rejected:

- **Evolve Pilot Mode.** Pilot Mode was a layout mode: up to three live
  workspaces stacked, each with a 200 pt info panel, for the active space only.
  It was for watching terminals, not for reading a table of fifteen branches,
  and it was toggled on and off. It has since been removed: the sidebar and the
  board cover it.
- **A floating panel**, like Clean Up. It hides the terminals, and closing it
  loses the view.

## 2. Rows and columns

**A row is a branch of the project's repository**, not a workspace. Pull
requests, checks and cleanup are per branch, and a workspace can close while
its worktree and PR live on.

Where rows come from:

- the open PRs of the configured repository (one batched call, section 6),
  including PRs with no local worktree, for example from a cloud session. They
  show with no agent and can be queued;
- the project's workspaces, active and inactive;
- the worktrees of the repository's local checkouts
  (`git worktree list -z --porcelain`), without bare or prunable entries.

How they match:

- A workspace belongs to the worktree that contains its launch folder: the
  longest match on comparable paths, as worktree cleanup does. Worktrees can
  sit inside the main checkout (for example `.claude/worktrees/`).
- A worktree belongs to a PR by branch. The PR's head repository must be the
  configured repository (`WorktreeCleanup.pullRequest(from:headRepository:)`).
- Several workspaces in one worktree share its row.
- A worktree on a detached HEAD, for example in the middle of a merge, keeps
  its row but shows no PR until it is back on its branch. Queue entries are
  keyed by PR number, so the queue isn't affected.

Order:

1. The main working tree (the first `git worktree list` entry), whatever branch
   it is on.
2. Rows with an open PR or a workspace.
3. A collapsed "Other worktrees" group: worktrees with neither, such as scratch
   or leftover worktrees, with Open and Clean Up.
4. Workspaces in another repository, or outside any repository, without PR
   columns.

| Column | Shows | Source |
| --- | --- | --- |
| Name | Workspace title, else branch. Click focuses the workspace | `WorkspaceState`, git context |
| Agent | waiting (permission: Bash) · working · idle · none. With stuck-agent detection: waiting 12m, stopped on error, exited | `AgentStatusMachine`: state and open dialogs, #38's reasons; stuck states from #55 |
| PR | #52, draft, open, merged or closed; conflicting | The two batched reads (section 6) |
| Checks | Each required check by name; the others as one summary | The batch's `statusCheckRollup`, for display only |
| Queue | Position, current step, or why the PR can't join | Merge queue (section 3) |
| Actions | Focus, Open, Resume, Clean Up, Add to Queue | Existing commands |

- **Agent** shows the most urgent state among every agent column of the row's
  workspaces: waiting, then working, then idle.
  - "Waiting" means the column has an open dialog (permission, question): a
    pending dialog that no later tool event has superseded, while the agent is
    the column's foreground process and its state isn't `.working`. Once the
    user approves a dialog, it stays pending until the tool finishes, and the
    column reads `.working` meanwhile. An agent that died without ending its
    session leaves dialogs behind, hence the foreground rule.
  - "Working" means the column's state is `.working`.
  - The column's state alone can't tell waiting from idle. A focused column
    reads `.idle` while its dialog is open, and an unfocused one that finished
    its turn reads `.needsAttention`. A finished turn shows as "idle".
  - It says "idle", not "done", because `WorkspacePhase.done` means the PR is
    merged or closed.
- **Resume** (#55) sends `continue` to an agent stopped on an API error, only
  if it is back at its prompt (Nirux does it without a click for a reply the
  Mac's sleep or a sign-out cut: [After the Mac sleeps](../agent-status.md#after-the-mac-sleeps)),
  and reopens the conversation of a `claude` that
  exited mid-turn. It uses the sidebar's actions and refusals: a refused Resume
  shows disabled, with the reason.
- **Clean Up** opens the existing cleanup for that worktree (#46). Today its
  single-worktree entry takes a workspace, so B1 adds one that takes a path. It
  never runs by itself.
- **"Behind"** isn't a column: it costs one REST call per PR. The queue computes
  it for queued PRs only (section 3.2).
- **The header** is the column header every column shares: the repository
  (the project when it has none), the last run of the post-merge workflow on
  the base branch as a pill ("nightly 20:27" with a check, a cross or a running
  sign; "nightly: success 20:27, 60e0ff2" in its tooltip), or a red pill with
  what went wrong, and a Refresh button whose tooltip says when the board last
  read GitHub. Its ⋯ menu holds Board Settings…. The queue
  controls sit on their own line under it.
- Left for later: Projects' brief preview and pinned URLs (section 7 there).

### 2.1 Decided while building B1

Choices the design left open, taken as the most conservative option and
documented in B1's pull request:

- **Order inside group 2:** rows with an open pull request by number, oldest
  first, as the queue orders them by default, a stack at its root's place
  ([stacked pull requests](pr-stacks.md)); then the rows with a workspace
  but no open pull request, by name. Groups 3 and 4 follow, by name and by
  sidebar order.
- **A merged pull request** marks its branch's worktree ("#52 merged") when
  no open one does and the worktree is still at its head: a branch name
  reused since has new work. Such a worktree without a workspace goes to
  "Other worktrees", ready for Clean Up.
- **The project's local repositories** are those with a remote naming the
  configured `owner/name`, whatever the host: an SSH host alias
  (`git@github-work:…`) counts.
- **A bare repository** has no main working tree: its first entry gets no
  row, and its linked worktrees sort like any other.
- **A fork's pull request** gets no row: it matches no branch, and the queue
  refuses it anyway.
- **A workspace whose folder is gone** (its worktree was removed under it)
  gets a row of its own in group 4, "folder is gone", with Clean Up, which
  closes it. It doesn't join the checkout around it.
- **Rows show workspaces in sidebar order**, active ones first. A row reads
  "archived" only when all its workspaces are.
- **Checks, for display:** the latest run of each check counts, a rerun not
  started yet included; a skipped or neutral job doesn't hide a success.
- **Urgency across a row's agent columns:** stopped on error, exited mid-turn,
  waiting past the stuck threshold, waiting, working, idle. Failures come
  first: nothing but the user moves them. "Waiting" follows the stuck-agent
  check's rule (`AgentStatusMachine.visibleDialog`): a dialog of an earlier
  `claude`, or one a keystroke reached since (an answer, or Esc, which fires
  no hook), doesn't read as waiting.
- **Buttons, most urgent first:** Resume, Focus, Open, Clean Up. A column too
  narrow for all of them leaves out the last ones; clicking the name still
  focuses. Focus goes to the most urgent agent column of the row.
- **Open** opens a workspace with a shell in the worktree, in the board's
  project, as "Open Worktree" does. It launches no agent.
- **On screen** means its workspace is the selected one, with Nirux in front
  and its window neither minimized nor covered. Periodic reads run only then,
  on the status refresh; in the background they pause, as the sidebar's pull
  request reads do. Opening the board, Refresh and a saved board.json read at
  once when its workspace is shown. Refresh doesn't start a read already running.
- The board reads nothing while board.json is being read again, nor for a
  deleted project or one with nothing to list. Its clock keeps counting
  while the Mac sleeps, so everything is due after a wake. A pull request that leaves the open list makes the merged
  list due at once. A finished clean-up lists the worktrees again.
- **Not set up** (decided with the user on 2026-11-09): a repository anchor
  `board.json` has no config for shows its worktrees, and the pull requests
  of the repository they live in, read-only, whatever branch its checkout
  is on (`GitHubBaseRemote`): the remote `gh repo set-default` marked, else
  the first of upstream, github, origin, then the others by name, as gh
  picks its base repository, whose URL is on github.com or an SSH alias
  `ssh -G` resolves to it; its base branch from `<remote>/HEAD`. Board
  Settings suggests the same, so saving as suggested keeps it, and the
  General tab of Space Settings names it. Nothing is written, and its merge
  queue and Retarget wait for an explicit Save in Board Settings. The
  remotes are read after board.json, once the board is shown, the anchors
  side by side, two git calls each (two more for the base branch), 10 s at
  most each: a slow volume holds up no other read, and a board restored
  behind another workspace runs none. Two sections never read one
  repository: a saved one keeps it, else the first; the other says so, and
  Board Settings refuses to save, for another section, a repository one
  shows. When git or ssh doesn't answer, or gives no default branch, what
  was read before stays; a checkout gone says so.
- **Lines under the header** say why the board shows less than it could. One
  says the board isn't set up, with a Board Settings… button opening the
  first repository it can set up (an open form switches to it, even one
  opened before that repository was added, asking to save what is typed
  first), or why a repository has no pull requests (no such remote, a
  remote on another host, named). A section read from its remote says so
  in its header, after its repository.
  A read-only `board.json` gets its reason, without the button: Board
  Settings can't save it. Red lines say what went wrong reading the open
  pull requests in plain words, one per message naming its repositories: gh
  missing, gh not signed in (its status 4, or a token GitHub refuses), or
  any error before a section's first answer. A failure after a good read
  stays in its pill, as a failed merged read or Retarget does, and errors
  stay through Refresh until the next answer: the rows don't move for a
  blip. The pill says each thing once: gh signed out fails every read, each
  in its call's own words, and is said as the open pull requests' read says
  it. Board Settings… shows only where settings can help: not for a
  checkout gone, nor for a repository another section reads.
- **Known limits** of the read-only sections (written down on 2026-11-09,
  not solved): the one-repository case (origin only) is what they are for.
  - **Forks.** With origin a fork and upstream the base repository, the
    section reads upstream, but a pull request matches a worktree only when
    its head repository is the section's repository: the user's own pull
    requests, from the fork, don't show, and the base repository's other
    branches show as pull requests without a worktree.
  - **gh-resolved naming a repository no remote names:** no pull request
    attaches to a worktree; every open one shows without a worktree.
  - **Two copies of "who shows a shared repository":** the board's (with
    the remotes it read before) and Board Settings' refusal (with the
    remotes read when the form opened) can disagree after a read git
    didn't answer: Save may be refused once; Save again.
  - **`ssh -G` isn't side-effect free:** it runs the user's `Match exec`
    commands and canonicalizes host names, and only a yes is kept, so it
    runs again at each read for an SSH remote on another host that gh
    ranks before the base one.
- **Without a repository** and nothing to list (a space without a repository
  anchor, and no config), or with an unreadable `board.json`, the board says
  so instead of listing rows, with a Board Settings… button under it, and
  calls no `gh`. Board Settings opens by
  itself only when the board is opened from the palette, not when it is
  restored at launch.
- **Clean Up** runs "Clean Up Worktree…" (#46) on the row's folder
  (`requestWorktreeCleanup(path:)`), with its checks and confirmation.

### 2.2 Several repositories (S12)

A space's repository anchors ([spaces](spaces.md)) each get a section; folder
anchors don't appear. Decided with the user on 2026-11-08:

- **A space without a repository anchor, or with one**, shows the board above:
  one table, the queue line under the header.
- **With several**, the header names the space. One queue line per
  repository, named, stays fixed under it, so Stop is always in sight, even
  while the board shows a message instead of its rows. The
  rows scroll below, under a header per repository (its name, `owner/name`,
  the post-merge run's pill or what went wrong reading it), the default
  repository first, then "Other workspaces".
- **A section's rows**: its anchor's local repository (known by its common git
  dir, whatever its remotes), and any other local repository a remote of which
  names the section's GitHub repository. Its main checkout and worktrees show
  even with no workspace open there. A section without a config reads the
  repository its pull requests live in, read-only (section 2.1, "Not set up"); one without a
  GitHub repository lists them without pull requests and says why in its
  header. One line under the board's header names the sections not set up,
  with Board Settings….
- **Reads** are each section's: its pull requests, merged ones and post-merge
  run, on the schedule of section 6. The worktrees are listed once for all.
  Adding, removing or making default a repository reads board.json again.
- **A queue left running** on a repository no section has any more (Board
  Settings changed, the anchor was removed) keeps a line of its own, and its
  Stop; the rows keep the board's own queue.
- **Pull requests match** a worktree only in a checkout a remote of which
  names the section's repository: elsewhere, a branch of the same name is
  other work. Its pull request then shows as not checked out.
- **The queue's local checks** (unpushed commits, busy agents) cover the
  repository anchors' checkouts too, not only the space's workspace folders.

## 3. Merge queue

### 3.1 Why not GitHub's merge queue or auto-merge

- Neither waits for a workflow that runs **after** a merge. Nirux's nightly runs
  on every push to `main`, publishes a release to every install through
  Sparkle, and uses `cancel-in-progress`. Two merges within its run cancel the
  first nightly, so a failure can no longer be pinned on one PR. Waiting for the
  nightly between merges is the point of the routine.
- Both need GitHub-side settings (branch protection or rulesets, auto-merge),
  which change the repository for every contributor. On 2026-09-27
  `xikimay/nirux` had auto-merge off and no protection on `main`. On
  2026-11-24 a ruleset requires status checks on `main` (no classic branch
  protection) and auto-merge is on. The queue's own checks still fail closed.
- **From 2026-11-24 to 2026-11-29, auto-merge was the queue's backstop**: while
  a pull request's checks ran, the queue armed GitHub's auto-merge at its head
  (GraphQL `enablePullRequestAutoMerge` with `expectedHeadOid`), so it landed
  with the Mac asleep or Nirux closed. GitHub checks that head only when arming:
  a push by someone with write access keeps auto-merge armed (probe #978, read
  45 s later, no `auto_merge_disabled` event; the docs disable it only for a
  push without write access). An agent's push while Nirux was closed or the Mac
  slept then landed once its required checks passed, unconfirmed. Nirux can't
  call anything off from a sleeping Mac, so the queue no longer arms
  auto-merge: it merges only by its own call, which names the head it checked
  (step 4). The cost is a landing that waits for the Mac to wake. A pull
  request found with auto-merge on (a person's, or an older Nirux's) has it
  called off once at preflight, read again, then the queue goes on. The queue
  no longer needs the repository's `allow_auto_merge`.

### 3.2 Steps

The user picks PRs ("Add to Queue") and presses Start. Start always opens the
confirmation sheet (section 4), which shows each PR's current head. That head
is the PR's **confirmed head**. The queue merges it, or the merge commits of its
own branch updates on top of it, and nothing else.

Definitions:

- **Only the latest run per check name and workflow counts** (REST
  `filter=latest`, GraphQL `LATEST`), for green and red alike. A rerun replaces
  the run it reran.
- **A green check** is a check run with the configured name (optionally
  `Workflow / job`) that concluded SUCCESS on the PR's current head. If jobs of
  several workflows match the name, the latest run of each must be SUCCESS.
  NEUTRAL and SKIPPED aren't green.
- **A red check** concluded FAILURE, CANCELLED, TIMED_OUT, ACTION_REQUIRED,
  STARTUP_FAILURE or STALE, or is a commit status in ERROR or FAILURE. NEUTRAL
  and SKIPPED aren't red: CodeQL adds a NEUTRAL "CodeQL" check to every PR.
  A check that isn't required and was only CANCELLED (a newer run replaced
  it, no runner came) doesn't block: it says nothing of the code.
- **Checks are read by commit**, for example with GraphQL `object(oid:)` on the
  head, or REST `commits/{sha}/check-runs` and `commits/{sha}/status`. The
  rollup from `gh pr list` carries no SHA, so the board only displays it.
- **`mergeable: UNKNOWN`** is normal after every push to the base branch, while
  GitHub recomputes it. The queue re-reads with back-off for up to 2 minutes.
  Only CONFLICTING is a conflict.

The sheet opens in **Standard** every time. Three opt-in cadences apply to this Start only.

- **Batch post-merge** keeps branch updates and required checks for each PR.
  With a configured post-merge workflow, it waits for the push run on the final
  merge commit. Intermediate pushes can still run the workflow and publish.
- **Express disjoint** requires at least two mergeable PRs with green required
  checks, no red checks, and complete changed-path lists for their confirmed
  heads (at most 100 files per PR). Paths must be disjoint after case folding
  and Unicode normalization. A renamed file counts at both its paths (section
  3.11). Workflow changes and renames with unknown source paths rule it out.
  Express merges each confirmed head without updating it.
  It rechecks mergeability, local worktrees, checks and the current base tip
  before each merge, then verifies the final push run if configured.
- Both fast cadences let pending push runs from earlier merges in this batch
  continue. Other base runs and observed failures retain their usual guards.
  When the last pull requests leave (an agent still busy), the push run of
  the last merge made is the one verified before the queue finishes.
- **Train** lands the batch with one CI run and one merge into the base: one
  writer on the base. It needs the merge method `merge`. Each PR must be open
  at its confirmed head, with idle agents and no red check; its required
  checks aren't awaited, since the train runs them. git composes the train on
  this Mac and one push publishes it (section 3.9): a new branch
  `nirux-train/<UTC time>` whose first-parent line from the base's tip holds
  one merge commit per PR head. A PR git can't merge leaves the train, which
  lands the others; the queue then stops on it, so Ask Agent to Resolve offers
  its agent a merge of the base that now holds them. A PR that holds the
  commits of an open PR outside the train leaves it too, with nothing to
  resolve: it rides with that one, or after it. A pull
  request of the train into the base runs the
  required checks once, on a commit up to date by construction, so the strict
  "up to date" rule stays. Before merging it, the queue checks the base still
  sits at the train's tip, every PR is still at its head and no other open PR
  sits at a commit the train holds, then merges it pinned to its head. A required check only cancelled on the train
  runs again, once, after its run's other jobs end; one GitHub gave no runner is no failure (section 3.11).
  Other failures of one workflow run go to the CI triage (ci-failure-triage.md,
  rules only, no model) when it was on at Start: likely flaky, the run's failed
  jobs run again, once; anything else makes the train red, saying what the
  triage did (a verdict, a run it couldn't read twice, the triage turned off).
  The triage gets 3 minutes; the run's other jobs, 10 minutes. A red train of
  several PRs closes, its branch goes, and its batch rides again in two
  halves, one at a time, the first half first (`nirux-train/<UTC time>-2`,
  `-3`…), each on the base's tip as it is then. A PR alone on a red train
  leaves it, and the halves after it still ride; the queue stops on it at the
  end, a conflict first. PRs that left a red train for a conflict, or for a
  rider whose head they hold, ride again with its batch: that rider may not
  land. A batch
  whose PRs all left lets the next one ride. A Start's batch of one stops the
  queue, and so does a required check cancelled again after its rerun, unless
  GitHub gave it no runner (section 3.11). A train whose head has the tree of a train that failed holds
  the same files: several PRs split again without a run, so a first half that
  lands sends its second half to a split; one PR alone gets a run of its own.
  When every PR failed alone and none landed, the stop says the base itself
  may fail the checks. Each
  look at the train's checks reads the PRs again: a push to one stops the
  train at once. A stop the train finds itself (red
  checks, the base moved, a push) closes the train's PR first; a pause
  (section 3.11), a user Stop or GitHub not answering leaves it open, and the
  stop names it (by its branch
  while GitHub hasn't shown its number). A Stop while git
  composes leaves nothing on GitHub; one while the train is pushed deletes
  its branch if git reported it created, and names it otherwise. The PRs' heads
  never change. GitHub marks each PR merged
  once its head lands ([indirect merges][indirect-merges]), with the train's
  merge commit for it (observed on a throwaway base, #779–#792). So the queue
  reads the landed commit, whose tree must be the train's, then every PR, and
  stops loudly if one doesn't read merged within 3 minutes. The post-merge
  workflow runs once per train, on its merge. Nirux deletes the train's
  branch once it landed, or when the train stops before it has a pull request
  (never one someone else pushed to). A train's pull request merged at the
  train's own head by someone else (GitHub's auto-merge a person armed)
  is its landing all the same, checked as the queue's own merge is: a merge
  commit of that head on the tip the train was tested on. On another tip, or
  as a squash or a rebase, the queue stops and says so; merged at another
  head, it stops too. Auto-merge armed on the train's own pull request
  doesn't stop it. A
  stop that leaves the train's pull request open leaves its branch too. Agents' branches are never deleted.

For each PR in Standard, in order:

1. **Preflight.** Re-read the PR:
   - open, not a draft, based on the configured base branch, with the
     configured repository as head repository (no forks);
   - not set to auto-merge and not in GitHub's merge queue (`autoMergeRequest`,
     `isInMergeQueue`): such a PR could merge itself mid-queue. An auto-merge
     found is called off once, then read again (section 3.1);
   - its head is the confirmed head, or the confirmed head plus the queue's own
     updates. Otherwise the queue stops: "#52 changed since you confirmed it",
     with a link comparing the two heads;
   - no agent working or waiting on a dialog (section 2), in any workspace of
     the row, or in any other workspace with a shell inside the worktree (as
     cleanup's foreign agents). If one is, the queue waits up to 10 minutes
     for it to go idle, then that pull request leaves the queue for the next
     one and the others go on (a train goes on without it; once composed, a
     train stops instead: its branch holds the rider's commits);
   - if the branch has a local worktree: no unpushed commits, and no changes to
     tracked files. Untracked files, such as the handover, don't count. Unpushed
     means REST `compare/{PR head}...{local HEAD}` answers `ahead_by > 0`, or
     404 because GitHub doesn't have the local commit. After the queue's own
     update the local repository may lack the PR head, so a local ancestry check
     can't decide.
2. **Update the branch, if it is behind.**
   - Behind means REST `compare/{base tip}...{head}` reports `behind_by > 0`.
     Nirux doesn't use `mergeStateStatus`, whose `BEHIND` depends on branch
     protection.
   - The update merges the base branch into the PR branch:
     `PUT /repos/{owner}/{repo}/pulls/{n}/update-branch` with
     `expected_head_sha`. The call is asynchronous (202). Nirux waits up to 5
     minutes for a new head committed by GitHub (`web-flow`), whose first
     parent is the previous head and whose second parent is a commit of the
     base branch (the base may have moved since the compare). Then it checks
     "behind" again. Any other new head, such as an agent's own merge, means
     someone pushed: the queue stops.
   - A 422 has several causes, so Nirux re-reads the PR. If the head moved, it
     stops. "There are no new commits on the base branch" means not behind: go
     on. CONFLICTING goes to section 3.3. Anything else stops with GitHub's
     message.
   - Never `gh pr update-branch --rebase`: it rewrites the branch on GitHub,
     which is a force push.
   - The local worktree is then one merge commit behind its remote, and the
     agent's next plain push is rejected until it pulls. The row says "local
     behind".
   - At most two updates per PR per Start. Then the queue stops.
3. **Wait for the required checks** on the current head:
   - When all are green, go to step 4. A required check still missing after the
     timeout (default 30 minutes) stops the queue, so a misspelled name can't
     pass.
   - A required check that ran only as `<name> (selected)` (CI that tests
     less on pull requests): the queue adds the label `full-test` once per
     head (once more after an unclear answer), which asks that CI for the full
     run, and the timeout starts again. A red check stops the queue at once
     instead: it would still block the merge after the full run.
   - **Flaky tests:** a failed required check is rerun once
     (`gh run rerun <run id> --repo <owner/name> --failed`), once per PR per
     Start. Right after a
     rerun the old failure still shows, so the queue waits for a new check run
     (a new id) before judging. A second failure stops the queue. The journal
     records the rerun.
   - A rerun keeps its run's original commit and merge ref. If the base moved
     since, step 4 notices.
4. **Merge.** Just before, re-read and check:
   - the PR is still open, with the same head and the same base branch (a
     retargeted PR keeps its head SHA);
   - every required check is green and no check is red on that head. Pending
     checks that aren't required don't block: CodeQL's Swift analysis takes
     about 18 minutes;
   - `mergeable` is MERGEABLE;
   - the branch isn't behind the current base tip. If it is, back to step 2;
   - no run of the post-merge workflow is unfinished on the base branch (any
     status but completed: queued, waiting, pending, requested, in progress),
     whatever its event: a manual dispatch shares the nightly's concurrency
     group. So the runs are listed without `--event`. If one is unfinished, the
     queue waits for it, up to the post-merge timeout. If that run fails, the
     queue stops; otherwise it runs all of step 4's checks again. This covers
     the first merge after Start, and merges made from outside the queue;
   - step 1's local checks, again: an agent may have gone back to work in the
     worktree while the checks ran. A busy agent is waited for (10 minutes at
     most); tracked changes or unpushed commits stop the queue (decided with
     the user on 2026-09-28).

   Then run `gh pr merge <n> --repo <owner/name> --<method>
   --match-head-commit <sha>` from a folder outside every worktree, so `gh`
   never touches a local checkout. Never `--admin`, `--delete-branch` or
   `--auto`: deleting branches is Clean Up's job, on its own click, and
   auto-merge outlives a push (section 3.1).

   Then re-read the PR. It must be MERGED. On a base that requires GitHub's
   merge queue, `gh pr merge` enables auto-merge or enqueues the PR instead,
   which would merge it later without waiting for the nightly. Start refuses
   such a base: a `merge_queue` rule in `rules/branches/{base}`, or a non-null
   GraphQL `repository.mergeQueue(branch:)`, which also covers classic branch
   protection. If it happens anyway, the queue stops and says how to disable
   auto-merge or dequeue the PR.

   The merge commit comes from `mergeCommit.oid`. Its first parent must be the
   base tip checked above. Otherwise the queue stops with "merged onto an
   untested base".
5. **Wait for the post-merge workflow**, when the project has one (Nirux:
   `nightly.yml`):
   - Find its run with `gh run list --repo <owner/name> --workflow <file>
     --branch <base> --event push --commit <merge sha>`.
   - Success: next PR.
   - Failure: stop. If the base tip moved after the merge, the queue reports
     that rather than blaming the PR: `nightly.yml` fails a run whose commit is
     no longer the tip of `main` ("Refuse to publish a stale commit").
   - Cancelled: see section 3.4.
   - A train's run that failed or was cancelled without starting: rerun, five times at most (section 3.11).
   - No run within 5 minutes, or no result within the timeout (default 30
     minutes): stop.
   - The nightly updates the local Nirux too, but `SUAutomaticallyUpdate`
     installs on quit, so it doesn't interrupt the queue.

**Stop at the first problem.** Anything unexpected stops the queue and marks
the row with the reason. The queue only retries read calls (section 4), the
single rerun of a flaky check, those of a train's post-merge run that never
started, `mergeable: UNKNOWN`, and the waits for a busy agent or an unfinished
post-merge run.

**Order.** By default, oldest PR first (ascending number). The user can reorder
the list in the confirmation sheet. Nirux never changes the order.

**No cap.** The queue goes through the whole confirmed list. A green nightly
only proves that `swift test` and the build passed, and each one ships to every
install, so the confirmation sheet shows how many nightlies the run will
publish.

**Duration.** On 2026-09-27, `test` took about 3 minutes and the nightly 4 to 6
minutes (once 13), so about 10 minutes per PR, plus an update and a test run
when the branch is behind.

### 3.3 Conflicts

A PR conflicts when its update returns 422 and a re-read says CONFLICTING,
when preflight reads CONFLICTING, or when git can't merge it into a train
(section 3.9). Nirux never resolves conflicts itself. The
queue stops, and the repository’s Journal offers **Ask Agent to Resolve**, including after relaunch:

- On click, Nirux focuses the agent's column and types a prepared prompt
  without pressing Return. The user reads it and submits it, so a half-typed
  draft is never sent along with it.
- The prompt, with the configured base branch: "PR #52 conflicts with `main`.
  Run `git pull`, then `git merge origin/main`, resolve the conflicts, run the
  tests, commit and push. Don't rebase or force-push."
- It targets one column: the PR worktree’s eligible agent column when there is exactly one,
  otherwise the one the user picks from a menu. The button is enabled only if
  that column's foreground process is the agent and it is back at its prompt,
  with no open dialog or existing draft. Otherwise it is disabled and says why.
- The next Start shows the PR's new head in the confirmation sheet, so the
  resolution is confirmed before it is merged.

Rejected:

- **Skipping the PR and going on with the next one.** It is faster, but the
  order the user confirmed would change without asking.
- **Asking the agent to rebase.** Rebasing a pushed branch needs a force push.

### 3.4 Concurrency

- **The post-merge workflow.** Nirux's nightly uses one concurrency group with
  `cancel-in-progress: true`. That is why Standard merges the next PR only once
  the nightly of the previous merge has finished. Step 4's check (no unfinished
  run) extends this to the first merge after Start, and to merges made from
  outside.
- **Merges from outside the queue** can't be prevented: the user on
  github.com, another session running `gh pr merge`.
  - Before a merge, the PR is behind again: back to step 2.
  - While the queue waits for its nightly, a newer run cancels it: the queue
    stops and reports what moved `main` (commit, PR). Rejected: following the
    newer run when its commit contains the queue's merge, and taking its result
    as the queue's.
  - A manual dispatch of the workflow on the same commit can cancel the push
    run without moving `main`. The queue stops with "cancelled by a manual run".
- **One queue per repository.** Another project's queue on the same
  repository refuses to start. Queues on different repositories, of one
  project or several, run side by side; a queue never mixes repositories. Across Nirux processes (the installed app, an
  older release left beside it, a build with `NIRUX_MERGE_QUEUE_LIVE=1`):
  - a live queue holds an exclusive `flock` on one file per repository in a
    fixed folder, `~/Library/Application Support/nirux/locks/`, which doesn't
    follow `NIRUX_STATE_DIR`. The kernel releases it when the process dies, so
    a reused pid can't leave it stale;
  - a second live queue on that repository refuses to start;
  - a dry-run queue takes no lock, and tests inject their own folder.
- **Sleep.**
  - While a queue runs, Nirux holds the keep-awake assertion (#57). Its
    controller has a "queue running" input, under the same setting.
  - Nirux also opts out of App Nap
    (`ProcessInfo.beginActivity(.userInitiatedAllowingIdleSystemSleep)`), so
    its polls aren't throttled in the background. That option leaves idle sleep
    to the keep-awake setting.
  - Closing a laptop's lid still puts the Mac to sleep. Timeouts count
    `systemUptime`, which stops during sleep, and every wait re-reads GitHub
    after a wake.

### 3.5 Engine

The queue is a pure state machine: `(state, event) -> (state, [command])`.

- **PR states:** waiting, preflight, updating, waiting for checks (SHA),
  rerunning, merging, waiting for the post-merge run (merge SHA), done; or
  stopped (reason) at any step. Each entry keeps its confirmed head.
- **Queue states:** idle, confirming, running, paused (rate limit), stopping,
  stopped (reason), finished.
- **Commands:** read PR, read checks, compare, update branch, list runs, rerun,
  merge, wait. A driver runs them through a `GitHubClient` protocol: the real
  one spawns `gh` through `BoundedProcess` off the main thread, tests use a
  fake. The clock is injected.
- **Mutating calls are never resent.** After a mutation that failed or timed
  out (a merge call that times out may have merged), the engine re-reads. If
  the mutation took effect, it goes on; otherwise the queue stops. The one
  exception is `update-branch`'s 422, which step 2 classifies ("no new commits"
  goes on). A mutation refused by a rate limit stops the queue; only reads
  pause.
- **Dev builds can't merge.** A build gets a dry-run client unless it is the
  release, an app bundle signed with a Developer ID and notarized with the
  ticket stapled, as the nightly is, and runs on the real state (no
  `NIRUX_STATE_DIR`, which the installed app never sets), or
  `NIRUX_MERGE_QUEUE_LIVE=1` is set.
  - A bundle next to a `Package.swift` (`scripts/bundle.sh`'s, in a checkout)
    is a dry run whatever its signature: `docs/release-signing.md` describes
    notarizing one by hand. Builds from `swift build` or `bundle.sh` aren't
    notarized otherwise, even signed on a Mac that holds the Developer ID, so
    they stay dry runs wherever they are copied and however they are opened:
    LaunchServices passes no variable at all. A bare executable is never live.
  - Nirux checks its running code only when the rest doesn't decide, off the
    main thread as it launches (a queue opened before that ends checks it
    itself, in about a tenth of a second). A definitive answer is kept; a passing failure (a busy
    system service, a bundle replaced mid-check) is checked again for the next
    queue. The log, and a dry run's stop, say why a build is a dry run.
  - The nightly runs `scripts/check-release-signature.sh` on the app it
    publishes: a copy outside the checkout, without the dev variables, decides
    as it would at launch, and a release whose queue would stay a dry run
    doesn't ship. On failure it prints the app, the requirement, the Security
    status (telling a misused check from a build that isn't the release), the
    decision and each clause of the requirement, read from the app.
    `Nirux --check-release-signature <path>` checks another app's files, such
    as a downloaded nightly.
  - Nirux's terminals get an empty `NIRUX_MERGE_QUEUE_LIVE`, so a live Nirux
    never passes it on to the builds its agents run. Don't set it with
    `launchctl setenv`: every app LaunchServices opens would get it, agents'
    bundles included. A self-built install goes live by being notarized.
  - Decided with the user on 2026-09-28 and 2026-09-29; the design first made
    any app bundle live.
  - The dry-run client reads GitHub and journals the mutations it would make.
  - It writes its own `queue.dry-run.log` and `queue-state.dry-run.json`, so it
    never touches a live queue's files.
- **Restarts.** A queue never resumes by itself after a quit or a crash. Its
  state is saved in `<state dir>/projects/<id>/queues/<owner>/<name>/queue-state.json`
  (before S12, `<state dir>/projects/<id>/queue-state.json`, which is still
  read for its repository when it is the newer file, and never written). At the next
  launch the board shows "Interrupted while waiting for the nightly of #52",
  with the PRs re-read from GitHub. Start opens a new confirmation, except for
  a train that waited for its checks: Start resumes it (section 3.11).

### 3.6 Owner

- A running queue belongs to an app-level `MergeQueueController`, one per
  project and repository, owned by the shell. The board column only shows it.
- Closing the board, or the workspace that holds it, or cleaning up its
  worktree, doesn't stop the queue. Reopening the board shows it again.
- While a queue runs, the status bar shows it ("Queue: #52 waiting for the
  nightly, 3 of 7"). Clicking it opens or focuses the board.
- Quitting Nirux while a queue runs asks first. The queue stops before its next
  command.

### 3.7 Decided while building B2

B2 is the engine alone: nothing in the app starts a queue until B3's Start.
Choices the design left open, taken as the most conservative option and
documented in B2's pull request:

- **Requests.** The engine waits on at most one request. A read request is a
  batch of reads after a delay, so every poll and back-off is a request too.
  The driver sends a request before anyone hears of the step that made it, so a
  Stop from a listener never lands between a decision and its call. Stop drops
  a pending read at once; a mutation already sent is awaited, and the queue
  reads "stopping" meanwhile. A merge that answers then says to check the PR on
  GitHub.
- **The confirmation is B3's.** The engine has no "confirming" state: it starts
  from a confirmed list, with the settings the sheet showed. `start` checks
  those settings again with `BoardConfig.problems`: no required check would
  make every head green.
- **Checks by commit through GraphQL**, not REST: REST check runs don't name
  their workflow, which `Workflow / job` needs, nor the run to rerun. Each read
  costs 1 point, so a PR waiting for its checks costs about 360 points an hour
  (PR and checks every 20 s). A missing field, or a second page of check suites
  or runs, fails closed.
  - Only the latest run per workflow (by id, since two workflow files may share
    a name) and job counts.
  - A required name needs a check run: a commit status of that name can make
    it red or pending, never green alone.
  - A required check that ends NEUTRAL or SKIPPED stops at once: without a new
    run it can't turn green. A pending required check says whether it is
    queued: at the timeout, the queue suggests a misspelled name only for a
    check that never started.
- **The one rerun** happens only when every failed required check belongs to
  one workflow run, and once all that run's jobs are finished (GitHub reruns a
  finished run only). Other failures stop. The runs it replaces (its failed
  jobs, required or not, and the required jobs it skipped, such as one that
  needs the failed job) read as pending until their new runs show, and the
  checks timeout starts again at the rerun. If `gh run rerun` fails, the checks
  are read once: new runs mean it went through.
- **A branch update that GitHub refuses without a 422** re-reads the PR once:
  an unchanged head stops the queue. One with no clear answer (a timeout) is
  watched like an accepted one, for 5 minutes, since GitHub applies it later. A
  new head must pass the update's checks (committed by `web-flow`, per REST
  `commits/{sha}`, since GraphQL shows no user for GitHub's commits). A rerun
  with no clear answer gets 20 s before its checks are read.
- **After `gh pr merge`**, whatever it answered, the PR is read again. A
  refusal stops at once; otherwise the PR is read every 5 s for a minute until
  it is MERGED. A PR merged at another head than the confirmed one stops the
  queue: it was merged outside it. The journal records what the queue saw at
  each merge: the required checks with their runs, the checks still running,
  the base tip.
- **Post-merge runs on the base.** The queue looks at the workflow's last 50
  runs on the base branch. Before each merge, a run that failed (failure, timed
  out, startup failure, action required) stops the queue unless that attempt
  had already failed at Start: a run still going at Start, or rerun since,
  counts. One that had failed before Start is the sheet's warning (section 4),
  not a stop, so a PR fixing the nightly can merge; a run the queue waited for
  stops it whatever. A cancelled or skipped run doesn't stop it. While it waits
  for an unfinished run, the queue polls the base's runs only, then runs all of
  step 4's checks again.
- **Whether the base moved after a merge**: `compare/{merge commit}...{base}`
  ahead or behind. The newer run on the base names the commit that moved it.
- **Local checks**: the branch's worktrees in the project's local repositories
  (a remote naming the configured repository, whatever the host). Tracked
  changes first; then a local HEAD other than the PR's head is compared on
  GitHub. A project folder in a checkout git can't list, or refuses, fails
  closed, before any wait for an agent. Busy
  agents are the agent columns of the workspaces in the worktree (not in a
  worktree nested inside it) and of other workspaces whose shell is inside it,
  working or waiting on a dialog, as the Agent column reads them.
- **Pauses and retries.** A primary rate limit reads `rate_limit` for the reset
  of the exhausted pool (plus 5 s; a minute when it can't tell). A secondary one
  waits 60 s, doubled each time, up to 16 minutes. A pause doesn't count toward
  any timeout. Other failed reads, server errors included, retry after 5, 10,
  20, 40 then 60 s, for 5 minutes from the first failure. `gh auth status`
  checks the active account only; one that can't reach GitHub is retried too.
- **A dry run stops at its first mutation** ("Dry run: … stopped before
  running: gh pr merge …"): nothing changed on GitHub, so it can't go further.
- **Files.** The journal's previous file is `queue.log.1`. Tokens an error
  could echo (`ghp_…`, `gho_…`, `github_pat_…`) are masked, in the journal and
  in the saved queue. A queue saved as running reads as interrupted at the next
  launch, unless another Nirux holds the repository's lock: it still runs there.
  That Nirux writes its last state before letting go, and the lock is held
  while the file is read again and marked interrupted. The state is written
  only when it changed. A queue interrupted, or stopped by failing reads, says
  when a merge or branch update was sent and GitHub didn't show its effect
  yet.
- **For B3**, `MergeQueueController` (one per project and repository, from
  `NiruxShellView.mergeQueue(projectID:repository:)`) offers `start(settings:entries:)`,
  which returns why it refuses, `stop()`, the engine with its entries and
  `statusText`, the saved queue and `reloadSaved()`, `isRunning`, `isDryRun`,
  `runsElsewhere` and `onChange`. `onChange` is a single closure: B3 fans it
  out to the board, the status bar and the quit confirmation.

### 3.8 Decided while building B3

Choices the design left open: those marked were decided with the user on
2026-09-29, the others are the most conservative option, documented in B3a's
pull request.

- **Two pull requests** (with the user): B3a starts, follows and stops the
  queue (Add to Queue, the Queue column, Start and Stop, the confirmation
  sheet, the status bar, the quit confirmation, keep-awake); B3b adds the
  journal view and Ask Agent to Resolve.
- **The list.** "Add to Queue" sits in the Queue column, not in Actions, whose
  last buttons hide on a narrow board. It adds to the next Start's list, by
  number, oldest first, until the user reorders one in a sheet; later additions
  go at its end, and an emptied list starts over by number. The list belongs
  to the project's `MergeQueueController`, in memory: closing the board keeps
  it, and a relaunch proposes what the saved queue didn't merge, in its order.
  It is the list of its queue's repository: once board.json names another,
  the board shows that one's, and no longer marks rows with the last queue's
  steps. A row
  the queue would stop on at once (a draft, another base, a conflict) says
  why instead; a busy agent doesn't, the queue waits for it. The sheet checks
  the rest. The list doesn't change
  while a queue runs, here or in another Nirux, nor while the sheet is open or
  Nirux is quitting. A Start makes it the confirmed list: what the sheet left
  out leaves it, and each pull request leaves it once merged. A pull request
  the sheet reads merged or closed leaves it at once: it may have no row left
  to remove it from.
- **Whose list.** The list and whose it is are one value
  (`MergeQueue.NextList`). It is the Lead's while the Lead, or tasks (section
  3.12), put there every pull request it holds: `queue_merge` then queues them again, or others in
  their place, in any order. Adding one, taking one out, confirming another
  order, opening the sheet or stopping the queue makes all of it the user's,
  which `queue_merge` leaves alone without `replace`. A merge, a pull request
  closed on GitHub, one the sheet leaves out, a stop nobody asked for or a
  quit changes no owner. Each step of a queue saves the list with it while all
  of it is the Lead's (`leads`), and what makes it the user's removes that at
  once, so a relaunch proposes it as whose it was. Without `leads`, or with
  one not in it, the list is the user's; so it is when the queue left a train
  on GitHub that no Resume takes up (Nirux died while it merged), which a
  person looks at first.
- **What the sheet reads**, off the main thread, four pull requests at a time
  (each next one starts as one ends), until the sheet closes:
  `gh auth status`, `rate_limit`, whether the base needs GitHub's merge queue,
  the post-merge runs on the base; then each pull request's snapshot, its title
  and first 100 files (Train reads further and REST adds rename sources,
  section 3.11),
  the checks of its head, its comparison with the base and its worktrees.
  Nothing is guessed: a pull request that couldn't be read, a head GitHub can't
  compare, a worktree that can't be checked is left out; checks, files or a
  comparison that couldn't be read are shown as unknown.
- **Order** (with the user): ↑ and ↓ on each pull request, no drag and drop.
- **Start** in the sheet doesn't answer Return. It reads board.json again and
  refuses settings changed since the sheet read GitHub. Every Start opens a new
  sheet; one sheet at a time. A quit that was asked refuses it, and closes the
  sheet once confirmed.
- **The local checks keep the project's folders at Start**, plus those opened
  since: a workspace closed or moved mid-queue doesn't turn them off. A space
  whose queue runs can't be deleted, nor can the workspace of its board move:
  stop it first. The board keeps its queue line, and Stop, while a queue runs,
  even when board.json can't be read.
- **Warnings and refusals.** Besides section 4's: a post-merge run going on the
  base is said, not warned of (the first merge waits for it, and the Lead's
  `queue_merge` starts all the same), nor is an agent at work in a pull
  request's worktree (it joins; the queue waits for it before merging, up to
  10 minutes), a red check that isn't required (the
  queue never merges with one), a required check that ended skipped or neutral,
  an incomplete file list. "The last post-merge run" is the last completed
  one. Nothing that can join refuses Start too.
- **Nightlies**: one per merge. A dry run says how many a real queue would
  publish, and that it publishes none. Another post-merge workflow is said to
  run once per merge, not to publish.
- **Status bar** (with the user): the queue comes first, with Stop, then the
  crash or update notice. Once the queue ends, "Queue stopped: …" or "Queue
  finished: …" stays until its ✕, so a stop overnight is seen; of several, the
  one that ended last. A click shows the board, opening one in the project's
  first workspace if there is none. With several queues running, the first in
  sidebar order shows, with "+1 other queue", and its Stop becomes Stop All.
  Only the queues of this launch show there; an interrupted one shows on its
  board. A dry run reaching its first mutation isn't shown as a failure.
- **Quitting** (with the user): Nirux comes to the front and asks, in a sheet
  on the window, or an alert when the window isn't on screen, with Keep
  Running first; a dry run is said to be one. "Stop Queue and Quit" stops
  every queue and waits for a call already sent to answer, 2.5 minutes at most,
  so the journal records it. The list keeps its owner, unless that wait runs
  out: then it is the user's, as after a Stop. The main window's close button quits Nirux: while
  a queue runs, it keeps the window and quits, which asks. The queue's files
  are written before Nirux exits.
- **Keep-awake**: `KeepAwakeController.update(mergeQueueRunning:)`, under the
  same setting and grace period as agents, renamed "Keep Mac awake while agents
  work or a merge queue runs"; the indicator's tooltip says why.
- **A dry run shows everywhere**: a DRY RUN badge on the board's queue line,
  "Start Dry Run…", the sheet's title and banner, "Queue (dry run)" in
  the status bar, the quit question, and a journal line that says the mutation
  wasn't sent. The badge, the banner and the status bar say why this build is
  one ("This build: not the notarized release (…)", "NIRUX_STATE_DIR is set").

### 3.9 The train composed by git

Until 2026-12-13 a train was composed on GitHub: `POST git/refs`, then one
`POST merges` per PR, whose 409 read as a conflict. Replayed with git on the
same commits, 5 of the 6 PRs the journal shows leaving a train for a conflict
merge cleanly: one whose file a rider had renamed, four whose head had two
merge bases with the train (a stack whose branches had each merged the
base). The train of 2026-12-13 (#1169) landed 2 of its 6 PRs for it. Why
GitHub refused them isn't documented: a merge on one merge base that doesn't
follow renames reproduces all five, which stays a hypothesis. So a train has
one merge engine, git's, and what git merged is what is pushed, tested and
landed.

**Composition** (`MergeQueue.Composer`; for the engine a read, which the
queue's client answers off the main thread, so a test's client runs no git):

- It works in a bare repository of Nirux's own, made anew for each train in
  the temporary folder. The objects of the Board's local clones are borrowed
  (`objects/info/alternates`; never a shallow or a partial clone's, which
  lacks objects git would take for present), so only what they lack is fetched: by commit,
  over HTTPS, signed in through `gh auth git-credential` (no token on a
  command line or in the journal). A fetch that fails is tried again like a
  read GitHub didn't answer (section 4). No ref is written there. Every command
  runs in an environment that names that repository and holds no other
  `GIT_*` variable of Nirux's, a terminal's or a hook's, under git's default
  settings: the user's and the system's configuration and attributes files
  are set aside. No checkout, index, ref or setting of the user's is read for
  a merge, and none is written.
- `git merge-tree --write-tree` (git 2.38) merges each head into the train's
  tip: exit 0 is a tree, 1 a conflict, anything else git failing, which
  composes nothing. `git commit-tree` records it with the parents [tip,
  head] and the message GitHub gives a merge: the first-parent line
  `cancel-rider-runs.sh` and the workflows read. The commits are by gh's
  account under its GitHub no-reply address (`gh api user`), unsigned;
  GitHub (`web-flow`) made and signed them before.
- When every PR merges in the order, that is the train. On a conflict only,
  each PR is tried alone on the base and each pair together, and
  `MergeTrain.riders` (NiruxCore, no git) picks among the sets those trials
  allow: first the PRs a train left before for a conflict with its riders,
  then the most PRs, then the order. The pairs are a hint: that set is merged
  for real, then the others are tried on it in turn, and of the two trains
  git made, that one and the one in order, the better is kept. Past 12 PRs
  there is no search: the train in order.
- A PR rides only with the open PRs whose head it holds. Riders among them
  merge before it whatever the order; one outside the train (a draft, a PR
  into another branch, one not selected) keeps it out, since landing it would
  mark that one merged without its checks. Riders at one head share a merge.
  The open heads come from one REST listing, read whole; one that misses a
  rider composes nothing.
- A PR left out says why: the files in conflict with the base, the riders it
  conflicts with and the files, or the PR it holds. git never picks a side of
  a conflict. Only a conflict with riders makes it wait: the queue's
  `waited` list, saved with it, puts it first in the next train it is queued
  for, so a later PR can't keep it out twice.

**Publication** is the train's only write before its pull request: `git push
--porcelain --force-with-lease=refs/heads/<branch>: <url>
<commit>:refs/heads/<branch>`. The lease on no commit makes the push create
the branch or fail, where a plain push would fast-forward a branch already
there. The branch is the train's, to open and later delete, only when git
reports it created (`*`). Already there at that commit (`=`), rejected, or
an answer that never came, wherever the branch then is (even at the train's
commit, which doesn't say who created it): the queue stops at once, says
where the branch is and leaves it as it is. A dry run composes for real and stops before the push.

**Guards.** The train's tree and the commits it brings to the base, the
riders' and its own merges, are kept from the composition. Before the merge
the queue lists the open heads again and stops if a PR other than the
riders and the train's own sits at one of those commits; after it, the landed
commit's tree must be the train's.

**Measured** on the commits of 2026-12-13 (base e04c513cf; #1162, #1163,
#1165 to #1168): all six ride, where GitHub's merges kept two, in 0.4 s with
a local clone and 6.6 s without (the whole history is fetched). With a
seventh PR first in the order, in conflict with the stack of four, six ride
in 0.8 s; in order, three would. Composing on GitHub took about 2.7 s per PR
(#1032: 27 s for 10). A search is at most 12 trials alone, 66 pairs and 4,096
sets. None of this promises how long a train takes: its CI run does.

**Limits.** A base that requires signed commits refuses a train. Merge
drivers and attributes don't apply, nor a proxy set only in git's
configuration; a github.com entry in `~/.netrc` signs git in before gh is
asked. A saved queue stopped on a PR that holds another reads as none in an
older Nirux. A PR GitHub calls CONFLICTING still can't be selected in the
sheet (section 3.10). Past 12 PRs, a conflict costs the PRs
that come after it in the order. The push is tested against local
repositories, not against GitHub. A train with a PR that changes a workflow
needs the `workflow` scope on gh's token (gh asks for it when it signs git in
over HTTPS): without it GitHub rejects the push, and the queue stops with
GitHub's words. Two dry runs of one repository at once (two debug builds)
share the composition repository: one of them stops, unable to compose.

Rejected:

- **Simulating with git, then composing on GitHub.** Two engines: a merge
  git finds clean says nothing of what `POST merges` answers.
- **GitHub's stacked pull requests** (public preview). One linear chain,
  kept linear by rebases and force pushes, with the required checks on every
  level; Actions can keep the expensive jobs for the top of a stack, with
  rules written for it ([Optimizing CI for stacked pull
  requests][stacks-ci]). A train takes unrelated PRs and stacks alike, with
  one run.
- **A speculative train** built on one that hasn't landed. The first one's
  merge is a new commit, so the strict rule runs the second again.

### 3.10 Pull requests added while a train runs

A train's cycle takes 50 to 90 minutes, and pull requests get ready meanwhile.
A queue that runs a train takes them, for a train after it:

- **Confirmed like a Start.** `queue_merge` with the cadence `train` while a
  train runs reads the same things and passes the same checks as a Lead's
  Start (permission, reviews, paths, checks, the base's last run), or asks
  the user on [a card](agreements.md#the-card) where the Lead can't start a
  queue. On the Board, the Merge
  station of a pull request the queue doesn't hold stays open: it joins the
  list, the queue's line counts what waits ("2 to add to the next train"),
  and the repository's menu opens the same sheet (Add 2 to the Next Train…),
  with the train's cadence alone. The queue's own pull requests can't be
  taken out of the list, and a train's own pull request is never taken.
- **The train that runs isn't changed.** The engine takes them as an event
  (`MergeQueue.Event.add`): new entries, in one batch of their own
  (`nextBatch`) that rides once every batch before it has. A red train's
  halves ride before it: what was added never shares a train with a half that
  already failed. The train, its batch, its branch and its pull request stay
  as they are, and nothing is sent to GitHub for an addition.
- **Composed on the real tip.** Once the trains before it have landed and
  their post-merge run is read, the batch is checked again, each pull request
  at its confirmed head, and git composes it on the base's tip as it is then
  (section 3.9).
- **One pull request's problem is its own.** A Start stops on a pull request
  that fails its first check: the user was just shown it. A train later, one
  whose head moved, that closed, or whose own check turned red leaves its
  train, and the others ride; the queue stops on it once they landed, as for
  a conflict. A red train of one pull request no longer stops the queue when
  others were added: they ride.
- **Queued again.** A pull request pushed to while it waits, or that left a
  train and was fixed, is confirmed again the same way: it rides the added
  batch at the head it has then. One that left for a conflict or a red run of
  its own is refused at the head it left with; one whose agent was busy
  isn't. The Lead hears of a pull request that left a train when it
  leaves: the queue's end may be trains away. From the Board, such a pull
  request waits for the queue's end.
- **A forecast, on this Mac only.** When pull requests are added, git tries
  the added batch on the commit of the train that runs, in a repository of
  its own, gone with its answer (`<name>.forecast-<id>.git`: a train being
  composed or pushed keeps its, and two forecasts never share one), in the
  order its train will be composed in: one that already left a train for a
  conflict comes first there too, by the same rule. Nothing is pushed and
  nothing is decided by it. A trial that ends once its batch or the running
  train is another (confirmed again, become the train, a red train's half now
  running) says nothing, and none is run again before the next addition. The
  journal and the user have git's
  words; the Lead hears which pull requests don't merge there in Nirux's
  words, since a file's name is a pull request's text. A conflict with what
  the running train lands can only be resolved once it has landed: the
  forecast says early which pull request will need that. There is none before
  the train is published.
- **Whose queue.** A queue the Lead adds to, itself or in the sheet it
  opened, or one of the Lead's the user adds to, is the Lead's: it hears its
  end.
- **Stop.** The entries that waited stay in the saved queue and in the next
  Start's list. When the queue stops on its own, a Lead hears which ones
  never rode, and whether the list is the user's now (section 3.8):
  `queue_merge` would be refused.

- **Taken back** (`MergeQueue.Event.takeBack`, 2026-12-31): the Undo of a
  [receipt](agreements.md#the-receipt), in any cadence. The pull request leaves
  (`StopReason.takenBack`) and the queue goes on, until GitHub is asked for the
  merge that would land it (`canLeave`). A train that holds it can't land any
  more: it closes, its branch goes, and the others ride again together, since
  nothing says they are red. An answer that says what a call made on GitHub is
  waited for first, so that nothing is left there. A Stop would have held the
  others for a yes that isn't theirs. Outside a train, one that holds the
  commits of a pull request taken back stops the queue: GitHub would mark both
  merged. A train leaves it out by itself. On a train left to resume, it is
  written in the saved queue: the Resume closes that train, and the others ride
  a new one. With none left to ride, no Resume is offered, and the Board says to
  close the train rather than merge it.
- **Kept back** (`MutationResult.withheld`, 2026-12-31): just before the call of
  a merge, [the gate](agreements.md#the-gate) may answer instead of GitHub. One
  the user refused leaves, as above. Without what allowed it, the queue stops
  (`StopReason.withheld`), with nothing sent and its train to resume.

Not done: a second train's checks running while the first one's post-merge
run goes on. It would shorten the cycle and put fewer pull requests in each
run, the opposite of what a train is for. A pull request GitHub calls
CONFLICTING stays out of the list. That verdict comes from GitHub's test
merge of the head into the base, and none of the false conflicts of section
3.9 did: they were `POST merges` into a train's branch, of pull requests
GitHub called MERGEABLE. Until a case shows otherwise, such a pull request
waits for its agent, not for the composer to say the same once a train has
landed.

### 3.11 A train without a runner or out of time, and renamed files

Two causes made the queue stop or ask where nothing was wrong: #1172, #1173
and #1174 closed trains no test had failed on, and #1167 was refused a Lead
start for two moved files.

- **No runner is not a failure.** A job of the train counts as given no
  runner only when all four hold: it ended `cancelled`, it ran no step, no
  runner was assigned to it (`runner_id` 0, no `runner_name`), and one of its
  failure annotations says it "was not acquired by Runner". GitHub's capacity
  notice alone proves nothing: a job that ran 30 minutes and timed out carries
  it too. The queue reads each cancelled job once (`actions/jobs/<id>` and
  `check-runs/<id>/annotations`: a job's id is its check run's) and keeps the
  answer while it runs.
- **When every failed required check is such a job**, the train stays as it
  is: same pull request, branch, head and batch. The queue runs the run's
  failed jobs again (`gh run rerun <id> --failed`) after 0, 2, 5, 10, then 15
  minutes, five times at most, each once the run's other jobs ended. The step
  says it: "waiting 5 minutes to run again the jobs of train #40, which GitHub
  gave no runner, try 3 of 5". These reruns don't use up the one rerun of a
  cancelled or flaky check. A rerun someone else sent during the wait is seen
  at the next look: the queue goes back to waiting for checks and sends none.
- **Still no runner after the fifth rerun**: the queue pauses ("no runner").
  It closes nothing, deletes nothing and never splits the batch: no test
  failed. Its pull requests read as stopped for that reason. It pauses the
  same way, without a rerun, when such jobs come from several workflow runs
  (one rerun can't take them all), when the run's other jobs don't end within
  the checks timeout, and when GitHub refuses the rerun. A train that can't
  be resumed (see below) closes instead, as it did before.
- **A post-merge run that never started** (run 50947113012: "failure", its one
  job cancelled after 15 minutes without a step) runs its failed jobs again by
  the same rule: after 0, 2, 5, 10, then 15 minutes, five times at most. Once
  wasn't enough: run 51316532261 got no runner on its second attempt either.
  Each new attempt is judged as the first was, and one that ran a step and
  failed stops the queue at once. An attempt never started when no failed job
  ran a step and GitHub says why of each, as the CI triage reads it: no runner
  took it, or its runner was lost. A job cancelled by hand or one GitHub refuses
  to start has no such reason, and the queue stops as before. So it does when
  the base moved or the workflow has a later run on it, which a rerun would
  cancel: both are read again after each wait, just before the rerun. The
  tries are counted by GitHub's attempt number, so nothing is saved for them
  and a rerun by hand is one; seen at the end of a wait, it is followed. A new
  attempt has 5 minutes to show; when it doesn't, or GitHub refuses the rerun,
  the queue stops and says so. The step says "waiting 2 minutes to rerun the
  nightly of train #40, which never started, try 2 of 5"; the last stop, that
  "neither did its 5 reruns". Other cadences still stop.
- **Checks not done at the checks timeout.** When each required check of the
  train is green, queued or in progress on its head, time alone is missing:
  the queue pauses the same way ("checks not done"), at the timeout the Board
  Settings set, and runs nothing again. Anything else closes
  the train as before: a required check with no run, waiting for an approval,
  neutral or skipped, its commit status not green, a rerun that doesn't show,
  or a red check, required or not. Other cadences still stop.
- **Resume.** A train goes on without a second confirmation when a stop that
  closes nothing left it waiting for its checks, no call to GitHub unanswered:
  the pauses above, a quit (Stop Queue and Quit leaves such a train as it is), a
  crash, or reads GitHub stopped answering. Start reads "Resume Train #40",
  and a Lead allowed to start queues resumes it by queuing the same pull
  requests with the train cadence, three times at most for one train: then a
  person does. Resume needs the Board Settings of the confirmation (required
  checks, merge method, timeouts, post-merge workflow), every pull request of
  the train still in the list, and the repository's lock: raise the checks
  timeout once the train has landed, not before its Resume. It then reads the
  train's pull request, its checks, each rider and the base again before
  anything else: one that changed stops it as it would mid-train. Checks not
  done yet get the whole timeout again.
  Anything else goes through a Start, as before: the sheet for the user, the
  usual conditions for the Lead. A queue stopped with Stop is never resumed.
- **A resumed queue is the same queue.** The saved state keeps what the
  engine knew beyond the rows (the post-merge runs that had already failed at
  Start, the pull requests waiting behind the train, the trains before it,
  whose queue it is, the failed checks a rerun already sent replaces), so
  Resume judges as the first run would have. The train's commits are saved
  with it, since they guard its merge: up to 5,000, beyond which the train
  isn't resumed rather than outgrow the file. A train that is over keeps none. A pull
  request that waited behind the train and left the list since leaves the
  queue. A Lead that resumes a queue hears of its end like one that started
  it. A state saved before this, or by a queue that isn't a train, is not
  resumed. The Lead's notice of such a stop says to queue the train's pull
  requests again, and names none that waited behind it: they ride along. A
  quit tells the Lead nothing, like a Stop.
- **A Start instead of a Resume** closes nothing: the train left to resume
  stays open on GitHub. Its stop says so ("Close it if you start another
  queue instead"), the journal notes it at that Start, and the Lead's answer
  names it. A Lead that starts queues itself needs `replace` for one, unless
  Board Settings changed since and it queues all the train's pull requests
  again.
- **What stays as before.** A cancellation without that proof (someone
  cancelled it, a timeout, a job that can't be read) runs again once, then
  stops and closes the train. A failed test goes to the triage or splits.
- **Changed files.** For a Train start or addition, Nirux follows GraphQL
  cursors in pages of 100 up to 3,000 files per PR. Each page must agree on
  PR number, head, diff base, target branch, live tip and file count. A rename
  requires a matching REST list with the old paths. After multiple pages or
  a rename, Nirux checks the PR revision and count again. Other cadences
  keep the 100-file limit.
- **When the target advances.** Each PR keeps its own diff base. The live
  target tip must stay the same across snapshots, pages and comparisons for
  the group. When it differs from a PR's diff base, the Lead also checks
  every path in the comparison against that tip. At 300 files GitHub may
  truncate this second list. That limit, uncertain reads or workflow changes
  in either list (including a rename's old path) require Board confirmation.

### 3.12 A task queues its own pull request

Decided on 2026-12-29. `queue_pull_request`, listed to a task's agent
(`TaskTools`), takes no argument: Nirux finds the open pull request of the
branch the task's folder is on when it calls. git keeps a branch another
worktree has checked out from being that one; nothing else ties a branch to a
task. Everything else is the queue's own: reads,
refusals, sheet, trains.

- **Ask, then train.** The tool reads the pull request as a Start's sheet does
  and keeps an ask (`MergeQueue.TaskAsk`, on disk beside the queue's state).
  One pass, `runTaskQueues` at each status refresh, starts a train or adds to
  the one that runs, reading GitHub again first. So several tasks make one
  train: an idle queue waits 10 minutes after the last ask, 30 after the first
  at most. A train is one CI run and one nightly, an hour or so: ten minutes
  cost less than a second one.
- **Its own permission** (`tasksQueuePullRequests`, off). The user's yes to the
  Lead was given to one agent they talk to; a task's agent is one of many. The
  Lead's "without local code review" doesn't extend to tasks either. Without
  the permission, in a build that can't merge, or where the repository can't
  take a train, the ask is `proposed`: it waits in the Board's list for a
  Start of the user's or the Lead's, whose sheet then preselects Train. Taken
  back or [ended](agreements.md#the-rule), the permission holds the asks that wait, one being read included, until
  it is given again; what a queue already has rides on, as for the Lead's.
- **A card, where the Lead may not start the queue** (2026-12-31): the ask
  would wait until someone opens the Board. Nirux asks the user about it on the
  repository's [card](agreements.md#the-card), once it can go, and their yes
  starts a train with it. After a no it leaves the asks and the list, and its
  agent hears it (`TaskAsk.Outcome.declined`). Where the Lead may start it, the
  Lead hears of the proposal, and no card shows; so it does when none can show
  any more. What a queue that stopped by itself left is asked about again. A
  proposal waits while a card is open that couldn't be shown again whole: it
  would take away what the user is reading.
- **The code review is the head's** (`MergeQueue.reviewGap`), decided on
  2026-12-30: nobody looks at what a task merges by itself, so a code review
  must have run to its end on the commit that merges, on whatever branch. A push
  after it asks for another, the review's own fixes included. The call refuses
  without one. Before the train, a pull request pushed to since leaves alone, as
  any that can't ride: its agent hears which commit was reviewed and which is
  the head, and calls again once it has read the new review, even when that
  review already ran (`TaskAsk.head`). Waiting in the list for that review was
  rejected: it would merge whatever the review finds. The
  review is asked for last, once nothing else holds the pull request: another
  fix would take another review. The user's and the Lead's starts keep the
  branch's rule of 2026-11-14 (section 4), and so does a proposal, which only
  they start. Only a review run as a subagent has an end Nirux can tell
  ([review badges](review-badges.md)). It doesn't see Codex's own: for a Codex
  task, the clean review the Lead records counts, on the commit it names. What a
  review was given to read isn't checked, as on the Board: one of a range
  (`HEAD~1..HEAD`), which often follows a full one, counts like it.
- **Whose list** (section 3.8). Asks show in the next Start's list while it is
  the Lead's or tasks', never in the user's. There they wait, and join the
  train the user starts.
- **No train starts by itself after a stop** (`SavedQueue.needsAPerson`), by
  the user, the Lead, the queue itself or Nirux quitting: the asks wait, and
  ride again once the user or the Lead starts a queue, or the user gives the
  right [on a card](agreements.md#what-waits-goes-too). Only a stop that is one
  pull request's own doesn't count (it left alone, or its train failed with it
  only); several that each failed alone, with none landed, do: the base itself
  may fail. Asks also wait for a queue in another Nirux, or another space's on the
  repository. A hold that lasts 5 minutes is told to the Lead once, the user's
  list included: it may be what a finished queue left there.
- **What can't ride leaves alone.** A refusal of one pull request (a red check,
  a conflict, no review of its head) takes it out, tells its agent, and the
  train leaves without it. One GitHub is still computing or didn't answer for
  waits, one whose reads a push or a merge fell between, or with a folder git couldn't
  read, too, and so do all when the refusal is the queue's (a red nightly): the pass reads again
  5 minutes later. `merge_queue_status` says what is held and why.
- **One line to the agent** when it merges, leaves, or the queue stops by
  itself; none for a stop by the user or the Lead, nor for Nirux quitting. In
  Nirux's own words with the kind of the stop: a reason's message can carry
  GitHub's text. A stop of the whole train is no pull request's fault, and the
  line says so. One a rider kept out hears it only once the queue ends: a train
  that turns red takes it back. The Lead hears of the end of a queue tasks
  started or joined as of its own, and of an ask refused before its train when
  its agent isn't running: a line waits an hour at most, and is lost when Nirux
  quits, as all of Nirux's lines are.
- **Who may.** The agent of an open task on this Mac, sub-tasks included: they
  own a branch like any other, and the tool says to wait for the go of the
  agent that started them. Not the Lead (`queue_merge`), a workspace a link
  opened, an archived task, one on Nirux Cloud, nor in a space with its team
  off. A subagent shares its agent's connection, so nothing tells them apart:
  the tool's description alone says not to call it from one. A task closed
  before its train takes its asks with it, and the Lead hears of them.
- **A squad** ([Squads](squads.md)) is one task: any of its agents asks for all,
  once the user said yes, as for anything a squad sends out. The line goes to the
  agent that asked, whatever its column; to the first one when two did, so that
  two don't put the pull request right at once; to another that runs once that
  one has left. It comes while the squad is paused, as a CI result does: a pause
  holds what its agents say. An agent still working in any column holds the
  train, as for every task.
- **Written down.** The journal says "Started for the tasks that asked", the
  saved queue who started it (`startedBy`; `startedByLead` is still written
  for an older Nirux), and the agreements log that a task queued the merge,
  which is no yes of the user's.

## 4. Guardrails

- **Nothing without a click.** The board only reads, but for Retarget
  ([stacked pull requests](pr-stacks.md)). The queue runs after Start
  and a confirmation. Resume, Clean Up and Ask Agent to Resolve each require
  a click. Ask Agent to Resolve leaves submission to the user.
- **A Lead's proposal is a card** where the space keeps the Start for the user
  ([Agreements](agreements.md#the-card)): the sheet's checks and warnings, and
  the sheet itself behind Review….
- **The confirmation sheet** lists, in order, each PR with its head SHA and
  checks, and what will happen:
  - update if behind;
  - the required checks, the post-merge workflow, the merge method;
  - one rerun per flaky check;
  - how many nightlies the run will publish;
  - the queue stops at the first problem.

  PRs that can't join are listed apart, with the reason, and left out: draft,
  fork, conflict, agent working or waiting on a dialog, unpushed commits or
  tracked changes in its worktree. A PR that changes `.github/workflows/` can
  join, with a warning: its checks ran its own version of the workflows. So
  can one whose branch has none of the review passes the Board's Reviews
  station asks for (a code review) recorded on it, in whatever workspace of
  the space ran it: "No code review yet: Nirux saw none run on its branch."
  comes first among its warnings. It holds through a review before the first
  commit, a rebase, an amend; a run recorded on an earlier branch of the same
  workspace doesn't count, nor one recorded before Nirux kept the branch. A
  PR with no workspace on its branch here says nothing of reviews, as the
  Board. No git call: the runs say their branch. Warnings and the dry run's
  explanation are drawn in the sheet's text colour with ⚠︎, not amber.
- **No post-merge workflow by accident.** The queue refuses to start until the
  config names one, or says `"none"`.
- **A failed last post-merge run** on the base branch shows as a warning at the
  top of the sheet: the base may already be broken.
- **Start refuses a base with GitHub's merge queue** (section 3.2, step 4).
- **Stop** is always visible while the queue runs: in the board and from the
  status bar. It stops before the next command. A `gh` call already sent
  finishes, since a merge can't be undone, and the journal says what ran.
- **Never:**
  - force-push, or update a branch by rebase;
  - `--admin` or `--delete-branch`, or `--auto` without `--match-head-commit`;
  - merge with a required check red or missing, or any check red;
  - merge a draft, a PR from a fork, or a head the user didn't confirm.
- **Every merge and branch update is pinned to the SHA it was decided on**
  (`expected_head_sha`, `--match-head-commit`). A push between the check and the
  merge makes GitHub refuse the merge, and the queue stops.
- **Journal.** One JSON line per action in
  `<state dir>/projects/<id>/queues/<owner>/<name>/queue.log`: time, PR, step, command, result. It
  never holds tokens. The board shows it, copyable for an agent. It is capped at
  1 MB, keeping one previous file.
- **`gh` limits.** REST allows 5,000 requests an hour and GraphQL 5,000 points,
  shared with the user's own `gh` and every agent.
  - While waiting, the queue reads the current PR every 20 s (GraphQL, about
    1 point), its checks by commit every 20 s (1 or 2 REST requests) and the
    current run every 30 s (REST). That is about 200 points and 500 requests an
    hour, plus the board's reads (section 6).
  - Before Start, Nirux reads `gh api rate_limit`, which costs nothing, and
    refuses below 500 remaining in either pool.
  - When the primary limit is hit, the queue pauses until the reset time
    `rate_limit` gives. `gh`'s high-level commands don't expose `retry-after`.
  - A secondary limit (too many requests too fast) doesn't show in
    `rate_limit`: the queue waits at least 60 s, with exponential back-off.
  - The board shows the pause, and Stop still works.
- **Transient errors.** Read calls retry with back-off for up to 5 minutes,
  then stop. Mutating calls are never resent (section 3.5).
- **`gh` missing or signed out:** the queue refuses to start and says so
  (`gh auth status`).

## 5. Config per project

One file per project, `<state dir>/projects/<id>/board.json`, next to the brief
and the journal:

```json
{
  "schemaVersion": 1,
  "repository": "xikimay/nirux",
  "baseBranch": "main",
  "requiredChecks": ["test"],
  "postMergeWorkflow": "nightly.yml",
  "mergeMethod": "merge",
  "checksTimeoutMinutes": 30,
  "postMergeTimeoutMinutes": 30
}
```

| Key | Default | Notes |
| --- | --- | --- |
| `repository` | Where the project's pull requests live (gh's base repository, `GitHubBaseRemote`), when its workspaces share one | Asked for otherwise |
| `baseBranch` | The repository's default branch, as the local checkout knows it | Asked for otherwise |
| `requiredChecks` | `["test"]` | Check run names, or `Workflow / job`. A name missing on the PR fails closed |
| `postMergeWorkflow` | None: must be set | A workflow file, or `"none"` to merge the next PR right after a merge |
| `mergeMethod` | `merge` | `merge` or `squash`, among the methods the repository allows. Not `rebase`: its last commit's first parent isn't the base tip, so step 4's check can't hold |
| timeouts | 30 min | `checksTimeoutMinutes`, `postMergeTimeoutMinutes`: 1 to 240 |

- **Why not `projects.json`:** `ProjectStore` treats a file with unknown keys as
  read-only. A `board` key there would stop an older nightly from deleting
  spaces after a rollback. A separate file leaves `projects.json`, and
  rollbacks, as they are.
- The file follows `ProjectStore`'s rules (`BoardConfigStore`):
  - lenient decoding: a missing key gets its default, and invalid values are
    kept as read, so a rewrite loses nothing;
  - a file this build can't write back as it found it is read but never
    written: a newer `schemaVersion`, keys it doesn't know, or a merge method
    other than `merge` and `squash` (`rebase` included). The merge queue
    refuses to start with such a file, since the settings it doesn't know
    would be ignored (decided with the user on 2026-09-27). Rebase, for
    instance, is shown as it is, read-only, and never runs as `merge`;
  - an unreadable file is copied aside (`board.corrupt.<time>-<random>.json`)
    when Save replaces it, not when it is read, so opening the form doesn't
    pile up copies. If the copy fails, the file stays as it is;
  - anything but a regular file (a folder, a link) or a file over 1 MB is
    neither read nor replaced;
  - Save refuses values `BoardConfig.problems` rejects, and a file another
    Nirux saved since the form read it;
  - writes are atomic, and the file is 0600. Deleting the space leaves it, like
    the brief.
- **The queue starts only** when the file is writable and complete: a
  repository, a base branch, at least one required check, timeouts in range,
  and a post-merge workflow chosen, a file or `"none"`. B2 and B3 read
  `BoardConfigStore(spaceID:).load().view(for: slot).queueSettings` (the
  repository's place in the file, section 5.1), which is nil otherwise
  (`queueStartProblems` says why). Every value in it is set; a nil
  `postMergeWorkflow` there means None.
  - GitHub ignores case in `owner/name`: compare
    `QueueSettings.gitHubRepository`, for "one queue per repository" and a
    PR's head repository.
  - `gh --repo owner/name` follows `GH_HOST`, which a terminal may set: pass
    `github.com/owner/name`.
  - A base branch may hold `#` or `%`: percent-encode it in REST paths.
- `BoardConfigStore.didSaveNotification` announces each save, with the
  space's id, for the board to reload.
- **Editing:** "Board Settings…" in the project's menu (B4), a small form,
  now Space Settings' Board tab (spaces.md, S8). B1 adds it to the board
  header, and opens it the first time a board lacks a repository.
  - Fields show the saved values, else values read from the local checkouts,
    never from the network: the repository every workspace in a repository
    has its pull requests in (gh's base repository, github.com only,
    spelled as its remote spells it), and the branch its remote's `HEAD`
    points to, if that branch is there. A saved repository finds its
    checkout through any of its github.com remotes. A pasted
    github.com URL is saved as `owner/name`. Nothing is written before Save.
  - The post-merge workflow is never preselected. The form lists the
    `.github/workflows/*.yml|yaml` files of the base branch as that
    repository's main checkout last fetched it (else of the checkout's own
    files), None, and Other file… for a name typed by hand.
  - Required checks go one per line: matrix job names hold commas.
  - A read-only file is shown as it is, without suggestions, and Save is
    disabled.

### 5.1 One config per repository (S12)

A space with several repository anchors keeps one config per anchor, in
schema 2:

```json
{
  "schemaVersion": 2,
  "repositories": [
    { "commonDir": "/Users/me/Code/front/.git", "repository": "acme/front", "baseBranch": "main", … },
    { "commonDir": "/Users/me/Code/back/.git", "repository": "acme/back", "baseBranch": "main", … }
  ]
}
```

- Each entry holds schema 1's keys (but `schemaVersion`) and the anchor's
  common git dir (`BoardSections`). An entry without one is a space's config
  from before it had repository anchors.
- **Migration** (with the user): schema 1's one config goes to the anchor a
  remote of which names its repository, else to the default repository
  anchor; only anchors without a config of their own take it.
- **Schema 1 stays** while the file holds one config, the default
  repository's, that rule places back there, so an older Nirux, which reads
  schema 1 as the default repository's (S7), keeps using it. A second
  config, or one for another repository, writes schema 2, which an older
  build reads read-only (newer schema): it neither rewrites it nor starts a
  queue.
- Schema 1's config goes to no other anchor once the anchor whose remote
  names it has a config of its own. Save refuses two repositories with one
  GitHub repository (their queue would be one), and refuses while git can't
  read the remotes of an anchor schema 1's config may belong to.
- The rules above hold for each entry: unknown keys in one, or an unsupported
  merge method, make the file read-only; an entry that isn't an object, a
  `commonDir` that isn't an absolute path, or two entries for one anchor make
  it unreadable. Save checks only the config it changes: the others stay as
  read. A removed anchor's own config stays in the file, and comes back with
  it.
- **Board Settings** (with the user): a Repository pop-up above the form picks
  the repository edited, the default one first; each form suggests from that
  repository's checkout. Leaving one with values typed and not saved asks to
  save them, or not.
- **New tasks** and Mission worktrees start from their repository's base
  branch; a repository the board doesn't set up starts from its origin's
  default branch.

## 6. Data

What exists:

- `PRDetect` runs one `gh pr list --head <branch>` per workspace (a second one,
  with `--state all`, when none is open). It accepts a PR whose head repository
  is the branch's push remote, a fork included.
- #31 made git and PR refreshes event-driven. PR refreshes run every 30 s
  (checks pending) or 2 min for the focused workspace, 2 or 10 min in the
  background, and never for inactive workspaces.
- `WorktreeCleanup.worktreeListing` reads `git worktree list --porcelain -z`.
  `GitWorktree.list` keeps bare entries, so the board extends the former with
  branch, HEAD, bare and prunable.
- Agent state is in process (`AgentStatusMachine`, hooks).

What the board adds:

- **One batched call per repository:** `gh pr list --repo <owner/name>
  --state open --limit 100 --json number,state,headRefName,headRefOid,
  headRepositoryOwner,headRepository,baseRefName,baseRefOid,isDraft,mergeable,
  statusCheckRollup,url,title`. It costs about 2 GraphQL points (measured with
  `rateLimit(dryRun: true)` on 2026-09-27). The merged pull requests, with
  their `title` and `mergedAt`, are read every 10 minutes, and as soon as a
  pull request leaves the open list: one GraphQL query through `gh api
  graphql`, for two lists of 100 (1 GraphQL point, about 80 kB; 0.8 to 1.3 s
  on this repository, 4 to 6 s on the largest public ones, where `gh pr list`
  took 3 to 4; measured on 2026-11-12).
  - Those opened last, as `gh pr list --state merged` lists them.
  - Those updated last, a merge being an update: a pull request that waited
    a week is read when it merges, though it is behind every one opened
    since. GitHub's lists have no order by merge date (creation, update or
    comments only), and a search by `merged:` reads another index, which
    lags behind the lists.
  - A comment, a review, a label, a lock or a deleted branch updates an old
    merged pull request too: it then takes a place among those updated last,
    and a burst of them (a purge of old branches) can fill that list. The
    first list is untouched: what the board read before is still read.
  - Both lists come in one answer. When the query fails, or answers without
    one of its lists, the board asks `gh pr list --state merged --limit 100`
    as it did before: the merged read is never less than the list opened
    last, and a failure reads as the open pull requests' does. Not when gh
    is missing or signed out, which fails every call. An answer that can't
    be read never counts as an empty list: the list read before stays.

  The merged pull requests only say something of what is still at them: a
  worktree at one's head reads "merged, clean up"; and an open pull request
  based on the branch of one of the 30 opened last is a stack on a merged base
  ([stacked pull requests](pr-stacks.md)).
- **Its one change:** Retarget, `PATCH pulls/{n}` with a new base, on one
  click ([stacked pull requests](pr-stacks.md)).
- **Cadence:** every 60 s while the board is on screen, 30 s while a row has
  pending checks, nothing while it is hidden. The sidebar's `PRDetect` keeps
  running as today. Refresh reads now. A Lead's `queue_merge` reads the open
  pull requests now, shown or not, when the last read no longer stands (two
  intervals, as the board counts a read current), failed, or lacks a number
  it asks for, and answers once a read started since has landed: a Lead works
  while nobody looks at the board. An incomplete list (capped, a row
  unreadable) refuses nothing: the queue's preflight reads each pull request.
- **The last post-merge run:** `gh run list --repo <owner/name>
  --workflow <file> --branch <base> --event push --limit 1` (REST), every 5
  minutes on screen, and at each queue step.
- **Worktrees:** `git worktree list` when the board opens, on Refresh, and every
  60 s on screen. It is local and cheap. It runs again at the next refresh when
  a project workspace opens in a folder not listed yet, or a listed worktree's
  folder is gone (cleaned up).
- **Cache:** in memory, in the board, for its repository, dropped when the
  board closes or changes project or repository. A
  running queue makes its own reads.
- Later: feed `PRDetect` from the batch, so the sidebar and the board make one
  call. That changes #31's code paths, so it waits.

## 7. Tests

- **The engine is pure.** Table tests cover every transition:
  - the happy path, with and without an update;
  - a head that changed since confirmation, and a head moved by the queue's own
    update;
  - `mergeable: UNKNOWN` then MERGEABLE, and then CONFLICTING;
  - each 422 cause of `update-branch`, and a new head that isn't the update
    (another committer, or unexpected parents);
  - a PR already set to auto-merge or in GitHub's merge queue;
  - a stale green check on the old head, a flaky check rerun once (waiting for
    the new run id, which replaces the failure), then a second failure;
  - a head or base change at merge, a merge that timed out but happened,
    auto-merge enabled instead of a merge, a merge commit on an untested base;
  - the post-merge run: success, failure, failure after `main` moved,
    cancelled by a push, cancelled by a dispatch, not found, timeout;
  - a busy agent that goes idle in time, and one that doesn't; an open dialog in
    a focused column;
  - an unfinished post-merge run before a merge, a base with GitHub's merge
    queue, a lock held by another process;
  - Stop in every state, a rate-limit pause, a restart.
- **A fake `GitHubClient`** returns scripted answers and records calls. A
  test fails if any recorded call is forbidden: `--admin`, `--delete-branch`,
  `--rebase`, `--auto` or `--disable-auto` outside `gh pr merge`, or a merge
  (auto or not) or branch update without its SHA.
  Another checks that dev builds get the dry-run client.
- **Parsers** are tested on fixtures of real `gh` output, anonymized: `pr list`,
  check runs, `run list`, `compare`, `update-branch` errors.
- **No network and no `gh` in tests.** GitHub runners have `gh` installed, so
  the client is injected into `NiruxShellView`, and tests never build the real
  one. No fixed sleeps: the clock is injected. The journal and the queue state
  go to a temporary `NIRUX_STATE_DIR`.
- **A flow test drives the real driver** with a fake client that answers on a
  background queue, like `WorktreeCleanupPanelFlowTests`. The #48 crash came
  from exactly that path: a closure written in `@MainActor` code called back off
  the main thread, which CI's Swift 6.1 traps.
- **UI:** the board column, the confirmation sheet and Stop open in a window
  like the other panel tests, with `@MainActor`, clicks through `hitTest` and
  `mouseDown`, and `isReleasedWhenClosed = false`. Today's confirmations use
  `NSAlert.runModal`, so the sheet gets a path tests can drive without a modal
  loop.

## 8. Plan

In delivery order:

| Order | PR | Depends on | Content |
| --- | --- | --- | --- |
| 1 | B4: config | #45 | `board.json` model and storage, Board Settings form |
| 2 | B1: read-only board | B4 | Column type, rows, batched PR fetch, last post-merge run, Focus, Open, Clean Up by path, Resume (once stuck-agent detection lands) |
| 3 | B2: queue engine | B4, B1's data types | State machine, `GitHubClient` (real and dry-run), driver, `MergeQueueController`, journal. No UI |
| 4 | Nightly retention (CI) | none | Keep the dated nightlies of the last 7 days, and at least 20. Shipped |
| 5 | B3a: queue UI | B2, retention | Add to Queue, confirmation sheet, Start and Stop, status bar item, quit confirmation, keep-awake input |
| 6 | B3b: journal and conflicts | B3a | Journal view, Ask Agent to Resolve |

- **Config first:** B1 needs the repository, the required checks and the
  post-merge workflow, and the queue must never run with a guessed workflow.
- **Retention before B3:** `nightly.yml` kept only the last 20 dated releases.
  On 2026-09-27 it published 34, so a busy day left about 12 hours to roll
  back, and a queue publishes several nightlies in a row. It now keeps a week.
- B2 can start in parallel with B1 if it defines its own PR type.
- B3's keep-awake input needed `feat/keep-awake` (#57), which shipped first.
- **Session history** (Projects, section 6): the ledger and the resume plan
  shipped without UI; they become a "Recent sessions" section of the board,
  after B3.
- **Later:** launching a worktree workspace with a handover from the board. The
  worktree skill does it today from an agent.
- Projects' plan rows 8 (Project view) and 9 (Finish) are replaced by this plan
  and #46.

## Sources

Checked on 2026-09-27 with `gh` 2.100.0.

- [GitHub REST: update a pull request branch][update-branch]
- [GitHub Actions: re-running workflows and jobs][rerun]
- [GitHub REST: rate limits][rate-limits]
- `gh pr merge --help` (`--match-head-commit`, auto-merge on merge-queue
  bases), `gh run list --help` (`--commit`, `--event`), `gh run rerun --help`
  (`--failed`)
- `gh api repos/xikimay/nirux` (auto-merge off, merge commits allowed) and
  `gh api repos/xikimay/nirux/branches/main/protection` (not protected)
- `.github/workflows/nightly.yml` (concurrency, stale-commit guard,
  `KEEP_DATED_RELEASES`) and `.github/workflows/tests.yml`
- Section 3.9, checked on 2026-12-13 with git 2.54.0: [pull request merges,
  indirect merges][indirect-merges], [Optimizing CI for stacked pull
  requests][stacks-ci], `git merge-tree --help`, `git push --help`
  (`--force-with-lease`, `--porcelain`)

[update-branch]: https://docs.github.com/en/rest/pulls/pulls#update-a-pull-request-branch
[rerun]: https://docs.github.com/en/actions/managing-workflow-runs-and-deployments/managing-workflow-runs/re-running-workflows-and-jobs
[rate-limits]: https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api
[indirect-merges]: https://docs.github.com/en/pull-requests/reference/pull-request-merges#indirect-merges
[stacks-ci]: https://docs.github.com/en/pull-requests/how-tos/merge-and-close-pull-requests/optimizing-ci-for-stacked-pull-requests
