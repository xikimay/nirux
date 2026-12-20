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

        /// Its `first` text printed by `/bin/cat`, before it starts, if `afterCat`.
        func command(named name: String, arguments: String = "", printing first: String = "", afterCat: Bool = false) throws -> String {
            let text = folder.appending(path: afterCat ? "shown" : "0")
            try Data(first.utf8).write(to: text)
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
            let cat = afterCat ? "/bin/cat \(text.path.shellQuoted); " : ""
            return "set +m; stty -icanon -echo min 1 time 0; \(cat)"
                + "exec -a \(name) /usr/bin/perl \(program.path.shellQuoted) \(folder.path.shellQuoted) \(arguments)"
        }

        func say(_ text: String, step: Int) throws {
            try Data(text.utf8).write(to: folder.appending(path: String(step)), options: .atomic)
        }
    }

    private static func said(_ payload: String) -> String { AgentProgramStatus.prefix + payload + "\u{07}" }

    /// `next`: what runs in the same shell once it ends.
    private func start(
        _ name: String, arguments: String = "", printing text: String = "", afterCat: Bool = false, then next: String = "true", in harness: UIFlowHarness
    ) throws -> (printer: Printer, column: ColumnState, pty: PtySession, front: ForegroundProcess) {
        let printer = Printer(folder: try temporaryFolder("nirux-program-status"))
        let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
        let command = try printer.command(named: name, arguments: arguments, printing: text, afterCat: afterCat)
        workspace.addColumn(command: "(\(command)); \(next)", agentUUID: UUID().uuidString, cwd: harness.repo)
        let column = try XCTUnwrap(workspace.columns.last)
        harness.shell.relayout(animated: false)
        let pty = try XCTUnwrap(column.pty)
        harness.waitUntil("its \(name)") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == name }
        return (printer, column, pty, try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())))
    }

    /// Claude Code takes an answer only before the one to the query it sends
    /// with it, `ESC [ c`, which Ghostty gives. It is written as if typed, so
    /// nothing of the question is in it and no other program hears it: not
    /// one that shows those bytes, nor Antigravity, which asks too but may
    /// have been told not to say (`AGY_CLI_OSC7501=off`).
    func testOnlyClaudeHearsThatNiruxReadsItsStatus() throws {
        let cases: [(name: String, arguments: String, asks: String, afterCat: Bool, hears: String)] = [
            ("claude", "", "?", false, "\u{1b}]7501;?1\u{1b}\\"), ("claude", "", "?touch made", false, ""), ("claude", "-p", "?", false, ""),
            ("agy", "", "?", false, ""), ("ssh", "", "?", false, ""), ("reader", "", "?", true, "")
        ]
        try UIFlowHarness.run { harness in
            for program in cases {
                let query = "\u{1b}[>0q" + Self.said(program.asks) + "\u{1b}[c"
                let agent = try start(program.name, arguments: program.arguments, printing: query, afterCat: program.afterCat, in: harness)
                harness.waitUntil("Ghostty's answer to \(program)") {
                    agent.printer.received.contains(#/\x1b\[\?[0-9;]+c/#)
                }
                let heard = agent.printer.received
                XCTAssertEqual(String(heard.prefix { $0 != "P" }.dropLast()), program.hears, "\(program): \(heard.debugDescription)")
                XCTAssertEqual(heard.components(separatedBy: "7501").count, program.hears.isEmpty ? 1 : 2, "\(program): \(heard.debugDescription)")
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
                // A refresh of the sidebar takes an alert in the focused column as seen.
                try XCTUnwrap(harness.shell.activeWorkspace).focusedIndex = 0
                var alerts: [AgentAttentionReason?] = []
                claude.column.onAgentAttention = { alerts.append($0) }
                let uuid = try XCTUnwrap(claude.column.agentUUID)
                let resolution = try XCTUnwrap(harness.shell.resolveAgentColumn(uuid: uuid))
                @MainActor func note(_ moment: String) {
                    // The harness's own refreshes come whenever its git reads end.
                    harness.shell.updateSidebar()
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

    func testADialogLeftByAClaudeThatDiedHoldsNothing() throws {
        try UIFlowHarness.run { harness in
            let next = try Printer(folder: temporaryFolder("nirux-program-status")).command(named: "claude")
            let claude = try start("claude", then: "(\(next))", in: harness)
            @MainActor func mayPressEnter(for process: ProcessInstance) -> Bool {
                claude.pty.mayPressEnter(after: claude.pty.lastInputAt, for: process, snapshot: ProcessSnapshot())
            }
            try claude.printer.say(Self.said("state=blocked:kind=permission:app=claude-code"), step: 1)
            harness.waitUntil("Enter held") { !mayPressEnter(for: claude.front.instance) }
            kill(claude.front.instance.pid, SIGKILL)
            var second: ProcessInstance?
            harness.waitUntil("the next claude") {
                let front = claude.pty.foregroundProcess(snapshot: harness.shownReading())
                second = front?.name == "claude" && front?.instance != claude.front.instance ? front?.instance : nil
                return second != nil
            }
            XCTAssertTrue(mayPressEnter(for: try XCTUnwrap(second)))
        }
    }
}
