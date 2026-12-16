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

**Delegate** uses the space’s usual repository and agent choices. A task may have several sessions. **Link** adds an existing session from this space. The inspector lists the pull requests of its sessions, open or closed. A closed session keeps its title and can show its [saved thread](task-thread.md) when available.

The preview follows the selected task. **Pin** keeps a particular terminal in view while browsing. Drafts belong to individual terminals. Send uses the same agent prompt checks as Address PR Feedback. Use the full terminal for shell commands and ⌃⌘P to return. Selection, search, pins and drafts stay in memory for the current app session.

## A promise and its proofs

A task is a promise and what proves it kept. Its stage is read from what happened to it, and nobody sets it:

- **Brief**: nothing works on it yet.
- **Build**: a session is linked, or a person checked it and it failed.
- **Proof**: a person checked every criterion, or its sessions’ pull requests merged and none is open.
- **Delivered**: a person confirmed it, with the release or destination.

**Merged is not delivered.** A merge leads to Proof, where the criteria wait for a person. Only a person checks a criterion, and only a person confirms the delivery. Confirming records an existing delivery: it never publishes a release or changes the Board.

A brief holds one or several **delivery criteria**. Each is checked on its own, with what was observed and, when it matters, the build and the device. A failed check goes back to Build and into the next delegation.

A check speaks for what it saw. It is asked again when the title, brief, criteria or prerequisites change, when a session is added, and when newer code merged after it, judged by GitHub’s merge time. A pull request first seen merged at no known time asks nothing again.

A brief can also wait for a fact Nirux reads itself: the **merge** of its sessions’ pull requests or, when they go to the repository of the nightlies, a **nightly** that carries them. The delivery is offered once every criterion holds. If Nirux reads something new while a check or a delivery is being written, it says so and asks to confirm again.

An agent that waits on the user puts its task in **Yours**. A handed-off Mission question also holds the verification until it is answered, and so do prerequisites not delivered yet.

## What a row says

Each row ends with one word, and the inspector with one sentence and since when. Both come from the first of these that fits:

1. an agent waits on the user, or stopped on a failure;
2. an open pull request conflicts, or fails its checks;
3. a session works;
4. the last check failed;
5. an open pull request waits: for its checks, for its merge, for a review;
6. a prerequisite isn’t delivered;
7. the criteria wait for a person, for the merge or for a nightly;
8. nobody works on it.

Agents are read as the sidebar reads them. The pull request of an open session is the one its workspace follows. With no session open, Nirux asks GitHub when Product opens, then once a minute while it is in front. What became of a pull request is noted in the task’s journal. What the agents do is only drawn.

**Drop** takes a task out of the stages with a reason; tasks that waited for it wait no more. **Reopen** brings a dropped task back with its checks. On a delivered one, it asks every criterion again.

## Linear

A task can carry the link of a Linear issue. Nothing else is needed, and Product works the same without it.

**Connect…** in the inspector takes a personal API key of that Linear workspace. The **Read** permission is enough to read. It is checked, then kept in this Mac’s Keychain, one per workspace. From then on the inspector shows the issue’s title, state and assignee, read when Product opens and once a minute while Nirux is in front.

- **Linear says, Nirux shows.** An issue done in Linear checks nothing, moves nothing and delivers nothing here.
- The link is followed by the issue’s id, so it holds when the issue changes team and key. Two tasks whose keys name the same issue say so, and the second one isn’t followed.
- Offline, the last reading stays with its time, for the key that read it alone. Once that key is removed, replaced or refused, no space shows what it read, and a new key reads each task again, closed ones once. An issue the key no longer reads is forgotten too. The links stay.
- When Linear asks to wait, Nirux waits that long. A refused key isn’t tried again while Nirux runs.
- **Disconnect…** deletes the key and turns off what Nirux sends, in every space.

**Send its stage…** has Nirux set the status of a team’s linked issues when their tasks change stage. The user chooses the status for Build, Proof and Delivered, or none. It is the only thing Nirux writes in Linear, it needs a key with the **Write** permission, and it is off until the user turns it on, team by team.

- **Linear owns the issue, Nirux owns the stage.** The stage goes to Linear and nothing comes back, so neither can answer the other in a loop. Done is sent once a person confirmed the delivery here.
- Only a stage reached since is sent: turning it on sends nothing.
- Nirux sends one status at a time. After getting the key it reads that issue again by ID. If the status already matches, there’s nothing to send. Nirux leaves unreadable, archived and trashed issues alone.
- If Nirux sees a conflicting status, the inspector offers to **keep** it or **send** the stage. **Linear differs** above the list goes from one conflict to the next. Choosing **send** applies to the status shown. If Nirux sees another conflict, it asks again.
- **A change between the last read and the update can still be overwritten.** Linear’s [`issueUpdate` input](https://github.com/linear/linear/blob/b797096f0d5a3a53c88e6203da9b657542e9d776/packages/sdk/src/schema.graphql#L17700-L17829) has no way to require that the status still matches the last read.
- Offline, or when Linear asks to wait, Nirux checks the latest stage once Linear answers again. If a reply was lost, Nirux checks the issue before trying again. A refusal is shown and not insisted on.
- It happens while Product is open. What both last agreed on is in `linear-sync.json`: without that file, it is off.

## The journal

`ProductTask` is its journal: a list of events, each with its date and author (`TaskThread.Author`), added at the end and never changed. The brief, stage, checks, sessions, pull requests and delivery are read from them in order. **History** shows them all, newest first.

`ProductRegister` holds a space’s tasks and the rules between them: one task per Linear issue, prerequisites without a loop, delivered before what waits for them. A refused change leaves the register as it was, and one that changes nothing adds nothing.

| | Brief, priority, link | Take, session, prerequisites, drop, reopen | Check, deliver | Note |
| --- | --- | --- | --- | --- |
| User | yes | yes | yes | yes |
| Lead | until the user takes it | | | yes |
| A linked session’s agent | | | | what it learned |

Nirux adds three events of its own: a pull request’s new standing, a check asked again, and the Linear issue a link names.

A brief the Lead proposed is the user’s to take. Until then nothing works on it: it can’t be planned, delegated, checked or delivered. The user takes it with **Take** (`V`) or by rewriting it, and refuses it with **Drop**.

## The tools

| Tool | For | What it does |
| --- | --- | --- |
| `read_product` | the Lead | the open tasks, one line each, or one in full |
| `propose_product` | the Lead | a new brief, or another one for a task not taken yet |
| `product_note` | the Lead, a linked session’s agent | a note: a decision, or what the session learned |

They are listed to the Lead once the space’s Product holds a task, and to an agent while its session is linked to one of the space it is in. A note its session asked for before it changed space is refused. No tool checks a criterion, moves a stage or confirms a delivery. `read_product` tells what the journal holds: it asks GitHub nothing.

The next session of a task reads its latest ten notes in its handover, under the brief. They stay out of the task sheet and of the day plan, so a new note never makes a planned brief look changed.

## Storage

Nirux writes a private `product.json` in the space directory beside its plan. Terminal contents and drafts stay out of this file. A given Linear issue can appear once per space. What Linear last said is in `linear.json` beside it: a copy that can be deleted. It names the key that read it by a random id the Keychain keeps beside the key.

Schema 2 keeps the journals. Schema 1 kept each task’s state: it is read as the journal that tells the same state, and refused when the two would differ. Reading writes nothing. The first change, a person’s or a pull request Nirux notes, writes schema 2 and keeps the old bytes in `product.v1.json`. A build that reads schema 1 refuses schema 2, so two builds never write side by side. To go back, quit Nirux and put `product.v1.json` in place of `product.json`: what changed since is lost. Schema 3 is schema 2 once a Linear issue was read: a build without Linear refuses it.

A file this build can’t read is left alone, with the reason on screen.
