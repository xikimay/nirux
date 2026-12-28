import AppKit
import XCTest
@testable import Nirux

/// An agent's view as its transcript grows.
@MainActor
final class SessionAgentViewTests: XCTestCase {
    private typealias Entry = SessionAgentTranscript.Entry
    private let start = Date(timeIntervalSince1970: 1_000)

    private func view(_ entries: [Entry], at seconds: TimeInterval = 0) -> SessionAgentView {
        let view = SessionAgentView(SidebarAgent(name: "Read the parser", state: .working, id: "a1"))
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        view.layoutSubtreeIfNeeded()
        view.show(entries, now: start + seconds)
        return view
    }

    private func call(_ command: String, isRunning: Bool = false) -> Entry {
        .called(.init(id: command, tool: "Bash", target: command, startedAt: start, isRunning: isRunning))
    }

    func testWhatChangesLeavesTheRestAndItsSelection() throws {
        let entries: [Entry] = [.asked("Run both."), call("swift test", isRunning: true), call("swift build"), .wrote("The build is done.")]
        let view = view(entries, at: 12), text = view.text
        XCTAssertTrue(text.string.contains("swift test running\u{A0}·\u{A0}12s"), text.string)
        let selected = (text.string as NSString).range(of: "build is done")
        text.setSelectedRange(selected)
        view.show(entries, now: start + 100)
        XCTAssertTrue(text.string.contains("1m"), text.string)
        XCTAssertEqual((text.string as NSString).substring(with: text.selectedRange()), "build is done")

        let grown: [Entry] = [.asked("Run both."), call("swift test"), call("swift build"), .wrote("Both are done."), call("ls")]
        view.show(grown, now: start + 101)
        XCTAssertEqual(text.string, self.view(grown).text.string)
        view.show(Array(grown.prefix(1)), now: start + 102)
        XCTAssertEqual(text.string, self.view(Array(grown.prefix(1))).text.string)
    }

    func testItsCardAndItsCallsTakeTheWholeWidth() throws {
        let text = view([.asked("Compare the two parsers in the import folder."), call("swift test --filter ParserTests")]).text
        let manager = try XCTUnwrap(text.layoutManager), container = try XCTUnwrap(text.textContainer)
        manager.ensureLayout(for: container)
        var widths: [CGFloat] = []
        manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { _, used, _, _, _ in widths.append(used.width) }
        XCTAssertEqual(widths.count, 3, "its title, what it was asked, the call")
        XCTAssertGreaterThan(try XCTUnwrap(widths.last), 200)
    }

    func testItFollowsTheEndUnlessTheUserScrolledUp() throws {
        var entries = (0..<60).map { Entry.wrote("Step \($0)") }
        let view = view(entries), clip = try XCTUnwrap(view.text.enclosingScrollView?.contentView)
        @MainActor func isAtEnd() -> Bool { clip.bounds.maxY >= view.text.frame.maxY - 1 }
        XCTAssertTrue(isAtEnd())
        entries += [.wrote("Step 60"), .wrote("Step 61")]
        view.show(entries)
        XCTAssertTrue(isAtEnd())
        view.text.scrollToBeginningOfDocument(nil)
        let top = clip.bounds.origin
        view.show(entries + [.wrote("Step 62")])
        XCTAssertEqual(clip.bounds.origin, top)
    }

    func testALinkKeepsItsAddress() {
        let text = view([.wrote("See [the **whole** spec](https://example.com/spec) and <https://example.com>.")]).text.string
        XCTAssertEqual(text, "See the whole spec (https://example.com/spec) and https://example.com.\n")
    }
}
