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
        var done: [String] = []
        panel.onDone = { done.append($0) }
        let shown = texts(in: panel)
        for text in ["Now · Lead", "Run the noon train", "Your to-dos", "Reply to the printer", "Next", "Close yesterday's tasks",
                     "Page texts · after “Reply to the printer”", "planned", "Lead"] {
            XCTAssertTrue(shown.contains(text), "\(text) in \(shown)")
        }
        try XCTUnwrap(button("Done: Reply to the printer", in: panel)).performClick(nil)
        XCTAssertEqual(done, ["t"])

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

    /// The capsule says the Lead's line and the to-dos; the toolbar shows it left of the bar, then takes it away. The
    /// island's mouse-down leaves the panel it opened to its press, which closes it.
    func testTheToolbarShowsTheIslandBesideTheBarThenTakesItAway() throws {
        let host = NiruxApp.makeMainWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800))
        host.isReleasedWhenClosed = false
        defer { host.close() }
        let toolbar = CommandBarToolbar(bar: CommandBarView(level: .opaque))
        let content = LeadIslandView.Content(now: "Run the noon train", toDos: 1)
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
        toolbar.showIsland(LeadIslandView.Content(now: nil, toDos: 2))
        XCTAssertEqual(toolbar.island.countsLabel.stringValue, "2 to-dos")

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
