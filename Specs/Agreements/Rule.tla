------------------------------- MODULE Rule -------------------------------
\* A right to merge that has an end: the offer that comes before it, the card
\* that gives it, and all that takes it away. (Its Models: lines are
\* Agreements.tla's.)
\*
\* A right is its end: 0 when there is none, Forever when it has no end. The
\* user's switch gives one without an end, the click on a rule's card one until
\* the end the card says. It counts while the space's file (defaults.json) says
\* so, Nirux's record has it, and its end is ahead: read again at each merge.
\*
\* The record is in the Keychain ("kept") and in Nirux's memory ("held"). One
\* that has ended stays in it: Nirux takes it out of the file, says that it
\* ended, and offers it again at the first yes, unless the user said no to a
\* merge since. An older Nirux doesn't know the ends: it loses what has one.
\*
\* The offer is worked out from the user's words to merges, as the asks keep
\* them: enough yeses in a row that the right would have made needless, no word
\* of theirs against it in between. It gives nothing.
\*
\* Assumed: the clock goes on; only Nirux writes the record and the asks (an ask
\* forged there brings an offer at most); of the two writes that turn a right
\* off, one is done, and nothing else writes the file until the other is; a
\* click is on the card on screen (RequestArming). Not modeled: two rights or
\* two spaces (each has its own record and its own row of yeses), a record that
\* can't be read (nothing counts, and nothing is offered), the first record,
\* which trusts the file (Asks.tla), the queue and its card (Gate.tla,
\* Asks.tla), the day the offer lasts after a yes.
EXTENDS Naturals, Sequences

CONSTANTS
    MaxNow,
    Lives,       \* what a card gives, from when it opens
    Need,        \* yeses in a row, 0: the card opens at any time
    Window,      \* they are within
    Hold,        \* a Not Now holds
    MaxWords,    \* the user's words to merges
    MaxTurns,    \* of the switch, by the user or by an agent's call
    MaxFailures, \* writes that fail
    MaxQuits,
    MaxWrites,   \* in the space's file by something else than Nirux
    Flaw         \* "none", or the one mistake a _Buggy config makes

Forever == MaxNow + 10
Ends == 0..Forever
NoUndo == Forever + 1

VARIABLES
    now,
    file,    \* the space's file says it is on
    kept, held,
    app,
    card,    \* the end the card on screen says, 0 for no card
    undo,    \* what an Undo puts back
    queued,  \* a merge waits in the queue on this right
    current, \* it counted when the queue took it
    refused, \* the user said no to that pull request
    words,   \* the user's words to merges, oldest first
    since,   \* how many of them came before the last rule they were given
    notNow,  \* when they last said Not Now to a rule, 0 for never
    due,     \* what the user gave and nothing took: what really holds
    bad,     \* what went wrong, by name
    turns, failures, quits, writes

record == <<file, kept, held>>
queue == <<queued, current, refused>>
offer == <<words, since, notNow>>
bounds == <<turns, failures, quits, writes>>
vars == <<now, record, app, card, undo, queue, offer, due, bad, bounds>>

Init ==
    /\ now = 1
    /\ held \in {0, Forever} /\ kept = held /\ file = (held # 0) /\ due = held
    /\ app = "up" /\ card = 0 /\ undo = NoUndo
    /\ queued = FALSE /\ current = FALSE /\ refused = FALSE
    /\ words = <<>> /\ since = 0 /\ notNow = 0
    /\ bad = {}
    /\ turns = 0 /\ failures = 0 /\ quits = 0 /\ writes = 0

Max(a, b) == IF a > b THEN a ELSE b
Live(right) == right > now
Ended(right) == right # 0 /\ right <= now
Counts == file /\ Live(held)

----------------------------------------------------------------------------
\* The offer

Yes(i) == words[i].what = "needless"
\* i ends the row the user is in: only yeses, theirs to give or not, after it.
InRow(i) == \A j \in i..Len(words) : words[j].what # "no"
Row == {i \in 1..Len(words) : Yes(i) /\ InRow(i) /\ i > since /\ words[i].at + Window > now}
RECURSIVE Size(_)
Size(set) == IF set = {} THEN 0 ELSE 1 + Size(set \ {CHOOSE i \in set : TRUE})

NoSince(end) == \E i \in 1..Len(words) : words[i].what = "no" /\ words[i].at >= end

\* What the user is owed: enough of them, or one since a rule ended and no no.
Earned == Size(Row) >= Need \/ (Ended(due) /\ ~NoSince(due) /\ \E i \in Row : words[i].at >= due)
HoldsOff == notNow # 0 /\ now < notNow + Hold

\* What the code finds.
RowAsRead ==
    CASE Flaw = "AnyYesCounts" -> {i \in 1..Len(words) : words[i].what # "no" /\ InRow(i) /\ i > since /\ words[i].at + Window > now}
      [] Flaw = "NoInBetween" -> {i \in 1..Len(words) : Yes(i) /\ i > since /\ words[i].at + Window > now}
      [] Flaw = "OldYesesCount" -> {i \in 1..Len(words) : Yes(i) /\ InRow(i) /\ i > since}
      [] Flaw = "CountedTwice" -> {i \in 1..Len(words) : Yes(i) /\ InRow(i) /\ words[i].at + Window > now}
      [] OTHER -> Row
Offered ==
    /\ ~Counts
    /\ \/ Size(RowAsRead) >= Need
       \/ /\ Ended(held) /\ \E i \in RowAsRead : words[i].at >= held
          /\ ~NoSince(held) \/ Flaw = "NoSinceTheEnd"
    /\ ~HoldsOff \/ Flaw = "NotNowForgotten"

\* To a merge an agent asked for: a yes on a card with nothing to warn of, one
\* the right would not have spared (a warning, a no to that pull request before,
\* a Start of their own), a no (a Stop is one).
Say(what) ==
    /\ app = "up" /\ Len(words) < MaxWords
    /\ what = "needless" => ~Counts
    /\ words' = Append(words, [at |-> now, what |-> what])
    /\ UNCHANGED <<now, record, app, card, undo, queue, since, notNow, due, bad, bounds>>

\* "Always…" on the row. It opens the card, and gives nothing.
Open(life) ==
    /\ app = "up" /\ card = 0 /\ (Offered \/ Need = 0) /\ held # Forever
    /\ card' = now + life
    /\ IF Flaw = "OfferGives"
       THEN held' = Max(held, now + life) /\ kept' = held' /\ file' = TRUE
       ELSE UNCHANGED record
    /\ UNCHANGED <<now, app, undo, queue, offer, due, bad, bounds>>

NotNow ==
    /\ app = "up" /\ card # 0
    /\ card' = 0 /\ notNow' = now
    /\ UNCHANGED <<now, record, app, undo, queue, words, since, due, bad, bounds>>

----------------------------------------------------------------------------
\* What gives the right, and what takes it

\* The record first, then the file. What can't be written isn't given.
Gives(right) == held' = right /\ kept' = right /\ file' = TRUE
\* One already there that lasts longer stays as it is.
Click ==
    LET said == CASE Flaw = "EndAtTheClick" -> now + (CHOOSE life \in Lives : \A other \in Lives : life >= other)
                  [] Flaw = "RuleWithoutEnd" -> Forever
                  [] OTHER -> card
        before == IF Counts THEN held ELSE 0
        after == IF Flaw = "LastOneWins" THEN said ELSE Max(before, said)
    IN  /\ app = "up" /\ card # 0
        /\ \/ /\ Gives(after)
              /\ due' = Max(IF Counts THEN due ELSE 0, card)
              /\ undo' = IF Counts \/ Ended(held) THEN held ELSE 0
              /\ since' = Len(words)
              /\ UNCHANGED failures
              /\ card' = 0
           \* The card stays, to try again.
           \/ /\ failures < MaxFailures /\ failures' = failures + 1
              /\ UNCHANGED <<record, due, undo, since, card>>
        /\ UNCHANGED <<now, app, queue, words, notNow, bad, turns, quits, writes>>

\* The switch in Space Settings, or a setup card's tick while it is off.
SwitchOn ==
    /\ app = "up" /\ turns < MaxTurns /\ ~Counts
    /\ turns' = turns + 1
    /\ Gives(Forever) /\ due' = Forever /\ undo' = NoUndo
    /\ UNCHANGED <<now, app, card, queue, offer, bad, failures, quits, writes>>

\* Out of memory at once, whatever can't be written: the Keychain, or the file.
\* A shorter end the Keychain refuses is none: the longer one it still has would
\* be back at the next launch.
Out(back) ==
    \/ /\ held' = back /\ kept' = back /\ due' = back
       /\ \/ file' = Live(back) /\ UNCHANGED failures
          \/ failures < MaxFailures /\ failures' = failures + 1 /\ UNCHANGED file
    \/ /\ failures < MaxFailures /\ failures' = failures + 1
       /\ held' = (IF Live(back) /\ Flaw # "UndoHalfWritten" THEN 0 ELSE back)
       /\ due' = held' /\ file' = Live(held') /\ UNCHANGED kept

\* Off, by the user, or by an agent's call, which leaves an Undo.
SwitchOff ==
    /\ app = "up" /\ turns < MaxTurns /\ Counts
    /\ turns' = turns + 1
    /\ IF Flaw = "OffOnceWritten"
       THEN UNCHANGED <<record, failures>> /\ due' = 0
       ELSE Out(0)
    /\ undo' \in {NoUndo, held}
    /\ UNCHANGED <<now, app, card, queue, offer, bad, quits, writes>>

\* As it was before, the end included: given back, it is written first.
Undo ==
    LET back == IF Flaw = "UndoWithoutItsEnd" /\ undo # 0 THEN Forever ELSE undo
    IN  /\ app = "up" /\ undo # NoUndo
        /\ IF Live(back) /\ (~Counts \/ back > held)
           THEN \/ Gives(back) /\ due' = undo /\ undo' = NoUndo /\ UNCHANGED failures
                \/ failures < MaxFailures /\ failures' = failures + 1 /\ UNCHANGED <<record, due, undo>>
           ELSE Out(back) /\ undo' = NoUndo
        /\ UNCHANGED <<now, app, card, queue, offer, bad, turns, quits, writes>>

\* Another switch of the space, or its Defaults tab saved whole: what the file
\* no longer has isn't given any more.
SaveOther ==
    /\ app = "up"
    /\ held' = IF Counts THEN (IF Flaw = "SavedWithoutItsEnd" THEN Forever ELSE held) ELSE IF Ended(held) THEN held ELSE 0
    /\ kept' = held'
    /\ due' = IF Counts \/ Ended(due) THEN due ELSE 0
    /\ UNCHANGED <<now, file, app, card, undo, queue, offer, bad, bounds>>

\* Tried again while Nirux runs.
WriteAgain ==
    /\ app = "up" /\ kept # held
    /\ kept' = held
    /\ UNCHANGED <<now, file, held, app, card, undo, queue, offer, due, bad, bounds>>

\* At its end, at a launch or a wake past it: off in the file too. The record
\* keeps it, to say that it ended.
TakeOut ==
    /\ app = "up" /\ file /\ Ended(held)
    /\ file' = FALSE
    /\ UNCHANGED <<now, kept, held, app, card, undo, queue, offer, due, bad, bounds>>

Tick ==
    /\ now < MaxNow
    /\ now' = now + 1
    /\ card' = IF Live(card) /\ card > now + 1 THEN card ELSE 0
    /\ UNCHANGED <<record, app, undo, queue, offer, due, bad, bounds>>

\* Something else writes the file, or puts an older one back.
Write ==
    /\ writes < MaxWrites /\ writes' = writes + 1
    /\ file' = ~file
    /\ UNCHANGED <<now, kept, held, app, card, undo, queue, offer, due, bad, turns, failures, quits>>

Quit ==
    /\ app = "up" /\ quits < MaxQuits /\ quits' = quits + 1
    /\ app' = "down"
    /\ held' = 0 /\ card' = 0 /\ undo' = NoUndo /\ queued' = FALSE /\ current' = FALSE
    /\ UNCHANGED <<now, file, kept, refused, offer, due, bad, turns, failures, writes>>

\* An older Nirux ran meanwhile, and wrote the record as it reads it.
Older ==
    /\ app = "down" /\ kept \notin {0, Forever}
    /\ kept' = IF Flaw = "OlderKeepsIt" THEN Forever ELSE 0
    /\ due' = IF kept' = 0 THEN 0 ELSE due
    /\ UNCHANGED <<now, file, held, app, card, undo, queue, offer, bad, bounds>>

\* What the file lost meanwhile isn't given any more; one that ended stays known.
Launch ==
    /\ app = "down"
    /\ app' = "up"
    /\ held' = CASE Flaw = "TrustedAgain" /\ file /\ kept = 0 -> Forever
                 [] Flaw = "EndForgotten" /\ Ended(kept) -> 0
                 [] OTHER -> IF file \/ Ended(kept) THEN kept ELSE 0
    /\ kept' = held'
    /\ due' = IF file \/ Ended(due) THEN due ELSE 0
    /\ UNCHANGED <<now, file, card, undo, queue, offer, bad, bounds>>

----------------------------------------------------------------------------
\* A merge on the right (Gate.tla has the queue whole)

Queue ==
    /\ app = "up" /\ Counts /\ ~queued /\ ~refused
    /\ queued' = TRUE /\ current' = TRUE
    /\ UNCHANGED <<now, record, app, card, undo, refused, offer, due, bad, bounds>>

Refuse ==
    /\ app = "up" /\ queued /\ ~refused
    /\ refused' = TRUE
    /\ UNCHANGED <<now, record, app, card, undo, queued, current, offer, due, bad, bounds>>

\* The gate, at the merge itself: it goes, or the queue leaves it.
Merge ==
    LET passes == (Counts \/ (Flaw = "ReadAtTheStart" /\ current)) /\ (~refused \/ Flaw = "RuleOverANo")
    IN  /\ app = "up" /\ queued
        /\ queued' = FALSE /\ current' = FALSE
        /\ bad' = bad \cup (IF passes /\ Ended(due) THEN {"past its end"} ELSE {})
                      \cup (IF passes /\ due = 0 THEN {"turned off"} ELSE {})
                      \cup (IF passes /\ refused THEN {"refused"} ELSE {})
        /\ UNCHANGED <<now, record, app, card, undo, refused, offer, due, bounds>>

Done == now = MaxNow /\ UNCHANGED vars

Next ==
    \/ \E what \in {"needless", "needed", "no"} : Say(what)
    \/ \E life \in Lives : Open(life)
    \/ NotNow \/ Click \/ SwitchOn \/ SwitchOff \/ Undo \/ SaveOther \/ WriteAgain \/ TakeOut
    \/ Tick \/ Write \/ Quit \/ Older \/ Launch
    \/ Queue \/ Refuse \/ Merge \/ Done

Spec == Init /\ [][Next]_vars /\ WF_vars(TakeOut) /\ WF_vars(Launch)

----------------------------------------------------------------------------

TypeOK ==
    /\ now \in 1..MaxNow /\ file \in BOOLEAN
    /\ kept \in Ends /\ held \in Ends /\ due \in Ends /\ card \in Ends /\ undo \in Ends \cup {NoUndo}
    /\ app \in {"up", "down"} /\ queued \in BOOLEAN /\ current \in BOOLEAN /\ refused \in BOOLEAN
    /\ since \in 0..MaxWords /\ notNow \in 0..MaxNow

\* 1. No merge goes through on a right past its end, queued before it or not.
NothingPastItsEnd == "past its end" \notin bad
\* 2. One with an end never becomes one without, but by the user's own switch.
EndStays == app = "up" /\ Counts /\ held = Forever => due = Forever
\* 3. A rule never shortens a right that lasts longer.
NeverShorter == app = "up" /\ file /\ Live(due) => held >= due
\* 4. The offer gives nothing, and the click gives what its card said.
AsTheCardSaid == app = "up" /\ Counts => held <= due
\* 5. Turned off or undone, it counts no more, written or not.
OffAtOnce == app = "up" /\ Counts => due # 0
OffStopsTheQueue == "turned off" \notin bad
\* 6. Offered only once earned, and not while a Not Now holds.
OfferIsEarned == app = "up" /\ Offered => Earned
NotNowHolds == app = "up" /\ Offered => ~HoldsOff
\* 7. The user's no to a pull request wins over it.
NoWins == "refused" \notin bad
\* What ended is known to have ended, for as long as the file has it.
EndIsKnown == app = "up" /\ file /\ Ended(due) => Ended(held)

\* The file doesn't keep it for good.
LeavesTheFile == (app = "up" /\ file /\ Ended(held)) ~> (~file \/ ~Ended(held))
=============================================================================
