# Nirux

Run coding agents in parallel on your Mac. Each task in a repository gets its own Git worktree.

**[Download for macOS 14+](https://github.com/xikimay/nirux/releases/download/nightly/Nirux.app.zip)** · [Windows preview](Apps/Windows/README.md) · [Documentation](docs/README.md) · [Build from source](docs/development.md#build-test-run)

![Nirux on macOS: the tasks, one of them waiting for an answer, then the open task’s terminal with its tests beside the code they cover](docs/images/nirux.png)

## Install

[Install Git and a coding agent](docs/getting-started.md#first-launch) (Claude Code, Codex, Antigravity or Grok Build).

1. Unzip the nightly build (alpha) and move `Nirux.app` to `/Applications`.
2. Open Nirux, choose **Space › New Space…** and add your repository.
3. Press **⌘N**, describe a task and press **Return**. To choose another agent, open **Options**.

<a name="agent-status-hooks"></a>To track sessions, Nirux adds [status hooks](docs/agent-status.md#status-hooks) to the global settings of Claude Code, Codex and Antigravity (after its first use), without replacing your own hooks.
