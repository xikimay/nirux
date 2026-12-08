import AppKit
import XCTest
@testable import Nirux

/// The title bar's readout (`TitleBarReadout`): what its rings draw, how
/// much it says in the room it has, and when it moves.
@MainActor
final class TitleBarReadoutTests: XCTestCase {
    /// 2026-10-03 14:00:00 UTC, a Saturday.
    private let now: TimeInterval = 1_791_036_000
    private let hour: TimeInterval = 3600

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_GB")
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// Claude's 5-hour window `used` percent full, climbing `step` points
    /// every five minutes, resetting in an hour.
    private func session(_ used: Double, step: Double = 0) -> (ClaudeUsageLimits, [String: [QuotaReading]]) {
        let readings = (0..<4).map { index in
            QuotaReading(time: now - Double(3 - index) * 300, usedPercent: used - Double(3 - index) * step, resetsAt: now + hour)
        }
        return (ClaudeUsageLimits(fiveHour: .init(usedPercentage: used, resetsAt: now + hour, reportedAt: now)), ["five_hour": readings])
    }

    private func standings(claude used: Double, step: Double = 0, stale: Bool = false) -> [PlanStanding] {
        let (_, readings) = session(used, step: step)
        let read = stale ? now + 45 * 60 : now
        let limit = QuotaLimit(agent: .claude, length: 5 * hour, readings: readings["five_hour"] ?? [], now: read)
        return PlanStanding.all(limits: [limit].compactMap { $0 }, agy: nil, running: [], now: read, calendar: utc)
    }

    // MARK: - Rings

    func testARingDrawsWhatIsLeftAndTurnsRedOnlyInTrouble() throws {
        let calm = QuotaRing(try XCTUnwrap(standings(claude: 38).first))
        XCTAssertEqual(calm.tone, .calm)
        XCTAssertEqual(calm.share, 0.62, accuracy: 0.001)
        XCTAssertEqual(calm.arcColor, Theme.Color.textSecondary)

        let stopping = QuotaRing(try XCTUnwrap(standings(claude: 60, step: 5).first))
        XCTAssertEqual(stopping.tone, .stops)
        XCTAssertEqual(stopping.share, 0.4, accuracy: 0.001)
        XCTAssertEqual(stopping.arcColor, Theme.Color.error)

        let out = QuotaRing(try XCTUnwrap(standings(claude: 100).first))
        XCTAssertEqual(out.tone, .out)
        XCTAssertEqual(out.share, 0, "no arc on a full limit")

        // Not read for longer than its pace looks back: dashed, and said so.
        let stale = try XCTUnwrap(standings(claude: 38, stale: true).first)
        XCTAssertEqual(QuotaRing(stale).tone, .faint)
        XCTAssertEqual(QuotaRing(stale).share, 0.62, accuracy: 0.001)
        XCTAssertTrue(stale.line.contains("Last read 45m ago"), stale.line)
        XCTAssertFalse(stale.hasRoom, "a stale reading promises no room")
        XCTAssertEqual(PlanVerdict([stale], now: now + 45 * 60, calendar: utc).title, "No recent reading")
        XCTAssertEqual(PlanVerdict(standings(claude: 38), now: now, calendar: utc).title, "You can keep working")

        let waited = try XCTUnwrap(PlanStanding.all(limits: [], agy: nil, running: [.codex], now: now, calendar: utc).first)
        XCTAssertEqual(QuotaRing(waited).tone, .faint)
        XCTAssertEqual(QuotaRing(waited).share, 0)

        let view = QuotaRingView(stopping)
        XCTAssertEqual(view.arc.strokeEnd, 0.4, accuracy: 0.001)
        XCTAssertNil(view.arc.lineDashPattern)
        view.show(calm)
        XCTAssertNil(view.arc.animation(forKey: QuotaRingView.sweepKey), "a ring nobody told it may move shows at once")
        let moving = QuotaRingView(stopping, animates: { true })
        moving.show(calm)
        XCTAssertNotNil(moving.arc.animation(forKey: QuotaRingView.sweepKey))
        view.show(QuotaRing(stale))
        XCTAssertEqual(view.arc.lineDashPattern?.count, 2, "the sidebar's dashes")
        XCTAssertEqual(view.track.lineDashPattern, view.arc.lineDashPattern)
    }

    /// A full window closes its model group, not Antigravity: the lowest
    /// window of a group still open leads, and the first line stays with
    /// the agent that stops.
    func testAFullModelGroupLeavesAntigravityItsOthers() throws {
        func agy(_ buckets: [AgyQuota.Bucket]) throws -> PlanStanding {
            try XCTUnwrap(PlanStanding.all(
                limits: [], agy: AgyQuota(buckets: buckets, reportedAt: now), running: [], now: now, calendar: utc
            ).first)
        }
        let gemini = AgyQuota.Bucket(group: "Gemini Models", window: "weekly", fraction: 0.94, resetsAt: now + 48 * hour)
        let closed = AgyQuota.Bucket(group: "Claude and GPT models", window: "5h", fraction: 0, resetsAt: now + hour)
        let itsWeek = AgyQuota.Bucket(group: "Claude and GPT models", window: "weekly", fraction: 0.6, resetsAt: now + 72 * hour)

        let partly = try agy([closed, itsWeek, gemini])
        XCTAssertEqual(partly.outlook, .fine)
        XCTAssertEqual(partly.limitName, "Gemini Models · week", "not the closed group's week, lower as it is")
        XCTAssertTrue(partly.hasRoom)
        XCTAssertEqual(partly.balances.map(\.name), ["Gemini Models · week", "Claude and GPT models · 5h", "Claude and GPT models · week"])
        let claude = try XCTUnwrap(standings(claude: 60, step: 5).first)
        let verdict = PlanVerdict([claude, partly], now: now, calendar: utc)
        XCTAssertEqual(verdict.agent, .claude)
        XCTAssertEqual(verdict.advice, "Antigravity has room: start the next task there.")

        // Every group closed: back once the first of them has all its full windows reset.
        let geminiFull = AgyQuota.Bucket(group: "Gemini Models", window: "5h", fraction: 0, resetsAt: now + 3 * hour)
        let weekFull = AgyQuota.Bucket(group: "Claude and GPT models", window: "weekly", fraction: 0, resetsAt: now + 72 * hour)
        let out = try agy([closed, weekFull, geminiFull])
        XCTAssertEqual(out.outlook, .out)
        XCTAssertEqual(out.limitName, "Gemini Models · 5h")
        XCTAssertEqual(out.phrase(short: false, now: now, calendar: utc), "back 17:00")
        XCTAssertEqual(PlanVerdict([out], now: now, calendar: utc).agent, .agy)

        // A disabled window opens nothing: with the other group full, Antigravity is out.
        let disabled = AgyQuota.Bucket(group: "Gemini Models", window: "weekly", fraction: nil, resetsAt: nil, isDisabled: true)
        let shut = try agy([disabled, closed])
        XCTAssertEqual(shut.outlook, .out)
        XCTAssertEqual(shut.phrase(short: false, now: now, calendar: utc), "back 15:00")
        // A share that can't be read closes nothing, and promises nothing.
        let unread = AgyQuota.Bucket(group: "Gemini Models", window: "weekly", fraction: nil, resetsAt: nil)
        let unknown = try agy([unread, closed])
        XCTAssertEqual(unknown.outlook, .fine)
        XCTAssertEqual(QuotaRing(unknown).tone, .faint)
        XCTAssertFalse(unknown.hasRoom)
        XCTAssertEqual(PlanVerdict([unknown], now: now, calendar: utc).title, "No recent reading")
        // Room is every open window's: one that can't be read may be full, one past its reset has refilled.
        XCTAssertFalse(try agy([gemini, .init(group: "Gemini Models", window: "5h", fraction: nil, resetsAt: nil)]).hasRoom)
        XCTAssertTrue(try agy([gemini, .init(group: "Gemini Models", window: "5h", fraction: 0, resetsAt: now + hour, isDisabled: true)]).hasRoom)
        let reset = AgyQuota.Bucket(group: "Gemini Models", window: "5h", fraction: 0.1, resetsAt: now - 60)
        let refilled = try agy([reset, gemini])
        XCTAssertEqual(refilled.limitName, "Gemini Models · week", "a window with no share doesn't lead over one that has")
        XCTAssertTrue(refilled.hasRoom)
        // No share at all is no reading: no ring, unless Antigravity runs and waits for one.
        for nothing in [[disabled], [unread], [reset]] {
            let reading = AgyQuota(buckets: nothing, reportedAt: now)
            XCTAssertTrue(PlanStanding.all(limits: [], agy: reading, running: [], now: now, calendar: utc).isEmpty)
            let waiting = PlanStanding.all(limits: [], agy: reading, running: [.agy], now: now, calendar: utc)
            XCTAssertEqual(waiting.map(\.agent), [.agy])
            XCTAssertNil(waiting.first?.leading)
        }
    }

    /// Room is every limit's: a week nearly spent behind a 5-hour window
    /// that leads is no room for the next task.
    func testRoomIsEveryLimits() throws {
        func codex(weekUsed: Double) throws -> PlanStanding {
            let climbing = (0..<4).map { index in
                QuotaReading(time: now - Double(3 - index) * 300, usedPercent: 40 - Double(3 - index) * 4.5, resetsAt: now + hour)
            }
            let limits = [
                QuotaLimit(agent: .codex, length: 5 * hour, readings: climbing, now: now),
                QuotaLimit(agent: .codex, length: 168 * hour, readings: [QuotaReading(time: now, usedPercent: weekUsed, resetsAt: now + 100 * hour)], now: now)
            ].compactMap { $0 }
            return try XCTUnwrap(PlanStanding.all(limits: limits, agy: nil, running: [], now: now, calendar: utc).first)
        }
        XCTAssertTrue(try codex(weekUsed: 30).hasRoom)
        let spent = try codex(weekUsed: 88)
        XCTAssertEqual(spent.outlook, .fine)
        XCTAssertEqual(spent.limitName, "5-hour window", "the window that fills most by its reset leads")
        XCTAssertEqual(spent.leading?.value, "60% left")
        XCTAssertFalse(spent.hasRoom, "12% of its week left")
    }

    /// A ring waits ten minutes for a first reading, then goes until one
    /// comes: an agent on an API key reports no plan limit.
    func testAWaitingRingGoesAfterItsPatience() {
        let readout = TitleBarReadout()
        readout.calendar = utc
        readout.update(limits: nil, now: now)
        readout.update(running: [.codex])
        XCTAssertEqual(readout.standings.map(\.agent), [.codex])
        readout.update(limits: nil, now: now + TitleBarReadout.patience - 1)
        XCTAssertTrue(readout.isShowing)
        readout.update(limits: nil, now: now + TitleBarReadout.patience)
        XCTAssertTrue(readout.standings.isEmpty)
        XCTAssertFalse(readout.isShowing, "and it takes no room")
        // Leaving and coming back starts no new wait; a reading shows.
        readout.update(running: [])
        readout.update(running: [.codex])
        XCTAssertTrue(readout.standings.isEmpty)
        let later = now + TitleBarReadout.patience + 60
        readout.update(codex: CodexRateLimits(primary: .init(usedPercent: 12, minutes: 300, resetsAt: later + 3 * hour), reportedAt: later), now: later)
        XCTAssertEqual(readout.standings.first?.leading?.value, "88% left")
    }

    /// A failed probe keeps Antigravity's last reading: dashed once a probe
    /// was missed, gone after half an hour.
    func testAFailedProbeKeepsAntigravitysReading() {
        let readout = TitleBarReadout()
        readout.calendar = utc
        readout.update(limits: nil, now: now)
        readout.update(agy: .init(buckets: [.init(group: "Gemini Models", window: "5h", fraction: 0, resetsAt: now + 3 * hour)], reportedAt: now), now: now)
        XCTAssertEqual(readout.capsule.content.agents.map(\.phrase), ["back 17:00"])
        readout.update(agy: nil, now: now + 5 * 60 + 15)
        XCTAssertEqual(readout.capsule.content.agents.map(\.phrase), ["back 17:00"], "a timeout erases nothing")
        XCTAssertEqual(readout.standings.first?.leading?.stale, false)
        readout.update(agy: nil, now: now + 10 * 60 + 15)
        XCTAssertEqual(readout.standings.first?.leading?.stale, true)
        readout.update(agy: nil, now: now + 30 * 60 + 15)
        XCTAssertTrue(readout.standings.isEmpty)
    }

    /// A status line of the user's own keeps Claude's limits from Nirux:
    /// no ring waits for a reading that can't come.
    func testNoRingWaitsForAClaudeThatCantReport() {
        let readout = TitleBarReadout()
        readout.update(running: [.claude, .codex])
        readout.update(limits: nil, isReporting: false, now: now)
        XCTAssertEqual(readout.standings.map(\.agent), [.codex])
        readout.update(limits: nil, now: now)
        XCTAssertEqual(readout.standings.map(\.agent), [.claude, .codex])
        XCTAssertEqual(readout.standings.map(\.source), [
            "Read from Claude Code’s status line at each response, on a Pro or Max plan.", "Read from Codex’s latest session files."
        ])
    }

    // MARK: - Room

    /// The richest words that fit: every name, then only a trouble's with
    /// its time, then its name, then rings alone.
    func testTheReadoutSaysWhatItsRoomAllows() {
        let stopping = standings(claude: 60, step: 5)
        func content(_ room: CGFloat) -> ReadoutContent {
            ReadoutCapsule.content(fitting: room, standings: stopping, showsCup: true, now: now, calendar: utc)
        }
        let full = content(.greatestFiniteMagnitude)
        XCTAssertEqual(full.density, .names)
        XCTAssertEqual(full.agents.map(\.phrase), ["stops ≈ 14:40"])
        let fullWidth = ReadoutCapsule.width(of: full)

        let shorter = content(fullWidth - 1)
        XCTAssertEqual(shorter.density, .troubles)
        XCTAssertEqual(shorter.agents.map(\.name), ["Claude"])
        XCTAssertEqual(shorter.agents.map(\.phrase), ["≈ 14:40"])
        let shorterWidth = ReadoutCapsule.width(of: shorter)
        XCTAssertLessThan(shorterWidth, fullWidth)

        let named = content(shorterWidth - 1)
        XCTAssertEqual(named.density, .troubleNames)
        XCTAssertEqual(named.agents.map(\.name), ["Claude"])
        XCTAssertEqual(named.agents.map(\.phrase), [nil])
        let namedWidth = ReadoutCapsule.width(of: named)
        XCTAssertLessThan(namedWidth, shorterWidth)

        let rings = content(namedWidth - 1)
        XCTAssertEqual(rings.density, .rings)
        XCTAssertEqual(rings.agents.map(\.name), [nil])
        XCTAssertLessThan(ReadoutCapsule.width(of: rings), namedWidth)
        XCTAssertEqual(content(0), rings, "nothing fits: the rings alone")

        XCTAssertEqual(ReadoutCapsule.width(of: ReadoutContent(showsCup: true)), ReadoutCapsule.bareCupWidth)
        XCTAssertEqual(ReadoutCapsule.width(of: ReadoutContent()), 0)
    }

    /// With a ring beside it the cup moves into the capsule, whose button
    /// says both.
    func testTheCupJoinsTheCapsule() {
        let readout = TitleBarReadout()
        readout.calendar = utc
        readout.update(keepAwake: KeepAwakeController.notice(workingAgentCount: 3))
        XCTAssertTrue(readout.capsule.button.isHiddenOrHasHiddenAncestor, "the cup alone is no button")
        let (limits, readings) = session(38)
        readout.update(limits: limits, readings: readings, now: now)
        XCTAssertFalse(readout.capsule.button.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(readout.capsule.cup.superview === readout.capsule.button.superview)
        XCTAssertFalse(readout.capsule.cup.isAccessibilityElement())
        XCTAssertEqual(
            readout.capsule.button.accessibilityLabel(),
            "Plan limits. Claude · 5-hour window, 62% left. Resets at 15:00 (in 1h) Keeping your Mac awake while 3 agents work."
        )
        XCTAssertEqual(
            readout.capsule.button.toolTip,
            "Claude · 5-hour window, 62% left. Resets at 15:00 (in 1h)\nKeeping your Mac awake while 3 agents work."
        )
        XCTAssertEqual(readout.view.frame.width, ReadoutCapsule.width(of: readout.capsule.content))
        readout.update(keepAwake: nil)
        XCTAssertTrue(readout.capsule.cup.isHidden)
        XCTAssertFalse(readout.capsule.content.showsCup)
    }

    // MARK: - Motion

    /// A new share sweeps and a new phrase fades in while the interface may
    /// move; otherwise both show at once.
    func testRingsSweepOnlyWhileTheInterfaceMayMove() throws {
        let readout = TitleBarReadout()
        readout.calendar = utc
        var moves = true
        readout.animates = { moves }
        var (limits, readings) = session(38)
        readout.update(limits: limits, readings: readings, now: now)
        let ring = try XCTUnwrap(readout.capsule.ring(of: .claude))
        XCTAssertNil(ring.arc.animation(forKey: QuotaRingView.sweepKey), "a ring arrives at its share")
        XCTAssertNil(readout.capsule.phraseAnimation(of: .claude))

        (limits, readings) = session(60, step: 5)
        readout.update(limits: limits, readings: readings, now: now)
        XCTAssertTrue(readout.capsule.ring(of: .claude) === ring, "the same ring, so that it can sweep")
        XCTAssertNotNil(ring.arc.animation(forKey: QuotaRingView.sweepKey))
        XCTAssertNotNil(readout.capsule.phraseAnimation(of: .claude))
        XCTAssertEqual(ring.arc.strokeEnd, 0.4, accuracy: 0.001, "where it ends is set at once")

        moves = false
        (limits, readings) = session(38)
        readout.update(limits: limits, readings: readings, now: now)
        XCTAssertNil(ring.arc.animation(forKey: QuotaRingView.sweepKey), "movement off: at once, the sweep cut short")
        XCTAssertEqual(ring.arc.strokeEnd, 0.62, accuracy: 0.001)
        (limits, readings) = session(60, step: 5)
        readout.update(limits: limits, readings: readings, now: now)
        XCTAssertNil(ring.arc.animation(forKey: QuotaRingView.sweepKey))
        XCTAssertNil(readout.capsule.phraseAnimation(of: .claude))
    }
}
