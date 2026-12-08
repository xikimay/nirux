import Foundation
import os

/// A kept agent's next wake (wake_me): at `at`, Nirux types `reason` into
/// its prompt. It notes one at a time; "every morning" is tomorrow
/// morning noted again at each wake.
public struct AgentWake: Codable, Hashable, Sendable {
    /// Epoch seconds.
    public var at: TimeInterval
    public var reason: String
    /// The column that noted it, by its agent's UUID: the wake goes there.
    public var agentUUID: String?
    /// The user chose Wake Now: it goes as soon as its prompt is free,
    /// whatever its time, the week budget, the day's wakes or a failure.
    public var byUser: Bool
    /// The last write that failed, and why: tried again
    /// `retryAfter` later, the row saying it meanwhile.
    public var failure: Failure?

    public struct Failure: Codable, Hashable, Sendable {
        public var at: TimeInterval
        public var why: String

        public init(at: TimeInterval, why: String) {
            self.at = at
            self.why = why
        }
    }

    public init(at: TimeInterval, reason: String, agentUUID: String? = nil, byUser: Bool = false, failure: Failure? = nil) {
        self.at = at
        self.reason = reason
        self.agentUUID = agentUUID
        self.byUser = byUser
        self.failure = failure
    }

    /// A wake is a rest, not a timer.
    public static let shortestRest: TimeInterval = 15 * 60
    public static let longestRest: TimeInterval = 366 * 86_400
    public static let maxReasonLength = 120
    /// Written this long past its time, it was missed (Nirux closed, the
    /// Mac asleep, the wake held): its line says so.
    public static let lateAfter: TimeInterval = 5 * 60
    public static let retryAfter: TimeInterval = 15 * 60
    /// The most wakes an agent takes by itself in a local day: past it, a
    /// wake waits for the user.
    public static let dailyCap = 30
}

// MARK: - Noting it

extension AgentWake {
    public enum Refusal: Error, Hashable, Sendable {
        case unreadableTime
        /// A local time the clocks skip (summer time starts).
        case skippedTime
        case past
        case tooSoon(earliest: TimeInterval)
        case tooFar
        case noReason
        case longReason

        /// What wake_me answers: why, and nothing was noted.
        public func message(now: TimeInterval, timeZone: TimeZone) -> String {
            let why = switch self {
            case .unreadableTime:
                "at must be a date and a time: 2026-12-12T09:00 in your local time (\(timeZone.identifier)), "
                    + "or with an offset, 2026-12-12T08:00:00Z."
            case .skippedTime:
                "That time doesn't exist in \(timeZone.identifier): the clocks skip it that day. Pick another."
            case .past:
                "That time has passed: it is \(AgentWake.stamp(now, timeZone: timeZone)) now."
            case .tooSoon(let earliest):
                "A wake is at least 15 minutes away: \(AgentWake.stamp(earliest, timeZone: timeZone)) or later."
            case .tooFar:
                "That is more than a year away."
            case .noReason:
                "reason is empty: say in a few words what the wake is for. Nirux types it into your prompt and shows it on your row."
            case .longReason:
                "reason is over \(AgentWake.maxReasonLength) characters: a few words, your notes hold the rest."
            }
            return why + " Nothing was noted."
        }
    }

    /// wake_me's `at` and `reason`, read at `now`, for the column of
    /// `agentUUID`: a local time is in `timeZone`. The reason is kept
    /// as one line of visible characters (`AgentText.clean`).
    public static func noted(
        at text: String, reason: String, now: TimeInterval, timeZone: TimeZone, agentUUID: String? = nil
    ) -> Result<AgentWake, Refusal> {
        let at: TimeInterval
        switch time(text, timeZone: timeZone) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let time): at = time
        }
        if at <= now { return .failure(.past) }
        if at - now < shortestRest { return .failure(.tooSoon(earliest: now + shortestRest)) }
        if at - now > longestRest { return .failure(.tooFar) }
        guard let words = AgentText.clean(reason, maxLength: 4 * maxReasonLength) else { return .failure(.noReason) }
        if words.unicodeScalars.count > maxReasonLength { return .failure(.longReason) }
        return .success(AgentWake(at: at, reason: words, agentUUID: agentUUID))
    }

    /// A date and a time to the minute or the second, `T` or a space
    /// between, with an offset or `Z`, else in `timeZone`: there, a time
    /// that happens twice (the clocks go back) is its first, one the clocks
    /// skip is refused.
    static func time(_ text: String, timeZone: TimeZone) -> Result<TimeInterval, Refusal> {
        let utc = TimeZone(identifier: "UTC")!
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = utc
        formatter.isLenient = false
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        for separator in ["'T'", " "] {
            for seconds in [":ss", ""] {
                for zone in ["XXXXX", ""] {
                    formatter.dateFormat = "yyyy-MM-dd" + separator + "HH:mm" + seconds + zone
                    guard let date = formatter.date(from: trimmed) else { continue }
                    if !zone.isEmpty { return .success(date.timeIntervalSince1970) }
                    let fields: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute, .second]
                    var written = Calendar(identifier: .gregorian), local = Calendar(identifier: .gregorian)
                    written.timeZone = utc
                    local.timeZone = timeZone
                    let wanted = written.dateComponents(fields, from: date)
                    guard let first = local.date(from: wanted), local.dateComponents(fields, from: first) == wanted else {
                        return .failure(.skippedTime)
                    }
                    return .success(first.timeIntervalSince1970)
                }
            }
        }
        return .failure(.unreadableTime)
    }
}

// MARK: - Writing it

extension AgentWake {
    /// The agent the wake is for, as Nirux reads it now.
    public struct Agent: Hashable, Sendable {
        public enum Terminal: Hashable, Sendable {
            /// Its Claude runs. `promptFree`: its turn over, no draft,
            /// dialog or question. `openedOnTheWake`: it started on this
            /// wake's words, from a start Nirux took for failed.
            case claude(promptFree: Bool, openedOnTheWake: Bool)
            /// Its Claude waits to be resumed (Nirux relaunched).
            case paused
            /// Its terminal exited.
            case exited
            /// The user's shell, or a program of theirs, in front: a launch
            /// would hang it up.
            case shell
        }

        public var terminal: Terminal
        /// Why a wake by itself waits for the user now (`AgentWake.hold`).
        public var hold: Hold?
        /// Its conversation went cold as a Lead's does, where its space
        /// starts those afresh (`ColdLead`).
        public var startsFresh: Bool

        public init(terminal: Terminal, hold: Hold?, startsFresh: Bool) {
            self.terminal = terminal
            self.hold = hold
            self.startsFresh = startsFresh
        }
    }

    /// Why a wake whose time came waits for the user.
    public enum Hold: Hashable, Sendable {
        /// Its task is past its space's week budget, not let pass.
        case overBudget
        /// Its agent woke by itself `dailyCap` times this local day.
        case dailyCap
    }

    /// Why a wake by itself waits for the user at `now`, if it does.
    /// `overBudget`: its task is past its space's week budget, not let
    /// pass. `wokeAt`: when its agent's wakes went (`counted`). The
    /// budget's comes first: it holds more than wakes and lasts past
    /// midnight.
    public static func hold(overBudget: Bool, wokeAt: [TimeInterval], now: TimeInterval, timeZone: TimeZone) -> Hold? {
        if overBudget { return .overBudget }
        return sameDay(wokeAt, as: now, timeZone: timeZone).count >= dailyCap ? .dailyCap : nil
    }

    /// `wokeAt` once this wake went at `now`: with it, among its local
    /// day's, unless the user sent it (Wake Now, Continue).
    public func counted(in wokeAt: [TimeInterval], at now: TimeInterval, timeZone: TimeZone) -> [TimeInterval] {
        byUser ? wokeAt : Self.sameDay(wokeAt, as: now, timeZone: timeZone) + [now]
    }

    /// The same once a process launched with `arguments` proved to have
    /// opened on it (`opens`): the words it opened on say who sent it.
    public func counted(
        in wokeAt: [TimeInterval], openedWith arguments: [String], at now: TimeInterval, timeZone: TimeZone
    ) -> [TimeInterval] {
        var sent = self
        sent.byUser = arguments.contains { $0.contains(Self.userOpening) }
        return sent.counted(in: wokeAt, at: now, timeZone: timeZone)
    }

    private static func sameDay(_ times: [TimeInterval], as now: TimeInterval, timeZone: TimeZone) -> [TimeInterval] {
        let calendar = calendar(in: timeZone)
        let day = Date(timeIntervalSince1970: now)
        return times.filter { calendar.isDate(Date(timeIntervalSince1970: $0), inSameDayAs: day) }
    }

    public enum Step: Hashable, Sendable {
        /// Not its time.
        case sleep
        /// Its last write failed a moment ago.
        case retryLater
        /// Its time, held for the user (`Hold`): until they let it go, or
        /// the week or the day moves on.
        case hold
        /// Its time, its prompt not free: a draft, a dialog, a turn.
        case wait
        /// Its time, its terminal the user's: Wake Now starts Claude there.
        case waitForClaude
        /// Resume its conversation: the wake goes in at its free prompt.
        case resume
        /// A start Nirux took for failed opened on it: it went in.
        case spent
        /// Type it now: into its conversation, or a new one (`fresh`);
        /// `late`: missed.
        case write(fresh: Bool, late: Bool)
    }

    /// Whether anything is read for it at `now`: its time came, and its
    /// last failure is `retryAfter` old; Wake Now's at once.
    public func isDue(now: TimeInterval) -> Bool {
        byUser || (now >= at && (failure.map { now - $0.at >= Self.retryAfter } ?? true))
    }

    /// What Nirux does with the wake at `now`.
    public func step(_ agent: Agent, now: TimeInterval) -> Step {
        guard isDue(now: now) else { return now < at ? .sleep : .retryLater }
        if case .claude(_, openedOnTheWake: true) = agent.terminal { return .spent }
        if !byUser, agent.hold != nil { return .hold }
        let late = !byUser && now - at >= Self.lateAfter
        switch agent.terminal {
        case .claude(let promptFree, _): return promptFree ? .write(fresh: agent.startsFresh, late: late) : .wait
        case .paused: return agent.startsFresh ? .write(fresh: true, late: late) : .resume
        case .exited: return .write(fresh: true, late: late)
        case .shell: return byUser ? .write(fresh: true, late: false) : .waitForClaude
        }
    }

    /// Whether a process launched with `arguments` opened on this wake:
    /// its prompt, whichever words, names its time and its reason.
    public func opens(_ arguments: [String], timeZone: TimeZone) -> Bool {
        let noted = Self.stamp(at, timeZone: timeZone)
        return arguments.contains { $0.contains(noted) && $0.contains("for: \(reason).") }
    }

    /// What Nirux types into its prompt.
    public func prompt(now: TimeInterval, timeZone: TimeZone) -> String {
        let noted = Self.stamp(at, timeZone: timeZone)
        let opening = if byUser {
            "\(Self.userOpening) You had asked to wake on \(noted) for: \(reason)."
        } else if now - at >= Self.lateAfter {
            "[Nirux] You asked to wake on \(noted) for: \(reason). Nirux was closed, the Mac asleep or your wakes held then: "
                + "it is \(Self.stamp(now, timeZone: timeZone)) now."
        } else {
            "[Nirux] \(noted). You asked to wake for: \(reason)."
        }
        return opening + " Read your notes, then end on a question if the user is needed, or note your next wake with wake_me."
    }

    private static let userOpening = "[Nirux] The user wakes you now."

    private struct FormatterCache {
        var calendars: [TimeZone: Calendar] = [:]
        var stampFormatters: [TimeZone: DateFormatter] = [:]
    }

    private static let cache = OSAllocatedUnfairLock(uncheckedState: FormatterCache())

    private static func calendar(in timeZone: TimeZone) -> Calendar {
        cache.withLockUnchecked { state in
            if let kept = state.calendars[timeZone] { return kept }
            if state.calendars.count >= 16 { state.calendars.removeAll(keepingCapacity: true) }
            var created = Calendar(identifier: .gregorian)
            created.timeZone = timeZone
            state.calendars[timeZone] = created
            return created
        }
    }

    /// "Dec 12 at 09:00", for the agent: the same words on every Mac.
    public static func stamp(_ time: TimeInterval, timeZone: TimeZone) -> String {
        cache.withLockUnchecked { state in
            let formatter: DateFormatter
            if let kept = state.stampFormatters[timeZone] {
                formatter = kept
            } else {
                if state.stampFormatters.count >= 16 { state.stampFormatters.removeAll(keepingCapacity: true) }
                formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = timeZone
                formatter.dateFormat = "MMM d 'at' HH:mm"
                state.stampFormatters[timeZone] = formatter
            }
            return formatter.string(from: Date(timeIntervalSince1970: time))
        }
    }

    /// Where it stands, as its row says it.
    public enum State: Hashable, Sendable {
        /// Not its time: its agent sleeps.
        case next
        case waking
        /// Its terminal is the user's (`Agent.Terminal.shell`).
        case waitsForClaude
        case held(Hold)
        case failed(why: String)
    }

    /// `atShell`: its terminal is at the user's shell or a program of
    /// theirs.
    public func state(now: TimeInterval, hold: Hold?, atShell: Bool) -> State {
        if !byUser, now < at { return .next }
        // At their shell nothing tries a failed wake again: Wake Now does.
        if let failure, !atShell { return .failed(why: failure.why) }
        if byUser { return .waking }
        // The day's Continue is Wake Now: at their shell, that line says
        // what it starts.
        if atShell, hold != .overBudget { return .waitsForClaude }
        return hold.map(State.held) ?? .waking
    }

    /// Its row's line: "Next: Dec 12 · prescription renewal".
    public func line(now: TimeInterval, hold: Hold?, atShell: Bool, timeZone: TimeZone, locale: Locale) -> String {
        line(state(now: now, hold: hold, atShell: atShell), when: when(now: now, timeZone: timeZone, locale: locale))
    }

    /// `line` for a state and a day already read (`when`).
    public func line(_ state: State, when: @autoclosure () -> String) -> String {
        switch state {
        case .next: "Next: \(when()) · \(reason)"
        case .waking: "Wake waits · prompt busy"
        case .waitsForClaude: "Wake is due · Claude is closed"
        case .held(.overBudget): "Needs you · over budget"
        case .held(.dailyCap): "Needs you · \(Self.dailyCap) wakes today"
        case .failed(let why): "Wake failed · \(why)"
        }
    }

    /// When, on its row: the time today, the weekday and time within the
    /// week, else the day ("Dec 12").
    public func when(now: TimeInterval, timeZone: TimeZone, locale: Locale) -> String {
        Self.when(at, now: now, timeZone: timeZone, locale: locale)
    }

    /// The same for any `time`, ahead or past: the weekday within a week either way.
    public static func when(_ time: TimeInterval, now: TimeInterval, timeZone: TimeZone, locale: Locale) -> String {
        let days = abs(Self.days(from: now, to: time, timeZone: timeZone))
        // Not kept: no test shows a locale's == tells the user's own clock
        // settings apart.
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate(days == 0 ? "jjmm" : days < 7 ? "EEEjjmm" : "MMMd")
        return formatter.string(from: Date(timeIntervalSince1970: time))
    }

    /// The local days from `now`'s to `time`'s: 0 the same day, negative before it.
    public static func days(from now: TimeInterval, to time: TimeInterval, timeZone: TimeZone) -> Int {
        let calendar = Self.calendar(in: timeZone)
        let (today, day) = (calendar.startOfDay(for: Date(timeIntervalSince1970: now)), calendar.startOfDay(for: Date(timeIntervalSince1970: time)))
        return calendar.dateComponents([.day], from: today, to: day).day ?? 0
    }
}
