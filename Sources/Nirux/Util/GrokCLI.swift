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
        var args = arguments.dropFirst().makeIterator()
        while let arg = args.next(), arg != "--" {
            let flag = String(arg.prefix { $0 != "=" })
            if ["-h", "--help", "-v", "--version", "-p", "--single", "--print", "--prompt-file", "--prompt-json"].contains(flag) { return true }
            if valueOptions.contains(arg) { _ = args.next() }
            if !arg.hasPrefix("-") { return utilities.contains(arg) }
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

    static func sessionID(of foreground: ForegroundProcess) -> String? {
        guard foreground.interactiveAgent == .grok else { return nil }
        let environment = ProcessSnapshot.environment(of: foreground.instance.pid)
        let directory = environment["GROK_HOME"] ?? ((environment["HOME"] ?? NSHomeDirectory()) + "/.grok")
        let file = URL(fileURLWithPath: directory).appendingPathComponent("active_sessions.json")
        guard let data = RegularFileRead.read(file, maxBytes: 1 << 20).contents else { return nil }
        return sessionID(in: data, process: foreground.instance)
    }

    /// One TUI can hold several sessions. Only a unique registration made during this process's lifetime proves its identity.
    static func sessionID(in data: Data, process: ProcessInstance) -> String? {
        struct Entry: Decodable {
            let pid: pid_t
            let session_id: String
            let opened_at: String
        }
        guard let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return nil }
        let live = entries.filter { entry in
            guard entry.pid == process.pid else { return false }
            let opened = (try? Date(entry.opened_at, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
                ?? (try? Date(entry.opened_at, strategy: .iso8601))
            return opened.map { $0.timeIntervalSince1970 >= process.startedAt } ?? false
        }
        guard live.count == 1, let id = live.first?.session_id, UUID(uuidString: id) != nil else { return nil }
        return id.lowercased()
    }
}
