import AppKit
import XCTest
@testable import Nirux

@MainActor
final class SquadNavigationTests: XCTestCase {
    private func fixture(_ harness: UIFlowHarness, connected: Bool = false) throws -> (WorkspaceState, [WorkspaceState]) {
        harness.window.appearance = Theme.appearance
        let shell = harness.shell, lead = try harness.makeLead()
        shell.stopHeartbeat()
        var squad = Squad(shares: "Field guide", seats: [], sharedBrief: "Prepare the next edition.")
        let agents = try ["Atlas", "Robin", "Ember", "Cedar", "Iris", "Linden"].map { name in
            if connected {
                let task = try harness.deferredSquadAgent(name, space: lead.space)
                let column = try XCTUnwrap(task.columns.first)
                let uuid = try XCTUnwrap(column.agentUUID)
                let session = try XCTUnwrap(column.deferredAgent?.launch.sessionID)
                task.wake = AgentWake(at: Date().timeIntervalSince1970 + 7200, reason: "Private check", agentUUID: uuid)
                XCTAssertTrue(squad.join(.init(spaceID: lead.space, workspaceID: task.id, conversation: .init(cli: .agy, id: session)),
                                         agentUUID: uuid, name: name, role: "Editor", character: try XCTUnwrap(task.character)))
                return task
            }
            let id = UUID().uuidString, uuid = UUID().uuidString
            shell.addWorkspace(title: name, cwd: harness.repo, profileID: lead.space, workspaceID: id,
                               initialAgentUUID: uuid, taskFolder: harness.repo, activate: false)
            let task = try XCTUnwrap(shell.workspaces.first { $0.id == id })
            shell.setResident(task, true)
            task.wake = AgentWake(at: Date().timeIntervalSince1970 + 7200, reason: "Private check", agentUUID: uuid)
            XCTAssertTrue(squad.join(.init(spaceID: lead.space, workspaceID: id, conversation: .init(cli: .agy, id: uuid)),
                                     agentUUID: uuid, name: name, role: "Editor", character: try XCTUnwrap(task.character)))
            return task
        }
        try squad.say("The maps are ready for review.", from: squad.present[0].agentUUID, to: "everyone", isYesNo: false, at: 1)
        squad.pause()
        shell.focusWorkspace(id: lead.workspace.id)
        shell.openKeptSquad(squad, inSpace: lead.space, askedBy: nil, activate: false)
        XCTAssertIdentical(shell.activeWorkspace, lead.workspace)
        return (try XCTUnwrap(shell.workspaces.first { $0.squad != nil }), agents)
    }

    func testSixMembersAtBothSidebarWidths() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, sidebar = shell.sidebar
            let (owner, agents) = try fixture(harness, connected: true)
            sidebar.animates = false
            let now = Date()
            sidebar.wallClock = { now }
            for width in [240, 360] {
                harness.window.setContentSize(NSSize(width: width == 240 ? 940 : 1320, height: 760))
                shell.sidebarFold.choose(true)
                sidebar.isExpanded = true
                shell.sidebarFold.chooseWidth(CGFloat(width))
                shell.relayout(animated: false)
                shell.updateSidebar()
                var rows = sidebar.lastInfos
                XCTAssertEqual(owner.thread?.missing, [])
                @MainActor func overBudget(_ id: String) -> SidebarTaskUsage? {
                    SidebarTaskUsage(UsageReport(sessions: [UsageSession(
                        key: UsageSessionKey(.claude, "s"), attribution: UsageAttribution(spaceID: owner.profileID, taskID: id),
                        events: [UsageEvent(timestamp: 0, model: "claude-opus-5-5", counts: TokenCounts(input: 9_000_000))]
                    )], now: 1), taskID: id, budget: 1_000_000)
                }
                for index in rows.indices where agents.prefix(4).contains(where: { $0.id == rows[index].id }) {
                    rows[index].usage = overBudget(rows[index].id)
                }
                let titles = ["Reconcile coastal trail distances", "Check overnight permit restrictions",
                              "Update the river crossing diagrams", "Verify high altitude route descriptions",
                              "Review accessible transit connections", "Proofread emergency contact tables",
                              "Replace outdated winter maps", "Compare print and mobile editions"]
                let tasks = (1...35).map { number in
                    let title = number <= titles.count ? titles[number - 1] : "Review chapter \(number)"
                    let column = ColumnInfo(index: 0, processName: "claude", abbreviatedCwd: "~/guide", isFocused: false,
                                            isWebView: false, webTitle: nil, terminalTitle: nil, agentStatus: number.isMultiple(of: 2) ? .working : .idle,
                                            isEditor: false, editorFileName: nil)
                    var task = WorkspaceInfo(id: "task-\(number)", index: number + 100, title: title, profileID: owner.profileID,
                                             isInactive: false, columnCount: 1, focusedColumn: 0, gitBranch: "review/\(number)", notification: nil,
                                             isActive: false, columns: [column], prInfo: nil, diffStats: nil, purpose: nil, nextStep: nil, blocker: nil,
                                             phase: .active, lastSummary: nil, lastActivityAt: now.timeIntervalSince1970 - Double(number) * 240)
                    if number <= titles.count { task.usage = overBudget(task.id) }
                    return task
                }
                rows.insert(contentsOf: tasks, at: try XCTUnwrap(rows.firstIndex { $0.id == owner.id }))
                sidebar.update(profiles: sidebar.lastProfiles, workspaces: rows)
                sidebar.rebuildContent()
                sidebar.revealActiveRow()
                XCTAssertEqual(sidebar.frame.width, CGFloat(width))
                let lead = try XCTUnwrap(sidebar.leadInfos.first)
                XCTAssertEqual(sidebar.taskPosition(tasks[2].id, after: tasks[0].id), 1)
                let order = [lead.id, owner.id] + agents.map(\.id) + tasks.map(\.id)
                XCTAssertEqual(sidebar.builtRows().map(\.id), order)
                let budgets = sidebar.expandedViews.compactMap { $0 as? SidebarRowButton }.filter { $0.purpose == .budget }
                XCTAssertEqual(budgets.count, 4 + titles.count)
                XCTAssertTrue(budgets.allSatisfy { $0.onPress != nil && $0.canBecomeKeyView })
                for row in rows where row.usage?.isOverBudget == true {
                    let choices = sidebar.offersMenu(of: row).items.map(\.title)
                    XCTAssertTrue(row.budgetChoices.allSatisfy { choices.contains($0.title) })
                }
                let fold = try XCTUnwrap(sidebar.expandedViews.compactMap { $0 as? SidebarRowButton }.first { $0.purpose == .fold })
                for _ in 0..<50 { sidebar.update(profiles: sidebar.lastProfiles, workspaces: rows) }
                XCTAssertTrue(sidebar.expandedViews.contains(fold))
                for _ in 0..<5 { sidebar.rebuildContent() }
                XCTAssertEqual(sidebar.builtRows().map(\.id), order)
                XCTAssertEqual(sidebar.drawnFacts().leftoverViews, 0)
                XCTAssertEqual(sidebar.drawnFacts().foldGhosts, 0)
                try harness.captureSquad(sidebar, "sidebar-\(width)")
                let row = try XCTUnwrap(sidebar.builtRows().first { $0.id == tasks[14].id })
                sidebar.scrollToRow(row.frame)
                try harness.captureSquad(sidebar, "tasks-\(width)")
            }
            shell.sidebarFold.choose(false)
            sidebar.isExpanded = false
            shell.relayout(animated: false)
            sidebar.layoutSubtreeIfNeeded()
            sidebar.showIconRail()
            XCTAssertTrue(sidebar.showsRail)
            XCTAssertTrue(sidebar.railContent.residents.first?.isSquad == true)
            XCTAssertEqual(sidebar.railContent.residents.map(\.id), [owner.id] + agents.map(\.id))
            try harness.captureSquad(sidebar, "rail")
            sidebar.iconRail.onSelect?(owner.id)
            XCTAssertIdentical(shell.activeWorkspace, owner)
            sidebar.iconRail.onSelect?(agents[0].id)
            XCTAssertIdentical(shell.activeWorkspace, agents[0])
        }
    }

    func testOpeningFoldingAndRestoringTheOriginalTerminal() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, sidebar = shell.sidebar
            let (owner, agents) = try fixture(harness)
            let ids = shell.workspaces.map(\.id)
            let lead = try XCTUnwrap(shell.activeWorkspace)
            shell.sidebarFold.choose(true)
            sidebar.isExpanded = true
            sidebar.animates = false
            shell.relayout(animated: false)
            shell.updateSidebar()
            sidebar.rebuildContent()
            let order = [lead.id, owner.id] + agents.map(\.id)
            XCTAssertEqual(sidebar.builtRows().map(\.id), order)
            XCTAssertEqual(shell.drawnOrder(shell.workspaceStore.visibleWorkspaceIndices).map { shell.workspaces[$0].id }, order)
            let open = try XCTUnwrap(shell.banner?.buttons.first)
            XCTAssertEqual(open.title, "Open Field guide")
            try harness.captureSquad(try XCTUnwrap(shell.banner), "banner")
            open.performClick(nil)
            XCTAssertIdentical(shell.activeWorkspace, owner)
            let thread = try XCTUnwrap(owner.thread)
            XCTAssertTrue(owner.isThreadFocused)
            XCTAssertTrue(thread.field.accessibilityHelp()?.contains("Everyone") == true)
            harness.type("@Robin Draft", into: thread.field)
            XCTAssertTrue(thread.field.accessibilityHelp()?.contains("Only Robin wakes") == true)
            thread.field.currentEditor()?.moveToEndOfDocument(nil)
            try harness.captureSquad(thread, "thread")
            let agent = agents[1]
            let target = try XCTUnwrap(agent.columns.first)
            let button = try XCTUnwrap(sidebar.expandedViews.compactMap { $0 as? SidebarRowButton }.first {
                $0.purpose == .open && $0.accessibilityLabel()?.contains("Robin") == true
            })
            XCTAssertTrue(button.accessibilityPerformPress())
            XCTAssertIdentical(shell.activeWorkspace, agent)
            XCTAssertIdentical(shell.columnOnScreen, target)
            let header = try XCTUnwrap(target.terminalHeader)
            XCTAssertTrue(header.title.contains("Private"))
            XCTAssertTrue(header.title.contains("Reconnect"))
            XCTAssertTrue(button.accessibilityLabel()?.contains("Reconnect") == true)
            try harness.captureSquad(header, "private")
            try harness.captureSquad(sidebar, "disconnected")
            let fold = try XCTUnwrap(sidebar.expandedViews.compactMap { $0 as? SidebarRowButton }.first { $0.purpose == .fold })
            XCTAssertTrue(fold.accessibilityLabel()?.contains("Collapse Field guide") == true)
            XCTAssertTrue(fold.accessibilityPerformPress())
            XCTAssertTrue(owner.squadPosition.folded)
            XCTAssertIdentical(shell.activeWorkspace, agent)
            XCTAssertEqual(sidebar.builtRows().map(\.id), [lead.id, owner.id])
            XCTAssertEqual(sidebar.railContent.selectedID, owner.id)
            XCTAssertTrue(sidebar.squads.foldedSelection?.squad?.detail.contains("Robin") == true)
            XCTAssertTrue(sidebar.squads.foldedSelection?.squad?.detail.contains("Paused") == true)
            XCTAssertFalse(sidebar.squads.foldedSelection?.squad?.detail.contains("Private") == true)
            try harness.captureSquad(sidebar, "folded")
            let back = try XCTUnwrap(header.leadingButtons.first)
            XCTAssertTrue(back.accessibilityLabel()?.contains("Back to Field guide") == true)
            back.performClick(nil)
            XCTAssertIdentical(shell.activeWorkspace, owner)
            XCTAssertEqual(thread.field.stringValue, "@Robin Draft")
            XCTAssertEqual(shell.workspaces.map(\.id), ids)
            shell.selectProfile(WorkspaceProfile.defaultID)
            XCTAssertTrue(sidebar.squads.owners.isEmpty)
            let entries = shell.quickSwitchWorkspaces(snapshot: ProcessSnapshot(), now: Date().timeIntervalSince1970)
            XCTAssertEqual(entries.filter { $0.id == owner.id }.count, 1)
            XCTAssertEqual(entries.filter { $0.id == agent.id }.count, 1)
            shell.sideEffects.appIsActive = { true }
            shell.isSidebarExpanded = true
            let news = AgentLast(at: Date().timeIntervalSince1970 - 720, state: .unread, words: "Private report")
            agent.last = news
            shell.openWorkspace(id: agent.id)
            XCTAssertEqual(agent.last, news)
            XCTAssertTrue(sidebar.lastInfos.first { $0.id == agent.id }?.last?.isNew == true)
            XCTAssertFalse(sidebar.squads.foldedSelection?.squad?.detail.contains("Private report") == true)
            XCTAssertEqual(shell.activeProfileID, owner.profileID)
            XCTAssertTrue(sidebar.squads.groups.first?.squad?.folded == true)
            XCTAssertIdentical(shell.columnOnScreen, target)
            shell.saveState()
            shell.workspaces.flatMap(\.columns).forEach { $0.pty?.markClosed() }
            shell.restoreState()
            let restored = try XCTUnwrap(shell.workspaces.first { $0.id == owner.id })
            XCTAssertTrue(restored.squadPosition.folded)
            XCTAssertEqual(restored.squad?.messages, owner.squad?.messages)
            XCTAssertEqual(shell.activeWorkspace?.id, agent.id)
            XCTAssertEqual(sidebar.squads.foldedSelection?.id, owner.id)
            let reopened = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertEqual(reopened.last, news)
            shell.isSidebarExpanded = true
            sidebar.onFoldSquad?(restored.id)
            XCTAssertEqual(reopened.last?.state, .read)
            XCTAssertEqual(sidebar.squads.groups.first { $0.id == agent.id }?.last?.isNew, false)
            shell.removeKeptAgent(try XCTUnwrap(target.agentUUID), from: restored)
            XCTAssertEqual(sidebar.squads.residents.map(\.id), [agent.id])
            XCTAssertNil(sidebar.squads.parent[agent.id])
            XCTAssertTrue(shell.activeWorkspace?.columns.first?.terminalHeader?.leadingButtons.isEmpty == true)
        }
    }

    func testSharedDraftKeepsItsRecipientAcrossAPrivateVisit() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let (owner, agents) = try fixture(harness)
            shell.openSquadDestination(owner.id)
            let thread = try XCTUnwrap(owner.thread)
            let robin = try XCTUnwrap(agents[1].columns.first?.agentUUID)
            let atlas = try XCTUnwrap(agents[0].columns.first?.agentUUID)
            harness.type("@Robin Draft", into: thread.field)
            thread.onOpen(robin)
            XCTAssertIdentical(shell.activeWorkspace, agents[1])
            shell.removeKeptAgent(robin, from: owner)
            try owner.squad?.say("Publish?", from: atlas, to: "user", at: 2)
            shell.openSquadDestination(owner.id)
            let before = try XCTUnwrap(owner.squad)
            let launches = harness.agentLaunches
            XCTAssertTrue(before.isPaused)
            XCTAssertTrue(thread.field.accessibilityHelp()?.contains("Can’t send to @Robin") == true)
            harness.submit(thread.field.stringValue, into: thread.field)
            XCTAssertEqual(thread.field.stringValue, "@Robin Draft")
            XCTAssertEqual(owner.squad, before)
            XCTAssertEqual(harness.agentLaunches, launches)
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty)
            try harness.captureSquad(thread, "stale")
            harness.submit("@Robin Draft revised", into: thread.field)
            harness.submit("Draft revised", into: thread.field)
            XCTAssertEqual(owner.squad, before)
            harness.type("", into: thread.field)
            harness.type("Yes", into: thread.field)
            XCTAssertTrue(thread.field.accessibilityHelp()?.contains("Answering Atlas") == true)
            try harness.captureSquad(thread, "asker")
            owner.squad?.dismissWait()
            harness.submit("Yes please", into: thread.field)
            XCTAssertEqual(owner.squad?.messages, before.messages)
            XCTAssertTrue(owner.squad?.isPaused == true)
            harness.submit("@everyone Wait", into: thread.field)
            XCTAssertEqual(thread.field.stringValue, "")
            XCTAssertEqual(owner.squad?.messages.last?.to, .everyone)
            XCTAssertEqual(owner.squad?.messages.last?.text, "Wait")
            XCTAssertFalse(owner.squad?.isPaused == true)
            harness.submit("@Atlas: Yes", into: thread.field)
            XCTAssertEqual(owner.squad?.messages.last?.to, .member("Atlas"))
            XCTAssertNil(owner.squad?.openQuestion)
        }
    }

    func testSubmitRechecksMembershipBeforeTheNextSidebarPass() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let (owner, agents) = try fixture(harness)
            shell.openSquadDestination(owner.id)
            let field = try XCTUnwrap(owner.thread?.field)
            let messages = owner.squad?.messages
            harness.type("@Robin Draft", into: field)
            agents[1].isResident = false
            XCTAssertTrue(field.accessibilityHelp()?.contains("Only Robin wakes") == true)
            harness.submit(field.stringValue, into: field)
            XCTAssertTrue(field.accessibilityHelp()?.contains("Can’t send to @Robin") == true)
            XCTAssertEqual(field.stringValue, "@Robin Draft")
            XCTAssertEqual(owner.squad?.messages, messages)
            XCTAssertTrue(owner.squad?.isPaused == true)
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty)
        }
    }

    private func mouse(
        _ type: NSEvent.EventType, in row: NSRect, _ sidebar: SidebarView, modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        let window = try XCTUnwrap(sidebar.window)
        let point = sidebar.contentDocumentView.convert(NSPoint(x: row.midX, y: row.midY), to: nil)
        return try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
        ))
    }

    func testVerifiedDeferredPickerSelectionDropAndRevocation() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, sidebar = shell.sidebar, lead = try harness.makeLead()
            let a = try harness.deferredSquadAgent("Reed", space: lead.space)
            let b = try harness.deferredSquadAgent("Frost", space: lead.space)
            let blocked = try harness.deferredSquadAgent("Clouds", space: lead.space, exact: false)
            _ = try harness.deferredSquadAgent("Elsewhere", space: WorkspaceProfile.defaultID)
            let list = try harness.callLeadTool(SquadTools.listAgents, lead: lead)
            XCTAssertFalse(list.isError)
            XCTAssertTrue(list.text.contains("Clouds") && list.text.contains("Reconnect nirux"), list.text)
            XCTAssertFalse(list.text.contains("Elsewhere"))
            XCTAssertFalse(list.text.contains(try XCTUnwrap(a.columns.first?.deferredAgent?.launch.sessionID)))
            XCTAssertEqual(list.text.components(separatedBy: "kept_id ").count - 1, 2)
            let candidates = shell.squadCandidates(inSpace: lead.space)
            XCTAssertEqual(Set(candidates.map(\.kept.workspaceID)), [a.id, b.id])
            let index = try XCTUnwrap(sidebar.lastInfos.first { $0.id == a.id }).index
            harness.perform(["Select for Squad"], in: sidebar.workspaceActionMenu(workspaceIndex: index, columnIndex: nil))
            shell.sidebarFold.choose(true)
            sidebar.isExpanded = true
            shell.relayout(animated: false)
            sidebar.layoutSubtreeIfNeeded()
            sidebar.rebuildContent()
            sidebar.revealActiveRow()
            let other = try XCTUnwrap(sidebar.builtRows().first { $0.id == b.id }?.frame)
            sidebar.mouseDown(with: try mouse(.leftMouseDown, in: other, sidebar, modifiers: [.command]))
            XCTAssertEqual(sidebar.squadSelection, [a.id, b.id])
            harness.perform(["New Squad with 2 Agents…"], in: sidebar.workspaceActionMenu(workspaceIndex: index, columnIndex: nil))
            let sheet = try XCTUnwrap(harness.window.attachedSheet as? NewSquadSheet)
            XCTAssertEqual(Set(sheet.rows.compactMap { $0.candidate?.id }), Set(candidates.map(\.id)))
            try harness.captureSquad(try XCTUnwrap(sheet.contentView), "picker")
            XCTAssertTrue(sheet.recovery.itemArray.contains { $0.title == blocked.title })
            sheet.shares.stringValue = "Winter"
            sheet.brief.string = "Review."
            for row in sheet.rows { row.role.stringValue = "Editor" }
            let launches = harness.restoredAgentLaunches
            shell.setResident(b, false)
            sheet.createPressed()
            XCTAssertFalse(sheet.problem.isHidden)
            XCTAssertEqual(harness.restoredAgentLaunches, launches)
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty)
            sheet.cancelOperation(nil)
            harness.waitUntil("cancelled proposal") { harness.window.attachedSheet == nil }
            shell.setResident(b, true)
            let args = ["shares": "Snow", "brief": "Review.", "agents": [["name": "Art", "role": "Draw"], ["name": "Text", "role": "Edit"]]] as [String: Any]
            let result = try harness.callLeadTool(SquadTools.createSquad, args, lead: lead)
            XCTAssertFalse(result.isError, result.text)
            let owner = try XCTUnwrap(shell.workspaces.first { $0.squad != nil })
            XCTAssertTrue(result.text.contains("above Tasks"), result.text)
            sidebar.layoutSubtreeIfNeeded()
            sidebar.rebuildContent()
            sidebar.revealActiveRow()
            let frame = try XCTUnwrap(sidebar.builtRows().first { $0.id == owner.id }?.frame)
            let resident = try XCTUnwrap(sidebar.builtRows().first { $0.id == a.id }?.frame)
            let action = sidebar.expandedViews.compactMap { $0 as? SidebarRowButton }.first {
                $0.purpose == .open && $0.accessibilityLabel()?.contains("Reed") == true
            }
            XCTAssertTrue(action?.accessibilityCustomActions()?.contains { $0.name == "Add to Snow…" } == true)
            XCTAssertTrue(sidebar.visibleList.contains(NSPoint(x: frame.midX, y: frame.midY)))
            sidebar.rowPressHolds = { _ in false }
            NSApp.postEvent(try mouse(.leftMouseDragged, in: frame, sidebar), atStart: false)
            NSApp.postEvent(try mouse(.leftMouseUp, in: frame, sidebar), atStart: false)
            sidebar.mouseDown(with: try mouse(.leftMouseDown, in: resident, sidebar))
            XCTAssertNil(sidebar.workspaceDrag)
            let add = try XCTUnwrap(harness.window.attachedSheet as? SquadAgentSheet)
            XCTAssertEqual(add.row.candidate?.kept.workspaceID, a.id)
            XCTAssertEqual(owner.squad?.present.count, 2)
            owner.squad?.pause()
            add.row.role.stringValue = "Check"
            add.addPressed()
            XCTAssertEqual(owner.squad?.present.count, 3)
            XCTAssertEqual(sidebar.squads.parent[a.id], owner.id)
            XCTAssertEqual(harness.restoredAgentLaunches, launches)
            let child = try XCTUnwrap(owner.columns.last)
            let button = try XCTUnwrap(sidebar.expandedViews.compactMap { $0 as? SidebarRowButton }.first {
                $0.purpose == .member(child.agentUUID ?? "")
            })
            let hit = sidebar.contentDocumentView.hitTest(NSPoint(x: button.frame.midX, y: button.frame.midY))
            XCTAssertIdentical(hit, button)
            try harness.captureSquad(sidebar, "mixed")
            button.performClick(nil)
            XCTAssertIdentical(shell.columnOnScreen, child)
            XCTAssertFalse(owner.isThreadFocused)
            sidebar.clickRow(try XCTUnwrap(sidebar.lastInfos.first { $0.id == owner.id }).index)
            XCTAssertTrue(owner.isThreadFocused)
            XCTAssertEqual(Array(sidebar.railContent.residents.map(\.id).prefix(4)), [owner.id] + owner.columns.compactMap(\.agentUUID) + [a.id])
            shell.removeKeptAgent(try XCTUnwrap(a.columns.first?.agentUUID), from: owner)
            XCTAssertTrue(shell.squadCandidates(inSpace: lead.space).contains { $0.kept.workspaceID == a.id })
        }
    }

    func testTwoSquadsWithoutLeadAndDissolution() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, sidebar = shell.sidebar, space = WorkspaceProfile.defaultID
            shell.stopHeartbeat()
            let agents = try ["River", "Pine", "Sage", "Reef", "Brook"].map { try harness.deferredSquadAgent($0, space: space) }
            let original = sidebar.residentInfos.map(\.id)
            let north = try harness.pausedSquad("North", members: [agents[0], agents[3]])
            let south = try harness.pausedSquad("South", members: [agents[1], agents[4]])
            XCTAssertEqual(shell.banner?.buttons.first?.title, "Open North")
            shell.dismissBanner()
            XCTAssertEqual(shell.banner?.buttons.first?.title, "Open South")
            XCTAssertEqual(sidebar.squads.owners, [north.id, south.id])
            XCTAssertEqual(sidebar.residentInfos.map(\.id), [agents[2].id])
            XCTAssertTrue(sidebar.leadInfos.isEmpty)
            let speaker = try XCTUnwrap(north.squad?.present.first?.agentUUID)
            var squad = try XCTUnwrap(north.squad)
            squad.goOn()
            for n in 1..<Squad.longestTalk { try squad.say("Line \(n)", from: speaker, to: "everyone", at: Double(n)) }
            try squad.say("Publish?", from: speaker, to: "user", at: 20)
            north.squad = squad
            sidebar.onFoldSquad?(north.id)
            let status = try XCTUnwrap(sidebar.squads.groups.first { $0.id == north.id }?.squad)
            XCTAssertTrue(status.hasQuestion)
            XCTAssertTrue(status.reachedLimit)
            XCTAssertEqual(status.unread, 20)
            XCTAssertFalse(status.detail.contains("Publish"))
            XCTAssertEqual(sidebar.squads.groups.count, 4)
            shell.openWorkspace(id: north.id)
            XCTAssertTrue(north.isThreadFocused)
            shell.focusWorkspace(.down)
            XCTAssertIdentical(shell.activeWorkspace, south)
            shell.focusWorkspace(.up)
            XCTAssertIdentical(shell.activeWorkspace, north)
            for owner in [north, south] {
                shell.closeWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === owner }))
                harness.waitUntil("thread closed") { !shell.workspaces.contains { $0 === owner } }
            }
            XCTAssertEqual(sidebar.residentInfos.map(\.id), original)
            XCTAssertTrue(sidebar.squads.owners.isEmpty)
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty)
            for agent in agents { XCTAssertTrue(shell.workspaces.contains { $0 === agent }) }
        }
    }

    func testResumeCommandRequiresTheSameClosedConversation() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, lead = try harness.makeLead()
            let id = UUID().uuidString, conversation = UUID().uuidString
            shell.addWorkspace(title: "Blue", cwd: harness.repo, profileID: lead.space, workspaceID: id, taskFolder: harness.repo)
            let task = try XCTUnwrap(shell.workspaces.first { $0.id == id })
            shell.setResident(task, true)
            let column = try XCTUnwrap(task.columns.first)
            harness.waitForShells(of: [task])
            column.restoredAgy = (conversation, Date().timeIntervalSince1970)
            harness.waitUntil("restored CLI at its shell") {
                shell.squadChoices(inSpace: lead.space).unavailable.contains { $0.resumeAgy == conversation }
            }
            let choices = shell.squadChoices(inSpace: lead.space)
            let entry = try XCTUnwrap(choices.unavailable.first { $0.workspaceID == task.id })
            let response = try harness.callLeadTool(SquadTools.listAgents, lead: lead)
            XCTAssertTrue(response.text.contains("Antigravity closed"))
            XCTAssertFalse(response.text.contains(conversation))
            XCTAssertTrue(choices.available.isEmpty)
            XCTAssertTrue(harness.copiedTexts.isEmpty)
            let launches = harness.agentLaunches
            shell.copySquadResume(entry, inSpace: lead.space)
            XCTAssertEqual(harness.copiedTexts, ["agy --no-server --conversation \(conversation)"])
            column.restoredAgy = nil
            shell.copySquadResume(entry, inSpace: lead.space)
            XCTAssertEqual(harness.copiedTexts.count, 1)
            XCTAssertEqual(harness.agentLaunches, launches)
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty)
        }
    }
}

extension UIFlowHarness {
    func captureSquad(_ view: NSView, _ name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["NIRUX_SQUAD_CAPTURES"] else { return }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        if let background = view.window?.backgroundColor, let context = NSGraphicsContext(bitmapImageRep: bitmap) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            background.setFill()
            NSRect(origin: .zero, size: NSSize(width: bitmap.pixelsWide, height: bitmap.pixelsHigh)).fill(using: .destinationOver)
            NSGraphicsContext.restoreGraphicsState()
        }
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
    }


    func pausedSquad(_ name: String, members: [WorkspaceState]) throws -> WorkspaceState {
        let space = shell.activeProfileID
        let choices = shell.squadChoices(inSpace: space)
        let seats = members.map { task in
            var seat = choices.seat(for: task)
            seat.role = "Review"
            return seat
        }
        var squad = try XCTUnwrap(shell.keptSquad(seats, shares: name, brief: "Draft.", inSpace: space))
        squad.pause()
        shell.openKeptSquad(squad, inSpace: space, askedBy: nil, activate: false)
        return try XCTUnwrap(shell.workspaces.first { $0.squad?.shares == name })
    }

    func deferredSquadAgent(_ name: String, space: String, exact: Bool = true) throws -> WorkspaceState {
        let id = UUID().uuidString
        shell.addWorkspace(title: name, cwd: repo, profileID: space, workspaceID: id, taskFolder: repo, activate: false)
        let task = try XCTUnwrap(shell.workspaces.first { $0.id == id })
        let launch = DeferredAgentLaunch(launch: .agy(resume: exact ? .session(UUID().uuidString) : .picker),
                                         title: nil, lastStatus: .idle, asked: nil, goesOn: false)
        let first = try XCTUnwrap(task.columns.first)
        task.addColumn(deferredAgent: launch, agentUUID: UUID().uuidString, cwd: repo)
        task.closeColumn(at: try XCTUnwrap(task.columns.firstIndex { $0 === first }))
        shell.setResident(task, true)
        return task
    }
}
