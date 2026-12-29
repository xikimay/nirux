import AppKit
import XCTest
@testable import Nirux

/// Runs the Space, Workspaces, Agent, Columns and Help menu items that used
/// to live only in the palette, through a NiruxApp bound to a real window
/// (see UIFlowHarness): each must reach the command its title names.
@MainActor
final class MenuBarFlowTests: XCTestCase {
    func testProductAndKnowledgeToggleOverAnEmptySpace() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let bar = MenuBar(shell: shell)
            shell.createSpace(NewSpacePanel.Draft(name: "New", colorHex: WorkspaceProfile.palette[1].hex, anchors: []))
            XCTAssertNil(shell.activeWorkspace)
            bar.run(["Space", "Product"])
            XCTAssertEqual(shell.productRegister?.space.id, shell.activeProfileID)
            XCTAssertTrue(shell.sidebar.navigation.productShown)
            bar.run(["Space", "Product"])
            XCTAssertNil(shell.productRegister)
            XCTAssertFalse(shell.sidebar.navigation.productShown)
            bar.run(["Space", "Knowledge"])
            XCTAssertEqual(shell.knowledgeView?.space.id, shell.activeProfileID)
            XCTAssertTrue(shell.sidebar.navigation.knowledgeShown)
            bar.run(["Space", "Knowledge"])
            XCTAssertNil(shell.knowledgeView)
            XCTAssertFalse(shell.sidebar.navigation.knowledgeShown)
        }
    }

    /// Space Settings… opens the window of the space in front.
    func testSpaceMenu() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let bar = MenuBar(shell: shell)

            // The sidebar's New Space… sheet; the space itself is made the
            // way its Create button does.
            bar.run(["Space", "New Space…"])
            harness.waitUntil("the New Space sheet") { shell.newSpacePanel?.panel?.isSheet == true }
            try XCTUnwrap(shell.newSpacePanel).cancelButton.performClick(nil)
            harness.waitUntil("the sheet to close") { harness.window.attachedSheet == nil }
            shell.createSpace(NewSpacePanel.Draft(name: "Menu", colorHex: WorkspaceProfile.palette[1].hex, anchors: []))
            let space = shell.activeProfileID
            XCTAssertNotEqual(space, WorkspaceProfile.defaultID)
            bar.run(["Space", "Space Settings…"])
            XCTAssertEqual(shell.spaceSettings?.spaceID, space)
            XCTAssertEqual(shell.spaceSettings?.selectedTab, .general)
            harness.submit("Menu Space", into: try XCTUnwrap(harness.waitForField(placeholder: "Space name")))
            XCTAssertEqual(shell.profiles.first { $0.id == space }?.name, "Menu Space")

            bar.run(["Space", "Previous Space"])
            XCTAssertEqual(shell.activeProfileID, WorkspaceProfile.defaultID)
            bar.run(["Space", "Space Settings…"])
            XCTAssertEqual(shell.spaceSettings?.spaceID, WorkspaceProfile.defaultID)
            shell.spaceSettings?.close()

            // ⌃⌘B, typed in a terminal, reaches the menu. No repository yet:
            // the board asks for one, and runs no gh.
            shell.projectBoardClient = ProjectBoardFlowTests.FakeGitHub(openPullRequests: "[]", runs: "[]")
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertNotNil(workspace.columns[safe: workspace.focusedIndex]?.pty)
            try harness.withApp { harness.press("b", keyCode: 0x0B, [.command, .control]) }
            XCTAssertEqual(workspace.columns[safe: workspace.focusedIndex]?.projectBoard?.projectID, WorkspaceProfile.defaultID)
            harness.waitUntil("Board Settings to open") { shell.boardSettingsPanel?.hostView != nil }
            XCTAssertEqual(shell.spaceSettings?.selectedTab, .board)
            shell.spaceSettings?.close()

            harness.recordSession("space-menu", of: workspace)
            XCTAssertEqual(bar.item(["Space", "Session History…"])?.isHidden, false)
            bar.run(["Space", "Session History…"])
            let history = try XCTUnwrap(shell.sessionHistoryPanel)
            XCTAssertTrue(history.isVisible)
            history.dismiss()

            bar.run(["Space", "Clean Up Merged Worktrees…"])
            let cleanup = try XCTUnwrap(shell.worktreeCleanupPanel)
            harness.waitUntil("the worktree inspected") {
                cleanup.candidates.contains { $0.path.comparablePath == harness.worktree.comparablePath && $0.inspection != nil }
            }
            cleanup.dismiss()
        }
    }

    func testWorkspacesMenu() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let bar = MenuBar(shell: shell)

            // Lists the worktrees off the main thread, then opens the palette.
            bar.run(["Workspaces", "Open Worktree…"])
            harness.waitUntil("the worktree list") {
                shell.commandPalette?.isVisible == true
                    && shell.commandPalette?.filteredActions.map(\.title) == [harness.worktreeBranch]
            }
            shell.commandPalette?.dismiss()

            bar.run(["Workspaces", "New…"])
            harness.waitUntil("the sheet") { shell.newTaskPanel?.panel?.isSheet == true }
            let sheet = try XCTUnwrap(shell.newTaskPanel)
            harness.waitUntil("the space's info") { sheet.info != nil }
            sheet.cancelButton.performClick(nil)
            XCTAssertNil(shell.newTaskPanel)

            bar.run(["Workspaces", NiruxShellView.newSquadTitle])
            (harness.window.attachedSheet as? NewSquadSheet)?.closeSheet()
            XCTAssertNil(harness.window.attachedSheet)

            // The context of the workspace in front, not the first one.
            shell.addWorkspace(title: "second", cwd: harness.worktree)
            let second = try XCTUnwrap(shell.activeWorkspace)
            bar.run(["Workspaces", "Edit Context…"])
            let nextStep = try XCTUnwrap(harness.waitForField(placeholder: "What should happen next?"))
            nextStep.stringValue = "From the menu bar"
            try XCTUnwrap(nextStep.window?.contentView.flatMap { UIFlowHarness.button(titled: "Save Context", in: $0) })
                .performClick(nil)
            XCTAssertEqual(second.nextStep, "From the menu bar")
            XCTAssertEqual(shell.workspaces.filter { $0.nextStep == "From the menu bar" }.count, 1)

            // New Sub-task…, under the task in front: not in General, where
            // no task starts.
            let newSubtask = ["Workspaces", SidebarView.newSubtaskTitle]
            XCTAssertFalse(bar.isEnabled(newSubtask))
            let space = try NewTaskFlowTests.anchoredSpace(harness)
            shell.addWorkspace(title: "task", cwd: harness.worktree, profileID: space.id)
            let task = try XCTUnwrap(shell.activeWorkspace)
            bar.run(newSubtask)
            harness.waitUntil("the sub-task's sheet") { shell.newTaskPanel?.panel?.isSheet == true }
            let subtaskSheet = try XCTUnwrap(shell.newTaskPanel)
            XCTAssertEqual(subtaskSheet.subtaskParentID, task.id)
            XCTAssertFalse(bar.isEnabled(newSubtask), "the sheet is up")
            harness.waitUntil("the space's info") { subtaskSheet.info != nil }
            subtaskSheet.cancelButton.performClick(nil)
        }
    }

    func testAgentColumnsAndHelpMenus() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let bar = MenuBar(shell: shell)
            let workspace = try XCTUnwrap(shell.activeWorkspace)

            bar.run(["Agent", "New Claude Code"])
            bar.run(["Agent", "New Codex"])
            bar.run(["Agent", "New Antigravity"])
            bar.run(["Agent", "New Grok Build"])
            XCTAssertEqual(
                harness.agentLaunches.map { $0.split(separator: " ").prefix(2).joined(separator: " ") },
                ["command claude", "command codex", "command agy", "command grok"]
            )

            shell.branchReviewReader = BranchReviewPageTests.reader
            bar.run(["Agent", "Review Branch"])
            let review = try XCTUnwrap(workspace.columns[safe: workspace.focusedIndex]?.branchReview)
            XCTAssertEqual(review.worktree, workspace.cwd)
            harness.waitUntil("the review to read its branch") { review.snapshot != nil }

            bar.run(["Agent", "Install Skills"])
            XCTAssertEqual(harness.alerts, ["Skills Installed"])
            bar.run(["Agent", NiruxShellView.installNiruxCommandTitle])
            XCTAssertEqual(harness.alerts.last, NiruxShellView.niruxCommandInstalled)

            bar.run(["Columns", "Open Editor"])
            let editor = try XCTUnwrap(workspace.columns[safe: workspace.focusedIndex]?.editorColumn)
            harness.waitUntil("the editor to open README.md") { editor.activePath == harness.repo + "/README.md" }

            shell.onboardingState = .dismissed
            bar.run(["Help", "Getting Started"])
            XCTAssertEqual(shell.onboardingState, .pending)

            bar.run(["Help", "What’s New"])
            let whatsNew = try XCTUnwrap(shell.whatsNewWindow)
            defer { whatsNew.close() }
            XCTAssertTrue(whatsNew.window?.isVisible == true)
        }
    }
}

// MARK: - The Lead (docs/design/spaces.md, "The Lead")

extension MenuBarFlowTests {
    /// ⌃⌘L starts the space's Lead (none in General), comes back to it from
    /// elsewhere, and never makes a second one. The Lead stays on top of its
    /// space, keeps its Missions with handoffs off, saves as the Lead, and
    /// closes from Space Settings › Lead only once the user confirms.
    func testLeadFromTheSpaceMenu() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let bar = MenuBar(shell: shell)
            shell.projectBoardClient = ProjectBoardFlowTests.FakeGitHub(openPullRequests: "[]", runs: "[]")
            XCTAssertFalse(bar.isEnabled(["Space", "Lead"]), "General has no Lead")
            XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.missionHandoffsEnabled = false })

            shell.createSpace(NewSpacePanel.Draft(name: "Client", colorHex: WorkspaceProfile.palette[1].hex, anchors: []))
            let space = shell.activeProfileID
            XCTAssertFalse(bar.isEnabled(["Space", "Lead"]), "a new space has no team")
            shell.setTeam(true, spaceID: space)
            XCTAssertTrue(bar.isEnabled(["Space", "Lead"]))
            bar.run(["Space", "Lead"])
            let lead = try XCTUnwrap(shell.leadWorkspace(inSpace: space))
            XCTAssertTrue(shell.activeWorkspace === lead)
            XCTAssertEqual(lead.title, "Lead")
            XCTAssertEqual(harness.agentLaunches.last.map { $0.hasPrefix("command claude") }, true)
            XCTAssertEqual(harness.agentLaunches.last.map { $0.contains("Lead · Client") }, true, "names the session")
            XCTAssertEqual(lead.columns.compactMap { $0.projectBoard?.projectID }, [space], "the Board beside Claude")
            XCTAssertEqual(lead.focusedIndex, 0, "Claude keeps the keyboard")
            let environment = lead.terminalEnvironment(agentUUID: UUID().uuidString)
            XCTAssertEqual(environment["NIRUX_LEAD"], "1")
            XCTAssertEqual(environment["NIRUX_MISSION_HANDOFFS"], "1", "its tasks report to it with handoffs off")
            XCTAssertNil(environment["ANTHROPIC_MODEL"], "the Lead's model is its Claude's launch line, not its terminal's")
            XCTAssertEqual(environment["CLAUDE_CODE_SUBAGENT_MODEL"], "opus")
            XCTAssertEqual(harness.agentLaunches.last.map { $0.contains("--model") && $0.contains("fable") }, true, "a new Lead on Fable")
            // The Board, without settings yet, doesn't open them over Claude.
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            XCTAssertNil(shell.spaceSettings)

            shell.addWorkspace(title: "plain", cwd: harness.repo, profileID: space)
            let plain = try XCTUnwrap(shell.activeWorkspace)
            let plainEnvironment = plain.terminalEnvironment(agentUUID: UUID().uuidString)
            XCTAssertEqual(plainEnvironment["NIRUX_LEAD"], "", "blank, not inherited")
            XCTAssertEqual(plainEnvironment["CLAUDE_CODE_ENTRYPOINT"], "", "an SDK run's would make its agents headless")
            XCTAssertNil(plainEnvironment["NIRUX_MISSION_HANDOFFS"])
            XCTAssertNil(plainEnvironment["ANTHROPIC_MODEL"])
            XCTAssertEqual(plainEnvironment["CLAUDE_CODE_SUBAGENT_MODEL_FORCE"], "1", "its subagents on Opus all the same")
            XCTAssertTrue(bar.isEnabled(["Space", "Lead"]))
            bar.run(["Space", "Lead"])
            XCTAssertTrue(shell.activeWorkspace === lead)
            shell.startLead(spaceID: space)
            XCTAssertEqual(shell.workspaces.filter(\.isLead).count, 1)

            // On top of its space, for good.
            let index = { (workspace: WorkspaceState) in try XCTUnwrap(shell.workspaces.firstIndex { $0 === workspace }) }
            let store = shell.workspaceStore
            XCTAssertEqual(store.visibleWorkspaceIndices(in: space), [try index(lead), try index(plain)])
            XCTAssertFalse(store.moveWorkspace(at: try index(plain), delta: -1))
            XCTAssertFalse(store.moveWorkspace(at: try index(lead), delta: 1))
            XCTAssertFalse(store.setWorkspaceInactive(at: try index(lead), true))
            XCTAssertFalse(store.moveWorkspace(at: try index(lead), toProfile: WorkspaceProfile.defaultID))
            XCTAssertEqual(store.visibleWorkspaceIndices(in: space).first, try index(lead))
            let menuTitles = { (workspace: WorkspaceState) in
                shell.sidebar.workspaceActionMenu(workspaceIndex: try index(workspace), columnIndex: nil).items.map(\.title)
            }
            XCTAssertFalse(try menuTitles(lead).contains("Organize"))
            XCTAssertTrue(try menuTitles(plain).contains("Organize"))
            XCTAssertEqual(shell.persistedState().workspaces.filter(\.isLead).map(\.id), [lead.id])

            // Off asks first: cancelled, the Lead stays.
            shell.showSpaceSettings(profileID: space, tab: .lead)
            let pane = try XCTUnwrap(shell.spaceSettings?.lead)
            let flip = { (state: NSControl.StateValue) in
                pane.leadSwitch.state = state
                XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(pane.leadSwitch.action), to: pane.leadSwitch.target, from: pane.leadSwitch))
            }
            XCTAssertEqual(pane.leadSwitch.state, .on)
            try flip(.off)
            XCTAssertEqual(harness.alerts.last, "Close workspace “Lead”?")
            XCTAssertNotNil(shell.leadWorkspace(inSpace: space))
            XCTAssertEqual(pane.leadSwitch.state, .on)
            harness.alertResponses = [.alertSecondButtonReturn]
            try flip(.off)
            XCTAssertNil(shell.leadWorkspace(inSpace: space))
            XCTAssertEqual(pane.leadSwitch.state, .off)

            // On again at once: a new Lead, the only one saved while the
            // first is still on its way out.
            try flip(.on)
            let second = try XCTUnwrap(shell.leadWorkspace(inSpace: space))
            XCTAssertFalse(second === lead)
            XCTAssertEqual(pane.leadSwitch.state, .on)
            XCTAssertEqual(shell.persistedState().workspaces.filter(\.isLead).map(\.id), [second.id])
            harness.waitUntil("the first Lead's workspace to go") { !shell.workspaces.contains { $0 === lead } }
            shell.spaceSettings?.close()

            // Deleting its space leaves a plain workspace in General.
            XCTAssertTrue(store.deleteProfile(id: space))
            XCTAssertFalse(second.isLead)
            XCTAssertEqual(second.profileID, WorkspaceProfile.defaultID)
        }
    }

    /// An empty space offers its Lead; General doesn't.
    func testEmptySpaceStartsItsLead() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.projectBoardClient = ProjectBoardFlowTests.FakeGitHub(openPullRequests: "[]", runs: "[]")
            shell.createSpace(NewSpacePanel.Draft(name: "Empty", colorHex: WorkspaceProfile.palette[2].hex, anchors: []))
            let space = shell.activeProfileID
            let view = shell.emptySpaceView
            XCTAssertFalse(view.isHidden)
            XCTAssertTrue(view.startLeadButton.isHidden, "a new space has no team")
            shell.setTeam(true, spaceID: space)
            XCTAssertFalse(view.startLeadButton.isHidden)
            view.startLeadButton.performClick(nil)
            let lead = try XCTUnwrap(shell.leadWorkspace(inSpace: space))
            XCTAssertTrue(shell.activeWorkspace === lead)
            XCTAssertTrue(view.isHidden)
        }
    }

    /// Space Settings › Lead says where the running Lead works, not where a
    /// new one would; parking the active card hands over to the next card,
    /// not to the Lead above them.
    func testWhereTheLeadWorksAndParkingPastIt() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.projectBoardClient = ProjectBoardFlowTests.FakeGitHub(openPullRequests: "[]", runs: "[]")
            shell.createSpace(NewSpacePanel.Draft(name: "Where", colorHex: WorkspaceProfile.palette[3].hex, anchors: []))
            let space = shell.activeProfileID
            shell.startLead(spaceID: space)
            let lead = try XCTUnwrap(shell.leadWorkspace(inSpace: space))
            let place = { shell.spaceSettingsLeadModel(for: try XCTUnwrap(shell.profiles.first { $0.id == space })).place }
            XCTAssertEqual(try place(), .home)
            let repository = SpaceAnchor(kind: .gitRepository(commonDir: harness.repo + "/.git"), name: "repo")
            XCTAssertTrue(shell.workspaceStore.addAnchor(repository, toProfile: space))
            XCTAssertEqual(try place(), .elsewhere(path: lead.cwd, repository: "repo"), "still in the home folder")

            shell.addWorkspace(title: "first", cwd: harness.repo, profileID: space)
            let first = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "second", cwd: harness.repo, profileID: space)
            let second = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertTrue(shell.workspaceStore.setWorkspaceInactive(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === second }), true))
            XCTAssertTrue(shell.activeWorkspace === first)
        }
    }

    /// "Start a Lead" in the New Space sheet: the space opens on its Lead,
    /// with no plain workspace beside it.
    func testNewSpaceSheetStartsTheLead() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let bar = MenuBar(shell: shell)
            shell.projectBoardClient = ProjectBoardFlowTests.FakeGitHub(openPullRequests: "[]", runs: "[]")
            bar.run(["Space", "New Space…"])
            harness.waitUntil("the New Space sheet") { shell.newSpacePanel?.panel?.isSheet == true }
            let sheet = try XCTUnwrap(shell.newSpacePanel)
            XCTAssertEqual(sheet.leadSwitch.state, .off, "opt-in")
            // Without the suggested repository: nothing to offer to move.
            while !sheet.rows.isEmpty { sheet.remove(at: 0) }
            sheet.nameField.stringValue = "Led"
            sheet.leadSwitch.state = .on
            sheet.createButton.performClick(nil)
            let space = shell.activeProfileID
            XCTAssertEqual(shell.profiles.first { $0.id == space }?.name, "Led")
            let lead = try XCTUnwrap(shell.leadWorkspace(inSpace: space))
            XCTAssertTrue(shell.activeWorkspace === lead)
            XCTAssertEqual(shell.workspaceStore.visibleWorkspaceIndices(in: space).count, 1)
            XCTAssertTrue(shell.hasTeam(inSpace: space), "starting a Lead turns its team on")
        }
    }

    /// Board, Lead, Restart Lead and Session History… show once they have something, in the Space menu, the palette and
    /// the sidebar; their shortcuts work all the same. ⌘1…9, the isolated browser, cookies and checkpoints are left to
    /// the palette, or a shortcut.
    func testTheMenusShowWhatHasSomething() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let bar = MenuBar(shell: shell)
            shell.projectBoardClient = ProjectBoardFlowTests.FakeGitHub(openPullRequests: "[]", runs: "[]")
            let spaceMenu = try XCTUnwrap(bar.menu.items.first { $0.submenu?.title == "Space" }?.submenu)
            @MainActor func shown() -> [String] {
                spaceMenu.delegate?.menuNeedsUpdate?(spaceMenu)
                shell.updateSidebar()
                let palette = harness.paletteCommandTitles()
                XCTAssertEqual(palette.contains("Open Board"), shell.sidebar.navigation.hasBoard)
                XCTAssertEqual(palette.contains("Session History…"), shell.sidebar.navigation.hasHistory)
                let visible = spaceMenu.items.filter { !$0.isHidden }
                XCTAssertFalse(zip(visible, visible.dropFirst()).contains { $0.isSeparatorItem && $1.isSeparatorItem })
                let optional = ["Board", NiruxApp.leadItemTitle, NiruxShellView.restartLeadTitle, "Session History…"]
                return optional.filter { title in spaceMenu.items.contains { $0.title == title && !$0.isHidden } }
            }
            shell.createSpace(NewSpacePanel.Draft(name: "Quiet", colorHex: WorkspaceProfile.palette[1].hex, anchors: []))
            let space = shell.activeProfileID
            shell.setTeam(true, spaceID: space)
            XCTAssertEqual(shown(), [], "an empty space")
            XCTAssertFalse(shell.sidebar.navigation.hasBoard)
            XCTAssertFalse(shell.sidebar.navigation.hasHistory)

            shell.addWorkspace(title: "task", cwd: harness.worktree, profileID: space)
            let task = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertEqual(shown(), ["Board"], "a task for the Board")

            try harness.withApp {
                // Hidden, as the menu bar last showed it.
                let menu = NSApp.mainMenu?.items.first { $0.submenu?.title == "Space" }?.submenu
                menu?.delegate?.menuNeedsUpdate?(try XCTUnwrap(menu))
                XCTAssertEqual(menu?.items.first { $0.action == #selector(NiruxApp.focusLead(_:)) }?.isHidden, true)
                harness.press("l", keyCode: 0x25, [.command, .control])
            }
            let lead = try XCTUnwrap(shell.leadWorkspace(inSpace: space), "⌃⌘L starts the Lead all the same")
            XCTAssertEqual(shown(), ["Board", NiruxApp.leadItemTitle, NiruxShellView.restartLeadTitle])

            harness.recordSession("menus-flow", of: lead)
            XCTAssertEqual(shown(), ["Board", NiruxApp.leadItemTitle, NiruxShellView.restartLeadTitle, "Session History…"])
            XCTAssertTrue(shell.sidebar.navigation.hasHistory)

            let columnsMenu = try XCTUnwrap(bar.menu.items.first { $0.submenu?.title == "Columns" }?.submenu)
            let columns = columnsMenu.items.filter { !$0.isHidden }.map(\.title)
            for title in ["Open Isolated Test Browser", "Import Browser Cookies", "Focus Column 1"] {
                XCTAssertFalse(columns.contains(title), title)
            }
            shell.focusWorkspace(id: task.id, column: nil)
            task.addColumn()
            XCTAssertEqual(task.focusedIndex, 1)
            try harness.withApp { harness.press("1", keyCode: 0x12, [.command]) }
            XCTAssertEqual(task.focusedIndex, 0, "⌘1 all the same")

            shell.closeWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === task }))
            XCTAssertEqual(shown().first, "Board", "a Lead alone keeps its Board")
        }
    }

    /// "Lead and team" (Space Settings › Lead): a new space starts without it; the Lead, the Board, the day plan and
    /// Promote to Lead leave the menus, the palette and the sidebar until it is on. General keeps them.
    func testTheTeamSwitch() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let bar = MenuBar(shell: shell)
            shell.projectBoardClient = ProjectBoardFlowTests.FakeGitHub(openPullRequests: "[]", runs: "[]")
            let spaceMenu = try XCTUnwrap(bar.menu.items.first { $0.submenu?.title == "Space" }?.submenu)
            @MainActor func teamItems() -> [NSMenuItem] {
                spaceMenu.delegate?.menuNeedsUpdate?(spaceMenu)
                return spaceMenu.items.filter { item in item.action.map { NiruxApp.teamActions.contains($0) } == true }
            }
            @MainActor func checkBoard(_ on: Bool, _ note: String) {
                shell.updateSidebar()
                let items = teamItems()
                XCTAssertEqual(items.count, 3)
                XCTAssertEqual(items.map(\.isHidden), [!on, true, true], "no Lead to show, \(note)")
                XCTAssertEqual(items.first.map { bar.app.validateMenuItem($0) }, on, "Board, \(note)")
                XCTAssertEqual(shell.columnPaletteActions().contains { $0.title == "Open Board" }, on, note)
                XCTAssertEqual(shell.sidebar.navigation.hasBoard, on, note)
                XCTAssertEqual(shell.sidebar.navigation.hasKnowledge, on && shell.activeProfileID != WorkspaceProfile.defaultID, note)
                XCTAssertEqual(shell.sidebar.iconRail.boardButton.isHidden, !on, note)
            }
            XCTAssertNil(SpaceDefaultsStore.defaults(forSpace: WorkspaceProfile.defaultID).team)
            checkBoard(true, "General, as before")

            shell.createSpace(NewSpacePanel.Draft(name: "New", colorHex: WorkspaceProfile.palette[1].hex, anchors: []))
            let space = shell.activeProfileID
            XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: space).team, false)
            shell.addWorkspace(title: "task", cwd: harness.worktree, profileID: space)
            let task = try XCTUnwrap(shell.activeWorkspace)
            shell.changeSpaceDefaults(spaceID: space) { $0.dayPlan = true }
            @MainActor func check(_ on: Bool, _ note: String) {
                checkBoard(on, note)
                XCTAssertEqual(teamItems()[safe: 1].map { bar.app.validateMenuItem($0) }, on, "Lead, \(note)")
                XCTAssertEqual(shell.offersLeadPromotion(task), on, note)
                XCTAssertEqual(shell.dayPlans.reading(ofSpace: space) != nil, on, "the day plan, \(note)")
            }
            check(false, "new")
            shell.focusOrStartLead()
            XCTAssertNil(shell.leadWorkspace(inSpace: space), "⌃⌘L does nothing")

            shell.showSpaceSettings(profileID: space, tab: .lead)
            let pane = try XCTUnwrap(shell.spaceSettings?.lead)
            let flip = { (state: NSControl.StateValue) in
                pane.teamSwitch.state = state
                XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(pane.teamSwitch.action), to: pane.teamSwitch.target, from: pane.teamSwitch))
            }
            XCTAssertEqual(pane.teamSwitch.state, .off)
            XCTAssertTrue(pane.leadSwitch.isHiddenOrHasHiddenAncestor)
            try flip(.on)
            XCTAssertEqual(pane.teamSwitch.state, .on)
            XCTAssertFalse(pane.leadSwitch.isHiddenOrHasHiddenAncestor)
            check(true, "turned on")

            // Off with a Lead running asks first: cancelled, the Lead and its team stay; confirmed, the space's Board
            // goes with them.
            task.addProjectBoardColumn(shell.makeProjectBoard(projectID: space, offersSettings: false))
            XCTAssertTrue(shell.projectBoardLocation(projectID: space)?.workspace === task)
            shell.startLead(spaceID: space)
            // Two columns: closing it asks.
            try XCTUnwrap(shell.leadWorkspace(inSpace: space)).addColumn()
            try flip(.off)
            XCTAssertEqual(harness.alerts.last, "Close workspace “Lead”?")
            XCTAssertNotNil(shell.leadWorkspace(inSpace: space))
            XCTAssertEqual(pane.teamSwitch.state, .on)
            XCTAssertTrue(shell.hasTeam(inSpace: space))
            harness.alertResponses = [.alertSecondButtonReturn]
            try flip(.off)
            XCTAssertNil(shell.leadWorkspace(inSpace: space))
            XCTAssertEqual(pane.teamSwitch.state, .off)
            XCTAssertNil(shell.projectBoardLocation(projectID: space))
            shell.spaceSettings?.close()
            shell.focusWorkspace(id: task.id, column: nil)
            check(false, "turned off")
            shell.openProjectBoard()
            XCTAssertNil(shell.projectBoardLocation(projectID: space), "no Board opens without the team")
            shell.showProjectBoard(projectID: space)
            XCTAssertEqual(shell.toast?.message, shell.noBoardWithoutTeam(spaceID: space), "the queue notice's click says why")

            // Nor does one come with a workspace moved in.
            let general = try XCTUnwrap(shell.workspaces.first { $0.profileID == WorkspaceProfile.defaultID })
            general.addProjectBoardColumn(shell.makeProjectBoard(projectID: WorkspaceProfile.defaultID, offersSettings: false))
            XCTAssertTrue(shell.workspaceStore.moveWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === general }), toProfile: space))
            XCTAssertFalse(general.columns.contains { $0.projectBoard != nil })
            XCTAssertNil(shell.projectBoardLocation(projectID: space))

            // A request for a close already under way calls back at once.
            shell.setTeam(true, spaceID: space)
            shell.startLead(spaceID: space)
            let lead = try XCTUnwrap(shell.leadWorkspace(inSpace: space))
            let leadIndex = try XCTUnwrap(shell.workspaces.firstIndex { $0 === lead })
            shell.closeWorkspace(at: leadIndex, turningLeadOff: true)
            var closed = false
            shell.requestCloseWorkspace(at: leadIndex, turningLeadOff: true) { closed = true }
            XCTAssertTrue(closed, "already closing counts as closed")
            var stopped = false
            shell.stopLead(spaceID: space) { stopped = true }
            XCTAssertTrue(stopped, "no Lead left: at once")
        }
    }

    /// A restored state keeps one Lead per space, none in General, and
    /// never a parked one.
    func testRestoreKeepsOneLeadPerSpace() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.createSpace(NewSpacePanel.Draft(name: "Client", colorHex: WorkspaceProfile.palette[1].hex, anchors: []))
            let space = shell.activeProfileID
            shell.saveState()
            var state = try XCTUnwrap(Persistence.load())
            func workspace(_ id: String, in spaceID: String, lead: Bool, inactive: Bool = false) -> PersistedWorkspace {
                PersistedWorkspace(
                    id: id, title: id, cwd: harness.repo,
                    columns: [PersistedColumn(
                        widthPreset: 0.5, cwd: harness.repo, columnType: .terminal, webViewURL: nil,
                        claudeLaunchMode: nil, codexLaunchMode: nil
                    )],
                    focusedColumnIndex: 0, profileID: spaceID, isInactive: inactive, isLead: lead
                )
            }
            state.workspaces = [
                workspace("plain", in: space, lead: false),
                workspace("first", in: space, lead: true, inactive: true),
                workspace("second", in: space, lead: true),
                workspace("general", in: WorkspaceProfile.defaultID, lead: true)
            ]
            state.activeWorkspaceIndex = 0
            state.activeWorkspaceID = nil
            XCTAssertTrue(Persistence.save(state))
            shell.restoreState()
            XCTAssertEqual(shell.workspaces.filter(\.isLead).map(\.id), ["first"])
            XCTAssertEqual(shell.leadWorkspace(inSpace: space)?.isInactive, false)
            XCTAssertEqual(shell.workspaceStore.visibleWorkspaceIndices(in: space).map { shell.workspaces[$0].id }, ["first", "plain", "second"])
        }
    }
}

/// The main menu of a NiruxApp bound to `shell`, run the way AppKit does:
/// a nil-target item goes to the app once it validates, a closure item to
/// its own target.
@MainActor
/// The main menu as NiruxApp builds it, run item by item.
struct MenuBar {
    let app: NiruxApp
    let menu: NSMenu

    init(shell: NiruxShellView) {
        app = NiruxApp()
        app.shell = shell
        menu = app.makeMainMenu()
    }

    /// The item at `path`: a top-level menu's title, then item titles.
    /// A submenu rebuilt on opening is rebuilt on the way.
    func item(_ path: [String]) -> NSMenuItem? {
        guard var current = menu.items.first(where: { $0.submenu?.title == path.first })?.submenu else { return nil }
        var found: NSMenuItem?
        for title in path.dropFirst() {
            current.delegate?.menuNeedsUpdate?(current)
            guard let item = current.items.first(where: { $0.title == title }) else { return nil }
            found = item
            if let submenu = item.submenu { current = submenu }
        }
        return found
    }

    func isEnabled(_ path: [String]) -> Bool {
        guard let item = item(path) else { return false }
        return item.target != nil || app.validateMenuItem(item)
    }

    func run(_ path: [String], file: StaticString = #filePath, line: UInt = #line) {
        let name = path.joined(separator: " ▸ ")
        guard let item = item(path), let action = item.action else {
            return XCTFail("no menu item \(name)", file: file, line: line)
        }
        XCTAssertTrue(isEnabled(path), "\(name) is disabled", file: file, line: line)
        XCTAssertTrue(NSApp.sendAction(action, to: item.target ?? app, from: item), "\(name) did nothing", file: file, line: line)
    }
}
