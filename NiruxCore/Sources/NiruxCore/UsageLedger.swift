import Foundation

/// The Nirux spaces and tasks usage is attributed to: plain values the app
/// builds from its stores.
public struct UsageCatalog: Equatable, Sendable {
    public struct Space: Equatable, Sendable {
        public var id: String
        /// Main checkouts of its repositories: their worktrees sit beside
        /// them (`<checkout>.<name>`).
        public var repositories: [String]
        public var folders: [String]

        public init(id: String, repositories: [String] = [], folders: [String] = []) {
            self.id = id
            self.repositories = repositories
            self.folders = folders
        }
    }

    public struct Task: Equatable, Sendable {
        public var id: String
        public var spaceID: String
        /// Its worktree or folder.
        public var folder: String?

        public init(id: String, spaceID: String, folder: String? = nil) {
            self.id = id
            self.spaceID = spaceID
            self.folder = folder
        }
    }

    public var spaces: [Space]
    /// The first of two tasks in one folder wins it: list open tasks first.
    public var tasks: [Task]
    /// The task each recorded agent session ran in.
    public var sessionTasks: [UsageSessionKey: String]

    public init(spaces: [Space] = [], tasks: [Task] = [], sessionTasks: [UsageSessionKey: String] = [:]) {
        self.spaces = spaces
        self.tasks = tasks
        self.sessionTasks = sessionTasks
    }
}

public struct UsageAttribution: Hashable, Sendable {
    /// Nil outside Nirux's spaces.
    public var spaceID: String?
    public var taskID: String?

    public init(spaceID: String? = nil, taskID: String? = nil) {
        self.spaceID = spaceID
        self.taskID = taskID
    }
}

/// Attributes a session to the task it was recorded in, else to the
/// innermost task folder, space anchor or worktree of a space's repository
/// holding its working directory.
struct UsageAttributor: Sendable {
    private let tasksByID: [String: UsageCatalog.Task]
    private let sessionTasks: [UsageSessionKey: String]
    private let tasksByFolder: [String: UsageCatalog.Task]
    private let spacesByFolder: [String: String]
    private let repositories: [(checkout: String, spaceID: String)]

    init(_ catalog: UsageCatalog) {
        tasksByID = Dictionary(catalog.tasks.map { ($0.id, $0) }) { first, _ in first }
        sessionTasks = catalog.sessionTasks
        tasksByFolder = Dictionary(catalog.tasks.compactMap { task in task.folder.map { (Self.normalized($0), task) } }) { first, _ in first }
        repositories = catalog.spaces.flatMap { space in space.repositories.map { (Self.normalized($0), space.id) } }
        let folders = catalog.spaces.flatMap { space in space.folders.map { (Self.normalized($0), space.id) } }
        spacesByFolder = Dictionary(repositories + folders) { first, _ in first }
    }

    /// A deleted folder, which realpath can't resolve, still matches its
    /// recorded form through `/tmp` → `/private/tmp`.
    private static func normalized(_ path: String) -> String {
        path.realPath ?? URL(fileURLWithPath: path).standardizedFileURL.path.expandingSystemAliases
    }

    func boundAttribution(_ key: UsageSessionKey) -> UsageAttribution? {
        sessionTasks[key].flatMap { tasksByID[$0] }.map { UsageAttribution(spaceID: $0.spaceID, taskID: $0.id) }
    }

    func folderAttribution(_ cwd: String) -> UsageAttribution {
        var path: String? = Self.normalized(cwd)
        while let folder = path, folder.count > 1 {
            if let task = tasksByFolder[folder] { return UsageAttribution(spaceID: task.spaceID, taskID: task.id) }
            if let spaceID = spacesByFolder[folder] ?? worktreeSpace(folder) { return UsageAttribution(spaceID: spaceID) }
            path = (folder as NSString).deletingLastPathComponent
        }
        return UsageAttribution()
    }

    func attribution(_ key: UsageSessionKey, cwd: String?) -> UsageAttribution {
        if let bound = boundAttribution(key) { return bound }
        return cwd.map(folderAttribution) ?? UsageAttribution()
    }

    /// A live worktree beside a checkout (`<checkout>.<name>`, as Nirux
    /// names them) whose `.git` file points into that checkout's git folder:
    /// a clone named alike is not one.
    private func worktreeSpace(_ folder: String) -> String? {
        guard repositories.contains(where: { folder.hasPrefix($0.checkout + ".") && !folder.dropFirst($0.checkout.count).contains("/") }),
              let data = RegularFileRead.read(URL(fileURLWithPath: folder + "/.git"), maxBytes: 4096).contents,
              let line = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              line.hasPrefix("gitdir: ") else { return nil }
        let gitDirectory = Self.normalized(String(line.dropFirst("gitdir: ".count)))
        return repositories.first { gitDirectory.hasPrefix($0.checkout + "/.git/worktrees/") }?.spaceID
    }
}

/// One agent session's usage, attributed to its Nirux space and task.
public struct UsageSession: Equatable, Sendable {
    public var key: UsageSessionKey
    public var cwd: String?
    public var attribution = UsageAttribution()
    public var model: String?
    /// Context of its latest response; for Claude, nil right after a
    /// compaction.
    public var contextTokens: Int?
    public var contextWindow: Int?
    public var subagents = 0
    /// Codex's, oldest first.
    public var rateLimitReadings: [CodexRateLimits] = []
    public var rateLimits: CodexRateLimits? { rateLimitReadings.last }
    /// Its responses, then each subagent's, each in time order.
    public var events: [UsageEvent]

    public init(
        key: UsageSessionKey,
        cwd: String? = nil,
        attribution: UsageAttribution = UsageAttribution(),
        model: String? = nil,
        contextTokens: Int? = nil,
        contextWindow: Int? = nil,
        subagents: Int = 0,
        rateLimitReadings: [CodexRateLimits] = [],
        events: [UsageEvent]
    ) {
        self.key = key
        self.cwd = cwd
        self.attribution = attribution
        self.model = model
        self.contextTokens = contextTokens
        self.contextWindow = contextWindow
        self.subagents = subagents
        self.rateLimitReadings = rateLimitReadings
        self.events = events
    }
}

/// Usage summed over responses.
public struct UsageSummary: Equatable, Sendable {
    public var calls = 0
    public var totals = TokenCounts()
    public var weightedTokens = 0.0
    /// The part of `weightedTokens` subagents spent.
    public var subagentWeightedTokens = 0.0
    public var peakContextTokens = 0
    /// Responses that rewrote a cold cache, and what they cost.
    public var coldRewrites = 0
    public var coldRewriteWeightedTokens = 0.0
    /// The part of `weightedTokens` spent with a context of
    /// `heavyContextTokens` or more.
    public var heavyContextWeightedTokens = 0.0
    /// The part of those that the context past `heavyContextTokens` cost:
    /// what compacting there would have saved, about.
    public var heavyContextExcessWeightedTokens = 0.0
    public var lastActivity: TimeInterval = 0
    public private(set) var sessions: Set<UsageSessionKey> = []
    /// As `<session ID>/<subagent ID>`.
    public private(set) var subagents: Set<String> = []

    public init() {}

    /// How long a cache outlives its last use: 5 minutes, or an hour while
    /// the stream writes hour-long entries (Claude Code's own sessions).
    public static let cacheLifetime: TimeInterval = 5 * 60
    public static let hourCacheLifetime: TimeInterval = 60 * 60
    /// From this many tokens rewritten: cache writes for Claude, uncached
    /// input for Codex and agy.
    public static let coldRewriteTokens = 20_000
    /// The context past which Nirux offers a compaction or a fresh start.
    public static let heavyContextTokens = 280_000

    mutating func add(
        _ event: UsageEvent,
        of session: UsageSessionKey,
        afterCacheExpiry: Bool,
        price: (input: Double, output: Double, cacheRead: Double),
        subagentKey: String?
    ) {
        addPrecomputed(
            event,
            of: session,
            weighted: event.counts.weighted(price: price),
            coldRewriteWeighted: afterCacheExpiry ? Self.coldRewriteWeighted(event, of: session.agent, price: price) : nil,
            subagentKey: subagentKey
        )
    }

    /// What a response after its cache expired spent rewriting it, from
    /// `coldRewriteTokens` on: cache writes for Claude, uncached input for
    /// Codex and agy.
    static func coldRewriteWeighted(
        _ event: UsageEvent, of agent: UsageAgent, price: (input: Double, output: Double, cacheRead: Double)
    ) -> Double? {
        let rewrite = agent == .codex || agent == .agy
            ? TokenCounts(input: event.counts.input)
            : TokenCounts(cacheWrite: event.counts.cacheWrite, hourCacheWrite: event.counts.hourCacheWrite)
        return rewrite.context >= coldRewriteTokens ? rewrite.weighted(price: price) : nil
    }

    mutating func addPrecomputed(
        _ event: UsageEvent,
        of session: UsageSessionKey,
        weighted: Double,
        coldRewriteWeighted: Double?,
        subagentKey: String?
    ) {
        calls += 1
        totals += event.counts
        weightedTokens += weighted
        peakContextTokens = max(peakContextTokens, event.contextTokens)
        lastActivity = max(lastActivity, event.timestamp)
        sessions.insert(session)
        if event.contextTokens >= Self.heavyContextTokens {
            heavyContextWeightedTokens += weighted
            heavyContextExcessWeightedTokens += weighted * Double(event.contextTokens - Self.heavyContextTokens) / Double(event.contextTokens)
        }
        if let subagentKey {
            subagentWeightedTokens += weighted
            subagents.insert(subagentKey)
        }
        if let coldRewriteWeighted {
            coldRewrites += 1
            coldRewriteWeightedTokens += coldRewriteWeighted
        }
    }
}

extension UsageSession {
    /// Its responses in order, each with whether its stream's cache had
    /// expired before it and, for a subagent's, `<session ID>/<subagent ID>`.
    func walkResponses(_ body: (_ event: UsageEvent, _ afterCacheExpiry: Bool, _ subagentKey: String?) -> Void) {
        var mainStream: (lastUse: TimeInterval, cacheLifetime: TimeInterval)?
        var subStreams: [String: (lastUse: TimeInterval?, cacheLifetime: TimeInterval, key: String)] = [:]
        for event in events {
            let afterCacheExpiry: Bool
            let subagentKey: String?
            if let subID = event.subagentID {
                let stream = subStreams[subID]
                afterCacheExpiry = stream?.lastUse.map { event.timestamp - $0 >= stream!.cacheLifetime } ?? false
                let streamKey = stream?.key ?? (key.id + "/" + subID)
                subagentKey = streamKey
                if event.timestamp > 0 {
                    let lifetime = event.counts.cacheWrite == 0 ? stream?.cacheLifetime
                        : event.counts.hourCacheWrite > 0 ? UsageSummary.hourCacheLifetime : UsageSummary.cacheLifetime
                    subStreams[subID] = (event.timestamp, lifetime ?? UsageSummary.cacheLifetime, streamKey)
                } else if stream == nil {
                    subStreams[subID] = (nil, UsageSummary.cacheLifetime, streamKey)
                }
            } else {
                afterCacheExpiry = mainStream.map { event.timestamp - $0.lastUse >= $0.cacheLifetime } ?? false
                subagentKey = nil
                if event.timestamp > 0 {
                    let lifetime = event.counts.cacheWrite == 0 ? mainStream?.cacheLifetime
                        : event.counts.hourCacheWrite > 0 ? UsageSummary.hourCacheLifetime : UsageSummary.cacheLifetime
                    mainStream = (event.timestamp, lifetime ?? UsageSummary.cacheLifetime)
                }
            }
            body(event, afterCacheExpiry, subagentKey)
        }
    }
}

/// Each model's price, worked out once in a pass.
struct ModelPrices {
    private var known: [String: (input: Double, output: Double, cacheRead: Double)] = [:]

    mutating func of(_ model: String?) -> (input: Double, output: Double, cacheRead: Double) {
        guard let model else { return TokenCounts.price(nil) }
        if let price = known[model] { return price }
        let price = TokenCounts.price(model)
        known[model] = price
        return price
    }
}

extension Sequence where Element == UsageSession {
    /// The responses made since `since`, summed by `key`; a nil key leaves
    /// a response out.
    public func summaries<Key: Hashable>(
        since: TimeInterval,
        by key: (UsageSession, UsageEvent) -> Key?
    ) -> [Key: UsageSummary] {
        var summaries: [Key: UsageSummary] = [:]
        var prices = ModelPrices()
        for session in self {
            session.walkResponses { event, afterCacheExpiry, subagentKey in
                guard event.timestamp >= since, let group = key(session, event) else { return }
                summaries[group, default: UsageSummary()].add(
                    event,
                    of: session.key,
                    afterCacheExpiry: afterCacheExpiry,
                    price: prices.of(event.model),
                    subagentKey: subagentKey
                )
            }
        }
        return summaries
    }

    public func summary(since: TimeInterval) -> UsageSummary {
        summaries(since: since) { _, _ in true }[true] ?? UsageSummary()
    }
}

/// Where the agents keep their transcripts, under a home folder.
public struct UsageSources: Equatable, Sendable {
    public var claudeProjects: String
    public var codexSessions: String
    public var agyBrain: String
    /// `NiruxOneShotLog`'s folder, when Nirux's runs are counted.
    public var niruxOneShots: String?

    public init(home: String = NSHomeDirectory(), niruxOneShots: String? = nil) {
        claudeProjects = home + "/.claude/projects"
        codexSessions = home + "/.codex/sessions"
        agyBrain = home + "/.gemini/antigravity-cli/brain"
        self.niruxOneShots = niruxOneShots
    }
}

/// Every agent session's token usage, read incrementally from the agents'
/// own transcripts (numbers only, never text), attributed to Nirux spaces
/// and tasks.
public struct UsageLedger: Sendable {
    public let sources: UsageSources
    public var catalog: UsageCatalog {
        didSet {
            attributor = UsageAttributor(catalog)
            cachedSessions = buildSessions()
        }
    }
    private var attributor: UsageAttributor
    private var claude: [String: ClaudeSessionReader] = [:]
    private var codex: [String: TranscriptLineReader<CodexRolloutUsageParser>] = [:]
    private var agy: [String: TranscriptLineReader<AgyTranscriptUsageParser>] = [:]
    private var oneShots: [String: TranscriptLineReader<NiruxOneShotUsageParser>] = [:]
    /// Built by each refresh that caught up, which is when `sessions` is read.
    private var cachedSessions: [UsageSession] = []
    private var isCaughtUp = false

    public init(sources: UsageSources = UsageSources(), catalog: UsageCatalog = UsageCatalog()) {
        self.sources = sources
        self.catalog = catalog
        attributor = UsageAttributor(catalog)
    }

    /// Follows the transcripts written since `since` (the widest window
    /// summaries will ask for: widening it later reads them all again),
    /// forgetting the others, then reads what they gained, `budget` bytes
    /// at most. Returns false when more is left to read: refresh again at
    /// once, and show `sessions` only once caught up, or they miss recent
    /// responses.
    public mutating func refresh(since: TimeInterval, budget: Int = 128 << 20) -> Bool {
        var claudeStatuses: [String: FileStatus] = [:]
        var codexStatuses: [String: FileStatus] = [:]
        var agyStatuses: [String: FileStatus] = [:]
        var oneShotStatuses: [String: FileStatus] = [:]

        // Any entry may be a folder or a link to one, as contentsOfDirectory followed them.
        var recentClaude: [String] = []
        for projEntry in PosixDirectory.list(sources.claudeProjects) {
            let projPath = sources.claudeProjects + "/" + projEntry.name
            var others = Set<String>()
            var jsonlNames: [String] = []
            for child in PosixDirectory.list(projPath) {
                if child.name.hasSuffix(".jsonl") {
                    jsonlNames.append(child.name)
                } else {
                    others.insert(child.name)
                }
            }
            for name in jsonlNames {
                let path = projPath + "/" + name
                if let status = FileStatus(path), status.isFile, status.modifiedAt >= since {
                    recentClaude.append(path)
                    claudeStatuses[path] = status
                    continue
                }
                // A subagent can run on while its session's own transcript waits.
                let stem = String(name.dropLast(6))
                guard others.contains(stem) else { continue }
                let subFolder = projPath + "/" + stem + "/subagents"
                if PosixDirectory.list(subFolder).contains(where: { sub in
                    FileStatus(subFolder + "/" + sub.name).map { $0.isFile && $0.modifiedAt >= since } ?? false
                }) {
                    recentClaude.append(path)
                }
            }
        }

        var recentCodex: [String] = []
        Self.collectRecentCodex(in: sources.codexSessions, since: since, into: &recentCodex, statuses: &codexStatuses)

        var recentAgy: [String] = []
        for conv in PosixDirectory.list(sources.agyBrain) {
            let path = sources.agyBrain + "/" + conv.name + "/.system_generated/logs/transcript_full.jsonl"
            if let status = FileStatus(path), status.isFile, status.modifiedAt >= since {
                recentAgy.append(path)
                agyStatuses[path] = status
            }
        }

        var recentOneShots: [String] = []
        if let folder = sources.niruxOneShots {
            for entry in PosixDirectory.list(folder)
            where entry.name.hasPrefix(NiruxOneShotLog.filePrefix) && entry.name.hasSuffix(".jsonl") {
                let path = folder + "/" + entry.name
                if let status = FileStatus(path), status.isFile, status.modifiedAt >= since {
                    recentOneShots.append(path)
                    oneShotStatuses[path] = status
                }
            }
        }

        Self.follow(recentClaude, readers: &claude, make: ClaudeSessionReader.init(path:))
        Self.follow(recentCodex, readers: &codex) { TranscriptLineReader(path: $0) }
        Self.follow(recentAgy, readers: &agy) { TranscriptLineReader(path: $0) }
        Self.follow(recentOneShots, readers: &oneShots) { TranscriptLineReader(path: $0) }

        var remaining = budget
        var scratch = Data()
        var caughtUp = true
        for path in Array(claude.keys) {
            caughtUp = claude[path]!.readAppended(budget: &remaining, mainStatus: claudeStatuses[path], scratch: &scratch) && caughtUp
        }
        for path in Array(codex.keys) {
            caughtUp = codex[path]!.readAppended(budget: &remaining, knownStatus: codexStatuses[path], scratch: &scratch) && caughtUp
        }
        for path in Array(agy.keys) {
            caughtUp = agy[path]!.readAppended(budget: &remaining, knownStatus: agyStatuses[path], scratch: &scratch) && caughtUp
        }
        for path in Array(oneShots.keys) {
            caughtUp = oneShots[path]!.readAppended(budget: &remaining, knownStatus: oneShotStatuses[path], scratch: &scratch) && caughtUp
        }
        isCaughtUp = caughtUp
        // Built again even when nothing was read: a folder's space or task can change.
        if caughtUp { cachedSessions = buildSessions() }
        return caughtUp
    }

    /// Sessions with one response at least.
    public var sessions: [UsageSession] {
        isCaughtUp ? cachedSessions : buildSessions()
    }

    private func buildSessions() -> [UsageSession] {
        var cwdCache: [String: UsageAttribution] = [:]
        func attribute(_ key: UsageSessionKey, cwd: String?) -> UsageAttribution {
            if let bound = attributor.boundAttribution(key) { return bound }
            guard let cwd else { return UsageAttribution() }
            if let cached = cwdCache[cwd] { return cached }
            let computed = attributor.folderAttribution(cwd)
            cwdCache[cwd] = computed
            return computed
        }

        var result: [UsageSession] = []
        result.reserveCapacity(claude.count + codex.count + agy.count)
        for reader in claude.values {
            let events = reader.events
            guard !events.isEmpty else { continue }
            let usage = reader.main.parser.usage
            let key = UsageSessionKey(.claude, reader.sessionID)
            let cwd = reader.main.parser.cwd
            var activeSubagents = 0
            for sub in reader.subagents.values where !sub.parser.events.isEmpty { activeSubagents += 1 }
            result.append(UsageSession(
                key: key, cwd: cwd, attribution: attribute(key, cwd: cwd), model: usage.model,
                contextTokens: usage.contextTokens, contextWindow: usage.contextWindow,
                subagents: activeSubagents, events: events
            ))
        }
        for reader in codex.values {
            let parser = reader.parser
            let events = parser.events
            guard !events.isEmpty else { continue }
            let id = parser.sessionID ?? Self.stem(of: reader.path)
            let key = UsageSessionKey(.codex, id)
            result.append(UsageSession(
                key: key, cwd: parser.cwd, attribution: attribute(key, cwd: parser.cwd), model: parser.model,
                contextTokens: events.last?.contextTokens, contextWindow: parser.contextWindow,
                rateLimitReadings: parser.rateLimitReadings, events: events
            ))
        }
        for reader in agy.values {
            let events = reader.parser.events
            guard !events.isEmpty else { continue }
            let id = Self.agyConversationID(of: reader.path)
            let key = UsageSessionKey(.agy, id)
            result.append(UsageSession(
                key: key, cwd: nil, attribution: attribute(key, cwd: nil), model: events.last?.model,
                contextTokens: events.last?.contextTokens, events: events
            ))
        }
        for reader in oneShots.values {
            let day = Self.stem(of: reader.path)
            for (index, event) in reader.parser.events.enumerated() {
                let key = UsageSessionKey(.nirux, "\(day)#\(index)")
                result.append(UsageSession(
                    key: key, cwd: nil, attribution: attribute(key, cwd: nil), model: event.model,
                    contextTokens: nil, events: [event]
                ))
            }
        }
        return result
    }

    private static func stem(of path: String) -> String {
        let slash = path.lastIndex(of: "/")
        let name = slash.map { path[path.index(after: $0)...] } ?? path[...]
        return name.hasSuffix(".jsonl") ? String(name.dropLast(6)) : String(name)
    }

    private static func agyConversationID(of path: String) -> String {
        var end = path.endIndex
        for _ in 0..<3 {
            guard let slash = path[..<end].lastIndex(of: "/") else { return path }
            end = slash
        }
        let start = path[..<end].lastIndex(of: "/").map { path.index(after: $0) } ?? path.startIndex
        return String(path[start..<end])
    }

    /// Every `rollout-*.jsonl` under `folder` written since `since`, wherever
    /// it lies: an old day's folder holds a resumed thread. Links aren't
    /// followed, as `FileManager.subpaths` doesn't.
    private static func collectRecentCodex(
        in folder: String,
        since: TimeInterval,
        into out: inout [String],
        statuses: inout [String: FileStatus]
    ) {
        for entry in PosixDirectory.list(folder) {
            let path = folder + "/" + entry.name
            let status = entry.isDirectory ? nil : FileStatus(path)
            if let status, status.isFile {
                if entry.name.hasPrefix("rollout-"), entry.name.hasSuffix(".jsonl"), status.modifiedAt >= since {
                    out.append(path)
                    statuses[path] = status
                }
            } else if entry.isDirectory || status?.isFolder == true {
                collectRecentCodex(in: path, since: since, into: &out, statuses: &statuses)
            }
        }
    }

    private static func follow<Reader>(_ paths: [String], readers: inout [String: Reader], make: (String) -> Reader) {
        guard paths.count != readers.count || paths.contains(where: { readers[$0] == nil }) else { return }
        var next: [String: Reader] = Dictionary(minimumCapacity: paths.count)
        for path in paths {
            next[path] = readers[path] ?? make(path)
        }
        readers = next
    }
}

enum PosixDirectory {
    struct Entry {
        let name: String
        let type: UInt8

        var isDirectory: Bool { type == UInt8(DT_DIR) }
    }

    static func list(_ folder: String) -> [Entry] {
        guard let dir = opendir(folder) else { return [] }
        defer { closedir(dir) }
        var entries: [Entry] = []
        while let raw = readdir(dir) {
            let d = raw.pointee
            let len = Int(d.d_namlen)
            guard len > 0 else { continue }
            let name = withUnsafePointer(to: d.d_name) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: len) { bytes -> String? in
                    if len == 1 && bytes[0] == 0x2E { return nil }
                    if len == 2 && bytes[0] == 0x2E && bytes[1] == 0x2E { return nil }
                    return String(decoding: UnsafeBufferPointer(start: bytes, count: len), as: UTF8.self)
                }
            }
            if let name {
                entries.append(Entry(name: name, type: d.d_type))
            }
        }
        return entries
    }
}

/// lstat(2): a link is never followed.
struct FileStatus {
    let type: mode_t
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let mtimeSec: Int
    let mtimeNsec: Int
    let modifiedAt: TimeInterval

    init?(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        type = info.st_mode & S_IFMT
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        mtimeSec = info.st_mtimespec.tv_sec
        mtimeNsec = info.st_mtimespec.tv_nsec
        modifiedAt = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
    }

    var isFile: Bool { type == S_IFREG }
    var isFolder: Bool { type == S_IFDIR }

    /// The modification date as FileManager builds it, through the reference
    /// date: `modifiedAt` can differ in its last bit.
    var modified: Date {
        Date(timeIntervalSinceReferenceDate: TimeInterval(mtimeSec) - Date.timeIntervalBetween1970AndReferenceDate + TimeInterval(mtimeNsec) / 1e9)
    }
}
