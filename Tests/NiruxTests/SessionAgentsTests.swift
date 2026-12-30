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
        agents.apply(try claude("SubagentStop", listing([("a1", "Read the parser"), ("a3", "Ended just before")], ["agent_id": "a1", "agent_type": "Explore"])))
        XCTAssertEqual(names(agents), ["Check the tests"], "its list is older than the hooks sent meanwhile")
        agents.apply(try claude("SubagentStart", ["agent_id": "a1", "agent_type": "Explore"]))
        XCTAssertEqual(names(agents), ["Check the tests", "Explore"], "a message woke it")
        agents.apply(try claude("Stop", listing([("a1", "Read the parser")])))
        XCTAssertEqual(names(agents), ["Read the parser"], "one stopped by hand sends no SubagentStop")
        agents.apply(try claude("SessionStart", ["source": "compact"]))
        XCTAssertEqual(names(agents), ["Read the parser"])
        agents.apply(try claude("SessionStart", ["source": "clear"]))
        XCTAssertEqual(names(agents), [])
    }

    private let front = ForegroundProcess(instance: ProcessInstance(pid: 1, startedAt: 50), name: "claude", arguments: ["claude"])

    /// A Claude whose turn waits for `a1`, with `a2` in the background.
    private func waiting() throws -> AgentStatusMachine {
        var machine = AgentStatusMachine()
        for event in [
            try claude("UserPromptSubmit", ["prompt": "Compare the parsers", "prompt_id": "p1"], at: 100),
            try claude("SubagentStart", ["agent_id": "a1", "agent_type": "Explore"], at: 101), try claude("PostToolUse", launched("a2", "Check the tests"), at: 102),
        ] { _ = machine.apply(event, isUserFocused: true) }
        return machine
    }

    private func ids(_ machine: AgentStatusMachine) -> [String] { machine.agentsAtWork(foreground: front).map(\.id) }

    func testAnAgentTheTurnWaitsForEndsWithIt() throws {
        let again = try claude("PreToolUse", ["agent_id": "a1", "agent_type": "Explore", "tool_name": "Bash", "tool_use_id": "t"], at: 104)
        for (end, left) in [
            (try claude("Stop", listing([("a2", "Check the tests")]), at: 103), ["a2"]), (try claude("Stop", listing([]), at: 103), []),
            (try claude("StopFailure", at: 103), ["a2"]), (try claude("Notification", ["notification_type": "idle_prompt"], at: 103), ["a2"]),
            // Claude submits a peer's message while a call runs.
            (try claude("UserPromptSubmit", ["prompt": "A message", "prompt_id": "p2"], at: 103), ["a1", "a2"]),
        ] {
            var machine = try waiting()
            XCTAssertEqual(ids(machine), ["a1", "a2"])
            _ = machine.apply(end, isUserFocused: true)
            XCTAssertEqual(ids(machine), left, "\(end.name)")
        }
        var machine = try waiting()
        _ = machine.apply(try claude("UserPromptSubmit", ["prompt": "Again", "prompt_id": "p2"], at: 103), isUserFocused: true)
        _ = machine.apply(again, isUserFocused: true)
        _ = machine.apply(try claude("StopFailure", ["prompt_id": "p1"], at: 105), isUserFocused: true)
        XCTAssertEqual(ids(machine), ["a1", "a2"], "the last turn's failure comes late")
        let next = ForegroundProcess(instance: ProcessInstance(pid: 2, startedAt: 200), name: "claude", arguments: ["claude"])
        XCTAssertEqual(machine.agentsAtWork(foreground: next), [], "another claude's")
        XCTAssertEqual(machine.agentsAtWork(foreground: nil), [])
    }

    /// Claude tells no hook of an Esc, which may also only close a menu.
    func testAnInterruptedTurnTakesTheAgentsItWaitsFor() throws {
        let esc = Data([0x1B])
        var machine = try waiting()
        machine.noteKeystroke(now: Date(timeIntervalSince1970: 103), keys: esc)
        XCTAssertEqual(ids(machine), ["a2"])
        XCTAssertEqual(machine.isMainAtWork, false)
        _ = machine.apply(
            try claude("PostToolUse", ["agent_id": "a1", "agent_type": "Explore", "tool_name": "Bash", "tool_use_id": "t"], at: 104), isUserFocused: true
        )
        XCTAssertEqual(Set(ids(machine)), ["a1", "a2"], "it works on: the turn does")
        XCTAssertEqual(machine.isMainAtWork, true)
        machine.noteKeystroke(now: Date(timeIntervalSince1970: 105), keys: esc)
        _ = machine.apply(try claude("PostToolUseFailure", [
            "agent_id": "a1", "agent_type": "Explore", "tool_name": "Bash", "tool_use_id": "u", "is_interrupt": true,
        ], at: 106), isUserFocused: true)
        XCTAssertEqual(ids(machine), ["a2"], "the call the key cut")

        machine = try waiting()
        _ = machine.apply(try claude("PermissionRequest", [
            "agent_id": "a2", "agent_type": "Explore", "tool_name": "Bash", "tool_input": ["command": "npm test"],
        ], at: 103), isUserFocused: true)
        XCTAssertEqual(machine.waitingDialogs(foreground: front).map(\.agentID), ["a2"])
        machine.noteKeystroke(now: Date(timeIntervalSince1970: 104), keys: esc)
        XCTAssertEqual(ids(machine), ["a1", "a2"], "the key closed a2's dialog")
        _ = machine.apply(try claude("SubagentStop", ["agent_id": "a1", "agent_type": "Explore"], at: 105), isUserFocused: true)
        XCTAssertEqual(machine.isMainAtWork, true)
        XCTAssertEqual(machine.waitingDialogs(foreground: front), [], "answered, though no hook says so")
        XCTAssertEqual(machine.turnInterruptedAt, 104, "what goes on after a sleep still counts it")
    }

    func testASkillRunAsAForkIsNamedAfterItsSkill() throws {
        let folder = try temporaryFolder("forked-skill"), subagents = folder.appending(path: "s/subagents")
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
        try Data(#"{"skillName":"tidy"}"#.utf8).write(to: subagents.appending(path: "agent-a1.forked-skill.json"))
        var agents = SessionAgents()
        agents.apply(try claude("SubagentStart", [
            "agent_id": "a1", "agent_type": "general-purpose", "transcript_path": folder.appending(path: "s.jsonl").path,
        ]))
        agents.endTurn()
        XCTAssertEqual(names(agents), ["/tidy"], "it runs in the background")

        try Data(#"{"skillName":"code-review"}"#.utf8).write(to: subagents.appending(path: "agent-a2.forked-skill.json"))
        let review = try claude("SubagentStart", [
            "agent_id": "a2", "agent_type": "general-purpose", "transcript_path": folder.appending(path: "s.jsonl").path,
        ])
        XCTAssertEqual(review.passes, [.codeReview])
        XCTAssertEqual(review.reviewFork, "a2")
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
        var agents = CodexAgents(process: ProcessInstance(pid: 1, startedAt: 100)).reading(Set(paths), at: 200)
        XCTAssertEqual(agents.atWork.map(\.name), ["read_parser", "Singer"], "a turn a dead codex left open is none of this one's")
        try write([("event_msg", ["type": "task_complete"], 110)], to: URL(fileURLWithPath: paths[1]))
        agents = agents.reading(Set(paths), at: 210)
        XCTAssertEqual(agents.atWork.map(\.name), ["Singer"])
        XCTAssertEqual(agents.seenAtWorkAt, 210, "silent since, but at work")
        try write([("event_msg", ["type": "task_started"], 120)], to: URL(fileURLWithPath: paths[1]))
        agents = agents.reading(Set(paths), at: 220)
        XCTAssertEqual(agents.atWork.map(\.name), ["read_parser", "Singer"], "a follow-up woke it")
        agents = agents.reading(Set(paths.prefix(1)), at: 230)
        XCTAssertEqual(agents.atWork, [], "closed with it")
        XCTAssertEqual(agents.seenAtWorkAt, 220)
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
        for (count, more) in [(9, "1 more agent"), (11, "3 more agents")] {
            let many = (0..<count).map { SidebarAgent(name: "Agent \($0)", state: $0 == 8 ? .needsYou : .working) }
            let open = labels(row(many, isOpen: true)).map(\.stringValue)
            XCTAssertTrue(open.contains("Agent 8"), "it needs the user: \(open)")
            XCTAssertEqual(open.filter { $0.hasPrefix("Agent ") }.count, 8)
            XCTAssertTrue(open.contains(more), "\(open)")
        }
    }
}
