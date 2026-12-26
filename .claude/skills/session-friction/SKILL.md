---
name: session-friction
description: This skill should be used when the user, in any language, asks what slowed the agent sessions down on a day ("what did yesterday cost us", "daily friction report", "qu'est-ce qui a ralenti nos sessions"), or when a daily check of the sessions is due. Measures the day from every session's transcript, checks the costliest causes one by one, and reports each with its proof and a durable fix to propose. Not intended for fixing what it finds, or for one session's token usage (the Usage window has it).
---

# What slowed the day's sessions down

Report on one day: yesterday, unless the user names another. **Propose; fix nothing**, not even a one-line change, a rule or a setting.

Transcripts are private. Everything stays on this Mac: no transcript text in a pull request, an issue or a web request, and no more than a few words quoted as proof. Only read them. Start no sub-agent.

## 1. Measure

```bash
scripts/session-friction.sh <yyyy-mm-dd>
```

It takes under a minute and asks no model. Check that every session was read: say which ones are marked **not read**.

How to read the tables:

- Times are local. Rows overlap: a command run again is also in its family's row. Never add rows up.
- Tokens are Opus input tokens at list prices: a million is $4.
- "Commands" is where the time went, not all of it lost. A test run is work; the same one fifteen times, or an agent held awake by a CI wait, may be friction.
- "Not resumed" is a cut with no answer after it, counted until the day ends: check that the session was still wanted.
- "Failed, went on" is often on purpose: a test proven by breaking the code, a check still pending (`gh` exits 8).

## 2. Pick

Take the five to eight costliest causes, by time and by tokens. Add a cheap one only if it comes back every day or has an obvious fix.

## 3. Check each one

Look at its worst sightings in the transcript, in `~/.claude/projects/*/<id>*.jsonl` (Codex: `~/.codex/sessions/*/*/*/*<id>.jsonl`). Its times are UTC. What isn't there at that time is a sub-agent's: look in `<id>*/subagents/`, or for Codex in the rollouts whose first line names the session.

```bash
jq -r 'select(.timestamp >= "2026-12-25T02:15" and .timestamp < "2026-12-25T02:36")
  | [.timestamp[11:19], .type, (.message.content // .payload // .content | tostring)] | @tsv' <transcript> | cut -c1-400
```

Then answer, from what you saw and not from the table alone:

1. **Cause**: what made it slow? Read the code, script or setting involved.
2. **Reproducible?** Yes only if you ran it again, the code shows it must happen, or it came back on the days before (measure them too: the Mac's sleep is known for about a week). Say which. Otherwise "seen once".
3. **Already handled?** Search the open pull requests, `docs/`, the project memory and the last reports. A fix that exists but wasn't used is itself the finding.
4. **Where does the lasting fix go?** The first that holds: Nirux itself (every user has the problem), a script or a hook here, a rule in the space's brief, a knowledge brick. An instruction agents must remember is the weakest.
5. **What does it save** a day, roughly?

If the cause stays unknown, say so and what would tell.

## 4. Report

In the user's language, in simple words, conclusion first, one screen or two:

- One or two sentences: what cost the most, and the one fix to start with.
- The day: sessions read, time worked, tokens, hours the Mac slept.
- The causes, costliest first. For each: time and tokens, proof (session, time, count), reproducible or not, cause, fix proposed and where.
- What looked slow and isn't a problem, in a line or two.
- The fixes to decide on, numbered, so the user can answer with numbers.

Give the report in your answer. Once the user picks a fix, it becomes a task of its own; a rule goes through `propose_rule`, a brick through `propose_brick`.
