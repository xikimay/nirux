import AppKit
import XCTest
@testable import Nirux

/// The sidebar's top, which never scrolls away, and the way back to the open row.
@MainActor
final class SidebarHeaderTests: XCTestCase {
    private static let count = 36

    private func rows(open: Int) -> [WorkspaceInfo] {
        (0..<Self.count).map { index in
            WorkspaceInfo(
                id: "w\(index)", index: index, title: "Task \(index)", profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: 0,
                focusedColumn: 0, gitBranch: nil, notification: nil, isActive: index == open, columns: [], prInfo: nil, diffStats: nil,
                purpose: nil, nextStep: nil, blocker: nil, phase: .active, lastSummary: nil, lastActivityAt: nil
            )
        }
    }

    private func space(_ name: String, isActive: Bool = true, attention: AttentionSignal? = nil, weekTokens: Double? = nil) -> ProfileInfo {
        ProfileInfo(
            id: name, name: name, colorHex: "#78A3F7", isActive: isActive, workspaceCount: 1, taskCount: 1, attention: attention, weekTokens: weekTokens
        )
    }

    private func sidebar(open: Int, width: CGFloat = 260) -> (SidebarView, NSWindow) {
        _ = NSApplication.shared
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: width, height: 480))
        let window = NSWindow(contentRect: sidebar.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        sidebar.isExpanded = true
        sidebar.update(profiles: [space("Nirux")], workspaces: rows(open: open))
        sidebar.layoutSubtreeIfNeeded()
        return (sidebar, window)
    }

    private func scroll(_ sidebar: SidebarView, visibleTop: CGFloat) {
        let clip = sidebar.contentScrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: visibleTop - clip.bounds.height))
        sidebar.contentScrollView.reflectScrolledClipView(clip)
    }

    func testTheWayBackShowsOnceTheOpenRowIsOutOfSight() throws {
        let (sidebar, window) = sidebar(open: 18)
        defer { window.close() }
        let button = sidebar.wayBackButton
        let row = try XCTUnwrap(sidebar.builtRows().first { $0.id == "w18" }?.frame)
        let height = sidebar.contentScrollView.contentView.bounds.height
        let line = SidebarExpandedMetrics.compactRowHeight
        XCTAssertTrue(button.isHidden, "the open row is brought into view")

        scroll(sidebar, visibleTop: row.minY + line)
        XCTAssertTrue(button.isHidden, "a line of it shows")
        XCTAssertFalse(sidebar.header.edge.isHidden)
        scroll(sidebar, visibleTop: row.minY + line - 1)
        XCTAssertFalse(button.isHidden)
        XCTAssertEqual(button.title, "↑  Task 18")
        let under = sidebar.convert(button.bounds, from: button)
        XCTAssertEqual(under.maxY, sidebar.header.frame.minY - Theme.Space.sm, "where the row went")
        XCTAssertNil(sidebar.hitArea(at: sidebar.contentDocumentView.convert(NSPoint(x: under.midX, y: under.midY), from: sidebar)), "the row under it")

        sidebar.approvalButtonViews = ["allow": SidebarBadgeView(text: "Allow", textColor: .white, fillColor: .clear, font: .systemFont(ofSize: 11))]
        sidebar.refreshApprovalArming(now: 0)
        sidebar.followScroll()
        XCTAssertTrue(sidebar.isApprovalButtonArmed("allow"), "nothing moved")
        sidebar.workspaceDrag = SidebarWorkspaceDrag(workspaceID: "w20", title: "", rowFrame: .zero, groupRowFrames: [], position: 0, startPoint: .zero)
        sidebar.followScroll()
        XCTAssertTrue(button.isHidden, "a row dragged there sees where it lands")
        XCTAssertFalse(sidebar.isApprovalButtonArmed("allow"), "a click meant for the way back would press it")
        sidebar.finishWorkspaceDrag()
        XCTAssertFalse(button.isHidden)

        XCTAssertTrue(button.canBecomeKeyView)
        button.keyDown(with: try BoardStagesClicks.key("\r", 36))
        XCTAssertTrue(sidebar.visibleList.contains(row))
        XCTAssertTrue(button.isHidden)
        var renamed = 0
        sidebar.onWorkspaceAction = { _, _ in renamed += 1 }
        sidebar.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: sidebar.contentDocumentView.convert(NSPoint(x: row.midX, y: row.midY), to: nil), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 2, pressure: 1
        )))
        XCTAssertEqual(renamed, 0, "the double-click's second press lands on the row")

        scroll(sidebar, visibleTop: row.maxY - line + 1 + height)
        XCTAssertEqual(button.title, "↓  Task 18")
        XCTAssertEqual(sidebar.convert(button.bounds, from: button).minY, Theme.Space.sm)
        scroll(sidebar, visibleTop: sidebar.contentDocumentView.frame.height)
        XCTAssertTrue(sidebar.header.edge.isHidden)
    }

    /// The list of requests covers the rows and moves none; what it covers is out of sight.
    func testTheRequestsCoverTheListWithoutMovingIt() throws {
        let (sidebar, window) = sidebar(open: 0)
        defer { window.close() }
        let header = sidebar.header
        let row = try XCTUnwrap(sidebar.builtRows().first { $0.id == "w0" }?.frame)
        let place = sidebar.contentDocumentView.convert(row, to: sidebar)
        let approval = try XCTUnwrap(RequestCardViewTests.approval("npm test"))
        let requests = ["a", "b"].map { RequestCardViewTests.request(.permission(approval), task: $0) }
        XCTAssertTrue(header.requestButton.isHidden)

        header.show([requests[0]])
        XCTAssertEqual(header.requestButton.accessibilityLabel(), "1 request needs you")
        header.show(requests)
        XCTAssertEqual(header.requestButton.accessibilityLabel(), "2 requests need you")
        XCTAssertTrue(sidebar.wayBackButton.isHidden)
        XCTAssertTrue(header.requestButton.accessibilityPerformPress())
        XCTAssertFalse(header.list.isHidden)
        XCTAssertEqual(header.requestButton.cell?.isAccessibilityExpanded(), true)
        let covered = sidebar.convert(header.list.bounds, from: header.list)
        XCTAssertTrue(covered.contains(place), "\(covered) over \(place)")
        XCTAssertEqual(sidebar.convert(sidebar.wayBackButton.bounds, from: sidebar.wayBackButton).maxY, covered.minY - Theme.Space.sm)

        XCTAssertTrue(sidebar.wayBackButton.accessibilityPerformPress())
        XCTAssertTrue(header.list.isHidden)
        XCTAssertTrue(sidebar.wayBackButton.isHidden)

        XCTAssertTrue(header.requestButton.accessibilityPerformPress())
        sidebar.update(profiles: [space("Nirux", isActive: false), space("Other")], workspaces: rows(open: 0))
        XCTAssertTrue(header.list.isHidden, "another space's rows")
        XCTAssertTrue(header.requestButton.accessibilityPerformPress())
        header.show([])
        XCTAssertTrue(header.list.isHidden)
        XCTAssertTrue(header.requestButton.isHidden)
        XCTAssertEqual(sidebar.contentDocumentView.convert(row, to: sidebar), place)
    }

    func testReturnListsTheRequestsAndEscapeComesBack() throws {
        let (sidebar, window) = sidebar(open: 0)
        defer { window.close() }
        let header = sidebar.header
        header.show([RequestCardViewTests.request(.dialog(question: "Which one?", more: 0), task: "a")])
        XCTAssertTrue(header.requestButton.canBecomeKeyView)
        XCTAssertTrue(window.makeFirstResponder(header.requestButton))
        for _ in 0..<2 {
            header.requestButton.keyDown(with: try BoardStagesClicks.key("\r", 36))
            XCTAssertFalse(header.list.isHidden)
            let first = try XCTUnwrap(header.list.documentView?.subviews.first)
            XCTAssertIdentical(window.firstResponder, first)
            first.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            XCTAssertTrue(header.list.isHidden)
            XCTAssertIdentical(window.firstResponder, header.requestButton)
        }
    }

    func testTheSpaceSaysWhatItSpentAndLeavesTheRequestsTheirRoom() throws {
        XCTAssertTrue(SidebarHeader().spaceButton.isHidden, "no space yet")
        for width: CGFloat in [240, 260, 360] {
            let (sidebar, window) = sidebar(open: 0, width: width)
            defer { window.close() }
            let header = sidebar.header
            for name in ["Nirux", "A space whose name is longer than the sidebar is wide"] {
                sidebar.update(
                    profiles: [space(name, weekTokens: 137_000_000), space("client", isActive: false, attention: .waiting)], workspaces: rows(open: 0)
                )
                header.show([])
                let alone = header.spaceButton.frame
                header.show((0..<12).map { RequestCardViewTests.request(.dialog(question: "Which one?", more: 0), task: "\($0)") })
                XCTAssertLessThanOrEqual(alone.maxX, width - SidebarExpandedMetrics.workspaceInsetX)
                XCTAssertLessThan(header.spaceButton.frame.maxX, header.requestButton.frame.minX, "\(name) at \(width)")
                XCTAssertGreaterThan(header.spaceButton.frame.width, 80)
                XCTAssertEqual(header.spaceButton.toolTip, "\(name)\nAn agent waits for you in client\nSpent over the last 7 days: 137M tokens, \(UsageText.unitNote)")
            }
        }
    }
}
