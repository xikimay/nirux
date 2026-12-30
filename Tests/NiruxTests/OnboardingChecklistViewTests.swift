import AppKit
import XCTest
@testable import Nirux
import NiruxCore

@MainActor
final class OnboardingChecklistViewTests: XCTestCase {
    private func checklist(agents: Bool, skills: AgentSkillsStatus) -> OnboardingChecklist {
        OnboardingChecklist(
            agents: AgentCLIAvailability(claudePath: agents ? "/usr/local/bin/claude" : nil, codexPath: nil),
            skills: skills,
            hooks: AgentHooksStatus(claude: true, codex: true, installsHooks: true)
        )
    }

    private func buttons(in view: NSView) -> [OnboardingChecklistButton] {
        view.subviews.compactMap { $0 as? OnboardingChecklistButton }
    }

    private func button(_ label: String, in view: NSView) throws -> OnboardingChecklistButton {
        try XCTUnwrap(buttons(in: view).first { $0.accessibilityLabel() == label }, label)
    }

    func testCardOffersTheActionsOfUnfinishedSteps() throws {
        let card = OnboardingChecklistView()
        var actions: [OnboardingChecklistAction] = []
        card.onAction = { actions.append($0) }
        card.update(checklist: checklist(agents: false, skills: .missing), width: 244)

        XCTAssertGreaterThan(card.height, 200)
        XCTAssertEqual(card.frame.size, NSSize(width: 244, height: card.height))
        for subview in card.subviews {
            XCTAssertLessThanOrEqual(subview.frame.maxX, 244, "\(subview) overflows the card")
            XCTAssertLessThanOrEqual(subview.frame.maxY, card.height, "\(subview) overflows the card")
        }

        XCTAssertTrue(try button("Install Claude Code", in: card).accessibilityPerformPress())
        XCTAssertTrue(try button("Install", in: card).accessibilityPerformPress())
        XCTAssertTrue(try button("Check again", in: card).accessibilityPerformPress())
        XCTAssertTrue(try button("Hide Getting Started", in: card).accessibilityPerformPress())
        XCTAssertEqual(actions, [.install(.claude), .installSkills, .checkAgain, .close])
        XCTAssertNil(buttons(in: card).first { $0.accessibilityLabel() == "Done" })
    }

    func testCheckAgainAnswersWhenNothingChanged() throws {
        let card = OnboardingChecklistView()
        let unchanged = checklist(agents: false, skills: .installed)
        card.onAction = { _ in card.update(checklist: unchanged, width: 244) }
        card.update(checklist: unchanged, width: 244)
        let checkAgain = try button("Check again", in: card)

        XCTAssertTrue(checkAgain.accessibilityPerformPress())
        XCTAssertTrue(checkAgain.superview === card, "same card: the button stays")
        XCTAssertEqual(checkAgain.displayedTitle, "Not found")
        XCTAssertTrue(card.hasButton(at: card.convert(NSPoint(x: checkAgain.frame.midX, y: checkAgain.frame.midY), to: nil)))
    }

    func testCheckAgainStaysQuietWhenTheCheckFindsAnAgent() throws {
        let card = OnboardingChecklistView()
        card.onAction = { [unowned self] _ in card.update(checklist: checklist(agents: true, skills: .installed), width: 244) }
        card.update(checklist: checklist(agents: false, skills: .installed), width: 244)
        let checkAgain = try button("Check again", in: card)

        XCTAssertTrue(checkAgain.accessibilityPerformPress())
        XCTAssertNil(checkAgain.superview, "the rebuilt card dropped it")
        XCTAssertEqual(checkAgain.displayedTitle, "Check again", "no stale \"Not found\" announcement")
    }

    func testCompletedCardOffersDone() throws {
        let card = OnboardingChecklistView()
        var actions: [OnboardingChecklistAction] = []
        card.onAction = { actions.append($0) }
        card.update(checklist: checklist(agents: true, skills: .installed), width: 244)

        XCTAssertNil(buttons(in: card).first { $0.accessibilityLabel() == "Install" })
        XCTAssertTrue(try button("Done", in: card).accessibilityPerformPress())
        XCTAssertEqual(actions, [.close])
    }

    func testCardRebuildsOnlyWhenContentOrWidthChanges() {
        let card = OnboardingChecklistView()
        let incomplete = checklist(agents: false, skills: .missing)
        card.update(checklist: incomplete, width: 244)
        let firstSubviews = card.subviews.map(ObjectIdentifier.init)

        card.update(checklist: incomplete, width: 244)
        XCTAssertEqual(card.subviews.map(ObjectIdentifier.init), firstSubviews)

        card.update(checklist: checklist(agents: true, skills: .missing), width: 244)
        XCTAssertNotEqual(card.subviews.map(ObjectIdentifier.init), firstSubviews)
    }

    func testSidebarShowsCardUnderTheWorkspaces() throws {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 260, height: 900))
        sidebar.isExpanded = true
        sidebar.update(profiles: [], workspaces: [SidebarTestData.workspace()])
        XCTAssertNil(sidebar.onboardingCardView)

        var received: [OnboardingChecklistAction] = []
        sidebar.onOnboardingAction = { received.append($0) }
        sidebar.onboardingChecklist = checklist(agents: false, skills: .missing)
        let card = try XCTUnwrap(sidebar.onboardingCardView)
        XCTAssertTrue(card.superview === sidebar.contentDocumentView)
        XCTAssertEqual(card.frame.minX, SidebarExpandedMetrics.workspaceInsetX)
        XCTAssertEqual(card.frame.width, 260 - SidebarExpandedMetrics.workspaceInsetX * 2)
        let workspaceCard = try XCTUnwrap(sidebar.hitAreas.first { if case .workspace = $0.region { true } else { false } })
        XCTAssertLessThan(card.frame.maxY, workspaceCard.frame.minY)
        XCTAssertTrue(try button("Install", in: card).accessibilityPerformPress())
        XCTAssertEqual(received, [.installSkills])

        // A heartbeat update with the same data keeps the same card.
        sidebar.update(profiles: [], workspaces: [SidebarTestData.workspace(title: "renamed")])
        XCTAssertTrue(sidebar.onboardingCardView === card)
        XCTAssertTrue(card.superview === sidebar.contentDocumentView)

        sidebar.onboardingChecklist = nil
        XCTAssertNil(sidebar.onboardingCardView)
        XCTAssertNil(card.superview)
    }

    func testRevealWaitsForTheCardWhileTheSidebarOpens() {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
        sidebar.update(profiles: [], workspaces: [SidebarTestData.workspace()])
        sidebar.onboardingChecklist = checklist(agents: false, skills: .missing)
        sidebar.revealOnboardingCard()
        XCTAssertTrue(sidebar.revealsOnboardingCardOnNextBuild, "collapsed: nothing to scroll to yet")

        sidebar.isExpanded = true
        XCTAssertFalse(sidebar.revealsOnboardingCardOnNextBuild, "applied by the first build with the card")
        XCTAssertNotNil(sidebar.onboardingCardView?.superview)

        sidebar.revealOnboardingCard()
        sidebar.onboardingChecklist = nil
        XCTAssertFalse(sidebar.revealsOnboardingCardOnNextBuild)
    }

    func testAnInstallRunsInATerminalOfItsOwnUntilItsAgentStarts() throws {
        let shell = NiruxShellView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        shell.stopHeartbeat()
        var typed: [(ColumnState, String)] = []
        shell.sideEffects.runAgentLaunch = { column, command, _, _, _, _ in typed.append((column, command)) }
        var hooksWritten = 0
        shell.sideEffects.writeAgentHooks = {
            hooksWritten += 1
            return AgentHooksStatus(claude: true, codex: true, installsHooks: true)
        }
        shell.permissionsOnDemand = .fresh
        let first = try XCTUnwrap(shell.activeWorkspace)

        shell.handleOnboardingAction(.install(.commandLineTools))
        XCTAssertEqual(typed.last?.1, "xcode-select --install")
        XCTAssertEqual(hooksWritten, 0, "no agent starts there")
        XCTAssertEqual(shell.activeWorkspace?.title, "Command line tools")

        shell.handleOnboardingAction(.install(.claude))
        let install = try XCTUnwrap(shell.activeWorkspace)
        let column = try XCTUnwrap(typed.last?.0)
        XCTAssertEqual(typed.last?.1, OnboardingInstaller.claude.command(environment: [:]))
        XCTAssertEqual(hooksWritten, 1, "the hooks are there before its agent first runs")
        XCTAssertEqual(install.title, "Claude Code")
        XCTAssertEqual(install.cwd, shell.sideEffects.homeDirectory(), "not in the task on screen")
        XCTAssertTrue(install.columns[install.focusedIndex] === column, "in front")

        waitUntil("the install terminal's shell") { column.pty?.shellPID != nil }
        let shellPID = try XCTUnwrap(column.pty?.shellPID)
        func snapshot(front name: String) -> ProcessSnapshot {
            let front: pid_t = name == "zsh" ? shellPID : 999_999
            return ProcessSnapshot(entries: [
                .init(pid: shellPID, parentPID: 1, processGroupID: shellPID, terminalForegroundProcessGroupID: front,
                      name: "zsh", startedAt: 0, arguments: ["-zsh"]),
                .init(pid: 999_999, parentPID: shellPID, processGroupID: 999_999, terminalForegroundProcessGroupID: front,
                      name: name, startedAt: 0, arguments: name == "2.1.334" ? ["claude"] : [name])
            ])
        }
        shell.openWorkspace(id: first.id)
        shell.install(.claude)
        XCTAssertTrue(shell.activeWorkspace === install, "a second press goes back to it")
        XCTAssertEqual(typed.count, 2, "without typing: the line may still wait for the shell, or follow a draft")
        XCTAssertEqual(shell.workspaces.filter { $0.title == "Claude Code" }.count, 1)

        shell.onboardingState = .pending
        let stale = OnboardingChecklist(
            agents: AgentCLIAvailability(claudePath: "/stale/claude"), skills: .installed,
            hooks: AgentHooksStatus(claude: true, codex: true, installsHooks: true)
        )
        shell.sidebar.onboardingChecklist = stale
        shell.noticeInstalledAgent(snapshot: snapshot(front: "zsh"))
        XCTAssertEqual(shell.sidebar.onboardingChecklist, stale, "still installing")

        // A native Claude Code's process is named after its version.
        shell.noticeInstalledAgent(snapshot: snapshot(front: "2.1.334"))
        XCTAssertNotEqual(shell.sidebar.onboardingChecklist, stale, "Getting Started looked again")
        XCTAssertNil(shell.installTerminals.object(forKey: "claude"))
    }
}

extension OnboardingChecklistViewTests {
    func testACancelledSignInRunsAgainOnceItsShellIsBack() throws {
        let shell = NiruxShellView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        shell.stopHeartbeat()
        var typed: [ColumnState] = []
        shell.sideEffects.runAgentLaunch = { column, _, _, _, _, _ in typed.append(column) }
        shell.install(.gitHub)
        let column = try XCTUnwrap(typed.first)
        waitUntil("the terminal's shell") { column.pty?.shellPID != nil }
        let shellPID = try XCTUnwrap(column.pty?.shellPID)
        func snapshot(front: pid_t) -> ProcessSnapshot {
            ProcessSnapshot(entries: [
                .init(pid: shellPID, parentPID: 1, processGroupID: shellPID, terminalForegroundProcessGroupID: front,
                      name: "zsh", startedAt: 0, arguments: ["-zsh"]),
                .init(pid: 999_999, parentPID: shellPID, processGroupID: 999_999, terminalForegroundProcessGroupID: front,
                      name: "gh", startedAt: 0, arguments: ["gh"])
            ])
        }
        shell.install(.gitHub, snapshot: snapshot(front: shellPID))
        XCTAssertEqual(typed.count, 1, "its line may still wait for the shell")
        shell.noticeInstalledAgent(snapshot: snapshot(front: 999_999))
        shell.install(.gitHub, snapshot: snapshot(front: 999_999))
        XCTAssertEqual(typed.count, 1, "gh waits for the user there")
        shell.install(.gitHub, snapshot: snapshot(front: shellPID))
        XCTAssertEqual(typed.count, 2)
        shell.install(.gitHub, snapshot: snapshot(front: shellPID))
        XCTAssertEqual(typed.count, 2, "the new terminal hasn't run yet")
    }
}

enum SidebarTestData {
    static func workspace(title: String = "ws 1") -> WorkspaceInfo {
        WorkspaceInfo(
            id: "ws-1", index: 0, title: title, profileID: WorkspaceProfile.defaultID,
            isInactive: false, columnCount: 1, focusedColumn: 0, gitBranch: nil,
            notification: nil, isActive: true,
            columns: [
                ColumnInfo(
                    index: 0, processName: "zsh", abbreviatedCwd: "~", isFocused: true,
                    isWebView: false, webTitle: nil, terminalTitle: nil, agentStatus: .idle,
                    isEditor: false, editorFileName: nil
                )
            ],
            prInfo: nil, diffStats: nil, purpose: nil, nextStep: nil, blocker: nil,
            phase: .active, lastSummary: nil, lastActivityAt: nil
        )
    }
}

// MARK: - The first-run screen

extension OnboardingChecklistViewTests {
    private func scan(agents: [FirstRunScan.Agent] = [.claude, .codex], conversations: Int = 3, running: Int = 2) -> FirstRunScan {
        let roots = ["/Users/me/code/app", "/Users/me/code/web"]
        let found = (0..<conversations).map { index in
            FirstRunScan.Conversation(
                agent: .claude, sessionID: "s\(index)", transcriptPath: "/t/\(index).jsonl", folder: roots[index % 2],
                folderExists: true, branch: nil, repository: roots[index % 2], title: nil, lastActivity: Date()
            )
        }
        let repositories = conversations == 0 ? [] : roots.map { FirstRunScan.Repository(root: $0, worktrees: []) }
        return FirstRunScan(installedAgents: agents, conversations: found, repositories: repositories, runningAgents: running)
    }

    private func hello(moving: Bool, steps: (@MainActor (CFTimeInterval, @escaping @MainActor () -> Void) -> Void)? = nil) -> FirstRunHelloView {
        let hello = FirstRunHelloView(moves: { moving }, afterCommit: steps ?? { _, step in step() })
        hello.frame = NSRect(x: 0, y: 0, width: 900, height: 640)
        hello.layoutSubtreeIfNeeded()
        return hello
    }

    private func layers(of view: NSView) -> [CALayer] {
        func all(_ layer: CALayer) -> [CALayer] { [layer] + (layer.sublayers ?? []).flatMap(all) }
        return view.layer.map(all) ?? []
    }

    func testTheFirstRunScreenShowsWhatTheScanFound() throws {
        let hello = hello(moving: false)
        var continued = 0
        hello.onContinue = { continued += 1 }
        hello.arrive()
        XCTAssertEqual(hello.rows.map(\.icon.state), Array(repeating: .scanning, count: 4))
        XCTAssertEqual(hello.rows.map(\.valueText), ["", "", "", ""], "nothing claimed before the scan answers")

        hello.show(scan())

        XCTAssertEqual(hello.rows.map(\.valueText), ["Claude Code · Codex", "3 in the last 7 days", "app web", "● ● 2 agents"])
        XCTAssertEqual(hello.rows.map(\.icon.state), Array(repeating: .found, count: 4))
        XCTAssertEqual(hello.progress.fraction, 1)
        XCTAssertFalse(hello.footer.isHidden)
        for view in [hello.mark, hello.heading, hello.progress, hello.footer] + hello.rows as [NSView] {
            XCTAssertTrue(hello.bounds.contains(view.frame), "\(view) leaves the screen")
        }
        for row in hello.rows {
            for chip in row.chips { XCTAssertGreaterThanOrEqual(chip.frame.minX, 0, "\(chip.title) overflows its row") }
        }
        XCTAssertTrue(hello.continueButton.accessibilityPerformPress())
        XCTAssertEqual(continued, 1)
    }

    /// Under a toolbar, in the shortest window and a tall one: Continue
    /// and the rows stay in sight, the mark only where there is room.
    func testTheFirstRunScreenKeepsContinueInSightAtAnySize() {
        let hello = hello(moving: false)
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.toolbar = NSToolbar(identifier: "test")
        window.toolbarStyle = .unified
        window.contentView = hello
        hello.arrive()
        hello.show(scan())
        for (size, showsMark) in [(NSSize(width: 600, height: 400), false), (NSSize(width: 1200, height: 800), true)] {
            window.setFrame(NSRect(origin: .zero, size: size), display: false)
            hello.layoutSubtreeIfNeeded()
            let visible = hello.convert(window.contentLayoutRect, from: nil)
            XCTAssertLessThan(visible.height, size.height, "a title bar above")
            let button = hello.continueButton.convert(hello.continueButton.bounds, to: hello)
            XCTAssertTrue(visible.contains(button), "Continue out of sight at \(size)")
            XCTAssertTrue(visible.contains(hello.heading.frame), "the heading under the toolbar at \(size)")
            XCTAssertLessThanOrEqual(hello.rows.last?.frame.maxY ?? .infinity, hello.footer.frame.minY, "rows over Continue at \(size)")
            XCTAssertEqual(hello.mark.alphaValue, showsMark ? 1 : 0, "the mark at \(size)")
            if showsMark { XCTAssertLessThanOrEqual(hello.mark.frame.maxY, hello.heading.frame.minY) }
        }
    }

    private static func key(_ characters: String, code: UInt16, in window: NSWindow, isARepeat: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: isARepeat, keyCode: code
        ))
    }

    func testTheFirstRunScreenOnAnEmptyMac() {
        let hello = hello(moving: false)
        hello.arrive()
        hello.show(scan(agents: [], conversations: 0, running: 0))
        XCTAssertEqual(hello.rows.map(\.valueText), ["None yet", "None yet", "None yet", "None"])
        XCTAssertEqual(hello.rows.map(\.icon.state), Array(repeating: .empty, count: 4))
        XCTAssertFalse(hello.footer.isHidden, "Continue leads on to Getting Started")
    }

    func testTheFirstRunScreenShowsTheRepositoriesThatFitAndCountsTheRest() {
        func repositories(_ names: [String]) -> String {
            let hello = hello(moving: false)
            hello.arrive()
            var found = scan()
            found.repositories = names.map { FirstRunScan.Repository(root: "/code/\($0)", worktrees: []) }
            hello.show(found)
            let row = hello.rows[FirstRunHelloView.Row.repositories.rawValue]
            let label = row.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "Repositories" }
            for chip in row.chips {
                XCTAssertGreaterThan(chip.frame.minX, label?.frame.maxX ?? 0, "\(chip.title) covers the row's name")
                XCTAssertLessThanOrEqual(chip.frame.width, FirstRunChip.maxWidth)
            }
            return row.valueText
        }
        XCTAssertEqual(repositories(["a", "b", "c", "d", "e"]), "a b c +2")
        let long = ["customer-billing-service", "internal-analytics-dashboard", "mobile-app-react-native"]
        XCTAssertEqual(repositories(long), "customer-billing-service +2", "long names: as many as fit")
    }

    func testOnlyConversationsCountAsRunningAgents() {
        XCTAssertTrue(FirstRunScan.isInteractiveAgent(name: "claude", arguments: ["claude", "--resume"]))
        XCTAssertTrue(FirstRunScan.isInteractiveAgent(name: "claude", arguments: []), "arguments unreadable: its name says")
        XCTAssertTrue(FirstRunScan.isInteractiveAgent(name: "node", arguments: ["node", "/usr/local/lib/node_modules/@openai/codex/bin/codex"]))
        XCTAssertFalse(FirstRunScan.isInteractiveAgent(name: "claude", arguments: ["claude", "-p", "name this"]))
        XCTAssertFalse(FirstRunScan.isInteractiveAgent(name: "codex", arguments: ["codex", "exec", "review"]))
        XCTAssertFalse(FirstRunScan.isInteractiveAgent(name: "node", arguments: ["node", "/srv/app.js"]))
        XCTAssertFalse(FirstRunScan.isInteractiveAgent(name: "gemini", arguments: ["gemini"]), "an agent the screen doesn't name")

        let codex = ["node", "/opt/homebrew/bin/codex"]
        XCTAssertEqual(FirstRunScan.runningAgents(in: [
            (3, "node", codex), (3, "codex", ["codex"]),
            (5, "2.1.334", ["claude"]),
            (-1, "claude", ["claude", "--input-format", "stream-json"]),
            (-1, "codex", ["codex", "app-server"]),
            (7, "claude", ["claude", "-p", "name this"])
        ]), 2, "a wrapper and its agent are one; no terminal, no conversation")
    }

    func testTheFirstRunScreenMovesOnlyWithMotionAndEndsOnDeadlines() throws {
        var steps: [(CFTimeInterval, @MainActor () -> Void)] = []
        let moving = hello(moving: true) { steps.append(($0, $1)) }
        moving.arrive()
        XCTAssertNotNil(moving.heading.layer?.animation(forKey: "arrive"))
        XCTAssertTrue(moving.footer.isHidden, "Continue arrives after the rows")
        moving.show(scan())
        XCTAssertEqual(moving.rows.map(\.icon.state), Array(repeating: .scanning, count: 4), "each row answers on its deadline")

        while !steps.isEmpty {
            steps.sort { $0.0 < $1.0 }
            steps.removeFirst().1()
        }
        XCTAssertEqual(moving.rows.map(\.valueText), ["Claude Code · Codex", "3 in the last 7 days", "app web", "● ● 2 agents"])
        XCTAssertEqual(moving.rows.map(\.icon.state), Array(repeating: .found, count: 4))
        XCTAssertFalse(moving.footer.isHidden)

        let still = hello(moving: false)
        still.arrive()
        still.show(scan())
        XCTAssertEqual(layers(of: still).flatMap { $0.animationKeys() ?? [] }, [], "nothing moves without motion")
    }

    /// Conversations found: "Review Import…" leads, with Return and the
    /// keyboard, Continue quiet beside it. None found, or no list to open:
    /// Continue alone.
    func testTheFirstRunScreenOffersWhatItFound() throws {
        let hello = hello(moving: false)
        let window = NSWindow(contentRect: hello.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hello
        window.makeFirstResponder(hello)
        var imported: [Int] = []
        var continued = 0
        hello.onImport = { imported.append($0.conversations.count) }
        hello.onContinue = { continued += 1 }
        hello.arrive()
        XCTAssertTrue(window.firstResponder === hello.continueButton, "Continue alone until the scan answers")

        hello.show(scan())
        XCTAssertTrue(hello.importButton.superview === hello.footer)
        XCTAssertTrue(window.firstResponder === hello.importButton, "the keyboard follows")
        XCTAssertEqual(hello.continueButton.kind, .secondary)
        XCTAssertEqual(hello.continueButton.keyEquivalent, "")
        XCTAssertLessThan(hello.continueButton.frame.maxX, hello.importButton.frame.minX)
        XCTAssertEqual(hello.importButton.frame.maxX, hello.footer.bounds.maxX)
        hello.keyDown(with: try Self.key("\r", code: 0x24, in: window))
        XCTAssertEqual(imported, [3], "Return opens the list of what the screen found")
        XCTAssertTrue(hello.continueButton.accessibilityPerformPress())
        XCTAssertEqual(continued, 1)

        for (offers, conversations) in [(true, 0), (false, 3)] {
            let other = self.hello(moving: false)
            if offers { other.onImport = { _ in XCTFail("nothing to see") } }
            other.arrive()
            other.show(scan(conversations: conversations))
            XCTAssertNil(other.importButton.superview)
            XCTAssertTrue(other.defaultButton === other.continueButton)
            XCTAssertEqual(other.continueButton.kind, .primary)
        }
    }

    /// No conversation, and the agent tasks start with: three ways to a
    /// project take the rows' place, Return on the first. The project's
    /// tasks come checked; Launch says how many it starts, disabled at none.
    /// Started ones leave the list; one that can't start stops there, with
    /// why.
    func testTheFirstRunScreenStartsFromScratch() throws {
        let missing = hello(moving: false)
        missing.onPickProject = { _ in }
        missing.taskAgent = .claude
        missing.arrive()
        missing.show(scan(agents: [.codex], conversations: 0, running: 0))
        XCTAssertTrue(missing.defaultButton === missing.continueButton, "Getting Started installs the agent first")
        XCTAssertTrue(missing.tileList.isHidden)

        let hello = hello(moving: false)
        var picked: [FirstRunHelloView.Way] = []
        hello.onPickProject = { picked.append($0) }
        hello.taskAgent = .claude
        hello.arrive()
        hello.show(scan(agents: [.claude], conversations: 0, running: 0))
        XCTAssertEqual(hello.subtitle.stringValue, FirstRunHelloView.waysLine)
        XCTAssertTrue(hello.rows.allSatisfy(\.isHidden), "the tiles in their place")
        XCTAssertFalse(hello.tileList.isHidden)
        XCTAssertEqual(hello.tiles.map { $0.accessibilityLabel() }, ["Open a Folder…", "Clone from GitHub…", "New Project…"])
        XCTAssertTrue(hello.defaultButton === hello.tiles[0])
        XCTAssertEqual(hello.continueButton.kind, .secondary)
        // A held Return presses nothing, through keyDown or a key
        // equivalent; a fresh one does, through either.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hello
        let held = try Self.key("\r", code: 0x24, in: window, isARepeat: true)
        hello.keyDown(with: held)
        XCTAssertTrue(hello.performKeyEquivalent(with: held))
        XCTAssertEqual(picked, [])
        XCTAssertTrue(hello.performKeyEquivalent(with: try Self.key("\r", code: 0x24, in: window)))
        hello.keyDown(with: try Self.key("\r", code: 0x24, in: window))
        hello.tiles[2].performClick(nil)
        hello.tiles[1].performClick(nil)
        XCTAssertEqual(picked, [.folder, .folder, .newProject, .gitHub])

        let cloning = BoundedProcess.Cancellation()
        hello.awaitProject("/Users/me/Developer/Widget", doing: "cloning acme/Widget into ~/Developer", making: cloning)
        XCTAssertEqual(hello.subtitle.stringValue, "Cloning acme/Widget into ~/Developer…")
        XCTAssertEqual(hello.awaitedProject, "/Users/me/Developer/Widget")
        XCTAssertTrue(hello.tileList.isHidden)
        XCTAssertFalse(hello.launchButton.isEnabled)
        hello.projectFailed("~/Developer/Widget already exists")
        XCTAssertNil(hello.awaitedProject)
        XCTAssertTrue(hello.defaultButton === hello.tiles[0], "another way can be taken")
        XCTAssertEqual(hello.message.stringValue, "~/Developer/Widget already exists")

        hello.readingProject(named: "shop", reading: BoundedProcess.Cancellation())
        XCTAssertEqual(hello.subtitle.stringValue, "Reading shop…")
        XCTAssertTrue(hello.rows.allSatisfy(\.isHidden))
        XCTAssertTrue(hello.defaultButton === hello.launchButton)
        XCTAssertFalse(hello.launchButton.isEnabled, "nothing to launch while it reads")

        var launched: [[String]] = []
        hello.onLaunch = { launched.append($0.map(\.title)) }
        let issue = TaskSuggestion(title: "#7 Login fails", description: "Login fails (#7)")
        let todo = TaskSuggestion(title: "TODO: Empty carts", description: "Empty carts")
        hello.showFirstTasks([.explainProject, issue, todo], readOnlyMode: "plan mode")
        XCTAssertEqual(hello.subtitle.stringValue, "First tasks for shop")
        XCTAssertEqual(hello.launchButton.title, "Launch 3")
        hello.taskRows[1].checkbox.performClick(nil)
        XCTAssertEqual(hello.launchButton.title, "Launch 2")
        for row in hello.taskRows where row.isChecked { row.checkbox.performClick(nil) }
        XCTAssertEqual(hello.launchButton.title, "Launch")
        XCTAssertFalse(hello.launchButton.isEnabled)
        hello.keyDown(with: try Self.key("\r", code: 0x24, in: window))
        XCTAssertEqual(launched, [], "none checked, none started")

        hello.taskRows[0].checkbox.performClick(nil)
        hello.taskRows[2].checkbox.performClick(nil)
        XCTAssertTrue(window.makeFirstResponder(hello.taskRows[0].checkbox))
        hello.keyDown(with: held)
        XCTAssertTrue(hello.performKeyEquivalent(with: held))
        XCTAssertEqual(launched, [], "a held Return starts nothing")
        hello.keyDown(with: try Self.key("\r", code: 0x24, in: window))
        XCTAssertEqual(launched, [["Explain this project", "TODO: Empty carts"]], "the checked ones, in order")
        XCTAssertEqual(hello.launchButton.title, "Starting…")
        XCTAssertTrue(window.firstResponder === hello, "the keyboard on a row stays on the screen while they start")
        XCTAssertFalse(hello.continueButton.isEnabled, "the screen waits for how it went")
        hello.started(.explainProject)
        XCTAssertEqual(hello.taskRows.map(\.suggestion), [issue, todo])

        hello.launchFailed("Couldn’t fetch origin/main: offline")
        XCTAssertTrue(window.firstResponder === hello.launchButton, "then on Launch")
        XCTAssertEqual(hello.message.stringValue, "Couldn’t fetch origin/main: offline")
        XCTAssertFalse(hello.message.isHidden)
        XCTAssertEqual(hello.launchButton.title, "Launch 1")
        XCTAssertTrue(hello.continueButton.isEnabled)
        hello.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(hello.taskList.frame.maxY, hello.message.frame.minY)
        XCTAssertLessThanOrEqual(hello.message.frame.maxY, hello.footer.frame.minY)
        XCTAssertTrue(hello.bounds.contains(hello.footer.frame))

        hello.projectFailed("“notes” isn’t in a git repository: pick a repository.")
        XCTAssertTrue(hello.defaultButton === hello.tiles[0], "another way can be taken")
        XCTAssertEqual(hello.subtitle.stringValue, FirstRunHelloView.waysLine)
        XCTAssertTrue(hello.taskList.isHidden)
        hello.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(hello.tileList.frame.maxY, hello.message.frame.minY)

        // The keyboard follows: from a pressed tile to the screen while
        // Launch waits, then to Launch.
        let keyWindow = window
        XCTAssertTrue(keyWindow.makeFirstResponder(hello.tiles[2]))
        hello.readingProject(named: "notes", reading: BoundedProcess.Cancellation())
        XCTAssertTrue(keyWindow.firstResponder === hello)
        hello.showFirstTasks([.explainProject], readOnlyMode: nil)
        XCTAssertTrue(keyWindow.firstResponder === hello.launchButton)
        XCTAssertTrue(keyWindow.makeFirstResponder(hello.taskRows[0].checkbox))
        hello.readingProject(named: "shop", reading: BoundedProcess.Cancellation())
        XCTAssertTrue(keyWindow.firstResponder === hello, "from a row that goes to the screen")

        // The screen leaving stops a clone it waits for.
        hello.awaitProject("/Users/me/Developer/Widget", doing: "cloning acme/Widget into ~/Developer", making: cloning)
        hello.leave()
        XCTAssertTrue(cloning.isCancelled)
    }

    /// The list opens on the screen's scan: nothing is scanned twice.
    func testSeeWhatIFoundOpensTheImportListOfTheScreensScan() throws {
        let shell = NiruxShellView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        shell.stopHeartbeat()
        shell.sideEffects.reducesMotion = { true }
        shell.sideEffects.afterCommit = { _, step in step() }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("hello-\(UUID().uuidString)").path
        shell.sideEffects.homeDirectory = { home }
        shell.sideEffects.firstRunScan = { [unowned self] _, found in found(scan()) }
        let window = NSWindow(contentRect: shell.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = shell
        shell.decideOnboardingChecklist(persisted: nil, hasUnreadableState: false)
        shell.showFirstRunHelloIfDue()
        let hello = try XCTUnwrap(shell.firstRunHello)

        XCTAssertTrue(hello.importButton.accessibilityPerformPress())
        XCTAssertNil(shell.firstRunHello)
        let panel = try XCTUnwrap(shell.conversationImportPanel)
        waitUntil("the list") { panel.isLoaded }
        XCTAssertEqual(panel.sections.flatMap(\.rows).count, 3, "an empty home scanned again would list none")

        // A Return held from the screen opens nothing; a fresh one opens.
        // Made key, the sheet's default button takes Return, as on screen.
        var opened: [[String]] = []
        panel.onImport = { opened.append($0) }
        XCTAssertFalse(panel.checkedIDs.isEmpty, "preselected")
        let sheet = try XCTUnwrap(panel.panel)
        sheet.makeKeyAndOrderFront(nil)
        let held = try Self.key("\r", code: 0x24, in: sheet, isARepeat: true)
        XCTAssertTrue(sheet.performKeyEquivalent(with: held))
        XCTAssertEqual(opened, [])
        XCTAssertNotNil(shell.conversationImportPanel)
        XCTAssertTrue(sheet.performKeyEquivalent(with: try Self.key("\r", code: 0x24, in: sheet)))
        XCTAssertEqual(opened.count, 1)
        XCTAssertNil(shell.conversationImportPanel)
    }

    func testAFreshInstallOpensOnTheFirstRunScreen() throws {
        let shell = NiruxShellView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        shell.stopHeartbeat()
        shell.sideEffects.reducesMotion = { true }
        shell.sideEffects.afterCommit = { _, step in step() }
        var scans = 0
        shell.sideEffects.firstRunScan = { [unowned self] _, found in
            scans += 1
            found(scan())
        }

        let notClosed = PersistedState(
            workspaces: [], activeWorkspaceIndex: 0, settings: PersistedSettings(onboardingChecklist: .pending)
        )
        shell.decideOnboardingChecklist(persisted: notClosed, hasUnreadableState: false)
        shell.showFirstRunHelloIfDue()
        XCTAssertNil(shell.firstRunHello, "a user who never closed Getting Started isn't new")
        shell.decideOnboardingChecklist(persisted: nil, hasUnreadableState: true)
        shell.showFirstRunHelloIfDue()
        XCTAssertNil(shell.firstRunHello, "state it can't read isn't a fresh install")

        shell.decideOnboardingChecklist(persisted: nil, hasUnreadableState: false)
        shell.showFirstRunHelloIfDue()
        let hello = try XCTUnwrap(shell.firstRunHello)
        XCTAssertTrue(hello.superview === shell)
        XCTAssertTrue(shell.subviews.last === hello, "over everything")
        XCTAssertEqual(hello.frame, shell.bounds)
        XCTAssertEqual(hello.rows.map(\.icon.state), Array(repeating: .found, count: 4))
        shell.showFirstRunHelloIfDue()
        XCTAssertEqual(scans, 1, "once per launch")

        XCTAssertTrue(hello.continueButton.accessibilityPerformPress())
        XCTAssertEqual(hello.continueButton.keyEquivalent, "", "a second Return reaches the terminal")
        XCTAssertNil(shell.firstRunHello)
        XCTAssertNil(hello.superview, "gone at once without motion")
        XCTAssertEqual(shell.onboardingState, .pending, "Getting Started stays for what's left to set up")
        XCTAssertTrue(shell.isSidebarExpanded)
    }

    func testTheFirstRunScreenHoldsTheKeyboardUntilContinue() throws {
        let shell = NiruxShellView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        shell.stopHeartbeat()
        shell.sideEffects.reducesMotion = { true }
        shell.sideEffects.afterCommit = { _, step in step() }
        shell.sideEffects.firstRunScan = { _, _ in }
        let window = NSWindow(contentRect: shell.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = shell
        shell.decideOnboardingChecklist(persisted: nil, hasUnreadableState: false)
        shell.showFirstRunHelloIfDue()
        let hello = try XCTUnwrap(shell.firstRunHello)
        XCTAssertTrue(window.firstResponder === hello.continueButton, "Continue shows at once without motion, with the keyboard")
        shell.focusActiveTerminal(in: window)
        XCTAssertTrue(window.firstResponder === hello.continueButton, "nothing behind takes it back")
        let app = NiruxApp()
        app.shell = shell
        app.mainWindow = window
        let letter = try Self.key("a", code: 0x00, in: window)
        XCTAssertTrue(app.routeMainWindowKey(letter) === letter, "the app's key monitor sent a key to the terminal behind")

        window.firstResponder?.keyDown(with: try Self.key("\r", code: 0x24, in: window))
        XCTAssertNil(shell.firstRunHello, "Return is Continue")
        XCTAssertFalse(shell.isOverlayActive, "keys go to the terminal again")
        let terminal = try XCTUnwrap(shell.activeWorkspace?.columns.first?.terminalView)
        XCTAssertTrue(window.firstResponder === terminal, "the terminal behind has it again")
    }

    func testTheFirstRunScreenFadesAwayOnItsDeadlineAndLetsClicksThrough() throws {
        let shell = NiruxShellView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        shell.stopHeartbeat()
        shell.sideEffects.reducesMotion = { false }
        var steps: [(CFTimeInterval, @MainActor () -> Void)] = []
        shell.sideEffects.afterCommit = { steps.append(($0, $1)) }
        shell.sideEffects.firstRunScan = { [unowned self] _, found in found(scan()) }
        func runSteps() {
            while !steps.isEmpty {
                steps.sort { $0.0 < $1.0 }
                steps.removeFirst().1()
            }
        }
        shell.decideOnboardingChecklist(persisted: nil, hasUnreadableState: false)
        shell.showFirstRunHelloIfDue()
        let hello = try XCTUnwrap(shell.firstRunHello)
        XCTAssertTrue(hello.rows.allSatisfy { $0.isHidden }, "nothing shows before the first frame")
        hello.keyDown(with: try Self.key("\r", code: 0x24, in: NSWindow()))
        XCTAssertNotNil(shell.firstRunHello, "Return waits for Continue")
        runSteps()
        XCTAssertEqual(hello.rows.map(\.icon.state), Array(repeating: .found, count: 4))
        let middle = NSPoint(x: hello.bounds.midX, y: hello.bounds.midY)
        XCTAssertNotNil(hello.hitTest(middle), "the window behind is out of reach")

        XCTAssertTrue(hello.continueButton.accessibilityPerformPress())
        XCTAssertNil(shell.firstRunHello)
        XCTAssertTrue(hello.superview === shell, "fading")
        XCTAssertNil(hello.hitTest(middle), "clicks pass while it fades")
        runSteps()
        XCTAssertNil(hello.superview, "gone on its deadline")
    }
}
