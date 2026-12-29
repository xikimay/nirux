# Squads

> **Design record:** built on 2026-12-29.\
> **Differs today:** nothing known.\
> **User guide:** [Squads](../squads.md).

A squad is a group of agents with a role each, around one thing they share. Talking to each other is what makes it one: a Mission is a parent and a child, a kept agent's question is one question and one answer; a squad is a conversation.

## One task, several agents

A squad is a workspace with a `Squad` (NiruxCore), one column per agent. Its worktree or folder, its row, its restore and its archive are a task's. Its thread isn't a column: it is a view at the left of the row, which scrolls beside it (`WorkspaceState.rowWidth`). `isThreadFocused` says that the keyboard is in the thread; `focusedIndex` still names the column it came from.

`Squad` holds the members, the messages (the last 500) and what each member has read. It takes the time and the ids it needs as arguments, so its rules are tested without the app.

## Who hears what

| Said | Goes to its prompt |
| --- | --- |
| To an agent, by name | at once, with everything said since it last read |
| To everyone, by an agent | with the next one that does |
| To everyone, by the user | at once, to each |
| To the user | nobody: it is the squad's question |

An agent woken by every message would spend a turn on each, and find something to answer.

A message travels as a Lead's notice does (`LeadNotice`): typed or queued once the agent's prompt is free, one at a time for each agent. What is said meanwhile goes with the next. The mail on its way is saved with the squad and sent again after a relaunch.

## The user's place

- **One question at a time for the squad.** The next one is refused until it is answered. It uses the Missions' question to the user: the amber row, ⌘J, the notification, the reply popover.
- **20 messages without the user** stop the delivery, not the agents: they may finish what they do and say it, and the thread shows it. The user writes, or presses Go On.
- **A turn's end is no news.** It neither marks the row done nor notifies, and no model writes a status line for it: the row tells the last message.

## The tools

`create_squad` is `start_task` with `agents`: the same checks, the same proposal sheet when the space asks first. A squad doesn't report to who created it. Its members can't create another.

`say` is listed only to a member of a squad (`NiruxMCPServer.Context.Listing.squadRole`), and the app takes who speaks from the terminal the call comes from, never from its arguments.

Only agents Nirux gives its tools to at launch can be in a squad: Claude Code and Codex. Antigravity reads its tools from the user's own configuration.

## Left out

- An agent in two squads.
- A squad whose agents work in different folders.
- Squads on the iPhone and on Nirux Cloud: the row shows there as any task's.
