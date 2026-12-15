------------------------- MODULE DirectDelivery -------------------------
\* Models: Sources/Nirux/Views/NiruxShellView+Direct.swift, NiruxCore/Sources/NiruxCore/PhoneOutbox.swift, Apps/iOS/Nirux/Model/DirectMessages.swift
EXTENDS Naturals
CONSTANT Replay, Retarget
VARIABLES disk, server, grant, matching, writes, wrong, working
vars == <<disk,server,grant,matching,writes,wrong,working>>

Init ==
  /\ disk = "draft" /\ server = "empty" /\ grant = FALSE
  /\ matching = TRUE /\ writes = 0 /\ wrong = FALSE /\ working = FALSE

Store ==
  /\ disk = "draft" /\ disk' = "outbox"
  /\ UNCHANGED <<server,grant,matching,writes,wrong,working>>
Submit ==
  /\ disk = "outbox" /\ server = "empty" /\ matching
  /\ server' = "queued"
  /\ UNCHANGED <<disk,grant,matching,writes,wrong,working>>
Acknowledge ==
  /\ disk = "outbox" /\ server # "empty" /\ disk' = "recorded"
  /\ UNCHANGED <<server,grant,matching,writes,wrong,working>>
Cancel ==
  /\ disk # "draft" /\ server \in {"empty","queued"}
  /\ server' = "cancelled"
  /\ UNCHANGED <<disk,grant,matching,writes,wrong,working>>
Take ==
  /\ server = "queued" /\ matching /\ grant' = TRUE
  /\ server' = "claimed"
  /\ UNCHANGED <<disk,matching,writes,wrong,working>>
ChangeWorker ==
  /\ matching' = FALSE
  /\ UNCHANGED <<disk,server,grant,writes,wrong,working>>
Attempt ==
  /\ grant /\ (matching \/ Retarget) /\ writes < 2
  /\ grant' = FALSE /\ writes' = writes + 1 /\ wrong' = ~matching
  /\ UNCHANGED <<disk,server,matching,working>>
Recover ==
  /\ server = "claimed" /\ grant' = FALSE
  /\ server' = IF Replay THEN "queued" ELSE "uncertain"
  /\ UNCHANGED <<disk,matching,writes,wrong,working>>
Report ==
  /\ server = "claimed" /\ writes > 0 /\ server' = "delivered"
  /\ UNCHANGED <<disk,grant,matching,writes,wrong,working>>
Observe ==
  /\ server = "delivered" /\ matching /\ working' = TRUE
  /\ UNCHANGED <<disk,server,grant,matching,writes,wrong>>
Next == Store \/ Submit \/ Acknowledge \/ Cancel \/ Take \/ ChangeWorker \/ Attempt \/ Recover \/ Report \/ Observe
Spec == Init /\ [][Next]_vars
Once == writes <= 1
RightConversation == ~wrong
Cancelled == server = "cancelled" => writes = 0
NoFalseSuccess == working => server = "delivered" /\ writes = 1
=========================================================================
