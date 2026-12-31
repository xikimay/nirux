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

    /// Typing into a running turn asks more: the box alone on screen, and empty.
    func testTheBoxIsEmptyOnlyWithNothingElseOnScreen() throws {
        let others: Set = ["draft", "slash menu", "shortcuts turn", "status line unindented"]
        for screen in try RecordedClaudeScreen.all() {
            let isAlone = screen.kind == .prompt && !others.contains(screen.name)
            XCTAssertEqual(ClaudePromptBox(screen.text)?.isEmpty ?? false, isAlone, screen.name)
        }
        XCTAssertEqual(ClaudePromptBox(box("❯ Press up to edit queued messages"))?.isEmpty, false)
        XCTAssertEqual(ClaudePromptBox(box("❯ ", "  "))?.isEmpty, false, "a draft of one line break")
    }

    private func box(_ rows: String...) -> String {
        let rule = String(repeating: "─", count: 30)
        return (["● Reading", "", rule] + rows + ["─────── invoices ───", "  ⏸ manual mode on"]).joined(separator: "\n")
    }

    /// The forms Claude Code 2.1.353 gives a text pasted in its box.
    func testTheBoxHoldsATextAsClaudeShowsIt() throws {
        let long = "the river runs past the old mill and over the stones"
        let held: [(text: String, rows: [String])] = [
            ("MSG vérifié, ça marche — « oui »", ["❯ MSG vérifié, ça marche —", "  « oui »"]),
            ("cafe\u{301} noir", ["❯ café noir"]), ("one\u{200B}two", ["❯ onetwo"]),
            ("one\ttwo", ["❯ one    two"]), ("one\n\nthree", ["❯ one", "", "  three"]),
            (long, ["❯ the river runs past the old", "  mill and over the stones"]), (long, ["  the old mill and over", "  the stones"]),
            (long + "\n\n/tmp/a/1.png\n/tmp/a/2.jpg", ["  the old mill and over", "  the stones"]),
            ("Look\n\n/tmp/a/1.png\n/tmp/a/2.jpg", ["  [Image #2] Look"]),
            ("a\nb\nc\nd\ne", ["❯ [Pasted text #1 +4 lines]"]), (long, ["❯ [Pasted text #12]"]), (long, ["❯ [Pasted text #2 +1 line]"]),
            ("── ❯ ──", ["❯ ── ❯ ──"]), ("───────────", ["❯ ───────────"]),
            ("Look\n\n/tmp/a/1.png\n/tmp/a/2.jpg", ["❯ [Image #1] [Image #2] Look"]), ("/tmp/a/1.png", ["❯ [Image #3]"]),
            (long + "\n\n/tmp/a/1.png", ["❯ [Image #1] [Pasted text #2 +1 line]"])
        ]
        for (text, rows) in held {
            let shown = ClaudePromptBox(box(rows.joined(separator: "\n")))
            XCTAssertEqual(shown?.holds(text), true, "\(text.debugDescription) as \(rows)")
            XCTAssertEqual(shown?.isEmpty, false, text)
        }
        let others: [(text: String, rows: [String])] = [
            (long, ["❯"]), (long, [""]), (long, ["❯ the river runs past the old mill"]), (long, ["❯ " + long + " again"]), (long, ["❯ x" + long]),
            (long, ["  over the old mill"]), (long, ["❯ [Pasted text #1] again"]), (long, ["❯ Press up to edit queued messages"]),
            ("Look\n\n/tmp/a/1.png", ["❯ Look"]), ("Look\n\n/tmp/a/1.png", ["❯ [Image #1] Look again"]),
            ("Look\n/tmp/a/1.png\n/tmp/a/2.png", ["❯ [Image #1] Look"]), ("Look", ["  [Image #2] Look"]), ("Look\n/tmp/a/1.png", ["  [Image #1]"])
        ]
        for (text, rows) in others {
            XCTAssertEqual(ClaudePromptBox(box(rows.joined(separator: "\n")))?.holds(text), false, "\(text.debugDescription) as \(rows)")
        }
        // As Claude Code 2.1.358 wraps in a box 30 wide: at 26, inside a longer word only.
        for (rows, text) in [
            (["❯ one", "", "  three  "], "one\n\nthree"), (["❯ the river runs past", "  the old mill"], "the river runs past\nthe old mill"),
            (["❯ the river runs past the", "  mill"], "the river runs past the mill"),
            (["❯ see example.com/part1/part2", "  /part3/part4"], "see example.com/part1/part2/part3/part4"),
            (["❯ 川の流れと古い水車と石の橋", "  と月"], "川の流れと古い水車と石の橋と月"), (["❯ 川の流れ", "  古い水車"], "川の流れ\n古い水車")
        ] {
            XCTAssertEqual(ClaudePromptBox(box(rows.joined(separator: "\n")))?.text, text)
        }
        XCTAssertNil(try XCTUnwrap(ClaudePromptBox(box("❯ [Pasted text #1 +11 lines] and more"))).text, "a mark, not the paste")
        XCTAssertNil(try XCTUnwrap(ClaudePromptBox(box("  the old mill"))).text, "its first row out of sight")
        XCTAssertNil(try XCTUnwrap(ClaudePromptBox(box("❯\u{A0}Press up to edit queued messages"))).text, "Claude's words")
        XCTAssertNil(ClaudePromptBox(box("❯ " + long, String(repeating: "─", count: 30), " ❯ 1. Yes")), "a menu under it")
        XCTAssertNil(ClaudePromptBox("❯ " + long), "no box")
    }
}
