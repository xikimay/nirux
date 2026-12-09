import Foundation
import GhosttyKit
import GhosttyTerminal

/// A terminal's whole screen as plain text: the scrollback, then the rows
/// on screen. Soft-wrapped rows come back joined, one line per hard line
/// break, as Ghostty's own search sees them.
///
/// libghostty has the call (`ghostty_surface_read_text`), but
/// libghostty-spm only wraps it for the visible rows
/// (`InMemoryTerminalSession.readViewportText`) and keeps the surface
/// private. This reaches the surface by reflection, on the exact version
/// Package.swift pins: the session's `surfaceAccess` holds the surface and
/// the lock under which it is replaced or freed. The read holds that lock,
/// so the surface can't be freed under it; the terminal's output waits
/// meanwhile.
///
/// Call it off the main thread: Ghostty locks the terminal for the read.
/// A libghostty-spm whose layout differs makes `wholeScreen` return nil
/// (`TerminalScreenTextTests` then fails) and `read` falls back to the
/// visible rows.
enum TerminalScreenText {
    static func read(_ session: InMemoryTerminalSession) -> String? {
        wholeScreen(session) ?? session.readViewportText()
    }

    /// Nil when there is no surface yet, or when reflection finds no
    /// surface access shaped as expected.
    static func wholeScreen(_ session: InMemoryTerminalSession) -> String? {
        withSurface(session) { surface -> String? in
            readScreen(surface, tag: GHOSTTY_POINT_SCREEN)
        } ?? nil
    }

    /// `body` on the session's surface, under the lock that guards every
    /// change of it, so it can't be freed meanwhile. Nil when there is no
    /// surface yet, or when reflection finds no surface access shaped as
    /// expected.
    static func withSurface<Result>(
        _ session: InMemoryTerminalSession, _ body: (ghostty_surface_t) -> Result
    ) -> Result? {
        guard let access = property("surfaceAccess", of: session),
              let lock = property("condition", of: access) as? NSCondition
        else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let surface = property("surface", of: access) as? ghostty_surface_t else { return nil }
        return body(surface)
    }

    /// The session's surface, read under its lock. Main thread only, where
    /// surfaces are replaced and freed: off it, use `withSurface`.
    @MainActor
    static func currentSurface(_ session: InMemoryTerminalSession) -> ghostty_surface_t? {
        withSurface(session) { $0 }
    }

    static let claudePromptPrefix = "❯\u{A0}"
    static let claudePromptBytes = Data(claudePromptPrefix.utf8)

    static func hasEmptyClaudePrompt(_ session: InMemoryTerminalSession) -> Bool? {
        guard let rows = withSurface(session, { readScreen($0, tag: GHOSTTY_POINT_ACTIVE) }) ?? nil else { return nil }
        var lines = rows.components(separatedBy: "\n")
        while lines.last == "" { lines.removeLast() }
        if let footer = lines.last?.trimmingCharacters(in: .whitespaces), footer == "? for shortcuts" || footer.hasPrefix("⏵⏵ ") { lines.removeLast() }
        let box = lines.suffix(3)
        guard box.count == 3, let border = box.first, border.count >= 8, border.allSatisfy({ $0 == "─" }) else { return false }
        return box.dropFirst().first == claudePromptPrefix + " " && box.last == border
    }

    private static func readScreen(_ surface: ghostty_surface_t, tag: ghostty_point_tag_e) -> String? {
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(tag: tag, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: tag, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
            rectangle: false
        )
        var text = ghostty_text_s()
        guard ghostty_surface_read_text(surface, selection, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        guard let bytes = text.text, text.text_len > 0 else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: bytes, count: Int(text.text_len)), as: UTF8.self)
    }

    private static func property(_ name: String, of subject: Any) -> Any? {
        Mirror(reflecting: subject).children.first { $0.label == name }?.value
    }
}
