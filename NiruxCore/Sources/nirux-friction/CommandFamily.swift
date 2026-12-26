import Foundation

/// Names what a command is for, so the day's many spellings of one thing add up.
enum CommandFamily {
    /// The first of these a command matches names it. Each pattern reads the tool's name, a space, then its command.
    private static let slow: [(name: String, pattern: String)] = [
        ("CI wait", #"__ci_status|\bgh (pr checks|run (watch|view|list|rerun))|\bgh pr view .*statusCheckRollup"#),
        ("tests", #"scripts/(test-|run-tests|canary)|\bswift test\b|\bxctest\b|\bnode --test\b|\b(pnpm|npm) .*\b(test|check)\b|unittest|pytest"#),
        ("build", #"\bswift build\b|\bxcodebuild\b|scripts/(bundle|build-|check-core-boundary)|\bdocker build\b|\b(pnpm|npm) (run )?build\b"#),
        ("review or sub-agent", #"^(Skill|Agent) "#),
        ("sleep", #"\bsleep [0-9]"#)
    ]
    private static let reading = #"^(Read|Grep|Glob) |^Bash (.*[;&(] *)?(cat|sed -n|head|tail|grep|rg|git( -C \S+)? (diff|show|log|grep)) "#

    /// The slow families of its commands, together: a script's time can't be split between them.
    static func slowName(_ run: AgentDay.Run) -> String? {
        let found = slow.map(\.name).filter { name in run.commands.contains { slowFamily($0) == name } }
        return found.isEmpty ? nil : found.joined(separator: " + ")
    }

    static func name(_ run: AgentDay.Run) -> String {
        if let slow = slowName(run) { return slow }
        if run.commands.contains(where: { matches($0, reading) }) { return "reading files" }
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

    static func asks(_ command: AgentDay.Command) -> Bool {
        command.tool == "AskUserQuestion" || command.text.contains(/--mission['"]? ask\b/)
    }

    private static func slowFamily(_ command: AgentDay.Command) -> String? {
        slow.first { matches(command, $0.pattern) }?.name
    }

    private static func matches(_ command: AgentDay.Command, _ pattern: String) -> Bool {
        "\(command.tool) \(command.text)".range(of: pattern, options: .regularExpression) != nil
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
