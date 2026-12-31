import AppKit
import XCTest
@testable import Nirux

/// The agents a session runs, from its CLI to its task's row.
@MainActor
final class SessionAgentsFlowTests: XCTestCase {
    private struct Session {
        let harness: UIFlowHarness
        let task: WorkspaceState
        let column: ColumnState
        let process: ProcessInstance
        let agent: CodingAgent
        let standIn: AgentStandIn

        @MainActor var row: WorkspaceInfo? {
            harness.shell.refreshMetadata()
            return harness.shell.sidebar.displayedWorkspaceInfos.first { $0.id == task.id }
        }

        @MainActor var agents: [String] { row?.agents.map { "\($0.name): \($0.state.rawValue)" } ?? [] }

        /// The names of the lines a click opens.
        @MainActor var openable: [String] { row?.agents.filter { $0.place != nil }.map(\.name) ?? [] }

        @MainActor var view: SessionAgentView? { column.agentView }

        /// On the line of the agent `id`, or of the main one.
        @MainActor func click(_ id: String?, isDouble: Bool = false, file: StaticString = #filePath, line: UInt = #line) throws {
            let sidebar = harness.shell.sidebar
            _ = row
            let area = try XCTUnwrap(sidebar.hitAreas.first { area in
                if case .agent(_, let place) = area.region { place.agentID == id } else { false }
            }, "\(id ?? "main")'s line", file: file, line: line)
            let location = sidebar.contentDocumentView.convert(NSPoint(x: area.frame.midX, y: area.frame.midY), to: nil)
            for count in isDouble ? [1, 2] : [1] {
                sidebar.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
                    with: .leftMouseDown, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: harness.window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1
                ), file: file, line: line))
            }
        }

        /// A key on its way through the app, then to the view that has the keyboard.
        @MainActor func press(
            _ characters: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags = [], isARepeat: Bool = false,
            at time: TimeInterval = ProcessInfo.processInfo.systemUptime
        ) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: time,
                windowNumber: harness.window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: isARepeat, keyCode: code
            ))
            let app = try XCTUnwrap(NSApp.delegate as? NiruxApp)
            guard let left = app.routeMainWindowKey(event) else { return }
            if modifiers.contains(.command), harness.window.contentView?.performKeyEquivalent(with: left) == true { return }
            harness.window.firstResponder?.keyDown(with: left)
        }

        @MainActor func hook(_ payload: [String: Any], file: StaticString = #filePath, line: UInt = #line) throws {
            let event = try XCTUnwrap(AgentHookEvent(
                kind: agent, payload: payload, env: ["NIRUX_AGENT_UUID": try XCTUnwrap(column.agentUUID)], now: Date().timeIntervalSince1970,
                emitterProcess: process
            ), file: file, line: line)
            harness.shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event), file: file, line: line)])
        }
    }

    /// A stand-in under `agent`'s name in front of a column of the task on screen.
    private func withSession(_ agent: CodingAgent, holding files: [URL] = [], _ body: @MainActor (Session) throws -> Void) throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.sideEffects.windowShows = { _ in true }
            shell.sidebar.isExpanded = true
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            defer { AgentHookCenter.shared.resolver = nil }
            let session = try launch(agent, holding: files, in: harness)
            defer { session.standIn.remove() }
            try body(session)
        }
    }

    /// A stand-in under `agent`'s name in a new column of the task on screen.
    private func launch(_ agent: CodingAgent, holding files: [URL] = [], in harness: UIFlowHarness) throws -> Session {
        let shell = harness.shell, standIn = AgentStandIn()
        let task = try XCTUnwrap(shell.activeWorkspace)
        task.addColumn(cwd: harness.repo)
        let column = try XCTUnwrap(task.columns.last)
        shell.relayout(animated: false)
        standIn.launch(in: column, as: agent, holding: files)
        let pty = try XCTUnwrap(column.pty)
        harness.waitUntil("\(agent.rawValue) in front") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == agent.rawValue }
        let process = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
        return Session(harness: harness, task: task, column: column, process: process, agent: agent, standIn: standIn)
    }

    func testClaudesSubagentsShowOnItsRowWhileTheyWork() throws {
        try withSession(.claude) { session in
            @MainActor func hook(_ name: String, _ payload: [String: Any] = [:]) throws {
                try session.hook(payload.merging(["hook_event_name": name, "session_id": "s", "cwd": session.harness.repo]) { $1 })
            }
            func listed(_ ids: String...) -> [[String: Any]] {
                ids.map { ["id": $0, "type": "subagent", "status": "running", "description": "Read \($0)", "agent_type": "Explore"] }
            }
            try hook("SessionStart", ["source": "startup"])
            try hook("UserPromptSubmit", ["prompt": "Compare the parsers"])
            XCTAssertEqual(session.agents, [], "its main agent alone")
            for id in ["a1", "a2"] { try hook("SubagentStart", ["agent_id": id, "agent_type": "Explore"]) }
            XCTAssertEqual(session.agents, ["Main agent: working", "Explore: working", "Explore: working"])

            try hook("Stop", ["background_tasks": listed("a1", "a2")])
            XCTAssertEqual(session.agents, ["Main agent: at rest", "Read a1: working", "Read a2: working"])
            XCTAssertEqual(session.row?.rowSummary.mark, .working, "its turn is over, not its agents' work")
            let shell = session.harness.shell
            XCTAssertEqual(shell.agentReadings(of: session.task, snapshot: ProcessSnapshot()).map(\.status), [.working], "what the Lead reads")
            let awake = KeepAwakeController(enabled: true, assertions: FakeSleepAssertions(), schedule: ManualSchedule().schedule)
            shell.keepAwake = awake
            shell.lastMetadataRefreshAt = ProcessInfo.processInfo.systemUptime - NiruxShellView.heartbeatStaleAfter - 1
            shell.refreshAgentStatusInBackground()
            XCTAssertEqual(awake.workingAgentCount, 1, "in the background")
            XCTAssertEqual(shell.workingAgentCount(now: Date().addingTimeInterval(KeepAwakeController.activityTimeout)), 0, "gone silent")

            let nested = try XCTUnwrap(AgentHookEvent(
                kind: .agy, payload: ["hookEventName": "SessionStart", "conversationId": "c0", "rootConversationId": "c0"],
                env: ["NIRUX_AGENT_UUID": try XCTUnwrap(session.column.agentUUID)], now: Date().timeIntervalSince1970,
                emitterProcess: ProcessInstance(pid: 1, startedAt: 1)
            ))
            session.harness.shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(nested))])
            XCTAssertEqual(session.agents.count, 3, "an agy that Claude runs")

            try hook("PermissionRequest", ["agent_id": "a2", "agent_type": "Explore", "tool_name": "Bash", "tool_input": ["command": "npm test"]])
            XCTAssertEqual(session.agents, ["Main agent: at rest", "Read a1: working", "Read a2: needs you"])
            XCTAssertEqual(session.row?.rowSummary.mark, .needsYou)
            XCTAssertEqual(awake.workingAgentCount, 0, "it waits on the user")
            try hook("PostToolUse", ["agent_id": "a2", "agent_type": "Explore", "tool_name": "Bash", "tool_input": ["command": "npm test"]])
            XCTAssertEqual(awake.workingAgentCount, 1)

            for (id, left) in [("a1", listed("a1", "a2")), ("a2", listed("a2"))] {
                try hook("SubagentStop", ["agent_id": id, "agent_type": "Explore", "background_tasks": left])
            }
            XCTAssertEqual(session.agents, [])
            try hook("UserPromptSubmit", ["prompt": "<task-notification>"])
            try hook("Stop", ["background_tasks": listed()])
            XCTAssertNotEqual(session.row?.rowSummary.mark, .working)
            XCTAssertEqual(awake.workingAgentCount, 0)
        }
    }

    // MARK: - An agent's view

    /// A Claude whose turn is over while its subagents `ids` work, and where each one's transcript goes.
    private func withSubagents(
        _ ids: String..., body: @MainActor (Session, _ hook: @MainActor (String, [String: Any]) throws -> Void, _ transcript: (String) -> URL) throws -> Void
    ) throws {
        let folder = try temporaryFolder("claude-agents")
        let transcripts = folder.appending(path: "s/subagents")
        try FileManager.default.createDirectory(at: transcripts, withIntermediateDirectories: true)
        try withSession(.claude) { session in
            @MainActor func hook(_ name: String, _ payload: [String: Any]) throws {
                try session.hook(payload.merging([
                    "hook_event_name": name, "session_id": "s", "cwd": session.harness.repo, "transcript_path": folder.path + "/s.jsonl",
                ]) { $1 })
            }
            try hook("SessionStart", ["source": "startup"])
            try hook("UserPromptSubmit", ["prompt": "Compare the parsers"])
            for id in ids { try hook("SubagentStart", ["agent_id": id, "agent_type": "Explore"]) }
            try hook("Stop", ["background_tasks": ids.map {
                ["id": $0, "type": "subagent", "status": "running", "description": "Read \($0)", "agent_type": "Explore"]
            }])
            try session.harness.withApp { try body(session, hook) { transcripts.appending(path: "agent-\($0).jsonl") } }
        }
    }

    private func claude(_ type: String, _ content: Any, to url: URL) throws {
        try append(["type": type, "message": ["role": type, "content": content]], to: url)
    }

    func testAClickShowsWhatASubagentDoesAndNoKeyReachesItsTerminal() throws {
        try withSubagents("a1", "a2") { session, _, transcript in
            XCTAssertEqual(session.openable, [], "no transcript to read")
            try claude("user", "Compare the two parsers.", to: transcript("a1"))
            XCTAssertEqual(session.openable, ["Main agent", "Read a1"])
            let terminal = try XCTUnwrap(session.column.terminalView), window = session.harness.window
            let size = terminal.frame.size

            try session.click("a1")
            let view = try XCTUnwrap(session.view)
            XCTAssertTrue(window.firstResponder === view.text)
            XCTAssertEqual(view.frame, terminal.frame)
            XCTAssertEqual(terminal.trackingAreas, [], "the pointer's moves over the view")
            XCTAssertEqual(session.row?.agents.filter(\.isShown).map(\.name), ["Read a1"])
            session.harness.waitUntil("what it was asked") { view.text.string.contains("Compare the two parsers.") }
            try claude("assistant", [["type": "tool_use", "id": "t1", "name": "Bash", "input": ["command": "swift test"]]], to: transcript("a1"))
            session.harness.waitUntil("what it runs") { view.text.string.contains("Bash swift test running") }

            for (characters, code, modifiers) in [("k", 40, []), ("\r", 36, []), ("v", 9, .command), ("c", 8, .control)]
                as [(String, UInt16, NSEvent.ModifierFlags)] {
                try session.press(characters, code, modifiers)
            }
            XCTAssertTrue(session.view === view)
            try session.press("\u{1B}", 53)
            XCTAssertNil(session.view)
            XCTAssertTrue(window.firstResponder === terminal)
            XCTAssertFalse(terminal.trackingAreas.isEmpty)
            XCTAssertEqual(terminal.frame.size, size)
            XCTAssertEqual(session.row?.agents.filter(\.isShown).map(\.name), ["Main agent"])
            let left = try XCTUnwrap(session.harness.shell.agentLeftAt)
            try session.press("\u{1B}", 53, isARepeat: true)
            try session.press("\u{1B}", 53, at: left + NSEvent.doubleClickInterval / 2)
            try session.press("x", 7)
            try session.press("\u{1B}", 53, at: left + NSEvent.doubleClickInterval * 2)
            session.harness.waitUntil("the terminal's own keys") { session.standIn.input.hasSuffix("\u{1B}") }
            XCTAssertEqual(session.standIn.input, "x\u{1B}")
        }
    }

    func testAnAgentThatNeedsTheUserBringsBackItsTerminal() throws {
        try withSubagents("a1", "a2") { session, hook, transcript in
            for id in ["a1", "a2"] { try claude("user", "Read \(id).", to: transcript(id)) }
            try session.click("a1")
            try session.click("a2")
            XCTAssertEqual(session.view?.agent.id, "a2")
            XCTAssertEqual(session.view?.band.isHidden, true)
            let asks: [String: Any] = ["agent_id": "a1", "agent_type": "Explore", "tool_name": "Bash", "tool_input": ["command": "npm test"]]
            try hook("PermissionRequest", asks)
            _ = session.row
            XCTAssertEqual(session.view?.band.isHidden, false)
            XCTAssertEqual(session.view?.band.label.stringValue, "Read a1 needs you")
            session.view?.band.button.performClick(nil)
            XCTAssertNil(session.view)
            try session.press("\u{1B}", 53)
            session.harness.waitUntil("an Esc for the terminal, right after a click") { session.standIn.input == "\u{1B}" }

            let shell = session.harness.shell
            let other = try launch(.claude, in: session.harness)
            defer { other.standIn.remove() }
            for (name, payload) in [("SessionStart", ["source": "startup"]), ("UserPromptSubmit", ["prompt": "Test it"]), (
                "PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "npm test"]]
            )] as [(String, [String: Any])] {
                try other.hook(payload.merging(["hook_event_name": name, "session_id": "other", "cwd": session.harness.repo]) { $1 })
            }
            try hook("PermissionRequest", asks)
            @MainActor func requests() -> Set<UUID> {
                shell.refreshMetadata()
                return Set(shell.requestsState.requests.compactMap(\.columnID))
            }
            try session.click("a2")
            XCTAssertEqual(requests(), [session.column.id, other.column.id], "its terminal is out of sight")
            shell.jumpToNextWaitingAgent()
            XCTAssertNil(session.view, "⌘J, its own terminal first")
            XCTAssertEqual(requests(), [other.column.id])
            shell.jumpToNextWaitingAgent()
            XCTAssertTrue(session.task.columns[safe: session.task.focusedIndex] === other.column)

            try session.click("a2")
            try hook("UserPromptSubmit", ["prompt": "And the tests?"])
            try hook("Stop", ["background_tasks": [["id": "a2", "type": "subagent", "status": "running", "agent_type": "Explore"]]])
            _ = session.row
            XCTAssertEqual(session.column.pty?.cachedAgentState, .needsAttention, "its turn's end, not seen under the view")
            try session.click(nil)
            XCTAssertNil(session.view)
            XCTAssertTrue(session.harness.window.firstResponder === session.column.terminalView)
            _ = session.row
            XCTAssertEqual(session.column.pty?.cachedAgentState, .idle)
        }
    }

    func testAnAgentsViewStaysOnceItEndedAndGoesWithItsTranscript() throws {
        try withSubagents("a1", "a2") { session, hook, transcript in
            for id in ["a1", "a2"] { try claude("user", "Read \(id).", to: transcript(id)) }
            try session.click("a1")
            try hook("SubagentStop", ["agent_id": "a1", "agent_type": "Explore", "background_tasks": [
                ["id": "a2", "type": "subagent", "status": "running", "description": "Read a2", "agent_type": "Explore"],
            ]])
            XCTAssertEqual(session.agents, ["Main agent: at rest", "Read a2: working", "Read a1: ended"])
            XCTAssertEqual(session.view?.agent.state, .ended)
            try session.click("a2")
            XCTAssertEqual(session.agents, ["Main agent: at rest", "Read a2: working"])
            session.harness.waitUntil("its transcript") { session.view?.text.string.contains("Read a2.") == true }

            try FileManager.default.removeItem(at: transcript("a2"))
            session.harness.waitUntil("its terminal back") { session.view == nil }
            XCTAssertTrue(session.harness.window.firstResponder === session.column.terminalView)
            try claude("user", "Read a2.", to: transcript("a2"))
            XCTAssertEqual(session.agents, ["Main agent: at rest", "Read a2: working"])
            XCTAssertEqual(session.openable, [])
        }
    }

    func testADoubleClickActsOnTheAgentsLineAlone() throws {
        try withSubagents("a1") { session, hook, transcript in
            try claude("user", "Read a1.", to: transcript("a1"))
            try session.click("a1")
            try hook("SubagentStop", ["agent_id": "a1", "agent_type": "Explore", "background_tasks": [[String: Any]]()])
            XCTAssertEqual(session.agents, ["Main agent: at rest", "Read a1: ended"])
            try session.click(nil, isDouble: true)
            XCTAssertEqual(session.agents, [])
            XCTAssertTrue(session.task.columns[safe: session.task.focusedIndex] === session.column, "not the column whose chip came under the pointer")
        }
    }

    func testAClickShowsWhatCodexsAgentDoes() throws {
        let rollout = try temporaryFolder("codex-agents").appending(path: "rollout-2026-12-28T10-00-00-\(UUID().uuidString.lowercased()).jsonl")
        let spawn: [String: Any] = ["thread_spawn": ["parent_thread_id": "0", "depth": 1, "agent_path": "/root/parsers"] as [String: Any]]
        try write("session_meta", ["id": "1", "source": ["subagent": spawn]], to: rollout)
        try withSession(.codex, holding: [rollout]) { session in
            try write("event_msg", ["type": "task_started"], to: rollout)
            session.harness.waitUntil("its line") { session.openable == ["Main agent", "parsers"] }
            try session.click("1")
            let message: [String: Any] = ["type": "AgentMessage", "id": "m1", "content": [["type": "Text", "text": "Both split on commas."]]]
            try write("event_msg", ["type": "item_completed", "thread_id": "1", "item": message], to: rollout)
            session.harness.waitUntil("what it wrote") { session.view?.text.string.contains("Both split on commas.") == true }
        }
    }

    func testAClickShowsWhatAntigravitysSubagentDoes() throws {
        try withSession(.agy) { session in
            let id = UUID().uuidString.lowercased()
            for conversation in ["c0", id] {
                try session.hook(["hookEventName": "SessionStart", "conversationId": conversation, "rootConversationId": "c0"])
            }
            XCTAssertEqual(session.openable, [])
            let transcript = URL(fileURLWithPath: session.harness.shell.agyTranscript(of: id))
            try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
            try append(["type": "PLANNER_RESPONSE", "source": "MODEL", "content": "Both split on commas."], to: transcript)
            XCTAssertEqual(session.openable, ["Main agent", "Subagent"])
            try session.click(id)
            session.harness.waitUntil("what it wrote") { session.view?.text.string.contains("Both split on commas.") == true }
        }
    }

    // MARK: - Codex and Antigravity

    func testCodexsAgentsShowOnItsRowWhileTheyWork() throws {
        let folder = try temporaryFolder("codex-agents")
        let rollouts = try (0..<3).map { index in
            let url = folder.appending(path: "rollout-2026-12-27T10-00-0\(index)-\(UUID().uuidString.lowercased()).jsonl")
            let spawn: [String: Any] = ["thread_spawn": ["parent_thread_id": "0", "depth": 1, "agent_path": "/root/part_\(index)"] as [String: Any]]
            try write("session_meta", ["id": "\(index)", "source": index == 0 ? "cli" as Any : ["subagent": spawn]], to: url)
            return url
        }
        try withSession(.codex, holding: rollouts) { session in
            XCTAssertEqual(session.agents, [])
            for url in rollouts { try write("event_msg", ["type": "task_started"], to: url) }
            session.harness.waitUntil("its two agents at work") { session.agents.suffix(2) == ["part_1: working", "part_2: working"] }
            XCTAssertEqual(session.row?.rowSummary.mark, .working)
            let shell = session.harness.shell, pty = try XCTUnwrap(session.column.pty)
            @MainActor func waitForRead(_ what: String, by refresh: () -> Void) {
                let last = pty.lastAgentActivityAt
                refresh()
                session.harness.waitUntil(what) { pty.lastAgentActivityAt > last }
            }
            waitForRead("no read on its way") { shell.refreshMetadata() }
            shell.lastMetadataRefreshAt = ProcessInfo.processInfo.systemUptime - NiruxShellView.heartbeatStaleAfter - 1
            waitForRead("its agents read in the background") { shell.refreshAgentStatusInBackground() }
            for (state, kind, main) in [(AgentProgramStatus.State.done, nil, "at rest"), (.blocked, "permission", "needs you"), (.working, nil, "working")] {
                pty.onProgramStatus?(.init(state: state, kind: kind, message: nil, agent: .codex))
                XCTAssertEqual(session.agents.first, "Main agent: \(main)", "\(state)")
                XCTAssertEqual(session.row?.rowSummary.mark == .working, state != .blocked, "\(state)")
                XCTAssertEqual(shell.workingAgentCount(), state == .blocked ? 0 : 1, "\(state)")
            }
            let front = pty.foregroundProcess(snapshot: ProcessSnapshot())
            XCTAssertFalse(pty.goesOn(foreground: front, main: (.needsAttention, nil)), "it may wait on the user")
            try write("event_msg", ["type": "task_complete"], to: rollouts[1])
            session.harness.waitUntil("one left") { session.agents.suffix(1) == ["part_2: working"] && session.agents.count == 2 }
            try write("event_msg", ["type": "task_complete"], to: rollouts[2])
            session.harness.waitUntil("none left") { session.agents.isEmpty }
        }
    }

    private func write(_ type: String, _ payload: [String: Any], to url: URL) throws {
        let stamp = Date().formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        try append(["timestamp": stamp, "type": type, "payload": payload], to: url)
    }

    private func append(_ object: [String: Any], to url: URL) throws {
        let line = try JSONSerialization.data(withJSONObject: object) + Data("\n".utf8)
        guard let file = try? FileHandle(forWritingTo: url) else { return try line.write(to: url) }
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: line)
    }

    func testAntigravitysSubagentsShowOnItsRowWhileTheyWork() throws {
        try withSession(.agy) { session in
            @MainActor func hook(_ name: String, _ conversation: String, _ payload: [String: Any] = [:]) throws {
                try session.hook(payload.merging(["hookEventName": name, "conversationId": conversation, "rootConversationId": "c0"]) { $1 })
            }
            try hook("SessionStart", "c0")
            try hook("PostToolUse", "c0", [
                "toolCall": ["name": "invoke_subagent", "args": ["TypeName": "reader", "Role": "Parser Reader"]], "result": #""conversationId":  "c1""#,
            ])
            try hook("SessionStart", "c1")
            XCTAssertEqual(session.agents.suffix(1), ["Parser Reader: working"])
            XCTAssertEqual(session.column.boundAgySessionID(of: session.process), "c0", "a subagent's conversation is never the column's")
            try hook("Stop", "c1", ["fullyIdle": true])
            XCTAssertEqual(session.agents, [])

            session.column.pty?.onProgramStatus?(.init(state: .working, kind: nil, message: nil, agent: .agy))
            try session.hook(["hookEventName": "SessionStart", "conversationId": "d0", "rootConversationId": "d0"])
            try session.hook(["hookEventName": "SessionStart", "conversationId": "d1", "rootConversationId": "d0"])
            try hook("SessionStart", "c2")
            try hook("Stop", "c0", ["fullyIdle": true])
            XCTAssertEqual(session.agents.dropFirst(), ["Subagent: working"], "/new: the last conversation's work ends out of sight")
            session.column.pty?.onProgramStatus?(.init(state: .blocked, kind: "permission", message: "npm test", agent: .agy))
            XCTAssertEqual(session.agents, ["Main agent: needs you", "Subagent: working"])
            let pty = try XCTUnwrap(session.column.pty)
            let front = pty.foregroundProcess(snapshot: ProcessSnapshot())
            for (state, main) in [(AgentProgramStatus.State.error, "at rest"), (.done, "at rest"), (.working, "working")] {
                pty.onProgramStatus?(.init(state: state, kind: nil, message: nil, agent: .agy))
                XCTAssertEqual(session.agents, ["Main agent: \(main)", "Subagent: working"], "\(state)")
                XCTAssertEqual(pty.goesOn(foreground: front, main: pty.taskActivity(foreground: front, status: pty.cachedAgentState)), state == .done, "\(state)")
            }
        }
    }
}
