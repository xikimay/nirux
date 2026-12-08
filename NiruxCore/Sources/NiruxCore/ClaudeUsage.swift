import Darwin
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
    private static let progressPrefix = Array("{\"type\":\"progress\",".utf8)
    private static let snapshotPrefix = Array("{\"type\":\"file-history-snapshot\",".utf8)
    private static let iterationsMarker = Data("\"iterations\"".utf8)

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
        consume(line: line, scanning: true)
    }

    /// `scanning: false` reads each line with JSONSerialization: the
    /// scanner's reference in tests.
    mutating func consume(line: Data, scanning: Bool) {
        if cwd != nil, line.withUnsafeBytes({ Self.isSkippablePrefix($0) }) { return }
        let hasUsage = line.contains(Self.usageMarker) && line.contains(Self.assistantMarker)
        guard hasUsage || line.contains(Self.compactMarker)
            || (cwd == nil && line.contains(Self.cwdMarker)) else { return }
        if scanning, !line.contains(Self.iterationsMarker), fastConsume(line: line) { return }
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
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

    private static func isSkippablePrefix(_ raw: UnsafeRawBufferPointer) -> Bool {
        guard let base = raw.baseAddress else { return false }
        let count = raw.count
        if count >= progressPrefix.count,
           progressPrefix.withUnsafeBytes({ memcmp(base, $0.baseAddress!, progressPrefix.count) == 0 }) {
            return true
        }
        if count >= snapshotPrefix.count,
           snapshotPrefix.withUnsafeBytes({ memcmp(base, $0.baseAddress!, snapshotPrefix.count) == 0 }) {
            return true
        }
        return false
    }

    /// Reads `line` with `UTF8JSONScanner`; false when the scanner can't
    /// read it exactly as JSONSerialization does, and nothing changed.
    mutating func fastConsume(line: Data) -> Bool {
        line.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return true }
            guard UTF8JSONScanner.isValidUTF8(base, count: raw.count) else { return false }
            var scanner = UTF8JSONScanner(base: base, count: raw.count)
            var typeSlice: UTF8JSONSlice?
            var subtypeSlice: UTF8JSONSlice?
            var cwdSlice: UTF8JSONSlice?
            var timestampSlice: UTF8JSONSlice?
            var requestIDSlice: UTF8JSONSlice?
            var isSidechain = false
            var isApiError = false
            var hasMessage = false
            var msgModel: UTF8JSONSlice?
            var msgID: UTF8JSONSlice?
            var hasUsageObj = false
            var inputTokens: Int?
            var outputTokens: Int?
            var cacheWriteTokens: Int?
            var cacheReadTokens: Int?
            var hourCacheWriteTokens: Int?

            var lineKeys = UTF8JSONScanner.KeptKeys()
            let ok = scanner.scanObject { key, s in
                if key.equals("type") {
                    guard lineKeys.first(0), let v = s.readPlainStringOrSkip() else { return false }
                    typeSlice = v.value
                    return true
                }
                if key.equals("subtype") {
                    guard lineKeys.first(1), let v = s.readPlainStringOrSkip() else { return false }
                    subtypeSlice = v.value
                    return true
                }
                if key.equals("cwd") {
                    guard lineKeys.first(2), let v = s.readPlainStringOrSkip() else { return false }
                    cwdSlice = v.value
                    return true
                }
                if key.equals("timestamp") {
                    guard lineKeys.first(3), let v = s.readPlainStringOrSkip() else { return false }
                    timestampSlice = v.value
                    return true
                }
                if key.equals("requestId") {
                    guard lineKeys.first(4), let v = s.readPlainStringOrSkip() else { return false }
                    requestIDSlice = v.value
                    return true
                }
                if key.equals("isSidechain") {
                    guard lineKeys.first(5), let b = s.readBoolOrSkip() else { return false }
                    isSidechain = b == true
                    return true
                }
                if key.equals("isApiErrorMessage") {
                    guard lineKeys.first(6), let b = s.readBoolOrSkip() else { return false }
                    isApiError = b == true
                    return true
                }
                if key.equals("message") {
                    guard lineKeys.first(7) else { return false }
                    s.skipWhitespace()
                    guard s.peek == 0x7B else { return s.skipValue() }
                    hasMessage = true
                    var messageKeys = UTF8JSONScanner.KeptKeys()
                    return s.scanObject { mKey, ms in
                        if mKey.equals("model") {
                            guard messageKeys.first(0), let v = ms.readPlainStringOrSkip() else { return false }
                            msgModel = v.value
                            return true
                        }
                        if mKey.equals("id") {
                            guard messageKeys.first(1), let v = ms.readPlainStringOrSkip() else { return false }
                            msgID = v.value
                            return true
                        }
                        if mKey.equals("usage") {
                            guard messageKeys.first(2) else { return false }
                            ms.skipWhitespace()
                            guard ms.peek == 0x7B else { return ms.skipValue() }
                            hasUsageObj = true
                            var usageKeys = UTF8JSONScanner.KeptKeys()
                            return ms.scanObject { uKey, us in
                                if uKey.equals("input_tokens") {
                                    guard usageKeys.first(0), let n = us.readNonNegIntOrSkip() else { return false }
                                    inputTokens = n
                                    return true
                                }
                                if uKey.equals("output_tokens") {
                                    guard usageKeys.first(1), let n = us.readNonNegIntOrSkip() else { return false }
                                    outputTokens = n
                                    return true
                                }
                                if uKey.equals("cache_creation_input_tokens") {
                                    guard usageKeys.first(2), let n = us.readNonNegIntOrSkip() else { return false }
                                    cacheWriteTokens = n
                                    return true
                                }
                                if uKey.equals("cache_read_input_tokens") {
                                    guard usageKeys.first(3), let n = us.readNonNegIntOrSkip() else { return false }
                                    cacheReadTokens = n
                                    return true
                                }
                                if uKey.equals("cache_creation") {
                                    guard usageKeys.first(4) else { return false }
                                    us.skipWhitespace()
                                    guard us.peek == 0x7B else { return us.skipValue() }
                                    var cacheKeys = UTF8JSONScanner.KeptKeys()
                                    return us.scanObject { cKey, cs in
                                        if cKey.equals("ephemeral_1h_input_tokens") {
                                            guard cacheKeys.first(0), let n = cs.readNonNegIntOrSkip() else { return false }
                                            hourCacheWriteTokens = n
                                            return true
                                        }
                                        return cs.skipValue()
                                    }
                                }
                                return us.skipValue()
                            }
                        }
                        return ms.skipValue()
                    }
                }
                return s.skipValue()
            }
            guard ok, scanner.isAtEndAfterWhitespace else { return false }
            if cwd == nil, let cwdSlice, cwdSlice.count > 0 {
                cwd = cwdSlice.makeString(base: base)
            }
            guard subagentID != nil || !isSidechain else { return true }
            guard let typeSlice else { return true }
            if typeSlice.equals("system") {
                if let subtypeSlice, subtypeSlice.equals("compact_boundary") {
                    usage.contextTokens = nil
                }
                return true
            }
            guard typeSlice.equals("assistant"), !isApiError, hasMessage, hasUsageObj else { return true }
            guard inputTokens != nil || outputTokens != nil || cacheWriteTokens != nil || cacheReadTokens != nil else { return true }
            let cacheWrite = cacheWriteTokens ?? 0
            let hourWrite = min(hourCacheWriteTokens ?? 0, cacheWrite)
            let counts = TokenCounts(
                input: inputTokens ?? 0,
                output: outputTokens ?? 0,
                cacheWrite: cacheWrite,
                cacheRead: cacheReadTokens ?? 0,
                hourCacheWrite: hourWrite
            )
            let model: String?
            if let msgModel, msgModel.count > 0 {
                if msgModel.equals("<synthetic>") { return true }
                model = msgModel.makeString(base: base)
            } else {
                model = nil
            }
            guard counts.context > 0 else { return true }
            let timestamp = timestampSlice.map { UsageEvent.time($0.makeString(base: base)) } ?? 0
            let id = (msgID ?? requestIDSlice)?.makeString(base: base)
            applyParsedResponse(id: id, model: model, counts: counts, context: counts.context, timestamp: timestamp)
            return true
        }
    }

    private mutating func applyParsedResponse(
        id: String?, model: String?, counts: TokenCounts, context: Int, timestamp: TimeInterval
    ) {
        let event = UsageEvent(
            timestamp: timestamp,
            model: model,
            counts: counts,
            contextTokens: context,
            subagentID: subagentID
        )
        if let id, let latest, latest.id == id {
            usage.totals += counts - latest.counts
            self.latest = (id, counts)
            if recordsEvents { events[events.count - 1] = event }
        } else if let id, countedIDs.contains(id) {
            return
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
        let id = (message["id"] as? String) ?? (object["requestId"] as? String)
        applyParsedResponse(id: id, model: model, counts: counts, context: context, timestamp: UsageEvent.time(object["timestamp"]))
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
