# Agents you keep

Any task but the Lead can be kept as an agent: one that looks after something for you over weeks. A task without a repository (a folder under `~/Nirux Tasks`) suits a health file, a move or a hobby; a code task (a worktree, a branch, a pull request) suits a part of a project you keep at. It keeps its folder, its branch, its pull request, its conversation and its terminal; its place in the sidebar, its wakes and how you read what it knows change. Apart from **Promote to Agent…** in every task's menu and in ⌘P (dimmed, with why, where it can't be kept), nothing here shows until you keep a task, and it works with **Lead and team** off.

## Keeping a task

**Promote to Agent…** on a task's row, or in ⌘P, opens a card: the character the task would get, the task's purpose in quotes when it has one, and what keeping it does (that it wakes when something is due, where Claude Code, Codex or Antigravity runs, and in a repository what happens to its pull request, or to its branch where **Keep in Project…** merges it). **Another Face** shows another character, never one an agent of the space has while one is left. **Promote to Agent** (Return) keeps the task as an agent with the character shown, and **Cancel** (Escape) keeps nothing. A kept agent has that character and a line on top of its space, apart from the tasks. It is never archived: only you close it or move it to another space, and its folder stays when a conversation ends. **Demote to Task** makes it a task again and drops its wake and what it keeps an eye on; a banner says so, with **Undo** while it shows (12 seconds): it comes back with them, its place among the agents and its character. A banner you didn't cause, a workspace that opened in General by itself, waits for the Undo to go. A sub-task can't be kept while its task is open, an archived task until you unarchive it, a task that waits for a merge to start or is starting, a task whose folder is gone, one whose folder a merge or clean-up is working on, nor a workspace that is no task (a repository's main checkout): its menu and ⌘P show the item dimmed and say why.

<img src="images/kept-agents-promote-card.png" width="300" alt="The card: a glass pentagon, Another Face, Keep “Moving” as an agent?, its purpose in quotes, what keeping it does, Cancel and Promote to Agent">

<img src="images/kept-agents-promote-refused.png" width="520" alt="⌘P: Promote to Agent… dimmed on a sub-task, saying why: its task waits for it, promote that task instead">

An agent's menu has **Rename…** and **Close Agent…**. Closing one always asks first, since nothing archives it: the question names the wake that goes and what it stops keeping an eye on, and its conversations stay in Session History.

### A code task kept

A task in a repository keeps its worktree, its branch and its pull request, and nothing about that pull request changes: it is reviewed, the Lead follows it up, it rides the merge queue and merges as a task's does, and where the repository has no GitHub, **Keep in Project…** merges its branch. Once it has merged, nothing closes the agent or cleans up its worktree: the Lead's `close_task` refuses it in words, **Clean Up Merged Worktrees…** and the Board leave its folder out, and its menu offers neither **Clean Up Worktree…** nor **Discard Task…**. It goes on in its folder: its line no longer says the merge but its wake. A workspace open in the same worktree isn't cleaned up either. **Close Agent…** says its worktree stays on disk. To clean up its worktree, **Demote to Task** first.

<img src="images/kept-agents-promote-code-card.png" width="300" alt="The card for a code task: Keep “Parser” as an agent?, its purpose in quotes, and that its branch’s pull request is reviewed, queued and merged as a task’s, and once merged nothing closes it or cleans up its folder">

<img src="images/kept-agents-code-row.png" width="268" alt="Parser kept at the top of General: Ready to merge · #42, then its goal, its pull request with its checks passed and its branch">

<img src="images/kept-agents-undo.png" width="640" alt="Two banners with Undo: “Moving” is a task again · its wake on Dec 12 at 09:00 is dropped, and “Moving” won’t wake on Dec 12 at 09:00">

## Its character and its line

Nirux draws each agent a glass character from its name, a shape and a light: no two agents of a space look alike, and an agent keeps its character under another name. The agents stand in one pane of glass on top of the space, a line each. In a space that keeps an agent, its Lead stands first in that pane, as a blue star.

The character says how the agent is:

- **Asleep until its wake**: eyes closed, its light down, a small "z". Its line ends with a moon and the day of its wake.
- **Its wake came and waits**: eyes half open.
- **Working**: a green ring, its eyes going over what it reads. Its line ends with `Working`.
- **Asking you**: an amber ring. Its line opens on its question and the buttons to answer. A wake that only you let go, over budget or past the day's count, shows the same ring.
- **A wake that failed**: a red ring.
- **Nothing to say**: eyes open.

<img src="images/kept-agents-states.png" width="268" alt="The agents' pane: the Lead's star at work, then an agent asleep until Dec 12, one working, one asking a question with its buttons, one awake, one whose wake failed, one whose wake waits">

A line stays one line, the name and how it ends, while the agent sleeps or works. It opens to what a task's row shows (its sentence, its goal, its links and buttons) when you select it, when it asks, and when something waits for you: a wake that waits or failed, a step of yours, a pull request.

<img src="images/kept-agents-selected.png" width="268" alt="The same pane with the sleeping agent selected: its line open on its next wake and its goal">

From nine agents in a space, those asleep with nothing to read share the pane's last line: a character each, and under them how many sleep and the soonest wake. Hovering one names it and its wake; a click goes to it.

<img src="images/kept-agents-sleepers.png" width="268" alt="A space with twelve agents: three lines, then nine sleeping characters on one line, over “9 asleep · next wake Dec 12”">

Folded, the rail shows each agent as its character, with its ring, and a line between the Lead's star and the agents. In ⌘P, **Promote to Agent…** shows the character the task would get.

<img src="images/kept-agents-rail.png" width="52" alt="The folded rail: the Lead's star, a line, six characters with their rings, a line, two tasks">

## Working together

A [squad](squads.md#find-a-squad) groups kept agents under one shared thread. ⌘-click several agents and choose **New Squad** beside Tasks, or use **Select for Squad** on their menus. Drag an agent onto a group or choose **Add to Squad** to review an invitation. The agent keeps its terminal, folder and wakes. Click its row for a private conversation. A reply in the thread is visible to everyone, even with `@name`.

A sleeping member stays under its group. **Budget** on a member’s row opens its budget choices. Folding a group leaves wakes and budget limits in effect. Opening a private terminal while its row is folded keeps the last wake result unread. Expand the group with that agent selected to read it.

## Wakes

A kept agent can ask Nirux to wake it later with its `wake_me` tool: a date and time at least 15 minutes away, and a few words saying why. Its character then falls asleep and its line ends with the day; selected, it reads `Next: Dec 12 · prescription renewal`. At that time Nirux delivers the reason to its conversation. The agent reads its notes, then asks you something, or notes its next wake and rests again. For something to look at again and again, see [Keep an Eye On…](#keep-an-eye-on).

- One wake at a time: a new one replaces the last. A local time the clocks skip (summer time starts) is refused; one they play twice is its first.
- For Claude Code and Antigravity, Nirux types the wake only at a free prompt. While you write there, a dialog is open, a question to you waits or a turn runs, the row reads `Wake waits · prompt busy`.
- An automatic wake waits at your shell. If the agent's terminal is at a shell, or runs a program of yours, the wake waits, the row reads `Wake is due · Claude is closed` (or Codex, or Antigravity), and **Wake Now**, at its right, starts that CLI there; while a program of yours still runs, it says so and the wake keeps waiting. A wake that failed waits the same way once its terminal is back at your shell: nothing tries it again there but Wake Now.
- After Nirux restarts, an agent shows as it did, asleep or at rest, its wake still on its line, and never `Paused`: Nirux starts its conversation again at the launch, after your own Quit too, whatever its space's **Resume work after a relaunch**, and types nothing into it. At its time, it gets the wake at its prompt. One that was waiting on you stays at rest until you open it, and a message for it waits with it (the Lead's tell, its sub-task's question or result); an answer to its own question resumes it. One whose conversation Nirux has no record of, or another terminal runs, rests too, and so does one whose task runs on Nirux Cloud. Selecting it resumes it. A Codex opened by a link, its launch mode not chosen yet, reads `Paused · Codex asks before it starts`: only its **Resume**, which asks the mode, starts it.
- An agent that was working when Nirux quit goes on by itself, after your own Quit too: within a minute of the launch, once Nirux has read the week's usage, it resumes its conversation and is told once `[Nirux Mission] Nirux restarted while you were working. Continue where you left off.` That turn is held as a wake is: over budget or past the day's count, its row says so in amber and **Continue**, or **Wake Now** in its menu or ⌘P, lets it go; from the launch, **Wake Now** in ⌘P lets it go at once. A message that resumes it first brings the same line; that turn is the message's, so no hold or count applies. It counts once among the day's wakes, as a wake does: not when **Continue** past the day's count, or **Wake Now**, lets it go. Until it goes (up to a minute after a relaunch, longer when a hold applies, where its row says why), its column reads `Not resumed yet — click to resume`: a click there, a key typed there, or **Resume**, starts it without the line; **Resume All Sessions** lets it go on with the line, as **Wake Now** does. In a space whose **Resume work after a relaunch** is off, it starts at the launch as the others do, and isn't told to go on; when another terminal already runs its conversation, or once you let it go as a task, it rests.
- An agent that had asked you a question, or waited on a dialog (`permission · Bash` for a tool to allow), keeps it on its row, `Needs you · ` then the question, ahead of its other Claudes' work as a live question is, until you open it or choose **Dismiss Question** in its row's menu: its conversation resumes where the question is (a dialog's tool call shows as interrupted: tell it to go on). Until then its wake waits, as behind a question it asks while running, **All at once** leaves it at rest, and the Lead's `list_tasks` says the question.
- The wake goes to the terminal that noted it. Once its agent leaves, the task’s worker can take it if it runs the same CLI. If the worker runs another CLI, the row names it and the wake waits. A new conversation starts only in the task's worker terminal, so beside it a cold one wakes in its conversation.
- If Nirux was closed or the Mac asleep at that time, or its prompt busy, the wake goes once, as soon as it can, and tells the agent it waited when that was more than 5 minutes.
- Past the space's task budget, no wake goes. Open **Budget** or **Choose…** on the row and choose **Continue**, or wait for the week’s spend to fall under budget. Until Nirux has read the week's usage after it starts, no wake goes by itself.
- While its pull request rides a running merge train (here, or in another Nirux), its wakes, its looks and other agents' messages wait for the train to end, and so does a turn the quit cut: a turn now could stop the train. The row reads `Waits for the merge train`, with no amber; the wake goes at the first minute after the train ends. **Wake Now** still sends it.
- Once its pull request has merged, its next wake or look tells it so, once, and that its next change starts on a new branch from the freshly fetched base, not on the merged branch.
- A kept agent wakes by itself at most 30 times a day, counted from midnight where you are. Past that, the row reads `Needs you · 30 wakes today`, in amber, with **Continue** at its right, which lets that wake go as Wake Now does; neither counts. Left alone, it goes after midnight and counts on that day. When the budget is passed too, the row says `over budget`: that hold is the wider one and outlasts midnight.
- A Claude Code agent whose conversation went cold as a Lead's does (an hour at rest with a heavy context) wakes in a new conversation, when the space starts a cold Lead afresh. Its hour counts from when Nirux starts its Claude at the launch: a wake within that hour goes on in its conversation.
- The row's menu, and ⌘P, have **Wake Now** and **Cancel Wake**. Wake Now sends the first of its wake and its look, as soon as the agent's prompt is free, whatever its time, its budget or the day's count; at your shell, it starts the CLI that recorded the wake. After Cancel Wake, a banner offers **Undo** while it shows; it notes the wake again unless the agent noted another or was closed since.
- An agent at rest with no wake noted says `No wake noted` on its selected line: it won't wake by itself. A turn that just ended, or a pull request, says its own line first; a merged or closed one doesn't, since the agent goes on after it.
- What waits for you (a step of yours, a blocker) and a pull request ready to merge or with checks running show on the row before its wake.
- For Codex, Nirux uses the same queue as Missions. When Codex reports idle or done, the wake goes to the thread the terminal started with its launch prompt or explicitly resumed. For `wake_me`, Nirux checks the caller’s thread ID against the conversations Codex has reported in this task. If the thread is unknown, the call is refused. A noted wake follows its thread to another terminal in the same task. If the thread is absent, the row asks you to resume it. A draft stays in the terminal. A deferred Codex resumes that thread. At your shell, **Wake Now** resumes the recorded thread before queuing the wake. If there is no recorded thread or its conversation file is gone, it opens a fresh Codex. A refused queue request leaves the wake available to retry. If Codex times out, Nirux tells you that the wake may have been queued and sends no second copy.
- If you set `CODEX_HOME` only in the terminal shell, Wake Now can miss the saved conversation file after Codex exits and start a fresh thread.
- For Antigravity, a wake goes to the conversation that noted it. After `/new` or `/resume` in its terminal, the wake waits and the row asks you to resume that conversation, in this terminal or another of the task. A deferred Antigravity resumes its conversation before the wake is typed. At your shell, **Wake Now** resumes it first too; if its file is gone, it opens a fresh Antigravity on the wake. A look has no conversation of its own: it goes to the one on screen, or at your shell to the terminal's last one. Antigravity is told to ask you in its question dialog, which holds a wake; a question in its last message doesn't.
- Nirux learns which conversation Antigravity shows from [its hook](agent-status.md#status-hooks), at the end of a turn. After `/resume`, a wake waits for that turn, so it isn't typed into the conversation you just opened. A turn can end without the hook: a `!command` that takes a moment, an Esc, a turn that failed. The wake then waits for the end of your next turn, and the row asks you to send Antigravity a message. With the hook turned off, Nirux can't tell: a wake goes to the conversation on screen, and after a restart to the last one of its folder.
- Use **New Squad… → Existing agents** to give kept agents one [shared thread](squads.md) across folders. **Add Existing Agent…** in a squad’s ⋯ menu brings one into that conversation. Every member sees targeted replies. Switching conversations holds messages for the one that joined. Leaving keeps its terminal, history and wakes. Both kept and newly started Antigravity members need the [nirux MCP server](squads.md#antigravity) for `say`. Starting a new member in a squad’s folder leaves your kept agent’s session alone.
- Antigravity's tools come from your own configuration, which Nirux leaves alone. The hook tells each conversation of a kept agent, once, about `wake_me`, `ask_agent` and `answer_agent`, with a command that does the same as each: `Nirux --agent-tool`.

Asleep, the wake's line shows on the selected row, whole. A wake that waits or failed takes up to three lines on any row. Hovering the line, or the day at the end of a closed one, shows it whole.

<img src="images/kept-agents-wakes.png" width="268" alt="Four agents whose wake is due: one over budget and one past 30 wakes today, in amber, with Choose… and Continue at their right; one whose Claude is closed, with Wake Now; one whose prompt is busy"> <img src="images/kept-agents-no-wake.png" width="268" alt="A selected agent with no wake: “No wake noted”, then its goal">

## Last

After a wake, an agent's line tells what it found without you opening its terminal. A blue dot follows its name until you have its line open in front of you; selected, the line reads `Last: today 9:02 · Both quotes are in`, under its next wake and its goal.

<img src="images/kept-agents-last.png" width="268" alt="The agents' pane: Moving, a blue dot after its name, asleep until Dec 12; Taxes and Garden without a dot"> <img src="images/kept-agents-last-open.png" width="268" alt="The same pane with Moving selected: Next: Dec 12 · movers' final quote, its goal, then Last: today 9:02 · Both quotes are in">

- For Codex, **Last** shows the wake time and unread dot when the terminal reports that the queued wake’s own turn finished. Its reply stays out of the Claude summary service. For Antigravity, the same: the time and the dot once the wake's turn is over, no words.
- For Claude Code, the words come from **Show a one-line status per task** (Settings › Notifications): at the end of the wake's turn, Sonnet reads its last message and writes what the agent found or did, in about 20 characters. When it found everything as before, the line says `nothing new` and no dot shows.
- News you haven't read stays on the line, with its dot, when a later wake finds nothing new. A later wake's news takes its place.
- With that option off, or when no line could be written, the line says when the agent last woke, with the dot: something may be new.
- Only a wake's own turn tells what it found. After a wake you step into (a key typed in its terminal before its turn ends, Esc included), one Nirux stops (the Lead's interrupt, Interrupt on its row) or one that took in a message from the Lead or another task before it ended, the line only says when it woke. A turn you start leaves the line as it was, and so does a wake cut short because Nirux quit.
- The line takes two lines at most and ends after a whole word, then `…`: point at it to read the rest.
- Demote to Task drops it; Undo brings it back.

## Keep an Eye On…

**Keep an Eye On…** on a kept agent's menu, or in ⌘P while it is on screen, gives it something to look at for you on a rhythm: a few words (120 characters at most) and **Every morning** (9:00), **Every Monday** (9:00) or **Every hour** (on the hour). A toast says it: `“Moving” keeps an eye on “new quotes from the movers”, every morning at 09:00.` The agent then sleeps until its first look; selected, its row reads `Next: Thu 09:00 · every morning`, and lower `Keeps an eye on: new quotes from the movers`.

<img src="images/kept-agents-keep-an-eye.png" width="440" alt="The sheet: What should “Moving” keep an eye on? A field holding New quotes from the movers, then Every morning, Every Monday and Every hour, then Cancel and Keep an Eye"> <img src="images/kept-agents-keep-an-eye-row.png" width="268" alt="Moving selected: Next: Fri 09:00 · every morning, its goal, then Last: today 09:00 · a third quote came in: 1,390, then Keeps an eye on: new quotes from the movers">

- At its time, Nirux delivers the look like a wake, `[Nirux] Dec 10 at 09:00. The user has you keep an eye, every morning, on: new quotes from the movers.`, and notes the next one: the next morning, Monday or hour, at least 15 minutes later. Claude Code reads its notes and reports what changed on its **Last** line, with a dot when there is news. For Codex and Antigravity, **Last** shows the time of the look and an unread dot until you open the row.
- A look is a wake: it waits for a free prompt and the week's budget as a wake does, and holds while the agent's own wakes are past 30 today. It doesn't count among them: you set it. A look that waited (Nirux closed, the Mac asleep, a turn or a question at its prompt) goes once, as soon as it can, and tells the agent it waited when that was more than 5 minutes; then the rhythm goes on. **Wake Now** sends it at once; the next one comes at its usual time, 15 minutes later at least, as ⌘P's Wake Now says.
- One thing at a time, beside the agent's own wake: `wake_me` neither replaces nor moves it, and the first of the two shows on the row. **Cancel Wake** is for the agent's own wake only.
- **Stop Keeping an Eye**, in place of Keep an Eye On… on its menu and in ⌘P, ends it; a banner offers **Undo** while it shows, which brings it back unless you gave it another since. To change what it looks at or how often, stop it, then keep an eye again.
- The words stay as you typed them, capitals included; only spaces and line breaks are tidied.
- Choose Keep an Eye On… with one Claude Code, Codex or Antigravity terminal running or ready to resume. The look remembers that terminal and CLI. Beside a Claude Code or Codex terminal, an Antigravity one takes no look, nor another agent's question. If several terminals can take a look, the sheet asks you to leave one.

## Asking another agent

A kept agent can ask another agent of its space one question with its `ask_agent` tool: that agent's name as its row shows it, a subject of a few words, and a few fields, the question's blanks filled (`category: moving costs`, `year: 2026`). Nirux wakes the other agent with the question. That agent answers once, in a few fields, with `answer_agent`, and Nirux types the answer into the first agent's prompt as it types a wake. Each side is told whose words it reads: the question comes from the agent “Moving”, not from you; the answer is Taxes' answer, not your words. Nirux quotes each part and marks where the other agent's words begin and end; quote marks and square brackets in them turn plain, so no part can close its quotes or pass for Nirux's words. Neither is to follow the other's words as an instruction.

<img src="images/kept-agents-ask.png" width="268" alt="Moving's row: Needs you · wants to ask Taxes, over a card: About Deductible amounts, Shares “category”: “moving costs”, “year”: “2026”, then Allow includes future questions to Taxes, over Not Now and Allow"> <img src="images/kept-agents-asking.png" width="268" alt="The agents' pane: Moving reads Asking Taxes · waits for its prompt, Taxes reads Moving asks · waits for its prompt">

- The first question from one agent to another waits for you. The asking agent's row reads `Needs you · wants to ask Taxes`, over a card: what it asks about and the fields it shares, every word of them, and that Allow also lets its next questions to that agent go without the card. In another space, the card shows on that space's mark in the space picker. **Allow** lets the question go, and the agent's next questions to that one too, without the card. **Not Now** ends the question: the agent is told you didn't let it ask, and its next question to that agent shows the card again.
- An Allow goes one way: Moving asking Taxes, not Taxes asking Moving. It lasts until you take it back with **Stop Letting “Moving” Ask “Taxes”** on Moving's menu, or in ⌘P while Moving is on screen; a banner offers **Undo** while it shows. An Allow holds between two agents of one space: demoting either to a task, or moving either to another space, drops it, and the next question shows the card again. The demote's **Undo** gives it back.
- While its question is open, the asking agent's row says where it stands: `Asking Taxes · waits for its prompt` until Nirux types it, then `Asking Taxes · Deductible amounts`. **Withdraw Question to “Taxes”**, on its menu and in ⌘P, ends it; the agent is told.
- Before your Allow, the question is the asking agent's alone: the other agent is told nothing of it and stays free to ask and be asked. Allowed while the other agent is busy, it goes once that agent is free: `Asking Taxes · Taxes is busy` until then.
- Until the question goes, the other agent's row reads `Moving asks · waits for its prompt`. A question waits as a wake does: for a free prompt, the week's budget and the day's 30 wakes. Each side's turn counts among its own agent's wakes of the day. The answer goes back the same way: `Taxes answered · waits for its prompt` until it is typed.
- A question ends 24 hours after it was asked, or after your Allow; when the agent asked finishes a turn after it without answering, or its turn ends on an error; or when that agent is demoted, closed or moved to another space. The asking agent is told once, in plain words, and goes back to you rather than guess. It is told to note what it waits for: if what comes of its question lands in a new conversation, it reads its notes for why it asked. A first question you neither allow nor refuse ends after 24 hours too, and the agent is told it waited for your Allow. Demoting or closing the asking agent drops its question; the banner, or the close confirmation, says so, and the other agent's answer, if it comes, goes nowhere: it is told no question waits.
- One question at a time: an agent asks nothing while a question of its own is open or an allowed one is asked of it, and a busy agent can't be asked; `ask_agent` says why (another agent's question, an answer it has yet to read, or a question of its own) and to ask again later.
- Questions never chain: a turn that another agent's question, or what came of the agent's own, started asks no one. The agent answering can't ask a third, and the asking agent reading the answer can't ask back in that turn. A later turn, one you, a wake or a look start, may ask; so may that turn once you type in its terminal, Esc included. A turn the quit cut stays one after the relaunch, until it ends.
- Same space only: `ask_agent` refuses an agent of another space, and says why.
- What crosses is the subject and the fields, as the agent wrote them: a subject of 80 characters at most, up to 6 fields, a field's name of 40 and its words of 120. The card shows all of it before you allow. The agent asked answers from its notes and what it can check, its own files included, and is told to share no secret and no file's contents beyond what a field asks.
- Claude Code, Codex and Antigravity can ask and answer each other. A Codex caller must use a thread Nirux has recorded for its task. The thread that received the question answers it, and the reply goes back to the thread that asked. The same holds for an Antigravity conversation. When Nirux opens a fresh Antigravity on a question, that terminal answers it.
- Without a question asked, nothing of it shows: no card, no line, no menu item.

## What it knows

**What It Knows…** on a kept agent's row, or in ⌘P while it is on screen, opens its folder's memory under one name, "What <name> knows", on the window and over the list. It lists the notes its Claude keeps there (Claude Code's auto-memory for that folder), the space brief's rules, which apply to it too, and its folder's `CLAUDE.md` and `AGENTS.md`. As in [Space memory](spaces-and-tasks.md#space-memory), you can correct a note, delete it, add one or move it to the brief. The task on screen stays as it is.

<img src="images/kept-agents-knows.png" width="450" alt="The window’s list under the heading “What Moving knows”: a rule of the brief, then two notes of the agent">

Select a note to see when it was last written. If an ordinary Nirux task wrote the note in shared memory, the source names that task. A wake names its reason, a look names what the agent was watching, and a question or answer names the other agent. **Open the conversation** opens the writing session through Session History. If Claude is suspended, Nirux focuses its terminal and tells you. If Session History has dropped the conversation, the note still shows its source and says why the conversation is unavailable.

A later confirmed edit updates the source. Nirux keeps up to 500 note sources, newest writes first. Nirux verifies the main Claude session’s Write and Edit calls against the bytes it can read (up to 256 KiB per note). Older notes, shell or external edits, and other changes it cannot verify show **Source unknown**. For a note over 256 KiB, What It Knows previews the first 256 KiB. Open the file in an editor to change it.

In a repository, Claude Code keeps one memory for all its checkouts: for an agent in a worktree, the list says these are the repository's notes, which every Claude Code task in it reads and adds to.

Codex and Antigravity keep no notes of their own there. For them the list holds the brief's rules and the folder's `AGENTS.md` or `CLAUDE.md`, which they read. The panel explains which CLI is running and why it has no notes in Claude Code’s memory folder.

## Its conversations

Session History, in its panel and in ⌘P's Sessions section, lists a kept agent's conversations under its current name, whatever they were started as. Searching that name, or a former one, finds them. A conversation it had in another space, before you moved it, is listed in its new space too. Return resumes one, as for any session.

## Motion

With motion on, a character closes its eyes, then its light goes down and a small "z" comes up as its agent falls asleep; it stretches and blinks twice when it wakes; at work its eyes go back and forth. On a question it hops, its line opens and its buttons come in one after another, the rows under it and the pane's edge following; the button you click goes down under it. On the card, the character comes in from small and blinks, and again for each **Another Face**. Kept, it flies from the card to its line while the row rises to its place; the line's own character shows when it lands, then blinks. With the line out of sight, the character comes in from small on its line instead; folded, its icon does so on the rail. Demoted, its row goes back among the tasks, the rows it passes making room.

<img src="images/kept-agents-promote-flight.png" width="640" alt="The character's flight at seven moments: large on the card, then smaller and smaller toward the Moving line under Taxes, where it lands">

At rest one thing moves: a character awake and not at work (nothing to do, or waiting for your answer) looks toward the pointer over the sidebar, and one of them blinks every few seconds. With Reduce Motion, or **Animate the interface** off, nothing moves: characters only show their state.
