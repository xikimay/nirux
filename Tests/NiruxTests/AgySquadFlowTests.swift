import AppKit
import XCTest
@testable import Nirux

@MainActor
final class AgySquadFlowTests: XCTestCase {
    private func prepare(_ harness: UIFlowHarness, defaultAgent: CodingAgent = .agy) throws -> UIFlowHarness.Lead {
        let shell = harness.shell, lead = try harness.makeLead()
        shell.changeSpaceDefaults(spaceID: lead.space) {
            $0.agent = defaultAgent
            $0.agyLaunchMode = .plan
        }
        let installed = AgentCLIAvailability(claudePath: "claude", codexPath: "codex", agyPath: "agy")
        shell.sideEffects.validateTaskAgent = { selection, env in
            try AgentModels.validate(selection, environment: env, installed: installed) { agent, _, _ in
                XCTAssertEqual(agent, .agy)
                return AgentModels.agyChoices("neon-low\tGemini Neon (Low)")
            }
        }
        let path = try UIFlowHarness.installArgumentRecorder(for: .agy, in: harness.root)
        try "#!/bin/sh\necho '  --no-server   Embedded server'\n".write(toFile: path, atomically: false, encoding: .utf8)
        shell.sideEffects.taskExecutable = { agent, _ in agent == .agy ? path : nil }
        return lead
    }

    @discardableResult
    private func configure(_ harness: UIFlowHarness, overrides: [String: Any] = [:]) throws -> URL {
        let folder = URL(fileURLWithPath: harness.home).appendingPathComponent(".gemini/config")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let executable = folder.appendingPathComponent("Nirux")
        FileManager.default.createFile(atPath: executable.path, contents: nil, attributes: [.posixPermissions: 0o700])
        let server: [String: Any] = ["command": executable.path, "args": ["--hook", "claude", "--mcp"]]
        let config = ["mcpServers": ["nirux": server.merging(overrides) { _, value in value }]]
        let file = folder.appendingPathComponent("mcp_config.json")
        try JSONSerialization.data(withJSONObject: config).write(to: file)
        return file
    }

    private func request(model: String? = nil, mixed: Bool = false) -> [String: Any] {
        var agents = [["name": "Maker", "role": "builds", "agent": "agy"], ["name": "Critic", "role": "reviews"]]
        agents[0]["model"] = model
        if mixed {
            agents[1]["agent"] = "claude"
            agents.append(["name": "Scout", "role": "finds", "agent": "codex"])
        }
        return ["shares": "Launch", "brief": "Check the shop.", "agents": agents]
    }

    func testPreflightRefusesTheWholeGroupAndChecksTheDefault() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, lead = try prepare(harness)
            let before = shell.workspaces.map(\.id), launches = harness.agentLaunches
            @MainActor func refuses(_ message: String, _ arguments: [String: Any]) throws {
                let reply = try harness.callLeadTool(SquadTools.createSquad, arguments, lead: lead)
                XCTAssertTrue(reply.isError && reply.text.contains(message), reply.text)
                XCTAssertEqual(shell.workspaces.map(\.id), before)
                XCTAssertEqual(harness.agentLaunches, launches)
            }
            try refuses("agy mcp add nirux", request(mixed: true))
            try configure(harness, overrides: ["args": ["--version"]])
            try refuses("mcp_config.json", request())
            try configure(harness, overrides: ["disabled": true])
            try refuses("agy mcp enable nirux", request())
            try configure(harness, overrides: ["env": ["NIRUX_AGENT_UUID": "shared"]])
            try refuses("NIRUX_", request())
            try configure(harness, overrides: ["disabledTools": ["say"]])
            try refuses("say", request())
            try configure(harness)
            try refuses("Unknown agy model", request(model: "missing"))
            shell.sideEffects.taskExecutable = { _, _ in "/usr/bin/true" }
            try refuses("--no-server", request())
            shell.sideEffects.validateTaskAgent = { _, _ in throw AgentModels.Refusal("agy isn't installed") }
            try refuses("isn't installed", request())
            XCTAssertNotNil(SquadTools.problem(["shares": "Share", "brief": "Test", "agents": [
                ["name": "A", "role": "makes", "agent": "grok"], ["name": "B", "role": "checks"]
            ]]))
        }
    }

    func testMixedProposalRechecksSetupAndKeepsTheFirstModel() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, lead = try prepare(harness, defaultAgent: .claude)
            shell.setLeadStartsTasks(false, spaceID: lead.space)
            let config = try configure(harness)
            let result = try harness.callLeadTool(SquadTools.createSquad, request(model: "NEON-LOW", mixed: true), lead: lead)
            XCTAssertFalse(result.isError, result.text)
            let sheet = try XCTUnwrap(harness.window.attachedSheet as? NewSquadSheet)
            XCTAssertEqual(sheet.choice?.seats.map(\.agent), [.agy, .claude, .codex])
            XCTAssertEqual(sheet.choice?.seats.first?.model, "neon-low")
            try FileManager.default.removeItem(at: config)
            sheet.createPressed()
            harness.waitUntil("setup explanation") { sheet.problem.stringValue.contains("agy mcp add nirux") }
            XCTAssertFalse(shell.workspaces.contains { $0.squad != nil })
            try configure(harness)
            sheet.createPressed()
            harness.waitUntil("mixed squad") { shell.workspaces.contains { $0.squad != nil } }
            let owner = try XCTUnwrap(shell.workspaces.first { $0.squad != nil })
            let commands = Array(harness.agentLaunches.suffix(3))
            guard commands.count == 3 else { return XCTFail("Expected three launches") }
            XCTAssertEqual(commands.filter { $0.contains("--no-server") }.count, 1)
            XCTAssertTrue(commands[0].contains("--mode plan") && commands[0].contains("--model 'neon-low'"), commands[0])
            XCTAssertTrue(commands[0].contains("-i 'You are Maker") && commands[0].contains("Critic (reviews)"))
            XCTAssertTrue(commands[1].contains("claude") && commands[2].contains("codex"))
            let file = HandoverFile.filename(for: .agy)
            XCTAssertTrue(commands.allSatisfy { $0.contains(file) })
            XCTAssertTrue(try String(contentsOfFile: owner.cwd + "/" + file, encoding: .utf8).contains("Check the shop."))
            XCTAssertFalse(shell.agentCommand(.agy(resume: nil), in: lead.workspace, column: lead.workspace.columns.first,
                                              launchDirectory: lead.workspace.cwd).contains("--no-server"))
        }
    }

    func testNewAndAddedAgentsUseAntigravityFromTheSheets() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            _ = try prepare(harness)
            let config = try configure(harness)
            shell.showNewSquadSheet()
            let sheet = try XCTUnwrap(harness.window.attachedSheet as? NewSquadSheet)
            sheet.shares.stringValue = "Shop"
            sheet.brief.string = "Try it."
            XCTAssertTrue(sheet.rows.allSatisfy { $0.selectedAgent == .agy })
            sheet.createPressed()
            harness.waitUntil("all agy") { shell.workspaces.contains { $0.squad != nil } }
            let owner = try XCTUnwrap(shell.workspaces.first { $0.squad != nil })
            let count = owner.columns.count
            XCTAssertEqual(count, 3)
            XCTAssertTrue(harness.agentLaunches.suffix(count).allSatisfy { $0.contains("--no-server") && $0.contains("--mode plan") })
            shell.showAddAgentSheet(in: owner)
            let add = try XCTUnwrap(harness.window.attachedSheet as? SquadAgentSheet)
            add.row.name.stringValue = "Writer"
            add.row.role.stringValue = "writes"
            XCTAssertEqual(add.seat?.agent, .agy)
            try FileManager.default.removeItem(at: config)
            add.addPressed()
            let content = try XCTUnwrap(add.contentView)
            harness.waitUntil("missing server") {
                UIFlowHarness.descendant(of: content, as: NSTextField.self) { !$0.isHidden && $0.stringValue.contains("mcp_config.json") } != nil
            }
            XCTAssertEqual(owner.columns.count, count)
            try configure(harness)
            add.addPressed()
            harness.waitUntil("new member") { owner.columns.last?.seat?.name == "Writer" }
            let command = try XCTUnwrap(harness.agentLaunches.last)
            XCTAssertTrue(command.contains("--no-server") && command.contains("You are Writer") && command.contains(".agy-handover.md"))
        }
    }

    private func checkRole(of column: ColumnState, in owner: WorkspaceState, session: String) throws {
        let uuid = try XCTUnwrap(column.agentUUID), seat = try XCTUnwrap(column.seat)
        let env = owner.terminalEnvironment(agentUUID: uuid)
        let context = NiruxMCPServer.Context(workingDirectory: owner.cwd, environment: env,
                                             stateDirectory: Persistence.stateDirectory, claudeProjects: Persistence.stateDirectory)
        XCTAssertEqual(env["NIRUX_AGENT_UUID"], uuid)
        XCTAssertTrue(context.appToolDefinitions.contains { $0["name"] as? String == SquadTools.say })
        XCTAssertTrue(context.listing.squadRole?.contains(seat.name) == true)
        let payload = ["hookEventName": "PreInvocation", "conversationId": session]
        let told = try XCTUnwrap(AgyRoleHook.output(payload: payload, environment: env, launch: ["agy", "--no-server"], after: nil))
        let role = String(decoding: told, as: UTF8.self)
        XCTAssertTrue(role.contains(seat.name) && role.contains(seat.role) && role.contains("say"), role)
        XCTAssertFalse(role.contains(ResidentTools.wakeMe))
        XCTAssertNil(AgyRoleHook.output(payload: payload, environment: env, launch: ["agy"], after: nil))
    }

    private func finishTurn(in column: ColumnState, session: String, _ harness: UIFlowHarness) throws {
        column.pty?.onProgramStatus?(.init(state: .working, kind: nil, message: nil, agent: .agy))
        try harness.endAgyTurn(of: column, in: session)
    }

    func testTwoAntigravityMembersShareTheFolderButKeepTheirOwnRolesAndMail() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, lead = try prepare(harness)
            try configure(harness)
            let result = try harness.callLeadTool(SquadTools.createSquad, request(), lead: lead)
            XCTAssertFalse(result.isError, result.text)
            let owner = try XCTUnwrap(shell.workspaces.first { $0.squad != nil })
            let maker = try XCTUnwrap(owner.columns.first), critic = try XCTUnwrap(owner.columns.last)
            XCTAssertEqual(maker.launchDirectory, owner.cwd)
            XCTAssertEqual(critic.launchDirectory, owner.cwd)
            let sender = try XCTUnwrap(maker.agentUUID), receiver = try XCTUnwrap(critic.agentUUID)
            XCTAssertNotEqual(sender, receiver)
            let first = UUID().uuidString, second = UUID().uuidString
            let a = AgentStandIn(), b = AgentStandIn()
            defer { a.remove(); b.remove() }
            for (column, stand, session) in [(maker, a, first), (critic, b, second)] {
                try checkRole(of: column, in: owner, session: session)
                column.onAgentAttention = { _ in }
                stand.launch(in: column, as: .agy, arguments: ["--no-server", "--mode", "plan", "--model", "neon-low"])
                harness.waitUntil("Antigravity running in \(session)") { column.pty?.runningAgent(snapshot: harness.shownReading()) == .agy }
                try finishTurn(in: column, session: session, harness)
            }
            @MainActor func say(_ text: String, to: String, by uuid: String, in workspace: WorkspaceState) throws -> Bool {
                let reply = try harness.callResidentMCPTool(SquadTools.say, ["text": text, "to": to], from: workspace,
                                                            agentUUID: uuid, thread: uuid == sender ? first : second, by: .agy)
                return !reply.isError
            }
            let wrong = try harness.callResidentMCPTool(SquadTools.say, ["text": "Other seat", "to": "everyone"],
                                                         from: owner, agentUUID: sender, thread: second, by: .agy)
            XCTAssertTrue(wrong.isError)
            XCTAssertTrue(try say("Check the cart", to: "Critic", by: sender, in: owner))
            harness.waitUntil("Critic receives the message") {
                shell.typeMissionMessages()
                return b.input.contains("Maker → you: “Check the cart”") && owner.squad?.member(receiver)?.mail == nil
            }
            XCTAssertFalse(a.typed.contains("Check the cart"))
            try finishTurn(in: critic, session: second, harness)
            XCTAssertTrue(try say("Which currency?", to: "user", by: receiver, in: owner))
            XCTAssertFalse(try say("Which country?", to: "user", by: sender, in: owner))
            XCTAssertEqual(owner.squad?.messages.map(\.from), [.member("Maker"), .member("Critic")])
            XCTAssertTrue(shell.sayToSquad("Euro", answering: .member("Critic"), in: owner))
            harness.waitUntil("one reply") {
                shell.typeMissionMessages()
                return b.input.contains("Euro") && owner.squad?.member(receiver)?.mail == nil
            }
            try finishTurn(in: critic, session: second, harness)
            for _ in 0..<Squad.longestTalk { XCTAssertTrue(try say("News", to: "everyone", by: sender, in: owner)) }
            XCTAssertTrue(owner.squad?.isHeld == true)
            XCTAssertFalse(b.typed.contains("News"))
            shell.letSquadGoOn(owner)
            critic.pty?.onProgramStatus?(.init(state: .working, kind: nil, message: nil, agent: .agy))
            XCTAssertTrue(try say("After relaunch", to: "Critic", by: sender, in: owner))
            let pending = try XCTUnwrap(owner.squad?.member(receiver)?.mail)
            XCTAssertTrue(shell.saveState())
            let saved = try XCTUnwrap(Persistence.load()?.workspaces.first { $0.id == owner.id })
            XCTAssertEqual(saved.columns.map(\.agySessionID), [first, second])
            let resumed = AgentStandIn()
            defer { resumed.remove() }
            var commands: [String: String] = [:]
            shell.sideEffects.startRestoredAgent = { column, command, launch in
                guard let id = column.agentUUID else { return }
                commands[id] = command
                guard id == receiver, let session = launch.sessionID else { return }
                column.onAgentAttention = { _ in }
                resumed.launch(in: column, as: .agy, arguments: ["--no-server", "--conversation", session])
            }
            shell.pendingLeadNotices.removeAll()
            shell.workspaces.flatMap(\.columns).forEach { $0.pty?.markClosed() }
            shell.restoreState()
            let restored = try XCTUnwrap(shell.workspaces.first { $0.id == owner.id })
            let column = try XCTUnwrap(restored.columns.first { $0.agentUUID == receiver })
            let command = try XCTUnwrap(commands[receiver])
            XCTAssertTrue(command.contains("--no-server") && command.contains("--conversation '\(second)'") && command.contains("--mode plan"), command)
            XCTAssertTrue(command.contains("--model 'neon-low'"), command)
            harness.waitUntil("restored Critic") { column.pty?.runningAgent(snapshot: harness.shownReading()) == .agy }
            column.pty?.onProgramStatus?(.init(state: .idle, kind: nil, message: nil, agent: .agy))
            harness.waitUntil("delivered after relaunch") {
                shell.typeMissionMessages()
                return resumed.input.contains("After relaunch") && restored.squad?.member(receiver)?.read == pending.upTo
            }
            try finishTurn(in: column, session: second, harness)
            shell.sendSquadMailAgain(in: restored)
            shell.typeMissionMessages()
            XCTAssertEqual(resumed.input.components(separatedBy: "After relaunch").count, 2)
            XCTAssertFalse(shell.pendingLeadNotices.contains { $0.id == pending.id })
            XCTAssertTrue(try say("Checked", to: "everyone", by: receiver, in: restored))
            let index = try XCTUnwrap(restored.columns.firstIndex { $0 === column })
            restored.closeColumn(at: index)
            XCTAssertFalse(try say("Late", to: "everyone", by: receiver, in: restored))
            XCTAssertEqual(restored.squad?.messages.last?.text, "Checked")
        }
    }

    func testMissingConversationNeverContinuesASiblingsSession() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, lead = try prepare(harness)
            try configure(harness)
            let result = try harness.callLeadTool(SquadTools.createSquad, request(), lead: lead)
            XCTAssertFalse(result.isError, result.text)
            let owner = try XCTUnwrap(shell.workspaces.first { $0.squad != nil })
            let column = try XCTUnwrap(owner.columns.first), id = try XCTUnwrap(column.agentUUID)
            let stand = AgentStandIn(), other = AgentStandIn()
            defer { stand.remove(); other.remove() }
            let critic = try XCTUnwrap(owner.columns.last)
            other.launch(in: critic, as: .agy, arguments: ["--no-server"])
            harness.waitUntil("Critic running") { critic.pty?.runningAgent(snapshot: harness.shownReading()) == .agy }
            try harness.endAgyTurn(of: critic, in: UUID().uuidString)
            stand.launch(in: column, as: .agy, arguments: ["--no-server", "--mode", "plan"])
            harness.waitUntil("no session yet") { column.pty?.runningAgent(snapshot: harness.shownReading()) == .agy }
            XCTAssertTrue(shell.saveState())
            var resumed: String?
            shell.sideEffects.startRestoredAgent = { column, command, _ in
                if column.agentUUID == id { resumed = command }
            }
            shell.workspaces.flatMap(\.columns).forEach { $0.pty?.markClosed() }
            shell.restoreState()
            let restored = try XCTUnwrap(shell.workspaces.first { $0.id == owner.id })
            let maker = try XCTUnwrap(restored.columns.first { $0.agentUUID == id })
            if maker.deferredAgent != nil { XCTAssertTrue(shell.resumeDeferredAgent(maker, in: restored)) }
            let command = try XCTUnwrap(resumed)
            XCTAssertFalse(command.contains("--continue") || command.contains("--conversation"))
            XCTAssertTrue(command.contains("--no-server") && command.contains("You are Maker") && command.contains(".agy-handover.md"))
        }
    }
}
