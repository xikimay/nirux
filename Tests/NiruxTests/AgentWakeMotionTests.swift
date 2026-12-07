import AppKit
import XCTest
@testable import Nirux

/// A kept agent's row as it sleeps, wakes and asks (SidebarView+Wakes): at
/// rest until its wake its eyes are shut; falling asleep they close and a
/// "z" floats off as its "Next" line comes in; waking they open and blink
/// once; asking, its row grows, the rows under it following, and its
/// buttons come in one after another. Rows that may not move only show
/// their state.
@MainActor
final class AgentWakeMotionTests: XCTestCase {
    private final class Clock {
        var time: CFTimeInterval = 7_000
    }

    private let columnID = UUID()

    private func row(
        _ id: String, index: Int, kept: Bool = true, wake: AgentWake.State? = nil, asks: Bool = false, works: Bool = false,
        line: String = "Next: Dec 12 · renewal"
    ) -> WorkspaceInfo {
        let question = SidebarTurnQuestion(text: "Shall I renew it?", turnEndedAt: 1_005, isYesNo: true, columnID: columnID)
        let columns = asks ? [ColumnInfo(
            index: 1, processName: "claude", abbreviatedCwd: "~/Health", isFocused: false, isWebView: false,
            webTitle: nil, terminalTitle: nil, agentStatus: .needsAttention, isEditor: false, editorFileName: nil,
            attentionReason: .askedInReply(question.text), turnQuestion: question, id: columnID
        )] : works ? [ColumnInfo(
            index: 1, processName: "claude", abbreviatedCwd: "~/Health", isFocused: false, isWebView: false,
            webTitle: nil, terminalTitle: nil, agentStatus: .working, isEditor: false, editorFileName: nil
        )] : []
        var info = WorkspaceInfo(
            id: id, index: index, title: id, profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: columns.count,
            focusedColumn: 0, gitBranch: nil, notification: nil, isActive: false, columns: columns, prInfo: nil,
            diffStats: nil, purpose: nil, nextStep: nil, blocker: nil, phase: .active, lastSummary: nil, lastActivityAt: nil
        )
        info.isResident = kept
        info.wake = wake.map { SidebarWake(state: $0, line: $0 == .next ? line : "Wake waits · prompt busy") }
        return info
    }

    private func sidebar(_ rows: [WorkspaceInfo], clock: Clock, animates: Bool = true) -> SidebarView {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 260, height: 660))
        sidebar.clock = { clock.time }
        sidebar.isExpanded = true
        sidebar.animates = animates
        sidebar.update(profiles: [], workspaces: rows)
        return sidebar
    }

    private func face(of id: String, in sidebar: SidebarView) throws -> StateIconView {
        let frame = try XCTUnwrap(sidebar.rowFrame(workspaceID: id))
        return try XCTUnwrap(sidebar.expandedViews.filter { frame.contains(sidebar.convert($0.frame, from: $0.superview)) }
            .flatMap(\.subviews).compactMap { $0 as? StateIconView }.first(where: \.showsFace))
    }

    private func sleepMotion(in sidebar: SidebarView) -> NSView? {
        sidebar.expandedViews.first { $0.identifier == SidebarWorkspaceCardRenderer.sleepMotionID }
    }

    /// The overlay's eyes, each with its animations.
    private func eyes(in overlay: NSView) throws -> [CAShapeLayer] {
        let drawn = try XCTUnwrap(overlay.layer?.sublayers?.first?.sublayers)
        return drawn.compactMap { $0 as? CAShapeLayer }.filter { $0.animation(forKey: SidebarWorkspaceCardRenderer.eyesKey) != nil }
    }

    private func label(_ text: String, in sidebar: SidebarView) throws -> NSTextField {
        try XCTUnwrap(sidebar.expandedViews.compactMap { $0 as? NSTextField }.first { $0.stringValue == text })
    }

    func testAKeptAgentAtRestUntilItsWakeSleeps() throws {
        let rows = [row("asleep", index: 0, wake: .next), row("waking", index: 1, wake: .waking), row("asking", index: 2, wake: .next, asks: true)]
        let sidebar = sidebar(rows, clock: Clock())
        XCTAssertTrue(try face(of: "asleep", in: sidebar).eyesShut)
        XCTAssertNoThrow(try label("Next: Dec 12 · renewal", in: sidebar))
        XCTAssertFalse(try face(of: "waking", in: sidebar).eyesShut, "its time came")
        XCTAssertFalse(try face(of: "asking", in: sidebar).eyesShut, "a question wakes it")
        XCTAssertNil(sleepMotion(in: sidebar), "at rest nothing moves")
    }

    /// Its eyes close, each about its own centre, over the face that waits
    /// under them; a "z" floats off after; its line comes in. A rebuild in
    /// the middle carries on; once over, the shut face alone is left.
    func testFallingAsleepClosesItsEyesThenAZFloatsOff() throws {
        let clock = Clock()
        let sidebar = sidebar([row("kept", index: 0)], clock: clock)
        let start = clock.time
        sidebar.update(profiles: [], workspaces: [row("kept", index: 0, wake: .next)])
        for _ in 0..<2 {
            let overlay = try XCTUnwrap(sleepMotion(in: sidebar))
            let eyes = try eyes(in: overlay)
            XCTAssertEqual(eyes.count, 2)
            for eye in eyes {
                let close = try XCTUnwrap(eye.animation(forKey: SidebarWorkspaceCardRenderer.eyesKey) as? CABasicAnimation)
                XCTAssertEqual(close.beginTime, start)
                XCTAssertEqual(close.duration, 0.24, accuracy: 0.001)
                XCTAssertEqual((close.toValue as? NSValue)?.caTransform3DValue.m22 ?? 0, StateIcon.shutScale.height, accuracy: 0.001)
                XCTAssertEqual(eye.transform.m11, StateIcon.shutScale.width, accuracy: 0.001, "stays shut")
                XCTAssertNil(eye.animation(forKey: SidebarWorkspaceCardRenderer.blinkKey))
            }
            let z = try XCTUnwrap(overlay.layer?.sublayers?.compactMap { $0 as? CATextLayer }.first)
            XCTAssertEqual(z.string as? String, "z")
            XCTAssertEqual(z.animation(forKey: SidebarWorkspaceCardRenderer.floatKey)?.beginTime ?? 0, start + 0.35, accuracy: 0.001)
            XCTAssertNotNil(try face(of: "kept", in: sidebar).superview?.layer?.animation(forKey: SidebarWorkspaceCardRenderer.faceWaitKey))
            let line = try label("Next: Dec 12 · renewal", in: sidebar)
            XCTAssertEqual(line.layer?.animation(forKey: SidebarWorkspaceCardRenderer.arriveKey)?.beginTime, start)
            clock.time += 0.5
            sidebar.rebuildContent()
        }
        clock.time = start + SidebarView.AgentMoment.fallAsleepDuration
        sidebar.update(profiles: [], workspaces: [row("kept", index: 0, wake: .next)])
        sidebar.rebuildContent()
        XCTAssertNil(sleepMotion(in: sidebar))
        XCTAssertTrue(try face(of: "kept", in: sidebar).eyesShut)
    }

    /// Its wake is read whole at the sidebar's default width: a reason too
    /// long for one line takes a second, never cut. Falling asleep, the
    /// rows under its row follow its new size.
    func testItsWakeIsReadWhole() throws {
        let clock = Clock()
        let long = "Next: Mon 9:00 AM · quarterly review of the insurance"
        let rest = [row("kept", index: 0, wake: .next), row("task", index: 1, kept: false)]
        let sidebar = sidebar(rest, clock: clock)
        let before = try XCTUnwrap(sidebar.rowFrame(workspaceID: "kept"))
        let start = clock.time
        sidebar.update(profiles: [], workspaces: [row("kept", index: 0, wake: .next, line: long), rest[1]])
        let line = try label(long, in: sidebar)
        XCTAssertGreaterThan(line.attributedStringValue.size().width, line.frame.width, "too long for one line")
        XCTAssertEqual(line.frame.height, 2 * SidebarExpandedMetrics.statusRowHeight)
        let grown = try XCTUnwrap(sidebar.rowFrame(workspaceID: "kept")).height - before.height
        XCTAssertEqual(grown, SidebarExpandedMetrics.statusRowHeight, accuracy: 0.5)

        // Falling asleep on it, or awake (a failed wake after "Wake waits"):
        // the rows under it follow.
        var failed = row("kept", index: 0, wake: .waking)
        let why = "its terminal closed before its prompt was free"
        failed.wake = SidebarWake(state: .failed(why: why), line: "Wake failed · " + why)
        for (from, to) in [(row("kept", index: 0), row("kept", index: 0, wake: .next, line: long)), (row("kept", index: 0, wake: .waking), failed)] {
            let changing = self.sidebar([from, rest[1]], clock: clock)
            let was = try XCTUnwrap(changing.rowFrame(workspaceID: "kept"))
            changing.update(profiles: [], workspaces: [to, rest[1]])
            let change = try XCTUnwrap(changing.rowFrame(workspaceID: "kept")).height - was.height
            XCTAssertGreaterThan(change, 0.5)
            let under = try XCTUnwrap(changing.rowFrame(workspaceID: "task"))
            let following = changing.expandedViews.filter { under.insetBy(dx: -1, dy: -1).contains(changing.convert($0.frame, from: $0.superview)) }
            XCTAssertFalse(following.isEmpty)
            for view in following {
                let spring = view.layer?.animation(forKey: SidebarView.agentResizeKey(of: "kept"))
                let follow = try XCTUnwrap(spring as? CASpringAnimation, to.wake?.line ?? "")
                XCTAssertEqual((follow.fromValue as? NSNumber)?.doubleValue ?? 0, Double(change), accuracy: 0.5)
                XCTAssertEqual(follow.beginTime, start)
            }
        }
    }

    /// Two kept agents changing size in the same refresh (two "every
    /// morning" agents falling asleep at once): the views under both follow
    /// both, a spring for each; those between them follow the first only.
    func testTwoAgentsResizingTogetherAddUp() throws {
        let clock = Clock()
        let long = "Next: Mon 9:00 AM · quarterly review of the insurance"
        let awake = [row("first", index: 0), row("second", index: 1), row("task", index: 2, kept: false)]
        let sidebar = sidebar(awake, clock: clock)
        let ids = ["first", "second", "task"]
        let before = try ids.map { try XCTUnwrap(sidebar.rowFrame(workspaceID: $0)) }
        let start = clock.time
        sidebar.update(profiles: [], workspaces: [
            row("first", index: 0, wake: .next, line: long), row("second", index: 1, wake: .next, line: long), awake[2]
        ])
        let after = try ids.map { try XCTUnwrap(sidebar.rowFrame(workspaceID: $0)) }
        let (first, second) = (after[0].height - before[0].height, after[1].height - before[1].height)
        XCTAssertGreaterThan(first, 0.5)
        XCTAssertGreaterThan(second, 0.5)
        @MainActor func views(in row: NSRect) -> [NSView] {
            sidebar.expandedViews.filter { row.insetBy(dx: -1, dy: -1).contains(sidebar.convert($0.frame, from: $0.superview)) }
        }
        @MainActor func offsets(of view: NSView) -> [String: Double] {
            let keys = view.layer?.animationKeys()?.filter { $0.hasPrefix(SidebarView.agentResizeKey) } ?? []
            return Dictionary(uniqueKeysWithValues: keys.map { key in
                let spring = view.layer?.animation(forKey: key) as? CASpringAnimation
                XCTAssertEqual(spring?.beginTime, start)
                XCTAssertEqual(spring?.isAdditive, true)
                return (key, (spring?.fromValue as? NSNumber)?.doubleValue ?? 0)
            })
        }
        let under = views(in: after[2])
        XCTAssertFalse(under.isEmpty)
        for view in under {
            let moves = offsets(of: view)
            XCTAssertEqual(Set(moves.keys), [SidebarView.agentResizeKey(of: "first"), SidebarView.agentResizeKey(of: "second")])
            XCTAssertEqual(moves.values.reduce(0, +), Double(first + second), accuracy: 0.5)
        }
        let between = views(in: after[1])
        XCTAssertFalse(between.isEmpty)
        for view in between {
            let moves = offsets(of: view)
            XCTAssertEqual(Array(moves.keys), [SidebarView.agentResizeKey(of: "first")])
            XCTAssertEqual(moves.values.first ?? 0, Double(first), accuracy: 0.5)
        }
    }

    /// The rows under an agent that woke and changed size follow it longer
    /// (0.9 s) than its eyes open (0.85 s): no card under it is kept until
    /// they have, so none is taken back with its spring on.
    func testACardUnderAWakingAgentIsKeptOnlyOnceItsRowsHaveFollowed() throws {
        let clock = Clock()
        let long = "Next: Mon 9:00 AM · quarterly review of the insurance"
        let task = row("task", index: 1, kept: false)
        let sidebar = sidebar([row("kept", index: 0, wake: .next, line: long), task], clock: clock)
        let start = clock.time
        sidebar.update(profiles: [], workspaces: [row("kept", index: 0, works: true), task])
        XCTAssertEqual(sidebar.agentMoments["kept"]?.kind, .woke)
        let follows = { (card: NSView) in card.layer?.animation(forKey: SidebarView.agentResizeKey(of: "kept")) != nil }
        clock.time = start + 0.87
        sidebar.rebuildContent()
        let following = try XCTUnwrap(sidebar.cardHoverViews[1])
        XCTAssertTrue(follows(following), "its row still follows")
        clock.time = start + 1
        sidebar.rebuildContent()
        let rebuilt = try XCTUnwrap(sidebar.cardHoverViews[1])
        XCTAssertFalse(rebuilt === following, "drawn again")
        XCTAssertFalse(follows(rebuilt))
    }

    /// Its time come, its eyes open, then blink once; at work, it turns
    /// green, and its work line comes on, only after the blink.
    func testWakingOpensItsEyesAndBlinksOnce() throws {
        let clock = Clock()
        let sidebar = sidebar([row("kept", index: 0, wake: .next)], clock: clock)
        let start = clock.time
        sidebar.update(profiles: [], workspaces: [row("kept", index: 0, works: true)])
        let overlay = try XCTUnwrap(sleepMotion(in: sidebar))
        XCTAssertNil(overlay.layer?.sublayers?.compactMap { $0 as? CATextLayer }.first, "no z")
        for eye in try eyes(in: overlay) {
            let open = try XCTUnwrap(eye.animation(forKey: SidebarWorkspaceCardRenderer.eyesKey) as? CABasicAnimation)
            XCTAssertEqual((open.fromValue as? NSValue)?.caTransform3DValue.m22 ?? 0, StateIcon.shutScale.height, accuracy: 0.001)
            XCTAssertTrue(CATransform3DIsIdentity(eye.transform), "stays open")
            let blink = try XCTUnwrap(eye.animation(forKey: SidebarWorkspaceCardRenderer.blinkKey) as? CAKeyframeAnimation)
            XCTAssertEqual(blink.beginTime, start + 0.35, accuracy: 0.001)
            XCTAssertEqual(blink.values?.count, 3, "once")
            let green = try XCTUnwrap(eye.animation(forKey: SidebarWorkspaceCardRenderer.colourKey + "fillColor") as? CABasicAnimation)
            XCTAssertEqual(green.beginTime + green.duration, start + SidebarView.AgentMoment.wakeDuration, accuracy: 0.001)
            XCTAssertGreaterThan(green.beginTime, blink.beginTime + blink.duration / 2, "after the blink's middle")
            XCTAssertNotEqual(green.fromValue as! CGColor, Theme.Color.working.cgColor)
        }
        let line = try XCTUnwrap(sidebar.expandedViews.first { $0.identifier == SidebarWorkspaceCardRenderer.workingLineID })
        let hold = try XCTUnwrap(line.layer?.sublayers?.first?.animation(forKey: SidebarWorkspaceCardRenderer.colourKey) as? CAKeyframeAnimation)
        XCTAssertEqual(hold.beginTime, start)
        XCTAssertEqual(hold.values?.first as? Int, 0, "out of sight until then")
        XCTAssertFalse(try face(of: "kept", in: sidebar).eyesShut)
    }

    /// Asking, its row grows and the rows under it follow from where they
    /// were; its face pops amber; its buttons come in one after another.
    /// Answered, it takes its size back.
    func testAskingGrowsItsRowAndItsButtonsComeInOneAfterAnother() throws {
        let clock = Clock()
        let rest = [row("kept", index: 0, wake: .next), row("task", index: 1, kept: false)]
        let sidebar = sidebar(rest, clock: clock)
        let before = try XCTUnwrap(sidebar.rowFrame(workspaceID: "kept"))
        let start = clock.time
        let asking = [row("kept", index: 0, wake: .next, asks: true), rest[1]]
        sidebar.update(profiles: [], workspaces: asking)
        let after = try XCTUnwrap(sidebar.rowFrame(workspaceID: "kept"))
        let grown = after.height - before.height
        XCTAssertGreaterThan(grown, 10)
        let under = try XCTUnwrap(sidebar.rowFrame(workspaceID: "task"))
        let following = sidebar.expandedViews.filter { under.insetBy(dx: -1, dy: -1).contains(sidebar.convert($0.frame, from: $0.superview)) }
        XCTAssertFalse(following.isEmpty)
        for view in following + [try label("Tasks", in: sidebar)] {
            let follow = try XCTUnwrap(view.layer?.animation(forKey: SidebarView.agentResizeKey(of: "kept")) as? CASpringAnimation)
            XCTAssertEqual((follow.fromValue as? NSNumber)?.doubleValue ?? 0, Double(grown), accuracy: 0.5)
            XCTAssertEqual(follow.beginTime, start)
            XCTAssertTrue(follow.isAdditive)
        }
        let buttons = sidebar.expandedViews.filter { $0 is SidebarBadgeView && after.contains(sidebar.convert($0.frame, from: $0.superview)) }
        let arrivals = buttons.compactMap { $0.layer?.animation(forKey: SidebarWorkspaceCardRenderer.arriveKey)?.beginTime }.sorted()
        XCTAssertEqual(arrivals.count, 4, "Yes, No, Reply…, Dismiss; not the row's own")
        for (position, time) in arrivals.enumerated() { XCTAssertEqual(time, start + 0.2 + 0.05 * Double(position), accuracy: 0.001) }
        let pop = try XCTUnwrap(try face(of: "kept", in: sidebar).superview?.layer?.animation(forKey: SidebarWorkspaceCardRenderer.askPopKey))
        XCTAssertTrue((pop as? CAPropertyAnimation)?.isAdditive == true, "over AppKit's own transform of the face's layer")

        // Answered: its button goes down and comes back up.
        clock.time += 5
        var answers: [String] = []
        sidebar.onTurnAnswer = { _, answer, _ in answers.append("\(answer)") }
        let yesArea = try XCTUnwrap(sidebar.hitAreas.first { if case .turnAnswer(_, _, _, .yes) = $0.region { true } else { false } })
        let yes = try XCTUnwrap(SidebarView.armedButtonKey(for: yesArea.region).flatMap { sidebar.approvalButtonViews[$0] })
        waitUntil("Yes armed") { sidebar.pressApprovalButton(yesArea.region) }
        XCTAssertEqual(answers.count, 1)
        XCTAssertNotNil(yes.superview, "the button on screen")
        let press = try XCTUnwrap(yes.layer?.animation(forKey: SidebarView.answerPressKey) as? CAKeyframeAnimation)
        XCTAssertEqual(press.beginTime, clock.time)
        XCTAssertEqual((press.values?[1] as? NSValue)?.caTransform3DValue.m11 ?? 1, 0.9, accuracy: 0.001)
        XCTAssertEqual((press.values?.last as? NSValue)?.caTransform3DValue.m11, 1, "back up")
        XCTAssertTrue(press.isAdditive, "over AppKit's own transform of the button's layer")

        let answered = clock.time
        sidebar.update(profiles: [], workspaces: rest)
        let back = try XCTUnwrap(sidebar.rowFrame(workspaceID: "task"))
        let rising = sidebar.expandedViews.filter { back.insetBy(dx: -1, dy: -1).contains(sidebar.convert($0.frame, from: $0.superview)) }
        for view in rising {
            let follow = try XCTUnwrap(view.layer?.animation(forKey: SidebarView.agentResizeKey(of: "kept")) as? CASpringAnimation)
            XCTAssertEqual((follow.fromValue as? NSNumber)?.doubleValue ?? 0, -Double(grown), accuracy: 0.5)
            XCTAssertEqual(follow.beginTime, answered)
        }
    }

    /// Reduce Motion, or "Animate the interface" off: the same states, shut
    /// eyes, amber and its size, without a movement.
    func testWithoutMotionItOnlyTakesItsState() throws {
        let clock = Clock()
        let sidebar = sidebar([row("kept", index: 0), row("task", index: 1, kept: false)], clock: clock, animates: false)
        sidebar.update(profiles: [], workspaces: [row("kept", index: 0, wake: .next), row("task", index: 1, kept: false)])
        XCTAssertNil(sleepMotion(in: sidebar))
        XCTAssertTrue(try face(of: "kept", in: sidebar).eyesShut)
        XCTAssertNil(try label("Next: Dec 12 · renewal", in: sidebar).layer?.animation(forKey: SidebarWorkspaceCardRenderer.arriveKey))
        sidebar.update(profiles: [], workspaces: [row("kept", index: 0, wake: .next, asks: true), row("task", index: 1, kept: false)])
        XCTAssertTrue(sidebar.expandedViews.allSatisfy {
            let keys = $0.layer?.animationKeys() ?? []
            return !keys.contains { $0.hasPrefix(SidebarView.agentResizeKey) } && !keys.contains(SidebarWorkspaceCardRenderer.arriveKey)
        })
        let yesArea = try XCTUnwrap(sidebar.hitAreas.first { if case .turnAnswer(_, _, _, .yes) = $0.region { true } else { false } })
        let yes = try XCTUnwrap(SidebarView.armedButtonKey(for: yesArea.region).flatMap { sidebar.approvalButtonViews[$0] })
        sidebar.onTurnAnswer = { _, _, _ in }
        waitUntil("Yes armed") { sidebar.pressApprovalButton(yesArea.region) }
        XCTAssertNil(yes.layer?.animation(forKey: SidebarView.answerPressKey), "it answers without going down")
        sidebar.update(profiles: [], workspaces: [row("kept", index: 0, wake: .waking), row("task", index: 1, kept: false)])
        XCTAssertNil(sleepMotion(in: sidebar))
    }

    /// A step of the user's, a blocker, a paused Claude or a pull request
    /// ready to merge or with checks running says itself before the wake,
    /// its eyes open.
    func testWhatNeedsTheUserComesBeforeItsWake() throws {
        var step = row("kept", index: 0, wake: .next)
        step.planSteps = [SidebarPlanStep(title: "Sign the form", isDone: false, isForUser: true)]
        var paused = WorkspaceInfo(
            id: "kept", index: 0, title: "kept", profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: 1,
            focusedColumn: 0, gitBranch: nil, notification: nil, isActive: false, columns: [{
                var column = ColumnInfo(
                    index: 0, processName: nil, abbreviatedCwd: "~/Health", isFocused: false, isWebView: false, webTitle: nil,
                    terminalTitle: nil, agentStatus: .idle, isEditor: false, editorFileName: nil
                )
                column.deferredAgent = SidebarDeferredAgent(agent: .claude, summary: "claude --resume", columnID: columnID)
                return column
            }()], prInfo: nil, diffStats: nil, purpose: nil, nextStep: nil, blocker: nil, phase: .active, lastSummary: nil, lastActivityAt: nil
        )
        paused.isResident = true
        paused.wake = SidebarWake(state: .next, line: "Next: Dec 12 · renewal")
        var blocked = WorkspaceInfo(
            id: "kept", index: 0, title: "kept", profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: 0,
            focusedColumn: 0, gitBranch: nil, notification: nil, isActive: false, columns: [], prInfo: nil, diffStats: nil,
            purpose: nil, nextStep: nil, blocker: "the bank's answer", phase: .active, lastSummary: nil, lastActivityAt: nil
        )
        blocked.isResident = true
        blocked.wake = paused.wake
        var checks = WorkspaceInfo(
            id: "kept", index: 0, title: "kept", profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: 0,
            focusedColumn: 0, gitBranch: "feat/renewal", notification: nil, isActive: false, columns: [],
            prInfo: PRInfo(number: 812, state: .open, isDraft: false, ciStatus: "PENDING", checks: [], reviewDecision: nil,
                           mergeable: nil, url: "u", additions: nil, deletions: nil, changedFiles: nil),
            diffStats: nil, purpose: nil, nextStep: nil, blocker: nil, phase: .active, lastSummary: nil, lastActivityAt: nil
        )
        checks.isResident = true
        checks.wake = paused.wake
        for (info, line) in [
            (step, "Needs you · Sign the form"), (blocked, "Blocked · the bank's answer"), (paused, "Paused · Resume"),
            (checks, "#812 · checks running"),
        ] {
            XCTAssertEqual(info.rowSummary.status.text, line)
            XCTAssertFalse(info.sleeps, line)
        }
        XCTAssertTrue(row("kept", index: 0, wake: .next).sleeps, "its wake said, its eyes shut")
    }

    /// The answer's press is a kept agent's: another task's button answers
    /// as before.
    func testOnlyAKeptAgentsButtonGoesDown() throws {
        let sidebar = sidebar([row("task", index: 0, kept: false, asks: true)], clock: Clock())
        sidebar.onTurnAnswer = { _, _, _ in }
        let yesArea = try XCTUnwrap(sidebar.hitAreas.first { if case .turnAnswer(_, _, _, .yes) = $0.region { true } else { false } })
        let yes = try XCTUnwrap(SidebarView.armedButtonKey(for: yesArea.region).flatMap { sidebar.approvalButtonViews[$0] })
        waitUntil("Yes armed") { sidebar.pressApprovalButton(yesArea.region) }
        XCTAssertNil(yes.layer?.animation(forKey: SidebarView.answerPressKey))
    }
}
