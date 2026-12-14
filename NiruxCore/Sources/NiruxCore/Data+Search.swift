import Foundation

extension UnsafeRawBufferPointer {
    public func containsBytes(_ marker: [UInt8]) -> Bool {
        marker.withUnsafeBytes(containsBytes)
    }

    fileprivate func containsBytes(_ needle: UnsafeRawBufferPointer) -> Bool {
        #if DEBUG
        // Without optimization Swift evaluates SIMD comparisons lane by lane.
        return memmem(baseAddress, count, needle.baseAddress, needle.count) != nil
        #else
        return vectorContainsBytes(needle)
        #endif
    }

    /// Check 32 possible starts together. Only blocks with a matching first,
    /// middle and last byte need a full comparison. Bound the overlap for long needles.
    func vectorContainsBytes(_ needle: UnsafeRawBufferPointer) -> Bool {
        typealias Block = SIMD32<UInt8>
        guard let base = baseAddress, count >= needle.count else { return false }
        var start = 0
        if (2...Block.scalarCount).contains(needle.count) {
            let span = Block.scalarCount - 1 + needle.count
            let middle = needle.count / 2
            let first = Block(repeating: needle[0])
            let mid = Block(repeating: needle[middle])
            let last = Block(repeating: needle[needle.count - 1])
            while start + span <= count {
                let block = base + start
                let heads = block.loadUnaligned(as: Block.self) .== first
                let centers = (block + middle).loadUnaligned(as: Block.self) .== mid
                let pairs = heads .& centers
                let tails = (block + needle.count - 1).loadUnaligned(as: Block.self) .== last
                let candidates = pairs .& tails
                if any(candidates), memmem(block, span, needle.baseAddress, needle.count) != nil { return true }
                start += Block.scalarCount
            }
        }
        return memmem(base + start, count - start, needle.baseAddress, needle.count) != nil
    }
}

extension Data {
    /// memchr(3): Collection's `firstIndex(of:)` walks Data a byte at a time.
    public func firstIndex(of byte: UInt8, from start: Index) -> Index? {
        withUnsafeBytes { buffer in
            let offset = start - startIndex
            guard let base = buffer.baseAddress, offset >= 0, offset < buffer.count,
                  let found = memchr(base + offset, Int32(byte), buffer.count - offset) else { return nil }
            return startIndex + base.distance(to: UnsafeRawPointer(found))
        }
    }

    public func contains(_ other: Data) -> Bool {
        withUnsafeBytes { buffer in other.withUnsafeBytes(buffer.containsBytes) }
    }

    public func forEachLine(omittingEmpty: Bool = true, _ body: (Data) -> Void) {
        var start = startIndex
        while start < endIndex {
            let end = firstIndex(of: 0x0A, from: start) ?? endIndex
            if !omittingEmpty || end > start {
                body(self[start..<end])
            }
            start = end < endIndex ? index(after: end) : end
        }
    }

    public static func encodeJSONLines<S: Sequence>(
        _ items: S,
        encoder: JSONEncoder = JSONEncoder(),
        capacityHint: Int = 0
    ) -> Data where S.Element: Encodable {
        var out = Data()
        if capacityHint > 0 { out.reserveCapacity(capacityHint) }
        for item in items {
            guard let encoded = try? encoder.encode(item) else { continue }
            out.append(encoded)
            out.append(0x0A)
        }
        return out
    }
}

/// The timestamps the agents write, `2026-11-20T10:00:05.123Z` (a fraction
/// of 1 to 6 digits, or none), as `Date.ISO8601FormatStyle` reads them;
/// nil for any other form, which the callers read with it.
public enum ISO8601Timestamp {
    public static func parse(_ text: String) -> TimeInterval? {
        sinceReferenceDate(text).map { $0 + 978_307_200 }
    }

    /// A stamp with a fraction, as Date.ISO8601FormatStyle with fractions
    /// builds it: from the reference date. Nil for one without: the style's
    /// answer there depends on the system (macOS 15 refuses it).
    public static func date(_ text: String) -> Date? {
        guard text.utf8.count > 20 else { return nil }
        return sinceReferenceDate(text).map(Date.init(timeIntervalSinceReferenceDate:))
    }

    private static func sinceReferenceDate(_ text: String) -> TimeInterval? {
        var copy = text
        return copy.withUTF8 { buf -> TimeInterval? in
            let n = buf.count
            guard n >= 20, buf[4] == 0x2D, buf[7] == 0x2D, buf[10] == 0x54, buf[13] == 0x3A, buf[16] == 0x3A,
                  buf[n - 1] == 0x5A,
                  let year = digits4(buf, 0),
                  let month = digits2(buf, 5), month >= 1, month <= 12,
                  let day = digits2(buf, 8), day >= 1, day <= daysInMonth(year: year, month: month),
                  let hour = digits2(buf, 11), hour <= 23,
                  let minute = digits2(buf, 14), minute <= 59,
                  let second = digits2(buf, 17), second <= 59
            else { return nil }
            var fraction = 0
            var scale = 1
            if n > 20 {
                guard buf[19] == 0x2E, n - 21 >= 1, n - 21 <= 6 else { return nil }
                for i in 20..<(n - 1) {
                    let digit = Int(buf[i]) - 0x30
                    guard digit >= 0, digit <= 9 else { return nil }
                    fraction = fraction * 10 + digit
                    scale *= 10
                }
            }
            let seconds = daysFromCivil(year: year, month: month, day: day) * 86_400 + Int64(hour * 3600 + minute * 60 + second)
            // As Date.ISO8601FormatStyle adds the fraction.
            return Double(seconds - 978_307_200) + Double(fraction) / Double(scale)
        }
    }

    @inline(__always)
    private static func digits2(_ b: UnsafeBufferPointer<UInt8>, _ i: Int) -> Int? {
        let d0 = Int(b[i]) - 0x30
        let d1 = Int(b[i + 1]) - 0x30
        guard d0 >= 0, d0 <= 9, d1 >= 0, d1 <= 9 else { return nil }
        return d0 * 10 + d1
    }

    @inline(__always)
    private static func digits4(_ b: UnsafeBufferPointer<UInt8>, _ i: Int) -> Int? {
        guard let hi = digits2(b, i), let lo = digits2(b, i + 2) else { return nil }
        return hi * 100 + lo
    }

    @inline(__always)
    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return leap ? 29 : 28
        default: return 0
        }
    }

    @inline(__always)
    static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
        let y = Int64(year - (month <= 2 ? 1 : 0))
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let m = Int64(month)
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}
