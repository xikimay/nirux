---------------------------- MODULE SquadProposal ----------------------------
\* One of several seats. Any seat can veto the whole proposal. Only an
\* exact deferred launch and its proven live conversation share an ID.
EXTENDS Naturals
CONSTANT Recheck
VARIABLES session, local, room, phase, wrong
vars == <<session, local, room, phase, wrong>>

Eligible == session \in {"deferred", "original"} /\ local /\ room
Init ==
    /\ session = "deferred"
    /\ local = TRUE /\ room = TRUE
    /\ phase = "picking"
    /\ wrong = FALSE

Change ==
    /\ session' \in {"deferred", "original", "unidentified", "other"}
    /\ local' \in BOOLEAN
    /\ room' \in BOOLEAN
    /\ UNCHANGED <<phase, wrong>>

Propose ==
    /\ phase = "picking" /\ Eligible
    /\ phase' = "proposed"
    /\ UNCHANGED <<session, local, room, wrong>>

Respond ==
    /\ phase = "proposed"
    /\ phase' \in {"cancelled", "introduced"}
    /\ phase' = "introduced" => (~Recheck \/ Eligible)
    /\ wrong' = (phase' = "introduced" /\ ~Eligible)
    /\ UNCHANGED <<session, local, room>>

Spec == Init /\ [][Change \/ Propose \/ Respond]_vars
OnlyApprovedSeat == ~wrong
=============================================================================
