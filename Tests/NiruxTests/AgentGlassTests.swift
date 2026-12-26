import AppKit
import XCTest
@testable import Nirux

/// The agents' pane of glass and their characters (SidebarView+Characters,
/// docs/kept-agents.md): the Lead and the kept agents stand in one pane;
/// from nine agents, those asleep share its last line; folded, the rail
/// shows each as its character; awake, they look at the pointer and blink
/// now and then. A space that keeps no agent shows none of it.
@MainActor
final class AgentGlassTests: XCTestCase {
    private func row(
        _ id: String, index: Int, lead: Bool = false, kept shape: AgentCharacter.Shape? = nil, asleepUntil at: TimeInterval? = nil,
        works: Bool = false, selected: Bool = false, handedAQuestion: Bool = false, summary: String? = nil
    ) -> WorkspaceInfo {
        let columns = works ? [ColumnInfo(
            index: 1, processName: "claude", abbreviatedCwd: "~/Health", isFocused: false, isWebView: false,
            webTitle: nil, terminalTitle: nil, agentStatus: .working, isEditor: false, editorFileName: nil
        )] : []
        var info = WorkspaceInfo(
            id: id, index: index, title: id, profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: columns.count,
            focusedColumn: 0, gitBranch: nil, notification: handedAQuestion ? .waiting : nil, isActive: selected, columns: columns,
            prInfo: nil, diffStats: nil, purpose: nil, nextStep: nil, blocker: nil, phase: .active, lastSummary: summary, lastActivityAt: nil
        )
        info.isLead = lead
        info.isResident = shape != nil
        info.character = shape.map { AgentCharacter(shape: $0, light: .sky) }
        info.wake = at.map { SidebarWake(state: .next, line: "Next: Dec \(Int($0)) · renewal", when: "Dec \(Int($0))", at: $0) }
        return info
    }

    /// `rows` as their space shows them: its Lead stands with its agents.
    private func sidebar(_ rows: [WorkspaceInfo], expanded: Bool = true) -> SidebarView {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 260, height: 660))
        sidebar.isExpanded = expanded
        sidebar.update(profiles: [], workspaces: space(rows))
        return sidebar
    }

    private func space(_ rows: [WorkspaceInfo]) -> [WorkspaceInfo] {
        rows.map { row in
            var row = row
            row.leadsAgents = row.isLead && rows.contains(where: \.isResident)
            return row
        }
    }

    private func frame(_ view: NSView, in sidebar: SidebarView) -> NSRect { sidebar.convert(view.frame, from: view.superview) }

    func testTheLeadAndItsAgentsStandInOnePane() throws {
        let sidebar = sidebar([
            row("lead", index: 0, lead: true), row("a", index: 1, kept: .drop), row("b", index: 2, kept: .egg, works: true),
            row("task", index: 3),
        ])
        let pane = try XCTUnwrap(sidebar.glassPane)
        let lines = try ["lead", "a", "b"].map { try XCTUnwrap(sidebar.rowFrame(workspaceID: $0)) }
        XCTAssertEqual(frame(pane, in: sidebar), lines.dropFirst().reduce(lines[0]) { $0.union($1) })
        XCTAssertLessThan(try XCTUnwrap(sidebar.rowFrame(workspaceID: "task")).maxY, frame(pane, in: sidebar).minY, "the tasks under it")
        XCTAssertEqual(sidebar.characterViews.mapValues(\.figure), [
            "lead": .lead, "a": .agent(AgentCharacter(shape: .drop, light: .sky)), "b": .agent(AgentCharacter(shape: .egg, light: .sky)),
        ])
        let stacked = try XCTUnwrap(pane.superview).subviews
        let under = try XCTUnwrap(stacked.firstIndex(of: pane))
        for view in sidebar.characterViews.values { XCTAssertLessThan(under, try XCTUnwrap(stacked.firstIndex(of: view)), "the glass under its lines") }
    }

    /// No kept agent: the Lead's row and its rail sign as ever, no glass,
    /// no character, no timer.
    func testASpaceThatKeepsNoAgentShowsNoGlass() throws {
        let rows = [row("lead", index: 0, lead: true), row("task", index: 1, works: true), row("other", index: 2)]
        let sidebar = sidebar(rows)
        XCTAssertNil(sidebar.glassPane)
        XCTAssertTrue(sidebar.characterViews.isEmpty)
        XCTAssertNil(sidebar.blinkTimer)
        XCTAssertEqual(try XCTUnwrap(sidebar.rowFrame(workspaceID: "lead")).height, SidebarExpandedMetrics.compactRowHeight)

        let rail = self.sidebar(rows, expanded: false).iconRail
        XCTAssertTrue(rail.characters.isEmpty)
        XCTAssertTrue(rail.leadSeparator.isHidden)
        XCTAssertNil(rail.placeFrames[IconRail.leadSeparatorID])
    }

    /// Nine agents: the seven asleep with nothing to read share the pane's
    /// last line, a character each and the soonest wake under them; the one
    /// at work and the one selected keep their lines. A click on a sleeper
    /// goes to it. Under nine, or with a single sleeper, each keeps its line.
    func testFromNineAgentsThoseAsleepShareALine() throws {
        let shapes = AgentCharacter.Shape.allCases
        let agents = [row("a0", index: 0, kept: shapes[0], works: true), row("a1", index: 1, kept: shapes[1], asleepUntil: 30, selected: true)]
            + (2..<9).map { row("a\($0)", index: $0, kept: shapes[$0], asleepUntil: TimeInterval(20 - $0)) }
        let task = row("task", index: 9)
        let sidebar = sidebar(agents + [task])
        let grouped = (2..<9).map { "a\($0)" }
        XCTAssertEqual(sidebar.groupedSleeperIDs, Set(grouped))
        let caption = try XCTUnwrap(sidebar.expandedViews.first { ($0 as? NSTextField)?.stringValue == "7 asleep · next wake Dec 12" })
        let pane = frame(try XCTUnwrap(sidebar.glassPane), in: sidebar)
        XCTAssertTrue(pane.contains(frame(caption, in: sidebar)))
        for id in grouped {
            let sleeper = try XCTUnwrap(sidebar.characterViews[id], id)
            XCTAssertEqual(sleeper.state, .asleep)
            XCTAssertEqual(sleeper.frame.size, NSSize(width: SidebarExpandedMetrics.sleeperSize, height: SidebarExpandedMetrics.sleeperSize))
            XCTAssertTrue(pane.contains(frame(sleeper, in: sidebar)), id)
        }
        for id in ["a0", "a1"] {
            XCTAssertGreaterThan(try XCTUnwrap(sidebar.rowFrame(workspaceID: id)).width, 100, "\(id) keeps its line")
        }
        let last = try XCTUnwrap(sidebar.characterViews["a8"])
        // Under the pointer its halo shows, round on a layer of its own.
        let halo = try XCTUnwrap(sidebar.cardHoverViews[8] as? GlassBandView)
        sidebar.setHoverTarget(.workspaceCard(8))
        XCTAssertEqual(halo.fill, Theme.Color.fillHover.cgColor)
        XCTAssertEqual(halo.band.cornerRadius, halo.frame.height / 2)
        XCTAssertEqual(halo.layer?.cornerRadius, 0)
        // What the pointer finds over a sleeper names it and its wake.
        let found = try XCTUnwrap(sidebar.hitTest(NSPoint(x: frame(last, in: sidebar).midX, y: frame(last, in: sidebar).midY)))
        XCTAssertEqual(found.toolTip, "a8\nNext: Dec 12 · renewal")
        XCTAssertEqual(found.accessibilityLabel(), "a8, agent, asleep until Dec 12")
        var clicked: [Int] = []
        sidebar.onWorkspaceClicked = { clicked.append($0) }
        XCTAssertTrue(sidebar.hitAreas.contains { area in
            guard case .workspace(8) = area.region else { return false }
            return area.frame.contains(NSPoint(x: last.frame.midX, y: last.frame.midY))
        })
        XCTAssertTrue(found.accessibilityPerformPress())
        XCTAssertEqual(clicked, [8])

        sidebar.update(profiles: [], workspaces: Array(agents.dropLast()) + [task])
        XCTAssertTrue(sidebar.groupedSleeperIDs.isEmpty, "eight agents")
        XCTAssertEqual(try XCTUnwrap(sidebar.rowFrame(workspaceID: "a7")).height, SidebarExpandedMetrics.glassLineHeight)

        let awake = (2..<9).map { row("a\($0)", index: $0, kept: shapes[$0], asleepUntil: $0 == 2 ? 18 : nil) }
        sidebar.update(profiles: [], workspaces: Array(agents.prefix(2)) + awake + [task])
        XCTAssertTrue(sidebar.groupedSleeperIDs.isEmpty, "a single sleeper")
        XCTAssertEqual(try XCTUnwrap(sidebar.rowFrame(workspaceID: "a2")).height, SidebarExpandedMetrics.glassLineHeight)
    }

    /// The pane's own motion asks whether the interface may move.
    func testThePaneMovesOnlyWhileTheInterfaceMay() throws {
        let sidebar = sidebar([row("a", index: 0, kept: .drop)])
        func moved() throws -> Set<String> {
            sidebar.paneFollows(20, at: 0, damping: 26, key: "grow")
            sidebar.paneArrives(at: 0, key: "arrive")
            return Set(try XCTUnwrap(sidebar.glassPane).glass.animationKeys() ?? [])
        }
        XCTAssertEqual(try moved(), ["grow.bounds.size.height", "grow.position.y", "arrive"])
        XCTAssertEqual(try XCTUnwrap(sidebar.glassPane).light.animationKeys(), ["arrive"], "its light comes in with it")
        sidebar.animates = false
        XCTAssertEqual(try moved(), [])
        XCTAssertNil(try XCTUnwrap(sidebar.glassPane).light.animationKeys())
    }

    /// A line kept from the last build, its own content the same, is drawn
    /// again when its place in the pane changes: its band rounds with the
    /// pane's corners.
    func testALineIsDrawnAgainWhenItsPlaceInThePaneChanges() throws {
        let lead = row("lead", index: 0, lead: true)
        let sidebar = sidebar([lead, row("a", index: 1, kept: .drop), row("b", index: 2, kept: .egg)])
        sidebar.animates = false
        sidebar.rebuildContent()
        func roundsBottom(_ index: Int) throws -> Bool {
            let view = try XCTUnwrap(sidebar.cardHoverViews[index] as? GlassBandView)
            XCTAssertEqual(view.layer?.cornerRadius, 0, "its band's corners, not its backing layer's")
            return view.band.cornerRadius > 0 && view.band.maskedCorners.isSuperset(of: [.layerMinXMinYCorner, .layerMaxXMinYCorner])
        }
        XCTAssertFalse(try roundsBottom(1))
        XCTAssertTrue(try roundsBottom(2))
        let star = try XCTUnwrap(sidebar.characterViews["lead"])
        sidebar.update(profiles: [], workspaces: space([lead, row("a", index: 1, kept: .drop), row("b", index: 2)]))
        XCTAssertTrue(try roundsBottom(1), "the pane's last line now")
        XCTAssertTrue(sidebar.characterViews["lead"] === star, "the Lead's line, the same, is kept")
        let order = sidebar.contentDocumentView.subviews
        let pane = try XCTUnwrap(sidebar.glassPane)
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: pane)), try XCTUnwrap(order.firstIndex(of: star)), "the pane under its lines")
    }

    /// An agent that falls asleep and joins the shared line has no row
    /// left: nothing under it springs by a row's change.
    func testAnAgentJoiningTheSleepersMovesNoRow() throws {
        let shapes = AgentCharacter.Shape.allCases
        let sleepers = (1..<9).map { row("a\($0)", index: $0, kept: shapes[$0], asleepUntil: TimeInterval(20 - $0)) }
        let task = row("task", index: 9)
        let sidebar = sidebar([row("a0", index: 0, kept: shapes[0], works: true)] + sleepers + [task])
        sidebar.animates = true
        XCTAssertEqual(try XCTUnwrap(sidebar.rowFrame(workspaceID: "a0")).height, SidebarExpandedMetrics.glassLineHeight)
        sidebar.update(profiles: [], workspaces: space([row("a0", index: 0, kept: shapes[0], asleepUntil: 21)] + sleepers + [task]))
        XCTAssertTrue(sidebar.groupedSleeperIDs.contains("a0"))
        XCTAssertNotNil(sidebar.agentMoments["a0"], "it fell asleep")
        XCTAssertTrue(sidebar.expandedViews.allSatisfy { $0.layer?.animation(forKey: SidebarView.agentResizeKey(of: "a0")) == nil })
    }

    /// Folded, each agent is its character and the Lead its star, a line
    /// between them; a change plays on the icon that stays, not while
    /// nothing may move.
    func testOnTheRailEachAgentIsItsCharacter() throws {
        let rows = [
            row("lead", index: 0, lead: true), row("a", index: 1, kept: .drop, asleepUntil: 12), row("b", index: 2, kept: .egg, works: true),
            row("task", index: 3),
        ]
        let sidebar = sidebar(rows, expanded: false)
        let rail = sidebar.iconRail
        XCTAssertEqual(rail.itemViews.compactMapValues { $0.characterView?.state }, ["lead": .idle, "a": .asleep, "b": .working])
        XCTAssertEqual(rail.itemViews["lead"]?.characterView?.figure, .lead)
        let asleep = try XCTUnwrap(rail.itemViews["a"]?.characterView)
        XCTAssertEqual(asleep.figure, .agent(AgentCharacter(shape: .drop, light: .sky)))
        XCTAssertFalse(rail.leadSeparator.isHidden)
        XCTAssertGreaterThan(rail.leadSeparator.frame.minY, try XCTUnwrap(rail.itemViews["lead"]).frame.maxY - 0.5)
        XCTAssertLessThan(rail.leadSeparator.frame.maxY, try XCTUnwrap(rail.itemViews["a"]).frame.minY + 0.5)

        var woken = rows
        woken[1] = row("a", index: 1, kept: .drop, works: true)
        sidebar.update(profiles: [], workspaces: space(woken))
        XCTAssertTrue(rail.itemViews["a"]?.characterView === asleep, "the same character")
        XCTAssertEqual(asleep.state, .working)
        XCTAssertNotNil(asleep.body.animation(forKey: AgentCharacterView.gestureKey), "it stretches")

        // A question handed to the user while they were elsewhere shows amber on the rail, where
        // its row says less: the change plays from what the rail showed.
        let idle = [rows[0], row("a", index: 1, kept: .drop), rows[2], rows[3]]
        sidebar.update(profiles: [], workspaces: space(idle))
        asleep.body.removeAllAnimations()
        var handed = idle
        handed[1] = row("a", index: 1, kept: .drop, handedAQuestion: true)
        sidebar.update(profiles: [], workspaces: space(handed))
        XCTAssertEqual(asleep.state, .asking)
        XCTAssertNotNil(asleep.body.animation(forKey: AgentCharacterView.hopKey), "it hops")
        XCTAssertEqual(sidebar.characterChanges["a"]?.from, .idle)
        sidebar.update(profiles: [], workspaces: space(idle))
        XCTAssertEqual(sidebar.characterChanges["a"]?.from, .asking)

        // Awake, the star looks at the pointer; straight ahead once nothing may move.
        let star = try XCTUnwrap(rail.itemViews["lead"]?.characterView)
        sidebar.turnCharacters(to: star.convert(NSPoint(x: star.bounds.maxX + 200, y: star.bounds.midY), to: nil))
        XCTAssertFalse(CATransform3DIsIdentity(star.look.transform))
        sidebar.animates = false
        XCTAssertTrue(CATransform3DIsIdentity(star.look.transform), "straight ahead")
        XCTAssertNil(asleep.body.animationKeys())
        sidebar.update(profiles: [], workspaces: space(rows))
        XCTAssertEqual(asleep.state, .asleep)
        XCTAssertTrue(asleep.eyeLayers.allSatisfy { $0.eye.animationKeys() == nil && $0.shut.animationKeys() == nil })
    }

    /// Awake with nothing to do, a character looks at the pointer over the
    /// sidebar, a point and a half at most, and one blinks now and then.
    /// Asleep or reading it doesn't; the timer stops with the last one
    /// awake, and while nothing may move.
    func testAwakeCharactersLookAtThePointerAndBlinkNowAndThen() throws {
        let rows = [row("idle", index: 0, kept: .round), row("asleep", index: 1, kept: .drop, asleepUntil: 12), row("working", index: 2, kept: .egg, works: true)]
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 260, height: 660))
        let window = NSWindow(contentRect: sidebar.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = sidebar
        sidebar.blinkPause = { 0.01 }
        sidebar.isExpanded = true
        sidebar.update(profiles: [], workspaces: rows)

        let idle = try XCTUnwrap(sidebar.characterViews["idle"])
        // Under it, to its right.
        sidebar.turnCharacters(to: idle.convert(NSPoint(x: idle.bounds.maxX + 200, y: idle.bounds.minY - 200), to: nil))
        let turned = idle.look.transform
        XCTAssertGreaterThan(turned.m41, 0.5)
        XCTAssertGreaterThan(turned.m42, 0.5, "the drawing's y goes down")
        XCTAssertEqual(hypot(turned.m41, turned.m42), 1.5, accuracy: 0.001)
        for id in ["asleep", "working"] {
            XCTAssertTrue(CATransform3DIsIdentity(try XCTUnwrap(sidebar.characterViews[id]).look.transform), id)
        }
        sidebar.turnCharacters(to: nil)
        XCTAssertTrue(CATransform3DIsIdentity(idle.look.transform), "ahead again")

        // One awake: its blink's timer fires, and waits again. (A window
        // never shown drops a blink at its next commit: the blink itself
        // is read as it is asked.)
        let first = try XCTUnwrap(sidebar.blinkTimer)
        waitUntil("the timer fired and waits again") { sidebar.blinkTimer.map { $0 !== first } == true }
        let blinked = try XCTUnwrap(sidebar.blinkOne())
        XCTAssertTrue(blinked === sidebar.characterViews["idle"], "never one asleep or reading")
        XCTAssertTrue(blinked.eyeLayers.allSatisfy { $0.eye.animation(forKey: AgentCharacterView.blinkKey) != nil })

        sidebar.animates = false
        XCTAssertNil(sidebar.blinkTimer, "nothing may move")
        sidebar.animates = true
        XCTAssertNotNil(sidebar.blinkTimer)
        sidebar.update(profiles: [], workspaces: Array(rows.dropFirst()))
        XCTAssertNil(sidebar.blinkTimer, "none awake")
    }

    /// What an agent's last wake found: a dot after its name until its row
    /// is opened; on its open row, a line under its next wake, which ends
    /// after a whole word past its second line.
    func testAnAgentsLastWakeIsADotThenALine() throws {
        func views(_ info: WorkspaceInfo) -> [NSView] { SidebarWorkspaceCardRenderer(workspace: info, sidebarWidth: 260, yOffset: 500).render().views }
        func labels(_ info: WorkspaceInfo) -> [NSTextField] { views(info).compactMap { $0 as? NSTextField } }
        func dots(_ info: WorkspaceInfo) -> [NSView] { views(info).filter { $0.identifier == SidebarWorkspaceCardRenderer.newDotID } }
        func height(_ info: WorkspaceInfo) -> CGFloat { SidebarCardLayout(workspace: info, sidebarWidth: 260, now: Date()).height }
        func color(_ label: NSTextField) -> NSColor? { label.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor }
        let line = "Last: today 9:02 · Both quotes are in"
        let (lineHeight, gap) = (SidebarExpandedMetrics.sentenceLineHeight, SidebarExpandedMetrics.pieceGap)

        var asleep = row("Moving", index: 1, kept: .drop, asleepUntil: 12)
        let closed = height(asleep)
        asleep.last = SidebarLast(line: line, words: "Both quotes are in", isNew: true)
        let dot = try XCTUnwrap(dots(asleep).first)
        let name = try XCTUnwrap(labels(asleep).first { $0.stringValue == "Moving" })
        let until = try XCTUnwrap(labels(asleep).first { $0.stringValue.hasSuffix("Dec 12") })
        XCTAssertEqual(dot.frame.minX, name.frame.minX + ceil(name.fittingSize.width) + 8, accuracy: 1, "right after its name")
        XCTAssertLessThan(dot.frame.maxX, until.frame.minX)
        XCTAssertEqual(dot.frame.midY, name.frame.midY, accuracy: 1)
        // A name too long for its line leaves the dot its room, and ends after a whole word.
        var wordy = row("Moving the whole household to Lisbon", index: 1, kept: .drop, asleepUntil: 12)
        wordy.last = asleep.last
        for width in stride(from: 240, through: 360, by: 5) as StrideThrough<CGFloat> {
            let views = SidebarWorkspaceCardRenderer(workspace: wordy, sidebarWidth: width, yOffset: 500).render().views
            let labels = views.compactMap { $0 as? NSTextField }
            let title = try XCTUnwrap(labels.first { $0.stringValue.hasPrefix("Moving") })
            XCTAssertEqual(title.cell?.expansionFrame(withFrame: title.bounds, in: title), .zero, "\(width): \(title.stringValue)")
            let dot = try XCTUnwrap(views.first { $0.identifier == SidebarWorkspaceCardRenderer.newDotID })
            XCTAssertLessThan(dot.frame.maxX, try XCTUnwrap(labels.first { $0.stringValue.hasSuffix("Dec 12") }).frame.minX, "\(width)")
        }
        XCTAssertEqual(name.accessibilityLabel(), "Moving, agent, new since you opened it, \(line), asleep until Dec 12")
        XCTAssertEqual(height(asleep), closed, "its line stays one line")
        func tip(after summary: String) -> String {
            var info = row("Moving", index: 1, kept: .drop, asleepUntil: 12, summary: summary)
            info.last = asleep.last
            return labels(info).first { $0.stringValue == "Moving" }?.toolTip ?? ""
        }
        let wakes = tip(after: "Both quotes are in")
        XCTAssertEqual(wakes.components(separatedBy: "Both quotes are in").count, 2, "hovering its name says it, once: \(wakes)")
        let own = tip(after: "boxes labelled")
        XCTAssertTrue(own.contains(line + "\n") && own.contains("Status: boxes labelled"), "and where its own turn left it: \(own)")
        asleep.last = SidebarLast(line: line, words: "Both quotes are in", isNew: false)
        XCTAssertEqual(dots(asleep).count, 0, "read")
        XCTAssertEqual(labels(asleep).first { $0.stringValue == "Moving" }?.accessibilityLabel(), "Moving, agent, asleep until Dec 12")

        var open = row("Moving", index: 1, kept: .drop, asleepUntil: 12, selected: true)
        let bare = height(open)
        open.last = SidebarLast(line: line, words: "Both quotes are in", isNew: true)
        XCTAssertEqual(dots(open).count, 0, "its open row says it")
        let last = try XCTUnwrap(labels(open).first { $0.stringValue == line })
        let next = try XCTUnwrap(labels(open).first { $0.stringValue.hasPrefix("Next: ") })
        XCTAssertEqual(last.frame.maxY, next.frame.minY - gap, "under its next wake")
        XCTAssertEqual(last.frame.height, 2 * lineHeight, "whole, on two lines")
        XCTAssertEqual(height(open), bare + gap + 2 * lineHeight)
        XCTAssertEqual(color(last), Theme.Color.textPrimary)

        // Open because its wake waits, another row selected: the dot, as a closed line.
        var waiting = row("Moving", index: 1, kept: .drop)
        waiting.wake = SidebarWake(state: .closed(.claude), line: "Wake is due · Claude is closed", when: nil, at: 12)
        let unread = height(waiting)
        XCTAssertGreaterThan(unread, closed)
        waiting.last = SidebarLast(line: line, words: "Both quotes are in", isNew: true)
        XCTAssertEqual(dots(waiting).count, 1)
        XCTAssertEqual(height(waiting), unread)
        XCTAssertFalse(labels(waiting).contains { $0.stringValue.hasPrefix("Last: ") })

        open.last = SidebarLast(line: "Last: today 8:00 · nothing new", words: nil, isNew: false)
        let quiet = try XCTUnwrap(labels(open).first { $0.stringValue.hasSuffix("nothing new") })
        XCTAssertEqual(color(quiet), Theme.SidebarColor.textOnPane)
        XCTAssertEqual(height(open), bare + gap + lineHeight)

        let long = "Last: today 9:02 · Northside quoted 1480 for Dec 18 and Bell and Sons quoted 1650 for Dec 20 and the third mover never answered"
        open.last = SidebarLast(line: long, words: String(long.dropFirst(19)), isNew: false)
        let cut = try XCTUnwrap(labels(open).first { $0.stringValue.hasPrefix("Last: today 9:02") })
        XCTAssertTrue(cut.stringValue.hasSuffix("…"), cut.stringValue)
        XCTAssertTrue(long.hasPrefix(cut.stringValue.dropLast() + " "), "after a whole word: \(cut.stringValue)")
        XCTAssertEqual(cut.accessibilityLabel(), long)
        XCTAssertEqual(cut.toolTip, long)
        XCTAssertEqual(height(open), bare + gap + 2 * lineHeight)
    }

    /// What it keeps an eye on: a line of its open row, under its last
    /// wake's; hovering its closed line's name says it.
    /// Coming on its open row, the rows under it follow.
    func testWhatAnAgentKeepsAnEyeOnIsALineOfItsOpenRow() throws {
        func labels(_ info: WorkspaceInfo) -> [NSTextField] {
            SidebarWorkspaceCardRenderer(workspace: info, sidebarWidth: 260, yOffset: 500).render().views.compactMap { $0 as? NSTextField }
        }
        func height(_ info: WorkspaceInfo) -> CGFloat { SidebarCardLayout(workspace: info, sidebarWidth: 260, now: Date()).height }
        func color(_ label: NSTextField) -> NSColor? { label.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor }
        let watch = "Keeps an eye on: quotes"

        var open = row("Moving", index: 1, kept: .drop, asleepUntil: 12, selected: true)
        let bare = height(open)
        open.watch = watch
        let line = try XCTUnwrap(labels(open).first { $0.stringValue == watch })
        XCTAssertEqual(color(line), Theme.SidebarColor.textOnPane)
        let gap = SidebarExpandedMetrics.pieceGap
        XCTAssertEqual(height(open), bare + gap + SidebarExpandedMetrics.sentenceLineHeight)
        open.last = SidebarLast(line: "Last: today 9:02 · Both quotes are in", words: "Both quotes are in", isNew: false)
        let last = try XCTUnwrap(labels(open).first { $0.stringValue.hasPrefix("Last: ") })
        XCTAssertEqual(last.frame.minY - gap, try XCTUnwrap(labels(open).first { $0.stringValue == watch }).frame.maxY, "under its last wake's")

        var closed = row("Moving", index: 1, kept: .drop, asleepUntil: 12)
        let one = height(closed)
        closed.watch = watch
        XCTAssertEqual(height(closed), one, "its line stays one line")
        var waiting = row("Moving", index: 1, kept: .drop)
        waiting.wake = SidebarWake(state: .closed(.claude), line: "Wake is due · Claude is closed", when: nil, at: 12)
        let unwatched = height(waiting)
        waiting.watch = watch
        XCTAssertEqual(height(waiting), unwatched, "open because its wake waits: its selected row only says it")
        XCTAssertFalse(labels(waiting).contains { $0.stringValue == watch })
        XCTAssertTrue(labels(closed).first { $0.stringValue == "Moving" }?.toolTip?.contains(watch) == true)

        let sidebar = sidebar([row("Moving", index: 1, kept: .drop, asleepUntil: 12, selected: true)])
        sidebar.animates = true
        var watching = row("Moving", index: 1, kept: .drop, asleepUntil: 12, selected: true)
        watching.watch = watch
        sidebar.update(profiles: [], workspaces: space([watching]))
        XCTAssertEqual(sidebar.agentMoments["Moving"]?.kind, .resized, "its next wake's line the same")
        let other = self.sidebar([row("Moving", index: 1, kept: .drop, asleepUntil: 12)])
        other.animates = true
        other.update(profiles: [], workspaces: space([closed]))
        XCTAssertNil(other.agentMoments["Moving"], "a closed line doesn't change")
    }

    /// Kept, a task draws its character from its name, apart from its
    /// space's others; let go, it gives it back. One kept by a build before
    /// the characters gets its own.
    func testAKeptTaskDrawsACharacterNoOtherOfItsSpaceHas() throws {
        let store = WorkspaceStore()
        let tasks = (0..<13).map { WorkspaceState(id: "task\($0)", title: "Notes", cwd: "/tmp/notes\($0)") }
        for task in tasks {
            store.appendWorkspace(task)
            XCTAssertTrue(store.setResident(at: try XCTUnwrap(store.workspaces.firstIndex { $0 === task }), true))
        }
        let characters = tasks.compactMap(\.character)
        XCTAssertEqual(Set(characters).count, 13, "one name, thirteen characters")
        XCTAssertEqual(Set(characters.prefix(12).map(\.shape)).count, 12, "a shape each while one is left")

        XCTAssertTrue(store.setResident(at: try XCTUnwrap(store.workspaces.firstIndex { $0 === tasks[0] }), false))
        XCTAssertNil(tasks[0].character)
        tasks[0].isResident = true
        store.drawMissingCharacters()
        XCTAssertEqual(tasks[0].character, characters[0], "the one its name draws, free again")
        XCTAssertEqual(tasks.compactMap(\.character), characters, "the others keep theirs")

        // Moved to a space where another agent has its character, it draws
        // again; where none has, it keeps it.
        let other = store.createProfile(named: "Home", select: false)
        let twin = WorkspaceState(id: "twin", title: "Notes", cwd: "/tmp/twin")
        twin.profileID = other.id
        store.appendWorkspace(twin)
        XCTAssertTrue(store.setResident(at: try XCTUnwrap(store.workspaces.firstIndex { $0 === twin }), true))
        XCTAssertEqual(twin.character, characters[0], "one name, one character, in another space")
        XCTAssertTrue(store.moveWorkspace(at: try XCTUnwrap(store.workspaces.firstIndex { $0 === tasks[1] }), toProfile: other.id))
        XCTAssertEqual(tasks[1].character, characters[1])
        XCTAssertTrue(store.moveWorkspace(at: try XCTUnwrap(store.workspaces.firstIndex { $0 === tasks[0] }), toProfile: other.id))
        XCTAssertNotEqual(tasks[0].character, twin.character)
        XCTAssertNotNil(tasks[0].character)

        // A deleted space's agents go to General: one whose character an agent there has draws again.
        let again = WorkspaceState(id: "again", title: "Notes", cwd: "/tmp/again")
        again.isResident = true
        again.character = twin.character
        store.appendWorkspace(again)
        XCTAssertTrue(store.deleteProfile(id: other.id))
        XCTAssertEqual(Set(store.workspaces.compactMap(\.character)).count, store.workspaces.count)
    }
}

/// The glass characters' drawings (AgentCharacterView): the Lead's star and
/// the twelve pebbles in their ten lights.
@MainActor
final class GlassFigureTests: XCTestCase {
    func testEveryFigureIsItsOwnDrawingWithItsEyesInside() {
        let figures = [GlassFigure.lead] + AgentCharacter.Shape.allCases.map { .agent(AgentCharacter(shape: $0, light: .sky)) }
        XCTAssertEqual(Set(figures.map(\.outline)).count, 13)
        let lights = AgentCharacter.Light.allCases.map { GlassFigure.agent(AgentCharacter(shape: .round, light: $0)).light }
        XCTAssertEqual(Set(lights + [GlassFigure.lead.light]).count, 11)
        let square = CGRect(x: 0, y: 0, width: GlassFigure.unit, height: GlassFigure.unit)
        for figure in figures {
            XCTAssertTrue(square.contains(figure.outline.boundingBoxOfPath), "\(figure)")
            XCTAssertEqual(figure.eyeCentres.count, 2)
            // Reading, its eyes go a point and a half each way.
            for eye in figure.eyeCentres {
                for reach in [-1.5 - figure.eye.radius, 1.5 + figure.eye.radius] {
                    XCTAssertTrue(figure.outline.contains(CGPoint(x: eye.x + reach, y: eye.y)), "\(figure)")
                }
            }
        }
    }

    /// The character ⌘P shows beside Promote to Agent… and Demote to Task:
    /// its light inside and, on its top edge, its rim's white, cut to its
    /// shape.
    func testAFigureDrawsItsImage() throws {
        let image = GlassFigure.agent(AgentCharacter(shape: .round, light: .coral)).image(side: 16)
        XCTAssertEqual(image.size, NSSize(width: 16, height: 16))
        let drawn = try XCTUnwrap(image.representations.first as? NSBitmapImageRep)
        let middle = drawn.pixelsWide / 2
        // The bitmap's rows go down; the round one starts a point and a half under its top.
        let rim = try XCTUnwrap(drawn.colorAt(x: middle, y: 3)), inside = try XCTUnwrap(drawn.colorAt(x: middle, y: 6))
        XCTAssertGreaterThan(rim.alphaComponent, 0.6)
        XCTAssertGreaterThan(rim.greenComponent, 0.85, "its rim: white")
        XCTAssertGreaterThan(inside.alphaComponent, 0.3)
        XCTAssertLessThan(inside.greenComponent, 0.75, "its light: coral")
        XCTAssertEqual(drawn.colorAt(x: middle, y: 2)?.alphaComponent, 0, "nothing just over its edge")
        XCTAssertEqual(drawn.colorAt(x: 0, y: 0)?.alphaComponent, 0, "round: nothing in its corner")
    }
}
