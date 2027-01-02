import AppKit
import XCTest
@testable import Nirux

/// Opens what the palette doesn't reach: every item of the sidebar's
/// workspace and space menus, the Getting Started card, the terminal find
/// bar, the editor's file picker and the confirmation of a `nirux://`
/// request. The menus are the ones right-click and the "⋯" button show,
/// run item by item; each test waits for the work its panel starts off the
/// main thread (see UIFlowHarness).
@MainActor
final class SidebarPanelFlowTests: UIFlowTestCase {
    /// The menu items each test runs, as `PaletteCommandFlowTests` lists
    /// the palette's commands: a new item without a test fails
    /// `testEverySidebarMenuItemHasAFlowTest`.
    static let menuCoverage = UIFlowCoverage(
        kind: .sidebarMenuItem,
        tests: [
            "testWorkspaceMenuItems": [
                "Focus Column", "Close Column", "Close Workspace", "Clean Up Worktree…", "Edit Context…",
                "Rename Workspace"
            ],
            "testOrganizeMenuItems": ["Organize"],
            "testQuotaHandoffMenuItem": ["Quota Handoff…"],
            "testResumeTaskMenuItem": ["Resume with…"],
            "testEffortMenuItem": ["Effort"],
            "testPromoteToLeadMenuItem": [NiruxShellView.promoteToLeadTitle],
            "testPromoteToAgentMenuItems": [NiruxShellView.promoteToAgentTitle, NiruxShellView.demoteToTaskTitle],
            "testWakeMenuItems": [NiruxShellView.wakeNowTitle, NiruxShellView.cancelWakeTitle],
            "testAgentMenuItems": [SidebarView.renameAgentTitle, SidebarView.closeAgentTitle],
            "testSquadMenuItems": [
                "Select for Squad", "Deselect for Squad", "New Squad with This Agent…", "New Squad with 2 Agents…",
                "Add to Squad", "Open Shared Thread", "Collapse Squad", "Expand Squad", "Back to Shared Thread"
            ],
            "testWhatItKnowsMenuItem": [NiruxShellView.whatItKnowsTitle],
            "testKeepAnEyeMenuItems": [NiruxShellView.keepAnEyeTitle, NiruxShellView.stopKeepingAnEyeTitle],
            "testNewSubtaskMenuItem": [SidebarView.newSubtaskTitle],
            "testAddRuleMenuItem": [SidebarView.addRuleTitle],
            "testCIFailureMenuItems": ["Ask Agent Why CI Failed", "Rerun Failed CI Jobs…"],
            "testSessionPullRequestsMenuItem": ["Session Pull Requests…"],
            "testReviewBranchMenuItem": ["Review Branch"],
            "testKeepAndDiscardMenuItems": [NiruxShellView.keepTitle, NiruxShellView.discardTitle],
            "testLeadMenuItems": [NiruxShellView.restartLeadTitle, SidebarView.turnOffLeadTitle],
            "testSpaceMenuItems": ["New Space…", "Space Settings…", "Delete Space…"],
            "testPlanLineMenuItems": ["Make It a Task…", "Delete"]
        ],
        exemptions: [:]
    )

    override class var coverage: UIFlowCoverage? { menuCoverage }

    // MARK: - Menus

    /// Builds the menus with every item showing: two spaces, one with a
    /// repository, a workspace in a worktree with two columns, an inactive
    /// workspace.
    func testEverySidebarMenuItemHasAFlowTest() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let repository = try XCTUnwrap(FolderIdentity.identify(harness.repo, timeout: 10)).anchor
            shell.createSpace(NewSpacePanel.Draft(name: "flow", colorHex: WorkspaceProfile.palette[1].hex, anchors: [repository]))
            harness.waitUntil("the new space on screen") {
                shell.profiles.first { $0.id == shell.activeProfileID }?.name == "flow"
            }
            // Its day plan and Promote to Lead.
            shell.setTeam(true, spaceID: shell.activeProfileID)
            shell.addWorkspace(title: "inactive", cwd: harness.repo)
            let inactiveIndex = try XCTUnwrap(shell.workspaces.firstIndex { $0.title == "inactive" })
            shell.handleWorkspaceSidebarAction(.markInactive, workspaceIndex: inactiveIndex)
            shell.addWorkspace(title: "in worktree", cwd: harness.worktree)
            shell.addColumn()
            let worktreeIndex = try XCTUnwrap(shell.activeWorkspace.flatMap { active in
                shell.workspaces.firstIndex { $0 === active }
            })
            shell.workspaces[worktreeIndex].prInfo = try Self.redPullRequest()
            let gone = harness.root + "/gone"
            try FileManager.default.createDirectory(atPath: gone, withIntermediateDirectories: true)
            shell.addWorkspace(title: "gone", cwd: gone)
            let goneIndex = try XCTUnwrap(shell.workspaces.firstIndex { $0.title == "gone" })
            try FileManager.default.removeItem(atPath: gone)
            // A line of the day plan.
            shell.changeSpaceDefaults(spaceID: shell.activeProfileID) { $0.dayPlan = true }
            let toDo = try XCTUnwrap(shell.addPlanLine(SidebarView.PlanComposer(kind: .toDo), title: "Call the printer", inSpace: shell.activeProfileID))
            shell.updateSidebar()
            let picker = shell.sidebar.spacePickerMenu()
            let menus = [
                shell.sidebar.workspaceActionMenu(workspaceIndex: worktreeIndex, columnIndex: 1),
                shell.sidebar.workspaceActionMenu(workspaceIndex: inactiveIndex, columnIndex: nil),
                shell.sidebar.workspaceActionMenu(workspaceIndex: goneIndex, columnIndex: nil),
                picker,
                try XCTUnwrap(shell.sidebar.planLineMenu(toDo))
            ]
            // The spaces themselves, listed first: SidebarSpacePickerTests.
            let spaces = Set(picker.items.prefix(shell.sidebar.lastProfiles.count).map(ObjectIdentifier.init))
            // Last: the Lead's space comes on screen.
            let lead = try harness.makeLead()
            shell.updateSidebar()
            let leadMenu = shell.sidebar.workspaceActionMenu(
                workspaceIndex: try XCTUnwrap(shell.workspaces.firstIndex { $0 === lead.workspace }), columnIndex: nil
            )
            // A task without a repository: Promote to Agent…; kept, Demote
            // to Task.
            let folder = harness.home + "/Nirux Tasks/kept"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            shell.addWorkspace(title: "kept", cwd: folder, taskFolder: folder)
            let keptIndex = try XCTUnwrap(shell.workspaces.firstIndex { $0.title == "kept" })
            let promotable = shell.sidebar.workspaceActionMenu(workspaceIndex: keptIndex, columnIndex: nil)
            shell.workspaces[keptIndex].isResident = true
            let kept = shell.sidebar.workspaceActionMenu(workspaceIndex: keptIndex, columnIndex: nil)
            // A wake noted: Wake Now and Cancel Wake.
            shell.workspaces[keptIndex].wake = AgentWake(at: Date().timeIntervalSince1970 + 3_600, reason: "renewal")
            shell.updateSidebar()
            let waking = shell.sidebar.workspaceActionMenu(workspaceIndex: keptIndex, columnIndex: nil)
            // Keeping an eye: Stop Keeping an Eye.
            shell.workspaces[keptIndex].watch = AgentWake(at: Date().timeIntervalSince1970 + 3_600, reason: "new quotes", every: .morning)
            shell.updateSidebar()
            let watching = shell.sidebar.workspaceActionMenu(workspaceIndex: keptIndex, columnIndex: nil)
            let squad = try squadRows(harness)
            var squadMenus = try [squad.menu(squad.first), squad.menu(squad.owner), squad.menu(squad.member)]
            shell.sidebar.toggleSquadSelection(squad.first.id)
            shell.sidebar.onFoldSquad?(squad.owner.id)
            squadMenus += try [squad.menu(squad.first), squad.menu(squad.second), squad.menu(squad.owner)]
            let titles = (menus + [leadMenu, promotable, kept, waking, watching] + squadMenus).flatMap(\.items)
                .filter { !$0.isSeparatorItem && !spaces.contains(ObjectIdentifier($0)) }.map(\.title)
            Self.menuCoverage.checkEveryItemIsCovered(
                offered: Array(Set(titles)), testNames: UIFlowCoverage.testNames(of: Self.self)
            )
            // What the workspace's state offers first, then New Sub-task…
            // and Organize, then Rename, its context and Close.
            XCTAssertEqual(menus[0].items.map(\.title), [
                "Focus Column", "Close Column", "",
                "Review Branch", "Session Pull Requests…", "Ask Agent Why CI Failed", "Rerun Failed CI Jobs…",
                NiruxShellView.keepTitle, NiruxShellView.discardTitle, "",
                "Quota Handoff…", "Resume with…", "Effort", NiruxShellView.promoteToLeadTitle, NiruxShellView.promoteToAgentTitle, "New Sub-task…", "Organize", "",
                "Rename Workspace", "Edit Context…", SidebarView.addRuleTitle, "",
                "Clean Up Worktree…", "Close Workspace"
            ])
            // The folder is gone: Clean Up comes up among the state actions,
            // and it is no task to start a sub-task of.
            XCTAssertEqual(menus[2].items.prefix(6).map(\.title), ["Review Branch", "Session Pull Requests…", "Clean Up Worktree…", "", NiruxShellView.promoteToAgentTitle, "Organize"])
        }
    }

    private struct SquadRows {
        let sidebar: SidebarView
        let owner: WorkspaceState
        let member: WorkspaceState
        let first: WorkspaceState
        let second: WorkspaceState

        @MainActor func menu(_ row: WorkspaceState) throws -> NSMenu {
            let index = try XCTUnwrap(sidebar.currentIndex(ofWorkspace: row.id))
            return sidebar.workspaceActionMenu(workspaceIndex: index, columnIndex: nil)
        }
    }

    private func squadRows(_ harness: UIFlowHarness) throws -> SquadRows {
        let shell = harness.shell, space = shell.activeProfileID
        let member = try harness.deferredSquadAgent("Pine", space: space)
        let partner = try harness.deferredSquadAgent("Reed", space: space)
        let owner = try harness.pausedSquad("Trails", members: [member, partner])
        let first = try harness.deferredSquadAgent("Hill", space: space)
        let second = try harness.deferredSquadAgent("Lake", space: space)
        return SquadRows(sidebar: shell.sidebar, owner: owner, member: member, first: first, second: second)
    }

    func testSquadMenuItems() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, rows = try squadRows(harness)
            let launches = harness.restoredAgentLaunches
            harness.perform(["New Squad with This Agent…"], in: try rows.menu(rows.first))
            let single = try XCTUnwrap(harness.window.attachedSheet as? NewSquadSheet)
            XCTAssertEqual(single.rows.compactMap { $0.candidate?.kept.workspaceID }, [rows.first.id])
            XCTAssertEqual(single.rows.count, 2)
            single.cancelOperation(nil)
            harness.waitUntil("single proposal closed") { harness.window.attachedSheet == nil }

            harness.perform(["Select for Squad"], in: try rows.menu(rows.first))
            XCTAssertEqual(rows.sidebar.squadSelection, [rows.first.id])
            harness.perform(["New Squad with 2 Agents…"], in: try rows.menu(rows.second))
            let pair = try XCTUnwrap(harness.window.attachedSheet as? NewSquadSheet)
            XCTAssertEqual(Set(pair.rows.compactMap { $0.candidate?.kept.workspaceID }), [rows.first.id, rows.second.id])
            pair.cancelOperation(nil)
            harness.waitUntil("pair proposal closed") { harness.window.attachedSheet == nil }
            harness.perform(["Deselect for Squad"], in: try rows.menu(rows.first))
            XCTAssertTrue(rows.sidebar.squadSelection.isEmpty)

            harness.perform(["Add to Squad", "Trails…"], in: try rows.menu(rows.first))
            let invitation = try XCTUnwrap(harness.window.attachedSheet as? SquadAgentSheet)
            XCTAssertEqual(invitation.row.candidate?.kept.workspaceID, rows.first.id)
            invitation.cancelOperation(nil)
            harness.waitUntil("invitation closed") { harness.window.attachedSheet == nil }
            XCTAssertEqual(rows.owner.squad?.present.count, 2)
            XCTAssertEqual(harness.restoredAgentLaunches, launches)
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty)

            harness.perform(["Collapse Squad"], in: try rows.menu(rows.owner))
            XCTAssertTrue(rows.owner.squadPosition.folded)
            harness.perform(["Open Shared Thread"], in: try rows.menu(rows.owner))
            XCTAssertIdentical(shell.activeWorkspace, rows.owner)
            XCTAssertTrue(rows.owner.isThreadFocused)
            harness.perform(["Expand Squad"], in: try rows.menu(rows.owner))
            XCTAssertFalse(rows.owner.squadPosition.folded)
            shell.openWorkspace(id: rows.member.id)
            XCTAssertIdentical(shell.activeWorkspace, rows.member)
            harness.perform(["Back to Shared Thread"], in: try rows.menu(rows.member))
            XCTAssertIdentical(shell.activeWorkspace, rows.owner)
            XCTAssertTrue(rows.owner.isThreadFocused)
        }
    }

    /// A kept agent's menu while a wake is noted: Cancel Wake drops it;
    /// Wake Now, its terminal at its shell, starts Claude with the wake as
    /// its opening.
    func testWakeMenuItems() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let folder = harness.home + "/Nirux Tasks/Health"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            shell.addWorkspace(title: "Health", cwd: folder, taskFolder: folder)
            let health = try XCTUnwrap(shell.activeWorkspace)
            health.isResident = true
            @MainActor func menu() throws -> NSMenu {
                shell.updateSidebar()
                return shell.sidebar.workspaceActionMenu(workspaceIndex: try XCTUnwrap(shell.workspaces.firstIndex { $0 === health }), columnIndex: nil)
            }
            XCTAssertFalse(try menu().items.contains { $0.title == NiruxShellView.wakeNowTitle }, "no wake noted")
            health.wake = AgentWake(at: Date().timeIntervalSince1970 + 3_600, reason: "renewal")
            harness.perform([NiruxShellView.cancelWakeTitle], in: try menu())
            XCTAssertNil(health.wake)

            health.wake = AgentWake(at: Date().timeIntervalSince1970 + 3_600, reason: "renewal")
            let claude = AgentStandIn()
            defer { claude.remove() }
            harness.restartedAgent = claude.command()
            harness.waitUntil("its shell in front") {
                guard let pty = health.columns.first?.pty, let shellPID = pty.shellPID else { return false }
                return pty.foregroundProcess(snapshot: harness.shownReading())?.instance.pid == shellPID
            }
            harness.perform([NiruxShellView.wakeNowTitle], in: try menu())
            harness.waitUntil("claude started") { harness.terminalRestarts.last?.contains("The user wakes you now.") == true }
            harness.waitUntil("the wake spent") { health.wake == nil }
        }
    }

    /// A kept agent's menu: Keep an Eye On… opens its sheet, whose Cancel
    /// notes nothing; once it keeps an eye, Stop Keeping an Eye in its
    /// place drops the look.
    func testKeepAnEyeMenuItems() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let folder = harness.home + "/Nirux Tasks/Health"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            shell.addWorkspace(title: "Health", cwd: folder, taskFolder: folder)
            let health = try XCTUnwrap(shell.activeWorkspace)
            @MainActor func menu() throws -> NSMenu {
                shell.updateSidebar()
                return shell.sidebar.workspaceActionMenu(workspaceIndex: try XCTUnwrap(shell.workspaces.firstIndex { $0 === health }), columnIndex: nil)
            }
            XCTAssertFalse(try menu().items.contains { $0.title == NiruxShellView.keepAnEyeTitle }, "not kept")
            shell.requestWatch(for: health)
            XCTAssertNil(shell.keepAnEyeSheet, "nor from a menu older than that")
            health.isResident = true
            let claude = AgentStandIn()
            addTeardownBlock { claude.remove() }
            health.addColumn(command: claude.command(), agentUUID: UUID().uuidString, cwd: folder)
            let claudePTY = try XCTUnwrap(health.columns.last?.pty)
            harness.waitUntil("its claude") { claudePTY.runningAgent(snapshot: harness.shownReading()) == .claude }
            harness.perform([NiruxShellView.keepAnEyeTitle], in: try menu())
            let sheet = try XCTUnwrap(shell.keepAnEyeSheet)
            XCTAssertIdentical(harness.window.attachedSheet, sheet.window)
            let rhythms = (0..<sheet.rhythmControl.segmentCount).map { sheet.rhythmControl.label(forSegment: $0) }
            XCTAssertEqual(rhythms, ["Every morning", "Every Monday", "Every hour"])
            harness.type("new quotes", into: sheet.whatField)
            sheet.cancel()
            XCTAssertFalse(sheet.isOpen)
            XCTAssertNil(health.watch)

            health.watch = AgentWake(at: Date().timeIntervalSince1970 + 3_600, reason: "new quotes", every: .morning)
            XCTAssertFalse(try menu().items.contains { $0.title == NiruxShellView.keepAnEyeTitle })
            harness.perform([NiruxShellView.stopKeepingAnEyeTitle], in: try menu())
            XCTAssertNil(health.watch)
        }
    }

    /// A kept agent's menu, another task on screen: What It Knows… opens
    /// its notes in Space Memory, named after it; a note corrected and one
    /// deleted there are so on disk. A task that isn't kept is offered
    /// nothing; one demoted since says why.
    func testWhatItKnowsMenuItem() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let folder = harness.home + "/Nirux Tasks/Health"
            let memory = harness.home + "/.claude/projects/" + ProjectMemory.encodedProjectName(folder) + "/memory"
            try FileManager.default.createDirectory(atPath: memory, withIntermediateDirectories: true)
            try "- [Insurer](insurer.md) — who covers what\n- [Old plan](old-plan.md) — the 2025 plan\n"
                .write(toFile: memory + "/MEMORY.md", atomically: true, encoding: .utf8)
            for (slug, name, body) in [("insurer", "Insurer", "Covered by Alan."), ("old-plan", "Old plan", "Basic tier.")] {
                try "---\nname: \(slug)\ndescription: \(name)\nmetadata:\n  type: user\n---\n\n\(body)\n"
                    .write(toFile: memory + "/\(slug).md", atomically: true, encoding: .utf8)
            }
            shell.addWorkspace(title: "Health", cwd: folder, taskFolder: folder)
            let health = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Garden", cwd: harness.worktree)
            let garden = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Work", cwd: harness.worktree)
            let work = try XCTUnwrap(shell.activeWorkspace)
            garden.isResident = true
            let elsewhere = shell.workspaceStore.createProfile(named: "Elsewhere", select: false)
            shell.moveWorkspaceToSpace(workspaceID: garden.id, profileID: elsewhere.id, refocusing: false)
            @MainActor func menu(_ task: WorkspaceState) throws -> NSMenu {
                shell.updateSidebar()
                return shell.sidebar.workspaceActionMenu(workspaceIndex: try XCTUnwrap(shell.workspaces.firstIndex { $0 === task }), columnIndex: nil)
            }
            @MainActor func text(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
            for task in [health, work] {
                XCTAssertFalse(try menu(task).items.contains { $0.title == NiruxShellView.whatItKnowsTitle }, task.title)
            }

            health.isResident = true
            health.wake = AgentWake(at: Date().timeIntervalSince1970 + 3_600, reason: "renewal")
            let titles = try menu(health).items.map(\.title)
            let agentItems = [
                NiruxShellView.whatItKnowsTitle, NiruxShellView.keepAnEyeTitle, NiruxShellView.wakeNowTitle, NiruxShellView.cancelWakeTitle,
                NiruxShellView.demoteToTaskTitle
            ]
            XCTAssertEqual(titles.filter(agentItems.contains), agentItems)
            harness.perform([NiruxShellView.whatItKnowsTitle], in: try menu(health))
            harness.waitUntil("its notes") { shell.projectMemoryPanel?.model?.agent == "Health" }
            let panel = try XCTUnwrap(shell.projectMemoryPanel)
            XCTAssertTrue(shell.activeWorkspace === work, "the task on screen stays")
            XCTAssertEqual(panel.tabTitle?.stringValue, "What Health knows")
            @MainActor func notes() -> [String] { panel.rows.compactMap { panel.model?.knowledge.entries[safe: $0]?.title } }
            XCTAssertEqual(Set(notes()).intersection(["Insurer", "Old plan"]), ["Insurer", "Old plan"])
            @MainActor func pick(_ title: String) throws {
                let row = try XCTUnwrap(notes().firstIndex(of: title), "\(title) in \(notes())")
                panel.tableView?.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }

            // Corrected.
            try pick("Insurer")
            try XCTUnwrap(panel.editButton).performClick(nil)
            let preview = try XCTUnwrap(panel.preview)
            XCTAssertTrue(preview.isEditing)
            preview.textView.string = "Covered by Alan, since March."
            try XCTUnwrap(panel.saveButton).performClick(nil)
            harness.waitUntil("the corrected note") { text(memory + "/insurer.md").contains("Covered by Alan, since March.") }
            harness.waitUntil("the write read back") { !panel.isWriting }

            // An edit open there stays: Space Memory for the task on screen
            // waits, and says why.
            let settings = try XCTUnwrap(shell.spaceSettings)
            var refusals: [String] = []
            settings.askInSheet = { alert, _, reply in
                refusals.append(alert.messageText)
                reply(.alertFirstButtonReturn)
            }
            try XCTUnwrap(panel.editButton).performClick(nil)
            shell.showProjectMemory()
            XCTAssertEqual(refusals, ["Finish what is open in Space Memory first"])
            // An agent of another space waits too: its settings would take the window.
            shell.showWhatItKnows(garden)
            XCTAssertEqual(refusals.count, 2)
            XCTAssertEqual(shell.spaceSettings?.spaceID, health.profileID)
            // Another pane of the space keeps Health's folder for Memory's next read;
            // Health's own notes don't wait.
            shell.showSpaceSettings(profileID: health.profileID, tab: .brief)
            XCTAssertTrue(shell.projectMemoryWorkspace(inProject: health.profileID) === health)
            shell.showWhatItKnows(health)
            XCTAssertEqual(refusals.count, 2)
            XCTAssertEqual(settings.selectedTab, .memory)
            XCTAssertTrue(preview.isEditing)
            XCTAssertEqual(panel.model?.agent, "Health")
            try XCTUnwrap(panel.cancelButton).performClick(nil)
            // Health on screen and Brief opened since, Memory reads Health with
            // nothing named: its What It Knows… doesn't wait either.
            shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0 === health }))
            shell.showSpaceSettings(profileID: health.profileID, tab: .brief)
            XCTAssertNil(settings.memoryWorkspaceID)
            try pick("Insurer")
            try XCTUnwrap(panel.editButton).performClick(nil)
            shell.showWhatItKnows(health)
            XCTAssertEqual(refusals.count, 2)
            XCTAssertTrue(preview.isEditing)
            try XCTUnwrap(panel.cancelButton).performClick(nil)

            // Deleted, once confirmed.
            try pick("Old plan")
            try XCTUnwrap(panel.deleteButton).performClick(nil)
            harness.waitUntil("the deleted note") { !notes().contains("Old plan") }
            XCTAssertEqual(harness.alerts.last, "Delete “Old plan”?")
            XCTAssertFalse(FileManager.default.fileExists(atPath: memory + "/old-plan.md"))
            XCTAssertFalse(text(memory + "/MEMORY.md").contains("old-plan.md"))
            XCTAssertTrue(text(memory + "/MEMORY.md").contains("insurer.md"))

            // Demoted since its menu opened.
            let stale = try menu(health)
            health.isResident = false
            harness.perform([NiruxShellView.whatItKnowsTitle], in: stale)
            XCTAssertEqual(shell.toast?.message, "“Health” isn’t kept as an agent any more.")
            XCTAssertFalse(try menu(health).items.contains { $0.title == NiruxShellView.whatItKnowsTitle })
        }
    }

    /// What It Knows… reads its agent only while the agent is in the space
    /// whose settings are open: moved to another space, the Memory tab reads
    /// that space's task on screen again, and its writes go to its own brief.
    func testWhatItKnowsReadsItsAgentOnlyInItsSpace() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let folder = harness.home + "/Nirux Tasks/Health"
            let memory = harness.home + "/.claude/projects/" + ProjectMemory.encodedProjectName(folder) + "/memory"
            try FileManager.default.createDirectory(atPath: memory, withIntermediateDirectories: true)
            try "- [Insurer](insurer.md) — who covers what\n".write(toFile: memory + "/MEMORY.md", atomically: true, encoding: .utf8)
            try "---\nname: insurer\ndescription: Insurer\nmetadata:\n  type: user\n---\n\nCovered by Alan.\n"
                .write(toFile: memory + "/insurer.md", atomically: true, encoding: .utf8)
            shell.addWorkspace(title: "Health", cwd: folder, taskFolder: folder)
            let health = try XCTUnwrap(shell.activeWorkspace)
            health.isResident = true
            shell.addWorkspace(title: "Work", cwd: harness.worktree)
            let space = shell.activeProfileID
            shell.showWhatItKnows(health)
            harness.waitUntil("its notes") { shell.projectMemoryPanel?.model?.agent == "Health" }
            let panel = try XCTUnwrap(shell.projectMemoryPanel)

            let elsewhere = shell.workspaceStore.createProfile(named: "Elsewhere", select: false)
            shell.moveWorkspaceToSpace(workspaceID: health.id, profileID: elsewhere.id, refocusing: false)
            XCTAssertEqual(health.profileID, elsewhere.id)
            XCTAssertEqual(shell.spaceSettings?.spaceID, space)
            shell.loadProjectMemoryTab(spaceID: space)
            harness.waitUntil("the task on screen's") { panel.model != nil && panel.model?.agent == nil }
            XCTAssertFalse(panel.rows.contains { panel.model?.knowledge.entries[safe: $0]?.title == "Insurer" })
        }
    }

    /// Effort ▸ a level is what the task's agents work at from their next
    /// start, ticked in the menu; Default clears it.
    func testEffortMenuItem() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.addWorkspace(title: "Tune me", cwd: harness.worktree)
            let task = try XCTUnwrap(shell.activeWorkspace)
            @MainActor func menu() throws -> NSMenu {
                shell.sidebar.workspaceActionMenu(workspaceIndex: try XCTUnwrap(shell.workspaces.firstIndex { $0 === task }), columnIndex: nil)
            }
            harness.perform(["Effort", "High"], in: try menu())
            XCTAssertEqual(task.effort, .high)
            XCTAssertEqual(try menu().item(withTitle: "Effort")?.submenu?.item(withTitle: "High")?.state, .on)
            harness.perform(["Effort", "Default"], in: try menu())
            XCTAssertNil(task.effort)
        }
    }

    func testQuotaHandoffMenuItem() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.addWorkspace(title: "Explain me", cwd: harness.worktree)
            let task = try XCTUnwrap(shell.activeWorkspace)
            let menu = shell.sidebar.workspaceActionMenu(workspaceIndex: try XCTUnwrap(shell.workspaces.firstIndex { $0 === task }), columnIndex: nil)
            harness.perform(["Quota Handoff…"], in: menu)
            XCTAssertEqual(harness.alerts.last, "Quota handoff · Explain me")
            XCTAssertEqual(harness.alertDetails.last, "No handoff yet. See the quota rings for current readings.")
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
        }
    }

    func testResumeTaskMenuItem() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.addWorkspace(title: "Switch me", cwd: harness.worktree)
            let task = try XCTUnwrap(shell.activeWorkspace)
            let menu = shell.sidebar.workspaceActionMenu(workspaceIndex: try XCTUnwrap(shell.workspaces.firstIndex { $0 === task }), columnIndex: nil)
            harness.perform(["Resume with…"], in: menu)
            XCTAssertEqual(harness.alerts.last, "Resume “Switch me” with another agent?")
            XCTAssertTrue(harness.terminalRestarts.isEmpty, "Cancel preserves the current session")
        }
    }

    /// Promote to Lead… on a task with no agent says why, and asks nothing.
    func testPromoteToLeadMenuItem() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            shell.addWorkspace(title: "Grown", cwd: harness.worktree, profileID: lead.space)
            let task = try XCTUnwrap(shell.activeWorkspace)
            harness.waitUntil("its shell in front") {
                guard let pty = task.columns.first?.pty, let shellPID = pty.shellPID else { return false }
                return pty.foregroundProcess(snapshot: harness.shownReading())?.instance.pid == shellPID
            }
            let menu = shell.sidebar.workspaceActionMenu(workspaceIndex: try XCTUnwrap(shell.workspaces.firstIndex { $0 === task }), columnIndex: nil)
            harness.perform([NiruxShellView.promoteToLeadTitle], in: menu)
            XCTAssertEqual(shell.toast?.message, "No agent runs in this task: there is no conversation to promote.")
            XCTAssertTrue(harness.alerts.isEmpty)
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
        }
    }

    /// Promote to Agent… on a task asks first (a task changed under the
    /// alert says so and stays as it was), then keeps its row under the
    /// Lead's, across a relaunch, where nothing archives it; its sub-task
    /// lists among the tasks. Demote to Task asks nothing and lists it where
    /// it was. The Lead doesn't offer it; a workspace that is no task, an
    /// archived task, one whose folder is gone, and a sub-task while its
    /// task is open, kept or archived show it dimmed, saying why: its task
    /// closed, a sub-task is a task like the others.
    func testPromoteToAgentMenuItems() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            let (notesFolder, childFolder) = (harness.home + "/Nirux Tasks/Notes", harness.home + "/Nirux Tasks/Child")
            for folder in [notesFolder, childFolder] {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            }
            shell.addWorkspace(title: "Work", cwd: harness.worktree, profileID: lead.space)
            shell.addWorkspace(title: "Notes", cwd: notesFolder, profileID: lead.space, taskFolder: notesFolder)
            let notes = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Child", cwd: childFolder, profileID: lead.space, parentWorkspaceID: notes.id, taskFolder: childFolder)
            @MainActor func named(_ title: String) throws -> WorkspaceState {
                try XCTUnwrap(shell.workspaces.first { $0.title == title && !$0.isClosing })
            }
            @MainActor func menu(_ task: WorkspaceState) throws -> NSMenu {
                shell.updateSidebar()
                return shell.sidebar.workspaceActionMenu(workspaceIndex: try XCTUnwrap(shell.workspaces.firstIndex { $0 === task }), columnIndex: nil)
            }
            @MainActor func listed() -> [String] {
                shell.workspaceStore.visibleWorkspaceIndices(in: lead.space).map { shell.workspaces[$0].title }
            }
            XCTAssertFalse(try menu(lead.workspace).items.contains { $0.title == NiruxShellView.promoteToAgentTitle }, "the Lead")
            let checkout = try XCTUnwrap(shell.workspaces.first { $0.cwd == harness.repo })
            let noTask = try XCTUnwrap(try menu(checkout).items.first { $0.title == NiruxShellView.promoteToAgentTitle })
            XCTAssertFalse(noTask.isEnabled, "the main checkout")
            XCTAssertEqual(noTask.toolTip, NiruxShellView.notTaskResidentRefusal)
            XCTAssertEqual(try menu(named("Work")).items.first { $0.title == NiruxShellView.promoteToAgentTitle }?.isEnabled, true, "a code task too")
            let dimmed = try XCTUnwrap(try menu(named("Child")).items.first { $0.title == NiruxShellView.promoteToAgentTitle })
            XCTAssertFalse(dimmed.isEnabled)
            XCTAssertEqual(dimmed.toolTip, NiruxShellView.subtaskResidentRefusal)
            let before = listed()
            XCTAssertEqual(before, [lead.workspace.title, "Work", "Notes", "Child"])

            @MainActor func card() throws -> PromoteCard {
                harness.perform([NiruxShellView.promoteToAgentTitle], in: try menu(notes))
                let card = try XCTUnwrap(shell.promoteCard)
                XCTAssertTrue(card.isOpen)
                XCTAssertEqual(card.titleLabel.stringValue, "Keep “Notes” as an agent?")
                return card
            }
            try card().cancel()
            XCTAssertFalse(notes.isResident, "cancelled")
            XCTAssertEqual(harness.alerts, [], "a card, no alert")
            let archived = try card()
            notes.isInactive = true
            try XCTUnwrap(archived.promoteButton).performClick(nil)
            XCTAssertFalse(notes.isResident, "archived under the card")
            XCTAssertEqual(shell.toast?.message, "“Notes” changed meanwhile. Nothing was promoted.")
            let archivedItem = try XCTUnwrap(try menu(notes).items.first { $0.title == NiruxShellView.promoteToAgentTitle })
            XCTAssertFalse(archivedItem.isEnabled)
            XCTAssertEqual(archivedItem.toolTip, NiruxShellView.archivedResidentRefusal)
            notes.isInactive = false
            try XCTUnwrap(try card().promoteButton).performClick(nil)
            XCTAssertTrue(notes.isResident)
            XCTAssertEqual(listed(), [lead.workspace.title, "Notes", "Work", "Child"])
            XCTAssertEqual(shell.sidebar.residentInfos.map(\.title), ["Notes"])
            XCTAssertEqual(shell.sidebar.activeTaskInfos.map(\.title), ["Work", "Child"])
            XCTAssertEqual(shell.sidebar.activeTaskInfos.last?.isNested, false, "its sub-task among the tasks")
            let underKept = try XCTUnwrap(try menu(named("Child")).items.first { $0.title == NiruxShellView.promoteToAgentTitle })
            XCTAssertFalse(underKept.isEnabled)
            XCTAssertEqual(underKept.toolTip, NiruxShellView.subtaskOfAgentRefusal, "its task waits for it")
            let organize = try XCTUnwrap(try menu(notes).items.first { $0.title == "Organize" }?.submenu)
            XCTAssertFalse(organize.items.contains { $0.title == "Archive" }, "nothing archives it")
            shell.handleWorkspaceSidebarAction(.markInactive, workspaceIndex: try XCTUnwrap(shell.workspaces.firstIndex { $0 === notes }))
            XCTAssertFalse(notes.isInactive)

            shell.saveState()
            shell.restoreState()
            XCTAssertTrue(try named("Notes").isResident, "kept across a relaunch")
            XCTAssertEqual(listed(), [lead.workspace.title, "Notes", "Work", "Child"])

            let asked = harness.alerts.count
            harness.perform([NiruxShellView.demoteToTaskTitle], in: try menu(named("Notes")))
            XCTAssertFalse(try named("Notes").isResident)
            XCTAssertEqual(harness.alerts.count, asked, "asks nothing")
            XCTAssertEqual(listed(), before, "where it was")
            XCTAssertTrue(try menu(named("Notes")).items.contains { $0.title == NiruxShellView.promoteToAgentTitle })
            XCTAssertFalse(try XCTUnwrap(try menu(named("Child")).items.first { $0.title == NiruxShellView.promoteToAgentTitle }).isEnabled, "under its task again")
            let child = try named("Child")
            try named("Notes").isInactive = true
            XCTAssertEqual(shell.residentOffer(child), .refused(NiruxShellView.subtaskResidentRefusal), "archived, its task may come back")
            child.isInactive = true
            XCTAssertEqual(shell.residentOffer(child), .refused(NiruxShellView.subtaskResidentRefusal), "unarchiving it wouldn't change that")
            child.parentWorkspaceID = "a closed task"
            XCTAssertEqual(shell.residentOffer(child), .refused(NiruxShellView.archivedResidentRefusal))
            child.isInactive = false
            XCTAssertEqual(shell.residentOffer(child), .promote)

            let goneFolder = harness.root + "/repo.gone"
            try UIFlowHarness.git(["worktree", "add", "-q", "-b", "feat/gone", goneFolder], at: harness.repo)
            shell.addWorkspace(title: "Gone", cwd: goneFolder, profileID: lead.space)
            let gone = try named("Gone")
            try FileManager.default.removeItem(atPath: goneFolder)
            let goneItem = try XCTUnwrap(try menu(gone).items.first { $0.title == NiruxShellView.promoteToAgentTitle })
            XCTAssertFalse(goneItem.isEnabled)
            XCTAssertEqual(goneItem.toolTip, NiruxShellView.goneResidentRefusal)
        }
    }

    /// A code task kept: the card says what comes of its pull request. Its
    /// review and merge stay as a task's; merged, nothing cleans up its
    /// worktree or closes it, nor a workspace open beside it in its folder.
    /// Its notes are its repository's, and What It Knows… says so.
    func testKeptCodeTaskKeepsItsPullRequest() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            let folder = harness.root + "/repo.feat-kept"
            try UIFlowHarness.git(["worktree", "add", "-q", "-b", "feat/kept", folder], at: harness.repo)
            shell.addWorkspace(title: "Parser", cwd: folder, profileID: lead.space)
            let parser = try XCTUnwrap(shell.activeWorkspace)
            shell.refreshGitContextNow(for: parser)
            harness.waitUntil("its branch") { parser.gitBranch == "feat/kept" }
            @MainActor func index() throws -> Int { try XCTUnwrap(shell.workspaces.firstIndex { $0 === parser }) }
            @MainActor func titles() throws -> [String] {
                shell.updateSidebar()
                return shell.sidebar.workspaceActionMenu(workspaceIndex: try index(), columnIndex: nil).items.map(\.title)
            }
            parser.prInfo = PRInfo(
                number: 7, state: .merged, isDraft: false, ciStatus: nil, checks: [], reviewDecision: nil, mergeable: nil,
                url: "https://github.com/o/r/pull/7", additions: nil, deletions: nil, changedFiles: nil
            )
            XCTAssertEqual(shell.mergedCleanupOffer(workspaceIndex: try index()), .available, "a task")
            XCTAssertTrue(try titles().contains(NiruxShellView.discardTitle), "a task")
            @MainActor func row() throws -> SidebarRowSummary {
                shell.updateSidebar()
                return try XCTUnwrap(shell.sidebar.lastInfos.first { $0.id == parser.id }).rowSummary
            }
            XCTAssertEqual(try row().mark, .merged, "a task")

            shell.requestResidentPromotion(of: parser)
            let card = try XCTUnwrap(shell.promoteCard)
            XCTAssertTrue(card.noteLabel.stringValue.hasSuffix(
                " Keep in Project… merges its branch as a task’s; once merged, nothing closes it or cleans up its folder."
                    + " Demote to Task undoes it."
            ), "no GitHub here: \(card.noteLabel.stringValue)")
            try XCTUnwrap(card.promoteButton).performClick(nil)
            XCTAssertTrue(parser.isResident)
            XCTAssertNil(shell.mergedCleanupOffer(workspaceIndex: try index()))
            XCTAssertNil(shell.worktreeCleanupOffer(workspaceIndex: try index()))
            XCTAssertEqual(try row().status.text, WorkspaceInfo.noWakeLine, "it goes on after its merge")
            @MainActor func pullRequest(_ state: GitHub.PullRequestState) -> PRInfo {
                PRInfo(
                    number: 7, state: state, isDraft: false, ciStatus: nil, checks: [], reviewDecision: nil, mergeable: nil,
                    url: "https://github.com/o/r/pull/7", additions: nil, deletions: nil, changedFiles: nil
                )
            }
            parser.prInfo = pullRequest(.open)
            XCTAssertEqual(try row().status.text, "Open · #7", "an open one says itself")
            parser.prInfo = pullRequest(.merged)
            let kept = try titles()
            XCTAssertEqual(kept.filter(["Review Branch", NiruxShellView.keepTitle].contains), ["Review Branch", NiruxShellView.keepTitle])
            XCTAssertEqual(kept.filter([NiruxShellView.discardTitle, "Clean Up Worktree…"].contains), [])
            XCTAssertFalse(shell.worktreeCleanupCandidates().contains { $0.workspaceIDs.contains(parser.id) })
            let close = try harness.callLeadTool(LeadTools.closeTask, ["task": "Parser"], lead: lead)
            XCTAssertTrue(close.isError)
            XCTAssertEqual(close.text, NiruxShellView.residentCloseRefusal("Parser"))

            shell.addWorkspace(title: "Beside", cwd: folder, profileID: lead.space)
            let beside = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertFalse(shell.worktreeCleanupCandidates().contains { $0.workspaceIDs.contains(beside.id) }, "nor a workspace beside it")
            let besideIndex = try XCTUnwrap(shell.workspaces.firstIndex { $0 === beside })
            XCTAssertNil(shell.worktreeCleanupOffer(workspaceIndex: besideIndex))
            XCTAssertEqual(
                shell.sidebar.workspaceActionMenu(workspaceIndex: besideIndex, columnIndex: nil).items.map(\.title)
                    .filter([NiruxShellView.discardTitle, "Clean Up Worktree…"].contains), []
            )
            let path = try XCTUnwrap(NiruxShellView.worktreeCleanupPath(forCwd: folder))
            XCTAssertEqual(
                shell.worktreeCleanupCandidate(path: path).inUseProblems, ["“Parser”, an agent you keep, works in this folder: Demote to Task first."],
                "the Board's clean-up by path"
            )
            shell.requestCloseWorkspace(at: try index())
            XCTAssertEqual(harness.alerts.last, "Close agent “Parser”?")
            XCTAssertEqual(harness.alertDetails.last, "The git worktree stays on disk.\nIts conversations stay in Session History.")
            XCTAssertTrue(shell.workspaces.contains { $0 === parser }, "cancelled")
            let board = shell.makeProjectBoard(projectID: lead.space, offersSettings: false)
            XCTAssertEqual(
                shell.projectBoardWorkspaces([parser, beside], of: board, snapshot: ProcessSnapshot(), now: 0, foregroundProcesses: [:]).map(\.isResident),
                [true, false], "the Board offers no Clean up there"
            )

            // Its notes are its repository's, whatever runs in it now.
            shell.showWhatItKnows(parser)
            let repository = (harness.repo as NSString).lastPathComponent
            harness.waitUntil("the notice") {
                shell.projectMemoryPanel?.noticeLabel?.stringValue == "These are \(repository)’s notes: every Claude Code task in it reads and adds to them."
            }
            XCTAssertEqual(shell.projectMemoryPanel?.model?.agent, "Parser")
            XCTAssertEqual(shell.projectMemoryPanel?.noticeRow?.isHidden, false)

            // Keep in Project… merges its branch; the agent and its folder stay.
            var tools = shell.worktreeCleanupTools()
            tools.environment = [
                "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.com",
                "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.com"
            ]
            let stubbed = tools
            shell.worktreeCleanupTools = { stubbed }
            try "kept\n".write(toFile: folder + "/kept.txt", atomically: true, encoding: .utf8)
            try UIFlowHarness.git(["add", "kept.txt"], at: folder)
            try UIFlowHarness.git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "keep me"], at: folder)
            try UIFlowHarness.git(["checkout", "--", "README.md"], at: harness.repo)
            shell.keepInProject(parser)
            harness.waitUntil("the merge") { shell.toast?.message == "Kept “Parser”: feat/kept is merged into main" }
            XCTAssertTrue(parser.isResident)
            XCTAssertTrue(shell.workspaces.contains { $0 === parser && !$0.isClosing })
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder + "/kept.txt"))

            // Clean Up Merged Worktrees… lists the worktrees no workspace is open in, never its own.
            let idle = harness.root + "/repo.idle"
            try UIFlowHarness.git(["worktree", "add", "-q", "-b", "idle", idle], at: harness.repo)
            shell.showWorktreeCleanupPanel()
            let cleanup = try XCTUnwrap(shell.worktreeCleanupPanel)
            harness.waitUntil("the worktrees no workspace is open in") { cleanup.contains(comparablePath: idle.comparablePath) }
            XCTAssertFalse(cleanup.contains(comparablePath: folder.comparablePath))
        }
    }

    /// A kept agent's menu calls it an agent and reviews no branch. Close
    /// Agent… always asks, saying what goes and what stays: nothing
    /// archives an agent.
    func testAgentMenuItems() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let folder = harness.home + "/Nirux Tasks/Moving"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            shell.addWorkspace(title: "Moving", cwd: folder, taskFolder: folder)
            let moving = try XCTUnwrap(shell.activeWorkspace)
            @MainActor func menu() throws -> NSMenu {
                shell.updateSidebar()
                return shell.sidebar.workspaceActionMenu(workspaceIndex: try XCTUnwrap(shell.workspaces.firstIndex { $0 === moving }), columnIndex: nil)
            }
            let workspaceWords = ["Review Branch", "Rename Workspace", "Close Workspace"]
            XCTAssertEqual(try menu().items.map(\.title).filter(workspaceWords.contains), workspaceWords, "a task")
            moving.isResident = true
            let wake = AgentWake(at: Date().timeIntervalSince1970 + 3_600, reason: "final quote")
            moving.wake = wake
            let titles = try menu().items.map(\.title)
            XCTAssertEqual(titles.filter(workspaceWords.contains), [])
            XCTAssertEqual(titles.filter([SidebarView.renameAgentTitle, SidebarView.closeAgentTitle].contains), [SidebarView.renameAgentTitle, SidebarView.closeAgentTitle])

            harness.perform([SidebarView.renameAgentTitle], in: try menu())
            harness.submit("Movers", into: try XCTUnwrap(harness.waitForField(placeholder: "Agent name")))
            XCTAssertEqual(moving.title, "Movers")

            // Idle, with one terminal, where a task closes without a word.
            let asked = harness.alerts.count
            harness.perform([SidebarView.closeAgentTitle], in: try menu())
            XCTAssertEqual(harness.alerts.count, asked + 1)
            XCTAssertEqual(harness.alerts.last, "Close agent “Movers”?")
            XCTAssertEqual(
                harness.alertDetails.last,
                "Its wake on \(AgentWake.stamp(wake.at, timeZone: .current)) is dropped.\nIts conversations stay in Session History."
            )
            XCTAssertTrue(shell.workspaces.contains { $0 === moving }, "cancelled")
            moving.wake = nil
            harness.alertResponses = [.alertSecondButtonReturn]
            harness.perform([SidebarView.closeAgentTitle], in: try menu())
            XCTAssertEqual(harness.alertDetails.last, "Its conversations stay in Session History.")
            harness.waitUntil("the agent to close") { !shell.workspaces.contains { $0 === moving } }
        }
    }

    /// The Lead's row closes nothing: Restart Lead… asks first, Turn Off
    /// Lead… opens Space Settings › Lead, where its switch is, and its Claude
    /// column's Close Column is off; its Board's isn't.
    func testLeadMenuItems() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            shell.updateSidebar()
            let index = try XCTUnwrap(shell.workspaces.firstIndex { $0 === lead.workspace })
            let menu = shell.sidebar.workspaceActionMenu(workspaceIndex: index, columnIndex: nil)
            XCTAssertEqual(menu.items.last?.title, SidebarView.turnOffLeadTitle)
            XCTAssertFalse(menu.items.contains { $0.title == "Close Workspace" })
            @MainActor func closeColumn(_ column: Int) throws -> NSMenuItem {
                try XCTUnwrap(shell.sidebar.workspaceActionMenu(workspaceIndex: index, columnIndex: column).items.first { $0.title == "Close Column" })
            }
            XCTAssertFalse(try closeColumn(0).isEnabled)
            XCTAssertEqual(try closeColumn(0).toolTip, NiruxShellView.leadStaysText)
            XCTAssertTrue(try closeColumn(1).isEnabled, "its Board's")

            harness.perform([NiruxShellView.restartLeadTitle], in: menu)
            XCTAssertEqual(harness.alerts.last, "Restart the Lead of “Tools”?")
            XCTAssertEqual(harness.terminalRestarts, [], "cancelled")

            harness.perform([SidebarView.turnOffLeadTitle], in: menu)
            let settings = try XCTUnwrap(shell.spaceSettings)
            XCTAssertEqual(settings.spaceID, lead.space)
            XCTAssertEqual(settings.selectedTab, .lead)
            XCTAssertFalse(lead.workspace.isClosing)
        }
    }

    /// From the menu of a workspace in the background: that workspace
    /// comes to the front, with the review of its folder.
    /// A task of a repository without GitHub. The harness's project holds
    /// an edit of its README: nothing is merged until it's gone.
    func testKeepAndDiscardMenuItems() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            var tools = shell.worktreeCleanupTools()
            tools.environment = [
                "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.com",
                "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.com"
            ]
            let stubbed = tools
            shell.worktreeCleanupTools = { stubbed }
            let folder = harness.root + "/repo.feat-keep"
            try UIFlowHarness.git(["worktree", "add", "-q", "-b", "feat/keep", folder], at: harness.repo)
            try "kept\n".write(toFile: folder + "/kept.txt", atomically: true, encoding: .utf8)
            try UIFlowHarness.git(["add", "kept.txt"], at: folder)
            try UIFlowHarness.git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "keep me"], at: folder)
            let project = try XCTUnwrap(shell.workspaces.firstIndex { $0.cwd == harness.repo })
            XCTAssertFalse(shell.sidebar.workspaceActionMenu(workspaceIndex: project, columnIndex: nil).items.contains {
                [NiruxShellView.keepTitle, NiruxShellView.discardTitle].contains($0.title)
            })
            shell.addWorkspace(title: "Keep me", cwd: folder)
            let task = try XCTUnwrap(shell.activeWorkspace)
            let menu = { shell.sidebar.workspaceActionMenu(workspaceIndex: try XCTUnwrap(shell.workspaces.firstIndex { $0 === task }), columnIndex: nil) }

            harness.perform([NiruxShellView.keepTitle], in: try menu())
            harness.waitUntil("the refusal") { harness.alerts.last == "Can’t keep “Keep me”" }
            XCTAssertEqual(harness.alerts.suffix(2).first, "Merge feat/keep into main?")
            XCTAssertFalse(FileManager.default.fileExists(atPath: harness.repo + "/kept.txt"))

            try UIFlowHarness.git(["checkout", "--", "README.md"], at: harness.repo)
            harness.perform([NiruxShellView.keepTitle], in: try menu())
            harness.waitUntil("the merge") { shell.toast?.message == "Kept “Keep me”: feat/keep is merged into main" }
            XCTAssertEqual(try String(contentsOfFile: harness.repo + "/kept.txt", encoding: .utf8), "kept\n")

            // Cancel, then Discard. The task's session ends before its folder moves.
            let trash = harness.root + "/Trash"
            try FileManager.default.createDirectory(atPath: trash, withIntermediateDirectories: true)
            harness.waitUntil("its shell starts") { task.columns.first?.pty?.shellPID != nil }
            let shellPID = try XCTUnwrap(task.columns.first?.pty?.shellPID)
            tools.trash = { url in
                guard ProcessInstance.running(pid: shellPID) == nil else { throw CocoaError(.fileWriteUnknown) }
                let destination = URL(fileURLWithPath: trash).appendingPathComponent(url.lastPathComponent)
                try FileManager.default.moveItem(at: url, to: destination)
                return destination
            }
            let discarding = tools
            shell.worktreeCleanupTools = { discarding }
            harness.perform([NiruxShellView.discardTitle], in: try menu())
            harness.waitUntil("the question") { harness.alerts.last == "Discard “Keep me”?" }
            XCTAssertTrue(try XCTUnwrap(harness.alertDetails.last).contains("Branch feat/keep is deleted: main holds all of it."))
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder))
            harness.alertResponses = [.alertSecondButtonReturn]
            harness.perform([NiruxShellView.discardTitle], in: try menu())
            harness.waitUntil("the discard") {
                shell.toast?.message == "Discarded “Keep me”: its folder is in the Trash; branch feat/keep deleted"
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: trash + "/repo.feat-keep/kept.txt"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder))
            harness.waitUntil("the task closed") { !shell.workspaces.contains { $0 === task && !$0.isClosing } }
        }
    }

    func testSessionPullRequestsMenuItem() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let first = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Other", cwd: harness.worktree)
            let other = try XCTUnwrap(shell.activeWorkspace)
            shell.focusWorkspace(id: first.id)
            let index = try XCTUnwrap(shell.workspaces.firstIndex { $0 === other })
            harness.perform(["Session Pull Requests…"], in: shell.sidebar.workspaceActionMenu(workspaceIndex: index, columnIndex: nil))
            let panel = try XCTUnwrap(harness.window.childWindows?.compactMap { $0 as? SessionPullRequestsPanel }.first)
            XCTAssertEqual(panel.title, other.title)
            panel.close()
            XCTAssertIdentical(shell.activeWorkspace, first)
        }
    }

    func testReviewBranchMenuItem() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.branchReviewReader = BranchReviewPageTests.reader
            let first = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "in worktree", cwd: harness.worktree)
            let worktreeWorkspace = try XCTUnwrap(shell.activeWorkspace)
            shell.focusWorkspace(id: first.id)
            XCTAssertIdentical(shell.activeWorkspace, first)

            let index = try XCTUnwrap(shell.workspaces.firstIndex { $0 === worktreeWorkspace })
            harness.perform(["Review Branch"], in: shell.sidebar.workspaceActionMenu(workspaceIndex: index, columnIndex: nil))
            XCTAssertIdentical(shell.activeWorkspace, worktreeWorkspace)
            let review = try XCTUnwrap(worktreeWorkspace.columns[safe: worktreeWorkspace.focusedIndex]?.branchReview)
            XCTAssertEqual(review.worktree, harness.worktree)
            XCTAssertFalse(first.columns.contains(where: \.isBranchReview))
            harness.waitUntil("the review to read its branch") { review.snapshot != nil }
        }
    }

    /// "Add Rule to Brief…": the sheet, where it was learned filled
    /// with the task's branch; Add writes the rule into its space's brief.
    func testAddRuleMenuItem() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.addWorkspace(title: "in worktree", cwd: harness.worktree)
            let task = try XCTUnwrap(shell.activeWorkspace)
            shell.refreshGitContextNow(for: task)
            harness.waitUntil("the task's branch") { task.gitBranch == harness.worktreeBranch }
            let index = try XCTUnwrap(shell.workspaces.firstIndex { $0 === task })
            harness.perform([SidebarView.addRuleTitle], in: shell.sidebar.workspaceActionMenu(workspaceIndex: index, columnIndex: nil))

            let sheet = try XCTUnwrap(shell.learnedRuleSheet)
            XCTAssertIdentical(harness.window.attachedSheet, sheet.window)
            XCTAssertEqual(sheet.evidenceField.stringValue, harness.worktreeBranch)
            sheet.ruleView.insertText("Keep pull requests small.", replacementRange: NSRange(location: 0, length: 0))
            // Either day, should it be midnight.
            let days = [LearnedRules.dayText(Date())]
            try XCTUnwrap(sheet.addButton).performClick(nil)
            XCTAssertFalse(sheet.isOpen, sheet.statusLabel.stringValue)
            let brief = LearnedRules.briefText(at: try XCTUnwrap(SpaceBrief.briefURL(spaceID: task.profileID)))
            XCTAssertTrue((days + [LearnedRules.dayText(Date())]).contains { day in
                brief.hasSuffix("## Rules learned\n\n- Keep pull requests small. (learned \(day), \(harness.worktreeBranch))\n")
            }, brief)
        }
    }

    func testWorkspaceMenuItems() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            @MainActor func menu(for workspace: WorkspaceState, column: Int? = nil) throws -> NSMenu {
                let index = try XCTUnwrap(shell.workspaces.firstIndex { $0 === workspace })
                return shell.sidebar.workspaceActionMenu(workspaceIndex: index, columnIndex: column)
            }

            harness.perform(["Edit Context…"], in: try menu(for: workspace))
            let nextStep = try XCTUnwrap(harness.waitForField(placeholder: "What should happen next?"))
            let contextPanel = try XCTUnwrap(nextStep.window)
            nextStep.stringValue = "Ship the harness"
            try XCTUnwrap(contextPanel.contentView.flatMap { UIFlowHarness.button(titled: "Save Context", in: $0) })
                .performClick(nil)
            XCTAssertEqual(workspace.nextStep, "Ship the harness")
            XCTAssertFalse(contextPanel.isVisible)

            harness.perform(["Rename Workspace"], in: try menu(for: workspace))
            let nameField = try XCTUnwrap(harness.waitForField(placeholder: "Workspace name"))
            harness.submit("from the menu", into: nameField)
            XCTAssertEqual(workspace.title, "from the menu")

            // Columns: focus the first, close the second.
            shell.addColumn()
            XCTAssertEqual(workspace.columns.count, 2)
            harness.perform(["Focus Column"], in: try menu(for: workspace, column: 0))
            XCTAssertEqual(workspace.focusedIndex, 0)
            harness.perform(["Close Column"], in: try menu(for: workspace, column: 1))
            harness.waitUntil("the column to close") { workspace.columns.count == 1 }

            // A column closing while a column's menu is open: its items act on
            // the column it was built for.
            shell.addColumn()
            shell.addColumn()
            let kept = workspace.columns[1]
            let target = workspace.columns[2]
            shell.updateSidebar()
            let columnMenu = try menu(for: workspace, column: 2)
            shell.closeColumn(workspaceIndex: try XCTUnwrap(shell.workspaces.firstIndex { $0 === workspace }), columnIndex: 0)
            harness.waitUntil("the first column to close") { workspace.columns.count == 2 }
            harness.perform(["Close Column"], in: columnMenu)
            harness.waitUntil("its column to close") { !workspace.columns.contains { $0 === target } }
            XCTAssertTrue(workspace.columns.contains { $0 === kept })

            shell.addWorkspace()
            let added = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertFalse(added === workspace)
            // No agent runs in it: it closes without asking.
            harness.perform(["Close Workspace"], in: try menu(for: added))
            harness.waitUntil("the workspace to close") { !shell.workspaces.contains { $0 === added } }

            // In the linked worktree: next to Close, then on top once its
            // pull request is merged; checked off the main thread and refused
            // (no GitHub remote), and nothing goes.
            shell.addWorkspace(title: "in worktree", cwd: harness.worktree)
            let worktreeWorkspace = try XCTUnwrap(shell.activeWorkspace)
            shell.refreshGitContextNow(for: worktreeWorkspace)
            harness.waitUntil("the worktree's git context") {
                worktreeWorkspace.gitContext.map(\.identity.repositoryRoot.comparablePath)
                    == harness.worktree.comparablePath
            }
            XCTAssertEqual(try menu(for: worktreeWorkspace).items.suffix(2).map(\.title), ["Clean Up Worktree…", "Close Workspace"])
            // Set and read in one run-loop turn: a git refresh can't clear it
            // in between.
            worktreeWorkspace.prInfo = PRInfo(
                number: 7, state: .merged, isDraft: false, ciStatus: nil, checks: [], reviewDecision: nil,
                mergeable: nil, url: "https://example.test/pull/7", additions: nil, deletions: nil, changedFiles: nil
            )
            let merged = try menu(for: worktreeWorkspace)
            XCTAssertEqual(merged.items.prefix(3).map(\.title), ["Review Branch", "Session Pull Requests…", "Clean Up Worktree…"])
            XCTAssertEqual(merged.items.filter { $0.title == "Clean Up Worktree…" }.count, 1)
            harness.perform(["Clean Up Worktree…"], in: merged)
            harness.waitUntil("the clean-up verdict") { !harness.alerts.isEmpty && shell.worktreeCleanupsInFlight.isEmpty }
            XCTAssertTrue(harness.alerts.last?.hasPrefix("Can’t clean up") == true, "\(harness.alerts)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: harness.worktree))
            XCTAssertTrue(shell.workspaces.contains { $0 === worktreeWorkspace })

            // A workspace whose folder is gone: confirmed, it closes.
            let gone = harness.root + "/gone"
            try FileManager.default.createDirectory(atPath: gone, withIntermediateDirectories: true)
            shell.addWorkspace(title: "gone", cwd: gone)
            let goneWorkspace = try XCTUnwrap(shell.activeWorkspace)
            try FileManager.default.removeItem(atPath: gone)
            harness.alertResponses = [.alertSecondButtonReturn]
            harness.perform(["Clean Up Worktree…"], in: try menu(for: goneWorkspace))
            harness.waitUntil("the gone folder's workspace to close") {
                !shell.workspaces.contains { $0 === goneWorkspace }
            }
            XCTAssertEqual(harness.alerts.last, "The folder of “gone” is gone")

            // The store changes while a menu is open (a sub-task arrives under
            // a task above): its items act on the card it was built for.
            shell.addWorkspace(title: "task", cwd: harness.worktree)
            let task = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "below")
            let below = try XCTUnwrap(shell.activeWorkspace)
            shell.updateSidebar()
            let staleMenu = try menu(for: below)
            let builtAt = try XCTUnwrap(shell.workspaces.firstIndex { $0 === below })
            shell.addWorkspace(title: "sub-task", cwd: harness.repo, parentWorkspaceID: task.id)
            let subtask = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertTrue(shell.workspaces[builtAt] === subtask, "the sub-task took its index")
            harness.perform(["Close Workspace"], in: staleMenu)
            harness.waitUntil("the workspace to close") { !shell.workspaces.contains { $0 === below } }
            XCTAssertTrue(shell.workspaces.contains { $0 === subtask })

            // Built for a workspace of another space, with no card on screen:
            // found by id too when a workspace before it closes.
            let shownSpace = shell.activeProfileID
            let elsewhere = shell.workspaceStore.createProfile(named: "Elsewhere", select: false)
            shell.addWorkspace(title: "first in line")
            let firstInLine = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "away", profileID: elsewhere.id)
            let away = try XCTUnwrap(shell.workspaces.first { $0.title == "away" })
            shell.selectProfile(shownSpace)
            shell.addWorkspace(title: "next in line", profileID: shownSpace)
            let nextInLine = try XCTUnwrap(shell.workspaces.first { $0.title == "next in line" })
            shell.updateSidebar()
            XCTAssertFalse(shell.sidebar.lastInfos.contains { $0.id == away.id })
            let awayMenu = try menu(for: away)
            shell.handleWorkspaceSidebarAction(.close, workspaceIndex: try XCTUnwrap(shell.workspaces.firstIndex { $0 === firstInLine }))
            harness.waitUntil("the first in line to close") { !shell.workspaces.contains { $0 === firstInLine } }
            harness.perform(["Close Workspace"], in: awayMenu)
            harness.waitUntil("the workspace away to close") { !shell.workspaces.contains { $0 === away } }
            XCTAssertTrue(shell.workspaces.contains { $0 === nextInLine })
        }
    }

    /// A task's New Sub-task… opens ⌘N under it, in the repository the task
    /// works in: the task it starts, which needs a description, lists under
    /// it while "Sub-task of" stays checked. Only an active task outside
    /// General, in a space that has its repository, offers it: not the main
    /// checkout.
    func testNewSubtaskMenuItem() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let other = harness.root + "/other"
            try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
            try UIFlowHarness.git(["init", "-q", "-b", "main"], at: other)
            try UIFlowHarness.git(
                ["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "--allow-empty", "-m", "init"], at: other
            )
            try UIFlowHarness.git(["worktree", "add", "-q", "-b", "feat/other", other + ".feat-other"], at: other)
            let otherRepository = try XCTUnwrap(FolderIdentity.identify(other, timeout: 10)).anchor
            let repository = try XCTUnwrap(FolderIdentity.identify(harness.repo, timeout: 10)).anchor
            let docs = try XCTUnwrap((harness.repo + "/docs").realPath)
            let space = try NewTaskFlowTests.anchoredSpace(harness, also: [otherRepository, .folder(docs)])
            let checkout = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Parent", cwd: harness.worktree, profileID: space.id)
            let task = try XCTUnwrap(shell.activeWorkspace)
            @MainActor func index(_ workspace: WorkspaceState) throws -> Int {
                try XCTUnwrap(shell.workspaces.firstIndex { $0 === workspace })
            }
            @MainActor func offers(_ workspace: WorkspaceState) throws -> Bool {
                shell.updateSidebar()
                return shell.sidebar.workspaceActionMenu(workspaceIndex: try index(workspace), columnIndex: nil)
                    .items.contains { $0.title == SidebarView.newSubtaskTitle }
            }
            @MainActor func newSubtask(of parent: WorkspaceState) throws -> NewTaskPanel {
                shell.updateSidebar()
                harness.perform(
                    [SidebarView.newSubtaskTitle], in: shell.sidebar.workspaceActionMenu(workspaceIndex: try index(parent), columnIndex: nil)
                )
                let sheet = try XCTUnwrap(shell.newTaskPanel)
                harness.waitUntil("the repository's info") { sheet.info != nil }
                return sheet
            }
            @MainActor func start(_ description: String, in sheet: NewTaskPanel) throws -> WorkspaceState {
                let before = Set(shell.workspaces.map(ObjectIdentifier.init))
                let opened = { shell.workspaces.first { !before.contains(ObjectIdentifier($0)) } }
                sheet.descriptionView.string = description
                sheet.descriptionView.didChangeText()
                sheet.startButton.performClick(nil)
                harness.waitUntil("the new workspace", timeout: .gitWork) { opened() != nil }
                return try XCTUnwrap(opened())
            }

            var sheet = try newSubtask(of: task)
            XCTAssertEqual(sheet.headingLabel.stringValue, "New Sub-task in Repo")
            XCTAssertFalse(sheet.subtaskCheckbox.isHidden)
            XCTAssertEqual(sheet.subtaskCheckbox.title, "Sub-task of “Parent”")
            XCTAssertEqual(sheet.subtaskCheckbox.state, .on)
            XCTAssertTrue(sheet.existingBranchButton.isHidden, "a sub-task is new work")
            XCTAssertTrue(sheet.repositoryPopup.isHidden, "the task's repository")
            XCTAssertEqual(sheet.selectedRepositoryKey, repository.key)
            // A repository added meanwhile isn't where the sub-task starts.
            shell.refreshNewTaskPanelRepositories(selecting: otherRepository.key)
            XCTAssertEqual(sheet.selectedRepositoryKey, repository.key)
            XCTAssertFalse(sheet.startButton.isEnabled, "it needs a description")
            XCTAssertEqual(sheet.lineLabel.stringValue, "Describe the sub-task.")
            let child = try start("Child work", in: sheet)
            XCTAssertEqual(child.title, "Child work")
            XCTAssertEqual(shell.workspaceStore.activeParents(in: space.id)[try index(child)], try index(task))

            // Unchecked: a task of its own, in any repository. Checked
            // again: back in the task's.
            sheet = try newSubtask(of: task)
            sheet.subtaskCheckbox.performClick(nil)
            XCTAssertEqual(sheet.headingLabel.stringValue, "New in Repo")
            XCTAssertFalse(sheet.existingBranchButton.isHidden)
            XCTAssertFalse(sheet.repositoryPopup.isHidden)
            sheet.repositoryPopup.selectItem(at: sheet.repositoryPopup.indexOfItem(withRepresentedObject: otherRepository.key))
            sheet.repositoryPopup.sendAction(sheet.repositoryPopup.action, to: sheet.repositoryPopup.target)
            XCTAssertEqual(sheet.selectedRepositoryKey, otherRepository.key)
            sheet.subtaskCheckbox.performClick(nil)
            XCTAssertEqual(sheet.selectedRepositoryKey, repository.key)
            XCTAssertTrue(sheet.repositoryPopup.isHidden)
            sheet.subtaskCheckbox.performClick(nil)
            harness.waitUntil("the repository's info") { sheet.info != nil }
            let own = try start("Own work", in: sheet)
            XCTAssertNil(own.parentWorkspaceID)

            // A task in the space's other repository: its sub-task starts there.
            shell.addWorkspace(title: "Other task", cwd: other + ".feat-other", profileID: space.id)
            sheet = try newSubtask(of: try XCTUnwrap(shell.activeWorkspace))
            XCTAssertEqual(sheet.selectedRepositoryKey, otherRepository.key)
            sheet.cancelButton.performClick(nil)
            // A task in the folder of the repository the space has: there.
            try FileManager.default.createDirectory(atPath: harness.worktree + "/docs", withIntermediateDirectories: true)
            shell.addWorkspace(title: "Docs task", cwd: harness.worktree + "/docs", profileID: space.id)
            sheet = try newSubtask(of: try XCTUnwrap(shell.activeWorkspace))
            XCTAssertEqual(sheet.selectedRepositoryKey, SpaceAnchor.folder(docs).key)
            sheet.cancelButton.performClick(nil)
            // A space without the task's repository, only a folder holding
            // all of it: nowhere to start one.
            let solo = shell.workspaceStore.createProfile(named: "Solo", anchors: [.folder(harness.root)], select: false)
            shell.addWorkspace(title: "Stray task", cwd: other + ".feat-other", profileID: solo.id)
            XCTAssertFalse(try offers(try XCTUnwrap(shell.workspaces.first { $0.title == "Stray task" })), "not its repository")

            XCTAssertFalse(try offers(checkout), "the main checkout isn't a task")
            shell.handleWorkspaceSidebarAction(.markInactive, workspaceIndex: try index(own))
            XCTAssertFalse(try offers(own), "archived")
            shell.addWorkspace(title: "General task", cwd: harness.worktree, profileID: WorkspaceProfile.defaultID)
            let generalTask = try XCTUnwrap(shell.workspaces.first { $0.title == "General task" })
            shell.selectProfile(WorkspaceProfile.defaultID)
            XCTAssertFalse(try offers(generalTask), "General")

            // Its worktree removed, a task is none.
            let otherTask = try XCTUnwrap(shell.workspaces.first { $0.title == "Other task" })
            XCTAssertTrue(try offers(otherTask))
            try FileManager.default.removeItem(atPath: other + ".feat-other")
            XCTAssertFalse(try offers(otherTask), "worktree removed")
            // Its folder removed, in a worktree still there: none either.
            let docsTask = try XCTUnwrap(shell.workspaces.first { $0.title == "Docs task" })
            XCTAssertTrue(try offers(docsTask))
            try FileManager.default.removeItem(atPath: harness.worktree + "/docs")
            XCTAssertFalse(try offers(docsTask), "folder removed")
        }
    }

    /// The card's moves, in its Organize submenu: up and down the list, to
    /// Archived and back, to another space.
    func testOrganizeMenuItems() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.addWorkspace(title: "moving", cwd: harness.repo)
            let moving = try XCTUnwrap(shell.activeWorkspace)
            @MainActor func menu() throws -> NSMenu {
                let index = try XCTUnwrap(shell.workspaces.firstIndex { $0 === moving })
                return shell.sidebar.workspaceActionMenu(workspaceIndex: index, columnIndex: nil)
            }
            @MainActor func position() -> Int? { shell.visibleWorkspaceIndices.firstIndex { shell.workspaces[$0] === moving } }

            let before = try XCTUnwrap(position())
            harness.perform(["Organize", "Move Up"], in: try menu())
            XCTAssertEqual(position(), before - 1)
            harness.perform(["Organize", "Move Down"], in: try menu())
            XCTAssertEqual(position(), before)
            harness.perform(["Organize", "Archive"], in: try menu())
            XCTAssertTrue(moving.isInactive)
            harness.perform(["Organize", "Unarchive"], in: try menu())
            XCTAssertFalse(moving.isInactive)

            // With a second space to move to; the default space stays in front.
            let space = shell.workspaceStore.createProfile(named: "Other").id
            shell.selectProfile(WorkspaceProfile.defaultID)
            XCTAssertEqual(shell.activeProfileID, WorkspaceProfile.defaultID)
            let organize = try XCTUnwrap(try menu().items.first { $0.title == "Organize" }?.submenu)
            XCTAssertEqual(organize.items.map(\.title), ["Move Up", "Move Down", "Move to Space", "", "Archive"])
            let spaceName = try XCTUnwrap(shell.profiles.first { $0.id == space }).name
            harness.perform(["Organize", "Move to Space", spaceName], in: try menu())
            XCTAssertEqual(moving.profileID, space)
            XCTAssertEqual(shell.activeProfileID, WorkspaceProfile.defaultID)

            // Move Out of “<task>” lists a sub-task next to its task, after
            // its other sub-tasks: under that task's own task, else a task
            // of its own. The store keeps that order: archived, the task lets
            // them go where they were listed.
            shell.addWorkspace(title: "task", cwd: harness.worktree)
            let task = try XCTUnwrap(shell.activeWorkspace)
            @MainActor func open(_ title: String, under parent: WorkspaceState, in cwd: String? = nil) throws -> WorkspaceState {
                shell.addWorkspace(title: title, cwd: cwd ?? harness.repo, parentWorkspaceID: parent.id)
                return try XCTUnwrap(shell.activeWorkspace)
            }
            let first = try open("first", under: task)
            // A task too (in a worktree), to have one of its own.
            let second = try open("second", under: task, in: harness.worktree)
            let third = try open("third", under: second)
            XCTAssertEqual(third.parentWorkspaceID, second.id)
            shell.addWorkspace(title: "after", cwd: harness.repo)
            @MainActor func menu(for workspace: WorkspaceState) throws -> NSMenu {
                shell.updateSidebar()
                let index = try XCTUnwrap(shell.workspaces.firstIndex { $0 === workspace })
                return shell.sidebar.workspaceActionMenu(workspaceIndex: index, columnIndex: nil)
            }
            let titles = { shell.visibleWorkspaceIndices.map { shell.workspaces[$0].title }.filter { $0 != "moving" } }
            XCTAssertEqual(titles().suffix(5), ["task", "first", "second", "third", "after"])
            let firstOrganize = try XCTUnwrap(try menu(for: first).items.first { $0.title == "Organize" }?.submenu)
            XCTAssertEqual(
                firstOrganize.items.map(\.title),
                ["Move Up", "Move Down", SidebarView.moveOutTitle(parentTitle: "task"), "Move to Space", "", "Archive"]
            )
            harness.perform(["Organize", SidebarView.moveOutTitle(parentTitle: "second")], in: try menu(for: third))
            XCTAssertEqual(third.parentWorkspaceID, task.id)
            harness.perform(["Organize", SidebarView.moveOutTitle(parentTitle: "task")], in: try menu(for: first))
            XCTAssertNil(first.parentWorkspaceID)
            XCTAssertEqual(titles().suffix(5), ["task", "second", "third", "first", "after"])
            harness.perform(["Organize", "Archive"], in: try menu(for: task))
            XCTAssertEqual(titles().suffix(5), ["second", "third", "first", "after", "task"])

            // Out from under a task whose own task is archived: a task of its
            // own, not one that task would take back.
            let fourth = try open("fourth", under: second)
            harness.perform(["Organize", SidebarView.moveOutTitle(parentTitle: "second")], in: try menu(for: fourth))
            XCTAssertNil(fourth.parentWorkspaceID)

            // Under Finished once a day went by since its last activity, its row saying what it holds: its result sent, a
            // commit not pushed counted, then its pull request merged, the merge counted. Kept through a launch; Keep in
            // Tasks there, saved.
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            shell.addWorkspace(title: "kept", cwd: harness.worktree)
            let kept = try XCTUnwrap(shell.activeWorkspace)
            let keptID = kept.id
            @MainActor func info(_ id: String) -> WorkspaceInfo? { shell.sidebar.lastInfos.first { $0.id == id } }
            @MainActor func read(_ pull: PRInfo?, for workspace: WorkspaceState) throws {
                shell.refreshGitContextNow(for: workspace)
                let head = GitDetect.head(at: workspace.cwd)
                harness.waitUntil("its revision") { workspace.gitContext?.identity.head == head }
                workspace.applyPullRequestInfo(pull, for: try XCTUnwrap(workspace.gitContext))
                XCTAssertEqual(workspace.prInfo, pull)
                shell.updateSidebar()
            }
            let now = Date().timeIntervalSince1970
            var merged = try XCTUnwrap(PRDetect.pullRequestInfo(from: [
                "number": 53, "state": "MERGED", "url": "https://github.com/acme/widgets/pull/53",
                "mergedAt": ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: now - 3_600))
            ]))
            XCTAssertEqual(try XCTUnwrap(merged.mergedAt), now - 3_600, accuracy: 1)
            // Not before any activity was read, nor on a plain checkout, even one another agent's Mission sent a result.
            let checkout = try XCTUnwrap(shell.workspaces.first { $0.title == "after" })
            let told = try XCTUnwrap(MissionStore.shared.create(MissionCreationRequest(
                id: UUID().uuidString, parentWorkspaceID: UUID().uuidString, parentAgentUUID: UUID().uuidString,
                childWorkspaceID: checkout.id, childAgentUUID: UUID().uuidString, childAgentKind: "claude", branch: "main", reportsToTask: true
            ), enabled: true))
            let result = MissionEvent(
                id: UUID().uuidString, missionID: told.id, childWorkspaceID: checkout.id, childAgentUUID: told.childAgentUUID,
                kind: .completed, message: "Done", timestamp: now - 2 * 86_400
            )
            let carried = MissionStore.shared.process(result, enabled: true)
            guard case .accepted = carried else { return XCTFail("its result is carried: \(carried)") }
            merged.mergedAt = nil
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: harness.repo)
            (kept.lastActivityAt, checkout.lastActivityAt) = (nil, now - 2 * 86_400 - 600)
            try read(nil, for: checkout)
            try read(merged, for: kept)
            XCTAssertNil(info(keptID)?.finish, "no activity read yet")
            XCTAssertNil(info(checkout.id)?.finish, "a plain checkout")
            merged.mergedAt = now - 3_600
            kept.lastActivityAt = now - 2 * 86_400
            try read(merged, for: kept)
            XCTAssertNil(info(keptID)?.finish, "merged an hour ago")
            // Its result sent two days ago, no pull request, a commit of that day no remote has.
            let sent = try XCTUnwrap(MissionStore.shared.create(MissionCreationRequest(
                id: UUID().uuidString, parentWorkspaceID: UUID().uuidString, parentAgentUUID: UUID().uuidString,
                childWorkspaceID: keptID, childAgentUUID: UUID().uuidString, childAgentKind: "claude", branch: "feat/flow", reportsToTask: true
            ), enabled: true))
            let report = MissionEvent(
                id: UUID().uuidString, missionID: sent.id, childWorkspaceID: keptID, childAgentUUID: sent.childAgentUUID,
                kind: .completed, message: "Done", timestamp: now - 2 * 86_400
            )
            guard case .accepted = MissionStore.shared.process(report, enabled: true) else { return XCTFail("its result is carried") }
            let isSent = { (finish: DailyPass.Finish?) in if case .resultSent? = finish { true } else { false } }
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/flow", "HEAD"], at: harness.worktree)
            try UIFlowHarness.git(
                ["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "--allow-empty", "-m", "left"],
                at: harness.worktree, environment: ["GIT_COMMITTER_DATE": "@\(Int(now - 2 * 86_400))"]
            )
            @MainActor func readCommits(_ count: Int) throws {
                try read(nil, for: kept)
                harness.waitUntil("the commits read") {
                    shell.updateSidebar()
                    return kept.unpushed.landed != nil && kept.unpushed.landed == kept.unpushed.asked
                }
                XCTAssertEqual(kept.unpushed.count, count)
            }
            try readCommits(1)
            XCTAssertTrue(isSent(info(keptID)?.finish))
            XCTAssertEqual(info(keptID)?.rowSummary.status.text, "1 commit not pushed")

            // A commit an hour old: no longer, once read; until then its verdict and its count hold.
            try UIFlowHarness.git(
                ["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "--allow-empty", "-m", "recent"],
                at: harness.worktree, environment: ["GIT_COMMITTER_DATE": "@\(Int(now - 3_600))"]
            )
            try read(nil, for: kept)
            XCTAssertTrue(isSent(info(keptID)?.finish), "held until its commits are read")
            XCTAssertEqual(info(keptID)?.unpushedCommits, 1, "the last count until the new one")
            try readCommits(2)
            XCTAssertNil(info(keptID)?.finish, "a commit an hour ago")
            // As after a launch, its commits not read yet: its verdict holds, nothing jumps.
            kept.unpushed = UnpushedCommits()
            try read(nil, for: kept)
            XCTAssertNil(info(keptID)?.finish, "held until its commits are read again")
            try readCommits(2)
            try UIFlowHarness.git(["reset", "-q", "--hard", "HEAD~1"], at: harness.worktree)
            try readCommits(1)
            XCTAssertTrue(isSent(info(keptID)?.finish))

            // Pushed: read again with the next pull request read, it holds nothing.
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/flow", "HEAD"], at: harness.worktree)
            try readCommits(0)
            XCTAssertNil(info(keptID)?.workLeft)

            // Merged three days ago: the merge counts, its commits don't. Not with a held tell, or a question to the
            // Lead waiting.
            merged.mergedAt = now - 3 * 86_400
            try read(merged, for: kept)
            XCTAssertEqual(info(keptID)?.finish, .merged(pullRequest: 53))
            kept.mergeWaits = [MergeWait(
                id: UUID().uuidString, awaited: .init(workspaceID: checkout.id, title: "after"), action: .tell(message: "Go on"), createdAt: now
            )]
            shell.updateSidebar()
            XCTAssertNil(info(keptID)?.finish, "a held tell")
            kept.mergeWaits = []
            let asked = try XCTUnwrap(MissionStore.shared.create(MissionCreationRequest(
                id: UUID().uuidString, parentWorkspaceID: UUID().uuidString, parentAgentUUID: UUID().uuidString,
                childWorkspaceID: keptID, childAgentUUID: UUID().uuidString, childAgentKind: "claude", branch: "feat/flow", reportsToTask: true
            ), enabled: true))
            let question = MissionEvent(
                id: UUID().uuidString, missionID: asked.id, childWorkspaceID: keptID, childAgentUUID: asked.childAgentUUID,
                kind: .question, message: "Which one?", timestamp: now
            )
            guard case .accepted = MissionStore.shared.process(question, enabled: true) else { return XCTFail("its question is carried") }
            shell.updateSidebar()
            XCTAssertNil(info(keptID)?.finish, "a question to the Lead")
            let answer = MissionEvent(
                id: UUID().uuidString, missionID: asked.id, childWorkspaceID: keptID, childAgentUUID: asked.childAgentUUID,
                parentWorkspaceID: asked.parentWorkspaceID, parentAgentUUID: asked.parentAgentUUID,
                kind: .response, message: "The first", inReplyTo: question.id, timestamp: now
            )
            guard case .accepted = MissionStore.shared.process(answer, enabled: true) else { return XCTFail("its answer is carried") }
            shell.updateSidebar()
            XCTAssertEqual(info(keptID)?.finish, .merged(pullRequest: 53))

            // No turn recorded: its merge, saved, is its activity after a launch too.
            kept.lastActivityAt = nil
            shell.updateSidebar()
            XCTAssertEqual(info(keptID)?.finish, .merged(pullRequest: 53))

            // Read again at launch, its pull request not yet: the last verdict holds.
            shell.saveState()
            shell.restoreState()
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            let relaunched = try XCTUnwrap(shell.workspaces.first { $0.id == keptID })
            XCTAssertNil(relaunched.prInfo)
            shell.updateSidebar()
            XCTAssertEqual(info(keptID)?.finish, .merged(pullRequest: 53), "the last verdict")
            XCTAssertEqual(relaunched.lastMergedAt, now - 3 * 86_400)
            relaunched.lastActivityAt = now
            shell.updateSidebar()
            XCTAssertNil(info(keptID)?.finish, "a turn since")
            relaunched.lastActivityAt = now - 2 * 86_400
            shell.updateSidebar()

            // Folded: the next task up is the one drawn above it, and Move Up steps past it.
            shell.addWorkspace(title: "last", cwd: harness.repo)
            let last = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertEqual(shell.sidebar.finishedIDs, [keptID])
            XCTAssertEqual(
                shell.visibleWorkspaceIndices.last { !shell.workspaces[$0].isInactive }.map { shell.workspaces[$0].id }, keptID,
                "the strip stacks it as drawn"
            )
            let listed = { shell.visibleWorkspaceIndices.map { shell.workspaces[$0] }.filter { !$0.isInactive }.map(\.title) }
            let above = try XCTUnwrap(listed().dropLast(2).last)
            shell.focusWorkspace(.up)
            XCTAssertEqual(shell.activeWorkspace?.title, above)
            shell.focusWorkspace(.down)
            XCTAssertTrue(shell.activeWorkspace === last)
            harness.perform(["Organize", "Move Up"], in: try menu(for: last))
            XCTAssertEqual(Array(listed().suffix(3)), ["last", above, "kept"])
            // Closing the last one drawn selects the one drawn above it.
            shell.addWorkspace(title: "closing", cwd: harness.repo)
            shell.closeWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0.title == "closing" }))
            XCTAssertEqual(shell.activeWorkspace?.title, above)

            // Keep in Tasks only under Finished.
            let organizeTitles = { (workspace: WorkspaceState) in
                try XCTUnwrap(try menu(for: workspace).items.first { $0.title == "Organize" }?.submenu).items.map(\.title)
            }
            XCTAssertFalse(try organizeTitles(last).contains(SidebarView.keepInTasksTitle))
            // Nor on screen while Finished is folded.
            @MainActor func select(_ workspace: WorkspaceState) throws {
                shell.workspaceStore.selectWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === workspace }))
                shell.updateSidebar()
            }
            try select(relaunched)
            XCTAssertNotNil(info(keptID)?.finish)
            XCTAssertFalse(try organizeTitles(relaunched).contains(SidebarView.keepInTasksTitle))
            try select(last)
            shell.sidebar.toggleFinished()
            let drawn = shell.drawnOrder(shell.visibleWorkspaceIndices).map { shell.workspaces[$0] }.filter { !$0.isInactive && !$0.isClosing }.map(\.title)
            XCTAssertEqual(Array(drawn.suffix(3)), ["last", above, "kept"], "unfolded, at the end")
            XCTAssertTrue(try organizeTitles(relaunched).contains(SidebarView.keepInTasksTitle))
            harness.perform(["Organize", SidebarView.keepInTasksTitle], in: try menu(for: relaunched))
            XCTAssertNil(info(keptID)?.finish)
            let keptAt = try XCTUnwrap(relaunched.keptInTasksAt)
            shell.saveState()
            shell.restoreState()
            XCTAssertEqual(shell.workspaces.first { $0.id == keptID }?.keptInTasksAt, keptAt, "read back at launch")
        }
    }

    /// A pull request whose `test` job failed in a GitHub Actions run.
    static func redPullRequest() throws -> PRInfo {
        try XCTUnwrap(PRDetect.pullRequestInfo(from: [
            "number": 52, "state": "OPEN", "url": "https://github.com/acme/widgets/pull/52",
            "statusCheckRollup": [[
                "name": "test", "workflowName": "Tests", "status": "COMPLETED", "conclusion": "FAILURE",
                "startedAt": "2026-10-02T10:00:00Z", "detailsUrl": "https://github.com/acme/widgets/actions/runs/7/job/11"
            ]]
        ]))
    }

    /// Without an agent in the workspace, Why opens the failed check; a
    /// rerun asks first, and only a confirmed one reaches GitHub.
    func testCIFailureMenuItems() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let index = try XCTUnwrap(shell.workspaces.firstIndex { $0 === workspace })
            workspace.prInfo = try Self.redPullRequest()
            shell.updateSidebar()

            harness.perform(["Ask Agent Why CI Failed"], in: shell.sidebar.workspaceActionMenu(workspaceIndex: index, columnIndex: nil))
            XCTAssertEqual(harness.openedURLs, [URL(string: "https://github.com/acme/widgets/actions/runs/7/job/11")])

            harness.alertResponses = [.alertSecondButtonReturn]
            harness.perform(["Rerun Failed CI Jobs…"], in: shell.sidebar.workspaceActionMenu(workspaceIndex: index, columnIndex: nil))
            XCTAssertEqual(harness.alerts, ["Rerun the failed jobs of #52?"])

            // Confirmed: the double refuses, and the refusal shows.
            harness.perform(["Rerun Failed CI Jobs…"], in: shell.sidebar.workspaceActionMenu(workspaceIndex: index, columnIndex: nil))
            harness.waitUntil("the rerun's answer") { harness.alerts.count == 3 }
            XCTAssertEqual(harness.alerts.last, "Nirux couldn’t rerun the failed jobs")
        }
    }

    func testSpaceMenuItems() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            @MainActor func activeSpace() throws -> WorkspaceProfile {
                try XCTUnwrap(shell.profiles.first { $0.id == shell.activeProfileID })
            }

            // The focused terminal's repository is already in the sheet and
            // names the space. Creating it offers to move that repository's
            // workspace in from the default space, checked: it moves.
            harness.perform(["New Space…"], in: shell.sidebar.spacePickerMenu())
            harness.waitUntil("the New Space sheet") { shell.newSpacePanel?.panel?.isSheet == true }
            let sheet = try XCTUnwrap(shell.newSpacePanel)
            XCTAssertEqual(sheet.rows.map(\.anchor), [SpaceAnchor(kind: .gitRepository(commonDir: harness.repo + "/.git"), name: "repo", isDefault: true)])
            XCTAssertEqual(sheet.nameField.stringValue, "repo")
            let repoWorkspace = try XCTUnwrap(shell.activeWorkspace)
            sheet.createButton.performClick(nil)
            XCTAssertNil(harness.window.attachedSheet)
            harness.waitUntil("the new space on screen") { shell.activeProfileID != WorkspaceProfile.defaultID }
            XCTAssertEqual(harness.alerts.last, "Move workspaces to “repo”?")
            let space = try activeSpace()
            XCTAssertEqual(space.name, "repo")
            XCTAssertEqual(space.anchors.map(\.name), ["repo"])
            let spaceWorkspace = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertIdentical(spaceWorkspace, repoWorkspace)
            XCTAssertEqual(spaceWorkspace.profileID, space.id)

            // Space Settings opens the Settings window on the space's
            // General: the name, the color, the repositories; its panes hold
            // what the space menu used to.
            harness.perform(["Space Settings…"], in: shell.sidebar.spacePickerMenu())
            let settings = try XCTUnwrap(shell.spaceSettings)
            XCTAssertEqual(settings.spaceID, space.id)
            XCTAssertEqual(settings.selectedTab, .general)
            XCTAssertEqual(settings.panel?.title, "repo — General")
            XCTAssertEqual(settings.general.model.rows.map(\.anchor.name), ["repo"])
            let nameField = try XCTUnwrap(harness.waitForField(placeholder: "Space name"))
            XCTAssertIdentical(nameField, settings.general.nameField)
            XCTAssertEqual(nameField.stringValue, space.name)
            harness.submit("Flow Space", into: nameField)
            XCTAssertEqual(try activeSpace().name, "Flow Space")
            XCTAssertEqual(settings.panel?.title, "Flow Space — General")

            let color = try XCTUnwrap(WorkspaceProfile.palette.first {
                $0.hex.caseInsensitiveCompare(space.colorHex) != .orderedSame
            })
            let colors = settings.general.colorPopup
            colors.selectItem(at: try XCTUnwrap(colors.itemArray.firstIndex { $0.title == color.name }))
            NSApp.sendAction(try XCTUnwrap(colors.action), to: colors.target, from: colors)
            XCTAssertEqual(try activeSpace().colorHex.uppercased(), color.hex.uppercased())

            // The brief's tab shows its template until Save writes it, in
            // the state folder.
            shell.showSpaceSettings(profileID: space.id, tab: .brief)
            XCTAssertEqual(settings.selectedTab, .brief)
            let brief = try XCTUnwrap(SpaceBrief.briefURL(spaceID: space.id)).path
            XCTAssertTrue(brief.hasPrefix(harness.stateDirectory + "/"), brief)
            XCTAssertFalse(FileManager.default.fileExists(atPath: brief))
            XCTAssertTrue(settings.brief.textView.string.contains("Brief for the space \"Flow Space\""))
            settings.brief.textView.string += "Ship small PRs.\n"
            settings.brief.textDidChange(Notification(name: NSText.didChangeNotification))
            XCTAssertTrue(settings.brief.isDirty)
            settings.brief.saveButton.performClick(nil)
            XCTAssertFalse(settings.brief.isDirty)
            XCTAssertEqual(SpaceBrief.readBrief(at: URL(fileURLWithPath: brief)).flatMap(SpaceBrief.body(of:)), "Ship small PRs.")
            XCTAssertTrue(spaceWorkspace.columns.compactMap(\.editorColumn).isEmpty, "no editor column")

            // The templates' tab shows the defaults; saving them keeps them.
            shell.showSpaceSettings(profileID: space.id, tab: .templates)
            XCTAssertEqual(settings.selectedTab, .templates)
            let templates = try XCTUnwrap(TaskTemplates.fileURL(spaceID: space.id)).path
            XCTAssertTrue(templates.hasPrefix(harness.stateDirectory + "/"), templates)
            XCTAssertEqual(TaskTemplates.parse(settings.templates.textView.string), TaskTemplates.defaults)
            settings.templates.saveButton.performClick(nil)
            XCTAssertEqual(TaskTemplates.load(spaceID: space.id), TaskTemplates.defaults)
            XCTAssertTrue(FileManager.default.fileExists(atPath: templates))

            // Nothing known yet about the project's repository: no brief
            // rule, no CLAUDE.md, no memory in the test's home folder, where
            // the settings turn auto-memory off.
            try FileManager.default.createDirectory(atPath: harness.home + "/.claude", withIntermediateDirectories: true)
            try #"{"autoMemoryEnabled": false}"#.write(toFile: harness.home + "/.claude/settings.json", atomically: true, encoding: .utf8)
            shell.showSpaceSettings(profileID: space.id, tab: .memory)
            XCTAssertEqual(settings.selectedTab, .memory)
            harness.waitUntil("the memory panel") { shell.projectMemoryPanel?.isVisible == true }
            let memory = try XCTUnwrap(shell.projectMemoryPanel)
            XCTAssertEqual(memory.model?.location.projectRoot, harness.repo)
            XCTAssertEqual(
                memory.model?.location.directory.path,
                harness.home + "/.claude/projects/" + ProjectMemory.encodedProjectName(harness.repo) + "/memory"
            )
            XCTAssertEqual(memory.rows.count, 1, "the brief's rule")
            XCTAssertEqual(memory.noticeRow?.isHidden, false)
            XCTAssertEqual(memory.noticeLabel?.stringValue.hasPrefix("Auto-memory is off (autoMemoryEnabled is false in ~/.claude/settings.json)"), true)

            // board.json and the checkouts are read off the main thread,
            // then the form fills the Board tab; closing writes nothing.
            shell.showSpaceSettings(profileID: space.id, tab: .board)
            XCTAssertEqual(settings.selectedTab, .board)
            XCTAssertFalse(memory.isVisible, "another tab")
            harness.waitUntil("the board settings form") { shell.boardSettingsPanel?.hostView != nil }
            let board = try XCTUnwrap(shell.boardSettingsPanel)
            XCTAssertIdentical(board.hostView, settings.boardHost)
            XCTAssertEqual(board.spaceID, space.id)
            XCTAssertNil(harness.window.attachedSheet)
            settings.close()
            XCTAssertNil(shell.spaceSettings)
            XCTAssertNil(shell.boardSettingsPanel)
            XCTAssertFalse(memory.isVisible)
            XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(BoardConfigStore(spaceID: space.id)).fileURL.path))

            // Deleting asks first: Cancel keeps the space, confirming moves
            // its workspace to the default space.
            harness.alertResponses = [.alertFirstButtonReturn]
            harness.perform(["Delete Space…"], in: shell.sidebar.spacePickerMenu())
            XCTAssertEqual(harness.alerts.last, "Delete the space \"Flow Space\"?")
            XCTAssertTrue(shell.profiles.contains { $0.id == space.id })
            harness.alertResponses = [.alertSecondButtonReturn]
            harness.perform(["Delete Space…"], in: shell.sidebar.spacePickerMenu())
            XCTAssertFalse(shell.profiles.contains { $0.id == space.id })
            XCTAssertEqual(spaceWorkspace.profileID, WorkspaceProfile.defaultID)
        }
    }

    /// Space Settings' "Add Repository…" anchors the repository of the folder picked (a
    /// linked worktree here: the repository is named after its main
    /// checkout), offers its workspaces, and a plain workspace then opens in
    /// its main checkout. A new space with no repository offers it in its
    /// empty view too. A folder in no repository is added as a folder once
    /// the user agrees, never the home folder. Space Settings › General
    /// lists them, adds a folder of its own, makes one the default, removes
    /// one, and edits a repository's setup script.
    func testSpaceRepositories() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let repoWorkspace = try XCTUnwrap(shell.activeWorkspace)
            shell.createSpace(NewSpacePanel.Draft(name: "Repos", colorHex: WorkspaceProfile.palette[2].hex, anchors: []))
            let space = try XCTUnwrap(shell.profiles.first { $0.name == "Repos" })
            XCTAssertEqual(shell.activeProfileID, space.id)
            // Empty: it says what to do instead of opening a workspace.
            XCTAssertNil(shell.activeWorkspace)
            let emptyView = shell.emptySpaceView
            XCTAssertFalse(emptyView.isHidden)
            XCTAssertFalse(emptyView.addRepositoryButton.isHidden)
            @MainActor func anchors() -> [SpaceAnchor] { shell.profiles.first { $0.id == space.id }?.anchors ?? [] }
            @MainActor func addRepository() throws {
                shell.showSpaceSettings(profileID: space.id)
                try XCTUnwrap(shell.spaceSettings?.general).addRepositoryButton.performClick(nil)
            }

            harness.chosenFolders = [harness.worktree]
            emptyView.addRepositoryButton.performClick(nil)
            harness.waitUntil("the repository anchored") { !anchors().isEmpty }
            XCTAssertTrue(emptyView.addRepositoryButton.isHidden, "the space has one now")
            let repository = SpaceAnchor(kind: .gitRepository(commonDir: harness.repo + "/.git"), name: "repo", isDefault: true)
            XCTAssertEqual(anchors(), [repository])
            harness.waitUntil("the repository's workspace offered") { repoWorkspace.profileID == space.id }
            XCTAssertEqual(harness.alerts.last, "Move workspaces to “Repos”?")
            // Moved in, it takes the empty view's place.
            XCTAssertIdentical(shell.activeWorkspace, repoWorkspace)
            XCTAssertTrue(emptyView.isHidden)
            shell.addWorkspace(title: "plain")
            XCTAssertEqual(shell.activeWorkspace?.cwd, harness.repo)
            XCTAssertEqual(shell.activeWorkspace?.profileID, space.id)

            // The home folder would take in every folder under it: refused,
            // without asking.
            let alertCount = harness.alerts.count
            harness.chosenFolders = [harness.home]
            try addRepository()
            harness.waitUntil("the refusal") { shell.toast?.message.contains("can’t be a space’s folder") == true }
            XCTAssertEqual(harness.alerts.count, alertCount)
            XCTAssertEqual(anchors().count, 1)

            let notes = harness.root + "/notes"
            try FileManager.default.createDirectory(atPath: notes, withIntermediateDirectories: true)
            harness.chosenFolders = [notes]
            try addRepository()
            harness.waitUntil("the folder anchored") { anchors().count == 2 }
            XCTAssertEqual(harness.alerts.last, "“notes” isn’t in a git repository")
            XCTAssertEqual(anchors().last, SpaceAnchor(kind: .folder(path: notes), name: "notes"))

            shell.showSpaceSettings(profileID: space.id)
            let general = try XCTUnwrap(shell.spaceSettings?.general)
            XCTAssertEqual(general.model.rows.map(\.anchor.name), ["repo", "notes"])
            XCTAssertEqual(general.tableView.numberOfRows, 2)
            @MainActor func cell<View: NSView>(_ column: Int, _ row: Int, as type: View.Type) throws -> View {
                let view = try XCTUnwrap(general.tableView.view(atColumn: column, row: row, makeIfNecessary: true))
                return try XCTUnwrap(UIFlowHarness.descendant(of: view, as: type))
            }

            // A repository's setup script: a sheet on Space Settings, saved
            // 0600 in the state folder, then the row says Edit….
            let addScript = try cell(1, 0, as: NSButton.self)
            XCTAssertEqual(addScript.title, "Add…")
            addScript.performClick(nil)
            let sheet = try XCTUnwrap(shell.setupScriptSheet)
            XCTAssertIdentical(shell.spaceSettings?.panel?.attachedSheet, sheet.panel)
            XCTAssertTrue(sheet.editor.textView.string.hasPrefix("# Setup for new worktrees of repo."))
            sheet.editor.textView.string += "npm ci\n"
            sheet.editor.saveButton.performClick(nil)
            XCTAssertNil(shell.setupScriptSheet)
            let script = try XCTUnwrap(SpaceSetupScript.scriptToRun(spaceID: space.id, anchor: anchors()[0]))
            XCTAssertTrue(script.path.hasPrefix(harness.stateDirectory + "/"), script.path)
            let mode = try FileManager.default.attributesOfItem(atPath: script.path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o600)
            XCTAssertEqual(general.model.rows.first?.hasScript, true)
            XCTAssertEqual(try cell(1, 0, as: NSButton.self).title, "Edit…")

            // The default, then Remove.
            try cell(3, 1, as: NSButton.self).performClick(nil)
            XCTAssertEqual(anchors().map(\.isDefault), [false, true])
            general.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            XCTAssertTrue(general.removeButton.isEnabled)
            general.removeButton.performClick(nil)
            XCTAssertEqual(anchors(), [SpaceAnchor(kind: .folder(path: notes), name: "notes", isDefault: true)])
            XCTAssertEqual(general.model.rows.map(\.anchor.name), ["notes"])

            // Add Folder… anchors the folder itself, even inside a repository.
            let docs = harness.repo + "/docs"
            try FileManager.default.createDirectory(atPath: docs, withIntermediateDirectories: true)
            harness.chosenFolders = [docs]
            general.addFolderButton.performClick(nil)
            harness.waitUntil("the folder anchored") { anchors().count == 2 }
            XCTAssertEqual(anchors().last, SpaceAnchor(kind: .folder(path: docs), name: "docs"))
            XCTAssertEqual(general.model.rows.map(\.anchor.name), ["notes", "docs"])
            // The default space has no repositories: left empty, it offers
            // New… alone.
            shell.selectProfile(WorkspaceProfile.defaultID)
            XCTAssertNil(shell.activeWorkspace)
            XCTAssertFalse(emptyView.isHidden)
            XCTAssertTrue(emptyView.addRepositoryButton.isHidden)
        }
    }

    /// ⌥⌘N, pressed without ever opening the Space menu (from an empty
    /// space, from a terminal), goes to the space at that place in the
    /// picker, a space created meanwhile included; past the last space it
    /// does nothing.
    func testSpaceChordsSelectSpacesByPlace() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            try harness.withApp {
                shell.createSpace(NewSpacePanel.Draft(name: "Second", colorHex: WorkspaceProfile.palette[1].hex, anchors: []))
                harness.waitUntil("the new space on screen") {
                    shell.profiles.first { $0.id == shell.activeProfileID }?.name == "Second"
                }
                let second = shell.activeProfileID
                shell.updateSidebar()

                harness.press("1", keyCode: 0x12, [.command, .option])
                XCTAssertEqual(shell.activeProfileID, WorkspaceProfile.defaultID)
                harness.press("2", keyCode: 0x13, [.command, .option])
                XCTAssertEqual(shell.activeProfileID, second)
                harness.press("3", keyCode: 0x14, [.command, .option])
                XCTAssertEqual(shell.activeProfileID, second)
            }
        }
    }

    // MARK: - Panels

    func testGettingStartedCardButtons() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.sideEffects.installedAgents = { _ in AgentCLIAvailability() }
            shell.showOnboardingChecklist()
            // Laid out once the sidebar is open at full width. Its width
            // animates, and an animation never lands while the screen is
            // locked: settle the frames once it has opened.
            harness.waitUntil("the sidebar to open") { shell.sidebar.isExpanded }
            shell.relayout(animated: false)
            harness.waitUntil("the Getting Started card") { shell.sidebar.onboardingCardView?.superview != nil }
            let card = try XCTUnwrap(shell.sidebar.onboardingCardView)
            @MainActor func button(_ label: String) throws -> OnboardingChecklistButton {
                try XCTUnwrap(
                    card.subviews.compactMap { $0 as? OnboardingChecklistButton }.first { $0.accessibilityLabel() == label },
                    label
                )
            }
            XCTAssertEqual(shell.sidebar.onboardingChecklist?.skills, .missing)

            XCTAssertTrue(try button("Install").accessibilityPerformPress())
            // The card turning green is the confirmation: no alert.
            XCTAssertEqual(harness.alerts, [])
            XCTAssertEqual(shell.sidebar.onboardingChecklist?.skills, .installed)
            XCTAssertTrue(FileManager.default.fileExists(atPath: harness.home + "/.claude/skills/nirux-worktree/SKILL.md"))

            XCTAssertFalse(card.subviews.contains { $0.accessibilityLabel() == "Set Up" }, "no agent to do it")
            shell.sideEffects.installedAgents = { _ in AgentCLIAvailability(claudePath: "/bin/claude") }
            XCTAssertTrue(try button("Check again").accessibilityPerformPress())
            XCTAssertEqual(shell.onboardingState, .pending)
            XCTAssertTrue(try button("Set Up").accessibilityPerformPress())
            XCTAssertEqual(harness.agentLaunches.count, 1)
            XCTAssertEqual(shell.activeWorkspace?.title, "Set Up Nirux")
            XCTAssertTrue(try button("Hide Getting Started").accessibilityPerformPress())
            XCTAssertNotEqual(shell.onboardingState, .pending)
            XCTAssertNil(shell.sidebar.onboardingChecklist)
        }
    }

    func testTerminalFindBar() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let column = try XCTUnwrap(workspace.columns[safe: workspace.focusedIndex])

            // ⌘F, ⌘G and ⇧⌘G from the Edit menu.
            shell.showFind()
            XCTAssertTrue(column.isFindBarOpen)
            let bar = try XCTUnwrap(column.findBar)
            harness.type("flow", into: bar.field)
            XCTAssertEqual(column.terminalSearch?.needle, "flow")
            shell.findNextMatch()
            shell.findPreviousMatch()
            @MainActor func button(_ label: String) throws -> NSButton {
                try XCTUnwrap(bar.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == label }, label)
            }
            try button("Next Match").performClick(nil)
            try button("Previous Match").performClick(nil)
            try button("Close Find Bar").performClick(nil)
            XCTAssertFalse(column.isFindBarOpen)
        }
    }

    func testEditorFilePicker() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            shell.openEditorColumn()
            let editor = try XCTUnwrap(workspace.columns[safe: workspace.focusedIndex]?.editorColumn)
            XCTAssertEqual(editor.workspaceCwd, harness.repo)

            // The panel is shared: shown just before for a larger folder,
            // whose files match the query too, its scan lands last.
            let other = harness.root + "/other"
            try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
            for index in 0..<2_000 { FileManager.default.createFile(atPath: other + "/search-target-\(index).txt", contents: nil) }
            let picker = FilePickerPanel()
            shell.filePickerPanel = picker
            picker.show(relativeTo: harness.window, workspaceCwd: other) { _ in }

            // What Monaco's ⌘P sends over the bridge. The folder is scanned
            // off the main thread: typed meanwhile, a query filters its list.
            editor.onFilePickerRequest?(editor)
            let field = try XCTUnwrap(shell.filePickerPanel?.searchField)
            harness.type("search-target", into: field)
            let table = try XCTUnwrap(field.window?.contentView.flatMap {
                UIFlowHarness.descendant(of: $0, as: NSTableView.self)
            })
            harness.waitUntil("the file list") { table.numberOfRows > 0 }
            // The other folder's scan, done again here, ends after the one
            // started for it: its result is in by now.
            _ = WorkspaceFileScanner.scan(cwd: other)
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            XCTAssertEqual(table.numberOfRows, 1)
            harness.press(.returnKey, in: field.window)
            let target = harness.repo + "/" + UIFlowHarness.searchTarget
            harness.waitUntil("the picked file in the editor") { editor.activePath == target }
            XCTAssertFalse(field.window?.isVisible ?? true, "the picker stayed open")
        }
    }

    /// A request without a current launch ID waits for the user in a sheet
    /// on the main window; Cancel does nothing. The URL goes straight to
    /// the app delegate's handler, never through `open`, which would reach
    /// the installed Nirux. Confirm isn't run: it only arms while Nirux is
    /// the active app, which a test process can't be.
    func testNiruxURLConfirmationSheet() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let app = NiruxApp()
            app.shell = shell
            app.mainWindow = harness.window
            let workspaceCount = shell.workspaces.count
            var components = URLComponents()
            components.scheme = "nirux"
            components.host = "new-workspace"
            components.queryItems = [
                URLQueryItem(name: "cwd", value: harness.repo),
                URLQueryItem(name: "title", value: "from a link")
            ]
            let url = try XCTUnwrap(components.url)

            app.application(NSApp, open: [url])
            harness.waitUntil("the confirmation sheet") { harness.window.attachedSheet != nil }
            let sheet = try XCTUnwrap(harness.window.attachedSheet)
            let cancel = try XCTUnwrap(sheet.contentView.flatMap { UIFlowHarness.button(titled: "Cancel", in: $0) })
            cancel.performClick(nil)
            harness.waitUntil("the sheet to close") { harness.window.attachedSheet == nil }
            XCTAssertTrue(app.urlConfirmations.isIdle)
            XCTAssertEqual(shell.workspaces.count, workspaceCount)
            XCTAssertFalse(shell.workspaces.contains { $0.title == "from a link" })
        }
    }

    /// What the user writes in the sidebar goes into the space's plan as theirs: a to-do at the end of the plan or of a
    /// feature, a step of the line above (theirs under a to-do), a feature; nothing above to nest under is refused; a
    /// check toggles. While the field has the keyboard, the terminal doesn't take the keys.
    func testWhatTheUserWritesGoesIntoThePlan() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let space = shell.activeProfileID
            shell.changeSpaceDefaults(spaceID: space) { $0.dayPlan = true }
            let store = try XCTUnwrap(Plan.Store(spaceID: space))
            typealias Draft = SidebarView.PlanComposer
            let call = try XCTUnwrap(shell.addPlanLine(Draft(kind: .toDo), title: "Call the printer", inSpace: space))
            let quote = try XCTUnwrap(shell.addPlanLine(Draft(kind: .toDo, under: call), title: "Ask for the quote", inSpace: space))
            let sync = try XCTUnwrap(shell.addPlanLine(Draft(kind: .feature), title: "Sync", inSpace: space))
            _ = try XCTUnwrap(shell.addPlanLine(Draft(kind: .toDo, featureID: sync), title: "Read the logs", inSpace: space))
            XCTAssertNil(shell.addPlanLine(Draft(kind: .toDo, under: "gone"), title: "Nowhere", inSpace: space))
            let plan = store.load().plan
            XCTAssertEqual(plan.line(call)?.kind, .todo)
            XCTAssertEqual(plan.line(call)?.origin.by, .user)
            XCTAssertEqual(plan.line(call)?.children.map(\.id), [quote])
            XCTAssertEqual(plan.line(quote)?.isForUser, true, "a to-do's step is the user's")
            XCTAssertEqual(plan.line(sync)?.children.map(\.title), ["Read the logs"])
            XCTAssertEqual(plan.lines.count, 2, "nothing for the line that went")

            shell.checkPlanLine(call, inSpace: space)
            XCTAssertNotNil(store.load().plan.line(call)?.checkedAt)
            shell.checkPlanLine(call, inSpace: space)
            XCTAssertNil(store.load().plan.line(call)?.checkedAt, "a second click unchecks it")

            shell.updateSidebar()
            harness.waitUntil("the sidebar shows the plan") { shell.sidebar.plan != nil }
            if !shell.isSidebarExpanded { harness.runPaletteCommand("Show/Hide Sidebar") }
            harness.waitUntil("the sidebar to expand") { shell.sidebar.isExpanded }
            let sidebar = shell.sidebar
            let field = sidebar.planField
            sidebar.compose(Draft(kind: .feature))
            XCTAssertEqual(sidebar.planComposer?.spaceID, space)
            harness.waitUntil("the field has the keyboard") { harness.window.firstResponder === field.currentEditor() }
            XCTAssertTrue(shell.isOverlayActive, "the terminal leaves the keys to the field")
            @MainActor func type(_ text: String) throws {
                try XCTUnwrap(field.currentEditor() as? NSTextView).insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            }
            @MainActor func press(_ selector: Selector) throws {
                XCTAssertTrue(sidebar.control(field, textView: try XCTUnwrap(field.currentEditor() as? NSTextView), doCommandBy: selector))
            }
            /// What the end of an editing left on the main queue has run.
            @MainActor final class Turn { var passed = false }
            @MainActor func settle() {
                let turn = Turn()
                DispatchQueue.main.async { @MainActor in turn.passed = true }
                harness.waitUntil("the main queue's next turn") { turn.passed }
            }
            try type("Docs")
            try press(#selector(NSResponder.insertNewline(_:)))
            let docs = try XCTUnwrap(store.load().plan.lines.last)
            XCTAssertEqual(docs.title, "Docs")
            XCTAssertEqual(sidebar.planComposer?.featureID, docs.id, "the new feature's first to-do")
            XCTAssertTrue(harness.window.firstResponder === field.currentEditor(), "the field keeps the keyboard")
            XCTAssertEqual(field.placeholderString, "New to-do · Tab: a step", "in the new feature at once")
            try type("Read the docs")
            try press(#selector(NSResponder.insertNewline(_:)))
            try press(#selector(NSResponder.insertTab(_:)))
            XCTAssertEqual(field.placeholderString, "New step · Shift-Tab: a to-do")
            settle()
            let read = try XCTUnwrap(store.load().plan.line(docs.id)?.children.first)
            XCTAssertEqual(sidebar.planComposer?.under, read.id, "a new placeholder restarted the editing: the field stays")
            XCTAssertTrue(harness.window.firstResponder === field.currentEditor())

            let terminal = try XCTUnwrap(shell.activeWorkspace.flatMap { $0.columns[safe: $0.focusedIndex] }?.terminalView)
            try press(#selector(NSResponder.cancelOperation(_:)))
            XCTAssertNil(sidebar.planComposer)
            XCTAssertTrue(harness.window.firstResponder === terminal, "the keyboard goes back to the terminal")
            XCTAssertFalse(shell.isOverlayActive)
        }
    }

    /// A row dropped in another place moves in the plan, and the sidebar shows it at once: a to-do into a feature after
    /// a line, a task with no line into a feature with a line made for it, out of the feature, then out of the plan.
    func testADroppedLineOrTaskMovesInThePlan() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let space = shell.activeProfileID
            shell.changeSpaceDefaults(spaceID: space) { $0.dayPlan = true }
            let store = try XCTUnwrap(Plan.Store(spaceID: space))
            typealias Draft = SidebarView.PlanComposer
            let call = try XCTUnwrap(shell.addPlanLine(Draft(kind: .toDo), title: "Call the printer", inSpace: space))
            let sync = try XCTUnwrap(shell.addPlanLine(Draft(kind: .feature), title: "Sync", inSpace: space))
            let logs = try XCTUnwrap(shell.addPlanLine(Draft(kind: .toDo, featureID: sync), title: "Read the logs", inSpace: space))
            let mail = try XCTUnwrap(shell.addPlanLine(Draft(kind: .toDo, featureID: sync), title: "Answer the mail", inSpace: space))
            shell.movePlanItem(.line(call), to: .under(sync), at: .after(logs), inSpace: space)
            XCTAssertEqual(store.load().plan.line(sync)?.children.map(\.id), [logs, call, mail])
            XCTAssertEqual(shell.sidebar.plan?.line(sync)?.children.map(\.id), [logs, call, mail], "shown at once")

            let task = try XCTUnwrap(shell.workspaces.first)
            shell.movePlanItem(.task(workspaceID: task.id), to: .under(sync), at: .first, inSpace: space)
            let line = try XCTUnwrap(store.load().plan.line(ofWorkspace: task.id))
            XCTAssertEqual(store.load().plan.line(sync)?.children.first?.id, line.id, "a line made for it, first in the feature")
            XCTAssertEqual(line.kind, .session)
            XCTAssertEqual(line.origin.by, .user)
            shell.movePlanItem(.task(workspaceID: task.id), to: .top, at: .first, inSpace: space)
            XCTAssertEqual(store.load().plan.lines.first?.id, line.id, "out of the feature")

            // Dropped among the tasks in no feature, it leaves the plan; with a step, its line goes to the plan's end.
            shell.movePlanItem(.task(workspaceID: task.id), to: .under(sync), at: .first, inSpace: space)
            try store.update { try $0.add(Plan.Line(id: "step", kind: .step, title: "Read the trace", by: .user, at: 1), to: .under(line.id)) }
            XCTAssertTrue(shell.takeTaskOutOfFeature(task.id, inSpace: space))
            XCTAssertEqual(store.load().plan.lines.last?.id, line.id, "out of its feature")
            XCTAssertNotNil(store.load().plan.line("step"), "with its step")
            try store.update { try $0.remove("step", by: .user) }
            shell.movePlanItem(.task(workspaceID: task.id), to: .under(sync), at: .first, inSpace: space)
            try store.update { try $0.add(Plan.Line(id: "next", kind: .session, title: "Ship it", by: .user, at: 1, after: line.id), to: .under(sync)) }
            XCTAssertTrue(shell.takeTaskOutOfFeature(task.id, inSpace: space))
            XCTAssertEqual(store.load().plan.lines.last?.id, line.id, "a line waits for it")
            try store.update { try $0.remove("next", by: .user) }
            XCTAssertTrue(shell.takeTaskOutOfFeature(task.id, inSpace: space))
            XCTAssertNil(store.load().plan.line(ofWorkspace: task.id))
            XCTAssertNil(shell.sidebar.plan?.line(ofWorkspace: task.id), "shown at once")
        }
    }

    /// A task in no feature moves to the end of the one picked in Move to…, as the plan stands then. A task started from
    /// the New sheet while a feature's task is on screen goes at the end of that feature; a sub-task, a task started from a
    /// plan line, a sheet opened in another space and the day plan off file none.
    func testANewTaskGoesInTheFeatureOfTheTaskOnScreen() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let space = shell.activeProfileID
            shell.changeSpaceDefaults(spaceID: space) { $0.dayPlan = true }
            let store = try XCTUnwrap(Plan.Store(spaceID: space))
            typealias Draft = SidebarView.PlanComposer
            let sync = try XCTUnwrap(shell.addPlanLine(Draft(kind: .feature), title: "Sync", inSpace: space))
            let logs = try XCTUnwrap(shell.addPlanLine(Draft(kind: .toDo, featureID: sync), title: "Read the logs", inSpace: space))
            let onScreen = shell.workspaces[shell.activeWSIndex]
            shell.updateSidebar()
            XCTAssertNil(shell.sidebar.onScreenFeatureID, "in no feature")
            XCTAssertNil(try XCTUnwrap(shell.showNewPanel()).planFeature, "started from a task in no feature: in none")
            shell.newTaskPanel?.dismiss()

            // A line the sidebar hasn't shown yet: the task still goes last.
            try store.update { try $0.add(Plan.Line(id: "clock", kind: .todo, title: "Check the clock", by: .lead, at: 1), to: .under(sync)) }
            shell.sidebar.featureMenu(moving: onScreen.id).performActionForItem(at: 0)
            let filed = try XCTUnwrap(store.load().plan.line(sync)?.children)
            XCTAssertEqual(filed.map(\.title), ["Read the logs", "Check the clock", onScreen.title])
            XCTAssertEqual(filed.last?.workspaceID, onScreen.id)

            @MainActor func start(_ sheet: NewTaskPanel, _ text: String? = nil) {
                if let text {
                    sheet.descriptionView.string = text
                    sheet.descriptionView.didChangeText()
                }
                sheet.repositoryPopup.selectItem(withTitle: NewTaskPanel.noRepositoryTitle)
                sheet.repositoryPopup.sendAction(sheet.repositoryPopup.action, to: sheet.repositoryPopup.target)
                harness.waitUntil("the sheet can start") { sheet.startButton.isEnabled }
                sheet.startButton.performClick(nil)
            }
            let sheet = try XCTUnwrap(shell.showNewPanel())
            XCTAssertEqual(sheet.planFeature, sync)
            start(sheet, "Draw the sync chart")
            harness.waitUntil("the task goes in the feature") { store.load().plan.line(sync)?.children.count == 4 }
            let line = try XCTUnwrap(store.load().plan.line(sync)?.children.last)
            XCTAssertEqual(line.kind, .session)
            XCTAssertNotEqual(line.workspaceID, onScreen.id)
            let drawn = try XCTUnwrap(shell.workspaces.first { $0.id == line.workspaceID }, "the new task's")
            XCTAssertEqual(line.origin.by, .user)

            let charts = try XCTUnwrap(shell.addPlanLine(Draft(kind: .feature), title: "Charts", inSpace: space))
            shell.movePlanItem(.task(workspaceID: drawn.id), to: .under(charts), at: .first, inSpace: space)
            shell.focusWorkspace(id: onScreen.id)
            shell.updateSidebar()
            let subtask = try XCTUnwrap(shell.showNewSubtaskPanel(under: drawn))
            XCTAssertEqual(subtask.planFeature, charts, "its parent's, not the task on screen's, until it starts as a sub-task")
            subtask.descriptionView.string = "Draw the axes"
            subtask.descriptionView.didChangeText()
            harness.waitUntil("the sub-task sheet can start") { subtask.startButton.isEnabled }
            subtask.startButton.performClick(nil)
            harness.waitUntil("the sub-task opens") { shell.workspaces.contains { $0.parentWorkspaceID == drawn.id } }
            XCTAssertEqual(store.load().plan.line(charts)?.children.count, 1, "a sub-task goes in no feature")

            XCTAssertNil(shell.startTask(fromPlanLine: logs, inSpace: space))
            harness.waitUntil("the New sheet with the to-do") { shell.newTaskPanel?.planLine == logs }
            start(try XCTUnwrap(shell.newTaskPanel))
            harness.waitUntil("the task takes the to-do's place") { store.load().plan.line(logs)?.workspaceID != nil }
            XCTAssertEqual(store.load().plan.line(sync)?.children.count, 3, "started from a line: its place, no other")

            shell.focusWorkspace(id: onScreen.id)
            shell.updateSidebar()
            XCTAssertEqual(shell.sidebar.onScreenFeatureID, sync, "a feature's task on screen")
            let elsewhere = shell.workspaceStore.createProfile(named: "Elsewhere", select: false).id
            let other = try XCTUnwrap(shell.showNewPanel(spaceID: elsewhere))
            XCTAssertNil(other.planFeature, "a sheet opened in another space")
            other.dismiss()

            shell.changeSpaceDefaults(spaceID: space) { $0.dayPlan = false }
            shell.updateSidebar()
            harness.waitUntil("the day plan is off") { shell.sidebar.plan == nil }
            XCTAssertNil(try XCTUnwrap(shell.showNewPanel()).planFeature, "the day plan off")
            shell.newTaskPanel?.dismiss()
        }
    }

    /// A line's right-click menu: Make It a Task… opens the New sheet with its title and open steps, and the task
    /// started there takes the line's place, with its steps; Delete takes a line with nothing under it at once, and
    /// one with lines under it once the user confirms, a task under it keeping its row.
    func testPlanLineMenuItems() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let space = shell.activeProfileID
            shell.changeSpaceDefaults(spaceID: space) { $0.dayPlan = true }
            let store = try XCTUnwrap(Plan.Store(spaceID: space))
            typealias Draft = SidebarView.PlanComposer
            let call = try XCTUnwrap(shell.addPlanLine(Draft(kind: .toDo), title: "Call the printer", inSpace: space))
            _ = try XCTUnwrap(shell.addPlanLine(Draft(kind: .toDo, under: call), title: "Ask for the quote", inSpace: space))
            let number = try XCTUnwrap(shell.addPlanLine(Draft(kind: .toDo, under: call), title: "Find the number", inSpace: space))
            shell.checkPlanLine(number, inSpace: space)
            let plants = try XCTUnwrap(shell.addPlanLine(Draft(kind: .toDo), title: "Water the plants", inSpace: space))
            let sync = try XCTUnwrap(shell.addPlanLine(Draft(kind: .feature), title: "Sync", inSpace: space))
            _ = try XCTUnwrap(shell.addPlanLine(Draft(kind: .toDo, featureID: sync), title: "Read the logs", inSpace: space))
            let kept = try XCTUnwrap(shell.workspaces.first)
            try store.update { try $0.add(Plan.Line(id: "kept", kind: .session, title: kept.title, by: .user, at: 1, workspaceID: kept.id), to: .under(sync)) }
            shell.updateSidebar()
            harness.waitUntil("the sidebar shows the plan") { shell.sidebar.plan?.line("kept") != nil }
            @MainActor func press(_ title: String, on id: String) throws {
                harness.perform([title], in: try XCTUnwrap(shell.sidebar.planLineMenu(id)))
            }

            try press("Make It a Task…", on: call)
            harness.waitUntil("the New sheet with the to-do") { shell.newTaskPanel?.descriptionView.string == "Call the printer\n\n- Ask for the quote" }
            let sheet = try XCTUnwrap(shell.newTaskPanel)
            // The first task asks for its repository: none, a folder of its own.
            sheet.repositoryPopup.selectItem(withTitle: NewTaskPanel.noRepositoryTitle)
            sheet.repositoryPopup.sendAction(sheet.repositoryPopup.action, to: sheet.repositoryPopup.target)
            harness.waitUntil("the sheet can start") { sheet.startButton.isEnabled }
            sheet.startButton.performClick(nil)
            harness.waitUntil("the task takes the to-do's place") { store.load().plan.line(call)?.workspaceID != nil }
            let line = try XCTUnwrap(store.load().plan.line(call))
            XCTAssertEqual(line.kind, .session)
            XCTAssertEqual(line.children.count, 2, "with its steps")
            XCTAssertEqual(line.children.first?.isForUser, false, "the to-do's step is its agent's now")
            XCTAssertEqual(store.load().plan.lines.first?.id, call, "in its place")

            shell.checkPlanLine(plants, inSpace: space)
            XCTAssertEqual(shell.startTask(fromPlanLine: plants, inSpace: space), "“Water the plants” is checked: uncheck it to make it a task.")
            shell.checkPlanLine(plants, inSpace: space)
            let starting = PlannedLine(spaceID: space, id: plants)
            shell.startingPlanLines.insert(starting)
            XCTAssertEqual(shell.startTask(fromPlanLine: plants, inSpace: space), "“Water the plants” is starting already.")
            try press("Delete", on: plants)
            XCTAssertNotNil(store.load().plan.line(plants), "a line being made a task stays")
            XCTAssertEqual(shell.quickSwitch.hint?.text, "A task is being started from “Water the plants”: delete it once the task is open, or the New sheet closed.")
            shell.startingPlanLines.remove(starting)
            try press("Delete", on: plants)
            harness.waitUntil("a line with nothing under it goes at once") { store.load().plan.line(plants) == nil }
            @MainActor func texts(in view: NSView?) -> [String] {
                guard let view else { return [] }
                return ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap { texts(in: $0) }
            }
            try press("Delete", on: sync)
            harness.waitUntil("Delete asks first") { harness.window.attachedSheet != nil }
            harness.window.endSheet(try XCTUnwrap(harness.window.attachedSheet), returnCode: .alertSecondButtonReturn)
            harness.waitUntil("Cancel closes it") { harness.window.attachedSheet == nil }
            XCTAssertNotNil(store.load().plan.line(sync), "cancelled: it stays")
            try press("Delete", on: sync)
            harness.waitUntil("Delete asks again") { harness.window.attachedSheet != nil }
            XCTAssertTrue(texts(in: harness.window.attachedSheet?.contentView).contains("They leave the day plan; the task keeps its row."))
            harness.window.endSheet(try XCTUnwrap(harness.window.attachedSheet), returnCode: .alertFirstButtonReturn)
            harness.waitUntil("the feature goes with its lines") { store.load().plan.line(sync) == nil }
            XCTAssertNil(store.load().plan.line("kept"))
            XCTAssertTrue(shell.workspaces.contains { $0 === kept }, "the task keeps its row")

            // A task that can't take its line says so.
            let paper = try XCTUnwrap(shell.addPlanLine(Draft(kind: .toDo), title: "Order the paper", inSpace: space))
            shell.updateSidebar()
            harness.waitUntil("the sidebar shows the to-do") { shell.sidebar.plan?.line(paper) != nil }
            try press("Make It a Task…", on: paper)
            let paperSheet = try XCTUnwrap(shell.newTaskPanel)
            harness.waitUntil("the sheet can start again") { !paperSheet.isHidden && paperSheet.startButton.isEnabled }
            try store.update { try $0.remove(paper, by: .user) }
            paperSheet.startButton.performClick(nil)
            harness.waitUntil("the task says its line didn't take it") {
                shell.quickSwitch.hint?.text.contains("started, but its line in the day plan didn't take it") == true
            }
        }
    }
}
