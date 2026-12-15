# Product

Open **Product** in the sidebar, choose **Space → Product** (⌃⌘P), or run **Open Product** from the palette. Each space starts with an empty register. A title is enough to start a brief.

## Working through the list

| Key | Action |
| --- | --- |
| N | Create a task |
| / | Search the reference, title, brief, criterion or Linear link |
| ↑ ↓ | Choose a task |
| P | Cycle its priority |
| S | Switch between stage and priority order |
| A | Add to Today when the [day plan](plan.md) is enabled |
| D | Open the New Task sheet with the brief |
| T | Open the displayed terminal |
| V | Review prerequisites, verify, confirm delivery or read the proof |
| Esc | Leave the inspector in a compact window or close Product |

**Today** appends a single line to the plan. Starting from that line keeps its position and links the session. Sorting Product leaves the plan in its manual order.

If the plan text differs from the current brief, choose which to use in New Task. Both include the open steps in plan order. If either changes while the sheet is open, you can keep your draft or use the updated text. Review the result and press **Start** again. A delivered brief can’t start another session from its line.

**Delegate** uses the space’s usual repository and agent choices. A task may have several sessions. **Link** adds an existing session from this space. The inspector lists pull requests from live workspaces and the space’s session history. A closed session keeps its title and can show its [saved thread](task-thread.md) when available.

The preview follows the selected task. **Pin** keeps a particular terminal in view while browsing. Drafts belong to individual terminals. Send uses the same agent prompt checks as Address PR Feedback. Use the full terminal for shell commands and ⌃⌘P to return. Selection, search, pins and drafts stay in memory for the current app session.

## Evidence and delivery

A handed-off Mission question puts a task in **Yours** until it is answered. Resolve open questions and deliver prerequisite tasks before verification. A GitHub merge can coexist with an unverified brief.

Record the observed outcome against the delivery criterion. A failed check is included in the next delegation. Editing the title, brief, criterion or prerequisites, or adding a session, requires another check. Prior observations remain available in the proof history. After a successful check, **Deliver** records the release or destination and closes the brief. This action records an existing delivery locally. It never publishes a release or changes the Board.

## Storage

Nirux writes a private, versioned `product.json` in the space directory beside its plan. The file keeps briefs, session references, prerequisites, verification history and deliveries. Terminal contents and drafts stay out of this file. The optional Linear link is a reference. A given issue key can appear once per space. Nirux contacts no Linear API.
