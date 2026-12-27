import AppKit
import XCTest
@testable import Nirux

/// The agents one session runs: what each CLI tells of them, and their row.
@MainActor
final class SessionAgentsTests: XCTestCase {
    private func claude(_ hook: String, _ payload: [String: Any] = [:], at now: TimeInterval = 100) throws -> AgentHookEvent {
        try XCTUnwrap(AgentHookEvent(
            kind: .claude, payload: payload.merging(["hook_event_name": hook, "session_id": "s"]) { $1 }, env: ["NIRUX_AGENT_UUID": "u"], now: now
        ))
    }

    private func launched(_ id: String, _ description: String) -> [String: Any] {
        [
            "tool_name": "Agent", "tool_input": ["description": description, "prompt": "…", "subagent_type": "Explore"],
            "tool_response": ["isAsync": true, "status": "async_launched", "agentId": id, "description": description],
        ]
    }

    private func listing(_ tasks: [(id: String, description: String)], _ more: [String: Any] = [:]) -> [String: Any] {
        more.merging(["background_tasks": tasks.map {
            ["id": $0.id, "type": "subagent", "status": "running", "description": $0.description, "agent_type": "Explore"]
        } + [["id": "b1", "type": "shell", "status": "running", "description": "Sleep", "command": "sleep 25"]]]) { $1 }
    }

    private func names(_ agents: SessionAgents) -> [String?] { agents.atWork.map { $0.name ?? $0.type } }

    /// As Claude Code 2.1.358 sends them.
    func testClaudesHooksTellTheAgentsAtWork() throws {
        var agents = SessionAgents()
        agents.apply(try claude("SubagentStart", ["agent_id": "a1", "agent_type": "Explore"]))
        XCTAssertEqual(names(agents), ["Explore"], "its start gives a type only")
        agents.apply(try claude("PostToolUse", launched("a1", "Read the parser")))
        agents.apply(try claude("PostToolUse", launched("a2", "Check the tests")))
        agents.apply(try claude("SubagentStart", ["agent_id": "a2", "agent_type": "Explore"]))
        XCTAssertEqual(names(agents), ["Read the parser", "Check the tests"], "whichever hook comes first")

        agents.apply(try claude("Stop", listing([("a1", "Read the parser"), ("a2", "Check the tests")])))
        XCTAssertEqual(names(agents), ["Read the parser", "Check the tests"], "they outlive the turn; a shell is no agent")
        agents.apply(try claude("SubagentStop", listing([("a1", ""), ("a2", "Check the tests")], ["agent_id": "side", "agent_type": ""])))
        XCTAssertEqual(names(agents), ["Read the parser", "Check the tests"], "Claude's own side agent")
        agents.apply(try claude("SubagentStop", listing([("a1", "Read the parser"), ("a2", "Check the tests")], ["agent_id": "a1"])))
        XCTAssertEqual(names(agents), ["Check the tests"], "the list still holds the one that stops")
        agents.apply(try claude("SubagentStart", ["agent_id": "a1", "agent_type": "Explore"]))
        XCTAssertEqual(names(agents), ["Check the tests", "Explore"], "a message woke it")
        agents.apply(try claude("Stop", listing([("a1", "Read the parser")])))
        XCTAssertEqual(names(agents), ["Read the parser"], "one stopped by hand sends no SubagentStop")
        agents.apply(try claude("SessionStart", ["source": "compact"]))
        XCTAssertEqual(names(agents), ["Read the parser"])
        agents.apply(try claude("SessionStart", ["source": "clear"]))
        XCTAssertEqual(names(agents), [])
    }

    func testAnAgentTheTurnWaitsForEndsWithIt() throws {
        let start = try claude("SubagentStart", ["agent_id": "a1", "agent_type": "Explore"])
        for end in [
            try claude("Stop"), try claude("Stop", listing([])), try claude("StopFailure"), try claude("Notification", ["notification_type": "idle_prompt"]),
            try claude("UserPromptSubmit", ["prompt": "Another thing"]),
        ] {
            var agents = SessionAgents()
            agents.apply(start)
            agents.apply(try claude("PreToolUse", ["agent_id": "a1", "tool_name": "Bash", "tool_use_id": "t"]))
            XCTAssertEqual(names(agents), ["Explore"])
            agents.apply(end)
            XCTAssertEqual(names(agents), [], "\(end.name)")
        }
    }

    /// Claude tells no hook of an Esc.
    func testAnInterruptedTurnTakesItsAgentsWithIt() throws {
        let front = ForegroundProcess(instance: ProcessInstance(pid: 1, startedAt: 50), name: "claude", arguments: ["claude"])
        var machine = AgentStatusMachine()
        func hears(_ hook: String, _ payload: [String: Any] = [:], at now: TimeInterval) throws {
            _ = machine.apply(try claude(hook, payload, at: now), isUserFocused: true)
        }
        try hears("UserPromptSubmit", ["prompt": "Compare the parsers"], at: 100)
        try hears("SubagentStart", ["agent_id": "a1", "agent_type": "Explore"], at: 101)
        try hears("PostToolUse", launched("a2", "Check the tests"), at: 102)
        XCTAssertEqual(machine.agentsAtWork(foreground: front).map(\.id), ["a1", "a2"])
        machine.noteInterruptSent(now: 103)
        XCTAssertEqual(machine.agentsAtWork(foreground: front).map(\.id), ["a2"], "the turn waited for a1")
        XCTAssertEqual(machine.isMainAtWork, false)
        try hears("SubagentStart", ["agent_id": "a3", "agent_type": "Explore"], at: 104)
        XCTAssertEqual(machine.agentsAtWork(foreground: front).map(\.id), ["a2", "a3"], "woken by another while the main one rests")
        let next = ForegroundProcess(instance: ProcessInstance(pid: 2, startedAt: 200), name: "claude", arguments: ["claude"])
        XCTAssertEqual(machine.agentsAtWork(foreground: next), [], "another claude's")
        XCTAssertEqual(machine.agentsAtWork(foreground: nil), [])
    }

    func testASkillRunAsAForkIsNamedAfterItsSkill() throws {
        let folder = try temporaryFolder("forked-skill"), subagents = folder.appending(path: "s/subagents")
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
        try Data(#"{"skillName":"tidy"}"#.utf8).write(to: subagents.appending(path: "agent-a1.forked-skill.json"))
        var agents = SessionAgents()
        agents.apply(try claude("SubagentStart", [
            "agent_id": "a1", "agent_type": "general-purpose", "transcript_path": folder.appending(path: "s.jsonl").path,
        ]))
        agents.apply(try claude("StopFailure"))
        XCTAssertEqual(names(agents), ["/tidy"], "it runs in the background")
    }

    /// As agy 1.6.4 sends them.
    func testAntigravitysHooksTellTheAgentsAtWork() throws {
        func agy(_ hook: String, _ conversation: String, _ payload: [String: Any] = [:]) -> AgentHookEvent? {
            AgentHookEvent(
                kind: .agy, payload: payload.merging(["hookEventName": hook, "conversationId": conversation, "rootConversationId": "c0"]) { $1 },
                env: ["NIRUX_AGENT_UUID": "u"], now: 100
            )
        }
        let invoked: [String: Any] = [
            "toolCall": ["name": "invoke_subagent", "args": ["TypeName": "reader", "Role": "Parser Reader", "Prompt": "…"]],
            "result": "Created the following subagent:\n{\n  \"conversationId\":  \"c1\",\n  \"logAbsoluteUri\":  \"file:///x\"\n}",
        ]
        var agents = SessionAgents()
        agents.apply(try XCTUnwrap(agy("PostToolUse", "c0", invoked)))
        agents.apply(try XCTUnwrap(agy("SessionStart", "c1")))
        XCTAssertEqual(names(agents), ["Parser Reader"])
        agents.apply(try XCTUnwrap(agy("Stop", "c0", ["fullyIdle": false])))
        XCTAssertNil(agy("Stop", "c1", ["fullyIdle": false]), "work of its own goes on: it takes another turn")
        XCTAssertEqual(names(agents), ["Parser Reader"])
        agents.apply(try XCTUnwrap(agy("Stop", "c1", ["fullyIdle": true])))
        XCTAssertEqual(names(agents), [])
        agents.apply(try XCTUnwrap(agy("SessionStart", "c2")))
        agents.apply(try XCTUnwrap(agy("Stop", "c0", ["fullyIdle": true])))
        XCTAssertEqual(names(agents), [], "nothing works any more")
        XCTAssertNil(agy("PostToolUse", "c0", ["toolCall": ["name": "read_file"], "result": "…"]))
    }

    /// As Codex 0.180 writes them.
    func testCodexsRolloutsTellTheAgentsAtWork() throws {
        let folder = try temporaryFolder("codex-agents")
        func rollout(_ name: String, source: Any, _ events: [(String, TimeInterval)]) throws -> String {
            let url = folder.appending(path: "rollout-2026-12-27T10-00-0\(name).jsonl")
            try write([("session_meta", ["id": name, "source": source], 90)] + events.map { ("event_msg", ["type": $0.0], $0.1) }, to: url)
            return url.path
        }
        func agent(_ path: String?, nickname: String) -> [String: Any] {
            ["subagent": ["thread_spawn": ["parent_thread_id": "0", "depth": 1, "agent_path": path as Any, "agent_nickname": nickname] as [String: Any]]]
        }
        let paths = [
            try rollout("0", source: "cli", [("task_started", 101)]),
            try rollout("1", source: agent("/root/read_parser", nickname: "Fermat"), [("task_started", 102)]),
            try rollout("2", source: agent(nil, nickname: "Singer"), [("task_started", 103)]),
            try rollout("3", source: agent("/root/old", nickname: "Kant"), [("task_started", 50)]),
        ]
        var agents = CodexAgents(process: ProcessInstance(pid: 1, startedAt: 100)).reading(Set(paths))
        XCTAssertEqual(agents.atWork.map(\.name), ["read_parser", "Singer"], "a turn a dead codex left open is none of this one's")
        try write([("event_msg", ["type": "task_complete"], 110)], to: URL(fileURLWithPath: paths[1]))
        agents = agents.reading(Set(paths))
        XCTAssertEqual(agents.atWork.map(\.name), ["Singer"])
        try write([("event_msg", ["type": "task_started"], 120)], to: URL(fileURLWithPath: paths[1]))
        XCTAssertEqual(agents.reading(Set(paths)).atWork.map(\.name), ["read_parser", "Singer"], "a follow-up woke it")
        XCTAssertEqual(agents.reading(Set(paths.prefix(1))).atWork, [], "closed with it")
    }

    private func write(_ lines: [(type: String, payload: [String: Any], at: TimeInterval)], to url: URL) throws {
        var data = (try? Data(contentsOf: url)) ?? Data()
        for line in lines {
            let stamp = Date(timeIntervalSince1970: line.at).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            data += try JSONSerialization.data(withJSONObject: ["timestamp": stamp, "type": line.type, "payload": line.payload]) + Data("\n".utf8)
        }
        try data.write(to: url)
    }

    // MARK: - The row

    private func agents(_ states: SidebarAgent.State...) -> [SidebarAgent] {
        zip(["Main agent", "Read the parser", "Check the tests"], states).map { SidebarAgent(name: $0, state: $1) }
    }

    private func row(_ agents: [SidebarAgent], isOpen: Bool = false) -> WorkspaceInfo {
        var column = ColumnInfo(
            index: 0, processName: "claude", abbreviatedCwd: "~/app", isFocused: true, isWebView: false, webTitle: nil, terminalTitle: nil,
            agentStatus: .working, isEditor: false, editorFileName: nil
        )
        column.agents = agents
        return WorkspaceInfo(
            id: "ws", index: 0, title: "Import CSV files", profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: 1,
            focusedColumn: 0, gitBranch: "feat/import", notification: nil, isActive: isOpen, columns: [column], prInfo: nil, diffStats: nil,
            purpose: nil, nextStep: nil, blocker: nil, phase: .active, lastSummary: nil, lastActivityAt: nil
        )
    }

    private func labels(_ info: WorkspaceInfo, width: CGFloat = 260) -> [NSTextField] {
        SidebarWorkspaceCardRenderer(workspace: info, sidebarWidth: width, yOffset: 500).render().views.compactMap { $0 as? NSTextField }
    }

    func testTheClosedRowCountsItsAgentsAndTheOpenOneListsThem() throws {
        let several = agents(.atRest, .working, .needsYou)
        let count = try XCTUnwrap(labels(row(several)).first { $0.stringValue.hasSuffix("1/3") })
        XCTAssertEqual(count.toolTip, "3 agents, 1 at work")
        XCTAssertEqual(count.accessibilityLabel(), "3 agents, 1 at work")
        XCTAssertFalse(labels(row(several)).contains { $0.stringValue == "Read the parser" })

        let open = labels(row(several, isOpen: true), width: 240)
        XCTAssertFalse(open.contains { $0.stringValue.hasSuffix("1/3") })
        for (name, state) in [("Main agent", "at rest"), ("Read the parser", "working"), ("Check the tests", "needs you")] {
            let label = try XCTUnwrap(open.first { $0.stringValue == name })
            XCTAssertEqual(label.accessibilityLabel(), "\(name), \(state)")
            XCTAssertTrue(open.contains { $0.stringValue == state && $0.frame.minX >= label.frame.maxX }, "\(state) beside \(name)")
        }
    }

    func testAMainAgentAloneLeavesItsRowAsItWas() {
        XCTAssertEqual(SidebarAgent.session(started: [], waiting: [], main: .working), [])
        for isOpen in [false, true] {
            let words = labels(row([], isOpen: isOpen)).map(\.stringValue)
            XCTAssertFalse(words.contains { $0.contains("/3") || $0 == "Main agent" }, "\(words)")
        }
    }

    func testALongListEndsWithHowManyMore() {
        let many = (0..<11).map { SidebarAgent(name: "Agent \($0)", state: .working) }
        let open = labels(row(many, isOpen: true)).map(\.stringValue)
        XCTAssertEqual(open.filter { $0.hasPrefix("Agent ") }.count, 8)
        XCTAssertTrue(open.contains("3 more agents"))
    }
}
