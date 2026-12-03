import AppKit
import XCTest
@testable import Nirux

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
        shell.sideEffects.launchAgent = { typed.append(($0, $1)) }
        let first = try XCTUnwrap(shell.activeWorkspace)

        shell.handleOnboardingAction(.install(.commandLineTools))
        XCTAssertEqual(typed.last?.1, "xcode-select --install")
        XCTAssertEqual(shell.activeWorkspace?.title, "Command line tools")

        shell.handleOnboardingAction(.install(.claude))
        let install = try XCTUnwrap(shell.activeWorkspace)
        let column = try XCTUnwrap(typed.last?.0)
        XCTAssertEqual(typed.last?.1, OnboardingInstaller.claude.command)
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
        shell.install(.claude, snapshot: snapshot(front: "curl"))
        XCTAssertTrue(shell.activeWorkspace === install, "a second press goes back to it")
        XCTAssertEqual(typed.count, 2, "and leaves the running installer alone")
        shell.install(.claude, snapshot: snapshot(front: "zsh"))
        XCTAssertTrue(typed.count == 3 && typed.last?.0 === column, "an installer that ended runs again there")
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
