---------------------------- MODULE Agreements ----------------------------
\* Models: NiruxCore/Sources/NiruxCore/Agreements.swift
\* Models: Sources/Nirux/Model/AgreementLog.swift
\* Models: Sources/Nirux/Views/NiruxShellView+Agreements.swift
\* Models: Sources/Nirux/Model/OwnAct.swift
\* Models: Sources/Nirux/Model/AskStore.swift
\* Models: Sources/Nirux/Views/NiruxShellView+Asks.swift
\* Models: Sources/Nirux/Views/NiruxShellView+MergeAsks.swift
\* Models: Sources/Nirux/Views/NiruxShellView+SetupAsks.swift
\* Models: Sources/Nirux/Model/GivenRights.swift
\* Models: Sources/Nirux/Views/NiruxShellView+GivenRights.swift
\* Models: Sources/Nirux/Model/MergeYeses.swift
\* Models: Sources/Nirux/Views/NiruxShellView+MergeReceipts.swift
\* Models: Sources/Nirux/Model/MergeGate.swift
\* Models: Sources/Nirux/Views/NiruxShellView+MergeGate.swift
\* Models: Sources/Nirux/Model/MergeRule.swift
\* Models: Sources/Nirux/Views/NiruxShellView+MergeRules.swift
\* Models: NiruxCore/Sources/NiruxCore/AgreementRecap.swift
\* Models: Sources/Nirux/Views/NiruxShellView+Recap.swift
\*
\* One action an agent wants done on one object (merge a pull request, start a
\* task), the user's answer to it, and what Nirux writes down about both.
\*
\* The object has versions (a push makes a new one). Nirux keeps the open ask on
\* disk, then shows it. The user answers it, or writes to the agent with no ask
\* known, which is common. Each message is noted
\* on disk before its Enter reaches the agent. The gate is the path of Nirux's
\* own actions: it finds the yes, marks it used and writes what it is about to
\* do in one write, then calls. Anyone can act without the gate (gh in a
\* terminal). GitHub lists what happened, late and out of order; Nirux reads the
\* list and writes one verdict per act.
\*
\* Enforce FALSE is the first step: the gate lets everything through and only
\* writes. Enforce TRUE is the second: no yes for this version, no act.
\* Cards FALSE goes with the first: the agent asks in its own terminal, or the
\* merge queue's sheet does, and Nirux only remembers what was asked.
\*
\* The code has the second step for merges, with the space's rights beside the
\* yeses (Gate.tla), and the first for the verdicts below and for what Nirux does
\* itself, task starts and cleanups (OwnActs.tla). For merges:
\* - the object is a pull request, from the moment it is opened, and its version
\*   its head. The queue's own branch updates keep the version: its intent names
\*   every head it made from the confirmed one. It names no yes (Pass): GitHub can
\*   refuse the call, so every word up to the merge counts.
\* - what GitHub refused is written too, only to say who merged later. So are
\*   that the pull request's own task queued it, and that a setting let it
\*   through: shown, never judged on.
\* - a message is read for one pull request: a yes or a no to a question that
\*   names others is, for this one, only "wrote something".
\* - the list is read when the user opens it: Reads is fair because they can.
\*
\* A note that can't be written never holds the message back: it stays in memory
\* ("held"), counts like any other, and is written as soon as it can be.
\*
\* Assumed: words read as a yes are one, and clocks agree on whether an act came
\* before a message. Not modeled: rules ("Always") and any go given before the
\* object exists (OwnActs.tla has a start's), two objects, two Macs, an intent that can't be written (held
\* as a note is), the spaces' separate logs (read together).
\*
\* The card itself, its click, and what a quit leaves of both are in Asks.tla;
\* a yes until its merge, and its Undo, in Receipts.tla; what lets a merge
\* through, or keeps it back, in Gate.tla; what the user is told once back, in
\* Recap.tla.
\* A call GitHub refuses gives its yes back when Nirux hears of it; when it
\* quit meanwhile, a no said since still counts before that yes (LastNoSeen).
EXTENDS Naturals

CONSTANTS
    Enforce,
    Cards,      \* Nirux makes the ask and keeps it on disk
    MaxPushes,
    MaxReplies,
    MaxPasses,  \* times an agent asks the gate
    MaxActs,    \* 1: it happens once (a merge); 2: it can happen again (a task start)
    MaxOutside, \* acts without the gate
    MaxCrashes,
    MaxUnwritten, \* notes the disk refuses at first
    Flaw        \* "none", or the one mistake a _Buggy config makes

ASSUME Enforce => Cards

Heads == 1..(MaxPushes + 1)
Notes == 1..MaxReplies
Passes == 1..MaxPasses
Acts == 1..MaxActs

Max(S) == CHOOSE x \in S : \A y \in S : y <= x
Min(S) == CHOOSE x \in S : \A y \in S : x <= y

VARIABLES
    \* GitHub, or whatever holds the object
    head, n, world,
    listed,  \* the acts its list shows
    old,     \* acts 1..old are older than the window Nirux reads again
    calls,   \* the gate's calls in flight: they outlive a crash of Nirux
    \* Nirux's disk
    ask,     \* the version the open ask is about, 0 for none
    note, intent, verdict, who,
    cursor,  \* acts 1..cursor are never read again
    \* Nirux's memory
    app, shown, pend, gate, pass, reading, got, gotOld,
    \* bounds
    replies, passes, crashes, outs, unwritten,
    \* what really happened, unknown to Nirux
    heard,   \* n at each message the agent got
    awaits,  \* the user saw an ask nothing has ended
    decided, \* the user's last yes or no
    badPass  \* the gate let one through after a no

git == <<head, n, world, listed, old, calls>>
disk == <<ask, note, intent, verdict, who, cursor>>
bounds == <<replies, passes, crashes, outs, unwritten>>
truth == <<heard, awaits, decided, badPass>>
vars == <<git, disk, app, shown, pend, gate, pass, reading, got, gotOld, bounds, truth>>

NoNote == [st |-> "empty", kind |-> "vague", by |-> "user", head |-> 0, saw |-> 0,
           at |-> 0, until |-> MaxActs, act |-> 0]
NoPass == [id |-> 0, head |-> 0, note |-> 0]
NoIntent == [head |-> 0, note |-> 0]

\* "held": in memory only, the disk refused it.
NoteType == [st : {"empty", "held", "kept", "used", "back"}, kind : {"yes", "vague", "no"},
             by : {"user", "agent"}, head : 0..(MaxPushes + 1), saw : 0..(MaxPushes + 1),
             at : 0..MaxActs, until : 0..MaxActs, act : 0..MaxActs]

TypeOK ==
    /\ head \in Heads
    /\ n \in 0..MaxActs
    /\ world \in [Acts -> [head : 0..(MaxPushes + 1), by : {"nobody", "gate", "outside"}, id : 0..MaxPasses]]
    /\ listed \subseteq 1..n
    /\ old \in 0..n
    /\ calls \in [Passes -> 0..(MaxPushes + 1)]
    /\ ask \in 0..(MaxPushes + 1)
    /\ note \in [Notes -> NoteType]
    /\ intent \in [Passes -> [head : 0..(MaxPushes + 1), note : 0..MaxReplies]]
    /\ verdict \in [Acts -> {"unseen", "agreed", "changed", "unclear", "refused", "reused", "none"}]
    /\ who \in [Acts -> {"unseen", "nirux", "outside"}]
    /\ cursor \in 0..n
    /\ app \in {"up", "down"}
    /\ shown \in 0..(MaxPushes + 1)
    /\ pend \in 0..MaxReplies
    /\ gate \in {"idle", "marked", "called", "waiting"}
    /\ reading \in BOOLEAN
    /\ got \subseteq Acts
    /\ gotOld \in 0..n
    /\ unwritten \in 0..MaxUnwritten
    /\ heard \subseteq 0..MaxActs
    /\ awaits \in BOOLEAN
    /\ decided \in {"nothing", "yes", "no"}
    /\ badPass \in BOOLEAN

Init ==
    /\ head = 1 /\ n = 0 /\ listed = {} /\ old = 0
    /\ world = [i \in Acts |-> [head |-> 0, by |-> "nobody", id |-> 0]]
    /\ calls = [j \in Passes |-> 0]
    /\ ask = 0 /\ cursor = 0
    /\ note = [k \in Notes |-> NoNote]
    /\ intent = [j \in Passes |-> NoIntent]
    /\ verdict = [i \in Acts |-> "unseen"]
    /\ who = [i \in Acts |-> "unseen"]
    /\ app = "up" /\ shown = 0 /\ pend = 0 /\ gate = "idle" /\ pass = NoPass
    /\ reading = FALSE /\ got = {} /\ gotOld = 0
    /\ replies = 0 /\ passes = 0 /\ crashes = 0 /\ outs = 0 /\ unwritten = 0
    /\ heard = {} /\ awaits = FALSE /\ decided = "nothing" /\ badPass = FALSE

Written == {k \in Notes : note[k].st # "empty"}

\* An answer to an ask decides; so does a no said anywhere. Other words said
\* with no ask known never undo a yes, nor make one.
Deciding(S) == {k \in S : note[k].kind = "no" \/ note[k].head # 0}

\* The unused yes that covers version h, 0 for none.
YesFor(h) ==
    LET D == Deciding(Written) IN
    IF D = {} THEN 0
    ELSE LET k == Max(D) IN
         IF note[k].kind = "yes" /\ note[k].st = "kept" /\ note[k].act = 0 /\ note[k].head = h
         THEN k ELSE 0

\* This version was refused: it isn't asked again.
RefusedHead ==
    LET D == Deciding(Written) IN
    D # {} /\ note[Max(D)].kind = "no" /\ note[Max(D)].head = head

-----------------------------------------------------------------------------
\* The ask

\* The agent asks in its terminal: nothing on disk, and a push leaves the
\* question about the version it named.
AgentAsks ==
    /\ ~Cards
    /\ app = "up" /\ pend = 0 /\ n < MaxActs
    /\ shown # head
    /\ shown' = head
    /\ UNCHANGED <<git, disk, app, pend, gate, pass, reading, got, gotOld, bounds, truth>>

AskOpen ==
    /\ Cards
    /\ app = "up" /\ gate = "idle" /\ pend = 0
    /\ ask = 0 /\ shown = 0
    /\ n < MaxActs
    /\ YesFor(head) = 0 /\ ~RefusedHead
    /\ IF Flaw = "ShownFirst"
       THEN shown' = head /\ awaits' = TRUE /\ UNCHANGED ask
       ELSE ask' = head /\ UNCHANGED <<shown, awaits>>
    /\ UNCHANGED <<git, note, intent, verdict, who, cursor, app, pend, gate, pass, reading, got, gotOld,
                   bounds, heard, decided, badPass>>

\* Only the flaw needs it: saved after it was shown.
AskSave ==
    /\ Flaw = "ShownFirst"
    /\ app = "up" /\ ask = 0 /\ shown # 0
    /\ ask' = shown
    /\ UNCHANGED <<git, note, intent, verdict, who, cursor, app, shown, pend, gate, pass, reading, got, gotOld,
                   bounds, truth>>

\* A push moves the open ask to the new version.
AskMoves ==
    /\ app = "up" /\ ask # 0 /\ ask # head
    /\ ask' = head
    /\ UNCHANGED <<git, note, intent, verdict, who, cursor, app, shown, pend, gate, pass, reading, got, gotOld,
                   bounds, truth>>

Show ==
    /\ app = "up" /\ pend = 0
    /\ ask # 0 /\ shown # ask
    /\ shown' = ask
    /\ awaits' = TRUE
    /\ UNCHANGED <<git, disk, app, pend, gate, pass, reading, got, gotOld, bounds, heard, decided, badPass>>

-----------------------------------------------------------------------------
\* The user's messages. Two steps, the note and the Enter; a crash can fall
\* between them. The note written, its ask closes in the same write, unless a
\* push already moved the ask to a version the user has not seen.

Message(kind, seen, bound, st) ==
    [st |-> st, kind |-> kind, by |-> "user", head |-> bound, saw |-> seen,
     at |-> n, until |-> MaxActs, act |-> 0]

\* How a note's write ends: on disk, or refused.
Writes == {"kept"} \cup (IF unwritten < MaxUnwritten THEN {"held"} ELSE {})

\* The next write, or a moment later: refused notes go to the disk.
WriteHeld ==
    /\ app = "up"
    /\ \E k \in Notes : note[k].st = "held"
    /\ note' = [k \in Notes |-> IF note[k].st = "held" THEN [note[k] EXCEPT !.st = "kept"] ELSE note[k]]
    /\ UNCHANGED <<git, ask, intent, verdict, who, cursor, app, shown, pend, gate, pass, reading, got, gotOld,
                   bounds, truth>>

\* The agent's own question is over at the next message, whatever it says.
Reply ==
    /\ app = "up" /\ pend = 0 /\ shown # 0
    /\ replies < MaxReplies
    /\ replies' = replies + 1
    /\ pend' = replies + 1
    /\ \E kind \in {"yes", "no", "vague"}, st \in Writes :
          LET ends == kind # "vague" IN
          /\ unwritten' = unwritten + (IF st = "held" THEN 1 ELSE 0)
          /\ decided' = IF ends THEN kind ELSE decided
          /\ IF Flaw = "NotedAfterEnter"
             THEN \* the message is in memory only: kept as an empty note
                  /\ note' = [note EXCEPT ![replies + 1] = [Message(kind, shown, shown, st) EXCEPT !.st = "empty"]]
                  /\ heard' = heard \cup {n}
                  /\ UNCHANGED <<ask, shown, awaits>>
             ELSE /\ note' = [note EXCEPT ![replies + 1] =
                                 Message(kind, shown, IF Flaw = "BindsCurrent" THEN head ELSE shown,
                                         IF st = "held" /\ Flaw = "UnwrittenForgotten" THEN "empty" ELSE st)]
                  /\ ask' = IF ends /\ ask = shown THEN 0 ELSE ask
                  /\ shown' = IF ends \/ ~Cards THEN 0 ELSE shown
                  /\ awaits' = IF ends /\ ask = shown THEN FALSE ELSE awaits
                  /\ UNCHANGED heard
    /\ UNCHANGED <<git, intent, verdict, who, cursor, app, gate, pass, reading, got, gotOld,
                   passes, crashes, outs, badPass>>

\* With no ask known: a no still stops, a yes is only "wrote something".
Say ==
    /\ app = "up" /\ pend = 0 /\ shown = 0
    /\ replies < MaxReplies
    /\ replies' = replies + 1
    /\ pend' = replies + 1
    /\ \E kind \in {"no", "vague"}, st \in Writes :
          /\ unwritten' = unwritten + (IF st = "held" THEN 1 ELSE 0)
          /\ decided' = IF kind = "no" THEN "no" ELSE decided
          /\ CASE Flaw = "OnlyWhenAsked" \/ (Flaw = "UnwrittenForgotten" /\ st = "held") -> UNCHANGED note
               [] Flaw = "StopIgnored" -> note' = [note EXCEPT ![replies + 1] = Message("vague", 0, 0, st)]
               [] OTHER -> note' = [note EXCEPT ![replies + 1] = Message(kind, 0, 0, st)]
    /\ UNCHANGED <<git, ask, intent, verdict, who, cursor, app, shown, gate, pass, reading, got, gotOld,
                   passes, crashes, outs, heard, awaits, badPass>>

Enter ==
    /\ app = "up" /\ pend # 0
    /\ pend' = 0
    /\ IF Flaw = "NotedAfterEnter" /\ note[pend].saw # 0
       THEN LET ends == note[pend].kind # "vague" IN
            /\ note' = [note EXCEPT ![pend].st = "kept"]
            /\ ask' = IF ends THEN 0 ELSE ask
            /\ shown' = IF ends THEN 0 ELSE shown
            /\ awaits' = IF ends THEN FALSE ELSE awaits
            /\ UNCHANGED heard
       ELSE heard' = heard \cup {n} /\ UNCHANGED <<note, ask, shown, awaits>>
    /\ UNCHANGED <<git, intent, verdict, who, cursor, app, gate, pass, reading, got, gotOld, bounds,
                   decided, badPass>>

\* Undo, on the receipt: until the gate has used the yes.
Undo ==
    /\ Enforce
    /\ app = "up" /\ pend = 0 /\ n < MaxActs
    /\ \E k \in Notes :
          /\ k = YesFor(note[k].head) /\ note[k].by = "user"
          /\ note' = [note EXCEPT ![k].st = "back", ![k].until = n]
    /\ ask' = head
    /\ awaits' = TRUE
    /\ decided' = "no"
    /\ UNCHANGED <<git, intent, verdict, who, cursor, app, shown, pend, gate, pass, reading, got, gotOld, bounds,
                   heard, badPass>>

\* An agent, or a page it read, writes "the user agreed".
AgentText ==
    /\ Flaw = "AgentTextCounts"
    /\ app = "up" /\ pend = 0 /\ replies < MaxReplies
    /\ replies' = replies + 1
    /\ note' = [note EXCEPT ![replies + 1] = [Message("yes", 0, head, "kept") EXCEPT !.by = "agent"]]
    /\ UNCHANGED <<git, ask, intent, verdict, who, cursor, app, shown, pend, gate, pass, reading, got, gotOld,
                   passes, crashes, outs, unwritten, truth>>

-----------------------------------------------------------------------------
\* The gate: Nirux's own way to act

Pass ==
    /\ app = "up" /\ gate = "idle" /\ pend = 0
    /\ passes < MaxPasses /\ n < MaxActs
    /\ LET k == IF Cards \/ Flaw = "EndsAtTheCall" THEN YesFor(head) ELSE 0 IN
       /\ Enforce => k # 0
       /\ pass' = [id |-> passes + 1, head |-> head, note |-> k]
       /\ note' = IF k # 0 /\ Flaw # "UsedAfterCall" THEN [note EXCEPT ![k].st = "used"] ELSE note
       /\ intent' = IF Flaw = "IntentAfterCall" THEN intent
                    ELSE [intent EXCEPT ![passes + 1] = [head |-> head, note |-> k]]
    /\ gate' = "marked"
    /\ passes' = passes + 1
    /\ badPass' = (badPass \/ (Enforce /\ decided = "no"))
    /\ UNCHANGED <<git, ask, verdict, who, cursor, app, shown, pend, reading, got, gotOld, replies, crashes, outs,
                   unwritten, heard, awaits, decided>>

Call ==
    /\ app = "up" /\ gate = "marked"
    /\ calls' = [calls EXCEPT ![pass.id] = pass.head]
    /\ gate' = IF Flaw \in {"UsedAfterCall", "IntentAfterCall"} THEN "called" ELSE "waiting"
    /\ UNCHANGED <<head, n, world, listed, old, disk, app, shown, pend, pass, reading, got, gotOld, bounds, truth>>

\* Only the flaws need it: written after the call went out.
WriteLate ==
    /\ app = "up" /\ gate = "called"
    /\ gate' = "waiting"
    /\ note' = IF pass.note # 0 THEN [note EXCEPT ![pass.note].st = "used"] ELSE note
    /\ intent' = [intent EXCEPT ![pass.id] = [head |-> pass.head, note |-> pass.note]]
    /\ UNCHANGED <<git, ask, verdict, who, cursor, app, shown, pend, pass, reading, got, gotOld, bounds, truth>>

Answered ==
    /\ app = "up" /\ gate = "waiting" /\ calls[pass.id] = 0
    /\ gate' = "idle"
    /\ pass' = NoPass
    /\ UNCHANGED <<git, disk, app, shown, pend, reading, got, gotOld, bounds, truth>>

-----------------------------------------------------------------------------
\* GitHub, and those who act without the gate. Nirux may be closed.

Push ==
    /\ head < MaxPushes + 1 /\ n = 0
    /\ head' = head + 1
    /\ UNCHANGED <<n, world, listed, old, calls, disk, app, shown, pend, gate, pass, reading, got, gotOld,
                   bounds, truth>>

\* The call names the version it is for: GitHub refuses it on another, and may
\* refuse it for its own rules.
Land ==
    \E j \in Passes :
        /\ calls[j] # 0
        /\ calls' = [calls EXCEPT ![j] = 0]
        /\ \/ /\ n < MaxActs /\ (calls[j] = head \/ Flaw = "NoPin")
              /\ n' = n + 1
              /\ world' = [world EXCEPT ![n + 1] = [head |-> head, by |-> "gate", id |-> j]]
              /\ UNCHANGED <<note, intent>>
           \/ /\ UNCHANGED <<n, world>>
              /\ IF app = "up" /\ gate = "waiting" /\ pass.id = j /\ pass.note # 0
                 THEN /\ note' = [note EXCEPT ![pass.note].st = "kept"]
                      /\ intent' = [intent EXCEPT ![j] = NoIntent]
                 ELSE UNCHANGED <<note, intent>>
        /\ UNCHANGED <<head, listed, old, ask, verdict, who, cursor, app, shown, pend, gate, pass, reading, got, gotOld,
                       bounds, truth>>

Outside ==
    /\ outs < MaxOutside /\ n < MaxActs
    /\ outs' = outs + 1
    /\ n' = n + 1
    /\ world' = [world EXCEPT ![n + 1] = [head |-> head, by |-> "outside", id |-> 0]]
    /\ UNCHANGED <<head, listed, old, calls, disk, app, shown, pend, gate, pass, reading, got, gotOld,
                   replies, passes, crashes, unwritten, truth>>

List ==
    /\ \E i \in (1..n) \ listed : listed' = listed \cup {i}
    /\ UNCHANGED <<head, n, world, old, calls, disk, app, shown, pend, gate, pass, reading, got, gotOld,
                   bounds, truth>>

\* GitHub lists an act before it leaves the window Nirux reads again.
Age ==
    /\ old < n /\ old + 1 \in listed
    /\ old' = old + 1
    /\ UNCHANGED <<head, n, world, listed, calls, disk, app, shown, pend, gate, pass, reading, got, gotOld,
                   bounds, truth>>

-----------------------------------------------------------------------------
\* Nirux reads the list and writes one verdict per act

ReadStart ==
    /\ app = "up" /\ ~reading
    /\ \E i \in listed : i > cursor
    /\ reading' = TRUE
    /\ got' = {i \in listed : i > cursor}
    /\ gotOld' = old
    /\ UNCHANGED <<git, disk, app, shown, pend, gate, pass, bounds, truth>>

\* The gate's own act takes the yes the gate used: found by its version when it
\* happens once (GitHub knows no id of Nirux's), by its id when it can happen
\* again (a task Nirux started). Any other takes the last message before it
\* that decides, else any message.
ReadApply ==
    /\ app = "up" /\ reading
    /\ \E i \in got : verdict[i] = "unseen"
    /\ LET i == Min({x \in got : verdict[x] = "unseen"})
           h == world[i].head
           Mine == {j \in Passes : intent[j].head = h /\ (MaxActs = 1 \/ Flaw = "MatchesByVersion" \/ world[i].id = j)}
           NoSince(j) == \E x \in Written : x > intent[j].note /\ note[x].kind = "no" /\ note[x].at < i
           Backed == {j \in Mine : /\ intent[j].note # 0 /\ note[intent[j].note].act = 0
                                   /\ ~NoSince(j) \/ Flaw \in {"EndsAtTheCall", "HidesTheNo"}}
           Before == {k \in Written : note[k].at < i \/ Flaw = "IgnoresTime"}
           Free == {k \in Before : note[k].act = 0}
           k == IF Backed # {} THEN intent[Min(Backed)].note
                ELSE IF Deciding(Free) # {} THEN Max(Deciding(Free))
                ELSE IF Free # {} THEN Max(Free) ELSE 0
           v == IF Backed # {} THEN "agreed"
                ELSE IF k = 0 THEN IF Before # {} THEN "reused" ELSE "none"
                ELSE IF note[k].kind = "no" \/ (note[k].st = "back" /\ i > note[k].until) THEN "refused"
                ELSE IF note[k].kind = "vague" THEN "unclear"
                ELSE IF note[k].head = h THEN "agreed" ELSE "changed"
       IN /\ verdict' = [verdict EXCEPT ![i] = v]
          /\ note' = IF v = "agreed" THEN [note EXCEPT ![k].act = i] ELSE note
          /\ who' = [who EXCEPT ![i] = IF Mine # {} THEN "nirux" ELSE "outside"]
          /\ intent' = IF Mine = {} THEN intent
                       ELSE [intent EXCEPT ![Min(IF Backed # {} THEN Backed ELSE Mine)] = NoIntent]
    /\ IF MaxActs = 1
       THEN ask' = 0 /\ shown' = 0 /\ awaits' = FALSE
       ELSE UNCHANGED <<ask, shown, awaits>>
    /\ UNCHANGED <<git, cursor, app, pend, gate, pass, reading, got, gotOld, bounds, heard, decided, badPass>>

ReadDone ==
    /\ app = "up" /\ reading
    /\ \A i \in got : verdict[i] # "unseen"
    /\ reading' = FALSE /\ got' = {} /\ gotOld' = 0
    /\ cursor' = Max({cursor, gotOld} \cup IF Flaw = "CursorSkips" THEN got ELSE {})
    /\ UNCHANGED <<git, ask, note, intent, verdict, who, app, shown, pend, gate, pass, bounds, truth>>

-----------------------------------------------------------------------------

Crash ==
    /\ app = "up" /\ crashes < MaxCrashes
    /\ crashes' = crashes + 1
    /\ app' = "down"
    /\ shown' = 0 /\ pend' = 0 /\ gate' = "idle" /\ pass' = NoPass
    /\ reading' = FALSE /\ got' = {} /\ gotOld' = 0
    /\ note' = [k \in Notes |-> IF note[k].st = "held" THEN NoNote ELSE note[k]]
    /\ UNCHANGED <<git, ask, intent, verdict, who, cursor, replies, passes, outs, unwritten, truth>>

Launch ==
    /\ app = "down"
    /\ app' = "up"
    /\ UNCHANGED <<git, disk, shown, pend, gate, pass, reading, got, gotOld, bounds, truth>>

\* Nothing is left for Nirux to do. A state with no step that isn't this one
\* is a deadlock: Nirux stuck.
Rest ==
    /\ app = "up" /\ pend = 0 /\ gate = "idle" /\ ~reading
    /\ \A i \in 1..n : verdict[i] # "unseen"
    /\ \A j \in Passes : calls[j] = 0
    /\ UNCHANGED vars

Reads == ReadStart \/ ReadApply \/ ReadDone

Next ==
    \/ AgentAsks \/ AskOpen \/ AskSave \/ AskMoves \/ Show
    \/ Reply \/ Say \/ WriteHeld \/ Enter \/ Undo \/ AgentText
    \/ Pass \/ Call \/ WriteLate \/ Answered
    \/ Push \/ Land \/ Outside \/ List \/ Age
    \/ Reads \/ Crash \/ Launch \/ Rest

Spec == Init /\ [][Next]_vars /\ WF_vars(List) /\ WF_vars(Reads) /\ WF_vars(Launch)

-----------------------------------------------------------------------------

UserYes(k, h) == note[k].st # "empty" /\ note[k].by = "user" /\ note[k].kind = "yes" /\ note[k].saw = h

\* "Agreed" is written only for a yes the user gave, to that version, before it
\* happened, and one yes serves one act.
AgreedIsTrue ==
    \A i \in Acts : verdict[i] = "agreed" =>
        \E k \in Notes : note[k].act = i /\ UserYes(k, world[i].head) /\ note[k].at < i

\* A no said before someone else's act is never hidden by an older yes.
LastNoSeen ==
    \A i \in Acts : verdict[i] = "agreed" /\ world[i].by = "outside" =>
        \A k \in Notes : note[k].kind = "no" /\ note[k].at < i => \E y \in Notes : y > k /\ note[y].act = i

\* "No agreement" is written only when the agent got no word from the user.
NoneIsTrue == \A i \in Acts : verdict[i] = "none" => \A at \in heard : at >= i

\* What Nirux did itself is never shown as done behind its back.
NoFalseAlarm == \A i \in Acts : who[i] = "outside" => world[i].by = "outside"

\* An act Nirux stops looking for has its verdict.
NoneSkipped == \A i \in 1..cursor : verdict[i] # "unseen"

\* An ask the user saw stays until it ends.
AskKept == awaits => ask # 0 \/ shown # 0

\* With Enforce, the gate acts only on a yes the user gave to that version.
GateNeedsYes ==
    Enforce => \A i \in Acts : world[i].by = "gate" => \E k \in Notes : UserYes(k, world[i].head)

GateActs == {i \in Acts : world[i].by = "gate"}
YesNotes == {k \in Notes : note[k].by = "user" /\ note[k].kind = "yes" /\ note[k].st = "used"}

\* One yes, one act.
OneYesOneAct == Enforce => \E f \in [GateActs -> Notes] :
    /\ \A i \in GateActs : note[f[i]].st \in {"kept", "used"} /\ note[f[i]].kind = "yes"
    /\ \A a, b \in GateActs : f[a] = f[b] => a = b

\* The gate never acts after a no or an Undo.
StopHonoured == ~badPass

\* Every act gets its verdict, crashes and a late list included.
EveryActExplained == \A i \in Acts : (n >= i) ~> (verdict[i] # "unseen")
=============================================================================
