import Foundation

extension NiruxCloud {
    /// A task this Mac runs, kept in step with its journal on a nirux-cloud
    /// server: started there once, each entry the runner writes kept until
    /// the server took it, in order and once, and the journal read after
    /// them. The caller keeps the line with its workspace, performs `step`
    /// and tells the line what came of it; a step that fails is performed
    /// again.
    public struct Line: Equatable, Sendable {
        /// An entry kept to write, under the key that writes it once.
        public struct Kept: Codable, Equatable, Sendable {
            public let key: UUID
            public let data: EntryData
        }

        public enum Step: Equatable, Sendable {
            /// Start the task on the server (`startOnMac`) under the line's key.
            case start(key: UUID)
            /// Write the oldest entry kept (`append`).
            case write(Kept)
            /// Read the whole journal (`wholeJournal`): the runner starts on it.
            case resume
            /// Read the journal after `seen` (`journal(after:)`).
            case read(after: Int)
        }

        public enum Event: Equatable, Sendable {
            case started(taskID: String)
            /// The server took the kept entry `key`.
            case wrote(UUID)
            /// The server will never take the kept entry `key`: it answered
            /// 400, or another entry under the key (`keyTaken`). The line
            /// goes on without it, and the journal lacks it.
            case refused(UUID)
            /// The task is no longer this Mac's (409), no longer on the server
            /// (the API's own 404), or never to be started there (a 400 on the
            /// start).
            case lost
            /// The whole journal, with the agent at `stops`, and a new UUID
            /// the run's keys start from.
            case resumed([Entry], at: [Runner.Stop], keys: UUID)
            case read([Entry])
            /// What the agent did. From a launch until the journal is read,
            /// only what it says is kept for later: the caller says the stops,
            /// the status and the session again, and gives nothing, as no
            /// `toGive` offers it.
            case agent(Runner.Event)
        }

        public let key: UUID
        public private(set) var taskID: String?
        public private(set) var kept: [Kept] = []
        /// This run's keys hold their number in the last four bytes: the
        /// line's key with one byte turned (never the start's) at first, the
        /// base each resume brings after, so no save, however old, names a
        /// key again.
        private var run: UUID
        /// Entries kept: numbers the next key.
        private var keptCount = 0
        /// What the agent said before the journal was read at a launch.
        private var unsaid: [String] = []
        /// Nil from a launch until the journal is read.
        public private(set) var runner: Runner? = Runner()
        public private(set) var isLost = false

        /// `key`: a new UUID for each task.
        public init(key: UUID) {
            self.key = key
            run = Self.turned(key)
        }

        public var step: Step? {
            guard !isLost else { return nil }
            guard taskID != nil else { return .start(key: key) }
            if let first = kept.first { return .write(first) }
            return runner.map { .read(after: $0.seen) } ?? .resume
        }

        public func after(_ event: Event) -> Line {
            guard !isLost else { return self }
            var next = self
            switch event {
            case .started(let id):
                guard taskID == nil else { return self }
                next.taskID = id
            case .wrote(let done), .refused(let done):
                if kept.first?.key == done { next.kept.removeFirst() }
            case .lost:
                next.isLost = true
                next.runner = nil
                next.kept = []
                next.unsaid = []
            case .resumed(let journal, let stops, let keys):
                guard runner == nil, kept.isEmpty else { return self }
                let (resumed, write) = Runner.resuming(journal, at: stops)
                next.run = keys
                next.runner = resumed
                next.keep(unsaid.flatMap { resumed.after(.said($0)).write } + write)
                next.unsaid = []
            case .read(let entries):
                next.runner = runner.map { entries.reduce($0) { $0.after(.journal($1)).runner } }
            case .agent(.said(let text)) where runner == nil:
                next.unsaid.append(text)
            case .agent(let event):
                guard let (moved, write) = runner?.after(event) else { return self }
                next.runner = moved
                next.keep(write)
            }
            return next
        }

        private mutating func keep(_ entries: [EntryData]) {
            kept += entries.enumerated().map { Kept(key: Self.key(run, keptCount + $0.offset), data: $0.element) }
            keptCount += entries.count
        }

        /// The run's `n`th key: `n` in its last four bytes, its version and
        /// variant kept.
        static func key(_ run: UUID, _ n: Int) -> UUID {
            var uuid = run.uuid
            withUnsafeMutableBytes(of: &uuid) { bytes in
                for index in 0..<4 { bytes[12 + index] = UInt8(truncatingIfNeeded: n >> (24 - 8 * index)) }
            }
            return UUID(uuid: uuid)
        }

        static func turned(_ start: UUID) -> UUID {
            var uuid = start.uuid
            withUnsafeMutableBytes(of: &uuid) { $0[10] = ~$0[10] }
            return UUID(uuid: uuid)
        }
    }
}

extension NiruxCloud.Line: Codable {
    private enum CodingKeys: String, CodingKey { case key, taskID, kept, unsaid, isLost }

    /// A line read back has no runner: it keeps nothing until its resume.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(UUID.self, forKey: .key)
        taskID = try container.decodeIfPresent(String.self, forKey: .taskID)
        kept = try container.decode([Kept].self, forKey: .kept)
        unsaid = try container.decodeIfPresent([String].self, forKey: .unsaid) ?? []
        isLost = try container.decodeIfPresent(Bool.self, forKey: .isLost) ?? false
        run = Self.turned(key)
        runner = nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(key, forKey: .key)
        try container.encodeIfPresent(taskID, forKey: .taskID)
        try container.encode(kept, forKey: .kept)
        try container.encode(unsaid, forKey: .unsaid)
        try container.encode(isLost, forKey: .isLost)
    }
}
