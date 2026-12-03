# Agents from other terminals: probe

> **Design record:** plan item 7 of "Nirux, the essentials": proof before building. Nothing is built; the answers come from `docs/design/outside-agents-probe.py`, run on 2026-12-03 with Claude Code 2.1.334 and the installed Nirux app.

Before Nirux shows agents started in other terminals, two questions:

1. Can a `claude` started outside Nirux tell Nirux what it is doing through its hooks, without slowing sessions down?
2. Does resuming in Nirux a conversation still open at its prompt in another terminal damage it?

## How the probe runs

Every `claude` runs in a demo HOME, so its settings, session records and transcripts stay there; the login keychain folder is linked in so it is signed in. No `NIRUX_*` variable reaches it. Nothing under the real `~/.claude` or `~/.codex` is written, and the probe checks it at the end: no session record or transcript of its sessions in the real `~/.claude`, and the real `~/.claude.json` doesn't name the demo folder. Haiku answers about 15 short turns; a run takes under two minutes.

## 1. Hooks from another terminal: yes, with an async hook

Nirux's hooks live in `~/.claude/settings.json`, so every `claude` on the Mac already runs them. Outside Nirux the `NIRUX_AGENT_UUID` guard reduces each to `sh` and `cat`.

What one hook event costs the session that waits for it (40 runs after 5 warm-ups):

| Hook command | Median | 90th percentile |
|---|---|---|
| Outside Nirux, today's guard (`cat`) | 7.5 ms | 7.8 ms |
| Outside Nirux, the Nirux receiver runs and drops the event | 15.0 ms | 15.8 ms |
| Inside Nirux, the receiver writes the event | 17.1 ms | 17.8 ms |

Telling Nirux costs about 10 ms more per event than today if `claude` waits for it, and a session sends two events per tool call.

It doesn't have to wait. Three tool calls, with a hook that sleeps 1 s on each tool event (`claude -p`, Haiku):

| Hook entry | Run | Events the hook got |
|---|---|---|
| None | 6.4 s | – |
| Synchronous | 13.5 s | all 9 |
| `"async": true` | 6.2 s | 8: all but Stop |

`claude -p` exits before its async Stop hook runs. In an interactive session, the case that matters, it arrives: SessionStart, UserPromptSubmit and Stop for a one-line turn.

An outside event carries `session_id`, `transcript_path`, `cwd`, `hook_event_name` and the event's own fields, and no `NIRUX_AGENT_UUID`. The hook runs as a child of the `claude` process (directly, or under its `sh`), so Nirux can find it by pid, and its terminal from there.

**Answer: yes.** A second Nirux entry with `"async": true`, guarded the other way (`NIRUX_AGENT_UUID` empty), costs an outside session nothing it waits for. Sessions in Nirux keep today's synchronous entry, unchanged. The price: an async hook can't answer a permission request, so Nirux shows an outside session's Working, Needs you and Done, and the user approves in its own terminal.

To build it:
- `AgentHookInstaller` writes the async entry beside today's. The probe doesn't find the oldest Claude Code with `async`.
- `AgentHookEvent.isFromNiruxTerminal` drops events without `NIRUX_AGENT_UUID` today: outside events need their own path, keyed by `session_id`.
- Each outside event is one more line in `hook-events.jsonl`, read with the others. No session waits on it.

## 2. Resuming while open elsewhere: it forks the conversation

Terminal A runs `claude`, takes one turn ("ONE") and stays at its prompt. Terminal B runs `claude --resume <A's session id>`.

- B opens with no warning and no dialog, under the same session id, and both write to the same transcript file.
- Each keeps its own memory. B said TWO, then A said THREE. Asked for every word so far, A answered "ONE, THREE" and B "ONE, TWO".
- The file stays intact (96 lines, each one parses) but holds two branches from the same message.
- A later `claude --resume` of that id follows one branch and answered "ONE, THREE": B's turn is gone from the conversation the model sees, though still in the file.

Claude Code has a guard of its own ("is open in another Claude Code process, so this started a copy"), but its code has it only on the `claude --bg` path; the resume in a terminal above got none.

A copy is safe. `claude --resume <id> --fork-session` while A was open got a new session id, left A's transcript unchanged byte for byte, and knew the history: it answered "ONE, TWO", and A still answered "ONE".

Nirux can tell when a conversation is open elsewhere: Claude writes `<config>/sessions/<pid>.json` with the `sessionId` and the pid holding it (here A, alive, `idle`). Nirux already reads these records, for their status (`ClaudeSessionRecord`).

**Answer: yes, it damages it.** The two terminals fork it silently, and a later resume drops one side's work. So Nirux resumes in place only a conversation no live `claude` holds. One still open elsewhere starts as a copy (`--fork-session`), and Nirux says so: the other terminal keeps the original.

## Running it again

```sh
python3 -I docs/design/outside-agents-probe.py "$(mktemp -d)" \
  /Applications/Nirux.app/Contents/MacOS/Nirux "$(readlink -f ~/.local/bin/claude)"
```

It prints each part and writes `report-ABCD.json` in that folder. Run it again after a Claude Code update before building on these answers.
