import Foundation

/// What a kept agent's last wake found, on its row: "Last: today 9:02 · Both quotes are in".
public struct AgentLast: Codable, Hashable, Sendable {
    /// When the wake went. Epoch seconds.
    public var at: TimeInterval
    public var state: State
    /// What the wake's turn found or did, as its status line says it; nil where it found nothing new, or no line came.
    public var words: String?

    public enum State: String, Codable, Sendable {
        /// The user hasn't had its row open since.
        case unread
        case read
        /// It found all as before: nothing to read.
        case nothingNew
    }

    /// How a wake's turn ended.
    public enum End: Hashable, Sendable {
        case said(String)
        case nothingNew
        /// No line came: the option is off, or the model didn't answer.
        case unknown
    }

    public init(at: TimeInterval, state: State, words: String? = nil) {
        self.at = at
        self.state = state
        self.words = words
    }

    /// What the row tells once a wake that went at `wokeAt` is over: its news; else the news of a wake before it,
    /// still unread; else that it found nothing new, or that it woke, which stays unread through later wakes.
    /// A wake before the one it tells already changes nothing (its answer came late).
    public static func after(_ last: AgentLast?, wokeAt: TimeInterval, end: End) -> AgentLast {
        if let last, wokeAt < last.at { return last }
        if case .said(let words) = end { return AgentLast(at: wokeAt, state: .unread, words: words) }
        guard let last, last.state == .unread else { return AgentLast(at: wokeAt, state: end == .nothingNew ? .nothingNew : .unread) }
        return last.words == nil ? AgentLast(at: wokeAt, state: .unread) : last
    }

    /// The user has its row open. True when that was news.
    @discardableResult
    public mutating func read() -> Bool {
        guard state == .unread else { return false }
        state = .read
        return true
    }

    public func line(now: TimeInterval, timeZone: TimeZone, locale: Locale) -> String {
        let when = AgentWake.when(at, now: now, timeZone: timeZone, locale: locale)
        let today = AgentWake.days(from: now, to: at, timeZone: timeZone) == 0
        let said = words ?? (state == .nothingNew ? "nothing new" : nil)
        return "Last: " + [today ? "today " + when : when, said].compactMap(\.self).joined(separator: " · ")
    }
}
