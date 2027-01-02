import Foundation

/// Claude or Codex going on with the other one's task around a plan limit,
/// judged from `PlanStanding` alone: a task budget, a heavy context or an
/// overloaded service never makes one.
struct QuotaHandoff: Hashable, Codable {
    let from: CodingAgent
    let to: CodingAgent
    /// When the limit fills at its pace; nil: it is full.
    let stopsAt: TimeInterval?
    let resetsAt: TimeInterval?
    /// The full limit has no recent reading: only the user may choose it.
    let sourceIsUnread: Bool
    /// No recent reading says the other has room: only the user may choose it.
    let targetIsUnread: Bool
    let window: String?

    /// Both read lately: the limit is full, and the other has room.
    var isCertain: Bool { stopsAt == nil && !sourceIsUnread && !targetIsUnread }

    /// Nil while `agent` has nothing to fear, or the other one is stopped,
    /// about to stop, or nearly full too.
    init?(from agent: CodingAgent, standings: [PlanStanding]) {
        guard let other = Self.other(agent), let source = standings.first(where: { $0.agent == agent }) else { return nil }
        switch source.outlook {
        case .fine: return nil
        case .stops(let at):
            guard source.leading?.stale == false else { return nil }
            stopsAt = at
        case .out: stopsAt = nil
        }
        guard Self.isOpen(other, standings: standings) else { return nil }
        (from, to, resetsAt) = (agent, other, source.resetsAt)
        window = source.leading?.window
        sourceIsUnread = source.leading?.stale != false
        targetIsUnread = standings.first { $0.agent == other }?.hasRoom != true
    }

    /// Whether the user may move a task to `agent`: no reading says it is
    /// stopped, about to stop or nearly full.
    static func isOpen(_ agent: CodingAgent, standings: [PlanStanding]) -> Bool {
        guard let standing = standings.first(where: { $0.agent == agent }), let leading = standing.leading else { return true }
        return !standing.isInTrouble && (leading.stale || standing.hasRoom)
    }

    /// Why a switch chosen earlier may no longer start, if anything: its
    /// limit has reset, or the other's latest reading doesn't show the room
    /// it did.
    func refusal(standings: [PlanStanding], now: TimeInterval) -> String? {
        if hasReset(by: now) { return "\(Self.name(from))’s limit has reset" }
        if stopsAt == nil, standings.first(where: { $0.agent == from })?.hasRoom == true { return "\(Self.name(from)) has room again" }
        guard Self.isOpen(to, standings: standings) else { return "\(Self.name(to)) is at its limit too" }
        let isRead = standings.first { $0.agent == to }?.hasRoom == true
        return isRead || targetIsUnread ? nil : "Nirux hasn’t read \(Self.name(to))’s limit lately"
    }

    /// Whether the latest readings still prove it, for the same window: what
    /// a switch no one pressed needs.
    func isStillCertain(standings: [PlanStanding], now: TimeInterval) -> Bool {
        guard !hasReset(by: now), let latest = QuotaHandoff(from: from, standings: standings) else { return false }
        return latest.isCertain && latest.isSameWindow(as: self)
    }

    func hasReset(by now: TimeInterval) -> Bool { resetsAt.map { $0 <= now } ?? false }

    /// The same full window, as each reading dates its reset.
    func isSameWindow(as other: QuotaHandoff) -> Bool {
        guard from == other.from, to == other.to, window == other.window, let resetsAt, let otherReset = other.resetsAt else { return false }
        return abs(resetsAt - otherReset) <= QuotaPace.sameWindow
    }

    static func other(_ agent: CodingAgent) -> CodingAgent? {
        switch agent {
        case .claude: .codex
        case .codex: .claude
        default: nil
        }
    }

    static func name(_ agent: CodingAgent) -> String { agent.rawValue.capitalized }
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
        return made[Self.key(handoff, taskID: taskID)].map { abs($0 - resetsAt) <= QuotaPace.sameWindow } ?? false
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
        store.save(made)
    }

    private static func key(_ handoff: QuotaHandoff, taskID: String) -> String { "\(taskID).\(handoff.from.rawValue)" }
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
    case prepare, manual, start, draft, question, effect, delivery, busy, access, journal, stale, capacity

    var reason: String {
        switch self {
        case .prepare: "Forecast only. The current agent keeps working."
        case .manual: "Automatic handoff is off. Choose an agent to continue once."
        case .start: "A plan limit interrupted this turn. Ready to continue."
        case .draft: "Send or clear the draft in the original terminal first."
        case .question: "Answer the open question before continuing."
        case .effect: "Verify the last tool’s effects in the original session. It may have run."
        case .delivery: "Waiting for a message already handed to this agent. Check its queue."
        case .busy: "Waiting for work in the original terminal to finish."
        case .access: "Check account, billing and permissions before changing agents."
        case .journal: "Nirux couldn’t verify the handoff record. Delivery is paused."
        case .stale: "Waiting for a fresh plan limit and a matching failed turn."
        case .capacity: "Waiting for a fresh reading with room on the other plan."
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
