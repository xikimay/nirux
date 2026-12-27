import XCTest
@testable import Nirux

final class AgentNoteTurnTests: XCTestCase {
    func testOnlyTheDeliveredPromptExplainsItsOwnTurn() throws {
        let prompt = "[Nirux] Count the pears.\nThe orchard handover."
        let session = "orchard-session"
        let context = AgentNoteSource.Context.answer("Grove")
        let current = ProcessInstance(pid: 8, startedAt: 2)
        let fresh = ProcessInstance(pid: 9, startedAt: 5)
        func hook(_ name: String, prompt: String? = nil, source: String? = nil, nested: Bool = false, at time: TimeInterval = 10) throws -> AgentHookEvent {
            var fields: [String: Any] = ["hook_event_name": name, "session_id": session]
            fields["prompt"] = prompt
            fields["source"] = source
            if nested { fields["agent_id"] = "helper" }
            return try XCTUnwrap(AgentHookEvent(kind: .claude, payload: fields, env: [:], now: time))
        }
        let submit = try hook("UserPromptSubmit", prompt: prompt)
        // Typed without its marks of direction.
        let sent = AgentNoteTurn(prompt + "\u{200F}", context: context, at: 4, delivery: .typed(current, inputAt: 4))
        let opening = AgentNoteTurn(prompt, context: context, at: 4, delivery: .launch)
        let running = try XCTUnwrap(sent.after(submit, process: current, inputAt: 4))
        XCTAssertEqual(running.context(for: session, at: 11), context)
        XCTAssertNil(running.context(for: "neighbor", at: 11))
        XCTAssertNil(running.context(for: session, at: 9))
        let approved = try running.after(hook("PermissionRequest"), process: current, inputAt: 6)
        let compacted = try approved?.after(hook("SessionStart", source: "compact"), process: current, inputAt: 6)
        XCTAssertEqual(approved?.context(for: session, at: 11), context)
        XCTAssertEqual(compacted?.context(for: session, at: 11), context)
        XCTAssertNil(sent.after(submit, process: fresh, inputAt: 4))
        XCTAssertNil(sent.after(submit, process: current, inputAt: 6))
        XCTAssertNil(try sent.after(hook("UserPromptSubmit", prompt: prompt + " Another request."), process: current, inputAt: 4))
        XCTAssertNil(opening.after(submit, process: current, inputAt: 4)?.context(for: session, at: 11))
        XCTAssertEqual(opening.after(submit, process: fresh, inputAt: 4)?.context(for: session, at: 11), context)
        for name in ["UserPromptSubmit", "Stop", "StopFailure", "SessionEnd", "SessionStart"] {
            XCTAssertNil(try running.after(hook(name), process: current, inputAt: 4), name)
        }
        for earlier in [try hook("Stop", at: 9), try hook("Stop", nested: true)] {
            XCTAssertEqual(running.after(earlier, process: current, inputAt: 4)?.context(for: session, at: 11), context)
        }
    }
}
