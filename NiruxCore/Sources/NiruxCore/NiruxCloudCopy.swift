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

extension NiruxCloud.SessionCopy.Code: Encodable {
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
}
