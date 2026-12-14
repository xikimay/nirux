import Foundation

/// A search over bytes in which ASCII letters match in either case, as in
/// Ghostty's scrollback search.
enum ASCIICaseScan {
    /// `byte`, an ASCII capital lowered.
    @inline(__always)
    static func lowercased(_ byte: UInt8) -> UInt8 {
        byte &- 0x41 < 26 ? byte | 0x20 : byte
    }

    /// Offsets of `pattern` (its ASCII letters lowercased) in `haystack`,
    /// oldest first, until `visit` returns false. Like Ghostty's, they may
    /// overlap: the search resumes one byte after a match's start, so "aa"
    /// matches "aaa" twice. A needle never starts on a UTF-8 continuation
    /// byte, so no match starts inside a character.
    static func forEachMatch(of pattern: [UInt8], in haystack: UnsafeBufferPointer<UInt8>, _ visit: (Int) -> Bool) {
        guard let first = pattern.first, let base = haystack.baseAddress, haystack.count >= pattern.count else { return }
        let lastStart = haystack.count - pattern.count
        pattern.withUnsafeBufferPointer { pattern in
            func matches(at start: Int) -> Bool {
                var offset = 1
                while offset < pattern.count {
                    if lowercased(base[start + offset]) != pattern[offset] { return false }
                    offset += 1
                }
                return true
            }
            guard first &- 0x61 < 26 else {
                // One byte value: memchr finds it.
                var from = 0
                while from <= lastStart, let found = memchr(base + from, Int32(first), lastStart + 1 - from) {
                    let start = base.distance(to: found.assumingMemoryBound(to: UInt8.self))
                    if matches(at: start), !visit(start) { return }
                    from = start + 1
                }
                return
            }
            // The first byte is a letter. The last may be punctuation or
            // UTF-8, so matches(at:) still checks it with the original bits.
            let target = SIMD16<UInt8>(repeating: first)
            let caseBit = SIMD16<UInt8>(repeating: 0x20)
            let end = pattern.count - 1
            let last = SIMD16<UInt8>(repeating: pattern[end] | 0x20)
            var position = 0
            while position + 16 <= lastStart + 1 {
                let block = UnsafeRawPointer(base + position)
                let candidates = ((block.loadUnaligned(as: SIMD16<UInt8>.self) | caseBit) .== target)
                    .& (((block + end).loadUnaligned(as: SIMD16<UInt8>.self) | caseBit) .== last)
                if any(candidates) {
                    for lane in 0..<16 where candidates[lane] && matches(at: position + lane) {
                        if !visit(position + lane) { return }
                    }
                }
                position += 16
            }
            while position <= lastStart {
                if base[position] | 0x20 == first, matches(at: position), !visit(position) { return }
                position += 1
            }
        }
    }
}
