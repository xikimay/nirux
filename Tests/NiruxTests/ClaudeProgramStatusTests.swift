import os
import XCTest
@testable import Nirux

/// Nirux answers Claude Code's OSC 7501 query. What Claude Code 2.1.353 then
/// says of itself holds Enter back while it shows a dialog, and changes
/// nothing else: its hooks drive its status.
@MainActor
final class ClaudeProgramStatusTests: XCTestCase {
    /// `next`: what runs in the same shell once it ends.
    private func start(
        _ name: String, arguments: String = "", printing text: String = "", afterCat: Bool = false, then next: String = "true", in harness: UIFlowHarness
    ) throws -> (printer: AgentPrinter, column: ColumnState, pty: PtySession, front: ForegroundProcess) {
        let printer = AgentPrinter(folder: try temporaryFolder("nirux-program-status"))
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
                let query = "\u{1b}[>0q" + AgentPrinter.status(program.asks) + "\u{1b}[c"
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
                    try claude.printer.say((speaking ? turn.says.map(AgentPrinter.status).joined() : "") + "\u{1b}]2;step \(step)\u{07}")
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

    /// Before an Enter into its turn, what it wrote that no one read yet counts.
    func testWhatClaudeAlreadyWroteIsReadBeforeAnEnter() throws {
        try UIFlowHarness.run { harness in
            let claude = try start("claude", printing: AgentPrinter.status("state=working:app=claude-code"), in: harness)
            harness.waitUntil("it says it works") { claude.pty.saysItWorks(claude.front) }
            let held = DispatchSemaphore(value: 0)
            claude.pty.readQueue.async { held.wait() }
            try claude.printer.say(AgentPrinter.status("state=blocked:kind=permission:app=claude-code"))
            harness.waitUntil("its dialog written") { claude.printer.hasSaidAll }
            XCTAssertTrue(claude.pty.saysItWorks(claude.front), "as far as Nirux read")
            held.signal()
            harness.waitUntil("all it wrote read") { claude.pty.readWritten() == true }
            XCTAssertFalse(claude.pty.saysItWorks(claude.front))
        }
    }

    /// The read its terminal had queued meanwhile finds nothing left, and waits for nothing.
    func testReadingWhatClaudeWroteLeavesItsTerminalReading() throws {
        try UIFlowHarness.run { harness in
            let claude = try start("claude", in: harness)
            let (printer, pty) = (claude.printer, claude.pty)
            let held = DispatchSemaphore(value: 0)
            pty.readQueue.async { held.wait() }
            DispatchQueue.global().async {
                try? printer.say("● Reading the notes")
                while !printer.hasSaidAll { usleep(500) }
                usleep(50_000)
                held.signal()
            }
            harness.waitUntil("all it wrote read") { pty.readWritten() == true }
            let isFree = expectation(description: "its terminal free to read")
            pty.readQueue.async { isFree.fulfill() }
            wait(for: [isFree], timeout: 10)
        }
    }

    /// The reply waits for room in its input, and goes whole once there is.
    func testTheAppWaitsForNoClaudeThatTakesNoInput() throws {
        try UIFlowHarness.run { harness in
            let claude = try start("claude", in: harness)
            let (printer, pty) = (claude.printer, claude.pty)
            let isFull = expectation(description: "its input full")
            isFull.assertForOverFulfill = false
            let lastLook = OSAllocatedUnfairLock(initialState: Date()), isOver = OSAllocatedUnfairLock(initialState: false)
            printer.readsInput(false)
            pty.pasteInBackground(String(repeating: "x", count: 8_192), keepingInFront: nil, cancelled: {
                let wait = lastLook.withLock { last in
                    defer { last = Date() }
                    return Date().timeIntervalSince(last)
                }
                if wait > 0.09 { isFull.fulfill() }
                return isOver.withLock { $0 }
            }, done: { _, _ in })
            wait(for: [isFull], timeout: 20)

            try printer.say(AgentPrinter.status("?"))
            harness.waitUntil("its question written") { printer.hasSaidAll }
            let wasStuck = OSAllocatedUnfairLock(initialState: false)
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                guard !isOver.withLock({ $0 }) else { return }
                wasStuck.withLock { $0 = true }
                printer.readsInput(true)
            }
            _ = pty.readWritten()
            isOver.withLock { $0 = true }
            printer.readsInput(true)
            XCTAssertFalse(wasStuck.withLock { $0 })
            harness.waitUntil("the reply") { printer.received.contains(AgentProgramStatus.support) }
        }
    }

    func testADialogClaudeSaysItShowsHoldsEnter() throws {
        try UIFlowHarness.run { harness in
            let claude = try start("claude", in: harness)
            func mayPressEnter() -> Bool {
                claude.pty.mayPressEnter(after: claude.pty.lastInputAt, for: claude.front.instance, snapshot: ProcessSnapshot())
            }
            XCTAssertTrue(mayPressEnter(), "a claude that said nothing")
            let words = [
                ("state=blocked:kind=permission:app=claude-code", false), ("state=working:app=codex", false),
                ("state=working:app=claude-code", true), ("state=blocked:kind=question:app=claude-code", false), ("state=clear", true),
                ("state=blocked:kind=permission:app=claude-code", false), ("?", true)
            ]
            for (word, allows) in words {
                try claude.printer.say(AgentPrinter.status(word))
                harness.waitUntil("\(word) read") { claude.printer.hasSaidAll && claude.pty.readWritten() == true }
                XCTAssertEqual(mayPressEnter(), allows, word)
            }
        }
    }

    func testADialogLeftByAClaudeThatDiedHoldsNothing() throws {
        try UIFlowHarness.run { harness in
            let next = try AgentPrinter(folder: temporaryFolder("nirux-program-status")).command(named: "claude")
            let claude = try start("claude", then: "(\(next))", in: harness)
            @MainActor func mayPressEnter(for process: ProcessInstance) -> Bool {
                claude.pty.mayPressEnter(after: claude.pty.lastInputAt, for: process, snapshot: ProcessSnapshot())
            }
            try claude.printer.say(AgentPrinter.status("state=blocked:kind=permission:app=claude-code"))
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
