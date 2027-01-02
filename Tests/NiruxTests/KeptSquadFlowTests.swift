import AppKit
import XCTest
@testable import Nirux

@MainActor
final class KeptSquadFlowTests: XCTestCase {
    @MainActor private struct Resident {
        let task: WorkspaceState
        let column: ColumnState
        let uuid: String
        let agent: CodingAgent
        let prompt: AgentStandIn
        var id: String {
            SquadCandidate.id(space: task.profileID, task: task.id, agent: uuid, conversation: agent.wakeCLI.map { .init(cli: $0, id: uuid) })
        }
        var seat: [String: String] { ["name": task.title, "role": "checks \(task.title)", "kept_id": id] }

        var server: NiruxMCPServer.Context {
            NiruxMCPServer.Context(workingDirectory: task.cwd, environment: [
                "NIRUX_WORKSPACE_ID": task.id, "NIRUX_AGENT_UUID": uuid, "NIRUX_LAUNCH_ID": "test"
            ], stateDirectory: Persistence.stateDirectory, claudeProjects: Persistence.stateDirectory)
        }

        func say(_ text: String, to: String, _ harness: UIFlowHarness) throws -> Bool {
            let result = try harness.callResidentMCPTool(
                SquadTools.say, ["text": text, "to": to], from: task, agentUUID: uuid, thread: uuid, by: agent
            )
            return !result.isError
        }
    }

    private func resident(
        _ name: String, _ agent: CodingAgent, in space: String, _ harness: UIFlowHarness, bare: Bool = false
    ) throws -> Resident {
        let shell = harness.shell, folder = harness.home + "/" + name
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let id = UUID().uuidString, uuid = UUID().uuidString
        shell.addWorkspace(title: name, cwd: folder, profileID: space, workspaceID: id, initialAgentUUID: uuid, taskFolder: folder)
        let task = try XCTUnwrap(shell.workspaces.first { $0.id == id })
        shell.setResident(task, true)
        task.wake = AgentWake(at: Date().timeIntervalSince1970 + 7200, reason: "private \(name)", agentUUID: uuid)
        let column = try XCTUnwrap(task.columns.first), pty = try XCTUnwrap(column.pty)
        let prompt = AgentStandIn()
        addTeardownBlock { prompt.remove() }
        column.onAgentAttention = { _ in }
        let args = agent == .agy ? ["--conversation", uuid] : agent == .codex && !bare ? ["resume", uuid] : []
        prompt.launch(in: column, as: agent, arguments: args)
        harness.waitUntil("running \(name)") { pty.runningAgent(snapshot: harness.shownReading()) == agent }
        if agent == .claude {
            try column.takeTurn([.sessionStart, .userPromptSubmit, .stop])
            let snapshot = ProcessSnapshot(), process = try XCTUnwrap(pty.foregroundProcess(snapshot: snapshot))
            let stop = AgentHookEvent(kind: .claude, name: .stop, agentUUID: uuid, sessionID: uuid,
                                      emitterProcess: process.instance, timestamp: Date().timeIntervalSince1970)
            _ = column.admitClaudeHook(stop, foregroundProcess: process, snapshot: snapshot)
        } else {
            if agent == .codex { harness.recordCodexThread(uuid, of: task, in: column) }
            pty.onProgramStatus?(.init(state: .idle, kind: nil, message: nil, agent: agent))
        }
        return Resident(task: task, column: column, uuid: uuid, agent: agent, prompt: prompt)
    }

    private func select(_ resident: Resident, in row: SquadSeatRow) throws {
        let button = row.agent
        let item = try XCTUnwrap(button.itemArray.first { $0.title.hasSuffix(resident.uuid.prefix(8)) })
        button.select(item)
        _ = button.sendAction(button.action, to: button.target)
        row.role.stringValue = resident.seat["role"] ?? ""
        row.onChange()
    }

    private func arguments(_ residents: [Resident]) -> [String: Any] {
        ["shares": "Launch", "brief": "Check the shop.", "agents": residents.map(\.seat)]
    }

    func testSixOriginalTerminalsFromTheSheetAndAllThreeClients() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, lead = try harness.makeLead()
            var queue: [CodexQueue.Request] = []
            shell.sideEffects.queueLeadMessage = { request, authorize, finish in
                Task { @MainActor in
                    guard await authorize() else { return finish(.refused("left")) }
                    queue.append(request)
                    finish(.queued)
                }
            }
            let agents: [CodingAgent] = [.claude, .codex, .agy, .claude, .codex, .agy]
            let people = try agents.enumerated().map { try resident("A\($0.offset)", $0.element, in: lead.space, harness) }
            let servers = people.map(\.server)
            let wakes = people.map(\.task.wake), faces = people.map(\.task.character)
            let launches = harness.agentLaunches, count = shell.workspaces.count
            let folders = try FileManager.default.contentsOfDirectory(atPath: harness.home).sorted()
            XCTAssertTrue(servers.allSatisfy { $0.listing.squadRole == nil })
            XCTAssertTrue(servers.allSatisfy { $0.appToolDefinitions.contains { $0["name"] as? String == SquadTools.say } })
            shell.showNewSquadSheet()
            let sheet = try XCTUnwrap(harness.window.attachedSheet as? NewSquadSheet)
            sheet.shares.stringValue = "Launch"
            sheet.brief.string = "Check the shop."
            sheet.source.selectedSegment = 1
            _ = sheet.source.sendAction(sheet.source.action, to: sheet.source.target)
            for (index, person) in people.enumerated() {
                if sheet.rows.count <= index { sheet.addRow() }
                try select(person, in: sheet.rows[index])
            }
            XCTAssertEqual(sheet.choice?.seats.compactMap(\.keptID), people.map(\.id))
            sheet.createPressed()
            let owner = try XCTUnwrap(shell.activeWorkspace), thread = try XCTUnwrap(owner.thread)
            XCTAssertTrue(owner.isThreadOnly)
            XCTAssertTrue(owner.columns.allSatisfy { $0.pty == nil && $0.agentUUID == nil })
            XCTAssertEqual(owner.squad?.present.map(\.character), faces.compactMap { $0 })
            XCTAssertEqual(shell.workspaces.count, count + 1)
            XCTAssertEqual(harness.agentLaunches, launches)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: harness.home).sorted(), folders)
            XCTAssertTrue(owner.isThreadFocused)
            XCTAssertNotNil(thread.field.currentEditor())
            XCTAssertGreaterThan(thread.frame.width, 300)
            for (person, server) in zip(people, servers) {
                XCTAssertTrue(server.listing.squadRole?.contains(person.task.title) == true, person.agent.rawValue)
                XCTAssertTrue(try person.say("Checking.", to: "everyone", harness))
            }
            harness.waitUntil("all six introductions") {
                shell.typeMissionMessages()
                return people.allSatisfy { person in
                    let message = queue.first { $0.thread == person.uuid }?.message ?? person.prompt.input
                    return message.contains("You are \(person.task.title)") && message.contains("Check the shop.") && !message.contains("private A")
                }
            }
            XCTAssertEqual(queue.count, 2)
            XCTAssertEqual(owner.squad?.messages.count, 6)
            let chosen = people[4]
            let wrongThread = try harness.callResidentMCPTool(
                SquadTools.say, ["text": "Other thread", "to": "everyone"], from: chosen.task,
                agentUUID: chosen.uuid, thread: people[1].uuid, by: .codex
            )
            XCTAssertTrue(wrongThread.isError)
            thread.onOpen(chosen.uuid)
            XCTAssertIdentical(shell.activeWorkspace, chosen.task)
            XCTAssertIdentical(shell.columnOnScreen, chosen.column)
            shell.focusWorkspace(id: owner.id)
            for (person, server) in zip(people, servers) {
                thread.onRemove(person.uuid)
                XCTAssertNil(server.listing.squadRole)
                XCTAssertFalse(try person.say("Stale", to: "everyone", harness))
            }
            XCTAssertEqual(owner.squad?.messages.count, 6)
            thread.onAddAgent(true)
            let add = try XCTUnwrap(harness.window.attachedSheet as? SquadAgentSheet)
            try select(chosen, in: add.row)
            add.addPressed()
            XCTAssertTrue(try chosen.say("Back", to: "everyone", harness))
            XCTAssertEqual(owner.squad?.members.count, 6)
            XCTAssertEqual(owner.squad?.messages.last?.from, .member(chosen.task.title))
            shell.closeWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === owner }))
            XCTAssertFalse(try chosen.say("Closed", to: "everyone", harness))
            XCTAssertEqual(people.map(\.task.wake), wakes)
            XCTAssertEqual(people.map(\.task.character), faces)
            for person in people {
                XCTAssertIdentical(person.task.columns.first, person.column)
                XCTAssertTrue(FileManager.default.fileExists(atPath: person.task.cwd))
                XCTAssertTrue(person.task.isResident)
            }
        }
    }

    func testCreationAndQuestionRoutingByStableIDs() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, lead = try harness.makeLead()
            let a = try resident("Alpha", .claude, in: lead.space, harness)
            let b = try resident("Beta", .claude, in: lead.space, harness)
            let list = try harness.callLeadTool(SquadTools.listAgents, lead: lead)
            XCTAssertTrue(list.text.contains(a.id) && list.text.contains(b.id), list.text)
            let args = arguments([a, b])
            let result = try harness.callLeadTool(SquadTools.createSquad, args, lead: lead)
            XCTAssertFalse(result.isError, result.text)
            let owner = try XCTUnwrap(shell.workspaces.first { $0.squad != nil })
            XCTAssertTrue(try harness.callLeadTool(SquadTools.createSquad, args, lead: lead).isError)
            harness.waitUntil("both introductions") {
                shell.typeMissionMessages()
                return a.prompt.input.contains("You are Alpha") && b.prompt.input.contains("You are Beta")
            }
            try a.column.takeTurn([.userPromptSubmit, .stop])
            try b.column.takeTurn([.userPromptSubmit])
            let spoof = try harness.callResidentMCPTool(
                SquadTools.say, ["text": "Forged", "to": "everyone", "from": "Beta"],
                from: a.task, agentUUID: a.uuid, thread: a.uuid, by: a.agent
            )
            XCTAssertTrue(spoof.isError)
            XCTAssertTrue(owner.squad?.messages.isEmpty == true)
            XCTAssertTrue(try a.say("Shared status", to: "everyone", harness))
            XCTAssertTrue(owner.squad?.expecting.isEmpty == true)
            XCTAssertTrue(try a.say("Verify shop", to: "Beta", harness))
            XCTAssertEqual(owner.squad?.expecting, [b.uuid])
            XCTAssertTrue(try b.say("Publish?", to: "user", harness))
            XCTAssertFalse(try a.say("Another?", to: "user", harness))
            let question = try XCTUnwrap(shell.squadQuestion(in: owner))
            XCTAssertIdentical(question.column, owner.columns.first)
            let id = question.question.questionID
            let info = try XCTUnwrap(shell.sidebar.lastInfos.first { $0.id == owner.id })
            XCTAssertEqual(info.columns.first?.missionQuestion?.questionID, id)
            shell.dismiss(.missionQuestion(id: id))
            XCTAssertTrue(owner.squad?.isQuestionDismissed == true)
            XCTAssertEqual(shell.answerSquad(id, reply: "Approved."), true)
            XCTAssertEqual(owner.squad?.messages.last?.to, .member("Beta"))
            let thread = try XCTUnwrap(owner.thread)
            thread.onPause()
            try b.column.takeTurn([.stop])
            shell.typeMissionMessages()
            XCTAssertFalse(b.prompt.typed.contains("Verify shop"))
            thread.onGoOn()
            harness.waitUntil("targeted mail") {
                shell.typeMissionMessages()
                return b.prompt.input.contains("Verify shop") && b.prompt.input.contains("Shared status")
            }
            try b.column.takeTurn([.userPromptSubmit, .stop])
            harness.waitUntil("user answer") {
                shell.typeMissionMessages()
                return b.prompt.input.contains("the user → you: Approved.")
            }
            XCTAssertFalse(a.prompt.typed.contains("Approved."))
            XCTAssertTrue(try a.say("Ready?", to: "user", harness))
            a.task.onUserPrompt?(a.column, Date().timeIntervalSince1970 + 1)
            XCTAssertNil(owner.squad?.openQuestion)
            for _ in 0..<Squad.longestTalk { XCTAssertTrue(try a.say("News", to: "everyone", harness)) }
            XCTAssertTrue(owner.squad?.isHeld == true)
            XCTAssertTrue(try a.say("Wait for me", to: "Beta", harness))
            XCTAssertFalse(b.prompt.typed.contains("Wait for me"))
            thread.onRemove(b.uuid)
            thread.onGoOn()
            XCTAssertNil(owner.squad?.member(b.uuid))
            XCTAssertFalse(shell.pendingLeadNotices.contains { $0.agentUUID == b.uuid })
        }
    }

    func testStaleProposalAndInvalidSelectionsDoNotStart() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, lead = try harness.makeLead()
            let a = try resident("First", .claude, in: lead.space, harness)
            let b = try resident("Second", .claude, in: lead.space, harness)
            let other = try resident("Other", .claude, in: WorkspaceProfile.defaultID, harness)
            let count = shell.workspaces.count
            let request = arguments([a, b])
            for bad in [arguments([a, a]), arguments([a, other]), request.merging(["repo": "repo"]) { _, rhs in rhs }] {
                XCTAssertTrue(try harness.callLeadTool(SquadTools.createSquad, bad, lead: lead).isError)
            }
            shell.setLeadStartsTasks(false, spaceID: lead.space)
            XCTAssertFalse(try harness.callLeadTool(SquadTools.createSquad, request, lead: lead).isError)
            let proposal = try XCTUnwrap(harness.window.attachedSheet as? NewSquadSheet)
            XCTAssertEqual(proposal.choice?.seats.compactMap(\.keptID), [a.id, b.id])
            shell.setResident(b.task, false)
            proposal.createPressed()
            XCTAssertFalse(proposal.problem.isHidden)
            XCTAssertTrue(try harness.callLeadTool(SquadTools.createSquad, request, lead: lead).isError)
            XCTAssertEqual(shell.workspaces.count, count)
            XCTAssertTrue(a.prompt.typed.isEmpty)
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty)
        }
    }

    func testKeptMailRestoresOnceInTheOriginalConversation() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, lead = try harness.makeLead()
            let a = try resident("One", .claude, in: lead.space, harness)
            let b = try resident("Two", .claude, in: lead.space, harness)
            let created = try harness.callLeadTool(SquadTools.createSquad, arguments([a, b]), lead: lead)
            XCTAssertFalse(created.isError, created.text)
            let owner = try XCTUnwrap(shell.workspaces.first { $0.squad != nil })
            harness.waitUntil("both introductions") {
                shell.typeMissionMessages()
                return a.prompt.input.contains("You are One") && b.prompt.input.contains("You are Two")
            }
            try a.column.takeTurn([.userPromptSubmit, .stop])
            try b.column.takeTurn([.userPromptSubmit])
            XCTAssertTrue(try a.say("Ready for review", to: "Two", harness))
            let mail = try XCTUnwrap(owner.squad?.member(b.uuid)?.mail)
            let saved = try XCTUnwrap(Persistence.load())
            XCTAssertTrue(try XCTUnwrap(saved.workspaces.first { $0.id == owner.id }).columns.isEmpty)
            XCTAssertEqual(saved.workspaces.first { $0.id == b.task.id }?.columns.first?.claudeSessionID, b.uuid)
            let one = AgentStandIn(), two = AgentStandIn()
            defer { one.remove(); two.remove() }
            let prompts = [a.uuid: one, b.uuid: two]
            var sessions: [String: String] = [:]
            shell.sideEffects.startRestoredAgent = { column, _, launch in
                guard let uuid = column.agentUUID, let prompt = prompts[uuid] else { return }
                sessions[uuid] = launch.sessionID
                column.onAgentAttention = { _ in }
                prompt.launch(in: column)
            }
            shell.pendingLeadNotices.removeAll()
            shell.workspaces.flatMap(\.columns).forEach { $0.pty?.markClosed() }
            shell.restoreState()
            let restored = try XCTUnwrap(shell.workspaces.first { $0.id == owner.id })
            let target = try XCTUnwrap(shell.workspaces.first { $0.id == b.task.id })
            XCTAssertEqual(target.wake, b.task.wake)
            XCTAssertEqual(target.cwd, b.task.cwd)
            XCTAssertNotNil(restored.thread)
            XCTAssertEqual(restored.squad?.messages, owner.squad?.messages)
            let notice = try XCTUnwrap(shell.pendingLeadNotices.first { $0.id == mail.id })
            XCTAssertEqual(notice.workspaceID, b.task.id)
            XCTAssertEqual(notice.squadID, owner.id)
            XCTAssertEqual(notice.agentUUID, b.uuid)
            XCTAssertEqual(sessions[b.uuid], b.uuid)
            let column = try XCTUnwrap(target.columns.first)
            harness.waitUntil("resumed Two") { column.pty?.runningAgent(snapshot: harness.shownReading()) == .claude }
            try column.takeTurn([.sessionStart, .userPromptSubmit, .stop])
            harness.waitUntil("one handoff to Two") {
                shell.typeMissionMessages()
                return two.input.contains("One → you: “Ready for review”") && restored.squad?.member(b.uuid)?.read == mail.upTo
            }
            try column.takeTurn([.userPromptSubmit, .stop])
            shell.sendSquadMailAgain(in: restored)
            shell.typeMissionMessages()
            XCTAssertFalse(shell.pendingLeadNotices.contains { $0.id == mail.id })
            XCTAssertEqual(two.input.components(separatedBy: "Ready for review").count, 2)
            XCTAssertFalse(one.typed.contains("Ready for review"))
            XCTAssertNil(Persistence.load()?.workspaces.first { $0.id == owner.id }?.squad?.member(b.uuid)?.mail)
        }
    }

    func testOnlyAddressingASleepingMemberResumesItsConversation() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, lead = try harness.makeLead()
            let a = try resident("One", .claude, in: lead.space, harness)
            let b = try resident("Two", .claude, in: lead.space, harness)
            let result = try harness.callLeadTool(SquadTools.createSquad, arguments([a, b]), lead: lead)
            XCTAssertFalse(result.isError, result.text)
            let owner = try XCTUnwrap(shell.workspaces.first { $0.squad != nil })
            harness.waitUntil("both introductions") {
                shell.typeMissionMessages()
                return owner.squad?.expecting.isEmpty == true && b.prompt.input.contains("You are Two")
            }
            let launch = AgentLaunch.claude(resume: .session(b.uuid), mode: .default)
            b.task.addColumn(
                deferredAgent: DeferredAgentLaunch(launch: launch, title: nil, lastStatus: .idle, asked: nil, goesOn: false),
                agentUUID: b.uuid, cwd: b.task.cwd
            )
            b.task.closeColumn(at: try XCTUnwrap(b.task.columns.firstIndex { $0 === b.column }))
            let sleeping = try XCTUnwrap(b.task.columns.first)
            XCTAssertTrue(sleeping.isAwaitingResume)
            var resumed: [String] = []
            shell.sideEffects.startRestoredAgent = { column, _, started in
                XCTAssertIdentical(column, sleeping)
                if let session = started.sessionID { resumed.append(session) }
            }
            XCTAssertTrue(try a.say("Announcement", to: "everyone", harness))
            XCTAssertTrue(resumed.isEmpty)
            XCTAssertTrue(try a.say("Please check", to: "Two", harness))
            XCTAssertEqual(resumed, [b.uuid])
            let mail = try XCTUnwrap(shell.pendingLeadNotices.first { $0.squadID == owner.id })
            XCTAssertEqual(mail.workspaceID, b.task.id)
            XCTAssertTrue(mail.text.contains("Announcement") && mail.text.contains("Please check"))
        }
    }

    func testRemovalRevokesAnInFlightCodexHandoff() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, lead = try harness.makeLead()
            let a = try resident("One", .claude, in: lead.space, harness)
            let b = try resident("Two", .codex, in: lead.space, harness)
            var handoff: (() -> Void)?
            var allowed: Bool?
            shell.sideEffects.queueLeadMessage = { request, authorize, finish in
                XCTAssertEqual(request.thread, b.uuid)
                handoff = {
                    Task { @MainActor in
                        allowed = await authorize()
                        finish(.refused("removed"))
                    }
                }
            }
            let result = try harness.callLeadTool(SquadTools.createSquad, arguments([a, b]), lead: lead)
            XCTAssertFalse(result.isError, result.text)
            let owner = try XCTUnwrap(shell.workspaces.first { $0.squad != nil })
            harness.waitUntil("Codex handoff") {
                shell.typeMissionMessages()
                return handoff != nil
            }
            shell.removeKeptAgent(b.uuid, from: owner)
            try XCTUnwrap(handoff)()
            harness.waitUntil("Codex checked membership") { allowed != nil }
            XCTAssertEqual(allowed, false)
            XCTAssertFalse(shell.pendingLeadNotices.contains { $0.agentUUID == b.uuid })
        }
    }

    func testAFoldedMemberKeepsPrivateWakeAttentionUntilRevealed() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, lead = try harness.makeLead()
            let robin = try resident("Robin", .agy, in: lead.space, harness)
            let cedar = try resident("Cedar", .agy, in: lead.space, harness)
            let owner = try harness.pausedSquad("Atlas", members: [robin.task, cedar.task])
            shell.sideEffects.appIsActive = { true }
            shell.isSidebarExpanded = true
            shell.openSquadDestination(owner.id)
            let news = AgentLast(at: Date().timeIntervalSince1970, state: .unread, words: "Private report")
            robin.task.last = news
            shell.sidebar.onFoldSquad?(owner.id)
            owner.thread?.onOpen(robin.uuid)
            shell.updateSidebar()
            XCTAssertIdentical(shell.activeWorkspace, robin.task)
            XCTAssertEqual(robin.task.last, news)
            let summary = try XCTUnwrap(shell.sidebar.squads.foldedSelection?.squad)
            XCTAssertFalse(summary.members.contains(where: \.needsReconnect))
            XCTAssertEqual(summary.needsAttention, 1)
            XCTAssertFalse(summary.detail.contains("Private report"))
            shell.sidebar.onFoldSquad?(owner.id)
            XCTAssertEqual(robin.task.last?.state, .read)
            XCTAssertEqual(shell.sidebar.squads.groups.first?.squad?.needsAttention, 0)
            XCTAssertEqual(shell.sidebar.squads.groups.first { $0.id == robin.task.id }?.last?.words, news.words)
            // Change membership before the next sidebar pass, while its last frame is folded.
            shell.sidebar.onFoldSquad?(owner.id)
            robin.task.last = news
            shell.removeKeptAgent(robin.uuid, from: owner)
            XCTAssertEqual(robin.task.last?.state, .read)
            XCTAssertNil(shell.sidebar.squads.parent[robin.task.id])
        }
    }

    func testOnlyTheJoinedConversationCanSpeakAndReceiveItsPendingMail() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, lead = try harness.makeLead()
            let a = try resident("One", .claude, in: lead.space, harness)
            let b = try resident("Two", .claude, in: lead.space, harness)
            let result = try harness.callLeadTool(SquadTools.createSquad, arguments([a, b]), lead: lead)
            XCTAssertFalse(result.isError, result.text)
            let owner = try XCTUnwrap(shell.workspaces.first { $0.squad != nil })
            harness.waitUntil("both introductions") {
                shell.typeMissionMessages()
                return a.prompt.input.contains("You are One") && b.prompt.input.contains("You are Two")
            }
            try a.column.takeTurn([.userPromptSubmit, .stop])
            try b.column.takeTurn([.userPromptSubmit])
            XCTAssertTrue(try a.say("For the original", to: "Two", harness))
            let mail = try XCTUnwrap(owner.squad?.member(b.uuid)?.mail)
            XCTAssertEqual(shell.pendingLeadNotices.first { $0.id == mail.id }?.forSessionID, b.uuid)
            let snapshot = ProcessSnapshot(), front = try XCTUnwrap(b.column.pty?.foregroundProcess(snapshot: snapshot))
            let other = UUID().uuidString
            @MainActor func switchTo(_ session: String) {
                let event = AgentHookEvent(kind: .claude, name: .sessionStart, agentUUID: b.uuid, sessionID: session,
                                           emitterProcess: front.instance, source: "resume", timestamp: Date().timeIntervalSince1970)
                _ = b.column.admitClaudeHook(event, foregroundProcess: front, snapshot: snapshot)
                XCTAssertEqual(b.column.confirmedClaudeSessionID(foregroundProcess: front), session)
                shell.saveState()
                shell.updateSidebar()
            }
            shell.sidebarFold.choose(true)
            shell.sidebar.isExpanded = true
            shell.sidebar.animates = false
            shell.relayout(animated: false)
            shell.updateSidebar()
            let header = try XCTUnwrap(b.column.terminalHeader)
            @MainActor func checkConnection(_ connected: Bool) throws {
                let row = try XCTUnwrap(shell.sidebar.squads.groups.first { $0.id == b.task.id })
                XCTAssertEqual(row.squadMember?.needsReconnect, !connected)
                XCTAssertEqual(b.column.squadReturn?.needsReconnect, !connected)
                XCTAssertEqual(header.title, connected ? "Private · Two" : "Private · Reconnect needed")
                XCTAssertEqual(header.titleLabel.accessibilityHelp()?.contains("Resume Two") == true, !connected)
                XCTAssertFalse(header.context.contains(other) || header.context.contains(b.uuid))
                if !connected {
                    XCTAssertTrue(header.titleToolTip?.contains("Resume Two") == true)
                    XCTAssertFalse(header.titleToolTip?.contains(other) == true)
                    XCTAssertFalse(header.titleToolTip?.contains(b.uuid) == true)
                }
                XCTAssertTrue(header.leadingButtons.first?.accessibilityLabel()?.contains("Back to") == true)
            }
            try checkConnection(true)
            try harness.captureSquad(header, "connected")
            XCTAssertTrue(try b.say("Question?", to: "user", harness))
            switchTo(other)
            try checkConnection(false)
            try harness.captureSquad(header, "switched")
            try harness.captureSquad(shell.sidebar, "switched-row")
            try b.column.takeTurn([.stop])
            shell.typeMissionMessages()
            XCTAssertNil(b.server.listing.squadRole)
            XCTAssertEqual(owner.thread?.missing, ["Two (Claude)"])
            XCTAssertFalse(try b.say("Stale caller", to: "everyone", harness))
            let wrong = try harness.callResidentMCPTool(SquadTools.say, ["text": "Other", "to": "everyone"],
                                                         from: b.task, agentUUID: b.uuid, thread: other, by: .claude)
            XCTAssertTrue(wrong.isError)
            b.task.onUserPrompt?(b.column, Date().timeIntervalSince1970 + 1)
            XCTAssertNotNil(owner.squad?.openQuestion)
            XCTAssertEqual(owner.squad?.member(b.uuid)?.mail, mail)
            XCTAssertTrue(shell.pendingLeadNotices.contains { $0.id == mail.id })
            XCTAssertFalse(b.prompt.typed.contains("For the original"))
            switchTo(b.uuid)
            try checkConnection(true)
            XCTAssertIdentical(b.column.terminalHeader, header)
            let stale = try harness.callResidentMCPTool(SquadTools.say, ["text": "Other", "to": "everyone"],
                                                         from: b.task, agentUUID: b.uuid, thread: other, by: .claude)
            XCTAssertTrue(stale.isError)
            harness.waitUntil("held mail reaches its own conversation") {
                shell.typeMissionMessages()
                return b.prompt.input.contains("For the original") && owner.squad?.member(b.uuid)?.mail == nil
            }
            try b.column.takeTurn([.userPromptSubmit, .stop])
            shell.typeMissionMessages()
            XCTAssertEqual(b.prompt.input.components(separatedBy: "For the original").count, 2)
            XCTAssertTrue(try b.say("Received", to: "everyone", harness))
            XCTAssertEqual(owner.squad?.messages.map(\.text), ["For the original", "Question?", "Received"])
        }
    }

    func testAgyRootConversationAndMetadataFreeCallsFollowTheLiveProcess() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, lead = try harness.makeLead()
            let a = try resident("One", .agy, in: lead.space, harness)
            let b = try resident("Two", .claude, in: lead.space, harness)
            let result = try harness.callLeadTool(SquadTools.createSquad, arguments([a, b]), lead: lead)
            XCTAssertFalse(result.isError, result.text)
            harness.waitUntil("both introductions") {
                shell.typeMissionMessages()
                return a.prompt.input.contains("You are One") && b.prompt.input.contains("You are Two")
            }
            let snapshot = ProcessSnapshot(), front = try XCTUnwrap(a.column.pty?.foregroundProcess(snapshot: snapshot))
            let another = try XCTUnwrap(b.column.pty?.foregroundProcess(snapshot: snapshot))
            @MainActor func withoutMetadata(_ process: ProcessInstance?) -> Bool {
                let request = LeadChannel.Request(
                    id: UUID().uuidString, tool: SquadTools.say, arguments: #"{"text":"Hello","to":"everyone"}"#,
                    workspaceID: a.task.id, agentUUID: a.uuid, createdAt: Date().timeIntervalSince1970, callerProcess: process
                )
                var sent = false
                shell.handleLeadRequest(request) { _, failed in sent = !failed }
                return sent
            }
            XCTAssertFalse(withoutMetadata(nil))
            XCTAssertFalse(withoutMetadata(another.instance))
            XCTAssertTrue(withoutMetadata(front.instance))
            let other = UUID().uuidString
            let wrong = try harness.callResidentMCPTool(SquadTools.say, ["text": "Other", "to": "everyone"],
                                                         from: a.task, agentUUID: a.uuid, thread: other, by: .agy)
            XCTAssertTrue(wrong.isError)
            try harness.endAgyTurn(of: a.column, in: other)
            XCTAssertFalse(withoutMetadata(front.instance))
            XCTAssertFalse(try a.say("Old root", to: "everyone", harness))
            try harness.endAgyTurn(of: a.column, in: a.uuid)
            XCTAssertTrue(try a.say("Original root", to: "everyone", harness))
        }
    }

    func testOnlyProvenCodexThreadsAreSelectableAndProposalsGoStale() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, lead = try harness.makeLead()
            let a = try resident("Bare", .codex, in: lead.space, harness, bare: true)
            let b = try resident("Resumed", .codex, in: lead.space, harness)
            let c = try resident("Other", .claude, in: lead.space, harness)
            let list = try harness.callLeadTool(SquadTools.listAgents, lead: lead)
            XCTAssertTrue(list.text.contains("start with a prompt"))
            XCTAssertFalse(list.text.contains(a.id))
            XCTAssertTrue(list.text.contains(b.id))
            XCTAssertTrue(try harness.callLeadTool(SquadTools.createSquad, arguments([a, c]), lead: lead).isError)
            shell.setLeadStartsTasks(false, spaceID: lead.space)
            XCTAssertFalse(try harness.callLeadTool(SquadTools.createSquad, arguments([b, c]), lead: lead).isError)
            let sheet = try XCTUnwrap(harness.window.attachedSheet as? NewSquadSheet)
            let deferred = DeferredAgentLaunch(launch: .codex(resume: .session(b.uuid), mode: .default),
                                               title: nil, lastStatus: .idle, asked: nil, goesOn: false)
            b.task.addColumn(deferredAgent: deferred, agentUUID: b.uuid, cwd: b.task.cwd)
            b.task.closeColumn(at: try XCTUnwrap(b.task.columns.firstIndex { $0 === b.column }))
            XCTAssertTrue(shell.squadCandidates(inSpace: lead.space).contains { $0.id == b.id })
            let resumed = try XCTUnwrap(b.task.columns.first)
            let bare = AgentStandIn()
            defer { bare.remove() }
            b.task.addColumn(agentUUID: b.uuid)
            b.task.closeColumn(at: try XCTUnwrap(b.task.columns.firstIndex { $0 === resumed }))
            let column = try XCTUnwrap(b.task.columns.first)
            bare.launch(in: column, as: .codex)
            harness.waitUntil("bare Codex") { column.runsUnprovableCodex(snapshot: harness.shownReading()) }
            sheet.createPressed()
            XCTAssertFalse(sheet.problem.isHidden)
            XCTAssertFalse(shell.workspaces.contains { $0.squad != nil })
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty)
        }
    }

    func testTaskMustProposeEvenWhenLeadStartsWithoutAsking() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, lead = try harness.makeLead()
            let a = try resident("Requester", .claude, in: lead.space, harness)
            let b = try resident("Other", .claude, in: lead.space, harness)
            shell.setLeadStartsTasks(true, spaceID: lead.space)
            @MainActor func propose() throws -> NewSquadSheet {
                let result = try harness.callLeadTool(SquadTools.createSquad, arguments([a, b]), from: a.task, agentUUID: a.uuid)
                XCTAssertFalse(result.isError, result.text)
                XCTAssertTrue(result.text.contains("user must approve"))
                let sheet = try XCTUnwrap(harness.window.attachedSheet as? NewSquadSheet)
                XCTAssertTrue(sheet.proposed.stringValue.contains(a.task.title))
                XCTAssertEqual(sheet.choice?.seats.compactMap(\.keptID), [a.id, b.id])
                XCTAssertTrue(shell.pendingLeadNotices.isEmpty)
                XCTAssertFalse(shell.workspaces.contains { $0.squad != nil })
                XCTAssertTrue(a.prompt.typed.isEmpty && b.prompt.typed.isEmpty)
                return sheet
            }
            let cancelled = try propose()
            cancelled.cancelOperation(nil)
            harness.waitUntil("proposal closes") { harness.window.attachedSheet == nil }
            XCTAssertFalse(try a.say("No consent", to: "everyone", harness))
            let accepted = try propose()
            accepted.createPressed()
            let owner = try XCTUnwrap(shell.workspaces.first { $0.squad != nil })
            XCTAssertEqual(owner.squad?.present.map(\.agentUUID), [a.uuid, b.uuid])
            harness.waitUntil("approved introductions") {
                shell.typeMissionMessages()
                return a.prompt.input.contains("You are Requester") && b.prompt.input.contains("You are Other")
            }
        }
    }

    func testAddingToClassicAndLosingAccessWhileBusy() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, lead = try harness.makeLead()
            let a = try resident("Guest", .claude, in: lead.space, harness)
            try a.column.takeTurn([.userPromptSubmit])
            let classic = ["Maker", "Critic"].map { ["name": $0, "role": "checks"] }
            let created = try harness.callLeadTool(SquadTools.createSquad, ["shares": "Build", "brief": "Make it.", "agents": classic], lead: lead)
            XCTAssertFalse(created.isError, created.text)
            let owner = try XCTUnwrap(shell.workspaces.first { $0.squad != nil })
            shell.focusWorkspace(id: owner.id)
            let thread = try XCTUnwrap(owner.thread)
            thread.onAddAgent(true)
            let sheet = try XCTUnwrap(harness.window.attachedSheet as? SquadAgentSheet)
            try select(a, in: sheet.row)
            sheet.addPressed()
            XCTAssertTrue(try a.say("Hello", to: "Maker", harness))
            XCTAssertEqual(owner.columns.count, 2)
            let mail = try XCTUnwrap(owner.squad?.member(a.uuid)?.mail)
            XCTAssertTrue(shell.pendingLeadNotices.contains { $0.id == mail.id })
            XCTAssertTrue(shell.workspaceStore.moveWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === a.task }),
                                                            toProfile: WorkspaceProfile.defaultID))
            shell.saveState()
            XCTAssertNil(owner.squad?.member(a.uuid))
            XCTAssertNil(a.server.listing.squadRole)
            XCTAssertFalse(try a.say("Moved", to: "Maker", harness))
            XCTAssertFalse(shell.pendingLeadNotices.contains { $0.id == mail.id })
            try a.column.takeTurn([.stop])
            shell.typeMissionMessages()
            XCTAssertTrue(a.prompt.typed.isEmpty)
            XCTAssertEqual(owner.squad?.messages.map(\.text), ["Hello"])
            XCTAssertEqual(owner.squad?.present.map(\.name), ["Maker", "Critic"])
        }
    }
}
