import AppKit
import os
import XCTest
@testable import Nirux

/// A space's Lead in the harness, and its tools called as LeadRequestCenter
/// hands them to the shell.
extension UIFlowHarness {
    struct Lead {
        let space: String
        let workspace: WorkspaceState
        let agentUUID: String
    }

    /// A space anchored to the harness's repository, with its Lead, and
    /// Mission handoffs off: the Lead's tasks must work all the same. Its
    /// tasks' results reach it at once: a flow can't wait out the group's
    /// window (`MissionResultBatch`).
    func makeLead(environment: [SpaceDefaults.EnvironmentVariable] = []) throws -> Lead {
        shell.projectBoardClient = ProjectBoardFlowTests.FakeGitHub(openPullRequests: "[]", runs: "[]")
        XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.missionHandoffsEnabled = false })
        let repository = SpaceAnchor(kind: .gitRepository(commonDir: repo + "/.git"), name: "repo", isDefault: true)
        let space = shell.workspaceStore.createProfile(named: "Tools", anchors: [repository], select: true).id
        shell.changeSpaceDefaults(spaceID: space) {
            $0.environment = environment
            $0.leadGroupsResults = false
        }
        shell.startLead(spaceID: space)
        let workspace = try XCTUnwrap(shell.leadWorkspace(inSpace: space))
        return Lead(space: space, workspace: workspace, agentUUID: try XCTUnwrap(workspace.columns.first?.agentUUID))
    }

    func callResidentMCPTool(
        _ name: String, _ arguments: [String: Any], from workspace: WorkspaceState, agentUUID: String, thread: String, by agent: CodingAgent = .codex
    ) throws -> (text: String, isError: Bool) {
        let store = URL(fileURLWithPath: root).appendingPathComponent("mcp"), subagent = UUID().uuidString
        if agent == .agy { try tellRole(to: [thread, subagent], of: workspace) }
        let context = NiruxMCPServer.Context(workingDirectory: workspace.cwd, environment: [
            "NIRUX_WORKSPACE_ID": workspace.id, "NIRUX_AGENT_UUID": agentUUID, "NIRUX_LAUNCH_ID": "test"
        ], stateDirectory: store, claudeProjects: store)
        let line = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            // An Antigravity subagent's call names both conversations.
            "params": ["name": name, "arguments": arguments, "_meta": agent == .agy
                ? ["antigravity.google/conversation_id": subagent, "antigravity.google/root_conversation_id": thread] : ["threadId": thread]]
        ])
        let reply = OSAllocatedUnfairLock(initialState: Data?.none)
        DispatchQueue.global().async {
            let data = NiruxMCPServer.reply(to: line, context: context)
            reply.withLock { $0 = data }
        }
        waitUntil("the MCP reply to \(name)") {
            for request in LeadChannel.takeRequests(stateDirectory: store) {
                shell.handleLeadRequest(request) { text, failed in
                    LeadChannel.respond(.init(id: request.id, text: text, isError: failed), stateDirectory: store)
                }
            }
            return reply.withLock { $0 != nil }
        }
        let data = try XCTUnwrap(reply.withLock { $0 })
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try XCTUnwrap(json["result"] as? [String: Any])
        let content = try XCTUnwrap(result["content"] as? [[String: String]])
        return (try XCTUnwrap(content.first?["text"]), try XCTUnwrap(result["isError"] as? Bool))
    }

    /// What agy's hook leaves once it told `conversations` of the kept `task` their role.
    func tellRole(to conversations: [String], of task: WorkspaceState) throws {
        shell.saveState()
        let told = AgyRoleHook.folder(ofTask: task.id, stateDirectory: Persistence.stateDirectory)
        for conversation in conversations { try Data().write(to: told.appendingPathComponent(conversation)) }
    }

    /// The end of a turn as agy tells it: its Stop hook, then its terminal's word.
    func endAgyTurn(of column: ColumnState, in conversation: String) throws {
        let snapshot = ProcessSnapshot(), pty = try XCTUnwrap(column.pty)
        _ = column.captureAgySession(
            sessionID: conversation, rootSessionID: conversation, at: Date().timeIntervalSince1970, eventName: .stop,
            emitterProcess: try XCTUnwrap(pty.foregroundProcess(snapshot: snapshot)).instance, snapshot: snapshot
        )
        pty.onProgramStatus?(.init(state: .done, kind: nil, message: nil, agent: .agy))
    }

    func recordCodexThread(_ id: String, of workspace: WorkspaceState, in column: ColumnState) {
        shell.sessionLedger.record(AgentSessionObservation(
            agent: .codex, sessionID: id, event: .turnComplete, source: nil, timestamp: Date().timeIntervalSince1970,
            agentProcess: ProcessInstance(pid: 4242, startedAt: 1), name: nil, cwd: workspace.cwd,
            transcriptPath: nil, checkout: nil, pullRequest: nil, workspaceID: workspace.id,
            workspaceTitle: workspace.title, agentUUID: column.agentUUID, columnIndex: workspace.columns.firstIndex { $0 === column }
        ), spaceID: workspace.profileID)
    }

    /// The answer to a request from `workspace`'s column, once it comes,
    /// within `timeout` seconds.
    func callLeadTool(
        _ tool: String, _ arguments: [String: Any] = [:], from workspace: WorkspaceState, agentUUID: String, callerThreadID: String? = nil,
        timeout: TimeInterval = .gitWork, file: StaticString = #filePath, line: UInt = #line
    ) throws -> (text: String, isError: Bool) {
        let json = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: arguments), encoding: .utf8))
        let request = LeadChannel.Request(
            id: UUID().uuidString, tool: tool, arguments: json,
            workspaceID: workspace.id, agentUUID: agentUUID, createdAt: Date().timeIntervalSince1970, callerThreadID: callerThreadID,
            spaceID: workspace.profileID
        )
        final class Answer: @unchecked Sendable {
            var value: (text: String, isError: Bool)?
        }
        let answer = Answer()
        let shell = self.shell
        // From the run loop, as LeadRequestCenter hands requests over.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                shell.handleLeadRequest(request) { text, isError in answer.value = (text, isError) }
            }
        }
        waitUntil("the answer to \(tool)", timeout: timeout, file: file, line: line) { answer.value != nil }
        return try XCTUnwrap(answer.value, file: file, line: line)
    }

    func callLeadTool(
        _ tool: String, _ arguments: [String: Any] = [:], lead: Lead, timeout: TimeInterval = .gitWork,
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> (text: String, isError: Bool) {
        try callLeadTool(tool, arguments, from: lead.workspace, agentUUID: lead.agentUUID, timeout: timeout, file: file, line: line)
    }
}

extension ColumnState {
    /// What the hooks of its `claude`, a stand-in, tell of a turn.
    func takeTurn(_ names: [AgentHookEvent.Name]) throws {
        let pty = try XCTUnwrap(pty), agentUUID = try XCTUnwrap(agentUUID)
        let snapshot = ProcessSnapshot(), process = try XCTUnwrap(pty.foregroundProcess(snapshot: snapshot))
        for name in names {
            let event = AgentHookEvent(
                kind: .claude, name: name, agentUUID: agentUUID, sessionID: agentUUID, emitterProcess: process.instance,
                source: name == .sessionStart ? "startup" : nil, timestamp: Date().timeIntervalSince1970
            )
            if name == .sessionStart { _ = admitClaudeHook(event, foregroundProcess: process, snapshot: snapshot) }
            _ = pty.applyAgentHook(event, isUserFocused: false)
        }
    }
}
