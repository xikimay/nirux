import Foundation

/// A CLI provider that can participate in quota continuity.
public enum QuotaProvider: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case claude, codex, agy

    public var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .agy: "Antigravity"
        }
    }

    public var shortName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .agy: "Antigravity"
        }
    }

    public var vendorName: String {
        switch self {
        case .claude: "Anthropic"
        case .codex: "OpenAI"
        case .agy: "Google"
        }
    }
}

/// Per-space quota handoff mode.
public enum QuotaContinuityMode: String, Codable, CaseIterable, Equatable, Sendable {
    case off
    case ask
    case automatic

    public var displayName: String {
        switch self {
        case .off: "Off"
        case .ask: "Ask before continuing"
        case .automatic: "Automatic"
        }
    }
}

/// One allowed destination entry in a space's ordered fallback list.
public struct QuotaContinuityDestination: Codable, Equatable, Hashable, Sendable {
    public let provider: QuotaProvider
    public var model: String?
    /// Required for Antigravity so capacity is verified on the exact model group.
    public var modelGroup: String?

    public init(provider: QuotaProvider, model: String? = nil, modelGroup: String? = nil) {
        self.provider = provider
        self.model = model?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.modelGroup = modelGroup?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    public var displayLabel: String {
        var parts = [provider.displayName]
        if let model { parts.append(model) }
        if let modelGroup { parts.append(modelGroup) }
        return parts.joined(separator: " · ")
    }
}

/// Per-task override over the space's quota policy.
public enum TaskQuotaPreference: String, Codable, Equatable, Sendable {
    case followSpace
    case pinned
}

/// Role of the workspace being evaluated for quota continuity.
public enum QuotaContinuityRole: String, Codable, Equatable, Sendable {
    case local
    case cloud
    case lead
    case kept
    case squad
    case keptSquad
}

/// Effective space-level policy combining mode, ordered destinations and role opt-ins.
public struct QuotaContinuityPolicy: Equatable, Sendable {
    public static let legacyDestinations: [QuotaContinuityDestination] = [
        .init(provider: .claude),
        .init(provider: .codex)
    ]

    public var mode: QuotaContinuityMode
    public var destinations: [QuotaContinuityDestination]
    public var allowsLead: Bool
    public var allowsKept: Bool
    public var allowsSquads: Bool

    public init(
        mode: QuotaContinuityMode,
        destinations: [QuotaContinuityDestination] = Self.legacyDestinations,
        allowsLead: Bool = false,
        allowsKept: Bool = false,
        allowsSquads: Bool = false
    ) {
        self.mode = mode
        self.destinations = Self.normalized(destinations)
        self.allowsLead = allowsLead
        self.allowsKept = allowsKept
        self.allowsSquads = allowsSquads
    }

    /// Preserves legacy binary consent without granting new providers or roles.
    public static func legacy(continueAtPlanLimit: Bool?) -> Self {
        Self(
            mode: continueAtPlanLimit == true ? .automatic : .off,
            destinations: legacyDestinations,
            allowsLead: false,
            allowsKept: false,
            allowsSquads: false
        )
    }

    public static func normalized(_ list: [QuotaContinuityDestination]) -> [QuotaContinuityDestination] {
        var seen = Set<QuotaProvider>()
        var result: [QuotaContinuityDestination] = []
        for item in list where seen.insert(item.provider).inserted {
            result.append(item)
        }
        return result
    }

    public func isRoleAuthorized(_ role: QuotaContinuityRole) -> Bool {
        switch role {
        case .local: true
        case .cloud: false
        case .lead: allowsLead
        case .kept: allowsKept
        case .squad: allowsSquads
        case .keptSquad: allowsKept && allowsSquads
        }
    }
}

/// Pure, deterministic decision engine shared by UI, Lead diagnostics and runtime execution.
public enum QuotaDecisionEngine {
    public enum Phase: String, Codable, Equatable, Sendable {
        case observed, stopping, launched, committed
    }

    public enum Incident: String, Codable, Equatable, Sendable {
        case forecast, network, reset, quota, stale, ambiguous, unsupported
    }

    public enum Safety: String, Codable, Equatable, Sendable {
        case ready, draft, busy, question, effect, delivery, unknown
    }

    public enum PriorState: String, Codable, Equatable, Sendable {
        case running, gone, unknown
    }

    public enum Receipt: String, Codable, Equatable, Sendable {
        case none, uncertain, notSent, accepted, mismatch
    }

    public enum CandidateStatus: String, Codable, Equatable, Sendable {
        case ready, out, unknown, permissions, reserved, forbidden, unsupported
    }

    public struct Candidate: Equatable, Sendable {
        public let destination: QuotaContinuityDestination
        public let status: CandidateStatus
        public let detail: String?

        public init(destination: QuotaContinuityDestination, status: CandidateStatus, detail: String? = nil) {
            self.destination = destination
            self.status = status
            self.detail = detail
        }
    }

    public enum HoldReason: String, Codable, Equatable, Sendable {
        case draft, busy, question, effect, delivery, unknown, journal, stop, capacity, access, queue, unsupported

        public var description: String {
            switch self {
            case .draft: "Send or clear the draft in the original terminal first."
            case .busy: "Waiting for work in the original terminal to finish."
            case .question: "Answer the open question before continuing."
            case .effect: "Verify the last tool’s effects in the original session. It may have run."
            case .delivery: "Waiting for a message already handed to this agent. Check its queue."
            case .unknown: "Background work or session state couldn’t be verified."
            case .journal: "Nirux couldn’t verify the handoff record. Delivery is paused."
            case .stop: "Waiting for the previous worker to exit."
            case .capacity: "Waiting for a fresh reading with room on an allowed destination."
            case .access: "Check account, billing and permissions before changing agents."
            case .queue: "Another task is starting on the preferred destination. Waiting for confirmation."
            case .unsupported: "This CLI doesn’t report enough evidence for automatic handoff. Choose manually."
            }
        }
    }

    public enum Action: Equatable, Sendable {
        case ignore
        case drop
        case stay
        case prepare
        case verify
        case ask
        case hold(HoldReason)
        case start(QuotaContinuityDestination)
        case launch(QuotaContinuityDestination)
        case confirm
        case commit(QuotaContinuityDestination)
        case retry(QuotaContinuityDestination)
        case reconcile
        case recover

        public var code: String {
            switch self {
            case .ignore: "ignore"
            case .drop: "drop"
            case .stay: "stay"
            case .prepare: "prepare"
            case .verify: "verify"
            case .ask: "ask"
            case .hold(let reason): "hold:\(reason.rawValue)"
            case .start(let dest): "start:\(dest.provider.rawValue)"
            case .launch(let dest): "launch:\(dest.provider.rawValue)"
            case .confirm: "confirm"
            case .commit(let dest): "commit:\(dest.provider.rawValue)"
            case .retry(let dest): "retry:\(dest.provider.rawValue)"
            case .reconcile: "reconcile"
            case .recover: "recover"
            }
        }

        public var launchesAgent: Bool {
            switch self {
            case .start, .launch, .retry, .commit: true
            default: false
            }
        }
    }

    public struct Input: Equatable, Sendable {
        public var phase: Phase
        public var incident: Incident
        public var role: QuotaContinuityRole
        public var roleAuthorized: Bool
        public var policy: QuotaContinuityMode
        public var source: QuotaProvider
        public var sameSource: Bool
        public var pinned: Bool
        public var safety: Safety
        public var journalWritable: Bool
        public var alreadyReserved: Bool
        public var prior: PriorState
        public var targetExited: Bool
        public var receipt: Receipt
        public var selected: QuotaContinuityDestination?
        public var candidates: [Candidate]
        public var attempted: [QuotaProvider]
        public var isRelaunch: Bool
        public var allowVerification: Bool

        public init(
            phase: Phase = .observed,
            incident: Incident = .quota,
            role: QuotaContinuityRole = .local,
            roleAuthorized: Bool? = nil,
            policy: QuotaContinuityMode = .automatic,
            source: QuotaProvider = .claude,
            sameSource: Bool = true,
            pinned: Bool = false,
            safety: Safety = .ready,
            journalWritable: Bool = true,
            alreadyReserved: Bool = false,
            prior: PriorState = .running,
            targetExited: Bool = false,
            receipt: Receipt = .none,
            selected: QuotaContinuityDestination? = .init(provider: .codex),
            candidates: [Candidate] = [
                .init(destination: .init(provider: .claude), status: .out),
                .init(destination: .init(provider: .codex), status: .ready),
                .init(destination: .init(provider: .agy, model: "gemini-pro", modelGroup: "Gemini Models"), status: .ready)
            ],
            attempted: [QuotaProvider] = [.claude],
            isRelaunch: Bool = false,
            allowVerification: Bool = false
        ) {
            self.phase = phase
            self.incident = incident
            self.role = role
            self.roleAuthorized = roleAuthorized ?? (role == .local)
            self.policy = policy
            self.source = source
            self.sameSource = sameSource
            self.pinned = pinned
            self.safety = safety
            self.journalWritable = journalWritable
            self.alreadyReserved = alreadyReserved
            self.prior = prior
            self.targetExited = targetExited
            self.receipt = receipt
            self.selected = selected
            self.candidates = candidates
            self.attempted = attempted
            self.isRelaunch = isRelaunch
            self.allowVerification = allowVerification
        }
    }

    public struct SkippedCandidate: Equatable, Sendable {
        public let destination: QuotaContinuityDestination
        public let reason: String

        public init(destination: QuotaContinuityDestination, reason: String) {
            self.destination = destination
            self.reason = reason
        }

        public var line: String { "\(destination.provider.shortName): \(reason)" }
    }

    public struct Result: Equatable, Sendable {
        public let action: Action
        public let reason: String
        public let nextCondition: String
        public let skipped: [SkippedCandidate]

        public var code: String { action.code }

        public init(action: Action, reason: String, nextCondition: String, skipped: [SkippedCandidate] = []) {
            self.action = action
            self.reason = reason
            self.nextCondition = nextCondition
            self.skipped = skipped
        }
    }

    private enum PickOutcome {
        case chosen(QuotaContinuityDestination, [SkippedCandidate])
        case hold(HoldReason, [SkippedCandidate])
    }

    private static func pick(from candidates: [Candidate], excluding excluded: Set<QuotaProvider>) -> PickOutcome {
        var denied = false
        var unsupportedOnly = false
        var sawCapacityGap = false
        var skipped: [SkippedCandidate] = []
        for candidate in candidates {
            if excluded.contains(candidate.destination.provider) { continue }
            switch candidate.status {
            case .reserved:
                return .hold(.queue, skipped)
            case .ready:
                return .chosen(candidate.destination, skipped)
            case .permissions:
                denied = true
                skipped.append(.init(destination: candidate.destination, reason: candidate.detail ?? "access or permissions"))
            case .out:
                sawCapacityGap = true
                skipped.append(.init(destination: candidate.destination, reason: candidate.detail ?? "plan limit full"))
            case .unknown:
                sawCapacityGap = true
                skipped.append(.init(destination: candidate.destination, reason: candidate.detail ?? "no fresh quota reading"))
            case .forbidden:
                skipped.append(.init(destination: candidate.destination, reason: candidate.detail ?? "not allowed in space settings"))
            case .unsupported:
                unsupportedOnly = true
                skipped.append(.init(destination: candidate.destination, reason: candidate.detail ?? "verification unavailable"))
            }
        }
        if denied { return .hold(.access, skipped) }
        if unsupportedOnly && !sawCapacityGap { return .hold(.unsupported, skipped) }
        return .hold(.capacity, skipped)
    }

    public static func decide(_ s: Input) -> Result {
        if s.phase == .committed {
            return Result(action: .ignore, reason: "The handoff is already confirmed.", nextCondition: "None.")
        }
        let roleAllowed = s.role == .local || (s.role != .cloud && s.roleAuthorized)
        let allowed = s.policy == .automatic && roleAllowed && !s.pinned
        let valid = allowed && s.sameSource && s.journalWritable && s.safety == .ready

        if s.phase == .launched {
            if !valid || s.prior != .gone {
                return Result(
                    action: .reconcile,
                    reason: "Conditions changed after launch intent. Check the destination session before taking action.",
                    nextCondition: "Inspect session and release hold manually."
                )
            }
            if s.receipt == .accepted {
                if s.targetExited {
                    return Result(
                        action: .reconcile,
                        reason: "The handover was accepted, then the destination process exited. Check its results locally.",
                        nextCondition: "Inspect workspace and release hold manually."
                    )
                }
                if let selected = s.selected {
                    return Result(
                        action: .commit(selected),
                        reason: "The new \(selected.provider.shortName) conversation accepted the handover.",
                        nextCondition: "Publish route and release paused deliveries."
                    )
                }
                return Result(action: .reconcile, reason: "Missing destination for confirmed launch.", nextCondition: "Inspect session.")
            }
            if s.receipt == .notSent && s.targetExited && s.incident == .quota {
                var excluded = Set(s.attempted)
                if let selected = s.selected { excluded.insert(selected.provider) }
                switch pick(from: s.candidates, excluding: excluded) {
                case .chosen(let next, let skipped):
                    return Result(
                        action: .retry(next),
                        reason: "Launch failed before sending anything. Moving to the next allowed destination.",
                        nextCondition: "Reserve a new attempt for \(next.provider.shortName).",
                        skipped: skipped
                    )
                case .hold(_, let skipped):
                    return Result(
                        action: .recover,
                        reason: "Launch failed before sending and no other destination is ready.",
                        nextCondition: "Wait for a fresh reading or choose another agent manually.",
                        skipped: skipped
                    )
                }
            }
            if s.receipt == .none && !s.targetExited && !s.isRelaunch {
                return Result(
                    action: .confirm,
                    reason: "Waiting for the intended conversation to accept the handover.",
                    nextCondition: "Receive matching conversation receipt."
                )
            }
            return Result(
                action: .reconcile,
                reason: "Delivery could not be confirmed and may already have been received. Never replay blindly.",
                nextCondition: "Inspect the destination session before releasing the hold."
            )
        }

        if s.phase == .stopping {
            if s.isRelaunch || s.prior == .unknown {
                return Result(
                    action: .reconcile,
                    reason: "Nirux restarted or couldn’t verify whether the previous worker exited.",
                    nextCondition: "Verify the previous worker exited before continuing."
                )
            }
            if s.prior != .gone {
                return Result(
                    action: .hold(.stop),
                    reason: HoldReason.stop.description,
                    nextCondition: "Previous worker process exits."
                )
            }
            let excluded = Set(s.attempted)
            if valid, s.incident == .quota, let selected = s.selected,
               case .chosen(let picked, let skipped) = pick(from: s.candidates, excluding: excluded),
               picked == selected {
                return Result(
                    action: .launch(selected),
                    reason: "Previous worker exited and \(selected.provider.shortName) is still verified.",
                    nextCondition: "Record launch intent and start \(selected.provider.shortName).",
                    skipped: skipped
                )
            }
            return Result(
                action: .recover,
                reason: "Conditions changed after stopping the previous worker. No prompt was sent.",
                nextCondition: "Resume or choose an agent manually."
            )
        }

        guard s.phase == .observed else {
            return Result(action: .reconcile, reason: "Unknown handoff phase.", nextCondition: "Inspect handoff state.")
        }
        if s.alreadyReserved {
            return Result(action: .ignore, reason: "A handoff attempt is already reserved for this incident.", nextCondition: "Wait for active attempt.")
        }
        if !s.sameSource {
            return Result(action: .drop, reason: "Signal came from an older process or conversation.", nextCondition: "None.")
        }
        if s.role == .cloud {
            return Result(action: .stay, reason: "This task runs on Nirux Cloud. Resume it locally first.", nextCondition: "Resume Here.")
        }
        if s.pinned {
            return Result(action: .stay, reason: "This task is pinned to its current agent or model.", nextCondition: "Change task preference or continue once manually.")
        }
        if s.policy == .off {
            return Result(action: .stay, reason: "Automatic handoff is off for this space.", nextCondition: "Continue once manually or enable in Space Settings.")
        }
        if s.incident == .forecast {
            return Result(
                action: .prepare,
                reason: "Forecast only. Preparing local summary while the current agent keeps working.",
                nextCondition: "Wait for a confirmed plan limit or user action."
            )
        }
        if s.incident == .network {
            return Result(action: .stay, reason: "A network or service error doesn’t trigger a quota handoff.", nextCondition: "Retry or wait for connection.")
        }
        if s.incident == .reset {
            return Result(action: .stay, reason: "The plan limit has reset or has room again.", nextCondition: "Continue with the current agent.")
        }
        if s.safety == .effect && s.allowVerification {
            return Result(
                action: .verify,
                reason: "Last command’s external effect is unverified. Run a read-only check before continuing.",
                nextCondition: "Complete read-only verification."
            )
        }
        if s.safety != .ready {
            let reason = holdReason(for: s.safety)
            return Result(action: .hold(reason), reason: reason.description, nextCondition: "Resolve safety hold and recheck.")
        }
        if s.incident == .unsupported {
            return Result(
                action: .ask,
                reason: "This CLI doesn’t report a structured turn-end quota proof. Choose manually to continue once.",
                nextCondition: "User chooses a destination manually."
            )
        }
        if s.incident == .stale || s.incident == .ambiguous {
            return Result(
                action: .ask,
                reason: s.incident == .ambiguous
                    ? "The turn error and aggregate plan meter disagree. Choose manually whether to continue once."
                    : "The plan reading is stale or unconfirmed. Wait for a fresh reading or choose manually.",
                nextCondition: "Fresh quota reading or explicit user approval."
            )
        }
        if !allowed {
            let reason = s.policy == .ask
                ? "This space asks before continuing with another agent."
                : "This role requires its own explicit opt-in before automatic handoff."
            return Result(action: .ask, reason: reason, nextCondition: "Review preview and approve once, or enable in Space Settings.")
        }
        if !s.journalWritable {
            return Result(action: .hold(.journal), reason: HoldReason.journal.description, nextCondition: "Fix state folder permissions.")
        }

        switch pick(from: s.candidates, excluding: Set(s.attempted)) {
        case .chosen(let next, let skipped):
            return Result(
                action: .start(next),
                reason: "Plan limit confirmed. Ready to continue with \(next.provider.shortName).",
                nextCondition: "Reserve attempt and stop current worker.",
                skipped: skipped
            )
        case .hold(let reason, let skipped):
            return Result(
                action: .hold(reason),
                reason: reason.description,
                nextCondition: reason == .queue ? "Wait for active handoff to confirm." : "Recheck after quota reset or fresh reading.",
                skipped: skipped
            )
        }
    }

    private static func holdReason(for safety: Safety) -> HoldReason {
        switch safety {
        case .ready: .unknown
        case .draft: .draft
        case .busy: .busy
        case .question: .question
        case .effect: .effect
        case .delivery: .delivery
        case .unknown: .unknown
        }
    }
}

/// Multi-task arbitration: avoids stampedes and prevents one space from monopolizing recoveries.
public enum QuotaArbiter {
    public struct Entry: Equatable, Sendable {
        public let taskID: String
        public let spaceID: String
        public let destination: QuotaProvider
        public let waitingSince: TimeInterval

        public init(taskID: String, spaceID: String, destination: QuotaProvider, waitingSince: TimeInterval) {
            self.taskID = taskID
            self.spaceID = spaceID
            self.destination = destination
            self.waitingSince = waitingSince
        }
    }

    /// Selects at most one waiting task per destination provider that has no active reservation.
    /// Priority: foreground task first, then spaces other than the one last served on that
    /// provider (fair round-robin across spaces), then oldest waiting task.
    public static func selectNext(
        waiting: [Entry],
        activeDestinations: Set<QuotaProvider>,
        activeTaskID: String?,
        lastServedSpace: [QuotaProvider: String]
    ) -> [Entry] {
        let grouped = Dictionary(grouping: waiting.filter { !activeDestinations.contains($0.destination) }, by: \.destination)
        var picked: [Entry] = []
        for provider in QuotaProvider.allCases {
            guard let candidates = grouped[provider], !candidates.isEmpty else { continue }
            let lastSpace = lastServedSpace[provider]
            let best = candidates.min { lhs, rhs in
                let lhsFront = lhs.taskID == activeTaskID
                let rhsFront = rhs.taskID == activeTaskID
                if lhsFront != rhsFront { return lhsFront }
                let lhsFair = lastSpace.map { lhs.spaceID != $0 } ?? true
                let rhsFair = lastSpace.map { rhs.spaceID != $0 } ?? true
                if lhsFair != rhsFair { return lhsFair }
                if lhs.waitingSince != rhs.waitingSince { return lhs.waitingSince < rhs.waitingSince }
                return lhs.taskID < rhs.taskID
            }
            if let best { picked.append(best) }
        }
        return picked
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
