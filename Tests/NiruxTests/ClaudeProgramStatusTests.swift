import XCTest
@testable import Nirux

/// Nirux answers Claude Code's OSC 7501 query. What Claude Code 2.1.353 then
/// says of itself holds Enter back while it shows a dialog, and changes
/// nothing else: its hooks drive its status.
@MainActor
final class ClaudeProgramStatusTests: XCTestCase {
    /// An agent that prints each text it is given, and keeps what it is sent.
    private struct Printer {
        let folder: URL
        var received: String { (try? String(contentsOf: folder.appending(path: "received"), encoding: .utf8)) ?? "" }

        func command(named name: String, printing first: String = "") throws -> String {
            try Data(first.utf8).write(to: folder.appending(path: "0"))
            let program = folder.appending(path: "printer.pl")
            try Data(#"""
                STDOUT->autoflush(1);
                open(my $log, ">", "$ARGV[0]/received") or die $!;
                $log->autoflush(1);
                my ($next, $input) = (0, "");
                vec($input, fileno(STDIN), 1) = 1;
                while (1) {
                    if (open(my $text, "<", "$ARGV[0]/$next")) { local $/; print scalar <$text>; $next++; }
                    if (select(my $ready = $input, undef, undef, 0.01) > 0) { sysread(STDIN, my $keys, 256) or last; print $log $keys; }
                }
                """#.utf8).write(to: program)
            return "set +m; stty -icanon -echo min 1 time 0; exec -a \(name) /usr/bin/perl \(program.path.shellQuoted) \(folder.path.shellQuoted)"
        }

        func say(_ text: String, step: Int) throws {
            try Data(text.utf8).write(to: folder.appending(path: String(step)), options: .atomic)
        }
    }

    private static func said(_ payload: String) -> String { AgentProgramStatus.prefix + payload + "\u{07}" }

    private func start(
        _ name: String, printing text: String = "", in harness: UIFlowHarness
    ) throws -> (printer: Printer, column: ColumnState, pty: PtySession, front: ForegroundProcess) {
        let printer = Printer(folder: try temporaryFolder("nirux-program-status"))
        let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
        workspace.addColumn(command: try printer.command(named: name, printing: text), agentUUID: UUID().uuidString, cwd: harness.repo)
        let column = try XCTUnwrap(workspace.columns.last)
        harness.shell.relayout(animated: false)
        let pty = try XCTUnwrap(column.pty)
        harness.waitUntil("its \(name)") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == name }
        return (printer, column, pty, try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())))
    }

    /// Claude Code takes an answer only before the one to the query it sends
    /// with it, `ESC [ c`, which Ghostty gives. Antigravity asks too, and
    /// would speak against the user's `AGY_CLI_OSC7501=off`.
    func testOnlyClaudeHearsThatNiruxReadsItsStatus() throws {
        try UIFlowHarness.run { harness in
            for name in ["claude", "agy"] {
                let agent = try start(name, printing: "\u{1b}[>0q\u{1b}[?u" + Self.said("?") + "\u{1b}[c", in: harness)
                var attributes: Range<String.Index>?
                harness.waitUntil("Ghostty's answer to \(name)") {
                    attributes = agent.printer.received.range(of: #"\x1b\[\?[0-9;]+c"#, options: .regularExpression)
                    return attributes != nil
                }
                let before = agent.printer.received[..<(try XCTUnwrap(attributes)).lowerBound]
                XCTAssertEqual(before.contains("\u{1b}]7501;?1\u{1b}\\"), name == "claude", "\(name): \(agent.printer.received.debugDescription)")
            }
        }
    }

    /// The same hooks give the same states, dialogs, refusals and alerts
    /// whether or not Claude says its state too.
    func testClaudesWordsChangeNeitherItsStatusNorItsAlerts() throws {
        let turns: [(says: [String], hook: AgentHookEvent.Name, tool: String?)] = [
            (["state=idle:app=claude-code"], .sessionStart, nil),
            (["state=working:app=claude-code"], .userPromptSubmit, nil),
            (["state=working:id=a1:title=Explore"], .preToolUse, "Bash"),
            (["state=blocked:kind=permission:app=claude-code:msg=VXNlIEJhc2g/"], .permissionRequest, "Bash"),
            (["state=working:app=claude-code", "state=clear:id=a1"], .postToolUse, "Bash"),
            (["state=done:app=claude-code:msg=b2s="], .stop, nil),
            (["state=idle:app=claude-code"], .notification, nil),
            (["state=working:app=claude-code"], .userPromptSubmit, nil),
            (["state=blocked:kind=question:app=claude-code"], .preToolUse, "AskUserQuestion"),
            (["state=error:app=claude-code:msg=b3ZlcmxvYWRlZA=="], .stopFailure, nil),
            (["state=clear"], .sessionEnd, nil)
        ]
        func observe(speaking: Bool) throws -> [String] {
            var seen: [String] = []
            try UIFlowHarness.run { harness in
                let claude = try start("claude", in: harness)
                var alerts: [AgentAttentionReason?] = []
                claude.column.onAgentAttention = { alerts.append($0) }
                let uuid = try XCTUnwrap(claude.column.agentUUID)
                let resolution = try XCTUnwrap(harness.shell.resolveAgentColumn(uuid: uuid))
                @MainActor func note(_ moment: String) {
                    let refusal = claude.pty.missionPromptRefusal(runningSince: Date().timeIntervalSince1970, snapshot: ProcessSnapshot())
                    seen.append("\(moment): \(claude.pty.cachedAgentState) \(String(describing: claude.pty.pendingAgentDialog?.reason)) "
                        + "\(String(describing: refusal)) \(String(describing: claude.pty.programStatus(of: claude.front))) \(alerts)")
                }
                for (index, turn) in turns.enumerated() {
                    let step = index + 1
                    try claude.printer.say((speaking ? turn.says.map(Self.said).joined() : "") + "\u{1b}]2;step \(step)\u{07}", step: step)
                    harness.waitUntil("step \(step) read") { claude.column.terminalTitle == "step \(step)" }
                    note("\(step), before \(turn.hook)")
                    _ = AgentHookCenter.shared.apply(AgentHookEvent(
                        kind: .claude, name: turn.hook, agentUUID: uuid, sessionID: "task", emitterProcess: claude.front.instance,
                        toolName: turn.tool, toolUseID: turn.tool.map { _ in "call" },
                        notificationType: turn.hook == .notification ? "idle_prompt" : nil, timestamp: Date().timeIntervalSince1970
                    ), to: resolution)
                    note("\(step), after \(turn.hook)")
                }
            }
            return seen
        }
        let silent = try observe(speaking: false)
        XCTAssertEqual(try observe(speaking: true), silent)
        XCTAssertGreaterThan(Set(silent.map { $0.drop { $0 != ":" } }).count, 4, "the hooks did move it: \(silent)")
    }

    func testADialogClaudeSaysItShowsHoldsEnter() throws {
        try UIFlowHarness.run { harness in
            let claude = try start("claude", in: harness)
            func mayPressEnter() -> Bool {
                claude.pty.mayPressEnter(after: claude.pty.lastInputAt, for: claude.front.instance, snapshot: ProcessSnapshot())
            }
            XCTAssertTrue(mayPressEnter(), "a claude that said nothing")
            let words = [
                ("state=blocked:kind=permission:app=claude-code", false), ("state=working:app=claude-code", true),
                ("state=blocked:kind=question:app=claude-code", false), ("state=clear", true),
                ("state=blocked:kind=permission:app=claude-code", false), ("?", true)
            ]
            for (index, (word, allows)) in words.enumerated() {
                try claude.printer.say(Self.said(word), step: index + 1)
                harness.waitUntil("Enter \(allows ? "let through" : "held") after \(word)") { mayPressEnter() == allows }
            }
        }
    }
}
