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
        weighted: Double? = nil,
        price: (input: Double, output: Double, cacheRead: Double)? = nil,
        subagentKey: String? = nil
    ) {
        let resolvedPrice = price ?? TokenCounts.price(event.model)
        let weighted = weighted ?? event.counts.weighted(price: resolvedPrice)
        let rewrite = (session.agent == .codex || session.agent == .agy)
            ? TokenCounts(input: event.counts.input)
            : TokenCounts(cacheWrite: event.counts.cacheWrite, hourCacheWrite: event.counts.hourCacheWrite)
        let coldWeighted = (afterCacheExpiry && rewrite.context >= Self.coldRewriteTokens)
            ? rewrite.weighted(price: resolvedPrice)
            : nil
        addPrecomputed(
            event,
            of: session,
            weighted: weighted,
            coldRewriteWeighted: coldWeighted,
            subagentKey: subagentKey ?? event.subagentID.map { session.id + "/" + $0 }
        )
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

extension Sequence where Element == UsageSession {
    /// The responses made since `since`, summed by `key`; a nil key leaves
    /// a response out.
    public func summaries<Key: Hashable>(
        since: TimeInterval,
        by key: (UsageSession, UsageEvent) -> Key?
    ) -> [Key: UsageSummary] {
        var summaries: [Key: UsageSummary] = [:]
        var priceCache: [String: (input: Double, output: Double, cacheRead: Double)] = [:]
        for session in self {
            var mainStream: (lastUse: TimeInterval, cacheLifetime: TimeInterval)?
            var subStreams: [String: (lastUse: TimeInterval?, cacheLifetime: TimeInterval, key: String)] = [:]
            for event in session.events {
                let afterCacheExpiry: Bool
                let subKey: String?
                if let subID = event.subagentID {
                    let stream = subStreams[subID]
                    afterCacheExpiry = stream?.lastUse.map { event.timestamp - $0 >= stream!.cacheLifetime } ?? false
                    let cachedKey = stream?.key ?? (session.key.id + "/" + subID)
                    subKey = cachedKey
                    if event.timestamp > 0 {
                        let lifetime = event.counts.cacheWrite == 0 ? stream?.cacheLifetime
                            : event.counts.hourCacheWrite > 0 ? UsageSummary.hourCacheLifetime : UsageSummary.cacheLifetime
                        subStreams[subID] = (event.timestamp, lifetime ?? UsageSummary.cacheLifetime, cachedKey)
                    } else if stream == nil {
                        subStreams[subID] = (nil, UsageSummary.cacheLifetime, cachedKey)
                    }
                } else {
                    afterCacheExpiry = mainStream.map { event.timestamp - $0.lastUse >= $0.cacheLifetime } ?? false
                    subKey = nil
                    if event.timestamp > 0 {
                        let lifetime = event.counts.cacheWrite == 0 ? mainStream?.cacheLifetime
                            : event.counts.hourCacheWrite > 0 ? UsageSummary.hourCacheLifetime : UsageSummary.cacheLifetime
                        mainStream = (event.timestamp, lifetime ?? UsageSummary.cacheLifetime)
                    }
                }
                guard event.timestamp >= since, let group = key(session, event) else { continue }
                let price: (input: Double, output: Double, cacheRead: Double)
                if let model = event.model {
                    if let cached = priceCache[model] {
                        price = cached
                    } else {
                        let computed = TokenCounts.price(model)
                        priceCache[model] = computed
                        price = computed
                    }
                } else {
                    price = (1, 5, 0.05)
                }
                summaries[group, default: UsageSummary()].add(
                    event,
                    of: session.key,
                    afterCacheExpiry: afterCacheExpiry,
                    price: price,
                    subagentKey: subKey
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
            revision &+= 1
            cachedSessions = buildSessions()
        }
    }
    public private(set) var revision: UInt64 = 0
    private var attributor: UsageAttributor
    private var claude: [String: ClaudeSessionReader] = [:]
    private var codex: [String: TranscriptLineReader<CodexRolloutUsageParser>] = [:]
    private var agy: [String: TranscriptLineReader<AgyTranscriptUsageParser>] = [:]
    private var oneShots: [String: TranscriptLineReader<NiruxOneShotUsageParser>] = [:]
    private var cachedSessions: [UsageSession] = []
    private var pendingCatchUpSince: TimeInterval?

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
        var changed = false
        var claudeStatuses: [String: FileStatus] = [:]
        var codexStatuses: [String: FileStatus] = [:]
        var agyStatuses: [String: FileStatus] = [:]
        var oneShotStatuses: [String: FileStatus] = [:]

        if pendingCatchUpSince != since {
            var recentClaude: [String] = []
            for projEntry in PosixDirectory.list(sources.claudeProjects) where projEntry.isDirectoryOrUnknown {
                let projPath = sources.claudeProjects + "/" + projEntry.name
                let children = PosixDirectory.list(projPath)
                var dirs = Set<String>()
                var jsonlNames: [String] = []
                for child in children {
                    if child.name.hasSuffix(".jsonl") {
                        if child.isFileOrUnknown { jsonlNames.append(child.name) }
                    } else if child.isDirectoryOrUnknown {
                        dirs.insert(child.name)
                    }
                }
                for name in jsonlNames {
                    let path = projPath + "/" + name
                    if let status = FileStatus(path), status.isFile {
                        if status.modifiedAt >= since {
                            recentClaude.append(path)
                            claudeStatuses[path] = status
                            continue
                        }
                    }
                    let stem = String(name.dropLast(6))
                    guard dirs.contains(stem) else { continue }
                    let subFolder = projPath + "/" + stem + "/subagents"
                    for sub in PosixDirectory.list(subFolder) where sub.isFileOrUnknown {
                        let subPath = subFolder + "/" + sub.name
                        if let st = FileStatus(subPath), st.isFile, st.modifiedAt >= since {
                            recentClaude.append(path)
                            break
                        }
                    }
                }
            }

            var recentCodex: [String] = []
            Self.collectRecentCodex(in: sources.codexSessions, since: since, depth: 0, year: 0, month: 0, into: &recentCodex, statuses: &codexStatuses)

            var recentAgy: [String] = []
            for conv in PosixDirectory.list(sources.agyBrain) where conv.isDirectoryOrUnknown {
                let path = sources.agyBrain + "/" + conv.name + "/.system_generated/logs/transcript_full.jsonl"
                if let status = FileStatus(path), status.isFile, status.modifiedAt >= since {
                    recentAgy.append(path)
                    agyStatuses[path] = status
                }
            }

            var recentOneShots: [String] = []
            if let folder = sources.niruxOneShots {
                for entry in PosixDirectory.list(folder)
                where entry.isFileOrUnknown && entry.name.hasPrefix(NiruxOneShotLog.filePrefix) && entry.name.hasSuffix(".jsonl") {
                    let path = folder + "/" + entry.name
                    if let status = FileStatus(path), status.isFile, status.modifiedAt >= since {
                        recentOneShots.append(path)
                        oneShotStatuses[path] = status
                    }
                }
            }

            changed = Self.syncFollow(recentClaude, readers: &claude, make: ClaudeSessionReader.init(path:)) || changed
            changed = Self.syncFollow(recentCodex, readers: &codex, make: { TranscriptLineReader(path: $0) }) || changed
            changed = Self.syncFollow(recentAgy, readers: &agy, make: { TranscriptLineReader(path: $0) }) || changed
            changed = Self.syncFollow(recentOneShots, readers: &oneShots, make: { TranscriptLineReader(path: $0) }) || changed
        }

        var remaining = budget
        let startBudget = remaining
        var scratch = Data()
        var caughtUp = true
        for path in Array(claude.keys) {
            let beforeMain = claude[path]!.main.readOffset
            let beforeSubs = claude[path]!.subagents.count
            let ok = claude[path]!.readAppended(budget: &remaining, mainStatus: claudeStatuses[path], scratch: &scratch)
            if claude[path]!.main.readOffset != beforeMain || claude[path]!.subagents.count != beforeSubs { changed = true }
            caughtUp = ok && caughtUp
        }
        for path in Array(codex.keys) {
            let before = codex[path]!.readOffset
            let ok = codex[path]!.readAppended(budget: &remaining, knownStatus: codexStatuses[path], scratch: &scratch)
            if codex[path]!.readOffset != before { changed = true }
            caughtUp = ok && caughtUp
        }
        for path in Array(agy.keys) {
            let before = agy[path]!.readOffset
            let ok = agy[path]!.readAppended(budget: &remaining, knownStatus: agyStatuses[path], scratch: &scratch)
            if agy[path]!.readOffset != before { changed = true }
            caughtUp = ok && caughtUp
        }
        for path in Array(oneShots.keys) {
            let before = oneShots[path]!.readOffset
            let ok = oneShots[path]!.readAppended(budget: &remaining, knownStatus: oneShotStatuses[path], scratch: &scratch)
            if oneShots[path]!.readOffset != before { changed = true }
            caughtUp = ok && caughtUp
        }
        if remaining != startBudget { changed = true }
        pendingCatchUpSince = caughtUp ? nil : since
        if changed {
            revision &+= 1
            if caughtUp {
                cachedSessions = buildSessions()
            }
        }
        return caughtUp
    }

    /// Sessions with one response at least. Cached across unchanged refreshes.
    public var sessions: [UsageSession] {
        pendingCatchUpSince == nil ? cachedSessions : buildSessions()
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

    private static func collectRecentCodex(
        in folder: String,
        since: TimeInterval,
        depth: Int,
        year: Int,
        month: Int,
        into out: inout [String],
        statuses: inout [String: FileStatus]
    ) {
        for entry in PosixDirectory.list(folder) {
            let path = folder + "/" + entry.name
            if entry.isFile {
                guard entry.name.hasPrefix("rollout-"), entry.name.hasSuffix(".jsonl") else { continue }
                if let st = FileStatus(path), st.isFile, st.modifiedAt >= since {
                    out.append(path)
                    statuses[path] = st
                }
            } else if entry.isDirectory {
                if depth == 0, entry.name.utf8.count == 4, let y = Int(entry.name) {
                    let endOfYear = TimeInterval(ISO8601Timestamp.daysFromCivil(year: y + 1, month: 1, day: 1) * 86_400 + 86_400)
                    if endOfYear < since, let st = FileStatus(path), st.modifiedAt < since { continue }
                    collectRecentCodex(in: path, since: since, depth: 1, year: y, month: 0, into: &out, statuses: &statuses)
                } else if depth == 1, year > 0, entry.name.utf8.count == 2, let m = Int(entry.name), m >= 1, m <= 12 {
                    let ny = m == 12 ? year + 1 : year
                    let nm = m == 12 ? 1 : m + 1
                    let endOfMonth = TimeInterval(ISO8601Timestamp.daysFromCivil(year: ny, month: nm, day: 1) * 86_400 + 86_400)
                    if endOfMonth < since, let st = FileStatus(path), st.modifiedAt < since { continue }
                    collectRecentCodex(in: path, since: since, depth: 2, year: year, month: m, into: &out, statuses: &statuses)
                } else if depth == 2, year > 0, month > 0, entry.name.utf8.count == 2, let d = Int(entry.name), d >= 1, d <= 31 {
                    let endOfDay = TimeInterval(ISO8601Timestamp.daysFromCivil(year: year, month: month, day: d) * 86_400 + 2 * 86_400)
                    if endOfDay < since, let st = FileStatus(path), st.modifiedAt < since { continue }
                    collectRecentCodex(in: path, since: since, depth: 3, year: year, month: month, into: &out, statuses: &statuses)
                } else {
                    collectRecentCodex(in: path, since: since, depth: depth + 1, year: 0, month: 0, into: &out, statuses: &statuses)
                }
            } else if let st = FileStatus(path) {
                if st.isFile, entry.name.hasPrefix("rollout-"), entry.name.hasSuffix(".jsonl"), st.modifiedAt >= since {
                    out.append(path)
                    statuses[path] = st
                } else if st.isFolder {
                    collectRecentCodex(in: path, since: since, depth: depth + 1, year: 0, month: 0, into: &out, statuses: &statuses)
                }
            }
        }
    }

    private static func syncFollow<Reader>(_ paths: [String], readers: inout [String: Reader], make: (String) -> Reader) -> Bool {
        if paths.count == readers.count {
            var allPresent = true
            for p in paths where readers[p] == nil {
                allPresent = false
                break
            }
            if allPresent { return false }
        }
        var next: [String: Reader] = Dictionary(minimumCapacity: paths.count)
        for p in paths {
            next[p] = readers[p] ?? make(p)
        }
        readers = next
        return true
    }
}

enum PosixDirectory {
    struct Entry {
        let name: String
        let type: UInt8

        var isFile: Bool { type == UInt8(DT_REG) }
        var isDirectory: Bool { type == UInt8(DT_DIR) }
        var isFileOrUnknown: Bool { type == UInt8(DT_REG) || type == UInt8(DT_UNKNOWN) }
        var isDirectoryOrUnknown: Bool { type == UInt8(DT_DIR) || type == UInt8(DT_UNKNOWN) }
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
}
