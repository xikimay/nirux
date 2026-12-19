import Foundation

/// A knowledge log, one JSON object a line (uses, flags), trimmed as
/// decoding every line, keeping the recent newest and encoding them again
/// did. A line read without JSONDecoder is kept as written.
enum KnowledgeLog {
    enum Value {
        case time
        case string
        case optionalString
        case word([StaticString])
    }

    typealias Keys = [(name: StaticString, value: Value)]

    private enum Kept<Entry> { case line(Data), entry(Entry) }

    /// Adds `lines` in one write, unless the file is full. Under the lock a
    /// trim takes: a line added while the file is rewritten would be lost.
    static func append(_ lines: Data, to url: URL, maxFileBytes: Int) throws {
        var info = stat()
        if stat(url.path, &info) == 0, info.st_size >= maxFileBytes { throw CocoaError(.fileWriteOutOfSpace) }
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        guard lines.withUnsafeBytes({ write(descriptor, $0.baseAddress, $0.count) }) == lines.count else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// The log without the entries `keptFor` seconds old or older, and
    /// without the oldest past `maxKept`; nil when nothing goes.
    static func trimmed<Entry: Codable>(
        _ data: Data, as _: Entry.Type, keys: Keys, time: KeyPath<Entry, TimeInterval>,
        keptFor seconds: TimeInterval, maxKept: Int, now: TimeInterval
    ) -> Data? {
        let decoder = JSONDecoder()
        var read = 0
        var kept: [Kept<Entry>] = []
        data.forEachLine { line in
            if let stamp = Self.time(of: line, keys) {
                read += 1
                if now - stamp < seconds { kept.append(.line(line)) }
            } else if let entry = try? decoder.decode(Entry.self, from: line) {
                read += 1
                if now - entry[keyPath: time] < seconds { kept.append(.entry(entry)) }
            }
        }
        let newest = kept.suffix(maxKept)
        guard newest.count < read else { return nil }
        let encoder = JSONEncoder()
        var out = Data()
        for item in newest {
            switch item {
            case .line(let line): out.append(line)
            case .entry(let entry):
                guard let encoded = try? encoder.encode(entry) else { continue }
                out.append(encoded)
            }
            out.append(0x0A)
        }
        return out
    }

    /// The line's time when JSONDecoder would read the line as it is: valid
    /// UTF-8, an object of `keys` only, each once, with the required ones,
    /// numbers in JSON's grammar and strings with one-letter escapes. Nil
    /// leaves the line to JSONDecoder.
    static func time(of line: Data, _ keys: Keys) -> TimeInterval? {
        line.withUnsafeBytes { raw -> TimeInterval? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                  UTF8JSONScanner.isValidUTF8(base, count: raw.count)
            else { return nil }
            var scanner = UTF8JSONScanner(base: base, count: raw.count)
            var seen = UTF8JSONScanner.KeptKeys()
            var required = 0
            var time: TimeInterval?
            let read = scanner.scanObject { key, value in
                guard let index = keys.firstIndex(where: { key.equals($0.name) }), seen.first(index) else { return false }
                value.skipWhitespace()
                switch keys[index].value {
                case .time:
                    let start = value.pos
                    guard value.skipNumber() else { return false }
                    let end = value.pos
                    value.pos = start
                    time = value.readFiniteDouble()
                    required += 1
                    return time != nil && value.pos == end
                case .string:
                    required += 1
                    return value.skipIfString()
                case .optionalString:
                    return value.skipIfStringOrNull()
                case .word(let words):
                    guard let word = value.readPlainString() else { return false }
                    required += 1
                    return words.contains { word.equals($0) }
                }
            }
            let requiredKeys = keys.count { if case .optionalString = $0.value { false } else { true } }
            guard read, scanner.isAtEndAfterWhitespace, required == requiredKeys else { return nil }
            return time
        }
    }
}
