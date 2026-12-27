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

        @MainActor var row: WorkspaceInfo? {
            harness.shell.refreshMetadata()
            return harness.shell.sidebar.displayedWorkspaceInfos.first { $0.id == task.id }
        }

        @MainActor var agents: [String] { row?.agents.map { "\($0.name): \($0.state.rawValue)" } ?? [] }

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
            let shell = harness.shell, standIn = AgentStandIn()
            defer { standIn.remove() }
            let task = try XCTUnwrap(shell.activeWorkspace)
            task.addColumn(cwd: harness.repo)
            let column = try XCTUnwrap(task.columns.last)
            shell.relayout(animated: false)
            standIn.launch(in: column, as: agent, holding: files)
            let pty = try XCTUnwrap(column.pty)
            harness.waitUntil("\(agent.rawValue) in front") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == agent.rawValue }
            let process = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            defer { AgentHookCenter.shared.resolver = nil }
            try body(Session(harness: harness, task: task, column: column, process: process, agent: agent))
        }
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
        let line = try JSONSerialization.data(withJSONObject: ["timestamp": stamp, "type": type, "payload": payload]) + Data("\n".utf8)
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
