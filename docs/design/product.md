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

**Delegate** uses the space’s usual repository and agent choices. A task may have several sessions. **Link** adds an existing session from this space. The inspector lists pull requests from live workspaces and the space’s session history. A closed session keeps its title and can show its [saved thread](task-thread.md) when available.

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

A handed-off Mission question puts a task in **Yours** until it is answered. Answer it and deliver the prerequisites before verifying.

**Drop** takes a task out of the stages with a reason; tasks that waited for it wait no more. **Reopen** brings a dropped task back with its checks. On a delivered one, it asks every criterion again.

## The journal

`ProductTask` is its journal: a list of events, each with its date and author (`TaskThread.Author`), added at the end and never changed. The brief, stage, checks, sessions, pull requests and delivery are read from them in order. **History** shows them all, newest first.

`ProductRegister` holds a space’s tasks and the rules between them: one task per Linear issue, prerequisites without a loop, delivered before what waits for them. A refused change leaves the register as it was, and one that changes nothing adds nothing.

| | Brief, priority, link | Take, session, prerequisites, drop, reopen | Check, deliver | Note |
| --- | --- | --- | --- | --- |
| User | yes | yes | yes | yes |
| Lead | until the user takes it | | | yes |
| A linked session’s agent | | | | what it learned |

Nirux adds two events of its own: a pull request’s new standing, and a check asked again.

## Storage

Nirux writes a private `product.json` in the space directory beside its plan. Terminal contents and drafts stay out of this file. The optional Linear link is a reference. A given issue key can appear once per space. Nirux contacts no Linear API.

Schema 2 keeps the journals. Schema 1 kept each task’s state: it is read as the journal that tells the same state, and refused when the two would differ. Reading writes nothing. The first change writes schema 2 and keeps the old bytes in `product.v1.json`. A build that reads schema 1 refuses schema 2, so two builds never write side by side. To go back, quit Nirux and put `product.v1.json` in place of `product.json`: what changed since is lost.

A file this build can’t read is left alone, with the reason on screen.
