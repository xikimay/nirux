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
        let isCommitted: Bool
        var path = ""
        var authored: Date?
        var committed: Date?
        var pullRequest: Int?
    }

    private static let zeroCommit = String(repeating: "0", count: 40)

    public static func parse(porcelain: String) -> [Line] {
        var copy = porcelain
        return copy.withUTF8 { buf in
            guard let base = buf.baseAddress, !buf.isEmpty else { return [] }
            let count = buf.count
            var lines: [Line] = []
            lines.reserveCapacity(count / 120)
            var commits: [String: Commit] = [:]
            var currentCommit: String?
            var currentNumber = 0
            var pos = 0

            while pos <= count {
                let end: Int
                if pos < count, let nl = memchr(base + pos, 0x0A, count - pos) {
                    end = base.distance(to: nl.assumingMemoryBound(to: UInt8.self))
                } else {
                    end = count
                }
                let rowLen = end - pos
                if rowLen > 0 && buf[pos] == 0x09 {
                    if let sha = currentCommit, let commit = commits[sha] {
                        let textStart = pos + 1
                        let textEnd = (end > textStart && buf[end - 1] == 0x0D) ? end - 1 : end
                        let text = String(decoding: UnsafeBufferPointer(start: base + textStart, count: textEnd - textStart), as: UTF8.self)
                        lines.append(Line(
                            number: currentNumber, commit: sha, path: commit.path,
                            authored: commit.isCommitted ? commit.authored : nil,
                            committed: commit.isCommitted ? commit.committed : nil,
                            pullRequest: commit.pullRequest, text: text
                        ))
                    }
                    currentCommit = nil
                } else if rowLen > 0 {
                    let spaceIdx: Int?
                    if let sp = memchr(base + pos, 0x20, rowLen) {
                        spaceIdx = base.distance(to: sp.assumingMemoryBound(to: UInt8.self))
                    } else {
                        spaceIdx = nil
                    }
                    let keyEnd = spaceIdx ?? end
                    let keyLen = keyEnd - pos
                    let valStart = spaceIdx.map { $0 + 1 } ?? end
                    let valLen = end - valStart

                    if currentCommit == nil {
                        if (keyLen == 40 || keyLen == 64), isAllHex(base + pos, count: keyLen),
                           let number = secondInt(base + valStart, count: valLen) {
                            let sha = String(decoding: UnsafeBufferPointer(start: base + pos, count: keyLen), as: UTF8.self)
                            currentCommit = sha
                            if commits[sha] == nil {
                                commits[sha] = Commit(isCommitted: hasNonZero(base + pos, count: keyLen))
                            }
                            currentNumber = number
                        }
                    } else if let sha = currentCommit {
                        if keyLen == 11 && memcmp(base + pos, "author-time", 11) == 0 {
                            if let secs = parseTimeInterval(base + valStart, count: valLen) {
                                commits[sha]?.authored = Date(timeIntervalSince1970: secs)
                            }
                        } else if keyLen == 14 && memcmp(base + pos, "committer-time", 14) == 0 {
                            if let secs = parseTimeInterval(base + valStart, count: valLen) {
                                commits[sha]?.committed = Date(timeIntervalSince1970: secs)
                            }
                        } else if keyLen == 7 && memcmp(base + pos, "summary", 7) == 0 {
                            let value = String(decoding: UnsafeBufferPointer(start: base + valStart, count: valLen), as: UTF8.self)
                            commits[sha]?.pullRequest = squashedPullRequest(value)
                        } else if keyLen == 8 && memcmp(base + pos, "filename", 8) == 0 {
                            let value = String(decoding: UnsafeBufferPointer(start: base + valStart, count: valLen), as: UTF8.self)
                            commits[sha]?.path = unquoted(value)
                        }
                    }
                }
                if end == count { break }
                pos = end + 1
            }
            return lines
        }
    }

    @inline(__always)
    private static func isAllHex(_ ptr: UnsafePointer<UInt8>, count: Int) -> Bool {
        for i in 0..<count {
            let b = ptr[i]
            let ok = (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66) || (b >= 0x41 && b <= 0x46)
            if !ok { return false }
        }
        return true
    }

    @inline(__always)
    private static func hasNonZero(_ ptr: UnsafePointer<UInt8>, count: Int) -> Bool {
        for i in 0..<count where ptr[i] != 0x30 { return true }
        return false
    }

    @inline(__always)
    private static func secondInt(_ ptr: UnsafePointer<UInt8>, count: Int) -> Int? {
        var i = 0
        while i < count && ptr[i] == 0x20 { i += 1 }
        while i < count && ptr[i] != 0x20 { i += 1 }
        while i < count && ptr[i] == 0x20 { i += 1 }
        guard i < count else { return nil }
        var sign = 1
        if ptr[i] == 0x2D { sign = -1; i += 1 }
        let start = i
        var val = 0
        while i < count && ptr[i] != 0x20 {
            let d = Int(ptr[i]) - 0x30
            guard d >= 0 && d <= 9 else { return nil }
            val = val * 10 + d
            i += 1
        }
        return i > start ? val * sign : nil
    }

    @inline(__always)
    private static func parseTimeInterval(_ ptr: UnsafePointer<UInt8>, count: Int) -> TimeInterval? {
        guard count > 0 else { return nil }
        var i = 0
        var sign = 1.0
        if ptr[0] == 0x2D { sign = -1.0; i = 1 }
        guard i < count else { return nil }
        var intVal: Int64 = 0
        while i < count {
            let b = ptr[i]
            if b >= 0x30 && b <= 0x39 {
                let (m, ov1) = intVal.multipliedReportingOverflow(by: 10)
                let (a, ov2) = m.addingReportingOverflow(Int64(b - 0x30))
                if ov1 || ov2 {
                    return TimeInterval(String(decoding: UnsafeBufferPointer(start: ptr, count: count), as: UTF8.self))
                }
                intVal = a
                i += 1
            } else {
                return TimeInterval(String(decoding: UnsafeBufferPointer(start: ptr, count: count), as: UTF8.self))
            }
        }
        return sign * Double(intVal)
    }

    /// A file git doesn't track: its lines as blame gives a line not
    /// committed yet.
    public static func notCommitted(_ text: String, path: String) -> [Line] {
        text.components(separatedBy: "\n").enumerated().map { index, row in
            Line(
                number: index + 1, commit: zeroCommit, path: path, authored: nil, committed: nil,
                pullRequest: nil, text: row.hasSuffix("\r") ? String(row.dropLast()) : row
            )
        }
    }

    private static let escapes: [UInt8: UInt8] = [
        UInt8(ascii: "a"): 7, UInt8(ascii: "b"): 8, UInt8(ascii: "f"): 12, UInt8(ascii: "n"): 10,
        UInt8(ascii: "r"): 13, UInt8(ascii: "t"): 9, UInt8(ascii: "v"): 11
    ]

    /// A path git still quotes with `core.quotePath` off (a tab, a quote, a
    /// backslash), as C does: `"a\tb.swift"`.
    public static func unquoted(_ path: String) -> String {
        guard path.utf8.count >= 2, path.utf8.first == 0x22, path.utf8.last == 0x22 else { return path }
        let quoted = Array(path.utf8.dropFirst().dropLast())
        var bytes: [UInt8] = []
        bytes.reserveCapacity(quoted.count)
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
                bytes.append(Self.escapes[next] ?? next)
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
