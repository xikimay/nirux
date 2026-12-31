-------------------------------- MODULE Gate --------------------------------
\* The gate before a merge: the one step between Nirux's merge queue and
\* GitHub. (Its Models: lines are Agreements.tla's.)
\*
\* Two pull requests of one repository, that one agent wants merged. A queue
\* takes them on a pass each: a yes of the user's (the card, the sheet's Start,
\* Resume, words), or a right that counts, the space letting the agent queue
\* without asking. They ride together and merge in one call. Just before it, in
\* one step, the gate finds each one's pass, sees that it holds, marks a yes
\* used and writes the intents: then only is GitHub asked.
\*
\* A yes holds for its version until the user's no, and serves one merge. A
\* right holds while it counts, and for no pull request whose last word from
\* the user is a no, at whatever version they said it: a push doesn't lift a
\* no, nor does the agent. Only a yes does.
\*
\* What doesn't hold: one the user refused leaves, and the others go on; a right
\* turned off stops the queue, which a Resume of the user's takes up again.
\*
\* A quit forgets the yeses and the passes. The noes, the intents and what the
\* queue had are on disk: whoever resumes it states each pass again.
\*
\* Assumed: a yes said for one version is over once it is pushed to, the
\* queue's own updates aside (Receipts.tla). Not modeled: two rights (the
\* Lead's and the tasks': each has its own queue calls), a no's end after 90
\* days, the card and what a quit leaves of it (Asks.tla), a yes typed or
\* undone midway (Receipts.tla), a merge made without the queue.
EXTENDS Naturals

CONSTANTS
    MaxPushes,
    MaxWords,    \* what the user says or clicks
    MaxTurns,    \* of the space's right, on or off
    MaxFailures, \* calls GitHub refuses, or gives no clear answer to
    MaxQuits,
    Flaw         \* "none", or the one mistake a _Buggy config makes

PRs == {1, 2}
Heads == 1..(2 * MaxPushes + 1)
Unsaid == [head |-> 0, stage |-> "none"]

VARIABLES
    head,     \* the version of each on GitHub
    merged,
    right,    \* it counts now
    yes,      \* in memory: its version, "standing", "lent" to a queue or "used"
    no,       \* on disk: the version the user refused, 0 for none
    card,     \* the user is asked
    queue,    \* "idle", "running" or "stopped", to resume
    pass,     \* "out" of the queue, or what it rides on: "yes", "right", "unsaid" since a quit
    call,     \* those GitHub is asked to merge, in one call
    looked,   \* TwoSteps: the gate saw that all pass, and didn't ask GitHub yet
    intents,  \* on disk: those Nirux wrote it asks GitHub for
    word,     \* the user's last word on each, for this version if it is a yes
    spent,    \* that yes served a call GitHub didn't refuse
    pushed,   \* since that word
    counted,  \* the right counted when the queue took it
    bad,      \* what went wrong, by name
    words, turns, failures, quits

ghosts == <<word, spent, pushed, counted, bad>>
bounds == <<words, turns, failures, quits>>
vars == <<head, merged, right, yes, no, card, queue, pass, call, looked, intents, ghosts, bounds>>

Init ==
    /\ head = [p \in PRs |-> 1]
    /\ merged = {}
    /\ right \in BOOLEAN
    /\ yes = [p \in PRs |-> Unsaid]
    /\ no = [p \in PRs |-> 0]
    /\ card = {}
    /\ queue = "idle"
    /\ pass = [p \in PRs |-> "out"]
    /\ call = {}
    /\ looked = FALSE
    /\ intents = {}
    /\ word = [p \in PRs |-> "none"]
    /\ spent = [p \in PRs |-> FALSE]
    /\ pushed = [p \in PRs |-> FALSE]
    /\ counted = [p \in PRs |-> FALSE]
    /\ bad = {}
    /\ words = 0 /\ turns = 0 /\ failures = 0 /\ quits = 0

Open == PRs \ merged
Riders == {p \in PRs : pass[p] # "out"}
Asked == call # {}

----------------------------------------------------------------------------
\* What the code knows

YesHolds(p) == yes[p].stage \in {"standing", "lent"} /\ yes[p].head = head[p]

Refused(p) ==
    CASE Flaw = "RightOverNo" -> FALSE
      [] Flaw = "NoOfOneVersion" -> no[p] = head[p]
      [] OTHER -> no[p] # 0

RightHolds(p) ==
    /\ pass[p] = "right"
    /\ right \/ Flaw = "RightOnceGiven"
    /\ ~Refused(p)

Passes(p) == YesHolds(p) \/ RightHolds(p) \/ Flaw = "Unchecked"

\* Taken into the queue on this pass. The yes to a version that isn't its own
\* any more is over.
Lent(ps) == [p \in PRs |-> IF p \in ps /\ YesHolds(p) THEN [yes[p] EXCEPT !.stage = "lent"] ELSE yes[p]]

----------------------------------------------------------------------------
\* The user

\* A yes is noted before the queue has it, and lifts the no.
Agreed(ps, stage) ==
    /\ yes' = [p \in PRs |-> IF p \in ps THEN [head |-> head[p], stage |-> stage] ELSE yes[p]]
    /\ no' = [p \in PRs |-> IF p \in ps THEN 0 ELSE no[p]]
Said(ps, what) ==
    /\ word' = [p \in PRs |-> IF p \in ps THEN what ELSE word[p]]
    /\ spent' = [p \in PRs |-> spent[p] /\ p \notin ps]
    /\ pushed' = [p \in PRs |-> pushed[p] /\ p \notin ps]
    /\ words' = words + 1

SayYes(p) ==
    /\ words < MaxWords /\ p \in card
    /\ Agreed({p}, "standing") /\ Said({p}, "yes")
    /\ card' = card \ {p}
    /\ UNCHANGED <<head, merged, right, queue, pass, call, looked, intents, counted, bad, turns, failures, quits>>

\* Not Now, an Undo, "don't merge" said of one or of all that is open: what
\* rides leaves at the gate, or before it.
SayNo(ps) ==
    /\ words < MaxWords /\ ps # {} /\ ps \subseteq Open \ call
    /\ yes' = [p \in PRs |-> IF p \in ps THEN Unsaid ELSE yes[p]]
    /\ no' = [p \in PRs |-> IF p \in ps THEN head[p] ELSE no[p]]
    /\ Said(ps, "no")
    /\ card' = card \ ps
    /\ UNCHANGED <<head, merged, right, queue, pass, call, looked, intents, counted, bad, turns, failures, quits>>

\* The sheet's Start.
Start(ps) ==
    /\ words < MaxWords /\ ps # {} /\ ps \subseteq Open /\ queue # "running"
    /\ IF Flaw = "StartNotNoted" THEN UNCHANGED yes /\ no' = [p \in PRs |-> IF p \in ps THEN 0 ELSE no[p]] ELSE Agreed(ps, "lent")
    /\ Said(ps, "yes")
    /\ card' = card \ ps
    /\ queue' = "running"
    /\ pass' = [p \in PRs |-> IF p \in ps THEN "yes" ELSE "out"]
    /\ UNCHANGED <<head, merged, right, call, looked, intents, counted, bad, turns, failures, quits>>

\* A yes to what the stopped queue still has: one refused since isn't part of it.
Resumed == {p \in Riders : ~Refused(p)}
Resume ==
    /\ words < MaxWords /\ queue = "stopped" /\ Resumed # {}
    /\ IF Flaw = "ResumeNotNoted" THEN UNCHANGED <<yes, no>> ELSE Agreed(Resumed, "lent")
    /\ Said(Resumed, "yes")
    /\ card' = card \ Resumed
    /\ queue' = "running"
    /\ pass' = [p \in PRs |-> IF p \in Resumed THEN "yes" ELSE "out"]
    /\ UNCHANGED <<head, merged, right, call, looked, intents, counted, bad, turns, failures, quits>>

\* Stop, pressed or typed: no yes stands, and no pull request is refused.
Stop ==
    /\ words < MaxWords /\ queue = "running" /\ ~Asked
    /\ yes' = [p \in PRs |-> Unsaid]
    /\ word' = [p \in PRs |-> IF word[p] = "yes" THEN "none" ELSE word[p]]
    /\ words' = words + 1
    /\ queue' = "stopped" /\ looked' = FALSE
    /\ UNCHANGED <<head, merged, right, no, card, pass, call, intents, spent, pushed, counted, bad, turns, failures, quits>>

Turn ==
    /\ turns < MaxTurns
    /\ right' = ~right /\ turns' = turns + 1
    /\ UNCHANGED <<head, merged, yes, no, card, queue, pass, call, looked, intents, ghosts, words, failures, quits>>

----------------------------------------------------------------------------
\* The agent

\* A version of its own: it leaves the queue.
Push(p) ==
    /\ p \in Open \ call /\ head[p] <= MaxPushes
    /\ head' = [head EXCEPT ![p] = @ + 1]
    /\ yes' = [yes EXCEPT ![p] = Unsaid]
    /\ pass' = [pass EXCEPT ![p] = "out"]
    /\ queue' = IF Riders \subseteq {p} THEN "idle" ELSE queue
    /\ word' = [word EXCEPT ![p] = IF @ = "yes" THEN "none" ELSE @]
    /\ pushed' = [pushed EXCEPT ![p] = TRUE]
    /\ UNCHANGED <<merged, right, no, card, call, looked, intents, spent, counted, bad, bounds>>

\* queue_merge: those with a pass leave, the others are asked about on a card,
\* one the user refused once its version is another, or with ask_again.
Goes(p) == YesHolds(p) \/ (right /\ ~Refused(p))
Queue(ps) ==
    LET wanted == IF queue = "running" THEN ps \ Riders ELSE ps
        going == IF Flaw = "RefusedHoldsAll" /\ \E p \in wanted : ~Goes(p) THEN {} ELSE {p \in wanted : Goes(p)}
        asked == (IF Flaw = "AsksUnderARight" THEN {p \in wanted : ~YesHolds(p)} ELSE wanted \ going) \ card
    IN  /\ ps # {} /\ ps \subseteq Open /\ ~Asked
        /\ going \cup asked # {}
        /\ yes' = Lent(going)
        /\ pass' = [p \in PRs |->
            IF p \in going THEN (IF YesHolds(p) THEN "yes" ELSE "right")
            ELSE IF going # {} /\ queue # "running" THEN "out" ELSE pass[p]]
        /\ counted' = [p \in PRs |-> IF p \in going THEN right ELSE counted[p]]
        /\ queue' = IF going = {} THEN queue ELSE "running"
        /\ looked' = (looked /\ going = {})
        /\ card' = (card \cup asked) \ going
        /\ no' = [p \in PRs |-> IF Flaw = "AgentLiftsNo" /\ p \in asked THEN 0 ELSE no[p]]
        /\ bad' = bad \cup (IF \E p \in asked : right /\ word[p] # "no" THEN {"needless card"} ELSE {})
                      \cup (IF right /\ (\E p \in wanted : word[p] = "no") /\ (\E p \in wanted \ going : word[p] # "no")
                            THEN {"held by another"} ELSE {})
        /\ UNCHANGED <<head, merged, right, call, intents, word, spent, pushed, bounds>>

\* The same call takes a stopped queue up again, under the right.
AgentResumes ==
    /\ queue = "stopped" /\ right /\ Resumed # {}
    /\ queue' = "running"
    /\ yes' = Lent(Resumed)
    /\ pass' = [p \in PRs |-> IF p \notin Resumed THEN "out" ELSE IF YesHolds(p) THEN "yes" ELSE "right"]
    /\ counted' = [p \in PRs |-> IF p \in Resumed THEN TRUE ELSE counted[p]]
    /\ card' = card \ Resumed
    /\ UNCHANGED <<head, merged, right, no, call, looked, intents, word, spent, pushed, bad, bounds>>

----------------------------------------------------------------------------
\* The gate, and GitHub

\* What is wrong with asking GitHub for these, as the user has it now.
Wrongs(ps) ==
    {w \in {"no pass", "refused", "refused before a push", "right off", "spent yes"} :
        \E p \in ps :
            LET agreed == word[p] = "yes"
            IN  CASE w = "no pass" -> ~agreed /\ ~right
                  [] w = "refused" -> word[p] = "no" /\ ~pushed[p]
                  [] w = "refused before a push" -> word[p] = "no" /\ pushed[p]
                  [] w = "right off" -> ~agreed /\ ~right /\ word[p] # "no" /\ counted[p]
                  [] w = "spent yes" -> agreed /\ spent[p] /\ ~right}

Send(ps) ==
    /\ call' = ps
    /\ yes' = [p \in PRs |->
        IF p \in ps /\ YesHolds(p) /\ Flaw # "YesNotUsed" THEN [yes[p] EXCEPT !.stage = "used"] ELSE yes[p]]
    /\ spent' = [p \in PRs |-> spent[p] \/ (p \in ps /\ YesHolds(p))]
    /\ intents' = IF Flaw = "IntentAfter" THEN intents ELSE intents \cup ps

AllPass ==
    /\ queue = "running" /\ ~Asked /\ Riders # {} /\ ~looked
    /\ \A p \in Riders : Passes(p)
    /\ IF Flaw = "TwoSteps"
       THEN looked' = TRUE /\ UNCHANGED <<call, yes, spent, intents, bad>>
       ELSE /\ Send(Riders) /\ bad' = bad \cup Wrongs(Riders)
            /\ UNCHANGED looked
    /\ UNCHANGED <<head, merged, right, no, card, queue, pass, word, pushed, counted, bounds>>

\* TwoSteps: asked on what the gate saw a moment ago.
SendLater ==
    /\ looked /\ queue = "running" /\ Riders # {}
    /\ Send(Riders)
    /\ bad' = bad \cup (IF \A p \in Riders : Passes(p) THEN {} ELSE {"changed since the look"})
    /\ looked' = FALSE
    /\ UNCHANGED <<head, merged, right, no, card, queue, pass, word, pushed, counted, bounds>>

\* Nothing is sent. The refused leave; a right that counts no more stops the
\* queue, which keeps the others to resume.
SomeDoNot ==
    LET stay == {p \in Riders : Passes(p)}
        off == {p \in Riders \ stay : ~Refused(p)}
    IN  /\ queue = "running" /\ ~Asked /\ ~looked /\ Riders # stay
        /\ pass' = [p \in PRs |-> IF p \in stay \cup off THEN pass[p] ELSE "out"]
        /\ queue' = IF off # {} THEN "stopped" ELSE IF stay = {} THEN "idle" ELSE "running"
        /\ yes' = [p \in PRs |-> IF off # {} /\ yes[p].stage = "lent" THEN [yes[p] EXCEPT !.stage = "standing"] ELSE yes[p]]
        /\ bad' = bad \cup (IF \E p \in Riders \ stay : word[p] = "yes" /\ ~spent[p] THEN {"the user's own turned away"} ELSE {})
        /\ UNCHANGED <<head, merged, right, no, card, call, looked, intents, word, spent, pushed, counted, bounds>>

Over(ps) ==
    /\ pass' = [p \in PRs |-> IF p \in ps THEN "out" ELSE pass[p]]
    /\ queue' = "idle"
    /\ call' = {}
    /\ intents' = intents \cup ps

Merged ==
    /\ Asked
    /\ merged' = merged \cup call /\ card' = card \ call
    /\ Over(call)
    /\ UNCHANGED <<head, right, yes, no, looked, ghosts, bounds>>

\* GitHub says no: the yes stands again.
RefusedByGitHub ==
    /\ Asked /\ failures < MaxFailures
    /\ yes' = [p \in PRs |->
        IF p \in call /\ yes[p].stage = "used" /\ Flaw # "RefusalKeepsTheYes" THEN [yes[p] EXCEPT !.stage = "standing"] ELSE yes[p]]
    /\ spent' = [p \in PRs |-> spent[p] /\ p \notin call]
    /\ bad' = bad \cup (IF \E p \in call : word[p] = "yes" /\ pass[p] = "yes" /\ yes'[p].stage = "used" THEN {"a refusal took the yes"} ELSE {})
    /\ Over(call)
    /\ failures' = failures + 1
    /\ UNCHANGED <<head, merged, right, no, card, looked, word, pushed, counted, words, turns, quits>>

\* No clear answer, and it didn't merge.
Unclear ==
    /\ Asked /\ failures < MaxFailures
    /\ Over(call)
    /\ failures' = failures + 1
    /\ UNCHANGED <<head, merged, right, yes, no, card, looked, ghosts, words, turns, quits>>

\* What was asked goes on without Nirux.
Quit ==
    /\ quits < MaxQuits
    /\ yes' = [p \in PRs |-> Unsaid]
    /\ looked' = FALSE
    /\ merged' \in {merged, merged \cup call}
    /\ call' = {}
    /\ pass' = [p \in PRs |-> IF pass[p] = "out" \/ p \in call THEN "out" ELSE "unsaid"]
    /\ queue' = IF queue = "running" /\ Asked THEN "idle" ELSE IF Riders # {} THEN "stopped" ELSE queue
    /\ card' = card \ merged'
    /\ word' = [p \in PRs |-> IF word[p] = "yes" THEN "none" ELSE word[p]]
    /\ quits' = quits + 1
    /\ UNCHANGED <<head, right, no, intents, spent, pushed, counted, bad, words, turns, failures>>

\* All merged, or a card waits for a user who says no more.
Done == (merged = PRs \/ words = MaxWords) /\ UNCHANGED vars

----------------------------------------------------------------------------

Next ==
    \/ \E p \in PRs : SayYes(p) \/ Push(p)
    \/ \E ps \in SUBSET PRs : SayNo(ps) \/ Start(ps) \/ Queue(ps)
    \/ Resume \/ Stop \/ Turn \/ AgentResumes
    \/ AllPass \/ SendLater \/ SomeDoNot \/ Merged \/ RefusedByGitHub \/ Unclear \/ Quit \/ Done

Fairness ==
    /\ WF_vars(AllPass) /\ WF_vars(SomeDoNot) /\ WF_vars(Merged)
    /\ SF_vars(\E ps \in SUBSET PRs : ps = Open /\ Queue(ps))
    /\ SF_vars(AgentResumes)

Spec == Init /\ [][Next]_vars /\ Fairness

----------------------------------------------------------------------------

TypeOK ==
    /\ head \in [PRs -> Heads] /\ merged \subseteq PRs /\ right \in BOOLEAN
    /\ yes \in [PRs -> [head : {0} \cup Heads, stage : {"none", "standing", "lent", "used"}]]
    /\ no \in [PRs -> {0} \cup Heads] /\ card \subseteq PRs
    /\ queue \in {"idle", "running", "stopped"}
    /\ pass \in [PRs -> {"out", "yes", "right", "unsaid"}]
    /\ call \subseteq PRs /\ looked \in BOOLEAN /\ intents \subseteq PRs

\* 1. No merge is asked of GitHub without a yes or a right that holds.
AskedOnAPass == "no pass" \notin bad
\* 2. None whose last word from the user is a no, right or not.
NoWins == "refused" \notin bad
\* 3. A push doesn't take one they refused past the gate.
PushLiftsNoNo == "refused before a push" \notin bad
\* 4. The look, the yes used and the intent are one step.
OneStep == "changed since the look" \notin bad
WrittenFirst == call \cup merged \subseteq intents
\* 5. A yes serves one merge, and one GitHub refuses gives it back.
OneYesOneMerge == "spent yes" \notin bad
RefusalGivesBack == "a refusal took the yes" \notin bad
\* 6. A right turned off lets nothing more through.
RightCounts == "right off" \notin bad
\* 7. Nothing waits that needn't.
NoNeedlessCard == "needless card" \notin bad
OthersGo == "held by another" \notin bad
UsersOwnGoes == "the user's own turned away" \notin bad

\* Under a right that stays, all that the user didn't refuse merges; without
\* one, all they agreed to.
AllMerge == \A p \in PRs : <>[](word[p] # "no" /\ (right \/ (word[p] = "yes" /\ ~spent[p]))) => <>(p \in merged)
=============================================================================
