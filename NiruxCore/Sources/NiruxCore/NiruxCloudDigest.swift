import Foundation

extension NiruxCloud {
    /// What a task list shows of a task's journal: the waits it leaves open
    /// and what the agent did last.
    public struct Digest: Equatable, Sendable {
        /// Oldest first.
        public let waits: [Wait]
        /// The newest steps entry's, oldest first.
        public let steps: [Step]

        public init(_ journal: [Entry]) {
            let open = Set(openWaits(journal))
            let answered = Set(journal.compactMap { entry -> String? in
                switch entry.data {
                case .permissionAnswered(let wait, _), .message(.user, _, let wait?): wait
                default: nil
                }
            })
            let read = journal.reduce(into: (said: String?.none, waits: [Wait](), steps: [Step]())) { read, entry in
                switch entry.data {
                case .message(.agent, let text, _): read.said = text
                case .waitOpened(let wait):
                    if open.contains(wait) { read.waits.append(Wait(id: wait, ask: .reply(said: read.said), answered: answered.contains(wait))) }
                    read.said = nil
                case .permissionRequested(let wait, let tool, let summary) where open.contains(wait):
                    read.waits.append(Wait(id: wait, ask: .permission(tool: tool, summary: summary), answered: answered.contains(wait)))
                case .steps(let steps, _): read.steps = steps
                default: break
                }
            }
            waits = read.waits
            steps = read.steps
        }
    }

    /// A wait a task leaves open: what it asks the user, and whether the
    /// answer is in, the agent not having read it yet.
    public struct Wait: Equatable, Sendable {
        public enum Ask: Equatable, Sendable {
            /// The agent asks to use `tool`: Allow or Deny.
            case permission(tool: String, summary: String)
            /// The agent ended its turn on `said`, and waits for a reply.
            case reply(said: String?)
        }

        public let id: String
        public let ask: Ask
        public let answered: Bool
    }

    /// What a phone asks of a task (packages/protocol's Command).
    public enum Command: Equatable, Sendable {
        /// `answers`: the wait it replies to.
        case message(String, answers: String?)
        case permission(wait: String, allow: Bool)
        case stop
    }
}

extension NiruxCloud.Command: Encodable {
    private enum CodingKeys: String, CodingKey { case type, text, answers, requestId, allow }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .message(let text, let answers):
            try container.encode("message", forKey: .type)
            try container.encode(text, forKey: .text)
            try container.encodeIfPresent(answers, forKey: .answers)
        case .permission(let wait, let allow):
            try container.encode("permission.answer", forKey: .type)
            try container.encode(wait, forKey: .requestId)
            try container.encode(allow, forKey: .allow)
        case .stop:
            try container.encode("stop", forKey: .type)
        }
    }
}

extension NiruxCloudClient {
    /// Sends `command` to a task, once per `key`: the entry it wrote.
    public func send(_ command: NiruxCloud.Command, to taskID: String, key: UUID) async throws -> NiruxCloud.Entry {
        struct Sent: Encodable {
            let idempotencyKey: String
            let taskId: String
            let body: NiruxCloud.Command
        }
        return try await send("POST", "tasks/\(taskID)/commands", body: Sent(idempotencyKey: key.uuidString.lowercased(), taskId: taskID, body: command))
    }
}
