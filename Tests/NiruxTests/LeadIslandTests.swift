import AppKit
import XCTest
@testable import Nirux

/// The Lead island (LeadIslandView): its capsule beside the command bar and its panel.
@MainActor
final class LeadIslandTests: XCTestCase {
    private func island() throws -> Plan {
        var plan = Plan()
        try plan.add(Plan.Line(id: "a", kind: .lead, title: "Run the noon train", by: .lead, at: 1), to: .top)
        try plan.add(Plan.Line(id: "t", kind: .todo, title: "Reply to the printer", by: .user, at: 1), to: .top)
        try plan.add(Plan.Line(id: "b", kind: .lead, title: "Close yesterday's tasks", by: .lead, at: 1), to: .top)
        try plan.add(Plan.Line(id: "p", kind: .session, title: "Page texts", by: .lead, at: 1, after: "t"), to: .top)
        return plan
    }

    private func views(in view: NSView) -> [NSView] {
        var all: [NSView] = []
        var queue = [view]
        while let next = queue.popLast() {
            all.append(next)
            queue += next.subviews
        }
        return all
    }

    private func texts(in panel: LeadIslandPanel) -> [String] {
        views(in: panel.view).compactMap { ($0 as? NSTextField)?.stringValue ?? ($0 as? SidebarBadgeView)?.accessibilityLabel() }
    }

    private func button(_ label: String, in panel: LeadIslandPanel) -> NiruxButton? {
        views(in: panel.view).compactMap { $0 as? NiruxButton }.first { $0.accessibilityLabel() == label }
    }

    /// Now, the to-dos with Done, then Next, a planned session saying what it waits for; the panel shows the plan it is
    /// given in place, and scrolls past its height.
    func testThePanelSaysNowToDosAndNextAndShowsThePlanAfter() throws {
        var plan = try island()
        let panel = LeadIslandPanel(plan: plan, spaceID: "s")
        var actions: [LeadIslandPanel.Action] = []
        panel.onAction = { actions.append($0) }
        let shown = texts(in: panel)
        for text in ["Now · Lead", "Run the noon train", "Your to-dos", "Reply to the printer", "Next", "Close yesterday's tasks",
                     "Page texts · after “Reply to the printer”", "planned", "Lead"] {
            XCTAssertTrue(shown.contains(text), "\(text) in \(shown)")
        }
        try XCTUnwrap(button("Done: Reply to the printer", in: panel)).performClick(nil)
        XCTAssertEqual(actions, [.done("t")])
        XCTAssertFalse(shown.contains { $0.hasPrefix("Proposed") }, "nothing proposed")

        try plan.check("t", by: .user, at: 2)
        panel.show(plan)
        XCTAssertFalse(texts(in: panel).contains("Your to-dos"))
        XCTAssertTrue(texts(in: panel).contains("Page texts"), "it waits for nothing now")
        for index in 0..<40 {
            try plan.add(Plan.Line(id: "z\(index)", kind: .todo, title: "Ping \(index)", by: .user, at: 3), to: .top)
        }
        panel.show(plan)
        XCTAssertEqual(panel.preferredContentSize.height, LeadIslandPanel.maximumHeight, "it scrolls")
    }

    /// What the Lead proposed comes first, by the feature each goes into: each with its source, a link when the Lead
    /// gave one, and why, then add, start for a planned session, and drop. The panel shows the plan after.
    func testThePanelSortsTheLeadsProposalsByFeature() throws {
        var plan = try island()
        try plan.add(Plan.Line(id: "m", kind: .todo, title: "Mock the offers", by: .user, at: 1), to: .feature(title: "Pricing page", id: "f"))
        let github = Plan.Source(name: "GitHub", url: "https://github.com/acme/app/pull/415", why: "red since yesterday")
        try plan.propose(Plan.Line(id: "r", kind: .lead, title: "Relaunch #415", by: .lead, at: 2, source: github), to: .feature(title: "Pricing page", id: "g"))
        try plan.propose(Plan.Line(id: "c", kind: .session, title: "CAR-139 Offline conflicts", by: .lead, at: 2, source: Plan.Source(name: "Linear")),
                         to: .feature(title: "Sync", id: "s"))
        try plan.propose(Plan.Line(id: "q", kind: .todo, title: "Printer quote", by: .lead, at: 2, source: Plan.Source(name: "Mail", why: "at 07:50")), to: .top)
        try plan.propose(Plan.Line(id: "k", kind: .step, title: "Two Figma comments", by: .lead, at: 2, source: Plan.Source(name: "Figma")), to: .under("m"))
        let panel = LeadIslandPanel(plan: plan, spaceID: "s")
        var actions: [LeadIslandPanel.Action] = []
        var opened: [URL] = []
        panel.onAction = { actions.append($0) }
        panel.onOpen = { opened.append($0) }
        let order = ["Proposed by the Lead · 4", "Pricing page", "Relaunch #415", "red since yesterday", "Two Figma comments · under “Mock the offers”",
                     "Figma", "Sync", "new feature", "CAR-139 Offline conflicts", "Linear", "No feature", "Printer quote", "Mail", "at 07:50", "Now · Lead"]
        // The walk visits the last subview first.
        XCTAssertEqual(Array(texts(in: panel).filter(order.contains).reversed()), order)
        XCTAssertNil(button("Start: Relaunch #415", in: panel), "a Lead line doesn't start")
        for label in ["Add: Relaunch #415", "Start: CAR-139 Offline conflicts", "Drop: Printer quote", "Add all 4 proposals", "Open in GitHub: Relaunch #415"] {
            try XCTUnwrap(button(label, in: panel), label).performClick(nil)
        }
        XCTAssertEqual(actions, [.add("r"), .start("c"), .drop("q"), .addAll])
        XCTAssertEqual(opened, [URL(string: "https://github.com/acme/app/pull/415")])

        try plan.take("r", by: .user)
        panel.show(plan)
        XCTAssertTrue(texts(in: panel).contains("Proposed by the Lead · 3"))
        XCTAssertNil(button("Add: Relaunch #415", in: panel))
    }

    /// A step's mark is a ring of its own: neither a to-do's box nor a planned session's dashed ring.
    func testAStepHasItsOwnMark() {
        func drawn(_ kind: Plan.Line.Kind) -> Data? {
            let mark = SidebarPlanMark(kind: kind, isChecked: false)
            mark.frame = NSRect(x: 0, y: 0, width: 12, height: 12)
            guard let bitmap = mark.bitmapImageRepForCachingDisplay(in: mark.bounds) else { return nil }
            mark.cacheDisplay(in: mark.bounds, to: bitmap)
            return bitmap.bitmapData.map { Data(bytes: $0, count: bitmap.bytesPerRow * bitmap.pixelsHigh) }
        }
        XCTAssertNotNil(drawn(.step))
        XCTAssertNotEqual(drawn(.step), drawn(.todo))
        XCTAssertNotEqual(drawn(.step), drawn(.session))
    }

    /// The capsule says the Lead's line, the to-dos and the proposals; the toolbar shows it left of the bar, then takes it away. The
    /// island's mouse-down leaves the panel it opened to its press, which closes it.
    func testTheToolbarShowsTheIslandBesideTheBarThenTakesItAway() throws {
        let host = NiruxApp.makeMainWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800))
        host.isReleasedWhenClosed = false
        defer { host.close() }
        let toolbar = CommandBarToolbar(bar: CommandBarView(level: .opaque))
        let content = LeadIslandView.Content(now: "Run the noon train", toDos: 1, proposed: 0)
        XCTAssertFalse(toolbar.showIsland(content), "with no window, the sidebar keeps the Lead's lines")
        toolbar.showIsland(nil)
        toolbar.install(in: host)
        XCTAssertFalse(toolbar.toolbar.items.contains { $0.view === toolbar.island })
        XCTAssertFalse(toolbar.showIsland(content), "out of view until the toolbar lays it out")
        XCTAssertEqual(toolbar.toolbar.items.map(\.itemIdentifier), [CommandBarToolbar.islandItemID, CommandBarToolbar.barItemID])
        var placements = 0
        toolbar.island.onPlacement = { placements += 1 }
        host.contentView?.superview?.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(placements, 0, "in the window: the sidebar hears it")
        XCTAssertTrue(toolbar.showIsland(content), "in view beside the bar")
        XCTAssertEqual(toolbar.island.button.accessibilityLabel(), "Lead, Run the noon train, 1 to-do")
        toolbar.toolbar.isVisible = false
        host.contentView?.superview?.layoutSubtreeIfNeeded()
        XCTAssertFalse(toolbar.showIsland(content), "the toolbar hidden: out of view")
        toolbar.toolbar.isVisible = true
        host.contentView?.superview?.layoutSubtreeIfNeeded()
        XCTAssertTrue(toolbar.showIsland(content))
        toolbar.showIsland(LeadIslandView.Content(now: nil, toDos: 0, proposed: 6))
        XCTAssertEqual(toolbar.island.button.accessibilityLabel(), "Lead, Nothing planned for the Lead, 6 proposed")
        toolbar.showIsland(LeadIslandView.Content(now: nil, toDos: 2, proposed: 6))
        XCTAssertEqual(toolbar.island.countsLabel.stringValue, "2 to-dos · 6 proposed")

        let panel = LeadIslandPanel(plan: try island(), spaceID: "s")
        let button = toolbar.island.button
        let onButton = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        func press(_ type: NSEvent.EventType, at point: NSPoint) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: host.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
        }
        XCTAssertTrue(panel.closes(on: press(.leftMouseDown, at: onButton)), "opened from the » menu: no opener")
        panel.opener = button
        XCTAssertFalse(panel.closes(on: press(.leftMouseDown, at: onButton)), "the opener's mouse-down")
        XCTAssertTrue(panel.closes(on: press(.leftMouseDown, at: NSPoint(x: 600, y: 300))), "a click elsewhere")
        XCTAssertTrue(panel.closes(on: nil))

        toolbar.showIsland(nil)
        XCTAssertEqual(toolbar.toolbar.items.map(\.itemIdentifier), [CommandBarToolbar.barItemID])
    }
}
