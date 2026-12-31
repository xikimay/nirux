import Foundation

// MARK: - Files

extension MergeQueue {
    /// A repository's queue files in its project's folder, next to
    /// board.json: `queues/<owner>/<name>/`, the journal and the saved
    /// state. A dry run writes its own, so it never touches a live queue's.
    struct Files: Equatable, Sendable {
        let stateDirectory: URL
        let journal: URL
        let state: URL
        /// The pull requests tasks asked to queue (`TaskAsk`).
        let taskAsks: URL
        /// Where the state was kept before a space had one queue per
        /// repository: read for its repository, never written.
        let legacyState: URL

        /// Nil for a project id that isn't a plain name, or a repository
        /// board.json couldn't name.
        init?(projectID: String, repository: GitHubRepository, stateDirectory: URL, dryRun: Bool) {
            guard let folder = SpaceBrief.directory(spaceID: projectID, stateDirectory: stateDirectory),
                  GitHubRepository.isValid(ownerAndName: repository.ownerAndName)
            else { return nil }
            let queueFolder = folder.appendingPathComponent("queues", isDirectory: true)
                .appendingPathComponent(repository.owner, isDirectory: true)
                .appendingPathComponent(repository.name, isDirectory: true)
            self.stateDirectory = stateDirectory
            journal = queueFolder.appendingPathComponent(dryRun ? "queue.dry-run.log" : "queue.log")
            state = queueFolder.appendingPathComponent(dryRun ? "queue-state.dry-run.json" : "queue-state.json")
            taskAsks = queueFolder.appendingPathComponent(dryRun ? "task-asks.dry-run.json" : "task-asks.json")
            legacyState = folder.appendingPathComponent(dryRun ? "queue-state.dry-run.json" : "queue-state.json")
        }
    }
}

// MARK: - Saved state (section 3.5, restarts)

extension MergeQueue {
    /// The queue as saved after each step, so the board can say where a
    /// queue was when Nirux quit. A queue never resumes by itself: a saved
    /// running one reads as stopped, interrupted. A Resume takes up its
    /// train when that one only waited for its checks (`resumableTrain`).
    struct SavedQueue: Codable, Equatable, Sendable {
        enum Status: String, Codable, Sendable {
            case running
            case stopping
            case stopped
            case finished
        }

        static let schemaVersion = 1
        static let maxFileBytes = 1_000_000

        var schemaVersion = SavedQueue.schemaVersion
        var repository: String
        var baseBranch: String
        var postMergeWorkflow: String?
        var cadence: Cadence?
        var effectiveCadence: Cadence { cadence ?? .standard }
        var startedBy: NextList.Author?
        /// All that a Nirux from before `startedBy` wrote, and reads.
        var startedByLead: Bool?
        var starter: NextList.Author? { startedBy ?? startedByLead.map { $0 ? .lead : .user } }
        var dryRun: Bool
        var savedAt: Date
        var status: Status
        var stopReason: StopReason?
        var entries: [Entry]
        var current: Int?
        var train: Train?
        /// A mutating call sent whose effect GitHub hasn't shown yet: "merge
        /// of #52 at abc1234".
        var inFlight: String?
        /// The engine's `waited`, for the next Start.
        var waited: [Int]?
        /// The next Start's list when all of it was the Lead's (`NextList`), until the user claims it. Nil: it is the user's.
        var leads: [Int]?
        /// A train's queue as its engine held it, for a Resume.
        var memory: Engine.Memory?
        /// The rest of the settings it ran with: a Resume runs with the same ones only.
        var requiredChecks: [String]?
        var mergeMethod: String?
        var checksTimeoutMinutes: Int?
        var postMergeTimeoutMinutes: Int?

        init(engine: Engine, leads: [Int]? = nil, dryRun: Bool, savedAt: Date) {
            self.leads = leads
            waited = engine.waited.isEmpty ? nil : engine.waited
            startedBy = engine.startedBy
            startedByLead = engine.startedBy != .user
            cadence = engine.cadence
            repository = engine.settings.repository
            baseBranch = engine.settings.baseBranch
            postMergeWorkflow = engine.settings.postMergeWorkflow
            memory = engine.cadence == .train ? engine.memory : nil
            requiredChecks = engine.settings.requiredChecks
            mergeMethod = engine.settings.mergeMethod.rawValue
            checksTimeoutMinutes = engine.settings.checksTimeoutMinutes
            postMergeTimeoutMinutes = engine.settings.postMergeTimeoutMinutes
            self.dryRun = dryRun
            self.savedAt = savedAt
            entries = engine.entries
            current = engine.current
            train = engine.train?.saved
            inFlight = engine.unconfirmedMutation.map(Engine.describe)
            switch engine.phase {
            case .idle, .running, .paused: status = .running
            case .stopping: status = .stopping
            case .stopped(let reason):
                status = .stopped
                stopReason = reason
            case .finished: status = .finished
            }
        }

        var isRunning: Bool { status == .running || status == .stopping }

        /// The stops that close nothing of a train: no runner, checks not done, Nirux quitting, GitHub not answering.
        static let resumableStops: Set<StopReason.Kind> = [.runner, .checksUnfinished, .interrupted, .github]

        /// The train a Resume takes up: left by such a stop while its open pull request waited for its checks, no
        /// call to GitHub unanswered.
        var resumableTrain: Train? {
            guard status == .stopped, effectiveCadence == .train, !dryRun, inFlight == nil, memory != nil, let kind = stopReason?.kind,
                  Self.resumableStops.contains(kind), let train, train.canResume, !riding.isEmpty else { return nil }
            return train
        }

        /// The pull requests of its train, but those the user took back.
        var riding: [Int] {
            (train?.parts.map(\.number) ?? []).filter { number in !entries.contains { $0.number == number && $0.isTakenBack } }
        }

        /// A Resume would merge it.
        func resumes(_ number: Int) -> Bool {
            guard resumableTrain != nil, let index = entries.firstIndex(where: { $0.number == number }) else { return false }
            guard case .stopped(let reason) = entries[index].step else { return entries[index].step == .waiting }
            return riding.contains(number) || (memory?.groups.first?.contains(index) == true && [.conflict, .dependency].contains(reason.kind))
        }

        /// The user's no to these, once it has stopped. False: it left none of them.
        /// Once nothing of its train is left to ride, no Resume takes it up.
        mutating func takeBack(_ numbers: Set<Int>) -> Bool {
            let resumable = resumableTrain
            let left = entries.indices.filter { index in
                let entry = entries[index]
                return numbers.contains(entry.number) && entry.step != .done && entry.mergeCommit == nil && !entry.isTakenBack
            }
            for index in left { entries[index].step = .stopped(.takenBack) }
            // An older Nirux would take the train up as it is, with them.
            if resumable != nil, train?.parts.map(\.number) != riding { train?.step = .closing(.takenBack) }
            if let resumable, resumableTrain == nil, let reason = stopReason {
                let said = resumable.resumeHint.map { reason.message.replacingOccurrences(of: $0, with: "") } ?? reason.message
                stopReason = reason.saying(said).appending(resumable.leftBehind)
            }
            return !left.isEmpty
        }

        /// It left a train on GitHub that no Resume takes up: a person looks at it first.
        var leftStrayTrain: Bool { train?.leftBehind != nil && resumableTrain == nil }

        /// Whether it ran with exactly these settings.
        func ran(with settings: BoardConfig.QueueSettings) -> Bool {
            repository == settings.repository && baseBranch == settings.baseBranch && postMergeWorkflow == settings.postMergeWorkflow
                && requiredChecks == settings.requiredChecks && mergeMethod == settings.mergeMethod.rawValue
                && checksTimeoutMinutes == settings.checksTimeoutMinutes && postMergeTimeoutMinutes == settings.postMergeTimeoutMinutes
        }

        /// Where a running queue is: "waiting for the nightly of #52".
        var stepDescription: String {
            if let train { return train.stepDescription(workflow: postMergeWorkflow) }
            return current.flatMap { entries[safe: $0] }?.stepDescription(workflow: postMergeWorkflow) ?? "starting"
        }

        /// The same queue, whenever it was saved: nothing to write again.
        func isSame(as other: SavedQueue?) -> Bool {
            guard let other else { return false }
            var copy = self
            copy.savedAt = other.savedAt
            return copy == other
        }

        /// "Interrupted while waiting for the nightly of #52": what a queue
        /// saved as running says after a restart.
        func interrupted() -> SavedQueue {
            guard isRunning else { return self }
            var saved = self
            let entry = current.flatMap { entries[safe: $0] }
            var message = "Interrupted while " + stepDescription + ": Nirux quit."
            if let inFlight {
                message += " Its \(inFlight) was sent but not answered: check \(train?.name ?? entry.map { "#\($0.number)" } ?? "it") on GitHub."
            } else if effectiveCadence == .train, !dryRun, memory != nil, let hint = train.flatMap({ $0.canResume ? $0.resumeHint : nil }) {
                message += hint
            } else if let leftBehind = train?.leftBehind {
                message += leftBehind
            }
            let reason = StopReason(kind: .interrupted, message: message)
            saved.status = .stopped
            saved.stopReason = reason
            for index in saved.entries.indices where saved.entries[index].step.isActive {
                // A train that landed brought their heads into the base.
                if let part = train?.landedPart(saved.entries[index].number) {
                    saved.entries[index].step = .done
                    saved.entries[index].mergeCommit = saved.entries[index].mergeCommit ?? part.commit
                } else {
                    saved.entries[index].step = .stopped(reason)
                }
            }
            return saved
        }

        static func load(from url: URL) -> SavedQueue? {
            guard let data = RegularFileRead.read(url, maxBytes: maxFileBytes).contents,
                  let saved = try? decoder.decode(SavedQueue.self, from: data),
                  saved.schemaVersion <= schemaVersion
            else { return nil }
            return saved
        }

        func save(to url: URL) {
            guard var data = try? SavedQueue.encoder.encode(self) else { return }
            data.append(0x0A)
            do {
                try PrivateFileWrite.write(data, to: url)
            } catch {
                NiruxDebugLog.log("MergeQueue: could not save \(url.path): \(error)")
            }
        }

        private static let encoder: JSONEncoder = {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            return encoder
        }()

        private static let decoder: JSONDecoder = {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return decoder
        }()
    }

}

// MARK: - Journal (section 4)

extension MergeQueue {
    /// One JSON line per action in `queue.log`: time, pull request, step,
    /// the command a mutation ran, and what came of it. Capped at 1 MB,
    /// keeping one previous file. Never holds a token.
    struct Journal: Sendable {
        struct Line: Codable, Equatable, Sendable {
            let time: String
            let pr: Int?
            let step: String
            var command: String?
            let result: String
        }

        static let maxBytes = 1_000_000

        let url: URL
        var maxBytes = Journal.maxBytes

        var previousURL: URL { url.appendingPathExtension("1") }

        static func line(_ note: Note, at date: Date) -> Line {
            Line(time: timestamp(date), pr: note.number, step: note.step, command: nil, result: redacted(note.message))
        }

        static func line(
            number: Int?, step: String, command: String, result: String, at date: Date
        ) -> Line {
            Line(time: timestamp(date), pr: number, step: step, command: redacted(command), result: redacted(result))
        }

        static func timestamp(_ date: Date) -> String {
            ISO8601DateFormatter.string(from: date, timeZone: TimeZone(secondsFromGMT: 0)!, formatOptions: [.withInternetDateTime])
        }

        /// Tokens that an error message could echo are masked.
        static func redacted(_ text: String) -> String { MergeQueue.redacted(text) }

        /// Appends, moving the journal to its previous file first when the
        /// lines would take it past `maxBytes`. The files are 0600.
        func append(_ lines: [Line]) {
            guard !lines.isEmpty else { return }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var data = Data()
            for line in lines {
                guard let encoded = try? encoder.encode(line) else { continue }
                data.append(encoded)
                data.append(0x0A)
            }
            let fileManager = FileManager.default
            do {
                try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            } catch {
                return NiruxDebugLog.log("MergeQueue: could not create \(url.deletingLastPathComponent().path): \(error)")
            }
            let size = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            if size > 0, size + data.count > maxBytes {
                try? fileManager.removeItem(at: previousURL)
                try? fileManager.moveItem(at: url, to: previousURL)
            }
            let descriptor = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else {
                return NiruxDebugLog.log("MergeQueue: could not open \(url.path): errno \(errno)")
            }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try? handle.write(contentsOf: data)
        }
    }
}

// MARK: - One queue per repository (section 3.4)

/// An exclusive `flock` on one file per repository, in a folder that
/// doesn't follow `NIRUX_STATE_DIR`: a live queue in any Nirux process
/// (the installed app, an older release left beside it, a build with
/// `NIRUX_MERGE_QUEUE_LIVE=1`) holds it.
/// The kernel releases it when the process dies, so a reused pid can't
/// leave it stale. A lock is taken per open file, so two in one process
/// exclude each other too. Sendable so the controller can release it on
/// its file queue, after the last write; nothing else touches it then.
final class MergeQueueLock: @unchecked Sendable {
    let url: URL
    private var descriptor: Int32

    static var defaultFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nirux", isDirectory: true)
            .appendingPathComponent("locks", isDirectory: true)
    }

    /// `owner+name.lock`, lowercased: `+` is in neither.
    static func fileName(for repository: GitHubRepository) -> String {
        "\(repository.owner)+\(repository.name).lock"
    }

    static func mayBeHeld(at url: URL) -> Bool {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return errno != ENOENT }
        defer { close(descriptor) }
        return flock(descriptor, LOCK_SH | LOCK_NB) != 0
    }

    static func anyMayBeHeld(in folder: URL) -> Bool {
        do {
            return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .contains { $0.pathExtension == "lock" && mayBeHeld(at: $0) }
        } catch {
            return (error as NSError).code != NSFileReadNoSuchFileError
        }
    }

    private init(url: URL, descriptor: Int32) {
        self.url = url
        self.descriptor = descriptor
    }

    /// Nil when another queue holds it, or the file can't be opened.
    static func acquire(repository: GitHubRepository, folder: URL) -> MergeQueueLock? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(fileName(for: repository))
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return nil
        }
        // For whoever looks: which process holds it.
        ftruncate(descriptor, 0)
        let pid = "\(ProcessInfo.processInfo.processIdentifier)\n"
        _ = pid.withCString { write(descriptor, $0, strlen($0)) }
        return MergeQueueLock(url: url, descriptor: descriptor)
    }

    func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    deinit { release() }
}
