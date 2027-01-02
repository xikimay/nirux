----------------------------- MODULE QuotaTransfer -----------------------------
\* Models: Sources/Nirux/Model/QuotaTransfer.swift
\* Models: Sources/Nirux/Views/NiruxShellView+QuotaTransfer.swift
\* Models: Sources/Nirux/Views/NiruxShellView+TaskResume.swift
\* Models: Sources/Nirux/Views/NiruxShellView+QuotaHandoff.swift
EXTENDS Naturals
CONSTANTS TrustPID, Replay, FallbackOnUncertain, AllowLoop
VARIABLES phase, source, target, sentCodex, sentAgy, sentClaude, receipt, consent, route, crashed, uncertainCodex
vars == <<phase, source, target, sentCodex, sentAgy, sentClaude, receipt, consent, route, crashed, uncertainCodex>>

Init ==
    /\ phase = "ready"
    /\ source = TRUE
    /\ target = "codex"
    /\ sentCodex = 0
    /\ sentAgy = 0
    /\ sentClaude = 0
    /\ receipt = FALSE
    /\ consent = TRUE
    /\ route = FALSE
    /\ crashed = FALSE
    /\ uncertainCodex = FALSE

Reserve ==
    /\ phase = "ready"
    /\ consent
    /\ phase' = "stopping"
    /\ UNCHANGED <<source, target, sentCodex, sentAgy, sentClaude, receipt, consent, route, crashed, uncertainCodex>>

Stop ==
    /\ phase = "stopping"
    /\ source
    /\ source' = FALSE
    /\ UNCHANGED <<phase, target, sentCodex, sentAgy, sentClaude, receipt, consent, route, crashed, uncertainCodex>>

Intent ==
    /\ phase = "stopping"
    /\ ~source
    /\ consent
    /\ phase' = "launching"
    /\ UNCHANGED <<source, target, sentCodex, sentAgy, sentClaude, receipt, consent, route, crashed, uncertainCodex>>

Launch ==
    /\ phase = "launching"
    /\ phase' = "running"
    /\ sentCodex' = IF target = "codex" THEN sentCodex + 1 ELSE sentCodex
    /\ sentAgy' = IF target = "agy" THEN sentAgy + 1 ELSE sentAgy
    /\ sentClaude' = IF target = "claude" THEN sentClaude + 1 ELSE sentClaude
    /\ UNCHANGED <<source, target, receipt, consent, route, crashed, uncertainCodex>>

\* Clean pre-send failure on Codex (notSent, process exited): may fall back to Agy (or buggy loop back to Claude).
FailBeforeSend ==
    /\ phase = "stopping"
    /\ ~source
    /\ target = "codex"
    /\ sentCodex = 0
    /\ consent
    /\ target' = IF AllowLoop THEN "claude" ELSE "agy"
    /\ UNCHANGED <<phase, source, sentCodex, sentAgy, sentClaude, receipt, consent, route, crashed, uncertainCodex>>

\* Buggy fallback to Agy after Codex delivery became uncertain.
UncertainFallback ==
    /\ FallbackOnUncertain
    /\ phase = "uncertain"
    /\ target = "codex"
    /\ uncertainCodex
    /\ consent
    /\ target' = "agy"
    /\ phase' = "launching"
    /\ UNCHANGED <<source, sentCodex, sentAgy, sentClaude, receipt, consent, route, crashed, uncertainCodex>>

Receipt ==
    /\ phase \in {"running", "uncertain"}
    /\ ((target = "codex" /\ sentCodex = 1) \/ (target = "agy" /\ sentAgy = 1) \/ (target = "claude" /\ sentClaude = 1))
    /\ consent
    /\ phase' = "accepted"
    /\ receipt' = TRUE
    /\ UNCHANGED <<source, target, sentCodex, sentAgy, sentClaude, consent, route, crashed, uncertainCodex>>

Publish ==
    /\ (phase = "accepted" \/ (TrustPID /\ phase = "running"))
    /\ consent
    /\ route' = TRUE
    /\ phase' = "committed"
    /\ UNCHANGED <<source, target, sentCodex, sentAgy, sentClaude, receipt, consent, crashed, uncertainCodex>>

Revoke ==
    /\ consent
    /\ consent' = FALSE
    /\ UNCHANGED <<phase, source, target, sentCodex, sentAgy, sentClaude, receipt, route, crashed, uncertainCodex>>

Crash ==
    /\ ~crashed
    /\ crashed' = TRUE
    /\ uncertainCodex' = IF target = "codex" /\ phase \in {"launching", "running", "accepted"} THEN TRUE ELSE uncertainCodex
    /\ phase' = CASE phase = "stopping" -> "stopped"
                  [] phase \in {"launching", "running", "accepted"} -> IF Replay THEN "ready" ELSE "uncertain"
                  [] OTHER -> phase
    /\ UNCHANGED <<source, target, sentCodex, sentAgy, sentClaude, receipt, consent, route>>

Next == Reserve \/ Stop \/ Intent \/ Launch \/ FailBeforeSend \/ UncertainFallback \/ Receipt \/ Publish \/ Revoke \/ Crash
Spec == Init /\ [][Next]_vars

Exclusive == (sentCodex + sentAgy + sentClaude) > 0 => ~source
Accepted == route => receipt
Once == sentCodex <= 1 /\ sentAgy <= 1 /\ sentClaude <= 1
NoFallbackWhenUncertain == uncertainCodex => sentAgy = 0
NoLoop == sentClaude = 0
=============================================================================
