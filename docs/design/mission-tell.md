# Mission Tell

> **Design record:** shipped. `--mission tell` is in the app.\
> **Differs today:** the same guarded typing now carries questions and answers too, and a Claude Code child's `ask` returns at once. A Codex child gets tells through Codex's own queue (2026-11-19, below).\
> **User guide:** [Mission handoffs](../missions.md).

Status: design validated on 2026-10-03, implemented. Since 2026-11-08 the
same guarded typing also carries a child's questions and completion to the
parent and the answers back to a Claude Code child, and the Activity feed is
gone (see "Missions without waiting" in [spaces.md](spaces.md)).

Missions only went child → parent (`ask`, `completed`). When the parent agent
had something for a child (a follow-up, review output, "run /code-review then
/premortem"), the user copy-pasted it into the child's terminal by hand. On
2026-10-02 this showed up as "dans la session de la PR 6, run: /code-review
/premortem ...", "quel output de la review que je t'avais donné pour PR 2", and
"est-ce qu'on a run /code-review dans sa session ?".

`--mission tell` lets the parent agent send a message that Nirux types into the
child's prompt.

## Decided

- **One new command, parent side:**
  `"$NIRUX_CLI_PATH" --mission tell --branch <child-branch> --message "<text>"`.
  The branch names the child among this parent's Missions (the parent knows
  branches, not Mission IDs); the newest Mission wins when a branch had
  several. Same 500-character limit as the other commands (4,000 since
  2026-11-17, see below).
- **Delivery is guarded typing, not a hook** (a Claude Code session with
  Nirux's waiter hook now gets it without typing: docs/design/mission-delivery.md,
  section 4). Nirux types the text and Enter
  into the child's prompt, like the Resume button, only when
  `AgentStatusMachine.isPromptFree` holds: the column's interactive `claude`
  is in front, it was already running when the parent sent the message, it
  took a prompt since it started (Claude Code shows some dialogs before any
  hook could list them), its turn is over, no dialog is listed, and nothing
  was typed since its last prompt went in. Otherwise the message waits in the
  ledger, and Nirux tries again when a turn ends (Stop or StopFailure). Nirux
  records the message as typed before typing it, so a failed save never types
  it twice. Typing, unlike a Stop hook's `block` reason, also works for slash
  commands and for a child that is already idle (a Stop hook never fires
  again on an idle session).
- **Raw text.** No prefix, so `/code-review` stays a slash command. The child
  can't tell the parent from the user, which is fine: the parent acts for the
  user. A Lead's tell to a task that doesn't report to it has a header line
  (spaces.md, "The Lead").
- **Typing reopens a completed Mission.** Most follow-ups come after
  `completed`, so once the message is typed the Mission is `active` again and
  the child can `ask` and `completed` again. A message still waiting doesn't
  reopen anything, nor does one the child answered with `completed` after it
  took it: a hook's tell is recorded at the end of the turn that read it,
  counted from when the model read it, and that turn may ask or report while
  its claim is open.
- **A day at most, its sender told.** A message waits for the child's next
  free prompt, however long its turn runs, up to a day
  (`MissionEvent.typableUntil`). An hour after it was sent, still untyped, its
  sender gets one `[Nirux Mission]` line saying what holds it
  (`heldNoticeAt`). Nirux gives it up, telling the sender (`expiredAt`), once
  its day ran out, its task closed, or a `claude` started after the message
  confirmed another conversation. The message is for the conversation its
  child held when Nirux recorded it (`MissionEvent.childSessionID`, read
  from the agent the status refresh last saw in front): a restart resuming
  it, as Nirux's relaunch does, still gets it, once that `claude` took a
  prompt (a resumed one may show a dialog its hooks don't tell) or its
  session record says it sits idle at its prompt (`ClaudeSessionRecord`,
  2026-11-19); one that
  hasn't said yet which it holds keeps it waiting. One recorded with no
  conversation (an older build's, or before any was confirmed) counts as
  for the same. Until
  2026-11-17 an untyped message was dropped silently after an hour: a review
  the Lead sent at the start of a task's 75-minute turn was lost that way.
  The missions log now records a turn at work holding a message too, once per
  message, after `missionMessageStallAge`.
- **`/clear` counts as a prompt.** It fires SessionStart (`source: clear`),
  not UserPromptSubmit; without this, a `tell` of `/clear` would block every
  later one. Other built-in commands (`/model`) fire neither: the next `tell`
  then waits for a prompt from someone else.
- **`tell` waits like `ask`:** up to 90 s for Nirux to type the message. 0
  typed; 3 not typed yet, and the same command again resumes the wait instead
  of queuing the text twice (like `ask`, its ID is derived from the text; a
  message typed less than 60 s ago counts as that same one); 4 no Mission on
  that branch from this terminal, a child Nirux delivers nothing to, or
  handoffs off; 2 usage; 1 state.
- **Ledger:** a new event kind `instruction` (parent → child), with
  `childConsumedAt` set once typed. Nirux routes only events that carry the
  recorded parent identity; as for `reply`, any process of the user that can
  write the queue can forge one.
- **Docs:** the README and the `nirux-worktree` skill describe `tell`.

## Not in this version

- **`--mission status`.** Live agent state lives in the app's memory, not in
  the ledger, so the CLI would need a new state file. A `tell` that ends with
  "then report with `completed`" answers "did it run /code-review?" through the
  existing inbox.
- **Codex children** (until 2026-11-19, see below). Codex reported no
  dialogs, so Nirux couldn't prove its prompt was free.
- **Messages over 500 characters.** Long review output goes in a file; the
  `tell` gives its path.

## Longer messages (2026-11-17)

The Lead hit the limit daily and wrote scratchpad files for it. Why 500: the
CLI's `--message` limit, shared by every command. The real constraint was
the typing: one `write` on the main thread, while the terminal's input queue
holds about a kilobyte and empties only as the agent reads (see Branch
Review's send).

- `tell` and `reply` (the Lead's and a task's tools, the CLI, the user's
  answer popover) hold 4,000 characters. Questions and results stayed at
  500 until 2026-12-14 (see below).
- A message past `PtySession.inputQueueBytes` with its Enter is typed with
  `pasteInBackground` (off the main thread, as the agent reads it, 30 s at
  most), Enter once it is all in, still all the prompt holds: no key since,
  no dialog keys would answer, the same agent in front, its task open. A
  background subagent at work doesn't stop it (the main prompt is free), and
  a wheel scroll's arrows aren't passed on meanwhile (inside the paste they
  would be its text).
  - It counts as typed only once its Enter went in: until then `tell`
    answers that Nirux is typing it, and the CLI keeps waiting.
  - None of it reached the terminal (its agent left first): it waits for the
    next free prompt, under the same rules.
  - Some of it did: never typed again, a copy would follow the fragment. A
    tell is given up (`expiredAt`), an answer or a question counts as typed.
    All of it in the prompt, unsent (someone typed, a dialog opened): the
    user gets a toast to press Enter there, and a task's sender a
    `[Nirux Mission]` line. Only its start (the agent stopped reading, or
    left): a toast to clear it, and the sender may send it again.
- Limits count characters, and scalars too: what Nirux types stops at
  `TypedPromptSanitizer.maxCharacters` scalars.
- A file the message points to was rejected: one in the task's worktree shows
  in git status and can get committed; one in Nirux's state folder sits
  outside the task's project, so Claude asks the user before reading it.

## Questions and results as long (2026-12-14)

On 30 days of this space's sessions, `ask` and `completed` refused a
message over 500 characters 91 times (up to 2,784), in 71 of the 148
sessions that used them; each agent shortened it and ran the command again.

- Every Mission message holds 4,000 characters
  (`MissionEventCLI.maxMessageLength`) and is typed as a `tell` is. A
  refusal names the message's length.
- `list_tasks` repeats a waiting question or a result up to 500 characters
  and says how many it left out; `read_thread` adds the open question and
  the result whole when its summary cut them (`TaskThread.wholeMessages`).
- Typed, a question's or a result's words give way only past the scalars
  Nirux types, ending on `MissionPromptText.cutNote` for the Lead (which
  has read_thread) and `cutMark` for another parent; a question keeps the
  line that names it. The reply popover scrolls a question taller than
  `maxQuestionHeight`.
- A turn's last line sent on as its question stays at 500
  (`TurnEndText.parentQuestionLength`): a row's question, not a report.

## Codex children (2026-11-19)

The user asked that any task's agent hear from its parent and the Lead.
Codex 0.167 has its own way in: `codex queue --thread <id> --message <text>`
stores the message with the thread, and Codex starts it as a prompt only
once that conversation is idle, not after an Esc. Probed live, nothing
reaches the terminal: an idle Codex started it at once, a draft stayed in its
composer untouched, a busy one finished its turn first. So Nirux types
nothing into Codex (`CodexQueue`, `queueForCodex`).

- **Which thread.** Codex's notify also reports threads it runs out of
  sight: one titles each new conversation, seen right after the first turn.
  `ForegroundSessionTracker` counts a thread as the column's once its only
  message is the prompt that `codex` was launched with (the notify carries a
  digest, never the text), or once `codex resume <id>` named it. A fork
  (`/side`, a forked sub-agent) holds the forked messages too, so it never
  proves itself, even when its turn ends first. With a launch prompt, no
  thread binds before the proof; once proven, no other replaces it, which
  also keeps a relaunch from resuming the title's thread. A `codex`
  launched without a prompt proves none: a tell to it is refused, or given
  up at the next check once it turns out to be one (it was restoring, or an
  editor was in front). One that started another conversation with /new keeps
  getting messages on the first, and a relaunch resumes the first: the
  title's thread, which came up after every first turn, made following the
  last thread worse.
- **When.** Codex sends OSC 7501 like agy (`app=codex`): Nirux hands a message
  over only while the `codex` it was sent to (or one resuming its thread)
  last said `done` or `idle` (`codexQueueRefusal`). Codex says each state
  once, so its status stays while a Ctrl-G editor or a ^Z shell is in front,
  and one read on an empty process table is kept for the `codex` in front
  then; the process is checked where the status is read. After an Esc Codex says
  `idle` too, and its queue starts nothing until another turn ends: the
  message waits there, and the notice below says so. Nirux doesn't hold it
  itself, since a resume replays turns as `working` then `idle` without an
  Esc. Codex would wait for an idle thread anyway; waiting here keeps the
  day's lifetime, the held notice and the give-up as they are for Claude
  Code. One message per Codex is handed at a time, so its queue
  keeps their order. Codex's status on its row still comes from its notify
  and its output.
- **Typed** once `codex queue` exits 0, run with what runs that `codex`
  (its binary, or npm's `node …/bin/codex`), so the same build takes it.
  The message goes as `--message=<text>`: one starting with "-" stays a
  value. If Codex then reports nothing for 20 s, the sender and the user
  hear that it hasn't started it, and not to send it again. A refusal (an
  older Codex, a thread it doesn't know) leaves it waiting; after three
  refusals (the stall watch's retries ask again, but don't count) its row
  says Codex didn't take it. The text is sanitized as typed text is. No answer within 30 s gives it up
  untold to Codex again, its sender told: Codex may hold it.
- It goes as text: a slash command doesn't run in Codex.
- A Codex child's `ask` still waits for its answer.

## Antigravity children (2026-11-20)

agy 1.5.12 has no queue of its own, so Nirux types into it, behind the same
`promptRefusal` as Claude Code: a branch reads agy's OSC 7501 instead of
hooks. Its prompt is free once the `agy` in front (the one sent to, or one
resuming its conversation) said `done` and no key reached the terminal since
its turn began (the Enter that sent its prompt, else its first `working`;
another `working` after a dialog is the same turn's, a new prompt's Enter
starts a new one even when the last turn's end was missed, and keys
answering that dialog don't count, up to the one that answers it). A state
read on an empty process table goes to the `agy` last seen in front. Seen live: agy says `idle` at
the first key after `done`, but a key typed while it works stays in its box
and it still says `done`. Its dialogs say `blocked`, and `error` holds the
message like a failed turn. An `agy` that ran no turn since it started, as
one Nirux resumed after a relaunch, is free once it says `idle` and no key
that may leave a draft reached its terminal since the terminal started (keys
typed while its shell loads wait there for it), except for keys answering its
dialogs (`agyFirstPromptRefusal`, 2026-11-23). Probed on agy 1.5.15: its
sign-in and folder trust screens say `blocked` and stay so until answered;
`idle` comes with its empty prompt, under a "esc to dismiss" notice that
leaves pasted text in the prompt; `--continue` and an unknown `--conversation`
open an empty prompt too. One launched with a prompt (`-i`) says `idle` about
a second before that prompt's `working`, so it waits for that turn. A paste
and its Enter in one write go in (probed). A message goes only to the agent
its Mission names, so one for a Claude Code child is never typed into an agy
that took its terminal, nor a question into an agy parent, which polls with
`receive`. A slash command is refused for an agy child: agy runs it itself,
with no turn to end, and the text Nirux typed would hold every message after
it as a draft.

## Taking one back (2026-12-23)

A task may ask or report something while the Lead's next message still waits
for its turn to end, and that message is then wrong. The Lead takes it back
with `withdraw_tell(message)`; before, it went in all the same.

- **Which:** a tell of the Lead's own, waiting for a prompt or held with
  `after`, to any task of the space. Not a task's tells to its sub-tasks.
- **By its id,** one for life: a held tell keeps it once its merge releases it
  (`MergeWait.id`), which also keeps a relaunch between the two saves from
  sending it twice. `tell` gives it when the message isn't typed at once,
  `list_tasks` in one line per waiting tell (time and first words, the rest
  counted past `WaitingTell.named`), and so does the line that ends a task's
  question or result when a tell to it hadn't gone in
  (`WaitingTell.crossingLine`): without it the Lead wouldn't think of it in
  time.
- **Whole or not at all.** Typing and this run on the main thread, so a
  withdrawal loses only to a message already on its way: being pasted, being
  handed to Codex, or claimed by a hook. The answer says which, and nothing
  changes. A letter no hook claimed is taken back first (`retract`), then the
  ledger records it; when it can't, the message still goes, and the answer
  says so. Nirux withdraws nothing on its own.
- **In the ledger:** `withdrawn`, beside `expiredAt`, where an older build
  stops too. No held or given-up line follows; `read_thread` and the daily
  pass say withdrawn.
- **An answer is replaced, not withdrawn,** so the task never waits without
  one: the Lead's next `reply` to the same question takes the first one's
  place in one save, under a new id, while Nirux hasn't typed it. Not an
  answer the user wrote, nor one a blocking `ask` (Codex, Antigravity) reads
  from the ledger at any moment.

## Enter once the prompt shows the line (2026-12-31)

Probed on Claude Code 2.1.358: while it reads a picture whose path was
pasted, it drops an Enter. A path alone or among words, typed with its Enter
in one write, stayed in the prompt each time, recorded as delivered. Every
line Nirux types into a prompt now goes through `submitPaste`, which #1434
wrote for the messages from a phone:

- The paste first, then Enter once Claude Code's prompt shows it: 30 to 80 ms
  after, for a line or for 70. A prompt Nirux can't read gets its Enter a
  second later.
- At rest, Enter again each second while the prompt still shows the line, for
  5 seconds. It is the same Enter for the rest of Nirux: the turn stays that
  line's, the message is recorded once.
- Taken: Claude Code's prompt hook ran and the line left the prompt. A skill
  runs that hook, `/compact` doesn't: after 4 seconds without it, an empty
  prompt says that the command went. Antigravity says it works, within 20
  seconds.
- Nothing says so in time: a toast, and a Mission's sender hears that the line
  may still be there. Words and an Enter of the user's before Nirux's make the
  turn theirs: the line may have gone with them, and both hear that instead.
- **Recorded at the first Enter, as before,** not once taken: Nirux closing in
  between would type it twice (`Specs/MissionMailbox`,
  `_Buggy_TypingCrash`). It closing in the second before the next Enter loses
  the line instead (`_Buggy_WatchCrash`).
- Codex children don't change: their messages go through its own queue.
