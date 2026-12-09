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
            /// The journal's number the line had read up to when it kept the
            /// entry: writing it takes a later one.
            public let seen: Int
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
            /// The server took the kept entry `key` as entry `seq`. A number
            /// the line had read before keeping it is another entry under the
            /// same key, which an older save named again: the entry takes the
            /// next key.
            case wrote(UUID, seq: Int)
            /// The server will never take the kept entry `key` (it answered
            /// 400): the line goes on without it and reads the journal again,
            /// which says what the server holds.
            case refused(UUID)
            /// The task is no longer this Mac's (409), no longer on the server
            /// (the API's own 404), or never to be started there (a 400 on the
            /// start).
            case lost
            /// The whole journal, with the agent at `stops`.
            case resumed([Entry], at: [Runner.Stop])
            case read([Entry])
            /// What the agent did. While the line has no runner (from a launch
            /// or a refusal until the journal is read), only what it says is
            /// kept for later: the caller says the stops, the status and the
            /// session again, and gives nothing, as no `toGive` offers it.
            case agent(Runner.Event)
        }

        public let key: UUID
        public private(set) var taskID: String?
        public private(set) var kept: [Kept] = []
        /// Entries ever kept: names the next one's key.
        private var keptCount = 0
        /// What the agent said before the journal was read at a launch.
        private var unsaid: [String] = []
        /// Stops the server refused to open: the runner never hears of them
        /// again.
        private var unopenable: Set<String> = []
        /// Nil from a launch until the journal is read.
        public private(set) var runner: Runner? = Runner()
        public private(set) var isLost = false

        public init(key: UUID) {
            self.key = key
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
            case .wrote(let written, let seq):
                guard let first = kept.first, first.key == written else { return self }
                guard seq > first.seen else {
                    next.kept[0] = Kept(key: Self.key(key, keptCount), data: first.data, seen: first.seen)
                    next.keptCount += 1
                    return next
                }
                next.kept.removeFirst()
            case .refused(let refused):
                guard let first = kept.first, first.key == refused else { return self }
                next.kept.removeFirst()
                next.runner = nil
                switch first.data {
                case .waitOpened(let name), .permissionRequested(wait: let name, _, _): next.unopenable.insert(name)
                default: break
                }
            case .lost:
                next.isLost = true
                next.runner = nil
                next.kept = []
                next.unsaid = []
            case .resumed(let journal, let stops):
                guard runner == nil, kept.isEmpty else { return self }
                // Keys go on past the journal's numbers; one an older save still
                // names again, `seen` tells.
                next.keptCount = max(keptCount, journal.last?.seq ?? 0)
                let (resumed, write) = Runner.resuming(journal, at: stops.filter { !unopenable.contains($0.name) })
                next.runner = resumed
                next.keep(unsaid.flatMap { resumed.after(.said($0)).write } + write, seen: resumed.seen)
                next.unsaid = []
            case .read(let entries):
                next.runner = runner.map { entries.reduce($0) { $0.after(.journal($1)).runner } }
            case .agent(.said(let text)) where runner == nil:
                next.unsaid.append(text)
            case .agent(let event):
                guard let (moved, write) = runner?.after(opened(event)) else { return self }
                next.runner = moved
                next.keep(write, seen: moved.seen)
            }
            return next
        }

        /// `event`, without the stops the server refused to open.
        private func opened(_ event: Runner.Event) -> Runner.Event {
            guard case .waits(let stops) = event else { return event }
            return .waits(at: stops.filter { !unopenable.contains($0.name) })
        }

        private mutating func keep(_ entries: [EntryData], seen: Int) {
            kept += entries.enumerated().map { Kept(key: Self.key(key, keptCount + $0.offset), data: $0.element, seen: seen) }
            keptCount += entries.count
        }

        /// The `n`th entry's key: the line's own with one byte turned (never
        /// the start's key, which the task's first entry holds) and `n` in
        /// its last four, its version and variant kept.
        static func key(_ start: UUID, _ n: Int) -> UUID {
            var uuid = start.uuid
            withUnsafeMutableBytes(of: &uuid) { bytes in
                bytes[10] = ~bytes[10]
                for index in 0..<4 { bytes[12 + index] = UInt8(truncatingIfNeeded: n >> (24 - 8 * index)) }
            }
            return UUID(uuid: uuid)
        }
    }
}

extension NiruxCloud.Line: Codable {
    private enum CodingKeys: String, CodingKey { case key, taskID, kept, keptCount, unsaid, unopenable, isLost }

    /// A line read back starts without its runner: the journal is read again.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(UUID.self, forKey: .key)
        taskID = try container.decodeIfPresent(String.self, forKey: .taskID)
        kept = try container.decode([Kept].self, forKey: .kept)
        keptCount = try container.decodeIfPresent(Int.self, forKey: .keptCount) ?? 0
        unsaid = try container.decodeIfPresent([String].self, forKey: .unsaid) ?? []
        unopenable = try container.decodeIfPresent(Set<String>.self, forKey: .unopenable) ?? []
        isLost = try container.decodeIfPresent(Bool.self, forKey: .isLost) ?? false
        runner = nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(key, forKey: .key)
        try container.encodeIfPresent(taskID, forKey: .taskID)
        try container.encode(kept, forKey: .kept)
        try container.encode(keptCount, forKey: .keptCount)
        try container.encode(unsaid, forKey: .unsaid)
        try container.encode(unopenable, forKey: .unopenable)
        try container.encode(isLost, forKey: .isLost)
    }
}
