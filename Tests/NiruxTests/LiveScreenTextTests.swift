import NiruxCore
import XCTest
@testable import Nirux

final class LiveScreenTextTests: XCTestCase {
    private func codex(_ body: String, prompt: String = "") -> String {
        body + "\n› " + prompt + "\nesc to interrupt"
    }

    private func frame(_ body: String, agent: NiruxCloud.Agent, after prior: LiveScreenText? = nil) -> LiveScreenText? {
        let screen = switch agent {
        case .claude: body + "\n────\n❯\n────"
        case .codex: codex(body)
        case .agy: body + "\n⢿  Generating...\n────\n>\n────\nesc to cancel"
        }
        return LiveScreenText(screen, agent: agent, after: prior)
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

    func testAmbiguousRedrawClearsAndRestartsPrivatelyForEveryAgent() throws {
        for agent in [NiruxCloud.Agent.claude, .codex, .agy] {
            for (before, after) in [
                ("I was already here\nI", "I was already here\nA new beginning"),
                ("Status\nEarlier private result\nStatus", "Status\nEarlier private result\nA new beginning")
            ] {
                let baseline = try XCTUnwrap(frame(before, agent: agent))
                XCTAssertEqual(baseline.text, "")
                let redraw = frame(after, agent: agent, after: baseline)
                XCTAssertNil(redraw, "\(agent): \(before)")
                let resumed = try XCTUnwrap(frame(after + " still private", agent: agent, after: redraw))
                XCTAssertEqual(resumed.text, "")
                let next = frame(after + " still private then fresh words", agent: agent, after: resumed)
                XCTAssertEqual(next?.text, "then fresh")
            }
        }
    }

    func testFullContinuationWithRepeatedRowsKeepsThePrivateBoundary() throws {
        let before = "Status\nEarlier private result\nStatus"
        for agent in [NiruxCloud.Agent.claude, .codex, .agy] {
            let baseline = try XCTUnwrap(frame(before, agent: agent))
            let next = frame(before + "\nA new beginning", agent: agent, after: baseline)
            XCTAssertEqual(next?.text, "A new")
        }
    }

    func testAmbiguousScrollWithRepeatedPrefixesOrRowsClears() throws {
        for (before, after) in [
            ("Earlier\nAlready here\nAlready", "Already here\nA new beginning"),
            ("Earlier\nAlready\nAlready here", "Already here now grows"),
            ("Earlier\nSame row\nPrivate words\nSame row", "Same row\nPrivate words\nNew writing"),
            ("Repeat\nRepeat\nRepeat", "Repeat\nRepeat\nNew writing"),
            ("Earlier\nAnchor", "Anchor\nAnchor\nNew writing"),
            ("Earlier\nPrivate words\nAnchor", "Anchor\nPrivate words\nNew writing"),
            ("Earlier\nPrivate words\nAnchor", "Anchor\nPrivate words extended\nNew writing"),
            ("I was already here\nI", "I was already there\nNew writing"),
            ("Before\nLine one\nLine two\nLine", "Line one\nLine two\nNew writing")
        ] {
            let baseline = try XCTUnwrap(LiveScreenText(codex(before), agent: .codex, after: nil))
            XCTAssertNil(LiveScreenText(codex(after), agent: .codex, after: baseline), before)
        }
    }

    func testVerifiedScrollKeepsTheRemainingPrivateRowsHidden() throws {
        let retained = "Private words\nRepeated\nLast part"
        for agent in [NiruxCloud.Agent.claude, .codex, .agy] {
            let baseline = try XCTUnwrap(frame("First\nRepeated\n" + retained, agent: agent))
            let scrolled = frame(retained + " with new words", agent: agent, after: baseline)
            XCTAssertEqual(scrolled?.text, "with new")
        }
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
