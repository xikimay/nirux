import AppKit
import os
import XCTest
@testable import Nirux

/// The ⌘N sheet beyond the happy path `testNewCommand` runs: the keyboard,
/// a branch that exists, a fetch that fails, closing the sheet while the
/// task starts, two repositories, nothing typed, a space without a
/// repository, tasks without one in General and elsewhere, Existing
/// Branch…, and the worktrees agents ask for.
@MainActor
final class NewTaskFlowTests: UIFlowTestCase {
    /// A space anchored to the harness's repository, selected, with its own
    /// workspace in the main checkout (an empty space opens none).
    static func anchoredSpace(_ harness: UIFlowHarness, also others: [SpaceAnchor] = []) throws -> WorkspaceProfile {
        let commonDir = try XCTUnwrap((harness.repo + "/.git").realPath)
        let repository = SpaceAnchor.repository(commonDir: commonDir, topLevel: harness.repo)
        let space = harness.shell.workspaceStore.createProfile(named: "Repo", anchors: [repository] + others, select: false)
        harness.shell.selectProfile(space.id)
        harness.shell.addWorkspace(title: space.name, profileID: space.id)
        return space
    }

    private func openSheet(_ harness: UIFlowHarness, waitingForInfo: Bool = true) throws -> NewTaskPanel {
        harness.runPaletteCommand("New…")
        harness.waitUntil("the sheet") { harness.shell.newTaskPanel?.panel?.isSheet == true }
        let sheet = try XCTUnwrap(harness.shell.newTaskPanel)
        if waitingForInfo { harness.waitUntil("the repository's info") { sheet.info != nil } }
        return sheet
    }

    private func describe(_ text: String, in sheet: NewTaskPanel) {
        sheet.descriptionView.string = text
        sheet.descriptionView.didChangeText()
    }

    private func select(_ title: String, in popup: NSPopUpButton) {
        popup.selectItem(withTitle: title)
        popup.sendAction(popup.action, to: popup.target)
    }

    /// The first task asks for its repository: No Repository, a folder of
    /// its own, as before.
    private func pickNoRepository(in sheet: NewTaskPanel, _ harness: UIFlowHarness) {
        select(NewTaskPanel.noRepositoryTitle, in: sheet.repositoryPopup)
        harness.waitUntil("the space's templates") { sheet.info != nil }
    }

    private func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow?) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window?.windowNumber ?? 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
        ))
    }

    /// A fresh install writes its hooks before its first agent's command,
    /// once, and says what it added; an install from before wrote them at
    /// launch.
    func testAFreshInstallWritesItsHooksAtItsFirstAgentAndSaysWhy() throws {
        try UIFlowHarness.run { harness in
            AgentHookInstaller.installClaudeHooks(
                executablePath: "/Applications/Nirux.app/Contents/MacOS/Nirux", home: URL(fileURLWithPath: harness.home)
            )
            var launchesAtWrite: [Int] = []
            harness.shell.sideEffects.writeAgentHooks = { [weak harness] in
                launchesAtWrite.append(harness?.agentLaunches.count ?? -1)
                return AgentHooksStatus(claude: true, codex: true, installsHooks: true)
            }
            harness.shell.permissionsOnDemand = nil
            harness.shell.addWorkspace(cwd: harness.repo, agent: .claude)
            harness.waitUntil("the first agent") { harness.agentLaunches.count == 1 }
            XCTAssertEqual(launchesAtWrite, [])

            harness.shell.permissionsOnDemand = .fresh
            harness.shell.addWorkspace(cwd: harness.repo, agent: .claude)
            harness.waitUntil("the second agent") { harness.agentLaunches.count == 2 }
            harness.shell.addWorkspace(cwd: harness.repo, agent: .codex)
            harness.waitUntil("the third agent") { harness.agentLaunches.count == 3 }
            XCTAssertEqual(launchesAtWrite, [1], "before its command, once")
            XCTAssertEqual(
                harness.shell.toast?.message,
                "Nirux added its hooks to ~/.codex/config.toml: they tell it when an agent works, finishes or needs you.",
                "Claude Code's were there"
            )
            let asked = PermissionsOnDemand(notificationsWait: true, hooksWait: false)
            XCTAssertEqual(harness.shell.permissionsOnDemand, asked)
            XCTAssertEqual(Persistence.load()?.settings?.permissionsOnDemand, asked)
        }
    }

    func testSwitchingAgentsDiscardsALateModelListAndDefaultStartsWithoutAModel() throws {
        try UIFlowHarness.run { harness in
            var loads: [CheckedContinuation<[AgentModels.Choice], Error>] = []
            var returned: [Int] = []
            harness.shell.sideEffects.listTaskModels = { _, _ in
                let index = loads.count
                defer { returned.append(index) }
                return try await withCheckedThrowingContinuation { loads.append($0) }
            }
            let sheet = try openSheet(harness)
            harness.waitUntil("the first Claude catalog request") { loads.count == 1 }
            select("Codex", in: sheet.agentPopup)
            harness.waitUntil("the Codex request") { loads.count == 2 }
            select("Claude Code", in: sheet.agentPopup)
            harness.waitUntil("the second Claude request") { loads.count == 3 }
            try XCTUnwrap(loads[safe: 2]).resume(returning: [.init(slug: "sonnet", label: "Sonnet")])
            harness.waitUntil("the current models") { sheet.modelPopup.itemTitles == ["Default", "Sonnet"] }
            select("Sonnet", in: sheet.modelPopup)
            try XCTUnwrap(loads[safe: 0]).resume(returning: [.init(slug: "old", label: "Old catalog")])
            try XCTUnwrap(loads[safe: 1]).resume(throwing: AgentModels.Refusal("Codex offline"))
            harness.waitUntil("both earlier requests to return") { returned.count == 3 }
            XCTAssertEqual(sheet.selectedModel, "sonnet")
            XCTAssertEqual(sheet.modelPopup.itemTitles, ["Default", "Sonnet"])
            XCTAssertFalse(sheet.modelPopup.toolTip?.contains("offline") == true)
            select("Default", in: sheet.modelPopup)
            pickNoRepository(in: sheet, harness)
            describe("Use the default", in: sheet)
            sheet.startButton.performClick(nil)
            harness.waitUntil("the agent launch") { !harness.agentLaunches.isEmpty }
            XCTAssertFalse(try XCTUnwrap(harness.agentLaunches.last).contains("--model"))
        }
    }

    func testReturnStartsShiftReturnAddsALineAndEscapeCancels() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            _ = try Self.anchoredSpace(harness)
            let workspaceCount = shell.workspaces.count

            // Escape cancels, creating nothing.
            var sheet = try openSheet(harness)
            var panel = try XCTUnwrap(sheet.panel as? NewTaskSheet)
            describe("Never started", in: sheet)
            XCTAssertTrue(panel.performKeyEquivalent(with: try key("\u{1b}", code: 0x35, in: panel)))
            XCTAssertNil(shell.newTaskPanel)
            XCTAssertNil(harness.window.attachedSheet)
            XCTAssertEqual(shell.workspaces.count, workspaceCount)

            sheet = try openSheet(harness)
            panel = try XCTUnwrap(sheet.panel as? NewTaskSheet)
            describe("First line", in: sheet)
            panel.makeFirstResponder(sheet.descriptionView)
            sheet.descriptionView.setSelectedRange(NSRange(location: sheet.descriptionView.string.count, length: 0))
            // A sheet can't be the key window in a test, where AppKit's
            // default button never answers Return: check the rule that
            // leaves Return, with or without ⇧, to the description.
            let returnKey = try key("\r", code: 0x24, in: panel)
            let shiftReturn = try key("\r", code: 0x24, modifiers: .shift, in: panel)
            XCTAssertTrue(panel.defaultButtonCell === sheet.startButton.cell)
            XCTAssertFalse(panel.performKeyEquivalent(with: shiftReturn))
            XCTAssertFalse(panel.performKeyEquivalent(with: returnKey))
            // An input method composing text gets every key, ⌘Return too.
            sheet.descriptionView.setMarkedText(
                "か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0)
            )
            XCTAssertTrue(sheet.descriptionView.hasMarkedText())
            for composing in [
                try key("\u{1b}", code: 0x35, in: panel), try key("\r", code: 0x24, modifiers: .command, in: panel)
            ] {
                XCTAssertFalse(panel.performKeyEquivalent(with: composing))
            }
            XCTAssertFalse(sheet.isStarting)
            XCTAssertIdentical(shell.newTaskPanel, sheet)
            sheet.descriptionView.unmarkText()
            describe("First line", in: sheet)
            sheet.descriptionView.setSelectedRange(NSRange(location: sheet.descriptionView.string.count, length: 0))

            sheet.descriptionView.keyDown(with: shiftReturn)
            XCTAssertEqual(sheet.descriptionView.string.count, "First line".count + 1)
            XCTAssertEqual(sheet.descriptionView.string.last?.isNewline, true, sheet.descriptionView.string)
            XCTAssertFalse(sheet.isStarting)

            sheet.descriptionView.keyDown(with: returnKey)
            XCTAssertEqual(sheet.descriptionView.string.count, "First line".count + 1, "Return adds no line")
            harness.waitUntil("the task's workspace", timeout: .gitWork) { shell.workspaces.contains { $0.title == "First line" } }
            XCTAssertNil(shell.newTaskPanel)
            XCTAssertTrue(FileManager.default.fileExists(atPath: harness.root + "/repo.feat-first-line/.claude-handover.md"))
        }
    }

    func testGeneratedNamesReachTheBranchHandoverAndWorkspace() throws {
        try UIFlowHarness.run { harness in
            _ = try Self.anchoredSpace(harness)
            let prompt = "Corrige le cache qui reste périmé"
            harness.shell.sideEffects.generateTaskNames = { description, limit in
                XCTAssertEqual(description, prompt)
                XCTAssertEqual(limit, 22)
                return TaskNameSuggestion(title: "Cache expiry", goal: "Refresh stale entries")
            }
            let sheet = try openSheet(harness)
            describe(prompt, in: sheet)
            sheet.startButton.performClick(nil)
            harness.waitUntil("the named workspace", timeout: .gitWork) { harness.shell.activeWorkspace?.title == "Cache expiry" }
            let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
            XCTAssertEqual(workspace.purpose, "Refresh stale entries")
            XCTAssertEqual(GitWorktree.currentBranch(at: workspace.cwd), "fix/cache-expiry")
            let handover = try String(contentsOfFile: workspace.cwd + "/.claude-handover.md", encoding: .utf8)
            XCTAssertTrue(handover.hasPrefix("# Task: Cache expiry"))
            XCTAssertTrue(handover.contains(prompt))
        }
    }

    func testGrokBuildStartsFromTheNewTaskSheet() throws {
        try UIFlowHarness.run { harness in
            let space = try Self.anchoredSpace(harness)
            let grok = GrokStandIn(in: harness.root)
            try grok.install()
            let shell = harness.shell
            shell.changeSpaceDefaults(spaceID: space.id) { $0.environment = grok.environment }
            shell.sideEffects.taskExecutable = ShellSideEffects().taskExecutable
            shell.sideEffects.runAgentLaunch = ShellSideEffects().runAgentLaunch
            let sheet = try openSheet(harness)
            select("Grok Build", in: sheet.agentPopup)
            describe("Check Grok handover", in: sheet)
            sheet.startButton.performClick(nil)
            harness.waitUntil("Grok received the new task prompt", timeout: .gitWork) { (try? grok.arguments())?.count == 2 }
            let arguments = try grok.arguments()
            XCTAssertEqual(arguments.first, "--")
            XCTAssertTrue(arguments.last?.hasPrefix("Read .grok-handover.md") == true)
            let task = try XCTUnwrap(harness.shell.activeWorkspace)
            let handover = try String(contentsOfFile: task.cwd + "/.grok-handover.md", encoding: .utf8)
            XCTAssertTrue(handover.contains("Check Grok handover"))

            shell.openAgent(.grok)
            harness.waitUntil("Open Grok Build launched the CLI with no arguments") { (try? grok.arguments()) == [] }
        }
    }

    func testFolderNamingReadsTheSettingWhenStartIsClicked() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            var sheet = try openSheet(harness)
            pickNoRepository(in: sheet, harness)
            describe("Comparer les deux versions", in: sheet)
            shell.sideEffects.generateTaskNames = { _, _ in
                TaskNameSuggestion(title: "Version comparison", goal: "Compare parser versions")
            }
            sheet.startButton.performClick(nil)
            harness.waitUntil("the named folder") { shell.activeWorkspace?.title == "Version comparison" }
            let task = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertEqual((task.cwd as NSString).lastPathComponent, "Version comparison")
            XCTAssertEqual(task.purpose, "Compare parser versions")

            sheet = try openSheet(harness)
            describe("Compare builds", in: sheet)
            XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.generateTaskNames = false })
            shell.sideEffects.generateTaskNames = { _, _ in
                XCTFail("The setting disables model calls")
                return nil
            }
            sheet.startButton.performClick(nil)
            harness.waitUntil("the deterministic folder") { shell.activeWorkspace?.title == "Compare builds" }
            XCTAssertNil(shell.activeWorkspace?.purpose)
        }
    }

    /// Options opens folded under a line that says what Start makes, with
    /// what was chosen in it, and by itself on a repository that is gone.
    func testOptionsFoldsUnderALineThatSumsItUp() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let gone = SpaceAnchor.folder(harness.root + "/gone")
            _ = try Self.anchoredSpace(harness, also: [gone])
            var sheet = try openSheet(harness)
            let panel = try XCTUnwrap(sheet.panel)
            let from = "from the checkout’s HEAD (main): origin has no default branch"
            XCTAssertEqual(sheet.summaryLabel.stringValue, "repo · Claude Code · new branch " + from)
            XCTAssertFalse(sheet.summaryLabel.isHidden)
            XCTAssertTrue(sheet.agentPopup.isHiddenOrHasHiddenAncestor)
            describe("\n", in: sheet)
            XCTAssertEqual(sheet.summaryLabel.stringValue, "Start opens a shell in \(harness.repo).")
            let folded = panel.frame

            sheet.optionsButton.performClick(nil)
            XCTAssertFalse(sheet.agentPopup.isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(sheet.summaryLabel.isHidden)
            XCTAssertGreaterThan(panel.frame.height, folded.height)
            describe("Fix the labels", in: sheet)
            select(CodingAgent.codex.productName, in: sheet.agentPopup)
            select("High effort", in: sheet.effortPopup)
            pickNoRepository(in: sheet, harness)
            sheet.editBranchButton.performClick(nil)
            harness.type("labels/v2", into: sheet.branchField)
            sheet.optionsButton.performClick(nil)
            XCTAssertEqual(sheet.summaryLabel.stringValue, "Codex · High effort · labels-v2 · new folder in ~/Nirux Tasks, no repository")
            sheet.optionsButton.performClick(nil)
            select("repo", in: sheet.repositoryPopup)
            harness.waitUntil("the repository's info") { sheet.info?.target != nil }
            sheet.editBranchButton.performClick(nil)
            harness.type("fix/stale-labels", into: sheet.branchField)

            sheet.optionsButton.performClick(nil)
            XCTAssertIdentical(panel.firstResponder, sheet.descriptionView, "not in the branch, folded away")
            describe("", in: sheet)
            describe("Fix the labels", in: sheet)
            XCTAssertEqual(sheet.summaryLabel.stringValue, "repo · Codex · High effort · fix/stale-labels " + from)
            sheet.descriptionView.keyDown(with: try key("\r", code: 0x24, in: panel))
            harness.waitUntil("the task's workspace", timeout: .gitWork) { shell.workspaces.contains { $0.title == "Fix the labels" } }
            XCTAssertTrue(FileManager.default.fileExists(atPath: harness.root + "/repo.fix-stale-labels"))

            sheet = try XCTUnwrap(shell.showNewPanel(selectedKey: gone.key))
            harness.waitUntil("the folder's info") { sheet.info != nil }
            XCTAssertTrue(sheet.showsOptions)
            sheet.cancelButton.performClick(nil)
        }
    }

    /// Cancel keeps what the user typed for the space's next sheet, even once
    /// a plan line's took its place. A suggestion's text isn't kept, and
    /// Start forgets it.
    func testACancelledTextComesBackInItsSpace() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let space = try Self.anchoredSpace(harness)
            var sheet = try openSheet(harness)
            sheet.suggestionButtons[0].performClick(nil)
            pickNoRepository(in: sheet, harness)
            sheet.cancelButton.performClick(nil)
            shell.sideEffects.listOpenIssues = { _ in Data(#"[{"number":7,"title":"Login fails on Safari"}]"#.utf8) }
            sheet = try openSheet(harness)
            XCTAssertEqual(sheet.descriptionView.string, "")
            let typed = "Half an idea\nwith its detail"
            describe(typed, in: sheet)
            sheet.cancelButton.performClick(nil)

            shell.selectProfile(WorkspaceProfile.defaultID)
            sheet = try openSheet(harness, waitingForInfo: false)
            XCTAssertEqual(sheet.descriptionView.string, "", "another space's")
            sheet.cancelButton.performClick(nil)

            shell.selectProfile(space.id)
            sheet = try openSheet(harness)
            sheet.prefill("Planned work", planLine: "line", product: nil)
            sheet.cancelButton.performClick(nil)

            sheet = try openSheet(harness)
            XCTAssertEqual(sheet.descriptionView.string, typed)
            XCTAssertEqual(sheet.descriptionView.selectedRange(), NSRange(location: (typed as NSString).length, length: 0))
            harness.waitUntil("the suggestions, for once it is cleared") { sheet.suggestions.count == 2 }
            sheet.startButton.performClick(nil)
            harness.waitUntil("the task's workspace", timeout: .gitWork) { shell.workspaces.contains { $0.title == "Half an idea" } }
            sheet = try openSheet(harness)
            XCTAssertEqual(sheet.descriptionView.string, "")

            // Cleared, it is forgotten, even if a plan line fills that sheet next.
            describe(typed, in: sheet)
            sheet.cancelButton.performClick(nil)
            sheet = try openSheet(harness)
            describe("", in: sheet)
            sheet.prefill("Planned work", planLine: "line", product: nil)
            sheet.cancelButton.performClick(nil)
            sheet = try openSheet(harness)
            XCTAssertEqual(sheet.descriptionView.string, "")
            sheet.cancelButton.performClick(nil)
        }
    }

    func testAnExistingBranchKeepsTheSheetOpenWithTheError() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            _ = try Self.anchoredSpace(harness)
            let workspaceCount = shell.workspaces.count
            let sheet = try openSheet(harness)

            shell.sideEffects.generateTaskNames = { _, _ in
                XCTFail("A hand-edited branch skips the model")
                return nil
            }
            // A branch typed by hand no longer follows the description.
            describe("Flow work", in: sheet)
            XCTAssertEqual(sheet.branch, "feat/flow-work")
            XCTAssertTrue(sheet.branchField.isHidden)
            sheet.editBranchButton.performClick(nil)
            XCTAssertFalse(sheet.branchField.isHidden)
            XCTAssertTrue(sheet.editBranchButton.isHidden)
            harness.type("Feat/Flow", into: sheet.branchField)
            describe("Other work", in: sheet)
            XCTAssertEqual(sheet.branch, "Feat/Flow")

            sheet.startButton.performClick(nil)
            harness.waitUntil("the error", timeout: .gitWork) { !sheet.isStarting }
            XCTAssertIdentical(harness.window.attachedSheet, sheet.panel)
            XCTAssertFalse(sheet.errorLabel.isHidden)
            XCTAssertEqual(sheet.errorLabel.stringValue, "\(harness.worktreeBranch) already exists: choose another branch name")
            XCTAssertEqual(shell.workspaces.count, workspaceCount)
            XCTAssertTrue(harness.agentLaunches.isEmpty)
            XCTAssertTrue(sheet.descriptionView.isEditable)
            XCTAssertTrue(sheet.startButton.isEnabled)
            // Typing goes on in the branch field.
            XCTAssertNotNil(sheet.branchField.currentEditor())

            shell.sideEffects.generateTaskNames = { _, _ in nil }
            // Cleared, it follows the description again; ⌘Return starts.
            harness.type("", into: sheet.branchField)
            XCTAssertEqual(sheet.branch, "feat/other-work")
            XCTAssertEqual(sheet.panel?.performKeyEquivalent(with: try key("\r", code: 0x24, modifiers: .command, in: sheet.panel)), true)
            harness.waitUntil("the task's workspace", timeout: .gitWork) { shell.workspaces.contains { $0.title == "Other work" } }
            XCTAssertNil(shell.newTaskPanel)
            XCTAssertTrue(FileManager.default.fileExists(atPath: harness.root + "/repo.feat-other-work/.claude-handover.md"))

            // Closed meanwhile, it comes back on the branch to rename.
            let closed = try openSheet(harness)
            describe("Again (branch \(harness.worktreeBranch))", in: closed)
            closed.startButton.performClick(nil)
            closed.cancelButton.performClick(nil)
            harness.waitUntil("the error", timeout: .gitWork) { !closed.isStarting }
            XCTAssertTrue(closed.showsOptions)
            closed.cancelButton.performClick(nil)
        }
    }

    func testFetchRetryReusesNamesUntilTheModelInputChanges() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            try UIFlowHarness.git(["remote", "add", "origin", harness.root + "/missing.git"], at: harness.repo)
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: harness.repo)
            _ = try Self.anchoredSpace(harness)
            let calls = OSAllocatedUnfairLock(initialState: [String]())
            let pending = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
            let original = "stale-labels — labels stay stale"
            let draft = "Update metadata"
            let revised = draft + "\nRefresh the index."
            shell.sideEffects.generateTaskNames = { description, _ in
                let firstCall = calls.withLock {
                    $0.append(description)
                    return $0.count == 1
                }
                if firstCall {
                    await withCheckedContinuation { continuation in pending.withLock { $0 = continuation } }
                }
                if description == revised { return TaskNameSuggestion(title: "Index refresh", goal: "Refresh the metadata index") }
                return TaskNameSuggestion(title: "Label refresh", goal: "Update outdated labels")
            }

            @MainActor func failFetch(_ description: String) throws -> NewTaskPanel {
                let sheet = try openSheet(harness)
                describe(description, in: sheet)
                sheet.startButton.performClick(nil)
                harness.waitUntil("the fetch to fail") { sheet.startsWithoutFetch }
                return sheet
            }

            let unchanged = try failFetch(original)
            harness.waitUntil("the outstanding naming call") { pending.withLock { $0 != nil } }
            unchanged.startButton.performClick(nil)
            pending.withLock { $0 }?.resume()
            harness.waitUntil("the task with the explicit short name", timeout: .gitWork) { shell.activeWorkspace?.title == "Label refresh" }
            let first = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertEqual(GitWorktree.currentBranch(at: first.cwd), "feat/stale-labels")
            XCTAssertEqual(first.purpose, "Update outdated labels")
            XCTAssertEqual(calls.withLock { $0 }, [original])

            let edited = try failFetch(draft)
            harness.waitUntil("the first naming call for this sheet") { calls.withLock { $0.contains(draft) } }
            describe(revised, in: edited)
            edited.startButton.performClick(nil)
            harness.waitUntil("the task with the revised description", timeout: .gitWork) { shell.activeWorkspace?.title == "Index refresh" }
            let second = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertEqual(GitWorktree.currentBranch(at: second.cwd), "feat/index-refresh")
            XCTAssertEqual(second.purpose, "Refresh the metadata index")
            XCTAssertEqual(calls.withLock { $0 }, [original, draft, revised])
        }
    }

    /// A fetch that fails stops the first Start: the sheet, closed
    /// meanwhile, comes back to say so, and the next Start goes from
    /// origin's branch as last fetched.
    func testAFailedFetchComesBackToTheClosedSheet() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            try UIFlowHarness.git(["remote", "add", "origin", harness.root + "/gone.git"], at: harness.repo)
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: harness.repo)
            _ = try Self.anchoredSpace(harness)
            let sheet = try openSheet(harness)
            XCTAssertEqual(sheet.info?.target?.remoteBranchName, "origin/main")
            describe("Offline work", in: sheet)
            XCTAssertEqual(sheet.lineLabel.stringValue, "feat/offline-work  ·  from origin/main")

            sheet.startButton.performClick(nil)
            XCTAssertTrue(sheet.isStarting)
            XCTAssertTrue(sheet.lineLabel.stringValue.hasPrefix("Fetching origin/main, then creating the worktree…"))
            XCTAssertEqual(sheet.cancelButton.title, "Close")
            sheet.cancelButton.performClick(nil)
            XCTAssertTrue(sheet.isHidden)
            XCTAssertNil(harness.window.attachedSheet)
            XCTAssertIdentical(shell.newTaskPanel, sheet)
            let meanwhile = try XCTUnwrap(shell.showNewPanel())
            describe("Next idea", in: meanwhile)
            meanwhile.cancelButton.performClick(nil)

            harness.waitUntil("the fetch to fail") { !sheet.isStarting }
            XCTAssertFalse(sheet.isHidden)
            XCTAssertIdentical(harness.window.attachedSheet, sheet.panel)
            XCTAssertTrue(sheet.errorLabel.stringValue.hasPrefix("Couldn’t fetch origin/main: fatal:"), sheet.errorLabel.stringValue)
            XCTAssertTrue(sheet.errorLabel.stringValue.hasSuffix("Start again to start from origin/main as last fetched."))
            XCTAssertFalse(FileManager.default.fileExists(atPath: harness.root + "/repo.feat-offline-work"))
            XCTAssertEqual(sheet.lineLabel.stringValue, "feat/offline-work  ·  from origin/main as last fetched")
            // Back while the user typed elsewhere: no field takes the keys,
            // and Return waits for an edit here before it starts the task.
            XCTAssertNil(sheet.branchField.currentEditor())
            XCTAssertIdentical(sheet.panel?.firstResponder, sheet.panel)
            XCTAssertEqual(sheet.startButton.keyEquivalent, "")
            XCTAssertEqual(sheet.cancelButton.keyEquivalent, "", "a stray Escape doesn't throw the error away")
            describe("Offline work", in: sheet)
            XCTAssertEqual(sheet.startButton.keyEquivalent, "\r")
            XCTAssertEqual(sheet.cancelButton.keyEquivalent, "\u{1b}")

            sheet.startButton.performClick(nil)
            harness.waitUntil("the task's workspace", timeout: .gitWork) { shell.workspaces.contains { $0.title == "Offline work" } }
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let handover = try String(contentsOfFile: workspace.cwd + "/.claude-handover.md", encoding: .utf8)
            XCTAssertTrue(handover.contains("created from origin/main as last fetched: Nirux couldn’t fetch it"), handover)
            XCTAssertEqual(Array(shell.newTaskDrafts.values), [["Next idea"]], "the text of the sheet opened meanwhile")

            // A sub-task's sheet unchecked holds a task of its own: kept beside it.
            shell.showNewSubtaskPanel(under: workspace)
            let own = try XCTUnwrap(shell.newTaskPanel)
            own.subtaskCheckbox.performClick(nil)
            describe("On its own", in: own)
            own.cancelButton.performClick(nil)
            XCTAssertEqual(Array(shell.newTaskDrafts.values), [["Next idea", "On its own"]])
        }
    }

    /// Two anchors: the popup picks one, the default first. A folder of the
    /// repository: its tasks open there. A folder outside git holds its
    /// tasks' folders.
    func testATaskInAFolderOfTheRepositoryWithCodex() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.sideEffects.listTaskModels = { agent, _ in
                agent == .codex ? [.init(slug: "codex-fast", label: "Fast")] : []
            }
            let notes = harness.root + "/notes"
            try FileManager.default.createDirectory(atPath: notes, withIntermediateDirectories: true)
            let docs = try XCTUnwrap((harness.repo + "/docs").realPath)
            let space = try Self.anchoredSpace(harness, also: [.folder(docs), .folder(notes)])
            _ = try XCTUnwrap(SpaceDefaultsStore(spaceID: space.id)).save(SpaceDefaults(codexLaunchMode: .bypass)).get()
            let sheet = try openSheet(harness)
            XCTAssertFalse(sheet.repositoryPopup.isHidden)
            XCTAssertEqual(sheet.repositoryPopup.itemTitles, ["repo", "docs", "notes", "", "No Repository", "", "Choose Repository…", "Clone from GitHub…", "New Project…"])
            XCTAssertEqual(sheet.repositoryPopup.titleOfSelectedItem, "repo")
            XCTAssertEqual(sheet.info?.target?.repository, harness.repo)
            describe("Why is the cache cold?", in: sheet)
            select("Investigation (no code)", in: sheet.templatePopup)

            // A folder in no repository: its task gets a folder in it.
            select("notes", in: sheet.repositoryPopup)
            harness.waitUntil("the notes folder's info") { sheet.info != nil }
            XCTAssertNil(sheet.info?.target)
            XCTAssertEqual(sheet.destination, .folder(parent: notes))
            XCTAssertTrue(sheet.startButton.isEnabled)
            XCTAssertEqual(sheet.branch, "Why is the cache cold?")
            XCTAssertEqual(sheet.lineLabel.stringValue, "Why is the cache cold?  ·  new folder in \(notes), no repository")
            XCTAssertTrue(sheet.existingBranchButton.isHidden, "no branches there")

            select("docs", in: sheet.repositoryPopup)
            harness.waitUntil("the docs folder's info") { sheet.info != nil }
            XCTAssertEqual(sheet.info?.target?.repository, harness.repo)
            XCTAssertEqual(sheet.info?.target?.subdirectory, "docs")
            XCTAssertTrue(sheet.startButton.isEnabled)
            XCTAssertFalse(sheet.existingBranchButton.isHidden)
            // The space's templates, whatever the repository: the one
            // picked stays.
            XCTAssertEqual(sheet.templatePopup.titleOfSelectedItem, "Investigation (no code)")

            select("Codex", in: sheet.agentPopup)
            harness.waitUntil("the Codex models") { sheet.modelPopup.itemTitles == ["Default", "Fast"] }
            XCTAssertEqual(sheet.modelPopup.titleOfSelectedItem, "Default")
            select("Fast", in: sheet.modelPopup)
            XCTAssertEqual(sheet.effortPopup.itemTitles, ["Default effort", "Low effort", "Medium effort", "High effort", "Extra high effort", "Max effort"])
            select("Low effort", in: sheet.effortPopup)
            XCTAssertEqual(sheet.branch, "feat/why-cache-cold")
            // Closed while it starts: the workspace still opens.
            sheet.startButton.performClick(nil)
            sheet.cancelButton.performClick(nil)
            XCTAssertNil(harness.window.attachedSheet)
            harness.waitUntil("the task's workspace", timeout: .gitWork) { shell.workspaces.contains { $0.title == "Why is the cache cold?" } }
            XCTAssertNil(shell.newTaskPanel)

            let workspace = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertEqual(workspace.title, "Why is the cache cold?")
            XCTAssertEqual(workspace.profileID, space.id)
            let worktree = harness.root + "/repo.feat-why-cache-cold"
            XCTAssertEqual(workspace.cwd.comparablePath, (worktree + "/docs").comparablePath)
            // Where the agent starts, which its prompt names it from.
            let handover = try String(contentsOfFile: worktree + "/docs/.codex-handover.md", encoding: .utf8)
            XCTAssertTrue(handover.contains("(template “Investigation (no code)”)"), handover)
            XCTAssertTrue(handover.contains("The space works in `docs` of this repository."), handover)
            for misplaced in ["/.codex-handover.md", "/.claude-handover.md", "/docs/.claude-handover.md"] {
                XCTAssertFalse(FileManager.default.fileExists(atPath: worktree + misplaced), misplaced)
            }
            XCTAssertEqual(try UIFlowHarness.git(["status", "--porcelain"], at: worktree), "")
            let launch = try XCTUnwrap(harness.agentLaunches.last)
            XCTAssertTrue(launch.hasPrefix("command codex --dangerously-bypass-approvals-and-sandbox "), launch)
            XCTAssertTrue(launch.contains("--model 'codex-fast' -c model_reasoning_effort=low"), launch)
            XCTAssertTrue(launch.contains("Read .codex-handover.md for full context"), launch)
        }
    }

    /// Return with nothing typed: a shell in the selected repository's main
    /// checkout, or the home folder without one, named after its folder.
    /// Never "ws N", and no agent.
    func testNothingTypedOpensAShell() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            var sheet = try openSheet(harness, waitingForInfo: false)
            XCTAssertEqual(sheet.headingLabel.stringValue, "New in \(WorkspaceProfile.defaultProfile.name)")
            XCTAssertEqual(sheet.repositoryPopup.titleOfSelectedItem, "Choose Repository…", "the first task asks for one")
            XCTAssertEqual(sheet.lineLabel.stringValue, "Start opens a shell in ~.")
            XCTAssertTrue(sheet.startButton.isEnabled)
            sheet.startButton.performClick(nil)
            XCTAssertNil(shell.newTaskPanel)
            let home = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertEqual(home.cwd, harness.home)
            XCTAssertEqual(home.title, "~")
            XCTAssertEqual(home.profileID, WorkspaceProfile.defaultID)

            let space = try Self.anchoredSpace(harness)
            sheet = try openSheet(harness)
            XCTAssertEqual(sheet.lineLabel.stringValue, "Start opens a shell in \(harness.repo).")
            describe("   \n ", in: sheet)
            sheet.startButton.performClick(nil)
            let plain = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertEqual(plain.cwd, harness.repo)
            XCTAssertEqual(plain.profileID, space.id)
            XCTAssertEqual(plain.title, "repo")
            XCTAssertTrue(harness.agentLaunches.isEmpty)
            XCTAssertFalse(shell.workspaces.contains { $0.title.hasPrefix("ws ") })
        }
    }

    /// A space without a repository offers the focused terminal's, and
    /// "Add Repository…" picks one over the sheet; either way the task can
    /// start once it is added.
    func testASpaceWithoutARepositoryOffersToAddOne() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let space = shell.workspaceStore.createProfile(named: "Empty", select: false)
            shell.addWorkspace(title: "in repo", cwd: harness.worktree, profileID: space.id)
            shell.selectProfile(space.id)
            let sheet = try openSheet(harness)
            XCTAssertNil(sheet.info?.target)
            XCTAssertFalse(sheet.repositoryPopup.isHidden)
            harness.waitUntil("the suggestion") { sheet.suggestion != nil }
            XCTAssertEqual(sheet.repositoryPopup.itemTitles, ["No Repository", "", "Add “repo”", "Add Repository…"])
            XCTAssertEqual(sheet.lineLabel.stringValue, "Start opens a shell in ~.")
            // Without a repository, the task gets a folder of its own.
            describe("Wire the cache", in: sheet)
            XCTAssertEqual(sheet.lineLabel.stringValue, "Wire the cache  ·  new folder in ~/Nirux Tasks, no repository")
            XCTAssertTrue(sheet.startButton.isEnabled)

            // "Add Repository…" picks the folder over the sheet: the window
            // has one already. Cancelled, nothing changes.
            var pickedOver: NSWindow?
            shell.sideEffects.chooseFolder = { _, window, completion in
                pickedOver = window
                completion(nil)
            }
            select("Add Repository…", in: sheet.repositoryPopup)
            XCTAssertIdentical(pickedOver, sheet.panel)
            XCTAssertEqual(sheet.repositoryPopup.titleOfSelectedItem, "No Repository")

            select("Add “repo”", in: sheet.repositoryPopup)
            harness.waitUntil("the repository to join the space") { !sheet.repositories.isEmpty }
            XCTAssertEqual(shell.profiles.first { $0.id == space.id }?.anchors.map(\.name), ["repo"])
            XCTAssertEqual(sheet.repositoryPopup.itemTitles, ["repo", "", "No Repository", "", "Choose Repository…", "Clone from GitHub…", "New Project…"], "the one added, selected")
            XCTAssertEqual(sheet.repositoryPopup.titleOfSelectedItem, "repo")
            harness.waitUntil("the repository's info") { sheet.info?.target != nil }
            XCTAssertEqual(sheet.info?.target?.repository, harness.repo)
            XCTAssertEqual(sheet.branch, "feat/wire-cache", "the branch, now")
            XCTAssertTrue(sheet.startButton.isEnabled)
            sheet.startButton.performClick(nil)
            harness.waitUntil("the task's workspace", timeout: .gitWork) { shell.workspaces.contains { $0.title == "Wire the cache" } }
            XCTAssertEqual(shell.activeWorkspace?.profileID, space.id)
        }
    }

    /// The first task asks for its repository instead of starting in
    /// ~/Nirux Tasks. The one picked gets a space of its own, named after
    /// it, without a step: the task opens there, and ⌘N there selects it
    /// again. Nothing picked, or a folder outside git, keeps asking.
    func testTheFirstTaskAsksForItsRepositoryAndItsSpaceIsBornFromIt() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            // A folder a task made before: not the first task.
            let old = harness.home + "/Nirux Tasks/Old notes"
            try FileManager.default.createDirectory(atPath: old, withIntermediateDirectories: true)
            var sheet = try openSheet(harness)
            XCTAssertEqual(sheet.repositoryPopup.titleOfSelectedItem, "No Repository")
            XCTAssertFalse(sheet.showsOptions)
            sheet.cancelButton.performClick(nil)
            try FileManager.default.removeItem(atPath: old)

            sheet = try openSheet(harness)
            XCTAssertTrue(sheet.showsOptions, "it asks there")
            XCTAssertEqual(sheet.repositoryPopup.itemTitles, ["No Repository", "", "Choose Repository…", "Clone from GitHub…", "New Project…"])
            XCTAssertEqual(sheet.repositoryPopup.titleOfSelectedItem, "Choose Repository…")
            describe("Fix the checkout rounding", in: sheet)
            XCTAssertNil(sheet.destination)
            XCTAssertEqual(sheet.lineLabel.stringValue, NewTaskPanel.asksText)
            XCTAssertFalse(sheet.startButton.isEnabled)

            var picks: [String?] = [nil, harness.home, harness.repo]
            var pickedOver: NSWindow?
            shell.sideEffects.chooseFolder = { _, window, completion in
                pickedOver = window
                completion(picks.removeFirst())
            }
            select("Choose Repository…", in: sheet.repositoryPopup)
            XCTAssertIdentical(pickedOver, sheet.panel, "over the sheet")
            XCTAssertEqual(sheet.repositoryPopup.titleOfSelectedItem, "Choose Repository…", "cancelled: it still asks")
            select("Choose Repository…", in: sheet.repositoryPopup)
            harness.waitUntil("the refusal") { !sheet.errorLabel.isHidden }
            XCTAssertEqual(sheet.errorLabel.stringValue, "“home” isn’t in a git repository: pick a repository, or No Repository.")
            XCTAssertFalse(sheet.startButton.isEnabled)

            select("Choose Repository…", in: sheet.repositoryPopup)
            harness.waitUntil("the repository picked") { sheet.selectedRepository != nil }
            XCTAssertEqual(sheet.repositoryPopup.itemTitles, ["repo", "", "No Repository", "", "Choose Repository…", "Clone from GitHub…", "New Project…"])
            XCTAssertEqual(sheet.repositoryPopup.titleOfSelectedItem, "repo")
            XCTAssertEqual(sheet.headingLabel.stringValue, "New in repo")
            XCTAssertTrue(sheet.spacePopup.isHidden, "the first repository: no space to choose")
            harness.waitUntil("the repository's info") { sheet.info?.target != nil }
            XCTAssertEqual(shell.profiles.count, 1, "nothing made before Start")
            sheet.startButton.performClick(nil)
            harness.waitUntil("the task's workspace", timeout: .gitWork) { shell.workspaces.contains { $0.title == "Fix the checkout rounding" } }

            let space = try XCTUnwrap(shell.profiles.first { $0.id != WorkspaceProfile.defaultID })
            XCTAssertEqual(space.name, "repo")
            XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: space.id).team, false, "born without its team")
            XCTAssertEqual(space.anchors.compactMap(\.folder).map(\.comparablePath), [harness.repo.comparablePath])
            let task = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertEqual(task.title, "Fix the checkout rounding")
            XCTAssertEqual(task.profileID, space.id)
            XCTAssertEqual(shell.activeProfileID, space.id)
            XCTAssertTrue(task.cwd.comparablePath.hasPrefix((harness.root + "/repo.").comparablePath), task.cwd)

            sheet = try openSheet(harness)
            XCTAssertEqual(sheet.headingLabel.stringValue, "New in repo")
            XCTAssertEqual(sheet.repositoryPopup.titleOfSelectedItem, "repo", "the sheet remembers the repository")
            sheet.cancelButton.performClick(nil)
        }
    }

    /// The empty description offers "Explain this project", then the
    /// repository's open issues and TODOs. Explain starts its agent
    /// read-only; a word more makes it a task like any other.
    func testTheEmptyDescriptionSuggestsTasks() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            _ = try Self.anchoredSpace(harness)
            try """
            let hint = '// TODO: Not a task'
            let help = "Say // TODO: Not this either"
            let total = 0 // TODO: Handle empty carts

            """.write(toFile: harness.repo + "/Cart.swift", atomically: true, encoding: .utf8)
            try UIFlowHarness.git(["add", "Cart.swift"], at: harness.repo)
            shell.sideEffects.listOpenIssues = { _ in Data(#"[{"number":7,"title":"Login fails on Safari"}]"#.utf8) }
            let sheet = try openSheet(harness)
            harness.waitUntil("the repository's suggestions") { sheet.suggestions.count == 3 }
            XCTAssertEqual(sheet.suggestionButtons.map(\.title), ["Explain this project", "#7 Login fails on Safari", "TODO: Handle empty carts"])
            XCTAssertFalse(sheet.suggestionButtons.contains(where: \.isHidden))

            sheet.suggestionButtons[0].performClick(nil)
            XCTAssertEqual(sheet.descriptionView.string, TaskSuggestion.explainProject.description)
            XCTAssertTrue(sheet.suggestionButtons.allSatisfy(\.isHidden), "a description hides them")
            XCTAssertTrue(sheet.lineLabel.stringValue.hasSuffix("plan mode"), sheet.lineLabel.stringValue)
            select(CodingAgent.codex.productName, in: sheet.agentPopup)
            XCTAssertTrue(sheet.lineLabel.stringValue.hasSuffix("read-only sandbox"), sheet.lineLabel.stringValue)
            select(CodingAgent.grok.productName, in: sheet.agentPopup)
            XCTAssertFalse(sheet.lineLabel.stringValue.contains("  ·  plan mode"), "Grok has no read-only mode")
            select(CodingAgent.claude.productName, in: sheet.agentPopup)
            describe(TaskSuggestion.explainProject.description + " Mostly the parser.", in: sheet)
            XCTAssertFalse(sheet.lineLabel.stringValue.contains("plan mode"), "edited, it may change files")
            describe(TaskSuggestion.explainProject.description, in: sheet)
            let launches = harness.agentLaunches.count
            sheet.startButton.performClick(nil)
            harness.waitUntil("the task's agent") { harness.agentLaunches.count > launches }
            XCTAssertTrue(try XCTUnwrap(harness.agentLaunches.last).contains("--permission-mode plan"))
            let explain = try XCTUnwrap(shell.workspaces.first { $0.title == "Explain this project" })
            XCTAssertEqual(NiruxShellView.launch(of: .codex, resume: nil, in: explain), .codex(resume: nil, mode: .readOnly, model: nil), "every launch")
            XCTAssertEqual(NiruxShellView.launch(of: .agy, resume: nil, in: explain), .agy(resume: nil, mode: .plan, model: nil))
        }
    }

    /// From scratch on the first-run screen: a folder picked (a missing one
    /// says why), its first tasks checked, and only Launch starts them, each
    /// as ⌘N's Start would: in the space born from the repository, Explain
    /// in plan mode, Set Up Nirux on no branch. All started, the screen goes.
    func testTheFirstRunScreenLaunchesAProjectsFirstTasks() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            try "let total = 0 // TODO: Handle empty carts\n".write(toFile: harness.repo + "/Cart.swift", atomically: true, encoding: .utf8)
            try UIFlowHarness.git(["add", "Cart.swift"], at: harness.repo)
            shell.sideEffects.listOpenIssues = { _ in Data(#"[{"number":7,"title":"Login fails on Safari"}]"#.utf8) }
            shell.sideEffects.firstRunScan = { _, found in
                found(FirstRunScan(installedAgents: [.claude], conversations: [], repositories: [], runningAgents: 0))
            }
            shell.decideOnboardingChecklist(persisted: nil, hasUnreadableState: false)
            shell.showFirstRunHelloIfDue()
            let hello = try XCTUnwrap(shell.firstRunHello)
            harness.waitUntil("the ways to a project") { hello.defaultButton === hello.tiles[0] }

            harness.chosenFolders = [harness.root + "/gone", harness.repo]
            hello.tiles[0].performClick(nil)
            harness.waitUntil("why not") { !hello.message.isHidden }
            XCTAssertTrue(hello.message.stringValue.hasPrefix("That folder is gone"), hello.message.stringValue)
            hello.tiles[0].performClick(nil)
            XCTAssertTrue(hello.tileList.isHidden, "read at once: no other pick meanwhile")
            harness.waitUntil("its first tasks") { hello.taskRows.count == 4 }
            XCTAssertEqual(hello.taskRows.map(\.suggestion.title), [
                "Explain this project", "#7 Login fails on Safari", "TODO: Handle empty carts", "Set Up Nirux"
            ])
            XCTAssertEqual(hello.launchButton.title, "Launch 4")
            XCTAssertEqual(harness.agentLaunches, [], "nothing starts before Launch")

            hello.taskRows[1].checkbox.performClick(nil)
            hello.launchButton.performClick(nil)
            harness.waitUntil("the three agents", timeout: .gitWork) { harness.agentLaunches.count == 3 }
            harness.waitUntil("the screen gone") { shell.firstRunHello == nil }
            XCTAssertTrue(harness.agentLaunches[0].contains("--permission-mode plan"), "Explain only reads")
            XCTAssertFalse(harness.agentLaunches[1].contains("--permission-mode plan"))
            let space = try XCTUnwrap(shell.profiles.first { $0.name == "repo" }, "a space born from the repository")
            let tasks = shell.workspaces.filter { $0.profileID == space.id }
            XCTAssertEqual(tasks.count, 3)
            XCTAssertEqual(tasks.first?.title, "Explain this project")
            XCTAssertTrue(harness.agentLaunches[2].contains("--agent-tool read_setup"), harness.agentLaunches[2])
            XCTAssertEqual(shell.activeWorkspace?.title, "Set Up Nirux", "the last one started, in front")
            XCTAssertEqual(shell.activeWorkspace?.cwd.comparablePath, harness.repo.comparablePath)
        }
    }

    /// Set Up Nirux alone: the project gets its space first, which its agent
    /// then reads.
    func testTheFirstRunScreenSetsUpNiruxForAProject() throws {
        try setUpNiruxFromTheFirstRunScreen(in: { _ in })
    }

    /// In the project's folder, not its space's default one.
    func testTheFirstRunScreenSetsUpNiruxInTheProjectsFolder() throws {
        try setUpNiruxFromTheFirstRunScreen { harness in
            try FileManager.default.createDirectory(atPath: harness.root + "/other/.git", withIntermediateDirectories: true)
            harness.shell.workspaceStore.createProfile(named: "repo", anchors: [
                SpaceAnchor(kind: .gitRepository(commonDir: harness.root + "/other/.git"), name: "other", isDefault: true),
                SpaceAnchor(kind: .gitRepository(commonDir: harness.repo + "/.git"), name: "repo")
            ], select: false)
        }
    }

    private func setUpNiruxFromTheFirstRunScreen(in makeSpaces: @MainActor (UIFlowHarness) throws -> Void) throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            try makeSpaces(harness)
            let spaces = shell.profiles.map(\.id)
            shell.sideEffects.firstRunScan = { _, found in
                found(FirstRunScan(installedAgents: [.claude], conversations: [], repositories: [], runningAgents: 0))
            }
            shell.decideOnboardingChecklist(persisted: nil, hasUnreadableState: false)
            shell.showFirstRunHelloIfDue()
            let hello = try XCTUnwrap(shell.firstRunHello)
            harness.waitUntil("the ways to a project") { hello.defaultButton === hello.tiles[0] }
            harness.chosenFolders = [harness.repo]
            hello.tiles[0].performClick(nil)
            harness.waitUntil("its first tasks") { !hello.taskRows.isEmpty }
            for row in hello.taskRows where row.suggestion != .setUpNirux { row.checkbox.performClick(nil) }
            XCTAssertEqual(shell.profiles.map(\.id), spaces, "no new space before Launch")

            try FileManager.default.moveItem(atPath: harness.repo, toPath: harness.repo + "-moved")
            hello.launchButton.performClick(nil)
            XCTAssertEqual(hello.message.stringValue, "“repo” is gone.")
            XCTAssertEqual(harness.agentLaunches, [])
            try FileManager.default.moveItem(atPath: harness.repo + "-moved", toPath: harness.repo)
            hello.launchButton.performClick(nil)
            harness.waitUntil("the screen gone") { shell.firstRunHello == nil }
            XCTAssertEqual(harness.agentLaunches.count, 1)
            let named = shell.profiles.filter { $0.name == "repo" }
            XCTAssertEqual(named.map(\.id), [shell.activeProfileID], "the space that has it, else one born from it")
            XCTAssertEqual(shell.workspaces.filter { $0.profileID == shell.activeProfileID }.map(\.title), ["Set Up Nirux"])
            XCTAssertEqual(shell.activeWorkspace?.cwd.comparablePath, harness.repo.comparablePath)
        }
    }

    /// From scratch with nothing on disk: the screen's Clone from GitHub…
    /// and New Project… clone or make the project as ⌘N's sheet does, the
    /// screen saying what it does meanwhile; one that can't be stays there,
    /// with why. A made project's first task starts in the space born from
    /// it.
    func testTheFirstRunScreenClonesOrMakesItsProject() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let environment = [
                "GIT_CONFIG_COUNT": "2", "GIT_CONFIG_KEY_0": "commit.gpgSign", "GIT_CONFIG_VALUE_0": "false",
                "GIT_CONFIG_KEY_1": "core.hooksPath", "GIT_CONFIG_VALUE_1": "/dev/null", "GIT_AUTHOR_NAME": "Test",
                "GIT_AUTHOR_EMAIL": "test@example.com", "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.com"
            ]
            let tools = WorktreeCleanup.Tools(gitPath: "/usr/bin/git", ghPath: nil, environment: environment, timeout: 30)
            shell.worktreeCleanupTools = { tools }
            var typed: [String] = []
            let answer = shell.sideEffects.runModal
            shell.sideEffects.runModal = { alert in
                (alert.accessoryView as? NSTextField)?.stringValue = typed.isEmpty ? "" : typed.removeFirst()
                return answer(alert)
            }
            shell.sideEffects.firstRunScan = { _, found in
                found(FirstRunScan(installedAgents: [.claude], conversations: [], repositories: [], runningAgents: 0))
            }
            shell.decideOnboardingChecklist(persisted: nil, hasUnreadableState: false)
            shell.showFirstRunHelloIfDue()
            let hello = try XCTUnwrap(shell.firstRunHello)
            harness.waitUntil("the ways to a project") { hello.defaultButton === hello.tiles[0] }
            let (clone, newProject) = (hello.tiles[1], hello.tiles[2])

            typed = ["fix the parser"]
            clone.performClick(nil)
            XCTAssertEqual(hello.message.stringValue, "“fix the parser” isn’t a link to a GitHub repository.")
            // A folder of that name that isn't its clone stays as it is.
            try FileManager.default.createDirectory(atPath: harness.home + "/Developer/Gadget", withIntermediateDirectories: true)
            typed = ["acme/Gadget"]
            clone.performClick(nil)
            XCTAssertEqual(hello.subtitle.stringValue, "Cloning acme/Gadget into ~/Developer…")
            harness.waitUntil("why not") { !hello.message.isHidden }
            XCTAssertEqual(hello.message.stringValue, "~/Developer/Gadget already exists and isn’t a clone of acme/Gadget: "
                + "Nirux leaves it as it is. Rename it, or pick it with Open a Folder….", "the screen's own button")
            XCTAssertTrue(hello.defaultButton === hello.tiles[0], "the ways again, the screen up")

            typed = ["Notes"]
            newProject.performClick(nil)
            harness.waitUntil("its first tasks") { hello.taskRows.count == 2 }
            XCTAssertEqual(hello.subtitle.stringValue, "First tasks for Notes")
            XCTAssertEqual(hello.taskRows.map(\.suggestion), [.explainProject, .setUpNirux], "nothing else in an empty project")
            hello.taskRows[1].checkbox.performClick(nil)
            XCTAssertEqual(harness.agentLaunches, [])
            // The model's name gives a branch already there: the first free one.
            shell.sideEffects.generateTaskNames = { _, _ in TaskNameSuggestion(title: "Notes tour", goal: "Explain the notes") }
            let named = NewTask.suggestedBranch(description: TaskSuggestion.explainProject.description, title: "Notes tour", templateName: nil)
            let notes = harness.home + "/Developer/Notes"
            try UIFlowHarness.git(["branch", named], at: notes)
            hello.launchButton.performClick(nil)
            harness.waitUntil("its agent", timeout: .gitWork) { harness.agentLaunches.count == 1 }
            harness.waitUntil("the screen gone") { shell.firstRunHello == nil }
            XCTAssertTrue(harness.agentLaunches[0].contains("--permission-mode plan"), "Explain only reads")
            let space = try XCTUnwrap(shell.profiles.first { $0.name == "Notes" }, "a space born from the project")
            XCTAssertEqual(shell.workspaces.filter { $0.profileID == space.id }.map(\.title), ["Notes tour"])
            XCTAssertTrue(try UIFlowHarness.git(["branch", "--list", named + "-2"], at: notes).contains(named + "-2"))
        }
    }

    /// The screen and the sheet waiting for the same clone: it comes to
    /// both, and goes on while one of them still waits for it.
    func testTheScreenAndTheSheetShareAClone() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            // github.com as git reaches it; a clone holds while `hold` is there.
            let remotes = harness.root + "/remotes", hold = harness.root + "/hold"
            for name in ["Widget", "Gadget"] {
                _ = try UIFlowHarness.git(["clone", "-q", "--bare", harness.repo, "\(remotes)/acme/\(name).git"], at: harness.root)
            }
            let git = harness.root + "/git-stub"
            try """
            #!/bin/sh
            case "$*" in *clone*) while [ -e "\(hold)" ]; do sleep 0.05; done;; esac
            exec /usr/bin/git "$@"
            """.write(toFile: git, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: git)
            let environment = ["GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "url.file://\(remotes)/.insteadOf", "GIT_CONFIG_VALUE_0": "https://github.com/"]
            let tools = WorktreeCleanup.Tools(gitPath: git, ghPath: nil, environment: environment, timeout: 30)
            shell.worktreeCleanupTools = { tools }
            var typed: [String] = []
            let answer = shell.sideEffects.runModal
            shell.sideEffects.runModal = { alert in
                (alert.accessoryView as? NSTextField)?.stringValue = typed.isEmpty ? "" : typed.removeFirst()
                return answer(alert)
            }
            _ = try Self.anchoredSpace(harness)
            shell.sideEffects.firstRunScan = { _, found in
                found(FirstRunScan(installedAgents: [.claude], conversations: [], repositories: [], runningAgents: 0))
            }
            shell.decideOnboardingChecklist(persisted: nil, hasUnreadableState: false)
            shell.showFirstRunHelloIfDue()
            let hello = try XCTUnwrap(shell.firstRunHello)
            harness.waitUntil("the ways to a project") { hello.defaultButton === hello.tiles[0] }
            @MainActor func cloneOnBoth(_ link: String) throws -> NewTaskPanel {
                FileManager.default.createFile(atPath: hold, contents: nil)
                typed = [link]
                shell.pickFirstProject(.gitHub)
                let sheet = try openSheet(harness)
                typed = [link]
                select(NewTaskPanel.cloneProjectTitle, in: sheet.repositoryPopup)
                XCTAssertNotNil(sheet.awaitedProject)
                XCTAssertEqual(sheet.awaitedProject, hello.awaitedProject, "one clone, two waiting")
                return sheet
            }

            let sheet = try cloneOnBoth("acme/Widget")
            try FileManager.default.removeItem(atPath: hold)
            harness.waitUntil("the clone on the screen") { hello.project == "Widget" && hello.awaitedProject == nil }
            harness.waitUntil("the clone in the sheet") { sheet.awaitedProject == nil }
            XCTAssertEqual(sheet.selectedRepository?.name, "Widget", sheet.errorLabel.stringValue)
            sheet.dismiss()

            // The screen gone, the sheet still waits for it.
            let other = try cloneOnBoth("acme/Gadget")
            hello.continueButton.performClick(nil)
            harness.waitUntil("the screen gone") { shell.firstRunHello == nil }
            try FileManager.default.removeItem(atPath: hold)
            harness.waitUntil("the clone in the sheet") { other.awaitedProject == nil }
            XCTAssertEqual(other.selectedRepository?.name, "Gadget", other.errorLabel.stringValue)
        }
    }

    /// From the second repository on, one no space has can join a space
    /// with a repository instead of getting its own; one another space has
    /// takes its task there, General's sheet included.
    func testASecondRepositoryChoosesItsSpace() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            @MainActor func makeRepository(_ name: String) throws -> String {
                let path = harness.root + "/" + name
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
                try UIFlowHarness.git(["init", "-q", "-b", "main"], at: path)
                try UIFlowHarness.git(
                    ["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "--allow-empty", "-m", "init"], at: path
                )
                return path
            }
            let other = try makeRepository("other")
            let third = try makeRepository("third")
            let space = try Self.anchoredSpace(harness)
            var picks = [other, harness.repo, third, harness.repo]
            shell.sideEffects.chooseFolder = { _, _, completion in completion(picks.removeFirst()) }

            var sheet = try openSheet(harness)
            describe("Share the date helpers", in: sheet)
            select("Choose Repository…", in: sheet.repositoryPopup)
            harness.waitUntil("the repository picked") { sheet.selectedRepository?.name == "other" }
            XCTAssertTrue(sheet.showsOptions, "its space is to choose")
            XCTAssertEqual(sheet.repositoryPopup.itemTitles, ["repo", "other", "", "No Repository", "", "Choose Repository…", "Clone from GitHub…", "New Project…"])
            XCTAssertFalse(sheet.spacePopup.isHidden)
            XCTAssertEqual(sheet.spacePopup.itemTitles, ["New Space “other”", "", "Add to “Repo”"])
            XCTAssertEqual(sheet.spacePopup.titleOfSelectedItem, "New Space “other”")
            XCTAssertEqual(sheet.headingLabel.stringValue, "New in other")
            select("Add to “Repo”", in: sheet.spacePopup)
            XCTAssertEqual(sheet.headingLabel.stringValue, "New in Repo")
            select("repo", in: sheet.repositoryPopup)
            XCTAssertTrue(sheet.spacePopup.isHidden, "the space's own")
            select("other", in: sheet.repositoryPopup)
            XCTAssertEqual(sheet.spacePopup.titleOfSelectedItem, "Add to “Repo”", "the choice stays")
            harness.waitUntil("the repository's info") { sheet.info?.target != nil }
            sheet.startButton.performClick(nil)
            harness.waitUntil("the task's workspace", timeout: .gitWork) { shell.workspaces.contains { $0.title == "Share the date helpers" } }
            XCTAssertEqual(shell.activeWorkspace?.profileID, space.id)
            XCTAssertEqual(shell.profiles.count, 2, "no space born")
            XCTAssertEqual(shell.profiles.first { $0.id == space.id }?.anchors.map(\.name), ["repo", "other"])

            // General's sheet: No Repository, as before; a repository
            // another space has takes the task there, with that space's
            // agent until the user picks one.
            shell.changeSpaceDefaults(spaceID: space.id) { $0.agent = .codex }
            shell.selectProfile(WorkspaceProfile.defaultID)
            sheet = try openSheet(harness)
            XCTAssertEqual(sheet.repositoryPopup.titleOfSelectedItem, "No Repository")
            describe("Bump the parser", in: sheet)
            select("Choose Repository…", in: sheet.repositoryPopup)
            harness.waitUntil("the repository picked") { sheet.selectedRepository?.name == "repo" }
            XCTAssertEqual(sheet.headingLabel.stringValue, "New in Repo")
            XCTAssertTrue(sheet.spacePopup.isHidden)
            XCTAssertFalse(sheet.showsOptions, "nothing to choose")
            XCTAssertEqual(sheet.selectedAgent, .codex, "Repo's agent")
            select(NewTaskPanel.noRepositoryTitle, in: sheet.repositoryPopup)
            XCTAssertEqual(sheet.selectedAgent, .claude, "General's")
            select("Claude Code", in: sheet.agentPopup)
            select("repo", in: sheet.repositoryPopup)
            XCTAssertEqual(sheet.selectedAgent, .claude, "the user's choice stays")
            harness.waitUntil("the repository's info") { sheet.info?.target != nil }
            sheet.startButton.performClick(nil)
            harness.waitUntil("the task's workspace", timeout: .gitWork) { shell.workspaces.contains { $0.title == "Bump the parser" } }
            XCTAssertEqual(shell.workspaces.first { $0.title == "Bump the parser" }?.profileID, space.id)
            XCTAssertEqual(shell.profiles.count, 2)

            // A space that took the new repository meanwhile gets its task:
            // none is born.
            shell.selectProfile(WorkspaceProfile.defaultID)
            sheet = try openSheet(harness)
            describe("Tidy the fixtures", in: sheet)
            select("Choose Repository…", in: sheet.repositoryPopup)
            harness.waitUntil("the repository picked") { sheet.selectedRepository?.name == "third" }
            XCTAssertEqual(sheet.spacePopup.titleOfSelectedItem, "New Space “third”")
            harness.waitUntil("the repository's info") { sheet.info?.target != nil }
            let later = shell.workspaceStore.createProfile(
                named: "Later", anchors: [try XCTUnwrap(FolderIdentity.identify(third, timeout: 10)).anchor], select: false
            )
            sheet.startButton.performClick(nil)
            harness.waitUntil("the task's workspace", timeout: .gitWork) { shell.workspaces.contains { $0.title == "Tidy the fixtures" } }
            XCTAssertEqual(shell.workspaces.first { $0.title == "Tidy the fixtures" }?.profileID, later.id)
            XCTAssertEqual(shell.profiles.count, 3)

            // Nothing typed: a shell, in the space the heading names.
            shell.selectProfile(WorkspaceProfile.defaultID)
            sheet = try openSheet(harness)
            select("Choose Repository…", in: sheet.repositoryPopup)
            harness.waitUntil("the repository picked") { sheet.selectedRepository?.name == "repo" }
            sheet.startButton.performClick(nil)
            let plain = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertEqual(plain.cwd, harness.repo)
            XCTAssertEqual(plain.profileID, space.id)
            XCTAssertTrue(Persistence.load()?.settings?.startedTask == true, "even with repositories: a space that loses them doesn't ask")

            // A repository inside a space's folder is that space's, as
            // routing has it: none is born.
            let acme = try makeRepository("clients/acme")
            let clients = shell.workspaceStore.createProfile(
                named: "Clients", anchors: [.folder(try XCTUnwrap((harness.root + "/clients").realPath))], select: false
            )
            picks.append(acme)
            shell.selectProfile(WorkspaceProfile.defaultID)
            sheet = try openSheet(harness)
            describe("Bill the acme hours", in: sheet)
            select("Choose Repository…", in: sheet.repositoryPopup)
            harness.waitUntil("the repository picked") { sheet.selectedRepository?.name == "acme" }
            XCTAssertEqual(sheet.headingLabel.stringValue, "New in Clients")
            XCTAssertTrue(sheet.spacePopup.isHidden)
            harness.waitUntil("the repository's info") { sheet.info?.target != nil }
            sheet.startButton.performClick(nil)
            harness.waitUntil("the task's workspace") { shell.workspaces.contains { $0.title == "Bill the acme hours" } }
            XCTAssertEqual(shell.workspaces.first { $0.title == "Bill the acme hours" }?.profileID, clients.id)
            XCTAssertEqual(shell.profiles.count, 4)
        }
    }

    /// A project in one gesture: "Clone from GitHub…" clones a link into
    /// ~/Developer (gh only for what git can't read: a private repository),
    /// "New Project…" makes a folder with git there, a folder dropped on the
    /// sheet is picked, and never over a folder that exists. Each is a
    /// repository no space has: its space is born at Start.
    func testAProjectInOneGesture() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            // github.com as git and gh reach it: bare clones of the harness's
            // repository, acme/Secret only through gh.
            let remotes = harness.root + "/remotes"
            for name in ["Widget", "Secret"] {
                _ = try UIFlowHarness.git(["clone", "-q", "--bare", harness.repo, "\(remotes)/acme/\(name).git"], at: harness.root)
            }
            _ = try UIFlowHarness.git(["init", "-q", "--bare", "\(remotes)/acme/Empty.git"], at: harness.root)
            let git = harness.root + "/git-stub", gh = harness.root + "/gh-stub"
            try """
            #!/bin/sh
            case "$*" in *clone*Secret*) echo "fatal: could not read Username for 'https://github.com': terminal prompts disabled" >&2; exit 128;; esac
            case "$(pwd):$1" in */Broken:commit) echo "fatal: unable to auto-detect email address (got 'me@mac.(none)')" >&2; exit 128;; esac
            case "$*" in *clone*Slow*) exec sleep 30;; esac
            case "$*" in *clone*Torn*)
                /usr/bin/git clone --quiet "\(remotes)/acme/Widget.git" "$5"; echo "fatal: unable to checkout working tree" >&2; exit 128;;
            esac
            exec /usr/bin/git "$@"
            """.write(toFile: git, atomically: true, encoding: .utf8)
            try """
            #!/bin/sh
            exec /usr/bin/git clone --quiet "\(remotes)/$3.git" "$4"
            """.write(toFile: gh, atomically: true, encoding: .utf8)
            for script in [git, gh] { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script) }
            let environment = [
                "GIT_CONFIG_COUNT": "3", "GIT_CONFIG_KEY_0": "url.file://\(remotes)/.insteadOf", "GIT_CONFIG_VALUE_0": "https://github.com/",
                "GIT_CONFIG_KEY_1": "commit.gpgSign", "GIT_CONFIG_VALUE_1": "false", "GIT_CONFIG_KEY_2": "core.hooksPath",
                "GIT_CONFIG_VALUE_2": "/dev/null", "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.com",
                "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.com"
            ]
            let trash = harness.root + "/Trash"
            @MainActor func useTools(gh: String?) {
                var tools = WorktreeCleanup.Tools(gitPath: git, ghPath: gh, environment: environment, timeout: 30)
                tools.trash = { url in
                    try FileManager.default.createDirectory(atPath: trash, withIntermediateDirectories: true)
                    let target = URL(fileURLWithPath: trash).appendingPathComponent(url.lastPathComponent)
                    try FileManager.default.moveItem(at: url, to: target)
                    return target
                }
                let stubbed = tools
                shell.worktreeCleanupTools = { stubbed }
            }
            useTools(gh: nil)
            var typed: [String] = []
            let answer = shell.sideEffects.runModal
            shell.sideEffects.runModal = { alert in
                (alert.accessoryView as? NSTextField)?.stringValue = typed.isEmpty ? "" : typed.removeFirst()
                return answer(alert)
            }
            @MainActor func clone(_ link: String, in sheet: NewTaskPanel) {
                typed = [link]
                select(NewTaskPanel.cloneProjectTitle, in: sheet.repositoryPopup)
            }
            _ = try Self.anchoredSpace(harness)
            let developer = harness.home + "/Developer"
            var sheet = try openSheet(harness)
            XCTAssertEqual(sheet.repositoryPopup.itemTitles, [
                "repo", "", "No Repository", "", "Choose Repository…", "Clone from GitHub…", "New Project…"
            ])

            // Any page of the repository: cloned, then picked.
            clone("https://github.com/acme/Widget/tree/main", in: sheet)
            XCTAssertEqual(sheet.errorLabel.stringValue, "Cloning acme/Widget into ~/Developer…")
            // Meanwhile typing keeps that line, and Start waits for the clone
            // rather than starting in the repository selected before.
            describe("Add the widget API", in: sheet)
            XCTAssertEqual(sheet.errorLabel.stringValue, "Cloning acme/Widget into ~/Developer…")
            sheet.startButton.performClick(nil)
            XCTAssertEqual(sheet.errorLabel.stringValue,
                           "Still cloning acme/Widget into ~/Developer: start once it’s picked, or pick another repository.")
            XCTAssertFalse(sheet.isStarting)
            harness.waitUntil("the clone picked") { sheet.selectedRepository?.name == "Widget" }
            XCTAssertTrue(sheet.errorLabel.isHidden)
            XCTAssertEqual(sheet.spacePopup.titleOfSelectedItem, "New Space “Widget”")
            XCTAssertEqual(
                try UIFlowHarness.git(["remote", "get-url", "origin"], at: developer + "/Widget"), "https://github.com/acme/Widget.git\n"
            )
            // Cloned already: picked again. A folder of that name that isn't
            // its clone stays as it is.
            select("repo", in: sheet.repositoryPopup)
            clone("acme/Widget", in: sheet)
            harness.waitUntil("the clone picked again") { sheet.selectedRepository?.name == "Widget" }
            // Another repository picked meanwhile stays: the clone says it's ready.
            clone("acme/Widget", in: sheet)
            select("repo", in: sheet.repositoryPopup)
            harness.waitUntil("the clone's toast") { shell.toast?.message == "Widget is ready in ~/Developer" }
            XCTAssertEqual(sheet.selectedRepository?.name, "repo")
            XCTAssertTrue(sheet.errorLabel.isHidden)
            try FileManager.default.createDirectory(atPath: developer + "/Gadget", withIntermediateDirectories: false)
            try "mine".write(toFile: developer + "/Gadget/notes.txt", atomically: true, encoding: .utf8)
            clone("git@github.com:acme/Gadget.git", in: sheet)
            harness.waitUntil("why not") { sheet.errorLabel.stringValue.contains("already exists") }
            XCTAssertEqual(sheet.errorLabel.stringValue, "~/Developer/Gadget already exists and isn’t a clone of acme/Gadget: "
                + "Nirux leaves it as it is. Rename it, or pick it with Choose Repository….")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: developer + "/Gadget"), ["notes.txt"])
            clone("fix the parser", in: sheet)
            XCTAssertEqual(sheet.errorLabel.stringValue, "“fix the parser” isn’t a link to a GitHub repository.")

            // Private: git can't read it. Without gh, the sheet says what it
            // takes; gh clones it.
            clone("acme/Secret", in: sheet)
            harness.waitUntil("why not") { sheet.errorLabel.stringValue.contains("private") }
            XCTAssertEqual(sheet.errorLabel.stringValue, "acme/Secret isn’t on GitHub, or it’s private: "
                + "cloning a private repository needs the GitHub CLI (gh), signed in.")
            XCTAssertFalse(FileManager.default.fileExists(atPath: developer + "/Secret"))
            useTools(gh: gh)
            clone("acme/Secret", in: sheet)
            harness.waitUntil("the private clone picked") { sheet.selectedRepository?.name == "Secret" }

            // A checkout that fails leaves nothing a next try would take for the clone.
            clone("acme/Torn", in: sheet)
            harness.waitUntil("why not") { sheet.errorLabel.stringValue.hasPrefix("Cloning acme/Torn failed") }
            XCTAssertEqual(sheet.errorLabel.stringValue,
                           "Cloning acme/Torn failed: unable to checkout working tree. Its partial folder is in the Trash.")
            XCTAssertFalse(FileManager.default.fileExists(atPath: developer + "/Torn"))
            XCTAssertTrue(FileManager.default.fileExists(atPath: trash + "/Torn/.git"))

            // One project per folder at a time; an empty repository has no
            // commit a task can branch from, the first time as the next.
            let noCommit = "acme/Empty has no commit in ~/Developer/Empty yet, and a task branches from one: "
                + "commit or pull there, then pick it with Choose Repository…."
            clone("acme/Empty", in: sheet)
            typed = ["Empty"]
            select(NewTaskPanel.newProjectTitle, in: sheet.repositoryPopup)
            XCTAssertEqual(sheet.errorLabel.stringValue, "~/Developer/Empty is still being made for acme/Empty: try again once it’s done.")
            harness.waitUntil("the clone's toast") { shell.toast?.message == noCommit }
            clone("acme/Empty", in: sheet)
            harness.waitUntil("why not") { sheet.errorLabel.stringValue == noCommit }
            XCTAssertEqual(sheet.selectedRepository?.name, "Secret")

            // New Project…: a folder with git and a first commit, which a task
            // branches from; its space is born at Start.
            typed = ["Notes App"]
            select(NewTaskPanel.newProjectTitle, in: sheet.repositoryPopup)
            harness.waitUntil("the project picked") { sheet.selectedRepository?.name == "Notes App" }
            XCTAssertEqual(try UIFlowHarness.git(["log", "--format=%s"], at: developer + "/Notes App"), "Initial commit\n")
            describe("Write the first note", in: sheet)
            harness.waitUntil("the repository's info") { sheet.info?.target != nil }
            sheet.startButton.performClick(nil)
            harness.waitUntil("the task's workspace") { shell.workspaces.contains { $0.title == "Write the first note" } }
            let born = try XCTUnwrap(shell.profiles.first { $0.name == "Notes App" })
            XCTAssertEqual(shell.workspaces.first { $0.title == "Write the first note" }?.profileID, born.id)

            // A name taken, or one no folder can bear: nothing is made.
            sheet = try openSheet(harness)
            typed = ["Notes App"]
            select(NewTaskPanel.newProjectTitle, in: sheet.repositoryPopup)
            harness.waitUntil("why not") { sheet.errorLabel.stringValue.contains("already exists") }
            XCTAssertEqual(sheet.errorLabel.stringValue, "~/Developer/Notes App already exists: pick another name, or pick it with Choose Repository….")
            typed = [".hidden"]
            select(NewTaskPanel.newProjectTitle, in: sheet.repositoryPopup)
            XCTAssertEqual(sheet.errorLabel.stringValue, "A project’s name names its folder: not empty, no “/” or “:”, not starting with “.”.")
            // git failing midway: nothing half made is left in the way.
            typed = ["Broken"]
            select(NewTaskPanel.newProjectTitle, in: sheet.repositoryPopup)
            harness.waitUntil("why not") { sheet.errorLabel.stringValue.hasPrefix("git commit failed") }
            XCTAssertEqual(sheet.errorLabel.stringValue, "git commit failed in ~/Developer/Broken, now in the Trash: "
                + "unable to auto-detect email address (got 'me@mac.(none)')")
            XCTAssertFalse(FileManager.default.fileExists(atPath: developer + "/Broken"))
            XCTAssertTrue(FileManager.default.fileExists(atPath: trash + "/Broken/.git"))

            // Dropped on the sheet: one folder, or a GitHub link.
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("NewTaskFlowTests.\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            pasteboard.writeObjects([URL(fileURLWithPath: harness.repo) as NSURL])
            guard case .folder(let dropped)? = NewTaskPanel.project(in: pasteboard) else { return XCTFail("a folder") }
            XCTAssertEqual(dropped.realPath, harness.repo.realPath)
            pasteboard.clearContents()
            pasteboard.writeObjects([URL(fileURLWithPath: harness.repo + "/README.md") as NSURL])
            XCTAssertNil(NewTaskPanel.project(in: pasteboard), "a file")
            pasteboard.clearContents()
            pasteboard.setString("https://github.com/acme/Widget", forType: .string)
            XCTAssertEqual(NewTaskPanel.project(in: pasteboard), .gitHub(try XCTUnwrap(NewProject.GitHubLink("acme/Widget"))))
            pasteboard.clearContents()
            pasteboard.setString("feat/parser", forType: .string)
            XCTAssertNil(NewTaskPanel.project(in: pasteboard), "dropped text needs github.com")
            sheet.drop(.folder(harness.repo))
            harness.waitUntil("the dropped folder picked") { sheet.selectedRepository?.name == "repo" }

            // Closing the sheet stops a clone nothing else waits for, asked twice.
            clone("acme/Slow", in: sheet)
            clone("acme/Slow", in: sheet)
            sheet.cancelButton.performClick(nil)
            harness.waitUntil("the clone stopped") { shell.toast?.message == "Cloning acme/Slow stopped." }
            XCTAssertFalse(FileManager.default.fileExists(atPath: developer + "/Slow"))

            // A project done once the sheet is closed: a toast.
            sheet = try openSheet(harness)
            clone("acme/Widget", in: sheet)
            sheet.cancelButton.performClick(nil)
            // Its own toast: the stopped clone's going away counts a toast too.
            harness.waitUntil("the clone's toast") { shell.toast?.message == "Widget is ready in ~/Developer" }
            XCTAssertNil(shell.newTaskPanel)

            // Outside the sheet: it opens on the project made.
            shell.newTask(in: .named("Sketch"))
            sheet = try XCTUnwrap(shell.newTaskPanel)
            harness.waitUntil("the project picked") { sheet.selectedRepository?.name == "Sketch" }
        }
    }

    /// Use Chrome is Claude Code's: the task's Claude starts with Chrome and
    /// Code Mode off, and so does every Claude the task starts later.
    func testUseChromeStartsEveryClaudeOfTheTaskWithChrome() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let sheet = try openSheet(harness)
            pickNoRepository(in: sheet, harness)
            XCTAssertTrue(sheet.chromeCheckbox.isHidden, "nothing typed opens a shell")
            describe("Upload the next video", in: sheet)
            XCTAssertFalse(sheet.chromeCheckbox.isHidden)
            XCTAssertEqual(sheet.chromeCheckbox.state, .off)
            select("Codex", in: sheet.agentPopup)
            XCTAssertTrue(sheet.chromeCheckbox.isHidden, "Claude Code's")
            select("Claude Code", in: sheet.agentPopup)
            sheet.chromeCheckbox.performClick(nil)
            sheet.startButton.performClick(nil)
            harness.waitUntil("the task's workspace", timeout: .gitWork) { shell.workspaces.contains { $0.title == "Upload the next video" } }

            let task = try XCTUnwrap(shell.activeWorkspace)
            let launch = try XCTUnwrap(harness.agentLaunches.last)
            XCTAssertTrue(launch.hasPrefix("command env CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=0 claude "), launch)
            XCTAssertTrue(launch.contains(" --chrome "), launch)
            shell.openAgent(.claude)
            let second = try XCTUnwrap(harness.agentLaunches.last)
            XCTAssertNotEqual(second, launch)
            XCTAssertTrue(second.hasPrefix("command env CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=0 claude ") && second.contains(" --chrome"), second)
        }
    }

    /// General never has a repository: a task there gets a new folder of
    /// its own in ~/Nirux Tasks, with its handover, never one already there.
    /// It is a task (sub-tasks, its Mission), never a worktree to clean up,
    /// and Claude Code's trust question is said only until the first.
    func testGeneralStartsATaskInAFolderOfItsOwn() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let tasks = harness.home + "/Nirux Tasks"
            var sheet = try openSheet(harness)
            // The first task asks; No Repository keeps General's folder.
            XCTAssertEqual(sheet.repositoryPopup.itemTitles, ["No Repository", "", "Choose Repository…", "Clone from GitHub…", "New Project…"])
            pickNoRepository(in: sheet, harness)
            XCTAssertFalse(sheet.existingBranchButton.isHidden, "the focused terminal's worktrees, as before")
            describe("Compare: two parsers\n\nWhich one is faster on 1 GB?", in: sheet)
            XCTAssertEqual(sheet.destination, .folder(parent: tasks))
            XCTAssertEqual(sheet.lineLabel.stringValue, "Compare- two parsers  ·  new folder in ~/Nirux Tasks, no repository")
            XCTAssertFalse(sheet.trustHint.isHidden)
            XCTAssertTrue(sheet.trustHint.stringValue.contains("run claude once in ~/Nirux Tasks"), sheet.trustHint.stringValue)
            select("Codex", in: sheet.agentPopup)
            XCTAssertTrue(sheet.trustHint.isHidden, "Claude Code's")
            select("Claude Code", in: sheet.agentPopup)
            XCTAssertTrue(sheet.startButton.isEnabled)
            sheet.startButton.performClick(nil)
            harness.waitUntil("the task's workspace", timeout: .gitWork) { shell.workspaces.contains { $0.title == "Compare: two parsers" } }
            XCTAssertNil(shell.newTaskPanel)

            let task = try XCTUnwrap(shell.activeWorkspace)
            let folder = tasks + "/Compare- two parsers"
            XCTAssertEqual(task.title, "Compare: two parsers")
            XCTAssertEqual(task.cwd.comparablePath, folder.comparablePath)
            XCTAssertEqual(task.profileID, WorkspaceProfile.defaultID)
            XCTAssertTrue(task.isFolderTask)
            let handover = try String(contentsOfFile: folder + "/.claude-handover.md", encoding: .utf8)
            XCTAssertTrue(handover.contains("in `\(folder)`, a new folder Nirux made for it: no repository"), handover)
            XCTAssertTrue(handover.contains("Which one is faster on 1 GB?"), handover)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "/.git"))
            let launch = try XCTUnwrap(harness.agentLaunches.last)
            XCTAssertTrue(launch.contains("Read .claude-handover.md for full context"), launch)
            XCTAssertTrue(launch.contains("Compare- two parsers"), "the folder names the session: \(launch)")
            XCTAssertFalse(launch.contains("CODE_MODE") || launch.contains("--chrome"), "Code Mode stays on: \(launch)")
            let index = try XCTUnwrap(shell.workspaces.firstIndex { $0 === task })
            XCTAssertTrue(NiruxShellView.isTask(task))
            XCTAssertTrue(shell.offersSubtask(task))
            XCTAssertNil(shell.worktreeCleanupOffer(workspaceIndex: index))
            XCTAssertTrue(Persistence.load()?.settings?.startedFolderTask == true)
            XCTAssertTrue(Persistence.load()?.settings?.startedTask == true, "the next sheets don't ask")
            // Saved with its folder, whatever folder its terminal is in.
            XCTAssertEqual(task.taskFolder, task.cwd)
            XCTAssertEqual(shell.persistedState().workspaces.first { $0.id == task.id }?.taskFolder, task.taskFolder)

            // The same name again, with Antigravity: a folder of its own.
            // The hint is gone.
            sheet = try openSheet(harness)
            describe("Compare: two parsers", in: sheet)
            XCTAssertTrue(sheet.trustHint.isHidden)
            select("Antigravity", in: sheet.agentPopup)
            // Edit names the folder; what the user types is cleaned.
            sheet.editBranchButton.performClick(nil)
            XCTAssertFalse(sheet.branchField.isHidden)
            XCTAssertEqual(sheet.fromLabel.stringValue, "new folder in ~/Nirux Tasks, no repository")
            sheet.branchField.stringValue = "  "
            sheet.startButton.performClick(nil)
            XCTAssertEqual(sheet.errorLabel.stringValue, "Name the folder.")
            sheet.branchField.stringValue = "Compare- two parsers"
            sheet.startButton.performClick(nil)
            harness.waitUntil("the second task") { shell.workspaces.filter { $0.title == "Compare: two parsers" }.count == 2 }
            XCTAssertEqual(shell.activeWorkspace.map(\.cwd.comparablePath), (folder + " 2").comparablePath)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder + " 2"), [".agy-handover.md"])
            let agyLaunch = try XCTUnwrap(harness.agentLaunches.last)
            XCTAssertTrue(agyLaunch.hasPrefix("command agy --mode auto -i 'Read .agy-handover.md for full context"), agyLaunch)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), [".claude-handover.md"], "the first one untouched")

            let second = try XCTUnwrap(shell.activeWorkspace)
            harness.waitUntil("the second task to start") { !second.isStarting }
            shell.closeWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === second }))
            harness.waitUntil("the second task to close") { !shell.workspaces.contains { $0 === second } }
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder + " 2/.agy-handover.md"), "manual close keeps the task folder")

            // The first task's folder is gone.
            try FileManager.default.removeItem(atPath: folder)
            XCTAssertNil(shell.worktreeCleanupOffer(workspaceIndex: index))
            XCTAssertFalse(shell.worktreeCleanupCandidates().contains { $0.workspaceIDs.contains(task.id) })
            XCTAssertFalse(shell.offersSubtask(task), "no folder to hold a sub-task's")

            // A home that is a git repository (dotfiles): no task starts
            // in it, and nothing is made.
            try FileManager.default.createDirectory(atPath: harness.home + "/.git", withIntermediateDirectories: true)
            sheet = try openSheet(harness)
            describe("Plan the offsite", in: sheet)
            sheet.startButton.performClick(nil)
            harness.waitUntil("the refusal") { !sheet.isStarting }
            XCTAssertTrue(sheet.errorLabel.stringValue.contains("is inside a git repository"), sheet.errorLabel.stringValue)
            XCTAssertTrue(sheet.errorLabel.stringValue.contains("Settings › General"), sheet.errorLabel.stringValue)
            XCTAssertFalse(FileManager.default.fileExists(atPath: tasks + "/Plan the offsite"))
            sheet.cancelButton.performClick(nil)
        }
    }

    /// A repository anchored elsewhere while the sheet is open (Space
    /// Settings, the space menu) isn't the user's choice, even after an
    /// "Add Repository…" from the sheet was cancelled: No Repository stays.
    func testARepositoryAddedElsewhereLeavesNoRepositoryPicked() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let space = shell.workspaceStore.createProfile(named: "Empty", select: false)
            shell.selectProfile(space.id)
            let sheet = try openSheet(harness)
            describe("Wire the cache", in: sheet)
            XCTAssertEqual(sheet.destination, .folder(parent: harness.home + "/Nirux Tasks"))
            shell.sideEffects.chooseFolder = { _, _, completion in completion(nil) }
            select("Add Repository…", in: sheet.repositoryPopup)
            let anchor = try XCTUnwrap(FolderIdentity.identify(harness.repo, timeout: 10)).anchor
            shell.addAnchor(anchor, toSpace: space.id)
            XCTAssertEqual(sheet.repositoryPopup.itemTitles, ["repo", "", "No Repository", "", "Choose Repository…", "Clone from GitHub…", "New Project…"])
            XCTAssertNil(sheet.selectedRepositoryKey)
            XCTAssertEqual(sheet.repositoryPopup.titleOfSelectedItem, "No Repository")
            XCTAssertEqual(sheet.destination, .folder(parent: harness.home + "/Nirux Tasks"))
            sheet.cancelButton.performClick(nil)
        }
    }

    /// A sub-task never starts in another repository than its task's: once
    /// that one left the space, the sheet refuses.
    func testASubtaskWhoseRepositoryLeftTheSpaceDoesntStart() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let notes = harness.root + "/notes"
            try FileManager.default.createDirectory(atPath: notes, withIntermediateDirectories: true)
            let space = try Self.anchoredSpace(harness, also: [.folder(notes)])
            shell.addWorkspace(title: "Parent", cwd: harness.worktree, profileID: space.id)
            let parent = try XCTUnwrap(shell.activeWorkspace)
            shell.showNewSubtaskPanel(under: parent)
            let sheet = try XCTUnwrap(shell.newTaskPanel)
            harness.waitUntil("the repository's info") { sheet.info?.target != nil }
            describe("Child work", in: sheet)
            XCTAssertTrue(sheet.startButton.isEnabled)
            let repository = try XCTUnwrap(sheet.selectedRepositoryKey)
            shell.removeSpaceAnchor(key: repository, fromSpace: space.id)
            shell.refreshNewTaskPanelRepositories()
            XCTAssertNil(sheet.selectedRepositoryKey, "never the space's other folder")
            XCTAssertNil(sheet.destination)
            XCTAssertFalse(sheet.startButton.isEnabled)
            XCTAssertEqual(sheet.lineLabel.stringValue, "The task’s repository is no longer in this space.")
            sheet.cancelButton.performClick(nil)
        }
    }

    /// A space with a repository: No Repository, last in the popup, starts
    /// the task in a folder, in that space, and its sub-tasks get their
    /// folders in its own. The branch typed for a worktree comes back with
    /// the repository.
    func testNoRepositoryInASpaceWithOne() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let space = try Self.anchoredSpace(harness)
            var sheet = try openSheet(harness)
            XCTAssertFalse(sheet.repositoryPopup.isHidden)
            XCTAssertEqual(sheet.repositoryPopup.itemTitles, ["repo", "", "No Repository", "", "Choose Repository…", "Clone from GitHub…", "New Project…"])
            XCTAssertEqual(sheet.repositoryPopup.titleOfSelectedItem, "repo", "the default, as before")
            describe("Draft the release notes", in: sheet)
            sheet.editBranchButton.performClick(nil)
            sheet.branchField.stringValue = "docs/release-notes"
            sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: sheet.branchField))

            select("No Repository", in: sheet.repositoryPopup)
            XCTAssertNil(sheet.selectedRepositoryKey)
            harness.waitUntil("the space's templates") { sheet.info != nil }
            XCTAssertEqual(sheet.branch, "Draft the release notes")
            select("repo", in: sheet.repositoryPopup)
            harness.waitUntil("the repository's info") { sheet.info?.target != nil }
            XCTAssertEqual(sheet.branch, "docs/release-notes", "what the user typed for the branch")
            select("No Repository", in: sheet.repositoryPopup)
            harness.waitUntil("the space's templates") { sheet.info != nil }
            sheet.startButton.performClick(nil)
            harness.waitUntil("the task") { shell.workspaces.contains { $0.title == "Draft the release notes" } }
            let task = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertEqual(task.cwd.comparablePath, (harness.home + "/Nirux Tasks/Draft the release notes").comparablePath)
            XCTAssertEqual(task.profileID, space.id, "the space it was started from")
            XCTAssertTrue(task.isFolderTask)
            XCTAssertFalse(try UIFlowHarness.git(["branch", "--list"], at: harness.repo).contains("release-notes"))

            // A sub-task: in a folder inside the task's.
            shell.showNewSubtaskPanel(under: task)
            sheet = try XCTUnwrap(shell.newTaskPanel)
            harness.waitUntil("the space's templates") { sheet.info != nil }
            XCTAssertEqual(sheet.headingLabel.stringValue, "New Sub-task in Repo")
            XCTAssertTrue(sheet.repositoryPopup.isHidden)
            describe("Collect the merged PRs", in: sheet)
            XCTAssertEqual(sheet.destination, .folder(parent: task.cwd))
            XCTAssertEqual(sheet.lineLabel.stringValue, "Collect the merged PRs  ·  new folder in “Draft the release notes”, no repository")
            sheet.startButton.performClick(nil)
            harness.waitUntil("the sub-task") { shell.workspaces.contains { $0.title == "Collect the merged PRs" } }
            let child = try XCTUnwrap(shell.workspaces.first { $0.title == "Collect the merged PRs" })
            XCTAssertEqual(child.cwd.comparablePath, (task.cwd + "/Collect the merged PRs").comparablePath)
            XCTAssertEqual(child.parentWorkspaceID, task.id)
            XCTAssertTrue(child.isFolderTask)

            // Quit while its terminal was elsewhere: it keeps its folder.
            let folder = try XCTUnwrap(task.taskFolder)
            var state = shell.persistedState()
            let saved = try XCTUnwrap(state.workspaces.firstIndex { $0.id == task.id })
            state.workspaces[saved].cwd = harness.repo
            XCTAssertTrue(Persistence.save(state))
            shell.restoreState()
            let restored = try XCTUnwrap(shell.workspaces.first { $0.id == task.id })
            XCTAssertEqual(restored.taskFolder, folder)
            XCTAssertTrue(shell.offersSubtask(restored))
            shell.showNewSubtaskPanel(under: restored)
            sheet = try XCTUnwrap(shell.newTaskPanel)
            XCTAssertEqual(sheet.destination, .folder(parent: folder))

            // Its agent made it a git repository: no sub-task goes in it.
            try FileManager.default.createDirectory(atPath: folder + "/.git", withIntermediateDirectories: true)
            harness.waitUntil("the space's templates") { sheet.info != nil }
            describe("Ship the notes", in: sheet)
            sheet.startButton.performClick(nil)
            harness.waitUntil("the refusal") { !sheet.isStarting }
            XCTAssertTrue(sheet.errorLabel.stringValue.contains("Uncheck “Sub-task of”"), sheet.errorLabel.stringValue)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "/Ship the notes"))
            sheet.cancelButton.performClick(nil)
        }
    }

    /// The agent of a task without a repository asking whether to trust
    /// its folder, before any hook: its row needs the user, until a key
    /// reaches it. Elsewhere Nirux looks only at agy, which trusts exact
    /// paths: a new worktree asks again.
    func testAnAgentAskingToTrustItsFolderNeedsYou() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let folder = harness.home + "/Nirux Tasks/Trust"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            // printf turns each \r\n into a line break.
            let screen = #"Accessing workspace:\r\n\r\n Quick safety check: Is this a project you created or one you trust?\r\n\r\n"#
                + #" > 1. Yes, I trust this folder\r\n   2. No, exit\r\n"#
            let command = "printf '\(screen)'; exec -a claude /bin/sleep 600"
            shell.addWorkspace(title: "Trust", cwd: folder, profileID: WorkspaceProfile.defaultID, taskFolder: folder)
            let task = try XCTUnwrap(shell.activeWorkspace)
            task.addColumn(command: command, cwd: folder)
            let pty = try XCTUnwrap(task.columns.last?.pty)
            // The same screen in a workspace that isn't such a task.
            let plain = try XCTUnwrap(shell.workspaces.first { $0 !== task && !$0.isFolderTask })
            plain.addColumn(command: command, cwd: harness.repo)
            let elsewhere = try XCTUnwrap(plain.columns.last?.pty)
            // Laid out: their terminals get the surface Nirux reads.
            shell.relayout(animated: false)
            @MainActor func status(of workspace: WorkspaceState) -> String? {
                shell.updateSidebar()
                return shell.sidebar.displayedWorkspaceInfos.first { $0.id == workspace.id }?.rowSummary.status.text
            }
            // What it saw last, when it times out.
            @MainActor func seen() -> String {
                let foreground = pty.foregroundProcess(snapshot: ProcessSnapshot())
                return "status \(status(of: task) ?? "nil"), agent \(foreground?.name ?? "none") started "
                    + "\(foreground?.instance.startedAt ?? 0), now \(Date().timeIntervalSince1970), last key \(pty.lastKeystrokeAt), "
                    + "screen: \(pty.terminalSession.readViewportText()?.suffix(400) ?? "no surface")"
            }
            UIFlowHarness.waitUntil("the trust question on its row (\(seen()))") {
                status(of: task) == "Needs you · Trust this folder?"
            }
            let claude = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot()))
            XCTAssertEqual(pty.agentBlockedWait(now: Date().timeIntervalSince1970, waitThreshold: nil, foreground: claude)?.reason, AgentTrustPrompt.reason)
            // The other one shows the same screen, as long as two reads take.
            harness.waitUntil("the other agent's screen") {
                elsewhere.foregroundProcess(snapshot: harness.shownReading())?.name == "claude"
                    && AgentTrustPrompt.isShown(in: elsewhere.terminalSession.readViewportText() ?? "")
            }
            let readsLater = Date().addingTimeInterval(AgentTrustPrompt.readInterval * 2 + 0.5)
            harness.waitUntil("two reads") { _ = status(of: plain); return Date() > readsLater }
            let other = try XCTUnwrap(elsewhere.foregroundProcess(snapshot: ProcessSnapshot()))
            XCTAssertNil(elsewhere.agentTrustPrompt(foreground: other), "only a task's new folder is watched")
            let agyScreen = #"Do you trust the contents of this project?\r\n > Yes, I trust this folder\r\n   No, exit\r\n"#
            plain.addColumn(command: "printf '\(agyScreen)'; exec -a agy /bin/sleep 600", cwd: harness.repo)
            let agy = try XCTUnwrap(plain.columns.last?.pty)
            shell.relayout(animated: false)
            UIFlowHarness.waitUntil("agy's trust question on its row (\(status(of: plain) ?? "nil"))") {
                status(of: plain) == "Needs you · Trust this folder?"
            }
            agy.sendRaw("1")
            harness.waitUntil("agy answered") { status(of: plain) != "Needs you · Trust this folder?" }
            pty.sendRaw("1")
            harness.waitUntil("answered") { status(of: task) != "Needs you · Trust this folder?" }
            XCTAssertNil(pty.agentTrustPrompt(foreground: claude))
        }
    }

    /// agy says through OSC 7501 why it waits: its row needs the user with
    /// its question, and the column alerts once. The same sequence printed
    /// by a shell is no one's.
    func testAgySaysWhyItWaits() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let question = Data("Which color do you prefer?".utf8).base64EncodedString()
            // Said by agy itself, in front: Nirux takes no other's.
            let script = "sleep 1; printf '\\033]7501;state=blocked:kind=question:app=antigravity:msg=\(question)\\007'; sleep 600"
            workspace.addColumn(command: "exec -a agy /bin/sh -c \"\(script)\"", cwd: harness.repo)
            let column = try XCTUnwrap(workspace.columns.last)
            // Never the system's notification center in a test process.
            var alerts: [AgentAttentionReason?] = []
            column.onAgentAttention = { alerts.append($0) }
            workspace.addColumn(command: "printf '\\033]7501;state=blocked:kind=question:app=antigravity:msg=\(question)\\007'", cwd: harness.repo)
            let printer = try XCTUnwrap(workspace.columns.last)
            var printerAlerts: [AgentAttentionReason?] = []
            printer.onAgentAttention = { printerAlerts.append($0) }
            shell.relayout(animated: false)
            @MainActor func status() -> String? {
                shell.updateSidebar()
                return shell.sidebar.displayedWorkspaceInfos.first { $0.id == workspace.id }?.rowSummary.status.text
            }
            UIFlowHarness.waitUntil("agy's question on its row (\(status() ?? "nil"))") {
                status() == "Needs you · Which color do you prefer?"
            }
            XCTAssertEqual(alerts, [.question("Which color do you prefer?")])
            XCTAssertEqual(printerAlerts, [], "printed before agy spoke, a second ago")
            XCTAssertNil(printer.pty?.agentAttentionReason)
        }
    }

    /// agy waiting on its own background task (a build, CI checks) says
    /// working and goes quiet until the task ends: through ten minutes of
    /// that silence its row says Working, never Needs you, past twenty
    /// minutes it adds how long agy said nothing, and only its turn's end
    /// alerts.
    func testAgyWaitingOnItsBackgroundTaskNeverNeedsTheUser() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let taskEnded = NSTemporaryDirectory() + "agy-task-\(UUID().uuidString)"
            defer { try? FileManager.default.removeItem(atPath: taskEnded) }
            let finished = Data("Finished.".utf8).base64EncodedString()
            // No echo: a key typed in it prints nothing, as agy waiting.
            let script = "stty -echo; sleep 1; printf '\\033]7501;state=working:app=antigravity\\007'; "
                + "while [ ! -e \(taskEnded) ]; do sleep 0.1; done; "
                + "printf '\\033]7501;state=done:app=antigravity:msg=\(finished)\\007'; sleep 600"
            workspace.addColumn(command: "exec -a agy /bin/sh -c \"\(script)\"", cwd: harness.repo)
            let column = try XCTUnwrap(workspace.columns.last)
            let pty = try XCTUnwrap(column.pty)
            let skew = OSAllocatedUnfairLock(initialState: TimeInterval(0))
            pty.clock = { Date().addingTimeInterval(skew.withLock { $0 }) }
            var alerts: [AgentAttentionReason?] = []
            column.onAgentAttention = { alerts.append($0) }
            // The user looks at another column.
            workspace.focusedIndex = 0
            shell.relayout(animated: false)
            @MainActor func status() -> String? {
                shell.updateSidebar()
                return shell.sidebar.displayedWorkspaceInfos.first { $0.id == workspace.id }?.rowSummary.status.text
            }
            UIFlowHarness.waitUntil("agy works (\(status() ?? "nil"))") { status() == "Working" }
            // The user typed in it: silence may then read as a wait.
            pty.sendRaw("x")
            skew.withLock { $0 = 600 }
            XCTAssertEqual(status(), "Working")
            skew.withLock { $0 = 1530 }
            XCTAssertEqual(status(), "Working · no word for 25m")
            XCTAssertEqual(alerts, [])
            FileManager.default.createFile(atPath: taskEnded, contents: nil)
            UIFlowHarness.waitUntil("its turn ended") { pty.agentAttentionReason == .turnFinished }
            XCTAssertEqual(alerts, [.turnFinished])
        }
    }

    /// agy's Stop binds its column to the conversation, which the state file
    /// keeps for the restore; it never drives the column's status.
    func testAgyStartBindsTheConversationARestoreResumes() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            // Two commands: sh would replace itself with a lone one.
            workspace.addColumn(command: "exec -a agy /bin/sh -c 'sleep 600; :'", cwd: harness.repo)
            let column = try XCTUnwrap(workspace.columns.last)
            shell.relayout(animated: false)
            let pty = try XCTUnwrap(column.pty)
            // /bin/sh execs the shell it stands for, its arguments unreadable
            // meanwhile: agy has started once its sleep runs.
            UIFlowHarness.waitUntil("agy in front, running its sleep") {
                let snapshot = harness.shownReading()
                guard let front = pty.foregroundProcess(snapshot: snapshot), front.name == "agy" else { return false }
                return snapshot.tree(of: front.instance.pid).contains { $0.name == "sleep" }
            }
            let agy = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot()))
            let conversation = "92baa9b8-92d8-452f-8577-f4b883d357d1"
            let event = try XCTUnwrap(AgentHookEvent(
                kind: .agy, payload: ["hookEventName": "SessionStart", "conversationId": conversation, "cwd": harness.repo],
                env: ["NIRUX_AGENT_UUID": try XCTUnwrap(column.agentUUID)], now: Date().timeIntervalSince1970,
                emitterProcess: agy.instance
            ))
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            defer { AgentHookCenter.shared.resolver = nil }
            let applied = try XCTUnwrap(AgentHookCenter.shared.dispatch(event))
            XCTAssertNil(pty.hookAgent, "no hook drives agy's status")
            shell.applyAgentHookEvents([applied])
            let saved = try XCTUnwrap(shell.persistedState().workspaces.first { $0.id == workspace.id }?.columns.last)
            XCTAssertEqual(saved.columnType, .agy)
            XCTAssertEqual(saved.agySessionID, conversation)
            XCTAssertEqual(saved.agyLaunchMode, .default)
            shell.saveState()
            shell.restoreState()
            let restored = try XCTUnwrap(shell.workspaces.first { $0.id == workspace.id }?.columns.last)
            XCTAssertEqual(restored.deferredAgent?.launch, .agy(resume: .session(conversation), mode: .default))
        }
    }

    /// Existing Branch… lists the selected repository's worktrees, its main
    /// checkout too, then its branches without one, local then origin's. It
    /// goes back to the worktree the active workspace is in, and makes one
    /// for a branch.
    func testExistingBranchListsTheRepositorysWorktreesThenBranches() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            try UIFlowHarness.git(["branch", "feat/loose"], at: harness.repo)
            try UIFlowHarness.git(["remote", "add", "origin", harness.root + "/origin.git"], at: harness.repo)
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/feat/remote", "HEAD"], at: harness.repo)
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/feat/loose", "HEAD"], at: harness.repo)
            _ = try Self.anchoredSpace(harness)
            let active = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertEqual(active.cwd, harness.repo)
            let workspaceCount = shell.workspaces.count
            @MainActor func openList() throws -> CommandPalette {
                try openSheet(harness).existingBranchButton.performClick(nil)
                XCTAssertNil(shell.newTaskPanel)
                let palette = try XCTUnwrap(shell.commandPalette)
                harness.waitUntil("the list") { palette.isVisible && palette.filteredActions.count == 4 }
                return palette
            }
            var palette = try openList()
            XCTAssertEqual(palette.filteredActions.map(\.title), ["main", harness.worktreeBranch, "feat/loose", "feat/remote"])
            XCTAssertEqual(palette.filteredActions.map(\.subtitle).suffix(2), ["No worktree yet · local branch", "No worktree yet · origin/feat/remote"])
            let main = try XCTUnwrap(palette.filteredActions.first)
            XCTAssertTrue(main.subtitle.hasPrefix("Already open · "), main.subtitle)
            harness.type("main", into: try XCTUnwrap(palette.searchField))
            harness.press(.returnKey, in: palette.panel)
            XCTAssertIdentical(shell.activeWorkspace, active)
            XCTAssertEqual(shell.workspaces.count, workspaceCount)

            palette = try openList()
            harness.type("feat/remote", into: try XCTUnwrap(palette.searchField))
            XCTAssertEqual(palette.filteredActions.first?.title, "feat/remote")
            harness.press(.returnKey, in: palette.panel)
            harness.waitUntil("the branch's worktree", timeout: .gitWork) { shell.workspaces.contains { $0.title == "feat/remote" } }
            let opened = try XCTUnwrap(shell.activeWorkspace)
            XCTAssertEqual(opened.cwd.comparablePath, (harness.root + "/repo.feat-remote").comparablePath)
            XCTAssertEqual(
                try UIFlowHarness.git(["rev-parse", "--abbrev-ref", "feat/remote@{upstream}"], at: harness.repo)
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                "origin/feat/remote"
            )
            XCTAssertTrue(harness.agentLaunches.isEmpty, "a shell, no agent")
        }
    }

    /// `nirux://new-worktree`: a new branch starts from origin's base
    /// branch, fetched, without tracking it; `from=head` from the
    /// requesting checkout's HEAD; a branch that exists opens as it is,
    /// without a fetch; a failed fetch says so and starts from origin's
    /// branch as last fetched; a failing hook says so; a branch that exists
    /// in another case is never taken for a new one.
    func testAnAgentsWorktreeStartsFromOriginFetched() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let origin = harness.root + "/origin.git"
            try UIFlowHarness.git(["init", "-q", "--bare", "-b", "main", origin], at: harness.root)
            try UIFlowHarness.git(["remote", "add", "origin", origin], at: harness.repo)
            try UIFlowHarness.git(["push", "-q", "origin", "main"], at: harness.repo)
            let local = try UIFlowHarness.git(["rev-parse", "HEAD"], at: harness.repo).trimmingCharacters(in: .whitespacesAndNewlines)
            // Origin moves on; this checkout hasn't fetched it.
            let ahead = try UIFlowHarness.git(
                ["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "ahead"],
                at: harness.repo
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            try UIFlowHarness.git(["push", "-q", "origin", "\(ahead):refs/heads/main"], at: harness.repo)
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", local], at: harness.repo)
            try UIFlowHarness.git(["branch", "feat/existing"], at: harness.repo)
            // The requesting checkout is a commit ahead of the main one.
            try UIFlowHarness.git(
                ["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "--allow-empty", "-m", "stacked"],
                at: harness.worktree
            )
            let requester = try UIFlowHarness.git(["rev-parse", "HEAD"], at: harness.worktree)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            @MainActor func openWorktree(_ branch: String, startsFromHead: Bool = false) throws -> WorkspaceState {
                shell.createWorktreeWorkspace(
                    branch: branch, repoRoot: harness.worktree, agent: nil,
                    profileID: WorkspaceProfile.defaultID, startsFromHead: startsFromHead
                )
                harness.waitUntil("\(branch)'s workspace", timeout: .gitWork) { shell.workspaces.contains { $0.title == branch } }
                return try XCTUnwrap(shell.workspaces.first { $0.title == branch })
            }
            @MainActor func head(_ workspace: WorkspaceState) throws -> String {
                try UIFlowHarness.git(["rev-parse", "HEAD"], at: workspace.cwd).trimmingCharacters(in: .whitespacesAndNewlines)
            }

            let fresh = try openWorktree("feat/from-origin")
            XCTAssertEqual(try head(fresh), ahead)
            XCTAssertThrowsError(try UIFlowHarness.git(["rev-parse", "--abbrev-ref", "feat/from-origin@{upstream}"], at: harness.repo))
            XCTAssertEqual(try head(try openWorktree("feat/stacked", startsFromHead: true)), requester)

            try UIFlowHarness.git(["remote", "set-url", "origin", harness.root + "/gone.git"], at: harness.repo)
            XCTAssertEqual(try head(try openWorktree("feat/existing")), local)
            XCTAssertNil(shell.toast, "no fetch for a branch that exists")
            XCTAssertEqual(try head(try openWorktree("feat/offline")), ahead, "origin/main as last fetched")
            XCTAssertEqual(shell.toast?.message.hasPrefix("Couldn’t fetch origin/main: “feat/offline” starts from it as last fetched."), true)

            // A post-checkout hook that fails leaves the worktree: it opens,
            // and git's error shows.
            try UIFlowHarness.git(["remote", "set-url", "origin", origin], at: harness.repo)
            let hooks = harness.root + "/hooks"
            try FileManager.default.createDirectory(atPath: hooks, withIntermediateDirectories: true)
            try "#!/bin/sh\necho hook-refused >&2\nexit 3\n".write(toFile: hooks + "/post-checkout", atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hooks + "/post-checkout")
            try UIFlowHarness.git(["config", "core.hooksPath", hooks], at: harness.repo)
            XCTAssertEqual(try head(try openWorktree("feat/hooked")), ahead)
            @MainActor func texts(in view: NSView) -> [String] {
                ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts(in:))
            }
            harness.waitUntil("git's error") { harness.window.attachedSheet != nil }
            let shown = texts(in: try XCTUnwrap(harness.window.attachedSheet?.contentView))
            XCTAssertTrue(shown.contains("“feat/hooked” is open, but git reported a problem"), "\(shown)")
            XCTAssertTrue(shown.contains { $0.contains("hook-refused") }, "\(shown)")
            if let sheet = harness.window.attachedSheet { harness.window.endSheet(sheet) }
            harness.waitUntil("no sheet") { harness.window.attachedSheet == nil }

            // `Feat/Case` on origin's tip, asked for as `feat/case`: git
            // refuses it (the filesystem ignores case), and the user's branch
            // stays.
            try UIFlowHarness.git(["config", "--unset", "core.hooksPath"], at: harness.repo)
            try UIFlowHarness.git(["branch", "Feat/Case", ahead], at: harness.repo)
            shell.createWorktreeWorkspace(branch: "feat/case", repoRoot: harness.worktree, agent: nil, profileID: WorkspaceProfile.defaultID)
            harness.waitUntil("git's refusal", timeout: .gitWork) { harness.window.attachedSheet != nil }
            XCTAssertEqual(
                try UIFlowHarness.git(["rev-parse", "--verify", "refs/heads/Feat/Case"], at: harness.repo)
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                ahead
            )
        }
    }
}
