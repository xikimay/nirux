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
        shell.sideEffects.validateTaskAgent = { selection, _ in selection }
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
                try column.takeTurn([.sessionStart, .userPromptSubmit, .stop])
            }
        }
        return (squad, lead, Dictionary(uniqueKeysWithValues: zip(agents.compactMap { $0["name"] }, claudes)))
    }

    private func say(_ text: String, to: String, from name: String, in squad: WorkspaceState, _ harness: UIFlowHarness, yesNo: Bool = false) throws -> (text: String, isError: Bool) {
        let member = try XCTUnwrap(squad.squad?.member(named: name))
        return try harness.callResidentMCPTool(
            SquadTools.say, ["to": to, "text": text, "yes_or_no": yesNo], from: squad, agentUUID: member.agentUUID, thread: member.agentUUID
        )
    }

    private func mouse(_ type: NSEvent.EventType, on view: NSView) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: view.convert(NSPoint(x: 4, y: 4), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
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
            XCTAssertEqual(tools(of: lead.agentUUID, in: lead.workspace), SquadTools.creationNames)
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
                return critic.input.contains("Maker → you: “The cart page is up. Break it?”")
            }
            XCTAssertEqual(claudes["Scout"]?.typed, "")
            XCTAssertEqual(claudes["Maker"]?.typed, "")
            XCTAssertEqual(try info(of: squad, harness).rowSummary.status.text, "Maker: The cart page is up. Break it?")
            // The end of its turn is no news: the row still tells what was said.
            try XCTUnwrap(squad.columns.last).takeTurn([.userPromptSubmit, .stop])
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

    /// Put aside from its row, a question waits unanswered in the thread, also after a relaunch; a talk left at its limit stays on pause.
    func testWhatASquadWaitsForIsPutAside() throws {
        try UIFlowHarness.run { harness in
            let (squad, lead, _) = try openSquad(harness)
            let shell = harness.shell
            @MainActor func asks() throws -> Bool {
                let row = try info(of: squad, harness)
                XCTAssertEqual(shell.requestsState.requests.contains { $0.taskID == squad.id }, row.rowSummary.mark == .needsYou)
                return row.rowSummary.mark == .needsYou
            }
            @MainActor func dismiss() throws {
                let index = try XCTUnwrap(shell.workspaces.firstIndex { $0 === squad })
                harness.perform([SidebarView.dismissQuestionTitle], in: shell.sidebar.workspaceActionMenu(workspaceIndex: index, columnIndex: nil))
            }
            XCTAssertFalse(try say("Can I publish the cart?", to: "user", from: "Maker", in: squad, harness).isError)
            XCTAssertTrue(try asks())
            try dismiss()
            XCTAssertFalse(try asks())
            XCTAssertEqual(squad.squad?.openQuestion?.text, "Can I publish the cart?")
            let saved = try XCTUnwrap(shell.persistedState().workspaces.first { $0.id == squad.id }?.squad)
            XCTAssertTrue(try JSONDecoder().decode(Squad.self, from: JSONEncoder().encode(saved)).isQuestionDismissed)

            XCTAssertFalse(try say("Which currency?", to: "user", from: "Critic", in: squad, harness).isError)
            XCTAssertTrue(try asks(), "a new question asks")
            let currency = try XCTUnwrap(shell.squadQuestion(in: squad)?.question.questionID)
            try dismiss()
            for _ in 0..<Squad.longestTalk { XCTAssertFalse(try say("Look.", to: "Critic", from: "Maker", in: squad, harness).isError) }
            XCTAssertTrue(try asks(), "may they go on?")
            XCTAssertNotNil(shell.squadWait(currency), "a reply to it still goes")
            try dismiss()
            XCTAssertFalse(try asks())
            XCTAssertEqual(squad.squad?.isPaused, true)

            shell.focusWorkspace(id: squad.id)
            let thread = try XCTUnwrap(squad.thread)
            harness.waitUntil("Go On in the thread, beside the question put aside") {
                thread.layoutSubtreeIfNeeded()
                return UIFlowHarness.button(titled: "Go On", in: thread)?.isHidden == false
            }
            try XCTUnwrap(UIFlowHarness.button(titled: "Go On", in: thread)).performClick(nil)
            XCTAssertEqual(squad.squad?.isHeld, false)
            thread.field.stringValue = "2 of them"
            try XCTUnwrap(UIFlowHarness.button(titled: "Reply", in: thread)).performClick(nil)
            XCTAssertEqual(thread.field.stringValue, "@Critic: 2 of them")
            XCTAssertEqual(shell.answerSquad(currency, reply: "Euros."), true)
            XCTAssertEqual(squad.squad?.messages.last?.to, .member("Critic"))
            XCTAssertNil(squad.squad?.openQuestion)

            shell.focusWorkspace(id: lead.workspace.id)
            XCTAssertFalse(try say("Ship it?", to: "user", from: "Maker", in: squad, harness).isError)
            for _ in 0..<Squad.longestTalk { XCTAssertFalse(try say("Look.", to: "Critic", from: "Maker", in: squad, harness).isError) }
            XCTAssertTrue(try asks())
            shell.handleWorkspaceSidebarAction(.markInactive, workspaceIndex: try XCTUnwrap(shell.workspaces.firstIndex { $0 === squad }))
            XCTAssertFalse(try asks(), "archived, it asks neither its question nor the word to go on")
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
            let shell = harness.shell
            let mail = try XCTUnwrap(squad.squad?.member(named: "Critic")?.mail)
            XCTAssertTrue(shell.saveState())
            shell.pendingLeadNotices.removeAll()
            shell.restoreState()
            let restored = try XCTUnwrap(shell.workspaces.first { $0.id == squad.id })
            XCTAssertFalse(restored === squad)
            shell.typeMissionMessages()
            XCTAssertEqual(shell.pendingLeadNotices.filter { $0.id == mail.id }.count, 1)
            let prompts = restored.columns.map { _ in AgentStandIn() }
            defer { prompts.forEach { $0.remove() } }
            for (prompt, column) in zip(prompts, restored.columns) {
                column.onAgentAttention = { _ in }
                prompt.launch(in: column)
                harness.waitUntil("restored terminal") { column.pty?.runningAgent(snapshot: harness.shownReading()) == .claude }
                try column.takeTurn([.sessionStart, .userPromptSubmit, .stop])
            }
            let critic = try XCTUnwrap(restored.columns.firstIndex { $0.seat?.name == "Critic" })
            harness.waitUntil("pending mail read") {
                shell.typeMissionMessages()
                return prompts[critic].input.contains("Maker → you: “The cart page is up.”")
                    && restored.squad?.member(named: "Critic")?.read == mail.upTo
            }
            try restored.columns[critic].takeTurn([.userPromptSubmit, .stop])
            shell.typeMissionMessages()
            XCTAssertEqual(prompts.map(\.input).joined().components(separatedBy: "The cart page is up.").count, 2)
            XCTAssertFalse(shell.pendingLeadNotices.contains { $0.id == mail.id })
            XCTAssertNil(Persistence.load()?.workspaces.first { $0.id == squad.id }?.squad?.member(named: "Critic")?.mail)
        }
    }

    /// Resting since a relaunch, a member is woken by what is said to it, in its conversation.
    func testAMessageWakesARestingMember() throws {
        try UIFlowHarness.run { harness in
            let (squad, _, _) = try openSquad(harness)
            let shell = harness.shell
            shell.workspaceStore.selectWorkspace(at: 0)
            for name in ["Teller", "Packer"] {
                let agentUUID = UUID().uuidString, launch = AgentLaunch.claude(resume: .session(UUID().uuidString), mode: .default)
                squad.addColumn(
                    deferredAgent: DeferredAgentLaunch(launch: launch, title: nil, lastStatus: .idle, asked: nil, goesOn: false),
                    agentUUID: agentUUID, cwd: squad.cwd
                )
                squad.squad?.join(name: name, role: "works", agentUUID: agentUUID)
            }
            var resumed: [String?] = []
            shell.sideEffects.startRestoredAgent = { column, _, _ in resumed.append(column.seat?.name) }
            let answer = try say("Hi", to: "Packer", from: "Maker", in: squad, harness).text
            XCTAssertTrue(answer.contains("Nirux resumed it") && answer.hasSuffix("Said."), answer)
            XCTAssertEqual(resumed, ["Packer"], "only who it is for")
        }
    }

    /// Working, or saying more, leaves the messages on screen as they are: their selection too.
    func testTheThreadKeepsWhatItDrew() throws {
        try UIFlowHarness.run { harness in
            let (squad, _, _) = try openSquad(harness)
            harness.shell.switchToWorkspace(try XCTUnwrap(harness.shell.workspaces.firstIndex { $0 === squad }))
            harness.shell.relayout(animated: false)
            let thread = try XCTUnwrap(squad.thread)
            @MainActor func words(_ text: String) -> NSTextField? {
                UIFlowHarness.descendant(of: thread, as: NSTextField.self) { $0.stringValue == text }
            }
            _ = try say("The cart page is up.", to: "Critic", from: "Maker", in: squad, harness)
            let first = try XCTUnwrap(words("The cart page is up."))
            thread.working = [try XCTUnwrap(squad.columns.first?.agentUUID)]
            _ = try say("It has no total.", to: "Maker", from: "Critic", in: squad, harness)
            XCTAssertIdentical(words("The cart page is up."), first)
            XCTAssertNotNil(words("It has no total."))
            harness.shell.focusColumn(.right)
            XCTAssertFalse(squad.isThreadFocused)
            let (down, up) = try (mouse(.leftMouseDown, on: first), mouse(.leftMouseUp, on: first))
            NSApp.postEvent(up, atStart: false)
            first.mouseDown(with: down)
            XCTAssertTrue(squad.isThreadFocused, "a click on what was said")
        }
    }

    /// The space plan, opened and left, gives the keyboard back to the thread.
    func testLeavingThePlanGoesBackToTheThread() throws {
        try UIFlowHarness.run { harness in
            let (squad, _, _) = try openSquad(harness)
            let shell = harness.shell
            shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0 === squad }))
            shell.toggleSpacePlan()
            harness.waitUntil("the plan") { shell.spacePlan != nil }
            shell.closeSpacePlan(going: nil, animated: false)
            XCTAssertTrue(squad.isThreadFocused)
            XCTAssertNil(shell.columnOnScreen, "no terminal has the user")
        }
    }

    /// A task opens a few squads at most, and its sub-tasks none.
    func testATaskOpensAFewSquads() throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead(), shell = harness.shell
            shell.sideEffects.validateTaskAgent = { selection, _ in selection }
            shell.addWorkspace(title: "Shop", cwd: harness.worktree, profileID: lead.space)
            let task = try XCTUnwrap(shell.workspaces.last), agentUUID = try XCTUnwrap(task.columns.first?.agentUUID)
            @MainActor func open(_ name: String, from workspace: WorkspaceState, _ agentUUID: String) throws -> (text: String, isError: Bool) {
                try harness.callResidentMCPTool(
                    SquadTools.createSquad, ["shares": name, "brief": "Sell.", "agents": Self.agents], from: workspace, agentUUID: agentUUID, thread: agentUUID
                )
            }
            for turn in 1...SquadTools.maxPerTask {
                let answer = try open("Squad \(turn)", from: task, agentUUID)
                XCTAssertFalse(answer.isError, answer.text)
            }
            XCTAssertTrue(try open("One more", from: task, agentUUID).text.contains("the most it may"))
            let member = try XCTUnwrap(shell.workspaces.first { $0.squad != nil }), its = try XCTUnwrap(member.columns.first?.agentUUID)
            XCTAssertTrue(try open("From a squad", from: member, its).text.contains("in a squad already"))
            member.squad = nil
            member.parentWorkspaceID = task.id
            XCTAssertTrue(try open("From a sub-task", from: member, its).text.contains("sub-task"))
        }
    }

    /// A model goes with the CLI it was given for.
    func testAnotherAgentDropsTheModel() {
        let row = SquadSeatRow(SquadSeat(name: "Maker", role: "builds", agent: .claude, model: "opus"), defaultAgent: .claude)
        XCTAssertEqual(row.agent.titleOfSelectedItem, "Claude Code (opus)")
        XCTAssertEqual(row.seat?.model, "opus")
        row.agent.selectItem(at: 1)
        XCTAssertEqual(row.seat, SquadSeat(name: "Maker", role: "builds", agent: .codex))
    }

    /// New Squad…: what Nirux suggests, changed, starts; without a name or a role, nothing does.
    func testTheSheetOpensASquad() throws {
        try UIFlowHarness.run { harness in
            _ = try harness.makeLead()
            harness.shell.sideEffects.validateTaskAgent = { selection, _ in selection }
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
            harness.shell.sideEffects.validateTaskAgent = { _, _ in throw AgentModels.Refusal("Codex isn't installed on this Mac.") }
            sheet.rows[0].agent.selectItem(at: 1)
            sheet.createPressed()
            harness.waitUntil("why it can't") { sheet.problem.stringValue.contains("installed") }
            XCTAssertFalse(sheet.problem.isHidden)
            XCTAssertIdentical(harness.window.attachedSheet, sheet, "what was typed stays")
            harness.shell.sideEffects.validateTaskAgent = { selection, _ in selection }
            sheet.rows[0].agent.selectItem(at: 0)
            _ = sheet.rows[0].agent.sendAction(sheet.rows[0].agent.action, to: sheet.rows[0].agent.target)
            XCTAssertTrue(sheet.problem.isHidden, "another agent was chosen")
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
            let brief = try XCTUnwrap(harness.agentLaunches.last)
            XCTAssertTrue(brief.contains("You are Teller") && brief.contains(HandoverFile.filename(for: .claude)), brief)
            let pending = SpaceSetupScript.pending(in: squad.id)
            try Data().write(to: pending)
            squad.closeColumn(at: 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path), "the setup script's terminal closed")
            XCTAssertEqual(squad.squad?.present.map(\.name), ["Critic", "Scout", "Teller"])
            XCTAssertTrue(try say("Hi", to: "Maker", from: "Critic", in: squad, harness).isError, "Maker left")
        }
    }

    /// Add an Agent…: corrected while its CLI is looked for, it joins once the user presses Add again.
    func testWhatIsCorrectedWhileItIsCheckedWaitsForAdd() throws {
        try UIFlowHarness.run { harness in
            let (squad, _, _) = try openSquad(harness)
            harness.shell.showAddAgentSheet(in: squad)
            let sheet = try XCTUnwrap(harness.window.attachedSheet as? SquadAgentSheet)
            (sheet.row.name.stringValue, sheet.row.role.stringValue) = ("Teler", "answers shoppers")
            sheet.addPressed()
            sheet.row.name.stringValue = "Teller"
            sheet.row.onChange()
            sheet.addPressed()
            harness.waitUntil("one more agent") { squad.squad?.members.count == 4 }
            XCTAssertEqual(squad.squad?.members.last?.name, "Teller")
            XCTAssertNil(harness.window.attachedSheet)
        }
    }

    /// After a crash, a message on its way resumes a member whose turn had ended, not one that asked the user.
    func testAMessageOnItsWayResumesAMemberAfterACrash() throws {
        try UIFlowHarness.run { harness in
            let (squad, _, _) = try openSquad(harness)
            let shell = harness.shell
            shell.workspaceStore.selectWorkspace(at: 0)
            for (name, asked) in [("Teller", nil), ("Packer", "Which box?")] {
                let agentUUID = UUID().uuidString, launch = AgentLaunch.claude(resume: .session(UUID().uuidString), mode: .default)
                squad.addColumn(
                    deferredAgent: DeferredAgentLaunch(launch: launch, title: nil, lastStatus: .needsAttention, asked: asked, goesOn: false),
                    agentUUID: agentUUID, cwd: squad.cwd
                )
                squad.squad?.join(name: name, role: "works", agentUUID: agentUUID)
            }
            squad.squad?.sayAsUser("Prices in euros.", at: 1)
            _ = squad.squad?.send(at: 1) { UUID().uuidString }
            var resumed: [String?] = []
            shell.sideEffects.startRestoredAgent = { column, _, _ in resumed.append(column.seat?.name) }
            shell.resumeAfterLaunch(all: false, afterUncleanExit: true)
            XCTAssertEqual(resumed, ["Teller"])
        }
    }

    /// Paused, what they say waits; Go On sends it.
    func testAPauseHoldsWhatTheySay() throws {
        try UIFlowHarness.run { harness in
            let (squad, _, claudes) = try openSquad(harness, standIns: true)
            let thread = try XCTUnwrap(squad.thread)
            // Critic works: what is said waits for its turn's end, though Maker's went.
            try squad.columns[1].takeTurn([.userPromptSubmit])
            harness.shell.sayToSquad("Stop", in: squad)
            harness.waitUntil("the message in Maker's prompt") {
                harness.shell.typeMissionMessages()
                return claudes["Maker"]?.input.contains("the user → everyone: Stop") == true
            }
            XCTAssertNotNil(squad.squad?.member(named: "Critic")?.mail, "Maker's going isn't Critic's")
            XCTAssertEqual(try say("Look", to: "Critic", from: "Maker", in: squad, harness).text, "Said.")
            thread.onPause()
            XCTAssertTrue(try say("Hm", to: "Critic", from: "Maker", in: squad, harness).text.contains("once the user lets"))
            try squad.columns[1].takeTurn([.stop])
            harness.shell.typeMissionMessages()
            XCTAssertEqual(claudes["Critic"]?.typed, "")
            XCTAssertNotNil(squad.squad?.member(named: "Critic")?.mail, "on its way still")
            thread.onGoOn()
            harness.waitUntil("what was on its way") {
                harness.shell.typeMissionMessages()
                return claudes["Critic"]?.input.contains("the user → everyone: Stop") == true
            }
            try squad.columns[1].takeTurn([.userPromptSubmit, .stop])
            harness.waitUntil("what was said since") {
                harness.shell.typeMissionMessages()
                return claudes["Critic"]?.input.contains("Maker → you: “Look”") == true
            }
        }
    }
}
