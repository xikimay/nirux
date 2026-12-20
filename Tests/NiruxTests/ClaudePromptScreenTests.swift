import GhosttyTerminal
import XCTest
@testable import Nirux

/// Screens of Claude Code 2.1.353, recorded at the end of a turn: "prompt",
/// an ordinary prompt; "offer", a menu that takes its keys, the offer to
/// teach auto mode or a question; "none", neither.
struct RecordedClaudeScreen {
    enum Kind: String { case prompt, offer, none }
    let kind: Kind
    let name: String
    let text: String

    static func all() throws -> [RecordedClaudeScreen] {
        let file = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/claude-prompt-screens.txt")
        return try String(contentsOf: file, encoding: .utf8).dropFirst("== ".count).components(separatedBy: "\n== ").map { section in
            let title = section.prefix { $0 != "\n" }
            let kind = try XCTUnwrap(Kind(rawValue: String(title.prefix { $0 != ":" })))
            return RecordedClaudeScreen(
                kind: kind, name: String(title.dropFirst(kind.rawValue.count + 2)), text: String(section.dropFirst(title.count + 1))
            )
        }
    }

    static func named(_ name: String) throws -> RecordedClaudeScreen {
        try XCTUnwrap(all().first { $0.name == name })
    }

    /// In place of what `pty`'s terminal shows; returns once Nirux reads it there.
    @MainActor func show(on pty: PtySession, file: StaticString = #filePath, line: UInt = #line) {
        pty.terminalSession.receive("\u{1B}[2J\u{1B}[H" + text.replacingOccurrences(of: "\n", with: "\r\n"))
        waitUntil("“\(name)” on its screen", file: file, line: line) {
            TerminalScreenText.activeScreen(pty.terminalSession).flatMap(ClaudePromptScreen.init)?.showsOffer == (kind == .offer)
        }
    }
}

final class ClaudePromptScreenTests: XCTestCase {
    func testOnlyAnOfferBesideThePromptHoldsIt() throws {
        for screen in try RecordedClaudeScreen.all() {
            let shown = ClaudePromptScreen(screen.text)
            switch screen.kind {
            case .prompt: XCTAssertEqual(shown?.showsOffer, false, screen.name)
            case .offer: XCTAssertEqual(shown?.showsOffer, true, screen.name)
            case .none: XCTAssertNil(shown, screen.name)
            }
        }
    }
}
