import AppKit
import XCTest
@testable import Nirux

/// Task summaries and their expanded, selected and compact presentations.
@MainActor
final class SidebarTaskRowTests: XCTestCase {
    private func column(
        _ index: Int = 0, _ status: AgentStatus = .idle, reason: AgentAttentionReason? = nil,
        process: String = "claude", focused: Bool = false
    ) -> ColumnInfo {
        ColumnInfo(
            index: index, processName: process, abbreviatedCwd: "~/app", isFocused: focused, isWebView: false,
            webTitle: nil, terminalTitle: nil, agentStatus: status, isEditor: false, editorFileName: nil,
            attentionReason: reason
        )
    }

    private func approving(_ index: Int) -> ColumnInfo {
        var column = column(index, .needsAttention, reason: .permission(tool: "Bash", summary: "npm run migrate"))
        var request = AgentPermissionRequest(toolName: "Bash", summary: "npm run migrate", key: "k", agentID: nil, sessionID: "s", requestedAt: 0)
        request.approval = PermissionApprovalTicket(requestID: "r", deadline: 100, text: "npm run migrate")
        column.permissionApproval = SidebarPermissionApproval(request, now: 1)
        return column
    }

    private func pullRequest(
        _ state: GitHub.PullRequestState = .open, ci: String? = nil, review: String? = nil, mergeable: String? = nil, draft: Bool = false,
        conclusion: String? = nil
    ) -> PRInfo {
        PRInfo(
            number: 39, state: state, isDraft: draft, ciStatus: ci,
            checks: [GitHub.Check(name: "test", workflowName: "Tests", result: .failure, startedAt: nil, url: "https://ci.test/8", conclusion: conclusion)],
            reviewDecision: review, mergeable: mergeable, url: "https://example.test/pull/39",
            additions: nil, deletions: nil, changedFiles: nil
        )
    }

    private func workspace(
        _ columns: [ColumnInfo], branch: String? = "fix/login", pr: PRInfo? = nil, cleanup: MergedCleanupOffer? = nil,
        isActive: Bool = false, nextStep: String? = nil, blocker: String? = nil, purpose: String? = nil
    ) -> WorkspaceInfo {
        WorkspaceInfo(
            id: "ws", index: 4, title: "Fix login", profileID: WorkspaceProfile.defaultID, isInactive: false,
            columnCount: columns.count, focusedColumn: 0, gitBranch: branch, notification: nil, isActive: isActive,
            columns: columns, prInfo: pr, diffStats: nil, purpose: purpose, nextStep: nextStep, blocker: blocker, phase: .active,
            lastSummary: nil, lastActivityAt: Date().timeIntervalSince1970 - 720, mergedCleanup: cleanup
        )
    }

    /// What blocks a task is read on three lines at most, whole on its open
    /// row; a click anywhere on it opens the task.
    func testABlockerIsReadWholeOnTheOpenRow() throws {
        let cause = String(repeating: "A maintainer has to add this repository to the queue. ", count: 3) + "Then retry."
        let closed = layout(workspace([column()], blocker: cause))
        let short = try XCTUnwrap(closed.sentence)
        XCTAssertEqual(short.count, 3)
        XCTAssertTrue(short.isCut)
        let open = try XCTUnwrap(layout(workspace([column()], isActive: true, blocker: cause)).sentence)
        XCTAssertEqual(open.text.string, "Blocked · " + cause)

        let result = render(workspace([column()], blocker: cause))
        let label = try XCTUnwrap(result.views.compactMap { $0 as? NSTextField }.first { $0.stringValue == short.text.string })
        XCTAssertEqual(label.accessibilityLabel(), "Blocked · " + cause)
        XCTAssertEqual(label.toolTip, "Blocked · " + cause)
        XCTAssertEqual(result.hitAreas.count, 2, "its menu and the row")
    }

    private func layout(_ info: WorkspaceInfo, width: CGFloat = 260) -> SidebarCardLayout {
        SidebarCardLayout(workspace: info, sidebarWidth: width, now: Date())
    }

    private func render(_ info: WorkspaceInfo, width: CGFloat = 260) -> SidebarWorkspaceCardRenderResult {
        SidebarWorkspaceCardRenderer(workspace: info, sidebarWidth: width, yOffset: 500).render()
    }

    private func status(_ info: WorkspaceInfo) -> String { info.rowSummary.status.text }

    /// Needs you, then broken, then the parent's question, then work, then
    /// the pull request, then a finished turn, else the branch.
    func testStatusLineSaysTheMostUrgentThingFirst() {
        let approval = approving(0)
        let question = column(1, .needsAttention, reason: .question("One date or a range?"))
        let failed = column(2, .needsAttention, reason: .apiError(kind: nil, detail: nil))
        let working = column(3, .working)
        var asking = column(4, .needsAttention, reason: .turnFinished)
        asking.missionQuestion = SidebarMissionQuestion(questionID: "q", parentTitle: "the Lead", text: "?", handOff: nil)

        let needsYou = workspace([working, failed, approval])
        XCTAssertEqual(needsYou.rowSummary.status, SidebarStatusLine(text: "Needs you · npm run migrate", tone: .needsYou))
        XCTAssertEqual(needsYou.rowSummary.sentence, "Needs you · claude (column 1) wants to run", "the command is in the box under it")
        XCTAssertEqual(needsYou.rowSummary.mark, .needsYou)
        XCTAssertEqual(status(workspace([question])), "Needs you · One date or a range?")
        XCTAssertEqual(status(workspace([column(0, .needsAttention, reason: .question(nil))])), "Needs you · a question")
        XCTAssertEqual(workspace([working, failed]).rowSummary.status, SidebarStatusLine(text: "Stopped · API error", tone: .error))
        XCTAssertEqual(workspace([working, asking]).rowSummary.status.text, "Asking the Lead", "it ended its turn to wait")
        var answered = asking
        answered.missionQuestion?.isAnswered = true
        XCTAssertEqual(status(workspace([working, answered])), "Working", "a restarted Claude works through the user's prompt")
        XCTAssertEqual(status(workspace([answered])), "Answer ready · from the Lead")
        XCTAssertEqual(status(workspace([column(1, .needsAttention, reason: .turnFinished)], pr: pullRequest(ci: "SUCCESS"))), "Ready to merge · #39")
        XCTAssertEqual(needsYou.rowSummary.focusColumn, 0, "a click brings up the asking column")
        XCTAssertEqual(workspace([working, failed]).rowSummary.focusColumn, 2)
        XCTAssertNil(workspace([working]).rowSummary.focusColumn)
        XCTAssertEqual(workspace([working, column(5)], pr: pullRequest(ci: "FAILURE")).rowSummary.mark, .working, "it may be fixing the check")
        XCTAssertEqual(status(workspace([column(), column(1, .needsAttention, reason: .turnFinished)])), "Done")
        XCTAssertEqual(workspace([column()]).rowSummary.status, SidebarStatusLine(text: "fix/login", tone: .branch))
        XCTAssertEqual(status(workspace([column(focused: true)], branch: nil)), "~/app", "no branch: the folder")
        XCTAssertEqual(status(workspace([], branch: nil)), "No activity yet")
    }

    /// docs/design/pr-follow-up.md: a round's turn says so where "Working"
    /// was; a pull request handed over waits on the user, in amber, once no
    /// agent works, and after the agent's own question.
    func testTheFollowUpSaysItsRoundAndHandsOverInAmber() {
        var round = workspace([column(0, .working)], pr: pullRequest(ci: "FAILURE"))
        round.followUp = .round("Auto follow-up 1/3 · failed checks")
        XCTAssertEqual(round.rowSummary.status, SidebarStatusLine(
            text: "Working · checks failed", tone: .neutral, detail: "Auto follow-up 1/3 · failed checks"
        ))
        let words = "#39 still fails its checks: the automatic round pushed nothing"
        for (columns, expected) in [
            ([column()], SidebarStatusLine(text: "Needs you · " + words, tone: .needsYou)),
            ([column(0, .working)], SidebarStatusLine(text: "Working · checks failed", tone: .neutral)),
            ([column(0, .needsAttention, reason: .question("Which?"))], SidebarStatusLine(text: "Needs you · checks failed · Which?", tone: .needsYou))
        ] {
            var stopped = workspace(columns, pr: pullRequest(ci: "FAILURE"))
            stopped.followUp = .stopped(words)
            XCTAssertEqual(stopped.rowSummary.status, expected)
        }
    }

    /// A blocker (the Lead's or the user's) waits behind the user, a break,
    /// a question, work and an agent to resume, in grey; it comes before a
    /// finished turn and
    /// the pull request. The next step takes the branch's place, and a line
    /// of the open row.
    func testBlockerAndNextStepRankAfterWork() {
        let blocker = "waits for #212 to merge"
        let next = "write the import side"
        var asking = column(1, .needsAttention, reason: .turnFinished)
        asking.missionQuestion = SidebarMissionQuestion(questionID: "q", parentTitle: "the Lead", text: "?", handOff: nil)
        let question = column(0, .needsAttention, reason: .question("Which?"))
        let finished = column(0, .needsAttention, reason: .turnFinished)
        XCTAssertEqual(status(workspace([question], blocker: blocker)), "Needs you · Which?")
        XCTAssertEqual(status(workspace([column(0, .needsAttention, reason: .apiError(kind: nil, detail: nil))], blocker: blocker)),
                       "Stopped · API error")
        XCTAssertEqual(status(workspace([column(0, .working), asking], blocker: blocker)), "Asking the Lead")
        XCTAssertEqual(status(workspace([column(0, .working)], blocker: blocker)), "Working")
        XCTAssertEqual(status(workspace([column()], pr: pullRequest(ci: "FAILURE"), blocker: blocker)), "Checks failed · #39")
        var paused = column(1)
        paused.deferredAgent = SidebarDeferredAgent(agent: .claude, summary: "claude session", columnID: UUID())
        XCTAssertEqual(status(workspace([column(), paused], blocker: blocker)), "Paused", "its agent isn't running")

        let blocked = workspace([finished], pr: pullRequest(ci: "SUCCESS"), nextStep: next, blocker: blocker)
        XCTAssertEqual(blocked.rowSummary.status, SidebarStatusLine(text: "Blocked · \(blocker)", tone: .neutral))
        XCTAssertEqual(blocked.rowSummary.mark, .blocked)
        XCTAssertEqual(blocked.cardActions, [], "no third line")
        XCTAssertEqual(workspace([column()], isActive: true, nextStep: next, blocker: blocker).cardActions, [.next(next)])
        XCTAssertNil(layout(workspace([column()], nextStep: next)).sentence, "at rest, its title alone")

        XCTAssertEqual(status(workspace([column()], nextStep: next)), "Next · \(next)")
        XCTAssertEqual(workspace([column()], isActive: true, nextStep: next).cardActions, [.next(next)])
        XCTAssertEqual(status(workspace([finished], nextStep: next)), "Done")
        XCTAssertEqual(status(workspace([column()], pr: pullRequest(ci: "PENDING"), nextStep: next)), "Checks running · #39")
        XCTAssertEqual(workspace([column()], pr: pullRequest(ci: "PENDING"), isActive: true, nextStep: next).cardActions, [.next(next)])
        XCTAssertEqual(status(workspace([column()], nextStep: " ", blocker: "")), "fix/login", "blank says nothing")
        var lead = workspace([column()], isActive: true, nextStep: next)
        lead.isLead = true
        XCTAssertEqual(lead.cardActions, [.next(next)], "at rest, its row has no sentence")
    }

    /// A spent budget comes after what already waits on the user, and before the work it stops; its icon says how far that got.
    func testOverBudgetGivesWayToWhatWaitsOnTheUser() {
        let budget = SidebarTaskUsage(UsageReport(sessions: [UsageSession(
            key: UsageSessionKey(.claude, "s"), attribution: UsageAttribution(spaceID: "space", taskID: "task"),
            events: [UsageEvent(timestamp: 0, model: "claude-opus-5-5", counts: TokenCounts(input: 9_000_000))]
        )], now: 1), taskID: "task", budget: 1)
        let finished = column(0, .needsAttention, reason: .turnFinished)
        var resuming = column()
        resuming.deferredAgent = SidebarDeferredAgent(agent: .codex, summary: "codex session", columnID: UUID(), choosesMode: true)
        let consent = SidebarTalkConsent(questionID: "q", asker: "Upkeep", answerer: "Moving", subject: "The lease", fields: nil)
        func talk(_ line: String, _ consent: SidebarTalkConsent?) -> SidebarTalk {
            SidebarTalk(questionID: "q", answerer: "Moving", line: line, consent: consent)
        }
        func row(_ info: WorkspaceInfo, _ change: (inout WorkspaceInfo) -> Void = { _ in }) -> SidebarRowSummary {
            var info = info
            info.usage = budget
            change(&info)
            return info.rowSummary
        }

        XCTAssertEqual(row(workspace([column()], blocker: "no API key")).status.text, "Blocked · no API key")
        XCTAssertEqual(row(workspace([resuming])).status.text, "Paused · Codex asks before it starts")
        XCTAssertEqual(row(workspace([column()])) { $0.talk = talk("wants to ask Moving", consent) }.mark, .needsYou)
        XCTAssertEqual(row(workspace([column()])) { $0.talk = talk("asks Moving", nil) }.status.text, "Over budget")
        XCTAssertEqual(row(workspace([column()])) { $0.wake = SidebarWake(state: .held(.dailyCap), line: "Held") }.status.text, "Held")
        XCTAssertEqual(row(workspace([column()])) { $0.wake = SidebarWake(state: .next, line: "Next: Dec 26") }.saysWake, true, "it sleeps until then all the same")

        for (info, mark) in [
            (workspace([column()]), .blocked), (workspace([finished]), .finished),
            (workspace([finished], pr: pullRequest(ci: "SUCCESS")), .readyToMerge), (workspace([column()], pr: pullRequest(ci: "PENDING")), .checksRunning)
        ] as [(WorkspaceInfo, SidebarRowMark)] {
            XCTAssertEqual(row(info).status.text, "Over budget")
            XCTAssertEqual(row(info).mark, mark)
        }
        XCTAssertEqual(row(workspace([finished], pr: pullRequest(.merged))).status.text, "Merged · over budget")
        var unread = workspace([finished])
        unread.usage = budget
        unread.turnStatusLine = "fix pushed"
        XCTAssertEqual(SidebarCatchUp.row(for: unread).text, "fix pushed", "the card lists what the turn did")
    }

    /// Where the task stands: its last turn's own line beside a grey check
    /// in "Done"'s place while the finished turn is unseen, then (or the
    /// user's summary) the resting line after the pull request and the
    /// next step, in the branch's place.
    func testStatusLineSaysWhereTheTaskStands() {
        let line = "fix pushed, CI green"
        let finished = column(0, .needsAttention, reason: .turnFinished)
        func standing(_ info: WorkspaceInfo) -> WorkspaceInfo {
            var info = info
            info.statusLine = line
            info.turnStatusLine = line
            return info
        }
        let unseen = standing(workspace([finished], nextStep: "merge it")).rowSummary
        XCTAssertEqual(unseen.status, SidebarStatusLine(text: "Done · " + line, tone: .neutral))
        XCTAssertEqual(unseen.mark, .finished)
        let seen = standing(workspace([column()])).rowSummary
        XCTAssertEqual(seen.status, SidebarStatusLine(text: line, tone: .neutral), "not the branch's machine font")
        XCTAssertEqual(seen.mark, .idle)
        XCTAssertEqual(status(standing(workspace([column()], nextStep: "merge it"))), "Next · merge it")
        XCTAssertEqual(status(standing(workspace([column()], pr: pullRequest(ci: "PENDING")))), "Checks running · #39")
        XCTAssertEqual(status(standing(workspace([finished], blocker: "no API key"))), "Blocked · no API key")
        XCTAssertEqual(status(standing(workspace([column(0, .working)]))), "Working")
        XCTAssertEqual(status(standing(workspace([column(0, .needsAttention, reason: .question("Which?"))]))), "Needs you · Which?")
        XCTAssertEqual(workspace([finished]).rowSummary.mark, .idle, "no line: Done, by the grey dot")
        var usersOwn = workspace([finished])
        usersOwn.statusLine = "Ships Friday"
        XCTAssertEqual(status(usersOwn), "Done", "the user's summary is no turn's outcome")
        var resting = workspace([column()])
        resting.statusLine = "Ships Friday"
        XCTAssertEqual(status(resting), "Ships Friday")
        XCTAssertEqual(render(resting).views.compactMap { ($0 as? NSTextField)?.stringValue }, ["12m", "Fix login"], "at rest")
        var open = workspace([column()], isActive: true)
        open.statusLine = "Ships Friday"
        XCTAssertTrue(render(open).views.contains { ($0 as? NSTextField)?.stringValue == "Ships Friday" })
    }

    /// An agent that ended its turn on a ci_status wait goes on by itself:
    /// never "Done", nor ready to merge before it heard of its checks.
    func testAnAgentThatWaitsForItsChecksIsNotDone() {
        func waiting(_ info: WorkspaceInfo) -> WorkspaceInfo {
            var info = info
            info.awaitedChecks = .checks(pullRequest: 39)
            info.turnStatusLine = "fix pushed"
            return info
        }
        let finished = column(0, .needsAttention, reason: .turnFinished)
        for pull in [nil, pullRequest(ci: "PENDING"), pullRequest(ci: "SUCCESS")] {
            let info = waiting(workspace([finished], pr: pull))
            XCTAssertEqual(status(info), "Waits for its checks · #39")
            XCTAssertEqual(info.rowSummary.mark, .checksRunning)
            let away = SidebarCatchUp.row(for: info)
            XCTAssertEqual(away.kind, .quiet)
            XCTAssertEqual(away.text, "Waits for its checks · #39")
        }
        XCTAssertEqual(status(waiting(workspace([column(0, .working)]))), "Working")
        XCTAssertEqual(status(waiting(workspace([finished], pr: pullRequest(ci: "FAILURE")))), "Checks failed · #39")
        let cancelled = pullRequest(ci: "FAILURE", conclusion: "CANCELLED")
        XCTAssertEqual(status(waiting(workspace([finished], pr: cancelled))), "Waits for its checks · #39", "it may run again")
        var elsewhere = waiting(workspace([finished], pr: cancelled))
        elsewhere.awaitedChecks = .checks(pullRequest: 40)
        XCTAssertEqual(status(elsewhere), "Checks failed · #39", "no agent hears of it")
        var run = waiting(workspace([finished], pr: pullRequest(ci: "SUCCESS")))
        run.awaitedChecks = .run(id: 7, workflow: "Flake gate")
        XCTAssertEqual(status(run), "Waits for Flake gate")
        run.awaitedChecks = .run(id: 7, workflow: "")
        XCTAssertEqual(status(run), "Waits for run 7", "not read yet")
        var held = waiting(workspace([finished]))
        held.wake = SidebarWake(state: .held(.dailyCap), line: "Held")
        XCTAssertEqual(status(held), "Held", "the user's to let go")
        var asking = waiting(workspace([finished]))
        asking.talk = SidebarTalk(questionID: "q", answerer: "Moving", line: "wants to ask Moving", consent: SidebarTalkConsent(
            questionID: "q", asker: "Upkeep", answerer: "Moving", subject: "The lease", fields: nil
        ))
        XCTAssertEqual(asking.rowSummary.mark, .needsYou)
        XCTAssertEqual(status(waiting(workspace([finished], blocker: "no API key"))), "Blocked · no API key")
    }

    /// The pull request's line, and where a click on it goes.
    func testPullRequestLines() {
        func line(_ pr: PRInfo, cleanup: MergedCleanupOffer? = nil) -> SidebarRowSummary {
            workspace([column()], pr: pr, cleanup: cleanup).rowSummary
        }
        let failed = line(pullRequest(ci: "FAILURE"))
        XCTAssertEqual(failed.status, SidebarStatusLine(text: "Checks failed · #39", tone: .error, greyEnd: " · #39"), "no link: a click selects the row")
        XCTAssertEqual(failed.mark, .error)
        XCTAssertEqual(line(pullRequest(ci: "PENDING")).status, SidebarStatusLine(text: "Checks running · #39", tone: .neutral))
        XCTAssertEqual(line(pullRequest(ci: "SUCCESS", review: "REVIEW_REQUIRED", mergeable: "MERGEABLE")).status.text, "Review required · #39")
        XCTAssertEqual(line(pullRequest(ci: "SUCCESS", mergeable: "CONFLICTING")).status.text, "Conflict · #39")
        XCTAssertEqual(line(pullRequest(draft: true)).status.text, "Draft · #39")

        let ready = line(pullRequest(ci: "SUCCESS", review: "APPROVED", mergeable: "MERGEABLE"))
        XCTAssertEqual(ready.status.text, "Ready to merge · #39")
        XCTAssertEqual(ready.mark, .readyToMerge)
        XCTAssertEqual(ready.trailing, .age("12m"))
        XCTAssertEqual(line(pullRequest(ci: "SUCCESS", mergeable: "UNKNOWN")).status.text, "Ready to merge · #39", "no flicker while GitHub recomputes")
        var commented = workspace([column()], pr: pullRequest(ci: "SUCCESS", review: "APPROVED", mergeable: "MERGEABLE"))
        commented.prFeedback = PRFeedback.Counts(humans: 1, bots: 0)
        XCTAssertEqual(commented.rowSummary.status.text, "Feedback to answer · #39", "feedback nobody dealt with")

        let merged = line(pullRequest(.merged), cleanup: .available)
        XCTAssertEqual(merged.status, SidebarStatusLine(text: "Merged · #39", tone: .neutral))
        XCTAssertEqual(merged.mark, .merged)
        XCTAssertEqual(line(pullRequest(.merged), cleanup: .inProgress).status.text, "Merged · cleaning up…")
        var shipped = workspace([column()], pr: pullRequest(.merged), cleanup: .available)
        shipped.shipping = .inYourBuild
        XCTAssertEqual(shipped.rowSummary.status.text, "Merged · #39 · in your build")
        shipped.shipping = .inNewerNightly
        XCTAssertEqual(shipped.rowSummary.status.text, "Merged · #39 · in a newer nightly")
        XCTAssertEqual(line(pullRequest(.closed)).status.text, "fix/login")
    }

    /// The goal and the branch are the open row's, under its sentence;
    /// hovering another row's title says them.
    func testTheOpenRowHasTheGoalAndTheBranch() throws {
        func row(_ purpose: String?, open: Bool = true) -> WorkspaceInfo {
            workspace([column(0, .working)], isActive: open, purpose: purpose)
        }
        let labels = render(row(" Explain  the login\n flow ")).views.compactMap { $0 as? NSTextField }
        let sentence = try XCTUnwrap(labels.first { $0.stringValue == "Working" })
        let goal = try XCTUnwrap(labels.first { $0.stringValue == "Explain the login flow" })
        let branch = try XCTUnwrap(labels.first { $0.stringValue == "fix/login" })
        XCTAssertLessThanOrEqual(goal.frame.maxY, sentence.frame.minY)
        XCTAssertLessThanOrEqual(branch.frame.maxY, goal.frame.minY)
        XCTAssertEqual(render(row(nil)).bottomY, render(row("  \n ")).bottomY)

        let closed = render(row("Explain the login flow", open: false)).views.compactMap { $0 as? NSTextField }
        XCTAssertEqual(closed.map(\.stringValue), ["12m", "Fix login", "Working"])
        XCTAssertEqual(closed[1].toolTip?.contains("Branch: fix/login"), true)
        XCTAssertEqual(closed[1].toolTip?.contains("Purpose: Explain the login flow"), true)
        var shown = workspace([column()])
        shown.frontPill = "README.md"
        XCTAssertTrue(render(shown).views.contains { $0.toolTip?.contains("README.md waits in its front editor") == true })
    }

    func testTheSentenceFollowsTheCurrentPullRequestWhenBoardReadingsAge() {
        let ready = SidebarBoardProgress(station: .merge, number: 39, mergeStep: .ready)
        func shown(_ board: SidebarBoardProgress, _ pr: PRInfo?) -> String? {
            var task = workspace([column()], pr: pr)
            task.boardProgress = board
            return layout(task).sentence?.text.string
        }
        XCTAssertEqual(shown(ready, pullRequest(ci: "SUCCESS")), "Ready to merge · #39")
        XCTAssertEqual(shown(ready, pullRequest(ci: "FAILURE")), "Checks failed · #39")
        XCTAssertEqual(shown(ready, pullRequest(ci: "PENDING")), "Checks running · #39")
        XCTAssertEqual(shown(ready, pullRequest(ci: "SUCCESS", draft: true)), "Draft · #39")
        XCTAssertEqual(shown(ready, pullRequest(ci: "SUCCESS", review: "CHANGES_REQUESTED")), "Changes requested · #39")
        XCTAssertEqual(shown(.init(station: .code), pullRequest(ci: "SUCCESS")), "Ready to merge · #39")
        XCTAssertEqual(shown(.init(station: .reviews, number: 39), pullRequest(ci: "SUCCESS")), "Checks passed · #39")
        XCTAssertEqual(shown(.init(station: .reviews, number: 12), pullRequest(ci: "SUCCESS")), "Ready to merge · #39", "a reading for another one")
        XCTAssertNil(shown(ready, nil))
    }

    func testCleanGitHubPullRequestIsReadyApartFromItsLocalReviews() throws {
        let pr = try XCTUnwrap(PRDetect.pullRequestInfo(from: [
            "number": 39, "state": "OPEN", "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN",
            "statusCheckRollup": [["name": "test", "conclusion": "SUCCESS"]]
        ]))
        var task = workspace([column()], pr: pr)
        task.boardProgress = SidebarBoardProgress(station: .reviews, number: 39, readyApartFromLocalReviews: true)
        XCTAssertEqual(task.rowSummary.mark, .readyToMerge)
        XCTAssertEqual(layout(task).sentence?.text.string, "Ready to merge · #39")

        var blocked = pr
        blocked.mergeStateStatus = "BLOCKED"
        var held = workspace([column()], pr: blocked)
        held.boardProgress = task.boardProgress
        XCTAssertEqual(held.rowSummary.status.text, "Merge blocked by GitHub · #39")
        task.boardProgress?.readyApartFromLocalReviews = false
        XCTAssertEqual(task.rowSummary.mark, .idle)
    }

    /// A sentence the row has no room for ends after a whole word, with no comma before its "…", and the label
    /// cuts nothing more; the tooltip and VoiceOver keep every word.
    func testASentenceWithNoRoomEndsAfterAWholeWord() throws {
        func line(_ task: WorkspaceInfo, width: CGFloat = 260) throws -> NSTextField {
            let shown = layout(task, width: width).sentence?.text.string
            return try XCTUnwrap(render(task, width: width).views.compactMap { $0 as? NSTextField }.first { $0.stringValue == shown })
        }
        var finished = workspace([column(0, .needsAttention, reason: .turnFinished)])
        finished.turnStatusLine = "fix pushed, CI green"
        XCTAssertEqual(try line(finished).stringValue, "Done · fix pushed, CI green", "it fits")
        finished.turnStatusLine = "Mockups added, awaits your feedback"
        let cut = try line(finished)
        XCTAssertEqual(cut.stringValue, "Done · Mockups added, awaits…")
        XCTAssertEqual(cut.cell?.expansionFrame(withFrame: cut.bounds, in: cut), .zero, "the label cuts nothing more")
        XCTAssertEqual(cut.toolTip?.hasPrefix("Done · Mockups added, awaits your feedback"), true)
        XCTAssertEqual(cut.accessibilityLabel(), "Done · Mockups added, awaits your feedback")
        XCTAssertEqual(try line(finished, width: 215).stringValue, "Done · Mockups added…", "no comma before it")

        // What stops a task has three lines: the third ends the same way.
        let blocker = "the design review of the export screen, then the copy of every label, then the legal check of the footer text"
        let blocked = try line(workspace([column()], blocker: blocker))
        let kept = String(blocked.stringValue.dropLast())
        XCTAssertTrue(blocked.stringValue.hasSuffix("…") && "Blocked · \(blocker)".hasPrefix(kept + " "), blocked.stringValue)
        XCTAssertEqual(blocked.accessibilityLabel(), "Blocked · " + blocker)

        // A long word is the label's to cut: more of it shows.
        finished.turnStatusLine = "Internationalization-and-localization"
        XCTAssertEqual(layout(finished, width: 200).sentence?.isCut, false)
        func cutAt(_ words: String, _ width: CGFloat) -> String? {
            let text = NSAttributedString(string: words, attributes: [.font: Theme.Font.body])
            return SidebarWrappedText.cutAtWord(text, width: width, lineHeight: SidebarExpandedMetrics.sentenceLineHeight, maxLines: 1)?.string
        }
        XCTAssertNil(cutAt("fixed the SidebarCardLayout.swift tests", 156), "not “fixed the…”")
        XCTAssertEqual(cutAt("fixed the layout of every row", 156), "fixed the layout of every…")
        // One word alone says less than the label's own cut, which shows the start of the next.
        XCTAssertEqual(cutAt("Next · Write the importer", 90), "Next · Write…")
        XCTAssertNil(cutAt("Next · Write the importer", 60), "not “Next…”")
        XCTAssertEqual(cutAt("Next · 🚀 ship the build tonight", 80), "Next · 🚀…", "a word with no letter is one")
        XCTAssertNil(cutAt("Blocked · - waiting on legal review", 100), "not “Blocked…”")
        XCTAssertEqual(cutAt("Rewrite the login flow for every client · v2", 170), "Rewrite the login flow for…", "its own “ · ” is no name")
        // What belongs to a word stays with it; a comma or a dash goes with the words left out.
        XCTAssertEqual(cutAt("coverage at 95% on the whole suite", 118), "coverage at 95%…")
        XCTAssertEqual(cutAt("rewrote it in C++ - the hot path", 123), "rewrote it in C++…")
    }

    /// A train merges the base into what it lands: where the queue offers
    /// trains, a pull request behind its base is ready.
    func testBehindItsBaseIsReadyToMergeWhereTheQueueOffersTrains() throws {
        let behind = try XCTUnwrap(PRDetect.pullRequestInfo(from: [
            "number": 39, "state": "OPEN", "mergeable": "MERGEABLE", "mergeStateStatus": "BEHIND",
            "statusCheckRollup": [["name": "test", "conclusion": "SUCCESS"]]
        ]))
        var task = workspace([column()], pr: behind)
        task.boardProgress = SidebarBoardProgress(station: .merge, number: 39, mergeStep: .ready, offersTrains: true)
        XCTAssertEqual(task.rowSummary.mark, .readyToMerge)
        XCTAssertEqual(task.rowSummary.status.text, "Ready to merge · #39")
        task.boardProgress = SidebarBoardProgress(station: .reviews, number: 39, readyApartFromLocalReviews: true, offersTrains: true)
        XCTAssertEqual(task.rowSummary.status.text, "Ready to merge · #39", "its local reviews apart, as a clean one")

        task.boardProgress = SidebarBoardProgress(station: .merge, number: 39, mergeStep: .ready)
        XCTAssertEqual(task.rowSummary.status.text, "Checks passed · #39", "no trains: GitHub's clean state")
        task.boardProgress = SidebarBoardProgress(station: .reviews, number: 39, readyApartFromLocalReviews: true)
        XCTAssertEqual(task.rowSummary.status.text, "Checks passed · #39")
    }

    func testWorkingRowsKeepTheirPullRequestProblemVisible() {
        for agent in ["codex", "claude"] {
            let working = column(0, .working, process: agent)
            for (pr, problem) in [(pullRequest(ci: "FAILURE"), "checks failed"), (pullRequest(mergeable: "CONFLICTING"), "conflict")] {
                let row = workspace([working], pr: pr).rowSummary
                XCTAssertEqual(row.mark, .working)
                XCTAssertEqual(row.status, SidebarStatusLine(text: "Working · " + problem, tone: .neutral))
                let question = column(1, .needsAttention, reason: .question("Which?"))
                let mixed = workspace([working, question], pr: pr).rowSummary
                XCTAssertEqual(mixed.mark, .needsYou)
                XCTAssertEqual(mixed.status.text, "Needs you · working · " + problem + " · Which?")
                XCTAssertEqual(mixed.focusColumn, 1)
            }
        }
        XCTAssertEqual(workspace([column(0, .needsAttention, reason: .turnFinished)], pr: pullRequest(ci: "PENDING")).rowSummary.mark,
                       .checksRunning)
    }

    func testOnlyTheSelectedRowShowsItsColumns() throws {
        let columns = [column(0, .working), column(1, process: "zsh")]
        func chips(_ result: SidebarWorkspaceCardRenderResult) -> Int {
            result.hitAreas.filter { if case .column = $0.region { true } else { false } }.count
        }
        let other = workspace(columns, pr: pullRequest(ci: "PENDING"))
        let selected = workspace(columns, pr: pullRequest(ci: "PENDING"), isActive: true)
        XCTAssertEqual(chips(render(other)), 0)
        XCTAssertEqual(chips(render(selected)), 2)
        XCTAssertEqual(chips(render(workspace([column(0, .working)], isActive: true))), 0, "one column: the row says what it does")
        let twoLines = SidebarExpandedMetrics.rowPaddingY * 2 + SidebarExpandedMetrics.titleRowHeight
            + SidebarExpandedMetrics.sentenceGap + SidebarExpandedMetrics.sentenceLineHeight
        XCTAssertEqual(500 - render(other).bottomY, twoLines)
        XCTAssertEqual(500 - render(selected).bottomY, SidebarExpandedMetrics.workspaceHeight(for: selected, sidebarWidth: 260, now: Date()))
        XCTAssertGreaterThan(SidebarExpandedMetrics.workspaceHeight(for: selected, sidebarWidth: 260, now: Date()), twoLines)

        let waiting = render(workspace([column(0, .needsAttention, reason: .question("Which?"))]))
        let line = try XCTUnwrap(waiting.views.compactMap { $0 as? NSTextField }.first { $0.stringValue == "Needs you · Which?" })
        XCTAssertEqual(line.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, Theme.SidebarColor.waiting)
        let working = render(other).views.compactMap { $0 as? NSTextField }.first { $0.stringValue == "Working · #39" }
        XCTAssertEqual(working?.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, Theme.SidebarColor.textSecondary)
    }

    /// What stops a task wraps, up to three lines on another row and whole on
    /// the open one; any other sentence keeps to one line. The row is as
    /// tall as its lines, and the tooltip has what "…" cuts.
    func testTheSentenceWrapsUpToItsLimit() throws {
        let sentence = "Claude needs your permission to connect to the staging database before it runs the seed script, "
            + "because the credentials in the environment file expired last night and the script would stop halfway"
        func lines(_ info: WorkspaceInfo) -> Int { layout(info).sentence?.count ?? 0 }
        let waiting = workspace([column(0, .needsAttention, reason: .message(sentence))])
        XCTAssertEqual(lines(waiting), 3)
        XCTAssertEqual(lines(workspace([column()], blocker: sentence)), 3, "a blocker says what the task waits on")
        XCTAssertEqual(layout(workspace([column()], isActive: true, blocker: sentence)).sentence?.isCut, false)
        var done = workspace([column(0, .needsAttention, reason: .turnFinished)])
        done.turnStatusLine = sentence
        XCTAssertEqual(lines(done), 1)
        let broken = SidebarRowSummary(mark: .error, status: SidebarStatusLine(text: sentence, tone: .error), trailing: nil)
        XCTAssertEqual(broken.lineLimit(isOpen: false, needsChoice: false), 3, "what broke stops the task too")
        // Its own line breaks would spend those lines on blanks.
        XCTAssertEqual(status(workspace([column()], nextStep: "Write the importer\n\n then the export side ")), "Next · Write the importer then the export side")

        let oneLine = SidebarExpandedMetrics.rowPaddingY * 2 + SidebarExpandedMetrics.titleRowHeight
            + SidebarExpandedMetrics.sentenceGap + SidebarExpandedMetrics.sentenceLineHeight
        let row = render(waiting)
        let label = try XCTUnwrap(row.views.compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("Needs you · Claude needs") })
        XCTAssertEqual(label.frame.height, 3 * SidebarExpandedMetrics.sentenceLineHeight)
        let kept = String(label.stringValue.dropFirst("Needs you · ".count).dropLast())
        XCTAssertTrue(label.stringValue.hasSuffix("…") && sentence.hasPrefix(kept + " "), "after a whole word: \(label.stringValue)")
        XCTAssertTrue(label.toolTip?.contains(sentence) == true)
        XCTAssertEqual(500 - row.bottomY, oneLine + 2 * SidebarExpandedMetrics.sentenceLineHeight)

        // The open row's next step, under a sentence that says something
        // else: up to three lines, inside its row.
        let selected = render(workspace([column(0, .working)], branch: nil, isActive: true, nextStep: sentence))
        let step = try XCTUnwrap(selected.views.compactMap { $0 as? NSTextField }.first { $0.stringValue.hasSuffix(sentence) })
        XCTAssertEqual(step.frame.height, 3 * SidebarExpandedMetrics.actionLineHeight)
        XCTAssertEqual(step.frame.minY, selected.bottomY + SidebarExpandedMetrics.rowPaddingY, accuracy: 0.5)
    }

    /// Every piece of an open row stands under the one before, inside the
    /// row: what measures it draws it.
    func testAnOpenRowsPiecesNeverOverlap() {
        var full = workspace(
            [column(0, .working), column(1, process: "zsh")], pr: pullRequest(ci: "FAILURE"), isActive: true, nextStep: "Ask again on Monday",
            purpose: "Sign in with a passkey"
        )
        full.planSteps = (0..<3).map { SidebarPlanStep(title: "Step \($0)", isDone: $0 == 0, isForUser: false, id: "s\($0)") }
        full.reviewBadges = ReviewBadges(runs: [.codeReview: ReviewRun(head: "a", at: 1)], head: "b")
        full.pullSummary = SessionPullRequests.Summary(
            count: 3, references: ["P-1204", "P-1205", "P-1206"], taskIssues: [], currentIssue: nil,
            otherIssue: .init(reference: "#1204", status: .cancelled, cached: true)
        )
        for width in [240, 260, 360] as [CGFloat] {
            let result = render(full, width: width)
            let labels = result.views.compactMap { $0 as? NSTextField }.map(\.frame)
            let maxX = width - SidebarExpandedMetrics.workspaceInsetX - SidebarExpandedMetrics.cardPaddingX + SidebarExpandedMetrics.labelInset
            for (index, frame) in labels.enumerated() {
                XCTAssertGreaterThanOrEqual(frame.minY, result.bottomY)
                XCTAssertLessThanOrEqual(frame.maxX, maxX, "\(width)")
                for other in labels[(index + 1)...] { XCTAssertFalse(frame.insetBy(dx: 2, dy: 2).intersects(other), "\(width)") }
            }
        }
    }

    /// Rows change height as their text does. A list at its top stays at
    /// its top, and a list scrolled down keeps its topmost row in view
    /// where it is, whether a row above or below takes more lines.
    func testListKeepsItsPlaceWhenARowChangesHeight() throws {
        _ = NSApplication.shared
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 260, height: 300))
        let window = NSWindow(contentRect: sidebar.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        defer { window.close() }
        sidebar.isExpanded = true
        let sentence = String(repeating: "waiting for the search team to rotate the staging key ", count: 4)
        /// Twenty tasks, numbered as the store does: closing one renumbers
        /// those after it.
        func rows(blocked: Set<Int>, closed: Int? = nil, archived: Set<Int> = [], renamed: String = "") -> [WorkspaceInfo] {
            (0..<20).filter { $0 != closed }.enumerated().map { index, task in
                WorkspaceInfo(
                    id: "ws-\(task)", index: index, title: "Task \(task)\(renamed)", profileID: WorkspaceProfile.defaultID,
                    isInactive: archived.contains(task),
                    columnCount: 1, focusedColumn: 0, gitBranch: "fix/\(task)", notification: nil, isActive: false,
                    columns: [column()], prInfo: nil, diffStats: nil, purpose: nil, nextStep: nil,
                    blocker: blocked.contains(task) ? sentence : nil, phase: .active, lastSummary: nil, lastActivityAt: nil
                )
            }
        }
        let clip = sidebar.contentScrollView.contentView
        func hiddenAbove() -> CGFloat { sidebar.contentDocumentView.frame.height - clip.bounds.maxY }
        /// From the visible top down to the top of that task's row.
        func place(of task: Int) throws -> CGFloat {
            let index = try XCTUnwrap(sidebar.lastInfos.first { $0.id == "ws-\(task)" }?.index)
            let row = try XCTUnwrap(sidebar.hitAreas.first { if case .workspace(index) = $0.region { true } else { false } })
            return clip.bounds.maxY - row.frame.maxY
        }
        sidebar.update(profiles: [], workspaces: rows(blocked: []))
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(sidebar.contentDocumentView.frame.height, 600, "a list taller than the sidebar")
        XCTAssertEqual(hiddenAbove(), 0, accuracy: 0.5)
        let short = sidebar.contentDocumentView.frame.height
        sidebar.update(profiles: [], workspaces: rows(blocked: [15]))
        XCTAssertGreaterThan(sidebar.contentDocumentView.frame.height, short, "a row out of view grew")
        XCTAssertEqual(hiddenAbove(), 0, accuracy: 0.5, "the top stays")

        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.origin.y - 200))
        sidebar.contentScrollView.reflectScrolledClipView(clip)
        XCTAssertEqual(hiddenAbove(), 200, accuracy: 0.5)
        let inView = try XCTUnwrap(sidebar.hitAreas.compactMap { area -> Int? in
            guard case .workspace(let index) = area.region, clip.bounds.contains(area.frame) else { return nil }
            return index
        }.min())
        let before = try place(of: inView)
        sidebar.update(profiles: [], workspaces: rows(blocked: []))
        XCTAssertEqual(try place(of: inView), before, accuracy: 0.5, "a row below shrank")
        sidebar.update(profiles: [], workspaces: rows(blocked: [0]))
        XCTAssertEqual(try place(of: inView), before, accuracy: 0.5, "a row above grew")
        sidebar.update(profiles: [], workspaces: rows(blocked: [0, 15]))
        XCTAssertEqual(try place(of: inView), before, accuracy: 0.5, "a row below grew")
        XCTAssertGreaterThan(inView, 1)
        sidebar.update(profiles: [], workspaces: rows(blocked: [0, 15, inView + 1]))
        XCTAssertEqual(try place(of: inView), before, accuracy: 0.5, "the row under it grew: the topmost row holds the list")
        // With a row below changing height at once, or the list would
        // hold by itself.
        sidebar.update(profiles: [], workspaces: rows(blocked: [0], closed: 1))
        XCTAssertEqual(try place(of: inView), before, accuracy: 0.5, "a task above closed: the rows after it took new numbers")
        sidebar.update(profiles: [], workspaces: rows(blocked: [0, 15]))
        XCTAssertEqual(try place(of: inView), before, accuracy: 0.5, "a task above opened")

        // The row that holds the list is archived, the Archived list
        // unfolded: found again at the bottom, it doesn't take the list
        // there. The clip stays as it is.
        sidebar.update(profiles: [], workspaces: rows(blocked: [0, 15], closed: 1, archived: [19]))
        sidebar.toggleInactiveSection()
        clip.scroll(to: NSPoint(x: 0, y: sidebar.contentDocumentView.frame.height - clip.bounds.height - 200))
        sidebar.contentScrollView.reflectScrolledClipView(clip)
        let held = try XCTUnwrap(sidebar.hitAreas.compactMap { area -> (index: Int, top: CGFloat)? in
            guard case .workspace(let index) = area.region, area.frame.intersects(clip.bounds) else { return nil }
            return (index, area.frame.maxY)
        }.max { $0.top < $1.top }?.index)
        let heldTask = try XCTUnwrap(Int(try XCTUnwrap(sidebar.lastInfos.first { $0.index == held }).id.dropFirst(3)))
        var origin = clip.bounds.origin.y
        XCTAssertGreaterThan(origin, 100, "far from the bottom")
        sidebar.update(profiles: [], workspaces: rows(blocked: [0, 15], closed: 1, archived: [19, heldTask]))
        XCTAssertTrue(try XCTUnwrap(sidebar.lastInfos.first { $0.id == "ws-\(heldTask)" }).isInactive)
        XCTAssertEqual(clip.bounds.origin.y, origin, accuracy: 0.5, "the row that held the list moved")

        // Back at its top: what comes in above the first row shows.
        clip.scroll(to: NSPoint(x: 0, y: sidebar.contentDocumentView.frame.height - clip.bounds.height))
        sidebar.contentScrollView.reflectScrolledClipView(clip)
        let space = ProfileInfo(
            id: WorkspaceProfile.defaultID, name: "Acme", colorHex: "#78A3F7", isActive: true, workspaceCount: 20,
            taskCount: 20, attention: nil
        )
        sidebar.update(profiles: [space], workspaces: rows(blocked: [0, 15]))
        XCTAssertEqual(hiddenAbove(), 0, accuracy: 0.5, "the space picker, not hidden above the first row")

        // Past an end of the list, mid-bounce, the clip is the scroll
        // view's: a rebuild that moves nothing leaves it alone. (A clip
        // that takes any origin, as the scroll view's does while it
        // bounces.)
        let loose = UnconstrainedClipView(frame: clip.frame)
        sidebar.contentScrollView.contentView = loose
        sidebar.contentScrollView.documentView = sidebar.contentDocumentView
        let top = sidebar.contentDocumentView.frame.height - loose.bounds.height
        for (name, bounced) in [("past the top", top + 30), ("past the bottom", -30)] {
            loose.setBoundsOrigin(NSPoint(x: 0, y: bounced))
            XCTAssertEqual(loose.bounds.origin.y, bounced, "a clip that bounces")
            sidebar.update(profiles: [space], workspaces: rows(blocked: [0, 15], renamed: " (\(name))"))
            XCTAssertEqual(sidebar.contentDocumentView.frame.height - loose.bounds.height, top, accuracy: 0.01, "the same heights")
            XCTAssertEqual(loose.bounds.origin.y, bounced, accuracy: 0.01, name)
        }
    }

    func testAFinishedTurnSaysItsLine() {
        let finished = column(0, .needsAttention, reason: .turnFinished)
        XCTAssertEqual(workspace([finished]).rowSummary.status, SidebarStatusLine(text: "Done", tone: .neutral))
        XCTAssertEqual(workspace([finished]).rowSummary.mark, .idle, "the grey dot, as before")
        var lined = workspace([finished])
        lined.turnStatusLine = "fix pushed"
        XCTAssertEqual(lined.rowSummary.status, SidebarStatusLine(text: "Done · fix pushed", tone: .neutral))
    }

    /// A Mission question the sentence doesn't show (another column waits on
    /// the user first) keeps a block, or a line, that opens it.
    func testEveryMissionQuestionOpensFromTheRow() {
        let asking = column(0, .needsAttention, reason: .question("Which?"))
        var child = column(1)
        let question = SidebarMissionQuestion(questionID: "q", parentTitle: "web-main", text: "Keep it?", handOff: .parentClosed)
        child.missionQuestion = question
        let row = workspace([asking, child])
        XCTAssertEqual(row.rowSummary.status.text, "Needs you · Which?")
        XCTAssertEqual(row.cardActions, [.missionRecommendation(columnIndex: 1, question)])
        XCTAssertEqual(workspace([child]).rowSummary.sentence, "Needs you · a question", "its block has the question")
        XCTAssertEqual(workspace([child]).cardActions, [.missionRecommendation(columnIndex: 1, question)])
        let forParent = SidebarMissionQuestion(questionID: "q", parentTitle: "web-main", text: "Keep it?", handOff: nil)
        child.missionQuestion = forParent
        XCTAssertEqual(workspace([asking, child]).cardActions, [.missionQuestion(columnIndex: 1, forParent)])
        XCTAssertEqual(workspace([child]).cardActions, [], "the sentence shows it")

        var both = approving(0)
        both.missionQuestion = question
        XCTAssertEqual(workspace([both]).rowSummary.sentence, "Needs you · a question", "a click on it opens the question")
        XCTAssertTrue(render(workspace([both])).views.contains { ($0 as? NSTextField)?.stringValue == "claude wants to run" }, "over its command")

        // As long as it is, its area stays on it.
        child.missionQuestion = SidebarMissionQuestion(
            questionID: "q", parentTitle: String(repeating: "feat/a-very-long-branch-name-", count: 9), text: "Keep it?", handOff: nil
        )
        let long = render(workspace([child]))
        for area in long.hitAreas {
            guard case .link(_, let label) = area.region else { continue }
            XCTAssertTrue(label.frame.insetBy(dx: -4, dy: -3).contains(area.frame), "\(area.frame) of \(label.frame)")
        }
    }

    /// A question that waits on the user shows what its child recommends,
    /// with Dismiss, Reply… and Accept; an access question's says what it
    /// needs, without Accept. One its parent may still answer shows none on
    /// the row.
    func testAMissionRecommendationWaitsWithItsQuestion() {
        let question = SidebarMissionQuestion(
            questionID: "q", parentTitle: "Lead", text: "Which format?", handOff: .handedOver(why: "Yours."),
            kind: .decision, recommendation: "ISO 8601"
        )
        func row(_ question: SidebarMissionQuestion) -> WorkspaceInfo {
            var child = column(1)
            child.missionQuestion = question
            return workspace([child])
        }
        func answers(_ question: SidebarMissionQuestion) -> [SidebarMissionAnswer] {
            render(row(question)).hitAreas.compactMap {
                if case let .missionAnswer(_, 1, "q", answer) = $0.region { answer } else { nil }
            }
        }
        XCTAssertEqual(row(question).cardActions, [.missionRecommendation(columnIndex: 1, question)])
        XCTAssertEqual(answers(question), [.accept, .reply, .dismiss], "Accept at the right edge, then Reply…")
        var marked = question
        marked.recommendation = "Use **ISO** `8601`"
        let shown = SidebarWorkspaceCardRenderer(workspace: row(marked), sidebarWidth: 260, yOffset: 500).render().views
            .compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(shown.contains { $0.hasSuffix("Use **ISO** `8601`") }, "what Accept sends, as it is: \(shown)")
        var asked = column(1)
        asked.missionQuestion = question
        let turn = SidebarTurnQuestion(text: "Which format?", turnEndedAt: 1, isYesNo: false, columnID: UUID())
        asked.turnQuestion = turn
        XCTAssertEqual(
            workspace([asked]).cardActions, [.missionRecommendation(columnIndex: 1, question), .turnQuestion(columnIndex: 1, turn)],
            "the recommendation before a turn's question block asking it again"
        )
        var access = question
        access.kind = .access
        XCTAssertEqual(answers(access), [.reply, .dismiss], "accepting gives no access")
        var long = question
        long.recommendation = String(repeating: "Backfill from the archive, then drop it. ", count: 7)
        XCTAssertEqual(answers(long), [.reply, .dismiss], "Accept sends what the row shows whole only; the popover has the rest")
        let asking = SidebarMissionQuestion(
            questionID: "q", parentTitle: "Lead", text: "Which format?", handOff: nil, kind: .decision, recommendation: "ISO 8601"
        )
        XCTAssertEqual(row(asking).cardActions, [], "the Lead may still answer")
    }

    /// Put aside, a question leaves the row, its menu and its count; the open row keeps a grey line to answer it from.
    func testADismissedQuestionStaysOnTheOpenRowAlone() {
        func row(
            isActive: Bool, reason: AgentAttentionReason? = .turnFinished, handOff: SidebarMissionQuestion.HandOff? = nil, hasMovedOn: Bool = false
        ) -> WorkspaceInfo {
            var child = column(1, .needsAttention, reason: reason)
            child.missionQuestion = SidebarMissionQuestion(
                questionID: "q", parentTitle: "Lead", text: "Which format?", handOff: handOff, isDismissed: handOff == nil, hasMovedOn: hasMovedOn
            )
            return workspace([child], isActive: isActive)
        }
        func lines(_ info: WorkspaceInfo) -> [String] { render(info).views.compactMap { ($0 as? NSTextField)?.stringValue } }
        XCTAssertEqual(row(isActive: false, handOff: .parentClosed).dismissals(ofColumn: nil).flatMap(\.dismissals), [.missionQuestion(id: "q")])
        XCTAssertTrue(row(isActive: true).dismissals(ofColumn: nil).isEmpty)
        for isActive in [false, true] {
            XCTAssertEqual(row(isActive: isActive).rowSummary.mark, .idle)
            XCTAssertEqual(lines(row(isActive: isActive)).contains("Dismissed · Which format?"), isActive)
        }
        XCTAssertNil(row(isActive: false).columns[0].attention)
        XCTAssertEqual(row(isActive: false, hasMovedOn: true).columns[0].attention, .finished, "a turn ended since")
        XCTAssertEqual(row(isActive: false, reason: .askedInReply("Merge it?")).rowSummary.mark, .needsYou, "another question")
    }

    /// The row's menu puts aside what has no button there; a column's has its own questions alone.
    func testTheRowsMenuPutsAsideEachThingItSays() {
        let (asking, resting) = (UUID(), UUID())
        var asked = column(0)
        (asked.id, asked.questionAskedAt) = (asking, 5)
        var paused = column(1)
        paused.deferredAgent = SidebarDeferredAgent(agent: .claude, summary: "claude session", columnID: resting, asked: "Renew it?")
        var row = workspace([asked, paused])
        row.isResident = true
        row.followUp = .stopped("#39 still fails its checks")
        let questions: [SidebarDismissal] = [.turnQuestion(columnID: asking, askedAt: 5), .restingQuestion(columnID: resting)]
        XCTAssertEqual(row.dismissals(ofColumn: nil).map(\.title), [SidebarView.dismissQuestionTitle, SidebarView.dismissFollowUpTitle])
        XCTAssertEqual(row.dismissals(ofColumn: nil).flatMap(\.dismissals), questions + [.followUpStop(workspaceID: "ws", words: "#39 still fails its checks")])
        XCTAssertEqual(row.dismissals(ofColumn: 1).flatMap(\.dismissals), [questions[1]])
        row = workspace([column(0, .needsAttention, reason: .permission(tool: "Bash", summary: "ls"))])
        XCTAssertTrue(row.dismissals(ofColumn: nil).isEmpty, "its agent can't go on without the user")
    }

    /// A question's buttons act like Allow / Deny: one click, pressed and
    /// released on the same button of the same question, armed.
    func testOnlyASingleClickReleasedOnTheSameMissionAnswerActs() {
        let accept = SidebarHitRegion.missionAnswer(workspaceIndex: 2, columnIndex: 1, questionID: "q", answer: .accept)
        let moved = SidebarHitRegion.missionAnswer(workspaceIndex: 0, columnIndex: 3, questionID: "q", answer: .accept)
        func click(
            _ released: SidebarHitRegion?, clicks: Int = 1, armedAtPress: Bool = true, armedAtRelease: Bool = true
        ) -> SidebarMissionAnswerClick? {
            SidebarView.missionAnswerClick(SidebarButtonClick(
                pressed: accept, released: released, clickCount: clicks, armedAtPress: armedAtPress, armedAtRelease: armedAtRelease
            ))
        }
        XCTAssertEqual(click(moved), SidebarMissionAnswerClick(workspaceIndex: 0, columnIndex: 3, questionID: "q", answer: .accept))
        XCTAssertEqual(SidebarView.armedButtonKey(for: accept), SidebarView.armedButtonKey(for: moved), "the same button wherever it is")
        XCTAssertNil(click(.missionAnswer(workspaceIndex: 2, columnIndex: 1, questionID: "q", answer: .dismiss)), "slid onto Dismiss")
        XCTAssertNil(click(.missionAnswer(workspaceIndex: 2, columnIndex: 1, questionID: "r", answer: .accept)), "another question")
        XCTAssertNil(click(.actionBlock(workspaceIndex: 2)))
        XCTAssertNil(click(accept, clicks: 2))
        XCTAssertNil(click(accept, armedAtPress: false))
        XCTAssertNil(click(accept, armedAtRelease: false))
    }

    /// A click on a row that waits on the user brings up the asking column,
    /// whose chip only shows once the row is selected; another row, or the
    /// selected one, keeps the workspace's focused column.
    func testClickingAWaitingRowFocusesTheAskingColumn() {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
        sidebar.isExpanded = true
        var waiting = workspace([column(0), column(2, .needsAttention, reason: .question("Which?"))])
        waiting = WorkspaceInfo(
            id: "waiting", index: 1, title: "Waiting", profileID: WorkspaceProfile.defaultID, isInactive: false,
            columnCount: 2, focusedColumn: 0, gitBranch: nil, notification: nil, isActive: false, columns: waiting.columns,
            prInfo: nil, diffStats: nil, purpose: nil, nextStep: nil, blocker: nil, phase: .active, lastSummary: nil,
            lastActivityAt: nil
        )
        sidebar.update(profiles: [], workspaces: [workspace([column()], isActive: true), waiting])
        var columns: [String] = []
        var workspaces: [Int] = []
        sidebar.onColumnClicked = { columns.append("\($0):\($1)") }
        sidebar.onWorkspaceClicked = { workspaces.append($0) }

        sidebar.clickRow(1)
        sidebar.clickRow(4)
        XCTAssertEqual(columns, ["1:2"])
        XCTAssertEqual(workspaces, [4])
    }

    /// The space's Lead sits above the Tasks header: its sign, its title,
    /// its sentence while it works or waits on the user, no columns.
    func testLeadRowSitsAboveTasks() throws {
        var lead = workspace([column(0, .working)], isActive: true)
        lead = WorkspaceInfo(
            id: "lead", index: 0, title: "Lead", profileID: WorkspaceProfile.defaultID, isInactive: false,
            columnCount: 1, focusedColumn: 0, gitBranch: nil, notification: nil, isActive: true, columns: lead.columns,
            prInfo: nil, diffStats: nil, purpose: nil, nextStep: nil, blocker: nil, phase: .active, lastSummary: nil,
            lastActivityAt: nil
        )
        lead.isLead = true
        XCTAssertEqual(layout(lead).pieces.count, 1)
        XCTAssertEqual(layout(lead).sentence?.text.string, "Working")
        let result = render(lead)
        XCTAssertFalse(result.hitAreas.contains { if case .column = $0.region { true } else { false } }, "no chips")
        var resting = column()
        resting.deferredAgent = SidebarDeferredAgent(agent: .claude, summary: "claude session", columnID: UUID())
        var paused = workspace([resting])
        paused.isLead = true
        let title = try XCTUnwrap(render(paused).views.compactMap { $0 as? NSTextField }.first { $0.stringValue == "Fix login" })
        XCTAssertEqual(title.toolTip?.contains("Paused"), true, "its row has no sentence")
        var planned = workspace([column()], isActive: true, nextStep: "merge the train")
        planned.isLead = true
        XCTAssertTrue(render(planned).views.contains { ($0 as? NSTextField)?.stringValue.hasSuffix("merge the train") == true }, "its next step")

        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
        sidebar.isExpanded = true
        sidebar.update(profiles: [], workspaces: [lead, workspace([column()])])
        let leadRow = try XCTUnwrap(sidebar.hitAreas.first { if case .workspace(0) = $0.region { true } else { false } })
        let taskRow = try XCTUnwrap(sidebar.hitAreas.first { if case .workspace(4) = $0.region { true } else { false } })
        let tasks = try XCTUnwrap(sidebar.expandedViews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "Tasks" })
        XCTAssertGreaterThan(leadRow.frame.minY, tasks.frame.maxY)
        XCTAssertLessThan(taskRow.frame.maxY, tasks.frame.minY)

        var asked = column(1)
        let question = SidebarMissionQuestion(questionID: "q", parentTitle: "you", text: "Ship it?", handOff: .parentClosed)
        asked.missionQuestion = question
        var askingLead = lead
        askingLead = WorkspaceInfo(
            id: "lead", index: 0, title: "Lead", profileID: WorkspaceProfile.defaultID, isInactive: false,
            columnCount: 1, focusedColumn: 0, gitBranch: nil, notification: nil, isActive: true, columns: [asked],
            prInfo: nil, diffStats: nil, purpose: nil, nextStep: nil, blocker: nil, phase: .active, lastSummary: nil,
            lastActivityAt: nil
        )
        askingLead.isLead = true
        XCTAssertEqual(askingLead.cardActions, [.missionRecommendation(columnIndex: 1, question)])
        XCTAssertTrue(render(askingLead).views.contains { ($0 as? NSTextField)?.stringValue == "Ship it?" }, "the question itself")
    }
}

/// A clip view past an end of its document, as a scroll view's is while
/// it bounces.
private final class UnconstrainedClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect { proposedBounds }
}
