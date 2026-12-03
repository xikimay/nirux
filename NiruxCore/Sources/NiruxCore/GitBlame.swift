import Foundation

/// A file's lines as `git blame --porcelain` gives them.
public enum GitBlame {
    public struct Line: Equatable, Sendable {
        /// 1-based, in the file as blamed.
        public let number: Int
        public let commit: String
        /// The file's path from the repository's top in that commit: a line
        /// from before a rename has the old one.
        public let path: String
        /// When the change was written, and when its commit was made (an
        /// amend or a rebase makes it later); nil for a line not committed yet.
        public let authored: Date?
        public let committed: Date?
        /// A squash merge's pull request, from its subject's "(#123)".
        public let pullRequest: Int?
        /// Without the carriage return of a CRLF file.
        public let text: String

        public init(number: Int, commit: String, path: String, authored: Date?, committed: Date?, pullRequest: Int?, text: String) {
            self.number = number
            self.commit = commit
            self.path = path
            self.authored = authored
            self.committed = committed
            self.pullRequest = pullRequest
            self.text = text
        }
    }

    private struct Commit {
        var path = ""
        var authored: Date?
        var committed: Date?
        var pullRequest: Int?
    }

    public static func parse(porcelain: String) -> [Line] {
        var lines: [Line] = []
        var commits: [String: Commit] = [:]
        var current: (commit: String, number: Int)?
        // Foundation's split: a Character split would take "\r\n" whole.
        for row in porcelain.components(separatedBy: "\n") {
            if row.hasPrefix("\t") {
                if let current, let commit = commits[current.commit] {
                    let isCommitted = current.commit.contains { $0 != "0" }
                    let text = row.dropFirst()
                    lines.append(Line(
                        number: current.number, commit: current.commit, path: commit.path,
                        authored: isCommitted ? commit.authored : nil, committed: isCommitted ? commit.committed : nil,
                        pullRequest: commit.pullRequest, text: String(text.hasSuffix("\r") ? text.dropLast() : text)
                    ))
                }
                current = nil
                continue
            }
            let fields = row.split(separator: " ", maxSplits: 1)
            guard let key = fields.first else { continue }
            let value = fields.count > 1 ? String(fields[1]) : ""
            if current == nil {
                let header = value.split(separator: " ")
                if key.count == 40 || key.count == 64, key.allSatisfy(\.isHexDigit), header.count >= 2, let number = Int(header[1]) {
                    current = (String(key), number)
                    if commits[String(key)] == nil { commits[String(key)] = Commit() }
                }
                continue
            }
            guard let commit = current?.commit else { continue }
            switch key {
            case "author-time": commits[commit]?.authored = TimeInterval(value).map(Date.init(timeIntervalSince1970:))
            case "committer-time": commits[commit]?.committed = TimeInterval(value).map(Date.init(timeIntervalSince1970:))
            case "summary": commits[commit]?.pullRequest = squashedPullRequest(value)
            case "filename": commits[commit]?.path = unquoted(value)
            default: break
            }
        }
        return lines
    }

    /// A file git doesn't track: its lines as blame gives a line not
    /// committed yet.
    public static func notCommitted(_ text: String, path: String) -> [Line] {
        text.components(separatedBy: "\n").enumerated().map { index, row in
            Line(
                number: index + 1, commit: String(repeating: "0", count: 40), path: path, authored: nil, committed: nil,
                pullRequest: nil, text: row.hasSuffix("\r") ? String(row.dropLast()) : row
            )
        }
    }

    /// A path git still quotes with `core.quotePath` off (a tab, a quote, a
    /// backslash), as C does: `"a\tb.swift"`.
    public static func unquoted(_ path: String) -> String {
        guard path.count >= 2, path.hasPrefix("\""), path.hasSuffix("\"") else { return path }
        let escapes: [UInt8: UInt8] = [
            UInt8(ascii: "a"): 7, UInt8(ascii: "b"): 8, UInt8(ascii: "f"): 12, UInt8(ascii: "n"): 10,
            UInt8(ascii: "r"): 13, UInt8(ascii: "t"): 9, UInt8(ascii: "v"): 11
        ]
        let quoted = Array(path.utf8.dropFirst().dropLast())
        var bytes: [UInt8] = []
        var index = 0
        while index < quoted.count {
            let byte = quoted[index]
            index += 1
            guard byte == UInt8(ascii: "\\"), index < quoted.count else {
                bytes.append(byte)
                continue
            }
            let next = quoted[index]
            let octal = quoted[index...].prefix(3)
            if octal.count == 3, octal.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "7")).contains($0) }) {
                bytes.append(octal.reduce(0) { $0 &* 8 &+ ($1 - UInt8(ascii: "0")) })
                index += 3
            } else {
                bytes.append(escapes[next] ?? next)
                index += 1
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func squashedPullRequest(_ subject: String) -> Int? {
        guard subject.hasSuffix(")"), let open = subject.range(of: "(#", options: .backwards) else { return nil }
        return Int(subject[open.upperBound..<subject.index(before: subject.endIndex)])
    }
}
