------------------------------ MODULE SquadDraft -----------------------------
\* The field editor may be off screen while a member leaves, its conversation
\* changes, or the thread starts waiting on a different question.
CONSTANT Recheck
VARIABLES seat, question, address, intended, posted
vars == <<seat, question, address, intended, posted>>

Addresses == {"long name", "short name", "unaddressed", "everyone"}
Resolve(a) == CASE a = "long name" -> IF seat = "gone" THEN "prefix" ELSE seat
                [] a = "short name" -> "prefix"
                [] a = "unaddressed" -> question
                [] OTHER -> "everyone"

Init ==
    /\ seat = "original" /\ question = "everyone"
    /\ address \in Addresses
    /\ intended = Resolve(address)
    /\ posted = "none"

Change ==
    /\ seat' \in {"original", "gone", "replacement"}
    /\ question' \in {"everyone", "question 1", "question 2"}
    /\ UNCHANGED <<address, intended, posted>>

Correct ==
    /\ posted = "none"
    /\ address' \in Addresses
    /\ address' = "long name" => seat # "gone"
    /\ intended' = Resolve(address')
    /\ UNCHANGED <<seat, question, posted>>

Submit ==
    /\ posted = "none"
    /\ posted' = IF Recheck /\ Resolve(address) # intended THEN "none" ELSE Resolve(address)
    /\ UNCHANGED <<seat, question, address, intended>>

Spec == Init /\ [][Change \/ Correct \/ Submit]_vars
OnlyIntendedDestination == posted = "none" \/ posted = intended
=============================================================================
