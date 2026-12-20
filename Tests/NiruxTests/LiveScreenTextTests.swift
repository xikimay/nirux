import NiruxCore
import XCTest
@testable import Nirux

final class LiveScreenTextTests: XCTestCase {
    private func codex(_ body: String, prompt: String = "") -> String {
        body + "\n› " + prompt + "\nesc to interrupt"
    }

    func testJoiningMidWordAndScrollingNeverRevealsTheBaseline() throws {
        let start = try XCTUnwrap(LiveScreenText(codex("› Earlier prompt\n\nEarlier ans"), agent: .codex, after: nil))
        XCTAssertEqual(start.text, "")
        let next = try XCTUnwrap(LiveScreenText(codex("Earlier answer with new text"), agent: .codex, after: start))
        XCTAssertEqual(next.text, "with new")
        let more = try XCTUnwrap(LiveScreenText(codex("Earlier answer with new text\nAnother line grows"), agent: .codex, after: next))
        XCTAssertEqual(more.text, "with new text\nAnother line")
        let scrolled = try XCTUnwrap(LiveScreenText(codex("Another line grows again"), agent: .codex, after: more))
        XCTAssertEqual(scrolled.text, "Another line grows")
        XCTAssertNil(LiveScreenText(codex("Other screen"), agent: .codex, after: scrolled))
        XCTAssertNil(LiveScreenText(codex("Another line grows again", prompt: "private"), agent: .codex, after: scrolled))
        XCTAssertNil(LiveScreenText("Another line grows again\nsh %", agent: .codex, after: scrolled))
    }

    func testCredentialInProgressAndSplitAcrossRows() throws {
        let baseline = try XCTUnwrap(LiveScreenText(codex("Initial"), agent: .codex, after: nil))
        let prefix = try XCTUnwrap(LiveScreenText(codex("Initial text sk-"), agent: .codex, after: baseline))
        XCTAssertEqual(prefix.text, "text")
        for words in ["sk-\nproj-abc", "sk-ant-123", "ghp_abc", "API_KEY = s", "pass\nword: x", "-----BEGIN OPENSSH",
                      "Authorization: Bearer a", "https://user:12345678@host/path", "token=abc12345"] {
            XCTAssertNil(LiveScreenText(codex("Initial text " + words), agent: .codex, after: baseline))
        }
    }

    func testUnknownLayoutDraftOrDialogEndsThePreview() {
        for agent in [NiruxCloud.Agent.agy, .claude, .codex] {
            for screen in ["", "vim notes", "reply\n────\n❯ private\n────", "reply\n────\n> private\n────\nesc to cancel", "Approve?"] {
                XCTAssertNil(LiveScreenText(screen, agent: agent, after: nil))
            }
        }
    }
}
