import AppKit
import XCTest
@testable import Nirux

/// The window's toolbar holding the command bar (docs/design/
/// glass-interface.md, step 3.1). Windows are laid out, never shown.
@MainActor
final class CommandBarToolbarTests: XCTestCase {
    /// Nirux's main window, `width` wide, with the toolbar; the test closes
    /// it.
    private func window(
        width: CGFloat = 1100, level: InterfaceTransparency = .opaque, indicators: Bool = false
    ) -> (NSWindow, CommandBarToolbar, readout: TitleBarReadout?) {
        let window = NiruxApp.makeMainWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: 400))
        window.isReleasedWhenClosed = false
        let bar = CommandBarView(level: level)
        // The level as picked: CI's runners reduce transparency.
        bar.resolveLevel = { $0 }
        let toolbar = CommandBarToolbar(bar: bar)
        toolbar.bar.show(CommandBarView.Content(
            spaceName: "Acme", spaceColor: Theme.Color.working, taskTitle: "Fix checkout rounding",
            taskIcon: StateIcon(.working), taskDetail: "Working 12m", waitingCount: 2
        ))
        toolbar.install(in: window)
        var readout: TitleBarReadout?
        if indicators {
            let usage = TitleBarReadout()
            window.addTitlebarAccessoryViewController(usage)
            let now = Date().timeIntervalSince1970
            usage.update(limits: ClaudeUsageLimits(fiveHour: .init(usedPercentage: 42, resetsAt: now + 3600, reportedAt: now)), now: now)
            usage.update(codex: .init(secondary: .init(usedPercent: 4, minutes: 10080, resetsAt: now + 86400), reportedAt: now), now: now)
            usage.update(agy: .init(buckets: [.init(group: "Gemini Models", window: "weekly", fraction: 0.8, resetsAt: nil)], reportedAt: now), now: now)
            usage.update(keepAwake: KeepAwakeController.notice(workingAgentCount: 1))
            readout = usage
        }
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        return (window, toolbar, readout)
    }

    /// An empty unified toolbar with the bar as its centred item (the Lead
    /// island joins it when it shows), which asks macOS 26 for none of its own
    /// glass; the bar takes the strip's width within its bounds.
    func testTheBarIsTheToolbarsCentredItem() throws {
        let (window, toolbar, _) = window()
        defer { window.close() }
        XCTAssertTrue(window.toolbar === toolbar.toolbar)
        XCTAssertEqual(window.toolbarStyle, .unified)
        XCTAssertEqual(toolbar.toolbar.centeredItemIdentifiers, [CommandBarToolbar.islandItemID, CommandBarToolbar.barItemID])
        let item = try XCTUnwrap(toolbar.toolbar.items.first { $0.itemIdentifier == CommandBarToolbar.barItemID })
        XCTAssertTrue(item.view === toolbar.bar)
        XCTAssertFalse(item.isBordered, "no bordered background behind the bar's own glass")
        if #available(macOS 26, *) { XCTAssertEqual(item.style, .plain) }
        let again = toolbar.toolbar(toolbar.toolbar, itemForItemIdentifier: CommandBarToolbar.barItemID, willBeInsertedIntoToolbar: true)
        XCTAssertTrue(again === item && item.view === toolbar.bar, "one item: asked again (full screen), it keeps the bar")
        XCTAssertEqual(toolbar.toolbar.items.map(\.itemIdentifier), [CommandBarToolbar.barItemID], "nothing else")
        // What macOS 14's strip menu offers (AppKit itself refuses label
        // only on a unified toolbar).
        toolbar.toolbar.displayMode = .iconAndLabel
        XCTAssertEqual(toolbar.toolbar.displayMode, .iconOnly, "never a label under the bar, nor a taller title bar")
        XCTAssertEqual(toolbar.bar.frame.width, CommandBarToolbar.maximumBarWidth, accuracy: 0.5, "a wide window: the widest bar")
        XCTAssertEqual(toolbar.bar.frame.height, CommandBarView.height)
        let bar = toolbar.bar.convert(toolbar.bar.bounds, to: nil)
        XCTAssertEqual(bar.midX, window.frame.width / 2, accuracy: 1, "centred")
        XCTAssertGreaterThan(window.frame.height - window.contentLayoutRect.height, 40, "a title bar tall enough for the bar")
    }

    /// At every level the bar takes the strip's width, the widest in a wide
    /// window and less in a narrow one: macOS 26's glass, which draws it
    /// above Opaque, asks the toolbar for no size. Only macOS 26 and later
    /// draw that glass: on macOS 15 this checks the other backings.
    func testTheBarTakesTheStripsWidthAtEveryLevel() {
        for level in InterfaceTransparency.allCases {
            let (wide, toolbar, _) = window(width: 1560, level: level)
            XCTAssertEqual(toolbar.bar.frame.width, CommandBarToolbar.maximumBarWidth, accuracy: 0.5, "\(level), wide")
            wide.close()
            let (narrow, narrowToolbar, _) = window(width: 700, level: level)
            let width = narrowToolbar.bar.frame.width
            XCTAssertTrue(narrowToolbar.bar.window === narrow, "\(level), narrow: in the window, not the » menu")
            XCTAssertGreaterThanOrEqual(width, CommandBarToolbar.minimumBarWidth, "\(level), narrow")
            XCTAssertLessThan(width, CommandBarToolbar.maximumBarWidth, "\(level), narrow")
            narrow.close()
        }
    }

    /// The level switched on one open window, as Settings › Appearance does:
    /// the widest bar after each switch, whatever the glass rebuilt or
    /// restyled.
    func testTheBarKeepsItsWidthAsTheLevelChanges() {
        let (window, toolbar, _) = window(width: 1560)
        defer { window.close() }
        for level: InterfaceTransparency in [.opaque, .glass, .clear, .tinted, .glass, .opaque] {
            toolbar.bar.level = level
            window.contentView?.superview?.layoutSubtreeIfNeeded()
            XCTAssertEqual(toolbar.bar.frame.width, CommandBarToolbar.maximumBarWidth, accuracy: 0.5, "after switching to \(level)")
        }
    }

    /// At the minimum width, the cup coming into the readout after the bar
    /// was laid out makes the bar give it room, and its going gives the
    /// room back.
    func testTheBarMakesRoomWhenTheCupComes() throws {
        let (window, toolbar, shown) = window(width: 600, indicators: true)
        defer { window.close() }
        let readout = try XCTUnwrap(shown)
        let frameView = try XCTUnwrap(window.contentView?.superview)
        readout.update(keepAwake: nil)
        frameView.layoutSubtreeIfNeeded()
        let wide = toolbar.bar.frame.width
        let withoutCup = readout.view.frame.width
        readout.update(keepAwake: KeepAwakeController.notice(workingAgentCount: 2))
        frameView.layoutSubtreeIfNeeded()
        let bar = toolbar.bar.convert(toolbar.bar.bounds, to: nil)
        let readoutFrame = readout.view.convert(readout.view.bounds, to: nil)
        XCTAssertGreaterThan(readoutFrame.width, withoutCup)
        XCTAssertLessThanOrEqual(bar.maxX, readoutFrame.minX, "the cup came: the bar made room")
        XCTAssertTrue(toolbar.toolbar.visibleItems?.contains { $0.itemIdentifier == CommandBarToolbar.barItemID } == true)
        readout.update(keepAwake: nil)
        frameView.layoutSubtreeIfNeeded()
        XCTAssertEqual(toolbar.bar.frame.width, wide, accuracy: 0.5, "it went: the room came back")
    }

    /// The readout keeps the window's edge and says as much as the window
    /// leaves room for: names in a wide one, rings alone at the minimum
    /// width. The bar stays in the window at every width, left of it:
    /// never sent to the toolbar's » menu.
    func testTheBarStaysInNarrowWindowsLeftOfTheReadout() throws {
        for (width, density): (CGFloat, ReadoutContent.Density) in [(1100, .balances), (760, .names), (600, .troubles)] {
            let (window, toolbar, shown) = window(width: width, indicators: true)
            defer { window.close() }
            let readout = try XCTUnwrap(shown)
            XCTAssertEqual(readout.capsule.content.density, density, "at \(width) pt")
            try assertTheBarKeepsItsRoom(toolbar, beside: readout, in: window)
        }
    }

    /// At the minimum width troubles say less, down to the rings alone when
    /// every agent is in trouble, and the bar keeps its minimum; the words
    /// come back as the window grows.
    func testTheReadoutGivesWayInANarrowWindow() throws {
        let (window, toolbar, shown) = window(width: 600, indicators: true)
        defer { window.close() }
        let readout = try XCTUnwrap(shown)
        let frameView = try XCTUnwrap(window.contentView?.superview)
        let now = Date().timeIntervalSince1970
        readout.update(limits: ClaudeUsageLimits(fiveHour: .init(usedPercentage: 100, resetsAt: now + 3600, reportedAt: now)), now: now)
        frameView.layoutSubtreeIfNeeded()
        XCTAssertNil(readout.capsule.content.agents.last?.name)
        XCTAssertEqual(readout.capsule.content.agents.map(\.ring.tone), [.out, .calm, .calm])
        try assertTheBarKeepsItsRoom(toolbar, beside: readout, in: window)

        readout.update(codex: .init(secondary: .init(usedPercent: 100, minutes: 10080, resetsAt: now + 86400), reportedAt: now), now: now)
        readout.update(agy: .init(buckets: [.init(group: "Gemini Models", window: "weekly", fraction: 0, resetsAt: now + 86400)], reportedAt: now), now: now)
        frameView.layoutSubtreeIfNeeded()
        XCTAssertEqual(readout.capsule.content.density, .rings)
        XCTAssertEqual(readout.capsule.content.agents.map(\.ring.tone), [.out, .out, .out])
        try assertTheBarKeepsItsRoom(toolbar, beside: readout, in: window)

        window.setFrame(NSRect(x: 100, y: 100, width: 1100, height: 400), display: false)
        frameView.layoutSubtreeIfNeeded()
        XCTAssertEqual(readout.capsule.content.density, .balances)
        XCTAssertEqual(readout.capsule.content.agents.map(\.name), ["Claude", "Codex", "agy"])
        try assertTheBarKeepsItsRoom(toolbar, beside: readout, in: window)
    }

    /// The Lead island keeps its place beside the bar: the readout gives it
    /// the room its names took, and takes it back once the island goes.
    func testTheReadoutGivesWayToTheLeadIsland() throws {
        let (window, toolbar, shown) = window(width: 900, indicators: true)
        defer { window.close() }
        let readout = try XCTUnwrap(shown)
        let frameView = try XCTUnwrap(window.contentView?.superview)
        XCTAssertEqual(readout.capsule.content.density, .balances)
        // Toolbars of one identifier share their items: none is left for the next window.
        defer { toolbar.showIsland(nil) }
        let lead = LeadIslandView.Content(now: "Ship the rounding fix", toDos: 2, proposed: 1)
        toolbar.showIsland(lead)
        readout.fit()
        frameView.layoutSubtreeIfNeeded()
        XCTAssertNil(readout.capsule.content.agents.last?.name)
        XCTAssertTrue(toolbar.showIsland(lead), "the island is in view")
        try assertTheBarKeepsItsRoom(toolbar, beside: readout, in: window)
        XCTAssertLessThanOrEqual(
            toolbar.island.convert(toolbar.island.bounds, to: nil).maxX, toolbar.bar.convert(toolbar.bar.bounds, to: nil).minX
        )

        toolbar.showIsland(nil)
        readout.fit()
        frameView.layoutSubtreeIfNeeded()
        XCTAssertEqual(readout.capsule.content.density, .balances)
        try assertTheBarKeepsItsRoom(toolbar, beside: readout, in: window)
    }

    private func assertTheBarKeepsItsRoom(
        _ toolbar: CommandBarToolbar, beside readout: TitleBarReadout, in window: NSWindow, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let width = window.frame.width
        XCTAssertTrue(toolbar.bar.window === window, "in the window at \(width) pt", file: file, line: line)
        XCTAssertTrue(toolbar.toolbar.visibleItems?.contains { $0.itemIdentifier == CommandBarToolbar.barItemID } == true,
                      "not in the » menu at \(width) pt", file: file, line: line)
        let bar = toolbar.bar.convert(toolbar.bar.bounds, to: nil)
        let readoutFrame = readout.view.convert(readout.view.bounds, to: nil)
        XCTAssertGreaterThanOrEqual(bar.width, CommandBarToolbar.minimumBarWidth, "at \(width) pt", file: file, line: line)
        XCTAssertLessThanOrEqual(bar.maxX, readoutFrame.minX, "left of the readout at \(width) pt", file: file, line: line)
        XCTAssertGreaterThan(readoutFrame.maxX, width - 40, "the readout at the window's edge", file: file, line: line)
    }
}
