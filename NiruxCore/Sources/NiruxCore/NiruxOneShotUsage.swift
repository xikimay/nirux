import Foundation

/// The token usage of Nirux's own one-shot Claude runs (`claude -p`), which
/// leave no transcript (`--no-session-persistence`): one line per run in a
/// file per UTC day, `one-shots-<yyyy-MM-dd>.jsonl`. Counts, the model, the
/// client and the time; never text. A run of several requests logs its
/// total, and its largest request's context as `contextTokens`.
public enum NiruxOneShotLog {
    public static let filePrefix = "one-shots-"
    private static let days = DailyLog(filePrefix: filePrefix, keptDays: 31)

    public static func fileName(at time: TimeInterval) -> String {
        days.fileName(at: time)
    }

    /// A line under PIPE_BUF: concurrent runs never interleave.
    public static func append(
        client: String, model: String?, counts: TokenCounts, contextTokens: Int? = nil, at time: TimeInterval, in folder: String
    ) {
        var object: [String: Any] = [
            "timestamp": time, "client": client,
            "usage": [
                "input_tokens": counts.input, "output_tokens": counts.output,
                "cache_creation_input_tokens": counts.cacheWrite, "cache_read_input_tokens": counts.cacheRead,
                "cache_creation": ["ephemeral_1h_input_tokens": counts.hourCacheWrite]
            ]
        ]
        if let model { object["model"] = model }
        if let contextTokens { object["context_tokens"] = contextTokens }
        guard var line = try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys) else { return }
        line.append(0x0A)
        days.append(line, at: time, in: folder)
    }
}

/// Reads `NiruxOneShotLog`'s lines.
public struct NiruxOneShotUsageParser: TranscriptLineParser, Sendable {
    public private(set) var events: [UsageEvent] = []

    public init() {}

    public mutating func consume(line: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let usage = object["usage"] as? [String: Any],
              let counts = TokenCounts(claudeUsage: usage), counts.context > 0 else { return }
        events.append(UsageEvent(
            timestamp: (object["timestamp"] as? NSNumber)?.doubleValue ?? 0,
            model: object["model"] as? String,
            counts: counts,
            contextTokens: (object["context_tokens"] as? NSNumber)?.intValue
        ))
    }
}
