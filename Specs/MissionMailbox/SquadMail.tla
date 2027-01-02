----------------------------- MODULE SquadMail -----------------------------
\* One thread, one member, one pending mail. MissionMailbox models the
\* transport. Here its first accepted handoff and receipt are one step.
\* A second membership can use the same terminal, but no old notice.
\* Authorized quota handoff rebinds the member from generation 1 to 2,
\* holding pending mail during rebind, revoking old say authority, and
\* still rejecting any unauthorized conversation switch (#1476).
EXTENDS Naturals
CONSTANTS CheckMembership, ReceiptAtOwner, CheckSession, RevokeOldSay, HoldMailDuringRebind
VARIABLES membership, saved, notice, attempt, reads, stale, gen, liveGen, rebinding, wrong, oldSay
vars == <<membership, saved, notice, attempt, reads, stale, gen, liveGen, rebinding, wrong, oldSay>>

Init ==
    /\ membership = 1
    /\ saved = TRUE
    /\ notice = TRUE
    /\ attempt = FALSE
    /\ reads = 0
    /\ stale = FALSE
    /\ gen = 1
    /\ liveGen = 1
    /\ rebinding = FALSE
    /\ wrong = FALSE
    /\ oldSay = FALSE

\* Unauthorized conversation switch (#1476): liveGen leaves bound gen (0) or returns to bound gen.
Switch ==
    /\ ~rebinding
    /\ liveGen' = IF liveGen = gen THEN 0 ELSE gen
    /\ UNCHANGED <<membership, saved, notice, attempt, reads, stale, gen, rebinding, wrong, oldSay>>

\* Authorized quota handoff reserves the seat before stopping the old worker.
StartRebind ==
    /\ membership = 1 /\ ~rebinding /\ gen = 1 /\ liveGen = 1
    /\ rebinding' = TRUE
    /\ attempt' = FALSE
    /\ UNCHANGED <<membership, saved, notice, reads, stale, gen, liveGen, wrong, oldSay>>

\* Verified receipt commits the new conversation (gen 2), keeping pending mail intact.
CompleteRebind ==
    /\ rebinding
    /\ gen' = 2
    /\ liveGen' = 2
    /\ rebinding' = FALSE
    /\ UNCHANGED <<membership, saved, notice, attempt, reads, stale, wrong, oldSay>>

\* Old conversation attempts `say` while rebinding or after rebind committed.
OldSay ==
    /\ (rebinding \/ gen = 2)
    /\ ~RevokeOldSay
    /\ oldSay' = TRUE
    /\ UNCHANGED <<membership, saved, notice, attempt, reads, stale, gen, liveGen, rebinding, wrong>>

Prepare ==
    /\ notice /\ ~attempt
    /\ (~HoldMailDuringRebind \/ ~rebinding)
    /\ attempt' = TRUE
    /\ UNCHANGED <<membership, saved, notice, reads, stale, gen, liveGen, rebinding, wrong, oldSay>>

Leave ==
    /\ membership = 1
    /\ membership' = 0
    /\ saved' = FALSE
    /\ notice' = FALSE
    /\ rebinding' = FALSE
    /\ UNCHANGED <<attempt, reads, stale, gen, liveGen, wrong, oldSay>>

Rejoin ==
    /\ membership = 0
    /\ membership' = 2
    /\ UNCHANGED <<saved, notice, attempt, reads, stale, gen, liveGen, rebinding, wrong, oldSay>>

Restore ==
    /\ notice' = saved
    /\ attempt' = FALSE
    /\ rebinding' = FALSE
    /\ UNCHANGED <<membership, saved, reads, stale, gen, liveGen, wrong, oldSay>>

Handoff ==
    /\ attempt
    /\ ~CheckMembership \/ (membership = 1 /\ notice /\ saved)
    /\ ~CheckSession \/ (liveGen = gen)
    /\ (~HoldMailDuringRebind \/ ~rebinding)
    /\ wrong' = (liveGen # gen \/ rebinding)
    /\ stale' = (membership # 1)
    /\ reads' = reads + 1
    /\ saved' = IF ReceiptAtOwner THEN FALSE ELSE saved
    /\ notice' = FALSE
    /\ attempt' = FALSE
    /\ UNCHANGED <<membership, gen, liveGen, rebinding, oldSay>>

Next == Switch \/ StartRebind \/ CompleteRebind \/ OldSay \/ Prepare \/ Leave \/ Rejoin \/ Restore \/ Handoff
Spec == Init /\ [][Next]_vars
AtMostOnce == reads <= 1
OnlyWhileMember == ~stale
OnlyOriginal == ~wrong
NoOldSay == ~oldSay
PendingAccounted == membership # 1 \/ reads = 1 \/ (saved /\ notice)
=============================================================================
