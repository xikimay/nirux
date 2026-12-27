import Foundation

/// Names what a command is for, so the day's many spellings of one thing add up.
enum CommandFamily {
    /// Where a command starts in a shell line: not a file's name or a searched word.
    private static let start = #"(?:^|[;&|(\n]|\b(?:if|while|until|do|then|else|time|exec|env|timeout \S+)\s|\b(?:zsh|bash|sh)(?:\s+-\w+|\s+pipefail)*\s+['"])\s*(?:\w+=(?:'[^']*'|"[^"]*"|[^\s;'"])*\s+)*"#
    /// The first of these a shell command matches names it.
    private static let slow: [(name: String, pattern: String)] = [
        ("CI wait", #"gh (?:pr checks|run (?:watch|view|list|rerun))\b|gh pr view [^;&|]*statusCheckRollup|\S*scripts/watch-ci-failure"#),
        ("tests", #"\S*scripts/(?:test-|run-tests|canary)|swift test\b|xcrun xctest\b|node [^;&|]*--test\b|(?:pnpm|npm) [^;&|]*\b(?:test|check)\b|\S*python3? [^;&|]*(?:unittest|pytest)|pytest\b"#),
        ("build", #"swift build\b|xcodebuild\b|\S*scripts/(?:bundle|build-|check-core-boundary)|docker build\b|(?:pnpm|npm) [^;&|]*\bbuild\b"#),
        ("sleep", #"sleep [0-9]"#)
    ]
    private static let slowTools = [
        "mcp__nirux__ci_status": "CI wait", "Skill": "review or sub-agent", "Agent": "review or sub-agent",
        "WebSearch": "web", "WebFetch": "web", "web.search": "web"
    ]
    private static let families = ["CI wait", "tests", "build", "review or sub-agent", "web", "sleep"]
    private static let readingTools: Set = ["Read", "Grep", "Glob"]
    private static let reading = #"(?:cat|sed -n|head|tail|grep|rg|git(?: -C \S+)? (?:diff|show|log|grep)) "#

    /// The slow families of its commands, together: a script's time can't be split between them.
    static func slowName(_ run: AgentDay.Run) -> String? {
        let found = Set(run.commands.compactMap(slowFamily))
        return found.isEmpty ? nil : families.filter(found.contains).joined(separator: " + ")
    }

    static func name(_ run: AgentDay.Run) -> String {
        if let slow = slowName(run) { return slow }
        if run.commands.contains(where: { readingTools.contains($0.tool) || runs(reading, in: $0) }) { return "reading files" }
        return (run.commands.first { $0.tool == "Bash" } ?? run.commands.first).map(program) ?? "script"
    }

    /// The runs of each slow command, the very same text each time.
    static func slowCommands(_ runs: [AgentDay.Run]) -> [(name: String, runs: [AgentDay.Run])] {
        var found: [String: [AgentDay.Run]] = [:]
        for run in runs {
            for text in Set(run.commands.filter { slowFamily($0) != nil && !$0.text.isEmpty }.map(\.text)) {
                found[text, default: []].append(run)
            }
        }
        return found.map { (short(bare($0.key)), $0.value) }
    }

    /// One name per kind of failure: a command's exit code, or an error's first line without the paths and numbers that change.
    static func failure(_ command: AgentDay.Command?, orElse text: String) -> String {
        let text = command?.failure ?? text
        let line = text.prefixMatch(of: /Exit code \d+/).map { String($0.output) }
            ?? short(String(text.prefix { !$0.isNewline }).replacing(/~?(\/[^\s\/:'"]+)+/, with: "…").replacing(/\d{3,}/, with: "N"))
        return command.map { "\(program($0)): \(line)" } ?? line
    }

    /// The command whose failure ended its script, when one did: a script goes on past the failures it expects.
    static func culprit(_ run: AgentDay.Run) -> Int? {
        guard let error = run.failure else { return nil }
        return run.commands.lastIndex { command in
            guard let line = command.failure?.prefix(while: { !$0.isNewline }), !line.isEmpty else { return false }
            return error.localizedCaseInsensitiveContains(line)
        }
    }

    /// Whether it held a question to the user until they answered.
    static func asksUser(_ run: AgentDay.Run) -> Bool { run.commands.contains { $0.tool == "AskUserQuestion" } }

    /// Its question to the parent agent, as typed.
    static func question(_ run: AgentDay.Run) -> String? { run.commands.first { $0.failure == nil && $0.text.contains(/--mission['"]? ask\b/) }?.text }

    private static func slowFamily(_ command: AgentDay.Command) -> String? {
        slowTools[command.tool] ?? slow.first { runs($0.pattern, in: command) }?.name
    }

    private static func runs(_ pattern: String, in command: AgentDay.Command) -> Bool {
        command.tool == "Bash" && command.text.range(of: start + "(?:\(pattern))", options: .regularExpression) != nil
    }

    private static func program(_ command: AgentDay.Command) -> String {
        guard command.tool == "Bash" else { return command.tool }
        return bare(command.text).trimmingPrefix("(").prefix { !$0.isWhitespace && $0 != ";" }.split(separator: "/").last.map(String.init) ?? "shell"
    }

    /// `git log` for `cd "…" && export A=b; GIT_DIR=c git log`.
    private static func bare(_ command: String) -> String {
        let value = #"('[^']*'|"[^"]*"|[^\s;'"])*"#
        let lead = #"^\s*((cd\s+\#(value)|(export\s+)?\w+=\#(value))\s*(&&|;|\s)\s*)+"#
        return command.replacingOccurrences(of: lead, with: "", options: .regularExpression)
    }

    private static func short(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > 90 ? line.prefix(90) + "…" : line
    }
}
