import AppKit
import XCTest
@testable import Nirux

@MainActor
final class SearchPanelWindowTests: XCTestCase {
    /// Left behind, a closed panel's monitors would go on taking the keys
    /// typed elsewhere.
    func testClosingRemovesBothEventMonitors() throws {
        _ = NSApplication.shared
        let owner = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        owner.isReleasedWhenClosed = false
        let search = SearchPanelWindow(
            size: NSSize(width: 300, height: 200), icon: "magnifyingglass", placeholder: "", tableInsets: (top: 46, bottom: 0)
        )
        var keys = 0
        var clicksOutside = 0
        func send() throws {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: owner.windowNumber, context: nil,
                characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0
            )))
            NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: owner.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1
            )))
        }
        // Shown again while open: still one of each.
        for _ in 0..<2 {
            search.show(over: owner, onKey: { _ in keys += 1; return nil }, onClickOutside: { clicksOutside += 1 })
        }
        try send()
        XCTAssertEqual([keys, clicksOutside], [1, 1])
        search.close()
        try send()
        XCTAssertEqual([keys, clicksOutside], [1, 1])
        XCTAssertFalse(search.isVisible)
    }
}
