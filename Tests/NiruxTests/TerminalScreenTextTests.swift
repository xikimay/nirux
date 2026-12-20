import AppKit
import GhosttyTerminal
import XCTest
@testable import Nirux

/// Search Everywhere reads Ghostty's text by reflection on the pinned
/// libghostty-spm (TerminalScreenText): a version that moves what it
/// reaches fails here, where the app would quietly search the visible
/// rows only.
@MainActor
final class TerminalScreenTextTests: XCTestCase {
    func testReadsTheWholeScrollbackOffTheMainThread() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let session = InMemoryTerminalSession(write: { _ in }, resize: { _ in })
        XCTAssertNil(TerminalScreenText.activeSurface(session))
        let terminal = TerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        terminal.controller = TerminalAppearance.makeController()
        terminal.configuration = TerminalSurfaceOptions(backend: .inMemory(session), workingDirectory: "/tmp")
        window.contentView?.addSubview(terminal)
        window.orderFront(nil)
        try await waitUntil("the terminal's text", timeout: 10) { session.readViewportText() != nil }

        // Wider than the terminal: each line wraps.
        let lines = (1...300).map { "row \($0) " + String(repeating: "x", count: 120) }
        session.receive(lines.joined(separator: "\r\n"))
        try await waitUntil("row 300", timeout: 10) { session.readViewportText()?.contains("row 300 ") == true }
        XCTAssertFalse(session.readViewportText()?.contains("row 1 ") ?? true)

        _ = terminal.performBindingAction("scroll_to_top")
        try await waitUntil("the top scrolled into view", timeout: 10) { session.readViewportText()?.contains("row 1 ") == true }
        let surface = try XCTUnwrap(TerminalScreenText.activeSurface(session))
        let drawnOn = try XCTUnwrap(TerminalScreenText.activeScreen(session))
        XCTAssertTrue(drawnOn.contains("row 300 ") && !drawnOn.contains("row 1 "), drawnOn)

        let strict = try XCTUnwrap(TerminalScreenText.strictActiveScreen(session, on: surface))
        XCTAssertTrue(strict.contains("row 300 ") && !strict.contains("row 1 "))
        let other = InMemoryTerminalSession(write: { _ in }, resize: { _ in })
        XCTAssertNil(TerminalScreenText.strictActiveScreen(other, on: surface))

        let read = await Self.readOffMain(session)
        let text = try XCTUnwrap(read)
        XCTAssertEqual(text.split(separator: "\n").map(String.init), lines)
    }

    private nonisolated static func readOffMain(_ session: InMemoryTerminalSession) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: TerminalScreenText.wholeScreen(session))
            }
        }
    }
}
