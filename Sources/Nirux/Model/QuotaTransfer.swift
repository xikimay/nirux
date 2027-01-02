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
    }

    let id: UUID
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

    var transition: String { "\(QuotaHandoff.name(handoff.from)) → \(QuotaHandoff.name(handoff.to))" }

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
        "\(transition) · \(phase.rawValue) · \(automatic ? "plan limit" : "manual") · \(detail)"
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

/// One writer (the state folder's owner, on the main actor). Keep the
/// original per-window log as a second veto for older builds and upgrades.
@MainActor
struct QuotaTransferJournal {
    let url: URL
    private(set) var records: [String: QuotaTransfer] = [:]
    private(set) var unreadable = false

    init(url: URL) {
        self.url = url
        do {
            records = try JSONDecoder().decode([String: QuotaTransfer].self, from: Data(contentsOf: url))
            unreadable = records.contains { $0.key != $0.value.task }
        } catch CocoaError.fileReadNoSuchFile {
        } catch {
            unreadable = true
        }
    }

    func holds(_ task: String) -> Bool { unreadable || records[task]?.phase.holdsMail == true }

    mutating func reserve(_ transfer: QuotaTransfer) -> Bool {
        guard !holds(transfer.task), transfer.phase == .stopping else { return false }
        return save(transfer)
    }

    mutating func change(_ old: QuotaTransfer, to phase: QuotaTransfer.Phase, update: (inout QuotaTransfer) -> Void = { _ in }) -> Bool {
        guard records[old.task] == old, !unreadable else { return false }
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
        return save(next)
    }

    private mutating func save(_ transfer: QuotaTransfer) -> Bool {
        var next = records
        next[transfer.task] = transfer
        do {
            try PrivateFileWrite.write(JSONEncoder().encode(next), to: url)
            records = next
            return true
        } catch { return false }
    }
}
