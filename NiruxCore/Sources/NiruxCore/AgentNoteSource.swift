import CryptoKit
import Foundation

public struct AgentNoteSource: Codable, Equatable, Sendable {
    public enum Context: Codable, Equatable, Sendable {
        case wake(String), look(String), question(String), answer(String)

        public init?(wake: AgentWake, peer: String?) {
            switch wake.talk {
            case .question:
                guard let peer else { return nil }
                self = .question(peer)
            case .outcome(_, .answered):
                guard let peer else { return nil }
                self = .answer(peer)
            case .outcome: return nil
            case nil: self = wake.every == nil ? .wake(wake.reason) : .look(wake.reason)
            }
        }

        var words: String {
            switch self {
            case .wake(let reason): "during the wake for “\(reason)”"
            case .look(let subject): "while keeping an eye on “\(subject)”"
            case .question(let peer): "while answering “\(peer)”"
            case .answer(let peer): "while following up on “\(peer)”’s answer"
            }
        }
    }

    /// The hook queue carries a receipt for the file revision, never its path or text.
    public struct Revision: Codable, Equatable, Sendable {
        private let key: Data
        private let device: dev_t
        private let inode: ino_t
        private let seconds: Int
        private let nanoseconds: Int
        public let digest: Data

        public var modifiedAt: TimeInterval { Double(seconds) + Double(nanoseconds) / 1e9 }

        public init?(file: URL, bytes: Data) {
            guard let status = FileStatus(file.path), status.isFile, status.size == bytes.count, let path = file.path.realPath else { return nil }
            key = Data(SHA256.hash(data: Data(path.utf8)))
            device = status.device
            inode = status.inode
            seconds = status.mtimeSec
            nanoseconds = status.mtimeNsec
            digest = Data(SHA256.hash(data: bytes))
        }

        fileprivate func precedes(_ other: Self) -> Bool {
            (seconds, nanoseconds) < (other.seconds, other.nanoseconds)
        }

        fileprivate func record(in state: URL) -> URL? {
            guard key.count == SHA256.byteCount else { return nil }
            let name = key.map { String(format: "%02x", $0) }.joined()
            return state.appendingPathComponent("note-sources").appendingPathComponent(name)
        }
    }

    private var disputed = false
    public let revision: Revision
    public let sessionID: String
    public let agentName: String
    public let context: Context?

    public init(revision: Revision, sessionID: String, agentName: String, context: Context?) {
        self.revision = revision
        self.sessionID = sessionID
        self.agentName = agentName
        self.context = context
    }

    public func line(now: TimeInterval, timeZone: TimeZone, locale: Locale) -> String {
        let at = revision.modifiedAt
        let when = AgentWake.when(at, now: now, timeZone: timeZone, locale: locale)
        let today = AgentWake.days(from: now, to: at, timeZone: timeZone) == 0
        return "Learned " + (today ? "today " : "") + when + " · " + (context?.words ?? "in a conversation with “\(agentName)”")
    }

    public func save(in state: URL) throws {
        guard let url = revision.record(in: state) else { throw CocoaError(.fileWriteInvalidFileName) }
        var record = self
        if let prior = Self.stored(at: url) {
            guard !revision.precedes(prior.revision) else { return }
            if prior.revision == revision {
                guard !prior.disputed, sessionID != prior.sessionID || context != prior.context else { return }
                record.disputed = true
            }
        }
        try PrivateFileWrite.write(JSONEncoder().encode(record), to: url)
    }

    public static func read(_ revision: Revision, in state: URL) -> Self? {
        guard let url = revision.record(in: state), let source = stored(at: url), !source.disputed, source.revision == revision else { return nil }
        return source
    }

    private static func stored(at url: URL) -> Self? {
        RegularFileRead.read(url, maxBytes: 16_384).contents.flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }
}
