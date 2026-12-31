# Getting started

[Install Nirux](../README.md#install) on macOS 14 or later. Open it from `/Applications`. You can also use `~/Applications` if there’s no copy in `/Applications`.

Nightly builds are signed and notarized. To turn off automatic updates, uncheck **Nirux › Install Updates Automatically**.

## First launch

You need Git and one of these command-line agents for a repository task.

| Agent | Command |
| --- | --- |
| Claude Code | `claude` |
| Codex | `codex` |
| Antigravity | `agy` |
| [Grok Build](agent-status.md#supported-agents) | `grok` |

The **Getting Started** checklist in the sidebar can install Git through Apple’s Command Line Tools. It also offers installers for Claude Code and, if you have Homebrew, Codex. Sign in when the agent opens. **Connect** installs the GitHub CLI and signs you in, for [pull requests](pull-requests.md); a project can do without it.

Nirux looks for agents in common installation paths. If yours already runs in a Nirux terminal, you can skip the installation prompt.

The checklist also shows [agent skills](agent-skills.md), [status hooks](agent-status.md#status-hooks) and shortcuts. Close it with **×**. To bring it back, press **⌘P** and choose **Show Getting Started**.

### Ask an agent to set Nirux up

**Set Up Nirux** hands the rest to your agent. It is checked beside a project’s first tasks when you open Nirux for the first time, and you’ll find it later in the checklist or with **⌘P**. The agent reads what the space on screen has set up, does what it’s allowed to, and asks you for the rest on a card. It works in the space’s folder, without a branch, and any of the four agents can do it.

Later, ask the agent in a Nirux terminal what isn't set up yet, or to set it up. It reads the state of its space (GitHub, the Lead, the merge queue, what agents may do alone, the iPhone, the space's rules), does what is safe and asks you for the rest on one card.

| It does this itself | It asks you on a card | You do it in Nirux |
| --- | --- | --- |
| Fills in a repository's [merge queue settings](pull-requests.md#fill-in-the-merge-queue) from git and GitHub | Letting the Lead start the queue | Starting the queue yourself, and any value you chose before |
| Changes the display and Nirux's alerts | An option that sends text to a model | |
| Turns off what agents may do alone, lowers a task budget, picks a stricter permission mode | The other way: each right, a higher budget, a looser mode | |
| | The Lead and team, showing tasks in Nirux Cloud | Turning the team off, or the kept conversations, setup scripts, environment variables, the Nirux Cloud server |
| | Signing in to GitHub, and [each step to your iPhone](nirux-cloud.md#set-it-up-with-an-agent): the card's button opens the right place | The sign-in itself, your server's address and tokens, the pairing |

The card waits under **Needs you**, and **⌘J** opens it. Nirux writes its words, not the agent. What you asked for comes ticked, and what the agent suggests doesn't. You always tick these yourself: merging without asking you, a mode where every command runs without asking, and no longer refusing what can't be undone. **Allow** sets what is ticked. What you leave out, or answer with **Not Now**, isn't asked again for 90 days, unless you bring it up. A yes typed to the agent gives nothing.

A right to merge counts only when you gave it with a click in Nirux: [one written into its files](design/agreements.md#the-mark-on-a-right) doesn't.

Each change shows for an hour on the agent's row, `Set up: Merge queue of widgets`, with **Undo**. Undo puts back what nobody changed since. It goes when you close that task or quit Nirux; the change stays.

Antigravity and Grok have no Nirux tools: they run `Nirux --agent-tool read_setup` and `Nirux --agent-tool change_setup` instead. Nirux tells Antigravity about the first through [its hook](agent-status.md#status-hooks), and that one gives the second.

## Your first task

1. Choose **Space › New Space…**. A space groups related repositories and tasks.
2. Choose **Add Repository…**, select your repository and click **Create Space**.
3. Press **⌘N**, describe the change and press **Return**. To choose another agent, open **Options**.

![New task in Nirux with Claude Code selected](images/new-task.png)

Nirux fetches the base branch and starts your agent on a new branch in a separate folder (a Git worktree). Your checkout stays untouched. Press **⌘N** again to start another task in parallel.

Each task opens a workspace in the sidebar. Its columns can show a terminal, editor or browser side by side. For a plain shell, press **⌘N** and then **Return** with an empty prompt.

## When an agent needs you

A task turns amber when it needs an answer. Press **⌘J** to jump to a waiting agent. When Nirux is in the background, it sends a notification and shows the count on its Dock icon.

## Next

- [Spaces and tasks](spaces-and-tasks.md) covers branches, cleanup and the Lead agent.
- [Mission handoffs](missions.md) explains how agents pass questions and results between tasks.
- [Pull requests](pull-requests.md) explains how to set up the GitHub CLI for reviews and CI checks.
- [Keyboard shortcuts](keyboard-shortcuts.md) lists the available commands.
