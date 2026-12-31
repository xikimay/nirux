------------------------------ MODULE Receipts ------------------------------
\* The user's yes to a merge, from the word to the call: clicked on the card,
\* or typed to an agent that asked "Shall I merge #1?"; what holds it until
\* GitHub is asked to merge; and the receipt, whose Undo takes it back.
\* Asks.tla has one card, its file and what survives a quit. Here two agents
\* share the card of one repository's queue, a pull request each.
\*
\* A yes is for versions, and all it named are one receipt. It is "answering"
\* while GitHub is read again, "standing" while nothing used it, "lent" once a
\* queue has it, "used" from the call to GitHub on. Undo is offered until
\* then: a merge asked for can't be taken back.
\*
\* A step is all that Nirux does without waiting, on its main thread. GitHub's
\* reads and calls are what others happen between: a click then an Undo, a
\* typed yes then the agent's call.
\*
\* Not modeled: ticks (a line unticked is a no to it), a yes to other terms
\* (Board Settings), a Start in the sheet (a click on what it holds), the
\* train's own steps before its merge (they are one), what an agent does with
\* gh by itself, and the merges a space's switch allows without a yes.
EXTENDS Naturals, FiniteSets

CONSTANTS
    MaxPushes,
    MaxYeses,
    MaxRequests, \* calls of queue_merge and queue_pull_request
    MaxCalls,    \* merges asked of GitHub
    Flaw         \* "none", or the one mistake a _Buggy config makes

PRs == {1, 2}
Heads == 1..(MaxPushes + 1)
Head0 == 0..(MaxPushes + 1)
Ids == 0..MaxYeses

VARIABLES
    \* GitHub
    head, merged,
    \* the agents
    question,  \* the heads on screen when an agent asked to merge them, 0: not named
    asked,     \* its agent called for it, and hasn't heard how it ended
    \* Nirux
    card,      \* the lines of the open card, 0: not on it
    waiting,   \* called for, to be asked about once it can be
    following, \* the versions of a yes whose preflight reads GitHub, 0: none
    yes,
    no,        \* the versions refused, kept
    queue,     \* the train that runs, by version
    made,      \* what its commit holds
    next,      \* the train after it
    calling,   \* its merge was asked of GitHub
    \* bounds
    yeses, requests, calls, pushes,
    \* what really happened
    agreed,    \* the version of the user's last word if it was a yes, 0: a no, or none
    undone,    \* the last word was an Undo
    bad

world == <<head, merged>>
agents == <<question, asked>>
bounds == <<yeses, requests, calls, pushes>>
truth == <<agreed, undone, bad>>
nirux == <<card, waiting, following, yes, no, queue, made, next, calling>>
vars == <<world, agents, nirux, bounds, truth>>

NoYes == [st |-> "none", head |-> 0, id |-> 0, typed |-> FALSE]
None == [p \in PRs |-> 0]
Never == [p \in PRs |-> FALSE]

TypeOK ==
    /\ head \in [PRs -> Heads] /\ merged \in [PRs -> BOOLEAN]
    /\ question \in [PRs -> Head0] /\ asked \in [PRs -> BOOLEAN]
    /\ card \in [PRs -> Head0] /\ waiting \in [PRs -> BOOLEAN] /\ following \in [PRs -> Head0]
    /\ yes \in [PRs -> [st : {"none", "answering", "standing", "lent", "used"}, head : Head0, id : Ids, typed : BOOLEAN]]
    /\ no \in [PRs -> SUBSET Heads]
    /\ queue \in [PRs -> Head0] /\ made \in [PRs -> Head0] /\ next \in [PRs -> Head0] /\ calling \in BOOLEAN
    /\ agreed \in [PRs -> Head0] /\ undone \in [PRs -> BOOLEAN]
    /\ bad \subseteq {"called without a yes", "merged after an undo", "asked after a yes", "asked after a no",
                      "typed over a warning", "covers less", "started twice"}

Init ==
    /\ head = [p \in PRs |-> 1] /\ merged = Never
    /\ question = None /\ asked = Never
    /\ card = None /\ waiting = Never /\ following = None
    /\ yes = [p \in PRs |-> NoYes] /\ no = [p \in PRs |-> {}]
    /\ queue = None /\ made = None /\ next = None /\ calling = FALSE
    /\ yeses = 0 /\ requests = 0 /\ calls = 0 /\ pushes = 0
    /\ agreed = None /\ undone = Never /\ bad = {}

On(f) == {p \in PRs : f[p] # 0}
Set0(f, S) == [p \in PRs |-> IF p \in S THEN 0 ELSE f[p]]
Off(f, S) == [p \in PRs |-> IF p \in S THEN FALSE ELSE f[p]]
\* The card warns of a push to #1, which nobody reviewed; a question doesn't.
Warns(p, h) == p = 1 /\ h > 1

InCall(p) == calling /\ made[p] # 0
Holds(p) == queue[p] # 0 \/ next[p] = head[p]
\* A yes nothing used, for the version there is now. A typed one covers only
\* what a card would warn of nothing.
Covers(p) == yes[p].st = "standing" /\ yes[p].head = head[p] /\ (yes[p].typed => ~Warns(p, head[p]))

\* Not while a stopped queue waits for GitHub's answer.
Room == ~calling \/ On(queue) # {}
Twice(S) == IF \E p \in S : head[p] \in {queue[p], next[p]} THEN {"started twice"} ELSE {}
\* What a card may ask now, whoever wants it asked.
Asks(p) == ~Holds(p) /\ (head[p] \notin no[p] \/ Flaw = "FollowsIntoANo")
\* A queue starts with S, or takes them for the train after the one running.
Join(S) ==
    LET new == [p \in PRs |-> IF p \in S THEN head[p] ELSE 0] IN
    IF On(queue) = {} /\ ~calling
    THEN queue' = new /\ made' = new /\ UNCHANGED next
    ELSE next' = [p \in PRs |-> IF p \in S THEN head[p] ELSE next[p]] /\ UNCHANGED <<queue, made>>
Lend(S) == [p \in PRs |-> IF p \in S THEN [yes[p] EXCEPT !.st = "lent"] ELSE yes[p]]

\* Without S, and the others go on: a train that holds one of them is made again.
Leave(S) ==
    LET stay == Set0(queue, S) \* those of the train
        after == Set0(next, S)
    IN IF On(stay) = {} /\ ~calling
       THEN queue' = after /\ made' = after /\ next' = None
       ELSE /\ queue' = stay /\ next' = after
            /\ made' = IF Flaw = "KeepsTheTrain" \/ calling THEN made ELSE stay

-----------------------------------------------------------------------------
\* The agents

\* queue_merge or queue_pull_request, GitHub just read: goes on with the
\* user's yes, else joins the card. Those a click is being followed for have
\* their answer; another waits until that is over.
Decide(p) ==
    LET h == head[p]
        isNew == ~Holds(p) /\ (following[p] = 0 \/ Flaw = "TypedTwice")
        goesOn == isNew /\ Covers(p) /\ Flaw # "AsksAgain"
        starts == goesOn /\ Room
        opens == isNew /\ ~goesOn /\ h \notin no[p]
        joins == opens /\ On(following) = {}
    IN /\ card' = IF joins THEN [q \in PRs |-> IF q = p THEN h ELSE IF Flaw = "CardReplaced" THEN 0 ELSE card[q]] ELSE card
       /\ waiting' = [waiting EXCEPT ![p] = opens /\ ~joins /\ Flaw # "JoinLost"]
       /\ asked' = [asked EXCEPT ![p] = starts \/ opens \/ Holds(p) \/ following[p] # 0]
       /\ IF starts THEN Join({p}) /\ yes' = Lend({p}) ELSE UNCHANGED <<queue, made, next, yes>>
       /\ bad' = bad \cup (IF starts THEN Twice({p}) ELSE {})
                     \cup (IF joins /\ Covers(p) THEN {"asked after a yes"} ELSE {})
                     \cup (IF joins /\ h \in no[p] THEN {"asked after a no"} ELSE {})

Request(p) ==
    /\ requests < MaxRequests /\ ~merged[p]
    /\ requests' = requests + 1
    /\ Decide(p)
    /\ UNCHANGED <<world, question, following, no, calling, yeses, calls, pushes, agreed, undone>>

\* At a heartbeat.
AskWaiting(p) ==
    /\ waiting[p] /\ On(following) = {} /\ ~merged[p]
    /\ Decide(p)
    /\ UNCHANGED <<world, question, following, no, calling, bounds, agreed, undone>>

\* "Shall I merge #1 and #2?", in an agent's terminal.
AskInWords(S) ==
    /\ question = None /\ S # {} /\ \A p \in S : ~merged[p]
    /\ question' = [p \in PRs |-> IF p \in S THEN head[p] ELSE 0]
    /\ UNCHANGED <<world, asked, nirux, bounds, truth>>

-----------------------------------------------------------------------------
\* The user

\* Their last word on S, a yes to the versions f names.
Say(S, f) ==
    /\ agreed' = [p \in PRs |-> IF p \in S THEN f[p] ELSE agreed[p]]
    /\ undone' = Off(undone, S)
SayNo(S, isUndo) ==
    /\ agreed' = Set0(agreed, S)
    /\ undone' = [p \in PRs |-> IF p \in S THEN isUndo ELSE undone[p]]
Refuse(S, f) == no' = [p \in PRs |-> IF p \in S THEN no[p] \cup {f[p]} ELSE no[p]]
Forget(S, f) == no' = [p \in PRs |-> IF p \in S THEN no[p] \ {f[p]} ELSE no[p]]

ClickYes ==
    LET S == On(card) IN
    /\ S # {} /\ yeses < MaxYeses
    /\ yeses' = yeses + 1
    /\ following' = [p \in PRs |-> IF p \in S THEN card[p] ELSE following[p]]
    /\ yes' = [p \in PRs |-> IF p \in S THEN [st |-> "answering", head |-> card[p], id |-> yeses', typed |-> FALSE] ELSE yes[p]]
    /\ Say(S, card) /\ Forget(S, card)
    /\ card' = None
    /\ UNCHANGED <<world, agents, waiting, queue, made, next, calling, requests, calls, pushes, bad>>

ClickNo ==
    LET S == On(card) IN
    /\ S # {}
    /\ card' = None /\ Refuse(S, card) /\ SayNo(S, FALSE)
    /\ yes' = [p \in PRs |-> IF p \in S THEN NoYes ELSE yes[p]]
    /\ asked' = Off(asked, S)
    /\ UNCHANGED <<world, question, waiting, following, queue, made, next, calling, bounds, bad>>

\* A yes is for the heads the question had on screen; once Nirux knows of
\* another, or while the card shows one or warns of something the question
\* didn't say, it changes nothing: the card stays. Else it answers the card,
\* the click's own way from there. A click being followed is that answer
\* already. What is on no card stands, for the agent's call.
Doubts(p) == /\ card[p] # 0
             /\ \/ card[p] # question[p] /\ Flaw # "TypedOnNew"
                \/ Warns(p, card[p]) /\ Flaw # "TypedOverWarning"
TypeYes ==
    /\ question # None
    /\ question' = None
    /\ \/ /\ \E p \in On(question) : head[p] # question[p] \/ Doubts(p)
          /\ UNCHANGED <<world, asked, nirux, bounds, truth>>
       \/ yeses < MaxYeses /\ (\A p \in On(question) : ~Doubts(p)) /\
          LET S == {p \in On(question) : ~merged[p] /\ (following[p] = 0 \/ Flaw = "TypedTwice") /\ queue[p] = 0 /\ next[p] = 0}
              T == {p \in S : card[p] # 0}
          IN /\ yeses' = yeses + 1
             /\ following' = [p \in PRs |-> IF p \in T THEN card[p] ELSE following[p]]
             /\ yes' = [p \in PRs |->
                    IF p \in T THEN [st |-> "answering", head |-> card[p], id |-> yeses', typed |-> TRUE]
                    ELSE IF p \in S THEN [st |-> "standing", head |-> question[p], id |-> yeses',
                                          \* Said again, it still covers what its card showed.
                                          typed |-> yes[p].typed \/ ~Covers(p) \/ Flaw = "TypedForgets"]
                    ELSE yes[p]]
             /\ card' = Set0(card, T)
             /\ Say(S, question) /\ Forget(S, question)
             /\ bad' = bad \cup (IF \E p \in T : Warns(p, card[p]) THEN {"typed over a warning"} ELSE {})
                           \cup (IF \E p \in S \ T : Covers(p) /\ yes'[p].typed /\ Warns(p, head[p]) THEN {"covers less"} ELSE {})
             /\ UNCHANGED <<world, asked, waiting, queue, made, next, calling, requests, calls, pushes>>

\* What takes a yes back, but the word: nothing here may merge S any more. A
\* call at another version since, still to be asked about, is another matter.
TakeBack(S) ==
    /\ yes' = [p \in PRs |-> IF p \in S /\ ~(Flaw = "UndoLeavesTheYes" /\ yes[p].st = "standing") THEN NoYes ELSE yes[p]]
    /\ following' = IF Flaw = "UndoMidway" THEN following ELSE Set0(following, S)
    /\ waiting' = [p \in PRs |-> waiting[p] /\ (p \notin S \/ yes[p].head # head[p])]
    /\ asked' = [p \in PRs |-> asked[p] /\ (p \notin S \/ waiting'[p] \/ card[p] # 0)]
    /\ IF Flaw = "UndoStopsAll" THEN queue' = None /\ made' = None /\ next' = None ELSE Leave(S)

\* What the receipt of a yes still shows.
Offered(p) == IF Flaw = "UndoLate" THEN yes[p].st # "none"
              ELSE yes[p].st \in {"answering", "standing", "lent"} /\ ~InCall(p)

Undo ==
    /\ \E i \in 1..MaxYeses :
        LET S == {p \in PRs : yes[p].id = i /\ Offered(p)} IN
        /\ S # {}
        /\ TakeBack(S)
        /\ Refuse(S, [p \in PRs |-> yes[p].head]) /\ SayNo(S, TRUE)
    /\ UNCHANGED <<world, question, card, calling, bounds, bad>>

\* A no to a question that names them: Not Now for these lines, an Undo for
\* the yes they had.
TypeNo ==
    /\ question # None
    /\ LET S == {p \in On(question) : ~InCall(p)}
           had == {p \in S : yes[p].st # "none"}
       IN /\ card' = [p \in PRs |-> IF p \in S /\ card[p] = question[p] THEN 0 ELSE card[p]]
          /\ yes' = [p \in PRs |-> IF p \in had THEN NoYes ELSE yes[p]]
          /\ following' = Set0(following, had)
          /\ waiting' = [p \in PRs |-> waiting[p] /\ ~(p \in S /\ question[p] = head[p])]
          /\ asked' = [p \in PRs |-> asked[p] /\ (card'[p] # 0 \/ waiting'[p] \/ p \notin S)]
          /\ Leave(had)
          /\ Refuse(S, question) /\ SayNo(S, FALSE)
    /\ question' = None
    /\ UNCHANGED <<world, calling, bounds, bad>>

\* The queue's Stop: a no to all it hasn't merged; a call sent finishes.
Stop ==
    LET S == {p \in PRs : yes[p].st # "none"} IN
    /\ S # {}
    /\ yes' = [p \in PRs |-> NoYes] /\ following' = None
    /\ queue' = None /\ next' = None /\ made' = IF calling THEN made ELSE None
    /\ asked' = [p \in PRs |-> asked[p] /\ (card[p] # 0 \/ waiting[p])]
    /\ SayNo(S, FALSE)
    /\ UNCHANGED <<world, question, card, waiting, no, calling, bounds, bad>>

-----------------------------------------------------------------------------
\* Nirux, once GitHub answered

\* The preflight of a yes: all it named, at the heads it was for, or nothing.
Followed ==
    /\ \E i \in 1..MaxYeses :
        LET S == {p \in On(following) : yes[p].id = i \/ (yes[p].st = "none" /\ Flaw = "UndoMidway")}
            isSame == \A p \in S : ~merged[p] /\ head[p] = following[p]
        IN /\ S # {}
           /\ following' = Set0(following, S)
           /\ \/ /\ isSame /\ Room
                 /\ Join(S) /\ yes' = Lend(S) /\ bad' = bad \cup Twice(S)
                 /\ UNCHANGED <<card, asked>>
              \* Another queue is in the way, or GitHub can't be read: it stands.
              \/ /\ isSame \/ \E p \in S : merged[p]
                 /\ yes' = [p \in PRs |-> IF p \in S THEN IF merged[p] THEN NoYes ELSE [yes[p] EXCEPT !.st = "standing"] ELSE yes[p]]
                 /\ asked' = Off(asked, S)
                 /\ UNCHANGED <<card, queue, made, next, bad>>
              \* A push since: asked about as it is now, beside what the card has.
              \/ /\ \A p \in S : ~merged[p]
                 /\ ~isSame
                 /\ card' = [p \in PRs |-> IF p \in S THEN IF Asks(p) THEN head[p] ELSE 0 ELSE card[p]]
                 /\ asked' = [p \in PRs |-> asked[p] /\ (p \notin S \/ Asks(p) \/ Holds(p))]
                 /\ yes' = [p \in PRs |-> IF p \in S THEN NoYes ELSE yes[p]]
                 /\ bad' = bad \cup (IF \E p \in S : card'[p] \in no[p] THEN {"asked after a no"} ELSE {})
                 /\ UNCHANGED <<queue, made, next>>
    /\ UNCHANGED <<world, question, waiting, no, calling, bounds, agreed, undone>>

\* A push replaces a line of the card; at a version the user refused, or that
\* a queue has, the line goes and its agent hears of it.
CardFollows ==
    /\ \E p \in On(card) :
        LET h == IF ~Asks(p) THEN 0 ELSE head[p] IN
        /\ card[p] # h /\ ~merged[p]
        /\ card' = [card EXCEPT ![p] = h]
        /\ asked' = [asked EXCEPT ![p] = @ /\ (h # 0 \/ Holds(p))]
        /\ bad' = bad \cup (IF h \in no[p] THEN {"asked after a no"} ELSE {})
    /\ UNCHANGED <<world, question, waiting, following, yes, no, queue, made, next, calling, bounds, agreed, undone>>

\* One pushed to since leaves its train, and its agent hears why.
Pushed ==
    /\ ~calling
    /\ \E p \in PRs :
        /\ queue[p] \notin {0, head[p]} \/ next[p] \notin {0, head[p]}
        /\ Leave({p})
        /\ yes' = [yes EXCEPT ![p] = NoYes] /\ asked' = [asked EXCEPT ![p] = FALSE]
    /\ UNCHANGED <<world, question, card, waiting, following, no, calling, bounds, truth>>

\* gh pr merge, naming the heads: the yes is used just before. GitHub refuses
\* a version that was pushed over.
Call ==
    /\ On(made) # {} /\ ~calling /\ calls < MaxCalls
    /\ calling' = TRUE /\ calls' = calls + 1
    /\ yes' = [p \in PRs |-> IF made[p] # 0 /\ yes[p].st = "lent" THEN [yes[p] EXCEPT !.st = "used"] ELSE yes[p]]
    /\ bad' = bad \cup (IF \E p \in On(made) : made[p] = head[p] /\ agreed[p] # made[p] THEN {"called without a yes"} ELSE {})
    /\ UNCHANGED <<world, agents, card, waiting, following, no, queue, made, next, yeses, requests, pushes, agreed, undone>>

Merged ==
    LET S == On(made) IN
    /\ calling /\ \A p \in S : head[p] = made[p] /\ ~merged[p]
    /\ merged' = [p \in PRs |-> merged[p] \/ p \in S]
    /\ bad' = bad \cup (IF \E p \in S : undone[p] THEN {"merged after an undo"} ELSE {})
    /\ calling' = FALSE /\ queue' = Set0(next, S) /\ made' = Set0(next, S) /\ next' = None
    /\ yes' = [p \in PRs |-> IF p \in S THEN NoYes ELSE yes[p]]
    /\ card' = Set0(card, S) /\ waiting' = Off(waiting, S) /\ asked' = Off(asked, S) /\ following' = Set0(following, S)
    /\ UNCHANGED <<head, question, no, bounds, agreed, undone>>

\* The yes no merge used stands again, unless a no came meanwhile. The queue
\* stops with it: what waited behind isn't on a yes any more, and what a task
\* proposed of it is to be asked about again. What a yes still covers isn't
\* tried again by itself.
Refused ==
    LET S == On(made) IN
    /\ calling
    /\ calling' = FALSE /\ queue' = None /\ made' = None /\ next' = None
    /\ yes' = [p \in PRs |-> IF yes[p].st = "used" THEN [yes[p] EXCEPT !.st = "standing"]
                             ELSE IF yes[p].st = "lent" THEN NoYes ELSE yes[p]]
    /\ \E tasks \in SUBSET {p \in PRs : yes[p].st = "lent" /\ asked[p]} : waiting' = [p \in PRs |-> waiting[p] \/ p \in tasks]
    /\ asked' = [p \in PRs |-> asked[p] /\ (card[p] # 0 \/ waiting'[p] \/ following[p] # 0)]
    /\ UNCHANGED <<world, question, card, following, no, bounds, agreed, undone, bad>>

-----------------------------------------------------------------------------
\* GitHub, and those who act without Nirux

Push(p) ==
    /\ pushes < MaxPushes /\ ~merged[p]
    /\ head' = [head EXCEPT ![p] = @ + 1] /\ pushes' = pushes + 1
    /\ UNCHANGED <<merged, agents, nirux, yeses, requests, calls, truth>>

\* Merged by someone else, and read so.
Outside(p) ==
    /\ ~merged[p] /\ ~calling
    /\ merged' = [merged EXCEPT ![p] = TRUE]
    /\ card' = Set0(card, {p}) /\ waiting' = Off(waiting, {p}) /\ asked' = Off(asked, {p})
    /\ yes' = [yes EXCEPT ![p] = IF following[p] # 0 THEN @ ELSE NoYes]
    /\ Leave({p})
    /\ UNCHANGED <<head, question, following, no, calling, bounds, truth>>

\* A push ends a yes nothing used, its receipt with it.
Outdated ==
    /\ \E p \in PRs : yes[p].st = "standing" /\ yes[p].head # head[p] /\ yes' = [yes EXCEPT ![p] = NoYes]
    /\ UNCHANGED <<world, agents, card, waiting, following, no, queue, made, next, calling, bounds, truth>>

Rest == UNCHANGED vars

Next ==
    \/ \E p \in PRs : Request(p) \/ AskWaiting(p) \/ Push(p) \/ Outside(p)
    \/ \E S \in SUBSET PRs : AskInWords(S)
    \/ ClickYes \/ ClickNo \/ TypeYes \/ TypeNo \/ Undo \/ Stop
    \/ Followed \/ CardFollows \/ Pushed \/ Outdated \/ Call \/ Merged \/ Refused
    \/ Rest

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* A merge is asked for only at a version the user's last word agreed to.
CallsAgreed == "called without a yes" \notin bad
\* A click, a typed yes and the agent's call are one start.
OneStart == "started twice" \notin bad
\* What the user took back doesn't merge, and an Undo on screen can do it.
UndoHolds == "merged after an undo" \notin bad
UndoIsTrue == \A p \in PRs : Offered(p) => ~InCall(p)
\* No agent's call vanishes: it is on the card, waits for it, or rides; one
\* whose agent isn't told yet is nowhere else.
NothingLost == \A p \in PRs : asked[p] => \/ card[p] # 0 \/ waiting[p] \/ following[p] # 0
                                          \/ queue[p] # 0 \/ next[p] # 0 \/ InCall(p)
NotAskedAfterAYes == bad \cap {"asked after a yes", "covers less"} = {}
NotAskedAfterANo == "asked after a no" \notin bad
\* A typed yes agrees to what the question said, never to what only the card says.
TypedKnowsAll == "typed over a warning" \notin bad
=============================================================================
