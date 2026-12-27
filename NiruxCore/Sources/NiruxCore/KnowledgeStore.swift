import Foundation

/// A space's bricks on disk, in `<space dir>/knowledge/`: under `bricks/`
/// one file per brick named by its id, written once; `state.json`
/// (KnowledgeState); `served.json`, what the hook receiver hands agents
/// (ServedKnowledge); `sessions/`, what each agent session got. Folders
/// 0700, files 0600. Only the app writes the bricks and the state.
public struct KnowledgeStore: Sendable {
    public static let folderName = "knowledge"
    public static let sessionsFolderName = "sessions"
    /// Bricks not closed, at most: the user validates each.
    public static let maxBricks = 20
    /// Proposals waiting for the user, at most: of the agents' own, and of
    /// what they say the user asked for.
    public static let maxPending = 3
    public static let maxRequested = 10
    /// The user's undone requests remembered, the newest.
    static let maxUndone = 50
    /// Decided proposals are kept this long, the newest `maxDecided`.
    public static let decidedLifetime: TimeInterval = 90 * 86_400
    public static let maxDecided = 100
    static let maxStateBytes = 512 * 1024
    static let maxBrickBytes = 16 * 1024
    static let maxBrickFiles = 500

    public let folder: URL

    public init(spaceFolder: URL) {
        folder = spaceFolder.appendingPathComponent(Self.folderName, isDirectory: true)
    }

    var bricksFolder: URL { folder.appendingPathComponent("bricks", isDirectory: true) }
    var stateURL: URL { folder.appendingPathComponent("state.json") }
    public var servedURL: URL { folder.appendingPathComponent(ServedKnowledge.fileName) }
    public var sessionsFolder: URL { folder.appendingPathComponent(Self.sessionsFolderName, isDirectory: true) }

    /// The bricks and their state, as read.
    public struct Loaded: Equatable, Sendable {
        /// The validated bricks, by id.
        public var bricks: [String: KnowledgeBrick]
        public var state: KnowledgeState
        /// Why it can't be changed now, or nil.
        public var readOnlyReason: String?

        public init(bricks: [String: KnowledgeBrick] = [:], state: KnowledgeState = KnowledgeState(), readOnlyReason: String? = nil) {
            self.bricks = bricks
            self.state = state
            self.readOnlyReason = readOnlyReason
        }

        /// Validated bricks, oldest first.
        public var ordered: [(id: String, brick: KnowledgeBrick)] {
            bricks.map { ($0.key, $0.value) }.sorted { ($0.brick.validatedAt ?? 0, $0.id) < ($1.brick.validatedAt ?? 0, $1.id) }
        }

        public var pending: [BrickProposal] {
            state.proposals.filter(\.isPending).sorted { $0.proposedAt < $1.proposedAt }
        }

        public func state(of id: String) -> BrickState { state.bricks[id] ?? BrickState() }

        /// What waits for the user, oldest first.
        public struct Waiting: Equatable, Sendable {
            /// Bricks a proof of which failed the last check.
            public var broken: [String] = []
            public var proposed: [String] = []
            /// How many stand.
            public var standing = 0

            public init() {}
        }

        /// Nil while the state can't be read or changed.
        public var waiting: Waiting? {
            guard readOnlyReason == nil else { return nil }
            var waiting = Waiting()
            waiting.broken = ordered.map(\.id).filter { state(of: $0).failedAt != nil && state(of: $0).closedAt == nil }
            waiting.proposed = pending.map(\.id)
            waiting.standing = standing
            return waiting
        }

        /// Bricks that aren't closed: they count against `maxBricks`.
        public var standing: Int { bricks.keys.filter { state(of: $0).closedAt == nil }.count }
    }

    public func load() -> Loaded {
        var loaded = Loaded()
        switch RegularFileRead.read(stateURL, maxBytes: Self.maxStateBytes) {
        case .missing:
            break
        case .unreadableBytes:
            loaded.readOnlyReason = "The space’s knowledge can’t be read just now: try again."
        case .tooLarge, .notARegularFile:
            loaded.readOnlyReason = "knowledge/state.json isn’t a small regular file: Nirux leaves it alone."
        case .data(let data):
            let version = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["schemaVersion"] as? Int
            if let state = try? JSONDecoder().decode(KnowledgeState.self, from: data) {
                loaded.state = state
            } else if version.map({ $0 <= KnowledgeState.currentSchemaVersion }) != false {
                // What it holds (closings, dismissals) must not be lost to an empty state.
                loaded.readOnlyReason = "knowledge/state.json can’t be read: Nirux leaves it alone."
            }
            if let version, version > KnowledgeState.currentSchemaVersion {
                loaded.readOnlyReason = "A newer Nirux keeps this space’s knowledge."
            }
        }
        loaded.bricks = readBricks()
        return loaded
    }

    /// Each `bricks/<id>.json` whose content is that id: a file changed by
    /// hand is no longer the brick it was named after.
    private func readBricks() -> [String: KnowledgeBrick] {
        var bricks: [String: KnowledgeBrick] = [:]
        let decoder = JSONDecoder()
        for name in Self.names(in: bricksFolder).sorted().prefix(Self.maxBrickFiles) where name.hasSuffix(".json") {
            let id = String(name.dropLast(5))
            guard let data = RegularFileRead.read(bricksFolder.appendingPathComponent(name), maxBytes: Self.maxBrickBytes).contents,
                  let brick = try? decoder.decode(KnowledgeBrick.self, from: data),
                  brick.id == id, brick.validatedAt != nil
            else { continue }
            bricks[id] = brick
        }
        return bricks
    }

    /// Writes `state`, without decided proposals past their lifetime or past
    /// the newest `maxDecided`.
    public func save(_ state: KnowledgeState, now: TimeInterval) throws {
        var state = state
        let recent = state.proposals.filter { proposal in
            proposal.decidedAt.map { now - $0 < Self.decidedLifetime } ?? true
        }
        let dropped = Set(recent.filter { !$0.isPending }.sorted { ($0.decidedAt ?? 0) > ($1.decidedAt ?? 0) }
            .dropFirst(Self.maxDecided).map(\.id))
        let kept = recent.filter { !dropped.contains($0.id) }
        let documents = KnowledgeBrick.documents(of: state.proposals.map(\.brick)).subtracting(KnowledgeBrick.documents(of: kept.map(\.brick)))
        state.proposals = kept
        try Self.writePrivately(try Self.encoded(state), to: stateURL)
        if !documents.isEmpty { removeDocuments(documents.subtracting(KnowledgeBrick.documents(of: readBricks().values))) }
    }

    /// Writes what changed since `before`, the bricks' files ahead of the
    /// state: one taken back would stand while its file is there.
    public func save(_ loaded: Loaded, since before: Loaded, now: TimeInterval) throws {
        let takenBack = before.bricks.filter { loaded.bricks[$0.key] == nil }
        let added = loaded.bricks.filter { before.bricks[$0.key] == nil }
        for id in takenBack.keys { try FileManager.default.removeItem(at: bricksFolder.appendingPathComponent(id + ".json")) }
        do {
            for brick in added.values { try add(brick) }
            try save(loaded.state, now: now)
        } catch {
            for brick in takenBack.values { _ = try? add(brick) }
            for id in added.keys { unlink(bricksFolder.appendingPathComponent(id + ".json").path) }
            removeDocuments(loaded.documents.subtracting(before.documents))
            throw error
        }
        removeDocuments(before.documents.subtracting(loaded.documents))
    }

    /// Writes `brick`'s file once; one already there with the same content
    /// is left as it is. Returns its id.
    @discardableResult
    public func add(_ brick: KnowledgeBrick) throws -> String {
        let id = brick.id
        let url = bricksFolder.appendingPathComponent(id + ".json")
        if let data = RegularFileRead.read(url, maxBytes: Self.maxBrickBytes).contents,
           (try? JSONDecoder().decode(KnowledgeBrick.self, from: data))?.id == id {
            return id
        }
        try Self.writePrivately(try Self.encoded(brick), to: url)
        return id
    }

    /// Writes what agents get, or removes it (nil): with nothing served, the
    /// receiver reads no further.
    public func writeServed(_ served: ServedKnowledge?) throws {
        guard let served, !served.bricks.isEmpty else {
            if unlink(servedURL.path) != 0, errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return
        }
        try Self.writePrivately(try Self.encoded(served), to: servedURL)
    }

    /// Runs `body` holding the lock file `name` of the folder; false, with
    /// nothing run, once `attempts` tries 10 ms apart fail. An append and the
    /// trim that rewrites the same file never cross.
    @discardableResult
    public func locked(_ name: String, attempts: Int, _ body: () -> Void) -> Bool {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let descriptor = open(folder.appendingPathComponent(name).path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        for _ in 0..<attempts {
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                body()
                flock(descriptor, LOCK_UN)
                return true
            }
            usleep(10_000)
        }
        return false
    }

    /// Session files untouched for `days` go: a session that old is over.
    public func removeSessions(olderThan days: Double, now: TimeInterval) {
        let folder = sessionsFolder
        for name in Self.names(in: folder) where name.hasSuffix(".json") {
            let path = folder.appendingPathComponent(name).path
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  now - TimeInterval(info.st_mtimespec.tv_sec) > days * 86_400 else { continue }
            unlink(path)
        }
    }

    static func encoded<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func names(in folder: URL) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] }

    /// Replaces `url` atomically with a 0600 file, its folders made 0700.
    public static func writePrivately(_ data: Data, to url: URL) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try PrivateFileWrite.write(data, to: url)
    }
}

// MARK: - Changes

extension KnowledgeStore.Loaded {
    /// How a brick comes in.
    public enum Step: Sendable {
        /// An agent's own idea.
        case proposal
        /// An agent says the user asked for it, and nothing proves it.
        case request
        /// The user validates the proposal that waits.
        case validation
        /// The user asked for it, or wrote it: nothing waits.
        case keeping
    }

    /// Why `brick` can't come in now, or nil.
    public enum Refusal: Equatable, Sendable {
        case invalid(String)
        case alreadyPending(since: TimeInterval)
        case dismissed(at: TimeInterval)
        /// The same brick exists, in this state.
        case exists(BrickStatus)
        /// The user took back a fact the same message asked for.
        case takenBack
        case replacesUnknown(String)
        /// It no longer stands: the one that took its place, if any.
        case replacesClosed(String, by: String?)
        /// One stands on the same subject, which `brick` doesn't replace.
        case alreadyAbout(String, sentence: String, BrickStatus)
        /// A brick it rests on that the space doesn't hold, or doesn't serve.
        case restsOnUnknown(String)
        case restsOnNotServed(String, BrickStatus)
        case tooManyPending
        case full
        case readOnly(String)
    }

    /// `askedAt`: when the user asked for it, if not now.
    public func refusal(
        of brick: KnowledgeBrick, now: TimeInterval, macOS: Int, for step: Step = .proposal, askedAt: TimeInterval? = nil
    ) -> Refusal? {
        if let reason = readOnlyReason { return .readOnly(reason) }
        if let problem = brick.problem { return .invalid(problem) }
        if step != .validation, brick.words.contains(where: KnowledgeText.looksSecret) { return .invalid(KnowledgeBrick.secretProblem) }
        let id = brick.id
        // Asked for again since it closed, a brick reopens.
        let isAskedAgain = step == .keeping && state(of: id).closedAt.map { askedAt ?? now > $0 } == true
        if let status = status(of: id, now: now, macOS: macOS), !isAskedAgain { return .exists(status) }
        if step != .validation, let askedAt, tookBack(whatWasAskedAt: askedAt) { return .takenBack }
        if step != .validation, let same = state.proposals.first(where: { $0.id == id }) {
            if let dismissed = same.dismissedAt { return .dismissed(at: dismissed) }
            if same.isPending { return .alreadyPending(since: same.proposedAt) }
        }
        if let replaced = brick.replaces {
            guard bricks[replaced] != nil else { return .replacesUnknown(replaced) }
            if step == .request || step == .keeping, state(of: replaced).closedAt != nil {
                return .replacesClosed(replaced, by: state(of: replaced).replacedBy)
            }
        }
        if step != .proposal, brick.scope.isSpace || step != .validation, let other = ordered.first(where: {
            $0.id != brick.replaces && $0.brick.scope == brick.scope && state(of: $0.id).closedAt == nil
                && $0.brick.subject.compare(brick.subject, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }), let status = status(of: other.id, now: now, macOS: macOS) { return .alreadyAbout(other.id, sentence: other.brick.sentence, status) }
        for base in brick.restsOn ?? [] {
            guard let status = status(of: base, now: now, macOS: macOS) else { return .restsOnUnknown(base) }
            guard status.isServed else { return .restsOnNotServed(base, status) }
        }
        let others = pending.filter { $0.id != id }
        let requested = others.filter { $0.isRequested == true }.count
        switch step {
        case .proposal where others.count - requested >= KnowledgeStore.maxPending: return .tooManyPending
        case .request where requested >= KnowledgeStore.maxRequested: return .tooManyPending
        default: break
        }
        // A replacement takes its brick's place. What waits counts only
        // for what would wait too: the user's own choice comes first.
        let freed = brick.replaces.map { state(of: $0).closedAt == nil } == true ? 1 : 0
        let waits = step == .proposal || step == .request
        guard standing - freed + (waits ? others.count : 0) < KnowledgeStore.maxBricks else { return .full }
        return nil
    }

    /// Marks the proposal `id` validated and returns its brick, dated, to
    /// write before the state; nil when it no longer waits.
    public mutating func validate(_ id: String, now: TimeInterval) -> KnowledgeBrick? {
        guard let index = state.proposals.firstIndex(where: { $0.id == id && $0.isPending }) else { return nil }
        state.proposals[index].validatedAt = now
        return keep(state.proposals[index].brick, now: now, askedAt: state.proposals[index].askedAt)
    }

    /// A message asks once: what the user undid, retired or dismissed since
    /// isn't kept again from it, in other words either.
    private func tookBack(whatWasAskedAt time: TimeInterval) -> Bool {
        state.undoneRequests?.contains(time) == true
            || state.proposals.contains { $0.askedAt == time && $0.dismissedAt != nil }
            || state.bricks.contains { $0.value.askedAt == time && !leavesOneStanding($0.key) }
    }

    /// Whether `id` stands, or the last of those that replaced it.
    private func leavesOneStanding(_ id: String) -> Bool {
        var (last, seen) = (id, Set<String>())
        while seen.insert(last).inserted, let next = state(of: last).replacedBy { last = next }
        return bricks[last] != nil && state(of: last).closedAt == nil
    }

    /// Makes `brick` stand, in the place of the one it replaces.
    @discardableResult
    public mutating func keep(_ brick: KnowledgeBrick, now: TimeInterval, askedAt: TimeInterval? = nil) -> KnowledgeBrick {
        let id = brick.id
        var brick = brick
        brick.validatedAt = now
        bricks[id] = brick
        if state.bricks[id]?.closedAt != nil {
            state.bricks[id] = BrickState()
            state.bricks[id]?.reconfirmedAt = now
        }
        state.bricks[id] = state.bricks[id] ?? BrickState()
        if let askedAt { state.bricks[id]?.askedAt = askedAt }
        if let replaced = brick.replaces, bricks[replaced] != nil {
            var old = state(of: replaced)
            if old.closedAt == nil {
                old.closedAt = now
                old.closedBecause = "Replaced by a newer brick."
            }
            // A brick two proposals replaced keeps the first.
            if old.replacedBy == nil { old.replacedBy = id }
            state.bricks[replaced] = old
        }
        return brick
    }

    /// The user read an agent's flag: no longer listed.
    public mutating func dismissFlag(_ id: String) -> Bool {
        guard !(state.dismissedFlags ?? []).contains(id) else { return false }
        state.dismissedFlags = (state.dismissedFlags ?? []) + [id]
        return true
    }

    public mutating func dismiss(_ id: String, now: TimeInterval) -> Bool {
        guard let index = state.proposals.firstIndex(where: { $0.id == id && $0.isPending }) else { return false }
        state.proposals[index].dismissedAt = now
        return true
    }

    /// Served again: no longer suspect, its expiry and macOS version from now.
    public mutating func reconfirm(_ id: String, now: TimeInterval, macOS: Int) -> Bool {
        guard bricks[id] != nil, state(of: id).closedAt == nil else { return false }
        var brick = state(of: id)
        brick.reconfirmedAt = now
        brick.reconfirmedMacOS = macOS
        brick.suspectAt = nil
        brick.suspectBecause = nil
        brick.failedAt = nil
        brick.failedBecause = nil
        brick.failedProofs = nil
        state.bricks[id] = brick
        return true
    }

    public mutating func close(_ id: String, because reason: String, now: TimeInterval) -> Bool {
        guard bricks[id] != nil, state(of: id).closedAt == nil else { return false }
        var brick = state(of: id)
        brick.closedAt = now
        brick.closedBecause = reason
        state.bricks[id] = brick
        return true
    }

    /// Not served until reconfirmed; an earlier reason stays.
    public mutating func suspect(_ id: String, because reason: String, now: TimeInterval) -> Bool {
        guard bricks[id] != nil, state(of: id).closedAt == nil, state(of: id).suspectAt == nil else { return false }
        var brick = state(of: id)
        brick.suspectAt = now
        brick.suspectBecause = reason
        state.bricks[id] = brick
        return true
    }
}
