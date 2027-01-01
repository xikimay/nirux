----------------------------- MODULE SquadMail -----------------------------
\* One thread, one resident, one pending mail. MissionMailbox models the
\* transport. Here its first accepted handoff and receipt are one step.
\* A second membership can use the same terminal, but no old notice.
EXTENDS Naturals
CONSTANTS CheckMembership, ReceiptAtOwner, CheckSession
VARIABLES membership, saved, notice, attempt, reads, stale, original, wrong
vars == <<membership, saved, notice, attempt, reads, stale, original, wrong>>

Init ==
    /\ membership = 1
    /\ saved = TRUE
    /\ notice = TRUE
    /\ attempt = FALSE
    /\ reads = 0
    /\ stale = FALSE
    /\ original = TRUE
    /\ wrong = FALSE

Switch ==
    /\ original' = ~original
    /\ UNCHANGED <<membership, saved, notice, attempt, reads, stale, wrong>>

Prepare ==
    /\ notice /\ ~attempt
    /\ attempt' = TRUE
    /\ UNCHANGED <<membership, saved, notice, reads, stale, original, wrong>>

Leave ==
    /\ membership = 1
    /\ membership' = 0
    /\ saved' = FALSE
    /\ notice' = FALSE
    /\ UNCHANGED <<attempt, reads, stale, original, wrong>>

Rejoin ==
    /\ membership = 0
    /\ membership' = 2
    /\ UNCHANGED <<saved, notice, attempt, reads, stale, original, wrong>>

Restore ==
    /\ notice' = saved
    /\ attempt' = FALSE
    /\ UNCHANGED <<membership, saved, reads, stale, original, wrong>>

Handoff ==
    /\ attempt
    /\ ~CheckMembership \/ (membership = 1 /\ notice /\ saved)
    /\ ~CheckSession \/ original
    /\ wrong' = ~original
    /\ UNCHANGED original
    /\ stale' = (membership # 1)
    /\ reads' = reads + 1
    /\ saved' = IF ReceiptAtOwner THEN FALSE ELSE saved
    /\ notice' = FALSE
    /\ attempt' = FALSE
    /\ UNCHANGED membership

Next == Switch \/ Prepare \/ Leave \/ Rejoin \/ Restore \/ Handoff
Spec == Init /\ [][Next]_vars
AtMostOnce == reads <= 1
OnlyWhileMember == ~stale
OnlyOriginal == ~wrong
PendingAccounted == membership # 1 \/ reads = 1 \/ (saved /\ notice)
=============================================================================
