# Nirux

Run coding agents in parallel on your Mac. Each task gets its own Git worktree.

**[Download for macOS 14+](https://github.com/xikimay/nirux/releases/download/nightly/Nirux.app.zip)** · [Windows preview](Apps/Windows/README.md) · [Documentation](docs/README.md) · [Build from source](docs/development.md#build-test-run)

![Nirux showing Claude Code’s changes beside a music player preview](docs/images/nirux.png)

## Install

[Install Git and a coding agent](docs/getting-started.md#first-launch) (Claude Code, Codex, Antigravity or Grok Build).

1. Unzip the nightly build (alpha) and move `Nirux.app` to `/Applications`.
2. Open Nirux, choose **Space › New Space…** and add your repository.
3. Press **⌘N**, describe a task, choose your agent and press **Return**.

<a name="agent-status-hooks"></a>Nirux adds [status hooks](docs/agent-status.md#status-hooks) to your agents’ global settings so you can see which tasks need you.
