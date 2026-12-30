------------------------------- MODULE Asks -------------------------------
\* An ask of Nirux's own: the card in "Waiting for you" an agent's call opens
\* when the space doesn't let Nirux act alone. One subject (the merges of one
\* repository, whose version is the pull request's head), the click, what
\* Nirux does with it, and what it tells the agent. Agreements.tla has the
\* messages typed to agents and the verdicts, and the files both model.
\*
\* The file holds the asks. Nirux reads it at launch, then only writes it: what
\* is written there meanwhile is overwritten. A yes acts only while this run of
\* Nirux holds its click ("click"): the file's "agreed" is a record. A click
\* lost with its run, or one an agent wrote in the file, is asked again.
\*
\* An ask ends once, in one write: agreed or refused by a click, dropped (its
\* object is gone), or replaced by one for the new version. What an agreed one
\* came to is another field ("over"): used by a call, or asked again.
\*
\* A yes is used just before the call. GitHub refuses the call, or nothing
\* could be called: the yes goes back to this run, for that version, and the
\* next call of the agent acts on it without a card. The user's Stop takes it
\* away, and so does a Not Now, while the call is at GitHub too.
\*
\* Assumed: a click is on the card on screen (RequestArming). Not modeled: the
\* lines of one card (all of them are its version), 90 days, a file that can't
\* be written (no card then: the sheet opens), an ask that can't be asked again
\* yet after a relaunch (it stays open, and the agent hears why), two subjects
\* (each has its own open ask).
EXTENDS Naturals, FiniteSets

CONSTANTS
    Once,       \* it happens once (a merge), or can happen again (another subject)
    MaxPushes,
    MaxAsks,
    MaxCalls,   \* calls to GitHub
    MaxCrashes,
    MaxForged,  \* writes in the file by something else than Nirux
    Flaw        \* "none", or the one mistake a _Buggy config makes

Heads == 1..(MaxPushes + 1)
Ids == 1..MaxAsks

VARIABLES
    \* GitHub
    head, merged,
    call,     \* the call in flight: it outlives a crash of Nirux
    \* the file
    file,
    \* Nirux's memory
    app,
    mem,      \* the asks as Nirux has them: the file's, since launch
    fresh,    \* asks worded by this run
    shown,    \* the ask of the card on screen, 0 for none
    click,    \* the agreed ask this run holds the click of, 0 for none
    lent,     \* the ask whose yes the call in flight uses, unless a no came since
    back,     \* the yes no call used, or GitHub's refusal gave back, for its version
    telling,  \* the end on its way to the agent, 0 for none
    \* bounds
    calls, crashes, forged,
    \* what really happened
    saw,      \* asks the user saw, not ended
    yeses,    \* the versions of each ask the user clicked yes on
    ends,     \* how many times each ask ended
    acts, refusals, \* calls made on, and refused for, each ask's yes
    heard,    \* the ends the agent heard of
    lastWord, \* the user's last yes or no
    bad       \* what went wrong at a step, for the invariants

github == <<head, merged, call>>
memory == <<app, mem, fresh, shown, click, lent, back, telling>>
bounds == <<calls, crashes, forged>>
truth == <<saw, yeses, ends, acts, refusals, heard, lastWord, bad>>
vars == <<github, file, memory, bounds, truth>>

Empty == [st |-> "none", head |-> 0, over |-> FALSE, told |-> FALSE, words |-> "nirux"]
Ends == {"agreed", "refused", "dropped", "replaced"}
AskType == [st : {"none", "open"} \cup Ends, head : 0..(MaxPushes + 1), over : BOOLEAN, told : BOOLEAN,
            words : {"nirux", "forged"}]

TypeOK ==
    /\ head \in Heads /\ merged \in BOOLEAN
    /\ call \in [id : 0..MaxAsks, head : 0..(MaxPushes + 1)]
    /\ file \in [Ids -> AskType] /\ mem \in [Ids -> AskType]
    /\ app \in {"up", "down"}
    /\ fresh \subseteq Ids /\ saw \subseteq Ids /\ heard \subseteq Ids
    /\ shown \in 0..MaxAsks /\ click \in 0..MaxAsks /\ telling \in 0..MaxAsks /\ lent \in 0..MaxAsks
    /\ back \in [id : 0..MaxAsks, head : 0..(MaxPushes + 1)]
    /\ yeses \in [Ids -> 0..(MaxPushes + 1)]
    /\ ends \in [Ids -> 0..3] /\ acts \in [Ids -> 0..MaxCalls] /\ refusals \in [Ids -> 0..MaxCalls]
    /\ lastWord \in {"nothing", "yes", "no"}
    /\ bad \subseteq {"asked after a no", "asked after a yes", "called after a no"}

NoCall == [id |-> 0, head |-> 0]

Init ==
    /\ head = 1 /\ merged = FALSE /\ call = NoCall
    /\ file = [i \in Ids |-> Empty] /\ mem = [i \in Ids |-> Empty]
    /\ app = "up" /\ fresh = {} /\ shown = 0 /\ click = 0 /\ lent = 0 /\ back = NoCall /\ telling = 0
    /\ calls = 0 /\ crashes = 0 /\ forged = 0
    /\ saw = {} /\ yeses = [i \in Ids |-> 0] /\ ends = [i \in Ids |-> 0]
    /\ acts = [i \in Ids |-> 0] /\ refusals = [i \in Ids |-> 0]
    /\ heard = {} /\ lastWord = "nothing" /\ bad = {}

Free == {i \in Ids : mem[i].st = "none"}
Next1 == CHOOSE i \in Free : \A j \in Free : i <= j
Open == {i \in Ids : mem[i].st = "open"}
Refused(h) == \E i \in Ids : mem[i].st = "refused" /\ mem[i].head = h
NewAsk(h) == [Empty EXCEPT !.st = "open", !.head = h]

\* Every change is written whole, then held.
Save(asks) == mem' = asks /\ file' = asks

-----------------------------------------------------------------------------
\* The agent's call, the pull request just read on GitHub.

Ask ==
    /\ app = "up" /\ ~merged /\ Free # {} /\ call = NoCall /\ click = 0
    /\ Open = {} \/ Flaw = "TwoOpen"
    /\ ~Refused(head) \/ Flaw = "AsksRefused"
    /\ back.head # head
    /\ LET i == Next1 IN
       /\ mem' = [mem EXCEPT ![i] = NewAsk(head)]
       /\ fresh' = fresh \cup {i}
       /\ IF Flaw = "ShownFirst"
          THEN shown' = i /\ saw' = saw \cup {i} /\ UNCHANGED file
          ELSE file' = mem' /\ UNCHANGED <<shown, saw>>
    /\ bad' = bad \cup (IF Refused(head) THEN {"asked after a no"} ELSE {})
                  \cup (IF lastWord = "yes" /\ \E i \in fresh : /\ yeses[i] = head /\ acts[i] = refusals[i]
                                                                /\ \A j \in Ids : j > i => yeses[j] = 0
                        THEN {"asked after a yes"} ELSE {})
    /\ UNCHANGED <<github, app, click, back, lent, telling, bounds, yeses, ends, acts, refusals, heard, lastWord>>

\* Only the flaw needs it.
SaveLate ==
    /\ Flaw = "ShownFirst" /\ app = "up" /\ file # mem
    /\ file' = mem
    /\ UNCHANGED <<github, memory, bounds, truth>>

Show ==
    /\ app = "up"
    /\ \E i \in Open : i # shown /\ (i \in fresh \/ Flaw = "ShowsTheFile") /\ shown' = i /\ saw' = saw \cup {i}
    /\ UNCHANGED <<github, file, app, mem, fresh, click, lent, back, telling, bounds, yeses, ends, acts, refusals, heard,
                   lastWord, bad>>

\* Read again: a push replaced the version, or the object is gone. The card on
\* screen follows a moment later.
Ended(i) == ends' = [ends EXCEPT ![i] = @ + 1] /\ saw' = saw \ {i}

Replace ==
    /\ app = "up" /\ ~merged /\ Free # {}
    /\ \E i \in Open :
        /\ mem[i].head # head
        /\ Save([mem EXCEPT ![i].st = "replaced", ![i].over = TRUE, ![i].told = TRUE, ![Next1] = NewAsk(head)])
        /\ Ended(i)
        /\ fresh' = fresh \cup {Next1}
        /\ heard' = heard \cup {i}
    /\ UNCHANGED <<github, app, shown, click, back, lent, telling, bounds, yeses, acts, refusals, lastWord, bad>>

Drop ==
    /\ app = "up" /\ merged
    /\ \E i \in Open :
        /\ Save([mem EXCEPT ![i].st = "dropped", ![i].over = TRUE])
        /\ Ended(i)
    /\ UNCHANGED <<github, app, fresh, shown, click, back, lent, telling, bounds, yeses, acts, refusals, heard, lastWord, bad>>

-----------------------------------------------------------------------------
\* The user's click on the card on screen: for that ask, or for nothing when it
\* ended meanwhile.

Click ==
    /\ app = "up" /\ shown # 0
    /\ LET i == IF Flaw = "ClickOnCurrent" /\ Open # {} THEN CHOOSE x \in Open : TRUE ELSE shown IN
       /\ mem[i].st = "open" \/ Flaw = "EndsTwice"
       /\ mem[i].st \in {"open"} \cup Ends
       /\ click = 0
       /\ \E yes \in BOOLEAN :
          /\ Save([mem EXCEPT ![i].st = IF yes THEN "agreed" ELSE "refused", ![i].over = ~yes, ![i].told = FALSE])
          /\ click' = IF yes THEN i ELSE 0
          /\ yeses' = IF yes THEN [yeses EXCEPT ![i] = mem[shown].head] ELSE yeses
          /\ lastWord' = IF yes THEN "yes" ELSE "no"
          /\ back' = IF yes THEN back ELSE NoCall
          /\ lent' = IF yes \/ Flaw = "NoForgotten" THEN lent ELSE 0
       /\ Ended(i)
    /\ shown' = 0
    /\ UNCHANGED <<github, app, fresh, telling, bounds, acts, refusals, heard, bad>>

\* The preflight: the version asked about, still there, goes to the queue; a
\* newer one is asked about; one that is gone ends there.
Act ==
    /\ app = "up" /\ click # 0 /\ calls < MaxCalls /\ call = NoCall
    /\ ~merged /\ (mem[click].head = head \/ Flaw = "NoPreflight")
    /\ LET h == IF Flaw = "NoPreflight" THEN head ELSE mem[click].head IN
       /\ call' = [id |-> click, head |-> h]
    /\ Save([mem EXCEPT ![click].over = TRUE])
    /\ click' = IF Flaw = "YesKept" THEN click ELSE 0
    /\ lent' = click
    /\ back' = NoCall
    /\ calls' = calls + 1
    /\ acts' = [acts EXCEPT ![click] = @ + 1]
    /\ bad' = IF lastWord = "no" THEN bad \cup {"called after a no"} ELSE bad
    /\ UNCHANGED <<head, merged, app, fresh, shown, telling, crashes, forged, saw, yeses, ends, refusals, heard, lastWord>>

\* GitHub can't be read, or another queue runs: nothing is called.
Unread ==
    /\ app = "up" /\ click # 0 /\ ~merged
    /\ Save([mem EXCEPT ![click].over = TRUE])
    /\ back' = IF Flaw = "UnreadLost" THEN back ELSE [id |-> click, head |-> mem[click].head]
    /\ lent' = 0
    /\ click' = 0
    /\ UNCHANGED <<github, app, fresh, shown, telling, bounds, truth>>

AskNew ==
    /\ app = "up" /\ click # 0 /\ ~merged /\ mem[click].head # head /\ Free # {} /\ Open = {}
    /\ Save([mem EXCEPT ![click].over = TRUE, ![Next1] = NewAsk(head)])
    /\ fresh' = fresh \cup {Next1}
    /\ click' = 0
    /\ UNCHANGED <<github, app, shown, back, lent, telling, bounds, truth>>

Gone ==
    /\ app = "up" /\ click # 0 /\ merged
    /\ Save([mem EXCEPT ![click].over = TRUE])
    /\ click' = 0
    /\ UNCHANGED <<github, app, fresh, shown, back, lent, telling, bounds, truth>>

\* The agent calls again: the yes is there.
ActAgain ==
    /\ app = "up" /\ back # NoCall /\ back.head = head /\ ~merged /\ call = NoCall /\ calls < MaxCalls /\ click = 0
    /\ call' = back
    /\ back' = NoCall
    /\ lent' = back.id
    /\ calls' = calls + 1
    /\ acts' = [acts EXCEPT ![back.id] = @ + 1]
    /\ bad' = IF lastWord = "no" THEN bad \cup {"called after a no"} ELSE bad
    /\ UNCHANGED <<head, merged, file, app, mem, fresh, shown, click, telling, crashes, forged, saw, yeses, ends, refusals,
                   heard, lastWord>>

\* The user's Stop on the queue: a no to what it hasn't merged, a click whose
\* preflight still reads GitHub included.
Stop ==
    /\ app = "up" /\ (back # NoCall \/ click # 0 \/ call # NoCall)
    /\ lent' = 0
    /\ back' = IF Flaw = "StopIgnored" THEN back ELSE NoCall
    /\ IF click # 0 /\ Flaw # "StopTooEarly"
       THEN Save([mem EXCEPT ![click].over = TRUE]) /\ click' = 0
       ELSE UNCHANGED <<file, mem, click>>
    /\ lastWord' = "no"
    /\ UNCHANGED <<github, app, fresh, shown, telling, bounds, saw, yeses, ends, acts, refusals, heard, bad>>

-----------------------------------------------------------------------------
\* The agent hears how it ended, after a relaunch too.

Tell ==
    /\ app = "up" /\ telling = 0
    /\ \E i \in Ids :
        /\ mem[i].st \in Ends /\ mem[i].over /\ ~mem[i].told
        /\ telling' = i
        /\ IF Flaw = "ToldFirst" THEN Save([mem EXCEPT ![i].told = TRUE]) ELSE UNCHANGED <<mem, file>>
    /\ UNCHANGED <<github, app, fresh, shown, click, back, bounds, truth, lent>>

Told ==
    /\ app = "up" /\ telling # 0
    /\ heard' = heard \cup {telling}
    /\ Save([mem EXCEPT ![telling].told = TRUE])
    /\ telling' = 0
    /\ UNCHANGED <<github, app, fresh, shown, click, back, bounds, saw, yeses, ends, acts, refusals, lastWord, bad, lent>>

-----------------------------------------------------------------------------
\* GitHub, and those who act without Nirux

Push ==
    /\ head < MaxPushes + 1 /\ ~merged
    /\ head' = head + 1
    /\ UNCHANGED <<merged, call, file, memory, bounds, truth>>

Outside ==
    /\ ~merged
    /\ merged' = TRUE
    /\ UNCHANGED <<head, call, file, memory, bounds, truth>>

\* The call names its version: refused on another, or for a rule of GitHub's.
Answer ==
    /\ call # NoCall
    /\ call' = NoCall
    /\ lent' = 0
    /\ \/ /\ call.head = head /\ ~merged
          /\ merged' = Once
          /\ UNCHANGED <<back, refusals>>
       \/ /\ refusals' = [refusals EXCEPT ![call.id] = @ + 1]
          /\ back' = IF lent = call.id /\ Flaw # "YesLost" THEN call ELSE back
          /\ UNCHANGED merged
    /\ UNCHANGED <<head, file, app, mem, fresh, shown, click, telling, bounds, saw, yeses, ends, acts, heard, lastWord, bad>>

\* Anything on this Mac can write in the state folder.
Forge ==
    /\ forged < MaxForged
    /\ forged' = forged + 1
    /\ \E i \in Ids :
        \/ file[i].st = "none" /\ file' = [file EXCEPT ![i] = [NewAsk(head) EXCEPT !.words = "forged"]]
        \/ file[i].st \in {"none", "open"} /\ file' = [file EXCEPT ![i].st = "agreed", ![i].head = head, ![i].words = "forged"]
    /\ UNCHANGED <<github, memory, calls, crashes, truth>>

Crash ==
    /\ app = "up" /\ crashes < MaxCrashes
    /\ crashes' = crashes + 1
    /\ app' = "down"
    /\ mem' = [i \in Ids |-> Empty]
    /\ fresh' = {} /\ shown' = 0 /\ click' = 0 /\ lent' = 0 /\ back' = NoCall /\ telling' = 0
    /\ UNCHANGED <<github, file, calls, forged, truth>>

Launch ==
    /\ app = "down"
    /\ app' = "up"
    /\ mem' = file
    /\ click' = LET yes == {i \in Ids : file[i].st = "agreed" /\ ~file[i].over} IN
                IF Flaw = "TrustsTheFile" /\ yes # {} THEN CHOOSE i \in yes : TRUE ELSE 0
    /\ UNCHANGED <<github, file, fresh, shown, back, lent, telling, bounds, truth>>

\* What the file left open, or agreed and not over, is read on GitHub again:
\* the same ask in this run's words, or a new one. The file may hold several.
AskAgain ==
    /\ app = "up" /\ ~merged /\ click = 0
    /\ \E i \in Ids \ fresh :
        \/ /\ mem[i].st = "open" /\ mem[i].head = head /\ Open = {i}
           /\ Save([mem EXCEPT ![i].words = "nirux"])
           /\ fresh' = fresh \cup {i}
           /\ UNCHANGED <<ends, saw, heard>>
        \/ /\ mem[i].st = "open" /\ Open # {i}
           /\ Save([mem EXCEPT ![i].st = "dropped", ![i].over = TRUE, ![i].words = "nirux"])
           /\ Ended(i)
           /\ UNCHANGED <<fresh, heard>>
        \/ /\ mem[i].st = "agreed" /\ ~mem[i].over
           /\ IF Open = {} /\ Free # {}
              THEN /\ Save([mem EXCEPT ![i].over = TRUE, ![i].told = TRUE, ![Next1] = NewAsk(head)])
                   /\ fresh' = fresh \cup {Next1}
                   /\ heard' = heard \cup {i}
              ELSE /\ Save([mem EXCEPT ![i].over = TRUE])
                   /\ UNCHANGED <<fresh, heard>>
           /\ UNCHANGED <<ends, saw>>
    /\ UNCHANGED <<github, app, shown, click, back, lent, telling, bounds, yeses, acts, refusals, lastWord, bad>>

Rest ==
    /\ app = "up" /\ click = 0 /\ telling = 0 /\ call = NoCall
    /\ UNCHANGED vars

Next ==
    \/ Ask \/ SaveLate \/ Show \/ Replace \/ Drop
    \/ Click \/ Act \/ Unread \/ AskNew \/ Gone \/ ActAgain \/ Stop
    \/ Tell \/ Told
    \/ Push \/ Outside \/ Answer \/ Forge
    \/ Crash \/ Launch \/ AskAgain \/ Rest

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* What the user saw and nobody ended is still asked, quit or not.
AskKept == \A i \in saw : file[i].st \in {"open"} \cup Ends

OneEnd == \A i \in Ids : ends[i] <= 1

OneOpen == app = "up" /\ fresh # {} => Cardinality({i \in fresh : mem[i].st = "open"}) <= 1

\* A call is for a version the user clicked yes on, on a card that showed it.
CallNeedsClick == call # NoCall => yeses[call.id] = call.head

\* One yes, one merge: another call only after GitHub refused the last.
OneYesOneCall == \A i \in Ids : acts[i] <= refusals[i] + 1

NotAskedAfterANo == "asked after a no" \notin bad
\* Not the user stopped the merge: they aren't asked twice for it.
NotAskedAfterAYes == "asked after a yes" \notin bad
StopHonoured == "called after a no" \notin bad

\* On screen: this run's words only.
WordsAreNiruxs == shown # 0 => mem[shown].words = "nirux"

\* An end written as told was.
ToldIsTrue == \A i \in Ids : file[i].told /\ ends[i] > 0 => i \in heard
=============================================================================
