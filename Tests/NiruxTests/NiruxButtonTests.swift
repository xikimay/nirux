import AppKit
import XCTest
@testable import Nirux

/// The glass interface's one button (docs/design/glass-interface.md).
@MainActor
final class NiruxButtonTests: XCTestCase {
    private func rgb(_ color: NSColor) -> [CGFloat] {
        guard let c = color.usingColorSpace(.sRGB) else { return [] }
        return [c.redComponent, c.greenComponent, c.blueComponent].map { ($0 * 100).rounded() / 100 }
    }

    /// No button is ever amber, in any state: amber is an agent waiting for
    /// the user. Hover and press show; a disabled title greys out.
    func testNoButtonIsAmberAndItsStatesShow() throws {
        let amber = rgb(Theme.Color.waiting)
        for kind in NiruxButton.Kind.allCases {
            var fills: [CGFloat] = []
            for (hovered, pressed) in [(false, false), (true, false), (true, true)] {
                let look = NiruxButton.look(kind, hovered: hovered, pressed: pressed, enabled: true)
                XCTAssertNotEqual(rgb(look.fill), amber, "\(kind)")
                XCTAssertNotEqual(rgb(look.text), amber, "\(kind)")
                fills.append(try XCTUnwrap(rgb(Theme.Color.tint(look.fill, look.fill.alphaComponent, over: Theme.Color.canvas)).first))
            }
            if kind == .primary {
                XCTAssertGreaterThan(fills[0], fills[1], "hover softens the primary")
                XCTAssertGreaterThan(fills[1], fills[2], "a press softens it more")
            } else {
                XCTAssertLessThan(fills[0], fills[1], "\(kind): hover shows")
                XCTAssertLessThan(fills[1], fills[2], "\(kind): a press shows")
            }
            XCTAssertEqual(NiruxButton.look(kind, hovered: true, pressed: true, enabled: false).text, Theme.Color.textDisabled)
        }
        XCTAssertEqual(NiruxButton.look(.danger, hovered: false, pressed: false, enabled: true).text, Theme.Color.error)
        XCTAssertEqual(
            NiruxButton.look(.primary, hovered: false, pressed: false, enabled: false),
            NiruxButton.look(.secondary, hovered: false, pressed: false, enabled: false),
            "a disabled primary greys out like the others, not as a light slab"
        )
    }

    /// The pointer drives the look: hover on entering, pressed while the
    /// cell highlights (AppKit highlights the cell, not the control, during
    /// a click), and no hover left behind on a hidden button.
    func testThePointerDrivesTheLook() throws {
        let button = NiruxButton(title: "Deny", kind: .secondary)
        func fill() -> CGColor? { button.layer?.backgroundColor }
        func look(hovered: Bool, pressed: Bool) -> CGColor {
            NiruxButton.look(.secondary, hovered: hovered, pressed: pressed, enabled: true).fill.cgColor
        }
        let entered = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, eventNumber: 0, trackingNumber: 0, userData: nil
        ))
        button.mouseEntered(with: entered)
        XCTAssertEqual(fill(), look(hovered: true, pressed: false))
        let cell = try XCTUnwrap(button.cell)
        cell.highlight(true, withFrame: button.bounds, in: button)
        XCTAssertEqual(fill(), look(hovered: true, pressed: true))
        cell.highlight(false, withFrame: button.bounds, in: button)
        XCTAssertEqual(fill(), look(hovered: true, pressed: false))
        button.isHidden = true
        button.isHidden = false
        XCTAssertEqual(fill(), look(hovered: false, pressed: false), "shown again, not hovered")
        XCTAssertTrue(button.refusesFirstResponder, "a click leaves the keyboard where it was")
        XCTAssertFalse(NiruxButton(title: "Start", kind: .primary, focusable: true).refusesFirstResponder)
    }

    /// A capsule of the size's height, as wide as its title, which keeps the
    /// button's font and colour when it changes.
    func testACapsuleAsWideAsItsTitle() {
        let start = NiruxButton(title: "Start", kind: .primary)
        let small = NiruxButton(title: "Start", kind: .primary, size: .small)
        XCTAssertEqual(start.frame.height, 24)
        XCTAssertEqual(small.frame.height, 20)
        XCTAssertEqual(start.layer?.cornerRadius, 12)
        let wider = NiruxButton(title: "Existing Branch…", kind: .quiet)
        XCTAssertGreaterThan(wider.intrinsicContentSize.width, start.intrinsicContentSize.width)
        start.title = "Allow"
        XCTAssertEqual(start.title, "Allow")
        let attributes = start.attributedTitle.attributes(at: 0, effectiveRange: nil)
        XCTAssertEqual(attributes[.foregroundColor] as? NSColor, Theme.Color.canvas)
        XCTAssertEqual(attributes[.font] as? NSFont, Theme.Font.button)
    }

    /// A click acts; the glass kind is macOS 26's own glass bezel there, and
    /// looks secondary where macOS has no glass.
    func testAClickActsAndGlassFallsBack() {
        final class Target: NSObject {
            var presses = 0
            @objc func press(_ sender: Any?) { presses += 1 }
        }
        let target = Target()
        let button = NiruxButton(title: "Allow", kind: .secondary, target: target, action: #selector(Target.press(_:)))
        button.performClick(nil)
        XCTAssertEqual(target.presses, 1)
        let glass = NiruxButton(title: "Board", kind: .glass)
        if #available(macOS 26, *) {
            XCTAssertEqual(glass.bezelStyle, .glass)
            XCTAssertEqual(NiruxButton(title: "Board", kind: .glass, size: .small).controlSize, .small)
        } else {
            XCTAssertFalse(glass.isBordered)
            XCTAssertEqual(glass.layer?.backgroundColor, button.layer?.backgroundColor)
        }
    }

    /// A menu's button acts on the press and leaves the release to the menu; the click that brings Nirux forward opens none.
    func testAMenuOpensOnThePress() throws {
        final class Target: NSObject {
            var presses = 0
            @objc func press(_ sender: Any?) { presses += 1 }
        }
        let target = Target()
        let button = NiruxButton(title: "Space", kind: .quiet, target: target, action: #selector(Target.press(_:)))
        XCTAssertTrue(button.acceptsFirstMouse(for: nil))
        button.opensMenu = true
        XCTAssertFalse(button.acceptsFirstMouse(for: nil))
        button.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )))
        XCTAssertEqual(target.presses, 1)
    }

    /// An accessibility press acts once and says so; disabled or without an
    /// action, it does nothing and says that.
    func testAnAccessibilityPressSaysWhetherItActed() {
        final class Target: NSObject {
            var presses = 0
            @objc func press(_ sender: Any?) { presses += 1 }
        }
        let target = Target()
        let button = NiruxButton(title: "Allow", kind: .primary, target: target, action: #selector(Target.press(_:)))
        XCTAssertTrue(button.accessibilityPerformPress())
        XCTAssertEqual(target.presses, 1)
        button.isEnabled = false
        XCTAssertFalse(button.accessibilityPerformPress())
        XCTAssertEqual(target.presses, 1)
        XCTAssertFalse(NiruxButton(title: "Later", kind: .quiet, target: target).accessibilityPerformPress())
    }

    /// A press the button refuses (`acceptsPress`, an answer not armed yet)
    /// never starts its tracking: the release waiting in the queue stays
    /// there, and nothing acts.
    func testARefusedPressNeverTracks() throws {
        final class Target: NSObject {
            var presses = 0
            @objc func press(_ sender: Any?) { presses += 1 }
        }
        let target = Target()
        let button = NiruxButton(title: "Allow", kind: .primary, target: target, action: #selector(Target.press(_:)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 40), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(button)
        var asked = 0
        button.acceptsPress = { _ in
            asked += 1
            return false
        }
        let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: false)
        button.mouseDown(with: try event(.leftMouseDown))
        let release = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true)
        XCTAssertEqual(asked, 1)
        XCTAssertNotNil(release, "nothing took the release")
        XCTAssertEqual(target.presses, 0)

        // An accepted press tells when it is over, whether it acted or not
        // (disabled, the button tracks nothing: a synthetic release can't
        // drive its tracking reliably here).
        var ended = 0
        button.acceptsPress = { _ in true }
        button.pressEnded = { ended += 1 }
        button.isEnabled = false
        button.mouseDown(with: try event(.leftMouseDown))
        XCTAssertEqual(ended, 1)
        XCTAssertEqual(target.presses, 0)
        window.close()
    }
}
