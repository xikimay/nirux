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
        var lead = task([finished])
        lead.isLead = true
        XCTAssertNil(layout(lead).corner)
        var asking = column(0, .working)
        asking.missionQuestion = SidebarMissionQuestion(questionID: "q", parentTitle: "Lead", text: "Which version?", handOff: nil, askedAt: 0)
        let failed = pullRequest(.open, ci: "FAILURE")
        XCTAssertNil(layout(task([asking], pr: failed)).corner, "the sentence opens its question")
        XCTAssertEqual(layout(task([asking], pr: failed, isOpen: true)).corner?.title, "See check")
    }

    /// What the button is for is said, once.
    func testTheSentenceSaysWhyTheRowOffersAChoice() {
        func sentence(_ info: WorkspaceInfo) -> String? { layout(info).sentence?.whole }
        let idle = layout(task([column()], overBudget: true))
        XCTAssertNil(idle.sentence)
        XCTAssertNil(idle.corner)
        XCTAssertNotNil(idle.budget)
        XCTAssertEqual(idle.end?.text.string, "12m")
        let working = layout(task([column(0, .working)], overBudget: true))
        XCTAssertEqual(working.sentence?.whole, "Working")
        XCTAssertNotNil(working.budget)
        XCTAssertNil(working.corner)
        XCTAssertEqual(sentence(task([column()], pr: pullRequest(.merged), overBudget: true)), "Merged · over budget")
        XCTAssertEqual(sentence(task([column()], pr: pullRequest(.merged), cleanup: .available)), "Merged · #39", "Clean up can wait")
        XCTAssertEqual(sentence(task([column(stuck: .waitsOnStartup(agent: .claude))])), "Needs you · waits on your shell's startup")
        var heavy = column()
        heavy.contextOffer = ContextOffer(reason: .heavy, contextTokens: 312_000, lastResponseAt: 1)
        XCTAssertNil(sentence(task([heavy])), "it can wait too")
        XCTAssertEqual(sentence(task([heavy], isOpen: true)), "Each message rereads 312k")
    }

    func testBudgetKeepsPullRequestLinksAndYieldsToOtherDecisions() {
        let open = task([column()], pr: pullRequest(.open), isOpen: true, overBudget: true)
        let card = layout(open, width: 240)
        XCTAssertNotNil(card.budget)
        XCTAssertTrue(card.pieces.contains { piece in
            guard case .strip(_, let links) = piece.content else { return false }
            return links.contains { $0.text.string.contains("#39") && $0.url != nil }
        })
        XCTAssertNil(layout(task([silent], overBudget: true)).budget)
        let failed = layout(task([column()], pr: pullRequest(.open, ci: "FAILURE"), overBudget: true))
        XCTAssertNil(failed.budget)
        XCTAssertTrue(failed.sentence?.whole.contains("Checks failed") == true)
        XCTAssertEqual(failed.corner?.title, "Choose…")
    }

    /// Said on any row, with Undo at its corner, unless something there waits for the user.
    func testAFactJustKeptIsSaidWithItsUndo() throws {
        func kept(_ info: WorkspaceInfo, others: Int = 0) -> SidebarCardLayout {
            var info = info
            info.kept = SidebarKeptFact(id: "b-1", title: "Filters", sentence: "The filters are K120/30 B7.", others: others)
            return layout(info)
        }
        let row = kept(task([column()]))
        XCTAssertEqual(row.sentence?.whole, "Kept: Filters")
        XCTAssertEqual(row.corner?.action, .undoKept(brick: "b-1"))
        XCTAssertEqual(row.corner?.hidesUntilHover, false)
        XCTAssertEqual(kept(task([column(0, .working)]), others: 2).sentence?.whole, "Working · Kept: Filters and 2 more")
        XCTAssertEqual(kept(task([silent])).corner?.title, "Interrupt")
    }

    /// Each yes to merges has its own Undo, the last one on the row and the others in its menu.
    func testAYesToMergesIsSaidWithItsUndo() throws {
        var info = task([column()])
        info.mergeReceipts = [
            SidebarMergeReceipt(id: "two", repository: "acme/widgets", numbers: [12, 14, 15, 16, 17], titles: ["#12 Dim the lamp"]),
            SidebarMergeReceipt(id: "one", repository: "acme/widgets", numbers: [9], titles: []),
        ]
        let row = layout(info)
        XCTAssertEqual(row.sentence?.whole, "You agreed to merge #12, #14, #15, and 2 more")
        XCTAssertEqual(row.corner?.action, .undoMerge(answer: "two"))
        XCTAssertEqual(titles(sidebar(info).offersMenu(of: info)), [
            "You agreed to merge #12, #14, #15, and 2 more", "Undo", "—", "You agreed to merge #9", "Undo",
        ])
        info.mergeReceipts.removeFirst()
        XCTAssertEqual(sidebar(info).railItems.map(\.detail), ["Idle · You agreed to merge #9"], "folded too")
        XCTAssertEqual(layout(info).corner?.action, .undoMerge(answer: "one"))
        XCTAssertEqual(layout(info).corner?.hidesUntilHover, false)
    }

    /// What the Lead's row can say for days gives way to an Undo that won't last; a Lead that doesn't work keeps its button.
    func testTheReceiptComesBeforeWhatCanWait() {
        var lead = task([column()])
        lead.isLead = true
        lead.mergeReceipts = [SidebarMergeReceipt(id: "one", repository: "acme/widgets", numbers: [9], titles: [])]
        lead.leadLaunchIssue = .olderOptions
        lead.leadReview = LeadReview(rules: 2)
        XCTAssertEqual(layout(lead).corner?.action, .undoMerge(answer: "one"))
        XCTAssertEqual(layout(lead).sentence?.whole, "You agreed to merge #9")
        lead.leadLaunchIssue = .missingTools
        XCTAssertEqual(layout(lead).corner?.action, .recoverLead(.missingTools))
    }

    func testWhatAnAgentSetUpIsSaidWithItsUndo() {
        var info = task([column(0, .working)])
        info.setupChange = SidebarSetupChange(id: "c-1", title: "Merge queue of widgets", explanation: "", others: 1)
        XCTAssertEqual(layout(info).sentence?.whole, "Working · Set up: Merge queue of widgets and 1 more")
        XCTAssertEqual(layout(info).corner?.action, .undoSetup(change: "c-1"))
    }

    /// After what is needed and what can still be undone.
    func testAlwaysWaitsForTheUndoAndForWhatIsNeeded() {
        var lead = task([column()])
        lead.isLead = true
        lead.ruleOffer = SidebarRuleOffer(right: .leadStartsQueue, yeses: 3, ended: nil)
        XCTAssertEqual(layout(lead).corner?.action, .always(.leadStartsQueue))
        XCTAssertEqual(layout(lead).corner?.title, "Always…")
        XCTAssertEqual(layout(lead).sentence?.whole, "You said yes 3 times in a row")
        lead.dailyPassNote = "Daily pass · 6 PRs"
        XCTAssertEqual(layout(lead).corner?.hidesUntilHover, false, "the day's note leaves it the row")
        XCTAssertEqual(layout(lead).sentence?.whole, "You said yes 3 times in a row")
        lead.leadLaunchIssue = .missingTools
        XCTAssertEqual(layout(lead).corner?.action, .recoverLead(.missingTools))
        lead.leadLaunchIssue = nil

        var held = column()
        held.waitingMessages = SidebarWaitingMessages(count: 1, since: 500, refusal: .noPromptYet, offersTypeNow: true, now: 800)
        var waits = task([held], isOpen: true)
        waits.ruleOffer = lead.ruleOffer
        XCTAssertEqual(layout(waits).corner?.title, "Type it now")
        XCTAssertEqual(layout(waits).sentence?.whole.contains("in a row"), false, "its words go with its button")

        lead.mergeReceipts = [SidebarMergeReceipt(id: "one", repository: "acme/widgets", numbers: [9], titles: [])]
        XCTAssertFalse(lead.offers(now: Date()).contains { $0.choices.contains { $0.action == .always(.leadStartsQueue) } })
    }

    /// A question comes first: the row keeps its own buttons, and the menu the rest.
    func testAnAskingRowOffersTheRestInItsMenu() throws {
        var asking = column(1, .needsAttention, reason: .turnFinished)
        asking.turnQuestion = SidebarTurnQuestion(text: "Merge it?", turnEndedAt: 1, isYesNo: true, columnID: UUID())
        let info = task([column(), asking], overBudget: true)
        XCTAssertNil(layout(info).corner)
        XCTAssertTrue(titles(sidebar(info).workspaceActionMenu(workspaceIndex: 4, columnIndex: nil)).contains("Continue"))
    }

    /// With nothing to press, no menu has it: the row says it, under what it asks and beside what is urgent.
    func testWhatHasNoButtonIsSaid() {
        func words(_ info: WorkspaceInfo) -> [String] {
            SidebarWorkspaceCardRenderer(workspace: info, sidebarWidth: 260, yOffset: 500).render().views.compactMap { ($0 as? NSTextField)?.stringValue }
        }
        var held = column(1)
        held.waitingMessages = SidebarWaitingMessages(count: 1, since: 500, refusal: .draft, now: 800)
        let line = held.waitingMessages!.line
        var asking = column(0, .needsAttention, reason: .turnFinished)
        asking.turnQuestion = SidebarTurnQuestion(text: "Merge it?", turnEndedAt: 1, isYesNo: true, columnID: UUID())
        XCTAssertTrue(words(task([asking, held])).contains(line))

        let failed = task([column(), held], pr: pullRequest(.open, ci: "FAILURE"))
        XCTAssertEqual(layout(failed).sentence?.whole, "Checks failed · #39 · " + line)
        XCTAssertEqual(layout(failed).mark, .error)
        XCTAssertEqual(layout(task([held], pr: pullRequest(.merged))).sentence?.whole, "Merged · #39 · " + line)

        var lead = task([column()])
        lead.isLead = true
        lead.leadLaunchIssue = .olderOptions
        lead.dailyPassNote = "Daily pass · 6 PRs"
        XCTAssertEqual(words(lead).filter { [LeadLaunchIssue.olderOptions.title, "Daily pass · 6 PRs"].contains($0) }.count, 2, "\(words(lead))")
    }

    /// Changes to see can wait: a kept agent whose wake ended goes back to its one line.
    func testAKeptAgentStaysOnOneLineOverWhatCanWait() {
        var agent = task([finished])
        agent.isResident = true
        agent.character = AgentCharacter(shape: .drop, light: .sky)
        agent.wake = SidebarWake(state: .next, line: "Next: Dec 26 · renewal", when: "Dec 26", at: 1)
        XCTAssertFalse(agent.offers(now: Date()).isEmpty)
        XCTAssertNil(layout(agent).sentence)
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

    func testEveryMenuOfATaskOnlineBringsItBack() {
        var online = task([column(), column(1)])
        online.cloud = SidebarCloudLine(mark: .error, place: "nirux.example.com", headline: "Couldn’t come back", action: "Retry")
        let sidebar = sidebar(online)
        sidebar.cloudOffer = { _ in .resumeHere }
        func offered(_ column: Int?) -> [String] {
            titles(sidebar.workspaceActionMenu(workspaceIndex: 4, columnIndex: column)).filter { ["Retry", "Resume Here"].contains($0) }
        }
        XCTAssertEqual(offered(nil), ["Retry"])
        XCTAssertEqual(offered(1), ["Resume Here"])
    }

    func testAMenuNamesTheColumnOfAChoice() {
        func heavy(_ index: Int) -> ColumnInfo {
            var info = column(index)
            info.contextOffer = ContextOffer(reason: .heavy, contextTokens: 312_000, lastResponseAt: 1)
            return info
        }
        let info = task([heavy(0), heavy(1)])
        XCTAssertEqual(titles(sidebar(info).offersMenu(of: info)), [
            "claude (column 1) · Each message rereads 312k", "Compact", "Fresh start", "—",
            "claude (column 2) · Each message rereads 312k", "Compact", "Fresh start"
        ])
    }

    /// The store changes under an open menu: its line does nothing once the row offers something else.
    func testAMenuActsOnlyOnWhatTheRowStillOffers() throws {
        let over = task([column()], overBudget: true)
        let sidebar = sidebar(over)
        var chosen: [String] = []
        sidebar.onBudgetChoice = { chosen.append("\($0) \($1.rawValue)") }
        var menus: [NSMenu] = []
        sidebar.presentOfferMenu = { menu, _, _ in menus.append(menu) }
        func budgetButton() throws -> SidebarRowButton {
            try XCTUnwrap(sidebar.expandedViews.compactMap { $0 as? SidebarRowButton }.first { $0.purpose == .budget })
        }
        let button = try budgetButton()
        XCTAssertTrue(button.accessibilityLabel()?.contains("Over budget") == true)
        XCTAssertTrue(button.accessibilityPerformPress())
        let menu = try XCTUnwrap(menus.first)
        let freshStart = menu.indexOfItem(withTitle: "Fresh start")
        guard freshStart >= 0 else { return XCTFail("Missing fresh start") }
        menu.performActionForItem(at: freshStart)
        XCTAssertEqual(chosen, ["ws freshStart"])
        sidebar.update(profiles: [], workspaces: [task([column(0, .working)], overBudget: true)])
        menu.performActionForItem(at: freshStart)
        XCTAssertEqual(chosen, ["ws freshStart"], "it works again: a fresh start would end its turn")
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                   windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                                   isARepeat: false, keyCode: 36))
        try budgetButton().keyDown(with: enter)
        XCTAssertEqual(menus.count, 2)
        let working = try XCTUnwrap(menus.last)
        XCTAssertNil(working.item(withTitle: "Fresh start"))
        let keep = working.indexOfItem(withTitle: BudgetChoice.keepGoing.title)
        guard keep >= 0 else { return XCTFail("Missing Keep going") }
        working.performActionForItem(at: keep)
        XCTAssertEqual(chosen, ["ws freshStart", "ws keepGoing"])
    }

    /// Many hand their callback the same kinds of values: each reaches its own, with the column it was read in.
    func testEachActionReachesItsOwnCallback() throws {
        var held = column(1), restored = column(1), heavy = column(1), handed = task([column()])
        held.waitingMessages = SidebarWaitingMessages(count: 2, since: 500, refusal: .noPromptYet, offersTypeNow: true, now: 800)
        let agent = SidebarDeferredAgent(agent: .claude, summary: "claude session", columnID: UUID())
        restored.deferredAgent = agent
        heavy.contextOffer = ContextOffer(reason: .heavy, contextTokens: 312_000, lastResponseAt: 1)
        let plans = PlanFixture.standings([.init(.claude, used: 100), .init(.codex, used: 10)], now: 1_791_036_000)
        handed.handoff = SidebarHandoffOffer(workspaceID: "ws", handoff: try XCTUnwrap(QuotaHandoff(from: .claude, standings: plans, now: 1_791_036_000)), step: .now)
        let failed = SidebarStuckState.stoppedOnError(kind: "overloaded", detail: "Overloaded", failedAt: 5, resume: .offered)
        let rows: [(WorkspaceInfo, String)] = [
            (task([column(1, stuck: failed)]), "resume the turn 4 1 5.0"),
            (task([column(1, stuck: .silent(duration: "12m", since: 100, interruptible: true))]), "interrupt 4 1 100.0"),
            (task([held]), "type now 4 1 500.0"),
            (task([column(1, stuck: .didNotStart(agent: .claude))]), "start again 4 1"),
            (task([column(1, stuck: .waitsOnStartup(agent: .claude))]), "show startup 4 1"),
            (task([restored]), "resume the agent 4 1 \(agent.columnID)"),
            (task([heavy]), "context 4 1 compact"),
            (handed, "hand off 4 ws"),
            (task([column()], pr: pullRequest(.open, ci: "FAILURE")), "open 4 https://ci.test/8"),
        ]
        for (row, callback) in rows {
            let sidebar = sidebar(row)
            var reached: [String] = []
            sidebar.onAgentResume = { reached.append("resume the turn \($0) \($1) \($2)") }
            sidebar.onAgentInterrupt = { reached.append("interrupt \($0) \($1) \($2)") }
            sidebar.onMissionTypeNow = { reached.append("type now \($0) \($1) \($2)") }
            sidebar.onStartAgain = { reached.append("start again \($0) \($1)") }
            sidebar.onShowStartup = { reached.append("show startup \($0) \($1)") }
            sidebar.onDeferredAgentResume = { reached.append("resume the agent \($0) \($1) \($2)") }
            sidebar.onContextOffer = { reached.append("context \($0) \($1) \($2)") }
            sidebar.onWorkspaceAction = { action, index in
                guard case .continueWithOtherAgent(let offer) = action else { return reached.append("\(action)") }
                reached.append("hand off \(index) \(offer.workspaceID)")
            }
            sidebar.onWorkspaceURLClicked = { reached.append("open \($0) \($1)") }
            sidebar.perform(try XCTUnwrap(row.offers(now: Date()).first?.choices.first?.action), inWorkspace: "ws")
            XCTAssertEqual(reached, [callback])
        }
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
                let budget = result.views.compactMap { $0 as? SidebarRowButton }.first { $0.purpose == .budget }
                let button = try XCTUnwrap(budget as NSView? ?? result.approvalButtons.values.first)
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
        func isPressed() -> Bool { sidebar.pressedArea(at: NSPoint(x: link.frame.midX, y: link.frame.midY))?.offer != nil }
        XCTAssertFalse(link.isDrawn)
        XCTAssertFalse(isPressed(), "a click before any hover is the row's")
        XCTAssertEqual([atRest.isHidden, beside.isHidden], [false, true])
        sidebar.setHoverTarget(.workspaceCard(4))
        XCTAssertTrue(link.isDrawn)
        XCTAssertTrue(isPressed())
        XCTAssertEqual([atRest.isHidden, beside.isHidden], [true, false])
        XCTAssertLessThanOrEqual(beside.frame.maxX, link.frame.minX)
        XCTAssertEqual(beside.frame.height, atRest.frame.height, "the rows under it stay")
        sidebar.setHoverTarget(nil)
        XCTAssertEqual([atRest.isHidden, beside.isHidden], [false, true])
    }

    /// A row that is its title alone has the link beside it, left of the "⋯".
    func testATitleAloneMakesRoomForItsLink() throws {
        var heavy = column()
        heavy.contextOffer = ContextOffer(reason: .heavy, contextTokens: 312_000, lastResponseAt: 1)
        let info = task([heavy]), sidebar = sidebar(info)
        XCTAssertEqual(layout(info).height, layout(task([column()])).height)
        var troubled = info
        troubled.pullSummary = .init(
            count: 2, references: ["P-9"], taskIssues: [], currentIssue: nil, otherIssue: .init(reference: "#7", status: .failed, cached: false)
        )
        XCTAssertEqual(layout(troubled).corner?.title, "Choose…", "over the line of another pull request too")
        let hover = try XCTUnwrap(sidebar.rowHovers[4])
        let link = try XCTUnwrap(sidebar.approvalButtonViews.values.first), menu = try XCTUnwrap(sidebar.menuBadgeViews[4])
        let title = try XCTUnwrap(hover.underPointer.first as? NSTextField)
        XCTAssertEqual(title.stringValue, info.title)
        XCTAssertLessThanOrEqual(title.frame.maxX, link.frame.minX)
        XCTAssertLessThanOrEqual(link.frame.maxX - SidebarExpandedMetrics.cornerLinkPaddingX, menu.frame.minX)
        XCTAssertEqual(link.frame.midY, title.frame.midY, accuracy: 1)
        XCTAssertFalse(link.isDrawn)
        sidebar.setHoverTarget(.workspaceCard(4))
        XCTAssertTrue(link.isDrawn)
    }
}
