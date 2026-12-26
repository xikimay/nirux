import AppKit
import XCTest
@testable import Nirux

/// The button at the right of a row's sentence, and the menus that hold all the row offers.
@MainActor
final class SidebarRowOfferTests: XCTestCase {
    private typealias Metrics = SidebarExpandedMetrics

    private func column(_ index: Int = 0, _ status: AgentStatus = .idle, reason: AgentAttentionReason? = nil, stuck: SidebarStuckState? = nil) -> ColumnInfo {
        ColumnInfo(
            index: index, processName: "claude", abbreviatedCwd: "~/app", isFocused: false, isWebView: false,
            webTitle: nil, terminalTitle: nil, agentStatus: status, isEditor: false, editorFileName: nil,
            attentionReason: reason, stuck: stuck
        )
    }

    private func task(
        _ columns: [ColumnInfo], pr: PRInfo? = nil, cleanup: MergedCleanupOffer? = nil, isOpen: Bool = false, overBudget: Bool = false
    ) -> WorkspaceInfo {
        var info = WorkspaceInfo(
            id: "ws", index: 4, title: "Fix login", profileID: WorkspaceProfile.defaultID, isInactive: false,
            columnCount: columns.count, focusedColumn: 0, gitBranch: "fix/login", notification: nil, isActive: isOpen,
            columns: columns, prInfo: pr, diffStats: nil, purpose: nil, nextStep: nil, blocker: nil, phase: .active,
            lastSummary: nil, lastActivityAt: Date().timeIntervalSince1970 - 720, mergedCleanup: cleanup
        )
        if overBudget {
            info.usage = SidebarTaskUsage(UsageReport(sessions: [UsageSession(
                key: UsageSessionKey(.claude, "s"), attribution: UsageAttribution(spaceID: "space", taskID: "ws"),
                events: [UsageEvent(timestamp: 0, model: "claude-opus-5-5", counts: TokenCounts(input: 9_000_000))]
            )], now: 1), taskID: "ws", budget: 1_000_000)
        }
        return info
    }

    private func pullRequest(_ state: GitHub.PullRequestState, ci: String? = nil) -> PRInfo {
        PRInfo(
            number: 39, state: state, isDraft: false, ciStatus: ci,
            checks: [GitHub.Check(name: "test", workflowName: "Tests", result: .failure, startedAt: nil, url: "https://ci.test/8")],
            reviewDecision: nil, mergeable: nil, url: "https://example.test/pull/39", additions: nil, deletions: nil, changedFiles: nil
        )
    }

    private var silent: ColumnInfo { column(stuck: .silent(duration: "12m", since: 100, interruptible: true)) }
    private var finished: ColumnInfo { column(0, .needsAttention, reason: .turnFinished) }

    private func layout(_ info: WorkspaceInfo, width: CGFloat = 260) -> SidebarCardLayout {
        SidebarCardLayout(workspace: info, sidebarWidth: width, now: Date())
    }

    private func sidebar(_ info: WorkspaceInfo) -> SidebarView {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
        sidebar.isExpanded = true
        sidebar.workspaceIndexForID = { $0 == info.id ? info.index : nil }
        sidebar.update(profiles: [], workspaces: [info])
        return sidebar
    }

    private func titles(_ menu: NSMenu) -> [String] { menu.items.map { $0.isSeparatorItem ? "—" : $0.title } }

    func testTheButtonIsWhatIsNeededElseALinkForWhatCanWait() throws {
        let interrupt = try XCTUnwrap(layout(task([silent])).corner)
        XCTAssertEqual(interrupt.title, "Interrupt")
        XCTAssertTrue(interrupt.isNeeded)
        XCTAssertFalse(interrupt.hidesUntilHover)
        XCTAssertEqual(layout(task([silent], overBudget: true)).corner?.title, "Choose…", "several choices")

        let merged = pullRequest(.merged)
        let cleanUp = try XCTUnwrap(layout(task([column()], pr: merged, cleanup: .available)).corner)
        XCTAssertEqual(cleanUp.title, "Clean up")
        XCTAssertTrue(cleanUp.hidesUntilHover)
        XCTAssertEqual(layout(task([column()], pr: merged, cleanup: .available, isOpen: true)).corner?.hidesUntilHover, false)
        XCTAssertEqual(layout(task([silent], pr: merged, cleanup: .available)).corner?.title, "Interrupt", "Clean up can wait")

        XCTAssertEqual(layout(task([column()], pr: pullRequest(.open, ci: "FAILURE"))).corner?.action, .seeCheck(url: "https://ci.test/8"))
        XCTAssertEqual(layout(task([finished])).corner?.action, .seeChanges)
        XCTAssertNil(layout(task([column(0, .working)])).corner)
    }

    /// What the button is for is said, once.
    func testTheSentenceSaysWhyTheRowOffersAChoice() {
        func sentence(_ info: WorkspaceInfo) -> String? { layout(info).sentence?.whole }
        XCTAssertEqual(sentence(task([column()], overBudget: true)), "Over budget")
        XCTAssertEqual(sentence(task([column(0, .working)], overBudget: true)), "Working · over budget")
        XCTAssertEqual(sentence(task([column()], pr: pullRequest(.merged), overBudget: true)), "Merged · over budget")
        XCTAssertEqual(sentence(task([column()], pr: pullRequest(.merged), cleanup: .available)), "Merged · #39", "Clean up can wait")
        XCTAssertEqual(sentence(task([column(stuck: .waitsOnStartup(agent: .claude))])), "Needs you · waits on your shell's startup")
        var heavy = column()
        heavy.contextOffer = ContextOffer(reason: .heavy, contextTokens: 312_000, lastResponseAt: 1)
        XCTAssertNil(sentence(task([heavy])), "it can wait too")
        XCTAssertEqual(sentence(task([heavy], isOpen: true)), "Each message rereads 312k")
    }

    /// A question comes first: the row keeps its own buttons, and the menu the rest.
    func testAnAskingRowOffersTheRestInItsMenu() throws {
        var asking = column(1, .needsAttention, reason: .turnFinished)
        asking.turnQuestion = SidebarTurnQuestion(text: "Merge it?", turnEndedAt: 1, isYesNo: true, columnID: UUID())
        let info = task([column(), asking], overBudget: true)
        XCTAssertNil(layout(info).corner)
        XCTAssertTrue(titles(sidebar(info).workspaceActionMenu(workspaceIndex: 4, columnIndex: nil)).contains("Continue"))
    }

    func testTheMenusHoldAllTheRowOffers() throws {
        let info = task([column()], pr: pullRequest(.merged), cleanup: .available, overBudget: true)
        let sidebar = sidebar(info)
        let menu = sidebar.offersMenu(of: info)
        XCTAssertEqual(titles(menu), ["9.0M used in 7 days · 1.0M limit", "Continue", "Fresh start", "Close…", "—", "Clean up"])
        sidebar.worktreeCleanupOffer = { _ in .suggested }
        let all = titles(sidebar.workspaceActionMenu(workspaceIndex: 4, columnIndex: nil))
        XCTAssertEqual(all.prefix(5), ["9.0M used in 7 days · 1.0M limit", "Continue", "Fresh start", "Close…", "—"])
        XCTAssertTrue(all.contains("Clean Up Worktree…"))
        XCTAssertFalse(all.contains("Clean up"), "once")
    }

    /// The store changes under an open menu: its line does nothing once the row offers something else.
    func testAMenuActsOnlyOnWhatTheRowStillOffers() throws {
        let over = task([column()], overBudget: true)
        let sidebar = sidebar(over)
        var chosen: [String] = []
        sidebar.onBudgetChoice = { chosen.append("\($0) \($1.rawValue)") }
        let menu = sidebar.offersMenu(of: over)
        let freshStart = menu.indexOfItem(withTitle: "Fresh start")
        menu.performActionForItem(at: freshStart)
        XCTAssertEqual(chosen, ["ws freshStart"])
        sidebar.update(profiles: [], workspaces: [task([column(0, .working)], overBudget: true)])
        menu.performActionForItem(at: freshStart)
        XCTAssertEqual(chosen, ["ws freshStart"], "it works again: a fresh start would end its turn")
    }

    func testOnlyASingleArmedClickReleasedOnTheSameButtonActs() {
        func region(_ action: SidebarRowAction?, task: String = "ws", index: Int = 4) -> SidebarHitRegion {
            .offer(workspaceIndex: index, workspaceID: task, action: action)
        }
        let resume = SidebarRowAction.resumeTurn(columnIndex: 0, failedAt: 5)
        func click(_ released: SidebarHitRegion?, count: Int = 1, armedAtPress: Bool = true, armedAtRelease: Bool = true) -> SidebarOfferClick? {
            SidebarView.offerClick(SidebarButtonClick(
                pressed: region(resume), released: released, clickCount: count, armedAtPress: armedAtPress, armedAtRelease: armedAtRelease
            ))
        }
        XCTAssertEqual(click(region(resume, index: 2)), SidebarOfferClick(workspaceID: "ws", action: resume), "wherever its row moved")
        let others = [region(.resumeTurn(columnIndex: 0, failedAt: 9)), region(nil), region(resume, task: "other"), .workspace(4)]
        for other in others {
            XCTAssertNil(click(other))
            XCTAssertNotEqual(SidebarView.armedButtonKey(for: other), SidebarView.armedButtonKey(for: region(resume)), "it arms again")
        }
        XCTAssertNil(click(nil))
        XCTAssertNil(click(region(resume), count: 2))
        XCTAssertNil(click(region(resume), armedAtPress: false))
        XCTAssertNil(click(region(resume), armedAtRelease: false))
    }

    /// Whatever the width, the button touches no line of the sentence, and the row's height is the one the list counts.
    func testTheButtonStandsClearOfTheSentence() throws {
        var paused = column(), held = column()
        paused.deferredAgent = SidebarDeferredAgent(agent: .codex, summary: "codex session", columnID: UUID(), choosesMode: true)
        held.waitingMessages = SidebarWaitingMessages(count: 2, since: 500, refusal: .noPromptYet, offersTypeNow: true, now: 800)
        let rows = [task([silent]), task([paused]), task([held]), task([column(0, .working)], overBudget: true), task([silent], isOpen: true)]
        for (index, row) in rows.enumerated() {
            for width in stride(from: 240, through: 360, by: 20) as StrideThrough<CGFloat> {
                let result = SidebarWorkspaceCardRenderer(workspace: row, sidebarWidth: width, yOffset: 500).render()
                let button = try XCTUnwrap(result.approvalButtons.values.first)
                let sentence = try XCTUnwrap(layout(row, width: width).sentence)
                XCTAssertFalse(sentence.isCut, "row \(index), \(width)")
                let label = try XCTUnwrap(result.views.lazy.compactMap { $0 as? NSTextField }.first { $0.stringValue == sentence.text.string })
                let lines = SidebarWrappedText.frames(
                    of: NSRange(location: 0, length: sentence.text.length), in: label.attributedStringValue, width: label.frame.width, maxLines: sentence.count
                )
                XCTAssertEqual(lines.count, sentence.count)
                for line in lines {
                    let words = NSRect(x: label.frame.minX + line.minX, y: label.frame.maxY - line.maxY, width: line.width, height: line.height)
                    XCTAssertFalse(words.intersects(button.frame), "row \(index), \(width): \(words) under \(button.frame)")
                }
                XCTAssertEqual(500 - result.bottomY, Metrics.workspaceHeight(for: row, sidebarWidth: width, now: Date()), accuracy: 0.5)
            }
        }
    }

    /// The link of what can wait takes the end of the sentence while the pointer is over the row.
    func testALinkShowsUnderThePointer() throws {
        var done = task([finished])
        done.turnStatusLine = "The export keeps its columns"
        let sidebar = sidebar(done)
        let hover = try XCTUnwrap(sidebar.rowHovers[4])
        let link = try XCTUnwrap(sidebar.approvalButtonViews.values.first)
        let atRest = try XCTUnwrap(hover.atRest.last as? NSTextField), beside = try XCTUnwrap(hover.underPointer.first as? NSTextField)
        XCTAssertFalse(link.isCardHovered)
        XCTAssertEqual([atRest.isHidden, beside.isHidden], [false, true])
        sidebar.setHoverTarget(.workspaceCard(4))
        XCTAssertTrue(link.isCardHovered)
        XCTAssertEqual([atRest.isHidden, beside.isHidden], [true, false])
        XCTAssertLessThanOrEqual(beside.frame.maxX, link.frame.minX)
        XCTAssertEqual(beside.frame.height, atRest.frame.height, "the rows under it stay")
        sidebar.setHoverTarget(nil)
        XCTAssertEqual([atRest.isHidden, beside.isHidden], [false, true])
    }
}
