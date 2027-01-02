# Agent status

Nirux shows what each agent is doing, tells you when one needs you, and brings agents back after a restart.

## Supported agents

| Agent | Started by Nirux | Status |
| --- | --- | --- |
| Claude Code | yes (`Cmd+N`, `Open Claude Code`) | exact, from hooks |
| Codex | yes (`Cmd+N`, `Open Codex`) | the end of a turn is exact; "working" is estimated from terminal output |
| Antigravity (`agy`) | yes (`Cmd+N`, `Open Antigravity`) | exact, from what it reports (OSC 7501): working, waiting for you and why, done |
| Grok Build (`grok`) | yes (`Cmd+N`, `Open Grok Build`) | estimated from terminal activity and the folder trust prompt |
| Gemini CLI, OpenCode | no, start them in a terminal | estimated from terminal output |

For [Grok Build](https://docs.x.ai/build/overview), sign in on first launch and use `/usage` to check your quota. After a restart, Nirux resumes a session it can identify uniquely. Otherwise it starts a new one. Choose Claude Code, Codex or Antigravity for the Lead or to receive automated Mission messages.

Settings › Agents sets the permission and sandbox mode Claude Code, Codex and Antigravity start with. For Claude Code, **Claude Code default** passes no flag, so a session follows `permissions.defaultMode` in your Claude Code settings, else starts in Auto where auto mode is available; **Manual** asks before edits and commands. Antigravity starts in **Auto** (`--mode auto`). Pick **Antigravity default** to use your `settings.json`, or override the global choice in Space Settings › Defaults. Antigravity starts without the space’s brief. Nirux terminals set `AGY_CLI_OSC7501=on`, so that agy reports its state; an agy that doesn't is followed from its output.

## Status hooks

Claude Code can run a command when a turn (one prompt and the work that follows) starts, stops or asks for permission, and Codex when a turn completes. Nirux adds itself as one such command. The installed app writes to these files when it starts its first agent, then at every launch:

- `~/.claude/settings.json` gains `hooks` entries that run `Nirux --hook claude` on session start, prompt submit, tool use, permission request, notification, subagent start and stop, stop and session end. When every `claude` a Nirux terminal could run is recent enough, two more: a turn that ends on an API error (2.1.78 or later) and a tool call auto mode refused (2.1.89 or later). Your own hooks are kept.
- `~/.codex/config.toml` gains a `notify` entry that runs `Nirux --hook codex` when a turn completes. If you already have a `notify`, Nirux leaves the file alone.
- `~/.gemini/config/hooks.json`, once Antigravity has run on the Mac (`~/.gemini/antigravity-cli` exists when Nirux launches), gains a hook named `nirux` that runs `Nirux --hook claude --agy` (also written when Nirux starts an agy; `"enabled": false` in that hook turns it off). `SessionStart` and `Stop` tell Nirux which conversation each column runs, so that it can resume it, and which [subagents](#several-agents-in-one-session) are at work, which the end of an `invoke_subagent` call names. The first `PreInvocation` of a conversation tells the model how to keep a fact when you ask it to, and in an [agent you keep](kept-agents.md#wakes) how to note a wake or ask another agent. When the space serves [knowledge bricks](design/knowledge-bricks.md#reaching-agents), `PostToolUse` picks those about the file a tool just used, and the next `PreInvocation` hands them to the model with the space's facts. None of these events reports the agent’s status. Your own hooks in that file are kept.

These files are global, so every Claude Code, Codex and Antigravity session on the Mac runs these entries. Each entry first tests `NIRUX_AGENT_UUID`, a variable only Nirux terminals set, and does nothing anywhere else. Symlinked config files are updated in place and the link is kept.

A Claude Code session started before the hooks were installed gets estimated status until it restarts.

To keep Nirux from writing the hooks, launch it with `NIRUX_SKIP_HOOK_INSTALL=1` in its environment. To remove them, quit Nirux, then delete the hook entries that contain `--hook claude` from the first file, the `notify` line that contains `--hook codex` from the second, and the `nirux` hook from the third. A launch without that variable adds them back.

## What you see

Each agent's column carries a light at its edge:

- green and breathing while the agent is working;
- amber and pulsing while it is waiting for you;
- red when it stopped on an error;
- one sweep when Claude Code or Codex reports the end of its turn.

When an agent that is waiting or stopped on an error is out of view (a column scrolled away, another workspace), the window's edge on that side lights up. The command bar counts the agents waiting for you, and `Cmd+J` goes to them and to those stopped on an error.

With **Settings › Appearance › Animate the interface** off, or macOS's Reduce motion on, the same colors show without moving.

While Nirux is in the background, it also sends a macOS notification (a click focuses the right workspace and column) and shows on its Dock icon how many workspaces need attention.

## Several agents in one session

A session can run other agents beside its main one: subagents, or a Claude Code skill that runs as a fork. Its row then counts them: `2/3` is three agents, the main one included, two of them at work. The open row lists each by its name, or its type, with its state: working, needs you, or at rest (a main agent whose turn is over). An agent that ends leaves the list, and a session with its main agent alone shows no count and no list. The row reads `Working` while any of them works, even once the main agent’s turn is over. These go by the main agent alone: other spaces’ rings, `Cmd+P`, the Dock badge and the merge queue.

Click an agent’s line on the open row to see what it does. Its conversation takes the place of the terminal in the session’s column: what it was asked, what it writes, and each tool it runs, as it goes. The terminal goes on underneath, and no key you press reaches it. `Esc`, **Main agent** in the column’s header or its line on the row brings the terminal back, and `Cmd+J` does when an agent there needs you, which a band says meanwhile. The text is there to read, select and copy, not to answer. An agent that ends while you look stays, marked `ended`, until you leave. After a restart the column shows its terminal.

Nirux reads all this from the file each CLI keeps of the agent on your Mac, and an agent whose file it can’t find has a line you can’t click. What the tools returned isn’t shown, nor what a Codex agent was asked: Codex keeps that encrypted. Of a very long conversation, Nirux shows the end.

Claude Code and Antigravity report their agents through the hooks above. Codex writes them in its session files, which Nirux reads while Codex runs. Two cases don’t show: a session that Claude Code’s `/fork` opens in the background, and an Antigravity subagent sent another message once it was done.

## Agents that wait or stop

`Cmd+J` goes through all of these: first those you have not seen on screen yet, then those that still stand, the longest wait first in each.

- **A question at the end of a turn.** When Claude Code needs a decision, information, access or approval to continue, its row stays amber and shows the request, with **Reply…**, and **Yes** and **No** when either answers it. When the question names a choice ("which", "option") and the message lists the choices right next to it, the row shows them above the question. Clicking the row, or looking at its column afterwards, takes nothing away: it stays until you answer (on the row, in the notification or in the terminal) or the agent moves on. Optional offers after completed work stay quiet. If you are already looking at the column, a required reply stays on the row without a notification. An open dialog takes priority. [**Dismiss**](#dismiss-what-needs-you) takes it off the row without answering.
- **A question dialog.** When Claude Code asks with its question dialog, the task's row shows each of the dialog's questions whole (it can hold several) with every option it lists, numbered as in the terminal. A dialog too tall for the sidebar gives way by steps: each description cut to two lines, then the options' labels alone, then the first questions and how many more the terminal shows; the tooltips have the rest. The column you are looking at shows its dialog's line only. The row doesn't answer it: click the questions to bring the dialog's column up and answer there. The questions stay on the row while you answer in the terminal, until the dialog sends its answers or Esc or Ctrl-C closes it. An MCP server's form stays the same way until it is sent or closed. An Esc that only leaves a text field of the dialog (as in Claude Code's vim mode) takes it off the row until you send it.
- **A long wait.** A Claude Code permission or question left open longer than **Settings › Agents › Flag unanswered requests after** (10 minutes by default) keeps its row amber and notifies once. On the row of the workspace on screen, `waiting 2h05m` shows next to its column.
- **An API error.** After a Claude Code turn that ended on an API error, the row reads `Stopped · API error`. For transient errors (overloaded, server error) a **Resume** button at its right types `continue`, on your click and once Claude Code is back at an empty prompt. Nirux types it without a click in three cases only: a reply [your Mac’s sleep cut](#after-the-mac-sleeps), one [a lost connection cut](#after-a-lost-connection), and one a sign-out cut, [once you signed in again](#when-claude-is-signed-out). The row says what such a reply waits for (`Stopped · API error · Goes on once the network is back`), then that it went on, until its turn ends (`Working · went on after a lost connection`). Nirux learns of these errors only when it can read the version of every `claude` a Nirux terminal could run, and each is 2.1.78 or later.
- **An exit mid-turn.** A `claude` that died during a turn gets an overlay that resumes its conversation in the same permission mode.
- **A silent turn.** A Claude Code request can hang without an error. When a turn waits on the model with no sign of life (no hook event, no new line in its transcript) for as long as **Settings › Agents › Flag unanswered requests after**, and 20 minutes at least (20 minutes with that setting off), while its transcript ends on a prompt or a tool result rather than on Claude's reply, its row reads `Silent for 4h45m` in red instead of `Working` and notifies once. A tool still running (a long build), an open dialog or an Esc you pressed is no silence, nor is time the Mac spends asleep. **Interrupt**, at the right of its row, presses Esc in its terminal (never Enter) while that silence lasts. Claude Code gives back a prompt it hadn't answered, ready to send again; after a tool call the box stays empty. Interrupt isn't offered where Esc could land elsewhere: a turn Claude started by itself, or keys typed at its prompt since.

## Dismiss what needs you

A row can stop saying that something needs you without an answer from you. The count at the top of the sidebar goes down, no agent is told anything, and only something new asks again, also after a restart.

| The row says | To put it aside |
| --- | --- |
| A question at the end of a turn | **Dismiss** beside its answers, or **Dismiss Question** in the row's menu. Archiving the task does it too |
| A question from a [task](missions.md) or a [squad](squads.md) | The same. The question still waits: select the row and click `Dismissed · …` to answer it |
| A squad that stopped after a long talk | **Dismiss Question** in the row's menu. It stays paused until **Go On** |
| What an [agent you keep](kept-agents.md) had asked before a restart | **Dismiss Question** in the row's menu. Its conversation still has the question |
| [Automatic follow-up](pull-requests.md) that stopped | **Dismiss Follow-Up Notice** in the row's menu. Follow-up stays stopped |
| `Launched with older options`, on the Lead | **Dismiss Relaunch Notice** in the row's menu, until the options change again. **Relaunch with New Options…** stays there |
| A card of Nirux's: a merge, a setting, a rule, an agent that wants to ask another | **Not Now** on the card, which tells the agent no |
| A permission, a plan to approve, a question dialog, a folder to trust | Nothing: the agent can't go on until you answer |

## After a restart

Nirux saves each agent column's session: the launch mode and the Claude Code session ID, Codex thread ID or Antigravity conversation ID. After a restart, each column resumes its own conversation by that ID (`claude --resume <id>`, `codex resume <id>`, `agy --conversation <id>`) in the folder it ran in. A Claude Code session that was never prompted restarts fresh. When the ID is missing or ambiguous, Claude Code and Codex open their resume picker; Antigravity continues its most recent conversation in that folder (`agy --continue`) for the first such column and starts fresh for any duplicate in the same folder.

Agents resume on demand, so that moving through workspaces doesn't start them all. A restored column reads `Not resumed yet — click or focus to resume`, with the session's title and its last status, and its row reads `Paused` (an [agent you keep](kept-agents.md) shows as it did instead: Nirux starts it again at the launch, but where its page says it rests, and one that was working goes on by itself). The agent starts once the column has stayed a moment in the workspace on screen, or when you click **Resume**, at the right of the row under the pointer or in its `⋯` menu. A Codex opened by a link, which asks its launch mode first, says so and keeps **Resume** in sight. `Resume All Sessions` (command palette, Agent menu) starts every one left. To start them all at launch instead, choose **All at once** for **Settings › General › Resume agents on launch**.

A Mission message for a resting agent resumes that agent alone, in its conversation: a Lead's tell or answer, your answer to its question, a tell held until a merge, and for an agent you keep its sub-task's question or result. Nirux leaves it at rest when its task is archived, when its space's **Resume work after a relaunch** is off (a task's agent only: one you keep has no Resume on its row), when it has no record of the conversation, when another column already runs it, or when a Codex opened by a link has no launch mode yet. The sender hears which.

Plain terminals start as usual.

## After the Mac sleeps

Closing the lid or an empty battery cuts the replies Claude Code was writing. Once the Mac is awake again, Nirux types `continue` for each agent Claude Code says was cut that way:

- It waits until a screen is on and the network answers. A Mac that wakes for a few seconds with its lid closed starts nothing. The network check looks up the address of `api.anthropic.com` and sends nothing else. On a network that never answers that lookup (behind some proxies), Nirux goes on after three checks in a row.
- Agents go on one after the other, at least 5 seconds apart, once per sleep: one that stops again before the next sleep waits for you.
- A turn you pressed Esc in stays yours to resume.
- The rules of **Resume** hold: an empty prompt, no dialog, no draft of yours. Otherwise the row keeps its **Resume** button.
- It follows the space’s **Resume work on relaunch** (Space Settings › Defaults), and leaves archived tasks and tasks on Nirux Cloud alone. A reply held that way stays yours to resume, even if you turn the setting on or reopen the task later.
- A task that left a copy of its session on Nirux Cloud waits until the server says the session is still on this Mac.
- A turn another kept agent’s question or answer started stays yours to resume.
- A task over its week budget waits, with **Resume** on its row. An [agent you keep](kept-agents.md) also waits past its day’s count of wakes or while a merge train holds it, and going on counts as one wake.

Nirux logs what holds each reply, once per reason: `log show --predicate 'subsystem == "com.xikimay.nirux" AND category == "cutTurns"'`.

Codex and Antigravity don’t say that sleep cut a turn, so Nirux leaves theirs to you.

## After a lost connection

Claude Code tries again by itself for a few minutes when it loses its connection, then stops: `Connection lost mid-response`, `Can't reach the API server`. Nirux types `continue` once the network is back, under the rules of [After the Mac sleeps](#after-the-mac-sleeps), with these differences:

- The network is back once the address of `api.anthropic.com` resolves, however many checks that takes. On a network that never resolves it (behind some proxies), the reply waits for you, and its row says so.
- The screen may be off, unless the Mac slept since it was last on.
- A turn that went on and loses its connection again goes on once more only if Nirux saw the network down, or the Mac slept, in between. Otherwise it waits for you: a VPN or a gateway may be cutting every long reply.
- A connection refused, by a firewall or a proxy, isn’t a lost one.

Nirux doesn’t [keep the Mac awake](#keep-the-mac-awake) for a reply that waits for the network: if the Mac sleeps meanwhile, the reply goes on once a screen is on.

This is for Claude Code only: a Codex or an Antigravity that lost its connection waits for you.

## When Claude is signed out

One login serves all your Claude Code agents, so a sign-out stops each of them at its next request. Nirux alerts once for all, `Claude is signed out: 3 tasks stopped`, and keeps the count up to date without another sound.

Sign in yourself, with `/login` in one of them or anywhere else. Nirux never signs in for you, never types into a sign-in menu and reads no credential. It knows you are signed in when Claude Code says so in a Nirux terminal, or when one of the stopped agents ends a turn well once you send it on. It then types `continue` for the agents that had stopped, once per sign-in, under the rules of [After the Mac sleeps](#after-the-mac-sleeps), and only where the terminal shows Claude Code’s empty prompt. Where the space’s **Resume work on relaunch** is off, their rows offer **Resume** instead.

- An agent on a login of its own (an API key, another configuration folder) alerts for itself and waits for you.
- Codex and Antigravity have their own logins and tell Nirux nothing of a sign-out: theirs stay yours to send on.

## Keep the Mac awake

While an agent is working or a merge queue is running, Nirux prevents idle sleep and shows a cup at the right end of the title bar. Hover the cup for what keeps the Mac awake. When the plan limits show there too ([Plan usage limits](#plan-usage-limits)), the cup sits in their capsule and their panel says the same.

- An agent that is waiting for you doesn't count, nor does one that has printed nothing and sent no hook event for 10 minutes.
- Once its turn is over, an agent still counts while [agents it started](#several-agents-in-one-session) work.
- Nirux lets the Mac sleep again a minute after the last agent stops, and at once when you turn the setting off or quit.
- Only idle sleep is prevented. The display still turns off on its schedule, and closing a MacBook's lid still puts it to sleep, except in clamshell mode.

Nirux can't keep a Mac with an empty battery awake. When agents work on battery and the charge is at 20% or less, a notification warns you, in Nirux too: once, until you plug the Mac in.

The setting is **Settings › General › Keep Mac awake while agents work or a merge queue runs**, on by default. `pmset -g assertions | grep Nirux` shows whether Nirux is holding the Mac awake.

## Claude Code context usage

The title bar of a column running Claude Code shows how full the session's context window is, as `ctx 62%`, as a warning from 80% (`⚠︎ ctx 85%`). Hover it for the exact count, the model and the session's token totals. There is no cost estimate.

- Nirux reads the session's transcript without changing it, and keeps token counts and the model ID, never message content.
- Claude Code uses a 200k or a 1M window, and the transcript doesn't say which. Until a response passes 200k tokens, the label shows the count instead (`ctx 124k`). It always shows the count for `claude-sonnet-4-6` and for model IDs that don't start with `claude-`.
- Right after a compaction it shows `ctx —` until the next response.
- Subagents are not included. Codex columns show nothing.

## Plan usage limits

This readout is off by default. With **Settings › Agents › Claude Code › Show plan usage limits in the title bar** on, the right end of the title bar shows one ring per agent whose plan reports a limit: Claude Code (a Pro or Max plan), Codex and Antigravity. It answers one question: can you keep working, and if not, until when.

- **A ring** is what is left of the limit that stops that agent first, drawn from 12 o'clock: for Claude and Codex, the 5-hour window or the week, whichever fills first at the current pace; for Antigravity, the lowest window of a model group that still has room. A full window closes its own model group only, and a disabled window opens nothing: Antigravity is out once a group is closed and none is open. A window with no share to show (past its reset, say) never leads over one that has; where no open group has one, the ring is dashed and gives no room. A reading with no share at all counts as no reading.
- **Red comes with a time.** `stops ≈ 16:40`: at the pace of its latest responses, the limit fills at about that time, before it resets. `back 18:00`: the limit is full until then (`out` where Antigravity gives no reset time). A forecast always carries `≈`. Nothing is red, and nothing is amber, for a limit that is merely high.
- **A dashed ring** is a reading too old to trust (older than 30 minutes for a 5-hour window, than a day for a week, than ten minutes for Antigravity, whose reading goes after thirty), or an agent that runs in Nirux and hasn't reported a limit yet. That ring waits ten minutes, then goes until a reading comes: an agent on an API key reports no plan limit. An agent that neither runs here nor has a reading shows no ring, and neither does Claude while a status line of your own keeps its limits from Nirux.
- **In a wide window** the percentage beside each calm ring shows how much is left. As the window narrows, percentages give way first, then names. An agent in trouble keeps its name and a shorter phrase (`≈ 16:40`), then its name alone, while they fit.
- Hover for one line per agent. VoiceOver reads the capsule as one button, the agents in trouble first.

Open the capsule to compare plans. **Window** gives the limit that matters most, **Resets** the reported reset time and **Left** the remaining share. A red `Stops ≈ 14:40` beside a 15:00 reset means a possible 20-minute pause. Hover the warning for alternatives.

Expand an agent to see its other windows. Exhausted groups stay visible at **0%**. A stale reading shows its age. Hover a row for the full reading or **No data** for its source.

**Claude Code · 30 min** ranks tasks by their share of recent Claude Code activity. Hover for weighted tokens and the estimated share of the 5-hour limit when available. **Compact**, **Compact at turn end**, **Fresh start** and budget actions stay on the tasks that offer them.

![The title bar at three widths and the panel with a predicted stop, a full model group, an exhausted plan and missing or stale readings](images/readout-after.png)

### Continue with the other agent

When Claude or Codex is about to stop, or is out, the selected task’s row says when (`Claude stops ≈ 16:40`, `Claude is out · back 18:00`) and offers **Continue with Codex** (or **Claude**), behind **Choose…** at its right and in its `⋯` menu. The same button is on the task’s row in the capsule’s panel.

A handoff keeps the task, folder, branch, uncommitted changes, pull request and Mission. The next agent starts its own conversation in the same terminal. Open **Quota Handoff…** in the task menu for the reason and the handover. The Lead sees the same reason in `list_tasks`. The prompt stays out of that diagnostic.

- **Before a limit**, the estimate and reset time come from the plan readout. A forecast can prepare a local summary. Only a user action can switch on a forecast.
- **Continue once** from the preview lets you inspect exactly what will go to this provider. Changing the summary invalidates that approval. The row can also queue a switch until the current turn finishes. Use **Cancel** to withdraw a queued switch. A queue waiting on a turn exists only until Nirux quits.
- **An unsent draft** stays with its terminal. Send it there or cancel the switch. Text erased by hand can still count as a draft. **Resume with…** has a separate confirmation to discard it.
- **Space policy and destination order.** In **Space Settings › Defaults › Quota handoff**, choose **Off**, **Ask before continuing** or **Automatic**, then order the allowed destinations. Legacy spaces with the previous switch off stay off; spaces with it on stay automatic on the Claude ↔ Codex pair only and never implicitly add Antigravity (Google) or non-local roles. Adding a provider asks for explicit consent, names what crosses (filtered task summary, folder access, non-escalating permissions) and forbids implicit pay-per-token API key fallback.
- **Per-task preference.** A task follows its space by default, can be pinned (**Keep Current Agent**) in **Quota Handoff…**, or continued once manually without changing future launches. Tasks explicitly started with a specific agent or model start pinned.
- **A confirmed interruption** needs a recent full plan window, a matching process and failed turn after the last reading with room, and a fresh reading with room at an allowed destination. Claude reports a plan limit in StopFailure (on Nirux’s account; a model refusal while the aggregate account gauge still shows room asks manually instead of inventing an Opus gauge). Codex records `usage_limit_exceeded` in the single rollout it holds open. A network error, busy service, task budget or context limit leaves the agent in place.
- **Antigravity as a destination** requires explicit opt-in, an identified model and verified quota group in `/usage`, installed and enabled hooks, and non-escalating permissions. Another open group never substitutes for a full or unmapped group. Because `agy` does not yet report a structured turn-end quota failure cause, leaving Antigravity automatically stays disabled and offers a clear manual path instead.
- **Multiple tasks, waiting and recovery.** When several tasks hit a limit at once across one or more spaces, Nirux starts at most one handoff per destination at a time, prioritizing the foreground task, then balancing spaces fairly and serving oldest waits first. Each incident records attempted destinations to prevent Claude → Codex → Claude loops. When all destinations are exhausted, waits persist in `quota-continuity.json`; reaching a reset time triggers a fresh recheck rather than assuming capacity. A wait keeps the reading that proved the limit full until that limit resets, so the task still continues hours later, once a destination has a fresh reading with room. Once the limit itself has reset, the conversation is yours to continue: Nirux types nothing into it, and the row says **Waiting for a fresh reading** until one comes or you go on. After Nirux restarts, a wait stays on the row and you choose. Open conversations never switch back automatically when a quota returns.
- **Safety checks** include the task, conversation, consent, draft, background work, Mission questions, deliveries and tool calls without a result. Verify an uncertain external action yourself before continuing. Nirux cannot observe every external effect or tell when Codex ends on a question.
- **New tasks** can start on the first ready allowed destination while the space mode is **Automatic** and fresh readings show the default is out. An explicit choice wins and pins that task. Switching to **Off** or **Ask**, or receiving a fresh reading with room, restores the default for future launches. Open conversations stay where they are.
- **Lead, kept agents and Squad seats** require separate explicit opt-ins in **Space Settings › Defaults › Quota handoff** (**Allow for Lead**, **Allow for kept agents**, **Allow for Squad seats**); legacy `continueAtPlanLimit` leaves all three off. Cloud-owned workspaces remain strictly exclusive and never hand off locally.
  - **Lead** hands off only while idle without open dialogs, questions, drafts, owed Mission replies or a running Lead merge queue. It never steals focus, preserves its `leadAgentUUID`, tasks, open Mission questions and queues, and instructs the replacement to call `list_tasks` without re-emitting already pending actions.
  - **Kept agents** hand off in place without losing their character, folder or sidebar position, and revalidate each personal wake (`wake`, `watch`, `message`) separately onto the verified new conversation. Private wakes stay strictly inside the resident workspace and never cross into Squad threads.
  - **Squad seats** (classic and kept-agent Squads; kept-agent Squad members require both **Allow for kept agents** and **Allow for Squad seats**) hold pending Squad mail and refuse `say` while the handoff is in flight. An unauthorized conversation change still holds mail and refuses `say` (#1476) and is never legitimized by a handoff. On verified receipt, Nirux rebinds the member’s conversation, immediately revokes the previous conversation’s `say` authority, and preserves read progress, open squad questions, the 20-message pause state and pending mail. Switching a Squad seat to Antigravity also runs the Antigravity MCP/`--no-server` preflight.

#### What crosses the handoff

The summary uses the task request, recent status lines, task context, consumed instructions and relevant Mission answers. Nirux checks the checkout again before launch. A long request is shortened there, so the handover also names the file the task started with when it is still in the folder. The handover excludes drafts, transcript excerpts, raw tool output, access answers and private wakes. It filters likely secrets, and the value of any `NAME=value`, before shortening fields. Review the preview for sensitive project information that a filter may miss.

For an existing task, Nirux checks the destination CLI's login status locally. A missing or unrecognized response, a known API override or an unsupported access mode leaves the terminal alone. A handoff starts Codex in workspace write and Claude with manual approvals, whatever broader mode the space uses for new tasks. A space that skips every check hands nothing over. The replacement never gets more than the agent it replaces had: Claude’s hooks or Codex’s last turn say what that was, and the launch options do otherwise. When nothing says it, the replacement starts read-only and Nirux tells you. Use **Resume with…** to make a separate manual choice. The title bar shows aggregate plan windows. It has no separate Opus meter and cannot establish individual account or model eligibility.

#### If a switch stops halfway

The existing `quota-handoffs.json` still limits automatic attempts to one per task and full window. The private `quota-continuity.json` in the state folder records the latest attempt, its filtered prompt, worker, process and conversation identifiers. The app writes a reservation before stopping the worker, then a launch intent after checking that it exited. A failed check before sending leaves a manual retry.

Mission delivery pauses until a receipt matches the worker, new process, conversation and launch prompt. Evidence can come from Claude's submitted prompt, the first completed user item in Codex's own rollout, or its single-input turn notification. Starting a process or queueing a message alone cannot release the hold. A confirmed switch gets a line in the task history.

If the process exits, a minute passes without confirmation, or Nirux restarts after launch intent, **Details** on the row explains what may have been sent, for a Squad’s seats too. A late matching receipt can still confirm a live attempt. Withdrawing permission stops further delivery and cannot undo a transmission. Check the conversation and the effects of commands. Once the processes have exited, **I Checked — Release Hold** makes a manual retry available. Releasing a hold does not resend a prompt.

![A task near Claude’s limit, one at work, one queued and one after a failed start](images/plan-limit-handoff.png)

**Usage…** or ⇧⌘U opens **Token Usage**. With the plan readout on, the same rows appear here for all three agents. The time selector changes the history below them. Choose **24 Hours** or **7 Days**, then **Agents**, **Tasks**, **Spaces** or **Causes**. The numbers and bars in this list show weighted tokens used and each row’s share of the total. Causes can overlap.

**Details** shows session counts, token weights and extra task information. The daily chart starts in weighted tokens and uses the agent bars as its legend. When Claude Code’s weekly limit has risen, **Claude quota** shows the portion used each day. The split between tasks is an estimate. Hover a day for its breakdown.

![Token Usage with three plan balances and seven days of weighted tokens grouped by agent](images/token-usage.png)

A ring sweeps to its new level and a phrase fades in only while **Settings › Appearance › Animate the interface** is on and macOS doesn't reduce motion. Otherwise they change at once.

Codex's limits are those its latest session files report, as the Usage window reads them. Antigravity's come from its `/usage`, asked every five minutes while the option is on; a failed read keeps the last one.

Claude Code gives these numbers to one place only, the command set as its status line (Claude Code 2.1.80 or later). Turning the option on therefore makes Nirux that command: `~/.claude/settings.json` gains a `statusLine` entry that runs `Nirux --hook claude --statusline`, guarded like the hooks. With the option on:

- The status line stays blank, but Claude Code hides its `? for shortcuts` hint whenever a status line is set, in every session.
- A status line of your own is left as it is, and Claude's limits don't show: no ring waits for them. Settings says so.
- The numbers are those the latest response of a Claude Code session in Nirux saw. Usage elsewhere shows up with the next response here.
- Nirux calls no claude.ai endpoint.

Turning the option off removes the entry and forgets the numbers. Turn it off before removing Nirux, or delete the `statusLine` entry afterwards.
