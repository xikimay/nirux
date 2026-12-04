import Foundation

/// A kept agent's next wake (wake_me): at `at`, Nirux types `reason` into
/// its prompt. It notes one at a time; "every morning" is tomorrow
/// morning noted again at each wake.
public struct AgentWake: Codable, Hashable, Sendable {
    /// Epoch seconds.
    public var at: TimeInterval
    public var reason: String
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

    public init(at: TimeInterval, reason: String, failure: Failure? = nil) {
        self.at = at
        self.reason = reason
        self.failure = failure
    }

    /// A wake is a rest, not a timer.
    public static let shortestRest: TimeInterval = 15 * 60
    public static let longestRest: TimeInterval = 366 * 86_400
    public static let maxReasonLength = 120
    /// Written this long past its time, it was missed (Nirux closed, the
    /// Mac asleep): its line says so.
    public static let lateAfter: TimeInterval = 5 * 60
    public static let retryAfter: TimeInterval = 15 * 60
}

// MARK: - Noting it

extension AgentWake {
    public enum Refusal: Error, Hashable, Sendable {
        case unreadableTime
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

    /// wake_me's `at` and `reason`, read at `now`: a local time is in
    /// `timeZone`.
    public static func noted(at text: String, reason: String, now: TimeInterval, timeZone: TimeZone) -> Result<AgentWake, Refusal> {
        guard let at = time(text, timeZone: timeZone) else { return .failure(.unreadableTime) }
        if at <= now { return .failure(.past) }
        if at - now < shortestRest { return .failure(.tooSoon(earliest: now + shortestRest)) }
        if at - now > longestRest { return .failure(.tooFar) }
        let words = reason.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        if words.isEmpty { return .failure(.noReason) }
        if words.count > maxReasonLength { return .failure(.longReason) }
        return .success(AgentWake(at: at, reason: words))
    }

    /// A date and a time to the minute or the second, `T` or a space
    /// between, with an offset or `Z`, else in `timeZone`.
    static func time(_ text: String, timeZone: TimeZone) -> TimeInterval? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.isLenient = false
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        for separator in ["'T'", " "] {
            for seconds in [":ss", ""] {
                for zone in ["XXXXX", ""] {
                    formatter.dateFormat = "yyyy-MM-dd" + separator + "HH:mm" + seconds + zone
                    if let date = formatter.date(from: trimmed) { return date.timeIntervalSince1970 }
                }
            }
        }
        return nil
    }
}

// MARK: - Writing it

extension AgentWake {
    /// The agent the wake is for, as Nirux reads it now.
    public struct Agent: Hashable, Sendable {
        /// Its Claude sits at a free prompt: its turn over, no draft, no
        /// dialog.
        public var promptFree: Bool
        /// No Claude runs in its terminal, or one waits to be resumed: a
        /// new conversation takes the wake.
        public var needsLaunch: Bool
        /// Its last turn's end; nil when Nirux didn't see it (a relaunch).
        public var restingSince: TimeInterval?
        /// Its task is past its space's week budget, not let pass.
        public var overBudget: Bool
        /// Its space starts a cold Lead afresh (`leadStartsFreshWhenCold`).
        public var startsFreshWhenCold: Bool

        public init(promptFree: Bool, needsLaunch: Bool, restingSince: TimeInterval?, overBudget: Bool, startsFreshWhenCold: Bool) {
            self.promptFree = promptFree
            self.needsLaunch = needsLaunch
            self.restingSince = restingSince
            self.overBudget = overBudget
            self.startsFreshWhenCold = startsFreshWhenCold
        }
    }

    public enum Step: Hashable, Sendable {
        /// Not its time.
        case sleep
        /// Its time, its prompt not free: a draft, a dialog, a turn.
        case wait
        /// Its time, its task past its week budget: until the user lets it
        /// pass or the week moves on.
        case hold
        /// Its last write failed a moment ago.
        case retryLater
        /// Type it now: into its conversation, or a new one (`fresh`) once
        /// it rested past Claude's hour-long cache; `late`: missed.
        case write(fresh: Bool, late: Bool)
    }

    /// What Nirux does with the wake at `now`. `byUser`: Wake Now, which
    /// neither waits for its time nor stops at the budget or a failure.
    public func step(_ agent: Agent, now: TimeInterval, byUser: Bool = false) -> Step {
        if !byUser {
            guard now >= at else { return .sleep }
            if agent.overBudget { return .hold }
            if let failure, now - failure.at < Self.retryAfter { return .retryLater }
        }
        let late = !byUser && now - at >= Self.lateAfter
        if agent.needsLaunch { return .write(fresh: true, late: late) }
        guard agent.promptFree else { return .wait }
        let cold = agent.restingSince.map { now - $0 >= UsageSummary.hourCacheLifetime } ?? true
        return .write(fresh: agent.startsFreshWhenCold && cold, late: late)
    }

    /// What Nirux types into its prompt.
    public func prompt(now: TimeInterval, byUser: Bool, timeZone: TimeZone) -> String {
        let noted = Self.stamp(at, timeZone: timeZone)
        let opening = if byUser {
            "[Nirux] The user wakes you now. You had asked to wake on \(noted) for: \(reason)."
        } else if now - at >= Self.lateAfter {
            "[Nirux] You asked to wake on \(noted) for: \(reason). Nirux was closed or the Mac asleep then: "
                + "it is \(Self.stamp(now, timeZone: timeZone)) now."
        } else {
            "[Nirux] \(noted). You asked to wake for: \(reason)."
        }
        return opening + " Read your notes, then end on a question if the user is needed, or note your next wake with wake_me."
    }

    /// "Dec 12 at 09:00", for the agent: the same words on every Mac.
    public static func stamp(_ time: TimeInterval, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "MMM d 'at' HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: time))
    }

    /// Where it stands, as its row says it.
    public enum State: Hashable, Sendable {
        /// Not its time: its agent sleeps.
        case next
        case waking
        case held
        case failed(why: String)
    }

    public func state(now: TimeInterval, overBudget: Bool) -> State {
        if now < at { return .next }
        if let failure { return .failed(why: failure.why) }
        return overBudget ? .held : .waking
    }

    /// Its row's line: "Next: Dec 12 · prescription renewal".
    public func line(now: TimeInterval, overBudget: Bool, timeZone: TimeZone, locale: Locale) -> String {
        switch state(now: now, overBudget: overBudget) {
        case .next: "Next: \(when(now: now, timeZone: timeZone, locale: locale)) · \(reason)"
        case .waking: "Waking · waits for a free prompt"
        case .held: "Wake held · past its week budget"
        case .failed(let why): "Wake failed · \(why)"
        }
    }

    /// When, on its row: the time today, the weekday and time within the
    /// week, else the day ("Dec 12").
    public func when(now: TimeInterval, timeZone: TimeZone, locale: Locale) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let date = Date(timeIntervalSince1970: at)
        let today = calendar.startOfDay(for: Date(timeIntervalSince1970: now))
        let days = calendar.dateComponents([.day], from: today, to: calendar.startOfDay(for: date)).day ?? 0
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate(days <= 0 ? "jjmm" : days < 7 ? "EEEjjmm" : "MMMd")
        return formatter.string(from: date)
    }
}
