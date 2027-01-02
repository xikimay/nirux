import Foundation
import NiruxCore

/// The attempt ID is also the routing generation. Only a receipt for its
/// exact first message can publish the replacement's Mission route.
struct QuotaTransfer: Codable, Equatable {
    enum Phase: String, Codable {
        case stopping, launching, uncertain, accepted, committed, stopped, released

        var holdsMail: Bool {
            switch self {
            case .stopping, .launching, .uncertain, .accepted: true
            case .committed, .stopped, .released: false
            }
        }

        var reservesDestination: Bool {
            self == .stopping || self == .launching || self == .accepted
        }
    }

    let id: UUID
    var incidentID: UUID
    let task: String
    let worker: String
    let mission: String?
    let source: QuotaHandoffSource
    let handoff: QuotaHandoff
    let automatic: Bool
    var prompt = ""
    let started: TimeInterval
    var phase = Phase.stopping
    var sentAt: TimeInterval?
    var process: ProcessInstance?
    var conversation: String?
    var revoked = false
    /// Providers already tried in this incident (always includes `handoff.from`), preventing loops.
    var attempted: [CodingAgent]
    var role: QuotaContinuityRole
    var skippedReasons: [String]
    /// What the source could do, for a retry once it is gone.
    var access = QuotaAccess.Prior.unknown

    /// Stable journal key: workspace ID for single-worker roles, workspace:worker for multi-seat classic Squads.
    static func journalKey(task: String, worker: String, role: QuotaContinuityRole) -> String {
        role == .squad ? "\(task):\(worker)" : task
    }

    var journalKey: String { Self.journalKey(task: task, worker: worker, role: role) }

    init(
        id: UUID, incidentID: UUID? = nil, task: String, worker: String, mission: String?, source: QuotaHandoffSource,
        handoff: QuotaHandoff, automatic: Bool, prompt: String = "", started: TimeInterval, phase: Phase = .stopping,
        sentAt: TimeInterval? = nil, process: ProcessInstance? = nil, conversation: String? = nil, revoked: Bool = false,
        attempted: [CodingAgent]? = nil, role: QuotaContinuityRole = .local, skippedReasons: [String] = []
    ) {
        self.id = id
        self.incidentID = incidentID ?? id
        self.task = task
        self.worker = worker
        self.mission = mission
        self.source = source
        self.handoff = handoff
        self.automatic = automatic
        self.prompt = prompt
        self.started = started
        self.phase = phase
        self.sentAt = sentAt
        self.process = process
        self.conversation = conversation
        self.revoked = revoked
        let base = attempted ?? [handoff.from]
        self.attempted = base.contains(handoff.from) ? base : [handoff.from] + base
        self.role = role
        self.skippedReasons = skippedReasons
    }

    enum CodingKeys: String, CodingKey {
        case id, incidentID, task, worker, mission, source, handoff, automatic, prompt, started, phase, sentAt, process, conversation, revoked
        case attempted, role, skippedReasons, access
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        self.id = id
        self.incidentID = try container.decodeIfPresent(UUID.self, forKey: .incidentID) ?? id
        self.task = try container.decode(String.self, forKey: .task)
        self.worker = try container.decode(String.self, forKey: .worker)
        self.mission = try container.decodeIfPresent(String.self, forKey: .mission)
        self.source = try container.decode(QuotaHandoffSource.self, forKey: .source)
        let handoff = try container.decode(QuotaHandoff.self, forKey: .handoff)
        self.handoff = handoff
        self.automatic = try container.decode(Bool.self, forKey: .automatic)
        self.prompt = try container.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        self.started = try container.decode(TimeInterval.self, forKey: .started)
        self.phase = try container.decodeIfPresent(Phase.self, forKey: .phase) ?? .stopping
        self.sentAt = try container.decodeIfPresent(TimeInterval.self, forKey: .sentAt)
        self.process = try container.decodeIfPresent(ProcessInstance.self, forKey: .process)
        self.conversation = try container.decodeIfPresent(String.self, forKey: .conversation)
        self.revoked = try container.decodeIfPresent(Bool.self, forKey: .revoked) ?? false
        self.attempted = try container.decodeIfPresent([CodingAgent].self, forKey: .attempted) ?? [handoff.from]
        self.role = try container.decodeIfPresent(QuotaContinuityRole.self, forKey: .role) ?? .local
        self.skippedReasons = try container.decodeIfPresent([String].self, forKey: .skippedReasons) ?? []
        self.access = try container.decodeIfPresent(QuotaAccess.Prior.self, forKey: .access) ?? .unknown
    }

    var transition: String {
        let target = QuotaHandoff.name(handoff.to) + (handoff.targetModel.map { " (\($0))" } ?? "")
        return "\(QuotaHandoff.name(handoff.from)) → \(target)"
    }

    var detail: String {
        switch phase {
        case .stopping: "Waiting for the previous worker to exit."
        case .stopped: "No prompt was sent. Check the terminal before continuing."
        case .launching: "Waiting for the new conversation to accept the handover."
        case .uncertain where conversation != nil: "Handover received. Check the conversation before releasing paused Mission delivery."
        case .uncertain: "The agent may have received the handover. Check its conversation before doing anything again."
        case .accepted: "The conversation accepted the handover. Mission delivery is still paused."
        case .committed: "The new conversation accepted the handover."
        case .released: "The previous attempt was closed after inspection."
        }
    }

    var diagnostic: String {
        let skipped = skippedReasons.isEmpty ? "" : " Skipped: " + skippedReasons.joined(separator: "; ") + "."
        return "\(transition) · \(phase.rawValue) · \(automatic ? "plan limit" : "manual") · \(detail)"
            + skipped
            + (revoked ? " Permission was withdrawn. Already sent text cannot be recalled." : "")
    }

    func receipt(_ event: AgentHookEvent, foreground: ForegroundProcess, ownsEmitter: Bool) -> String? {
        guard phase == .launching || phase == .uncertain, !revoked, conversation == nil,
              let sentAt, event.timestamp >= sentAt, event.workspaceID == task, event.agentUUID == worker,
              event.kind == handoff.to, foreground.interactiveAgent == event.kind, foreground.instance != source.process,
              process == nil || process == foreground.instance, ownsEmitter, event.agentID == nil,
              let session = event.sessionID, !session.isEmpty else { return nil }
        let digest = CodexLaunch.promptDigest(prompt)
        switch (event.kind, event.name) {
        case (.claude, .userPromptSubmit) where event.source != "poll_event" && event.notePromptDigest == digest,
             (.codex, .turnComplete) where event.soleInputDigest == digest:
            return session
        case (.agy, .sessionStart), (.agy, .stop):
            guard UUID(uuidString: session) != nil,
                  event.rootSessionID == nil || event.rootSessionID == session,
                  AgyLaunch.prompt(of: foreground) == prompt else { return nil }
            return session
        default: return nil
        }
    }

    /// The launch argument and a live PID alone don't show that Codex
    /// started a turn. Require its own rollout's first completed user item.
    func codexReceipt(in data: Data, thread: String) -> Bool {
        guard handoff.to == .codex, let sentAt, UUID(uuidString: thread) != nil else { return false }
        var started = false
        var parser = CodexPromptParser(text: prompt)
        for line in data.split(separator: 10) {
            if let boundary = CodexTurnEnd.boundary(in: line) {
                guard !started, boundary.starts, boundary.at + 0.001 >= sentAt else { return false }
                started = true
            } else if started, CloudStepParser.codexItem(line)?.item["type"] as? String == "UserMessage" {
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let payload = object["payload"] as? [String: Any], payload["thread_id"] as? String == thread else { return false }
                parser.consume(line: line)
                return parser.isRead
            }
        }
        return false
    }
}

/// Durable wait record when a task hits a plan limit and all allowed destinations
/// are exhausted, unavailable or queued. Survives relaunch and triggers a fresh
/// recheck (never an assumed refill) when `nextCheckAt` arrives.
struct QuotaWait: Codable, Equatable, Sendable {
    let id: UUID
    let task: String
    let space: String
    let worker: String
    let source: CodingAgent
    let sourceProcess: ProcessInstance?
    let sourceSession: String?
    let sourceFailedAt: TimeInterval?
    /// When the limit its fresh reading proved full resets.
    var sourceResetsAt: TimeInterval? = nil
    var attempted: [CodingAgent]
    let waitingSince: TimeInterval
    var nextCheckAt: TimeInterval?
    /// When Nirux last asked for a reading.
    var lastCheckedAt: TimeInterval?
    /// No destination has answered that with a reading yet.
    var needsRecheck: Bool
    var code: String
    var reason: String
    var skippedReasons: [String]
    var role: QuotaContinuityRole

    var journalKey: String { QuotaTransfer.journalKey(task: task, worker: worker, role: role) }

    /// When the limit behind the turn `process` failed at `failedAt` resets,
    /// while that is ahead: a full window stays full until then, however old
    /// its reading.
    func fullUntil(for process: ProcessInstance, failedAt: TimeInterval?, now: TimeInterval) -> TimeInterval? {
        guard process == sourceProcess, failedAt == sourceFailedAt else { return nil }
        return sourceResetsAt.flatMap { $0 > now ? $0 : nil }
    }

    func isDue(at now: TimeInterval) -> Bool {
        nextCheckAt.map { $0 <= now && (lastCheckedAt ?? waitingSince) < $0 } ?? false
    }

    var diagnostic: String {
        let skipped = skippedReasons.isEmpty ? "" : " Skipped: " + skippedReasons.joined(separator: "; ") + "."
        let check = needsRecheck ? " Recheck needed before resuming." : ""
        return "\(code) · \(reason)\(skipped)\(check)"
    }
}

/// Persisted container for quota transfers, durable waits and fairness state.
/// Reads legacy `[String: QuotaTransfer]` files seamlessly.
private struct QuotaContinuityFile: Codable {
    var version = 2
    var records: [String: QuotaTransfer] = [:]
    var waits: [String: QuotaWait] = [:]
    var lastServedSpace: [String: String] = [:]
}

/// One writer (the state folder's owner, on the main actor). Keep the
/// original per-window log as a second veto for older builds and upgrades.
@MainActor
struct QuotaTransferJournal {
    let url: URL
    private(set) var records: [String: QuotaTransfer] = [:]
    private(set) var waits: [String: QuotaWait] = [:]
    private(set) var lastServedSpace: [QuotaProvider: String] = [:]
    private(set) var unreadable = false

    init(url: URL) {
        self.url = url
        do {
            let data = try Data(contentsOf: url)
            if let file = try? JSONDecoder().decode(QuotaContinuityFile.self, from: data),
               file.version >= 2 {
                records = file.records
                waits = file.waits
                lastServedSpace = Dictionary(uniqueKeysWithValues: file.lastServedSpace.compactMap { key, space in
                    QuotaProvider(rawValue: key).map { ($0, space) }
                })
                unreadable = records.contains { $0.key != $0.value.journalKey && $0.key != $0.value.task }
                    || waits.contains { $0.key != $0.value.journalKey && $0.key != $0.value.task }
            } else {
                records = try JSONDecoder().decode([String: QuotaTransfer].self, from: data)
                unreadable = records.contains { $0.key != $0.value.journalKey && $0.key != $0.value.task }
            }
        } catch CocoaError.fileReadNoSuchFile {
        } catch {
            unreadable = true
        }
    }

    func holds(_ task: String) -> Bool {
        unreadable || records.values.contains { $0.task == task && $0.phase.holdsMail }
    }

    func holds(_ task: String, worker: String?) -> Bool {
        guard let worker else { return holds(task) }
        return unreadable || records.values.contains { $0.task == task && $0.worker == worker && $0.phase.holdsMail }
    }

    /// The one that holds `task`'s mail: in a Squad, whichever seat's it is.
    func holding(_ task: String) -> QuotaTransfer? {
        records.values.filter { $0.task == task && $0.phase.holdsMail }.min { $0.started < $1.started }
    }

    func record(forTask task: String, worker: String? = nil) -> QuotaTransfer? {
        if let worker {
            if let seat = records["\(task):\(worker)"], seat.task == task, seat.worker == worker { return seat }
            if let plain = records[task], plain.worker == worker { return plain }
            return records.values.first { $0.task == task && $0.worker == worker }
        }
        return holding(task) ?? records[task] ?? records.values.filter { $0.task == task }.max { $0.started < $1.started }
    }

    func wait(forTask task: String, worker: String? = nil) -> QuotaWait? {
        if let worker {
            if let seat = waits["\(task):\(worker)"], seat.task == task, seat.worker == worker { return seat }
            if let plain = waits[task], plain.worker == worker { return plain }
            return waits.values.first { $0.task == task && $0.worker == worker }
        }
        return waits.values.filter { $0.task == task }.min { $0.waitingSince < $1.waitingSince }
    }

    /// Providers that currently have a transfer reserving or launching a replacement.
    var activeDestinations: Set<QuotaProvider> {
        Set(records.values.compactMap { record in
            record.phase.reservesDestination ? record.handoff.to.quotaProvider : nil
        })
    }

    mutating func reserve(_ transfer: QuotaTransfer) -> Bool {
        let key = transfer.journalKey
        guard !holds(transfer.task, worker: transfer.worker), transfer.phase == .stopping else { return false }
        var nextRecords = records
        nextRecords[key] = transfer
        var nextWaits = waits
        nextWaits[key] = nil
        return persist(records: nextRecords, waits: nextWaits, lastServed: lastServedSpace)
    }

    mutating func change(_ old: QuotaTransfer, to phase: QuotaTransfer.Phase, update: (inout QuotaTransfer) -> Void = { _ in }) -> Bool {
        let key = records[old.journalKey] == old ? old.journalKey : old.task
        guard records[key] == old, !unreadable else { return false }
        switch (old.phase, phase) {
        case (.stopping, .launching), (.stopping, .stopped),
             (.launching, .launching), (.launching, .uncertain), (.launching, .accepted),
             (.uncertain, .accepted), (.uncertain, .uncertain), (.uncertain, .released),
             (.accepted, .committed), (.accepted, .uncertain): break
        default: return false
        }
        var next = old
        next.phase = phase
        update(&next)
        guard !next.revoked || phase == .uncertain || phase == .released else { return false }
        var nextRecords = records
        nextRecords[key] = next
        var nextServed = lastServedSpace
        if phase == .committed, let provider = next.handoff.to.quotaProvider {
            nextServed[provider] = next.source.space
        }
        return persist(records: nextRecords, waits: waits, lastServed: nextServed)
    }

    @discardableResult
    mutating func recordWait(_ wait: QuotaWait) -> Bool {
        guard !unreadable else { return false }
        let key = wait.journalKey
        if waits[key] == wait { return true }
        var nextWaits = waits
        nextWaits[key] = wait
        return persist(records: records, waits: nextWaits, lastServed: lastServedSpace)
    }

    @discardableResult
    mutating func clearWait(for key: String) -> Bool {
        guard !unreadable, waits[key] != nil else { return false }
        var nextWaits = waits
        nextWaits[key] = nil
        return persist(records: records, waits: nextWaits, lastServed: lastServedSpace)
    }

    @discardableResult
    mutating func markRecheckNeeded(for key: String, at now: TimeInterval) -> Bool {
        guard !unreadable, var wait = waits[key] else { return false }
        wait.needsRecheck = true
        wait.lastCheckedAt = now
        var nextWaits = waits
        nextWaits[key] = wait
        return persist(records: records, waits: nextWaits, lastServed: lastServedSpace)
    }

    private mutating func persist(
        records nextRecords: [String: QuotaTransfer],
        waits nextWaits: [String: QuotaWait],
        lastServed nextServed: [QuotaProvider: String]
    ) -> Bool {
        let encodedServed = Dictionary(uniqueKeysWithValues: nextServed.map { ($0.key.rawValue, $0.value) })
        let file = QuotaContinuityFile(version: 2, records: nextRecords, waits: nextWaits, lastServedSpace: encodedServed)
        do {
            try PrivateFileWrite.write(JSONEncoder().encode(file), to: url)
            records = nextRecords
            waits = nextWaits
            lastServedSpace = nextServed
            return true
        } catch { return false }
    }
}
