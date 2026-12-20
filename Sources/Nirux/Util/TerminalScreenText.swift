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
        withSurface(session) { read($0, from: GHOSTTY_POINT_SCREEN) } ?? nil
    }

    /// The rows the program draws on, wherever the user scrolled, as `read`
    /// falls back. Short enough to read on the main thread.
    static func activeScreen(_ session: InMemoryTerminalSession) -> String? {
        (withSurface(session) { read($0, from: GHOSTTY_POINT_ACTIVE) } ?? nil) ?? session.readViewportText()
    }

    struct ActiveSurface: Equatable, Sendable {
        private let address: UInt
        let columns, rows: Int

        fileprivate init?(_ surface: ghostty_surface_t) {
            let size = ghostty_surface_size(surface)
            address = UInt(bitPattern: surface)
            columns = Int(size.columns)
            rows = Int(size.rows)
            guard columns > 0, rows > 0, columns * rows <= 32_768 else { return nil }
        }
    }

    static func activeSurface(_ session: InMemoryTerminalSession) -> ActiveSurface? {
        withSurface(session, ActiveSurface.init) ?? nil
    }

    /// The viewport may be anywhere in history. A changed grid can reflow it into active rows.
    static func strictActiveScreen(_ session: InMemoryTerminalSession, on expected: ActiveSurface) -> String? {
        withSurface(session, idle: true) { surface -> String? in
            guard ActiveSurface(surface) == expected else { return nil }
            var lines: [String] = []
            for row in 0..<UInt32(expected.rows) {
                let selection = ghostty_selection_s(
                    top_left: ghostty_point_s(tag: GHOSTTY_POINT_ACTIVE, coord: GHOSTTY_POINT_COORD_EXACT, x: 0, y: row),
                    bottom_right: ghostty_point_s(tag: GHOSTTY_POINT_ACTIVE, coord: GHOSTTY_POINT_COORD_EXACT, x: UInt32(expected.columns - 1), y: row),
                    rectangle: false
                )
                guard let line = read(surface, selection: selection) else { return nil }
                lines.append(line)
            }
            return lines.joined(separator: "\n")
        } ?? nil
    }

    /// `body` on the session's surface, under the lock that guards every
    /// change of it, so it can't be freed meanwhile. Nil when there is no
    /// surface yet, or when reflection finds no surface access shaped as
    /// expected.
    static func withSurface<Result>(
        _ session: InMemoryTerminalSession, idle: Bool = false, _ body: (ghostty_surface_t) -> Result
    ) -> Result? {
        guard let access = property("surfaceAccess", of: session),
              let lock = property("condition", of: access) as? NSCondition
        else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if idle, property("activeOperations", of: access) as? Int != 0 { return nil }
        guard let surface = property("surface", of: access) as? ghostty_surface_t else { return nil }
        return body(surface)
    }

    /// The session's surface, read under its lock. Main thread only, where
    /// surfaces are replaced and freed: off it, use `withSurface`.
    @MainActor
    static func currentSurface(_ session: InMemoryTerminalSession) -> ghostty_surface_t? {
        withSurface(session) { $0 }
    }

    private static func read(_ surface: ghostty_surface_t, from area: ghostty_point_tag_e) -> String? {
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(tag: area, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: area, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
            rectangle: false
        )
        return read(surface, selection: selection)
    }

    private static func read(_ surface: ghostty_surface_t, selection: ghostty_selection_s) -> String? {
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
