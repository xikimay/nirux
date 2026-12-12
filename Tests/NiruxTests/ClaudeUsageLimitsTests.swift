import AppKit
import XCTest
@testable import Nirux

final class ClaudeUsageLimitsTests: XCTestCase {
    /// 2026-10-03 14:00:00 UTC, a Saturday.
    private let now: TimeInterval = 1_791_036_000
    private let hour: TimeInterval = 3600
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("nirux-usage-limits-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private var fileURL: URL { directory.appendingPathComponent("claude-usage-limits.json") }

    /// A status line payload as Claude Code 2.1.288 sends it after a
    /// response (trimmed): the limits sit beside the session's own state.
    private func payload(fiveHour: Any?, sevenDay: Any? = nil) -> [String: Any] {
        var limits: [String: Any] = [:]
        if let fiveHour { limits["five_hour"] = fiveHour }
        if let sevenDay { limits["seven_day"] = sevenDay }
        return [
            "session_id": "s1",
            "model": ["id": "claude-haiku-4-5-20251001", "display_name": "Haiku 4.5"],
            "context_window": ["used_percentage": 12],
            "rate_limits": limits
        ]
    }

    private func reading(_ percent: Double, resetsIn: TimeInterval) -> [String: Any] {
        ["used_percentage": percent, "resets_at": now + resetsIn]
    }

    private func window(_ percent: Double, resetsAt: TimeInterval, reportedAt: TimeInterval? = nil) -> ClaudeUsageLimits.Window {
        .init(usedPercentage: percent, resetsAt: resetsAt, reportedAt: reportedAt ?? now)
    }

    // MARK: - Reading the status line payload

    func testReadsTheLimitsOfAStatusLinePayload() throws {
        let limits = try XCTUnwrap(ClaudeUsageLimits(
            statusLinePayload: payload(fiveHour: reading(25, resetsIn: hour), sevenDay: reading(18, resetsIn: 72 * hour)),
            now: now
        ))
        XCTAssertEqual(limits.fiveHour, window(25, resetsAt: now + hour))
        XCTAssertEqual(limits.sevenDay, window(18, resetsAt: now + 72 * hour))
    }

    /// Before a session's first response, with an API key, or with values
    /// Claude Code itself would drop, there is nothing to show.
    func testIgnoresWindowsItCannotUse() {
        XCTAssertNil(ClaudeUsageLimits(statusLinePayload: ["session_id": "s1"], now: now), "first run: no rate_limits")
        XCTAssertNil(ClaudeUsageLimits(statusLinePayload: ["rate_limits": NSNull()], now: now))
        XCTAssertNil(ClaudeUsageLimits(statusLinePayload: payload(fiveHour: nil), now: now))
        XCTAssertNil(ClaudeUsageLimits(statusLinePayload: payload(fiveHour: reading(25, resetsIn: -1)), now: now), "already reset")
        XCTAssertNil(ClaudeUsageLimits(statusLinePayload: payload(fiveHour: reading(25, resetsIn: 400 * 24 * hour)), now: now))
        XCTAssertNil(ClaudeUsageLimits(
            statusLinePayload: payload(fiveHour: ["used_percentage": "25", "resets_at": now + hour]), now: now
        ))

        let partial = ClaudeUsageLimits(
            statusLinePayload: payload(fiveHour: ["resets_at": now + hour], sevenDay: reading(1_000_000, resetsIn: hour)),
            now: now
        )
        XCTAssertNil(partial?.fiveHour)
        XCTAssertEqual(partial?.sevenDay?.usedPercentage, ClaudeUsageLimits.maximumPercentage, "a wild value is capped")
    }

    func testCurrentDropsTheWindowsThatReset() {
        let limits = ClaudeUsageLimits(fiveHour: window(90, resetsAt: now + hour), sevenDay: window(50, resetsAt: now + 50 * hour))
        XCTAssertEqual(limits.current(at: now + hour - 1), limits)
        XCTAssertEqual(limits.current(at: now + hour), ClaudeUsageLimits(sevenDay: limits.sevenDay))
        XCTAssertNil(limits.current(at: now + 50 * hour))
    }

    /// The file is only ever written by the receiver, but a hand edit or a
    /// corrupt one must not crash the title bar (it converts to integers).
    func testCurrentRejectsWhatClaudeCodeCouldNotHaveSent() throws {
        try Data(#"""
        {"limits": {"fiveHour": {"usedPercentage": 1e300, "resetsAt": \#(now + hour), "reportedAt": \#(now)},
                    "sevenDay": {"usedPercentage": 18, "resetsAt": 4102444800, "reportedAt": \#(now)}}}
        """#.utf8).write(to: fileURL)
        let current = try XCTUnwrap(ClaudeUsageLimitsFile.load(from: fileURL)?.current(at: now))
        XCTAssertEqual(current.fiveHour?.usedPercentage, ClaudeUsageLimits.maximumPercentage)
        XCTAssertEqual(current.fiveHour?.displayedPercent, 999)
        XCTAssertNil(current.sevenDay, "a reset decades out never expires: dropped")
    }

    // MARK: - Display

    /// Readings every 5 minutes up to now.
    private func climb(_ percents: [Double], resetsAt: TimeInterval) -> [QuotaReading] {
        percents.enumerated().map { QuotaReading(time: now - Double(percents.count - 1 - $0.offset) * 300, usedPercent: $0.element, resetsAt: resetsAt) }
    }

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_GB")
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    func testRemainingBalancesDistinguishExhaustionFromRounding() throws {
        func value(_ used: Double) throws -> String {
            let limit = try XCTUnwrap(QuotaLimit(agent: .claude, length: 5 * hour, readings: climb([used], resetsAt: now + hour), now: now))
            return QuotaBalance.limit(limit, now: now, calendar: utc).value
        }
        XCTAssertEqual(try value(110), "0% left")
        XCTAssertEqual(try value(99.8), "<1% left")
        XCTAssertEqual(try value(0.2), ">99% left")
        XCTAssertEqual(try value(0), "100% left")
    }

    func testRemainingTimeRoundsUpToTheMinute() {
        XCTAssertEqual(ClaudeUsageLimits.remainingText(20), "1m")
        XCTAssertEqual(ClaudeUsageLimits.remainingText(45 * 60), "45m")
        XCTAssertEqual(ClaudeUsageLimits.remainingText(2 * hour), "2h")
        XCTAssertEqual(ClaudeUsageLimits.remainingText(2 * hour + 9 * 60 + 1), "2h 10m")
        XCTAssertEqual(ClaudeUsageLimits.remainingText(48 * hour), "2d")
    }

    // MARK: - The shared file

    /// Runs the receiver on a status line payload from the `claude` with
    /// pid `process` in `column`.
    @discardableResult
    private func report(
        _ column: String, process: pid_t = 100, session: String = "s1",
        api: Double, fiveHour: Double?, sevenDay: Double?, at time: TimeInterval
    ) throws -> ClaudeUsageLimits? {
        var object = payload(
            fiveHour: fiveHour.map { reading($0, resetsIn: hour) }, sevenDay: sevenDay.map { reading($0, resetsIn: 90 * hour) }
        )
        object["session_id"] = session
        object["cost"] = ["total_api_duration_ms": api, "total_cost_usd": 0.08]
        XCTAssertTrue(ClaudeStatusLineCLI.record(
            payload: try JSONSerialization.data(withJSONObject: object), env: ["NIRUX_AGENT_UUID": column], now: time,
            claude: ProcessInstance(pid: process, startedAt: 1000), url: fileURL
        ))
        return ClaudeUsageLimitsFile.load(from: fileURL)?.current(at: time)
    }

    /// The latest news wins, whichever session brings it. A status line
    /// that runs again without a new response repeats old numbers, which
    /// must not come back over newer ones: while the session is idle, once
    /// a window reset (Claude Code then leaves that window out), after
    /// `/clear` (the API time starts over) or `/resume` (it takes the
    /// resumed session's).
    func testRecordKeepsTheLatestNewsAndIgnoresRepeats() throws {
        try report("a", api: 2700, fiveHour: 30, sevenDay: 18, at: now)
        var stored = try XCTUnwrap(try report("b", api: 900, fiveHour: 35, sevenDay: 25, at: now + 60))
        XCTAssertEqual(stored.fiveHour, window(35, resetsAt: now + hour, reportedAt: now + 60))

        stored = try XCTUnwrap(try report("a", api: 2700, fiveHour: 30, sevenDay: 18, at: now + 300))
        XCTAssertEqual(stored.fiveHour?.usedPercentage, 35, "a's prompt cache expired: a repeat")

        let afterReset = now + hour + 60
        stored = try XCTUnwrap(try report("a", api: 2700, fiveHour: nil, sevenDay: 18, at: afterReset))
        XCTAssertEqual(stored, ClaudeUsageLimits(sevenDay: window(25, resetsAt: now + 90 * hour, reportedAt: now + 60)))
        stored = try XCTUnwrap(try report("a", session: "s2", api: 0, fiveHour: nil, sevenDay: 18, at: afterReset + 60))
        XCTAssertEqual(stored.sevenDay?.usedPercentage, 25, "/clear: a repeat")
        stored = try XCTUnwrap(try report("a", session: "s3", api: 50_000, fiveHour: nil, sevenDay: 18, at: afterReset + 70))
        XCTAssertEqual(stored.sevenDay?.usedPercentage, 25, "/resume: a repeat")

        // A response is news, even with numbers seen before (a is signed in
        // to another account, say).
        stored = try XCTUnwrap(try report("a", session: "s3", api: 50_400, fiveHour: nil, sevenDay: 18, at: afterReset + 120))
        XCTAssertEqual(stored.sevenDay, window(18, resetsAt: now + 90 * hour, reportedAt: afterReset + 120))
    }

    /// Two `claude`s in one column (tmux in a Nirux terminal) keep apart.
    func testRecordTellsTwoClaudesInOneColumnApart() throws {
        try report("a", process: 100, api: 2700, fiveHour: 30, sevenDay: 18, at: now)
        try report("a", process: 200, api: 900, fiveHour: 35, sevenDay: 25, at: now + 60)
        let stored = try XCTUnwrap(try report("a", process: 100, api: 2700, fiveHour: 30, sevenDay: 18, at: now + 300))
        XCTAssertEqual(stored.fiveHour?.usedPercentage, 35, "the first one's idle repeat")
    }

    /// News goes to the day's readings log for the pace: a changed reading
    /// at once, the same one again only after the heartbeat, an idle repeat
    /// never. Turning the option off forgets the log with the rest.
    func testRecordLogsNewsForThePace() throws {
        let folder = ClaudeUsageLimitsFile.readingsFolder(beside: fileURL)
        func logged(_ window: String = "five_hour") -> [Double] {
            QuotaReadingLog.read(in: folder, since: 0)[window]?.map(\.usedPercent) ?? []
        }
        try report("a", api: 100, fiveHour: 30, sevenDay: 18, at: now)
        try report("a", api: 200, fiveHour: 30, sevenDay: 18, at: now + 60)
        XCTAssertEqual(logged(), [30], "a new claude's first report waits for its next response; that one logs")
        try report("a", api: 300, fiveHour: 31, sevenDay: 18, at: now + 120)
        let beat = now + 120 + ClaudeUsageLimitsFile.readingHeartbeat
        try report("a", api: 400, fiveHour: 31, sevenDay: 18, at: beat)
        try report("a", api: 400, fiveHour: 31, sevenDay: 18, at: beat + ClaudeUsageLimitsFile.readingHeartbeat)
        XCTAssertEqual(logged(), [30, 31, 31], "its prompt cache expired: a repeat, not a reading")
        XCTAssertEqual(logged("seven_day"), [18, 18])
        try report("a", session: "s2", api: 50_000, fiveHour: 12, sevenDay: 18, at: beat + 700)
        XCTAssertEqual(logged(), [30, 31, 31], "/resume of an older session: its numbers are old")

        ClaudeUsageLimitsFile.remove(at: fileURL)
        XCTAssertEqual(QuotaReadingLog.read(in: folder, since: 0), [:])
    }

    func testRecordTakesNothingFromOutsideNiruxOrWithoutLimits() throws {
        let report = try JSONSerialization.data(withJSONObject: payload(fiveHour: reading(30, resetsIn: hour)))
        XCTAssertFalse(ClaudeStatusLineCLI.record(payload: report, env: [:], now: now, url: fileURL))
        XCTAssertFalse(ClaudeStatusLineCLI.record(payload: report, env: ["NIRUX_AGENT_UUID": ""], now: now, url: fileURL))
        XCTAssertFalse(ClaudeStatusLineCLI.record(
            payload: Data(#"{"session_id":"s1"}"#.utf8), env: ["NIRUX_AGENT_UUID": "column-1"], now: now, url: fileURL
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    /// A writer stuck holding the lock must not hang every status line run.
    func testRecordGivesUpWhenTheLockStaysHeld() throws {
        let lock = open(fileURL.path + ".lock", O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(lock, 0)
        XCTAssertEqual(flock(lock, LOCK_EX), 0)
        defer { close(lock) }

        let start = Date()
        let report = ClaudeStatusLineReport(limits: ClaudeUsageLimits(fiveHour: window(30, resetsAt: now + hour)))
        XCTAssertFalse(ClaudeUsageLimitsFile.record(report, from: "column-1", now: now, at: fileURL))
        XCTAssertLessThan(Date().timeIntervalSince(start), ClaudeUsageLimitsFile.lockWait + 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    // MARK: - Monitor

    @MainActor
    func testMonitorShowsWhatStillAppliesAndPicksUpNewReports() throws {
        var reporting = true
        let monitor = ClaudeUsageLimitsMonitor(url: fileURL, isReporting: { reporting })
        var shown: [ClaudeUsageLimits?] = []
        monitor.onUpdate = { limits, _ in shown.append(limits) }
        let clock = Date(timeIntervalSince1970: now)
        func record(_ percent: Double) {
            let limits = ClaudeUsageLimits(fiveHour: window(percent, resetsAt: now + hour))
            ClaudeUsageLimitsFile.record(ClaudeStatusLineReport(limits: limits), from: nil, now: now, at: fileURL)
        }

        record(30)
        monitor.refresh(now: clock)
        XCTAssertTrue(shown.isEmpty, "off: nothing is read")

        monitor.setEnabled(true)
        defer { monitor.setEnabled(false) }
        monitor.refresh(now: clock)
        XCTAssertEqual(shown.last??.fiveHour?.usedPercentage, 30)

        record(35)
        monitor.refresh(now: clock)
        XCTAssertEqual(shown.last??.fiveHour?.usedPercentage, 35, "a rewrite is read again")
        XCTAssertEqual(monitor.readings["five_hour"]?.map(\.usedPercent), [30, 35], "the pace's readings come with it")

        reporting = false
        monitor.refresh(now: clock)
        XCTAssertEqual(shown.last, .some(nil), "a status line of the user's own: no more reports, nothing shown")
        reporting = true

        monitor.refresh(now: clock.addingTimeInterval(hour))
        XCTAssertEqual(shown.last, .some(nil), "the window reset")

        monitor.setEnabled(false)
        XCTAssertEqual(shown.last, .some(nil))
    }

    /// The bar leads with the limit that stops each agent first; the others
    /// wait in the panel.
    @MainActor
    func testReadoutLeadsWithTheLimitThatStopsEachAgent() {
        let readout = TitleBarReadout()
        readout.calendar = utc
        let claude = ClaudeUsageLimits(fiveHour: window(60, resetsAt: now + hour), sevenDay: window(20, resetsAt: now + 90 * hour))
        readout.update(limits: claude, readings: ["five_hour": climb([45, 50, 55, 60], resetsAt: now + hour)], now: now)
        XCTAssertEqual(readout.standings.map(\.agent), [.claude], "no ring for an agent that never reported")
        XCTAssertEqual(readout.standings.first?.outlook, .stops(at: now + 40 * 60))
        XCTAssertEqual(readout.standings.first?.balances.map(\.name), ["Claude · 5-hour window", "Claude · week"])
        XCTAssertEqual(readout.capsule.content.agents.map(\.name), ["Claude"])
        XCTAssertEqual(readout.capsule.content.agents.map(\.phrase), ["stops ≈ 14:40"])
        XCTAssertTrue(readout.capsule.toolTip?.contains("Stops ≈ 14:40") == true)
        // A `/resume` of an older session left 12 % in the file: the logged readings still tell the pace.
        let resumed = ClaudeUsageLimits(fiveHour: window(12, resetsAt: now + hour), sevenDay: window(20, resetsAt: now + 90 * hour))
        readout.update(limits: resumed, readings: ["five_hour": climb([45, 50, 55, 60], resetsAt: now + hour)], now: now)
        XCTAssertTrue(readout.capsule.toolTip?.contains("Stops ≈ 14:40") == true)
        // A fresher file reading not logged yet (the first response after /clear) is what's shown.
        let fresher = ClaudeUsageLimits(fiveHour: window(63, resetsAt: now + hour, reportedAt: now), sevenDay: window(20, resetsAt: now + 90 * hour))
        readout.update(limits: fresher, readings: ["five_hour": climb([45, 50, 55, 60], resetsAt: now + hour).map {
            QuotaReading(time: $0.time - 60, usedPercent: $0.usedPercent, resetsAt: $0.resetsAt)
        }], now: now)
        XCTAssertEqual(readout.limits.first { $0.length == 5 * hour }?.latest.usedPercent, 63)
        let full = ClaudeUsageLimits(fiveHour: window(100, resetsAt: now + hour, reportedAt: now), sevenDay: window(20, resetsAt: now + 90 * hour))
        readout.update(limits: full, readings: ["five_hour": climb([45, 50, 55, 60], resetsAt: now + hour).map {
            QuotaReading(time: $0.time - 60, usedPercent: $0.usedPercent, resetsAt: $0.resetsAt)
        }], now: now)
        XCTAssertEqual(readout.limits.first { $0.length == 5 * hour }?.forecast, .reached, "shown full is full")
        XCTAssertEqual(readout.standings.first?.outlook, .out)
        XCTAssertEqual(readout.capsule.content.agents.map(\.phrase), ["back 15:00"])

        readout.update(codex: CodexRateLimits(primary: .init(usedPercent: 4, minutes: 10_080, resetsAt: now + hour), reportedAt: now), now: now)
        XCTAssertEqual(readout.capsule.content.agents.map(\.name), ["Claude", "Codex"])
        let spoken = readout.capsule.button.accessibilityLabel() ?? ""
        XCTAssertTrue(spoken.hasPrefix("Plan limits. Claude · 5-hour window, 0% left."), spoken)
        XCTAssertTrue(spoken.contains("Codex · week, 96% left"), spoken)
    }

    /// A press (or VoiceOver's) opens the panel: the answer first, then each
    /// agent with its leading limit, its others behind a press, and the
    /// Usage window.
    @MainActor
    func testPanelAnswersThenListsEachAgentAndOpensTheUsageWindow() throws {
        let readout = TitleBarReadout()
        readout.calendar = utc
        var presented = 0
        readout.presentPopover = { _, _ in presented += 1 }
        var usageOpened = 0
        readout.onShowUsage = { usageOpened += 1 }
        let claude = ClaudeUsageLimits(fiveHour: window(60, resetsAt: now + hour), sevenDay: window(20, resetsAt: now + 90 * hour))
        readout.update(limits: claude, readings: ["five_hour": climb([45, 50, 55, 60], resetsAt: now + hour)], now: now)
        readout.update(codex: CodexRateLimits(primary: .init(usedPercent: 12, minutes: 300, resetsAt: now + 3 * hour), reportedAt: now - 60), now: now)
        readout.update(running: [.claude, .agy])

        XCTAssertTrue(readout.capsule.button.accessibilityPerformPress())
        XCTAssertEqual(presented, 1)
        // The same words keep the same views.
        let scroll = try XCTUnwrap(readout.popoverContent.view as? NSScrollView)
        let stack = try XCTUnwrap(scroll.documentView?.subviews.first as? NSStackView)
        let firstRow = try XCTUnwrap(stack.arrangedSubviews.first)
        readout.togglePopover()
        XCTAssertTrue(stack.arrangedSubviews.first === firstRow)
        let texts = readout.popoverContent.texts
        for expected in [
            "⚠︎ Claude may pause for 20m", "Window", "Resets", "Left",
            "Claude Code", "5h · Stops ≈ 14:40", "40%", "15:00",
            "Codex", "88%", "5h", "17:00", "Antigravity", "No data"
        ] {
            XCTAssertTrue(texts.contains(expected), "\(expected) in \(texts)")
        }
        XCTAssertFalse(texts.contains("7d"), "its other limit waits for a press")
        func labels(in view: NSView) -> [NSTextField] { ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(labels) }
        XCTAssertEqual(
            labels(in: readout.popoverContent.view).first { $0.stringValue == "Claude Code" }?.isAccessibilityElement(), false,
            "the row's button says it: VoiceOver doesn't read it twice"
        )
        func buttons(in view: NSView) -> [NiruxButton] { ((view as? NiruxButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons) }
        func row(_ action: String) throws -> NiruxButton {
            try XCTUnwrap(buttons(in: readout.popoverContent.view).first { $0.accessibilityLabel()?.hasSuffix("\(action) its other limits") == true })
        }
        let toggle = try row("Show")
        XCTAssertTrue(toggle.toolTip?.contains("Resets at 15:00 (in 1h)") == true)
        XCTAssertTrue(firstRow.subviews.contains { $0.toolTip?.contains("Codex has room for the next task.") == true })
        XCTAssertFalse(texts.contains { $0.contains("Resets at") || $0.contains("has room") })
        toggle.performClick(nil)
        XCTAssertTrue(readout.popoverContent.texts.contains("7d"))
        XCTAssertTrue(readout.popoverContent.texts.contains("80%"))
        XCTAssertTrue(try row("Hide") === toggle, "shown in place: VoiceOver stays on the button it pressed")
        toggle.performClick(nil)
        XCTAssertFalse(readout.popoverContent.texts.contains("7d"))

        let usage = try XCTUnwrap(buttons(in: readout.popoverContent.view).first { $0.title == "Usage…" })
        usage.performClick(nil)
        XCTAssertEqual(usageOpened, 1)
        // The click that closed the transient popover doesn't open it again.
        readout.popoverDidClose(Notification(name: NSPopover.didCloseNotification))
        XCTAssertTrue(readout.capsule.button.accessibilityPerformPress())
        XCTAssertEqual(presented, 2)

        let holding = try XCTUnwrap(QuotaLimit(agent: .claude, length: 5 * hour, readings: climb([52.5, 55, 57.5, 60], resetsAt: now + hour), now: now))
        XCTAssertEqual(QuotaBalance.limit(holding, now: now, calendar: utc).timing, "Resets at 15:00 (in 1h) · ≈ 10% left at reset")
        let calm = PlanVerdict(PlanStanding.all(limits: [holding], agy: nil, running: [], now: now, calendar: utc), now: now, calendar: utc)
        XCTAssertEqual(calm.title, "You can keep working")
        XCTAssertNil(calm.advice)
        XCTAssertEqual(PlanVerdict([], now: now, calendar: utc).title, "No reading yet")
    }

    /// The tasks spending Claude's session, each with its actions, as what
    /// to do while Claude stops before its reset; an action goes out with
    /// its task.
    @MainActor
    func testPanelListsWhatSpendsTheSessionWithItsActions() throws {
        let readout = TitleBarReadout()
        readout.calendar = utc
        readout.presentPopover = { _, _ in }
        let row = QuotaBurnRow(
            workspaceID: "task-1", title: "Search index rewrite", share: 0.64, points: 7.2, tokens: 2.4e6,
            cause: "Each message rereads 612k · 6 subagents", actions: [.compactAtTurnEnd(column: UUID()), .contextOffer(.freshStart, column: UUID())]
        )
        var askedWith: [QuotaReading]?
        readout.burnRows = { readings in
            askedWith = readings
            return [row]
        }
        var taken: [String] = []
        readout.onBurnAction = { id, action in taken.append("\(id) \(action.title)") }
        readout.update(limits: ClaudeUsageLimits(fiveHour: window(60, resetsAt: now + hour)), now: now)
        readout.togglePopover()
        XCTAssertTrue(readout.popoverContent.texts.contains("Claude Code · 30 min"))
        let readings = climb([45, 50, 55, 60], resetsAt: now + hour)
        readout.update(limits: ClaudeUsageLimits(fiveHour: window(60, resetsAt: now + hour)), readings: ["five_hour": readings], now: now)
        XCTAssertTrue(readout.capsule.button.accessibilityPerformPress())
        XCTAssertEqual(askedWith, readings, "calibrated on the 5-hour readings")
        let texts = readout.popoverContent.texts
        for expected in ["Claude Code · 30 min", "Search index rewrite", "Share", "64%", "Compact at turn end", "Fresh start"] {
            XCTAssertTrue(texts.contains(expected), "\(expected) in \(texts)")
        }
        XCTAssertFalse(texts.contains { $0.contains("weighted tokens") || $0.contains("rereads") })
        func hasDetail(_ view: NSView) -> Bool {
            view.toolTip?.contains("2.4M weighted tokens · ≈ 7% of the 5-hour limit · Each message rereads 612k · 6 subagents") == true
                || view.subviews.contains(where: hasDetail)
        }
        XCTAssertTrue(hasDetail(readout.popoverContent.view))
        func buttons(in view: NSView) -> [NiruxButton] { ((view as? NiruxButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons) }
        try XCTUnwrap(buttons(in: readout.popoverContent.view).first { $0.title == "Compact at turn end" }).performClick(nil)
        XCTAssertEqual(taken, ["task-1 Compact at turn end"])

        // Antigravity already out comes first: the list is no advice for it.
        readout.update(agy: .init(buckets: [.init(group: "Gemini Models", window: "5h", fraction: 0, resetsAt: now + hour)], reportedAt: now), now: now)
        readout.togglePopover()
        XCTAssertEqual(PlanVerdict(readout.standings, now: now, calendar: utc).agent, .agy)
        XCTAssertTrue(readout.popoverContent.texts.contains("0%"))
        XCTAssertTrue(readout.popoverContent.texts.contains("Claude Code · 30 min"), "\(readout.popoverContent.texts)")
    }

    /// Once per window: "full by" 20 minutes or more ahead, then "full";
    /// nothing while the setting is off; the top spender's compaction rides
    /// along; one held back while Nirux is active comes once it isn't; a
    /// relaunch within the window posts nothing again.
    @MainActor
    func testTheAlerterPostsOncePerWindowWithTheTopSpender() throws {
        var posted: [QuotaAlerter.Notice] = []
        var enabled = false
        var active = false
        let column = UUID()
        let burner = QuotaBurnRow(
            workspaceID: "task-1", title: "Search index rewrite", share: 0.64, points: 7, tokens: 2e6,
            cause: "Each message rereads 612k", actions: [.compactAtTurnEnd(column: column)]
        )
        let store = QuotaAlertStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("quota-alerts-\(UUID().uuidString).json"))
        defer { try? FileManager.default.removeItem(at: store.url) }
        var burnerReads = 0
        func alerter() -> QuotaAlerter {
            QuotaAlerter(isEnabled: { enabled }, burner: {
                burnerReads += 1
                return burner
            }, post: { notice in
                guard !active else { return false }
                posted.append(notice())
                return true
            }, store: store)
        }
        let alerts = alerter()
        func limit(_ used: [Double], resetsAt: TimeInterval) throws -> QuotaLimit {
            try XCTUnwrap(QuotaLimit(agent: .claude, length: 5 * hour, readings: climb(used, resetsAt: resetsAt), now: now))
        }
        // A point a minute from 60 %: full by 14:40, 20 minutes before its reset at 15:00.
        alerts.check([try limit([45, 50, 55, 60], resetsAt: now + hour)], now: now, calendar: utc)
        XCTAssertEqual(posted, [], "off")
        XCTAssertEqual(alerts.sent.count, 1, "handled while off: the setting isn't read again this window")
        enabled = true
        alerts.check([try limit([45, 50, 55, 60], resetsAt: now + hour + 40)], now: now, calendar: utc)
        XCTAssertEqual(posted, [], "a reset reported 40 s later is the same window")

        let nextWindow = try limit([45, 50, 55, 60], resetsAt: now + hour + 10 * 60)
        active = true
        alerts.check([nextWindow], now: now, calendar: utc)
        XCTAssertEqual(posted, [], "held back while Nirux is the active app")
        XCTAssertEqual(burnerReads, 0, "nothing built for a notice that can't go out")
        active = false
        alerts.check([nextWindow], now: now, calendar: utc)
        alerts.check([nextWindow], now: now, calendar: utc)
        XCTAssertEqual(posted, [QuotaAlerter.Notice(
            title: "Claude’s 5-hour window will be full by 14:40",
            body: "Then it resets at 15:10 (in 1h 10m). “Search index rewrite” spends the most: each message rereads 612k.",
            workspaceID: "task-1", compactColumn: column
        )], "once Nirux is in the background, then once per window")
        alerter().check([nextWindow], now: now, calendar: utc)
        XCTAssertEqual(posted.count, 1, "relaunched within the window: not again")

        // Under 20 minutes ahead: no alert; full: one more.
        XCTAssertEqual(QuotaAlert.due([try limit([45, 50, 55, 60], resetsAt: now + 50 * 60)], sent: [:]), [])
        alerts.check([try limit([90, 95, 100], resetsAt: now + hour)], now: now, calendar: utc)
        XCTAssertEqual(posted.last?.title, "Claude’s 5-hour window is full")
        XCTAssertEqual(posted.count, 2)
        alerts.check([], now: now + 2 * hour, calendar: utc)
        XCTAssertEqual(store.load(), [:], "windows past their reset are dropped")
    }

    func testAQueuedCompactWaitsForRestAndYieldsToADraft() {
        XCTAssertEqual(QueuedCompact.of(nil), .drop, "its claude left")
        XCTAssertEqual(QueuedCompact.of(LeadHoldings(isBusy: true)), .wait)
        XCTAssertEqual(QueuedCompact.of(LeadHoldings(hasDialog: true)), .wait)
        XCTAssertEqual(QueuedCompact.of(LeadHoldings(hasQuestion: true)), .wait)
        XCTAssertEqual(QueuedCompact.of(LeadHoldings(isBusy: true, hasDraft: true)), .wait, "typed ahead: it may be sent before the turn ends")
        XCTAssertEqual(QueuedCompact.of(LeadHoldings(hasDraft: true)), .yield, "at rest, the user's words win")
        XCTAssertEqual(QueuedCompact.of(LeadHoldings()), .send)
    }

    /// A ring per agent that reported or runs in Nirux, and no other;
    /// Antigravity's is the lowest limit of a model group still open.
    @MainActor
    func testRingsShowOnlyAgentsReadOrRunning() throws {
        let readout = TitleBarReadout()
        readout.calendar = utc
        func shown() -> [String] {
            readout.capsule.content.agents.map { [$0.name, $0.phrase].compactMap { $0 }.joined(separator: " ") }
        }
        readout.update(limits: .init(sevenDay: window(100, resetsAt: now + 52 * hour)), now: now)
        readout.update(codex: .init(secondary: .init(usedPercent: 4, minutes: 10080, resetsAt: now + hour), reportedAt: now), now: now)
        XCTAssertEqual(shown(), ["Claude back Mon 18:00", "Codex 96% left"])
        XCTAssertEqual(readout.capsule.content.agents.map(\.ring.tone), [.out, .calm])
        XCTAssertEqual(readout.capsule.content.agents.map(\.ring.share), [0, 0.96])

        let groups = AgyQuota(buckets: [
            .init(group: "Gemini Models", window: "weekly", fraction: 0.94, resetsAt: now + hour),
            .init(group: "Claude and GPT models", window: "5h", fraction: 0, resetsAt: now + hour),
            .init(group: "Claude and GPT models", window: "weekly", fraction: 0.6, resetsAt: now + 52 * hour)
        ], reportedAt: now)
        readout.update(agy: groups, now: now)
        XCTAssertEqual(shown().last, "agy 94% left", "a full window closes its model group, not Antigravity")
        XCTAssertEqual(readout.standings.last?.outlook, .fine)
        XCTAssertEqual(
            readout.standings.last?.balances.map(\.name),
            ["Gemini Models · week", "Claude and GPT models · 5h", "Claude and GPT models · week"]
        )
        readout.presentPopover = { _, _ in }
        readout.togglePopover()
        func rings(in view: NSView) -> [QuotaRingView] { ((view as? QuotaRingView).map { [$0] } ?? []) + view.subviews.flatMap(rings) }
        XCTAssertEqual(rings(in: readout.popoverContent.view).map(\.ring.share), [0, 0.96, 0.94])
        let details = readout.popoverContent.texts
        XCTAssertTrue(details.contains("⚠︎ Claude is back Mon 18:00"), "\(details)")
        XCTAssertTrue(details.contains("7d"))
        XCTAssertTrue(details.contains("Mon 18:00"))
        XCTAssertTrue(details.contains("5h · Claude and GPT models"), "the closed group shows without a press")
        XCTAssertTrue(details.contains("15:00"), "\(details)")
        XCTAssertFalse(details.contains("7d · Claude and GPT models"))
        func buttons(in view: NSView) -> [NiruxButton] { ((view as? NiruxButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons) }
        try XCTUnwrap(buttons(in: readout.popoverContent.view).first {
            $0.accessibilityLabel()?.hasPrefix("Antigravity") == true
        }).performClick(nil)
        XCTAssertTrue(readout.popoverContent.texts.contains("7d · Claude and GPT models"))
        XCTAssertTrue(readout.popoverContent.texts.contains("60%"))
        XCTAssertTrue(readout.popoverContent.texts.contains("5h · Claude and GPT models"))

        // Every reading's window is over: nothing to show, and no room taken.
        readout.update(limits: nil, now: now + hour)
        XCTAssertEqual(shown(), [])
        XCTAssertFalse(readout.isShowing)
        XCTAssertEqual(readout.view.frame.width, 0)
        readout.update(running: [.claude, .grok])
        XCTAssertEqual(shown(), ["Claude No data"], "running, it waits for its reading; Grok reports no plan limit")
        XCTAssertEqual(readout.capsule.content.agents.map(\.ring.tone), [.faint])
        XCTAssertEqual(readout.capsule.toolTip, "Claude: no reading yet.")
        XCTAssertTrue(readout.isShowing)
        readout.update(limits: nil, enabled: false, now: now + hour)
        XCTAssertFalse(readout.isShowing)
        XCTAssertEqual(readout.view.frame.width, 0)
    }
}
