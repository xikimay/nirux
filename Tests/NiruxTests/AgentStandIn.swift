import Foundation
@testable import Nirux

/// A `cat` under an agent's name, for tests that type into a real terminal:
/// what it is sent goes to a file the test reads, byte by byte. The
/// terminal's line mode is off: left on, text typed without Return would
/// never get there, nor anything of a line over 1,024 bytes. Its `stty`
/// runs in the shell's process group (`set +m`): in front, the shell, then
/// the stand-in, as for an agent, which sets the mode itself; never a
/// program that has just turned line mode off, whose Ctrl+L (the heavy
/// redraw's) the stand-in would read.
struct AgentStandIn {
    let received = FileManager.default.temporaryDirectory
        .appendingPathComponent("nirux-agent-stand-in-\(UUID().uuidString).txt")
    private let held = FileManager.default.temporaryDirectory
        .appendingPathComponent("nirux-agent-stand-in-\(UUID().uuidString).held")

    /// The shell command that becomes it. `holdable`: it takes 128 bytes at
    /// a time; after `hold()`, one more read, then none until `release()`
    /// (or `remove()`, or its end), as an agent busy drawing. `launchPrompt` (no single quote in it): its last argument,
    /// as an agent launched with a prompt has.
    /// `arguments` (no single quote in them) come before it.
    func command(named name: String = "claude", holdable: Bool = false, arguments: [String] = [], launchPrompt: String? = nil) -> String {
        guard holdable || launchPrompt != nil || !arguments.isEmpty else {
            return Self.lineModeOff + "exec -a \(name) /bin/cat > '\(received.path)'"
        }
        let wait = holdable ? #" select(undef, undef, undef, 0.02) while -e "\#(held.path)";"# : ""
        let reader = #"open(my $o, ">", $ARGV[0]); $o->autoflush(1); "#
            + #"while (sysread(STDIN, my $b, 128)) { print $o $b;"# + wait + " }"
        let prompt = (arguments + (launchPrompt.map { [$0] } ?? [])).map { " '\($0)'" }.joined()
        return Self.lineModeOff + "exec -a \(name) /usr/bin/perl -e '\(reader)' '\(received.path)'\(prompt)"
    }

    @MainActor
    /// `holding`: a file it keeps open, as Codex does its thread's rollout.
    func launch(in column: ColumnState, as agent: CodingAgent = .claude, arguments: [String] = [], holding file: URL? = nil) {
        let hold = file.map { "exec 7<'\($0.path)'; " } ?? ""
        column.launch("(\(hold)\(command(named: agent.rawValue, arguments: arguments)))", agent: agent)
    }

    private static let lineModeOff = "set +m; stty -icanon min 1 time 0; "

    /// What it was sent so far.
    var input: String {
        (try? String(contentsOf: received, encoding: .utf8)) ?? ""
    }

    /// What is sent meanwhile, past its next read, waits in the terminal's
    /// input queue.
    func hold() {
        FileManager.default.createFile(atPath: held.path, contents: nil)
    }

    func release() {
        try? FileManager.default.removeItem(at: held)
    }

    func remove() {
        try? FileManager.default.removeItem(at: received)
        release()
    }
}

struct GrokStandIn {
    let home: URL

    init(in root: String) {
        home = URL(fileURLWithPath: root).appendingPathComponent("worker's home")
    }

    var environment: [SpaceDefaults.EnvironmentVariable] {
        [.init(name: "HOME", value: home.path), .init(name: "PATH", value: "/usr/bin:/bin")]
    }

    private var received: URL { home.appendingPathComponent("arguments") }
    func arguments() throws -> [String] {
        try Data(contentsOf: received).split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    @MainActor func install() throws {
        let bin = home.appendingPathComponent(".grok/bin")
        let executable = bin.appendingPathComponent("grok")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let script = """
        #!/bin/zsh
        for arg do printf '%s\\0' "$arg"; done > \(NiruxShellView.shellQuotedArgument(received.path))
        exec -a grok /bin/cat > /dev/null
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    }
}
