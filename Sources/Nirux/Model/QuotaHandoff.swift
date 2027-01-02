import Foundation

/// An agent going on with a task around a plan limit, judged from `PlanStanding`
/// and exact destination rules: a task budget, a heavy context or an overloaded
/// service never makes one.
struct QuotaHandoff: Hashable, Codable {
    let from: CodingAgent
    let to: CodingAgent
    /// When the limit fills at its pace; nil: it is full.
    let stopsAt: TimeInterval?
    let resetsAt: TimeInterval?
    /// The full limit has no recent reading: only the user may choose it.
    let sourceIsUnread: Bool
    /// No recent reading says the destination has room: only the user may choose it.
    let targetIsUnread: Bool
    let window: String?
    /// Optional explicit model for the destination (required for verified Antigravity handoffs).
    var targetModel: String? = nil
    /// Verified Antigravity model group when targeting `.agy`.
    var targetModelGroup: String? = nil

    init(
        from: CodingAgent, to: CodingAgent, stopsAt: TimeInterval?, resetsAt: TimeInterval?,
        sourceIsUnread: Bool, targetIsUnread: Bool, window: String?,
        targetModel: String? = nil, targetModelGroup: String? = nil
    ) {
        self.from = from
        self.to = to
        self.stopsAt = stopsAt
        self.resetsAt = resetsAt
        self.sourceIsUnread = sourceIsUnread
        self.targetIsUnread = targetIsUnread
        self.window = window
        self.targetModel = targetModel
        self.targetModelGroup = targetModelGroup
    }

    /// Both read lately: the limit is full, and the destination has verified room.
    var isCertain: Bool { stopsAt == nil && !sourceIsUnread && !targetIsUnread }

    /// Nil while `agent` has nothing to fear, or the other one is stopped,
    /// about to stop, or nearly full too.
    init?(from agent: CodingAgent, standings: [PlanStanding]) {
        guard let other = Self.other(agent),
              let handoff = Self(from: agent, to: QuotaContinuityDestination(provider: other == .claude ? .claude : .codex), standings: standings, now: Date().timeIntervalSince1970)
        else { return nil }
        self = handoff
    }

    /// Evaluates a handoff from `agent` toward a specific `destination`.
    init?(
        from agent: CodingAgent, to destination: QuotaContinuityDestination, standings: [PlanStanding], now: TimeInterval
    ) {
        let target = CodingAgent(destination.provider)
        guard target != agent, let source = standings.first(where: { $0.agent == agent }) else { return nil }
        switch source.outlook {
        case .fine: return nil
        case .stops(let at):
            guard source.leading?.stale == false else { return nil }
            stopsAt = at
        case .out: stopsAt = nil
        }
        if target == .agy {
            let reading = standings.first { $0.agent == .agy }?.agyQuota
            if let reading, let group = reading.verifiedGroup(forModel: destination.model, configuredGroup: destination.modelGroup) {
                switch reading.groupCapacity(group, now: now) {
                case .out, .disabled: return nil
                case .ready:
                    targetIsUnread = false
                    targetModelGroup = group
                case .stale, .resetNeedsRecheck, .unknownGroup:
                    targetIsUnread = true
                    targetModelGroup = group
                }
            } else if let reading, let configured = destination.modelGroup,
                      case .out = reading.groupCapacity(configured, now: now) {
                return nil
            } else {
                targetIsUnread = true
                targetModelGroup = destination.modelGroup
            }
            targetModel = destination.model
        } else {
            guard Self.isOpen(target, standings: standings) else { return nil }
            targetIsUnread = standings.first { $0.agent == target }?.hasRoom != true
            targetModel = destination.model
            targetModelGroup = nil
        }
        (from, to, resetsAt) = (agent, target, source.resetsAt)
        window = source.leading?.window
        sourceIsUnread = source.leading?.stale != false
    }

    /// Manual offer when source is at a model-specific refusal or unsupported CLI (e.g. Opus refusal with
    /// discordant account gauge, or Antigravity without structured turn-end proof).
    static func manualOffer(
        from agent: CodingAgent, to destination: QuotaContinuityDestination, standings: [PlanStanding], now: TimeInterval
    ) -> QuotaHandoff? {
        if let regular = QuotaHandoff(from: agent, to: destination, standings: standings, now: now) { return regular }
        let target = CodingAgent(destination.provider)
        guard target != agent else { return nil }
        if target != .agy, !Self.isOpen(target, standings: standings) { return nil }
        let source = standings.first { $0.agent == agent }
        let targetUnread: Bool
        var group: String? = destination.modelGroup
        if target == .agy {
            let reading = standings.first { $0.agent == .agy }?.agyQuota
            if let reading, let resolved = reading.verifiedGroup(forModel: destination.model, configuredGroup: destination.modelGroup) {
                group = resolved
                if case .out = reading.groupCapacity(resolved, now: now) { return nil }
                targetUnread = reading.groupCapacity(resolved, now: now) != .ready
            } else {
                targetUnread = true
            }
        } else {
            targetUnread = standings.first { $0.agent == target }?.hasRoom != true
        }
        return QuotaHandoff(
            from: agent, to: target, stopsAt: nil, resetsAt: source?.resetsAt,
            sourceIsUnread: true, targetIsUnread: targetUnread, window: source?.leading?.window,
            targetModel: destination.model, targetModelGroup: group
        )
    }

    /// Whether the user may move a task to `agent`: no reading says it is
    /// stopped, about to stop or nearly full.
    static func isOpen(_ agent: CodingAgent, standings: [PlanStanding]) -> Bool {
        guard let standing = standings.first(where: { $0.agent == agent }), let leading = standing.leading else { return true }
        return !standing.isInTrouble && (leading.stale || standing.hasRoom)
    }

    /// Evaluates one ordered destination for the shared decision engine.
    static func candidateStatus(
        for destination: QuotaContinuityDestination,
        standings: [PlanStanding],
        environment: [String: String],
        activeDestinations: Set<QuotaProvider>,
        now: TimeInterval
    ) -> QuotaDecisionEngine.Candidate {
        let agent = CodingAgent(destination.provider)
        if !QuotaAccess.allows(environment, for: agent) {
            return .init(destination: destination, status: .permissions, detail: "billing or account environment override")
        }
        if activeDestinations.contains(destination.provider) {
            return .init(destination: destination, status: .reserved, detail: "another task is starting on \(destination.provider.shortName)")
        }
        if agent == .agy {
            guard let model = destination.model, !model.isEmpty else {
                return .init(destination: destination, status: .unsupported, detail: "choose an Antigravity model to verify its quota group")
            }
            guard let reading = standings.first(where: { $0.agent == .agy })?.agyQuota else {
                return .init(destination: destination, status: .unknown, detail: "no recent Antigravity /usage reading")
            }
            guard let group = reading.verifiedGroup(forModel: model, configuredGroup: destination.modelGroup) else {
                return .init(destination: destination, status: .unknown, detail: "couldn’t match \(model) to a verified quota group")
            }
            switch reading.groupCapacity(group, now: now) {
            case .ready:
                var resolved = destination
                resolved.modelGroup = group
                return .init(destination: resolved, status: .ready, detail: group)
            case .out:
                return .init(destination: destination, status: .out, detail: "\(group) is full")
            case .disabled:
                return .init(destination: destination, status: .forbidden, detail: "\(group) is off in your plan")
            case .resetNeedsRecheck:
                return .init(destination: destination, status: .unknown, detail: "\(group) reset — awaiting fresh reading")
            case .stale:
                return .init(destination: destination, status: .unknown, detail: "\(group) reading is stale")
            case .unknownGroup:
                return .init(destination: destination, status: .unknown, detail: "Antigravity group \(group) not found")
            }
        }
        guard let standing = standings.first(where: { $0.agent == agent }), let leading = standing.leading else {
            return .init(destination: destination, status: .unknown, detail: "no recent \(destination.provider.shortName) reading")
        }
        if standing.isInTrouble || (!leading.stale && !standing.hasRoom) {
            return .init(destination: destination, status: .out, detail: "\(destination.provider.shortName) limit is full or nearly full")
        }
        if leading.stale {
            return .init(destination: destination, status: .unknown, detail: "\(destination.provider.shortName) reading is stale")
        }
        return standing.hasRoom
            ? .init(destination: destination, status: .ready, detail: leading.detail)
            : .init(destination: destination, status: .unknown, detail: "no fresh reading with room")
    }

    /// Earliest future reset time across source and allowed destinations, for durable wait recheck scheduling.
    static func nextResetTime(
        source: CodingAgent, destinations: [QuotaContinuityDestination], standings: [PlanStanding], now: TimeInterval
    ) -> TimeInterval? {
        var resets: [TimeInterval] = []
        if let reset = standings.first(where: { $0.agent == source })?.resetsAt, reset > now {
            resets.append(reset)
        }
        for destination in destinations {
            let agent = CodingAgent(destination.provider)
            if agent == .agy, let reading = standings.first(where: { $0.agent == .agy })?.agyQuota,
               let group = reading.verifiedGroup(forModel: destination.model, configuredGroup: destination.modelGroup) ?? destination.modelGroup {
                let groupResets = reading.buckets
                    .filter { $0.group.caseInsensitiveCompare(group) == .orderedSame && !$0.isDisabled }
                    .compactMap(\.resetsAt)
                    .filter { $0 > now }
                if let latestGroupReset = groupResets.max() { resets.append(latestGroupReset) }
            } else if let reset = standings.first(where: { $0.agent == agent })?.resetsAt, reset > now {
                resets.append(reset)
            }
        }
        return resets.min()
    }

    /// Why a switch chosen earlier may no longer start, if anything: its
    /// limit has reset, or the destination's latest reading doesn't show the room
    /// it did.
    func refusal(standings: [PlanStanding], now: TimeInterval) -> String? {
        if hasReset(by: now) { return "\(Self.name(from))’s limit has reset" }
        if stopsAt == nil, standings.first(where: { $0.agent == from })?.hasRoom == true { return "\(Self.name(from)) has room again" }
        if to == .agy {
            if let reading = standings.first(where: { $0.agent == .agy })?.agyQuota,
               let group = reading.verifiedGroup(forModel: targetModel, configuredGroup: targetModelGroup) ?? targetModelGroup {
                switch reading.groupCapacity(group, now: now) {
                case .out, .disabled: return "\(Self.name(to)) (\(group)) is at its limit too"
                case .ready: return nil
                case .stale, .resetNeedsRecheck, .unknownGroup:
                    return targetIsUnread ? nil : "Nirux hasn’t read \(Self.name(to))’s \(group) limit lately"
                }
            }
            return targetIsUnread ? nil : "Nirux hasn’t read \(Self.name(to))’s limit lately"
        }
        guard Self.isOpen(to, standings: standings) else { return "\(Self.name(to)) is at its limit too" }
        let isRead = standings.first { $0.agent == to }?.hasRoom == true
        return isRead || targetIsUnread ? nil : "Nirux hasn’t read \(Self.name(to))’s limit lately"
    }

    /// Whether the latest readings still prove it, for the same window: what
    /// a switch no one pressed needs.
    func isStillCertain(standings: [PlanStanding], now: TimeInterval) -> Bool {
        guard !hasReset(by: now), let provider = to.quotaProvider,
              let latest = QuotaHandoff(
                  from: from, to: QuotaContinuityDestination(provider: provider, model: targetModel, modelGroup: targetModelGroup),
                  standings: standings, now: now
              )
        else { return false }
        return latest.isCertain && latest.isSameWindow(as: self)
    }

    func hasReset(by now: TimeInterval) -> Bool { resetsAt.map { $0 <= now } ?? false }

    /// The same full window, as each reading dates its reset.
    func isSameWindow(as other: QuotaHandoff) -> Bool {
        guard from == other.from, to == other.to, window == other.window,
              targetModel == other.targetModel, targetModelGroup == other.targetModelGroup,
              let resetsAt, let otherReset = other.resetsAt else { return false }
        return abs(resetsAt - otherReset) <= QuotaPace.sameWindow
    }

    static func other(_ agent: CodingAgent) -> CodingAgent? {
        switch agent {
        case .claude: .codex
        case .codex: .claude
        default: nil
        }
    }

    static func name(_ agent: CodingAgent) -> String { agent.name }
}

/// Whether a worker can be replaced now without cutting or losing anything.
enum QuotaHandoffMoment: Equatable {
    /// At its prompt. `interrupted`: its last turn ended on an error.
    case atRest(interrupted: Bool)
    /// Its turn is over, on a question to the user.
    case asked
    /// A turn, a tool or a dialog goes on, or Nirux can't tell.
    case busy
    /// At its prompt, where the last Stop listed work in the background. Its
    /// end starts a turn, unless the user ended it or that turn failed
    /// (`interrupted`): only the user knows whether it still matters.
    case background(interrupted: Bool)
    case draft
    /// No agent runs there.
    case gone
}

/// What a switch was chosen for: one process, in the conversation it held at
/// `since`, in one space.
struct QuotaHandoffSource: Equatable, Codable {
    let column: UUID
    /// Nil where no agent ran any more.
    let process: ProcessInstance?
    let space: String
    let since: TimeInterval
    var failedAt: TimeInterval?
    var session: String?
}

/// A task's handoff on its way: in memory only, a relaunch forgets it.
enum QuotaHandoffProgress: Equatable {
    /// Starts once its source rests with no draft.
    case queued(QuotaHandoff, QuotaHandoffSource)
    /// `column`'s agent stopped and the replacement didn't start: offered
    /// until an agent runs there again.
    case failed(QuotaHandoff, column: UUID)
}

/// What a queued handoff does at a sidebar pass. The user chose it: a pace
/// that slows meanwhile doesn't undo it.
enum QueuedHandoff: Equatable {
    /// `yield`: it doesn't happen, and the user hears why.
    case wait, start, drop, yield(String)

    static func of(_ moment: QuotaHandoffMoment, _ handoff: QuotaHandoff, standings: [PlanStanding], now: TimeInterval) -> QueuedHandoff {
        let refusal = handoff.refusal(standings: standings, now: now)
        if let refusal, moment != .gone, handoff.hasReset(by: now) { return .yield(refusal) }
        return switch moment {
        case .busy, .draft, .background(interrupted: false): .wait
        case .gone: .drop
        case .background(interrupted: true): .yield("a background command may still run")
        case .asked: .yield("it asks you something first")
        case .atRest: refusal.map { .yield($0) } ?? .start
        }
    }
}

/// A failed turn the automatic handoff has read about: sidebar passes, several
/// a second, read the record and Codex's file once for each.
struct JudgedTurnFailure: Equatable {
    let process: ProcessInstance
    let failedAt: TimeInterval
    var finding: Finding

    enum Finding: Equatable {
        /// The plan's limit cut it.
        case cut(at: TimeInterval)
        case unverifiedCall, access
        /// Codex's file didn't say why, first asked at `since`.
        case unrecorded(since: TimeInterval)
        /// Nothing more comes of it.
        case settled
    }

    /// How long Codex may take to write the end of a turn it said failed.
    static let recordGrace: TimeInterval = 10
}

/// The automatic handoffs already made: one per task and full window,
/// whatever came of it, across relaunches.
struct QuotaHandoffLog {
    var store = QuotaAlertStore(url: Persistence.stateDirectory.appendingPathComponent("quota-handoffs.json"))

    /// Whether this window already had its one: so it is when it has no
    /// known end, or the file can't be read.
    func hasMade(_ handoff: QuotaHandoff, taskID: String) -> Bool {
        guard let resetsAt = handoff.resetsAt, let made = try? store.read() else { return true }
        let keys = [Self.key(handoff, taskID: taskID), Self.legacyKey(handoff, taskID: taskID)]
        return keys.contains { key in made[key].map { abs($0 - resetsAt) <= QuotaPace.sameWindow } ?? false }
    }

    /// True once it is on record: one that isn't could start again at the
    /// next launch.
    func take(_ handoff: QuotaHandoff, taskID: String, now: TimeInterval) -> Bool {
        guard let resetsAt = handoff.resetsAt, resetsAt > now, !hasMade(handoff, taskID: taskID), let made = try? store.read() else { return false }
        return (try? store.write(made.filter { $0.value > now }.merging([Self.key(handoff, taskID: taskID): resetsAt]) { $1 })) != nil
    }

    /// One called off before anything stopped doesn't count. Left on record
    /// if the file can't be written.
    func giveBack(_ handoff: QuotaHandoff, taskID: String) {
        guard var made = try? store.read() else { return }
        made[Self.key(handoff, taskID: taskID)] = nil
        made[Self.legacyKey(handoff, taskID: taskID)] = nil
        store.save(made)
    }

    private static func legacyKey(_ handoff: QuotaHandoff, taskID: String) -> String { "\(taskID).\(handoff.from.rawValue)" }
    private static func key(_ handoff: QuotaHandoff, taskID: String) -> String { "\(taskID).\(handoff.from.rawValue).\(handoff.to.rawValue)" }
}

/// A row's words for a handoff, and its button.
struct SidebarHandoffOffer: Hashable {
    enum Step: Hashable {
        case now, background, atTurnEnd, afterDraft, queued, queuedOnDraft, retry, lead, details

        var isQueued: Bool { self == .queued || self == .queuedOnDraft }
    }

    let workspaceID: String
    let handoff: QuotaHandoff
    let step: Step
    var detail: String?

    var button: String {
        let name = QuotaHandoff.name(handoff.to)
        return switch step {
        case .now, .background, .retry: "Continue with \(name)"
        case .atTurnEnd: "Continue with \(name) at turn end"
        case .afterDraft: "Continue with \(name) after draft"
        case .queued, .queuedOnDraft: "Cancel"
        case .details: "Details"
        case .lead: "Continue with \(name)…"
        }
    }

    func caption(now: TimeInterval, calendar: Calendar) -> String {
        let (from, to) = (QuotaHandoff.name(handoff.from), QuotaHandoff.name(handoff.to))
        let clock = { (time: TimeInterval) in ClaudeUsageLimits.clockText(time, now: now, calendar: calendar) }
        switch step {
        case .details: return detail ?? "Quota handoff"
        case .queued: return "Switches to \(to) when this turn ends"
        case .queuedOnDraft: return "Waits for your unsent draft"
        case .retry: return "\(to) didn’t start"
        case .background: return "A background command may still run"
        case .now, .atTurnEnd, .afterDraft, .lead: break
        }
        if let stopsAt = handoff.stopsAt { return "\(from) stops ≈ \(clock(stopsAt))" }
        return "\(from) is out" + (handoff.resetsAt.map { " · back \(clock($0))" } ?? "")
    }

    /// What the button does, and what it can't promise.
    var toolTip: String {
        if let detail { return detail }
        let (from, to) = (QuotaHandoff.name(handoff.from), QuotaHandoff.name(handoff.to))
        let unread = (handoff.sourceIsUnread ? " Nirux hasn’t read \(from)’s limit lately." : "")
            + (handoff.targetIsUnread ? " Nirux hasn’t read \(to)’s limit lately: it may be full too." : "")
        if step == .lead {
            return "Restart Lead with \(to): a new conversation that keeps the tasks, their questions, the rules and the brief." + unread
        }
        let warning = switch step {
        case .background: " \(from)’s background commands stop, if any still run."
        case .afterDraft, .queuedOnDraft:
            " Your draft stays in \(from)’s prompt, and \(to) doesn’t get it. Once you send it, \(to) takes over when that turn ends. "
                + "Erased by hand, it still counts: Resume with… in the task’s menu can discard it."
        case .atTurnEnd where handoff.from == .codex: " Nirux can’t tell when Codex ends its turn on a question."
        default: ""
        }
        return "\(to) starts a new conversation in this terminal, with the request, progress and next step. Same branch, changes and "
            + "pull request; \(to)’s default model and this space’s \(to) permissions. \(from)’s conversation stays in Session History." + warning + unread
    }
}

enum QuotaDecision: String, Equatable {
    case prepare, manual, ask, pinned, start, draft, question, effect, delivery, busy, access, journal, stale, capacity, queue, unsupported, ambiguous, reconcile, recover

    var reason: String {
        switch self {
        case .prepare: "Forecast only. The current agent keeps working."
        case .manual: "Automatic handoff is off. Choose an agent to continue once."
        case .ask: "Space policy asks for confirmation before continuing with another agent."
        case .pinned: "This task is pinned to its current agent or model."
        case .start: "A plan limit interrupted this turn. Ready to continue."
        case .draft: "Send or clear the draft in the original terminal first."
        case .question: "Answer the open question before continuing."
        case .effect: "Verify the last tool’s effects in the original session. It may have run."
        case .delivery: "Waiting for a message already handed to this agent. Check its queue."
        case .busy: "Waiting for work in the original terminal to finish."
        case .access: "Check account, billing and permissions before changing agents."
        case .journal: "Nirux couldn’t verify the handoff record. Delivery is paused."
        case .stale: "Waiting for a fresh plan limit and a matching failed turn."
        case .capacity: "Waiting for a fresh reading with room on an allowed destination."
        case .queue: "Another task is starting on the preferred destination. Waiting for confirmation."
        case .unsupported: "This CLI doesn’t report enough evidence for automatic handoff. Choose manually."
        case .ambiguous: "The turn error and aggregate plan meter disagree. Choose manually whether to continue once."
        case .reconcile: "Delivery could not be confirmed and may already have been received. Check the session first."
        case .recover: "Conditions changed after stopping the previous worker. No prompt was sent."
        }
    }

    init(_ result: QuotaDecisionEngine.Result) {
        switch result.action {
        case .prepare: self = .prepare
        case .stay: self = result.reason.contains("pinned") ? .pinned : .manual
        case .ask:
            if result.reason.contains("disagree") { self = .ambiguous }
            else if result.reason.contains("structured turn-end") { self = .unsupported }
            else if result.reason.contains("stale") { self = .stale }
            else { self = .ask }
        case .start, .launch, .retry, .commit: self = .start
        case .verify: self = .effect
        case .reconcile, .confirm: self = .reconcile
        case .recover: self = .recover
        case .ignore, .drop: self = .busy
        case .hold(let hold):
            switch hold {
            case .draft: self = .draft
            case .busy, .stop, .unknown: self = .busy
            case .question: self = .question
            case .effect: self = .effect
            case .delivery: self = .delivery
            case .access: self = .access
            case .journal: self = .journal
            case .capacity: self = .capacity
            case .queue: self = .queue
            case .unsupported: self = .unsupported
            }
        }
    }

    static func decide(
        handoff: QuotaHandoff, moment: QuotaHandoffMoment, automated: Bool, cut: TimeInterval?, hadRoom: TimeInterval?,
        hold: Self?, now: TimeInterval
    ) -> Self {
        if moment == .draft { return .draft }
        if moment == .asked { return .question }
        if let hold { return hold }
        if handoff.stopsAt != nil { return .prepare }
        guard automated else { return .manual }
        guard moment == .atRest(interrupted: true) else { return .busy }
        guard !handoff.sourceIsUnread, !handoff.hasReset(by: now), let cut, let hadRoom, cut > hadRoom,
              cut <= now + 1, now - cut <= 15 * 60 else { return .stale }
        return handoff.targetIsUnread ? .capacity : .start
    }
}
