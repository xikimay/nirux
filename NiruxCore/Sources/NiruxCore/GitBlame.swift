import Foundation

/// A file's lines as `git blame --porcelain` gives them.
public enum GitBlame {
    public struct Line: Equatable, Sendable {
        /// 1-based, in the file as blamed.
        public let number: Int
        public let commit: String
        /// The commit's author time; nil for a line not committed yet.
        public let time: Date?
        /// A squash merge's pull request, from its subject's "(#123)".
        public let pullRequest: Int?
        public let text: String

        public init(number: Int, commit: String, time: Date?, pullRequest: Int?, text: String) {
            self.number = number
            self.commit = commit
            self.time = time
            self.pullRequest = pullRequest
            self.text = text
        }
    }

    public static func parse(porcelain: String) -> [Line] {
        var lines: [Line] = []
        var times: [String: Date] = [:]
        var pullRequests: [String: Int] = [:]
        var current: (commit: String, number: Int)?
        for row in porcelain.split(separator: "\n", omittingEmptySubsequences: false) {
            if row.hasPrefix("\t") {
                if let current {
                    let committed = current.commit.contains { $0 != "0" }
                    lines.append(Line(
                        number: current.number, commit: current.commit, time: committed ? times[current.commit] : nil,
                        pullRequest: pullRequests[current.commit], text: String(row.dropFirst())
                    ))
                }
                current = nil
                continue
            }
            let fields = row.split(separator: " ", maxSplits: 3)
            if current == nil, fields.count >= 3, fields[0].count == 40, fields[0].allSatisfy(\.isHexDigit), let number = Int(fields[2]) {
                current = (String(fields[0]), number)
            } else if let current, fields.first == "author-time", fields.count > 1, let seconds = TimeInterval(fields[1]) {
                times[current.commit] = Date(timeIntervalSince1970: seconds)
            } else if let current, row.hasPrefix("summary "), let number = squashedPullRequest(String(row.dropFirst("summary ".count))) {
                pullRequests[current.commit] = number
            }
        }
        return lines
    }

    static func squashedPullRequest(_ subject: String) -> Int? {
        guard subject.hasSuffix(")"), let open = subject.range(of: "(#", options: .backwards) else { return nil }
        return Int(subject[open.upperBound..<subject.index(before: subject.endIndex)])
    }
}
