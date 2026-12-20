import Foundation
import NiruxCore

/// A watch starts with a private baseline. Only a continuation of its last
/// rows is attributable to this watch. Losing the overlap clears the preview.
struct LiveScreenText: Sendable {
    private let rows: [String]
    private let baseline: String
    private let hidden: Int
    let text: String

    init?(_ screen: String, agent: NiruxCloud.Agent, after prior: Self?, onSecret: () -> Void = {}) {
        guard screen.utf8.count <= 64 * 1024,
              let rows = Self.body(screen, agent: agent), !rows.isEmpty else { return nil }
        self.rows = rows
        let body = rows.joined(separator: "\n")
        guard !Self.sensitive(body) else {
            // A private key can keep scrolling long after its header disappears.
            onSecret()
            return nil
        }
        baseline = prior?.baseline ?? body
        guard let prior else {
            hidden = body.utf8.count
            text = ""
            return
        }

        guard let removed = prior.scrolledBytes(to: rows) else { return nil }
        hidden = max(0, prior.hidden - removed)
        let added = body.utf8.dropFirst(hidden)
        // Neither the tail of a word already on screen nor a token the
        // next frame could reveal as a credential can leave the Mac.
        let start = hidden == 0 ? added.startIndex : added.firstIndex(where: Self.space) ?? added.endIndex
        let visible = added[start...]
        // A redraw can restore a private row below the overlap, even on a
        // later pull or with different line breaks.
        let scrolled = baseline.utf8.dropLast(hidden)
        if !scrolled.isEmpty, !visible.isEmpty {
            // Bound repeated searches on the main actor. Never check just a
            // subset of the private rows and publish the remainder.
            let limit = min(128, 512 * 1024 / visible.count)
            let privateRows = scrolled.split(separator: 10, maxSplits: limit)
            guard privateRows.count <= limit else { return nil }
            let writing = String(decoding: visible, as: UTF8.self).filter { !$0.isWhitespace }
            for row in privateRows {
                let words = String(decoding: row, as: UTF8.self).filter { !$0.isWhitespace }
                if writing.contains(words) { return nil }
            }
        }
        guard let end = visible.lastIndex(where: Self.space) else {
            text = ""
            return
        }
        text = String(decoding: visible[..<end], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func scrolledBytes(to next: [String]) -> Int? {
        // A CLI can move the last word to the next row while finishing it.
        let joined = next.joined(separator: " ")
        if joined.utf8.starts(with: rows.joined(separator: " ").utf8) { return 0 }

        // A redraw can break the full overlap while leaving a shorter suffix
        // that also fits. Only a unique first row can prove a scroll.
        func compatible(_ a: String, _ b: String) -> Bool { a.hasPrefix(b) || b.hasPrefix(a) }
        let matches = rows.indices.filter { compatible(next[0], rows[$0]) }
        guard matches.count == 1, let start = matches.first, start > 0 else { return nil }
        let overlap = rows[start...]
        let added = next.dropFirst(overlap.count)
        guard next.starts(with: overlap.dropLast()),
              joined.utf8.starts(with: overlap.joined(separator: " ").utf8),
              Set(rows[...start]).isDisjoint(with: added),
              !zip(rows.dropFirst(overlap.count), added).contains(where: { compatible($0, $1) }) else { return nil }
        let removed = rows.prefix(start).reduce(0) { $0 + $1.utf8.count + 1 }
        // A changing heading can match even a complete private row.
        guard removed >= hidden || overlap.count > 1 else { return nil }
        return removed
    }

    private static func space(_ byte: UInt8) -> Bool { byte == 32 || byte == 10 }

    private static func sensitive(_ body: String) -> Bool {
        if HistorySearch.holdsSecretInAnyCase(body) || opaque.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)) != nil { return true }
        let joined = body.filter { !$0.isWhitespace }
        return HistorySearch.holdsSecretInAnyCase(joined)
            || fragments.firstMatch(in: joined, range: NSRange(joined.startIndex..., in: joined)) != nil
    }

    private static let opaque = try! NSRegularExpression(pattern: #"[a-zA-Z0-9_+/-]{32}"#)
    private static let fragments = try! NSRegularExpression(pattern: [
        #"-----BEGIN|sk-(?:ant-|proj-|[a-z0-9_-]{8})|gh[pousr]_|github_pat_|glpat-|[rs]k_live_|xox[abprs]-|hf_|npm_"#,
        #"eyJ[\w-]{4}|AKIA|ASIA[A-Z0-9]|AIza|authorization:|bearer[\w.-]|hooks\.slack\.com/services/"#,
        #"LS0tLS1C|[0-9]{8,10}:AA|[a-z][a-z0-9+.-]{1,20}://[^/:@]{1,100}:[^/]{0,200}@"#,
        #"(?:password|passwd|secret|token|api[_-]?key|private[_-]?key)["'`*]*[=:]"#
    ].joined(separator: "|"), options: .caseInsensitive)

    private static func body(_ screen: String, agent: NiruxCloud.Agent) -> [String]? {
        let lines = screen.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let end: Int
        let prompt: Character
        switch agent {
        case .claude:
            guard ClaudePromptBox(screen)?.isEmpty == true, let box = lines.lastIndex(of: "❯"), box >= 2 else { return nil }
            prompt = "❯"
            end = box - 1
        case .agy:
            guard let box = lines.lastIndex(of: ">"), box >= 3, box + 2 < lines.count,
                  lines[box - 1].hasPrefix("──"), lines[box + 1].hasPrefix("──"),
                  lines[box + 2].hasPrefix("esc to cancel"),
                  lines[box - 2].firstMatch(of: #/^[⠀-⣿] +(?:Generating|Working)\.\.\./#) != nil else { return nil }
            prompt = ">"
            end = box - 2
        case .codex:
            guard let box = lines.lastIndex(where: { $0.hasPrefix("›") }),
                  lines[box] == "›" || lines[box] == "› Ask Codex to do anything",
                  lines.suffix(from: box + 1).contains(where: { $0.contains("esc to interrupt") }) else { return nil }
            prompt = "›"
            end = box
        }
        var body = lines[..<end]
        let echo = body.lastIndex { $0.first == prompt }
        if let echo {
            // The echoed request can occupy several rows. Codex may pin it
            // above the answer again as the first lines scroll away.
            let gap = body[echo...].firstIndex(of: "") ?? end
            body = body[gap...]
        }
        var content = body.filter { !$0.isEmpty }
        if agent == .claude {
            if let last = content.last, last.contains("/effort") || last.contains(" · resets ") { content.removeLast() }
            if let first = content.last?.first, "✢✳✶✻✽·".contains(first) { content.removeLast() }
        }
        if echo != nil, agent != .codex { content.insert(String(prompt), at: 0) }
        return content
    }
}
