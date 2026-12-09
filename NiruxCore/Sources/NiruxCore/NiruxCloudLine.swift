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
            /// Draw a new UUID the run's keys start from (`launched`): a line,
            /// new or read back, takes one before anything else, so no line,
            /// however old its save, names a key again.
            case launch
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
            case launched(keys: UUID)
            case started(taskID: String)
            /// The server took the kept entry `key`.
            case wrote(UUID)
            /// The server will never take the kept entry `key`: it answered
            /// 400 with its reason, 413 or 422, or holds another entry under
            /// the key (`keyTaken`). The line goes on without it.
            case refused(UUID)
            /// The task is no longer this Mac's (409), no longer on the server
            /// (the API's own 404), or never to be started there (a 400 with
            /// its reason, 413 or 422 on the start).
            case lost
            /// The whole journal, with the agent at `stops`.
            case resumed([Entry], at: [Runner.Stop])
            case read([Entry])
            /// What the agent did. From a launch until the journal is read,
            /// only what it says is kept: the caller says the stops, the
            /// status and the session again, and gives nothing, as no
            /// `toGive` offers it.
            case agent(Runner.Event)

            var launches: Bool {
                if case .launched = self { true } else { false }
            }
        }

        public let key: UUID
        public private(set) var taskID: String?
        public private(set) var kept: [Kept] = []
        /// The UUID this run's keys start from, their number in its last
        /// four bytes. Nil until the line launches: it takes nothing else
        /// meanwhile.
        private var run: UUID?
        /// Entries kept in this run.
        private var keptCount = 0
        /// Nil from a read-back until the journal is read.
        public private(set) var runner: Runner? = Runner()
        public private(set) var isLost = false

        /// `key`: a new UUID for each task.
        public init(key: UUID) {
            self.key = key
        }

        public var step: Step? {
            guard !isLost else { return nil }
            guard run != nil else { return .launch }
            guard taskID != nil else { return .start(key: key) }
            if let first = kept.first { return .write(first) }
            return runner.map { .read(after: $0.seen) } ?? .resume
        }

        public func after(_ event: Event) -> Line {
            guard !isLost, run != nil || event.launches else { return self }
            var next = self
            switch event {
            case .launched(let keys):
                guard run == nil else { return self }
                next.run = keys
            case .started(let id):
                guard taskID == nil else { return self }
                next.taskID = id
            case .wrote(let done), .refused(let done):
                if kept.first?.key == done { next.kept.removeFirst() }
            case .lost:
                next.isLost = true
                next.runner = nil
                next.kept = []
            case .resumed(let journal, let stops):
                guard runner == nil, kept.isEmpty else { return self }
                let (resumed, write) = Runner.resuming(journal, at: stops)
                next.runner = resumed
                next.keep(write)
            case .read(let entries):
                next.runner = runner.map { entries.reduce($0) { $0.after(.journal($1)).runner } }
            case .agent(.said(let text)) where runner == nil:
                next.keep(Runner().after(.said(text)).write)
            case .agent(let event):
                guard let (moved, write) = runner?.after(event) else { return self }
                next.runner = moved
                next.keep(write)
            }
            return next
        }

        private mutating func keep(_ entries: [EntryData]) {
            guard let run else { return }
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
    }
}

extension NiruxCloud.Line.Event {
    /// What a failed `step` tells the line; nil when the step is to be
    /// performed again.
    public init?(failing step: NiruxCloud.Line.Step, with error: Error) {
        switch (error as? NiruxCloudClient.Failure, step) {
        case (.answered(409, _)?, _), (.answered(404, _?)?, _), (.answered(400, _?)?, .start), (.answered(413, _)?, .start),
             (.answered(422, _)?, .start):
            self = .lost
        case (.answered(400, _?)?, .write(let kept)), (.answered(413, _)?, .write(let kept)), (.answered(422, _)?, .write(let kept)),
             (.keyTaken?, .write(let kept)):
            self = .refused(kept.key)
        default:
            return nil
        }
    }
}

extension NiruxCloud.Line: Codable {
    private enum CodingKeys: String, CodingKey { case key, taskID, kept, isLost }

    /// A line read back launches anew: it draws its keys, and reads the
    /// journal again.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(UUID.self, forKey: .key)
        taskID = try container.decodeIfPresent(String.self, forKey: .taskID)
        kept = try container.decode([Kept].self, forKey: .kept)
        isLost = try container.decodeIfPresent(Bool.self, forKey: .isLost) ?? false
        run = nil
        runner = nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(key, forKey: .key)
        try container.encodeIfPresent(taskID, forKey: .taskID)
        try container.encode(kept, forKey: .kept)
        try container.encode(isLost, forKey: .isLost)
    }
}
