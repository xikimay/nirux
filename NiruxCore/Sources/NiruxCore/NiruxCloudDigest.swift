import Foundation

extension NiruxCloud {
    /// What a task list shows of a task's journal: the waits it leaves open
    /// and what the agent did last.
    public struct Digest: Equatable, Sendable {
        /// Oldest first.
        public let waits: [Wait]
        /// The steps since the last message, oldest first.
        public let steps: [Step]

        public init(_ journal: [Entry]) {
            let open = Set(openWaits(journal))
            let answered = Set(journal.compactMap { entry -> String? in
                switch entry.data {
                case .permissionAnswered(let wait, _), .message(.user, _, let wait?, _): wait
                default: nil
                }
            })
            let read = journal.reduce(into: (said: String?.none, waits: [Wait](), steps: [Step]())) { read, entry in
                switch entry.data {
                case .message(let by, let text, _, _):
                    read.said = by == .agent ? text : nil
                    read.steps = []
                case .waitOpened(let wait):
                    if open.contains(wait) { read.waits.append(Wait(id: wait, ask: .reply(said: read.said), answered: answered.contains(wait))) }
                    read.said = nil
                case .permissionRequested(let wait, let tool, let summary) where open.contains(wait):
                    read.waits.append(Wait(id: wait, ask: .permission(tool: tool, summary: summary), answered: answered.contains(wait)))
                case .steps(let steps, _): read.steps += steps
                default: break
                }
            }
            waits = read.waits
            steps = read.steps
        }
    }

    /// A moment of a task's journal, as its timeline shows it.
    public enum Moment: Equatable, Sendable, Identifiable {
        case said(seq: Int, by: Author, text: String, images: [UUID] = [])
        /// Steps in a row, as many entries as they took, and how many were
        /// never sent.
        case run(seq: Int, steps: [Step], skipped: Int)
        /// `allowed`: the answer the agent got, once it has one.
        case asked(seq: Int, wait: String, tool: String, summary: String, allowed: Bool?)

        /// The number of its first entry.
        public var id: Int {
            switch self {
            case .said(let seq, _, _, _), .run(let seq, _, _), .asked(let seq, _, _, _, _): seq
            }
        }

        public static func timeline(_ journal: [Entry]) -> [Moment] {
            let answers = Dictionary(journal.compactMap { entry -> (Int, Bool)? in
                if case .permissionAnswered(_, let allow) = entry.data { (entry.seq, allow) } else { nil }
            }) { first, _ in first }
            // Why: an answer written is not one the agent got: the runner closes the wait by the one it delivered, if any.
            let got = Dictionary(journal.compactMap { entry -> (String, Bool)? in
                guard case .waitClosed(let wait, let by?) = entry.data, let allow = answers[by] else { return nil }
                return (wait, allow)
            }) { first, _ in first }
            return journal.reduce(into: []) { moments, entry in
                switch entry.data {
                case .direct(let message): moments.append(.said(seq: entry.seq, by: .user, text: message.text, images: message.images))
                case .message(let by, let text, _, let images): moments.append(.said(seq: entry.seq, by: by, text: text, images: images))
                case .steps(let steps, let skipped):
                    if case .run(let seq, let before, let skippedBefore)? = moments.last {
                        moments[moments.count - 1] = .run(seq: seq, steps: before + steps, skipped: skippedBefore + skipped)
                    } else {
                        moments.append(.run(seq: entry.seq, steps: steps, skipped: skipped))
                    }
                case .permissionRequested(let wait, let tool, let summary):
                    moments.append(.asked(seq: entry.seq, wait: wait, tool: tool, summary: summary, allowed: got[wait]))
                default: break
                }
            }
        }
    }

    /// A wait a task leaves open: what it asks the user, and whether the
    /// answer is in, the agent not having read it yet.
    public struct Wait: Equatable, Sendable, Identifiable {
        public enum Ask: Equatable, Sendable {
            /// The agent asks to use `tool`: Allow or Deny.
            case permission(tool: String, summary: String)
            /// The agent ended its turn on `said`, and waits for a reply.
            case reply(said: String?)

            /// A permission that pushes or merges, which the phone allows
            /// only once Face ID says it is its owner. Asking too often is the
            /// safe side: a command naming git, gh, GitHub, glab, GitLab, hg,
            /// sl or gt and a push, a merge, a release, a ship, a submit, a
            /// send-pack, a repo or git-town sync, or an API call or a ref it
            /// writes counts wherever the words stand, and so does a GitHub
            /// tool that isn't a read. Aliases and scripts escape.
            public var pushesOrMerges: Bool {
                guard case .permission(let tool, let summary) = self else { return false }
                let name = tool.lowercased()
                let action = name.components(separatedBy: "__").last ?? name
                if name.contains("push") || name.contains("merge")
                    || name.contains("github") && !["get", "list", "search"].contains(where: action.hasPrefix) {
                    return true
                }
                let words = Set(summary.lowercased().split { !$0.isLetter && !$0.isNumber })
                guard !words.isDisjoint(with: ["git", "gh", "hub", "github", "glab", "gitlab", "hg", "sl", "gt"]) else { return false }
                let writes: Set<Substring> = ["patch", "put", "post", "delete"]
                return !words.isDisjoint(with: ["push", "merge", "merges", "release", "ship", "submit"])
                    || words.isSuperset(of: ["repo", "sync"]) || words.isSuperset(of: ["town", "sync"]) || words.isSuperset(of: ["send", "pack"])
                    || words.contains("refs") && !words.isDisjoint(with: writes)
                    || words.contains("api") && !words.isDisjoint(with: writes.union(["f", "field", "input", "xpatch", "xput", "xpost", "xdelete"]))
            }
        }

        public let id: String
        public let ask: Ask
        public let answered: Bool
        /// `ask.pushesOrMerges`, read once.
        public let pushesOrMerges: Bool

        public init(id: String, ask: Ask, answered: Bool) {
            self.id = id
            self.ask = ask
            self.answered = answered
            pushesOrMerges = ask.pushesOrMerges
        }
    }

    /// What a phone asks of a task (packages/protocol's Command).
    public enum Command: Equatable, Sendable {
        /// `answers`: the wait it replies to.
        case message(String, answers: String?, images: [UUID] = [])
        case permission(wait: String, allow: Bool)
        case stop
    }
}

extension NiruxCloud.Command {
    /// An Allow of a wait that pushes or merges, which the phone sends only
    /// once Face ID says it's the owner.
    public func needsOwner(of wait: NiruxCloud.Wait) -> Bool {
        if case .permission(_, true) = self { wait.pushesOrMerges } else { false }
    }
}

extension NiruxCloud.EntryData {
    /// The answer this entry, written for `command`, holds instead: the
    /// wait's earlier one, which the server keeps under the same key.
    public func answer(otherThan command: NiruxCloud.Command) -> String? {
        switch self {
        case .permissionAnswered(let wait, let allow) where command != .permission(wait: wait, allow: allow): allow ? "Allow" : "Deny"
        case .message(_, let text, let answers, let images) where command != .message(text, answers: answers, images: images):
            images.isEmpty ? "“\(text)”" : text.isEmpty ? "a reply with images" : "“\(text)” with images"
        default: nil
        }
    }
}

extension NiruxCloud.Command: Encodable {
    private enum CodingKeys: String, CodingKey { case type, text, answers, images, requestId, allow }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .message(let text, let answers, let images):
            try container.encode("message", forKey: .type)
            try container.encode(text, forKey: .text)
            try container.encodeIfPresent(answers, forKey: .answers)
            if !images.isEmpty { try container.encode(images.map { $0.uuidString.lowercased() }, forKey: .images) }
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
