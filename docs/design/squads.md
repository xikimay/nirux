# Squads

> **Design record:** built on 2026-12-29.\
> **Updated 2027-01-01** for kept agents in their own workspaces.\
> **User guide:** [Squads](../squads.md).

A squad is a group of agents with a role each, around one thing they share. Talking to each other is what makes it one: a Mission is a parent and a child, a kept agent's question is one question and one answer; a squad is a conversation.

## The thread and its members

A workspace owns the `Squad` (NiruxCore). In a squad started with new agents, each gets a column. Its worktree or folder, its row, its restore and its archive are a task's. The space's setup script runs in the first terminal; the others wait until it ends, is stopped, or that terminal closes. Its thread isn't a column: it is a view at the left of the row, which scrolls beside it (`WorkspaceState.rowWidth`). `isThreadFocused` says that the keyboard is in the thread; `focusedIndex` still names the column it came from.

When all the agents already exist, the thread takes the full row. It uses one view column for keyboard focus, sidebar questions and layout. That column has no terminal or agent identity. Restore recreates it from the squad, even when no members remain. The shared brief lives on the squad, so no task folder, worktree, handover file or setup is needed.

A kept member references a space, workspace and agent UUID. The name is its signature in this thread. The role and face are local to the membership. Clicking the face resolves the same reference that delivers mail. We resolve it against live workspaces again on each call, on save and on restore. Moving out of the space, demoting or closing detaches the member and invalidates pending letters. Only that identity can reuse its name. Rejoining starts at the end of the thread, so old requests cannot resume.

`Squad` holds the members, the messages (the last 500) and what each member has read. It takes the time and the ids it needs as arguments, so its rules are tested without the app.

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
- **A turn's end is no news.** It neither marks the row done nor notifies, and no model writes a status line for it: the row tells the last message.

## The tools

`create_squad` starts a task as `start_task` does, with `agents`: each model, and each CLI but the space's own, is checked first, and the New Squad sheet asks the user when the space wants to be asked. That sheet and Add an Agent… check the same, and stay open with the reason when one can't start. A squad reports to nobody. So that agents don't multiply, a task opens three at most, a sub-task none, and a squad's members none.

`list_squad_agents` offers eligible kept terminals in the caller’s space. Their full `workspaceID/agentUUID` goes in `kept_id` for every seat. The sheet and tool resolve the whole list again before creating a thread. The same policy governs automatic starts and proposals. Add Existing Agent… works with either kind of squad.

Some clients cache the initial MCP tool list. Nirux advertises `say` to kept agents in advance and signals changes through `watchListing` when their role changes. The app authorizes each call by the calling terminal’s current membership. A cached tool grants no access. Claude Code and Codex receive the server at launch. Antigravity needs the [user-configured nirux server](../squads.md#antigravity). Its role hook supplements the first mail.

## Left out

- A quit while the setup script runs: the agents that wait for it come back as plain terminals, as a task's agent does.
- An agent in two squads.
- Squads on the iPhone and on Nirux Cloud: the row shows there as any task's.
