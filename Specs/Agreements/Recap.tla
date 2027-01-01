------------------------------- MODULE Recap -------------------------------
\* "While you were away": what merged without asking while the user wasn't in
\* front of Nirux, told once they are back. (Its Models: lines are
\* Agreements.tla's.)
\*
\* Nirux writes each call to GitHub in the space's log before it makes it, with
\* the right or the yes it goes by and whether the user was away. What it hears
\* of it is a line too: merged as the queue had confirmed it, or refused. So is
\* what the user was told.
\*
\* A quit forgets all but the log, and may come before the answer. GitHub is
\* read for such a call once the user is back, late enough for its answer to be
\* settled.
\*
\* The card comes with the user after 15 minutes away, and at their first
\* return after a launch: Nirux doesn't know how long they were away before it.
\* A shorter return tells nothing and forgets nothing, since an update's own
\* relaunch may look like one. The log is read off the main thread: the user
\* may dismiss the card, or GitHub answer, before that read shows.
\*
\* Assumed: a line is on disk once written (Agreements.tla has the disk that
\* refuses one). Not modeled: several spaces, each with its own log; what waits
\* for a click, which the card reads from the asks as "Needs you" does.
EXTENDS Naturals

CONSTANTS
    MaxCalls,
    MaxReturns,
    MaxQuits,
    MaxFailures, \* calls GitHub refuses or leaves unanswered, reads it refuses
    MaxTurns,    \* of the setting, on or off
    Flaw         \* "none", or the one mistake a _Buggy config makes

PRs == {1, 2}
NoCall == [by |-> "none", away |-> FALSE]
NoRead == {0}

VARIABLES
    up, front,
    on,       \* the setting: a card when the user is back
    long,     \* this absence has lasted 15 minutes
    github,   \* "open", "asked", "merged", or "outside": by someone else, at another head
    call,     \* on disk: the last call for each that GitHub didn't refuse
    answer,   \* on disk: "none", "merged", or "not" once GitHub was read
    told,     \* on disk: the user was told of that call
    live,     \* calls whose answer this run will hear
    timed,    \* this run saw the absence last 15 minutes
    first,    \* the user hasn't been in front since the launch
    tells,    \* the card came with the user, who is still there
    card,
    due,      \* the log is to be read for the card
    read,     \* what such a read found, not on the card yet; NoRead: none
    unread,   \* GitHub refused to say
    back,     \* the user was away 15 minutes before this return
    made,     \* what was so at the last call
    seen,     \* dismissed or opened by the user, or given up with the setting
    calls, returns, quits, failures, turns

disk == <<call, answer, told>>
memory == <<live, timed, first, tells, card, due, read, unread>>
ghosts == <<back, made, seen>>
bounds == <<calls, returns, quits, failures, turns>>
vars == <<up, front, on, long, github, disk, memory, ghosts, bounds>>

Init ==
    /\ up = TRUE /\ front = TRUE /\ on = TRUE /\ long = FALSE
    /\ github = [p \in PRs |-> "open"]
    /\ call = [p \in PRs |-> NoCall]
    /\ answer = [p \in PRs |-> "none"]
    /\ told = {} /\ live = {}
    /\ timed = FALSE /\ first = FALSE /\ tells = FALSE
    /\ card = {} /\ due = FALSE /\ read = NoRead /\ unread = FALSE
    /\ back = FALSE
    /\ made = [p \in PRs |-> [by |-> "none", away |-> FALSE, on |-> FALSE]]
    /\ seen = {}
    /\ calls = 0 /\ returns = 0 /\ quits = 0 /\ failures = 0 /\ turns = 0

----------------------------------------------------------------------------
\* What the log says

Counts(p) ==
    /\ call[p].by = "right" \/ (Flaw = "AnyMerge" /\ call[p].by = "yes")
    /\ call[p].away
    /\ p \notin told
Untold == {p \in PRs : Counts(p) /\ (answer[p] = "merged" \/ Flaw = "ACallIsAMerge")}
Unanswered(p) == Counts(p) /\ answer[p] = "none" /\ p \notin live

----------------------------------------------------------------------------
\* The queue and GitHub

Call(p, by) ==
    /\ up /\ calls < MaxCalls /\ github[p] = "open" /\ p \notin live
    /\ github' = [github EXCEPT ![p] = "asked"]
    /\ call' = [call EXCEPT ![p] =
        [by |-> by,
         away |-> IF Flaw = "FirstCallCounts" /\ call[p].by # "none" THEN call[p].away
                  ELSE ~front /\ (on \/ Flaw = "NotedWhileOff")]]
    /\ answer' = [answer EXCEPT ![p] = "none"]
    /\ told' = IF Flaw = "ToldForGood" THEN told ELSE told \ {p}
    /\ live' = live \cup {p}
    /\ made' = [made EXCEPT ![p] = [by |-> by, away |-> ~front, on |-> on]]
    /\ seen' = seen \ {p}
    /\ calls' = calls + 1
    /\ UNCHANGED <<up, front, on, long, timed, first, tells, card, due, read, unread, back, returns, quits, failures, turns>>

Merges(p) ==
    /\ github[p] = "asked"
    /\ github' = [github EXCEPT ![p] = "merged"]
    /\ UNCHANGED <<up, front, on, long, disk, memory, ghosts, bounds>>

DoesNotMerge(p) ==
    /\ github[p] = "asked" /\ failures < MaxFailures
    /\ github' = [github EXCEPT ![p] = "open"]
    /\ failures' = failures + 1
    /\ UNCHANGED <<up, front, on, long, disk, memory, ghosts, calls, returns, quits, turns>>

MergesOutside(p) ==
    /\ github[p] # "merged" /\ failures < MaxFailures
    /\ github' = [github EXCEPT ![p] = "outside"]
    /\ failures' = failures + 1
    /\ UNCHANGED <<up, front, on, long, disk, memory, ghosts, calls, returns, quits, turns>>

\* The queue sees it merged, or GitHub's refusal.
Hears(p) ==
    /\ up /\ p \in live /\ github[p] \in {"open", "merged"}
    /\ live' = live \ {p}
    /\ IF github[p] = "merged"
       THEN /\ answer' = [answer EXCEPT ![p] = "merged"]
            /\ call' = IF Flaw = "AwayAtTheAnswer" THEN [call EXCEPT ![p].away = ~front] ELSE call
       ELSE /\ call' = IF Flaw = "FirstCallCounts" THEN call ELSE [call EXCEPT ![p] = NoCall]
            /\ UNCHANGED answer
    /\ due' = (due \/ (tells /\ Flaw # "ReadOnce"))
    /\ UNCHANGED <<up, front, on, long, github, told, timed, first, tells, card, read, unread, ghosts, bounds>>

\* GitHub says no, and it merged all the same: an earlier call took effect.
HearsNoYetMerged(p) ==
    /\ up /\ p \in live /\ github[p] = "merged" /\ failures < MaxFailures
    /\ live' = live \ {p}
    /\ answer' = [answer EXCEPT ![p] = "merged"]
    /\ call' = IF Flaw = "ANoIsFinal" THEN [call EXCEPT ![p] = NoCall] ELSE call
    /\ due' = (due \/ tells)
    /\ failures' = failures + 1
    /\ UNCHANGED <<up, front, on, long, github, told, timed, first, tells, card, read, unread, ghosts, calls, returns, quits, turns>>

\* No clear answer, or not what the queue confirmed: it stops, and the log has the call alone.
GivesUp(p) ==
    /\ up /\ p \in live /\ github[p] \in {"open", "outside"}
    /\ live' = live \ {p}
    /\ answer' = IF Flaw = "AnyHead" /\ github[p] = "outside" THEN [answer EXCEPT ![p] = "merged"] ELSE answer
    /\ UNCHANGED <<up, front, on, long, github, call, told, timed, first, tells, card, due, read, unread, ghosts, bounds>>

----------------------------------------------------------------------------
\* The user

Leave ==
    /\ up /\ front /\ returns < MaxReturns
    /\ front' = FALSE /\ tells' = FALSE /\ back' = FALSE
    /\ UNCHANGED <<up, on, long, github, disk, live, timed, first, card, due, read, unread, made, seen, bounds>>

FifteenMinutes ==
    /\ ~front /\ ~long
    /\ long' = TRUE /\ timed' = up
    /\ UNCHANGED <<up, front, on, github, disk, live, first, tells, card, due, read, unread, ghosts, bounds>>

\* In front, at once or from a launch: what comes with them.
InFront(isTimed, isFirst) ==
    LET isTold == on /\ (isTimed \/ (isFirst /\ Flaw # "AwaySinceTheLaunch"))
    IN  /\ front' = TRUE /\ long' = FALSE /\ timed' = FALSE /\ first' = FALSE
        /\ back' = long
        /\ tells' = isTold /\ due' = isTold /\ unread' = FALSE
        /\ told' = IF Flaw = "AShortReturnTells" /\ ~isTold THEN told \cup Untold ELSE told

Return ==
    /\ up /\ ~front /\ returns < MaxReturns
    /\ InFront(timed, first)
    /\ returns' = returns + 1
    /\ UNCHANGED <<up, on, github, call, answer, live, card, read, made, seen, calls, quits, failures, turns>>

\* By ×, or once the list that a press opens has them: what the card shows is told, by name.
Dismiss ==
    /\ up /\ front /\ card # {}
    /\ told' = CASE Flaw = "ToldInMemory" -> told
                 [] Flaw = "ToldByTime" -> told \cup {p \in PRs : call[p].by # "none"}
                 [] OTHER -> told \cup card
    /\ seen' = seen \cup card
    /\ card' = {}
    /\ IF Flaw = "StaleRead" THEN UNCHANGED <<due, read>> ELSE due' = (due \/ read # NoRead) /\ read' = NoRead
    /\ UNCHANGED <<up, front, on, long, github, call, answer, live, timed, first, tells, unread, back, made, bounds>>

\* The list a press opens can't read GitHub: the card stays.
OpensUnread ==
    /\ up /\ front /\ card # {} /\ failures < MaxFailures
    /\ failures' = failures + 1
    /\ IF Flaw = "ToldUnlisted" THEN told' = told \cup card /\ card' = {} ELSE UNCHANGED <<told, card>>
    /\ UNCHANGED <<up, front, on, long, github, call, answer, live, timed, first, tells, due, read, unread, ghosts, calls, returns, quits, turns>>

\* Turned off, all there was to tell is given up, answered or not.
TurnOff ==
    /\ up /\ front /\ on /\ turns < MaxTurns
    /\ on' = FALSE /\ turns' = turns + 1
    /\ told' = IF Flaw = "OffKeepsThem" THEN told ELSE told \cup {p \in PRs : Counts(p)}
    /\ seen' = seen \cup {p \in PRs : Counts(p)}
    /\ card' = {} /\ tells' = FALSE /\ due' = FALSE /\ read' = NoRead
    /\ UNCHANGED <<up, front, long, github, call, answer, live, timed, first, unread, back, made, calls, returns, quits, failures>>

TurnOn ==
    /\ up /\ front /\ ~on /\ turns < MaxTurns
    /\ on' = TRUE /\ turns' = turns + 1
    /\ UNCHANGED <<up, front, long, github, disk, memory, ghosts, calls, returns, quits, failures>>

\* Also a crash, or an update.
Quit ==
    /\ up /\ quits < MaxQuits
    /\ up' = FALSE /\ front' = FALSE
    /\ live' = {} /\ timed' = FALSE /\ first' = FALSE /\ tells' = FALSE
    /\ card' = {} /\ due' = FALSE /\ read' = NoRead /\ unread' = FALSE
    /\ call' = IF Flaw = "NotedInMemory" THEN [p \in PRs |-> [call[p] EXCEPT !.away = FALSE]] ELSE call
    /\ back' = FALSE
    /\ quits' = quits + 1
    /\ UNCHANGED <<on, long, github, answer, told, made, seen, calls, returns, failures, turns>>

Launch(inFront) ==
    /\ ~up /\ up' = TRUE
    /\ IF inFront THEN InFront(FALSE, TRUE)
       ELSE first' = TRUE /\ UNCHANGED <<front, long, timed, back, tells, due, unread, told>>
    /\ UNCHANGED <<on, github, call, answer, live, card, read, made, seen, bounds>>

----------------------------------------------------------------------------
\* The card

ReadLog ==
    /\ up /\ due
    /\ due' = FALSE /\ read' = Untold
    /\ UNCHANGED <<up, front, on, long, github, disk, live, timed, first, tells, card, unread, ghosts, bounds>>

Show ==
    /\ up /\ read # NoRead
    /\ card' = read /\ read' = NoRead
    /\ told' = IF Flaw = "ToldOnceShown" THEN told \cup read ELSE told
    /\ UNCHANGED <<up, front, on, long, github, call, answer, live, timed, first, tells, due, unread, ghosts, bounds>>

\* What no run will hear of: GitHub says, once it is settled.
CanLook(p) ==
    /\ up /\ tells /\ ~due /\ read = NoRead /\ ~unread /\ Unanswered(p)
    /\ github[p] # "asked" \/ Flaw = "LookedTooSoon"
    /\ Flaw # "NeverLooked"
Look(p) ==
    /\ CanLook(p)
    /\ answer' = [answer EXCEPT ![p] = IF github[p] = "merged" THEN "merged" ELSE "not"]
    /\ due' = TRUE
    /\ UNCHANGED <<up, front, on, long, github, call, told, live, timed, first, tells, card, read, unread, ghosts, bounds>>

LookFails ==
    /\ failures < MaxFailures /\ \E p \in PRs : CanLook(p)
    /\ unread' = TRUE /\ failures' = failures + 1
    /\ UNCHANGED <<up, front, on, long, github, disk, live, timed, first, tells, card, due, read, ghosts, calls, returns, quits, turns>>

Done == UNCHANGED vars

----------------------------------------------------------------------------

Next ==
    \/ \E p \in PRs, by \in {"right", "yes"} : Call(p, by)
    \/ \E p \in PRs : Merges(p) \/ DoesNotMerge(p) \/ MergesOutside(p)
    \/ \E p \in PRs : Hears(p) \/ HearsNoYetMerged(p) \/ GivesUp(p) \/ Look(p)
    \/ Leave \/ FifteenMinutes \/ Return \/ Dismiss \/ OpensUnread \/ TurnOff \/ TurnOn
    \/ Quit \/ \E inFront \in BOOLEAN : Launch(inFront)
    \/ ReadLog \/ Show \/ LookFails \/ Done

Fairness ==
    /\ WF_vars(ReadLog) /\ WF_vars(Show)
    /\ \A p \in PRs : WF_vars(Merges(p)) /\ WF_vars(Hears(p)) /\ WF_vars(GivesUp(p)) /\ WF_vars(Look(p))

Spec == Init /\ [][Next]_vars /\ Fairness

----------------------------------------------------------------------------

TypeOK ==
    /\ up \in BOOLEAN /\ front \in BOOLEAN /\ (front => up) /\ on \in BOOLEAN
    /\ long \in BOOLEAN /\ timed \in BOOLEAN /\ first \in BOOLEAN /\ tells \in BOOLEAN
    /\ github \in [PRs -> {"open", "asked", "merged", "outside"}]
    /\ call \in [PRs -> [by : {"none", "right", "yes"}, away : BOOLEAN]]
    /\ answer \in [PRs -> {"none", "merged", "not"}]
    /\ told \subseteq PRs /\ live \subseteq PRs /\ card \subseteq PRs /\ seen \subseteq PRs
    /\ due \in BOOLEAN /\ unread \in BOOLEAN /\ read \in SUBSET PRs \cup {NoRead}

Owed(p) == github[p] = "merged" /\ made[p].by = "right" /\ made[p].away /\ made[p].on

\* Nothing of Nirux's or GitHub's is under way.
Settled ==
    /\ up /\ ~due /\ read = NoRead /\ ~unread
    /\ \A p \in PRs : github[p] # "asked" /\ ~CanLook(p) /\ p \notin live

\* 1. Back after 15 minutes, the user has on the card, or was told, each merge made under a right while they were away,
\*    whatever quits, answers and returns came in between.
AllTold == Settled /\ back /\ tells => \A p \in PRs : Owed(p) => p \in card \cup seen
\*    Away that long with the setting on, they always get the card.
ComesBack == up /\ front /\ back /\ on /\ turns = 0 => tells
\* 2. Told once.
ToldOnce == card \cap seen = {}
\* 3. Never of a merge made while they were in front.
NeverInFront == \A p \in card : made[p].away
\* 4. Never of what didn't merge, or someone else merged.
OnlyMerged == \A p \in card : github[p] = "merged"
\* 5. Nor of one they said yes to.
OnlyByRight == \A p \in card : made[p].by = "right"
\* 6. Nothing piles up while the setting is off.
NothingPilesUp == \A p \in card : made[p].on
\* 7. The card is as good as settled soon after they are back.
Settles == tells ~> (Settled \/ unread \/ ~tells)
=============================================================================
