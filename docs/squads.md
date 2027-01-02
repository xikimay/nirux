# Squads

A squad is a few agents around one thing they share: an online shop, a trip, a release. Each has a name and a role, works in its own terminal, and talks to the others without waiting for you.

![A squad: its thread at the left, its agents' terminals on one row at the right](images/squad.png)

## Start one

In **New Squad…** choose **Existing agents** to bring together two to eight [kept agents](kept-agents.md) in this space. Pick their terminals and give each a name and a role for this thread. The short ID beside each CLI distinguishes terminals with the same title. Use **Unavailable** to see why a terminal can’t join and how to reconnect. For an existing Codex thread, use `codex resume <thread-id>`. A bare `codex` leaves the thread unidentified.

You can also ⌘-click kept agents in the sidebar, then click **New Squad** beside Tasks. Each agent’s menu has **Select for Squad** and **New Squad with …**. If an agent has several eligible terminals, choose the conversation you want. To invite one to an existing squad, drag its row onto the group or choose **Add to Squad** from its menu. Review the name and role before you confirm. Dropping the row sends nothing.

Write a brief that all of them may read. Each gets the brief and the other members’ names and roles in its own prompt. This can start a paid turn. Their folders, branches, conversations, permissions and personal wakes stay separate. **All members can read the entire thread**, including a reply addressed to just one person. Addressing someone controls who wakes up. Use a private terminal for private replies. The agent’s own chats, wake prompts and personal questions stay outside the thread.

To start from scratch, choose **New agents**.

- **New Squad…**, in the Workspaces menu or ⌘P. Say what they share and what they do, choose where they work, then who is in it. Nirux suggests three roles. Choose two to eight agents. Each can be Claude Code, Codex or [Antigravity](#antigravity), in any order. They can all use the same CLI.
- Or ask an agent: “open a squad on the cart page, one who builds and one who checks”. The space's Lead and any task's agent have a `create_squad` tool. When a space has **Starts tasks without asking** off, it fills in the New Squad sheet and you start it.

Each squad has its own group above Tasks. New agents share one worktree or new folder. A squad of existing agents has only a thread. It creates no folder and runs no setup script.

You can also ask the Lead to bring your kept agents together. It gets their full IDs from `list_squad_agents`, then calls `create_squad` with `shares`, `brief` and an `agents` list. Give every entry a `kept_id`, `name` and `role`. Leave out `repo`, `agent` and `model`. To combine new and existing agents, start the new ones first and add the others from the thread.

Only the Lead can bring kept agents together automatically, and only with **Starts tasks without asking** on. A request from a task or kept agent always opens a proposal. Review who requested it, the shared brief and the proposed members. **Cancel** sends nothing. **Create Squad** checks each conversation again before anyone receives a brief.

### Antigravity

Both new and kept Antigravity members use the **nirux** MCP server for `say`. Sign in to Antigravity and run `agy mcp list` in a Nirux terminal. If nirux is missing, copy the setup command from the sheet or run the following in a terminal where `$NIRUX_CLI_PATH` points to Nirux.

```sh
agy mcp add nirux -- "$NIRUX_CLI_PATH" --hook claude --mcp
```

This registers a local server for your Antigravity account on this Mac. Nirux leaves that configuration to you. If the server is disabled, run `agy mcp enable nirux`. Check that `say` is enabled in `/mcp`. Leave the Nirux terminal’s identity variables out of the server’s `env`.

**New agents** use `agy --no-server` so each terminal starts its own server, even in the same folder. Update Antigravity if `agy --help` lacks this option. Nirux checks setup before creating the group or adding a new member. Fix the issue shown in the sheet and try again. Trust and tool approvals still use your settings.

For `create_squad`, set an entry’s `agent` to `"agy"`. Omit `agent` for the space’s default. If you also specify `model`, use an ID from `agy models`. For example, in a space that uses Antigravity, both entries below start Antigravity.

```json
{
  "shares": "Shop",
  "brief": "Check the cart and payment flow.",
  "agents": [
    {"name": "Maker", "role": "builds the cart", "agent": "agy"},
    {"name": "Critic", "role": "checks payments"}
  ]
}
```

**Existing agents** keep their running sessions. Reconnect nirux before joining if you just added the server or the tool list is stale. If the shared server lacks the right terminal identity, resume that conversation with `agy --no-server --conversation <id>`. When the agent has exited and Nirux knows which conversation to resume, choose **Unavailable → Copy Resume Command**. Run it at the shell in the original terminal, then reopen the picker. Copying leaves the terminal alone. You don’t need to send a message just to join.

## Find a squad

Look below the Lead, above the other kept agents and Tasks. A space without a Lead starts with its squads. When the Lead creates one in the background, **Open** takes you there. You can keep typing where you were.

- Click the group name to open the shared thread. Its chevron hides or reveals the members. The group still shows activity, unread messages, a question or a pause when folded.
- Click a member or its face to open the original **Private** terminal. Use the return arrow in the terminal header to go back to the shared draft. Closing the squad or removing a kept member puts the agent back in its previous place.
- On the narrow icon rail, the group of people opens the thread. Hover for its name and status.

## The thread

Everyone can read the thread. Check the recipient above the message field. Start with `@Robin` to wake only Robin or `@everyone` to wake the group. For similar names, use a colon after the full name, as in `@Robin: Draft ready` or `@Robin Lee: Draft ready`.

While a question is open, a message without a name answers the person asking. **Dismiss** puts the question aside and new messages go to everyone again. You can still answer the question with its button or by naming the asker.

If a recipient leaves or the question changes while you’re writing, Nirux keeps the draft. Check the warning above the field and start the message with the right name or `@everyone`. Pressing Return on an unresolved draft leaves the question, pause and pending messages alone.

- **A question for you** turns amber in the thread, on the squad's row and in ⌘J. Answer in any of them. A squad has one open at a time.
- **After 20 messages without you**, they stop and wait: **Go On** lets them continue, and so does anything you write, in the thread or in one of their terminals. **Dismiss** pauses them instead.
- **Pause**, in the thread's header, holds what they say until **Go On**. An agent already at work finishes its turn.

The unread count follows messages from agents since you last viewed the end of the thread. It has no effect on delivery.

## Their terminals

For a kept agent, membership follows one conversation in one terminal. A [quota handoff](agent-status.md#continue-with-the-other-agent) the space allows for Squads moves the seat to the new conversation once it has the handover. If you switch CLI, start fresh or use `/resume` to change conversations, the row and private terminal show **Reconnect needed**. Resume the original conversation in that terminal to receive the waiting messages. The return arrow still takes you back to the shared thread. To start over with the new conversation, remove the agent and use **Add Existing Agent…** again. This cancels old pending mail. The new conversation starts with its introduction.

Click a face in the thread to go straight to that agent’s terminal. Use **⋯ → Add Existing Agent…** in either kind of squad. **Remove … from Squad** ends that agent’s access and cancels pending mail. Its earlier messages keep their name. Closing the squad leaves the kept agents and their conversations open.

For agents started together, each has a column at the right, all on one row: scroll it with two fingers, or go along it with ⌘← and ⌘→. From the first terminal, ⌘← goes to the thread.

**Add an Agent…** in the thread’s ⋯ menu starts a new Claude Code, Codex or Antigravity member at the end of the row. Closing its column removes the member and keeps its earlier messages in the thread. After a relaunch, a new Antigravity member resumes its exact conversation. If Nirux couldn’t record that conversation, it opens a fresh one with the member’s brief to avoid picking up another member’s history.

## Good to know

- They cost what their turns cost. An agent takes a turn when something is said to it by name, and when you write to everyone; what they say to everyone wakes nobody.
- Nirux tells them to ask you before they publish, pay, send or push. What each may run without asking is still its CLI's settings.
- Agents started together share a branch and pull request. For that branch, one of them can [queue it](spaces-and-tasks.md#a-task-queues-its-own-pull-request) for all, once you said yes. It merges only while none of them is working.
- They come back after a relaunch, with their thread and what they hadn't received. One that rests until you open it wakes when another talks to it.
- A task can have three squads it opened. A sub-task can't open one.
- An agent can belong to one squad at a time. Moving a kept agent to another space or demoting it removes it from the squad.

How it works inside: [Squads](design/squads.md).
