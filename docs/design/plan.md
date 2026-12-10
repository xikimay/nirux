# Day plan

> The day plan is available in Space Settings › Lead › "Day plan (preview)", off by default.

Status: study approved by the user on 2026-11-27 ("on va tester puis si chiant
on avisera plus tard"): directions 1 (calm rows) and 3 (the Lead island), with
the morning triage in the island. Study page (French):
https://claude.ai/artifact/6XK8A4Gx6SxV4rTD3WD9gP

The user plans the day with the Lead each morning, before any task exists;
then steps turn up inside the first big task, and the plan gets lost. Nirux kept
one "Next" line per task, which the Lead rewrote 634 times on 86 tasks in two
weeks. The plan keeps the whole day instead, as one tree per space, in the
sidebar that exists today.

## Decided

- **One plan per space**, kept by Nirux and read back by a restarted Lead.
- **Features**: labels that group lines; no worktree, no agent. Folded, a
  feature is one line with a small progress ring.
- **Four kinds of lines in a feature**, or outside any: a to-do for the user, a
  line of the Lead's own work, a planned session (its pale "Planned · Start"
  row lights up in place when it starts in a feature; outside any, its task
  lists first, with the tasks in no feature), a running session.
- **Steps** under a line, for its agent or for the user. A step for the user
  stops the agent: the row turns amber. A step that grows becomes a sub-task,
  in its place.
- **Nothing moves by itself.** An addition goes at the end of its place, so
  never above a session's current step. Only the user reorders.
- **Nothing is deleted by itself.** A checked line stays until the next
  morning, then shows under "Done Yesterday".
- **Each line says where it comes from**: who added it and when, and for the
  Lead's lines the source it read (GitHub, Linear, Slack, Mail, Figma) with a
  link. A line someone else added keeps a blue dot until the user looks at it.
- **A planned session can wait**: for the user's go, a merge (the existing
  `MergeWait`), or a checked line.
- **Morning triage in the island**: the Lead reads the sources with its own
  connectors and proposes lines, grouped by feature, each with its source and
  why. The user adds, starts or drops each in one click, or tells the Lead.
  Nirux adds no integration.
- **Rules for the Lead go in its tools' descriptions**: its instructions keep
  its goal and the reasons, under Claude Code's cut at 2,048 characters.

## The model

`Plan` (NiruxCore, `Plan.swift`, `Plan+Changes.swift`) is a tree of
`Plan.Line`: `feature`, `todo`, `lead`, `session`, `step`. A feature sits
at the top; to-dos, Lead lines and sessions at the top or in a feature; steps
and sessions under a to-do, a Lead line or a session. A session line without a
workspace is planned; `link` turns a to-do, a Lead line, a step or a planned
session into a task's line, in its place, with its steps. Each workspace has
at most one line.

Who may change what (`TaskThread.Author`):

| | Add | Check | Start (`link`) | Move, remove | Propose | Take, drop |
| --- | --- | --- | --- | --- | --- | --- |
| User | anything | anything | yes | yes | | yes |
| Lead, Nirux | anything, at the end | anything | yes | | Lead | Lead |
| A task's agent | steps under a session | its agent's steps | | | | |

An agent's tool reaches its own session's line only. A refused change throws a
`Plan.Refusal` whose text the tools can pass on, and leaves the plan as it
was. `released` lists the planned sessions whose awaited line is checked;
removing that line hands them back to the user's go.

## Store and tools

`Plan.Store` keeps a space's plan in `plan.json` beside its brief, written by
the app only, 0600 and atomically. A file it can't take as a plan (not one it
decodes, a newer `schemaVersion`, too large, unreadable just now) is never
replaced: changes are refused with the reason, reads still answer. A change
that would make the file larger than a load reads (1 MB) is refused too ("the
plan is full"), so the file on disk is always one Nirux reads back.

The tools are listed only where the space's day plan is on
(`SpaceDefaults.dayPlan`, off by default, no switch shown until the sidebar
shows the plan); the app refuses them elsewhere. Their rules live in their
descriptions.

- The Lead: `read_plan` (every line with its id, then its proposals),
  `add_to_plan` (a to-do, a Lead line, a session, planned or a task's, or a
  step; into a feature by name, under a line, or for a task; with `propose`,
  into the triage, with source, link and why), `check_plan_line`, `sort_proposals` (takes or drops proposals
  on the user's word). `read_plan`'s description sends it round the running tasks and its connectors when the
  user plans the day with it.
- A task's agent: `task_steps`, its own steps only: add at the end, check
  its own, read them back. Its first step makes its task's line at the end
  of the plan.

## In the sidebar

While the space's day plan is on, the sidebar has one list under "Tasks". First
the tasks in no feature, in their own order: the plan doesn't hold them, or holds
them outside any feature, the lines under such a task's line listed under its
row. A task started from the New sheet while a feature's
task is on screen (a sub-task's parent for it) goes at that feature's end; one
started elsewhere waits there, in view, until it goes into one. On screen, its
card offers "In no feature · Move to…": a menu of the features, the one picked
taking it at its end and opening. Then the plan in its own order: each feature
(a fold row, then its tasks' rows, nested as sub-tasks are, its to-dos, its Lead
lines ("Lead") and its planned sessions), and outside any feature the to-dos and
planned sessions, each in its line's place, a line under another after it. A
planned session that starts lights up where it was planned in a feature; outside
any, its task lists with the tasks in no feature. The Lead's lines outside any feature sit under its row,
indented, or keep their place in the plan while the space has no Lead; kept
agents' rows sit under the Lead's, above the list. A task with a line leaves its
own place. The switch's tools reach an agent at its next start.

One feature is open at a time: the one holding the task on screen (a sub-task's
parent for it), or the one the user opened or folded while that task was on
screen; another task coming on screen gives the list back to its own feature.
A feature has a dot for each of its lines at any depth, steps aside, a task's
sub-tasks each one of their own: green while its agent works, amber while it
waits for the user, red when it broke, violet once done (a checked line, a task
whose pull request merged or that closed), grey at rest (an archived task that
didn't merge too), a ring for a to-do, a Lead line or a planned session not
checked. Folded, it draws them (past ten, "+N") and keeps listing the tasks on
screen or with an amber or red dot, with their sub-tasks; open, its ring and
"done/all" count the same dots. Its tooltip and VoiceOver count them. A feature
deleted while it was the user's pick gives the list back to the on-screen
task's.

The user writes in the plan from the sidebar. The Tasks header's "+" is a menu:
New Task… (⌘N), New To-Do, New Feature (without the plan, New Task… at once); a feature row's "+",
shown while it is hovered, writes a to-do at its end. A field opens at the end
of the feature, or of the plan (after the Lead's lines there, without a Lead
row): Return adds the line and opens the next, Tab makes
it a step of the nearest row above with a line (the user's under a to-do),
Shift-Tab a to-do again, Escape or an empty Return ends and gives the terminal
its keys back. A click away or another "+" adds what was typed; so do folding
the sidebar and going to another space, into the space it was typed in. A line
Nirux refuses stays in the field, and a passing hint says why; while the field
can't show (the list folded, another space, the plan off), it waits there with
its text. A new feature takes the next to-do; a field whose feature went moves
to the end of the plan. To-dos, Lead lines and planned sessions list their steps
under them: a click on a to-do's box or on one of its steps checks it, or
unchecks it; a click on the user's step in a task's list checks it.

A right-click on a to-do, a Lead line or a step offers Make It a Task…: the
New sheet with its title, detail and open steps, as a planned session's Start
opens it, and the task started there takes the line's place with its steps
(a to-do's become its agent's): its row shows there in a feature, else with the
tasks in no feature. A checked line takes no task. Delete, there
and on a planned session or a feature, takes the line with what is under it;
when that is more than the line (lines under it, the Lead's proposals there,
sessions waiting for it), it asks first and names them. A task under it keeps
its row: only its line leaves the plan. A line a task is being started from
can't go until the task is open.

A press on a feature, a to-do, a Lead line, a planned session or a task's row
drags it with what is listed under it, and a line shows where it goes: first in
a feature or after one of its lines, or among the plan's own lines (a feature
goes only there); a task goes in a feature or among the tasks in no feature. A
task dropped in a feature takes its line there (one made for it when it has
none); dropped among the tasks in no feature, it takes its place in their order,
and its line leaves the plan, or goes to the plan's end when it holds steps,
lines under it, the Lead's proposals or lines waiting for it. At a feature's end, the pointer's side of its
indent says whether the drop goes in the feature or after it. A folded feature
takes a drop at its end, and opens to show it. A drag let go
over its own row stays; steps don't drag, archived tasks keep their own
reorder, and a press that doesn't drag clicks the task as before, or opens or
folds the feature.

In the list, a task's row is one line, its sub-tasks' too: its mark, its
title, and its time, or its steps' bar in the time's place; VoiceOver reads its
title with its status. It opens as anywhere else while it is on screen, says
something in amber or red, asks the agent that started it, may be going in
circles or has gone quiet, or has something under its line (a button, an offer,
a question).

A task with steps has a bar of one segment per step (done in violet, the
current one green while the agent works, amber when it is the user's), and its
status is its current step (its first open step): "Next" becomes the first open step, "Working" the step worked on, and
a step for the user turns the row amber ("Needs you") until its pull request
merges or closes. Selected, the row lists its steps under its line: "✓ N
done", then each open one, the current one marked; the Lead's next step gives
way to them. Where no bar shows (the command bar, the catch-up card, the hover
preview) a step worked on says "Working · …". A row stopped at the user's step
asks the user as a question does for the sidebar (a fold, the rail, the
archived list keep it); ⌘J and the waiting count stay with agents' questions
and approvals, which they answer in place. The Board doesn't read the steps
yet.

A planned session is a pale line with a dashed ring, its title and Start; while
the line it waits for is unchecked, its tooltip and VoiceOver say "After “…”". Start opens the
New sheet with its title, detail and open steps; the task started there takes the line's
place, so in a feature the row lights up where it was, and outside any it lists
with the tasks in no feature (a task that opens in another space leaves it
planned). The Lead does the same with `start_task`'s `plan_line`;
with `after`, the waiting task's row ("Waits for #418 to merge") takes the
place at once. Checking the line a planned session waits for (or adding one
after a checked line) starts it as `start_task` would, for the space's Lead,
in the default repository: at once while the space starts tasks without
asking, else in the New sheet. Without a Lead it waits for Start. A session
being made, waiting in the New sheet or in a queued proposal, or taken can't
start a second time: Start, the sheet and `start_task` say so. A waiting task
closed before it starts gives its line back, planned.

## The Lead island

While the space plans the day and has a Lead, a glass capsule sits left of the
command bar: ✦, the Lead's first open line, and how many to-dos wait for the
user ("2 to-dos": a feature's "for you" counts its asking tasks too). A press
opens its panel, a second one closes it: "Now · Lead", "Your to-dos" (each with
Done, which checks it as the user and may start what waited for it; the panel
stays and says why Nirux refused a check), "Next" (the Lead's other lines, then the
planned sessions, each saying what it waits for). The panel follows the plan and
goes with the island, or with the space. The Lead's open lines outside any feature leave its row
for the island while the island is in view; they stay in a narrow window (the
island goes to the » menu, where "Lead…" opens the panel under the bar), with
the toolbar hidden and in full screen, where the toolbar hides with the menu
bar. A checked one stays under the row until the morning. The row stays in the
sidebar (the study's mock took the row away too: the user decides later
whether it goes).

What the Lead proposed comes first in the panel ("Proposed by the Lead · N", and "N proposed" on the capsule), by
the feature each goes into, in the order the Lead first proposed into it ("new feature" for one the plan doesn't
have yet). Each says where the Lead read it, a link when it gave one, and why: ✓ adds it at the end of its place, ▶
adds a planned session and opens the New sheet with it, ✕ drops it, Add All adds them all (or none when one can't be
added); a planned session taken after a line already checked starts by itself, as one added after it does. The user can also tell the Lead, which sorts them
with `sort_proposals`.

## Done Yesterday

The day starts at 04:00 local time. On the first refresh of the new day,
checked to-dos and Lead lines appear under a folded “Done Yesterday · N” at
the end of the plan. Unfolding it shows each line with its feature and steps.
A checked line stays in place while a planned session waits for one of its
unchecked steps. Checking the step releases the session as usual.
A session under a completed line keeps its place in the feature or loose list.

The following morning, Nirux writes those lines to the space’s private
`plan-history.jsonl` and keeps them for 30 days. It saves the history before
removing a line from the plan. A proposal or waiting session can still refer
to its original line. The Lead sees yesterday and recent history in
`read_plan`. The daily pass lists yesterday’s completions and open lines
carried over so the Lead can propose what to close. The user decides.

## Finished

The tasks in no feature whose work is over list under a folded “Finished · N” at the end of Tasks: the daily
pass's closable tasks (a pull request merged or closed unmerged, a result sent a day ago), quiet for a day (a
turn, a commit not pushed, a check run, the merge; `DailyPass.finish`), holding no tell and asking the Lead
nothing. A task folds with its sub-tasks and the lines under it, only when all of them are over, and never while
it asks the user, works, runs a program, is marked unread or has a session planned under it, nor while it is on
screen and Finished is folded. A plain checkout folds only after one of its space's Lead's two-way Missions, as in
the daily pass. Work left (commits not pushed, changes not committed, unsaved edits) doesn't hold a task out: its
row says so, and the Finished row counts the tasks that hold some. Commits not pushed count for a task with no
pull request whose result was sent (a merged or closed one's are on GitHub), read again at each pull request read,
none said without a remote or once the branch's upstream is gone; the last count stays until the next lands.
Until its pull request and its commits are read (a launch, a new head), a task keeps its last verdict
(`WorkspaceState.lastFinish`), and its saved merge (`lastMergedAt`) stands for its activity. Next and Previous
task, and the pick after a close, skip the tasks folded under Finished, and reach an unfolded one's at the end of
Tasks; the strip of workspaces stacks them there too. Organize › Keep in Tasks, on a row under Finished, takes one back
(`WorkspaceState.keptInTasksAt`), and the daily pass stops listing it, until it moves again. Another space folds
the list again. The row’s Close…, the command palette and the Workspaces menu open the same preview. Tasks are
grouped by finish reason. Each row says what the task still holds, including commits made after a pull request closed.
Only tasks with no work left start checked. A disabled row explains what keeps it open, including unsaved edits,
terminal drafts or jobs, browser state, a conversation Nirux cannot resume, or a refusal from the Lead’s close checks.
Confirmation verifies the pull request for each selected task’s own checkout, reads the changed files, and checks
that HEAD still matches. If GitHub cannot be reached, the task stays open. An older Mission whose task folder
was never saved stays disabled in the preview. Closing it from its menu or through the Lead keeps its folder and
branch. Batch closes also keep the folder and branch on disk. A followed Mission ends when its child closes. If Nirux
cannot save the Mission completion, the task stays open and the notice explains why.

After confirmation, the banner counts the tasks that actually closed. Undo stays available for one minute while
the user works elsewhere in the window. Confirming another batch replaces the offer. If a folder is gone or has
switched branches, Undo names the task that stayed closed and explains why. The other tasks return to their
sidebar positions. The current task stays on screen. Terminals reopen in their own directories, and agents
resume their conversations by ID. If a saved Claude transcript or Codex session file disappears, Undo opens a fresh terminal and explains why.
Other agents handle their own resume errors. Each restored task’s thread reopens for new activity. Mission completions stay in the ledger.

## Pull requests

1. The model (lane 1).
2. The per-space store; Lead tools to write and propose lines, with source
   and link; a session tool to add and check its steps (lane 2).
3. Feature folders in the sidebar. 4. Calm rows with steps. 5. Planned
   sessions. 6. The Lead island. 7. Triage in the island. (Lane 3: the user
   sees renders before they land.)
8. Editing: +, Return, Tab, drag, check, Make It a Task (lane 2).
9. Done Yesterday and the daily pass (lane 2).

UI that isn't usable yet stays behind one setting, off by default.
