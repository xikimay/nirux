import AppKit
import XCTest
@testable import Nirux

/// A kept agent's line and its glass character (SidebarView+Characters,
/// SidebarView+Wakes): one line until it has something to read or press;
/// its character falls asleep, wakes, reads while it works and hops on a
/// question, each timed from the change, so a rebuild in the middle carries
/// on. Rows that may not move only show their state.
@MainActor
final class AgentWakeMotionTests: XCTestCase {
    private final class Clock {
        var time: CFTimeInterval = 7_000
    }

    private let columnID = UUID()

    private func row(
        _ id: String, index: Int, kept: Bool = true, wake: AgentWake.State? = nil, asks: Bool = false, works: Bool = false,
        selected: Bool = false, paused: Bool = false, asked: String? = nil, choosesMode: Bool = false, ended: Bool = false,
        line: String = "Next: Dec 12 · renewal"
    ) -> WorkspaceInfo {
        let question = SidebarTurnQuestion(text: "Shall I renew it?", turnEndedAt: 1_005, isYesNo: true, columnID: columnID)
        let working = ColumnInfo(
            index: 1, processName: "claude", abbreviatedCwd: "~/Health", isFocused: false, isWebView: false,
            webTitle: nil, terminalTitle: nil, agentStatus: .working, isEditor: false, editorFileName: nil
        )
        let columns = asks ? [ColumnInfo(
            index: 1, processName: "claude", abbreviatedCwd: "~/Health", isFocused: false, isWebView: false,
            webTitle: nil, terminalTitle: nil, agentStatus: .needsAttention, isEditor: false, editorFileName: nil,
            attentionReason: .askedInReply(question.text), turnQuestion: question, id: columnID
        )] : works && !paused ? [working] : paused ? [{
            // Its Claude restored and not resumed since the launch.
            var column = ColumnInfo(
                index: 0, processName: nil, abbreviatedCwd: "~/Health", isFocused: false, isWebView: false, webTitle: nil,
                terminalTitle: nil, agentStatus: .idle, isEditor: false, editorFileName: nil
            )
            column.deferredAgent = SidebarDeferredAgent(
                agent: .claude, summary: "claude --resume", columnID: columnID, asked: asked, choosesMode: choosesMode
            )
            return column
        }()] + (works ? [working] : []) : ended ? [ColumnInfo(
            index: 1, processName: "claude", abbreviatedCwd: "~/Health", isFocused: false, isWebView: false, webTitle: nil,
            terminalTitle: nil, agentStatus: .needsAttention, isEditor: false, editorFileName: nil, attentionReason: .turnFinished
        )] : []
        var info = WorkspaceInfo(
            id: id, index: index, title: id, profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: columns.count,
            focusedColumn: 0, gitBranch: nil, notification: nil, isActive: selected, columns: columns, prInfo: nil,
            diffStats: nil, purpose: nil, nextStep: nil, blocker: nil, phase: .active, lastSummary: nil, lastActivityAt: nil
        )
        info.isResident = kept
        if kept { info.character = AgentCharacter(shape: .round, light: .coral) }
        info.wake = wake.map { state in
            switch state {
            case .next: SidebarWake(state: state, line: line, when: "Dec 12")
            case .failed(let why): SidebarWake(state: state, line: "Wake failed · " + why)
            default: SidebarWake(state: state, line: AgentWake(at: 0, reason: "renewal").line(state, when: ""))
            }
        }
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

    private func character(_ id: String, in sidebar: SidebarView) throws -> AgentCharacterView {
        try XCTUnwrap(sidebar.characterViews[id], id)
    }

    /// What plays on the character, by key.
    private func motion(of view: AgentCharacterView) -> Set<String> {
        func keys(_ layer: CALayer) -> [String] { (layer.animationKeys() ?? []) + (layer.sublayers ?? []).flatMap(keys) }
        return Set(view.layer.map(keys) ?? [])
    }

    private func labels(in sidebar: SidebarView) -> [String] {
        sidebar.expandedViews.compactMap { ($0 as? NSTextField)?.stringValue }
    }

    private func label(_ text: String, in sidebar: SidebarView) throws -> NSTextField {
        try XCTUnwrap(sidebar.expandedViews.compactMap { $0 as? NSTextField }.first { $0.stringValue == text })
    }

    private func height(of id: String, in sidebar: SidebarView) throws -> CGFloat {
        try XCTUnwrap(sidebar.rowFrame(workspaceID: id), id).height
    }

    /// The views of `id`'s row.
    private func views(of id: String, in sidebar: SidebarView) throws -> [NSView] {
        let row = try XCTUnwrap(sidebar.rowFrame(workspaceID: id), id)
        return sidebar.expandedViews.filter { row.insetBy(dx: -1, dy: -1).contains(sidebar.convert($0.frame, from: $0.superview)) }
    }

    /// Its character says what its line would: asleep until its wake, half
    /// awake once its time came, reading at work, amber on a question, red
    /// on a wake that failed. At rest only a reader's eyes move.
    func testItsCharacterShowsWhatItsLineSays() throws {
        let sidebar = sidebar([
            row("idle", index: 0), row("asleep", index: 1, wake: .next), row("waking", index: 2, wake: .waking),
            row("working", index: 3, works: true), row("asking", index: 4, wake: .next, asks: true),
            row("failed", index: 5, wake: .failed(why: "its terminal closed")),
        ], clock: Clock())
        XCTAssertEqual(sidebar.characterViews.mapValues(\.state), [
            "idle": .idle, "asleep": .asleep, "waking": .waking, "working": .working, "asking": .asking, "failed": .failed,
        ])
        for (id, view) in sidebar.characterViews {
            XCTAssertEqual(motion(of: view), id == "working" ? [AgentCharacterView.readKey] : [], id)
        }
        XCTAssertEqual(try character("working", in: sidebar).ring.fillColor, Theme.Color.working.cgColor)
        XCTAssertEqual(try character("asking", in: sidebar).ring.fillColor, Theme.Color.waiting.cgColor)
        XCTAssertEqual(try character("failed", in: sidebar).ring.fillColor, Theme.SidebarColor.error.cgColor)
        XCTAssertEqual(try character("asleep", in: sidebar).ring.opacity, 0)
        for eye in try character("asleep", in: sidebar).eyeLayers { XCTAssertEqual([eye.open.opacity, eye.shut.opacity], [0, 1]) }
    }

    /// Asleep or at work it takes one line, its wake's day or "Working" at
    /// the end; selected, asking, or with a wake that waits or failed, it
    /// shows what it has to say.
    func testItsLineIsOneLineUntilItHasSomethingToReadOrPress() throws {
        let rest = [row("working", index: 1, works: true), row("task", index: 2, kept: false)]
        let sidebar = sidebar([row("kept", index: 0, wake: .next)] + rest, clock: Clock())
        let line = SidebarExpandedMetrics.glassLineHeight
        XCTAssertEqual(try height(of: "kept", in: sidebar), line)
        XCTAssertEqual(try height(of: "working", in: sidebar), line)
        let spoken = sidebar.expandedViews.compactMap { ($0 as? NSTextField)?.accessibilityLabel() }
        XCTAssertTrue(spoken.contains("asleep until Dec 12"), "\(spoken)")
        XCTAssertNoThrow(try label("Working", in: sidebar))
        XCTAssertFalse(labels(in: sidebar).contains("Next: Dec 12 · renewal"), "in its tooltip")

        for (open, says) in [
            (row("kept", index: 0, wake: .next, selected: true), "Next: Dec 12 · renewal"),
            (row("kept", index: 0, wake: .waking), "Wake waits · prompt busy"),
            (row("kept", index: 0, wake: .failed(why: "its terminal closed")), "Wake failed · its terminal closed"),
            (row("kept", index: 0, wake: .next, asks: true), "Shall I renew it?"),
        ] {
            sidebar.update(profiles: [], workspaces: [open] + rest)
            XCTAssertGreaterThan(try height(of: "kept", in: sidebar), line, says)
            XCTAssertTrue(labels(in: sidebar).contains { $0.contains(says) }, "\(says): \(labels(in: sidebar))")
        }
    }

    /// Its eyes close, then its light goes down and a "z" comes up. A
    /// rebuild in the middle carries on from the same moment; once over,
    /// nothing moves.
    func testFallingAsleepClosesItsEyesThenItsLightGoesDown() throws {
        let clock = Clock()
        let sidebar = sidebar([row("kept", index: 0)], clock: clock)
        let start = clock.time
        sidebar.update(profiles: [], workspaces: [row("kept", index: 0, wake: .next)])
        var built: [AgentCharacterView] = []
        for _ in 0..<2 {
            let view = try character("kept", in: sidebar)
            XCTAssertEqual(view.state, .asleep)
            XCTAssertFalse(built.contains { $0 === view }, "a new view")
            built.append(view)
            XCTAssertEqual(view.eyeLayers.count, 2)
            for eye in view.eyeLayers {
                let close = try XCTUnwrap(eye.eye.animation(forKey: AgentCharacterView.blinkKey) as? CAKeyframeAnimation)
                XCTAssertEqual(close.beginTime, start)
                XCTAssertEqual(close.values?.first as? CGFloat, 1, "from open")
                XCTAssertEqual(eye.shut.animation(forKey: AgentCharacterView.lidKey)?.beginTime ?? 0, start + 0.23, accuracy: 0.001)
                XCTAssertEqual(eye.shut.opacity, 1, "stays shut")
            }
            let dim = try XCTUnwrap(view.tint.animation(forKey: AgentCharacterView.lightKey) as? CABasicAnimation)
            XCTAssertEqual(dim.beginTime, start + 0.23, accuracy: 0.001, "once its eyes are shut")
            XCTAssertEqual(dim.toValue as? Float, view.tint.opacity)
            XCTAssertEqual(view.z.animation(forKey: AgentCharacterView.riseKey)?.beginTime ?? 0, start + 0.23, accuracy: 0.001)
            XCTAssertEqual(view.z.opacity, 0.75, "its z stays")
            clock.time += 0.5
            sidebar.rebuildContent()
        }
        clock.time = start + AgentCharacterView.changeDuration
        sidebar.update(profiles: [], workspaces: [row("kept", index: 0, wake: .next)])
        sidebar.rebuildContent()
        XCTAssertEqual(motion(of: try character("kept", in: sidebar)), [])
    }

    /// Its wake come, it stretches and blinks twice; at work its ring comes
    /// on and its eyes read. On a question it hops: after its stretch when
    /// the question woke it, at once when it was awake.
    func testWakingStretchesAndBlinksAndAQuestionHops() throws {
        let clock = Clock()
        let sidebar = sidebar([row("kept", index: 0, wake: .next)], clock: clock)
        let start = clock.time
        sidebar.update(profiles: [], workspaces: [row("kept", index: 0, works: true)])
        let working = try character("kept", in: sidebar)
        XCTAssertEqual(working.body.animation(forKey: AgentCharacterView.gestureKey)?.beginTime, start)
        XCTAssertNil(working.body.animation(forKey: AgentCharacterView.hopKey))
        for eye in working.eyeLayers {
            XCTAssertEqual(eye.open.opacity, 1, "stays open")
            XCTAssertEqual(eye.eye.animation(forKey: AgentCharacterView.blinkKey)?.beginTime ?? 0, start + 0.3, accuracy: 0.001)
            XCTAssertEqual(eye.eye.animation(forKey: AgentCharacterView.blinkKey + ".again")?.beginTime ?? 0, start + 0.56, accuracy: 0.001)
        }
        XCTAssertEqual(working.ring.animation(forKey: AgentCharacterView.ringKey)?.beginTime, start)
        XCTAssertEqual(working.ring.opacity, 1)
        XCTAssertNotNil(working.eyes.animation(forKey: AgentCharacterView.readKey))

        clock.time += 5
        sidebar.update(profiles: [], workspaces: [row("kept", index: 0, wake: .next)])
        clock.time += 5
        sidebar.update(profiles: [], workspaces: [row("kept", index: 0, wake: .next, asks: true)])
        let woken = try character("kept", in: sidebar)
        let stretch = try XCTUnwrap(woken.body.animation(forKey: AgentCharacterView.gestureKey))
        XCTAssertEqual(stretch.beginTime, clock.time)
        XCTAssertEqual(woken.body.animation(forKey: AgentCharacterView.hopKey)?.beginTime ?? 0, clock.time + stretch.duration, accuracy: 0.001)

        let awake = self.sidebar([row("kept", index: 0)], clock: clock)
        awake.update(profiles: [], workspaces: [row("kept", index: 0, asks: true)])
        let asking = try character("kept", in: awake)
        XCTAssertEqual(asking.body.animation(forKey: AgentCharacterView.hopKey)?.beginTime, clock.time)
        XCTAssertNil(asking.body.animation(forKey: AgentCharacterView.gestureKey), "it was awake")
    }

    /// Selected, its wake is read whole at the sidebar's default width: a
    /// reason too long for one line takes a second, never cut. A line that
    /// opens or closes, the rows under it and the pane's edge follow.
    func testItsWakeIsReadWholeAndWhatIsUnderItFollows() throws {
        let clock = Clock()
        let long = "Next: Mon 9:00 AM · quarterly review of the insurance"
        let task = row("task", index: 1, kept: false)
        let sidebar = sidebar([row("kept", index: 0, wake: .next, selected: true), task], clock: clock)
        let before = try height(of: "kept", in: sidebar)
        sidebar.update(profiles: [], workspaces: [row("kept", index: 0, wake: .next, selected: true, line: long), task])
        let line = try label(long, in: sidebar)
        XCTAssertGreaterThan(line.attributedStringValue.size().width, line.frame.width, "too long for one line")
        XCTAssertEqual(line.frame.height, 2 * SidebarExpandedMetrics.sentenceLineHeight)
        XCTAssertEqual(try height(of: "kept", in: sidebar) - before, SidebarExpandedMetrics.sentenceLineHeight, accuracy: 0.5)

        let failed = row("kept", index: 0, wake: .failed(why: "its terminal closed before its prompt was free"))
        for (from, to) in [
            (row("kept", index: 0, wake: .next), row("kept", index: 0, wake: .next, selected: true)),
            (row("kept", index: 0, wake: .next, selected: true), row("kept", index: 0, wake: .next)),
            (row("kept", index: 0, wake: .waking), failed),
        ] {
            let changing = self.sidebar([from, task], clock: clock)
            let was = try height(of: "kept", in: changing)
            let start = clock.time
            changing.update(profiles: [], workspaces: [to, task])
            let change = try height(of: "kept", in: changing) - was
            XCTAssertGreaterThan(abs(change), 0.5)
            let following = try views(of: "task", in: changing)
            XCTAssertFalse(following.isEmpty)
            for view in following {
                let spring = view.layer?.animation(forKey: SidebarView.agentResizeKey(of: "kept"))
                let follow = try XCTUnwrap(spring as? CASpringAnimation, to.wake?.line ?? "")
                XCTAssertEqual((follow.fromValue as? NSNumber)?.doubleValue ?? 0, Double(change), accuracy: 0.5)
                XCTAssertEqual(follow.beginTime, start)
            }
            let edge = try XCTUnwrap(changing.glassPane).glass.animation(forKey: SidebarView.agentResizeKey(of: "kept") + ".bounds.size.height")
            XCTAssertEqual(((edge as? CASpringAnimation)?.fromValue as? NSNumber)?.doubleValue ?? 0, -Double(change), accuracy: 0.5)
            clock.time += 5
        }
    }

    /// Two kept agents changing size in the same refresh (two wakes that
    /// wait on a busy prompt): the views under both follow both, a spring
    /// for each; those between them follow the first only.
    func testTwoAgentsResizingTogetherAddUp() throws {
        let clock = Clock()
        let asleep = [row("first", index: 0, wake: .next), row("second", index: 1, wake: .next), row("task", index: 2, kept: false)]
        let sidebar = sidebar(asleep, clock: clock)
        let ids = ["first", "second", "task"]
        let before = try ids.map { try XCTUnwrap(sidebar.rowFrame(workspaceID: $0)) }
        let start = clock.time
        sidebar.update(profiles: [], workspaces: [row("first", index: 0, wake: .waking), row("second", index: 1, wake: .waking), asleep[2]])
        let after = try ids.map { try XCTUnwrap(sidebar.rowFrame(workspaceID: $0)) }
        let (first, second) = (after[0].height - before[0].height, after[1].height - before[1].height)
        XCTAssertGreaterThan(first, 0.5)
        XCTAssertGreaterThan(second, 0.5)
        @MainActor func offsets(of view: NSView) -> [String: Double] {
            let keys = view.layer?.animationKeys()?.filter { $0.hasPrefix(SidebarView.agentResizeKey) } ?? []
            return Dictionary(uniqueKeysWithValues: keys.map { key in
                let spring = view.layer?.animation(forKey: key) as? CASpringAnimation
                XCTAssertEqual(spring?.beginTime, start)
                XCTAssertEqual(spring?.isAdditive, true)
                return (key, (spring?.fromValue as? NSNumber)?.doubleValue ?? 0)
            })
        }
        let under = try views(of: "task", in: sidebar)
        XCTAssertFalse(under.isEmpty)
        for view in under {
            let moves = offsets(of: view)
            XCTAssertEqual(Set(moves.keys), [SidebarView.agentResizeKey(of: "first"), SidebarView.agentResizeKey(of: "second")])
            XCTAssertEqual(moves.values.reduce(0, +), Double(first + second), accuracy: 0.5)
        }
        let between = try views(of: "second", in: sidebar).filter { !($0 is GlassPaneView) }
        XCTAssertFalse(between.isEmpty)
        for view in between {
            let moves = offsets(of: view)
            XCTAssertEqual(Array(moves.keys), [SidebarView.agentResizeKey(of: "first")])
            XCTAssertEqual(moves.values.first ?? 0, Double(first), accuracy: 0.5)
        }
    }

    /// The rows under an agent whose line opens follow it for 0.9 s: no card
    /// under it is kept until they have, so none is taken back with its
    /// spring on.
    func testACardUnderAnAgentWhoseLineOpensIsKeptOnlyOnceItsRowsHaveFollowed() throws {
        let clock = Clock()
        let task = row("task", index: 1, kept: false)
        let sidebar = sidebar([row("kept", index: 0, wake: .next), task], clock: clock)
        let start = clock.time
        sidebar.update(profiles: [], workspaces: [row("kept", index: 0, asks: true), task])
        XCTAssertEqual(sidebar.agentMoments["kept"]?.kind, .asked)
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

    /// Asking, its row grows and the rows under it follow from where they
    /// were; its buttons come in one after another. Answered, it takes its
    /// one line back.
    func testAskingGrowsItsRowAndItsButtonsComeInOneAfterAnother() throws {
        let clock = Clock()
        let rest = [row("kept", index: 0, wake: .next), row("task", index: 1, kept: false)]
        let sidebar = sidebar(rest, clock: clock)
        let before = try XCTUnwrap(sidebar.rowFrame(workspaceID: "kept"))
        let start = clock.time
        sidebar.update(profiles: [], workspaces: [row("kept", index: 0, wake: .next, asks: true), rest[1]])
        let after = try XCTUnwrap(sidebar.rowFrame(workspaceID: "kept"))
        let grown = after.height - before.height
        XCTAssertGreaterThan(grown, 10)
        let following = try views(of: "task", in: sidebar)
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
        XCTAssertEqual(try height(of: "kept", in: sidebar), SidebarExpandedMetrics.glassLineHeight)
        for view in try views(of: "task", in: sidebar) {
            let follow = try XCTUnwrap(view.layer?.animation(forKey: SidebarView.agentResizeKey(of: "kept")) as? CASpringAnimation)
            XCTAssertEqual((follow.fromValue as? NSNumber)?.doubleValue ?? 0, -Double(grown), accuracy: 0.5)
            XCTAssertEqual(follow.beginTime, answered)
        }
    }

    /// Reduce Motion, or "Animate the interface" off: the same states and
    /// sizes, without a movement; turned off in the middle, what played
    /// stops.
    func testWithoutMotionItOnlyTakesItsState() throws {
        let clock = Clock()
        let task = row("task", index: 1, kept: false)
        let sidebar = sidebar([row("kept", index: 0, works: true), task], clock: clock, animates: false)
        XCTAssertEqual(motion(of: try character("kept", in: sidebar)), [], "its eyes don't read")
        sidebar.update(profiles: [], workspaces: [row("kept", index: 0, wake: .next), task])
        XCTAssertEqual(try character("kept", in: sidebar).state, .asleep)
        XCTAssertEqual(motion(of: try character("kept", in: sidebar)), [])
        sidebar.update(profiles: [], workspaces: [row("kept", index: 0, wake: .next, asks: true), task])
        let asking = try character("kept", in: sidebar)
        XCTAssertEqual(asking.state, .asking)
        XCTAssertEqual(motion(of: asking), [])
        XCTAssertTrue(sidebar.expandedViews.allSatisfy {
            let keys = $0.layer?.animationKeys() ?? []
            return !keys.contains { $0.hasPrefix(SidebarView.agentResizeKey) } && !keys.contains(SidebarWorkspaceCardRenderer.arriveKey)
        })
        XCTAssertNil(try XCTUnwrap(sidebar.glassPane).glass.animationKeys())
        XCTAssertNil(sidebar.blinkOne())
        sidebar.turnCharacters(to: NSPoint(x: 240, y: 20))
        XCTAssertTrue(CATransform3DIsIdentity(asking.look.transform), "it looks ahead")
        let yesArea = try XCTUnwrap(sidebar.hitAreas.first { if case .turnAnswer(_, _, _, .yes) = $0.region { true } else { false } })
        let yes = try XCTUnwrap(SidebarView.armedButtonKey(for: yesArea.region).flatMap { sidebar.approvalButtonViews[$0] })
        sidebar.onTurnAnswer = { _, _, _ in }
        waitUntil("Yes armed") { sidebar.pressApprovalButton(yesArea.region) }
        XCTAssertNil(yes.layer?.animation(forKey: SidebarView.answerPressKey), "it answers without going down")

        let moving = self.sidebar([row("kept", index: 0), task], clock: clock)
        moving.update(profiles: [], workspaces: [row("kept", index: 0, wake: .next), task])
        XCTAssertFalse(motion(of: try character("kept", in: moving)).isEmpty)
        moving.animates = false
        XCTAssertEqual(motion(of: try character("kept", in: moving)), [], "motion went off in the middle")
        XCTAssertEqual(try character("kept", in: moving).state, .asleep)
    }

    /// A step of the user's, a blocker or a pull request ready to merge or
    /// with checks running says itself before the wake, its character awake.
    func testWhatNeedsTheUserComesBeforeItsWake() throws {
        var step = row("kept", index: 0, wake: .next)
        step.planSteps = [SidebarPlanStep(title: "Sign the form", isDone: false, isForUser: true)]
        var blocked = WorkspaceInfo(
            id: "kept", index: 0, title: "kept", profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: 0,
            focusedColumn: 0, gitBranch: nil, notification: nil, isActive: false, columns: [], prInfo: nil, diffStats: nil,
            purpose: nil, nextStep: nil, blocker: "the bank's answer", phase: .active, lastSummary: nil, lastActivityAt: nil
        )
        blocked.isResident = true
        blocked.wake = step.wake
        var checks = WorkspaceInfo(
            id: "kept", index: 0, title: "kept", profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: 0,
            focusedColumn: 0, gitBranch: "feat/renewal", notification: nil, isActive: false, columns: [],
            prInfo: PRInfo(number: 812, state: .open, isDraft: false, ciStatus: "PENDING", checks: [], reviewDecision: nil,
                           mergeable: nil, url: "u", additions: nil, deletions: nil, changedFiles: nil),
            diffStats: nil, purpose: nil, nextStep: nil, blocker: nil, phase: .active, lastSummary: nil, lastActivityAt: nil
        )
        checks.isResident = true
        checks.wake = step.wake
        for (info, line) in [
            (step, "Needs you · Sign the form"), (blocked, "Blocked · the bank's answer"), (checks, "Checks running · #812"),
        ] {
            XCTAssertEqual(info.rowSummary.status.text, line)
            XCTAssertNotEqual(info.characterState, .asleep, line)
        }
        XCTAssertEqual(row("kept", index: 0, wake: .next).characterState, .asleep, "its wake said")
    }

    /// A held wake asks in amber, as only the user lets it go; one that
    /// waits for its prompt, or for Claude, stays grey. Past the day's wakes
    /// Continue is under its row, and Wake Now where Claude is closed.
    func testAHeldWakeAsksAndAWaitingOneStaysGrey() {
        for (hold, line) in [(AgentWake.Hold.overBudget, "Needs you · over budget"), (.dailyCap, "Needs you · \(AgentWake.dailyCap) wakes today")] {
            let held = row("kept", index: 0, wake: .held(hold))
            XCTAssertEqual(held.rowSummary.status, SidebarStatusLine(text: line, tone: .needsYou))
            XCTAssertEqual(held.rowSummary.mark, .needsYou)
            XCTAssertEqual(held.characterState, .asking)
        }
        XCTAssertEqual(row("kept", index: 0, wake: .held(.dailyCap)).cardActions, [.wake(.pastDailyCap)])
        XCTAssertEqual(row("kept", index: 0, wake: .held(.overBudget)).cardActions, [], "its budget's Continue, with its usage")
        let waits = row("kept", index: 0, wake: .waking)
        XCTAssertEqual(waits.rowSummary.status, SidebarStatusLine(text: "Wake waits · prompt busy", tone: .neutral))
        XCTAssertEqual(waits.cardActions, [])
        let closed = row("kept", index: 0, wake: .closed(.claude))
        XCTAssertEqual(closed.rowSummary.status, SidebarStatusLine(text: "Wake is due · Claude is closed", tone: .neutral))
        XCTAssertEqual(closed.cardActions, [.wake(.closed(.claude))])
        XCTAssertEqual(SidebarWakeOffer.closed(.claude).button, NiruxShellView.wakeNowTitle)
    }

    /// A kept agent at rest with no wake noted says so once its line is
    /// open, where a task says its line or where it is: it never wakes by
    /// itself. A turn that just ended says its own line first.
    func testAnAgentWithNoWakeSaysSo() {
        var open = row("kept", index: 0, selected: true)
        open.statusLine = "Calendar updated"
        XCTAssertEqual(open.rowSummary.status.text, "No wake noted")
        var ended = row("kept", index: 0, selected: true, ended: true)
        ended.turnStatusLine = "Calendar updated"
        XCTAssertEqual(ended.rowSummary.mark, .finished)
        XCTAssertEqual(ended.rowSummary.status.text, "Done · Calendar updated")
        XCTAssertEqual(open.characterState, .idle)
        let date = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(SidebarCardLayout(workspace: open, sidebarWidth: 260, now: date).sentence?.text.string, "No wake noted")
        XCTAssertNil(SidebarCardLayout(workspace: row("kept", index: 0), sidebarWidth: 260, now: date).sentence)
        XCTAssertEqual(row("task", index: 0, kept: false, selected: true).rowSummary.status.text, "No activity yet")
    }

    /// Nine agents and no task: the sleepers' line, which is no row, follows
    /// with its pane the line that opens over it.
    func testTheSleepersLineFollowsALineThatOpensOverIt() throws {
        let clock = Clock()
        let sleepers = (1..<9).map { row("a\($0)", index: $0, wake: .next) }
        let sidebar = sidebar([row("a0", index: 0)] + sleepers, clock: clock)
        clock.time += 5
        sidebar.update(profiles: [], workspaces: [row("a0", index: 0, asks: true)] + sleepers)
        XCTAssertEqual(sidebar.groupedSleeperIDs.count, 8)
        let key = SidebarView.agentResizeKey(of: "a0")
        XCTAssertNotNil(try XCTUnwrap(sidebar.glassPane).glass.animation(forKey: key + ".bounds.size.height"))
        for id in sidebar.groupedSleeperIDs {
            XCTAssertNotNil(try character(id, in: sidebar).layer?.animation(forKey: key), id)
        }
    }

    /// Restored and not resumed since the launch, an agent whose wake is
    /// still ahead sleeps on: its wake on its one line, a place among the
    /// sleepers. Its wake come, or kept with none, it reads as it did too:
    /// never paused, with nothing to press. What it had asked still waits.
    func testAnAgentAsleepSleepsThroughARelaunch() throws {
        let asleep = row("kept", index: 0, wake: .next, paused: true)
        XCTAssertEqual(asleep.rowSummary.status.text, "Next: Dec 12 · renewal")
        XCTAssertEqual(asleep.characterState, .asleep)
        XCTAssertEqual(try height(of: "kept", in: sidebar([asleep], clock: Clock())), SidebarExpandedMetrics.glassLineHeight)
        let nine = sidebar((0..<9).map { row("a\($0)", index: $0, wake: .next, paused: true) }, clock: Clock())
        XCTAssertEqual(nine.groupedSleeperIDs.count, 9)
        for (wake, line) in [(AgentWake.State?.none, WorkspaceInfo.noWakeLine), (.waking, "Wake waits · prompt busy")] {
            let awake = row("kept", index: 0, wake: wake, paused: true)
            XCTAssertEqual(awake.rowSummary.status, SidebarStatusLine(text: line, tone: .neutral))
            XCTAssertNotEqual(awake.characterState, .asleep)
        }
        let asked = row("kept", index: 0, wake: .next, paused: true, asked: "Shall I renew it?")
        XCTAssertEqual(asked.rowSummary.status, SidebarStatusLine(text: "Needs you · Shall I renew it?", tone: .needsYou))
        XCTAssertEqual(asked.characterState, .asking)
        XCTAssertEqual(asked.rowSummary.focusColumn, 0, "its row opens the column that asked")
        XCTAssertEqual(row("kept", index: 0, paused: true, choosesMode: true).rowSummary.status.text,
                       "Paused · Claude Code asks before it starts · Resume", "only its Resume, which asks its launch mode, starts it")
        XCTAssertEqual(row("task", index: 0, kept: false, paused: true, asked: "Shall I renew it?").rowSummary.status.text, "Paused · Resume")
        XCTAssertEqual(
            row("kept", index: 0, works: true, paused: true, asked: "Shall I renew it?").rowSummary.status.text, "Needs you · Shall I renew it?",
            "ranked with a live question"
        )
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
