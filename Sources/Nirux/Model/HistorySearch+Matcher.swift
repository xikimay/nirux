import Foundation
import NiruxCore

extension HistorySearch {
    /// Finds a query's terms in a conversation: the messages that hold them
    /// all, or its passages, each at most `passageLength` messages in a row
    /// that hold them together. A message is parsed only when its folded
    /// bytes (`Folding`) may hold what is looked for.
    struct Matcher {
        static let passageLength = 5

        private let query: Query
        private let patterns: [[UInt8]]
        private let everyTerm: UInt8
        private var folded: [UInt8] = []

        init(_ query: Query) {
            self.query = query
            patterns = query.terms.map { Folding.folded(TranscriptSearch.jsonEscaped($0)) }
            everyTerm = HistorySearch.bits(query.terms) { _ in true }
        }

        /// A message of the passage being looked for.
        private struct Candidate {
            let bytes: UnsafeRawBufferPointer
            let line: Int
            /// The terms it may hold; those it holds, once it was read.
            var held: UInt8
            var hit: Hit?
        }

        /// Passages only when asked (`orPassages`) and no message of the
        /// conversation holds every term. They share no message.
        mutating func hits(
            in messages: ConversationMessages, transcript: Int, orPassages: Bool
        ) -> (messages: [Hit], passages: [Hit]) {
            var hits: [Hit] = []
            var passages: [Hit] = []
            var latest: [Candidate] = []
            messages.lines.withUnsafeBytes { bytes in
                for (line, slice) in bytes.split(separator: 0x0A).enumerated() {
                    let bytes = UnsafeRawBufferPointer(rebasing: slice)
                    var candidate = Candidate(bytes: bytes, line: line, held: HistorySearch.mayHold(bytes, patterns, folded: &folded))
                    if candidate.held == everyTerm {
                        read(&candidate, transcript: transcript)
                        if candidate.held == everyTerm, let hit = candidate.hit { hits.append(hit) }
                    }
                    guard orPassages, hits.isEmpty else { continue }
                    latest = latest.suffix(Self.passageLength - 1) + [candidate]
                    guard candidate.held != 0, holdEveryTerm(latest) else { continue }
                    for index in latest.indices { read(&latest[index], transcript: transcript) }
                    guard holdEveryTerm(latest) else { continue }
                    passages += passage(latest)
                    latest = []
                }
            }
            return (hits, hits.isEmpty ? passages : [])
        }

        private func holdEveryTerm(_ candidates: [Candidate]) -> Bool {
            candidates.reduce(0) { $0 | $1.held } == everyTerm
        }

        private func read(_ candidate: inout Candidate, transcript: Int) {
            guard candidate.held != 0, candidate.hit == nil else { return }
            candidate.held = 0
            guard let object = TranscriptSearch.object(candidate.bytes), let message = TranscriptSearch.message(in: object),
                  query.before.map({ (message.timestamp ?? .distantPast) < $0 }) ?? true
            else { return }
            candidate.held = HistorySearch.bits(query.terms) { HistorySearch.firstMatch(of: $0, in: message.text) != nil }
            candidate.hit = Hit(message: message, branch: object["gitBranch"] as? String, transcript: transcript, line: candidate.line)
        }

        /// The newest message of `candidates`, with those that hold a term no
        /// newer one does.
        private func passage(_ candidates: [Candidate]) -> [Hit] {
            var missing = everyTerm
            var chosen: [Hit] = []
            for candidate in candidates.reversed() where candidate.held & missing != 0 {
                missing &= ~candidate.held
                chosen += candidate.hit.map { [$0] } ?? []
            }
            guard var newest = chosen.first else { return [] }
            newest.neighbours = chosen.dropFirst().reversed().map(\.message)
            return [newest]
        }
    }
}
