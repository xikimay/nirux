------------------------- MODULE DirectDelivery -------------------------
\* Models: Sources/Nirux/Views/NiruxShellView+Direct.swift, NiruxCore/Sources/NiruxCore/PhoneOutbox.swift, Apps/iOS/Nirux/Model/DirectMessages.swift
EXTENDS Naturals
CONSTANT Replay, Retarget, Regress, Stale, Blind
VARIABLES disk, server, grant, matching, writes, wrong, working, images, leaked
VARIABLES confirmed, journal, shown, taken
transport == <<disk,server,grant,matching,writes,wrong,working>>
proof == <<confirmed,journal,shown>>
vars == <<transport,images,leaked,proof,taken>>

Init ==
  /\ disk = "draft" /\ server = "empty" /\ grant = FALSE
  /\ matching = TRUE /\ writes = 0 /\ wrong = FALSE /\ working = FALSE
  /\ images = 0 /\ leaked = FALSE
  /\ confirmed = 0 /\ journal = 0 /\ shown = 0 /\ taken = FALSE

Store ==
  /\ disk = "draft" /\ disk' = "outbox"
  /\ UNCHANGED <<server,grant,matching,writes,wrong,working>>
Upload ==
  /\ disk = "outbox" /\ server = "empty" /\ images < 2
  /\ matching \/ Stale
  /\ images' = images + 1 /\ leaked' = (leaked \/ ~matching)
  /\ UNCHANGED <<transport,proof,taken>>
Submit ==
  /\ disk = "outbox" /\ server = "empty" /\ images = 2 /\ matching
  /\ server' = "queued"
  /\ UNCHANGED <<disk,grant,matching,writes,wrong,working>>
Acknowledge ==
  /\ disk = "outbox" /\ server # "empty" /\ disk' = "recorded"
  /\ UNCHANGED <<server,grant,matching,writes,wrong,working>>
\* One UUID. A refused POST can have a receipt without a journal entry.
Decline ==
  /\ disk = "outbox" /\ server = "empty" /\ images = 2
  /\ server' = "refused" /\ disk' = "recorded"
  /\ UNCHANGED <<grant,matching,writes,wrong,working>>
Resolve ==
  /\ disk = "recorded" /\ server = "refused"
  /\ disk' \in (IF Replay THEN {"outbox","deleted"} ELSE {"saved","deleted"})
  /\ UNCHANGED <<server,grant,matching,writes,wrong,working>>
Cancel ==
  /\ disk # "draft" /\ server \in {"empty","queued"}
  /\ server' = "cancelled"
  /\ UNCHANGED <<disk,grant,matching,writes,wrong,working>>
Take ==
  /\ server = "queued" /\ matching /\ grant' = TRUE
  /\ server' = "claimed"
  /\ UNCHANGED <<disk,matching,writes,wrong,working>>
\* The same session in a new process breaks the match. A network outage stutters.
ChangeWorker ==
  /\ matching' = FALSE
  /\ UNCHANGED <<disk,server,grant,writes,wrong,working>>
Attempt ==
  /\ grant /\ (matching \/ Retarget) /\ writes < 2
  /\ grant' = FALSE /\ writes' = writes + 1 /\ wrong' = ~matching
  /\ UNCHANGED <<disk,server,matching,working>>
\* The agent takes the text typed, or never does: Claude drops an Enter that
\* comes while it reads a picture. Codex at work says nothing of it: its Enter
\* counts as this step.
Accept ==
  /\ writes > 0 /\ ~taken /\ taken' = TRUE
  /\ UNCHANGED <<transport,images,leaked,proof>>
Recover ==
  /\ server = "claimed" /\ grant' = FALSE
  /\ server' = IF Replay THEN "queued" ELSE "uncertain"
  /\ UNCHANGED <<disk,matching,writes,wrong,working>>
Report ==
  /\ server = "claimed" /\ writes > 0 /\ (taken \/ Blind) /\ server' = "delivered"
  /\ UNCHANGED <<disk,grant,matching,writes,wrong,working>>
Observe ==
  /\ server = "delivered" /\ taken /\ matching /\ working' = TRUE
  /\ UNCHANGED <<disk,server,grant,matching,writes,wrong>>
\* A response and the journal describe prefixes of the same handoff.
Progress == CASE working -> 4 [] server = "delivered" -> 3
              [] server = "claimed" -> 2 [] server = "queued" -> 1 [] OTHER -> 0
Response ==
  /\ confirmed < Progress /\ confirmed' = Progress /\ shown' = Progress
  /\ UNCHANGED journal
ReadJournal ==
  /\ journal < Progress /\ journal' = journal + 1
  /\ shown' = IF Regress \/ journal' >= confirmed THEN journal' ELSE confirmed
  /\ UNCHANGED confirmed
Next ==
  \/ Upload \/ Accept
  \/ /\ Store \/ Submit \/ Acknowledge \/ Decline \/ Resolve \/ Cancel \/ Take \/ ChangeWorker \/ Attempt \/ Recover \/ Report \/ Observe
     /\ UNCHANGED <<images,leaked,proof,taken>>
  \/ /\ Response \/ ReadJournal
     /\ UNCHANGED <<transport,images,leaked,taken>>
Spec == Init /\ [][Next]_vars
Once == writes <= 1
RightConversation == ~wrong
Cancelled == server = "cancelled" => writes = 0
NoFalseSuccess == working => server = "delivered" /\ writes = 1
DeliveredIsTaken == server = "delivered" => taken
NoStaleUploads == ~leaked
RefusalIsFinal == server = "refused" => disk # "outbox"
KeepReceipt == shown >= confirmed /\ shown >= journal
=========================================================================
