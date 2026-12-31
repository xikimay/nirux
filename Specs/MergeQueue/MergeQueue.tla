------------------------------ MODULE MergeQueue ------------------------------
\* Models: Sources/Nirux/Model/MergeQueue.swift
\* Models: Sources/Nirux/Model/MergeQueue+Engine.swift
\* Models: Sources/Nirux/Model/MergeQueue+Checks.swift
\* Models: Sources/Nirux/Model/MergeQueue+Confirmation.swift
\* Models: Sources/Nirux/Model/MergeQueue+GitHub.swift
\* Models: Sources/Nirux/Model/MergeQueue+Parsing.swift
\* Models: Sources/Nirux/Model/MergeQueueStore.swift
\* Models: Sources/Nirux/Views/MergeQueueDriver.swift
\* Models: Sources/Nirux/Views/MergeQueueController.swift
\* Models: Sources/Nirux/Views/NiruxShellView+MergeQueue.swift
\*
\* The Standard cadence (docs/design/project-board.md, section 3): per pull
\* request in order, preflight, branch updates, the checks, the merge and its
\* confirmation. The queue merges only by its own gh pr merge naming the head
\* it checked, and never arms GitHub's auto-merge (#984). An auto-merge left
\* on a pull request, a person's or an older Nirux's, merges whatever head
\* passes the rules' check (probe #978); preflight calls it off once, reads
\* again, and stops while it still reads armed. Agents push to the branches,
\* other merges move the base, CI ends green or red and a check can run
\* again, and Nirux can quit or crash at any step and be opened again. A
\* Start always reads the pull requests again in its sheet. The gate before a
\* merge (../Agreements/Gate.tla) looks at it as it is sent: what it keeps back
\* is, here, an Undo or a Stop that came just before. Only the run
\* holding the repository's lock acts (MergeQueueLock), and the kernel frees
\* the lock with the process.
\*
\* GitHub runs each call some time after it was sent, or never (gh killed or
\* timed out): the answer, an "uncertain" one included, can come before or
\* after its effect, and a dead run's calls still land. A read may return
\* the pull request or the base as it was before its last change, however
\* long ago. Each queue step reads, then decides: the read and the decision
\* are one step, but a mutation is decided there and runs on GitHub later, so
\* a check and its merge are never one step. Not modeled: the trains and the
\* fast cadences, the post-merge workflow, the queue's own rerun of a red
\* check (red stops it), the full-run label, checks the board doesn't
\* require, local worktrees and busy agents, conflicts and mergeable
\* UNKNOWN, drafts, forks, retargets, GitHub's merge queue, rate limits and
\* failing reads, dry runs, closed pull requests, someone else merging,
\* updating or arming auto-merge on a queued pull request, rule bypasses, an
\* update refused that went through, the journal.
EXTENDS Naturals, FiniteSets

CONSTANTS
    PRs,              \* the confirmed list, 1..N, merged in that order
    MaxPushes,        \* pushes to the pull requests' branches by others
    MaxOutsideMerges, \* merges into the base from outside the queue
    MaxCrashes,       \* a quit or a crash, then Nirux opened again
    MaxStarts,        \* Starts, each confirmed in a new sheet
    MaxReruns,        \* a check that ended runs again (anyone's rerun)
    HeadPin,          \* gh pr merge --match-head-commit
    Rules,            \* the base's rules require the check and branches up to date
    Leftover,         \* the pull requests start with GitHub's auto-merge armed
    StaleReads,       \* a read may return the state before the last change
    CrashBeforeSave,  \* a crash between a call sent and the saved queue written
    QuitWhilePolling, \* a quit while the queue looks for a call's effect
    Undo              \* the user takes back their yes to one pull request: "none" (they
                      \* don't), "leaves", or "forgotten" while a call is under way

MaxUpdates == 2 \* Limits.maxUpdates
NoSha == 0
Shas == 1..(Cardinality(PRs) * (1 + MaxStarts * MaxUpdates) + MaxPushes)
NoReq == [run |-> 0, kind |-> "none", p |-> 0, sha |-> NoSha]
Unused == [by |-> "none", parent |-> NoSha, base |-> 0, ci |-> "none"]
Min(S) == CHOOSE x \in S : \A y \in S : x <= y

VARIABLES
    pr,        \* each pull request on GitHub: state, head, auto-merge, how it merged
    prev,      \* each pull request before its last change, for a stale read
    tip,       \* the base's commits, counted
    prevTip,
    sha,       \* each commit: who made it, its parent, the base it holds, its check
    nextSha,
    ops,       \* calls GitHub got and hasn't run: [run, kind, p, sha]
    reply,     \* GitHub's answer to the call the queue waits on, once it ran
    pushes,
    outside,
    reruns,
    crashes,
    app,       \* "up" or "down"
    q,         \* the queue of the run that holds the lock, or the last one
    saved,     \* queue-state.json: status, and whether it names a call whose effect is unseen
    dirty,     \* a call sent, the saved queue not written yet
    confirmed, \* every head a sheet confirmed or the queue's own update made
    sentNotGreen,
    endInFlight, \* a quit or a crash ended the run with a call's effect unseen
    takenBack, \* the pull requests the user's Undo took out of this run
    sentTakenBack

vars == <<pr, prev, tip, prevTip, sha, nextSha, ops, reply, pushes, outside, reruns, crashes, app,
          q, saved, dirty, confirmed, sentNotGreen, endInFlight, takenBack, sentTakenBack>>
github == <<pr, prev, tip, prevTip, sha, nextSha>>
world == <<pushes, outside, reruns, crashes, app>>
undo == <<takenBack, sentTakenBack>>
history == <<confirmed, sentNotGreen, endInFlight, undo>>

Steps == {"none", "preflight", "disarmLeftover", "compare", "update", "updatePoll", "checks",
          "mergeChecks", "merge", "confirm"}
PR == [state: {"open", "merged"}, head: Shas, auto: BOOLEAN, mHead: Shas \cup {NoSha}, mOn: Nat,
       by: {"none", "queue", "auto"}, late: BOOLEAN]
Call == [run: Nat, kind: {"update", "merge", "disarm"}, p: PRs, sha: Shas \cup {NoSha}]

TypeOK ==
    /\ pr \in [PRs -> PR]
    /\ prev \in [PRs -> PR]
    /\ tip \in Nat /\ prevTip \in Nat
    /\ sha \in [Shas -> [by: {"none", "agent", "web-flow"}, parent: Shas \cup {NoSha}, base: Nat,
                         ci: {"none", "pending", "green", "red"}]]
    /\ nextSha \in 1..(Cardinality(Shas) + 1)
    /\ ops \subseteq Call
    /\ reply \in {"none", "ok", "refused"}
    /\ app \in {"up", "down"}
    /\ q.phase \in {"idle", "running", "stopping", "stopped", "finished", "dead"}
    /\ q.step \in Steps
    /\ q.ent \in [PRs -> {"out", "waiting", "done", "stopped"}]
    /\ q.updates \in [PRs -> 0..MaxUpdates]
    /\ q.leaving \in BOOLEAN /\ takenBack \subseteq PRs
    /\ saved \in [status: {"none", "running", "stopped", "finished", "interrupted"}, names: BOOLEAN]

NewSha(by, parent, base) == [by |-> by, parent |-> parent, base |-> base, ci |-> "pending"]

Init ==
    /\ pr = [p \in PRs |-> [state |-> "open", head |-> p, auto |-> Leftover, mHead |-> NoSha, mOn |-> 0,
                            by |-> "none", late |-> FALSE]]
    /\ prev = pr
    /\ tip = 0 /\ prevTip = 0
    /\ sha = [s \in Shas |-> IF s \in PRs THEN NewSha("agent", NoSha, 0) ELSE Unused]
    /\ nextSha = Cardinality(PRs) + 1
    /\ ops = {} /\ reply = "none"
    /\ pushes = 0 /\ outside = 0 /\ reruns = 0 /\ crashes = 0 /\ app = "up"
    /\ q = [run |-> 0, live |-> FALSE, phase |-> "idle", cur |-> 0, step |-> "none", exp |-> NoSha,
            base |-> 0, req |-> NoReq, ent |-> [p \in PRs |-> "out"], chain |-> [p \in PRs |-> {}],
            calledOff |-> {}, updates |-> [p \in PRs |-> 0], leaving |-> FALSE]
    /\ saved = [status |-> "none", names |-> FALSE] /\ dirty = FALSE
    /\ confirmed = [p \in PRs |-> {}] /\ sentNotGreen = FALSE /\ endInFlight = FALSE
    /\ takenBack = {} /\ sentTakenBack = FALSE

\* The board's required check, the one the base's rules require.
Green(s) == sha[s].ci = "green"
Red(s) == sha[s].ci = "red"
Behind(t, s) == IF t > sha[s].base THEN t - sha[s].base ELSE 0
ReadPR(p) == IF StaleReads THEN {pr[p], prev[p]} ELSE {pr[p]}
ReadTip == IF StaleReads THEN {tip, prevTip} ELSE {tip}

-----------------------------------------------------------------------------
\* GitHub and the others

CIEnds(s) ==
    /\ s < nextSha
    /\ sha[s].ci = "pending"
    /\ \E v \in {"green", "red"} : sha' = [sha EXCEPT ![s].ci = v]
    /\ UNCHANGED <<pr, prev, tip, prevTip, nextSha, ops, reply, world, q, saved, dirty, history>>

\* Only the latest run of a check counts: once rerun, it is pending again.
Rerun(s) ==
    /\ s < nextSha
    /\ reruns < MaxReruns
    /\ sha[s].ci \in {"green", "red"}
    /\ sha' = [sha EXCEPT ![s].ci = "pending"]
    /\ reruns' = reruns + 1
    /\ UNCHANGED <<pr, prev, tip, prevTip, nextSha, ops, reply, pushes, outside, crashes, app, q, saved, dirty, history>>

\* An agent or a person, with write access: an armed auto-merge stays armed.
Push(p) ==
    /\ pr[p].state = "open"
    /\ pushes < MaxPushes
    /\ sha' = [sha EXCEPT ![nextSha] = NewSha("agent", pr[p].head, sha[pr[p].head].base)]
    /\ nextSha' = nextSha + 1
    /\ pr' = [pr EXCEPT ![p].head = nextSha]
    /\ prev' = [prev EXCEPT ![p] = pr[p]]
    /\ pushes' = pushes + 1
    /\ UNCHANGED <<tip, prevTip, ops, reply, outside, reruns, crashes, app, q, saved, dirty, history>>

OutsideMerge ==
    /\ outside < MaxOutsideMerges
    /\ tip' = tip + 1 /\ prevTip' = tip
    /\ outside' = outside + 1
    /\ UNCHANGED <<pr, prev, sha, nextSha, ops, reply, pushes, reruns, crashes, app, q, saved, dirty, history>>

\* What the base's rules let merge now.
Mergeable(p) ==
    /\ pr[p].state = "open"
    /\ Rules => Green(pr[p].head) /\ sha[pr[p].head].base = tip

Land(p, by, late) ==
    /\ pr' = [pr EXCEPT ![p].state = "merged", ![p].auto = FALSE, ![p].mHead = pr[p].head, ![p].mOn = tip,
                        ![p].by = by, ![p].late = late]
    /\ prev' = [prev EXCEPT ![p] = pr[p]]
    /\ tip' = tip + 1 /\ prevTip' = tip

\* GitHub runs a call: the queue hears its answer only if it still waits on it.
Ran(o, answer) ==
    /\ ops' = ops \ {o}
    /\ reply' = IF o = q.req THEN answer ELSE reply

ApplyMerge(o) ==
    /\ o.kind = "merge"
    /\ IF Mergeable(o.p) /\ (HeadPin => pr[o.p].head = o.sha)
       THEN Land(o.p, "queue", o.run # q.run \/ ~q.live) /\ Ran(o, "ok")
       ELSE Ran(o, "refused") /\ UNCHANGED <<pr, prev, tip, prevTip>>
    /\ UNCHANGED <<sha, nextSha>>

\* PUT update-branch with expected_head_sha: GitHub's merge of the base.
\* The queue sends one for a head behind, and the base only grows: GitHub's
\* "no new commits" can't happen.
ApplyUpdate(o) ==
    /\ o.kind = "update"
    /\ IF pr[o.p].state = "open" /\ pr[o.p].head = o.sha
       THEN /\ sha' = [sha EXCEPT ![nextSha] = NewSha("web-flow", o.sha, tip)]
            /\ nextSha' = nextSha + 1
            /\ pr' = [pr EXCEPT ![o.p].head = nextSha]
            /\ prev' = [prev EXCEPT ![o.p] = pr[o.p]]
            /\ Ran(o, "ok")
       ELSE Ran(o, "refused") /\ UNCHANGED <<sha, nextSha, pr, prev>>
    /\ UNCHANGED <<tip, prevTip>>

\* gh pr merge --disable-auto.
ApplyDisarm(o) ==
    /\ o.kind = "disarm"
    /\ IF pr[o.p].auto
       THEN /\ pr' = [pr EXCEPT ![o.p].auto = FALSE]
            /\ prev' = [prev EXCEPT ![o.p] = pr[o.p]]
            /\ Ran(o, "ok")
       ELSE Ran(o, "refused") /\ UNCHANGED <<pr, prev>>
    /\ UNCHANGED <<tip, prevTip, sha, nextSha>>

Apply(o) ==
    /\ ApplyMerge(o) \/ ApplyUpdate(o) \/ ApplyDisarm(o)
    /\ UNCHANGED <<world, q, saved, dirty, history>>

\* gh was killed or timed out before GitHub got the call.
Drop(o) ==
    /\ ops' = ops \ {o}
    /\ UNCHANGED <<github, reply, world, q, saved, dirty, history>>

\* A left auto-merge, at whatever head passes the rules' check.
AutoMerge(p) ==
    /\ pr[p].auto
    /\ Mergeable(p)
    /\ Land(p, "auto", FALSE)
    /\ UNCHANGED <<sha, nextSha, ops, reply, world, q, saved, dirty, history>>

-----------------------------------------------------------------------------
\* The queue (Engine, run by MergeQueueDriver)

Send(kind, p, s) ==
    /\ ops' = ops \cup {[run |-> q.run, kind |-> kind, p |-> p, sha |-> s]}
    /\ reply' = "none"

Request(kind, s) == [run |-> q.run, kind |-> kind, p |-> q.cur, sha |-> s]

\* A stop lets go of the lock.
StopQ ==
    /\ q' = [q EXCEPT !.phase = "stopped", !.live = FALSE, !.req = NoReq, !.step = "none",
                      !.ent[q.cur] = IF @ = "done" THEN @ ELSE "stopped"]
    /\ UNCHANGED <<ops, reply>>

\* finishEntry, then advance; or the current one leaves, and the others go on.
EndQ(end) ==
    LET nexts == {x \in PRs : x > q.cur /\ q.ent[x] = "waiting"}
    IN /\ q' = [q EXCEPT !.ent[q.cur] = end, !.req = NoReq, !.leaving = FALSE,
                         !.cur = IF nexts = {} THEN 0 ELSE Min(nexts),
                         !.step = IF nexts = {} THEN "none" ELSE "preflight",
                         !.phase = IF nexts = {} THEN "finished" ELSE "running",
                         !.live = nexts # {}]
       /\ UNCHANGED <<ops, reply>>
DoneQ == EndQ("done")

Go(step) == q' = [q EXCEPT !.req = NoReq, !.step = step] /\ UNCHANGED <<ops, reply>>

\* behind: at most two updates, then a stop.
UpdateQ ==
    IF q.updates[q.cur] = MaxUpdates
    THEN StopQ
    ELSE /\ Send("update", q.cur, q.exp)
         /\ q' = [q EXCEPT !.req = Request("update", q.exp), !.step = "update", !.updates[q.cur] = @ + 1]

\* problem(with:): not open, or set to auto-merge.
Problem(v) == v.state # "open" \/ v.auto

\* An auto-merge found is called off once, then the pull request read again.
Preflight ==
    /\ q.step = "preflight"
    /\ \E v \in ReadPR(q.cur) :
          IF v.state = "open" /\ v.auto /\ q.cur \notin q.calledOff
          THEN /\ Send("disarm", q.cur, NoSha)
               /\ q' = [q EXCEPT !.req = Request("disarm", NoSha), !.step = "disarmLeftover",
                                 !.calledOff = @ \cup {q.cur}]
          ELSE IF Problem(v) \/ v.head \notin q.chain[q.cur]
               THEN StopQ
               ELSE q' = [q EXCEPT !.exp = v.head, !.step = "compare"] /\ UNCHANGED <<ops, reply>>

Compare ==
    /\ q.step = "compare"
    /\ \E t \in ReadTip : IF Behind(t, q.exp) > 0 THEN UpdateQ ELSE Go("checks")

\* Polled for 5 minutes: the new head must be GitHub's merge of the base
\* into the head it updated.
UpdatePoll ==
    /\ q.step = "updatePoll"
    /\ \E v \in ReadPR(q.cur) :
          IF Problem(v) \/ v.head = q.exp
          THEN StopQ
          ELSE IF sha[v.head].by = "web-flow" /\ sha[v.head].parent = q.exp
               THEN /\ q' = [q EXCEPT !.chain[q.cur] = @ \cup {v.head}, !.exp = v.head, !.step = "compare"]
                    /\ UNCHANGED <<ops, reply>>
               ELSE StopQ

\* decide: red stops (the one rerun is out); pending reads again until the
\* checks timeout stops it.
Checks ==
    /\ q.step = "checks"
    /\ \E v \in ReadPR(q.cur) :
          IF Problem(v) \/ v.head # q.exp \/ ~Green(q.exp) THEN StopQ ELSE Go("mergeChecks")

\* Step 4: everything again, then the merge pinned to the head checked.
MergeChecks ==
    /\ q.step = "mergeChecks"
    /\ \E v \in ReadPR(q.cur), t \in ReadTip :
          IF Problem(v) \/ v.head # q.exp THEN StopQ
          ELSE IF Behind(t, q.exp) > 0 THEN UpdateQ
          ELSE IF Red(q.exp) THEN StopQ
          ELSE IF ~Green(q.exp) THEN Go("checks")
          ELSE /\ Send("merge", q.cur, q.exp)
               /\ q' = [q EXCEPT !.req = Request("merge", q.exp), !.step = "merge", !.base = t]

\* confirmMerge: merged at the head checked, on the tip compared with.
Confirm ==
    /\ q.step = "confirm"
    /\ \E v \in ReadPR(q.cur) :
          IF v.state = "merged" /\ v.mHead = q.exp /\ v.mOn = q.base
          THEN DoneQ
          ELSE StopQ \* other head or tip; open: refused, or still open after a minute

\* The answer to the call it waits on; "uncertain" when gh timed out. A
\* Stop meanwhile waited for it.
Answer ==
    /\ q.req # NoReq
    /\ IF q.phase = "stopping" THEN StopQ
       ELSE IF q.leaving THEN EndQ("stopped")
       ELSE CASE q.step = "update" -> IF reply = "refused" THEN StopQ ELSE Go("updatePoll")
              [] q.step = "disarmLeftover" -> Go("preflight")
              [] q.step = "merge" -> Go("confirm")

\* Stop: at once, unless a call runs.
UserStop ==
    /\ q.phase = "running"
    /\ IF q.req # NoReq
       THEN q' = [q EXCEPT !.phase = "stopping"] /\ UNCHANGED <<ops, reply>>
       ELSE StopQ

\* The user's Undo of their yes to p, until its merge is asked for: at once,
\* unless a call of its own runs, whose answer is awaited first.
CanTakeBack(p) == q.ent[p] = "waiting" /\ ~(q.cur = p /\ q.step \in {"merge", "confirm"})
TakeBack(p) ==
    /\ Undo # "none" /\ q.phase = "running" /\ CanTakeBack(p) /\ p \notin takenBack
    /\ takenBack' = takenBack \cup {p}
    /\ IF q.cur # p THEN q' = [q EXCEPT !.ent[p] = "stopped"] /\ UNCHANGED <<ops, reply>>
       ELSE IF q.req = NoReq THEN EndQ("stopped")
       ELSE q' = [q EXCEPT !.leaving = Undo = "leaves"] /\ UNCHANGED <<ops, reply>>

SavedStatus(ph) ==
    CASE ph \in {"running", "stopping"} -> "running"
      [] ph = "stopped" -> "stopped"
      [] ph = "finished" -> "finished"
      [] OTHER -> "none"

\* unconfirmedMutation: a call sent, a branch update whose new head hasn't
\* shown, or a merge whose pull request doesn't read merged yet.
Unconfirmed(qq) == qq.req # NoReq \/ qq.step \in {"updatePoll", "confirm"}

\* The controller writes the queue after each step (update), on its file
\* queue: after the call it sent.
Persist ==
    IF CrashBeforeSave /\ q.req = NoReq /\ q'.req # NoReq
    THEN dirty' = TRUE /\ UNCHANGED saved
    ELSE dirty' = FALSE /\ saved' = [status |-> SavedStatus(q'.phase), names |-> Unconfirmed(q')]

Queue ==
    /\ app = "up"
    /\ q.live
    /\ \/ /\ \/ q.req = NoReq /\ q.phase = "running" /\ (Preflight \/ Compare \/ UpdatePoll \/ Checks \/ MergeChecks \/ Confirm)
             \/ Answer
             \/ UserStop
          /\ UNCHANGED takenBack
       \/ \E p \in PRs : TakeBack(p)
    /\ Persist
    /\ sentNotGreen' = (sentNotGreen \/ (q.req = NoReq /\ q'.req.kind = "merge" /\ ~Green(q'.req.sha)))
    /\ sentTakenBack' = (sentTakenBack \/ (q.req = NoReq /\ q'.req.kind = "merge" /\ q'.req.p \in takenBack))
    /\ confirmed' = [x \in PRs |-> confirmed[x] \cup q'.chain[x]]
    /\ UNCHANGED <<github, world, endInFlight>>

Save ==
    /\ dirty
    /\ app = "up"
    /\ saved' = [status |-> SavedStatus(q.phase), names |-> Unconfirmed(q)]
    /\ dirty' = FALSE
    /\ UNCHANGED <<github, ops, reply, world, q, history>>

-----------------------------------------------------------------------------
\* Starts, quits and crashes

\* The sheet reads each pull request; what reads merged leaves the list.
Start ==
    /\ app = "up"
    /\ ~q.live
    /\ q.run < MaxStarts
    /\ \E view \in [PRs -> UNION {ReadPR(x) : x \in PRs}] :
          LET open == {x \in PRs : view[x].state = "open"}
          IN /\ \A x \in PRs : view[x] \in ReadPR(x)
             /\ open # {}
             /\ q' = [run |-> q.run + 1, live |-> TRUE, phase |-> "running", cur |-> Min(open),
                      step |-> "preflight", exp |-> NoSha, base |-> 0, req |-> NoReq,
                      ent |-> [x \in PRs |-> IF x \in open THEN "waiting" ELSE "out"],
                      chain |-> [x \in PRs |-> IF x \in open THEN {view[x].head} ELSE {}],
                      calledOff |-> {}, updates |-> [x \in PRs |-> 0], leaving |-> FALSE]
             /\ takenBack' = takenBack \ open
             /\ confirmed' = [x \in PRs |-> confirmed[x] \cup q'.chain[x]]
    /\ saved' = [status |-> "running", names |-> FALSE]
    /\ dirty' = FALSE
    /\ endInFlight' = FALSE
    /\ UNCHANGED <<github, ops, reply, world, sentNotGreen, sentTakenBack>>

\* Stop Queue and Quit: a call sent gets 2.5 minutes, and its answer ends in
\* a stop that names it, else the saved queue still holds it. Without one,
\* the queue stops at once, a user's stop: its message names no call, even
\* while it looks for an update's new head or a merge's landing.
Quit ==
    /\ app = "up"
    /\ q.live
    /\ crashes < MaxCrashes
    /\ QuitWhilePolling \/ q.req # NoReq \/ ~Unconfirmed(q)
    /\ app' = "down"
    /\ crashes' = crashes + 1
    /\ endInFlight' = Unconfirmed(q)
    /\ q' = [q EXCEPT !.live = FALSE, !.req = NoReq, !.phase = "stopped", !.step = "none",
                      !.ent[q.cur] = IF @ = "done" THEN @ ELSE "stopped"]
    /\ saved' = [status |-> "stopped", names |-> q.req # NoReq]
    /\ dirty' = FALSE
    /\ UNCHANGED <<github, ops, reply, pushes, outside, reruns, confirmed, sentNotGreen, undo>>

\* The run and its lock go with the process; its calls stay.
Crash ==
    /\ app = "up"
    /\ crashes < MaxCrashes
    /\ app' = "down"
    /\ crashes' = crashes + 1
    /\ endInFlight' = (q.live /\ Unconfirmed(q))
    /\ q' = [q EXCEPT !.live = FALSE, !.req = NoReq, !.phase = IF q.live THEN "dead" ELSE @]
    /\ UNCHANGED <<github, ops, reply, pushes, outside, reruns, saved, dirty, confirmed, sentNotGreen, undo>>

\* A queue saved as running reads as interrupted (SavedQueue.interrupted).
Relaunch ==
    /\ app = "down"
    /\ app' = "up"
    /\ saved' = IF saved.status = "running" THEN [saved EXCEPT !.status = "interrupted"] ELSE saved
    /\ dirty' = FALSE
    /\ UNCHANGED <<github, ops, reply, pushes, outside, reruns, crashes, q, history>>

\* Nothing left to happen.
Ended ==
    /\ ~q.live
    /\ app = "up"
    /\ ops = {}
    /\ ~dirty
    /\ UNCHANGED vars

Next ==
    \/ \E s \in Shas : CIEnds(s) \/ Rerun(s)
    \/ \E p \in PRs : Push(p) \/ AutoMerge(p)
    \/ OutsideMerge
    \/ \E o \in ops : Apply(o) \/ Drop(o)
    \/ Queue
    \/ Save
    \/ Start
    \/ Quit
    \/ Crash
    \/ Relaunch
    \/ Ended

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

\* The queue's merge lands only a head a sheet confirmed, or one of its own
\* branch updates of it.
MergedOnlyConfirmed ==
    \A p \in PRs : pr[p].state = "merged" /\ pr[p].by = "queue" => pr[p].mHead \in confirmed[p]

\* Past preflight, no auto-merge could land the pull request behind the
\* queue's back.
NoAutoMergeOnQueued ==
    q.live /\ q.cur # 0 /\ q.step \notin {"preflight", "disarmLeftover"} => ~pr[q.cur].auto

\* The queue sends a merge only for a head it read green.
MergeSentOnlyOnGreen == ~sentNotGreen

\* What the queue counts as merged is, on a base its head held.
DoneOnlyOnTestedBase ==
    \A p \in PRs : q.ent[p] = "done" =>
        /\ pr[p].state = "merged"
        /\ pr[p].mHead \in q.chain[p]
        /\ pr[p].mOn = sha[pr[p].mHead].base

\* A queue a quit or a crash ended while a call's effect was unseen says so
\* at the next launch: "Its merge of #52 at abc1234 was sent but not answered".
EndNamesInFlight == endInFlight /\ saved.status \in {"interrupted", "stopped"} => saved.names

\* No merge is asked for of what the user took back, until a sheet confirms it again.
TakenBackNeverSent == ~sentTakenBack

-----------------------------------------------------------------------------
\* Vacuity: under _Fixed, TLC finds a state where each fails, so the path it
\* names is reachable.

ProbeQueueMerges == ~\E p \in PRs : pr[p].by = "queue" /\ q.ent[p] = "done"
ProbeUpdatedHeadLands == ~\E p \in PRs : pr[p].state = "merged" /\ sha[pr[p].mHead].by = "web-flow"
ProbeLateMergeLands == ~\E p \in PRs : pr[p].late
ProbePushUnderMerge == ~\E o \in ops : o.kind = "merge" /\ pr[o.p].state = "open" /\ pr[o.p].head # o.sha
ProbeBaseMovedUnderMerge == ~\E o \in ops : o.kind = "merge" /\ sha[o.sha].base < tip
ProbeMergeUnderRerun == ~\E o \in ops : o.kind = "merge" /\ sha[o.sha].ci = "pending"
ProbeLeftoverCalledOffThenMerged == ~\E p \in PRs : p \in q.calledOff /\ q.ent[p] = "done"
ProbeLeftoverStillArmedStops == ~\E p \in PRs : p \in q.calledOff /\ q.ent[p] = "stopped" /\ pr[p].auto
ProbeLeftoverLands == ~\E p \in PRs : pr[p].by = "auto"
ProbeSecondRunMerges == ~(q.run = 2 /\ \E p \in PRs : q.ent[p] = "done")
ProbeInterruptedNamesCall == ~(saved.status = "interrupted" /\ saved.names)
ProbeOthersGoOn == ~\E p, o \in PRs : p \in takenBack /\ q.ent[p] = "stopped" /\ q.ent[o] = "done"
ProbeQuitNamesCall == ~(saved.status = "stopped" /\ saved.names /\ app = "down")
=============================================================================
