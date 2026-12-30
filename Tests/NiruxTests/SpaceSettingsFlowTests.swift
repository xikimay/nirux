import AppKit
import XCTest
@testable import Nirux

/// Space Settings and the space's defaults through the shell (docs/design/spaces.md,
/// S8; docs/design/projects.md, section 5): what launches and shells get, the
/// setup script typed before the agent, and the window's tabs.
@MainActor
final class SpaceSettingsFlowTests: XCTestCase {
    private func anchoredSpace(_ harness: UIFlowHarness, named name: String = "Web") throws -> WorkspaceProfile {
        let repository = try XCTUnwrap(FolderIdentity.identify(harness.repo, timeout: 10)).anchor
        return harness.shell.workspaceStore.createProfile(named: name, anchors: [repository], select: false)
    }

    private func save(_ defaults: SpaceDefaults, for space: WorkspaceProfile) throws {
        _ = try XCTUnwrap(SpaceDefaultsStore(spaceID: space.id)).save(defaults).get()
    }

    private func workspace(_ harness: UIFlowHarness, _ title: String) -> WorkspaceState? {
        harness.shell.workspaces.first { $0.title == title && !$0.isClosing }
    }

    /// "Try the team in this space?": asked while a space without its team
    /// calls for one, never while its team is on. Later waits a week; Don't
    /// Ask Again and Try the Team are for good, and Try the Team turns the
    /// team on as the switch does.
    func testTheTeamIsOfferedWhenASpaceCallsForIt() throws {
        XCTAssertNil(NiruxShellView.teamOfferReason(openTasks: 6, greenPullRequests: 2))
        XCTAssertEqual(NiruxShellView.teamOfferReason(openTasks: 7, greenPullRequests: 0), "7 open tasks")
        XCTAssertEqual(NiruxShellView.teamOfferReason(openTasks: 3, greenPullRequests: 3), "3 pull requests with checks passed")
        func pullRequest(_ state: GitHub.PullRequestState, draft: Bool = false, ci: String?) -> PRInfo {
            PRInfo(number: 1, state: state, isDraft: draft, ciStatus: ci, checks: [], reviewDecision: nil, mergeable: nil,
                   url: "", additions: nil, deletions: nil, changedFiles: nil)
        }
        XCTAssertTrue(NiruxShellView.isGreen(pullRequest(.open, ci: "SUCCESS")))
        for other in [pullRequest(.open, draft: true, ci: "SUCCESS"), pullRequest(.open, ci: "PENDING"), pullRequest(.merged, ci: "SUCCESS")] {
            XCTAssertFalse(NiruxShellView.isGreen(other))
        }

        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let space = shell.workspaceStore.createProfile(named: "Team", select: false)
            for index in 1...6 { shell.addWorkspace(title: "task \(index)", cwd: harness.worktree, profileID: space.id) }
            shell.selectProfile(space.id)
            shell.offerTeamIfDue(now: now)
            XCTAssertNil(shell.teamOffer?.card, "6 open tasks")
            shell.addWorkspace(title: "task 7", cwd: harness.worktree, profileID: space.id)
            shell.selectProfile(space.id)
            shell.offerTeamIfDue(now: now)
            XCTAssertTrue(try XCTUnwrap(shell.teamOffer?.card).text.contains("“Team” has 7 open tasks"))
            // Unanswered, it goes once its space no longer calls for its
            // team, leaves the screen, or has its team.
            let seventh = try XCTUnwrap(workspace(harness, "task 7"))
            seventh.isClosing = true
            shell.offerTeamIfDue(now: now)
            XCTAssertNil(shell.teamOffer?.card, "back under 7 open tasks")
            seventh.isClosing = false
            seventh.isResident = true
            shell.offerTeamIfDue(now: now)
            XCTAssertNil(shell.teamOffer?.card, "a task kept as an agent calls for no team")
            seventh.isResident = false
            shell.offerTeamIfDue(now: now)
            XCTAssertNotNil(shell.teamOffer?.card)
            shell.selectProfile(WorkspaceProfile.defaultID)
            XCTAssertNil(shell.teamOffer?.card, "its space left the screen")
            shell.selectProfile(space.id)
            shell.offerTeamIfDue(now: now)
            XCTAssertNotNil(shell.teamOffer?.card)
            shell.setTeam(true, spaceID: space.id)
            shell.offerTeamIfDue(now: now)
            XCTAssertNil(shell.teamOffer?.card, "its team came")
            shell.setTeam(false, spaceID: space.id)
            shell.offerTeamIfDue(now: now)
            XCTAssertNil(shell.teamOffer?.card, "found with its team: not asked until Nirux quits")
            shell.teamOfferAfter = nil
            shell.offerTeamIfDue(now: now)
            let card = try XCTUnwrap(shell.teamOffer?.card)
            XCTAssertIdentical(card.superview, shell)

            card.secondaryButton.performClick(nil)
            XCTAssertNil(shell.teamOffer?.card)
            shell.offerTeamIfDue(now: now.addingTimeInterval(NiruxShellView.teamOfferLater - 1))
            XCTAssertNil(shell.teamOffer?.card, "Later waits a week")
            shell.offerTeamIfDue(now: now.addingTimeInterval(NiruxShellView.teamOfferLater))
            try XCTUnwrap(shell.teamOffer?.card.refusalButton).performClick(nil)
            XCTAssertNil(shell.teamOffer?.card)
            shell.teamOfferAfter = nil
            shell.offerTeamIfDue(now: now.addingTimeInterval(365 * 86_400))
            XCTAssertNil(shell.teamOffer?.card, "Don’t Ask Again, saved")
            XCTAssertFalse(shell.hasTeam(inSpace: space.id))

            XCTAssertTrue(Persistence.updateSettings(liveLayout: nil) { $0.teamOfferAfter = [:] })
            shell.offerTeamIfDue(now: now)
            XCTAssertNil(shell.teamOffer?.card, "the answers are read once")
            shell.teamOfferAfter = nil
            shell.offerTeamIfDue(now: now)
            try XCTUnwrap(shell.teamOffer?.card).primaryButton.performClick(nil)
            XCTAssertNil(shell.teamOffer?.card)
            XCTAssertTrue(shell.hasTeam(inSpace: space.id))
            XCTAssertEqual(shell.spaceSettings?.spaceID, space.id)
            XCTAssertEqual(shell.spaceSettings?.selectedTab, .lead)
            XCTAssertEqual(shell.spaceSettings?.lead.teamSwitch.state, .on)
            shell.spaceSettings?.close()
            shell.setTeam(false, spaceID: space.id)
            shell.teamOfferAfter = nil
            shell.offerTeamIfDue(now: now.addingTimeInterval(365 * 86_400))
            XCTAssertNil(shell.teamOffer?.card, "tried once, saved")
        }
    }

    func testLeadMergeQueueSwitchUpdatesTheSpaceAndManualMergeCopy() throws {
        try UIFlowHarness.run { harness in
            let space = try anchoredSpace(harness)
            harness.shell.showSpaceSettings(profileID: space.id, tab: .lead)
            let pane = try XCTUnwrap(harness.shell.spaceSettings?.lead)
            let toggle = pane.startsMergeQueueSwitch
            let withoutReview = pane.startsMergeQueueWithoutLocalReviewSwitch
            XCTAssertEqual(toggle.accessibilityLabel(), "Allow Lead to start the merge queue")
            let hint = try XCTUnwrap(toggle.accessibilityHelp())
            for term in ["Workflow changes", "conflicts", "dry-run"] { XCTAssertTrue(hint.contains(term)) }
            XCTAssertEqual(withoutReview.accessibilityLabel(), "Allow without local code review")
            let withoutReviewHint = try XCTUnwrap(withoutReview.accessibilityHelp())
            for term in ["GitHub checks", "mergeability", "workflow safety", "post-merge health"] {
                XCTAssertTrue(withoutReviewHint.contains(term), withoutReviewHint)
            }
            XCTAssertEqual(toggle.state, .off)
            XCTAssertEqual(withoutReview.state, .off)
            XCTAssertFalse(withoutReview.isEnabled)
            XCTAssertFalse(pane.manualMergeRow.isHidden)
            for on in [true, false] {
                toggle.state = on ? .on : .off
                XCTAssertTrue(toggle.sendAction(toggle.action, to: toggle.target))
                XCTAssertEqual(toggle.state, on ? .on : .off)
                XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: space.id).leadCanStartMergeQueue, on)
                XCTAssertEqual(pane.manualMergeRow.isHidden, on)
                XCTAssertEqual(withoutReview.isEnabled, on)
                if on {
                    for allow in [true, false] {
                        withoutReview.state = allow ? .on : .off
                        XCTAssertTrue(withoutReview.sendAction(withoutReview.action, to: withoutReview.target))
                        XCTAssertEqual(withoutReview.state, allow ? .on : .off)
                        XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: space.id).leadCanStartMergeQueueWithoutLocalReview, allow)
                    }
                }
            }
        }
    }

    func testTasksQueueSwitchIsItsOwn() throws {
        try UIFlowHarness.run { harness in
            let space = try anchoredSpace(harness)
            harness.shell.showSpaceSettings(profileID: space.id, tab: .lead)
            let pane = try XCTUnwrap(harness.shell.spaceSettings?.lead)
            let toggle = pane.tasksQueuePullRequestsSwitch
            XCTAssertEqual(toggle.accessibilityLabel(), "Allow tasks to queue their own pull request")
            XCTAssertEqual(toggle.state, .off)
            for on in [true, false] {
                toggle.state = on ? .on : .off
                XCTAssertTrue(toggle.sendAction(toggle.action, to: toggle.target))
                XCTAssertEqual(toggle.state, on ? .on : .off)
                let defaults = SpaceDefaultsStore.defaults(forSpace: space.id)
                XCTAssertEqual(defaults.tasksCanQueuePullRequests, on)
                XCTAssertFalse(defaults.leadCanStartMergeQueue)
                XCTAssertEqual(pane.manualMergeRow.isHidden, on, "no merge needs the user’s click")
            }
        }
    }

    /// "Keep conversations" says what the copies take; off, the space gets
    /// no new copy and removing the kept ones is offered.
    func testTheConversationsSwitchStopsTheCopiesAndCanRemoveThem() throws {
        try UIFlowHarness.run { harness in
            let space = try anchoredSpace(harness)
            let archive = try XCTUnwrap(SpaceConversations.archive(spaceID: space.id, stateDirectory: Persistence.stateDirectory))
            try FileManager.default.createDirectory(at: archive.folder, withIntermediateDirectories: true)
            let copy = try XCTUnwrap(archive.copyURL(sessionID: UUID().uuidString))
            try Data(count: 2048).write(to: copy)
            harness.shell.showSpaceSettings(profileID: space.id, tab: .general)
            let settings = try XCTUnwrap(harness.shell.spaceSettings)
            let pane = settings.general
            let toggle = pane.conversationsSwitch
            XCTAssertEqual(toggle.state, .on)
            harness.waitUntil("the copies' size shows") { pane.conversationsLabel.stringValue.hasPrefix("1 conversation kept: ") }

            var questions: [String] = []
            for (answer, kept) in [(NSApplication.ModalResponse.alertFirstButtonReturn, true), (.alertSecondButtonReturn, false)] {
                settings.askInSheet = { alert, _, reply in
                    questions.append(alert.messageText)
                    reply(answer)
                }
                toggle.state = .off
                XCTAssertTrue(toggle.sendAction(toggle.action, to: toggle.target))
                XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: space.id).keepsConversations, false)
                harness.waitUntil("asked whether to remove them") { questions.count == (kept ? 1 : 2) }
                XCTAssertEqual(questions.last, "Remove the conversations Nirux kept?")
                harness.waitUntil("the line shows what is left") {
                    pane.conversationsLabel.stringValue.hasPrefix(kept ? "1 conversation kept: " : "No conversation kept.")
                }
                XCTAssertEqual(FileManager.default.fileExists(atPath: copy.path), kept)
                toggle.state = .on
                XCTAssertTrue(toggle.sendAction(toggle.action, to: toggle.target))
                XCTAssertNil(SpaceDefaultsStore.defaults(forSpace: space.id).keepsConversations)
            }
        }
    }

    // MARK: - Launches and shells

    /// The space's modes beat Settings' for a fresh launch; its variables
    /// reach new shells under Nirux's own, and never a workspace opened
    /// from outside Nirux.
    func testTheSpaceDefaultsReachLaunchesAndShells() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let space = try anchoredSpace(harness)
            try save(SpaceDefaults(
                claudeLaunchMode: .plan, codexLaunchMode: .readOnly, agyLaunchMode: .plan,
                environment: [
                    .init(name: "API_URL", value: "http://localhost:4000"),
                    .init(name: "NIRUX_WORKSPACE_ID", value: "spoofed")
                ]
            ), for: space)

            shell.addWorkspace(title: "claude", cwd: harness.repo, agent: .claude, profileID: space.id)
            harness.waitUntil("the Claude launch") { harness.agentLaunches.contains { $0.hasPrefix("command claude") } }
            XCTAssertTrue(harness.agentLaunches.last?.contains("--permission-mode plan") == true, harness.agentLaunches.last ?? "")
            XCTAssertTrue(harness.agentLaunches.last?.contains("'--settings=") == true, harness.agentLaunches.last ?? "")
            let claude = try XCTUnwrap(workspace(harness, "claude"))
            shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0 === claude }))
            shell.openAgent(.codex)
            let codexFlags = CodexLaunchMode.readOnly.cliArgs.joined(separator: " ")
            XCTAssertTrue(harness.agentLaunches.last?.hasPrefix("command codex " + codexFlags) == true, harness.agentLaunches.last ?? "")

            shell.openAgent(.agy)
            XCTAssertTrue(harness.agentLaunches.last?.hasPrefix("command agy --mode plan") == true)

            let environment = claude.terminalEnvironment(agentUUID: "A-1")
            XCTAssertEqual(environment["API_URL"], "http://localhost:4000")
            XCTAssertEqual(environment["NIRUX_WORKSPACE_ID"], claude.id, "never replaced")

            // A space without defaults: Settings' mode, no variable.
            shell.addWorkspace(title: "general", cwd: harness.root, agent: .claude, profileID: WorkspaceProfile.defaultID)
            XCTAssertFalse(harness.agentLaunches.last?.contains("--permission-mode plan") == true)
            XCTAssertNil(try XCTUnwrap(workspace(harness, "general")).terminalEnvironment(agentUUID: "A-2")["API_URL"])

            // From outside Nirux, in the same space: none of it, after a
            // relaunch too, and Settings' mode, the one its confirmation
            // named.
            shell.openRequestedWorkspace(
                title: "outside", cwd: harness.worktree, agent: .claude, requestedSpaceID: nil, startedOutsideNirux: true
            )
            harness.waitUntil("the request's workspace") { workspace(harness, "outside") != nil }
            let outside = try XCTUnwrap(workspace(harness, "outside"))
            XCTAssertEqual(outside.profileID, space.id)
            XCTAssertTrue(harness.agentLaunches.last?.hasPrefix("command claude") == true, harness.agentLaunches.last ?? "")
            XCTAssertFalse(harness.agentLaunches.last?.contains("--permission-mode plan") == true, harness.agentLaunches.last ?? "")
            XCTAssertFalse(harness.agentLaunches.last?.contains("--settings") == true, harness.agentLaunches.last ?? "")
            XCTAssertNil(outside.terminalEnvironment(agentUUID: "A-3")["API_URL"])
            let persisted = try XCTUnwrap(shell.persistedState().workspaces.first { $0.id == outside.id })
            XCTAssertTrue(persisted.startedOutsideNirux)
            XCTAssertEqual(NiruxShellView.agyLaunchMode(for: outside), .auto)
        }
    }

    func testRestoredAntigravityColumnsUseRecordedModeOrSpaceDefault() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let space = try anchoredSpace(harness)
            try save(SpaceDefaults(agyLaunchMode: .plan), for: space)
            var state = shell.persistedState()
            let savedModes: [AgyLaunchMode?] = [nil, .default, .acceptEdits]
            let columns = savedModes.map { mode in
                PersistedColumn(widthPreset: 1, cwd: harness.repo, columnType: .agy, webViewURL: nil,
                                claudeLaunchMode: nil, codexLaunchMode: nil, agyLaunchMode: mode)
            }
            state.workspaces.append(PersistedWorkspace(id: "agy", title: "Antigravity", cwd: harness.repo,
                                                       columns: columns, focusedColumnIndex: 0, profileID: space.id))
            XCTAssertTrue(Persistence.save(state))
            shell.restoreState()
            let workspace = try XCTUnwrap(shell.workspaces.first { $0.id == "agy" })
            XCTAssertEqual(workspace.columns.compactMap { $0.deferredAgent?.launch }, [
                .agy(resume: .picker, mode: .plan), .agy(resume: nil, mode: .default),
                .agy(resume: nil, mode: .acceptEdits)
            ])
        }
    }

    /// Space Settings › Safety writes each switch at once, and the next
    /// Claude launch in the space passes the file it makes.
    func testTheSafetyTabWritesEachSwitchAndLaunchesPassTheFile() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let space = try anchoredSpace(harness)
            let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: space.id))
            let file = try XCTUnwrap(SpaceBrief.directory(spaceID: space.id, stateDirectory: Persistence.stateDirectory))
                .appendingPathComponent(ClaudeSpaceSettings.fileName)
            shell.showSpaceSettings(profileID: space.id, tab: .safety)
            let pane = try XCTUnwrap(shell.spaceSettings).safety
            XCTAssertEqual(pane.model.on, [.trustRepositories, .denyIrreversible])
            XCTAssertEqual(pane.model.repositories.count, 1)

            @MainActor func flip(_ part: ClaudeSpaceSettings.Part) throws {
                let control = try XCTUnwrap(pane.switches[part])
                control.state = control.state == .on ? .off : .on
                control.sendAction(control.action, to: control.target)
            }
            @MainActor func launch(_ title: String) throws -> String {
                let before = harness.agentLaunches.count
                shell.addWorkspace(title: title, cwd: harness.repo, agent: .claude, profileID: space.id)
                harness.waitUntil("the Claude launch") { harness.agentLaunches.count > before }
                return try XCTUnwrap(harness.agentLaunches.last)
            }
            @MainActor func written() throws -> [String: Any] {
                try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            }

            try flip(.denyIrreversible)
            XCTAssertEqual(store.load().defaults.claudeDeniesIrreversible, false)
            XCTAssertEqual(pane.model.on, [.trustRepositories])
            let first = try launch("first")
            XCTAssertTrue(first.contains("'--settings=\(file.path)'"))
            XCTAssertEqual(Set(try written().keys), ["autoMode"])

            try flip(.denyIrreversible)
            XCTAssertNil(store.load().defaults.claudeDeniesIrreversible, "its default writes nothing")
            try flip(.trustRepositories)
            try flip(.denyIrreversible)
            XCTAssertFalse(try launch("second").contains("--settings"))
            // The first column's restart replays its line, which names the file.
            XCTAssertEqual(try written().count, 0, "still there, empty, for \(first)")
        }
    }

    /// The recap proposes a line for what keeps asking; Add puts it into
    /// the next launch's file, Remove takes it out.
    func testALineAddedFromTheRecapReachesTheNextLaunch() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let space = try anchoredSpace(harness)
            let now = Date().timeIntervalSince1970
            for _ in 0..<3 {
                LoopLog.lines.append(.init(time: now, tool: "Bash", target: "swift build", mode: "default", exact: true), spaceID: space.id)
            }
            LoopLog.lines.append(.init(time: now, tool: "AskUserQuestion", target: nil, mode: "default"), spaceID: space.id)
            shell.showSpaceSettings(profileID: space.id, tab: .safety)
            let pane = try XCTUnwrap(shell.spaceSettings).safety
            XCTAssertEqual(pane.model.recap.map(\.count), [3, 1])
            let line = ClaudeSpaceSettings.Line.allow("Bash(swift build:*)")
            try XCTUnwrap(pane.addButtons[line]).performClick(nil)
            XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: space.id).claudeAllow, ["Bash(swift build:*)"])
            XCTAssertEqual(pane.model.added, [line])
            XCTAssertEqual(pane.addButtons[line]?.isEnabled, false, "added once")

            shell.addWorkspace(title: "claude", cwd: harness.repo, agent: .claude, profileID: space.id)
            harness.waitUntil("the Claude launch") { harness.agentLaunches.last?.hasPrefix("command claude") == true }
            let file = try XCTUnwrap(ClaudeSpaceSettings.fileURL(spaceID: space.id))
            let written = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            XCTAssertEqual((written["permissions"] as? [String: Any])?["allow"] as? [String], ["Bash(swift build:*)"])

            try XCTUnwrap(pane.removeButtons[line]).performClick(nil)
            XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: space.id).claudeAllow, [])
            XCTAssertEqual(pane.model.added, [])
        }
    }

    /// A worktree Nirux makes runs its repository's script, then the agent;
    /// one asked for from outside Nirux, or an existing worktree opened,
    /// doesn't. Without an agent the script runs alone.
    func testTheSetupScriptRunsBeforeTheAgentInNewWorktreesOnly() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let space = try anchoredSpace(harness)
            let anchor = try XCTUnwrap(space.anchors.first)
            let script = try XCTUnwrap(SpaceSetupScript.url(spaceID: space.id, anchor: anchor))
            try SpaceSetupScript.save("touch .setup-ran", to: script)
            let prefix = "/bin/sh -e '\(script.path)' </dev/null"

            shell.createWorktreeWorkspace(branch: "feat/setup", repoRoot: harness.repo, agent: .claude)
            harness.waitUntil("the worktree's workspace", timeout: .gitWork) { workspace(harness, "feat/setup") != nil }
            XCTAssertEqual(workspace(harness, "feat/setup")?.profileID, space.id)
            let typed = try XCTUnwrap(harness.agentLaunches.last)
            // xctest isn't Nirux: no executable to report a failure with.
            XCTAssertTrue(typed.hasPrefix(prefix + "; command claude"), typed)

            // Asked again for that branch: the same worktree, where an agent
            // works now; the script doesn't run again.
            shell.createWorktreeWorkspace(branch: "feat/setup", repoRoot: harness.repo, agent: .claude)
            harness.waitUntil("the reused worktree's workspace", timeout: .gitWork) {
                shell.workspaces.filter { $0.title == "feat/setup" && !$0.isClosing }.count == 2
            }
            XCTAssertTrue(harness.agentLaunches.last?.hasPrefix("command claude") == true, harness.agentLaunches.last ?? "")

            shell.createWorktreeWorkspace(branch: "feat/bare", repoRoot: harness.repo, agent: nil)
            harness.waitUntil("the second worktree's workspace", timeout: .gitWork) { workspace(harness, "feat/bare") != nil }
            XCTAssertEqual(harness.agentLaunches.last, prefix)

            let count = harness.agentLaunches.count
            shell.createWorktreeWorkspace(branch: "feat/outside", repoRoot: harness.repo, agent: .claude, startedOutsideNirux: true)
            harness.waitUntil("the outside worktree's workspace", timeout: .gitWork) { workspace(harness, "feat/outside") != nil }
            XCTAssertEqual(harness.agentLaunches.count, count + 1)
            XCTAssertTrue(harness.agentLaunches.last?.hasPrefix("command claude") == true, harness.agentLaunches.last ?? "")

            // Its agents get no launch ID: their own requests ask first, and
            // come from outside too.
            let outsideWorkspace = try XCTUnwrap(workspace(harness, "feat/outside"))
            XCTAssertEqual(outsideWorkspace.terminalEnvironment(agentUUID: "A")[NiruxLaunchAuthorization.environmentKey], "")
            XCTAssertEqual(
                try XCTUnwrap(workspace(harness, "feat/setup")).terminalEnvironment(agentUUID: "B")[NiruxLaunchAuthorization.environmentKey],
                NiruxLaunchAuthorization.launchID
            )

            shell.openRoutedWorkspace(title: "existing", cwd: harness.worktree, agent: .claude, startedFromSpaceID: space.id)
            harness.waitUntil("the existing worktree's workspace") { workspace(harness, "existing") != nil }
            XCTAssertTrue(harness.agentLaunches.last?.hasPrefix("command claude") == true, harness.agentLaunches.last ?? "")
        }
    }

    /// `--setup-failed` for a workspace: its card turns red and a
    /// notification goes out; an unknown id does nothing.
    func testASetupFailureNotifies() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.addWorkspace(title: "failing", cwd: harness.repo)
            let failing = try XCTUnwrap(workspace(harness, "failing"))
            shell.addWorkspace(title: "other", cwd: harness.repo)

            shell.setupScriptFailed(workspaceID: UUID().uuidString)
            XCTAssertEqual(harness.setupFailures, [])
            shell.setupScriptFailed(workspaceID: failing.id)
            XCTAssertEqual(harness.setupFailures, [failing.id])
            XCTAssertEqual(failing.notification, .error)
        }
    }

    /// ⌘N preselects the space's agent; General sets none.
    func testNewPreselectsTheSpaceAgent() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let space = try anchoredSpace(harness, named: "Codex Space")
            try save(SpaceDefaults(agent: .codex), for: space)
            XCTAssertEqual(shell.defaultTaskAgent(forSpace: space.id), .codex)
            XCTAssertEqual(shell.defaultTaskAgent(forSpace: WorkspaceProfile.defaultID), .claude)
            shell.selectProfile(space.id)
            shell.showNewPanel()
            let form = try XCTUnwrap(shell.newTaskPanel)
            XCTAssertEqual(form.selectedAgent, .codex)
            form.dismiss()
        }
    }

    // MARK: - The window

    /// Each change on the Defaults tab is written at once; a variable with
    /// a problem isn't, until it's fixed.
    func testTheDefaultsTabWritesEachValidChange() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let space = try anchoredSpace(harness)
            let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: space.id))
            shell.showSpaceSettings(profileID: space.id, tab: .defaults)
            let settings = try XCTUnwrap(shell.spaceSettings)
            XCTAssertEqual(settings.selectedTab, .defaults)
            let pane = settings.defaults
            XCTAssertTrue(pane.claudePopup.titleOfSelectedItem?.hasPrefix("Same as Settings") == true)

            @MainActor func pick(_ raw: String, in popup: NSPopUpButton) {
                popup.selectItem(at: popup.indexOfItem(withRepresentedObject: raw))
                popup.sendAction(popup.action, to: popup.target)
            }
            XCTAssertEqual(pane.agyPopup.titleOfSelectedItem, "Same as Settings (Auto)")
            pick(AgyLaunchMode.default.rawValue, in: pane.agyPopup)
            XCTAssertEqual(store.load().defaults.agyLaunchMode, .default)
            pick(SpaceSettingsDefaultsPane.settingsChoice, in: pane.agyPopup)
            XCTAssertNil(store.load().defaults.agyLaunchMode)
            pick(ClaudeLaunchMode.plan.rawValue, in: pane.claudePopup)
            XCTAssertEqual(store.load().defaults.claudeLaunchMode, .plan)
            pick(CodingAgent.codex.rawValue, in: pane.agentPopup)
            XCTAssertEqual(store.load().defaults.agent, .codex)
            pick(SpaceSettingsDefaultsPane.settingsChoice, in: pane.claudePopup)
            XCTAssertNil(store.load().defaults.claudeLaunchMode)
            XCTAssertEqual(pane.followUpSwitch.state, .on, "on by default")
            XCTAssertTrue(shell.followsUpPullRequests(inSpace: space.id))
            for on in [false, true] {
                pane.followUpSwitch.state = on ? .on : .off
                pane.followUpSwitch.sendAction(pane.followUpSwitch.action, to: pane.followUpSwitch.target)
                XCTAssertEqual(store.load().defaults.prFollowUp, on ? nil : false, "on writes nothing")
                XCTAssertEqual(shell.followsUpPullRequests(inSpace: space.id), on)
            }
            XCTAssertEqual(pane.cloudSwitch.state, .off, "off by default")
            XCTAssertFalse(pane.profilesSwitch.isEnabled)
            for on in [true, false] {
                pane.cloudSwitch.state = on ? .on : .off
                pane.cloudSwitch.sendAction(pane.cloudSwitch.action, to: pane.cloudSwitch.target)
                XCTAssertEqual(store.load().defaults.cloudJournal, on ? true : nil, "off writes nothing")
                XCTAssertEqual(shell.showsTasksInCloud(inSpace: space.id), on)
                XCTAssertEqual(pane.profilesSwitch.isEnabled, on)
                XCTAssertEqual(pane.profilesSwitch.state, .off)
                XCTAssertNil(store.load().defaults.cloudAgentProfiles)
                if on {
                    pane.profilesSwitch.state = .on
                    pane.profilesSwitch.sendAction(pane.profilesSwitch.action, to: pane.profilesSwitch.target)
                    pane.show(store.load())
                    XCTAssertEqual(pane.profilesSwitch.state, .on)
                    XCTAssertTrue(shell.cloudSharing(inSpace: space.id).profiles)
                }
            }
            XCTAssertEqual(pane.manageSpacesSwitch.state, .off, "off outside General")
            for on in [true, false] {
                pane.manageSpacesSwitch.state = on ? .on : .off
                pane.manageSpacesSwitch.sendAction(pane.manageSpacesSwitch.action, to: pane.manageSpacesSwitch.target)
                XCTAssertEqual(store.load().defaults.tasksManageSpaces, on ? true : nil, "off writes nothing")
                XCTAssertEqual(shell.tasksManageSpaces(inSpace: space.id), on)
            }
            XCTAssertEqual(pane.budgetPopup.titleOfSelectedItem, "25M (default)")
            for (value, written) in [(50_000_000, 50_000_000), (0, 0), (SpaceDefaults.defaultTaskBudget, nil)] as [(Int, Int?)] {
                pane.budgetPopup.selectItem(at: pane.budgetPopup.indexOfItem(withRepresentedObject: value))
                pane.budgetPopup.sendAction(pane.budgetPopup.action, to: pane.budgetPopup.target)
                XCTAssertEqual(store.load().defaults.taskBudget, written, "the default writes nothing")
            }
            XCTAssertEqual(pane.modelsSwitch.state, .on, "on by default")
            for on in [false, true] {
                pane.modelsSwitch.state = on ? .on : .off
                pane.modelsSwitch.sendAction(pane.modelsSwitch.action, to: pane.modelsSwitch.target)
                XCTAssertEqual(store.load().defaults.claudeModelSplit, on ? nil : false, "on writes nothing")
                XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: space.id).leadModel(for: .claude), on ? "fable" : nil)
            }
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: store.fileURL.path)[.posixPermissions] as? Int, 0o600)

            // Typed in the cell's field, then the field left, as AppKit does
            // it: Add Variable starts editing the new row's name.
            @MainActor func edit(_ column: Int, row: Int, to text: String) throws {
                let cell = try XCTUnwrap(pane.tableView.view(atColumn: column, row: row, makeIfNecessary: true))
                let field = try XCTUnwrap(UIFlowHarness.descendant(of: cell, as: NSTextField.self))
                if let editor = field.currentEditor() as? NSTextView {
                    editor.string = text
                    XCTAssertEqual(pane.view.window?.makeFirstResponder(nil), true)
                } else {
                    field.stringValue = text
                    pane.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
                }
            }
            XCTAssertTrue(pane.tableView.isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(pane.removeButton.isHidden)
            pane.addButton.performClick(nil)
            XCTAssertFalse(pane.tableView.isHiddenOrHasHiddenAncestor)
            XCTAssertFalse(pane.removeButton.isHidden)
            XCTAssertFalse(pane.tableView.visibleRect.isEmpty)
            try edit(0, row: 0, to: "1BAD")
            XCTAssertFalse(pane.problemsLabel.isHidden)
            XCTAssertEqual(store.load().defaults.environment, [], "not written")
            try edit(0, row: 0, to: "API_URL")
            try edit(1, row: 0, to: "http://localhost:4000")
            XCTAssertTrue(pane.problemsLabel.isHidden)
            XCTAssertEqual(store.load().defaults.environment, [.init(name: "API_URL", value: "http://localhost:4000")])
            XCTAssertEqual(store.load().defaults.agent, .codex, "kept")

            pane.addVariable(nil)
            try edit(0, row: 1, to: "NIRUX_PROFILE_ID")
            XCTAssertTrue(pane.problemsLabel.stringValue.contains("reserved"), pane.problemsLabel.stringValue)
            XCTAssertEqual(store.load().defaults.environment.count, 1)
            // Held back, they survive another tab, and closing asks.
            settings.select(.brief)
            settings.select(.defaults)
            XCTAssertEqual(pane.rows.map(\.name), ["API_URL", "NIRUX_PROFILE_ID"])
            XCTAssertEqual(settings.unsavedParts.map(\.name), ["environment variables"])
            XCTAssertEqual(pane.tableView.numberOfRows, 2)
            guard pane.tableView.numberOfRows == 2 else { return }
            pane.tableView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
            pane.removeButton.performClick(nil)
            XCTAssertTrue(pane.problemsLabel.isHidden)
            XCTAssertEqual(store.load().defaults.environment.count, 1)

            // A blank row goes, written or not.
            pane.addVariable(nil)
            try edit(0, row: 1, to: "")
            XCTAssertEqual(pane.rows.count, 1)
            pane.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            pane.removeButton.performClick(nil)
            XCTAssertTrue(pane.tableView.isHiddenOrHasHiddenAncestor)
            XCTAssertFalse(pane.addButton.isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(store.load().defaults.environment.isEmpty)
        }
    }

    /// One space at a time: typed text that isn't saved keeps the window on
    /// its space, and closing asks about it.
    func testUnsavedTextKeepsTheWindowAndClosingAsks() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let first = try anchoredSpace(harness, named: "First")
            let second = shell.workspaceStore.createProfile(named: "Second", select: false)
            shell.showSpaceSettings(profileID: first.id, tab: .brief)
            let settings = try XCTUnwrap(shell.spaceSettings)
            var questions: [String] = []
            var answer = NSApplication.ModalResponse.alertSecondButtonReturn
            settings.askInSheet = { alert, _, reply in
                questions.append(alert.messageText)
                reply(answer)
            }
            settings.brief.textView.string += "Draft.\n"
            settings.brief.textDidChange(Notification(name: NSText.didChangeNotification))
            XCTAssertTrue(settings.hasUnsavedChanges)

            shell.showSpaceSettings(profileID: second.id)
            XCTAssertIdentical(shell.spaceSettings, settings)
            XCTAssertEqual(settings.spaceID, first.id)
            XCTAssertEqual(questions, ["Save or revert the changes in this space’s settings first"], "said in the window")
            questions = []

            // The main window's close button quits: it stays until the
            // question is answered.
            var quitRequests = 0
            shell.sideEffects.requestQuit = { quitRequests += 1 }
            XCTAssertFalse(shell.mainWindowShouldClose())
            XCTAssertEqual(quitRequests, 1)

            // Quitting asks too: Cancel keeps Nirux running.
            harness.alertResponses = [.alertSecondButtonReturn]
            XCTAssertFalse(shell.spaceSettingsAllowQuit())
            XCTAssertEqual(harness.alerts.last, "Save your changes in Space Settings before quitting?")
            XCTAssertEqual(settings.selectedTab, .brief)

            // Each editor undoes its own typing only, on screen in the same
            // window.
            let briefUndo = try XCTUnwrap(settings.brief.textView.undoManager)
            settings.select(.templates)
            let templatesUndo = try XCTUnwrap(settings.templates.textView.undoManager)
            XCTAssertFalse(briefUndo === templatesUndo)
            settings.select(.brief)

            let panel = try XCTUnwrap(settings.panel)
            XCTAssertFalse(shell.settingsWindow.windowShouldClose(panel), "Cancel")
            XCTAssertEqual(questions, ["Save the changes to the brief?"])
            XCTAssertIdentical(shell.spaceSettings, settings)

            answer = .alertThirdButtonReturn
            XCTAssertFalse(shell.settingsWindow.windowShouldClose(panel))
            XCTAssertNil(shell.spaceSettings, "Don’t Save closes")
            XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(SpaceBrief.briefURL(spaceID: first.id)).path))

            shell.showSpaceSettings(profileID: second.id, tab: .general)
            XCTAssertEqual(shell.spaceSettings?.spaceID, second.id)
            XCTAssertEqual(shell.spaceSettings?.general.model.isGeneral, false)
            XCTAssertFalse(shell.spaceSettings?.general.addRepositoryButton.superview?.isHiddenOrHasHiddenAncestor ?? true)
            shell.showSpaceSettings(profileID: WorkspaceProfile.defaultID)
            XCTAssertEqual(shell.spaceSettings?.general.model.isGeneral, true)
            XCTAssertTrue(shell.spaceSettings?.general.addRepositoryButton.isHiddenOrHasHiddenAncestor ?? false, "General has none")
        }
    }

    /// An edit under way in Space Memory keeps the window on its space,
    /// typed in or not: Space Settings… of another space, from the
    /// sidebar's menu, the window's own popup or the Board, says why on
    /// Memory, as What It Knows… does, and the edit stays as it is. A sheet
    /// of the space's panes says its own first, the pane under it kept.
    func testAMemoryEditKeepsTheWindowOnItsSpace() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let first = try anchoredSpace(harness, named: "First")
            let second = shell.workspaceStore.createProfile(named: "Second", select: false)
            shell.addWorkspace(title: "there", cwd: harness.worktree, profileID: second.id)
            let brief = try XCTUnwrap(SpaceBrief.briefURL(spaceID: first.id))
            try FileManager.default.createDirectory(at: brief.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "Ship small PRs.\n".write(to: brief, atomically: true, encoding: .utf8)
            shell.showSpaceSettings(profileID: first.id, tab: .memory)
            harness.waitUntil("the brief's rule") { shell.projectMemoryPanel?.rows.count == 1 }
            let panel = try XCTUnwrap(shell.projectMemoryPanel)
            let settings = try XCTUnwrap(shell.spaceSettings)
            var refusals: [String] = []
            settings.askInSheet = { alert, _, reply in
                refusals.append(alert.messageText)
                reply(.alertFirstButtonReturn)
            }
            try XCTUnwrap(panel.editButton).performClick(nil)
            let preview = try XCTUnwrap(panel.preview)
            XCTAssertTrue(preview.isEditing)
            XCTAssertIdentical(settings.panel?.firstResponder, preview.textView)

            // Nothing typed yet: the sidebar's menu, the other space on screen.
            shell.selectProfile(second.id)
            harness.perform([SidebarView.spaceSettingsTitle], in: shell.sidebar.spacePickerMenu())
            XCTAssertEqual(refusals, ["Finish what is open in Space Memory first"])
            XCTAssertIdentical(shell.spaceSettings, settings)
            XCTAssertTrue(preview.isEditing)
            XCTAssertIdentical(settings.panel?.firstResponder, preview.textView, "its caret stays")

            // Typed, another pane shown since: the window's popup.
            preview.textView.string = "Ship smaller PRs."
            settings.select(.general)
            let sidebar = shell.settingsWindow.sidebar
            let header = try XCTUnwrap(sidebar.rows.firstIndex { if case .space = $0 { true } else { false } })
            let cell = try XCTUnwrap(sidebar.table.view(atColumn: 0, row: header, makeIfNecessary: true))
            let popup = try XCTUnwrap(UIFlowHarness.descendant(of: cell, as: NSPopUpButton.self))
            popup.selectItem(withTitle: "Second")
            popup.sendAction(popup.action, to: popup.target)
            XCTAssertEqual(refusals.count, 2)
            XCTAssertEqual(refusals.last, "Finish what is open in Space Memory first")
            XCTAssertIdentical(shell.spaceSettings, settings)
            XCTAssertEqual(settings.selectedTab, .memory, "where the edit is")
            XCTAssertEqual(popup.titleOfSelectedItem, "First")
            XCTAssertEqual(preview.editedText, "Ship smaller PRs.")

            shell.showBoardSettings(profileID: second.id)
            XCTAssertEqual(refusals.count, 3)
            XCTAssertIdentical(shell.spaceSettings, settings)

            settings.select(.general)
            let window = try XCTUnwrap(settings.panel)
            let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
            sheet.isReleasedWhenClosed = false
            let ended = settings.noteSheet(sheet, on: window)
            window.beginSheet(sheet) { _ in MainActor.assumeIsolated { ended() } }
            harness.perform([SidebarView.spaceSettingsTitle], in: shell.sidebar.spacePickerMenu())
            shell.showProjectMemory(profileID: second.id)
            XCTAssertEqual(refusals.suffix(2), Array(repeating: "Finish what is open in this space’s settings first", count: 2))
            XCTAssertEqual(settings.selectedTab, .general)
            window.endSheet(sheet)
            XCTAssertTrue(preview.isEditing)

            // The edit over, the other space takes the window.
            try XCTUnwrap(panel.cancelButton).performClick(nil)
            harness.perform([SidebarView.spaceSettingsTitle], in: shell.sidebar.spacePickerMenu())
            XCTAssertEqual(shell.spaceSettings?.spaceID, second.id)
            XCTAssertEqual(refusals.count, 5)
        }
    }

    /// + Add's sheet is one of the space's: another space is refused over
    /// it, and until its item is written, which brings it back in the sheet
    /// when it fails. Any other write lets the window go; a failure that
    /// lands later is said in a toast.
    func testAnAdditionKeepsTheWindowAndAWriteAloneLetsItGo() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let first = try anchoredSpace(harness, named: "First")
            let second = shell.workspaceStore.createProfile(named: "Second", select: false)
            shell.addWorkspace(title: "there", cwd: harness.worktree, profileID: second.id)
            let brief = try XCTUnwrap(SpaceBrief.briefURL(spaceID: first.id))
            try FileManager.default.createDirectory(at: brief.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "Ship small PRs.\n".write(to: brief, atomically: true, encoding: .utf8)
            shell.showSpaceSettings(profileID: first.id, tab: .memory)
            harness.waitUntil("the brief's rule") { shell.projectMemoryPanel?.rows.count == 1 }
            let panel = try XCTUnwrap(shell.projectMemoryPanel)
            let settings = try XCTUnwrap(shell.spaceSettings)
            var refusals: [(reason: String, window: NSWindow)] = []
            settings.askInSheet = { alert, window, reply in
                refusals.append((alert.messageText, window))
                reply(.alertFirstButtonReturn)
            }
            shell.selectProfile(second.id)

            try XCTUnwrap(panel.addButton).performClick(nil)
            let sheet = try XCTUnwrap(panel.addSheet)
            harness.perform([SidebarView.spaceSettingsTitle], in: shell.sidebar.spacePickerMenu())
            XCTAssertEqual(refusals.map(\.reason), ["Finish what is open in this space’s settings first"])
            XCTAssertIdentical(refusals.last?.window, sheet.window, "over the sheet, not behind it")
            XCTAssertIdentical(shell.spaceSettings, settings)
            sheet.cancel()

            // Add pressed, and the brief can't be written.
            let folder = brief.deletingLastPathComponent().path
            let lock = { (file: Int, directory: Int) in
                try FileManager.default.setAttributes([.posixPermissions: file], ofItemAtPath: brief.path)
                try FileManager.default.setAttributes([.posixPermissions: directory], ofItemAtPath: folder)
            }
            try lock(0o444, 0o555)
            defer { try? lock(0o644, 0o755) }
            try XCTUnwrap(panel.addButton).performClick(nil)
            let adding = try XCTUnwrap(panel.addSheet)
            adding.titleField.stringValue = "Unwritten rule"
            adding.textView.string = "Rules can fail."
            adding.scopePopup.selectItem(withTitle: ProjectMemory.Scope.always.title)
            adding.update()
            let typed = adding.item
            adding.add()
            XCTAssertTrue(panel.isWriting)
            harness.perform([SidebarView.spaceSettingsTitle], in: shell.sidebar.spacePickerMenu())
            XCTAssertEqual(refusals.last?.reason, "Finish what is open in Space Memory first")
            XCTAssertIdentical(shell.spaceSettings, settings)
            harness.waitUntil("the item back in its sheet") { panel.addSheet?.item == typed }
            try lock(0o644, 0o755)
            panel.addSheet?.cancel()

            // The brief changed under the panel: the delete fails. Delete's
            // action itself: a click runs the loop, where a quick write ends.
            try "- Added by hand.\nShip small PRs.\n".write(to: brief, atomically: true, encoding: .utf8)
            let toasts = shell.toastGeneration
            panel.deleteSelected()
            XCTAssertTrue(panel.isWriting)
            harness.perform([SidebarView.spaceSettingsTitle], in: shell.sidebar.spacePickerMenu())
            XCTAssertEqual(shell.spaceSettings?.spaceID, second.id)
            XCTAssertEqual(refusals.count, 2)
            harness.waitUntil("the write's end, said") { shell.toastGeneration > toasts }
            XCTAssertEqual(shell.toast?.message, "brief.md changed since the panel read it: look again and retry")
            XCTAssertFalse(panel.isWriting)
        }
    }

    /// The brief's tab follows the file while nothing is typed; with text
    /// typed, Save asks before replacing what an agent wrote.
    func testTheBriefTabFollowsTheFileUntilTextIsTyped() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let space = try anchoredSpace(harness)
            let brief = try XCTUnwrap(SpaceBrief.briefURL(spaceID: space.id))
            try FileManager.default.createDirectory(at: brief.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "First rule.\n".write(to: brief, atomically: true, encoding: .utf8)
            shell.showSpaceSettings(profileID: space.id, tab: .brief)
            let pane = try XCTUnwrap(shell.spaceSettings?.brief)
            var answer = NSApplication.ModalResponse.alertSecondButtonReturn
            pane.askInSheet = { alert, _, reply in
                XCTAssertEqual(alert.messageText, "Replace the brief on disk?")
                XCTAssertTrue(alert.informativeText.contains("discards"))
                XCTAssertEqual(alert.buttons.first?.hasDestructiveAction, true)
                reply(answer)
            }
            XCTAssertEqual(pane.textView.string, "First rule.\n")
            XCTAssertFalse(pane.saveButton.isEnabled, "nothing to save")

            try "Agent's rule.\n".write(to: brief, atomically: true, encoding: .utf8)
            pane.checkDisk()
            XCTAssertEqual(pane.textView.string, "Agent's rule.\n")

            pane.textView.string = "Mine.\n"
            pane.textDidChange(Notification(name: NSText.didChangeNotification))
            try "Agent again.\n".write(to: brief, atomically: true, encoding: .utf8)
            pane.statusLabel.font = .systemFont(ofSize: 24)
            pane.checkDisk()
            pane.view.layoutSubtreeIfNeeded()
            XCTAssertTrue(pane.statusLabel.stringValue.contains("Revert discards"))
            XCTAssertGreaterThan(pane.statusLabel.frame.height, 40)
            XCTAssertFalse(pane.statusLabel.isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(pane.statusLabel.visibleRect.contains(pane.statusLabel.bounds))
            XCTAssertEqual(pane.textView.string, "Mine.\n", "typed text stays")
            XCTAssertFalse(pane.save(), "Keep Editing")
            XCTAssertEqual(try String(contentsOf: brief, encoding: .utf8), "Agent again.\n")
            answer = .alertFirstButtonReturn
            XCTAssertFalse(pane.save(), "asked first; Replace writes")
            XCTAssertEqual(try String(contentsOf: brief, encoding: .utf8), "Mine.\n")
            XCTAssertFalse(pane.isDirty)

            pane.textView.string = "Thrown away.\n"
            pane.textDidChange(Notification(name: NSText.didChangeNotification))
            pane.revertButton.performClick(nil)
            XCTAssertEqual(pane.textView.string, "Mine.\n")
        }
    }
}
