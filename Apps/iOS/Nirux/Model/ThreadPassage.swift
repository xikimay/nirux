import Foundation
import NiruxCore

struct ThreadPassage: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        let line: ThreadHistory.Line.ID
        let block: Int?
    }

    let id: ID
    let mine: Bool
    let excerpt: String

    static func find(_ query: String, in lines: [ThreadHistory.Line]) async -> [Self] {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return [] }
        let terms = words.split(whereSeparator: \.isWhitespace).map(String.init)
        var hits: [Self] = []
        for line in lines.reversed() {
            if Task.isCancelled { return [] }
            guard case .said(_, let by, let text, _) = line.moment else { continue }
            if by == .user {
                if let hit = excerpt(text, matching: words) {
                    hits.append(Self(id: ID(line: line.id, block: nil), mine: true, excerpt: hit))
                }
            } else if terms.allSatisfy(text.localizedStandardContains) {
                for (index, block) in ThreadBlock.parse(text).enumerated() {
                    if let hit = excerpt(String(block.content.characters), matching: words) {
                        hits.append(Self(id: ID(line: line.id, block: index), mine: false, excerpt: hit))
                    }
                }
            }
        }
        return hits
    }

    private static func excerpt(_ text: String, matching query: String) -> String? {
        guard let range = text.localizedStandardRange(of: query) else { return nil }
        let start = text.index(range.lowerBound, offsetBy: -36, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: 80, limitedBy: text.endIndex) ?? text.endIndex
        return (start == text.startIndex ? "" : "…") + text[start..<end] + (end == text.endIndex ? "" : "…")
    }
}
