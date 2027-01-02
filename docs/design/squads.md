# Squads

> **Design record:** built on 2026-12-29.\
> **Updated 2027-01-01** for kept agents and new Antigravity members.\
> **User guide:** [Squads](../squads.md).

A squad is a group of agents with a role each, around one thing they share. Talking to each other is what makes it one: a Mission is a parent and a child, a kept agent's question is one question and one answer; a squad is a conversation.

## The thread and its members

A workspace owns the `Squad` (NiruxCore). In a squad started with new agents, each gets a column. Its worktree or folder, its row, its restore and its archive are a task's. The space's setup script runs in the first terminal; the others wait until it ends, is stopped, or that terminal closes. Its thread isn't a column: it is a view at the left of the row, which scrolls beside it (`WorkspaceState.rowWidth`). `isThreadFocused` says that the keyboard is in the thread; `focusedIndex` still names the column it came from.

When all the agents already exist, the thread takes the full row. It uses one view column for keyboard focus, sidebar questions and layout. That column has no terminal or agent identity. Restore recreates it from the squad, even when no members remain. The shared brief lives on the squad, so no task folder, worktree, handover file or setup is needed.

A kept member references a space, workspace, agent UUID, CLI and conversation ID. The name is its signature in this thread. The role and face are local to the membership. Clicking the face resolves the same reference that delivers mail. We resolve it against live workspaces again on each call, on save and on restore. Moving out of the space, demoting or closing detaches the member and invalidates pending letters. Only that identity can reuse its name. Rejoining starts at the end of the thread, so old requests cannot resume.

Switching conversations keeps the seat but holds delivery. Use the confirmed Claude session, the proven Codex thread, or Antigravity’s bound or resumed conversation. A deferred launch needs a specific session to resume. An unidentified Antigravity turn or a bare Codex cannot establish the destination. Check that evidence before waking, posting a Claude letter, submitting a paste or handing off a Codex queue entry. The thread offers recovery by resuming or removing and rejoining. References from earlier builds with no recorded conversation require an explicit rejoin.

`Squad` holds the members, the messages (the last 500) and what each member has read. It takes the time and the ids it needs as arguments, so its rules are tested without the app.

## Sidebar navigation

`SidebarSquadListing` projects the current space’s sidebar snapshot. For each present seat, `squadRecipient` resolves the original terminal. A classic seat gets a child control on its owner’s card. A kept seat uses its real workspace card, including wake, budget, approval and pull request actions. Only the projected lists change. The store, search, folder ownership and mail continue to use the original workspaces. Group owners and their members appear once, between the Lead and independent residents. Multiple groups follow workspace order. An archived task stays in the archive.

The shared composer records the recipient and, for an implicit reply, the question number. It checks the destination again after reconciling membership on submit. A departed longer name still shadows a shorter one. An unresolved draft cannot post, answer or resume delivery. `SquadDraft` models a membership or question change between typing and posting.

The current projection determines whether the active agent’s private wake result is visible before marking it read. A conversation mismatch sets `needsReconnect` on both the kept row and its terminal return link. Resuming the exact conversation clears both indicators. No navigation action resumes a different session to collect pending mail.

Disclosure and opening a thread are separate actions. The icon rail and adjacent-workspace keys follow the group order. When folded, a group represents its selected member and counts outstanding alerts without copying private text. The private header resolves the way back against live membership. A background creation offers Open in its own space as soon as the banner is free.

`SquadPosition` saves disclosure, thread focus and the last message number seen at the end of the active thread. Older saves start caught up. Unread counts only agent messages beyond that point. Each member’s delivery receipt is independent. A working face needs a matching conversation and live activity. Folding sends no mail and changes no wake.

## Who hears what

| Said | Goes to its prompt |
| --- | --- |
| To an agent, by name | at once, with everything said since it last read |
| To everyone, by an agent | with the next one that does |
| To everyone, by the user | at once, to each |
| To the user | nobody: it is the squad's question |

An agent woken by every message would spend a turn on each, and find something to answer.

A message travels as a Lead's notice does (`LeadNotice`): typed or queued once the agent's prompt is free, one at a time for each agent. What is said meanwhile goes with the next. The mail on its way is saved with the squad and sent again after a relaunch. It wakes an agent that rests since then, as a Mission's message does.

Each line of a mail starts with who says it to whom. An agent's words are on one line, in quotes they can't close, and no agent can be named “the user” or “Nirux”: none can pass its words for the user's yes. A mail holds 7,500 characters. What is said to the agent all goes, in several mails when it must; the rest fills what room is left, the newest first, and the mail says how many it left out.

A new agent added later reads the handover and gets the last 20 messages with its first mail. A kept agent instead gets an introduction in its existing conversation, with the shared brief when available. It starts reading from the point it joins. No terminal transcript, personal wake or private question is copied to the squad.

A notice addresses the recipient’s workspace and terminal. Its `squadID` identifies the owner of the saved mail, pause, question and read position. Only a receipt for the outstanding mail ID advances that position. Restore recreates notices before scheduling more mail. The [SquadMail model](../../Specs/MissionMailbox/SquadMail.tla) checks this handoff across removal, rejoin and restore, treating acceptance and receipt as one step.

## The user's place

- **One question at a time for the squad.** The next one is refused until it is answered. It uses the Missions' question to the user: the amber row, ⌘J, the notification, the reply popover. Going to it brings the thread up, unless a dialog waits in that agent's terminal. Dismissed, it stays open until the next one, which it no longer holds back, and only words to its asker answer it: a “yes” to all of them is not the yes to publish that one asked for, and the mail says so.
- **20 messages without the user** stop the delivery, not the agents: they may finish what they do and say it, and the thread shows it. What was on its way waits too. The user writes, in the thread or in an agent's terminal, or presses Go On. Pause does the same at once.
- **A turn's end is no news.** It neither marks the row done nor notifies. The sidebar derives its summary from the thread and the original terminals.

## The tools

`create_squad` starts a task as `start_task` does. Each new seat resolves its CLI and optional model before the workspace opens. Claude and Codex may use the space’s default via the user’s shell. Antigravity always requires validation, even as the default. New Squad… and Add an Agent… run the same checks, including on acceptance of a proposal. A failed check keeps the sheet open and starts nobody. A squad reports to nobody. So that agents don't multiply, a task opens three at most, a sub-task none, and a squad's members none.

`list_squad_agents` offers eligible kept terminals in the caller’s space. The opaque `kept_id` binds each seat to the space, workspace, terminal and conversation without showing session IDs. The sheet and tool resolve the whole list again before creating a thread. Only the Lead may start a kept squad under its space’s automatic-start setting. A task always proposes the members to the user, including when it proposes itself. The sheet names the requester. No introduction or wake is sent before approval. Add Existing Agent… works with either kind of squad.

Some clients cache the initial MCP tool list. Nirux advertises `say` to kept agents in advance and signals changes through `watchListing` when their role changes. For kept agents, the app checks both the live conversation and the caller’s thread ID or Antigravity root ID. Without metadata, the MCP server must have been started by the current foreground CLI or its child. A server’s launch-time Claude session variable can be stale after a switch. Every member can read targeted messages. MCP instructions, the role hook and introductions restrict `say` to squad work and keep personal replies private. A cached tool grants no access. Claude Code and Codex receive the server at launch.

The picker and `list_squad_agents` use the same eligibility check. An unavailable terminal in scope has a reason and a recovery step, with no selectable ID or session details. A known Antigravity conversation at a shell may offer a local copy action after checking the original terminal and other holders again. A restored hint alone never grants membership or authorizes `say`. A deferred launch needs an exact session. Multi-selection and dropping a resident only prefill the ordinary sheets. The [SquadProposal model](../../Specs/MissionMailbox/SquadProposal.tla) checks loss of space access, room or identity before acceptance.

### New Antigravity members

Antigravity reads the [user-configured nirux server](../squads.md#antigravity) from `~/.gemini/config/mcp_config.json`. In agy 1.6.7, `--settings` rejects `mcpServers` and the CLI has no `--mcp-config` flag. Before starting any seat, check the installed CLI, the enabled local server and its command, tool and environment overrides. Never write configuration into the shared checkout.

The first seat determines the handover filename and runs any setup script. Each member starts with its own `-i` brief. Both fresh and resumed Antigravity seats use `--no-server` to keep the embedded server and its inherited Nirux identity local to the terminal. Worktree trust, mode, effort and model follow the ordinary launch path. A classic seat belongs to its terminal. Check the caller’s root ID against the known live conversation or check the client process when metadata is missing. The first call can precede SessionStart. The PreInvocation hook supplies the role once because agy ignores MCP instructions. Only kept agents get the resident tools and wakes.

Restore a recorded conversation by ID. If that ID is missing or already in use, open a fresh conversation with the seat’s brief. Never run `--continue` for a classic member because a different member may have used the same folder last. [SquadTerminals](../../Specs/MissionMailbox/SquadTerminals.tla) checks both the sender and the history a member gets when two processes share a folder.

## Left out

- A quit while the setup script runs: the agents that wait for it come back as plain terminals, as a task's agent does.
- An agent in two squads.
- Squads on the iPhone and on Nirux Cloud: the row shows there as any task's.
