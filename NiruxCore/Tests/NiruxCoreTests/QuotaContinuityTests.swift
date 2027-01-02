import Foundation
import Testing
@testable import NiruxCore

@Suite("QuotaContinuity")
struct QuotaContinuityTests {
    private static let claude = QuotaContinuityDestination(provider: .claude)
    private static let codex = QuotaContinuityDestination(provider: .codex)
    private static let agy = QuotaContinuityDestination(provider: .agy, model: "gemini-pro", modelGroup: "Gemini Models")

    private func makeInput(
        phase: QuotaDecisionEngine.Phase = .observed,
        incident: QuotaDecisionEngine.Incident = .quota,
        role: QuotaContinuityRole = .local,
        roleAuthorized: Bool? = nil,
        policy: QuotaContinuityMode = .automatic,
        source: QuotaProvider = .claude,
        sameSource: Bool = true,
        pinned: Bool = false,
        safety: QuotaDecisionEngine.Safety = .ready,
        journalWritable: Bool = true,
        alreadyReserved: Bool = false,
        prior: QuotaDecisionEngine.PriorState = .running,
        targetExited: Bool = false,
        receipt: QuotaDecisionEngine.Receipt = .none,
        selected: QuotaContinuityDestination? = codex,
        codexStatus: QuotaDecisionEngine.CandidateStatus = .ready,
        agyStatus: QuotaDecisionEngine.CandidateStatus = .ready,
        claudeStatus: QuotaDecisionEngine.CandidateStatus = .out,
        attempted: [QuotaProvider] = [.claude],
        isRelaunch: Bool = false,
        allowVerification: Bool = false
    ) -> QuotaDecisionEngine.Input {
        QuotaDecisionEngine.Input(
            phase: phase,
            incident: incident,
            role: role,
            roleAuthorized: roleAuthorized,
            policy: policy,
            source: source,
            sameSource: sameSource,
            pinned: pinned,
            safety: safety,
            journalWritable: journalWritable,
            alreadyReserved: alreadyReserved,
            prior: prior,
            targetExited: targetExited,
            receipt: receipt,
            selected: selected,
            candidates: [
                .init(destination: Self.claude, status: claudeStatus),
                .init(destination: Self.codex, status: codexStatus),
                .init(destination: Self.agy, status: agyStatus)
            ],
            attempted: attempted,
            isRelaunch: isRelaunch,
            allowVerification: allowVerification
        )
    }

    @Test("All 60 design decision cases match expected codes")
    func allSixtyDesignCases() {
        let cases: [(String, QuotaDecisionEngine.Input, String)] = [
            ("01", makeInput(incident: .forecast, safety: .busy), "prepare"),
            ("02", makeInput(incident: .network), "stay"),
            ("03", makeInput(incident: .ambiguous), "ask"),
            ("04", makeInput(), "start:codex"),
            ("05", makeInput(sameSource: false), "drop"),
            ("06", makeInput(codexStatus: .unknown, agyStatus: .forbidden), "hold:capacity"),
            ("07", makeInput(codexStatus: .out, agyStatus: .out), "hold:capacity"),
            ("08", makeInput(codexStatus: .out), "start:agy"),
            ("09", makeInput(codexStatus: .permissions, agyStatus: .forbidden), "hold:access"),
            ("10", makeInput(safety: .draft), "hold:draft"),
            ("11", makeInput(safety: .question), "hold:question"),
            ("12", makeInput(safety: .busy), "hold:busy"),
            ("13", makeInput(safety: .unknown), "hold:unknown"),
            ("14", makeInput(pinned: true), "stay"),
            ("15", makeInput(policy: .ask), "ask"),
            ("16", makeInput(policy: .off), "stay"),
            ("17", makeInput(journalWritable: false), "hold:journal"),
            ("18", makeInput(phase: .stopping, prior: .running), "hold:stop"),
            ("19", makeInput(phase: .stopping, policy: .off, prior: .gone), "recover"),
            ("20", makeInput(phase: .stopping, prior: .gone), "launch:codex"),
            ("21", makeInput(phase: .stopping, prior: .gone, codexStatus: .out), "recover"),
            ("22", makeInput(phase: .launched, prior: .gone, receipt: .none), "confirm"),
            ("23", makeInput(phase: .launched, prior: .gone, receipt: .uncertain), "reconcile"),
            ("24", makeInput(phase: .launched, prior: .gone, receipt: .accepted), "commit:codex"),
            ("25", makeInput(phase: .launched, prior: .gone, receipt: .mismatch), "reconcile"),
            ("26", makeInput(phase: .launched, prior: .gone, receipt: .uncertain, isRelaunch: true), "reconcile"),
            ("27", makeInput(phase: .launched, prior: .gone, targetExited: true, receipt: .notSent), "retry:agy"),
            ("28", makeInput(phase: .launched, prior: .gone, targetExited: true, receipt: .uncertain), "reconcile"),
            ("29", makeInput(phase: .committed, prior: .gone), "ignore"),
            ("30", makeInput(phase: .committed, incident: .reset, prior: .gone), "ignore"),
            ("31", makeInput(alreadyReserved: true), "ignore"),
            ("32", makeInput(role: .lead), "ask"),
            ("33", makeInput(role: .keptSquad), "ask"),
            ("34", makeInput(role: .cloud), "stay"),
            ("35", makeInput(codexStatus: .out, agyStatus: .unknown), "hold:capacity"),
            ("36", makeInput(source: .codex, attempted: [.claude, .codex]), "start:agy"),
            ("37", makeInput(source: .agy, attempted: [.claude, .codex, .agy]), "hold:capacity"),
            ("38", makeInput(incident: .reset), "stay"),
            ("39", makeInput(codexStatus: .reserved), "hold:queue"),
            ("40", makeInput(incident: .stale), "ask"),
            ("41", makeInput(safety: .effect), "hold:effect"),
            ("42", makeInput(phase: .launched, sameSource: false, prior: .gone, receipt: .accepted), "reconcile"),
            ("43", makeInput(policy: .off, codexStatus: .out, agyStatus: .out), "stay"),
            ("44", makeInput(phase: .launched, source: .codex, prior: .gone, receipt: .accepted, selected: Self.agy, attempted: [.claude, .codex]), "commit:agy"),
            ("45", makeInput(safety: .effect, allowVerification: true), "verify"),
            ("46", makeInput(phase: .stopping, prior: .unknown, isRelaunch: true), "reconcile"),
            ("47", makeInput(phase: .launched, prior: .gone, targetExited: true, receipt: .notSent, agyStatus: .forbidden), "recover"),
            ("48", makeInput(phase: .launched, policy: .off, prior: .gone, receipt: .accepted), "reconcile"),
            ("49", makeInput(phase: .launched, policy: .off, prior: .gone, receipt: .none), "reconcile"),
            ("50", makeInput(codexStatus: .unknown), "start:agy"),
            ("51", makeInput(incident: .network, codexStatus: .unknown, agyStatus: .unknown), "stay"),
            ("52", makeInput(role: .squad), "ask"),
            ("53", makeInput(role: .kept, policy: .off), "stay"),
            ("54", makeInput(phase: .committed, prior: .gone, isRelaunch: true), "ignore"),
            ("55", makeInput(codexStatus: .reserved, agyStatus: .out), "hold:queue"),
            ("56", makeInput(codexStatus: .unknown, agyStatus: .out), "hold:capacity"),
            ("57", makeInput(phase: .launched, prior: .gone, targetExited: true, receipt: .accepted), "reconcile"),
            ("58", makeInput(phase: .stopping, incident: .reset, prior: .gone), "recover"),
            ("59", makeInput(phase: .launched, prior: .gone, isRelaunch: true), "reconcile"),
            ("60", makeInput(phase: .launched, source: .codex, prior: .gone, targetExited: true, receipt: .notSent, selected: Self.agy, attempted: [.claude, .codex]), "recover")
        ]
        #expect(cases.count == 60)
        for (id, input, expected) in cases {
            let result = QuotaDecisionEngine.decide(input)
            #expect(result.code == expected, "Case \(id) expected \(expected), got \(result.code)")
        }
    }

    @Test("Four reference lifecycle traces match expected sequence")
    func fourLifecycleTraces() {
        // Trace 1: forecast -> draft hold -> start -> stop -> launch -> confirm -> commit -> reset ignored
        var s = makeInput(incident: .forecast, safety: .busy)
        #expect(QuotaDecisionEngine.decide(s).code == "prepare")
        s.incident = .quota; s.safety = .draft
        #expect(QuotaDecisionEngine.decide(s).code == "hold:draft")
        s.safety = .ready
        #expect(QuotaDecisionEngine.decide(s).code == "start:codex")
        s.phase = .stopping; s.prior = .running
        #expect(QuotaDecisionEngine.decide(s).code == "hold:stop")
        s.prior = .gone
        #expect(QuotaDecisionEngine.decide(s).code == "launch:codex")
        s.phase = .launched; s.receipt = .none
        #expect(QuotaDecisionEngine.decide(s).code == "confirm")
        s.receipt = .accepted
        #expect(QuotaDecisionEngine.decide(s).code == "commit:codex")
        s.phase = .committed; s.incident = .reset
        #expect(QuotaDecisionEngine.decide(s).code == "ignore")

        // Trace 2: uncertain send survives relaunch and commits only on matching receipt
        s = makeInput()
        #expect(QuotaDecisionEngine.decide(s).code == "start:codex")
        s.phase = .stopping; s.prior = .gone
        #expect(QuotaDecisionEngine.decide(s).code == "launch:codex")
        s.phase = .launched; s.receipt = .uncertain
        #expect(QuotaDecisionEngine.decide(s).code == "reconcile")
        s.isRelaunch = true
        #expect(QuotaDecisionEngine.decide(s).code == "reconcile")
        s.receipt = .accepted
        #expect(QuotaDecisionEngine.decide(s).code == "commit:codex")

        // Trace 3: clean notSent failure falls back to verified agy without looping
        s = makeInput()
        #expect(QuotaDecisionEngine.decide(s).code == "start:codex")
        s.phase = .stopping; s.prior = .gone
        #expect(QuotaDecisionEngine.decide(s).code == "launch:codex")
        s.phase = .launched; s.receipt = .notSent; s.targetExited = true
        #expect(QuotaDecisionEngine.decide(s).code == "retry:agy")
        s.phase = .stopping; s.attempted = [.claude, .codex]; s.selected = Self.agy
        #expect(QuotaDecisionEngine.decide(s).code == "launch:agy")
        s.phase = .launched; s.receipt = .accepted; s.targetExited = false
        #expect(QuotaDecisionEngine.decide(s).code == "commit:agy")

        // Trace 4: capacity hold -> agy becomes ready -> revoked during stopping -> recover
        s = makeInput(codexStatus: .out, agyStatus: .unknown)
        #expect(QuotaDecisionEngine.decide(s).code == "hold:capacity")
        s = makeInput(codexStatus: .out, agyStatus: .ready)
        #expect(QuotaDecisionEngine.decide(s).code == "start:agy")
        s.phase = .stopping; s.selected = Self.agy; s.prior = .gone; s.policy = .off
        #expect(QuotaDecisionEngine.decide(s).code == "recover")
    }

    @Test("Safety invariants hold across phase, incident, policy, role, safety and receipt grid")
    func invariantGrid() {
        var checked = 0
        for phase in [QuotaDecisionEngine.Phase.observed, .stopping, .launched, .committed] {
            for incident in [QuotaDecisionEngine.Incident.forecast, .network, .reset, .quota, .stale, .ambiguous, .unsupported] {
                for policy in [QuotaContinuityMode.automatic, .ask, .off] {
                    for role in [QuotaContinuityRole.local, .cloud, .lead, .kept, .squad, .keptSquad] {
                        for safety in [QuotaDecisionEngine.Safety.ready, .draft, .busy, .question, .effect, .delivery, .unknown] {
                            for prior in [QuotaDecisionEngine.PriorState.gone, .running, .unknown] {
                                for receipt in [QuotaDecisionEngine.Receipt.none, .uncertain, .notSent, .accepted, .mismatch] {
                                    for targetExited in [true, false] {
                                        for codexStatus in [QuotaDecisionEngine.CandidateStatus.ready, .out, .unknown, .permissions, .reserved, .forbidden] {
                                            let input = makeInput(
                                                phase: phase, incident: incident, role: role, policy: policy,
                                                safety: safety, prior: prior, targetExited: targetExited,
                                                receipt: receipt, codexStatus: codexStatus
                                            )
                                            let out = QuotaDecisionEngine.decide(input)
                                            if out.action.launchesAgent {
                                                #expect(policy == .automatic && role == .local && safety == .ready)
                                                switch out.action {
                                                case .start(let dest), .launch(let dest):
                                                    #expect(!input.attempted.contains(dest.provider))
                                                    #expect(incident == .quota)
                                                    if phase != .observed { #expect(prior == .gone) }
                                                case .retry(let dest):
                                                    #expect(phase == .launched && prior == .gone && receipt == .notSent && targetExited)
                                                    #expect(dest.provider != input.selected?.provider)
                                                    #expect(!input.attempted.contains(dest.provider))
                                                case .commit(let dest):
                                                    #expect(phase == .launched && prior == .gone && receipt == .accepted && !targetExited)
                                                    #expect(dest == input.selected)
                                                default: break
                                                }
                                            }
                                            if phase == .committed { #expect(out.action == .ignore) }
                                            if phase == .launched && receipt == .accepted && targetExited { #expect(out.action == .reconcile) }
                                            if phase == .launched && (receipt == .mismatch || receipt == .uncertain) { #expect(out.action == .reconcile) }
                                            if role == .cloud && phase == .observed { #expect(out.action == .stay) }
                                            checked += 1
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        #expect(checked > 500_000)
    }

    @Test("Authorized non-local roles pass when explicitly opted in, while cloud stays exclusive")
    func authorizedRolesAndLegacyPolicy() {
        let legacyOn = QuotaContinuityPolicy.legacy(continueAtPlanLimit: true)
        #expect(legacyOn.mode == .automatic)
        #expect(legacyOn.destinations.map(\.provider) == [.claude, .codex])
        #expect(!legacyOn.allowsLead && !legacyOn.allowsKept && !legacyOn.allowsSquads)

        let legacyOff = QuotaContinuityPolicy.legacy(continueAtPlanLimit: false)
        #expect(legacyOff.mode == .off)

        #expect(QuotaDecisionEngine.decide(makeInput(role: .lead, roleAuthorized: false)).code == "ask")
        #expect(QuotaDecisionEngine.decide(makeInput(role: .lead, roleAuthorized: true)).code == "start:codex")
        #expect(QuotaDecisionEngine.decide(makeInput(role: .kept, roleAuthorized: true)).code == "start:codex")
        #expect(QuotaDecisionEngine.decide(makeInput(role: .squad, roleAuthorized: true)).code == "start:codex")
        #expect(QuotaDecisionEngine.decide(makeInput(role: .keptSquad, roleAuthorized: true)).code == "start:codex")
        #expect(QuotaDecisionEngine.decide(makeInput(role: .cloud, roleAuthorized: true)).code == "stay")
        #expect(QuotaDecisionEngine.decide(makeInput(incident: .unsupported)).code == "ask")
    }

    @Test("Arbiter prioritizes foreground, balances spaces and prevents per-destination stampedes")
    func arbiterFairnessAndAntiStampede() {
        let waiting = [
            QuotaArbiter.Entry(taskID: "a1", spaceID: "spaceA", destination: .codex, waitingSince: 10),
            QuotaArbiter.Entry(taskID: "a2", spaceID: "spaceA", destination: .codex, waitingSince: 11),
            QuotaArbiter.Entry(taskID: "b1", spaceID: "spaceB", destination: .codex, waitingSince: 20),
            QuotaArbiter.Entry(taskID: "c1", spaceID: "spaceB", destination: .agy, waitingSince: 15)
        ]
        // Foreground wins even if newer
        let frontPick = QuotaArbiter.selectNext(waiting: waiting, activeDestinations: [], activeTaskID: "b1", lastServedSpace: [:])
        #expect(frontPick.map(\.taskID) == ["b1", "c1"])

        // When spaceA was just served on codex and nothing is foreground, spaceB gets the next turn
        let fairPick = QuotaArbiter.selectNext(waiting: waiting, activeDestinations: [], activeTaskID: nil, lastServedSpace: [.codex: "spaceA"])
        #expect(fairPick.map(\.taskID) == ["b1", "c1"])

        // When codex already has an active reservation, nothing else starts on codex
        let busyPick = QuotaArbiter.selectNext(waiting: waiting, activeDestinations: [.codex], activeTaskID: "a1", lastServedSpace: [:])
        #expect(busyPick.map(\.taskID) == ["c1"])
    }
}
