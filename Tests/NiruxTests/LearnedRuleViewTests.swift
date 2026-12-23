import AppKit
import XCTest
@testable import Nirux

/// What the user sees of learned rules outside the sheet: the Lead row's
/// line of what waits and where its click goes, and the brief's size
/// in Space Settings › Brief and in the sheet.
@MainActor
final class LearnedRuleViewTests: XCTestCase {
    private func info(index: Int, isLead: Bool, review: LeadReview, note: String? = nil) -> WorkspaceInfo {
        var info = WorkspaceInfo(
            id: "workspace-\(index)", index: index, title: isLead ? "Lead" : "task \(index)",
            profileID: "space", isInactive: false, columnCount: 0, focusedColumn: 0, gitBranch: nil, notification: nil,
            isActive: false, columns: [], prInfo: nil, diffStats: nil, purpose: nil, nextStep: nil, blocker: nil,
            phase: .active, lastSummary: nil, lastActivityAt: nil
        )
        info.isLead = isLead
        info.leadReview = review
        info.dailyPassNote = note
        return info
    }

    /// The Lead's row says what waits on one line, quietly, the daily pass in
    /// its tooltip then; a click takes the one thing its space offers. A
    /// task's row never says it.
    func testTheLeadRowOffersWhatWaitsOnOneLine() throws {
        _ = NSApplication.shared
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 260, height: 660))
        let window = NSWindow(contentRect: sidebar.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        defer { window.close() }
        sidebar.isExpanded = true
        var taken: [String] = []
        sidebar.leadReviewMenu = { space in
            let menu = NSMenu()
            menu.addClosureItem(title: "Review") { taken.append(space) }
            return menu
        }

        let rules = LeadReview(rules: 2)
        let note = "Daily pass · 6 PRs, 2 rules proposed"
        XCTAssertEqual(info(index: 0, isLead: true, review: rules, note: note).cardActions, [.leadReview(rules)])
        XCTAssertEqual(info(index: 0, isLead: true, review: LeadReview(), note: note).cardActions, [.dailyPass(note)])
        XCTAssertEqual(info(index: 1, isLead: false, review: rules).cardActions, [])
        XCTAssertTrue(SidebarCardAction.leadReview(rules).isQuiet, "no agent waits on it: no separator, no amber")

        sidebar.update(profiles: [], workspaces: [info(index: 0, isLead: true, review: rules, note: note), info(index: 1, isLead: false, review: LeadReview())])
        sidebar.layoutSubtreeIfNeeded()
        let url = SidebarView.leadReviewActionURL(spaceID: "space")
        let area = try XCTUnwrap(sidebar.hitAreas.first { area in
            if case .link(let target, _) = area.region { return target == url }
            return false
        })
        guard case .link(_, let label) = area.region else { return XCTFail("not a link") }
        XCTAssertEqual(label.stringValue, "2 rules proposed · Review")
        XCTAssertEqual(label.toolTip?.components(separatedBy: "\n").last, note)
        sidebar.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: sidebar.contentDocumentView.convert(NSPoint(x: area.frame.midX, y: area.frame.midY), to: nil),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        )))
        XCTAssertEqual(taken, ["space"])
    }

    /// A broken proof comes before any proposal; rules and bricks together
    /// are proposals.
    func testTheLineNamesTheMostUrgentKind() {
        XCTAssertNil(LeadReview().title)
        XCTAssertEqual(LeadReview(rules: 1).title, "Rule proposed")
        XCTAssertEqual(LeadReview(bricks: 3).title, "3 bricks proposed")
        XCTAssertEqual(LeadReview(bricks: 3, rules: 1).title, "4 proposals")
        let all = LeadReview(brokenProofs: 1, bricks: 3, rules: 2)
        XCTAssertEqual(all.title, "A proof broke")
        XCTAssertEqual(all.kinds.map(all.menuTitle(of:)), ["Review Broken Proof…", "Review 3 Bricks…", "Review 2 Rules…"])
    }

    /// Space Settings › Brief shows what sessions get of the brief as it
    /// is typed; the other files show no size.
    func testTheBriefEditorShowsItsSize() throws {
        let state = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-brief-size-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: state) }
        let max = SpaceBrief.maxCharacters.formatted()
        let brief = SpaceFileEditorPane(source: try XCTUnwrap(.brief(spaceID: "space", spaceName: "Nirux", stateDirectory: state)))
        XCTAssertEqual(brief.sizeLabel.stringValue, "0 of \(max)", "the template is a comment")
        brief.textView.string += "Ship v2 first.\n"
        brief.textDidChange(Notification(name: NSText.didChangeNotification))
        XCTAssertEqual(brief.sizeLabel.stringValue, "14 of \(max)")
        let templates = SpaceFileEditorPane(source: try XCTUnwrap(.taskTemplates(spaceID: "space", spaceName: "Nirux", stateDirectory: state)))
        XCTAssertEqual(templates.sizeLabel.stringValue, "")
    }

    /// Grey; "long" past half of what sessions get; red past all of it.
    /// Never amber: that means an agent waits for the user.
    func testTheSizeLineWarnsBeforeTheLimit() {
        let max = SpaceBrief.maxCharacters
        let small = LearnedRuleSheet.sizeText(before: 1_240, after: 1_330, max: max)
        XCTAssertEqual(small.text, "Brief: \(1_240.formatted()) → \(1_330.formatted()) of \(max.formatted()) characters")
        XCTAssertEqual(small.color, Theme.Color.textTertiary)
        let long = LearnedRuleSheet.sizeText(before: 8_000, after: 8_100, max: max)
        XCTAssertTrue(long.text.hasSuffix(" · long"), long.text)
        XCTAssertEqual(long.color, Theme.Color.textSecondary)
        XCTAssertEqual(LearnedRuleSheet.sizeText(before: 15_990, after: 16_090, max: max).color, Theme.Color.error)
    }
}
