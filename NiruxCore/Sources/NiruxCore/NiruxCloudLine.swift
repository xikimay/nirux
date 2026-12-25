import Foundation

extension NiruxCloud {
    /// A task this Mac runs, kept in step with its journal on a nirux-cloud
    /// server: started there once, each entry the runner writes kept until
    /// the server took it, in order and once, and the journal read after
    /// them. The caller keeps the line with its workspace, performs `step`
    /// and tells the line what came of it; a step that fails is performed
    /// again unless `Event(failing:with:)` says otherwise. While it can't
    /// write, it keeps its newest status, role and space, its messages, its
    /// newest steps and the waits still open.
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
            case wrote(UUID, seq: Int? = nil)
            /// The server will never take the kept entry `key`: it answered
            /// 400 with its reason, 413 or 422, or holds another entry under
            /// the key (`keyTaken`). The line goes on without it.
            case refused(UUID)
            /// The task is no longer this Mac's (409), no longer on the server
            /// (the API's own 404), or never to be started there (a 400 with
            /// its reason, 413 or 422 on the start).
            case lost
            /// A phone links the role to a journal in the same space. Read
            /// both without resuming or closing any waits.
            case readRole([Entry])
            /// The whole journal, with the agent at `stops`.
            case resumed([Entry], at: [Runner.Stop])
            case read([Entry])
            /// Until resume, keep messages, steps and changes to a known role or space.
            /// The caller reports the other state again once the runner resumes.
            case agent(Runner.Event)

            var launches: Bool {
                if case .launched = self { true } else { false }
            }
        }

        /// Final messages a line keeps unwritten, at most: the oldest go first.
        public static let maxKeptMessages = 20
        /// Steps a line keeps unwritten, at most: the oldest go first, and
        /// the next steps written count them skipped.
        public static let maxKeptSteps = 100
        /// Steps one entry carries, at most (packages/protocol's maxStepsPerEntry).
        public static let maxStepsPerEntry = 50

        public let key: UUID
        public private(set) var taskID: String?
        public private(set) var kept: [Kept] = []
        /// The UUID this run's keys start from, their number in its last
        /// four bytes. Nil until the line launches: it takes nothing else
        /// meanwhile.
        private var run: UUID?
        private var lastAgentText: Int?
        /// The number of the last entry this run wrote.
        private var lastWritten = 0

        /// The journal's last entry, once the server has all this Mac had to write and this Mac has read it back.
        public var settled: Int? {
            guard !isLost, kept.isEmpty, let runner, runner.seen >= lastWritten else { return nil }
            return runner.seen
        }

        public var liveScreenAfter: Int? {
            guard !isLost, runner != nil, !kept.contains(where: { $0.data.hasAgentText }) else { return nil }
            return lastAgentText
        }

        /// Entries kept in this run.
        private var keptCount = 0
        /// Nil after a restart until the terminal's stops are known.
        public private(set) var runner: Runner? = Runner()
        private var metadataBeforeResume: TaskMetadata?
        public var needsRoleRead: Bool { step == .resume && metadataBeforeResume == nil }
        public private(set) var isLost = false

        /// `key`: a new UUID for each task.
        public init(key: UUID) {
            self.key = key
        }

        /// The same task's line while a machine has its session: nothing left to write, and the journal read again once it is back.
        public var handedOver: Line {
            var line = Line(key: key)
            line.taskID = taskID
            line.runner = nil
            return line
        }

        /// This line as a save gives it back: what the server hasn't taken stays to write, and the journal is read again.
        public var readBack: Line {
            var line = handedOver
            (line.kept, line.isLost) = (kept, isLost)
            return line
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
                next.lastAgentText = 0
            case .wrote(let done, let seq):
                guard let first = kept.first, first.key == done else { return self }
                next.lastWritten = max(lastWritten, seq ?? 0)
                if first.data.hasAgentText {
                    next.lastAgentText = seq.flatMap { $0 > (lastAgentText ?? 0) ? $0 : nil }
                }
                next.kept.removeFirst()
            case .refused(let done):
                guard let first = kept.first, first.key == done else { return self }
                if first.data.hasAgentText { next.lastAgentText = nil }
                next.kept.removeFirst()
            case .lost:
                next.isLost = true
                next.runner = nil
                next.metadataBeforeResume = nil
                next.kept = []
            case .readRole(let journal):
                guard needsRoleRead else { return self }
                next.metadataBeforeResume = TaskMetadata(in: journal)
            case .resumed(let journal, let stops):
                guard runner == nil, kept.isEmpty else { return self }
                let (resumed, write) = Runner.resuming(journal, at: stops)
                next.metadataBeforeResume = nil
                next.runner = resumed
                next.lastAgentText = LiveScreenPreview.boundary(in: journal)
                next.keep(write)
            case .read(let entries):
                next.runner = runner.map { entries.reduce($0) { $0.after(.journal($1)).runner } }
            case .agent(.role(let role)) where runner == nil:
                guard let write = next.metadataBeforeResume?.update(role: role), !write.isEmpty else { return self }
                next.keep(write)
            case .agent(.space(let space)) where runner == nil:
                guard let write = next.metadataBeforeResume?.update(space: space), !write.isEmpty else { return self }
                next.keep(write)
            case .agent(let event) where runner == nil && event.writesAlone:
                next.keep(Runner().after(event).write)
            case .agent(let event):
                guard let (moved, write) = runner?.after(event) else { return self }
                next.runner = moved
                next.keep(write)
            }
            return next
        }

        private mutating func keep(_ entries: [EntryData]) {
            guard let run else { return }
            kept = Self.trimmed(kept + entries.enumerated().map { Kept(key: Self.key(run, keptCount + $0.offset), data: $0.element) })
            keptCount += entries.count
        }

        /// `kept` behind its first entry, which may be on its way: its
        /// newest status, role and space only, its newest `maxKeptMessages` messages,
        /// no wait both opened and closed unanswered there, and its newest
        /// `maxKeptSteps` steps, as few entries as carry them.
        static func trimmed(_ kept: [Kept]) -> [Kept] {
            guard let first = kept.first else { return [] }
            let rest = Array(kept.dropFirst())
            let newestStatus = rest.lastIndex { $0.data.isStatus }
            let newestRole = rest.lastIndex { $0.data.isRole }
            let newestSpace = rest.lastIndex { $0.data.isSpace }
            let oldMessages = Set(rest.indices.filter { rest[$0].data.isMessage }.dropLast(maxKeptMessages))
            let unseenWaits = Set(rest.compactMap(\.data.opensWait)).intersection(rest.compactMap(\.data.closesUnanswered))
            let filtered = rest.indices.filter { index in
                let data = rest[index].data
                if data.isStatus { return index == newestStatus }
                if data.isRole { return index == newestRole }
                if data.isSpace { return index == newestSpace }
                if let wait = data.opensWait ?? data.closesUnanswered { return !unseenWaits.contains(wait) }
                return !oldMessages.contains(index)
            }.map { rest[$0] }
            return [first] + capped(merged(filtered))
        }

        /// Each steps entry joined to the steps entry right before it, up
        /// to `maxStepsPerEntry`. Only the first one can count steps skipped
        /// (`capped`): none joins it.
        private static func merged(_ kept: [Kept]) -> [Kept] {
            kept.reduce(into: []) { merged, entry in
                guard case .steps(let more, _) = entry.data, let last = merged.last, case .steps(let steps, let skipped) = last.data,
                      steps.count < maxStepsPerEntry
                else { return merged.append(entry) }
                let room = maxStepsPerEntry - steps.count
                merged[merged.count - 1] = Kept(key: last.key, data: .steps(steps + more.prefix(room), skipped: skipped))
                if more.count > room { merged.append(Kept(key: entry.key, data: .steps(Array(more.dropFirst(room)), skipped: 0))) }
            }
        }

        /// The oldest steps past `maxKeptSteps` dropped, counted skipped by
        /// the steps entry that follows them.
        private static func capped(_ kept: [Kept]) -> [Kept] {
            var over = kept.reduce(0) { $0 + $1.data.stepCount } - maxKeptSteps
            guard over > 0 else { return kept }
            var skippedSoFar = 0
            return kept.compactMap { entry in
                guard case .steps(let steps, let skipped) = entry.data else { return entry }
                let cut = min(over, steps.count)
                over -= cut
                skippedSoFar += skipped + cut
                guard cut < steps.count else { return nil }
                defer { skippedSoFar = 0 }
                return Kept(key: entry.key, data: .steps(Array(steps.dropFirst(cut)), skipped: skippedSoFar))
            }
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

private extension NiruxCloud.EntryData {
    var isStatus: Bool {
        if case .status = self { true } else { false }
    }

    var isRole: Bool {
        if case .role = self { true } else { false }
    }

    var isSpace: Bool {
        if case .space = self { true } else { false }
    }

    var isMessage: Bool {
        if case .message = self { true } else { false }
    }

    var stepCount: Int {
        if case .steps(let steps, _) = self { steps.count } else { 0 }
    }

    var opensWait: String? {
        switch self {
        case .waitOpened(let wait), .permissionRequested(let wait, _, _): wait
        default: nil
        }
    }

    var closesUnanswered: String? {
        if case .waitClosed(let wait, nil) = self { wait } else { nil }
    }
}

private extension NiruxCloud.Runner.Event {
    /// Kept without the journal read: it writes the same whatever the
    /// journal says.
    var writesAlone: Bool {
        switch self {
        case .said, .did: true
        default: false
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
