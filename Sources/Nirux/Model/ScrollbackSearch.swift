import Foundation

/// Finds a needle in a terminal's text (see `TerminalScreenText`) the way
/// Ghostty's own search does, so that the find bar opened on a result
/// highlights the same match: ASCII letters match in either case, any other
/// character only itself; each row is trimmed of trailing spaces and rows
/// are joined by "\n", so a needle may span a hard line break.
enum ScrollbackSearch {
    struct Match: Equatable, Sendable {
        /// 1-based, counted from the top of the scrollback.
        let line: Int
        /// The line, cut around the match when long (see `excerpt`).
        let excerpt: String
        /// The match in `excerpt`, in UTF-16 units (NSString ranges).
        let highlight: NSRange
        /// Position among the terminal's matches, the newest being 0:
        /// Ghostty's first "next match" selects the newest one, and each
        /// further one the match above. Ghostty 1.3.1 orders the matches on
        /// screen by page when the screen spans two of its pages, so a pick
        /// among those may select another match on screen; matches above
        /// the screen keep their order.
        let fromBottom: Int
        /// The match and what surrounds it in its line, hashed: a pick
        /// finds it again in text that changed since (`relocate`).
        let context: Int
    }

    struct Result: Equatable, Sendable {
        /// The newest matches first, at most the limit asked for.
        let matches: [Match]
        /// Every match in the text, beyond the limit too.
        let total: Int
    }

    /// Characters kept before the match in a long line's excerpt.
    static let excerptLead = 40
    static let excerptLength = 200

    static func search(_ needle: String, in text: String, limit: Int) -> Result {
        let pattern = Self.pattern(needle)
        guard !pattern.isEmpty, limit > 0 else { return Result(matches: [], total: 0) }
        return withNormalized(text) { haystack in
            var ring = [Int](repeating: 0, count: limit)
            var total = 0
            forEachMatch(of: pattern, in: haystack) { idx in
                ring[total % limit] = idx
                total += 1
            }
            guard total > 0 else { return Result(matches: [], total: 0) }
            let keptCount = min(total, limit)
            let firstRing = total <= limit ? 0 : (total % limit)
            let first = ring[firstRing]

            var line = 1 + countNewlines(in: haystack, from: 0, to: first)
            var position = first
            var matches: [Match] = []
            matches.reserveCapacity(keptCount)
            for offset in 0..<keptCount {
                let start = ring[(firstRing + offset) % limit]
                line += countNewlines(in: haystack, from: position, to: start)
                position = start
                let (excerpt, highlight) = excerpt(at: start, length: pattern.count, in: haystack)
                matches.append(Match(
                    line: line,
                    excerpt: excerpt,
                    highlight: highlight,
                    fromBottom: keptCount - 1 - offset,
                    context: context(at: start, length: pattern.count, in: haystack)
                ))
            }
            return Result(matches: matches.reversed(), total: total)
        }
    }

    static func relocate(
        context: Int, fromBottom: Int, of needle: String, in text: String
    ) -> (fromBottom: Int, total: Int) {
        let pattern = Self.pattern(needle)
        guard !pattern.isEmpty else { return (0, 0) }
        return withNormalized(text) { haystack in
            var starts: [Int] = []
            forEachMatch(of: pattern, in: haystack) { starts.append($0) }
            let total = starts.count
            let old = min(max(fromBottom, 0), max(total - 1, 0))
            let isIt = { (rank: Int) in Self.context(at: starts[total - 1 - rank], length: pattern.count, in: haystack) == context }
            let found = (old..<total).first(where: isIt) ?? (0..<old).reversed().first(where: isIt)
            return (found ?? old, total)
        }
    }

    private static let newline = UInt8(ascii: "\n")
    private static let space = UInt8(ascii: " ")
    private static let spaceNewline: [UInt8] = [UInt8(ascii: " "), UInt8(ascii: "\n")]
    /// Bytes of a match's line hashed on each side of it (`Match.context`).
    private static let contextBytes = 128

    private static func countNewlines(in buf: UnsafeBufferPointer<UInt8>, from start: Int, to end: Int) -> Int {
        guard let base = buf.baseAddress, end > start else { return 0 }
        var count = 0
        var pos = start
        while pos < end, let nl = memchr(base + pos, 0x0A, end - pos) {
            count += 1
            pos = base.distance(to: nl.assumingMemoryBound(to: UInt8.self)) + 1
        }
        return count
    }

    private static func context(at start: Int, length: Int, in haystack: UnsafeBufferPointer<UInt8>) -> Int {
        let lower = max(0, start - contextBytes)
        let upper = min(haystack.count, start + length + contextBytes)
        var from = lower
        var i = start - 1
        while i >= lower {
            if haystack[i] == newline { from = i + 1; break }
            i -= 1
        }
        var to = upper
        if let base = haystack.baseAddress, upper > start + length,
           let nl = memchr(base + start + length, 0x0A, upper - (start + length)) {
            to = base.distance(to: nl.assumingMemoryBound(to: UInt8.self))
        }
        var hasher = Hasher()
        if let base = haystack.baseAddress {
            hasher.combine(bytes: UnsafeRawBufferPointer(start: base + from, count: to - from))
        }
        hasher.combine(start - from)
        return hasher.finalize()
    }

    private static func pattern(_ needle: String) -> [UInt8] {
        Array(needle.utf8).map(lowercasedASCII)
    }

    @inline(__always)
    private static func isContinuation(_ byte: UInt8) -> Bool {
        byte & 0xC0 == 0x80
    }

    @inline(__always)
    private static func lowercasedASCII(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
    }

    /// Runs `body` over the text's bytes with each row trimmed of trailing spaces,
    /// zero-copy when no trailing spaces exist.
    private static func withNormalized<T>(_ text: String, _ body: (UnsafeBufferPointer<UInt8>) -> T) -> T {
        var copy = text
        return copy.withUTF8 { raw in
            guard let base = raw.baseAddress, !raw.isEmpty else { return body(raw) }
            let count = raw.count
            let needsTrim = raw[count - 1] == space
                || spaceNewline.withUnsafeBytes { needle in
                    memmem(base, count, needle.baseAddress, 2) != nil
                }
            if !needsTrim {
                return body(raw)
            }
            var out = [UInt8]()
            out.reserveCapacity(count)
            var lineStart = 0
            while lineStart < count {
                if let nl = memchr(base + lineStart, 0x0A, count - lineStart) {
                    let nlPos = base.distance(to: nl.assumingMemoryBound(to: UInt8.self))
                    var trimEnd = nlPos
                    while trimEnd > lineStart && raw[trimEnd - 1] == space { trimEnd -= 1 }
                    if trimEnd > lineStart {
                        out.append(contentsOf: UnsafeBufferPointer(start: base + lineStart, count: trimEnd - lineStart))
                    }
                    out.append(newline)
                    lineStart = nlPos + 1
                } else {
                    var trimEnd = count
                    while trimEnd > lineStart && raw[trimEnd - 1] == space { trimEnd -= 1 }
                    if trimEnd > lineStart {
                        out.append(contentsOf: UnsafeBufferPointer(start: base + lineStart, count: trimEnd - lineStart))
                    }
                    break
                }
            }
            return out.withUnsafeBufferPointer(body)
        }
    }

    /// SIMD16 / memchr first-byte scan yielding overlapping match offsets oldest first.
    private static func forEachMatch(of pattern: [UInt8], in haystack: UnsafeBufferPointer<UInt8>, _ visit: (Int) -> Void) {
        let pLen = pattern.count
        guard let hBase = haystack.baseAddress, haystack.count >= pLen else { return }
        let limit = haystack.count - pLen
        let first = pattern[0]
        let isLetter = first >= 0x61 && first <= 0x7A

        pattern.withUnsafeBufferPointer { pBuf in
            @inline(__always) func tailMatches(at idx: Int) -> Bool {
                var j = 1
                while j < pLen {
                    if lowercasedASCII(hBase[idx + j]) != pBuf[j] { return false }
                    j += 1
                }
                return true
            }

            if !isLetter {
                var pos = 0
                let searchEnd = limit + 1
                while pos < searchEnd, let found = memchr(hBase + pos, Int32(first), searchEnd - pos) {
                    let idx = hBase.distance(to: found.assumingMemoryBound(to: UInt8.self))
                    if tailMatches(at: idx) { visit(idx) }
                    pos = idx + 1
                }
                return
            }

            let target = SIMD16<UInt8>(repeating: first)
            let caseBit = SIMD16<UInt8>(repeating: 0x20)
            var pos = 0
            let simdEnd = (limit + 1) - 16
            while pos <= simdEnd {
                var chunk = SIMD16<UInt8>()
                withUnsafeMutableBytes(of: &chunk) { dst in
                    _ = memcpy(dst.baseAddress!, hBase + pos, 16)
                }
                let eq = (chunk | caseBit) .== target
                if any(eq) {
                    for lane in 0..<16 where eq[lane] {
                        let idx = pos + lane
                        if tailMatches(at: idx) { visit(idx) }
                    }
                }
                pos += 16
            }
            while pos <= limit {
                if (hBase[pos] | 0x20) == first && tailMatches(at: pos) { visit(pos) }
                pos += 1
            }
        }
    }

    /// A long line keeps `excerptLead` characters before the match and is
    /// cut to `excerptLength` characters, ellipses included; leading spaces
    /// go. Only the bytes around the match are decoded: a soft-wrapped line
    /// can be megabytes long (a minified file, a JSON log).
    private static func excerpt(at start: Int, length: Int, in haystack: UnsafeBufferPointer<UInt8>) -> (String, NSRange) {
        let leadBytes = excerptLead * 4 + 4
        let tailBytes = excerptLength * 4 + 4
        let leadWindow = max(0, start - leadBytes)
        var lineStart: Int?
        var back = start - 1
        while back >= leadWindow {
            if haystack[back] == newline { lineStart = back + 1; break }
            back -= 1
        }
        let tailWindow = min(haystack.count, start + length + tailBytes)
        var lineEnd: Int?
        if let base = haystack.baseAddress, tailWindow > start,
           let nl = memchr(base + start, 0x0A, tailWindow - start) {
            lineEnd = base.distance(to: nl.assumingMemoryBound(to: UInt8.self))
        }
        let leadIsCut = lineStart == nil && leadWindow > 0
        let tailIsCut = lineEnd == nil && tailWindow < haystack.count
        var leadStart = lineStart ?? leadWindow
        while leadIsCut, leadStart < start, isContinuation(haystack[leadStart]) { leadStart += 1 }
        var end = lineEnd ?? tailWindow
        while tailIsCut, end > start + length, isContinuation(haystack[end]) { end -= 1 }
        let matchEnd = min(start + length, end)

        var lead = String(decoding: haystack[leadStart..<start], as: UTF8.self)
        if leadIsCut {
            lead = String(lead.dropFirst())
        } else {
            lead = String(lead.drop { $0 == " " })
        }
        if leadIsCut || lead.count > excerptLead {
            lead = "…" + lead.suffix(excerptLead)
        }
        let found = String(decoding: haystack[start..<matchEnd], as: UTF8.self)
        var tail = String(decoding: haystack[matchEnd..<end], as: UTF8.self)
        if tailIsCut {
            tail = String(tail.dropLast())
        }
        let room = max(0, excerptLength - lead.count - found.count)
        if tailIsCut || tail.count > room {
            tail = tail.prefix(max(0, room - 1)) + "…"
        }
        let highlight = NSRange(location: (lead as NSString).length, length: (found as NSString).length)
        return (lead + found + tail, highlight)
    }
}
