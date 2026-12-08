import Darwin
import Foundation

struct UTF8JSONSlice {
    let start: Int
    let count: Int
    let base: UnsafePointer<UInt8>

    @inline(__always)
    func equals(_ literal: StaticString) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard count == len else { return false }
        return memcmp(base + start, literal.utf8Start, len) == 0
    }

    @inline(__always)
    func makeString(base: UnsafePointer<UInt8>) -> String {
        String(decoding: UnsafeBufferPointer(start: base + start, count: count), as: UTF8.self)
    }
}

/// A single-pass JSON object scanner over UTF-8 bytes, for the usage
/// parsers. It reads what JSONSerialization reads and gives the same
/// values, or fails: an escape in a kept string, a \u escape anywhere, a
/// kept key twice (JSONSerialization keeps the first), an exponent, a
/// number of more than 18 digits, a kept boolean written as a number, or
/// anything JSONSerialization refuses. On a failure the parser reads the
/// line with JSONSerialization.
struct UTF8JSONScanner {
    let base: UnsafePointer<UInt8>
    let count: Int
    var pos: Int = 0

    @inline(__always)
    var peek: UInt8? { pos < count ? base[pos] : nil }

    @inline(__always)
    mutating func skipWhitespace() {
        while pos < count {
            let b = base[pos]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                pos += 1
            } else {
                break
            }
        }
    }

    var isAtEndAfterWhitespace: Bool {
        mutating get {
            skipWhitespace()
            return pos == count
        }
    }

    mutating func scanObject(_ onEntry: (UTF8JSONSlice, inout UTF8JSONScanner) -> Bool) -> Bool {
        skipWhitespace()
        guard pos < count, base[pos] == 0x7B else { return false }
        pos += 1
        skipWhitespace()
        if pos < count, base[pos] == 0x7D {
            pos += 1
            return true
        }
        while true {
            skipWhitespace()
            guard let key = readPlainString() else { return false }
            skipWhitespace()
            guard pos < count, base[pos] == 0x3A else { return false }
            pos += 1
            guard onEntry(key, &self) else { return false }
            skipWhitespace()
            guard pos < count else { return false }
            let sep = base[pos]
            pos += 1
            if sep == 0x7D { return true }
            if sep != 0x2C { return false }
        }
    }

    /// Reads a JSON string without escapes (returns `nil` on escape or non-string).
    @inline(__always)
    mutating func readPlainString() -> UTF8JSONSlice? {
        guard pos < count, base[pos] == 0x22 else { return nil }
        pos += 1
        let start = pos
        while pos < count {
            let b = base[pos]
            if b == 0x22 {
                let slice = UTF8JSONSlice(start: start, count: pos - start, base: base)
                pos += 1
                return slice
            }
            if b == 0x5C || b < 0x20 { return nil }
            pos += 1
        }
        return nil
    }

    struct OptionalString { let value: UTF8JSONSlice? }

    mutating func readPlainStringOrSkip() -> OptionalString? {
        skipWhitespace()
        guard pos < count else { return nil }
        if base[pos] == 0x22 {
            guard let s = readPlainString() else { return nil }
            return OptionalString(value: s)
        }
        guard skipValue() else { return nil }
        return OptionalString(value: nil)
    }

    /// A number fails: JSONSerialization's 0 and 1 read as booleans.
    mutating func readBoolOrSkip() -> Bool?? {
        skipWhitespace()
        guard pos < count, base[pos] != 0x2D, !(0x30...0x39).contains(base[pos]) else { return nil }
        if pos + 4 <= count, memcmp(base + pos, "true", 4) == 0 {
            pos += 4
            return .some(true)
        }
        if pos + 5 <= count, memcmp(base + pos, "false", 5) == 0 {
            pos += 5
            return .some(false)
        }
        guard skipValue() else { return nil }
        return .some(nil)
    }

    /// Reads a non-negative integer, clamped as `TokenCounts.count` does,
    /// or skips a value that isn't a number. Fails on a float, an exponent or
    /// a negative number.
    mutating func readNonNegIntOrSkip() -> Int?? {
        skipWhitespace()
        guard pos < count else { return nil }
        let first = base[pos]
        if first >= 0x30 && first <= 0x39 {
            var val: Int = 0
            if first == 0x30 {
                pos += 1
                if pos < count {
                    let next = base[pos]
                    if (next >= 0x30 && next <= 0x39) || next == 0x2E || next == 0x65 || next == 0x45 {
                        return nil
                    }
                }
                return .some(0)
            }
            while pos < count {
                let d = base[pos]
                if d >= 0x30 && d <= 0x39 {
                    let (m, ov1) = val.multipliedReportingOverflow(by: 10)
                    let (a, ov2) = m.addingReportingOverflow(Int(d - 0x30))
                    if ov1 || ov2 { return nil }
                    val = a
                    pos += 1
                } else if d == 0x2E || d == 0x65 || d == 0x45 {
                    return nil
                } else {
                    break
                }
            }
            return .some(min(val, Int(Int32.max)))
        }
        if first == 0x2D { return nil }
        guard skipValue() else { return nil }
        return .some(nil)
    }

    /// Reads a JSON string (with or without escapes) just to verify it's a string.
    mutating func skipIfString() -> Bool {
        skipWhitespace()
        guard pos < count, base[pos] == 0x22 else { return false }
        return skipString()
    }

    mutating func skipIfStringOrNull() -> Bool {
        skipWhitespace()
        guard pos < count else { return false }
        if base[pos] == 0x22 { return skipString() }
        if pos + 4 <= count, memcmp(base + pos, "null", 4) == 0 {
            pos += 4
            return true
        }
        return false
    }

    /// Reads a plain finite JSON number (`Double`). Returns `nil` on non-number or overflow.
    mutating func readFiniteDouble() -> Double? {
        skipWhitespace()
        let start = pos
        guard start < count else { return nil }
        let first = base[start]
        guard first == 0x2D || (first >= 0x30 && first <= 0x39) else { return nil }
        var hasExp = false
        var hasDot = false
        pos += 1
        while pos < count {
            let c = base[pos]
            if c >= 0x30 && c <= 0x39 {
                pos += 1
            } else if c == 0x2E, !hasDot, !hasExp {
                hasDot = true; pos += 1
            } else if (c == 0x65 || c == 0x45), !hasExp {
                hasExp = true; pos += 1
                if pos < count, base[pos] == 0x2B || base[pos] == 0x2D { pos += 1 }
            } else {
                break
            }
        }
        let len = pos - start
        guard len > 0, len < 64 else { return nil }
        var buf: (
            CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
            CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
            CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
            CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
            CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
            CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
            CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
            CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar
        ) = (
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
        )
        return withUnsafeMutableBytes(of: &buf) { raw in
            memcpy(raw.baseAddress!, base + start, len)
            raw[len] = 0
            var endPtr: UnsafeMutablePointer<CChar>?
            let val = strtod(raw.baseAddress!.assumingMemoryBound(to: CChar.self), &endPtr)
            guard let endPtr, endPtr == raw.baseAddress!.assumingMemoryBound(to: CChar.self) + len, val.isFinite else {
                return nil
            }
            return val
        }
    }

    /// Fails on a control character and on an escape other than the
    /// one-letter ones.
    mutating func skipString() -> Bool {
        guard pos < count, base[pos] == 0x22 else { return false }
        pos += 1
        while pos < count {
            let b = base[pos]
            if b == 0x22 {
                pos += 1
                return true
            }
            if b < 0x20 { return false }
            if b == 0x5C {
                guard pos + 1 < count else { return false }
                switch base[pos + 1] {
                case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74: pos += 2
                default: return false
                }
                continue
            }
            pos += 1
        }
        return false
    }

    /// JSON's grammar without an exponent, 18 digits at most: JSONSerialization
    /// decides the rest (it refuses 1e400 but reads -1e400).
    mutating func skipNumber() -> Bool {
        if pos < count, base[pos] == 0x2D { pos += 1 }
        let start = pos
        guard pos < count, (0x30...0x39).contains(base[pos]) else { return false }
        if base[pos] == 0x30 {
            pos += 1
        } else {
            while pos < count, (0x30...0x39).contains(base[pos]) { pos += 1 }
        }
        var digits = pos - start
        if pos < count, base[pos] == 0x2E {
            pos += 1
            let fraction = pos
            while pos < count, (0x30...0x39).contains(base[pos]) { pos += 1 }
            guard pos > fraction else { return false }
            digits += pos - fraction
        }
        if pos < count, base[pos] == 0x65 || base[pos] == 0x45 { return false }
        return digits <= 18
    }

    mutating func skipValue(depth: Int = 0) -> Bool {
        guard depth < 64 else { return false }
        skipWhitespace()
        guard pos < count else { return false }
        let b = base[pos]
        switch b {
        case 0x22:
            return skipString()
        case 0x7B:
            pos += 1
            skipWhitespace()
            if pos < count, base[pos] == 0x7D { pos += 1; return true }
            while true {
                skipWhitespace()
                guard skipString() else { return false }
                skipWhitespace()
                guard pos < count, base[pos] == 0x3A else { return false }
                pos += 1
                guard skipValue(depth: depth + 1) else { return false }
                skipWhitespace()
                guard pos < count else { return false }
                let sep = base[pos]; pos += 1
                if sep == 0x7D { return true }
                if sep != 0x2C { return false }
            }
        case 0x5B:
            pos += 1
            skipWhitespace()
            if pos < count, base[pos] == 0x5D { pos += 1; return true }
            while true {
                guard skipValue(depth: depth + 1) else { return false }
                skipWhitespace()
                guard pos < count else { return false }
                let sep = base[pos]; pos += 1
                if sep == 0x5D { return true }
                if sep != 0x2C { return false }
            }
        case 0x74:
            guard pos + 4 <= count, memcmp(base + pos, "true", 4) == 0 else { return false }
            pos += 4; return true
        case 0x66:
            guard pos + 5 <= count, memcmp(base + pos, "false", 5) == 0 else { return false }
            pos += 5; return true
        case 0x6E:
            guard pos + 4 <= count, memcmp(base + pos, "null", 4) == 0 else { return false }
            pos += 4; return true
        case 0x2D, 0x30...0x39:
            return skipNumber()
        default:
            return false
        }
    }

    /// The kept keys of one object seen so far.
    struct KeptKeys {
        private var seen: UInt16 = 0

        /// False when the key numbered `index` came already.
        mutating func first(_ index: Int) -> Bool {
            let bit = UInt16(1) << index
            defer { seen |= bit }
            return seen & bit == 0
        }
    }

    /// Whether `count` bytes are UTF-8 as JSONSerialization accepts it: no
    /// overlong form, no surrogate, nothing past U+10FFFF.
    static func isValidUTF8(_ base: UnsafePointer<UInt8>, count: Int) -> Bool {
        var i = 0
        while i < count {
            let b = base[i]
            if b < 0x80 {
                i += 1
                continue
            }
            let length: Int
            var low: UInt8 = 0x80, high: UInt8 = 0xBF
            switch b {
            case 0xC2...0xDF: length = 2
            case 0xE0: length = 3; low = 0xA0
            case 0xE1...0xEC, 0xEE...0xEF: length = 3
            case 0xED: length = 3; high = 0x9F
            case 0xF0: length = 4; low = 0x90
            case 0xF1...0xF3: length = 4
            case 0xF4: length = 4; high = 0x8F
            default: return false
            }
            guard i + length <= count, (low...high).contains(base[i + 1]) else { return false }
            for k in 2..<max(2, length) where !(0x80...0xBF).contains(base[i + k]) { return false }
            i += length
        }
        return true
    }
}

/// Folds a Codex rollout (`~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`)
/// into its responses and its rate limit readings. Never keeps text.
public struct CodexRolloutUsageParser: TranscriptLineParser, Sendable {
    public private(set) var sessionID: String?
    public private(set) var cwd: String?
    public private(set) var model: String?
    public private(set) var contextWindow: Int?
    /// Oldest first.
    public private(set) var rateLimitReadings: [CodexRateLimits] = []
    public var rateLimits: CodexRateLimits? { rateLimitReadings.last }
    public private(set) var events: [UsageEvent] = []
    /// Codex repeats a `token_count` without a new response: same total.
    private var lastTotal: TokenCounts?

    private static let markers = ["\"session_meta\"", "\"turn_context\"", "\"token_count\""].map { Data($0.utf8) }
    private static let rateLimitsMarker = Data("\"rate_limits\"".utf8)

    public init() {}

    public mutating func consume(line: Data) {
        consume(line: line, scanning: true)
    }

    /// `scanning: false` reads each line with JSONSerialization: the
    /// scanner's reference in tests.
    mutating func consume(line: Data, scanning: Bool) {
        guard Self.markers.contains(where: { line.contains($0) }) else { return }
        if scanning, !line.contains(Self.rateLimitsMarker), fastConsume(line: line) { return }
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let payload = object["payload"] as? [String: Any] else { return }
        switch (object["type"] as? String, payload["type"] as? String) {
        case ("session_meta", _):
            sessionID = payload["id"] as? String ?? sessionID
            cwd = payload["cwd"] as? String ?? cwd
        case ("turn_context", _):
            model = payload["model"] as? String ?? model
            cwd = cwd ?? payload["cwd"] as? String
        case ("event_msg", "token_count"):
            consumeTokenCount(payload, timestamp: UsageEvent.time(object["timestamp"]))
        default:
            return
        }
    }

    /// Reads `line` with `UTF8JSONScanner`; false when the scanner can't
    /// read it exactly as JSONSerialization does, and nothing changed.
    mutating func fastConsume(line: Data) -> Bool {
        line.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return true }
            guard UTF8JSONScanner.isValidUTF8(base, count: raw.count) else { return false }
            var scanner = UTF8JSONScanner(base: base, count: raw.count)
            var topType: UTF8JSONSlice?
            var timestampSlice: UTF8JSONSlice?
            var hasPayload = false
            var payloadType: UTF8JSONSlice?
            var payloadID: UTF8JSONSlice?
            var payloadCwd: UTF8JSONSlice?
            var payloadModel: UTF8JSONSlice?
            var hasInfo = false
            var infoCtxWindow: Int?
            var totalCounts: TokenCounts?
            var lastCounts: TokenCounts?

            func readCodexCounts(_ s: inout UTF8JSONScanner) -> TokenCounts?? {
                s.skipWhitespace()
                guard s.peek == 0x7B else { return s.skipValue() ? .some(nil) : nil }
                var input: Int?
                var output: Int?
                var cached: Int?
                var cacheWrite: Int?
                var keys = UTF8JSONScanner.KeptKeys()
                let ok = s.scanObject { k, sub in
                    if k.equals("input_tokens") {
                        guard keys.first(0), let n = sub.readNonNegIntOrSkip() else { return false }
                        input = n; return true
                    }
                    if k.equals("output_tokens") {
                        guard keys.first(1), let n = sub.readNonNegIntOrSkip() else { return false }
                        output = n; return true
                    }
                    if k.equals("cached_input_tokens") {
                        guard keys.first(2), let n = sub.readNonNegIntOrSkip() else { return false }
                        cached = n; return true
                    }
                    if k.equals("cache_write_input_tokens") {
                        guard keys.first(3), let n = sub.readNonNegIntOrSkip() else { return false }
                        cacheWrite = n; return true
                    }
                    return sub.skipValue()
                }
                guard ok else { return nil }
                guard let inp = input else { return .some(nil) }
                let cr = cached ?? 0
                let cw = cacheWrite ?? 0
                return .some(TokenCounts(input: max(0, inp - cr - cw), output: output ?? 0, cacheWrite: cw, cacheRead: cr))
            }

            var lineKeys = UTF8JSONScanner.KeptKeys()
            let ok = scanner.scanObject { key, s in
                if key.equals("type") {
                    guard lineKeys.first(0), let v = s.readPlainStringOrSkip() else { return false }
                    topType = v.value; return true
                }
                if key.equals("timestamp") {
                    guard lineKeys.first(1), let v = s.readPlainStringOrSkip() else { return false }
                    timestampSlice = v.value; return true
                }
                if key.equals("payload") {
                    guard lineKeys.first(2) else { return false }
                    s.skipWhitespace()
                    guard s.peek == 0x7B else { return s.skipValue() }
                    hasPayload = true
                    var payloadKeys = UTF8JSONScanner.KeptKeys()
                    return s.scanObject { pk, ps in
                        if pk.equals("type") {
                            guard payloadKeys.first(0), let v = ps.readPlainStringOrSkip() else { return false }
                            payloadType = v.value; return true
                        }
                        if pk.equals("id") {
                            guard payloadKeys.first(1), let v = ps.readPlainStringOrSkip() else { return false }
                            payloadID = v.value; return true
                        }
                        if pk.equals("cwd") {
                            guard payloadKeys.first(2), let v = ps.readPlainStringOrSkip() else { return false }
                            payloadCwd = v.value; return true
                        }
                        if pk.equals("model") {
                            guard payloadKeys.first(3), let v = ps.readPlainStringOrSkip() else { return false }
                            payloadModel = v.value; return true
                        }
                        if pk.equals("info") {
                            guard payloadKeys.first(4) else { return false }
                            ps.skipWhitespace()
                            guard ps.peek == 0x7B else { return ps.skipValue() }
                            hasInfo = true
                            var infoKeys = UTF8JSONScanner.KeptKeys()
                            return ps.scanObject { ik, iscan in
                                if ik.equals("model_context_window") {
                                    guard infoKeys.first(0), let n = iscan.readNonNegIntOrSkip() else { return false }
                                    infoCtxWindow = n; return true
                                }
                                if ik.equals("total_token_usage") {
                                    guard infoKeys.first(1), let c = readCodexCounts(&iscan) else { return false }
                                    totalCounts = c; return true
                                }
                                if ik.equals("last_token_usage") {
                                    guard infoKeys.first(2), let c = readCodexCounts(&iscan) else { return false }
                                    lastCounts = c; return true
                                }
                                return iscan.skipValue()
                            }
                        }
                        return ps.skipValue()
                    }
                }
                return s.skipValue()
            }
            guard ok, scanner.isAtEndAfterWhitespace else { return false }
            guard hasPayload, let topType else { return true }
            if topType.equals("session_meta") {
                if let payloadID { sessionID = payloadID.makeString(base: base) }
                if let payloadCwd { cwd = payloadCwd.makeString(base: base) }
            } else if topType.equals("turn_context") {
                if let payloadModel { model = payloadModel.makeString(base: base) }
                if cwd == nil, let payloadCwd { cwd = payloadCwd.makeString(base: base) }
            } else if topType.equals("event_msg"), let payloadType, payloadType.equals("token_count"), hasInfo {
                if let infoCtxWindow { contextWindow = infoCtxWindow }
                if let last = lastCounts, last.context + last.output > 0, totalCounts == nil || totalCounts != lastTotal {
                    lastTotal = totalCounts
                    let ts = timestampSlice.map { UsageEvent.time($0.makeString(base: base)) } ?? 0
                    events.append(UsageEvent(timestamp: ts, model: model, counts: last))
                }
            }
            return true
        }
    }

    private mutating func consumeTokenCount(_ payload: [String: Any], timestamp: TimeInterval) {
        let reading = (payload["rate_limits"] as? [String: Any]).flatMap { CodexRateLimits($0, reportedAt: timestamp) }
        let isResponse = consumeResponse(payload["info"] as? [String: Any], timestamp: timestamp)
        // A repeat without a response brings old numbers at a new time.
        if let reading, isResponse || rateLimitReadings.last.map({ !reading.sameWindows(as: $0) }) == true {
            rateLimitReadings.append(reading)
        }
    }

    /// Whether `info` brought a new response.
    private mutating func consumeResponse(_ info: [String: Any]?, timestamp: TimeInterval) -> Bool {
        guard let info else { return false }
        contextWindow = TokenCounts.count(info["model_context_window"]) ?? contextWindow
        let total = (info["total_token_usage"] as? [String: Any]).flatMap(TokenCounts.init(codexUsage:))
        guard let last = (info["last_token_usage"] as? [String: Any]).flatMap(TokenCounts.init(codexUsage:)),
              last.context + last.output > 0, total == nil || total != lastTotal else { return false }
        lastTotal = total
        events.append(UsageEvent(timestamp: timestamp, model: model, counts: last))
        return true
    }
}

extension TokenCounts {
    /// Codex's `input_tokens` include the cached ones, and its
    /// `output_tokens` the reasoning.
    init?(codexUsage usage: [String: Any]) {
        guard let input = Self.count(usage["input_tokens"]) else { return nil }
        let cacheRead = Self.count(usage["cached_input_tokens"]) ?? 0
        let cacheWrite = Self.count(usage["cache_write_input_tokens"]) ?? 0
        self.init(
            input: max(0, input - cacheRead - cacheWrite),
            output: Self.count(usage["output_tokens"]) ?? 0,
            cacheWrite: cacheWrite,
            cacheRead: cacheRead
        )
    }
}

/// The share of Codex's plan windows in use, as its rollouts report them.
public struct CodexRateLimits: Equatable, Sendable {
    public struct Window: Equatable, Sendable {
        public var usedPercent: Double
        public var minutes: Int?
        /// Epoch seconds.
        public var resetsAt: TimeInterval?

        public init(usedPercent: Double, minutes: Int?, resetsAt: TimeInterval?) {
            self.usedPercent = usedPercent
            self.minutes = minutes
            self.resetsAt = resetsAt
        }
    }

    /// As Codex names them: `minutes` says which window each is (a plan
    /// can report the week as `primary`).
    public var primary: Window?
    public var secondary: Window?
    public var reportedAt: TimeInterval

    public init(primary: Window? = nil, secondary: Window? = nil, reportedAt: TimeInterval) {
        self.primary = primary
        self.secondary = secondary
        self.reportedAt = reportedAt
    }

    init?(_ limits: [String: Any], reportedAt: TimeInterval) {
        func window(_ key: String) -> Window? {
            guard let raw = limits[key] as? [String: Any],
                  let used = (raw["used_percent"] as? NSNumber)?.doubleValue, used.isFinite else { return nil }
            return Window(
                usedPercent: min(max(0, used), 100),
                minutes: TokenCounts.count(raw["window_minutes"]),
                resetsAt: (raw["resets_at"] as? NSNumber)?.doubleValue
            )
        }
        primary = window("primary")
        secondary = window("secondary")
        guard primary != nil || secondary != nil else { return nil }
        self.reportedAt = reportedAt
    }

    func sameWindows(as other: CodexRateLimits?) -> Bool {
        primary == other?.primary && secondary == other?.secondary
    }

    /// Each window's readings, by its length in minutes, oldest first.
    public static func quotaReadings(_ reports: [CodexRateLimits]) -> [Int: [QuotaReading]] {
        var readings: [Int: [QuotaReading]] = [:]
        for report in reports {
            for window in [report.primary, report.secondary].compactMap({ $0 }) {
                guard let minutes = window.minutes, let resetsAt = window.resetsAt else { continue }
                readings[minutes, default: []].append(QuotaReading(time: report.reportedAt, usedPercent: window.usedPercent, resetsAt: resetsAt))
            }
        }
        return readings.mapValues { $0.sorted { $0.time < $1.time } }
    }
}

/// Folds an Antigravity CLI (`agy`) transcript
/// (`brain/<conversation>/.system_generated/logs/transcript_full.jsonl`)
/// into its responses. Never keeps text.
public struct AgyTranscriptUsageParser: TranscriptLineParser, Sendable {
    public private(set) var events: [UsageEvent] = []

    private static let marker = Data("\"PLANNER_RESPONSE\"".utf8)

    public init() {}

    public mutating func consume(line: Data) {
        guard line.contains(Self.marker),
              let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              object["type"] as? String == "PLANNER_RESPONSE" else { return }
        // `input_tokens` leave out the cached input.
        let counts = TokenCounts(
            input: TokenCounts.count(object["input_tokens"]) ?? 0,
            output: TokenCounts.count(object["output_tokens"]) ?? 0,
            cacheRead: TokenCounts.count(object["cache_read_tokens"]) ?? 0
        )
        guard counts.context + counts.output > 0 else { return }
        events.append(UsageEvent(timestamp: UsageEvent.time(object["created_at"]), model: object["model"] as? String, counts: counts))
    }
}
