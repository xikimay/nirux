----------------------------- MODULE SquadMail -----------------------------
\* One thread, one resident, one pending mail. MissionMailbox models the
\* transport. Here its first accepted handoff and receipt are one step.
\* A second membership can use the same terminal, but no old notice.
EXTENDS Naturals
CONSTANTS CheckMembership, ReceiptAtOwner
VARIABLES membership, saved, notice, attempt, reads, stale
vars == <<membership, saved, notice, attempt, reads, stale>>

Init ==
    /\ membership = 1
    /\ saved = TRUE
    /\ notice = TRUE
    /\ attempt = FALSE
    /\ reads = 0
    /\ stale = FALSE

Prepare ==
    /\ notice /\ ~attempt
    /\ attempt' = TRUE
    /\ UNCHANGED <<membership, saved, notice, reads, stale>>

Leave ==
    /\ membership = 1
    /\ membership' = 0
    /\ saved' = FALSE
    /\ notice' = FALSE
    /\ UNCHANGED <<attempt, reads, stale>>

Rejoin ==
    /\ membership = 0
    /\ membership' = 2
    /\ UNCHANGED <<saved, notice, attempt, reads, stale>>

Restore ==
    /\ notice' = saved
    /\ attempt' = FALSE
    /\ UNCHANGED <<membership, saved, reads, stale>>

Handoff ==
    /\ attempt
    /\ ~CheckMembership \/ (membership = 1 /\ notice /\ saved)
    /\ stale' = (membership # 1)
    /\ reads' = reads + 1
    /\ saved' = IF ReceiptAtOwner THEN FALSE ELSE saved
    /\ notice' = FALSE
    /\ attempt' = FALSE
    /\ UNCHANGED membership

Next == Prepare \/ Leave \/ Rejoin \/ Restore \/ Handoff
Spec == Init /\ [][Next]_vars
AtMostOnce == reads <= 1
OnlyWhileMember == ~stale
PendingAccounted == membership # 1 \/ reads = 1 \/ (saved /\ notice)
=============================================================================
