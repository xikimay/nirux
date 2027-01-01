--------------------------- MODULE SquadTerminals ---------------------------
\* Two Antigravity members in one folder. Track which member owns each
\* terminal's MCP server and conversation, including across a crash.
CONSTANTS Embedded, ContinueFolder
VARIABLES server, conversation, latest, shared, saved, restoring
vars == <<server, conversation, latest, shared, saved, restoring>>
Seats == {1, 2}
Empty == [i \in Seats |-> 0]

Init ==
    /\ server = Empty /\ conversation = Empty
    /\ latest = 0 /\ shared = 0 /\ saved = Empty /\ restoring = FALSE

Start(i) ==
    /\ server[i] = 0
    /\ server' = [server EXCEPT ![i] = IF Embedded \/ shared = 0 THEN i ELSE shared]
    /\ shared' = IF Embedded \/ shared # 0 THEN shared ELSE i
    /\ conversation' = [conversation EXCEPT ![i] =
           IF saved[i] # 0 THEN saved[i]
           ELSE IF restoring /\ ContinueFolder /\ latest # 0 THEN latest ELSE i]
    /\ UNCHANGED <<latest, saved, restoring>>

Turn(i) ==
    /\ server[i] # 0
    /\ latest' = conversation[i]
    \* A turn can finish before Nirux has recorded its session ID.
    /\ saved' \in {saved, [saved EXCEPT ![i] = conversation[i]]}
    /\ UNCHANGED <<server, conversation, shared, restoring>>

Crash ==
    /\ \A i \in Seats : server[i] # 0
    /\ server' = Empty /\ conversation' = Empty /\ shared' = 0
    /\ restoring' = TRUE
    /\ UNCHANGED <<latest, saved>>

Next == Crash \/ \E i \in Seats : Start(i) \/ Turn(i)
Spec == Init /\ [][Next]_vars
OwnSender == \A i \in Seats : server[i] \in {0, i}
OwnHistory == \A i \in Seats : conversation[i] \in {0, i}
=============================================================================
