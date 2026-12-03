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

    /// The `git grep` that finds FIXMEs and TODOs (`todos(gitGrep:)` reads
    /// its output): each comment marker that starts its line or follows a
    /// blank, with up to 160 bytes after it, at most three a file, outside
    /// vendored and minified files.
    public static let gitGrepArguments = [
        "grep", "-z", "-n", "-I", "-o", "--no-color", "-m", "3", "-E", "(^|[[:blank:]])" + commentMarker + ".{0,160}", "--", ".",
    ] + ["vendor", "vendors", "node_modules", "third_party", "Pods", "Carthage"].map { ":(exclude,glob)**/\($0)/**" }
        + [":(exclude,glob)**/*.min.*"]

    /// The FIXMEs, then the TODOs, of `gitGrepArguments`'s output, each
    /// text once. A last line without its newline is one a stopped grep cut.
    public static func todos(gitGrep output: String) -> [TaskSuggestion] {
        var fixmes: [TaskSuggestion] = []
        var todos: [TaskSuggestion] = []
        var seen: Set<String> = []
        for record in output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).dropLast() {
            let fields = record.split(separator: "\0", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3, let number = Int(fields[1]),
                  let (kind, text) = marker(in: String(fields[2])), seen.insert(text).inserted
            else { continue }
            let suggestion = TaskSuggestion(
                title: "\(kind): \(text)", description: "\(text)\n\nResolve the \(kind) at \(fields[0]):\(number), then remove its comment."
            )
            if kind == "FIXME" { fixmes.append(suggestion) } else { todos.append(suggestion) }
        }
        return fixmes + todos
    }

    /// A comment that opens on FIXME or TODO, then a colon or an owner's
    /// parenthesis: not the word in a sentence.
    private static let commentMarker = #"(//|#|/\*|\*|<!--|--)[[:blank:]]*(FIXME|TODO)(:|\()"#

    /// The marker of `line`'s comment and the words after it:
    /// " /* TODO(ana): Cache it */" gives ("TODO", "Cache it"). None inside
    /// a string: an odd number of quotes or backticks after it, its end.
    private static func marker(in line: String) -> (kind: String, text: String)? {
        guard let range = line.range(of: commentMarker, options: .regularExpression),
              line[range.upperBound...].filter({ $0 == "\"" || $0 == "`" }).count.isMultiple(of: 2)
        else { return nil }
        let kind = line[range].contains("FIXME") ? "FIXME" : "TODO"
        var rest = line[range.upperBound...]
        if line[range].hasSuffix("(") {
            guard let close = rest.firstIndex(of: ")") else { return nil }
            rest = rest[rest.index(after: close)...].drop { $0 == ":" }
        }
        // U+FFFD: a character the grep's 160 bytes cut in half.
        var text = rest.trimmingCharacters(in: CharacterSet(charactersIn: " \t\u{FFFD}"))
        for closer in ["*/", "-->"] where text.hasSuffix(closer) {
            text = String(text.dropLast(closer.count))
        }
        return AgentText.clean(text, maxLength: 120).map { (kind, $0) }
    }
}
