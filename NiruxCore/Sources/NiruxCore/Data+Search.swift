import Foundation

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

    public func lastIndex(of byte: UInt8, before end: Index) -> Index? {
        withUnsafeBytes { buffer in
            let limit = end - startIndex
            guard let base = buffer.baseAddress, limit > 0 else { return nil }
            let clamped = Swift.min(limit, buffer.count)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            var i = clamped - 1
            while i >= 0 {
                if ptr[i] == byte { return startIndex + i }
                i -= 1
            }
            return nil
        }
    }

    /// memmem(3), for the same reason.
    public func contains(_ other: Data) -> Bool {
        withUnsafeBytes { buffer in
            other.withUnsafeBytes { needle in
                memmem(buffer.baseAddress, buffer.count, needle.baseAddress, needle.count) != nil
            }
        }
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

/// Fast pure-ASCII RFC 3339 / ISO 8601 timestamp parser (Hinnant civil-to-days).
public enum ISO8601Timestamp {
    public static func parse(_ text: String) -> TimeInterval? {
        var copy = text
        return copy.withUTF8 { buf -> TimeInterval? in
            let n = buf.count
            guard n >= 20 else { return nil }
            guard buf[4] == 0x2D, buf[7] == 0x2D,
                  (buf[10] == 0x54 || buf[10] == 0x74 || buf[10] == 0x20),
                  buf[13] == 0x3A, buf[16] == 0x3A
            else { return nil }
            guard let year = digits4(buf, 0),
                  let month = digits2(buf, 5), month >= 1, month <= 12,
                  let day = digits2(buf, 8), day >= 1, day <= daysInMonth(year: year, month: month),
                  let hour = digits2(buf, 11), hour <= 23,
                  let minute = digits2(buf, 14), minute <= 59,
                  let second = digits2(buf, 17), second <= 60
            else { return nil }

            var pos = 19
            var fraction = 0.0
            if pos < n && (buf[pos] == 0x2E || buf[pos] == 0x2C) {
                pos += 1
                let fracStart = pos
                var scale = 0.1
                while pos < n {
                    let b = buf[pos]
                    guard b >= 0x30 && b <= 0x39 else { break }
                    if pos - fracStart < 9 {
                        fraction += Double(b - 0x30) * scale
                        scale *= 0.1
                    }
                    pos += 1
                }
                guard pos > fracStart else { return nil }
            }

            let tzOffsetSeconds: Int
            guard pos < n else { return nil }
            let tz = buf[pos]
            if tz == 0x5A || tz == 0x7A {
                guard pos + 1 == n else { return nil }
                tzOffsetSeconds = 0
            } else if tz == 0x2B || tz == 0x2D {
                let sign = tz == 0x2B ? 1 : -1
                pos += 1
                let rem = n - pos
                let offH: Int
                let offM: Int
                if rem == 5 && buf[pos + 2] == 0x3A {
                    guard let h = digits2(buf, pos), let m = digits2(buf, pos + 3) else { return nil }
                    offH = h; offM = m
                } else if rem == 4 {
                    guard let h = digits2(buf, pos), let m = digits2(buf, pos + 2) else { return nil }
                    offH = h; offM = m
                } else if rem == 2 {
                    guard let h = digits2(buf, pos) else { return nil }
                    offH = h; offM = 0
                } else {
                    return nil
                }
                guard offH <= 23, offM <= 59 else { return nil }
                tzOffsetSeconds = sign * (offH * 3600 + offM * 60)
            } else {
                return nil
            }

            let days = daysFromCivil(year: year, month: month, day: day)
            let secs = days * 86_400 + Int64(hour * 3600 + minute * 60 + second - tzOffsetSeconds)
            return Double(secs) + fraction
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
