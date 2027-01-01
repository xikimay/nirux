# Product

Open **Product** in the sidebar, choose **Space → Product** (⌃⌘P), or run **Open Product** from the palette. Each space starts with an empty register. A title is enough to start a brief.

## Working through the list

| Key | Action |
| --- | --- |
| N | Create a task |
| / | Search the reference, title, brief, criteria or Linear link |
| ↑ ↓ | Choose a task |
| P | Cycle its priority |
| S | Switch between stage and priority order |
| A | Add to Today when the [day plan](plan.md) is enabled |
| D | Open the New Task sheet with the brief |
| T | Open the displayed terminal |
| V | Review prerequisites, verify, confirm delivery or read the history |
| Esc | Leave the inspector in a compact window or close Product |

**Today** appends a single line to the plan. Starting from that line keeps its position and links the session. Sorting Product leaves the plan in its manual order.

If the plan text differs from the current brief, choose which to use in New Task. Both include the open steps in plan order. If either changes while the sheet is open, you can keep your draft or use the updated text. Review the result and press **Start** again. A delivered or dropped brief can’t start another session from its line.

**Delegate** uses the space’s usual repository and agent choices. A task may have several sessions. **Link…** adds an existing session from this space, including one kept in session history. Both actions work on a Lead proposal without a separate **Take**. The inspector lists the pull requests of its sessions, open or closed. A closed session keeps its title and can show its [saved thread](task-thread.md) when available.

The preview follows the selected task. **Pin** keeps a particular terminal in view while browsing. Drafts belong to individual terminals. Send uses the same agent prompt checks as Address PR Feedback. Use the full terminal for shell commands and ⌃⌘P to return. Selection, search, pins and drafts stay in memory for the current app session.

## From request to delivery

The Lead starts work with a Product reference or creates a brief with the first session. Product groups the list by what happened. A note leaves the stage alone.

| Stage | What puts a task here |
| --- | --- |
| To do | A brief with no work or verification yet. A cancelled proposal, a failed launch or a queued start alone leaves it here. |
| In progress | A session is linked or the last human check failed. |
| To test | The linked pull requests merged with none open, or human checks passed and delivery is still to confirm. |
| Delivered | A person confirmed delivery and recorded its version or destination. |

**Verify…** records what a person observed for a criterion, including the build and device when useful. A failed check goes into the next delegation. **Deliver…** needs every criterion to hold. The user can also require the merge or a nightly. Confirmation records a delivery without publishing a release or changing the Board.

A check applies to the brief and code the person saw. Changing the title, brief, criteria or prerequisites, adding a session, changing a known PR head or merging newer code can ask for another check. Nirux uses GitHub’s merge time when available. If new evidence arrives during verification or confirmation, review the changes and confirm again.

A Mission question handed to the user and an outstanding prerequisite both hold verification. **Drop** removes a task from the stages and releases tasks waiting for it. **Reopen** restores a dropped task with its checks. Reopening a delivered one asks every criterion again.

## What a row says

The row points to the next action, such as **Reply**, **Fix CI**, **To verify** or **Deliver**. Open it for the reason, the linked sessions, and links to the PR, commit and check run when available. A build opens What’s New.

Nirux uses the workspace’s PR while it is open. Once a session closes it follows the PR URLs in the journal and session history. Product reads on opening and Nirux refreshes open tasks about once a minute while the app is active, even with Product closed. If neither source ever recorded the PR, Nirux has no URL to follow. Offline, the last saved evidence remains.

GitHub check runs and commit statuses are read for the PR’s head SHA. A retry replaces the earlier attempt of that job. If a separate workflow run skips every job, Product also shows the result it would hide. After merge, skipped and neutral jobs stay in the details while the row shows the next action. Pending, skipped, neutral, cancelled and failed checks remain distinct from passed checks. A result for an earlier SHA cannot fill a new head. The nightly build number comes from a changelog entry matching both repository and PR number. A merge alone supplies neither a build number nor a delivery confirmation.

For an active task the commit link says **CI not read yet** until GitHub answers. An empty answer shows **No CI reported**. Delivered and dropped tasks keep the recorded result. For a merged head with no checks, Product reads once and retries at five and thirty minutes after merge. Pending, failed or cancelled checks get progressively less frequent updates through eight hours. Reopening Product can also check a blocking result that is at least ten minutes old, even after the eight hours. Product checks closed PRs every ten minutes in case they reopen. A missed window costs one catch-up read. Product saves the last successful read across launches and pauses when GitHub’s quota runs low so the merge queue can keep checking its train.

### Example in a test space

[Before tracking](../images/product-before.png) · [After tracking](../images/product-after.png)

The nine briefs are fictional. P-6 records a verified phone reply and delivery. P-7 awaits verification of session history. P-8 links two closed Lead sessions with a PR numbered 42 in each repository. Only the Mac change appears in the nightly. The Web tests failed. P-9 is waiting for CI.

## Linear

A task can carry the link of a Linear issue. Nothing else is needed, and Product works the same without it.

**Connect…** in the inspector takes a personal API key of that Linear workspace. The **Read** permission is enough to read. It is checked, then kept in this Mac’s Keychain, one per workspace. From then on the inspector shows the issue’s title, state and assignee, read when Product opens and once a minute while Nirux is in front.

- **Linear says, Nirux shows.** An issue done in Linear checks nothing, moves nothing and delivers nothing here.
- The link is followed by the issue’s id, so it holds when the issue changes team and key. Two tasks whose keys name the same issue say so, and the second one isn’t followed.
- Offline, the last reading stays with its time, for the key that read it alone. Once that key is removed, replaced or refused, no space shows what it read, and a new key reads each task again, closed ones once. An issue the key no longer reads is forgotten too. The links stay.
- When Linear asks to wait, Nirux waits that long. A refused key isn’t tried again while Nirux runs.
- **Disconnect…** deletes the key and turns off what Nirux sends, in every space.

**Send its stage…** has Nirux set the status of a team’s linked issues when their tasks change stage. The user chooses the status for In progress, To test and Delivered, or none. It is the only thing Nirux writes in Linear, it needs a key with the **Write** permission, and it is off until the user turns it on, team by team.

- **Linear owns the issue, Nirux owns the stage.** The stage goes to Linear and nothing comes back, so neither can answer the other in a loop. Done is sent once a person confirmed the delivery here.
- Only a stage reached since is sent: turning it on sends nothing.
- Nirux sends one status at a time. After getting the key it reads that issue again by ID. If the status already matches, there’s nothing to send. Nirux leaves unreadable, archived and trashed issues alone.
- If Nirux sees a conflicting status, the inspector offers to **keep** it or **send** the stage. **Linear differs** above the list goes from one conflict to the next. Choosing **send** applies to the status shown. If Nirux sees another conflict, it asks again.
- **A change between the last read and the update can still be overwritten.** Linear’s [`issueUpdate` input](https://github.com/linear/linear/blob/b797096f0d5a3a53c88e6203da9b657542e9d776/packages/sdk/src/schema.graphql#L17700-L17829) has no way to require that the status still matches the last read.
- Offline, or when Linear asks to wait, Nirux checks the latest stage once Linear answers again. If a reply was lost, Nirux checks the issue before trying again. A refusal is shown and not insisted on.
- It happens while Product is open. What both last agreed on is in `linear-sync.json`: without that file, it is off.

## The journal and tools

Each space has its own `ProductRegister`. A `ProductTask` is a journal of dated events with an author. **History** shows them newest first. The same reference in two spaces names different tasks.

| Tool | Who can use it | Purpose |
| --- | --- | --- |
| `read_product` | Lead | List requests or read a brief, its launch keys, session IDs, last saved evidence and notes. |
| `propose_product` | Lead | Propose a brief or edit a proposal before it is taken or work begins. |
| `start_task` | Lead or parent task | The Lead supplies `product` for product work. A subtask inherits its parent’s single open brief. |
| `link_product` | Lead | List existing sessions or link known IDs to a brief. |
| `product_note` | Lead or linked session | Record a decision or what the session learned. The next session gets the latest ten notes in its handover. |

The Lead sees Product tools even when the register is empty. The Lead chooses the keys and reads existing references. A question or independent technical task needs no Product entry. Here are two `start_task` calls, first for a new request and then for an existing proposal.

```json
{
  "description": "Handle replies on the Mac",
  "product": {
    "key": "phone-reply",
    "launch": "phone-reply-mac",
    "title": "Reply from the phone",
    "criteria": ["Both devices receive the reply"]
  }
}
```

```json
{
  "description": "Follow a product request through delivery",
  "product": {"task": "P-9", "launch": "tracking-mac"}
}
```

- Reuse the request key with its original brief or give the existing reference. Use a fresh launch key for an additional session or fix. Retry a lost response with the same arguments and launch key. Conflicting reuse is refused.
- The Lead reserves the workspace ID in the journal before launching. The space’s normal start approval still applies. Nirux attaches the session once the workspace exists and reconciles interrupted launches on restore. A reservation alone creates no active session.
- **Take** remains available to accept a proposal for manual work or planning. Only the user edits active briefs, checks criteria and confirms delivery. Tasks can add notes on their own work. They cannot choose another Product request for a subtask.

### Bringing existing work into Product

Call `link_product` without arguments for the space’s open and archived workspace IDs. For known work, pass e.g. `{"task":"P-8","sessions":["mac-id","web-id"]}`. Nirux rechecks every ID in this space at write time. Repeating the same links adds nothing. Titles and conversation text never select a match.

For uncertain links, add `"suggest":true`. A session already attached to another brief also goes to review. Choose **Link** or **Dismiss** in Product. **Undo links** reverses the most recent association while preserving history and notes. A new PR stays if a remaining session brought it or could have brought it. Changed evidence requires fresh verification. New work, verification or a change to the brief can end that option. After a dismissal or undo, only the user can link those sessions again to that brief.

## Storage

Nirux keeps the journal in the space’s private `product.json` beside its plan. Terminal contents and drafts stay out. `linear.json` caches Linear readings separately. Product tracking never enables Linear or changes the team’s settings.

Schemas 1 (snapshots), 2 (journals) and 3 (Linear) still load. Reading alone writes nothing. The first change needing schema 4 saves the previous file’s bytes in `product.before-tracking.json` before writing launch, session or evidence events. A schema 1 conversion also preserves `product.v1.json`. Older builds refuse an unfamiliar schema. To roll back the file, quit Nirux and replace `product.json` with the saved copy. This loses changes made since the copy.

A file this build can’t read is left alone, with the reason on screen.
