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
    /// `holding`: files it keeps open, as Codex does its threads' rollouts.
    func launch(in column: ColumnState, as agent: CodingAgent = .claude, arguments: [String] = [], holding files: [URL] = []) {
        let hold = files.enumerated().map { "exec \(7 + $0.offset)<'\($0.element.path)'; " }.joined()
        column.launch("(\(hold)\(command(named: agent.rawValue, arguments: arguments)))", agent: agent)
    }

    private static let lineModeOff = "set +m; stty -icanon min 1 time 0; "

    /// What it was sent so far, without a paste still waiting for its Enter.
    var input: String {
        let typed = typed
        guard let paste = typed.range(of: "\u{1B}[200~", options: .backwards) else { return typed }
        let end = typed.range(of: "\u{1B}[201~", options: .backwards)?.upperBound ?? paste.lowerBound
        return end > paste.lowerBound && end < typed.endIndex ? typed : String(typed[..<paste.lowerBound])
    }

    /// All that was typed into it.
    var typed: String {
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

/// An agent that prints each text it is given, in order, and keeps what it is sent.
final class AgentPrinter: @unchecked Sendable {
    static func status(_ payload: String) -> String { AgentProgramStatus.prefix + payload + "\u{07}" }

    let folder: URL
    /// Its texts' files, numbered: each goes once printed.
    private var last = 0
    init(folder: URL) { self.folder = folder }

    var received: String { (try? String(contentsOf: folder.appending(path: "received"), encoding: .utf8)) ?? "" }

    /// Its `first` text printed by `/bin/cat`, before it starts, if `afterCat`.
    func command(named name: String, arguments: String = "", printing first: String = "", afterCat: Bool = false) throws -> String {
        let text = folder.appending(path: afterCat ? "shown" : "0")
        try Data(first.utf8).write(to: text)
        let program = folder.appending(path: "printer.pl")
        try Data(#"""
            STDOUT->autoflush(1);
            open(my $log, ">", "$ARGV[0]/received") or die $!;
            $log->autoflush(1);
            my ($next, $input, $typed) = (0, "", "");
            sub show { open(my $text, "<", "$ARGV[0]/$_[0]") or return 0; local $/; print scalar <$text>; unlink "$ARGV[0]/$_[0]"; }
            vec($input, fileno(STDIN), 1) = 1;
            while (1) {
                $next++ if show($next);
                if (-e "$ARGV[0]/deaf") { select(undef, undef, undef, 0.01); next; }
                if (select(my $ready = $input, undef, undef, 0.01) > 0) {
                    sysread(STDIN, my $keys, 256) or last;
                    print $log $keys;
                    $typed .= $keys;
                    show("pasted") if $typed =~ /\e\[201~/;
                    if ($typed =~ /\e\[201~[^\r\n]*[\r\n]/) { show("sent"); $typed = ""; }
                }
            }
            """#.utf8).write(to: program)
        let cat = afterCat ? "/bin/cat \(text.path.shellQuoted); " : ""
        return "set +m; stty -icanon -echo min 1 time 0; \(cat)"
            + "exec -a \(name) /usr/bin/perl \(program.path.shellQuoted) \(folder.path.shellQuoted) \(arguments)"
    }

    func say(_ text: String) throws {
        last += 1
        try put(text, at: String(last))
    }

    var hasSaidAll: Bool { !FileManager.default.fileExists(atPath: folder.appending(path: String(last)).path) }

    func readsInput(_ reads: Bool) {
        let deaf = folder.appending(path: "deaf").path
        if reads { try? FileManager.default.removeItem(atPath: deaf) } else { FileManager.default.createFile(atPath: deaf, contents: nil) }
    }

    /// Until it printed its answer to a paste.
    var awaitsPaste: Bool { FileManager.default.fileExists(atPath: folder.appending(path: "pasted").path) }

    /// What it prints once a paste reaches it, and once the Enter after it does.
    func answer(paste: String? = nil, enter: String? = nil) throws {
        if let paste { try put(paste, at: "pasted") }
        if let enter { try put(enter, at: "sent") }
    }

    private func put(_ text: String, at name: String) throws {
        try Data(text.utf8).write(to: folder.appending(path: name), options: .atomic)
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
        for arg do printf '%s\\0' "$arg"; done > \(received.path.shellQuoted)
        exec -a grok /bin/cat > /dev/null
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    }
}
