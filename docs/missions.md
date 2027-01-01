# Mission handoffs

When an agent starts a task for another agent in a new worktree, Nirux links the two with a Mission: the agent that started the task is the parent, the new agent the child. The child can ask its parent a question and report its result, and the parent can send it more work.

**Settings › Agents › Mission handoffs** turns Missions on or off for new terminals (on for a new install). A space's [Lead](spaces-and-tasks.md#the-lead) and the tasks it starts always have them, and so do the [sub-tasks](spaces-and-tasks.md#sub-tasks) a task's agent starts with its `start_task` tool.

## What you see

While a child is waiting for its parent's answer, its row reads `Asking <parent>` in grey. You don't have to do anything: Nirux types the question into the parent's prompt, and the answer into the child's.

The question comes to you instead when:

- the parent's workspace was closed;
- the parent's terminal doesn't run Claude Code;
- the parent's Claude Code hasn't taken a prompt since it started, as after Nirux relaunches and resumes it, and doesn't say it sits at its prompt (see below): until then it may show a startup or resume screen that Nirux can't see, so Nirux doesn't type into it. If you don't answer, Nirux types the question into it once it says so, or after its next turn, within an hour of the question;
- the parent's Claude Code restarted after it got the question;
- the parent read the question and ended its turn without answering;
- nobody answered within the time set by **Settings › Agents › Flag unanswered requests after** (10 minutes by default; an hour when it is set to Never).

The row then turns amber and reads `Needs you ·` followed by the question, on up to four lines. The Dock icon counts it, and a notification goes out while Nirux is in the background. The question stays with you until someone answers it, you dismiss it, or Nirux types it into the parent's prompt.

Click the line, grey or amber, to read the whole question and answer it in a popover (`Cmd+Return` sends). Your answer reaches the child the way the parent's would.

**Dismiss**, beside **Reply…** and as **Dismiss Question** in the row's menu, puts the question aside without answering it. The row and the count at the top stop asking, also after a relaunch, and only a new question from the child asks again. Neither the child nor the parent is told: the child still waits, the parent can still answer, and its `list_tasks` says you put the question aside. To answer it later, select the row and click `Dismissed · …`, or reply from the task's thread, which keeps it when a newer question takes the row.

A question can tell its parent what blocks the child, and what it recommends:

- **decision**: a choice the task leaves open. The child recommends the answer it would pick.
- **access**: something only a person can give, such as a login, a secret or a permission. The child says exactly what it needs and where.
- **spec-mismatch**: the task contradicts the code or itself. The child recommends a way out.

The parent reads both under the question and can send the recommendation as its answer in one step. An access question has none to accept: the parent hands it to you, unless it can say what to do instead.

When such a question comes to you, its row shows the recommendation under the question, with **Dismiss**, **Reply…** and **Accept**, which sends it as your answer (a recommendation too long to show whole there is accepted from the popover). The popover shows the kind over the question and the recommendation in a box with **Accept**, which stays off while you type an answer of your own. For an access question, the row and the box say what the child needs and where, with nothing to accept: answer in the field. When you answer a question its parent saw (typed into its prompt, or handed to you), the parent's Claude Code session that saw it hears your answer too; one started since doesn't.

Answers stay with the task. When its Claude Code agent starts a new conversation (a restart that couldn't resume, `/clear`) or compacts the one it has, Nirux gives it back the questions it asked since it last reported, the last ten: each answer it received (a long one cut; an access one isn't repeated, the agent uses it where it put it), "answered" when Nirux will type the answer into its prompt, else "still open", then the last three messages it was given since, which may change an answer. A `claude -p` the agent runs gets none, nor a Mission Nirux no longer carries (Mission handoffs turned off). The parent's `list_tasks` shows a task's last three answers, saying when the user gave one or accepted its recommendation; an access answer isn't repeated there.

## Resume with another CLI

Near a plan limit, the task’s row offers the switch itself: see [Continue with the other agent](agent-status.md#continue-with-the-other-agent). Otherwise, when a worker pauses or runs out of credits, open **Resume with…** in its task card menu. Choose Claude Code, Codex or Antigravity. Enter a model ID such as `gpt-6.2-astra`, or leave the field blank to use the CLI’s configured default. The task’s Lead can make the same switch with `resume_task`, passing `task`, `agent` and an optional `model`. A draft in the terminal holds the Lead’s switch. Send the draft and retry, or choose **Discard Draft and Resume** in the task’s **Resume with…** dialog.

Nirux waits for the previous worker and its terminal jobs to exit, then starts a fresh conversation in the same terminal and worktree. The handover uses the task’s recorded progress, decisions and outstanding questions. Recorded conversations stay in Session History. The original Lead receives subsequent questions and the result on the same task. If the old jobs are still exiting or the chosen CLI fails to start, the terminal shows what happened and the switch can be retried.

## When Nirux types into a prompt

A Claude Code session Nirux started in a space (Claude Code 2.1.331 or later) gets its Mission messages without typing, and the notices Nirux sends it too (a merge queue that ended, your answer to a question it handed you, a "go on" after a relaunch, what you did with a sub-task it proposed). Nirux's hook waits in it, and takes each message for it as soon as it is sent. Claude Code then starts it, idle or at its next step during a turn, and its terminal shows a "Nirux Mission message" line (ctrl+o shows the text). A draft in its prompt stays as it is, and a message sent while the session was closed arrives once Nirux resumes it. A `tell` that starts with a slash command (`/code-review`) is still typed, since only the prompt runs one. So is anything for a session that has no hook waiting: an older Claude Code, one started from outside Nirux, or one whose hook timed out after a day. To go back to typing for every session, turn off **Deliver Mission messages via Claude hooks** in Settings › Agents (sessions started before keep their hook until they restart). The rest of this section is about typing.

Nirux types into Claude Code when it is in front, its turn is over, no dialog or offer is open and its prompt is free. Claude Code can show a grey example, a suggested prompt or “Press up to edit queued messages” in an empty box. These hints alone never hold a message. Accepting a suggestion with Tab or Right makes it a draft, even if the words on screen stay the same.

If earlier typing or a recalled prompt could have left a draft, Nirux checks the box between Claude Code’s horizontal rules. Once the terminal catches up and shows an empty box, the message can go in without another prompt. If the box is unclear or still shows words, Nirux protects the possible draft. Send or clear your draft to let the message in.

Up and Ctrl+P can recall an earlier prompt. Enter at an idle prompt can accept a completion. Nirux protects that text just like a draft you typed. The same check applies to shortcuts that can restore, paste or edit a prompt, including history search and the external editor. If Nirux can’t read the box, the message waits. Redrawing with Ctrl+L or deleting with Ctrl+U alone doesn’t start a draft or prove that earlier text is gone. Keys that answer a dialog or only move the view or cursor don’t start a draft either.

A `claude` that hasn't taken a prompt since it started, as after Nirux relaunches and resumes it, may show screens no hook reports: an offer to resume from a summary, a quota warning, a newer model. Nirux types into it only once Claude Code's own session record (`sessions/<pid>.json` in `~/.claude`, or in `CLAUDE_CONFIG_DIR`) has said for 3 seconds that it sits idle at its prompt with nothing waiting, its hooks report, and the box is visibly empty or no key reached the terminal. If Nirux can’t confirm this, the message waits for the first prompt or for **Type it now** on the row. Without that record (another Claude Code version), the message waits for its first prompt too, and the system log says the record is missing. Before Enter, Nirux reads the record again, and leaves the message in the prompt if it still shows a screen of its own five seconds later.

Nirux pastes a line, then presses Enter once Claude Code shows it in its prompt, and again after a second while Claude Code, at rest, still shows it: Claude Code drops an Enter that comes while it reads a picture whose path is in the line. When nothing says the agent took the line, within 5 seconds for Claude Code and 20 for Antigravity, a notice says it may still be in the prompt, unsent, and the agent that sent it hears so too. The same goes for every line Nirux types for you: a wake, an automatic follow-up round, "continue" after a turn that was cut, feedback to address, `/compact`, a quick answer.

Nirux types nothing into Codex. A message for a Codex child goes into Codex's own queue (`codex queue`, Codex 0.167 or later), and Codex starts it as a prompt of that conversation, as text: a slash command doesn't run there. Codex leaves a draft in its prompt as it is. Nirux doesn’t need to read that box to deliver a Mission message. Nirux hands the message over once that `codex` says its turn is over, and only to the conversation that `codex` started with the prompt Nirux launched it with, or resumed. After an Esc, Codex itself starts it only once another turn has ended. A `tell` to a `codex` you started without a prompt is refused, and one you moved to another conversation with `/new` keeps getting messages on the first. If Codex hasn't started the message 20 seconds later, the sender hears so, and you do too.

Antigravity reports whether it is working, blocked or done. That signal says nothing about text in its box. Antigravity can show a grey mode hint after `>`. This alone never holds a message. A bare `>` between two matching rules clears a possible draft. Otherwise Nirux keeps the same check for keys that could leave a draft, including shortcuts pressed during the turn. A dialog or a failed turn still holds the message. Before the first turn, Nirux waits for `agy` to report idle. If launched with a prompt, it waits for that turn to end. Nirux doesn’t send slash commands to Antigravity because they may never end a turn.

## When a message waits

After ten minutes on hold, Nirux alerts you on the Mac even if Nirux is in front. The alert names the task, explains the hold and tells you how to free the prompt. Click it to see the terminal. More messages or a different reason during the same wait don’t trigger more alerts. A new hold can alert again once the prompt has been free, the agent has started work or the waiting messages have gone. Time spent working and deliberate batching of results don’t themselves trigger alerts.

On an iPhone paired with Nirux Cloud, a shared task can also ring through its thread. For a Lead, Nirux uses the shared task whose message has waited longest. If there is no such task or its agent is busy or unavailable, only the Mac alerts you. The notice comes from Nirux and includes neither the held message nor the Lead’s conversation. Clear the hold on the Mac. Dismissing the notification hides it on the phone. Nirux discards replies to this notice and closes the wait automatically when the hold ends. See [Nirux Cloud](nirux-cloud.md) for sharing and notification settings.

Nirux keeps a local record in `projects/<space ID>/mission-holds.jsonl` in its state folder for up to 30 days or 4 MB per space. It records the agent ID, when the wait began, its reason and any changes, when Nirux alerted you and how the wait ended. It stores no prompt or message text.

When a message has waited three minutes for an agent that isn't working, the agent's row says so and why, a Lead's too: `2 messages waiting since 22:21 · held by a possible draft`. Its tooltip says more, and a click shows the agent's column. Sending the agent a prompt usually lets them in. An offer Claude Code makes beside its prompt at the end of a turn (“Teach auto mode about your environment?”) would take them as its answer, so they wait for it too: answer it in that terminal first. When a Claude Code that hasn't taken a prompt since it started holds them, and would take one on your word, a **Type it now** button shows at its right. Click the row to see its terminal; once it shows its prompt, empty, the button types one of them, and the rest follow that turn. From another workspace, the first click shows that terminal. There is no button while Claude Code's session record says a screen of its own is up, while keys may have left text and the box can’t be confirmed empty, or once Nirux typed into it before its first prompt. Nirux writes the reason to the system log, with what it read it from: within half a minute for keys at the prompt, such an offer or a prompt that looks free, after three minutes for anything else (for a turn at work, only once no hook came for three minutes):

```
log show --predicate 'subsystem == "com.xikimay.nirux" AND category == "missions"'
```

## Limits

- A Mission ends only when the child reports that it is done, not when its turn stops.
- More work sent by the parent waits for the child's next free prompt, a day at most, and reaches the `claude` that was running when it was sent, or one that resumed that conversation since (after Nirux relaunches, say) once it took a prompt or says it sits at its prompt. A child still resting since the relaunch is resumed in its conversation for it (see [After a restart](agent-status.md#after-a-restart)). If it isn't typed within an hour, the parent hears what holds it; if Nirux gives it up (a day passed, the task closed, or its `claude` restarted on another conversation), the parent hears that too. A space's Lead can take its message back until Nirux types it. An answer has no limit and is typed whenever the child's prompt is free.
- The parent can send more work after the child reported its result, which makes the Mission active again.
- A Codex or Antigravity child waits for each answer in its terminal. After an unclean exit, a saved answer that the child had yet to receive can resume its conversation under **Resume work after a relaunch**. Outstanding answers go to the resumed prompt. A Codex or Antigravity parent polls for its child's messages.
- A worktree opened without a Mission keeps the plain handover file. The child reads it and works alone.
- A sub-task an agent starts with the `nirux-worktree` skill gets a Mission only while Mission handoffs is on, even under a Lead's task. Otherwise it works alone. One started with `start_task` always has one.

## Commands

Agents run these, not you. The bundled `nirux-worktree` skill teaches them. A space's Lead, and a task's agent for the sub-tasks it started with `start_task`, answer with their `reply` tool instead.

| Who | Command | Effect |
| --- | --- | --- |
| Child | `"$NIRUX_CLI_PATH" --mission ask --kind "<kind>" --message "..." --recommend "..."` | Asks the parent. Nirux types the question into the parent's prompt as a `[Nirux Mission]` message, with a line for its kind and recommendation. Both are optional |
| Parent | `--mission reply` (the question names the full command) | Answers the child; `--accept` in place of `--message` sends its recommendation |
| Child | `"$NIRUX_CLI_PATH" --mission completed --message "..."` | Reports the result. The parent gets a one-line notice, followed by the child's questions that never reached its prompt, if any |
| Parent | `"$NIRUX_CLI_PATH" --mission tell --branch <child-branch> --message "..."` | Sends the child more work. Nirux types the message and Enter into its prompt, so a slash command such as `/code-review` runs. A Codex child gets it through its own queue |
| Codex parent | `"$NIRUX_CLI_PATH" --mission receive` | Waits for the child's messages |
