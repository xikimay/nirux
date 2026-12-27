# Knowledge bricks

What agents learn in a space, kept as facts that prove themselves: the
space's own reach every agent as it starts, those about files only when they
serve. The user reads and decides them in [Knowledge](#shown-in-knowledge).

## The pieces

- **Proof**: something outside the base that a machine checks without a
  model. A merged pull request or a commit on the base branch, a file, words
  a file holds (line breaks and comment marks aside), a committed test (its
  function), or words a web page shows. For the user's own facts: what they
  typed to an agent, what they wrote in Knowledge, a picture or a PDF they
  gave, or what an agent says they said. Knowledge says beside each proof
  what was checked ("typed by you", "text found", "test found"; "unknown"
  when nothing was), never that it is simply right.
- **Brick**: one sentence on at least one proof, about files of one
  repository or folder (paths, folders or `*`/`**` patterns) or about the
  whole space (no path), with a subject of a few words. Never edited: its file under `bricks/` is named by the
  hash of its content and written once. When it stops being true it closes,
  and a new brick replaces it (`replaces`).
- **Recheck**: Nirux checks each standing brick again whenever its
  repository's base branch moves, every 5 minutes at most, and all of them
  once a day, pages included. It reads git objects at the tip (through the git dir,
  bare repositories too), never a working tree, and runs nothing a brick
  holds. The base is `origin`'s default branch as fetched, else the local
  main or master, never a checkout's HEAD. A check git or the network
  didn't answer is tried again at the next pass: the tip and the daily
  check are recorded only once every brick of the repository got an answer.
  A commit is off the branch only when git says the object is missing;
  commit proofs are kept as full SHAs, resolved when proposed. A proof that no longer holds
  makes its brick **failing** (not served); the next check closes it, with
  why, or clears it: a page down once or a stray tip never closes a brick for
  good.

## Up to date

- A pull request, a commit, the user's words or their picture prove a fact *was* true.
  A brick with no file, text, test or page proof expires 90 days after its
  validation or its last confirmation, and isn't served until the user
  confirms it again ("Still True").
- A brick about something macOS may change (`macos`) expires on another
  major version until confirmed there.
- **Corrections**: a sentence the user typed (never a line Nirux typed: a
  Mission's, a pull request round's) in a session that received a brick
  about files, naming its subject and saying it is wrong ("wrong",
  "incorrect", "faux", "erreur"…, or opening on "No," / "Non,"), is recorded
  on the brick. A plain negation ("the layer is not updating, fix it") never
  counts. A fact of the space is never read as corrected: every session holds
  it, so "No, run the tests first" would take away one about the tests; the
  user says that it changed, or retires it.
  Corrections in two different tasks since the brick was last confirmed
  make it **suspect**: not served until the user confirms it or closes it.

## Who writes

The user, by asking any agent ([Keep this](#keep-this)). The Lead proposes
(`propose_brick`). Its `repo` names an anchor as
`start_task`'s does: by name, or by path when two places share one; one
checkout anchored both ways (a folder at a repository's main checkout) is
its repository; left out, the space's default. `propose_brick` also takes
the owner/name of a repository's GitHub remote. Nirux refuses a proposal
whose proofs don't all hold at the base branch's tip (a folder has no
history for a pull request or a commit), a brick that exists or was
dismissed, more than 3 of the agents' own waiting, more than 20 standing in
the space. The
Lead's row says "3 bricks proposed", or "A proof broke" first, on one line
with the rules it proposed (spaces.md); Review, at its right, opens
Knowledge on the oldest one, or a menu when several kinds wait. The user
validates or dismisses each proposal there; validating checks the
proofs once more. Where git didn't answer in time (a busy machine), a
proposal or a validation is told to try again later, never that the base
branch or a proof is missing. Nothing else creates a brick.

## Keep this

The user tells any agent of the space to keep a fact, and its `keep_fact`
makes it a brick at once: their request is the validation. The agent gives
the fact, its subject and the words that ask for it. Nirux doesn't take its
word for them: it finds them itself among the user's last 3 messages.

**Typed by the user** takes two witnesses:

- the conversation's transcript has the words in a message of the user's
  (Claude Code marks the origin of each; Codex's `UserMessage`;
  Antigravity's `USER_INPUT`), outside what Claude marks as pasted;
- the terminal saw them typed (`TypedInput`), before the Enter that sent
  that message: every word of the phrase that asks and half of the sentence
  (a completion types the rest), and no part of it in a text that came in
  one piece, such as a paste or a line Nirux typed. An Enter counts only for
  the message it sent. Each key is noted at the time it is written, before
  the agent can read it, so only the transcript's rounding (a millisecond, a
  second for Antigravity) can put a message before its Enter: a message that reached no terminal (Codex's queue,
  another device) was typed by nobody here, and what Nirux puts in that
  queue is noted as a text that came in one piece. A paste edited since
  still gives itself away: it holds the asking phrase with the few letters
  before or after it. The terminal keeps those texts, the line under way and,
  once it is sent, a fingerprint of each word: in memory only.

The words must also ask, by a phrase of six languages (`KeepPhrases`):
"remember", "keep this", "retiens"…, or, to replace a brick, that it changed.
"Fix the store page" asks to keep nothing, nor does "don't keep this".

| What Nirux finds | What the fact becomes |
| --- | --- |
| typed by the user, and asking | a brick, on a `typed` proof |
| sent, but nothing shows it was typed | a proposal, marked as asked for (10 wait at most, apart from the agents' own 3) |
| the user's words, asking for nothing | an agent's own proposal |
| none of the last 3 messages says it | refused |

So a pasted, dropped or dictated text, a launch prompt, a Mission, a wake, a
message from the iPhone or from a field of Nirux, and one typed before Nirux
last started never make a brick without the user's yes; nor does a Codex
thread Nirux can't tell from its subagents'.

**Antigravity** takes its tools from the user's own configuration, which
Nirux leaves alone: its agents run `Nirux --keep-fact` instead
(`KeepFactCLI`), which asks the app the same thing. The fact goes in as JSON
on its standard input, where the shell expands nothing: "$100" stays as the
user said it. The PreInvocation hook before a model call tells each
conversation the user types in how, once: a new one, one resumed, one begun
outside Nirux (measured on 1.6.4, which names a subagent's root
conversation). The command names its conversation: after a `/resume`, nothing
tells the column which one runs until the turn ends; and the program, since a
terminal has `NIRUX_CLI_PATH` only where it carries Missions. Its transcript
tells a step the user typed (`USER_EXPLICIT`) from a message a hook brought in
(`SYSTEM_SDK`), as Nirux's does one from the iPhone in the middle of a turn.

- One fact stands per subject of the space: another is refused with the
  brick that stands, to pass in `replaces`. The new one takes its scope. A
  proposal that waited meanwhile can't be validated beside it.
- A message asks once: a fact the user undid, retired or dismissed comes
  back, in other words either, only if they ask after that. An Undo leaves
  nothing of the fact, only when the message that asked for it was sent.
- A picture pasted, or a picture or PDF whose path is in the message that
  asks (20 MB at most), is copied under `documents/` by its content's hash, and removed
  with the last brick that names it.
- What looks like a password or a key is refused.
- Every agent of the space gets it as it starts (below).
- The agent's row says "Kept: …" with Undo for an hour, unless something
  there waits for the user, or until the fact is undone, replaced or retired.
- "It Changed…" in Knowledge asks the user how a fact of the space reads
  now: a new brick, on a `written` proof, replaces it.

## Reaching agents

A fact of the space reaches an agent as it starts, a brick about files when
the agent reads or edits one under its paths; each once per session (a
compacted Claude conversation gets it again), all within 3,000 bytes per
session (about 750 tokens). The facts come first, the newest first; where
the space serves bricks about files too, they leave those 1,000 bytes. When
some don't fit, the agent is told how many, for `memory_search` to find, and
Knowledge says which don't. Each line gives the brick's id, its sentence and
its proof ("the user, 2026-12-04"). A conversation that got a fact before it
changed, even twice since, is told which one the new one replaces, and so
when an Undo brings the old one back: first, and past the 3,000 bytes if need
be, as it would go on with what no longer stands.

- **Claude Code**: the SessionStart hook returns the facts as
  `additionalContext`, a subagent's SubagentStart too (its own conversation
  holds none), and the PostToolUse of Read, Edit, MultiEdit, Write and
  NotebookEdit the bricks about the file (measured on 2.1.332). A hook gives
  Claude one answer: what else it says (a Mission's answers, a review's
  checklist) goes in the same context, under the 10,000 units it may hold.
- **agy**: the PreInvocation before a model call injects the facts the
  conversation hasn't had, a subagent's or a resumed one's too, as a system
  message (measured on 1.6.4). A file tool's PostToolUse sets the bricks
  about its file aside for the next one. Both hooks are guarded, so a model
  call doesn't start Nirux for nothing: on the space serving bricks and, for
  PreInvocation, on a conversation without a record yet (to tell it how to
  keep a fact; a headless one leaves none, as the user may go on with it) or
  a phone's message waiting.
- **Codex** opens files through its shell, where Nirux doesn't see them. It
  gets, at a new thread's start, the facts then the bricks about the files
  its branch already changes, after the brief in its
  `developer_instructions` (unless the user's Codex config sets its own),
  which its subagents inherit (0.180). A resumed thread keeps what it got; a
  restarted column gets the brief and the facts that stand once what agents
  get changed. The launch writes the brief and the facts at once, the
  bricks off the main thread (git) as the column starts: a launch line read
  first goes without them. Codex 0.171 has a PostToolUse hook with
  `additionalContext`, behind its own hook trust: not used yet.
- **Grok Build** gets none.

`memory_search` finds the bricks agents may get now; the rest is found by
search too. Space Settings › Defaults › "Give agents the space's bricks"
turns it all off: nothing is served, searched or rechecked.

## Measure

`uses.jsonl` (90 days, about 10,000 lines: past them, a brick reaching a task
again is dropped first, and what the user said last) records each brick reaching
a task (at its start, on a file, or found by `memory_search`), each
correction after it, and each time the user **said a fact again** although
it is kept; never a prompt's text. Knowledge shows, per brick, how many
tasks it reached and in how many a correction followed.

A line of a prompt says a fact again (`KnowledgeRepeat`) when it holds every
word of it with a digit, and two thirds of those with its words of four
letters and more, and denies ("no longer", "ne… pas", "wrong") as many times
as the fact itself does. A prompt that corrects ("No, …") must hold all of
them: the word that misses may be the one that changed. So one told in other
words isn't seen, nor one beside another denial ("B7, not B9"): the count is
low rather than high. Claude's and agy's prompt hooks tell what the user
typed; Codex's `notify` tells it at the end of a turn. What an agent writes
counts for nothing, here or as a correction: a subagent's prompt, a headless
run's (`claude -p`, `agy -p`, `codex exec`), one given at launch (the
agent's arguments hold it), what a Lead or a task tells another (the
Missions' ledger does).

Under the piles, Knowledge gives the last 30 days (`KnowledgeTally`), to
judge the whole by: how many tasks got a brick, and how often a fact kept
over an hour before was said again, once per task and fact. Beside them, how
many bricks stand.

## Files

Under `<state dir>/projects/<space id>/knowledge/`, 0700/0600:
`bricks/<id>.json` (immutable), `documents/` (what the user gave with a fact), `state.json` (checks, closing, suspicion,
confirmation, proposals), `served.json` (what the hook receiver hands out,
absent when nothing is), `sessions/` (what each agent session got, 7 days),
`uses.jsonl`, `flags.jsonl`, `codex/<task>.toml`. A session's record lives while hooks
read it, and goes 7 days after the last.

## Limits

- The receiver finds the space by the terminal's `NIRUX_PROFILE_ID`, kept
  cheap for a hook that runs at every tool use. A task moved to another
  space keeps its old space's bricks until its shells restart.
- A fact kept while a Claude session or a Codex thread runs reaches it only
  when it starts anew, is compacted or, for Claude, resumed. An agy
  conversation gets it before its next model call; but no hook says that agy
  compacted one, so nothing is given to it again.
- A conversation that holds a fact isn't told that the user retired it.

## Links

Whatever is built on bricks says which ones it rests on:

- a brick, through `rests_on` (part of its content, so of its id); each
  must be served when it is proposed;
- any item of "What agents know" (a brief rule, a team rule, a memory), by
  citing the brick's id (`b-…`) in its text.

**Flagging in chain**: when a brick stops being served (closed, failing,
suspect, expired, or itself flagged), a brick resting on it is **flagged**,
and not served until the user confirms it after that ("Still True") or
closes it; down the chain too. "After" compares with when the base
stopped: its closing, failure or suspicion, its expiry date, or for a
macOS change the macOS the brick was confirmed on. Once confirmed past
it, the brick stands on its own: that base no longer bounds how long, or
on which macOS, it is served. A rule or memory citing it shows "flagged"
in Space Memory and in `memory_search`'s excerpt, with which brick and why:
the user edits it. An id the space doesn't hold (a CLAUDE.md shared with
another space, a proposal) flags nothing.

## Piles

The user browses the bricks as piles (`KnowledgeStore.Loaded.piles`): a brick
is drawn once, on the first brick it rests on, and stands at the bottom of a
pile when it rests on none. A closed brick is in no pile; what rested on it
goes on the next one it names, or stands by itself. Each brick says one of
three things: it **stands**, its **proof broke** (failing), or it is **on
hold** (expired, suspect or flagged) until the user confirms it. The state
keeps which proofs a failed check named. Piles where a proof broke come
first. The others stay in the order their bottom brick was validated: a new
brick, or one on hold, moves nothing.

## Shown in Knowledge

One place per space, over the columns: its row in the sidebar under Product
and Board (with how many bricks wait for the user), ⌃⌘K, the Space menu, the
palette, or Review on the Lead's row. The row shows where a Lead may propose
bricks, or while the space holds some. Space Memory lists no brick.

- What waits for the user is on top: the proposals, then the piles, then
  what agents ran into and the retired bricks, both folded. A space with
  proposals and no brick yet shows them alone.
- The bottom of a pile shows its sentence and proofs; the bricks above show
  their title, whole. Those without room are folded together behind a count,
  red when a proof broke among them. A brick on hold is dashed. Every text
  reads at 4.5 to 1 on its card, selected or not.
- The inspector holds the rest of a brick: what broke, its proofs, what it
  rests on and what rests on it, when agents get it, how many tasks it
  reached, its corrections and flags. In a narrow window it opens over the
  piles, by a click or Return; Esc goes back to them.
- A line under the piles says what the last 30 days came to
  ([Measure](#measure)).
- Search reads titles, sentences, paths and ids, and lists what it finds.

**Deciding is the user's alone**, by a click or a key in the place, or by
asking an agent to keep a fact; no tool of an agent's decides by itself. V and X validate and dismiss the proposal selected, and
do nothing on a brick, while a decision is being written, or while the search
field has the keyboard. "Still True" gives a brick on hold back to agents;
"Retire Brick" closes one, and what rests on it goes on hold. Each decision
offers Undo, and ⌘Z in the place takes back the last ones
(`KnowledgeStore.Loaded.undoing`): what it changed goes back as it was, a
check that held meanwhile kept; a proposal waits again. A brick it reopens has its proofs checked
again. Nothing is undone once what it changed moved on, or once another brick
rests on one it added.

## Flags

`flag_knowledge`, for every agent Nirux starts, writes a signal and nothing
else to `knowledge/flags.jsonl` (90 days): a **gap** (a fact the knowledge
lacked), an **error** (a brick proven wrong: a test, CI, the code), a
**contradiction** (two bricks, or a brick and the code, disagree), or an
**environment** problem (what got in the agent's way and isn't its task's
to fix: a tool missing or broken, a setup step that fails, a sign-in that
expired, a test that fails without its change). Nobody answers a flag: the
agent goes on, and asks instead when it can't. One line each; text that
looks like a secret or contact details is refused; the same flag once,
five flags at most, per task and day; the newest 1,000 are kept. The space
is the one whose bricks the agent was served.

- A flag naming a brick shows on its card (those since its last
  confirmation); an error or contradiction from a task that received the
  brick counts like a correction. Two tasks since the brick was last
  confirmed make it suspect when one of them is the user's correction;
  agents alone need three (a Lead and its task, or one CI failure in a
  train, may share one misreading). That is also how CI breaking on a brick
  reaches it.
- A flag naming no brick is listed in Knowledge for the user, who
  dismisses it or asks the Lead for a brick. No agent proposes bricks from
  flags on its own.
- An environment flag names no brick (the tool refuses one), and nobody is
  told when it is written: the tool's answer says so, and to say it in the
  task's result too when it changed what the agent could do. It is listed
  in Knowledge with the others, where the user dismisses it once fixed.
  The Lead's daily pass lists those of its window the user hasn't
  dismissed ([Daily pass](daily-pass.md)): what comes back is a task to
  start, or a line to the user when the fix is theirs.
