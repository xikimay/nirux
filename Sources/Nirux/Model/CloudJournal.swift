import Foundation
import NiruxCore

/// A task's journal on a Nirux Cloud server (NiruxShellView+CloudJournal).
struct CloudJournal: Codable, Equatable {
    /// Another server set in Settings starts a journal of its own there.
    let server: URL
    /// The task's title: the server starts it under the one it has then.
    var title: String
    /// The agent the server starts the task with.
    let agent: NiruxCloud.Agent
    var line: NiruxCloud.Line
    struct QuestionOwner: Codable, Equatable {
        let shellPID: pid_t
        /// The agent's process that ended the turn; for Antigravity, which
        /// ends none on a question, the one the thread follows.
        let process: ProcessInstance
        var turnEndedAt: TimeInterval?

        private enum CodingKeys: String, CodingKey {
            case shellPID, turnEndedAt
            case process = "claude"
        }
    }
    var questionOwner: QuestionOwner?
    /// Saved before writing. A refused retry keeps the marker from the earlier partial paste.
    var pendingPaste: Int?
    /// Its task's folder, read when the server starts it.
    var cwd: String?

    struct Conversation: Codable, Equatable {
        let worker: String
        let session: String
        let target: UUID
        var process: ProcessInstance?
    }
    var conversation: Conversation?
    var leadGeneration: UUID?

    /// The last copy of the session the server holds, as far as this Mac knows.
    struct Copy: Codable, Equatable {
        /// 0 for none.
        var number = 0
        /// What it holds; nil when only the server knows.
        var left: CloudCopy.Left?
        /// The same for each copy sent since, whose answer never came: the server may have taken one.
        var sent: [CloudCopy.Left] = []
        /// When the turn ended that a copy was last made of, or given up on.
        var turn: TimeInterval?

        /// The oldest the server may hold: what this Mac did since is all its own.
        var oldest: CloudCopy.Left? { left ?? sent.first }

        /// `copy` on its way. Why: turns end while a server is down for a day, and each save holds them all; forgetting one only
        /// makes the next copy a whole one.
        mutating func send(_ copy: CloudCopy.Left) {
            guard !sent.contains(copy) else { return }
            sent = sent.prefix(1) + sent.dropFirst().suffix(6) + [copy]
        }
    }
    var copy = Copy()

    /// When its task left the server's page.
    var retiredAt: Date?

    func ownerExited(in snapshot: ProcessSnapshot) -> Bool {
        guard let questionOwner, !snapshot.isEmpty else { return false }
        return !snapshot.contains(questionOwner.process)
    }

    mutating func apply(_ event: NiruxCloud.Line.Event) {
        line = line.after(event)
        if line.isLost { pendingPaste = nil }
        // A phone can reply to any ring. Close this one undelivered
        // before any terminal, paste retry or handoff sees that reply.
        for answer in line.runner?.toGive ?? [] where answer.stop.hasPrefix(Self.missionAlertPrefix) {
            line = line.after(.agent(.misses(seq: answer.seq)))
        }
    }

    /// While a machine has its session.
    var handedOver: CloudJournal {
        var journal = self
        journal.line = line.handedOver
        // Why: a phone's messages go to a terminal and a conversation, which may both be others once it is back.
        (journal.questionOwner, journal.pendingPaste, journal.conversation) = (nil, nil, nil)
        return journal
    }

    /// Read back from a last run: it launches anew.
    var relaunched: CloudJournal {
        var journal = self
        journal.apply(.launched(keys: UUID()))
        return journal
    }
}

extension CloudJournal {
    /// A save from before tasks of other agents showed holds a Claude task's.
    init(from decoder: Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        server = try saved.decode(URL.self, forKey: .server)
        title = try saved.decode(String.self, forKey: .title)
        agent = try saved.decodeIfPresent(NiruxCloud.Agent.self, forKey: .agent) ?? .claude
        line = try saved.decode(NiruxCloud.Line.self, forKey: .line)
        questionOwner = try saved.decodeIfPresent(QuestionOwner.self, forKey: .questionOwner)
        pendingPaste = try saved.decodeIfPresent(Int.self, forKey: .pendingPaste)
        cwd = try saved.decodeIfPresent(String.self, forKey: .cwd)
        conversation = try saved.decodeIfPresent(Conversation.self, forKey: .conversation)
        leadGeneration = try saved.decodeIfPresent(UUID.self, forKey: .leadGeneration)
        copy = try saved.decodeIfPresent(Copy.self, forKey: .copy) ?? Copy()
        retiredAt = try saved.decodeIfPresent(Date.self, forKey: .retiredAt)
    }
}

extension CloudJournal {
    static let missionAlertPrefix = "mission-hold-"

    var missionAlerts: [NiruxCloud.Runner.Stop] {
        stops.filter { $0.name.hasPrefix(Self.missionAlertPrefix) }
    }

    private var stops: [NiruxCloud.Runner.Stop] {
        line.runner?.waits.map { .init(name: $0) } ?? []
    }

    mutating func openMissionAlert(_ name: String, text: String) {
        let waits = stops + [.init(name: name)]
        apply(.agent(.said(text)))
        apply(.agent(.waits(at: waits)))
    }

    mutating func closeMissionAlert(_ name: String) {
        apply(.agent(.waits(at: stops.filter { $0.name != name })))
    }
}
