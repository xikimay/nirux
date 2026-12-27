import NiruxCore
import XCTest
@testable import Nirux

final class AgyMessageHookTests: XCTestCase {
    private let agy = ProcessInstance(pid: 42, startedAt: 1)
    private let payload = ["hookEventName": "PreInvocation", "conversationId": "c"]

    private func mailbox() throws -> MissionMailbox { AgyMessageHook.mailbox(stateDirectory: try temporaryFolder("nirux-agy-message")) }

    private func leave(_ texts: [String], in mailbox: MissionMailbox) throws {
        for (index, text) in texts.enumerated() {
            XCTAssertTrue(try mailbox.post(.init(id: "m\(index)", text: text, postedAt: Double(index)), to: AgyMessageHook.address("c", in: agy)))
        }
    }

    func testOneAnswerHoldsTheBricksThenTheMessages() throws {
        let mailbox = try mailbox()
        let bricks = Data(#"{"injectSteps":[{"systemMessage":{"systemMessage":"brick"}}]}"#.utf8)
        XCTAssertEqual(AgyMessageHook.output(payload: payload, from: agy, after: bricks, now: 1, mailbox: mailbox), bricks)
        XCTAssertNil(AgyMessageHook.output(payload: payload, from: agy, after: nil, now: 1, mailbox: mailbox))
        let texts = ["Two lines,\n\n\"quoted\" \\ é 👋", "then this"]
        try leave(texts, in: mailbox)
        XCTAssertEqual(AgyMessageHook.output(
            payload: ["hookEventName": "PostToolUse", "conversationId": "c"], from: agy, after: bricks, now: 1, mailbox: mailbox
        ), bricks, "only before a model call")
        let answer = try XCTUnwrap(AgyMessageHook.output(payload: payload, from: agy, after: bricks, now: 1, mailbox: mailbox))
        let steps = try XCTUnwrap(JSONSerialization.jsonObject(with: answer) as? [String: [[String: Any]]])["injectSteps"]
        XCTAssertEqual(steps?.count, 3)
        XCTAssertEqual(steps?.first?["systemMessage"] as? [String: String], ["systemMessage": "brick"])
        XCTAssertEqual(steps?.compactMap { $0["userMessage"] as? String }, texts)
    }

    func testAMessageIsItsHooksOrTakenBackNeverBoth() throws {
        let mailbox = try mailbox()
        let address = AgyMessageHook.address("c", in: agy)
        for (isTaken, isBack) in [(false, true), (true, false)] {
            try leave([isTaken ? "read" : "withdrawn"], in: mailbox)
            if isTaken { XCTAssertNotNil(AgyMessageHook.output(payload: payload, from: agy, after: nil, now: 1, mailbox: mailbox)) }
            XCTAssertEqual(AgyMessageHook.takeBack("m0", from: address, mailbox: mailbox), isBack)
            XCTAssertNil(AgyMessageHook.output(payload: payload, from: agy, after: nil, now: 1, mailbox: mailbox))
            XCTAssertTrue(mailbox.places().isEmpty, "its words are kept nowhere")
        }
    }
}
