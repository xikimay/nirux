# Squads

A squad is a few agents around one thing they share: an online shop, a trip, a release. Each has a name and a role, works in its own terminal, and talks to the others without waiting for you.

![A squad: its thread at the left, its agents' terminals on one row at the right](images/squad.png)

## Start one

- **New Squad…**, in the Workspaces menu or ⌘P. Say what they share and what they do, choose where they work, then who is in it. Nirux suggests three roles; change them, remove them, or add your own, from two to eight agents, each Claude Code or Codex. Two different ones disagree more usefully.
- Or ask an agent: “open a squad on the cart page, one who builds and one who checks”. The space's Lead and any task's agent have a `create_squad` tool. When a space has **Starts tasks without asking** off, it fills in the New Squad sheet and you start it.

A squad is one task: a row in the sidebar, and one worktree of the repository, or one new folder, that its agents share.

## The thread

What they say to each other is in the thread, at the left, with who says it to whom. It stays there while the row of terminals scrolls. Write to all of them, or start with `@` and a name to write to one. Your message reaches them as soon as their prompt is free. While one asks you something, what you write answers it: start with `@everyone` to tell them all. **Dismiss** on its row puts the question aside: what you write goes to all of them again. Until one of them asks you something else, you can still answer it, with its button in the thread or from its row.

- **A question for you** turns amber in the thread, on the squad's row and in ⌘J. Answer in any of them. A squad has one open at a time.
- **After 20 messages without you**, they stop and wait: **Go On** lets them continue, and so does anything you write, in the thread or in one of their terminals. **Dismiss** pauses them instead.
- **Pause**, in the thread's header, holds what they say until **Go On**. An agent already at work finishes its turn.

The squad's row in the sidebar tells the last thing said, unless its pull request or its plan has more to say.

## Their terminals

Each agent is a column at the right, all on one row: scroll it with two fingers, or go along it with ⌘← and ⌘→. From the first terminal, ⌘← goes to the thread. A click on a face, in the thread, brings up that agent's terminal, where you can type to it as to any other.

**Add an Agent…**, in the thread's ⋯ menu, puts one more at the end of the row. Closing an agent's column takes it out of the squad; the thread keeps what it said.

## Good to know

- They cost what their turns cost. An agent takes a turn when something is said to it by name, and when you write to everyone; what they say to everyone wakes nobody.
- Nirux tells them to ask you before they publish, pay, send or push. What each may run without asking is still its CLI's settings.
- Their pull request is one, like their branch: one of them can [queue it](spaces-and-tasks.md#a-task-queues-its-own-pull-request) for all, once you said yes. It merges only while none of them is working.
- They come back after a relaunch, with their thread and what they hadn't received. One that rests until you open it wakes when another talks to it.
- A task can have three squads it opened. A sub-task can't open one.
- An agent is in one squad. Antigravity can't be in one yet: Nirux doesn't give it its tools.

How it works inside: [Squads](design/squads.md).
