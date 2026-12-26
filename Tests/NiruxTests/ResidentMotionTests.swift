import AppKit
import XCTest
@testable import Nirux

/// A task kept as an agent (SidebarView+Residents): its row rises to its
/// place under the Lead's, what it passes making room, while its character
/// comes in; demoted, it goes back the same way. Rows that may not move
/// only take their places.
@MainActor
final class ResidentMotionTests: XCTestCase {
    private func row(_ id: String, index: Int, lead: Bool = false) -> WorkspaceInfo {
        var info = WorkspaceInfo(
            id: id, index: index, title: id, profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: 0,
            focusedColumn: 0, gitBranch: nil, notification: nil, isActive: false, columns: [], prInfo: nil,
            diffStats: nil, purpose: nil, nextStep: nil, blocker: nil, phase: .active, lastSummary: nil, lastActivityAt: nil
        )
        info.isLead = lead
        return info
    }

    /// `rows` with `id` kept as an agent, or not.
    private func keeping(_ id: String, in rows: [WorkspaceInfo], _ kept: Bool = true) -> [WorkspaceInfo] {
        rows.map { info in
            var info = info
            if info.id == id {
                info.isResident = kept
                info.character = kept ? AgentCharacter(shape: .drop, light: .mint) : nil
            }
            info.leadsAgents = info.isLead && kept
            return info
        }
    }

    /// A clock the test moves by hand.
    private final class Clock {
        var time: CFTimeInterval = 7_000
    }

    private func sidebar(_ rows: [WorkspaceInfo], expanded: Bool = true, clock: Clock) -> SidebarView {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 260, height: 660))
        sidebar.clock = { clock.time }
        sidebar.isExpanded = expanded
        sidebar.update(profiles: [], workspaces: rows)
        return sidebar
    }

    private func frames(_ ids: [String], in sidebar: SidebarView) throws -> [String: NSRect] {
        Dictionary(uniqueKeysWithValues: try ids.map { ($0, try XCTUnwrap(sidebar.rowFrame(workspaceID: $0), $0)) })
    }

    /// The sidebar's views in `frame`, itself in the sidebar's coordinates.
    private func views(in sidebar: SidebarView, inside frame: NSRect) -> [NSView] {
        sidebar.expandedViews.filter { frame.insetBy(dx: -1, dy: -1).contains(sidebar.convert($0.frame, from: $0.superview)) }
    }

    private func move(of view: NSView) -> CASpringAnimation? {
        view.layer?.animation(forKey: SidebarView.residentMoveKey) as? CASpringAnimation
    }

    private func view(_ identifier: NSUserInterfaceItemIdentifier, in sidebar: SidebarView) -> NSView? {
        sidebar.expandedViews.first { $0.identifier == identifier }
    }

    private func arrival(of character: AgentCharacterView?) -> CAAnimation? {
        character?.body.animation(forKey: AgentCharacterView.arrivalKey)
    }

    /// A kept row closing goes at once, as the Lead's: the headers under it
    /// wouldn't come up with the rows.
    func testAKeptRowClosingDoesNotFold() {
        let clock = Clock()
        let rows = keeping("kept", in: [row("lead", index: 0, lead: true), row("kept", index: 1), row("task", index: 2)])
        let sidebar = sidebar(rows, clock: clock)
        clock.time += 5
        sidebar.update(profiles: [], workspaces: [rows[0], rows[2]])
        XCTAssertTrue(sidebar.folds.isEmpty)
        XCTAssertTrue(sidebar.expandedViews.allSatisfy { $0.layer?.animation(forKey: SidebarView.foldPullKey) == nil })
    }

    /// VoiceOver names a kept row an agent, as the rail does.
    func testAKeptRowIsSpokenAsAnAgent() {
        let rows = keeping("kept", in: [row("lead", index: 0, lead: true), row("kept", index: 1), row("task", index: 2)])
        func spoken(_ view: NSView) -> [String] {
            [(view as? NSTextField)?.accessibilityLabel()].compactMap { $0 } + view.subviews.flatMap(spoken)
        }
        let labels = sidebar(rows, clock: Clock()).expandedViews.flatMap(spoken)
        XCTAssertTrue(labels.contains { $0.hasPrefix("kept, agent") }, "\(labels)")
        XCTAssertFalse(labels.contains { $0.hasPrefix("task, agent") }, "\(labels)")
    }

    /// Kept: the row starts where it was and rises, above the others and
    /// lifted, to its place on top; every other row, and the Tasks header
    /// it passes, starts where it was. Its character comes in from small,
    /// on the pane of glass that comes in with it. A rebuild in the middle
    /// carries on; once over, nothing moves. Demoted, it goes back down the
    /// same way, without a character.
    func testAKeptRowRisesAndWhatItPassesMakesRoom() throws {
        let clock = Clock()
        let ids = ["first", "second", "kept", "under"]
        let rows = ids.enumerated().map { row($1, index: $0) }
        let sidebar = sidebar(rows, clock: clock)
        let before = try frames(ids, in: sidebar)
        XCTAssertNil(view(SidebarView.residentLiftID, in: sidebar), "nothing new while no task is kept")
        let start = clock.time
        sidebar.update(profiles: [], workspaces: keeping("kept", in: rows))
        let after = try frames(ids, in: sidebar)
        XCTAssertGreaterThan(try XCTUnwrap(after["kept"]).minY, try XCTUnwrap(after["first"]).maxY, "on top")

        let pane = try XCTUnwrap(sidebar.glassPane)
        XCTAssertEqual(sidebar.convert(pane.frame, from: pane.superview), after["kept"], "its line alone")
        XCTAssertEqual(pane.glass.animation(forKey: SidebarView.residentMoveKey)?.beginTime, start, "it comes in")
        XCTAssertNil(pane.layer?.animationKeys(), "where its line lands")
        let own = views(in: sidebar, inside: try XCTUnwrap(after["kept"])).filter { $0.identifier != SidebarView.residentLiftID && $0 !== pane }
        XCTAssertGreaterThan(own.count, 1)
        for view in own {
            let rise = try XCTUnwrap(move(of: view))
            XCTAssertEqual((rise.fromValue as? NSNumber)?.doubleValue ?? 0, Double(before["kept"]!.maxY - after["kept"]!.maxY), accuracy: 0.5)
            XCTAssertEqual(rise.damping, 26, "no overshoot into the Lead's row")
            XCTAssertEqual(rise.beginTime, start)
            XCTAssertTrue(rise.isAdditive)
            XCTAssertEqual((view.layer?.animation(forKey: SidebarView.residentAboveKey) as? CABasicAnimation)?.fromValue as? CGFloat, 2)
        }
        for id in ["first", "second", "under"] {
            let moved = Double(before[id]!.maxY - after[id]!.maxY)
            let passed = views(in: sidebar, inside: try XCTUnwrap(after[id]))
            XCTAssertFalse(passed.isEmpty)
            for view in passed {
                XCTAssertEqual((move(of: view)?.fromValue as? NSNumber)?.doubleValue ?? 0, moved, accuracy: 0.5, "\(id) starts where it was")
                XCTAssertNil(view.layer?.animation(forKey: SidebarView.residentAboveKey), id)
            }
        }
        XCTAssertGreaterThan(before["first"]!.maxY - after["first"]!.maxY, 0, "the rows it passed make room")
        // The Tasks header, between its place and the rows it passed.
        let header = sidebar.expandedViews.filter {
            let frame = sidebar.convert($0.frame, from: $0.superview)
            return frame.minY >= after["first"]!.maxY - 0.5 && frame.maxY <= after["kept"]!.minY + 0.5
        }
        XCTAssertFalse(header.isEmpty)
        for view in header {
            XCTAssertEqual(
                (move(of: view)?.fromValue as? NSNumber)?.doubleValue ?? 0, Double(before["first"]!.maxY - after["first"]!.maxY),
                accuracy: 0.5, "moves with the rows it passed"
            )
        }
        // Picked up: a card under it, riding with it, shown by its animation
        // only.
        let lift = try XCTUnwrap(view(SidebarView.residentLiftID, in: sidebar))
        XCTAssertEqual(sidebar.convert(lift.frame, from: lift.superview), after["kept"])
        // The card is a layer of its own: AppKit's layer keeps no radius,
        // which would clip the card's shadow.
        XCTAssertEqual(lift.layer?.cornerRadius, 0)
        XCTAssertEqual(lift.layer?.masksToBounds, false)
        let card = try XCTUnwrap(lift.layer?.sublayers?.first)
        XCTAssertEqual(card.frame, lift.layer?.bounds)
        XCTAssertEqual(card.cornerRadius, 8)
        XCTAssertGreaterThan(card.shadowOpacity, 0)
        XCTAssertEqual(card.opacity, 0)
        XCTAssertEqual(card.backgroundColor?.alpha, 1, "the rows it passes don't show through")
        let show = try XCTUnwrap(card.animation(forKey: SidebarView.residentLiftKey) as? CAKeyframeAnimation)
        XCTAssertEqual(show.beginTime, start)
        XCTAssertEqual((show.values?[1] as? NSNumber)?.doubleValue, 1)
        XCTAssertLessThanOrEqual(try XCTUnwrap(show.keyTimes?[1]).doubleValue * show.duration, 1.0 / 60, "opaque before it passes a row")
        XCTAssertEqual((move(of: lift)?.fromValue as? NSNumber)?.doubleValue ?? 0, Double(before["kept"]!.maxY - after["kept"]!.maxY), accuracy: 0.5)

        XCTAssertEqual(arrival(of: sidebar.characterViews["kept"])?.beginTime, start)

        // Another change rebuilds the rows in the middle of it.
        clock.time = start + 0.3
        let later = keeping("kept", in: rows) + [row("later", index: 4)]
        sidebar.update(profiles: [], workspaces: later)
        let rebuilt = try XCTUnwrap(views(in: sidebar, inside: after["kept"]!).first { move(of: $0) != nil })
        XCTAssertFalse(own.contains { $0 === rebuilt }, "new views")
        XCTAssertEqual(move(of: rebuilt)?.beginTime, start, "it carries on")
        XCTAssertEqual(arrival(of: sidebar.characterViews["kept"])?.beginTime, start)

        // Over: a rebuild moves nothing; its character stays.
        clock.time = start + SidebarView.residentMoveDuration + 0.1
        sidebar.update(profiles: [], workspaces: later + [row("more", index: 5)])
        XCTAssertTrue(sidebar.expandedViews.allSatisfy { $0.layer?.animationKeys() == nil })
        XCTAssertNil(view(SidebarView.residentLiftID, in: sidebar))
        XCTAssertNil(arrival(of: try XCTUnwrap(sidebar.characterViews["kept"])))
        XCTAssertNil(sidebar.glassPane?.glass.animationKeys())

        // Demoted: back down among the tasks, from where it was.
        let kept = try frames(["kept", "first"], in: sidebar)
        let demotedAt = clock.time
        sidebar.update(profiles: [], workspaces: keeping("kept", in: later + [row("more", index: 5)], false))
        let back = try frames(["kept", "first"], in: sidebar)
        XCTAssertLessThan(back["kept"]!.maxY, back["first"]!.minY, "among the tasks")
        let down = try XCTUnwrap(views(in: sidebar, inside: back["kept"]!).compactMap(move(of:)).first)
        XCTAssertEqual((down.fromValue as? NSNumber)?.doubleValue ?? 0, Double(kept["kept"]!.maxY - back["kept"]!.maxY), accuracy: 0.5)
        XCTAssertEqual(down.beginTime, demotedAt)
        let up = try XCTUnwrap(views(in: sidebar, inside: back["first"]!).compactMap(move(of:)).first)
        XCTAssertEqual((up.fromValue as? NSNumber)?.doubleValue ?? 0, Double(kept["first"]!.maxY - back["first"]!.maxY), accuracy: 0.5)
        XCTAssertTrue(sidebar.characterViews.isEmpty)
        XCTAssertNil(sidebar.glassPane, "no agent, no glass")
    }

    /// Another task kept, or the pane's first line let go: the pane takes
    /// its new size with the rows, its top where it was.
    func testThePaneFollowsTheRowsWhenItsLinesChange() throws {
        let clock = Clock()
        let rows = [row("first", index: 0), row("second", index: 1), row("task", index: 2)]
        let one = keeping("second", in: rows)
        let two = keeping("first", in: one)
        let sidebar = sidebar(one, clock: clock)
        for (lines, grows) in [(two, true), (one, false)] {
            let was = try XCTUnwrap(sidebar.glassPane).frame.height
            clock.time += 5
            sidebar.update(profiles: [], workspaces: lines)
            let pane = try XCTUnwrap(sidebar.glassPane)
            XCTAssertEqual(pane.frame.height > was, grows)
            let edge = try XCTUnwrap(pane.glass.animation(forKey: SidebarView.residentMoveKey + ".bounds.size.height") as? CASpringAnimation)
            XCTAssertEqual((edge.fromValue as? NSNumber)?.doubleValue ?? 0, Double(was - pane.frame.height), accuracy: 0.5)
            XCTAssertEqual(edge.beginTime, clock.time)
            XCTAssertEqual(edge.damping, 26, "the rows' spring")
            XCTAssertNil(pane.layer?.animationKeys(), "its top stays")
        }
    }

    /// The first task kept: only the Tasks header lies between its place and
    /// the one it goes to. The header makes room as a row it passed would;
    /// the rows below start where they were.
    func testTheHeaderAloneMakesRoomForTheFirstTask() throws {
        let rows = [row("lead", index: 0, lead: true), row("first", index: 1), row("second", index: 2)]
        let clock = Clock()
        let sidebar = sidebar(rows, clock: clock)
        func header() throws -> [NSView] {
            [try XCTUnwrap(sidebar.expandedViews.first { ($0 as? NSTextField)?.stringValue == "Tasks" }), try XCTUnwrap(sidebar.newTaskButton)]
        }
        func place(_ view: NSView) -> NSRect { sidebar.convert(view.frame, from: view.superview) }
        let was = try header().map(place)
        let second = try XCTUnwrap(sidebar.rowFrame(workspaceID: "second"))
        sidebar.update(profiles: [], workspaces: keeping("first", in: rows))
        for (view, frame) in zip(try header(), was) {
            XCTAssertLessThan(place(view).maxY, frame.maxY, "down the list")
            XCTAssertEqual((move(of: view)?.fromValue as? NSNumber)?.doubleValue ?? 0, Double(frame.maxY - place(view).maxY), accuracy: 0.5)
        }
        let now = try XCTUnwrap(sidebar.rowFrame(workspaceID: "second"))
        for view in views(in: sidebar, inside: now) {
            XCTAssertEqual((move(of: view)?.fromValue as? NSNumber)?.doubleValue ?? 0, Double(second.maxY - now.maxY), accuracy: 0.5)
        }

        // Let go, its line gives its room back: the header goes up by it,
        // not by the task row it becomes.
        clock.time += 5
        let kept = try header().map(place)
        sidebar.update(profiles: [], workspaces: rows)
        for (view, frame) in zip(try header(), kept) {
            XCTAssertGreaterThan(place(view).maxY, frame.maxY, "back up")
            XCTAssertEqual((move(of: view)?.fromValue as? NSNumber)?.doubleValue ?? 0, Double(frame.maxY - place(view).maxY), accuracy: 0.5)
        }
    }

    /// Rows that may not move take their places: the kept row is on top
    /// with its character, nothing plays, on the rows or on the rail;
    /// motion turned off in the middle stops it.
    func testAKeptRowTakesItsPlaceWhileRowsMayNotMove() throws {
        let rows = [row("first", index: 0), row("kept", index: 1)]
        let still = sidebar(rows, clock: Clock())
        still.animates = false
        still.update(profiles: [], workspaces: keeping("kept", in: rows))
        let place = try frames(["first", "kept"], in: still)
        XCTAssertGreaterThan(place["kept"]!.minY, place["first"]!.maxY, "on top")
        XCTAssertNil(try XCTUnwrap(still.characterViews["kept"]).body.animationKeys(), "its character, at once")
        XCTAssertTrue(still.residentMoves.isEmpty)
        XCTAssertTrue(still.expandedViews.allSatisfy { $0.layer?.animationKeys() == nil })
        XCTAssertNil(view(SidebarView.residentLiftID, in: still))
        XCTAssertNil(still.glassPane?.glass.animationKeys())

        let folded = sidebar(rows, expanded: false, clock: Clock())
        folded.animates = false
        folded.update(profiles: [], workspaces: keeping("kept", in: rows))
        XCTAssertEqual(folded.iconRail.content.residents.map(\.id), ["kept"])
        XCTAssertTrue(folded.iconRail.itemViews.values.allSatisfy { $0.layer?.animationKeys() == nil && $0.characterView?.body.animationKeys() == nil })

        let stopped = sidebar(rows, clock: Clock())
        stopped.update(profiles: [], workspaces: keeping("kept", in: rows))
        XCTAssertNotNil(view(SidebarView.residentLiftID, in: stopped))
        XCTAssertNotNil(arrival(of: stopped.characterViews["kept"]))
        stopped.animates = false
        XCTAssertTrue(stopped.expandedViews.allSatisfy { $0.layer?.animationKeys() == nil }, "motion went off in the middle")
        XCTAssertNil(arrival(of: try XCTUnwrap(stopped.characterViews["kept"])))
        XCTAssertNil(stopped.glassPane?.glass.animationKeys())

        // On the rail too: its icons in place, its character whole.
        let railRows = [row("lead", index: 0, lead: true)] + rows.map { row($0.id, index: $0.index + 1) }
        let rising = sidebar(railRows, expanded: false, clock: Clock())
        rising.update(profiles: [], workspaces: keeping("kept", in: railRows))
        let rail = rising.iconRail
        XCTAssertNotNil(arrival(of: rail.itemViews["kept"]?.characterView))
        @MainActor func railStill() -> Bool {
            ([rail.separator, rail.leadSeparator] + Array(rail.itemViews.values)).allSatisfy { $0.layer?.animationKeys() == nil }
        }
        XCTAssertFalse(railStill())
        rising.animates = false
        XCTAssertTrue(railStill(), "motion went off in the middle")
        XCTAssertTrue(rail.itemViews.values.allSatisfy { $0.characterView?.body.animationKeys() == nil })
        // And a move asked of the rail itself while it may not move.
        let places = rail.placeFrames
        XCTAssertTrue(rail.playMoves(from: places.mapValues { $0.offsetBy(dx: 0, dy: 40) }, lifting: "kept", grows: true, at: CACurrentMediaTime()))
        XCTAssertTrue(railStill())
    }

    /// Folded, the rail plays it once: the kept icon rises to its place
    /// under the Lead's, above the others, its character coming in where
    /// its dot was; the icons and separator it passes make room; the Lead
    /// stays. VoiceOver hears it is an agent.
    func testTheRailsIconRisesWithItsFace() throws {
        let rows = [row("lead", index: 0, lead: true), row("first", index: 1), row("kept", index: 2)]
        let sidebar = sidebar(rows, expanded: false, clock: Clock())
        let rail = sidebar.iconRail
        let icon = try XCTUnwrap(rail.itemViews["kept"])
        let places = rail.placeFrames
        let (was, separatorWas) = (try XCTUnwrap(places["kept"]), try XCTUnwrap(places[IconRail.separatorID]))
        XCTAssertNil(icon.characterView)
        sidebar.update(profiles: [], workspaces: keeping("kept", in: rows))
        XCTAssertEqual(rail.content.lead?.id, "lead")
        XCTAssertEqual(rail.content.residents.map(\.id), ["kept"])
        XCTAssertEqual(rail.content.tasks.map(\.id), ["first"])
        XCTAssertTrue(icon === rail.itemViews["kept"], "the same icon")
        XCTAssertLessThan(icon.frame.minY, try XCTUnwrap(rail.itemViews["first"]).frame.minY, "above the tasks")
        XCTAssertLessThan(icon.frame.maxY, rail.separator.frame.minY, "the separator under it")
        let character = try XCTUnwrap(icon.characterView)
        XCTAssertEqual(character.figure, .agent(AgentCharacter(shape: .drop, light: .mint)))
        XCTAssertTrue(icon.iconView.isHidden, "its character, not its dot and initials")
        XCTAssertEqual(rail.itemViews["lead"]?.characterView?.figure, .lead, "the Lead stands with it, as its star")
        XCTAssertFalse(rail.leadSeparator.isHidden)
        XCTAssertEqual(icon.accessibilityLabel(), "kept, agent, Idle")

        let rise = try XCTUnwrap(move(of: icon))
        XCTAssertEqual((rise.fromValue as? NSNumber)?.doubleValue ?? 0, Double(was.minY - icon.frame.minY), accuracy: 0.5)
        XCTAssertEqual(rise.damping, 26)
        XCTAssertNotNil(icon.layer?.animation(forKey: SidebarView.residentAboveKey))
        XCTAssertNotNil(arrival(of: character))
        XCTAssertEqual(try XCTUnwrap(rail.itemViews["first"]).layer.flatMap { $0.animation(forKey: SidebarView.residentMoveKey) as? CASpringAnimation }?.damping, 26)
        XCTAssertEqual((move(of: rail.separator)?.fromValue as? NSNumber)?.doubleValue ?? 0, Double(separatorWas.minY - rail.separator.frame.minY), accuracy: 0.5)
        XCTAssertNil(rail.itemViews["lead"]?.layer?.animation(forKey: SidebarView.residentMoveKey), "above it, nothing moves")

        // Played once: a rebuild doesn't start it again.
        let played = icon.layer?.animation(forKey: SidebarView.residentMoveKey)
        sidebar.update(profiles: [], workspaces: keeping("kept", in: rows) + [row("later", index: 3)])
        XCTAssertTrue(icon.layer?.animation(forKey: SidebarView.residentMoveKey) === played)
    }
}
