import Foundation

/// Subsequence-based fuzzy matcher for palette-style filtering.
/// Returns a score (higher = better) when every query character appears
/// in the candidate in order; nil when the query is not a subsequence.
enum FuzzyMatch {
    /// Score bonuses/penalties tuned for short action titles.
    private static let consecutiveBonus = 8
    private static let wordStartBonus = 12
    private static let separatorBonus = 10
    private static let camelBonus = 6
    /// What starts a new word after it.
    static let wordSeparators: Set<Character> = [" ", "-", "_", "/", ".", "("]

    static func score(query: String, candidate: String) -> Int? {
        if query.isEmpty { return 0 }
        var qCopy = query
        var cCopy = candidate
        let fastResult: (isASCII: Bool, score: Int?) = qCopy.withUTF8 { qBuf in
            cCopy.withUTF8 { cBuf in
                // Beyond ASCII, and at a CR (CR LF is one Character), Characters aren't bytes.
                for b in qBuf where b >= 0x80 || b == 0x0D { return (false, nil) }
                for b in cBuf where b >= 0x80 || b == 0x0D { return (false, nil) }
                guard qBuf.count <= cBuf.count else { return (true, nil) }
                var total = 0
                var qi = 0
                var lastMatch = -2
                var firstMatch = -1
                var qByte = lowerASCII(qBuf[0])
                let qCount = qBuf.count
                let cCount = cBuf.count
                for ci in 0..<cCount {
                    let orig = cBuf[ci]
                    guard lowerASCII(orig) == qByte else { continue }
                    if firstMatch < 0 { firstMatch = ci }
                    total += 1
                    if ci == lastMatch + 1 { total += consecutiveBonus }
                    if ci == 0 {
                        total += wordStartBonus
                    } else {
                        let prev = cBuf[ci - 1]
                        if isWordSeparatorASCII(prev) {
                            total += separatorBonus
                        } else if isUpperASCII(orig), !isUpperASCII(prev) {
                            total += camelBonus
                        }
                    }
                    lastMatch = ci
                    qi += 1
                    if qi == qCount {
                        total -= firstMatch
                        total -= cCount / 8
                        return (true, total)
                    }
                    qByte = lowerASCII(qBuf[qi])
                }
                return (true, nil)
            }
        }
        if fastResult.isASCII { return fastResult.score }

        let queryChars = Array(query.lowercased())
        let candidateLower = Array(candidate.lowercased())
        let candidateOrig = Array(candidate)
        guard queryChars.count <= candidateLower.count else { return nil }
        let canCheckCamel = candidateOrig.count == candidateLower.count

        var score = 0
        var queryIndex = 0
        var lastMatchIndex = -2
        var firstMatchIndex = -1

        for (candidateIndex, char) in candidateLower.enumerated() {
            guard queryIndex < queryChars.count, char == queryChars[queryIndex] else { continue }
            if firstMatchIndex < 0 { firstMatchIndex = candidateIndex }
            score += 1
            if candidateIndex == lastMatchIndex + 1 { score += consecutiveBonus }
            if candidateIndex == 0 {
                score += wordStartBonus
            } else {
                let prev = candidateLower[candidateIndex - 1]
                if wordSeparators.contains(prev) {
                    score += separatorBonus
                } else if canCheckCamel,
                          candidateOrig[candidateIndex].isUppercase,
                          !candidateOrig[candidateIndex - 1].isUppercase {
                    score += camelBonus
                }
            }
            lastMatchIndex = candidateIndex
            queryIndex += 1
        }

        guard queryIndex == queryChars.count else { return nil }
        score -= firstMatchIndex
        score -= candidateLower.count / 8
        return score
    }

    @inline(__always)
    private static func lowerASCII(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
    }

    @inline(__always)
    private static func isUpperASCII(_ b: UInt8) -> Bool {
        b >= 0x41 && b <= 0x5A
    }

    @inline(__always)
    private static func isWordSeparatorASCII(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x2D || b == 0x5F || b == 0x2F || b == 0x2E || b == 0x28
    }
}
