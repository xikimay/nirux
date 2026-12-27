import Foundation

extension NiruxCloud {
    public enum Author: String, Codable, Sendable {
        case agent, user
    }

    /// The agents a task's record can name (packages/protocol's Agent).
    public enum Agent: String, Codable, Sendable {
        case claude, codex, agy

        public var name: String {
            switch self {
            case .claude: "Claude"
            case .codex: "Codex"
            case .agy: "Antigravity"
            }
        }
    }

    /// How a task's agent stands (packages/protocol's TaskStatus).
    public enum Status: String, Sendable {
        case working, needsYou = "needs-you", idle, stopped
    }

    /// One thing an agent did (packages/protocol's Step): a tool it called,
    /// on a short target, or what it wrote between two calls.
    public enum Step: Equatable, Sendable {
        case tool(String, target: String)
        case text(String)
        /// A kind a newer server has.
        case unread(String)

        /// Fitted to what a server takes; nil without a name.
        public init?(tool: String, target: String) {
            let name = NiruxCloud.fitted(tool, to: 64)
            guard !name.isEmpty else { return nil }
            self = .tool(name, target: NiruxCloud.fitted(target, to: 300))
        }

        /// Fitted to what a server takes; nil for blank text.
        public init?(text: String) {
            let cut = NiruxCloud.fitted(text, to: 2_000)
            guard !cut.isEmpty else { return nil }
            self = .text(cut)
        }
    }

    /// What a journal entry says (packages/protocol's JournalData), as far
    /// as the Mac reads or writes it; `unread` names any other type.
    public enum EntryData: Equatable, Sendable {
        /// A `Status`, or one a newer server has.
        case status(String)
        /// The Claude conversation the agent runs.
        case session(String)
        case role(NiruxCloud.Role?)
        /// The space the task is in, as its owner names it last.
        case space(NiruxCloud.Space)
        /// What the agent did since the last steps, in order; `skipped`:
        /// steps before them a full line dropped unwritten.
        case steps([Step], skipped: Int)
        /// `answers`: the wait a user's message answers, when it names one.
        case message(from: Author, text: String, answers: String?, images: [UUID] = [])
        case direct(DirectMessage)
        case receipt(DirectReceipt)
        case interrupt(DirectInterrupt)
        case speaks(Side, version: Int)
        /// Opens the wait `wait`: the agent asks to use `tool`.
        case permissionRequested(wait: String, tool: String, summary: String)
        case permissionAnswered(wait: String, allow: Bool)
        /// The agent ended a turn and waits for a reply.
        case waitOpened(String)
        /// `by`: the journal number of the answer the agent got, nil when
        /// the wait ended any other way.
        case waitClosed(String, by: Int?)
        /// The machine couldn't give the session back, and goes on with it.
        case handBackFailed(reason: String)
        case unread(String)
    }

    /// A numbered entry of a task's journal.
    public struct Entry: Decodable, Equatable, Sendable {
        public let seq: Int
        public let data: EntryData

        public init(seq: Int, data: EntryData) {
            self.seq = seq
            self.data = data
        }

        private enum CodingKeys: String, CodingKey { case seq }

        public init(from decoder: Decoder) throws {
            seq = try decoder.container(keyedBy: CodingKeys.self).decode(Int.self, forKey: .seq)
            data = try EntryData(from: decoder)
        }
    }

    /// The waits `journal` leaves open, oldest first: opened by a turn's
    /// end or a permission request, and never closed. A wait closes once,
    /// for good (packages/protocol's foldWaits).
    public static func openWaits(_ journal: [Entry]) -> [String] {
        let closed = Set(journal.compactMap { if case .waitClosed(let wait, _) = $0.data { wait } else { nil } })
        return journal.reduce(into: [String]()) { open, entry in
            let opened: String? = switch entry.data {
            case .waitOpened(let wait), .permissionRequested(let wait, _, _): wait
            default: nil
            }
            if let opened, !closed.contains(opened), !open.contains(opened) { open.append(opened) }
        }
    }

    /// Whether `journal` holds a phone's direct message whose agent has neither got it nor turned it down.
    public static func holdsDirectMessage(_ journal: [Entry]) -> Bool {
        let states = journal.reduce(into: [UUID: DirectReceipt.State]()) { states, entry in
            switch entry.data {
            case .direct(let message): states[message.id] = .queued
            case .receipt(let receipt): states[receipt.id] = receipt.state
            default: break
            }
        }
        return states.values.contains { $0 == .queued || $0 == .claimed }
    }

    /// What the user hears of a task the server runs: a wait its journal
    /// opens and leaves open until the Mac reads it.
    public enum News: Equatable, Sendable {
        /// The agent asks to use a tool.
        case asksPermission
        /// The agent ended its turn on `message`: nil when it said nothing
        /// in that turn.
        case turnEnded(message: String?)
    }

    /// Where the Mac's reading of a task's journal stands: the last entry
    /// read, and what the agent said since its last turn end.
    public struct Reading: Equatable, Sendable {
        public let seq: Int
        public let said: String?

        public init(seq: Int, said: String? = nil) {
            self.seq = seq
            self.said = said
        }

        /// The news of `entries`, the ones after this reading, oldest
        /// first, and the reading they leave.
        public func next(_ entries: [Entry]) -> (news: [News], reading: Reading) {
            let open = Set(openWaits(entries))
            let read = entries.reduce(into: (said: said, news: [News]())) { read, entry in
                switch entry.data {
                case .message(.agent, let text, _, _):
                    read.said = text
                case .waitOpened(let wait):
                    if open.contains(wait) { read.news.append(.turnEnded(message: read.said)) }
                    read.said = nil
                case .permissionRequested(let wait, _, _) where open.contains(wait):
                    read.news.append(.asksPermission)
                default:
                    break
                }
            }
            return (read.news, Reading(seq: entries.last?.seq ?? seq, said: read.said))
        }
    }
}

extension NiruxCloud.EntryData: Codable {
    private enum CodingKeys: String, CodingKey { case type, data }

    private struct Fields: Codable {
        var status: String?
        var id: String?
        var from: NiruxCloud.Author?
        var text: String?
        var answers: String?
        var images: [UUID]?
        var side: NiruxCloud.Side?
        var `protocol`: Int?
        var requestId: String?
        var tool: String?
        var summary: String?
        var allow: Bool?
        var wait: String?
        var by: Int?
        var role: NiruxCloud.Role?
        var space: NiruxCloud.Space?
        var steps: [NiruxCloud.Step]?
        var skipped: Int?
        var reason: String?
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        if type == "direct.message", let message = try? container.decode(NiruxCloud.DirectMessage.self, forKey: .data) {
            self = .direct(message)
            return
        }
        if type == "direct.receipt", let receipt = try? container.decode(NiruxCloud.DirectReceipt.self, forKey: .data) {
            self = .receipt(receipt)
            return
        }
        if type == "direct.interrupt", let stop = try? container.decode(NiruxCloud.DirectInterrupt.self, forKey: .data) {
            self = .interrupt(stop)
            return
        }
        let fields = (try? container.decode(Fields.self, forKey: .data)) ?? Fields()
        self = Self.read(type, fields) ?? .unread(type)
    }

    private static func read(_ type: String, _ fields: Fields) -> Self? {
        switch type {
        case "task.status":
            return fields.status.map(Self.status)
        case "agent.session":
            return fields.id.map(Self.session)
        case "task.role":
            return .role(fields.role)
        case "task.space":
            return fields.space.map(Self.space)
        case "steps":
            return fields.steps.map { .steps($0, skipped: fields.skipped ?? 0) }
        case "message":
            guard let from = fields.from, let text = fields.text else { return nil }
            let images = fields.images ?? []
            guard images.count <= NiruxCloud.Picture.perMessage, Set(images).count == images.count else { return nil }
            return .message(from: from, text: text, answers: fields.answers, images: images)
        case "side.speaks":
            guard let side = fields.side, let version = fields.protocol else { return nil }
            return .speaks(side, version: version)
        case "permission.requested":
            guard let wait = fields.requestId, let tool = fields.tool, let summary = fields.summary else { return nil }
            return .permissionRequested(wait: wait, tool: tool, summary: summary)
        case "permission.answered":
            guard let wait = fields.requestId, let allow = fields.allow else { return nil }
            return .permissionAnswered(wait: wait, allow: allow)
        case "wait.opened":
            return fields.wait.map(Self.waitOpened)
        case "wait.closed":
            return fields.wait.map { .waitClosed($0, by: fields.by) }
        case "handover.failed":
            return fields.reason.map(Self.handBackFailed)
        default:
            return nil
        }
    }

    private var written: (type: String, fields: Fields?) {
        switch self {
        case .status(let status): ("task.status", Fields(status: status))
        case .session(let id): ("agent.session", Fields(id: id))
        case .role(let role): ("task.role", Fields(role: role))
        case .space(let space): ("task.space", Fields(space: space))
        case .steps(let steps, let skipped): ("steps", Fields(steps: steps, skipped: skipped))
        case .message(let from, let text, let answers, let images):
            ("message", Fields(from: from, text: text, answers: answers, images: images.isEmpty ? nil : images))
        case .speaks(let side, let version): ("side.speaks", Fields(side: side, protocol: version))
        case .permissionRequested(let wait, let tool, let summary):
            ("permission.requested", Fields(requestId: wait, tool: tool, summary: summary))
        case .permissionAnswered(let wait, let allow): ("permission.answered", Fields(requestId: wait, allow: allow))
        case .waitOpened(let wait): ("wait.opened", Fields(wait: wait))
        case .waitClosed(let wait, let by): ("wait.closed", Fields(wait: wait, by: by))
        case .handBackFailed(let reason): ("handover.failed", Fields(reason: reason))
        case .direct: ("direct.message", nil)
        case .receipt: ("direct.receipt", nil)
        case .interrupt: ("direct.interrupt", nil)
        case .unread(let type): (type, nil)
        }
    }

    public func encode(to encoder: Encoder) throws {
        guard let fields = written.fields else {
            throw EncodingError.invalidValue(self, .init(codingPath: encoder.codingPath, debugDescription: "an entry Nirux doesn't read can't be written"))
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(written.type, forKey: .type)
        if case .role(nil) = self {
            try container.encode(["role": NiruxCloud.Role?.none], forKey: .data)
        } else {
            try container.encode(fields, forKey: .data)
        }
    }
}

extension NiruxCloud.Step: Codable {
    private enum CodingKeys: String, CodingKey { case kind, tool, target, text }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "tool": self = try .tool(container.decode(String.self, forKey: .tool), target: container.decode(String.self, forKey: .target))
        case "text": self = try .text(container.decode(String.self, forKey: .text))
        case let kind: self = .unread(kind)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .tool(let tool, let target):
            try container.encode("tool", forKey: .kind)
            try container.encode(tool, forKey: .tool)
            try container.encode(target, forKey: .target)
        case .text(let text):
            try container.encode("text", forKey: .kind)
            try container.encode(text, forKey: .text)
        case .unread(let kind):
            throw EncodingError.invalidValue(self, .init(codingPath: encoder.codingPath, debugDescription: "a step of kind \(kind) can't be written"))
        }
    }
}