import AppKit
import XCTest
@testable import Nirux

/// Living rows: the line of light under a task whose agent works, and the
/// check its mark draws when a turn ends.
@MainActor
final class SidebarRowMotionTests: XCTestCase {
    private func column(_ status: AgentStatus = .idle, reason: AgentAttentionReason? = nil) -> ColumnInfo {
        ColumnInfo(
            index: 0, processName: "claude", abbreviatedCwd: nil, isFocused: false, isWebView: false, webTitle: nil,
            terminalTitle: nil, agentStatus: status, isEditor: false, editorFileName: nil, attentionReason: reason
        )
    }

    private func row(
        _ columns: [ColumnInfo], id: String = "ws", index: Int = 0, isLead: Bool = false, archived: Bool = false,
        pullRequest: PRInfo? = nil, isActive: Bool = false, lastActivityAt: TimeInterval? = nil
    ) -> WorkspaceInfo {
        WorkspaceInfo(
            id: id, index: index, title: "checkout", profileID: WorkspaceProfile.defaultID, isInactive: archived,
            columnCount: columns.count, focusedColumn: 0, gitBranch: "feat/checkout", notification: nil, isActive: isActive,
            columns: columns, prInfo: pullRequest, diffStats: nil, purpose: nil, nextStep: nil, blocker: nil,
            phase: archived ? .parked : .active, lastSummary: nil, lastActivityAt: lastActivityAt, isLead: isLead
        )
    }

    private var finished: ColumnInfo { column(.needsAttention, reason: .turnFinished) }
    private let permission = AgentAttentionReason.permission(tool: "Bash", summary: "x")
    private let now: CFTimeInterval = 5_000

    private func views(
        _ info: WorkspaceInfo, animates: Bool = true, turnEndedAt: CFTimeInterval? = nil
    ) -> [NSView] {
        SidebarWorkspaceCardRenderer(
            workspace: info, sidebarWidth: 260, yOffset: 500, animates: animates, turnEndedAt: turnEndedAt, now: now
        ).render().views
    }

    private func lines(in views: [NSView]) -> [NSView] {
        views.filter { $0.identifier == SidebarWorkspaceCardRenderer.workingLineID }
    }

    private func checks(in views: [NSView]) -> [NSView] {
        views.filter { $0.identifier == SidebarWorkspaceCardRenderer.turnEndCheckID }
    }

    /// A clock the test moves by hand.
    private final class Clock {
        var time: CFTimeInterval = 5_000
        var date = Date(timeIntervalSince1970: 1_795_262_400)
    }

    private func sidebar(_ rows: [WorkspaceInfo], clock: Clock = Clock()) -> SidebarView {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 260, height: 660))
        sidebar.clock = { clock.time }
        sidebar.wallClock = { clock.date }
        sidebar.isExpanded = true
        sidebar.update(profiles: [], workspaces: rows)
        return sidebar
    }

    private func checkStart(in sidebar: SidebarView) -> CFTimeInterval? {
        checks(in: sidebar.expandedViews).first?.layer?.sublayers?.first?
            .animation(forKey: SidebarWorkspaceCardRenderer.checkDrawKey)?.beginTime
    }

    // MARK: - The working line

    /// One thin line along the bottom of a working row, running for as
    /// long as the agent works, in step with every other row's and under
    /// the lights' frame rate; the dot itself stands still.
    func testAWorkingRowRunsALineOfLight() throws {
        let rendered = SidebarWorkspaceCardRenderer(
            workspace: row([column(.working)]), sidebarWidth: 260, yOffset: 500, now: now
        ).render()
        let line = try XCTUnwrap(lines(in: rendered.views).first)
        XCTAssertEqual(lines(in: rendered.views).count, 1)
        let band = try XCTUnwrap(line.layer?.sublayers?.first)
        let run = try XCTUnwrap(band.animation(forKey: SidebarWorkspaceCardRenderer.workingLineKey))
        XCTAssertEqual(run.repeatCount, .infinity)
        XCTAssertEqual(run.preferredFrameRateRange.maximum, 15, "no more frames than the lights ask for")
        // Timed from the clock: wherever the row is rebuilt, its pass
        // began when the clock's did.
        let pass = SidebarWorkspaceCardRenderer.workingLineDuration
        XCTAssertEqual(run.beginTime, now - now.truncatingRemainder(dividingBy: pass), accuracy: 0.001)
        XCTAssertEqual(run.timeOffset, 0)
        // The band rests out of sight, and what leaves the line is cut.
        XCTAssertLessThanOrEqual(band.frame.maxX, 0)
        XCTAssertEqual(line.layer?.masksToBounds, true)
        let rowFrame = try XCTUnwrap(rendered.hitAreas.last?.frame)
        XCTAssertTrue(rowFrame.contains(line.frame), "inside the row")
        XCTAssertLessThan(line.frame.minY - rowFrame.minY, 3, "along its bottom edge")
        XCTAssertLessThanOrEqual(line.frame.height, 2, "thin")
        XCTAssertTrue(rendered.views.allSatisfy { $0.layer?.animation(forKey: "breathe") == nil }, "one movement, not two")

        XCTAssertEqual(lines(in: views(row([column(.working)], isLead: true))).count, 1, "the Lead's row too")
        XCTAssertTrue(views(row([column(.working)], isLead: true)).allSatisfy { $0.layer?.animation(forKey: "breathe") == nil })
    }

    /// No line without work, nor while rows may not move; a row that
    /// needs the user says so, even while another of its columns works.
    func testNoLineWithoutWorkOrWithoutMovement() {
        XCTAssertEqual(lines(in: views(row([column()]))).count, 0)
        let waiting = row([column(.needsAttention, reason: permission), column(.working)])
        XCTAssertEqual(waiting.rowSummary.mark, .needsYou)
        XCTAssertEqual(lines(in: views(waiting)).count, 0)
        XCTAssertEqual(lines(in: views(row([column(.working)]), animates: false)).count, 0)
    }

    // MARK: - The turn end's check

    /// A turn that just ended draws a check where the mark is, and the
    /// grey dot waits for it. Both are timed from the turn's end, so a
    /// rebuilt row carries on; once the time is over the dot alone shows.
    func testATurnsEndDrawsACheckThenTheDot() throws {
        let done = row([finished])
        XCTAssertEqual(done.rowSummary.mark, .idle)

        let during = views(done, turnEndedAt: now - 0.5)
        let check = try XCTUnwrap(checks(in: during).first?.layer?.sublayers?.first as? CAShapeLayer)
        XCTAssertEqual(check.opacity, 0, "gone by itself once its time is over")
        XCTAssertNotNil(check.path)
        XCTAssertEqual(check.strokeColor, Theme.Color.working.cgColor, "a green stroke")
        XCTAssertGreaterThan(check.lineWidth, 0)
        let draw = try XCTUnwrap(check.animation(forKey: SidebarWorkspaceCardRenderer.checkDrawKey))
        let show = try XCTUnwrap(check.animation(forKey: "show") as? CAKeyframeAnimation)
        XCTAssertEqual(show.values?.first as? Int, 1, "visible while it draws")
        XCTAssertEqual(show.values?.last as? Int, 0)
        let waiting = during.compactMap { $0.layer?.animation(forKey: "wait") as? CAKeyframeAnimation }
        XCTAssertEqual(waiting.count, 1, "the dot waits its turn")
        XCTAssertEqual(waiting.first?.values?.first as? Int, 0)
        XCTAssertEqual(waiting.first?.values?.last as? Int, 1)
        for animation in [draw, show, try XCTUnwrap(waiting.first)] as [CAAnimation] {
            XCTAssertEqual(animation.beginTime, now - 0.5, "from the turn's end, not from this rebuild")
            XCTAssertEqual(animation.fillMode, .backwards)
        }

        let after = views(done, turnEndedAt: now - SidebarWorkspaceCardRenderer.checkDuration - 0.01)
        XCTAssertEqual(checks(in: after).count, 0)
        XCTAssertTrue(after.allSatisfy { $0.layer?.animation(forKey: "wait") == nil })

        XCTAssertEqual(checks(in: views(done)).count, 0, "no turn ended")
        XCTAssertEqual(checks(in: views(done, animates: false, turnEndedAt: now)).count, 0, "rows may not move")
    }

    /// The check takes the grey dot's place on a task's full row, nowhere
    /// else: a row that says something else keeps its mark, and an
    /// archived task's compact row stays quiet.
    func testOnlyATasksGreyDotDrawsTheCheck() {
        XCTAssertEqual(checks(in: views(row([finished]), turnEndedAt: now)).count, 1, "a grey dot")
        XCTAssertEqual(checks(in: views(row([column()]), turnEndedAt: now)).count, 1, "its branch line: grey as well")
        var standing = row([finished])
        standing.turnStatusLine = "fix pushed, CI green"
        XCTAssertEqual(standing.rowSummary.mark, .finished)
        let over = views(standing, turnEndedAt: now)
        XCTAssertEqual(checks(in: over).count, 1, "over the grey check of a finished turn's line")
        let greyCheck = over.filter { $0.layer?.animation(forKey: "wait") != nil }
        XCTAssertEqual(greyCheck.count, 1)
        XCTAssertEqual((greyCheck.first?.subviews.first as? StateIconView)?.icon, StateIcon(.finished), "the grey check waits its turn")

        let stillWorking = row([finished, column(.working)])
        XCTAssertEqual(checks(in: views(stillWorking, turnEndedAt: now)).count, 0)
        let waiting = row([column(.needsAttention, reason: permission)])
        XCTAssertEqual(checks(in: views(waiting, turnEndedAt: now)).count, 0)
        let broke = row([column()], pullRequest: PRInfo(
            number: 7, state: .open, isDraft: false, ciStatus: "FAILURE", checks: [], reviewDecision: nil, mergeable: nil,
            url: "https://example.test/pull/7", additions: nil, deletions: nil, changedFiles: nil
        ))
        XCTAssertEqual(broke.rowSummary.mark, .error)
        XCTAssertEqual(checks(in: views(broke, turnEndedAt: now)).count, 0)

        let archived = row([column()], archived: true)
        XCTAssertTrue(archived.showsCompactRow)
        XCTAssertEqual(checks(in: views(archived, turnEndedAt: now)).count, 0)
    }

    // MARK: - In the sidebar

    /// The sidebar redraws the row whose turn ended, that row only, keeps
    /// the check across its other rebuilds, and forgets it once it is over.
    func testTheSidebarShowsATurnsEndOnItsRow() throws {
        let clock = Clock()
        let other = row([column()], id: "other", index: 1)
        let sidebar = sidebar([row([finished]), other], clock: clock)
        XCTAssertEqual(checks(in: sidebar.expandedViews).count, 0)

        let start = clock.time
        sidebar.noteTurnEnded(workspaceIDs: ["ws"])
        XCTAssertEqual(Array(sidebar.turnEndNotedAt.keys), ["ws"])
        let check = try XCTUnwrap(checks(in: sidebar.expandedViews).first)
        XCTAssertEqual(checks(in: sidebar.expandedViews).count, 1)
        // Both in the list's own coordinates.
        let ownRow = try XCTUnwrap(sidebar.hitAreas.first { area in
            if case .workspace(0) = area.region { return true }
            return false
        }?.frame)
        XCTAssertTrue(ownRow.contains(check.frame), "its row, not the other")

        // Another rebuild in the middle: the check carries on, timed from
        // the same moment.
        clock.time = start + 1
        sidebar.update(profiles: [], workspaces: [row([finished]), row([column(.working)], id: "other", index: 1)])
        let rebuilt = try XCTUnwrap(checks(in: sidebar.expandedViews).first)
        XCTAssertFalse(rebuilt === check, "a new view")
        XCTAssertEqual(checkStart(in: sidebar), start)

        sidebar.noteTurnEnded(workspaceIDs: [])
        XCTAssertEqual(Array(sidebar.turnEndNotedAt.keys), ["ws"], "still drawing")
        // Over: forgotten, and a rebuild draws the dot alone.
        clock.time = start + SidebarWorkspaceCardRenderer.checkDuration + 0.1
        sidebar.update(profiles: [], workspaces: [row([finished]), other])
        XCTAssertEqual(checks(in: sidebar.expandedViews).count, 0)
        sidebar.noteTurnEnded(workspaceIDs: [])
        XCTAssertTrue(sidebar.turnEndNotedAt.isEmpty)
    }

    /// Nothing is noted, and nothing rebuilt, for a turn end that can't
    /// show: a row that waits on the user, an archived task's row (compact
    /// or folded away), the Lead, the rail, rows that may not move.
    func testATurnEndThatCannotShowIsNotNoted() {
        // Archived, not compact (it offers its clean-up), and not listed
        // while Archived is folded.
        var folded = row([finished], id: "folded", index: 4, archived: true)
        folded.mergedCleanup = .available
        XCTAssertFalse(folded.showsCompactRow)
        XCTAssertEqual(folded.rowSummary.mark, .idle)
        let rows = [
            row([finished, column(.needsAttention, reason: permission)], id: "waits", index: 0),
            row([finished], id: "lead", index: 1, isLead: true),
            row([finished], id: "archived", index: 2, archived: true), row([finished], id: "done", index: 3), folded
        ]
        let sidebar = sidebar(rows)
        let built = sidebar.expandedViews.first
        for id in ["waits", "lead", "archived", "folded", "gone"] {
            sidebar.noteTurnEnded(workspaceIDs: [id])
            XCTAssertNil(sidebar.turnEndNotedAt[id], id)
            XCTAssertNil(sidebar.owedTurnEnds[id], id)
        }
        XCTAssertTrue(sidebar.expandedViews.first === built, "no rebuild for nothing")

        sidebar.isExpanded = false
        sidebar.noteTurnEnded(workspaceIDs: ["done"])
        XCTAssertTrue(sidebar.turnEndNotedAt.isEmpty, "the rail has no row to draw it on")
        sidebar.isExpanded = true
        sidebar.animates = false
        sidebar.noteTurnEnded(workspaceIDs: ["done"])
        XCTAssertTrue(sidebar.turnEndNotedAt.isEmpty, "rows may not move")

        sidebar.animates = true
        sidebar.noteTurnEnded(workspaceIDs: ["done"])
        XCTAssertEqual(Array(sidebar.turnEndNotedAt.keys), ["done"])
        XCTAssertEqual(checks(in: sidebar.expandedViews).count, 1)

        // Archived unfolded: its full row is on screen and draws its
        // check; a compact one still doesn't.
        sidebar.toggleInactiveSection()
        sidebar.noteTurnEnded(workspaceIDs: ["archived"])
        XCTAssertNil(sidebar.turnEndNotedAt["archived"])
        sidebar.noteTurnEnded(workspaceIDs: ["folded"])
        XCTAssertNotNil(sidebar.turnEndNotedAt["folded"])
    }

    /// A row still at work when its turn end is noted (Codex's closing
    /// output reads as work for a few seconds; another agent of the task
    /// works on) is owed its check: it draws from its start when the row
    /// turns grey, if that comes soon, and never half-way.
    func testARowStillAtWorkIsOwedItsCheckForAMoment() {
        let clock = Clock()
        let busy = row([finished, column(.working)], id: "busy")
        let grey = row([finished, finished], id: "busy")
        let sidebar = sidebar([busy], clock: clock)
        let start = clock.time
        sidebar.noteTurnEnded(workspaceIDs: ["busy"])
        XCTAssertTrue(sidebar.turnEndNotedAt.isEmpty, "nothing to draw on a working row")
        XCTAssertEqual(Array(sidebar.owedTurnEnds.keys), ["busy"])
        XCTAssertEqual(checks(in: sidebar.expandedViews).count, 0)

        // Still at work at the next refresh: still owed.
        clock.time = start + 1
        sidebar.update(profiles: [], workspaces: [busy])
        XCTAssertEqual(Array(sidebar.owedTurnEnds.keys), ["busy"])

        // It turns grey: the check starts now, not when it was noted.
        clock.time = start + 3
        sidebar.update(profiles: [], workspaces: [grey])
        XCTAssertEqual(checks(in: sidebar.expandedViews).count, 1)
        XCTAssertEqual(checkStart(in: sidebar), start + 3)
        XCTAssertTrue(sidebar.owedTurnEnds.isEmpty)

        // Too late: no check for old news, whether the row turns grey
        // then or works on.
        let late = self.sidebar([busy], clock: clock)
        let longer = self.sidebar([busy], clock: clock)
        late.noteTurnEnded(workspaceIDs: ["busy"])
        longer.noteTurnEnded(workspaceIDs: ["busy"])
        clock.time += SidebarView.turnEndGrace + 0.1
        late.update(profiles: [], workspaces: [grey])
        XCTAssertEqual(checks(in: late.expandedViews).count, 0)
        XCTAssertTrue(late.owedTurnEnds.isEmpty)
        longer.update(profiles: [], workspaces: [busy])
        XCTAssertTrue(longer.owedTurnEnds.isEmpty, "owed no longer")

        // Something else to say by then: the row's wait, not a check.
        let asked = self.sidebar([busy], clock: clock)
        asked.noteTurnEnded(workspaceIDs: ["busy"])
        clock.time += 1
        asked.update(profiles: [], workspaces: [row([finished, column(.needsAttention, reason: permission)], id: "busy")])
        XCTAssertTrue(asked.owedTurnEnds.isEmpty)
        clock.time += 1
        asked.update(profiles: [], workspaces: [grey])
        XCTAssertEqual(checks(in: asked.expandedViews).count, 0)

        // Rows may no longer move: nothing is owed.
        let still = self.sidebar([busy], clock: clock)
        still.noteTurnEnded(workspaceIDs: ["busy"])
        still.animates = false
        still.update(profiles: [], workspaces: [grey])
        XCTAssertTrue(still.owedTurnEnds.isEmpty)
        still.animates = true
        XCTAssertEqual(checks(in: still.expandedViews).count, 0)
    }

    /// The working rows' lines come and go with `animates`.
    func testTheSidebarsLinesFollowAnimates() {
        let sidebar = sidebar([row([column(.working)])])
        XCTAssertEqual(lines(in: sidebar.expandedViews).count, 1)
        sidebar.animates = false
        XCTAssertEqual(lines(in: sidebar.expandedViews).count, 0)
        sidebar.animates = true
        XCTAssertEqual(lines(in: sidebar.expandedViews).count, 1)
    }

    // MARK: - Cards taken back

    /// What views show, in their order: kind, place, text, tooltip, what
    /// VoiceOver says, tint (clear or none alike).
    private func drawn(_ views: [NSView]) -> [String] {
        views.map { view in
            [
                "\(type(of: view))", "\(view.frame)", (view as? NSTextField)?.attributedStringValue.string ?? "",
                view.toolTip ?? "", view.accessibilityLabel() ?? "",
                view.layer?.backgroundColor.flatMap { $0.alpha > 0 ? "\($0.components ?? [])" : nil } ?? "clear", "\(view.isHidden)"
            ].joined(separator: " | ")
        }
    }

    /// The list's views and where it takes a click.
    private func drawn(_ sidebar: SidebarView) -> [String] {
        drawn(sidebar.contentDocumentView.subviews)
            + sidebar.hitAreas.map { "\($0.frame) \($0.region)".replacingOccurrences(of: "0x[0-9a-f]+", with: "", options: .regularExpression) }
    }

    /// A rebuild takes back each card whose row, clock, width and motion
    /// read the same: moved where the list puts it now, in the views' order
    /// a build from nothing has (VoiceOver reads it), its line of light
    /// running on, drawn as that build draws it.
    func testARebuildTakesBackTheCardsThatStayTheSame() throws {
        let clock = Clock()
        let rows = [row([column(.working)], id: "a"), row([column()], id: "b", index: 1), row([column()], id: "c", index: 2)]
        let sidebar = sidebar(rows, clock: clock)
        let cards = try (0..<3).map { try XCTUnwrap(sidebar.cardHoverViews[$0]) }
        let lowestTop = cards[2].frame.maxY
        let line = try XCTUnwrap(lines(in: sidebar.expandedViews).first)

        let selected = [rows[0], row([column()], id: "b", index: 1, isActive: true), rows[2]]
        clock.time += 1
        sidebar.update(profiles: [], workspaces: selected)
        XCTAssertTrue(sidebar.cardHoverViews[0] === cards[0])
        XCTAssertFalse(sidebar.cardHoverViews[1] === cards[1], "its row changed")
        XCTAssertTrue(sidebar.cardHoverViews[2] === cards[2])
        XCTAssertLessThan(cards[2].frame.maxY, lowestTop, "under a taller row")
        XCTAssertTrue(lines(in: sidebar.expandedViews).first === line)
        XCTAssertNotNil(line.layer?.sublayers?.first?.animation(forKey: SidebarWorkspaceCardRenderer.workingLineKey))
        XCTAssertEqual(drawn(sidebar), drawn(self.sidebar(selected, clock: clock)))
    }

    /// A card is drawn again once anything it draws changes: the clock, its
    /// question's wait above all ("Asking Lead · 3m"), its age; the list's
    /// width; whether rows move. None is kept while a task's row opens, and
    /// each is again once it has opened, its birth still noted.
    func testACardIsDrawnAgainWhenWhatItShowsChanges() throws {
        let clock = Clock()
        var child = column(.working)
        child.missionQuestion = SidebarMissionQuestion(
            questionID: "q", parentTitle: "Lead", text: "Keep the old format?", handOff: nil,
            askedAt: clock.date.timeIntervalSince1970 - 150
        )
        let rows = [row([child], id: "a"), row([column()], id: "b", index: 1, lastActivityAt: clock.date.timeIntervalSince1970 - 10)]
        let sidebar = sidebar(rows, clock: clock)
        func says(_ text: String) -> Bool { sidebar.expandedViews.contains { ($0 as? NSTextField)?.stringValue == text } }
        func cards() throws -> [NSView] { try (0..<2).map { try XCTUnwrap(sidebar.cardHoverViews[$0]) } }
        XCTAssertTrue(says("Asking Lead · 2m"))
        var before = try cards()

        clock.date += 20
        sidebar.rebuildContent()
        XCTAssertTrue(try cards().elementsEqual(before, by: ===), "the same minute")
        clock.date += 20
        sidebar.rebuildContent()
        XCTAssertTrue(says("Asking Lead · 3m"))
        XCTAssertFalse(try cards()[0] === before[0], "its wait")
        XCTAssertTrue(try cards()[1] === before[1])
        XCTAssertEqual(drawn(sidebar), drawn(self.sidebar(rows, clock: clock)))
        before = try cards()
        clock.date += 20
        sidebar.rebuildContent()
        XCTAssertTrue(try cards()[0] === before[0])
        XCTAssertFalse(try cards()[1] === before[1], "its age")
        XCTAssertEqual(drawn(sidebar), drawn(self.sidebar(rows, clock: clock)))

        before = try cards()
        sidebar.setFrameSize(NSSize(width: 300, height: 660))
        sidebar.rebuildContent()
        XCTAssertFalse(try zip(cards(), before).contains { $0 === $1 }, "another width")

        before = try cards()
        sidebar.noteBirth(workspaceID: "b")
        XCTAssertFalse(try zip(cards(), before).contains { $0 === $1 }, "rows move")
        let moving = try cards()
        clock.time += 1
        sidebar.rebuildContent()
        XCTAssertFalse(try zip(cards(), moving).contains { $0 === $1 }, "none kept while they move")
        clock.time += SidebarView.birthDuration
        sidebar.rebuildContent()
        let opened = try cards()
        sidebar.rebuildContent()
        XCTAssertNotNil(sidebar.rowOpensAt["b"])
        XCTAssertTrue(try cards().elementsEqual(opened, by: ===), "kept once the row has opened")
    }

    /// A card is drawn again while its turn's end plays, and taken back once
    /// it is over, though the turn's end stays noted until the next one.
    func testACardIsTakenBackOnceItsTurnsEndIsOver() throws {
        let clock = Clock()
        let sidebar = sidebar([row([finished]), row([column()], id: "other", index: 1)], clock: clock)
        sidebar.noteTurnEnded(workspaceIDs: ["ws"])
        let playing = try XCTUnwrap(sidebar.cardHoverViews[0])
        let other = try XCTUnwrap(sidebar.cardHoverViews[1])
        clock.time += 1
        sidebar.rebuildContent()
        XCTAssertEqual(checks(in: sidebar.expandedViews).count, 1)
        XCTAssertFalse(sidebar.cardHoverViews[0] === playing, "its check plays on")
        XCTAssertTrue(sidebar.cardHoverViews[1] === other)
        clock.time += SidebarWorkspaceCardRenderer.checkDuration
        sidebar.rebuildContent()
        XCTAssertEqual(checks(in: sidebar.expandedViews).count, 0)
        let over = try XCTUnwrap(sidebar.cardHoverViews[0])
        sidebar.rebuildContent()
        XCTAssertNotNil(sidebar.turnEndNotedAt["ws"])
        XCTAssertTrue(sidebar.cardHoverViews[0] === over, "kept once its check is over")
    }

    /// A card taken back comes in unlit, as one drawn again: no row lit, no
    /// link underlined. The pointer lights its row after the build, and its
    /// link once it moves.
    func testATakenBackCardComesInUnlit() throws {
        var asking = column()
        asking.missionQuestion = SidebarMissionQuestion(
            questionID: "q", parentTitle: "Lead", text: "Keep the old format?", handOff: nil,
            askedAt: Clock().date.timeIntervalSince1970 - 150
        )
        let rows = [row([asking], id: "a"), row([column()], id: "b", index: 1)]
        let sidebar = sidebar(rows)
        let card = try XCTUnwrap(sidebar.cardHoverViews[0])
        let link = try XCTUnwrap(sidebar.hitAreas.lazy.compactMap { area -> (frame: NSRect, label: NSTextField)? in
            guard case .link(_, let label) = area.region else { return nil }
            return (area.frame, label)
        }.first)
        func pointAtLink() throws {
            sidebar.mouseMoved(with: try XCTUnwrap(NSEvent.mouseEvent(
                with: .mouseMoved, location: sidebar.contentDocumentView.convert(NSPoint(x: link.frame.midX, y: link.frame.midY), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
            )))
        }
        func underlined() -> Bool {
            let text = link.label.attributedStringValue
            var found = false
            text.enumerateAttribute(.underlineStyle, in: NSRange(location: 0, length: text.length)) { style, _, _ in
                if style != nil { found = true }
            }
            return found
        }
        try pointAtLink()
        XCTAssertTrue(underlined())
        sidebar.setHoverTarget(.menuBadge(0))
        XCTAssertEqual(sidebar.menuBadgeViews[0]?.isHovered, true)
        sidebar.rebuildContent()
        XCTAssertTrue(sidebar.cardHoverViews[0] === card)
        XCTAssertNil(sidebar.hoveredTarget)
        XCTAssertEqual(sidebar.menuBadgeViews[0]?.isHovered, false)
        XCTAssertEqual(sidebar.menuBadgeViews[0]?.isCardHovered, false)
        XCTAssertFalse(underlined(), "its link too")
        XCTAssertEqual(drawn(sidebar), drawn(self.sidebar(rows)))
        try pointAtLink()
        XCTAssertTrue(underlined(), "once the pointer moves")
    }

    /// At another width no card is taken back: the last build's cards are
    /// gone before the next one builds, not built beside.
    func testAWidthChangeDropsTheCardsBeforeItBuilds() throws {
        let clock = Clock()
        let sidebar = sidebar((0..<4).map { row([column()], id: "r\($0)", index: $0) }, clock: clock)
        let before = sidebar.contentDocumentView.subviews.count
        // The build reads the wall clock for each card: how many views the list holds then.
        var held: [Int] = []
        sidebar.wallClock = { [weak sidebar] in
            held.append(sidebar?.contentDocumentView.subviews.count ?? 0)
            return clock.date
        }
        sidebar.setFrameSize(NSSize(width: 300, height: sidebar.frame.height))
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(sidebar.lastLayoutSize?.width, 300)
        let after = sidebar.contentDocumentView.subviews.count
        XCTAssertLessThanOrEqual(try XCTUnwrap(held.max()), max(before, after))
    }

    /// Cards taken back in another order, their features swapped in the
    /// plan, are put in the order a build that draws every card leaves.
    func testCardsTakenBackInAnotherOrderAreInTheBuiltOrder() throws {
        // Feature a open; b's folded, its task on screen.
        let rows = [row([column()], id: "a"), row([column()], id: "b", index: 1, isActive: true)]
        func plan(_ order: [String]) throws -> Plan {
            var plan = Plan()
            for id in order.reversed() {
                try plan.add(Plan.Line(id: "f" + id, kind: .feature, title: "Feature " + id, by: .user, at: 1), to: .top)
                try plan.add(
                    Plan.Line(id: "s" + id, kind: .session, title: "Task " + id, by: .lead, at: 1, workspaceID: id), to: .under("f" + id)
                )
            }
            return plan
        }
        let sidebar = sidebar(rows)
        sidebar.plan = try plan(["a", "b"])
        sidebar.featureFold = SidebarView.FeatureFold(open: "fa", onScreen: sidebar.onScreenTaskID)
        sidebar.rebuildContent()
        let cards = try (0..<2).map { try XCTUnwrap(sidebar.cardHoverViews[$0]) }
        @MainActor func aIsAbove() throws -> Bool {
            try XCTUnwrap(sidebar.rowFrame(workspaceID: "a")).minY > XCTUnwrap(sidebar.rowFrame(workspaceID: "b")).minY
        }
        let wasAbove = try aIsAbove()

        sidebar.plan = try plan(["b", "a"])
        sidebar.rebuildContent()
        XCTAssertTrue(sidebar.cardHoverViews[0] === cards[0] && sidebar.cardHoverViews[1] === cards[1], "both taken back")
        XCTAssertNotEqual(try aIsAbove(), wasAbove, "the two cards swapped")
        let fresh = self.sidebar(rows)
        fresh.plan = try plan(["b", "a"])
        fresh.featureFold = sidebar.featureFold
        fresh.rebuildContent()
        XCTAssertEqual(drawn(sidebar), drawn(fresh))
    }

    /// A build that takes back no card leaves the views as it added them, as
    /// a build drawing every card does: the plan's field it shows stays
    /// among the rows, where it came in.
    func testABuildThatTakesBackNoCardLeavesItsOrder() throws {
        let clock = Clock()
        let sidebar = sidebar([row([column()], id: "a"), row([column()], id: "b", index: 1)], clock: clock)
        let window = NSWindow(contentRect: sidebar.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView?.addSubview(sidebar)
        var plan = Plan()
        try plan.add(Plan.Line(id: "t1", kind: .todo, title: "Reply to the printer", by: .user, at: 1), to: .top)
        sidebar.plan = plan
        // Its row opening, no card is taken back.
        sidebar.noteBirth(workspaceID: "b")
        sidebar.compose(SidebarView.PlanComposer(kind: .toDo))
        let order = sidebar.contentDocumentView.subviews
        let built = Set(sidebar.expandedViews.map(ObjectIdentifier.init))
        let field = try XCTUnwrap(order.firstIndex { $0 === sidebar.planField })
        XCTAssertTrue(order[..<field].contains { built.contains(ObjectIdentifier($0)) }, "what was built before it stays before it")
        XCTAssertEqual(order.filter { built.contains(ObjectIdentifier($0)) }.map(ObjectIdentifier.init), sidebar.expandedViews.map(ObjectIdentifier.init))
    }

    /// The plan's field keeps the keyboard while a rebuild puts the cards
    /// taken back in the built order around it, and reads before the rows,
    /// as a rebuild that draws every card leaves it.
    func testThePlansFieldKeepsTheKeyboardWhileTheCardsAreReordered() throws {
        let rows = [row([column()], id: "a"), row([column()], id: "b", index: 1), row([column()], id: "c", index: 2)]
        let sidebar = sidebar(rows)
        let window = NSWindow(contentRect: sidebar.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView?.addSubview(sidebar)
        var plan = Plan()
        try plan.add(Plan.Line(id: "t1", kind: .todo, title: "Reply to the printer", by: .user, at: 1), to: .top)
        sidebar.plan = plan
        // Its cards built with the plan: the build that shows the field takes them back.
        sidebar.rebuildContent()
        @MainActor func fieldReadsFirst() throws -> Bool {
            let order = sidebar.contentDocumentView.subviews
            let built = Set(sidebar.expandedViews.map(ObjectIdentifier.init))
            return try XCTUnwrap(order.firstIndex { $0 === sidebar.planField }) < XCTUnwrap(order.firstIndex { built.contains(ObjectIdentifier($0)) })
        }
        sidebar.compose(SidebarView.PlanComposer(kind: .toDo))
        let editor = try XCTUnwrap(sidebar.planField.currentEditor())
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertTrue(try fieldReadsFirst(), "from the build that shows it")
        let lowest = try XCTUnwrap(sidebar.cardHoverViews[2])

        sidebar.update(profiles: [], workspaces: [rows[0], row([column()], id: "b", index: 1, isActive: true), rows[2]])
        XCTAssertTrue(sidebar.cardHoverViews[2] === lowest, "taken back, under a card drawn again")
        let order = sidebar.contentDocumentView.subviews
        let built = Set(sidebar.expandedViews.map(ObjectIdentifier.init))
        XCTAssertEqual(order.filter { built.contains(ObjectIdentifier($0)) }.map(ObjectIdentifier.init), sidebar.expandedViews.map(ObjectIdentifier.init))
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertTrue(sidebar.planField.currentEditor() === editor)
        XCTAssertTrue(try fieldReadsFirst())
    }

    /// What a card draws from the wall clock is its `Clock`: its age, its
    /// question's wait, its spend's idle time, and on the selected row when
    /// its reviews ran. Drawn at two times, a card draws the same exactly
    /// when the two clocks read the same.
    func testACardsClockIsWhatItDrawsFromTheTime() throws {
        let start = Date(timeIntervalSince1970: 1_795_262_400)
        var child = column(.working)
        child.missionQuestion = SidebarMissionQuestion(
            questionID: "q", parentTitle: "Lead", text: "Keep the old format?", handOff: nil,
            askedAt: start.timeIntervalSince1970 - 150
        )
        let session = UsageSession(
            key: UsageSessionKey(.claude, "s"), attribution: UsageAttribution(spaceID: "space", taskID: "ws"), contextTokens: 300_000,
            events: [UsageEvent(
                timestamp: start.timeIntervalSince1970 - 3_590, model: "claude-opus-5-5", counts: TokenCounts(input: 4_200_000),
                contextTokens: 300_000, subagentID: nil
            )]
        )
        for isActive in [false, true] {
            var row = row([child], isActive: isActive, lastActivityAt: start.timeIntervalSince1970 - 100)
            row.usage = SidebarTaskUsage(UsageReport(sessions: [session], now: start.timeIntervalSince1970), taskID: "ws")
            row.reviewBadges = ReviewBadges(runs: [.codeReview: ReviewRun(head: "abc", at: start.timeIntervalSince1970 - 30)], head: "abc")
            let times = stride(from: 0.0, through: 150, by: 0.5).map { start + $0 }
            let drawings = times.map { drawn(SidebarWorkspaceCardRenderer(workspace: row, sidebarWidth: 260, yOffset: 500, now: now, date: $0).render().views) }
            let clocks = times.map { SidebarWorkspaceCardRenderer.Clock(row, at: $0) }
            var flips = 0
            for step in 1..<times.count {
                XCTAssertEqual(clocks[step] == clocks[step - 1], drawings[step] == drawings[step - 1], "\(times[step]), selected: \(row.isActive)")
                if clocks[step] != clocks[step - 1] { flips += 1 }
            }
            XCTAssertGreaterThanOrEqual(flips, isActive ? 30 : 9, "the age, the wait and the idle time each turn; the reviews' seconds")
        }
    }
}
