import Foundation
import NiruxCore

enum GrokCLI {
    private static let utilities: Set<String> = [
        "agent", "clone", "completions", "dashboard", "doctor", "du", "disk-usage", "export", "help", "import",
        "inspect", "leader", "login", "logout", "mcp", "memory", "models", "list-models", "plugin", "sessions",
        "setup", "trace", "update", "usage", "v", "version", "worker", "worktree", "wrap"
    ]

    private static let valueOptions: Set<String> = [
        "--add-dir", "--agent", "--agents", "--allow", "--allowed-tools", "--allowedTools", "--cwd", "--debug-file",
        "--deny", "--disallowedTools", "--disallowed-tools", "--effort", "--json-schema", "--leader-socket",
        "-m", "--model", "--max-turns", "--output-format", "--permission-mode", "--reasoning-effort", "--rules",
        "--append-system-prompt", "-r", "--resume", "-s", "--session-id", "--sandbox", "--system-prompt-file",
        "--system-prompt-override", "--system-prompt", "--tools", "-w", "--worktree", "--ref", "--worktree-ref"
    ]

    static func isUtility(_ arguments: [String]) -> Bool {
        var args = arguments.dropFirst()
        while let arg = args.popFirst(), arg != "--" {
            if !arg.hasPrefix("-") { return utilities.contains(arg) }
            let flag = String(arg.prefix { $0 != "=" })
            if arg.hasPrefix("-p") || ["-h", "--help", "-v", "--version", "--single", "--print", "--prompt-file", "--prompt-json"].contains(flag) {
                return true
            }
            if valueOptions.contains(arg), args.first?.hasPrefix("-") == false { _ = args.popFirst() }
        }
        return false
    }

    static func models(_ output: String) -> [AgentModels.Choice] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, fields[0] == "*" || fields[0] == "-" else { return nil }
            let slug = String(fields[1])
            return AgentModels.Choice(slug: slug, label: slug)
        }
    }

    static func sessionIDs(of foreground: ForegroundProcess) -> [String] {
        guard foreground.interactiveAgent == .grok else { return [] }
        let environment = ProcessSnapshot.environment(of: foreground.instance.pid)
        let directory = environment["GROK_HOME"] ?? ((environment["HOME"] ?? NSHomeDirectory()) + "/.grok")
        let file = URL(fileURLWithPath: directory).appendingPathComponent("active_sessions.json")
        guard let data = RegularFileRead.read(file, maxBytes: 1 << 20).contents else { return [] }
        return sessionIDs(in: data, process: foreground.instance)
    }

    /// A Grok TUI can hold multiple tabs. Each holds its session, but only a single tab can be restored unambiguously.
    static func sessionIDs(in data: Data, process: ProcessInstance) -> [String] {
        struct Entry: Decodable {
            let pid: pid_t
            let sessionId: String
            let openedAt: String
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let entries = try? decoder.decode([Entry].self, from: data) else { return [] }
        return entries.compactMap { entry in
            guard entry.pid == process.pid, UUID(uuidString: entry.sessionId) != nil else { return nil }
            let opened = (try? Date(entry.openedAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
                ?? (try? Date(entry.openedAt, strategy: .iso8601))
            guard let opened, opened.timeIntervalSince1970 >= process.startedAt else { return nil }
            return entry.sessionId.lowercased()
        }
    }
}
