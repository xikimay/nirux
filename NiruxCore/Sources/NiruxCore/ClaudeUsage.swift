import Foundation

/// One Claude session's token usage, as read from its transcript.
public struct ClaudeSessionUsage: Equatable, Sendable {
    /// Context of the latest main-thread response. Nil before the first
    /// response, and after a compaction until the next one: the boundary's
    /// `postTokens` leaves out the system prompt and tools.
    public var contextTokens: Int?
    /// Largest context a response of the current model carried: switching
    /// models (`/model`) may switch windows, so it starts over.
    public var peakContextTokens = 0
    /// API model ID of the latest response (`claude-opus-5-5`).
    public var model: String?
    /// Sum over the transcript's responses, each counted once. Subagents
    /// log to files of their own and are not included.
    public var totals = TokenCounts()
    public var responses = 0

    public init() {}

    /// Claude Code runs a 200k window unless it enables the 1M one, and
    /// which it picks depends on the model variant, the account and the
    /// provider — none of which the transcript records (`message.model` is
    /// the plain API ID, without the `[1m]` suffix).
    public static let standardWindow = 200_000
    public static let extendedWindow = 1_000_000

    /// The context window, only when the transcript shows it: a context
    /// past the standard window means the session runs the extended one.
    /// Nil otherwise — then only token counts are shown.
    public var contextWindow: Int? {
        guard peakContextTokens > Self.standardWindow, !Self.mayHaveCustomWindow(model) else { return nil }
        return Self.extendedWindow
    }

    /// Models Claude Code may give another window: one between the two for
    /// `claude-sonnet-4-6` (remote configuration), any for IDs outside its
    /// model table (`CLAUDE_CODE_MAX_CONTEXT_TOKENS`). A context past 200k
    /// proves nothing about them.
    public static func mayHaveCustomWindow(_ model: String?) -> Bool {
        guard let model, model.hasPrefix("claude-") else { return true }
        return model.hasPrefix("claude-sonnet-4-6")
    }

    /// Share of the context window in use, 0…1 (can exceed 1 only on a
    /// malformed transcript).
    public var contextFraction: Double? {
        guard let contextTokens, let contextWindow else { return nil }
        return Double(contextTokens) / Double(contextWindow)
    }
}

/// Folds a Claude transcript's lines into the session's usage and its
/// responses.
///
/// Claude Code writes one assistant line per content block of a response,
/// each repeating the response's usage (an early block may carry a partial
/// output count), so the lines of one `message.id` count once, the latest
/// winning. Synthetic and API-error messages, and lines of any other shape
/// are skipped, never errors. A session's transcript skips its subagent
/// lines (`isSidechain`): each subagent logs to a file of its own, all
/// sidechain lines, read with `subagentID` set. Only counts, the model ID,
/// times and the working directory are kept — never message content.
public struct ClaudeTranscriptUsageParser: TranscriptLineParser, Sendable {
    public private(set) var usage = ClaudeSessionUsage()
    /// Kept only when recording: a column header needs the usage alone.
    public private(set) var events: [UsageEvent] = []
    /// The working directory the session started in.
    public private(set) var cwd: String?
    public let subagentID: String?
    public let recordsEvents: Bool
    /// Response whose later blocks may still come: its counts are in
    /// `usage.totals`, and a later line replaces them instead of adding.
    private var latest: (id: String, counts: TokenCounts)?
    /// Responses already counted, most recent last. Bounded: a repeat only
    /// ever follows its response closely.
    private var countedIDs: [String] = []
    private static let countedIDLimit = 64

    /// Keys a line must contain to matter; others skip JSON parsing.
    private static let usageMarker = Data("\"usage\"".utf8)
    private static let assistantMarker = Data("\"assistant\"".utf8)
    private static let compactMarker = Data("compact_boundary".utf8)
    private static let cwdMarker = Data("\"cwd\"".utf8)

    /// The usage only.
    public init() {
        subagentID = nil
        recordsEvents = false
    }

    private init(recordingEventsOf subagentID: String?) {
        self.subagentID = subagentID
        recordsEvents = true
    }

    /// The usage and every response, of a session's transcript or of its
    /// subagent `subagentID`'s.
    public static func recordingEvents(subagentID: String? = nil) -> Self {
        Self(recordingEventsOf: subagentID)
    }

    public mutating func consume(line: Data) {
        let hasUsage = line.contains(Self.usageMarker) && line.contains(Self.assistantMarker)
        guard hasUsage || line.contains(Self.compactMarker)
            || (cwd == nil && line.contains(Self.cwdMarker)),
            let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        if cwd == nil, let value = object["cwd"] as? String, !value.isEmpty { cwd = value }
        guard subagentID != nil || object["isSidechain"] as? Bool != true else { return }
        switch object["type"] as? String {
        case "assistant":
            consumeResponse(object)
        case "system" where object["subtype"] as? String == "compact_boundary":
            usage.contextTokens = nil
        default:
            return
        }
    }

    private mutating func consumeResponse(_ object: [String: Any]) {
        guard object["isApiErrorMessage"] as? Bool != true,
              let message = object["message"] as? [String: Any],
              let rawUsage = message["usage"] as? [String: Any],
              let counts = TokenCounts(claudeUsage: rawUsage) else { return }
        let model = (message["model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        // Error placeholders Claude Code writes itself carry this model
        // and zero counts: no request was made.
        guard model != "<synthetic>", counts.context > 0 else { return }
        let context = Self.contextCounts(usage: rawUsage, response: counts).context
        let event = UsageEvent(
            timestamp: UsageEvent.time(object["timestamp"]),
            model: model,
            counts: counts,
            contextTokens: context,
            subagentID: subagentID
        )

        let id = (message["id"] as? String) ?? (object["requestId"] as? String)
        if let id, let latest, latest.id == id {
            usage.totals += counts - latest.counts
            self.latest = (id, counts)
            if recordsEvents { events[events.count - 1] = event }
        } else if let id, countedIDs.contains(id) {
            return // a stray repeat of a response already counted
        } else {
            usage.totals += counts
            usage.responses += 1
            if recordsEvents { events.append(event) }
            latest = id.map { ($0, counts) }
            if let id {
                countedIDs.append(id)
                if countedIDs.count > Self.countedIDLimit { countedIDs.removeFirst() }
            }
        }
        if let model, let previous = usage.model, model != previous { usage.peakContextTokens = 0 }
        usage.contextTokens = context
        usage.peakContextTokens = max(usage.peakContextTokens, context)
        if let model { usage.model = model }
    }

    /// What Claude Code measures the context from (its statusline's
    /// `used_percentage`): when a response ran several iterations (a
    /// server-side compaction, an advisor, a model fallback), the last one
    /// that isn't an advisor or compaction step — if it is a well-formed
    /// `message` or `fallback_message` — else the response's own counts.
    static func contextCounts(usage: [String: Any], response: TokenCounts) -> TokenCounts {
        guard response.context > 0, let iterations = usage["iterations"] as? [Any] else { return response }
        let last = iterations.last { iteration in
            let type = (iteration as? [String: Any])?["type"] as? String
            return type != "advisor_message" && type != "compaction"
        }
        guard let last = last as? [String: Any],
              ["message", "fallback_message"].contains(last["type"] as? String),
              TokenCounts.claudeKeys.allSatisfy({ ((last[$0] as? NSNumber)?.doubleValue ?? -1) >= 0 }),
              let counts = TokenCounts(claudeUsage: last), counts.context > 0 else { return response }
        return counts
    }
}

extension TokenCounts {
    static let claudeKeys = ["input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]

    /// A Claude API `usage` object's counts. Nil unless it carries at
    /// least one known count.
    public init?(claudeUsage usage: [String: Any]) {
        let input = Self.count(usage["input_tokens"])
        let output = Self.count(usage["output_tokens"])
        let cacheWriteRaw = Self.count(usage["cache_creation_input_tokens"])
        let cacheRead = Self.count(usage["cache_read_input_tokens"])
        guard input != nil || output != nil || cacheWriteRaw != nil || cacheRead != nil else { return nil }
        let cacheWrite = cacheWriteRaw ?? 0
        let hourCacheWrite = Self.count((usage["cache_creation"] as? [String: Any])?["ephemeral_1h_input_tokens"]) ?? 0
        self.init(
            input: input ?? 0, output: output ?? 0, cacheWrite: cacheWrite, cacheRead: cacheRead ?? 0,
            hourCacheWrite: min(hourCacheWrite, cacheWrite)
        )
    }
}

/// A Claude session's transcript and its subagents'
/// (`<session>/subagents/<agent>.jsonl`), read incrementally.
public struct ClaudeSessionReader: Sendable {
    public private(set) var main: TranscriptLineReader<ClaudeTranscriptUsageParser>
    public private(set) var subagents: [String: TranscriptLineReader<ClaudeTranscriptUsageParser>] = [:]
    public let sessionID: String
    /// Modification time of the subagents folder when last listed.
    private var listedSubagentsAt: TimeInterval?

    public init(path: String) {
        main = TranscriptLineReader(path: path, parser: .recordingEvents())
        let slash = path.lastIndex(of: "/")
        let name = slash.map { path[path.index(after: $0)...] } ?? path[...]
        sessionID = name.hasSuffix(".jsonl") ? String(name.dropLast(6)) : String(name)
    }

    /// The session's responses, then each subagent's.
    public var events: [UsageEvent] {
        if subagents.isEmpty { return main.parser.events }
        var combined = main.parser.events
        for key in subagents.keys.sorted() {
            if let sub = subagents[key] { combined.append(contentsOf: sub.parser.events) }
        }
        return combined
    }

    /// Returns false when more is left to read.
    public mutating func readAppended(budget: Int = TranscriptLineReader<ClaudeTranscriptUsageParser>.defaultReadBudget) -> Bool {
        var budget = budget
        return readAppended(budget: &budget)
    }

    /// Takes the bytes it reads off `budget`.
    public mutating func readAppended(budget: inout Int) -> Bool {
        var scratch = Data()
        return readAppended(budget: &budget, mainStatus: nil, scratch: &scratch)
    }

    mutating func readAppended(budget: inout Int, mainStatus: FileStatus?, scratch: inout Data) -> Bool {
        listSubagents()
        var caughtUp = main.readAppended(budget: &budget, knownStatus: mainStatus, scratch: &scratch)
        for id in Array(subagents.keys) {
            let subStatus = FileStatus(subagents[id]!.path)
            caughtUp = subagents[id]!.readAppended(budget: &budget, knownStatus: subStatus, scratch: &scratch) && caughtUp
        }
        return caughtUp
    }

    private mutating func listSubagents() {
        let folder = String(main.path.dropLast(".jsonl".count)) + "/subagents"
        guard let status = FileStatus(folder), status.isFolder, status.modifiedAt != listedSubagentsAt else { return }
        listedSubagentsAt = status.modifiedAt
        for entry in PosixDirectory.list(folder) where entry.name.hasSuffix(".jsonl") {
            let id = String(entry.name.dropLast(".jsonl".count))
            if subagents[id] == nil {
                subagents[id] = TranscriptLineReader(
                    path: folder + "/" + entry.name, parser: .recordingEvents(subagentID: id)
                )
            }
        }
    }
}
