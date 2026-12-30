------------------------------ MODULE OwnActs ------------------------------
\* What Nirux does itself, for an agent or for the user: it starts a task, or
\* removes the worktree or branch of one. Agreements.tla has the merges, and
\* how a message is noted before its agent gets it. (Its Models: lines name
\* the files of both.)
\*
\* Someone decides the act: an agent's tool call, or the user's click. Nirux
\* goes ahead at once, or later by itself (a task that waits for another to
\* merge). It writes that it goes ahead, does it, then writes how it ended.
\* GitHub lists none of this: the log is all there is. The list reads it when
\* the user opens it, and writes one verdict per act. (The code notes a start
\* once its worktree is made, as done: nothing stops it from there.)
\*
\* An act is known by its id. Its name, a title or a branch, is only what a
\* question can say of it: a start has no id yet when the user agrees to it,
\* and two starts can have one name.
\*
\* The window. A start has nothing before it, so its go always comes earlier.
\* An answer to a question that names it counts however old it is, an unclear
\* one too. Any other word may have been about it for a while only: a day for
\* a start, since the task was asked for, for a cleanup. "opened" is that
\* moment. The code may not know it: then no act reads "none" or "reused".
\*
\* Assumed: a question's name is the act's (the code compares title and
\* branch), every message is noted in the end, and one clock. Not modeled: words the disk
\* refused and those of a task in Nirux Cloud (they read unclear), the spaces
\* (an answer in another one names no task here), a yes that a merge took (the
\* code judges both in time order, once GitHub's merges are read), two Macs, and general goes
\* older than the window, which rules will cover.
EXTENDS Naturals, FiniteSets

CONSTANTS
    Names,
    MaxNotes,   \* messages and clicks
    MaxActs,
    MaxLate,    \* messages noted some time after they were sent
    MaxOpens,   \* times the window moves on
    MaxCrashes,
    Flaw        \* "none", or the one mistake a _Buggy config makes

Notes == 1..MaxNotes
Acts == 1..MaxActs
Times == 0..(MaxNotes + 2 * MaxActs)

Max(S) == CHOOSE x \in S : \A y \in S : y <= x

VARIABLES
    now,
    opened,
    notes, note,
    acts, act,
    app, crashes, opens

vars == <<now, opened, notes, note, acts, act, app, crashes, opens>>

NoNote == [kind |-> "other", named |-> {}, id |-> 0, at |-> 0, noted |-> TRUE]
NoAct == [name |-> 0, call |-> 0, since |-> 0, go |-> 0, did |-> "nothing",
          line |-> "none", quit |-> FALSE, verdict |-> "unseen", took |-> 0, row |-> "none"]

\* id: the act a click is for, 0 for a message.
NoteType == [kind : {"yes", "no", "other"}, named : SUBSET Names, id : 0..MaxActs, at : Times, noted : BOOLEAN]

Late == {k \in 1..notes : ~note[k].noted}

\* did: what really happened. line: what the log says of it.
ActType == [name : Names \cup {0}, call : Times, since : Times, go : Times,
            did : {"nothing", "called", "doing", "done", "failed"},
            line : {"none", "underway", "done", "failed"}, quit : BOOLEAN,
            verdict : {"unseen", "agreed", "unclear", "refused", "reused", "none"},
            took : 0..MaxNotes, row : {"none", "done", "cut"}]

TypeOK ==
    /\ now \in Times /\ opened \in 0..now
    /\ notes \in 0..MaxNotes /\ note \in [Notes -> NoteType]
    /\ acts \in 0..MaxActs /\ act \in [Acts -> ActType]
    /\ app \in {"up", "down"}

Init ==
    /\ now = 0 /\ opened = 0
    /\ notes = 0 /\ note = [k \in Notes |-> NoNote]
    /\ acts = 0 /\ act = [a \in Acts |-> NoAct]
    /\ app = "up" /\ crashes = 0 /\ opens = 0

-----------------------------------------------------------------------------
\* The user and their agents

\* named: the acts in the question it answers. With none, a yes is only "wrote
\* something", and a no is "stop". One sent from elsewhere (Remote Control) is
\* noted once Nirux finds it in the conversation, with nothing of what it answers.
Say ==
    /\ app = "up" /\ notes < MaxNotes
    /\ now' = now + 1
    /\ notes' = notes + 1
    /\ \E kind \in {"yes", "no", "other"}, named \in SUBSET Names, noted \in BOOLEAN :
          /\ kind = "yes" => named # {}
          /\ ~noted => kind = "other" /\ named = {} /\ Cardinality(Late) < MaxLate
          /\ note' = [note EXCEPT ![notes + 1] = [kind |-> kind, named |-> named, id |-> 0, at |-> now + 1, noted |-> noted]]
    /\ UNCHANGED <<opened, acts, act, app, crashes, opens>>

NotesLate(k) ==
    /\ app = "up" /\ k \in Late
    /\ note' = [note EXCEPT ![k].noted = TRUE]
    /\ UNCHANGED <<now, opened, notes, acts, act, app, crashes, opens>>

Called(name) ==
    [NoAct EXCEPT !.name = name, !.call = now + 1, !.since = opened, !.did = "called"]

AgentCalls ==
    /\ app = "up" /\ acts < MaxActs
    /\ now' = now + 1
    /\ acts' = acts + 1
    /\ \E name \in Names : act' = [act EXCEPT ![acts + 1] = Called(name)]
    /\ UNCHANGED <<opened, notes, note, app, crashes, opens>>

\* A yes to exactly that act.
UserClicks ==
    /\ app = "up" /\ acts < MaxActs /\ notes < MaxNotes
    /\ now' = now + 1
    /\ acts' = acts + 1 /\ notes' = notes + 1
    /\ \E name \in Names :
          /\ act' = [act EXCEPT ![acts + 1] = Called(name)]
          /\ note' = [note EXCEPT ![notes + 1] = [kind |-> "yes", named |-> {name}, id |-> acts + 1, at |-> now + 1, noted |-> TRUE]]
    /\ UNCHANGED <<opened, app, crashes, opens>>

\* A day goes by, or the task to clean up is made.
WindowOpens ==
    /\ opens < MaxOpens /\ opened < now
    /\ opens' = opens + 1
    /\ opened' = now
    /\ UNCHANGED <<now, notes, note, acts, act, app, crashes>>

-----------------------------------------------------------------------------
\* Nirux

GoesAhead(a) ==
    /\ app = "up" /\ act[a].did = "called"
    /\ now' = now + 1
    /\ act' = [act EXCEPT ![a].did = "doing", ![a].go = now + 1,
                          ![a].line = IF Flaw = "NotedAfter" THEN "none" ELSE "underway"]
    /\ UNCHANGED <<opened, notes, note, acts, app, crashes, opens>>

\* git may go on once Nirux is gone.
Ends(a) ==
    /\ act[a].did = "doing"
    /\ \E end \in {"done", "failed"} : act' = [act EXCEPT ![a].did = end]
    /\ UNCHANGED <<now, opened, notes, note, acts, app, crashes, opens>>

\* Only the Nirux that went ahead knows how it ended.
NotesEnd(a) ==
    /\ app = "up" /\ ~act[a].quit
    /\ act[a].did \in {"done", "failed"} /\ act[a].line \in {"none", "underway"}
    /\ act' = [act EXCEPT ![a].line = act[a].did]
    /\ UNCHANGED <<now, opened, notes, note, acts, app, crashes, opens>>

Crash ==
    /\ app = "up" /\ crashes < MaxCrashes
    /\ crashes' = crashes + 1
    /\ app' = "down"
    /\ act' = [a \in Acts |-> IF act[a].did \in {"doing", "done", "failed"} /\ act[a].line \in {"none", "underway"}
                              THEN [act[a] EXCEPT !.quit = TRUE] ELSE act[a]]
    /\ UNCHANGED <<now, opened, notes, note, acts, opens>>

Launch ==
    /\ app = "down"
    /\ app' = "up"
    /\ UNCHANGED <<now, opened, notes, note, acts, act, crashes, opens>>

-----------------------------------------------------------------------------
\* The list

\* Over, or cut by the end of the Nirux that did it: the row says which.
Readable(a) ==
    /\ act[a].verdict = "unseen"
    /\ act[a].line = "done" \/ (act[a].line = "underway" /\ (act[a].quit \/ Flaw = "JudgedUnderway"))
    /\ Flaw = "LinesByName" => \A b \in Acts : act[b].verdict # "unseen" => act[b].name # act[a].name

\* An answer about this act: to a question that names it, or its own click.
About(k, a) ==
    /\ act[a].name \in note[k].named
    /\ note[k].id \in (IF Flaw = "ClickByName" THEN 0..MaxActs ELSE {0, a})

Took(k) == \E b \in Acts : act[b].verdict = "agreed" /\ act[b].took = k

\* One yes serves one act of each name it was asked about.
Taken(k, a) == \E b \in Acts : act[b].verdict = "agreed" /\ act[b].took = k /\ act[b].name = act[a].name

\* The code keeps no verdict on an act of the last minute: by then, what was
\* sent before it is noted.
Settled(a) == \A k \in Late : note[k].at > act[a].go

Reads(a) ==
    /\ app = "up" /\ Readable(a) /\ (Settled(a) \/ Flaw = "KeptTooSoon")
    /\ \A b \in Acts : Readable(b) => act[a].go <= act[b].go
    /\ LET end == IF Flaw = "EndsAtTheCall" THEN act[a].call + 1 ELSE act[a].go
           others == {act[b].go : b \in {b \in Acts : b # a /\ act[b].go # 0 /\ act[b].go < act[a].go}}
           since == IF Flaw = "SinceTheLastAct" /\ others # {} THEN Max(others) ELSE act[a].since
           Before == {k \in 1..notes : note[k].noted /\ note[k].at < end}
           Named == {k \in Before : About(k, a) /\ (Flaw = "FadesNamed" => note[k].at > since)}
           Yes == {k \in Named : note[k].kind = "yes"}
           Free == {k \in Yes : Flaw = "OneYesForAll" \/ ~Taken(k, a)}
           Good == {k \in Free : note[k].at <= act[a].call \/ Flaw = "LateYes"}
           No == {k \in Named : note[k].kind = "no"}
           Stops == {k \in Before : note[k].kind = "no" /\ note[k].named = {}}
           Words == {k \in Before : note[k].id = 0 /\ (note[k].at > since \/ k \in Named)}
           Spent == {k \in Words : note[k].kind = "yes" /\ IF k \in Named THEN k \notin Free ELSE Took(k)}
           After(S, k) == \E j \in S : j > k
           \* An old no, and words since: the user may have changed their mind.
           Doubtful(k) == note[k].at <= since /\ After(Words \ Spent, k)
           v == IF Good # {} /\ ~After(No, Max(Good))
                THEN IF After(Stops, Max(Good)) /\ Flaw # "StopIgnored" THEN "unclear" ELSE "agreed"
                ELSE IF No # {} /\ ~After(IF Flaw = "UsedYesIgnored" THEN Free ELSE Yes, Max(No))
                     /\ (~Doubtful(Max(No)) \/ Flaw = "OldNoStands") THEN "refused"
                ELSE IF Flaw = "StopRefuses" /\ Stops \cap Words # {} THEN "refused"
                ELSE IF Words \ Spent # {} THEN "unclear"
                ELSE IF Spent # {} THEN "reused"
                ELSE "none"
       IN act' = [act EXCEPT ![a].verdict = v, ![a].took = IF v = "agreed" THEN Max(Good) ELSE 0,
                             ![a].row = IF act[a].quit THEN "cut" ELSE "done"]
    /\ UNCHANGED <<now, opened, notes, note, acts, app, crashes, opens>>

\* Nothing is left for Nirux to do.
Rest ==
    /\ app = "up"
    /\ \A a \in Acts : act[a].did # "doing" /\ ~Readable(a)
    /\ UNCHANGED vars

Next ==
    \/ Say \/ AgentCalls \/ UserClicks \/ WindowOpens
    \/ \E a \in Acts : GoesAhead(a) \/ Ends(a) \/ NotesEnd(a) \/ Reads(a)
    \/ \E k \in Notes : NotesLate(k)
    \/ Crash \/ Launch \/ Rest

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Launch)
    /\ \A k \in Notes : WF_vars(NotesLate(k))
    /\ \A a \in Acts : WF_vars(Ends(a)) /\ WF_vars(NotesEnd(a)) /\ WF_vars(Reads(a))

-----------------------------------------------------------------------------

Before(k, a) == k <= notes /\ note[k].at < act[a].go
IsAbout(k, a) == note[k].id = a \/ (note[k].id = 0 /\ act[a].name \in note[k].named)

\* "You agreed": a yes to this very act, given by the time it was decided, and
\* nothing since that may take it back.
AgreedIsTrue ==
    \A a \in Acts : act[a].verdict = "agreed" =>
        LET k == act[a].took IN
        /\ k # 0 /\ note[k].kind = "yes" /\ IsAbout(k, a) /\ note[k].at <= act[a].call
        /\ \A j \in Notes : j > k /\ Before(j, a) /\ note[j].kind = "no" => ~IsAbout(j, a) /\ note[j].named # {}

\* "You said no": to this act, and no yes to it came after. Nor any other word
\* when the no is older than the window.
RefusedIsTrue ==
    \A a \in Acts : act[a].verdict = "refused" =>
        \E k \in Notes :
            /\ Before(k, a) /\ note[k].kind = "no" /\ IsAbout(k, a)
            /\ \A j \in Notes : j > k /\ Before(j, a) =>
                  IF note[j].kind = "yes" THEN ~IsAbout(j, a)
                  ELSE note[k].at > act[a].since \/ note[j].at <= act[a].since

\* "No agreement found": no answer about it, ever, and no word to an agent
\* while it could have been about it.
NoneIsTrue ==
    \A a \in Acts : act[a].verdict = "none" =>
        \A k \in Notes : Before(k, a) => ~IsAbout(k, a) /\ (note[k].id # 0 \/ note[k].at <= act[a].since)

\* "Your yes was for something else": another act has it.
ReusedIsTrue ==
    \A a \in Acts : act[a].verdict = "reused" =>
        \E b \in Acts : b # a /\ act[b].verdict = "agreed" /\ note[act[b].took].id = 0 /\ Before(act[b].took, a)

OneYesOneAct ==
    \A a, b \in Acts : a # b /\ act[a].took # 0 /\ act[a].took = act[b].took => act[a].name # act[b].name

\* A row says "started" or "cleaned up" only of what was, and that Nirux quit
\* during it only when it did.
RowIsTrue ==
    \A a \in Acts : /\ act[a].row = "done" => act[a].did = "done"
                    /\ act[a].row = "cut" => act[a].quit

\* With nothing left to read or write, all that was done is in the list.
NoneSkipped ==
    (app = "up" /\ \A a \in Acts : ~Readable(a) /\ ~ENABLED NotesEnd(a)) =>
        \A a \in Acts : act[a].did = "done" => act[a].verdict # "unseen"

\* So it ends up there, a crash included.
EveryActExplained == \A a \in Acts : (act[a].did = "done") ~> (act[a].verdict # "unseen")
=============================================================================
