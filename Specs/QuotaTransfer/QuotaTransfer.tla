----------------------------- MODULE QuotaTransfer -----------------------------
\* Models: Sources/Nirux/Model/QuotaTransfer.swift
\* Models: Sources/Nirux/Views/NiruxShellView+QuotaTransfer.swift
\* Models: Sources/Nirux/Views/NiruxShellView+TaskResume.swift
EXTENDS Naturals
CONSTANTS TrustPID, Replay
VARIABLES phase, source, sent, receipt, consent, route, crashed
vars == <<phase, source, sent, receipt, consent, route, crashed>>

Init == /\ phase = "ready" /\ source = TRUE /\ sent = 0 /\ receipt = FALSE /\ consent = TRUE /\ route = FALSE /\ crashed = FALSE
Reserve == /\ phase = "ready" /\ consent /\ phase' = "stopping"
           /\ UNCHANGED <<source, sent, receipt, consent, route, crashed>>
Stop == /\ phase = "stopping" /\ source /\ source' = FALSE
        /\ UNCHANGED <<phase, sent, receipt, consent, route, crashed>>
Intent == /\ phase = "stopping" /\ ~source /\ consent /\ phase' = "launching"
          /\ UNCHANGED <<source, sent, receipt, consent, route, crashed>>
Launch == /\ phase = "launching" /\ phase' = "running" /\ sent' = sent + 1
          /\ UNCHANGED <<source, receipt, consent, route, crashed>>
Receipt == /\ phase \in {"running", "uncertain"} /\ sent = 1 /\ consent
           /\ phase' = "accepted" /\ receipt' = TRUE
           /\ UNCHANGED <<source, sent, consent, route, crashed>>
Publish == /\ phase = "accepted" \/ (TrustPID /\ phase = "running")
           /\ consent /\ route' = TRUE /\ phase' = "committed"
           /\ UNCHANGED <<source, sent, receipt, consent, crashed>>
Revoke == /\ consent /\ consent' = FALSE /\ UNCHANGED <<phase, source, sent, receipt, route, crashed>>
Crash == /\ ~crashed /\ crashed' = TRUE
         /\ phase' = CASE phase = "stopping" -> "stopped"
                       [] phase \in {"launching", "running", "accepted"} -> IF Replay THEN "ready" ELSE "uncertain"
                       [] OTHER -> phase
         /\ UNCHANGED <<source, sent, receipt, consent, route>>
Next == Reserve \/ Stop \/ Intent \/ Launch \/ Receipt \/ Publish \/ Revoke \/ Crash
Spec == Init /\ [][Next]_vars
Exclusive == sent > 0 => ~source
Accepted == route => receipt
Once == sent <= 1
=============================================================================
