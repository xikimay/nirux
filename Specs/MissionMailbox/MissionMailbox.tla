--------------------------- MODULE MissionMailbox ---------------------------
\* Models: NiruxCore/Sources/NiruxCore/Squad.swift
\* Models: Sources/Nirux/Views/SquadThreadView.swift
\* SquadDraft models the recipient check between composing and posting.
\* Models: Sources/Nirux/Views/NiruxShellView+Squads.swift
\* Models: Sources/Nirux/Views/NiruxShellView+KeptSquads.swift
\* Models: Sources/Nirux/Views/NiruxShellView+SquadPicker.swift
\* SquadProposal models revalidation between discovery and consent.
\* Models: Sources/Nirux/Views/NiruxShellView+LeadWords.swift
\* SquadMail models ownership and invalidation above this transport.
\* Models: Sources/Nirux/Views/NiruxShellView+ExternalTools.swift
\* Models: Sources/Nirux/Model/AgySquad.swift
\* SquadTerminals models Antigravity's server and restore choices.
\* Models: NiruxCore/Sources/NiruxCore/MissionDelivery.swift
\* Models: Sources/Nirux/Views/NiruxShellView+MissionHooks.swift
\* Models: Sources/Nirux/Views/NiruxShellView+MissionWorkspaces.swift
\* Models: Sources/Nirux/Model/MissionWaitHook.swift
\* Models: Sources/Nirux/Model/Mission.swift
\* Models: Sources/Nirux/Views/NiruxShellView+MissionWaits.swift
\* Models: Sources/Nirux/Views/NiruxShellView+Persistence.swift
\* Models: Sources/Nirux/Views/NiruxShellView+WithdrawTell.swift
\*
\* One Mission message for a claude session (docs/design/mission-delivery.md).
\* Nirux's pass (typeMissionMessages, leaveToHook) posts it to the session's
\* mailbox while a waiter hook is armed, takes it back and types it when none
\* is, and settles a hook's claim once the session's transcript shows the
\* model read it (checkClaim, settle; a failed record keeps the claim and
\* tries again, recordLater). Claude can drop the Enter of a typed message
\* (while it reads a picture in it): the message is recorded all the same, and
\* Nirux presses Enter again while the prompt shows it, or tells its sender
\* (submitPaste). The waiter claims and prints it; the session can end and be resumed; Nirux can quit or crash, which ends the
\* session (its terminals go), and settles the mailbox at launch. The Lead can
\* withdraw a tell (withdraw_tell), or replace an answer, a withdrawal and a new
\* message in one save (reply): taken out of the waiter's reach first, then
\* recorded; one a waiter claimed, or being typed, stays as it is.
\*
\* A letter moves by one rename, and its id's marker keeps a second copy out:
\* place is one value. Nirux's actions run on its main thread, one at a time;
\* a pass's decision (places, isArmed) and its act are two steps, since the
\* waiter runs meanwhile. A letter a waiter printed reaches the model only in
\* the session it was claimed for, while that session runs, and its line is
\* in the transcript before the turn's Stop or SessionEnd, and that line is
\* what modelRead finds. Typing happens at a free prompt only. The message
\* never expires, like an answer (a tell gives up after a day, a question
\* after an hour). Passes and claim checks run whenever they can (in Nirux,
\* hook events and timers start them). Not modeled: another session id
\* (/clear, /resume), other messages and columns.
\*
\* Nor a squad's mail (docs/design/squads.md): it travels as a Lead's notice
\* and changes no step of a Mission message. The same steps hold for it, its
\* store being its squad in state.json, where a mail is pending until
\* noteTaken:
\* - It never expires. A relaunch queues it again under its id before any pass
\*   (sendSquadMailAgain): its letter is where the last run left it, as after
\*   Launch.
\* - queueSquadMail records a mail neither queued nor being typed. A pass, or a
\*   typing that ended, puts back what still waits before anything else runs,
\*   so out of both means delivered, left unsent with the user told
\*   (reportUnsent), or its agent's column gone.
\* - While its squad waits for the user, nothing is posted, and a letter is
\*   taken back from an armed waiter too: Retract's rename, which a waiter
\*   armed after Decide meets as well. It stays owed, and is typed once they go
\*   on: a wait like the one for a free prompt.
\* - noteTaken saves before the claim or the letter goes, as CheckEnd and
\*   TypeRecord do. A save that failed has no recordLater: the next one records
\*   it, and a crash before that sends the mail again, claimed or typed, as in
\*   _Buggy_TypedStoreFails.
\* Not modeled for it either: a squad closed, then brought back by Undo.
\*
\* Nor the user's own words to a Lead, sent with ⌘N (docs/design/spaces.md):
\* they travel as a Lead's notice too (isFromUser) and change no step of a
\* Mission message. Their store is wordsToGive, on the Lead's workspace in
\* state.json, where they are pending until noteTaken:
\* - No hook gets them (typeLeadNotices tells leaveToHook so): place stays
\*   "none", and only the typing steps hold for them.
\* - They never expire. Every pass queues the Lead's oldest again
\*   (queueLeadWords), after a relaunch too, unless they are being typed or
\*   handed to its Codex.
\* - While a question its claude ended a turn on shows, nothing is typed
\*   (holds): a wait like the one for a free prompt.
\* - Once no Lead can take them, or when its agent ends before Enter, they go
\*   back to the space's next ⌘N sheet (giveBackWords), out of the store and
\*   the queue in one step of the main thread: a withdrawal, which no pass
\*   types after. It leaves those being typed, but for a Lead that closes: the
\*   sheet may then show what the Lead just read.
\* - noteTaken saves after Enter, as TypeRecord. A crash before it types them
\*   again, as in _Buggy_TypingCrash, and so does one after a save that
\*   failed, as in _Buggy_TypedStoreFails. From a backup, which may hold what
\*   the Lead has read since, they go to the sheet, not to the Lead.
EXTENDS Naturals

CONSTANTS
    MaxCrashes,
    MaxSessionEnds,
    CrashInTypingWindow, \* a crash between a typed Enter and its record
    SlowRead,            \* the model reads a letter while a transcript read is in flight
    StoreCanFail,        \* missions.json can't be written
    SweepDropsOldClaims, \* before #963: the launch sweep drops a day-old claim
    ForgetsUnrecorded,   \* before #963: settle forgets a claim whose record failed
    CanWithdraw,         \* the message is a tell its Lead may withdraw, or an answer it may replace
    WithdrawLeavesLetter, \* never shipped: a withdrawal recorded, its letter left to the waiter
    Unwatched,           \* before submitPaste typed messages: nobody looks after Enter
    CrashInWatchWindow   \* a crash between an Enter claude dropped and the next one

VARIABLES
    place,      \* "none", "waiting", "claimed", "owed"
    claimEpoch, \* the session run that claimed it
    store,      \* "pending", "delivered" or "withdrawn" (MissionStore)
    app,        \* "up" or "launching"
    step,       \* the pass: "idle", "post", "retract", "type", "typing", "typed"; or "withdraw"
    held,       \* missionWaits.typing holds it: no pass types it
    check,      \* a transcript read in flight: "none" or "reading"
    checkRead,  \* what it found
    checkEnded, \* sessionEnded, for that read
    session,    \* "running" or "ended"
    epoch,      \* which run of the session
    ends,
    crashes,
    waiter,     \* "none", "armed", "holding" (claimed, not printed yet)
    printed,    \* the waiter printed it: claude gives it to the model
    transcript, \* the model read it from the hook
    seen,       \* times the model got it
    told,       \* typed but its agent ended before Enter, or nothing says it took it: its sender is told
    dropped,    \* the watched Enter claude dropped: "no", "shown" at its prompt, or "gone" with its session
    retrying    \* a read claim whose record failed waits for recordLater

vars == <<place, claimEpoch, store, app, step, held, check, checkRead, checkEnded,
          session, epoch, ends, crashes, waiter, printed, transcript, seen, told, dropped, retrying>>

MaxEpoch == MaxSessionEnds + MaxCrashes

TypeOK ==
    /\ place \in {"none", "waiting", "claimed", "owed"}
    /\ claimEpoch \in 0..MaxEpoch
    /\ store \in {"pending", "delivered", "withdrawn"}
    /\ app \in {"up", "launching"}
    /\ step \in {"idle", "post", "retract", "type", "typing", "typed", "withdraw"}
    /\ held \in BOOLEAN
    /\ check \in {"none", "reading"}
    /\ checkRead \in BOOLEAN
    /\ checkEnded \in BOOLEAN
    /\ session \in {"running", "ended"}
    /\ epoch \in 0..MaxEpoch
    /\ ends \in 0..MaxSessionEnds
    /\ crashes \in 0..MaxCrashes
    /\ waiter \in {"none", "armed", "holding"}
    /\ printed \in BOOLEAN
    /\ transcript \in BOOLEAN
    /\ seen \in 0..3
    /\ told \in BOOLEAN
    /\ dropped \in {"no", "shown", "gone"}
    /\ retrying \in BOOLEAN

Init ==
    /\ place = "none"
    /\ claimEpoch = 0
    /\ store = "pending"
    /\ app = "up"
    /\ step = "idle"
    /\ held = FALSE
    /\ check = "none"
    /\ checkRead = FALSE
    /\ checkEnded = FALSE
    /\ session = "running"
    /\ epoch = 0
    /\ ends = 0
    /\ crashes = 0
    /\ waiter = "none"
    /\ printed = FALSE
    /\ transcript = FALSE
    /\ seen = 0
    /\ told = FALSE
    /\ dropped = "no"
    /\ retrying = FALSE

\* No claude started before the claim runs its session (claudeRuns).
ClaimEnded == session = "ended" \/ epoch # claimEpoch
Armed == waiter # "none"
Recipient == session = "running"

\* A withdrawn message is no longer pending: nothing records it delivered.
Record(fails) ==
    store' = IF fails \/ store = "withdrawn" THEN store ELSE "delivered"

claude == <<session, epoch, ends, waiter, printed, transcript, seen, dropped>>

-----------------------------------------------------------------------------
\* Nirux: a pass for the message (typeMissionMessages, leaveToHook)

\* Only for a column whose claude runs: the pass skips one without an agent.
Decide ==
    /\ app = "up"
    /\ step = "idle"
    /\ store = "pending"
    /\ ~held
    /\ Recipient
    /\ CASE place = "claimed" /\ ClaimEnded /\ ~retrying ->
              \* .release: checkClaim(sessionEnded: true)
              /\ IF check = "none"
                 THEN /\ check' = "reading"
                      /\ checkRead' = transcript
                      /\ checkEnded' = TRUE
                 ELSE /\ checkEnded' = TRUE
                      /\ UNCHANGED <<check, checkRead>>
              /\ UNCHANGED step
         [] place = "claimed" -> UNCHANGED <<step, check, checkRead, checkEnded>>
         [] place = "owed" -> step' = "type" /\ UNCHANGED <<check, checkRead, checkEnded>>
         [] place = "waiting" /\ Armed -> UNCHANGED <<step, check, checkRead, checkEnded>>
         [] place = "waiting" -> step' = "retract" /\ UNCHANGED <<check, checkRead, checkEnded>>
         [] Armed -> step' = "post" /\ UNCHANGED <<check, checkRead, checkEnded>>
         [] OTHER -> step' = "type" /\ UNCHANGED <<check, checkRead, checkEnded>>
    /\ UNCHANGED <<place, claimEpoch, store, app, held, crashes, told>> /\ UNCHANGED claude
    /\ UNCHANGED retrying

Post ==
    /\ app = "up"
    /\ step = "post"
    /\ place' = "waiting"
    /\ step' = "idle"
    /\ UNCHANGED <<claimEpoch, store, app, held, check, checkRead, checkEnded, crashes, told>> /\ UNCHANGED claude
    /\ UNCHANGED retrying

\* .retracted: owed, typed in the same pass; .claimed: the hook has it;
\* .unknown: the next pass decides again.
Retract ==
    /\ app = "up"
    /\ step = "retract"
    /\ IF place = "waiting"
       THEN place' = "owed" /\ step' = "type"
       ELSE UNCHANGED place /\ step' = "idle"
    /\ UNCHANGED <<claimEpoch, store, app, held, check, checkRead, checkEnded, crashes, told>> /\ UNCHANGED claude
    /\ UNCHANGED retrying

\* The paste goes out at a free prompt; a recipient gone leaves it for later.
TypeStart ==
    /\ app = "up"
    /\ step = "type"
    /\ IF Recipient
       THEN step' = "typing" /\ held' = TRUE
       ELSE step' = "idle" /\ UNCHANGED held
    /\ UNCHANGED <<place, claimEpoch, store, app, check, checkRead, checkEnded, crashes, told>> /\ UNCHANGED claude
    /\ UNCHANGED retrying

\* Its Enter went in (.sent), taken or dropped, or its agent ended first
\* (.endedBeforeEnter: recorded, its sender told), or none of it got in (.left).
TypeEnter ==
    /\ app = "up"
    /\ step = "typing"
    /\ \/ /\ Recipient
          /\ seen' = seen + 1
          /\ step' = "typed"
          /\ UNCHANGED <<held, told, dropped>>
       \/ /\ Recipient
          /\ dropped' = IF Unwatched THEN "no" ELSE "shown"
          /\ step' = "typed"
          /\ UNCHANGED <<held, told, seen>>
       \/ /\ ~Recipient
          /\ told' = TRUE
          /\ step' = "typed"
          /\ UNCHANGED <<held, seen, dropped>>
       \/ /\ ~Recipient
          /\ step' = "idle"
          /\ held' = FALSE
          /\ UNCHANGED <<seen, told, dropped>>
    /\ UNCHANGED <<place, claimEpoch, store, app, check, checkRead, checkEnded, crashes>>
    /\ UNCHANGED <<session, epoch, ends, waiter, printed, transcript>>
    /\ UNCHANGED retrying

\* finishTyping: recorded, then letterTyped (markTyped). Unrecorded, it stays
\* held: typed again, it would go in twice.
TypeRecord ==
    /\ app = "up"
    /\ step = "typed"
    /\ \E fails \in IF StoreCanFail THEN BOOLEAN ELSE {FALSE} :
          /\ Record(fails)
          /\ held' = fails
          /\ place' = IF ~fails /\ place = "owed" THEN "none" ELSE place
    /\ step' = "idle"
    /\ UNCHANGED <<claimEpoch, app, check, checkRead, checkEnded, crashes, told>> /\ UNCHANGED claude
    /\ UNCHANGED retrying

\* The prompt still shows it at rest: its Enter again.
PressAgain ==
    /\ app = "up"
    /\ dropped = "shown"
    /\ dropped' = "no"
    /\ seen' = seen + 1
    /\ UNCHANGED <<place, claimEpoch, store, app, step, held, check, checkRead, checkEnded, crashes, told>>
    /\ UNCHANGED <<session, epoch, ends, waiter, printed, transcript>>
    /\ UNCHANGED retrying

\* Its time is up, or its claude ended (reportUnanswered).
Unanswered ==
    /\ app = "up"
    /\ dropped # "no"
    /\ dropped' = "no"
    /\ told' = TRUE
    /\ UNCHANGED <<place, claimEpoch, store, app, step, held, check, checkRead, checkEnded, crashes>>
    /\ UNCHANGED <<session, epoch, ends, waiter, printed, transcript, seen>>
    /\ UNCHANGED retrying

-----------------------------------------------------------------------------
\* Nirux: the Lead withdraws the message (leadWithdrawTell, or sendReply over its answer)

\* takeBack: the rename that takes the letter from the waiter, which
\* finds it claimed otherwise. Nothing changes then, nor while it is typed.
Withdraw ==
    /\ CanWithdraw
    /\ app = "up"
    /\ step = "idle"
    /\ store = "pending"
    /\ ~held
    /\ place # "claimed" \/ WithdrawLeavesLetter
    /\ place' = IF place = "waiting" /\ ~WithdrawLeavesLetter THEN "owed" ELSE place
    /\ step' = "withdraw"
    /\ UNCHANGED <<claimEpoch, store, app, held, check, checkRead, checkEnded, crashes, told>> /\ UNCHANGED claude
    /\ UNCHANGED retrying

\* withdrawInstruction, then the letter dropped. Unrecorded, it is owed: the
\* next pass types it.
WithdrawRecord ==
    /\ app = "up"
    /\ step = "withdraw"
    /\ \E fails \in IF StoreCanFail THEN BOOLEAN ELSE {FALSE} :
          /\ store' = IF fails THEN store ELSE "withdrawn"
          /\ place' = IF ~fails /\ place = "owed" THEN "none" ELSE place
    /\ step' = "idle"
    /\ UNCHANGED <<claimEpoch, app, held, check, checkRead, checkEnded, crashes, told>> /\ UNCHANGED claude
    /\ UNCHANGED retrying

-----------------------------------------------------------------------------
\* Nirux: settling a claim (settleHookClaims at a Stop or SessionEnd,
\* settleMissionMailbox at launch), the transcript read off the main thread

CheckStart ==
    /\ app = "up"
    /\ ~retrying
    /\ check = "none"
    /\ place = "claimed"
    /\ check' = "reading"
    /\ checkRead' = transcript
    /\ checkEnded' = ClaimEnded
    /\ UNCHANGED <<place, claimEpoch, store, app, step, held, crashes, told>> /\ UNCHANGED claude
    /\ UNCHANGED retrying

\* settle: dropped (forget) when its session ended unread, or read and
\* recorded (a message no longer pending has nothing to record); a read one
\* whose record failed stays claimed, for recordLater. A pass types an unread
\* one again.
CheckEnd ==
    /\ app = "up"
    /\ check = "reading"
    /\ check' = "none"
    /\ IF (checkRead \/ checkEnded) /\ place = "claimed"
       THEN \E fails \in IF StoreCanFail THEN BOOLEAN ELSE {FALSE} :
               LET failed == fails /\ checkRead /\ store = "pending" IN
               /\ IF checkRead THEN Record(failed) ELSE UNCHANGED store
               /\ IF failed /\ ~ForgetsUnrecorded
                  THEN place' = place /\ retrying' = TRUE
                  ELSE place' = "none" /\ UNCHANGED retrying
       ELSE UNCHANGED <<place, store, retrying>>
    /\ UNCHANGED <<claimEpoch, app, step, held, checkRead, checkEnded, crashes, told>> /\ UNCHANGED claude

\* recordLater's timer: settle(read: true) again, the transcript not read.
RecordRetry ==
    /\ app = "up"
    /\ retrying
    /\ \E fails \in IF StoreCanFail THEN BOOLEAN ELSE {FALSE} :
          LET failed == fails /\ store = "pending" IN
          /\ Record(failed)
          /\ IF failed
             THEN UNCHANGED <<place, retrying>>
             ELSE /\ place' = IF place = "claimed" THEN "none" ELSE place
                  /\ retrying' = FALSE
    /\ UNCHANGED <<claimEpoch, app, step, held, check, checkRead, checkEnded, crashes, told>> /\ UNCHANGED claude

\* Nirux quits or crashes: its main thread's state goes, and so do the
\* sessions in its terminals, with their waiters.
Crash ==
    /\ app = "up"
    /\ crashes < MaxCrashes
    /\ CrashInTypingWindow \/ step # "typed"
    /\ CrashInWatchWindow \/ dropped = "no"
    /\ app' = "launching"
    /\ crashes' = crashes + 1
    /\ step' = "idle"
    /\ held' = FALSE
    /\ check' = "none"
    /\ session' = "ended"
    /\ waiter' = "none"
    /\ printed' = FALSE
    /\ dropped' = "no"
    /\ retrying' = FALSE
    /\ UNCHANGED <<place, claimEpoch, store, checkRead, checkEnded, epoch, ends, transcript, seen, told>>

\* restoreState, then settleMissionMailbox: no claude of the last run runs.
\* Its sweep runs right after the claims' reads start, and drops a claim a
\* day old unrecorded: settle then finds none.
Launch ==
    /\ app = "launching"
    /\ app' = "up"
    /\ IF place = "claimed"
       THEN /\ check' = "reading" /\ checkRead' = transcript /\ checkEnded' = TRUE
            /\ place' \in IF SweepDropsOldClaims THEN {"claimed", "none"} ELSE {"claimed"}
       ELSE UNCHANGED <<check, checkRead, checkEnded, place>>
    /\ UNCHANGED <<claimEpoch, store, step, held, crashes, told>> /\ UNCHANGED claude
    /\ UNCHANGED retrying

-----------------------------------------------------------------------------
\* The session and its waiter hook (MissionWaitHook, MissionMailbox.letters)

Arm ==
    /\ session = "running"
    /\ waiter = "none"
    /\ waiter' = "armed"
    /\ UNCHANGED <<place, claimEpoch, store, app, step, held, check, checkRead, checkEnded,
                   session, epoch, ends, crashes, printed, transcript, seen, told, dropped>>
    /\ UNCHANGED retrying

\* It times out, or its session moved on (/clear): never while it holds a
\* letter, since it leaves a minute before Claude Code's timeout.
WaiterLeaves ==
    /\ waiter = "armed"
    /\ waiter' = "none"
    /\ UNCHANGED <<place, claimEpoch, store, app, step, held, check, checkRead, checkEnded,
                   session, epoch, ends, crashes, printed, transcript, seen, told, dropped>>
    /\ UNCHANGED retrying

Claim ==
    /\ waiter = "armed"
    /\ place = "waiting"
    /\ place' = "claimed"
    /\ claimEpoch' = epoch
    /\ waiter' = "holding"
    /\ UNCHANGED <<store, app, step, held, check, checkRead, checkEnded,
                   session, epoch, ends, crashes, printed, transcript, seen, told, dropped>>
    /\ UNCHANGED retrying

Print ==
    /\ waiter = "holding"
    /\ waiter' = "none"
    /\ printed' = TRUE
    /\ UNCHANGED <<place, claimEpoch, store, app, step, held, check, checkRead, checkEnded,
                   session, epoch, ends, crashes, transcript, seen, told, dropped>>
    /\ UNCHANGED retrying

ModelReads ==
    /\ printed
    /\ session = "running"
    /\ SlowRead \/ check = "none"
    /\ printed' = FALSE
    /\ transcript' = TRUE
    /\ seen' = seen + 1
    /\ UNCHANGED <<place, claimEpoch, store, app, step, held, check, checkRead, checkEnded,
                   session, epoch, ends, crashes, waiter, told, dropped>>
    /\ UNCHANGED retrying

\* /exit, a kill, or its terminal closed: what claude held goes with it. Nirux
\* counts the end for a transcript read in flight (checkingClaims).
SessionEnd ==
    /\ session = "running"
    /\ ends < MaxSessionEnds
    /\ session' = "ended"
    /\ ends' = ends + 1
    /\ waiter' = "none"
    /\ printed' = FALSE
    /\ dropped' = IF dropped = "no" THEN "no" ELSE "gone"
    /\ checkEnded' = IF app = "up" /\ check = "reading" THEN TRUE ELSE checkEnded
    /\ UNCHANGED <<place, claimEpoch, store, app, step, held, check, checkRead,
                   epoch, crashes, transcript, seen, told>>
    /\ UNCHANGED retrying

\* claude --resume in Nirux's terminal: the same session, a new run.
Resume ==
    /\ app = "up"
    /\ session = "ended"
    /\ epoch < MaxEpoch
    /\ session' = "running"
    /\ epoch' = epoch + 1
    /\ UNCHANGED <<place, claimEpoch, store, app, step, held, check, checkRead, checkEnded,
                   ends, crashes, waiter, printed, transcript, seen, told, dropped>>
    /\ UNCHANGED retrying

-----------------------------------------------------------------------------

Done ==
    /\ store # "pending"
    /\ step = "idle"
    /\ check = "none"
    /\ dropped = "no"
    /\ UNCHANGED vars

Nirux ==
    \/ Decide \/ Post \/ Retract \/ TypeStart \/ TypeEnter \/ TypeRecord \/ PressAgain \/ Unanswered \/ WithdrawRecord
    \/ CheckStart \/ CheckEnd \/ RecordRetry \/ Launch
Hook == Arm \/ Claim \/ Print

Next == Nirux \/ Withdraw \/ Hook \/ ModelReads \/ Resume \/ Crash \/ WaiterLeaves \/ SessionEnd \/ Done

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Nirux) /\ WF_vars(Hook) /\ WF_vars(Resume)
    /\ SF_vars(ModelReads) /\ SF_vars(Claim)

\* The model gets the message once at most.
AtMostOnce == seen <= 1

\* Recorded only once the model got it, or its sender was told it may not have,
\* or while Nirux still looks whether it did.
NoFalseRecord == store = "delivered" => seen >= 1 \/ told \/ dropped # "no"

\* Its Lead told it is withdrawn, the model never gets it.
WithdrawnUnseen == store = "withdrawn" => seen = 0 /\ ~told

\* It gets there, and Nirux records it, unless its Lead withdrew it.
EventuallyDelivered == <>(store = "withdrawn" \/ (store = "delivered" /\ (seen = 1 \/ told)))
=============================================================================
