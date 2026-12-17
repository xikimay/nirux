import CryptoKit
import Foundation

extension NiruxCloud {
    /// The key every answer this phone gives `task`'s `wait` goes under,
    /// from a ring or the app: the server keeps the first and hands it back
    /// to the others.
    public static func answerKey(task: String, wait: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("nirux answer \(task) \(wait)".utf8)).prefix(16))
        // Why: a version 8 UUID (RFC 9562), which the server's z.uuid() takes.
        (bytes[6], bytes[8]) = (bytes[6] & 0x0F | 0x80, bytes[8] & 0x3F | 0x80)
        return bytes.withUnsafeBytes { $0.loadUnaligned(as: UUID.self) }
    }

    /// The task a ring is about: nirux-cloud's APNs payload carries it as
    /// `taskId`, beside `aps`.
    public static func ringingTask(_ payload: [AnyHashable: Any]) -> String? {
        payload["taskId"] as? String
    }

    /// The wait a ring is about, carried as `wait`.
    public static func ringingWait(_ payload: [AnyHashable: Any]) -> String? {
        payload["wait"] as? String
    }

    /// The journal's number where a ring's wait opened, carried as `opened`.
    public static func ringingOpened(_ payload: [AnyHashable: Any]) -> Int? {
        payload["opened"] as? Int
    }

    /// What a ring shows once the phone has read its task: APNs carries none
    /// of it, so a task's words stay between the server and the phone.
    public struct Ringing: Equatable, Sendable {
        /// The answers a ring's notification offers, by its category.
        public enum Answers: String, CaseIterable, Sendable {
            /// Allow or Deny.
            case allowOrDeny = "nirux.permission"
            /// A push or a merge: Deny, or Review…, which opens the app for Face ID.
            case review = "nirux.review"
            /// A reply typed in the notification.
            case reply = "nirux.reply"
        }

        public let title: String
        public let body: String
        public let answers: Answers
    }

    fileprivate static func ringingWait(_ wait: String, in journal: [Entry]) -> Wait? {
        let digest = Digest(journal)
        guard let open = digest.current.first(where: { $0.id == wait }), !open.answered else { return nil }
        if case .reply = open.ask, digest.question != open { return nil }
        return open
    }

    /// The ring of `wait` in `task` while it waits: nil once it has an answer
    /// or has closed, and the ring stays as APNs brought it.
    public static func ringing(of wait: String, in task: TaskSummary?, journal: [Entry]) -> Ringing? {
        guard task?.requiresLeadAccess != true, task?.status != "stopped", let open = ringingWait(wait, in: journal) else { return nil }
        return preview(open, in: task)
    }

    fileprivate static func preview(_ open: Wait, in task: TaskSummary?) -> Ringing {
        let title = task?.title ?? "A task needs you"
        return switch open.ask {
        case .permission(let tool, let summary):
            Ringing(title: title, body: "Asks to use \(tool): \(summary)", answers: open.pushesOrMerges ? .review : .allowOrDeny)
        case .reply(let said):
            Ringing(title: title, body: said ?? "Waits for your answer.", answers: .reply)
        }
    }
}

extension NiruxCloudClient {
    /// The journal a ring reads: from a little before its wait opened at
    /// `opened`, or the whole of it when the ring doesn't say.
    public func journal(of task: String, ringOpenedAt opened: Int?) async throws -> [NiruxCloud.Entry] {
        // Why: the agent's question a reply waits for comes just before its wait; 100 entries hold it, in one request.
        try await wholeJournal(task, after: max(0, (opened ?? 0) - 100))
    }
}

extension PhoneLink {
    /// What became of an answer given from a ring's notification.
    public enum RingAnswer: Equatable, Sendable {
        case sent
        /// The wait's first answer, which the agent takes, was another, as the user reads it.
        case answeredBefore(String)
        /// The wait already had an answer, or has closed.
        case closed
        /// An Allow that pushes or merges: only the app, through Face ID, gives it.
        case needsOwner
    }

    private func read(
        _ ring: PhoneRing, hidden: @Sendable (NiruxCloud.Wait) -> Bool, current: @Sendable () -> Bool
    ) async throws -> (NiruxCloud.TaskSummary, NiruxCloud.Wait)? {
        guard ring.pairing == pairingID, let wait = ring.wait, current() else { return nil }
        let tasks = try await call { try await $0.phoneListing() }.tasks.filter { $0.id == ring.task }
        guard tasks.count == 1, let task = tasks.first, !task.requiresLeadAccess, current() else { return nil }
        let journal = try await call { try await $0.journal(of: ring.task, ringOpenedAt: ring.opened) }
        guard current() else { return nil }
        guard task.status != "stopped", let request = NiruxCloud.ringingWait(wait, in: journal),
              ring.opened == nil || request.opened == ring.opened, !hidden(request) else { return nil }
        return (task, request)
    }

    public func preview(
        _ ring: PhoneRing, hidden: @Sendable (NiruxCloud.Wait) -> Bool = { _ in false }, current: @Sendable () -> Bool
    ) async throws -> NiruxCloud.Ringing? {
        guard let (task, open) = try await read(ring, hidden: hidden, current: current) else { return nil }
        return NiruxCloud.preview(open, in: task)
    }

    public func answer(
        _ command: NiruxCloud.Command, ring: PhoneRing, hidden: @escaping @Sendable (NiruxCloud.Wait) -> Bool = { _ in false },
        current: @escaping @Sendable () -> Bool
    ) async throws -> RingAnswer {
        guard let wait = ring.wait, let (_, open) = try await read(ring, hidden: hidden, current: current) else { return .closed }
        let task = ring.task
        let opened = ring.opened

        switch (open.ask, command) {
        case (.permission, .permission(wait, _)), (.reply, .message(_, wait?, _)): break
        default: return .closed
        }
        guard !command.needsOwner(of: open) else { return .needsOwner }
        let written = try await call {
            guard current(), !hidden(open) else { throw CancellationError() }
            return try await $0.send(command, to: task, key: NiruxCloud.answerKey(task: task, wait: wait))
        }
        guard current() else { return .closed }
        // Why: the server takes every answer while the wait is open, and the agent the first: one given
        // elsewhere while this read the journal stands. This one went, even when the check can't be read.
        let after = (try? await call { try await $0.journal(of: task, ringOpenedAt: opened) }) ?? []
        guard current() else { return .closed }
        let first = after.first { $0.data.answers(wait) } ?? written
        return first.data.answer(otherThan: command).map(RingAnswer.answeredBefore) ?? .sent
    }
}

extension NiruxCloud.EntryData {
    /// Whether this entry answers `wait`.
    public func answers(_ wait: String) -> Bool {
        switch self {
        case .permissionAnswered(let answered, _): answered == wait
        case .message(_, _, let answers, _): answers == wait
        default: false
        }
    }
}
