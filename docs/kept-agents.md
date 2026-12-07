# Agents you keep

A task without a repository (a folder under `~/Nirux Tasks`) can be kept as an agent: one that looks after something for you over weeks, such as a health file, a move or a hobby. It keeps its folder, its conversation and its terminal; its place in the sidebar, its wakes and how you read what it knows change. Nothing here shows until you keep a task, and it works with **Lead and team** off.

## Keeping a task

**Promote to Agent…** on a task's row, or in ⌘P, keeps the task as an agent once you confirm: its row stays on top of its space, apart from the tasks, its face in place of its state icon. It is never archived: only you close it or move it to another space, and its folder stays when a conversation ends. **Demote to Task** makes it a task again. A sub-task can't be kept while its task is open: its menu shows the item dimmed and says why.

## Wakes

A kept agent can ask Nirux to wake it later with its `wake_me` tool: a date and time at least 15 minutes away, and a few words saying why. Its row then reads `Next: Dec 12 · prescription renewal`, and its face closes its eyes. At that time Nirux types the reason into its prompt. The agent reads its notes, then asks you something, or notes its next wake and rests again. "Every morning" works this way: at each wake, the agent notes the next morning.

- One wake at a time: a new one replaces the last. A local time the clocks skip (summer time starts) is refused; one they play twice is its first.
- Nirux types the wake only at a free prompt. While you write there, a dialog is open, a question to you waits or a turn runs, the row reads `Wake waits · prompt busy`.
- Nirux never starts Claude over your shell. If the agent's terminal is at a shell, or runs a program of yours, the wake waits and the row reads `Wake Now starts Claude`.
- After Nirux restarts, an agent waiting to resume goes on in its conversation, then gets the wake at its prompt.
- With two Claudes in the task, the wake goes to the one that asked, or to the task's worker once that one's Claude is gone. A new conversation starts only in the task's worker terminal, so beside it a cold one wakes in its conversation.
- If Nirux was closed or the Mac asleep at that time, the wake goes once, as soon as it can, and tells the agent it is late.
- Past the space's task budget, no wake goes. The row reads `Wake held · over budget` until you press **Continue** on its card or the week's spend falls back under the budget. Until Nirux has read the week's usage after it starts, no wake goes by itself.
- A kept agent wakes by itself at most 12 times a day, counted from midnight where you are. Past that, the row reads `Wake held · 12 wakes today` and its card offers **Continue**, which lets that wake go as Wake Now does; neither counts. Left alone, it goes after midnight and counts on that day. When the budget is passed too, the row says `over budget`: that hold is the wider one and outlasts midnight.
- An agent whose conversation went cold as a Lead's does (an hour at rest with a heavy context) wakes in a new conversation, when the space starts a cold Lead afresh.
- The row's menu, and ⌘P, have **Wake Now** and **Cancel Wake**. Wake Now goes as soon as the agent's prompt is free, whatever its time, its budget or the day's count; at your shell, it starts Claude there.
- What waits for you (a step of yours, a blocker, an agent to resume) and a pull request ready to merge or with checks running show on the row before its wake.
- Only Claude Code agents have wakes for now. Codex and Antigravity agents are told so when they ask.

A wake line takes up to two lines, four on the selected row; a failed wake, which waits for you, takes up to four on any row. Hovering it shows it whole.

## What it knows

**What It Knows…** on a kept agent's row, or in ⌘P while it is on screen, opens Space Memory on its folder, titled "What <name> knows". It lists the notes its Claude keeps there (Claude Code's auto-memory for that folder), the space brief's rules, which apply to it too, and its folder's `CLAUDE.md` and `AGENTS.md`. As in [Space memory](spaces-and-tasks.md#space-memory), you can correct a note, delete it, add one or move it to the brief. The task on screen stays as it is.

Codex and Antigravity keep no notes of their own there. For them the list holds the brief's rules and the folder's `AGENTS.md` or `CLAUDE.md`, which they read; an empty list says that only a Claude Code agent notes there.

## Its conversations

Session History, in its panel and in ⌘P's Sessions section, lists a kept agent's conversations under its current name, whatever they were started as. Searching that name, or a former one, finds them. A conversation it had in another space, before you moved it, is listed in its new space too. Return resumes one, as for any session.

## Motion

With motion on, the eyes close and a small "z" floats off as the agent falls asleep; they open and blink once when it wakes, before it turns green. A question makes its row grow and its buttons come in one after another; the button you click goes down under it. With Reduce Motion, or **Animate the interface** off, the row only changes state. Kept or demoted, its row rises to its place or goes back among the tasks, the rows it passes making room; folded, its icon does the same on the rail. At rest nothing moves.
