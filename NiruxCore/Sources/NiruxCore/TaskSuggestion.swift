import Foundation

/// A task the ⌘N sheet proposes for a repository: its chip, and the
/// description a click fills in.
public struct TaskSuggestion: Equatable, Sendable {
    public let title: String
    public let description: String

    public init(title: String, description: String) {
        self.title = title
        self.description = description
    }

    /// Always offered first; its agent only reads.
    public static let explainProject = TaskSuggestion(
        title: "Explain this project",
        description: "Explain this project\n\nWhat it does, how it is organized, how to build, run and test it, "
            + "and where a newcomer should start. Only read: change no file."
    )

    /// "Explain this project", then up to two from the repository: its open
    /// issues first.
    public static func offered(issues: [TaskSuggestion], todos: [TaskSuggestion]) -> [TaskSuggestion] {
        [explainProject] + (issues + todos).prefix(2)
    }

    /// The issues of `gh issue list --json number,title`'s output.
    public static func issues(json: Data) -> [TaskSuggestion] {
        struct Issue: Decodable {
            let number: Int
            let title: String
        }
        let issues = (try? JSONDecoder().decode([Issue].self, from: json)) ?? []
        return issues.compactMap { issue in
            guard let title = AgentText.clean(issue.title, maxLength: 120) else { return nil }
            return TaskSuggestion(
                title: "#\(issue.number) \(title)",
                description: "\(title) (#\(issue.number))\n\nResolve GitHub issue #\(issue.number): `gh issue view \(issue.number)` shows it."
            )
        }
    }

    /// A FIXME or TODO that a colon or an owner's parenthesis follows: a
    /// comment, not the word in a sentence. Extended syntax, for git grep -E
    /// and Foundation alike.
    public static let todoPattern = #"(FIXME|TODO)(:|\()"#

    /// The FIXMEs, then the TODOs, of `git grep -n -E todoPattern`'s output,
    /// each text once. Vendored folders and minified lines aren't the
    /// project's own.
    public static func todos(gitGrep output: String) -> [TaskSuggestion] {
        var fixmes: [TaskSuggestion] = []
        var todos: [TaskSuggestion] = []
        var seen: Set<String> = []
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, let number = Int(parts[1]), parts[2].count <= 300 else { continue }
            let path = String(parts[0])
            guard !path.contains(".min."), !path.split(separator: "/").contains(where: { vendored.contains(String($0)) }),
                  let (kind, text) = marker(in: String(parts[2])), seen.insert(text).inserted
            else { continue }
            let suggestion = TaskSuggestion(
                title: "\(kind): \(text)", description: "\(text)\n\nResolve the \(kind) at \(path):\(number), then remove its comment."
            )
            if kind == "FIXME" { fixmes.append(suggestion) } else { todos.append(suggestion) }
        }
        return fixmes + todos
    }

    private static let vendored: Set<String> = ["vendor", "vendors", "node_modules", "third_party", "Pods", "Carthage"]

    /// The marker of `line`'s comment and the words after it:
    /// "/* TODO(ana): Cache it */" gives ("TODO", "Cache it").
    private static func marker(in line: String) -> (kind: String, text: String)? {
        guard let range = line.range(of: todoPattern, options: .regularExpression) else { return nil }
        let kind = String(line[range].dropLast())
        var rest = line[range.upperBound...]
        if line[range].hasSuffix("(") {
            guard let close = rest.firstIndex(of: ")") else { return nil }
            rest = rest[rest.index(after: close)...].drop { $0 == ":" }
        }
        var text = rest.trimmingCharacters(in: .whitespaces)
        for closer in ["*/", "-->"] where text.hasSuffix(closer) {
            text = String(text.dropLast(closer.count))
        }
        return AgentText.clean(text, maxLength: 120).map { (kind, $0) }
    }
}
