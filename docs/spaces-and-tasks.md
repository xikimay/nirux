# Spaces and tasks

A space holds the work of one product or client. A task is a workspace that Nirux creates from your description, usually in a git worktree of its own: a second checkout of the repository, in its own folder.

## Spaces

**Space › New Space…** gives a space a name, a color and the repositories or folders its work lives in, one of them the default. A repository belongs to one space, and its worktrees open there whatever space is on screen.

The space picker at the top of the sidebar lists every space with its task count, amber while an agent there is waiting for you; an amber dot beside the space's name says that one waits in another space. `Option+Cmd+1…9` go to the first nine spaces, `Option+Cmd+Left` and `Option+Cmd+Right` to the previous and next.

**General** is the space every install starts with. It has no repository, comes first in every list and can't be deleted. A deleted space's workspaces move there.

### Space Settings

A space's settings are in the Settings window (`Cmd+,`), under Nirux's own: the sidebar shows the space's colour square and name, with a menu to pick another space, then a pane per topic. **Space Settings…** (Space menu, the space's menu in the sidebar) opens the window on the space's General.

| Pane | What it sets |
| --- | --- |
| General | name, color, repositories and folders, the default one, each repository's setup script |
| Defaults | the agent new tasks preselect, the Claude Code and Codex modes, the pull request follow-up (on by default), the Claude models (on by default), environment variables for new shells |
| Safety | what the space's Claude Code sessions are refused or trusted with ([below](#safety)) |
| Lead | the space's [Lead](#the-lead) |
| Brief | rules given to every Claude Code and Codex session the space starts |
| Memory | what agents know about the repository ([Space memory](#space-memory)) |
| Board | per repository, the base branch and the checks the [Board](pull-requests.md#the-board) uses |
| Templates | the task templates of the New sheet |

The agent picked in the New sheet overrides the space's default agent. The space's Claude Code and Codex modes override those of Settings, unless they are left on Same as Settings.

Environment values are literal (`$PATH` isn't expanded) and names starting with `NIRUX_` are reserved. They are kept in a file only you can read.

**Lead on Fable, subagents on Opus** (Defaults, on by default) sets the models of the Claude Code sessions the space starts from then on: every subagent runs on Opus, whatever its call or its agent file asks (`CLAUDE_CODE_SUBAGENT_MODEL` and `CLAUDE_CODE_SUBAGENT_MODEL_FORCE` in the terminal), and a new Lead conversation on Fable (`--model fable` on its launch line); a resumed conversation keeps the model it ran, so its cache stays. A model you pick for a task, or one of these variables set in the space's environment, comes first. Off, Claude Code picks as usual. **Task budget (7 days)** (Defaults, 25M by default, about what 9 tasks in 10 spent in a week) is a soft budget in the same weighted tokens as the Usage window: past it, a task's row turns its token count to a warning and says so, and Nirux stops typing its pull request's follow-ups until the week's spend falls back under it. Its card offers **Continue** (the budget no longer holds that task for 7 days), **Fresh start** (a new conversation with a handover, same agent and model, offered only while the task's agents rest; it lifts the budget too) or **Close…**. Nothing stops a turn. Off turns it off. Subagents have a soft cap of 5 per session: from the fifth, the row's token count turns to a warning, and its tooltip says to hand separate work to a task.

A repository's setup script runs once in each new worktree made for a task, before the agent starts, with `/bin/sh -e` and no input. A worktree made by **Existing Branch…** runs none. If the script fails, Nirux notifies you and the agent still starts.

Deleting a space deletes its defaults and setup scripts but keeps its brief.

#### Safety

Each Claude Code session the space starts gets a settings file with `--settings`. Claude Code adds it to your own settings, which Nirux leaves as they are. Each part has its own switch:

- **Trust this space's repositories in auto mode** (on): auto mode's `autoMode.environment` names each repository of the space, with where its `origin` pushes (host and whole path, its `pushurl` when set), as yours. Claude Code's own entries stay, unless your settings already list an environment of your own.
- **Refuse what can't be undone** (on): deny rules for the common forms, which hold in every permission mode, bypass included, also inside a longer command line such as `cd app && git reset --hard`, and with options before the git command (`git -C app …`). They cover reading or editing `.env` and `.env.*` files anywhere (`.env.example` too) and `~/.ssh`; `git push --force`, `-f` or `+branch` (`--force-with-lease` too), `--delete` or `-d`, `--mirror`; `git reset --hard`; `git checkout` or `git restore` of the whole folder (`.` or `./`, `git restore --staged .` too); `git checkout -f`, `git switch -f` or `--discard-changes`; every `git clean` with an option (a dry run `git clean -n` too); `git stash drop` and `clear`; and `git worktree remove`. git's shortened options (`--forc`) and grouped flags (`-uf`) get past them; in auto mode, its own safety check is still behind them.
- **Run commands in Claude Code's sandbox** (off): limits network access and writes outside the working folder, so builds that fetch packages or write caches may fail.

Below the switches, **Where you're still in the loop** counts the permission prompts and questions of the space's Claude sessions over the last 7 or 30 days, by tool and by what each prompt was about: the program a shell command runs (`swift build`), a fetch's domain, an MCP tool, a file inside or outside the folder. Nirux keeps these in the space's `loop.jsonl` for 30 days, without any command text, file contents or question; at 4 MB it stops counting until older lines go, and says so. A line is offered only for a command Nirux knows reads, builds or tests (`git status`, `git diff`, `git log`, `swift build`, `swift test`, `npm test`, `npm run <script>`, `gh pr view`, `gh pr checks`, `xcrun simctl list`…) or for a domain, after 3 prompts it would cover exactly: the command typed as that program alone, its options after the subcommand, so `git -C app status` or `rm x && swift build` count without offering anything. **Add** puts the line into the space's settings file: an allow rule (`Bash(swift build:*)`, `WebFetch(domain:…)`), or, for a domain only auto mode asked about, an `autoMode.environment` line. Nothing is added on its own; everything else, MCP tools included, shows "Nothing proposed: Nirux can't tell it's safe". **Lines you added** lists them, each with Remove.

A change reaches sessions as they start: a running session keeps the file it read. With every switch off and no line added, new sessions get no file, and the one earlier sessions name holds `{}`, so that restarting their column still works. A workspace opened from outside Nirux (a `nirux://` request) gets none of it, like the space's other defaults. When `defaults.json` can't be read, each switch takes its safe side (no trust, deny rules and sandbox on), and the tab says why. Codex, Antigravity, Gemini CLI and OpenCode don't read this file.

## Starting a task

`Cmd+N` opens the New sheet, titled **New in \<space\>**. The same sheet opens from `New…` in the command palette and the Workspaces menu, and from the sidebar's `+`.

Describe the task and press **Return**. The line under the description says what you get: the repository, the agent, and where the new branch starts from. **Cancel** keeps your text for the next New sheet of this space.

In a space with a [Lead](#the-lead), the sheet is titled **To the Lead of \<space\>**: Return sends your text to the Lead, and you stay where you are. The Lead starts a task for it, or passes it on to one that is open. **About “\<task\>”** tells the Lead what you had on screen; uncheck it when your message is about something else. While the Lead works, your message waits for the end of its turn, across a relaunch too, and the Lead's row says so. If a Claude Code Lead ends that turn on a question to you, your message waits for your answer. If the Lead can't read it any more (you closed it, for example), the text comes back in the next New sheet. **Start Directly** gives you the sheet described here instead, to start the task yourself. With the Lead on screen, `Cmd+N` opens that sheet at once.

**Options** holds the repository (in every space but General), the agent, a template and the settings below. It opens by itself when it needs an answer from you, such as the repository of your first task, and for a task your Lead proposes. For Claude Code, Codex and Antigravity, the effort menu sets how hard the agent works on this task, from Low for a small, clear change to Max: Default leaves it to the agent's own settings, and the task keeps its effort after a relaunch. **Effort** in the task's ⋯ menu changes it for the agent's next start. A Lead's `start_task` can set it too. With Claude Code, **Use Chrome** lets the task's agent drive your Chrome through the Claude in Chrome extension: Nirux starts every Claude of that task, after a relaunch too, with `--chrome` and with Code Mode off, since Code Mode turns Claude in Chrome off. Only your tick turns it on: sub-tasks and tasks an agent starts never get your Chrome. The first line suggests the branch shown in the sheet: `fix/…` when the template is about a bug or the description starts with a word such as "Fix", "Bug" or "Crash", `feat/…` otherwise. The branch keeps the words that say something (no "the", "a", repeated words or an opening "can you"), takes a branch the line asks for, such as "(branch fix/labels)", and reads a GitHub pull request link as its number. At Start, Haiku can turn the description into a short English title and goal while Git fetches. The title names the workspace and suggests its branch or folder. An explicit branch or leading short name in the description wins. For example, `stale-labels — labels stay stale` keeps `feat/stale-labels`. After a failed fetch, starting again with the same naming input reuses the first Haiku call. If Haiku is unavailable or takes over five seconds, Nirux uses the first-line suggestion. **Edit** lets you name the branch or folder yourself and skips Haiku. You can turn off model naming in **Settings › General**. Return starts, `Shift+Return` adds a line, and `Cmd+Return` starts from anywhere in the sheet.

**Start** then does four things:

1. It fetches the branch the task starts from: the base branch set for that repository in Space Settings › Board, else origin's default branch, else its `main` or `master`. When `origin` has none of these, the task starts from the main checkout's HEAD, and the sheet says so.
2. It creates a worktree next to the repository's main checkout, on a new branch. The folder is named `<main folder>.<branch>`, with `/` replaced by `-`.
3. It writes a handover file in the worktree (`.claude-handover.md`, `.codex-handover.md` or `.agy-handover.md`) with your description and the template's text, and keeps that file out of git.
4. It opens a workspace named after the task and launches the agent, told to read the handover file.

Nirux starts the task's agent as the command of its terminal's shell, as **Resume with…** does: the shell reads your startup files (your PATH, your rc), runs direnv's hook if they installed it, then runs the agent. Nothing is typed into the terminal, whether or not the task is on screen. A question your startup files ask (a passphrase, compinit's `[y/n]`) waits for your answer in that terminal; past 15 seconds the task's row says "claude waits on your shell's startup · Show", and Show brings the terminal forward. When the agent exits, a shell of yours takes the terminal (your startup files run again for it); Ctrl-C in the startup files gives you that shell too. If the shell reaches its own prompt or ends without the agent (its CLI missing, a startup that runs `exec tmux`), or the agent ends within 3 seconds, the row says "claude didn't start · Start again" until an agent runs there, Nirux alerts you as for an agent that exited mid-turn, the Lead's `list_tasks` says so, and the Lead that started the task is told in its prompt, once per launch. If a Claude Lead has an unsent draft and no waiting hook, Nirux holds the notice for up to an hour. If shell startup blocks a session resume, History reserves its column for up to ten minutes. The startup message stays on the row while the shell waits. If the conversation has since opened in another column, Start again focuses that column. Otherwise, Start again runs the launch in a new shell, without the setup script once that began, only while nothing you started runs in that terminal. With tcsh or csh as your shell, zsh runs the launch (it reads zsh's startup files, not your .tcshrc or .login), then your shell takes the terminal. Each outcome is written to the system log (`log show --predicate 'subsystem == "com.xikimay.nirux" AND category == "launch"'`).

If the fetch fails, the sheet says why, and a second **Start** uses the branch as last fetched. A branch name that already exists, locally or on a remote, is refused, and the sheet stays open with the error.

**Close** hides the sheet while a long checkout runs. The workspace opens when it is ready, and the sheet comes back if the checkout fails.

With the description empty, **Start** opens a plain workspace instead: a shell in the repository's main checkout, or in your home folder when **No Repository** is selected.

**Existing Branch…**, in Options, lists the repository's worktrees, then its local branches and origin's that have none. Picking a worktree opens it. Picking a branch creates its worktree and opens a shell there.

### Waiting for another task

With **Starts tasks without asking** enabled, the Lead can pass `after` to `start_task`. The sidebar shows the new task and the pull request it needs. When that request merges, Nirux fetches the repository’s base branch, creates the worktree and starts the agent in the same row. The description and template survive a relaunch. The Lead gets a stable `task:<id>` when it queues the task and can find it again in `list_tasks`. When a waiting task shares a name with another task, use this ID to change or close the intended task.

The Board lists each waiting task immediately after its dependency, in the same repository section, in both sidebar and progress order. When the dependency is gone, the waiting task appears in its intended repository if available.

If the dependency closes without a merge or the worktree cannot start, the row reads **Needs you** and gives the reason. Choose **Start Now** to fetch the base and try now, or ask the Lead to change the dependency with `set_task_after`. Closing the waiting task drops its scheduled start.

### Sub-tasks

**New Sub-task…**, in a task's `⋯` menu and the Workspaces menu, opens the sheet under that task. The sub-task starts in the task's repository, from the same base branch as any task, or in a folder inside the task's own folder for a task without a repository. It lists right under its task in the sidebar.

A task's Claude Code agent can start sub-tasks itself, with the `start_task` tool Nirux gives it, when you ask it to split the work. A sub-task it starts opens behind what you are doing. It reports to that agent even with Mission handoffs off: its questions and its result are typed into the agent's prompt (see [Missions](missions.md)). With its tools, the agent lists its sub-tasks, gives one more work, answers their questions, or hands a question it can't settle to you: the sub-task's row then turns amber with its reason.

- There are two levels at most: `start_task` refuses to start a sub-task from a sub-task, and a worktree the `nirux-worktree` skill opens from a sub-task lists under that sub-task's task, beside it.
- A task runs at most six sub-tasks at once. Only those that report to it count: not archived ones, not those that reported their result, and not those you started under it yourself.
- When **Starts tasks without asking** is off in Space Settings › Lead, the agent's sub-task opens in the sheet, filled in, for you to start, once any sheet already open closes. The agent hears what you did.
- Each sub-task reports to the agent that started it: another agent of the same task doesn't see its questions.
- A workspace opened by a link from outside Nirux gets no such tools.

### A task queues its own pull request

A task's Claude Code or Codex agent, a sub-task's too, can put its own pull request in the space's [merge queue](pull-requests.md#the-board), with the `queue_pull_request` tool: the open one of the branch its folder is on. Nirux checks it as it does for the Lead; when it can't be merged as it is, the agent hears why.

- **Off by default**: the pull request is only proposed. It joins the Board's list and the Lead hears of it. Nirux asks you on [the card](#the-lead) once the pull request can go, with those of other tasks: one click merges them in one train. If you allowed the Lead to start the queue, it decides instead, and no card shows.
- **Allow tasks to queue their own pull request**, in Space Settings › Lead, lets Nirux merge it without your click, always in a train, and never without a code review that ran to its end on its last commit: one pushed to since leaves the list, and its agent hears to review it again and ask again. Nirux doesn't check what that review was asked to read: one of a single file counts too. The Lead's queues and yours still ask for a review on the branch only. It is its own switch: what you allow the Lead isn't given to tasks. Turning it off, or [its end](pull-requests.md#not-being-asked-for-a-while), holds those still waiting, and stops a queue that has one of them before its next merge. One you said no to isn't merged this way: Nirux asks you on the card. Builds of Nirux that can't merge, and repositories that can't take a train, only propose.
- **One train for several tasks**: an idle queue starts 10 minutes after the last task asked, and 30 after the first at most. While a train runs, they ride the next one.
- **Your list stays yours**: while you prepare a queue, Nirux doesn't touch its list, and the tasks' pull requests join the train you start. After a Stop, a queue that stopped by itself, or a quit while one ran, none starts until you or the Lead start one, or you [allow it on a card](pull-requests.md#not-being-asked-for-a-while); the Lead hears which pull requests wait.
- The agent ends its turn, and gets one line when its pull request is merged, leaves its train, or the queue stops by itself. A queue you stop tells it nothing. In a [squad](squads.md), one agent asks for all of them, and that one gets the line.

### Tasks without a repository

Research, writing or a one-off script need no repository. Pick **No Repository**, the last item of the repository menu. Tasks in General, and in a space without a repository, always start this way.

Nirux then makes a new folder named after the task in `~/Nirux Tasks` (Settings › General picks another place) and starts the agent in it, with no git, no branch and no pull request. A name already taken gets ` 2`, ` 3` and so on. Closing a task yourself keeps its folder. When the Lead closes a task, it can move the folder to Trash.

Claude Code, Codex and Antigravity ask whether to trust each new folder, and the row reads `Needs you · Trust this folder?` until you answer in its terminal. Trusting `~/Nirux Tasks` once in Claude Code covers every folder in it. Antigravity trusts exact folders, so it also asks in each new worktree.

### Agents you keep

Any task but the Lead can be kept as an agent with **Promote to Agent…**: its row stays on top, it can ask Nirux to wake it later, and **What It Knows…** opens its notes. A code task keeps its branch and pull request, which merge as a task's; once merged, nothing closes it or cleans up its worktree. See [Agents you keep](kept-agents.md).

### Templates

A template is text added to the handover file. Each space has its own templates, edited in Space Settings › Templates. A new space offers three: Bugfix, Feature (full review cycle) and Investigation (no code).

## Closing a session

**Close Workspace**, in a row's `⋯` menu, or `Cmd+W` on its last column, always closes it. When something is running, Nirux asks first and names what ends: a working agent, text typed at its prompt and not sent, unsaved edits. The worktree stays on disk. Right after, a banner offers **Copy Text** when Nirux could read what was typed, which it can for Claude. Closing the last workspace opens a new one in its place.

Two sessions stay until you decide otherwise, and a banner offers the way out: the Lead (**Turn Off Lead…**) and a task that Nirux Cloud holds (**Resume Here**).

**Close Finished Tasks…** lists the tasks whose work is over. Those with nothing left to lose start checked. Check any other to close it too: its line names what goes. **Undo** brings the closed ones back for a minute.

## Cleaning up merged worktrees

When a task's pull request is merged, its row reads `Merged · #39`, with **Clean up** at its right while the pointer is over it. The click closes the workspaces open in it and waits for their programs, and any other program working in the folder, to end. Then it removes the worktree folder and its local branch. The same action is **Clean Up Worktree…** in a workspace's `⋯` menu.

**Clean Up Merged Worktrees…** in the command palette does it in bulk. It lists every worktree a workspace is open in, plus the other worktrees of the same repositories, and inspects them all. Worktrees that are ready, open in a workspace, with idle agents and in the folder made for their branch come selected, and the selected ones are cleaned up one at a time. A worktree whose pull request isn't merged reads `Not merged yet` in grey, and a real blocker reads as a warning, after ⚠︎.

### What Nirux checks first

Nothing is merged, pushed or fetched, and the remote branch is never touched. A worktree is cleaned up only when all of this holds:

- GitHub reports its branch's pull request as merged. The pull request's state counts, not git ancestry, so squash merges qualify.
- The branch has no local commit that the merged pull request lacks.
- Nothing is uncommitted or untracked, apart from the handover files and `.claude/settings.local.json`.
- No other worktree lives inside it, and it isn't locked.
- No editor tab holds unsaved changes to a file in it, and no agent of another workspace runs from inside it.

When a check fails, the refusal names the files that block.

### What happens to ignored files

Git would delete ignored files with the folder, so Nirux moves them to the Trash first, in one "\<folder\> leftovers" folder per worktree. Build output such as `.build/`, `node_modules/` or `DerivedData/` is deleted instead. The confirmation lists these files and the agent sessions that closing the workspaces would end. Return cancels it.

Just before git deletes the folder, Nirux reads it once more: a file written since the confirmation, even under a listed name, stops the cleanup and everything goes back. A listed file written again keeps its confirmed copy in the Trash. Nirux never forces the worktree's removal. If git refuses, the cleanup stops, shows git's message and puts the leftovers back. If only the branch deletion fails, the folder is gone, the branch is kept and the leftovers stay in the Trash.

### Without GitHub

In a repository with no github.com remote, or when gh is missing or signed out, no pull request can bring a task in. A task in a worktree there has two more items in its `⋯` menu:

- **Keep in Project…** asks "Merge feat/x into main?", naming the branch checked out in the repository's main folder, and merges the task's branch into it with a merge commit. Nothing is pushed, and the task stays open. It refuses, changing nothing, when the task or the project has uncommitted changes, a merge or rebase is under way, either has left the branch it named, git finds a conflict, or a file git doesn't track stands where the merge adds one. The merge commit is made without the pre-merge-commit and commit-msg hooks and isn't signed; the post-merge hook runs as for any merge.
- **Discard Task…** says what goes first. It then ends the task's sessions, moves its folder to the Trash with everything in it, and closes its workspaces. Its branch is deleted only when the project's branch holds all of it. If the branch moved meanwhile, or the folder can't go to the Trash, nothing moves and the task stays open, its sessions ended.

## Space memory

**Space Memory…** (command palette, or Space Settings › Memory) lists what agents know about the workspace's repository, whichever file holds it:

- the space brief's rules, always applied;
- the repository's `CLAUDE.md` and `AGENTS.md`, read-only here;
- Claude Code's auto-memory, shared by every worktree of the repository and read when relevant.

You can search the list, filter it by scope and follow `[[links]]`. Return opens an item's file at its line. A switch moves an item between **Always** and **When relevant**. Items can be added, edited and deleted, and a deleted memory goes to the Trash.

### Knowledge

**Knowledge** (`Ctrl+Cmd+K`, or its row in the sidebar) shows the space's bricks: facts about your code that the Lead proved and you validated, and what you told an agent to keep. Every agent of the space gets what you kept as it starts, and a brick about your code when it opens a file the brick is about.

Proposals wait at the top; no agent gets one before you validate it. Under them, each brick sits on the one it rests on, and piles with a broken proof come first. Select a brick to see its proofs, retire it, or say it is still true. Every decision can be undone with `Cmd+Z`.

### Conversations Nirux keeps

Claude Code deletes a conversation 30 days after its last message. Nirux keeps a compressed copy of each Claude conversation started in its terminals, an hour after it goes quiet, for a year, so the reasons behind the code an agent wrote aren't lost with Claude's copy. The copies stay on your Mac, readable only by your account, in the space's folder (`~/Library/Application Support/Nirux/projects/<space id>/conversations/`); nothing is sent anywhere. Beside each copy, Nirux keeps what you typed and what Claude answered as plain text, so that agents can search a year of conversations in a fraction of a second (`history_search`); it goes with the copy. When `cleanupPeriodDays` in `~/.claude/settings.json` keeps conversations less than 30 days, Nirux keeps its copies no longer. To stop the copies, turn off **Keep conversations** in Space Settings › General: the line under the switch says how much room the space's copies take, and turning it off offers to remove them. Deleting the folder alone doesn't stop them: within the hour, Nirux copies again every conversation Claude Code still holds.

## The Lead

A space can have a Lead: a Claude Code session, pinned at the top of the sidebar, that starts tasks for you and follows them. Turn it on with **Start a Lead** in New Space…, or in Space Settings › Lead: a new space starts with **Lead and team** off, so turn that on first, then the **Lead workspace** switch. Once the team is on, an empty space offers Start a Lead too, and `Ctrl+Cmd+L` goes to the Lead, or starts one when the space has none. The Space menu shows Lead and Restart Lead while the space has one. General can't have a Lead.

The Lead and what serves it (the Board, the merge queue, the day plan and the daily pass) wait behind one switch per space, **Lead and team** in Space Settings › Lead. A new space starts with it off: none of them shows in the menus, the palette or the sidebar until you turn it on or start a Lead. Spaces made before the switch existed keep it on. Turning it off closes the Lead, after asking, and the space's Board; while one of the space's merge queues runs, it stays on until you stop that queue on the Board. Agents already running keep the tools they started with; a day plan tool then answers that the plan is off.

The Lead can start tasks, send messages to any task of the space (yours and sub-tasks too: those that don't report to it get them marked as the Lead's, and keep asking whoever started them), answer its tasks' questions or hand one to you, propose a merge queue, and note each task's next step and blocker, in a few words each (60 characters at most). It also tidies the space's list: it moves tasks up or down, renames them, puts one under another or takes it out, reads a task's last message, interrupts a task's turn (as Esc), and closes finished ones, yours too. A closed task's worktree and branch go only when its pull request is merged, after the checks of Clean Up Worktree…; a task without a repository has its folder moved to the Trash. It never closes a task you have on screen, whose agent is working, or that has unsaved editor changes or a program running. Text typed at the agent's prompt and not sent doesn't keep the task open: the Lead is told that text went, not what it said, and a banner tells you once you are in Nirux. It can also hold a message for a task until another task's pull request merges ("build the UI on the API" once the pull request adding that API lands), or its own ("push the next one" once the queue has landed this one). The task's open row, and the tooltip of any other, says what it holds ("After #651 merges · a message from the Lead"), the message goes as the Lead's message once the merge shows, Nirux in the background too, and the Lead hears that it went. One that can't go then (no agent to take it yet) is tried again every 10 minutes for a day. If that pull request closes without merging, or either task closes first, the message isn't typed and the Lead hears why. The Lead can take back a message, held or waiting for the task's turn to end, until Nirux types it, or replace an answer of its own; a task's question or result names the messages it hadn't got yet. When you ask, the Lead also lists, creates, edits and deletes spaces, looks at another space's tasks, and moves a task, with its sub-tasks, to another space. Deleting a space asks you first, and it never deletes General, its own space, the space on screen or one with a Lead or a running merge queue, never takes a repository from a space with a Lead, and never moves the task on screen or one still reporting to someone who stays. Otherwise it works within its own space. Its rules are written down in the design record [Spaces, anchors and the Lead](design/spaces.md#the-lead).

When the Lead or a task's agent starts a task, Nirux also tells it which tasks someone else started in the space in the last eight hours and that are still open: their title, goal, branch, who started them and when. When you ask two agents for the same work, the second one sees it as it starts.

A task whose conversation grew into the coordinator's can take over: **Promote to Lead…**, in the task's ⋯ menu or ⌘P, resumes its Claude conversation as the space's Lead, in the space's checkout, after you confirm. Chrome stays with a Use Chrome task: the conversation goes on as the Lead's without its Chrome tools, and the confirmation says so. The task's effort stays with it too: the Lead works at your own setting. The current Lead's session ends and stays in Session History. The Lead's tasks, their questions and results go on to the promoted conversation. The task keeps its worktree, branch and pull request, and its row stays with no agent ("Its conversation is now the Lead's."); **Resume with…** starts a new worker there if code work remains. Its sub-tasks become the Lead's tasks, their questions and results going to it. It waits for the task's agent to rest (no turn, dialog or draft), and never takes a sub-task. A Codex or Antigravity task can't move its conversation: the Lead starts a new one with that agent, handed the task's request, progress and conversation, and the task keeps its worker. A space with no Lead gets one this way.

By default, the Lead asks you before it merges, on a card: click `Needs you · Merge #12 …` on the Lead's row, or the question in the list that `1 needs you` opens at the top of the sidebar, or press `Cmd+J` once no agent waits for you. The card names each pull request, its checks and what to know first. Untick those you don't want, then click **Merge** or **Not Now**, whenever you like; **Review…** opens the merge queue's sheet. Nirux reads GitHub again at your click and merges only the versions you saw: after a push, it asks you again. A version you said no to isn't asked again for 90 days, unless you bring it up with the Lead. What tasks propose joins the same card. Once you agreed, the row says so, with **Undo** until the merge is asked for ([Taking a yes back](pull-requests.md#taking-a-yes-back)). Turn on **Allow Lead to start the merge queue** in **Space Settings › Lead** to let it start green PRs directly, all but [those you said no to](pull-requests.md#saying-no); turned off, its queue stops before the next merge. Only your click turns it on: there, on [a setup card](getting-started.md#ask-an-agent-to-set-nirux-up), or for 30 days with [**Always…**](pull-requests.md#not-being-asked-for-a-while). Workflow changes, incomplete file lists, conflicts and dry runs still need your review, in the queue's sheet. Recording a clean Lead review with `record_review` (empty `findings`) also marks the local code review pass on the task's current HEAD and branch. If your tasks use agents without local `/code-review` hooks (such as Codex or Antigravity), you can also opt in to **Allow without local code review** under that switch: Lead auto-start then ignores only the missing local review pass while keeping GitHub checks, mergeability, workflow safety and post-merge health enforced (the Board and manual confirmation sheets still show `No code review yet`). Ask the Lead for progress with `merge_queue_status`, even with the Board closed. With the switch enabled, you can ask the Lead to stop a queue running in this Nirux instance (`stop_merge_queue`) or replace an idle Board selection (`queue_merge` with `replace: true`). What the Lead queued itself, it can queue again without asking after a failure, or once you reopen Nirux after a quit or a crash, until you change the list, open its confirmation sheet or press Stop. **Stop Queue and Quit** doesn't count as Stop: press Stop before you quit to keep the list yours. A stop lets the current GitHub command finish and records **Stopped by Lead** in the journal. You can also stop a queue from the Board or the status bar. Tasks have [their own switch](#a-task-queues-its-own-pull-request).

### The daily pass

Once a day, after 06:00, Nirux asks the Lead to look back at the space's day. The Lead reads:

- what its reviews found, by kind (it records each review it sends);
- the pull requests merged and their review rounds;
- CI failures and reruns;
- what agents flagged in their environment (a broken tool, a sign-in that expired);
- Mission messages held, given up, withdrawn or crossed;
- your answers.

It then proposes the rules that would have spared that friction, through `Rule proposed` and **Review** on its row. Nothing reaches the brief without you.

Nirux asks only when something happened, and only once the Lead has been idle for 30 minutes and you have been away from Nirux for 10. For a day after, the Lead's row, or its tooltip while a proposal waits for you there, shows what the pass read ("Daily pass · 6 PRs, 1 flaky test, 2 rules proposed"), and its reply in its terminal says why. Turn it off or change its hour with **Daily pass** in Space Settings › Lead. You can also ask the Lead for a pass at any time.

**Review checklist** (Space Settings › Lead, on by default) gives each `/code-review` and `/premortem` in the space, as its reviewer starts, the kinds of finding the Lead recorded in two tasks or more over the last 30 days, with their pull requests and latest finding. Nothing is added to sessions otherwise. It works with Claude Code only; when `/code-review` runs start without the list, the daily pass gives the counts. Turn it off with the same switch.

**Group task results** (Space Settings › Lead, on by default) saves the Lead a wake per finished task: the results its tasks report within 3 minutes of the first one reach it together, in one message (or together through its Claude hook). Questions never wait.

### A heavy or cold context

Every message a Claude session sends reads its whole context again. Once a Claude column is at rest (its prompt waiting, no dialog, no question to you) with 280k of context or more, its open row says so, with **Choose…** at its right; a closed one has it under the pointer, a Lead's or an agent's in its `⋯` menu: **Compact** (Nirux types `/compact`, never after a draft) or **Fresh start** (a new conversation on the same model, handed the task's request, progress and next step; for the Lead, Restart Lead, which asks first). The same offer comes from 150k once the session has been idle for an hour: its cache expired, so its next message writes the whole context again. Nirux never chooses for you there.

The Lead is the exception, behind **Fresh start after an idle hour** in Space Settings › Lead, on by default: a Claude Lead idle for an hour with 200k of context or more starts a new conversation by itself, unless it holds something that conversation would lose: a draft, a dialog, a question to you, a task's question it hasn't answered, or a merge queue it started. The new conversation is handed the last entry of the previous one and where to read the rest in Session History; its tasks, questions and brief stay.
