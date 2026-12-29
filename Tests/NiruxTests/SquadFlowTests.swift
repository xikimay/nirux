import AppKit
import XCTest
@testable import Nirux

/// A squad in a real window on throwaway state, its agents stand-ins
/// (docs/design/squads.md).
@MainActor
final class SquadFlowTests: XCTestCase {
    private static let agents = [
        ["name": "Maker", "role": "builds the pages"], ["name": "Critic", "role": "tries to break them"],
        ["name": "Scout", "role": "finds what shoppers ask"],
    ]

    /// The Lead opens it; `standIns` run in its terminals, by name.
    private func openSquad(
        _ harness: UIFlowHarness, agents: [[String: String]] = agents, standIns: Bool = false
    ) throws -> (squad: WorkspaceState, lead: UIFlowHarness.Lead, claudes: [String: AgentStandIn]) {
        let shell = harness.shell, lead = try harness.makeLead()
        var claudes: [AgentStandIn] = []
        if standIns {
            shell.sideEffects.runAgentLaunch = { column, _, agent, _, _, _ in
                let claude = AgentStandIn()
                self.addTeardownBlock { claude.remove() }
                claudes.append(claude)
                claude.launch(in: column, as: agent ?? .claude)
            }
        }
        let answer = try harness.callLeadTool(
            SquadTools.createSquad, ["shares": "Online shop", "brief": "Make the shop sell.", "agents": agents], lead: lead
        )
        XCTAssertFalse(answer.isError, answer.text)
        let squad = try XCTUnwrap(shell.workspaces.first { $0.squad != nil })
        if standIns {
            for column in squad.columns {
                column.onAgentAttention = { _ in }
                let pty = try XCTUnwrap(column.pty)
                harness.waitUntil("its agent") { pty.runningAgent(snapshot: harness.shownReading()) == .claude }
                try takeTurn(column, [.sessionStart, .userPromptSubmit, .stop])
            }
        }
        return (squad, lead, Dictionary(uniqueKeysWithValues: zip(agents.compactMap { $0["name"] }, claudes)))
    }

    private func takeTurn(_ column: ColumnState, _ names: [AgentHookEvent.Name]) throws {
        let pty = try XCTUnwrap(column.pty), agentUUID = try XCTUnwrap(column.agentUUID)
        let snapshot = ProcessSnapshot(), process = try XCTUnwrap(pty.foregroundProcess(snapshot: snapshot))
        for name in names {
            let event = AgentHookEvent(
                kind: .claude, name: name, agentUUID: agentUUID, sessionID: agentUUID, emitterProcess: process.instance,
                source: name == .sessionStart ? "startup" : nil, timestamp: Date().timeIntervalSince1970
            )
            if name == .sessionStart { _ = column.admitClaudeHook(event, foregroundProcess: process, snapshot: snapshot) }
            _ = pty.applyAgentHook(event, isUserFocused: false)
        }
    }

    private func say(_ text: String, to: String, from name: String, in squad: WorkspaceState, _ harness: UIFlowHarness, yesNo: Bool = false) throws -> (text: String, isError: Bool) {
        let member = try XCTUnwrap(squad.squad?.member(named: name))
        return try harness.callResidentMCPTool(
            SquadTools.say, ["to": to, "text": text, "yes_or_no": yesNo], from: squad, agentUUID: member.agentUUID, thread: member.agentUUID
        )
    }

    private func info(of squad: WorkspaceState, _ harness: UIFlowHarness) throws -> WorkspaceInfo {
        harness.shell.updateSidebar()
        return try XCTUnwrap(harness.shell.sidebar.lastInfos.first { $0.id == squad.id })
    }

    /// One row of terminals beside the thread, each agent told who it is and who the others are.
    func testTheLeadOpensASquad() throws {
        try UIFlowHarness.run { harness in
            let (squad, lead, _) = try openSquad(harness)
            let shell = harness.shell
            XCTAssertEqual(squad.title, "Online shop")
            XCTAssertEqual(squad.columns.map { $0.seat?.name }, ["Maker", "Critic", "Scout"])
            XCTAssertEqual(harness.agentLaunches.suffix(3).count, 3)
            for (launch, name) in zip(harness.agentLaunches.suffix(3), ["Maker", "Critic", "Scout"]) {
                XCTAssertTrue(launch.contains("You are \(name)"), launch)
                XCTAssertTrue(launch.contains(HandoverFile.filename(for: .claude)), launch)
            }
            let handover = squad.cwd + "/" + HandoverFile.filename(for: .claude)
            XCTAssertTrue(try String(contentsOfFile: handover, encoding: .utf8).contains("Make the shop sell."))
            XCTAssertEqual(try harness.callLeadTool(SquadTools.say, ["to": "Maker", "text": "Hi"], lead: lead).isError, true, "not in it")
            XCTAssertEqual(LeadTools.problem(tool: LeadTools.startTask, arguments: ["description": "Sell", "agents": []]), "agents is create_squad's.")
            @MainActor func tools(of agentUUID: String?, in workspace: WorkspaceState) -> [String] {
                NiruxMCPServer.Context(
                    workingDirectory: workspace.cwd, environment: [
                        "NIRUX_WORKSPACE_ID": workspace.id, "NIRUX_AGENT_UUID": agentUUID ?? "", "NIRUX_LAUNCH_ID": "test",
                        LeadChannel.environmentKey: workspace.isLead ? "1" : "",
                    ], stateDirectory: Persistence.stateDirectory, claudeProjects: URL(fileURLWithPath: harness.home)
                ).appToolDefinitions.compactMap { $0["name"] as? String }.filter(SquadTools.names.contains)
            }
            harness.waitUntil("its agents' tools") { tools(of: squad.columns.first?.agentUUID, in: squad) == [SquadTools.say] }
            XCTAssertEqual(tools(of: lead.agentUUID, in: lead.workspace), [SquadTools.createSquad])
            shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0 === squad }))
            shell.relayout(animated: false)
            let thread = try XCTUnwrap(squad.thread)
            XCTAssertGreaterThan(thread.frame.width, 300)
            XCTAssertEqual(thread.frame.maxX + squad.rowWidth(in: shell.workspaceViewportSize.width), shell.workspaceViewportSize.width, accuracy: 1)
            XCTAssertEqual(Set(squad.columnFrames.map(\.minY)).count, 1, "one row")
        }
    }

    /// A message reaches only whom it is for, in their prompt; its sender's row says it.
    func testWhatAnAgentSaysReachesTheOther() throws {
        try UIFlowHarness.run { harness in
            let (squad, _, claudes) = try openSquad(harness, standIns: true)
            XCTAssertTrue(try say("Hi", to: "Nobody", from: "Maker", in: squad, harness).isError)
            XCTAssertFalse(try say("The cart page is up. Break it?", to: "Critic", from: "Maker", in: squad, harness).isError)
            let critic = try XCTUnwrap(claudes["Critic"])
            harness.waitUntil("the message in its prompt") {
                harness.shell.typeMissionMessages()
                return critic.input.contains("Maker → you: The cart page is up. Break it?")
            }
            XCTAssertEqual(claudes["Scout"]?.input, "")
            XCTAssertEqual(claudes["Maker"]?.input, "")
            XCTAssertEqual(try info(of: squad, harness).rowSummary.status.text, "Maker: The cart page is up. Break it?")
            // The end of its turn is no news: the row still tells what was said.
            try takeTurn(try XCTUnwrap(squad.columns.last), [.userPromptSubmit, .stop])
            let row = try info(of: squad, harness)
            XCTAssertEqual(row.rowSummary.status.text, "Maker: The cart page is up. Break it?")
            XCTAssertNil(row.columns.last?.attention)
        }
    }

    /// Its question goes to the user's row as a Mission's does; the answer, from there, reaches who asked.
    func testAQuestionToTheUserIsAnsweredFromItsRow() throws {
        try UIFlowHarness.run { harness in
            let (squad, _, claudes) = try openSquad(harness, standIns: true)
            let shell = harness.shell
            XCTAssertFalse(try say("Can I publish the cart?", to: "user", from: "Maker", in: squad, harness, yesNo: true).isError)
            let question = try XCTUnwrap(shell.squadQuestion(in: squad)?.question)
            XCTAssertEqual(question.text, "Can I publish the cart?")
            let row = try info(of: squad, harness)
            XCTAssertEqual(row.columns.first?.missionQuestion?.questionID, question.questionID)
            shell.focusWorkspace(id: squad.id, column: 0)
            XCTAssertTrue(squad.isThreadFocused, "it is answered in the thread")
            XCTAssertTrue(shell.acceptMissionRecommendation(question.questionID))
            XCTAssertNil(shell.squadQuestion(in: squad))
            XCTAssertFalse(shell.answerMissionQuestion(question.questionID, text: "No"), "already answered")
            harness.waitUntil("the answer in its prompt") {
                shell.typeMissionMessages()
                return claudes["Maker"]?.input.contains("the user → you: Yes.") == true
            }
        }
    }

    /// ⌘← from the first terminal goes to the thread, ⌘→ back; what is typed goes there.
    func testTheKeyboardGoesFromTheThreadToTheRow() throws {
        try UIFlowHarness.run { harness in
            let (squad, _, _) = try openSquad(harness)
            let shell = harness.shell
            shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0 === squad }))
            let thread = try XCTUnwrap(squad.thread)
            XCTAssertTrue(squad.isThreadFocused)
            XCTAssertNotNil(thread.field.currentEditor(), "the user writes at once")
            shell.focusColumn(.right)
            XCTAssertFalse(squad.isThreadFocused)
            XCTAssertEqual(squad.focusedIndex, 0)
            XCTAssertNil(thread.field.currentEditor())
            XCTAssertFalse(thread.isFocused)
            shell.focusColumn(.right)
            XCTAssertEqual(squad.focusedIndex, 1)
            shell.focusColumn(.left)
            shell.focusColumn(.left)
            XCTAssertTrue(squad.isThreadFocused)
            XCTAssertNotNil(thread.field.currentEditor())
            shell.closeActiveColumn()
            XCTAssertEqual(squad.columns.filter { !$0.isClosing }.count, 3, "⌘W in the thread closes no agent")
            let scout = try XCTUnwrap(squad.squad?.member(named: "Scout"))
            thread.onOpen(scout.agentUUID)
            XCTAssertEqual(squad.focusedIndex, 2)
            XCTAssertTrue(squad.showsColumn(at: 2), "the row scrolled to it")
        }
    }

    /// Keys go to what is being written: Return sends it, ⌘← moves in it; empty, ⌘→ goes to the row.
    func testKeysInTheThread() throws {
        try UIFlowHarness.run { harness in
            let (squad, _, _) = try openSquad(harness)
            let shell = harness.shell
            shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0 === squad }))
            let thread = try XCTUnwrap(squad.thread)
            try harness.withApp {
                let app = try XCTUnwrap(NSApp.delegate as? NiruxApp)
                @MainActor func press(_ characters: String, _ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags = []) throws {
                    let event = try XCTUnwrap(NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: harness.window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                        isARepeat: false, keyCode: keyCode
                    ))
                    if let left = app.routeMainWindowKey(event) { harness.window.firstResponder?.keyDown(with: left) }
                }
                harness.type("@critic look", into: thread.field)
                try press("\u{F702}", 0x7B, [.command, .numericPad, .function])
                XCTAssertTrue(squad.isThreadFocused)
                XCTAssertEqual(thread.field.currentEditor()?.selectedRange.location, 0)
                try press("\r", 0x24)
                XCTAssertEqual(thread.field.stringValue, "")
                XCTAssertEqual(squad.squad?.messages.map(\.text), ["look"])
                XCTAssertEqual(squad.squad?.messages.last?.to, .member("Critic"))
                try press("\u{F703}", 0x7C, [.command, .numericPad, .function])
                XCTAssertFalse(squad.isThreadFocused)
                try press("\u{F702}", 0x7B, [.command, .numericPad, .function])
                XCTAssertTrue(squad.isThreadFocused)
            }
        }
    }

    /// A relaunch brings back its members, their thread, and what was on its way.
    func testASquadComesBackAfterARelaunch() throws {
        try UIFlowHarness.run { harness in
            let (squad, _, _) = try openSquad(harness)
            XCTAssertFalse(try say("The cart page is up.", to: "Critic", from: "Maker", in: squad, harness).isError)
            let saved = try XCTUnwrap(harness.shell.persistedState().workspaces.first { $0.id == squad.id })
            let data = try JSONEncoder().encode(saved)
            let read = try JSONDecoder().decode(PersistedWorkspace.self, from: data)
            XCTAssertEqual(read.squad, squad.squad)
            XCTAssertNotNil(read.squad?.member(named: "Critic")?.mail)
        }
    }

    /// New Squad…: what Nirux suggests, changed, starts; without a name or a role, nothing does.
    func testTheSheetOpensASquad() throws {
        try UIFlowHarness.run { harness in
            _ = try harness.makeLead()
            harness.shell.showNewSquadSheet()
            let sheet = try XCTUnwrap(harness.window.attachedSheet as? NewSquadSheet)
            XCTAssertNil(sheet.choice, "nothing is shared yet")
            sheet.shares.stringValue = "Trip to Lisbon"
            sheet.brief.string = "Plan four days."
            XCTAssertEqual(sheet.choice?.seats.map(\.name), SquadTools.suggested.map(\.name))
            sheet.addRow()
            XCTAssertNil(sheet.choice, "who is the fourth?")
            sheet.rows[3].name.stringValue = "maker"
            sheet.rows[3].role.stringValue = "books"
            XCTAssertNil(sheet.choice, "two Makers")
            sheet.rows[3].name.stringValue = "Booker"
            sheet.rows[0].onRemove?()
            XCTAssertEqual(sheet.choice?.seats.map(\.name), ["Critic", "Scout", "Booker"])
            sheet.createPressed()
            harness.waitUntil("the squad") { harness.shell.workspaces.contains { $0.squad?.members.count == 3 } }
            XCTAssertNil(harness.window.attachedSheet)
        }
    }

    /// One more agent joins the row's end, and the thread keeps the names of those who left.
    func testAnAgentJoinsAndOneLeaves() throws {
        try UIFlowHarness.run { harness in
            let (squad, _, _) = try openSquad(harness)
            harness.shell.addToSquad(SquadSeat(name: "Teller", role: "answers shoppers"), in: squad)
            XCTAssertEqual(squad.columns.last?.seat?.name, "Teller")
            XCTAssertTrue(try XCTUnwrap(harness.agentLaunches.last).contains("You are Teller"))
            squad.closeColumn(at: 0)
            XCTAssertEqual(squad.squad?.present.map(\.name), ["Critic", "Scout", "Teller"])
            XCTAssertTrue(try say("Hi", to: "Maker", from: "Critic", in: squad, harness).isError, "Maker left")
        }
    }

    /// Paused, what they say waits; Go On sends it.
    func testAPauseHoldsWhatTheySay() throws {
        try UIFlowHarness.run { harness in
            let (squad, _, claudes) = try openSquad(harness, standIns: true)
            let thread = try XCTUnwrap(squad.thread)
            thread.onPause()
            XCTAssertTrue(try say("Look", to: "Critic", from: "Maker", in: squad, harness).text.contains("once the user lets"))
            harness.shell.typeMissionMessages()
            XCTAssertNil(squad.squad?.member(named: "Critic")?.mail)
            thread.onGoOn()
            harness.waitUntil("the message") {
                harness.shell.typeMissionMessages()
                return claudes["Critic"]?.input.contains("Maker → you: Look") == true
            }
        }
    }
}
