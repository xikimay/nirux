------------------------------- MODULE Rule -------------------------------
\* Rights to merge that have an end: the offer and the words that come before
\* them, the card that gives them, what waited for the user meanwhile, and all
\* that takes them away. (Its Models: lines are Agreements.tla's.)
\*
\* Two rights: "start", to start the queue (the Lead's, or the tasks' where
\* there is no Lead), and "skip", without a local code review, which does
\* nothing without the first. A right is its end: 0 when there is none, Forever
\* when it has no end. The user's switch gives one without an end, the click on
\* a rule's card one until the end the card says. It counts while the space's
\* file (defaults.json) says so, Nirux's record has it, and its end is ahead:
\* read again at each merge.
\*
\* The record is in the Keychain ("kept") and in Nirux's memory ("held"). One
\* that has ended stays in it: Nirux takes it out of the file, says that it
\* ended, and offers it again at the first yes, unless the user said no to a
\* merge since. An older Nirux doesn't know the ends: it loses what has one.
\*
\* Two ways to one card. "Always…" is worked out from the user's words to
\* merges, as the asks keep them: enough yeses in a row that the right would
\* have made needless, no word of theirs against it in between. "Full autonomy",
\* typed to an agent, opens it until the morning, with a line for each right
\* that isn't on for as long. Neither gives anything.
\*
\* A pull request an agent asked to merge waits for the user on the merges' card
\* (Asks.tla). Once rights cover it, Nirux queues it by them, as the click on
\* that card would: the card has it until the queue does.
\*
\* Assumed: the clock goes on; only Nirux writes the record and the asks (an ask
\* forged there brings an offer or a card at most); of the two writes that turn
\* a right off, one is done, and nothing else writes the file until the other
\* is; a click is on the card on screen (RequestArming); Nirux looks at what
\* waits more often than the clock ticks here. Not modeled: two spaces (each has
\* its own record and its own row of yeses), a record that can't be read (nothing
\* counts, and nothing is offered), the first record, which trusts the file
\* (Asks.tla), the queue and the merges' card whole (Gate.tla, Asks.tla), the
\* day the offer lasts after a yes, what the agent hears, the toast that says
\* that a right is on already.
EXTENDS Naturals, Sequences

CONSTANTS
    MaxNow,
    Rights,      \* "start", with "skip" or alone
    Lives,       \* what "Always…" gives, from when its card opens
    Nights,      \* what the card of the words gives
    Prs,         \* "clean", "unread" (no local code review), "warned" (the user's to judge)
    Need,        \* yeses in a row, 0: "Always…" opens at any time
    Window,      \* they are within
    Hold,        \* a Not Now holds
    MaxWords,    \* the user's words to merges
    MaxTyped,    \* times they type "full autonomy"
    MaxTurns,    \* of the switches, by the user or by an agent's call
    MaxFailures, \* writes that fail
    MaxQuits,
    MaxWrites,   \* in the space's file by something else than Nirux
    Flaw         \* "none", or the one mistake a _Buggy config makes

Forever == MaxNow + 10
Ends == 0..Forever
Nothing == Forever + 1
Kinds == {"always", "night"}
NoCard == [end |-> 0, lines |-> {}, ticks |-> {}]

VARIABLES
    now,
    file,     \* the space's file says it is on
    kept, held,
    app,
    cards,    \* of a rule, on screen, by what opened it
    undo,     \* what an Undo puts back of each right, Nothing for one it leaves alone
    was,      \* what there really was
    waits,    \* pull requests on the merges' card
    unticked, \* those whose tick is off, as Nirux keeps it
    leftOut,  \* those the user took the tick off, the card not answered
    queued,   \* how many times each waits in the queue, on a right
    current,  \* those whose rights counted when the queue took them
    refused,  \* the user said no to them
    merged,   \* how many times each was
    words,    \* the user's words to merges, oldest first
    since,    \* how many of them came before the last rule they were given
    notNow,   \* when they last said Not Now to "Always…", 0 for never
    putOff,   \* as Nirux finds it
    nights,   \* ends given by the card of the words, as the asks keep them
    by,       \* which card gave "start" its end
    byBefore, \* the same, before what an Undo puts back
    due,      \* what the user gave and nothing took: what really holds
    bad,      \* what went wrong, by name
    typed, turns, failures, quits, writes

record == <<file, kept, held>>
back == <<undo, was>>
queue == <<waits, unticked, leftOut, queued, current, refused, merged>>
offer == <<words, since, notNow, putOff>>
gave == <<nights, by, byBefore>>
bounds == <<typed, turns, failures, quits, writes>>
vars == <<now, record, app, cards, back, queue, offer, gave, due, bad, bounds>>

Each(value) == [right \in Rights |-> value]

Init ==
    /\ now = 1
    /\ held \in [Rights -> {0, Forever}] /\ kept = held /\ due = held
    /\ file = [right \in Rights |-> held[right] # 0]
    /\ app = "up" /\ cards = [kind \in Kinds |-> NoCard] /\ undo = Each(Nothing) /\ was = Each(Nothing)
    /\ waits = {} /\ unticked = {} /\ leftOut = {} /\ current = {} /\ refused = {}
    /\ queued = [pr \in Prs |-> 0] /\ merged = [pr \in Prs |-> 0]
    /\ words = <<>> /\ since = 0 /\ notNow = 0 /\ putOff = 0
    /\ nights = {} /\ by = "none" /\ byBefore = "none"
    /\ bad = {}
    /\ typed = 0 /\ turns = 0 /\ failures = 0 /\ quits = 0 /\ writes = 0

Max(a, b) == IF a > b THEN a ELSE b
Live(end) == end > now
Ended(end) == end # 0 /\ end <= now
Counts(right) == file[right] /\ Live(held[right])
IsOpen(kind) == cards[kind].end # 0
AnyCard == \E kind \in Kinds : IsOpen(kind)

----------------------------------------------------------------------------
\* The offer

Yes(i) == words[i].what = "needless"
\* i ends the row the user is in: only yeses, theirs to give or not, after it.
InRow(i) == \A j \in i..Len(words) : words[j].what # "no"
Row == {i \in 1..Len(words) : Yes(i) /\ InRow(i) /\ i > since /\ words[i].at + Window > now}
RECURSIVE Size(_)
Size(set) == IF set = {} THEN 0 ELSE 1 + Size(set \ {CHOOSE i \in set : TRUE})

NoSince(end) == \E i \in 1..Len(words) : words[i].what = "no" /\ words[i].at >= end

\* What the user is owed: enough of them, or one since a rule of "Always…" ended
\* and no no.
Earned ==
    \/ Size(Row) >= Need
    \/ Ended(due["start"]) /\ by = "always" /\ ~NoSince(due["start"]) /\ \E i \in Row : words[i].at >= due["start"]
HoldsOff == notNow # 0 /\ now < notNow + Hold
IsPutOff == putOff # 0 /\ now < putOff + Hold

\* What the code finds.
RowAsRead ==
    CASE Flaw = "AnyYesCounts" -> {i \in 1..Len(words) : words[i].what # "no" /\ InRow(i) /\ i > since /\ words[i].at + Window > now}
      [] Flaw = "NoInBetween" -> {i \in 1..Len(words) : Yes(i) /\ i > since /\ words[i].at + Window > now}
      [] Flaw = "OldYesesCount" -> {i \in 1..Len(words) : Yes(i) /\ InRow(i) /\ i > since}
      [] Flaw = "CountedTwice" -> {i \in 1..Len(words) : Yes(i) /\ InRow(i) /\ words[i].at + Window > now}
      [] OTHER -> Row
Offered ==
    /\ ~Counts("start") /\ ~AnyCard
    /\ \/ Size(RowAsRead) >= Need
       \/ /\ Ended(held["start"]) /\ \E i \in RowAsRead : words[i].at >= held["start"]
          /\ ~NoSince(held["start"]) \/ Flaw = "NoSinceTheEnd"
          /\ held["start"] \notin nights \/ Flaw = "ANightBringsItBack"
    /\ ~IsPutOff \/ Flaw = "NotNowForgotten"

\* To a merge an agent asked for: a yes on a card with nothing to warn of, one
\* the right would not have spared (a warning, a no to that pull request before,
\* a Start of their own), a no (a Stop is one).
Say(what) ==
    /\ app = "up" /\ Len(words) < MaxWords
    /\ what = "needless" => ~Counts("start")
    /\ words' = Append(words, [at |-> now, what |-> what])
    /\ UNCHANGED <<now, record, app, cards, back, queue, since, notNow, putOff, gave, due, bad, bounds>>

\* "Always…" on the row. It opens the card, and gives nothing.
Open(life) ==
    /\ app = "up" /\ ~AnyCard /\ (Offered \/ Need = 0) /\ held["start"] # Forever
    /\ cards' = [cards EXCEPT !["always"] = [end |-> now + life, lines |-> {"start"}, ticks |-> {"start"}]]
    /\ IF Flaw = "OfferGives"
       THEN held' = [held EXCEPT !["start"] = Max(@, now + life)] /\ kept' = held' /\ file' = [file EXCEPT !["start"] = TRUE]
       ELSE UNCHANGED record
    /\ UNCHANGED <<now, app, back, queue, offer, gave, due, bad, bounds>>

\* "Full autonomy", typed to an agent. The card takes the place of any other of
\* a rule; the same one that waits already stays, with its ticks. None when the
\* queue starts without the user for as long already.
Type(life) ==
    LET end == now + life
        isOn(right) == Counts(right) /\ held[right] >= end
        lines == {right \in Rights : ~isOn(right)}
        opens == "start" \in lines /\ (Flaw # "WordsPutOff" \/ ~IsPutOff)
        same == cards["night"].end = end /\ cards["night"].lines = lines
        night == [end |-> end, lines |-> lines, ticks |-> {"start"}]
    IN  /\ app = "up" /\ typed < MaxTyped /\ typed' = typed + 1
        /\ cards' = IF ~opens \/ same THEN cards
                    ELSE [always |-> IF Flaw = "TwoCards" THEN cards["always"] ELSE NoCard, night |-> night]
        /\ IF Flaw = "WordsGive"
           THEN held' = [held EXCEPT !["start"] = Max(@, end)] /\ kept' = held' /\ file' = [file EXCEPT !["start"] = TRUE]
           ELSE UNCHANGED record
        /\ bad' = IF isOn("start") \/ cards'["night"].end = end THEN bad ELSE bad \cup {"unheard"}
        /\ UNCHANGED <<now, app, back, queue, offer, gave, due, turns, failures, quits, writes>>

\* What a click gives of these ticks: "skip" does nothing alone.
Together(ticks) == IF "start" \in ticks \/ Counts("start") \/ Flaw = "SkipAlone" THEN ticks ELSE ticks \ {"skip"}

Tick(kind, right) ==
    /\ app = "up" /\ IsOpen(kind) /\ right \in cards[kind].lines
    /\ cards' = [cards EXCEPT ![kind].ticks = Together(IF right \in @ THEN @ \ {right} ELSE @ \cup {right})]
    /\ UNCHANGED <<now, record, app, back, queue, offer, gave, due, bad, bounds>>

NotNow(kind) ==
    /\ app = "up" /\ IsOpen(kind)
    /\ cards' = [cards EXCEPT ![kind] = NoCard]
    /\ notNow' = IF kind = "always" THEN now ELSE notNow
    /\ putOff' = IF kind = "always" \/ Flaw = "OneNotNowForBoth" THEN now ELSE putOff
    /\ UNCHANGED <<now, record, app, back, queue, words, since, gave, due, bad, bounds>>

----------------------------------------------------------------------------
\* What gives the rights, and what takes them

\* One change of the space's rights, as NiruxShellView.changeSpaceDefaults makes
\* it: the record first, then the file. What can't be written isn't given, and
\* what is taken is out of memory at once. A shorter end the Keychain refuses is
\* none: the longer one it still has would be back at the next launch.
Hows == {"written", "no record", "no file"}
IsGiven(to, right) == Live(to[right]) /\ (~Counts(right) \/ to[right] > held[right])
Done(to, changed, how) == IF how = "written" THEN changed ELSE {right \in changed : ~IsGiven(to, right)}
Write(to, changed, how, meant) ==
    LET done == Done(to, changed, how)
        out(right) == IF how = "no record" /\ Live(to[right]) /\ Flaw # "UndoHalfWritten" THEN 0 ELSE to[right]
    IN  /\ how # "written" => failures < MaxFailures
        /\ failures' = failures + (IF how = "written" THEN 0 ELSE 1)
        /\ held' = [right \in Rights |-> IF right \in done THEN out(right) ELSE held[right]]
        /\ kept' = IF how = "no record" THEN kept ELSE held'
        /\ file' = [right \in Rights |-> IF right \in done /\ how # "no file" THEN Live(held'[right]) ELSE file[right]]
        /\ due' = [right \in Rights |->
            IF right \notin done THEN due[right] ELSE IF how = "no record" THEN held'[right] ELSE meant[right]]

\* One already there that lasts longer stays as it is.
Click(kind) ==
    LET card == cards[kind]
        end == CASE Flaw = "EndAtTheClick" -> now + (CHOOSE life \in Lives : \A other \in Lives : life >= other)
                 [] Flaw = "RuleWithoutEnd" -> Forever
                 [] OTHER -> card.end
        ticked == Together(card.ticks)
        given == IF Flaw = "UntickedGiven" THEN card.lines ELSE ticked
        before(right) == IF Counts(right) THEN held[right] ELSE 0
        after == [right \in Rights |->
            IF right \notin given THEN held[right] ELSE IF Flaw = "LastOneWins" THEN end ELSE Max(before(right), end)]
        meant == [right \in Rights |->
            IF right \notin ticked THEN due[right] ELSE Max(IF Counts(right) THEN due[right] ELSE 0, card.end)]
        changed == {right \in given : after[right] # before(right)}
        there(right, ended) == IF Counts(right) \/ (Ended(held[right]) /\ ended) THEN held[right] ELSE 0
    IN  /\ app = "up" /\ IsOpen(kind) /\ given # {}
        /\ \E how \in Hows :
            /\ Write(after, changed, how, meant)
            \* Not written, the card stays, to try again.
            /\ IF Done(after, changed, how) = changed
               THEN /\ cards' = [cards EXCEPT ![kind] = NoCard]
                    /\ undo' = [right \in Rights |-> IF right \in changed THEN there(right, Flaw # "UndoForgetsTheEnd") ELSE Nothing]
                    /\ was' = [right \in Rights |-> IF right \in changed THEN there(right, TRUE) ELSE Nothing]
                    /\ since' = IF "start" \in given THEN Len(words) ELSE since
                    /\ nights' = IF "start" \in given /\ kind = "night" THEN nights \cup {card.end} ELSE nights
                    /\ by' = IF "start" \in changed THEN kind ELSE by
                    /\ byBefore' = by
               ELSE UNCHANGED <<cards, back, since, gave>>
            /\ bad' = IF "skip" \in Done(after, changed, how) /\ ~(file'["start"] /\ Live(held'["start"]))
                      THEN bad \cup {"alone"} ELSE bad
        /\ UNCHANGED <<now, app, queue, words, notNow, putOff, typed, turns, quits, writes>>

\* A switch in Space Settings, or a setup card's tick while it is off.
SwitchOn(right) ==
    /\ app = "up" /\ turns < MaxTurns /\ ~Counts(right)
    /\ turns' = turns + 1
    /\ held' = [held EXCEPT ![right] = Forever] /\ kept' = held' /\ file' = [file EXCEPT ![right] = TRUE]
    /\ due' = [due EXCEPT ![right] = Forever]
    /\ undo' = [undo EXCEPT ![right] = Nothing] /\ was' = [was EXCEPT ![right] = Nothing]
    /\ UNCHANGED <<now, app, cards, queue, offer, gave, bad, typed, failures, quits, writes>>

\* Off, by the user, or by an agent's call, which leaves an Undo.
SwitchOff(right) ==
    LET to == [held EXCEPT ![right] = 0]
    IN  /\ app = "up" /\ turns < MaxTurns /\ Counts(right)
        /\ turns' = turns + 1
        /\ IF Flaw = "OffOnceWritten"
           THEN UNCHANGED <<record, failures>> /\ due' = [due EXCEPT ![right] = 0]
           ELSE \E how \in Hows : Write(to, {right}, how, [due EXCEPT ![right] = 0])
        /\ undo' \in {[undo EXCEPT ![right] = Nothing], [Each(Nothing) EXCEPT ![right] = held[right]]}
        /\ was' = undo' /\ byBefore' = by
        /\ UNCHANGED <<now, app, cards, queue, offer, nights, by, bad, typed, quits, writes>>

\* As it was before, the end included, of one that was over too.
Undo ==
    LET put == {right \in Rights : undo[right] # Nothing}
        to == [right \in Rights |->
            CASE right \notin put -> held[right]
              [] Flaw = "UndoWithoutItsEnd" /\ undo[right] # 0 -> Forever
              [] Flaw = "UndoOneEndForBoth" /\ "start" \in put /\ undo[right] # 0 -> undo["start"]
              [] OTHER -> undo[right]]
        meant == [right \in Rights |-> IF right \in put THEN was[right] ELSE due[right]]
    IN  /\ app = "up" /\ put # {}
        /\ \E how \in Hows :
            /\ Write(to, put, how, meant)
            /\ IF Done(to, put, how) = put THEN undo' = Each(Nothing) /\ was' = undo' ELSE UNCHANGED back
            /\ bad' = IF how = "written" /\ \E right \in put : held'[right] # was[right] THEN bad \cup {"not as before"} ELSE bad
            /\ by' = IF "start" \in Done(to, put, how) THEN byBefore ELSE by
        /\ UNCHANGED <<now, app, cards, queue, offer, nights, byBefore, typed, turns, quits, writes>>

\* Another switch of the space, or its Defaults tab saved whole: what the file
\* no longer has isn't given any more.
SaveOther ==
    /\ app = "up"
    /\ held' = [right \in Rights |->
        IF Counts(right) THEN (IF Flaw = "SavedWithoutItsEnd" THEN Forever ELSE held[right]) ELSE IF Ended(held[right]) THEN held[right] ELSE 0]
    /\ kept' = held'
    /\ due' = [right \in Rights |-> IF Counts(right) \/ Ended(due[right]) THEN due[right] ELSE 0]
    /\ UNCHANGED <<now, file, app, cards, back, queue, offer, gave, bad, bounds>>

\* Tried again while Nirux runs.
WriteAgain ==
    /\ app = "up" /\ kept # held
    /\ kept' = held
    /\ UNCHANGED <<now, file, held, app, cards, back, queue, offer, gave, due, bad, bounds>>

\* At its end, at a launch or a wake past it: off in the file too. The record
\* keeps it, to say that it ended.
Over == {right \in Rights : file[right] /\ Ended(held[right])}
TakeOut ==
    /\ app = "up" /\ Over # {}
    /\ file' = [right \in Rights |-> file[right] /\ right \notin Over]
    /\ UNCHANGED <<now, kept, held, app, cards, back, queue, offer, gave, due, bad, bounds>>

\* Something else writes the file, or puts an older one back.
WriteElsewhere(right) ==
    /\ writes < MaxWrites /\ writes' = writes + 1
    /\ file' = [file EXCEPT ![right] = ~@]
    /\ UNCHANGED <<now, kept, held, app, cards, back, queue, offer, gave, due, bad, typed, turns, failures, quits>>

\* The card of the words comes back at the next launch, as it was asked; the
\* offer brings the other one back.
Quit ==
    /\ app = "up" /\ quits < MaxQuits /\ quits' = quits + 1
    /\ app' = "down"
    /\ held' = Each(0) /\ undo' = Each(Nothing) /\ was' = undo'
    /\ cards' = [always |-> NoCard, night |-> IF IsOpen("night") THEN [cards["night"] EXCEPT !.ticks = {"start"}] ELSE NoCard]
    /\ queued' = [pr \in Prs |-> 0] /\ current' = {} /\ unticked' = IF Flaw = "TicksForgotten" THEN {} ELSE unticked
    /\ UNCHANGED <<now, file, kept, waits, leftOut, refused, merged, offer, gave, due, bad, typed, turns, failures, writes>>

\* An older Nirux ran meanwhile, and wrote the record as it reads it.
Older ==
    /\ app = "down" /\ \E right \in Rights : kept[right] \notin {0, Forever}
    /\ kept' = [right \in Rights |->
        IF kept[right] \in {0, Forever} THEN kept[right] ELSE IF Flaw = "OlderKeepsIt" THEN Forever ELSE 0]
    /\ due' = [right \in Rights |-> IF kept'[right] = 0 THEN 0 ELSE due[right]]
    /\ UNCHANGED <<now, file, held, app, cards, back, queue, offer, gave, bad, bounds>>

\* What the file lost meanwhile isn't given any more; one that ended stays known.
Launch ==
    /\ app = "down"
    /\ app' = "up"
    /\ held' = [right \in Rights |->
        CASE Flaw = "TrustedAgain" /\ file[right] /\ kept[right] = 0 -> Forever
          [] Flaw = "EndForgotten" /\ Ended(kept[right]) -> 0
          [] OTHER -> IF file[right] \/ Ended(kept[right]) THEN kept[right] ELSE 0]
    /\ kept' = held'
    /\ due' = [right \in Rights |-> IF file[right] \/ Ended(due[right]) THEN due[right] ELSE 0]
    /\ UNCHANGED <<now, file, cards, back, queue, offer, gave, bad, bounds>>

----------------------------------------------------------------------------
\* What waits for the user, and a merge on the rights (Gate.tla has the queue whole)

Needs(pr) == CASE pr = "clean" -> {"start"} [] pr = "unread" -> {"start", "skip"} [] OTHER -> {"the user"}
Covers(pr) == Needs(pr) \subseteq {right \in Rights : Counts(right)}

Enter(pr) ==
    /\ queued' = [queued EXCEPT ![pr] = IF @ = 0 THEN 1 ELSE IF Flaw = "QueuedAgain" THEN 2 ELSE @]
    /\ current' = current \cup {pr}

\* An agent asks for it, again if it likes: what the queue has already is under
\* way, and what no right covers, or the user refused or unticked, is theirs to
\* answer.
Ask(pr) ==
    /\ app = "up" /\ merged[pr] = 0 /\ (pr \notin waits \/ pr \in unticked)
    /\ IF Covers(pr) /\ pr \notin refused /\ (pr \notin unticked \/ Flaw = "AskedPastTheTick")
       THEN /\ Enter(pr) /\ waits' = waits \ {pr} /\ unticked' = unticked \ {pr} /\ leftOut' = leftOut \ {pr}
            /\ bad' = IF pr \in leftOut THEN bad \cup {"refused"} ELSE bad
       ELSE queued[pr] = 0 /\ waits' = waits \cup {pr} /\ UNCHANGED <<unticked, leftOut, queued, current, bad>>
    /\ UNCHANGED <<now, record, app, cards, back, refused, merged, offer, gave, due, bounds>>

Untick(pr) ==
    /\ app = "up" /\ pr \in waits
    /\ unticked' = IF pr \in unticked THEN unticked \ {pr} ELSE unticked \cup {pr}
    /\ leftOut' = IF pr \in unticked THEN leftOut \ {pr} ELSE leftOut \cup {pr}
    /\ UNCHANGED <<now, record, app, cards, back, waits, queued, current, refused, merged, offer, gave, due, bad, bounds>>

\* On the card, or in words to its agent.
Refuse(pr) ==
    /\ app = "up" /\ pr \notin refused /\ (pr \in waits \/ queued[pr] > 0)
    /\ refused' = refused \cup {pr} /\ waits' = waits \ {pr} /\ unticked' = unticked \ {pr} /\ leftOut' = leftOut \ {pr}
    /\ UNCHANGED <<now, record, app, cards, back, queued, current, merged, offer, gave, due, bad, bounds>>

\* The rights cover what waits: the queue gets it. An unticked one stays, the
\* user's to answer.
GoesByRight(pr) ==
    /\ app = "up" /\ pr \in waits /\ pr \notin refused /\ Flaw # "CardsStay"
    /\ pr \notin unticked \/ Flaw = "TicksIgnored"
    /\ Covers(pr) \/ (Flaw = "WholeCardGoes" /\ Counts("start"))
Follow(pr) ==
    /\ GoesByRight(pr)
    /\ waits' = waits \ {pr} /\ unticked' = unticked \ {pr} /\ leftOut' = leftOut \ {pr}
    /\ IF Flaw = "LeftToTheAgent" THEN UNCHANGED <<queued, current>> ELSE Enter(pr)
    /\ bad' = bad \cup (IF Covers(pr) THEN {} ELSE {"not covered"})
                  \cup (IF pr \in leftOut THEN {"refused"} ELSE {})
                  \cup (IF queued'[pr] = 0 THEN {"lost"} ELSE {})
    /\ UNCHANGED <<now, record, app, cards, back, refused, merged, offer, gave, due, bounds>>

\* The gate, at the merge itself: it goes, or the queue leaves it.
Merge(pr) ==
    LET passes == (Covers(pr) \/ (Flaw = "ReadAtTheStart" /\ pr \in current)) /\ (pr \notin refused \/ Flaw = "RuleOverANo")
        needs == Needs(pr) \cap Rights
    IN  /\ app = "up" /\ queued[pr] > 0
        /\ queued' = [queued EXCEPT ![pr] = @ - 1] /\ current' = IF queued[pr] = 1 THEN current \ {pr} ELSE current
        /\ merged' = [merged EXCEPT ![pr] = @ + (IF passes THEN 1 ELSE 0)]
        /\ bad' = bad \cup (IF passes /\ \E right \in needs : Ended(due[right]) THEN {"past its end"} ELSE {})
                      \cup (IF passes /\ \E right \in needs : due[right] = 0 THEN {"turned off"} ELSE {})
                      \cup (IF passes /\ pr \in refused THEN {"refused"} ELSE {})
        /\ UNCHANGED <<now, record, app, cards, back, waits, unticked, leftOut, refused, offer, gave, due, bounds>>

Advance ==
    /\ now < MaxNow
    /\ \A pr \in Prs : ~GoesByRight(pr)
    /\ now' = now + 1
    /\ cards' = [kind \in Kinds |-> IF cards[kind].end > now + 1 THEN cards[kind] ELSE NoCard]
    /\ bad' = IF app = "up" /\ \E pr \in waits \ (refused \cup unticked) : Covers(pr) THEN bad \cup {"still waits"} ELSE bad
    /\ UNCHANGED <<record, app, back, queue, offer, gave, due, bounds>>

End == now = MaxNow /\ UNCHANGED vars

Next ==
    \/ \E what \in {"needless", "needed", "no"} : Say(what)
    \/ \E life \in Lives : Open(life)
    \/ \E life \in Nights : Type(life)
    \/ \E kind \in Kinds : NotNow(kind) \/ Click(kind) \/ \E right \in Rights : Tick(kind, right)
    \/ \E right \in Rights : SwitchOn(right) \/ SwitchOff(right) \/ WriteElsewhere(right)
    \/ Undo \/ SaveOther \/ WriteAgain \/ TakeOut
    \/ Advance \/ Quit \/ Older \/ Launch
    \/ \E pr \in Prs : Ask(pr) \/ Untick(pr) \/ Refuse(pr) \/ Follow(pr) \/ Merge(pr)
    \/ End

Spec == Init /\ [][Next]_vars /\ WF_vars(TakeOut) /\ WF_vars(Launch)

----------------------------------------------------------------------------

Card == [end : Ends, lines : SUBSET Rights, ticks : SUBSET Rights]
TypeOK ==
    /\ now \in 1..MaxNow /\ file \in [Rights -> BOOLEAN]
    /\ kept \in [Rights -> Ends] /\ held \in [Rights -> Ends] /\ due \in [Rights -> Ends]
    /\ undo \in [Rights -> Ends \cup {Nothing}] /\ was \in [Rights -> Ends \cup {Nothing}]
    /\ cards \in [Kinds -> Card] /\ \A kind \in Kinds : cards[kind].ticks \subseteq cards[kind].lines
    /\ app \in {"up", "down"} /\ waits \subseteq Prs /\ unticked \subseteq waits /\ leftOut \subseteq waits /\ current \subseteq Prs /\ refused \subseteq Prs
    /\ queued \in [Prs -> 0..2] /\ merged \in [Prs -> 0..2]
    /\ since \in 0..MaxWords /\ notNow \in 0..MaxNow /\ putOff \in 0..MaxNow /\ nights \subseteq Ends
    /\ by \in Kinds \cup {"none"} /\ byBefore \in Kinds \cup {"none"}

\* 1. No merge goes through on a right past its end, queued before it or not.
NothingPastItsEnd == "past its end" \notin bad
\* 2. One with an end never becomes one without, but by the user's own switch.
EndStays == app = "up" => \A right \in Rights : Counts(right) /\ held[right] = Forever => due[right] = Forever
\* 3. A rule never shortens a right that lasts longer.
NeverShorter == app = "up" => \A right \in Rights : file[right] /\ Live(due[right]) => held[right] >= due[right]
\* 4. The offer and the words give nothing, and the click gives what its card
\* said, line by line.
AsTheCardSaid == app = "up" => \A right \in Rights : Counts(right) => held[right] <= due[right]
NotAlone == "alone" \notin bad
\* 5. Turned off or undone, it counts no more, written or not.
OffAtOnce == app = "up" => \A right \in Rights : Counts(right) => due[right] # 0
OffStopsTheQueue == "turned off" \notin bad
\* 6. Offered only once earned, always then, and not while a Not Now to it holds.
OfferIsEarned == app = "up" /\ Offered => Earned
OfferShows == app = "up" /\ Earned /\ ~HoldsOff /\ ~Counts("start") /\ ~AnyCard => Offered
NotNowHolds == app = "up" /\ Offered => ~HoldsOff
\* 7. The user's no to a pull request wins over it.
NoWins == "refused" \notin bad
\* 8. The words open the card, or the right is on for as long; one card shows.
WordsAreHeard == "unheard" \notin bad
OneCard == ~(IsOpen("always") /\ IsOpen("night"))
\* 9. What the rights cover doesn't wait for the user, once, and what they don't
\* keeps its card.
NoneStillWaits == "still waits" \notin bad
NoneIsLost == "lost" \notin bad
OthersKeepTheirCard == "not covered" \notin bad
MergedOnce == \A pr \in Prs : merged[pr] <= 1
\* 10. An Undo puts back what was there, the end of a rule that was over too.
AsBefore == "not as before" \notin bad
\* What ended is known to have ended, for as long as the file has it.
EndIsKnown == app = "up" => \A right \in Rights : file[right] /\ Ended(due[right]) => Ended(held[right])

\* The file doesn't keep it for good.
LeavesTheFile == (app = "up" /\ Over # {}) ~> (Over = {})
=============================================================================
