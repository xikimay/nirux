# Pull requests

Nirux follows the pull request of each workspace's branch and shows its state in the sidebar. It reads GitHub through the GitHub CLI: `gh` must be installed with Homebrew (`/opt/homebrew/bin/gh` or `/usr/local/bin/gh`) and signed in. **Getting Started** (⌘P › Show Getting Started) does both.

## The pull request line

A workspace whose branch has an open pull request says so in its row: `Checks passed · #39`, `Checks failed · #39`, `Ready to merge · #39`. Where the Board's merge queue offers trains (merge method `merge`), a pull request behind its base is `Ready to merge` too: the train merges the base into it. Once the pull request is merged, the row reads `Merged · #39`, and offers **Clean up** under the pointer when its worktree can be removed (see [Cleaning up merged worktrees](spaces-and-tasks.md#cleaning-up-merged-worktrees)).

Point at a row whose checks failed for **See check**, which opens the failed one. The selected row also has a PR link and, while the pull request is open and has checks, a CI link. Each opens in a browser column of the same workspace. CI opens the failed check, else the pull request's Checks tab.

## CI failures

When the checks of a workspace's open pull request fail, its row reads `Checks failed · #N`, in red, once no agent there is working. Only the latest run of each check counts. While Nirux is in the background, it also sends a notification that names the checks that newly failed.

The row's menu and the notification offer two actions:

- **Ask Agent Why CI Failed** asks the workspace's agent to run `gh run view <id> --repo <repository> --log-failed` and say why the run failed.
- **Rerun Failed CI Jobs…** runs `gh run rerun <id> --repo <repository> --failed` once you confirm.

Both act only on GitHub Actions runs of the pull request's own repository.

The agents Nirux starts can read this themselves with the `ci_status` tool: where the pull request's checks stand (failed, cancelled, running, queued with no runner yet, passed) and, once a failed GitHub Actions run of its repository is over, the failing tests and errors its log names, or why a job ran no step. With `wait`, an agent whose checks are still pending doesn't stay awake for them: it ends its turn, and Nirux types one line into its prompt when they end, passed or failed. Claude Code, Codex and Antigravity can be told so, a space's Lead included, also about a merge train's own pull request. When Nirux can't tell an agent, the call says why at once. Outside Nirux's terminals, or while Nirux doesn't answer, the call itself waits, for up to nine minutes. `ci_status` only reads, through the same `gh`, and asks no model.

An agent can ask the same of another pull request, with `pull_request`, its url or its number, and of any GitHub Actions run, a nightly or a workflow it started, with `run`, the run's url or its id. `gh` reads with your account, so by url Nirux opens only repositories that a folder of the agent's space has as a remote. A run that GitHub cancelled, or found no runner for, is told 3 minutes after it ended: when it runs again before that, Nirux waits for the new attempt. While a merge queue has the agent's pull request, the line waits for the queue.

Adding a label can start a separate Actions run that skips every job. When that run would hide a check on the same commit, `ci_status` shows both run IDs and keeps waiting if the check is still running. A skip in a run that did work still replaces the earlier result.

### Failures that look flaky

A failure looks flaky when a job never ran, a dependency download failed, the failing tests passed on a rerun before, or the failing tests have nothing to do with the pull request. The row then reads `Checks failed · #N · likely flaky`, and the menu and the notification say why and offer the rerun first. Nirux leaves the rerun to you.

Nirux judges from the failed log. When tests fail that the pull request doesn't touch, it asks Claude Sonnet, on a Claude subscription only, and only for a workspace whose Claude Code runs on that account. Only XCTest and Swift build logs are supported. **Settings › Notifications** turns this off.

## Review badges

The selected workspace's row shows which review passes ran in its Claude Code sessions, typed by you or started by Claude: the slash commands `/code-review`, `/premortem` and `/code-style-review`, and an adversarial review, as `CR ✓  PM ↻  CS ·  ADV ·`.

| Mark | Meaning |
| --- | --- |
| green check | run on the current commit |
| grey arrow | run on an earlier commit |
| dot | not run |

Nirux keeps the pass's name, never the prompt.

## Review feedback

For an open pull request, Nirux counts the feedback nobody has dealt with yet: unresolved review threads, and comments newer than both the head commit and your last reply. Only people with a role on the repository (owner, member, collaborator) and apps installed there count.

The selected row shows the counts, people and bots apart. A click on them lists up to ten items, each opening on GitHub. Below them, **Address** types a prompt into the workspace's Claude Code session that starts with `/receiving-code-review` and names every item.

## Automatic follow-up

**Space Settings › Defaults › Follow up on pull requests** is on by default; only turning it off in a space stops it. From the first launch that follows a pull request, or from switching it on, feedback posted before is left to you; checks still red count. While it's on, Nirux keeps the pull requests of the space's tasks mergeable while their Claude Code sits idle. It types the prompt each one needs, in this order:

- a conflict with the base: merge `<remote>/<base>`, resolve the conflicts, run the checks, push. Never a rebase.
- a failed check (FAILURE or TIMED_OUT in the pull request's own Actions runs, not a likely flake), 2 minutes after it failed: find why, fix it, push, or say the branch didn't cause it.
- new review feedback (review threads, and what people write besides an approval), 3 minutes after the last item: the Address prompt for the new items.

It waits while the agent works, asks you something, has text in its prompt, or a Mission message waits for it; while you're on its terminal; while the checkout has uncommitted changes to tracked files (untracked files don't count) or isn't at the pull request's head; and while a merge queue holds the pull request or auto-merge is on. A review thread whose last comment is yours waits on its reviewer. One round runs at a time across tasks; the row reads `Auto follow-up 1/3 · failed checks` meanwhile.

The row reads `Needs you · …` in amber with the reason when a fourth round would be due, when a round pushed nothing while its problem is still there, or when the checkout still isn't at the pull request's head 10 minutes after a round. No round goes until the pull request's head moves or the problem goes away; a prompt into the agent, or **Dismiss Follow-Up Notice** in the row's menu, clears the amber line. Your own **Address** or **Ask Agent Why CI Failed** takes that feedback or failure out of its hands. Tasks only: never the main checkout or the Lead. A Claude Code resumed after a relaunch takes no round until it has taken a prompt, as with Mission messages. Its decisions go to the `followUp` log category.

## Branch Review

`Review Branch`, in the command palette or a workspace's menu, opens a Branch Review column next to the agent: the whole branch on one page. It reads the branch checked out in the workspace's folder, from where it left the base branch to the working tree, uncommitted changes included, and writes nothing to the repository. The page shows:

- the pull request's description, the handover file and the commits, each labeled with its source;
- risk signals from fixed rules (persistence, security, concurrency, launch, CI, side effects, dependencies), and how the tests compare with the code;
- the files grouped by path, with lockfiles, generated files, pure renames, whitespace-only changes and binary files folded.

A row opens into its diff. The column follows its worktree, and reads the branch again a moment after the agent stops writing. A new commit waits behind a **Reload** banner, so the page doesn't change while you read it.

From the column’s **⋯** menu, choose **Attach Report…** to import a JUnit XML file up to 2 MB. Under **Verification receipts**, **JUnit import** shows the report’s counts, result and import time. A report with every test skipped shows **Skipped**. An empty report shows **Unknown**. **Passed** can describe a suite total, so check the individual case before relying on it. Failures and errors take precedence.

An XML file alone cannot establish which checkout ran the tests. Its revision stays **Unverified** even when you attach it again. Attaching identical bytes to the same review updates one receipt, even under a different filename.

From an isolated test browser’s **Screenshot Saved** or **Browser Diagnostics** sheet, choose **Attach to Branch Review** to attach that workspace’s capture as a **Local browser** receipt with its URL, timestamp, error counts, and a safe preview/reveal action. **Current** means the commit and working tree match the snapshot shown when you attached the capture. A later commit or local edit makes the receipt **Stale**.

### Explain

**Explain** asks Claude Code, on your Claude account, to read the branch and a read-only copy of its files, with secrets and instruction files left out. The model and effort are set in **Settings › Agents › Branch Review**.

- The first time in a space, an alert says what is sent, with which model and under which account. It asks again when the account changes, and every time for an account billed per call.
- Claude's overview shows above the author's own description of the change. Below that description, **Checked by Claude** lists the claims in it that the code doesn't fully match, then Claude's questions for the author. Files are regrouped by intent, and each gets a sentence.
- In an open diff, Claude's notes sit under the hunks they explain. **Mark wrong** flags a note, and the page's bar shows how often notes were marked wrong.
- The next Explain sends only the files changed since and those not explained yet. **Explain All Again** sends every file.
- The same bar shows the day's runs on the branch, their tokens and what they would cost at API prices.

One Explain runs at a time in the whole app, and **Cancel** stops it. Explain is disabled, with the reason, when no `claude` 2.1.284 or later is found or it isn't logged in.

## The Board

`Ctrl+Cmd+B`, or `Open Board` in the command palette, opens the Board of the current space, once its Lead and team are on (Space Settings › Lead): a section per repository, one line per task. A repository that isn't one of the space's (Space Settings) but holds one of its workspaces has a read-only section: its tasks there and their pull requests, without a merge queue.

- Each line shows the task's state, a rail of four stations (Code, Reviews, Checks, Merge), a phrase saying what the task waits for, its pull request and a time. A sub-task sits under its task; a stack of pull requests shares a numbered rail.
- A click on a line opens the task. A right click shows its menu: Open Pull Request, Add to Queue, Retarget, Resume, Clean Up…, Open.
- With Full Keyboard Access on (System Settings › Keyboard), Tab moves from line to line; Space or Return opens the task, Control-Return shows its menu.
- Pull requests without a task and other worktrees are folded at the end of each repository, then the pull requests merged today.
- The switch at the top orders the lines as the sidebar does, or by progress.
- The Board belongs to its workspace's space: move that workspace to another space and the Board follows. A space has one Board: if it has its own already, the moved one closes and that one comes forward. While the space's merge queue runs, the workspace of its Board stays where it is.
- A repository's header shows its last post-merge run, or what went wrong reading it, and its merge queue: Start… and Stop. Once a queue has run, Journal… shows its stop cause and recent steps. Open on GitHub takes you to the relevant run or pull request. Copy includes the status and entries, and labels a dry run.

From the Board you can queue pull requests to merge one at a time: a click on a line's Merge station adds its pull request to the queue, a second one takes it back. Nothing merges without your confirmation, unless you allow [the Lead](spaces-and-tasks.md#the-lead) or [tasks](spaces-and-tasks.md#a-task-queues-its-own-pull-request) to queue. The queue reruns a failed required check once, then stops at the first problem. The Train cadence lands the batch in one CI run: git merges the pull requests on your Mac, in a repository of Nirux's own (your checkouts and settings aren't touched), and pushes them as one new branch. A pull request git can't merge with the others leaves the train, named with the files in conflict, and comes first in the next one; one built on another open pull request rides only with it. While a train runs, a Merge station still adds a pull request to the list, and the repository's menu confirms what waits there for the next train (Add to the Next Train…): the train that runs isn't changed. One whose head moves while it waits leaves that train, and the others ride. When that run fails, the batch rides again in two halves, one train at a time, until the pull request that breaks it is alone, and the queue stops on it once the others landed. Its rules are written down in the design record [Project Board](design/project-board.md).

### Fill in the merge queue

The queue needs to know a repository, its base branch, the checks to wait for and what checks the base branch after a merge. Type them in **Space Settings › Board**, or ask an agent of the space to fill them in. It reads them on GitHub with your `gh` account:

- the checks GitHub requires on the base branch, else those that passed on each of the last 10 pull requests merged there. A required commit status is left out: the queue waits for check runs only.
- the workflow that runs after a merge is never guessed: the agent gets the list, picks one or `none`, and tells you which.
- what you saved before stays: it only adds what is missing.

This doesn't start the queue.

## What you agreed to

**What You Agreed To…** in the command palette (`Cmd+P`) lists what was done in the current space, the latest first: `Merged #12 Dim the lamp`, `Started “Dim the lamp”`, `Cleaned up “Dim the lamp”`. Under each is what you had said before it: `You agreed 14:02` (and `then wrote to the Lead at 14:05` if you did), `Changed since your yes at 14:02`, `You wrote to the Lead at 14:02`, `You said no at 14:02`, `You started it yourself`, `Allowed by your setting` for a merge you let the Lead or tasks make, or that Nirux found nothing: `No agreement found` for a merge by the queue, `Nirux wasn’t asked` for one made elsewhere (yours on GitHub included), `No word from you in the day before` for a start, `No word from you since the task began` for a cleanup. `Return` opens the agent you answered while it is open, else the task, else the pull request.

Above them is what merges without asking you now: `Allowed now: the Lead starts the merge queue`, until when, and how many merges it let through. `Return` there opens its switch.

Nirux finds a yes when you type it, or click it, as the answer to a question of Claude's that names the pull requests to merge or the tasks to start or clean up (`Shall I start “Dim the lamp”?`). It also finds one when you click Merge on [the Lead's card](spaces-and-tasks.md#the-lead), Start in the merge queue's sheet, or Resume, and when you start or clean up a task yourself. It notes your other messages without their words.

The list only observes: it stops nothing. What Nirux merges without you is up to [your settings](spaces-and-tasks.md#the-lead), and [your no](#saying-no) comes before them. The list starts with the version of Nirux that added it, covers the merges of your GitHub account and the tasks Nirux started or cleaned up, and stays on your Mac. A worktree you add or remove yourself with `git` isn't in it. The rules are in the design record [Agreements](design/agreements.md).

### Taking a yes back

When you agree to a merge, on the card or by typing `yes` to an agent that asks `Shall I merge #12?`, the agent's row says what Nirux understood: `You agreed to merge #12`, with **Undo**. Undo stays until Nirux asks GitHub for the merge, however long that takes. It takes back that yes only: the pull request leaves the merge queue, the others go on, and the agent hears it. A train that already had it is made again without it. Undo doesn't stop an agent that merges with `gh` by itself.

A yes you type also answers the card about the same pull requests, so you don't say it twice. If the card shows something the question didn't say, such as a new commit or a warning, it stays, and nothing merges. A typed `no` works as **Not Now**. Words Nirux doesn't recognise as a plain yes or no change nothing. After Nirux restarts, no receipt shows: Nirux asks you again about what hadn't merged.

### Not being asked for a while

Once you said yes to merges three times in a row, the agent's row offers **Always…**. It opens a card that says what would merge without asking you, and until when. **Allow** lets it for 30 days, with **Undo** on the row for an hour. **Not Now** puts the offer away for 90 days.

Only routine merges count, those with nothing to warn you of. A `no`, an Undo or a Stop starts the count again. In a space with a Lead, it is the Lead that then starts the queue; without one, tasks queue their own pull request.

[What you said no to](#saying-no) is still asked. **Space Settings › Lead** says until when it is on, and turns it off at any time; turned off then on again there, it has no end. When the 30 days are over, Nirux asks you again, a train under way stops before its merge, and your next yes offers **Always…** again, unless you said no to a merge in between.

Before you leave for the night, type `full autonomy` to an agent, alone or in a longer message (`full autonomy until tomorrow, I'm off to bed`). The words allow nothing yet: they open a card already filled in, with what may merge without asking you until 9:00 in the morning. **Allow** gives it, and what was waiting for your click and can go then goes too. In a space with a Lead, tick **Allow without local code review** as well to let through what no local code review has read. A pull request with a warning, or that you said no to, still waits for you.

Back after 15 minutes or more, the sidebar's card **While you were away** says what merged without asking you, with what waits for your click and when full autonomy ended: `3 merged without asking`, `#12, #14, #15`, `1 waits for you`. Click it to open [What You Agreed To…](#what-you-agreed-to), or × to put it away. It tells you once, even when Nirux restarted meanwhile. To hide the card, turn off **Settings › Notifications › Show what happened after 15 minutes away**.

The agent hears what you chose. **Not Now** allows nothing, and the words open the card again when you want it. Nirux knows them in English, French, Spanish, German, Italian and Portuguese, when you type them yourself: pasted, they open nothing. The space needs a [merge queue](#fill-in-the-merge-queue).

### Saying no

A pull request you said no to (**Not Now**, **Undo**, a typed `no`) isn't merged by Nirux until you agree again, even where you let the Lead or tasks merge without asking, and even after new commits. It leaves the queue, the others go on, and the next time an agent queues it you get the card. `don't merge`, typed to the Lead, is a no to every open pull request of the space's repositories; a message at the bottom of the window names them, and says when Nirux couldn't read them all: name the others yourself. `stop merging` isn't one: use the queue's Stop.

Merging without you also ends when you turn its setting off: the queue stops before its next merge, and its train stays open for you to resume from the Board. What you started yourself goes on.
