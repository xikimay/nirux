import Foundation

extension NiruxCloud {
    /// What a Mac leaves of a session at a turn's end, for a machine to go on with it (packages/protocol's Copy).
    public struct SessionCopy: Encodable, Equatable, Sendable {
        public struct Transcript: Encodable, Equatable, Sendable {
            /// How much of it the server has: a transcript only grows.
            public let from: Int
            /// What follows.
            public let gzip: Data

            public init(from: Int, gzip: Data) {
                self.from = from
                self.gzip = gzip
            }
        }

        public struct Conversation: Encodable, Equatable, Sendable {
            public let id: String
            public let transcript: Transcript
            public let memory: [String: String]

            public init(id: String, transcript: Transcript, memory: [String: String]) {
                self.id = id
                self.transcript = transcript
                self.memory = memory
            }
        }

        public enum Code: Equatable, Sendable {
            /// `base`: a commit origin has. `pack`: what `head` and `tree` need and `base` lacks.
            case repository(url: String, base: String, branch: String, head: String, tree: String, pack: Data)
            case folder(archive: Data)
        }

        /// The last copy this Mac knows of, 0 for none.
        public let after: Int
        /// The last journal entry it holds.
        public let through: Int
        public let session: Conversation
        public let code: Code

        public init(after: Int, through: Int, session: Conversation, code: Code) {
            self.after = after
            self.through = through
            self.session = session
            self.code = code
        }
    }
}

extension NiruxCloud {
    /// Where a task's copies stand, as the server says when it refuses one and with each of the Mac's polls.
    public struct CopyState: Decodable, Equatable, Sendable {
        public enum Maker: String, Decodable, Sendable { case mac, machine }

        /// `cloud` as soon as the session left this Mac or is about to.
        public let owner: Side
        /// The newest copy's, and who made it.
        public let number: Int
        public let by: Maker
        /// How much of the conversation it holds; a poll's answer doesn't say.
        public let transcript: Int?

        public init(owner: Side, number: Int, by: Maker, transcript: Int? = nil) {
            self.owner = owner
            self.number = number
            self.by = by
            self.transcript = transcript
        }

        /// Whether the session left a Mac whose last copy, left or fetched, is `number`: its agent stops there. An older one is old news.
        public func hasLeft(after number: Int) -> Bool {
            switch owner {
            case .cloud: self.number >= number
            case .mac: by == .machine && self.number > number
            }
        }
    }

    /// The newest copy of a task's session, in the list of tasks.
    public struct NewestCopy: Codable, Equatable, Sendable {
        public let number: Int
        public let at: String
        /// Whether the journal says nothing of the conversation after it.
        public let complete: Bool

        public var leftAt: Date? { ISO8601Timestamp.date(at) }
    }

    public enum CopyReceipt: Equatable, Sendable {
        case taken(number: Int)
        case refused(CopyState)
    }
}

extension NiruxCloudClient {
    /// Leaves `copy` of a task this Mac runs. `timeout`: without a byte moving.
    public func leave(_ copy: NiruxCloud.SessionCopy, of taskID: String, timeout: TimeInterval = 120) async throws -> NiruxCloud.CopyReceipt {
        try await copyReceipt(request("PUT", "tasks/\(taskID)/copy", query: [], body: copy, timeout: timeout))
    }

    /// Has the server forget what it holds of a task this Mac runs. `number`: its newest copy, as far as this Mac knows.
    public func removeCopy(_ number: Int, of taskID: String) async throws -> NiruxCloud.CopyReceipt {
        let query = [URLQueryItem(name: "number", value: String(number))]
        return try await copyReceipt(request("DELETE", "tasks/\(taskID)/copy", query: query, body: nil, timeout: 60))
    }

    private func copyReceipt(_ request: URLRequest) async throws -> NiruxCloud.CopyReceipt {
        struct Taken: Decodable { let number: Int }
        let (data, response) = try await transport(request)
        if (response as? HTTPURLResponse)?.statusCode == 409, let state = try? JSONDecoder().decode(NiruxCloud.CopyState.self, from: data) {
            return .refused(state)
        }
        try Self.check(response, data)
        do {
            return .taken(number: try JSONDecoder().decode(Taken.self, from: data).number)
        } catch {
            throw Failure.unreadable(Failure.reason(error))
        }
    }
}

extension NiruxCloudClient {
    /// Has `machine` go on with a session whose Mac is out of reach, from its newest copy. The same `id` sent again moves it once.
    public func continueTask(_ taskID: String, from number: Int, on machine: String, id: UUID) async throws -> NiruxCloud.TaskSummary {
        struct Continue: Encodable {
            let id: UUID
            let machine: String
            let number: Int
        }
        return try await send("POST", "tasks/\(taskID)/continue", body: Continue(id: id, machine: machine, number: number), timeout: 15)
    }
}

extension NiruxCloud.SessionCopy.Code: Codable {
    private enum Keys: CodingKey { case kind, url, base, branch, head, tree, pack, archive }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Keys.self)
        switch self {
        case .repository(let url, let base, let branch, let head, let tree, let pack):
            try fields.encode("repository", forKey: .kind)
            for (key, value) in [(Keys.url, url), (.base, base), (.branch, branch), (.head, head), (.tree, tree)] { try fields.encode(value, forKey: key) }
            try fields.encode(pack, forKey: .pack)
        case .folder(let archive):
            try fields.encode("folder", forKey: .kind)
            try fields.encode(archive, forKey: .archive)
        }
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        func text(_ key: Keys) throws -> String { try fields.decode(String.self, forKey: key) }
        self = switch try text(.kind) {
        case "repository":
            try .repository(
                url: text(.url), base: text(.base), branch: text(.branch), head: text(.head), tree: text(.tree),
                pack: fields.decode(Data.self, forKey: .pack)
            )
        case "folder": try .folder(archive: fields.decode(Data.self, forKey: .archive))
        case let kind: throw DecodingError.dataCorruptedError(forKey: .kind, in: fields, debugDescription: "code of kind \(kind)")
        }
    }
}
