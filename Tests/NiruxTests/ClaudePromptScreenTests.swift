import GhosttyTerminal
import XCTest
@testable import Nirux

/// Screens of Claude Code 2.1.353, recorded at the end of a turn: "prompt",
/// an ordinary prompt; "offer", with the offer to teach auto mode beside it;
/// "none", a screen that takes the place of the prompt box.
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

    /// In place of what `session`'s terminal shows.
    func draw(on session: InMemoryTerminalSession) {
        session.receive("\u{1B}[2J\u{1B}[H" + text.replacingOccurrences(of: "\n", with: "\r\n"))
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
