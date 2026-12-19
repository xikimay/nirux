import AppKit
import XCTest
@testable import Nirux

/// When a task may go on with the other agent at a plan limit, and what its
/// row says of it.
@MainActor
final class QuotaHandoffTests: XCTestCase {
    /// 2026-10-03 14:00:00 UTC, a Saturday.
    private let now: TimeInterval = 1_791_036_000

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_GB")
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func handoff(_ from: CodingAgent = .claude, _ plans: PlanFixture...) -> QuotaHandoff? {
        QuotaHandoff(from: from, standings: PlanFixture.standings(plans, now: now))
    }

    func testOnlyAPlanLimitNearOrFullOffersTheOtherAgent() throws {
        XCTAssertNil(handoff(.claude, .init(.claude, used: 60), .init(.codex, used: 10)), "nothing to fear")
        XCTAssertNil(handoff(.claude), "no reading")
        XCTAssertNil(handoff(.agy, .init(.claude, used: 100), .init(.codex, used: 10)), "neither Claude nor Codex")

        let near = try XCTUnwrap(handoff(.claude, .init(.claude, used: 80, step: 5), .init(.codex, used: 10)))
        XCTAssertEqual(near.to, .codex)
        XCTAssertNotNil(near.stopsAt)
        XCTAssertFalse(near.isCertain, "an estimate only proposes")

        let full = try XCTUnwrap(handoff(.codex, .init(.claude, used: 10), .init(.codex, used: 100)))
        XCTAssertEqual(full.to, .claude)
        XCTAssertNil(full.stopsAt)
        XCTAssertTrue(full.isCertain)
    }

    func testAnOldReadingPromisesNothing() throws {
        XCTAssertNil(handoff(.claude, .init(.claude, used: 80, step: 5, age: 3600), .init(.codex, used: 10)), "an old pace")
        for target in [[PlanFixture(.codex, used: 10, age: 3600)], []] {
            let offer = try XCTUnwrap(QuotaHandoff(from: .claude, standings: PlanFixture.standings([.init(.claude, used: 100)] + target, now: now)))
            XCTAssertTrue(offer.targetIsUnread)
            XCTAssertFalse(offer.isCertain, "only the user may choose it")
            let row = SidebarHandoffOffer(workspaceID: "task", handoff: offer, step: .now)
            XCTAssertTrue(row.toolTip.contains("Nirux hasn’t read Codex’s limit lately"), row.toolTip)
        }
    }

    /// Full until its reset, yet read an hour ago: an offer, never a proof.
    func testAnOldFullReadingOnlyOffers() throws {
        let offer = try XCTUnwrap(handoff(.claude, .init(.claude, used: 100, age: 3600), .init(.codex, used: 10)))
        XCTAssertFalse(offer.isCertain)
        XCTAssertFalse(offer.targetIsUnread)
        let row = SidebarHandoffOffer(workspaceID: "task", handoff: offer, step: .now)
        XCTAssertTrue(row.toolTip.contains("Nirux hasn’t read Claude’s limit lately"), row.toolTip)
    }

    func testNoOfferTowardsAFullOrNearlyFullPlan() {
        for used in [100.0, 85] {
            XCTAssertNil(handoff(.claude, .init(.claude, used: 100), .init(.codex, used: used)))
        }
    }

    func testTheRowSaysWhenItStopsOrComesBackAndWhatItsButtonDoes() throws {
        let full = try XCTUnwrap(handoff(.claude, .init(.claude, used: 100), .init(.codex, used: 10)))
        func row(_ handoff: QuotaHandoff, _ step: SidebarHandoffOffer.Step) -> SidebarHandoffOffer {
            SidebarHandoffOffer(workspaceID: "ws", handoff: handoff, step: step)
        }
        func caption(_ offer: SidebarHandoffOffer) -> String { offer.caption(now: now, calendar: utc) }
        XCTAssertEqual(caption(row(full, .now)), "Claude is out · back 15:00")
        XCTAssertEqual(row(full, .now).button, "Continue with Codex")
        XCTAssertEqual(row(full, .atTurnEnd).button, "Continue with Codex at turn end")
        XCTAssertEqual(caption(row(full, .queued)), "Switches to Codex when this turn ends")
        XCTAssertEqual(row(full, .queued).button, "Cancel")
        XCTAssertEqual(caption(row(full, .retry)), "Codex didn’t start")
        XCTAssertEqual(row(full, .lead).button, "Continue with Codex…")
        let near = try XCTUnwrap(handoff(.claude, .init(.claude, used: 80, step: 5), .init(.codex, used: 10)))
        XCTAssertEqual(caption(row(near, .now)), "Claude stops ≈ 14:20")
    }

    /// Its button fits the narrowest row, arms for what it does, and a
    /// click counts only for that.
    func testTheRowDrawsItsButtonAndTakesItsClick() throws {
        let full = try XCTUnwrap(handoff(.claude, .init(.claude, used: 100), .init(.codex, used: 10)))
        for step in [SidebarHandoffOffer.Step.now, .background, .atTurnEnd, .afterDraft, .queued, .queuedOnDraft, .retry, .lead] {
            let offer = SidebarHandoffOffer(workspaceID: "ws", handoff: full, step: step)
            let result = SidebarHandoffBlockRenderer(
                offer: offer, title: "Fix the parser", workspaceIndex: 0, x: 30, width: 200, top: 100, now: Date(timeIntervalSince1970: now)
            ).render()
            let button = try XCTUnwrap(result.buttons[SidebarHoverTarget.handoffButtonKey(offer: offer)])
            XCTAssertLessThanOrEqual(button.fittingWidth, 200, "“\(offer.button)” is cut")
            XCTAssertGreaterThanOrEqual(button.frame.minX, 30)
            let height = SidebarExpandedMetrics.height(of: .handoff(offer), width: 200, textWidth: 200)
            XCTAssertEqual(button.frame.minY, 100 - height, accuracy: 0.5)
        }
        func region(_ step: SidebarHandoffOffer.Step, index: Int = 0) -> SidebarHitRegion {
            .handoffOffer(workspaceIndex: index, offer: SidebarHandoffOffer(workspaceID: "ws", handoff: full, step: step))
        }
        func click(_ released: SidebarHitRegion) -> Int? {
            SidebarView.handoffClick(SidebarButtonClick(
                pressed: region(.now), released: released, clickCount: 1, armedAtPress: true, armedAtRelease: true
            ))?.workspaceIndex
        }
        XCTAssertEqual(click(region(.now, index: 2)), 2, "wherever its row moved")
        XCTAssertNil(click(region(.queued)), "its button became Cancel meanwhile")
    }

    func testAQueuedHandoffWaitsStartsOrGivesWay() {
        guard let handoff = handoff(.claude, .init(.claude, used: 100), .init(.codex, used: 10)) else { return XCTFail("no handoff") }
        func of(_ moment: QuotaHandoffMoment, target: PlanFixture = .init(.codex, used: 10), after elapsed: TimeInterval = 0) -> QueuedHandoff {
            .of(moment, handoff, standings: PlanFixture.standings([target], now: now), now: now + elapsed)
        }
        XCTAssertEqual(of(.busy), .wait)
        XCTAssertEqual(of(.busy, target: .init(.codex, used: 100)), .wait)
        XCTAssertEqual(of(.atRest(interrupted: true)), .start)
        XCTAssertEqual(of(.gone), .drop)
        XCTAssertEqual(of(.draft, after: 3600), .yield("Claude’s limit has reset"))
        XCTAssertEqual(of(.background(interrupted: false)), .wait)
        XCTAssertEqual(of(.background(interrupted: true)), .yield("a background command may still run"))
        XCTAssertEqual(of(.draft), .wait)
        XCTAssertEqual(of(.asked), .yield("it asks you something first"))
        XCTAssertEqual(of(.atRest(interrupted: false), target: .init(.codex, used: 100)), .yield("Codex is at its limit too"))
    }

    /// One automatic handoff per task and window, its reset read a little
    /// apart each time, across a relaunch.
    func testAWindowGivesATaskOneAutomaticHandoff() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("quota-handoffs-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let first = try XCTUnwrap(handoff(.claude, .init(.claude, used: 100), .init(.codex, used: 10)))
        let drifted = try XCTUnwrap(handoff(.claude, .init(.claude, used: 100, resetsIn: 3660), .init(.codex, used: 10)))
        let next = try XCTUnwrap(handoff(.claude, .init(.claude, used: 100, resetsIn: 4 * 3600), .init(.codex, used: 10)))
        let log = QuotaHandoffLog(store: QuotaAlertStore(url: file))
        XCTAssertTrue(log.take(first, taskID: "a", now: now))
        XCTAssertFalse(log.take(first, taskID: "a", now: now), "the same signal again")
        XCTAssertTrue(log.take(first, taskID: "b", now: now))
        let relaunched = QuotaHandoffLog(store: QuotaAlertStore(url: file))
        XCTAssertFalse(relaunched.take(drifted, taskID: "a", now: now + 60))
        XCTAssertTrue(relaunched.take(next, taskID: "a", now: now + 60), "another window")
        XCTAssertFalse(relaunched.take(first, taskID: "c", now: now + 2 * 3600), "already reset")
        relaunched.giveBack(next, taskID: "a")
        XCTAssertTrue(relaunched.take(next, taskID: "a", now: now + 60), "a draft had stopped it")
    }

    func testASecretTakesOnlyItsSentenceFromTheHandover() {
        let token = "ghp_" + String(repeating: "a1B2", count: 9)
        let kept = TaskResumeHandover.withholdingSecrets("Fix the invoice dates. Use \(token) to push. Keep the format.")
        XCTAssertEqual(kept, "Fix the invoice dates.\n[withheld: it looks like a secret]\nKeep the format.")
        XCTAssertEqual(TaskResumeHandover.withholdingSecrets("Fix it. Then push."), "Fix it. Then push.")
    }

    func testOnlyClaudesUsageLimitWordsCountAsThePlans() {
        func reached(_ payload: [String: Any]) -> Bool? {
            let payload = payload.merging(["hook_event_name": "StopFailure", "session_id": "s", "error": "rate_limit"]) { $1 }
            return AgentHookEvent(kind: .claude, payload: payload, env: [:], now: 1)?.reachedUsageLimit
        }
        XCTAssertEqual(reached(["error_details": "429", "last_assistant_message": "You've hit your session limit · resets 3pm"]), true)
        XCTAssertEqual(reached(["last_assistant_message": "API Error: Rate limit reached"]), false)
        XCTAssertEqual(reached(["error_details": "Server is temporarily limiting requests (not your usage limit)"]), false)
    }

    func testAStopWithBackgroundWorkHoldsUntilAStopWithoutAny() {
        var machine = AgentStatusMachine()
        func stop(_ tasks: [[String: Any]], at time: TimeInterval) {
            let payload: [String: Any] = ["hook_event_name": "Stop", "session_id": "s", "background_tasks": tasks]
            guard let event = AgentHookEvent(kind: .claude, payload: payload, env: [:], now: time) else { return XCTFail("no event") }
            _ = machine.apply(event, isUserFocused: false)
        }
        stop([["id": "b1", "type": "shell", "status": "running"]], at: 1)
        XCTAssertTrue(machine.hasBackgroundWork)
        stop([], at: 2)
        XCTAssertFalse(machine.hasBackgroundWork)
    }
}

/// A plan's 5-hour window, `used` percent full, climbing `step` points every
/// five minutes, last read `age` ago.
struct PlanFixture {
    let agent: QuotaLimit.Agent
    var used: Double
    var step: Double = 0
    var age: TimeInterval = 0
    var resetsIn: TimeInterval = 3600

    init(_ agent: QuotaLimit.Agent, used: Double, step: Double = 0, age: TimeInterval = 0, resetsIn: TimeInterval = 3600) {
        (self.agent, self.used, self.step, self.age, self.resetsIn) = (agent, used, step, age, resetsIn)
    }

    static func standings(_ plans: [PlanFixture], now: TimeInterval) -> [PlanStanding] {
        let limits = plans.compactMap { plan in
            QuotaLimit(agent: plan.agent, length: 5 * 3600, readings: (0..<4).map { index in
                let back = Double(3 - index)
                return QuotaReading(time: now - plan.age - back * 300, usedPercent: plan.used - back * plan.step, resetsAt: now + plan.resetsIn)
            }, now: now)
        }
        return PlanStanding.all(limits: limits, agy: nil, running: [], now: now, calendar: .current)
    }
}
