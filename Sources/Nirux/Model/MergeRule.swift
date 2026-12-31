import Foundation

/// Rights to merge given until a moment, on a card the user opens (docs/design/agreements.md, "The rule";
/// Specs/Agreements/Rule.tla).
struct MergeRule: Equatable {
    /// What opens it: "Always…", or "full autonomy" typed to an agent, until the morning.
    enum Way: String { case always, morning }

    static let kind = "rule"
    /// Those in a row that the right would have spared the user, before Nirux offers it.
    static let yeses = 3
    static let days = 30
    /// The yeses in a row are within this too.
    static let lifetime = TimeInterval(days) * 24 * 3600
    static let morningHour = 9
    /// The words come at least this long before the morning they are about: at 7:00, the next day's.
    static let shortestNight: TimeInterval = 4 * 3600

    let rights: [MergeRight]
    /// On the minute, as its card says it.
    let end: Date
    let way: Way

    init(_ rights: [MergeRight], until end: Date, by way: Way = .always) {
        self.rights = rights
        self.end = Date(timeIntervalSince1970: (end.timeIntervalSince1970 / 60).rounded(.down) * 60)
        self.way = way
    }

    static func morning(after now: Date, in calendar: Calendar = .current) -> Date? {
        calendar.nextDate(after: now + shortestNight - 1, matching: DateComponents(hour: morningHour, minute: 0, second: 0), matchingPolicy: .nextTime)
    }

    /// Nil for what no card of Nirux's asked.
    init?(_ ask: Ask, _ lines: [String]) {
        guard ask.subject.kind == Self.kind, let end = ask.option.flatMap(TimeInterval.init) else { return nil }
        let way: Way = ask.lines.contains { $0.hasSuffix(Self.morningMark) } ? .morning : .always
        self.init(
            lines.compactMap { MergeRight(rawValue: $0.replacingOccurrences(of: Self.morningMark, with: "")) },
            until: Date(timeIntervalSince1970: end), by: way
        )
    }

    private static let morningMark = "@morning"

    /// Another for each way: a Not Now to one is none to the other.
    func line(_ right: MergeRight) -> String { right.rawValue + (way == .morning ? Self.morningMark : "") }

    static func subject(ofSpace spaceID: String) -> Ask.Subject { .init(kind: kind, scope: spaceID) }

    /// `merges`: what the user would not have been asked about.
    func card(
        _ values: SetupSetting.Values, sparing merges: [String], inSpace spaceID: String, named space: String, at now: Date
    ) -> AskCard {
        let known = SetupSetting.named(inSpace: spaceID)
        let spared = merges.isEmpty ? "" : " With it, you wouldn’t have been asked about "
            + merges.formatted(.list(type: .and).locale(Locale(identifier: "en_US"))) + "."
        return AskCard(
            subject: Self.subject(ofSpace: spaceID), option: String(Int(end.timeIntervalSince1970)), verb: "could merge without asking",
            question: "Merge without asking in “\(space)”, until \(way == .always ? Self.day(end) : Self.time(end, from: now))?",
            text: way == .always ? "Until \(Self.time(end)), or until you turn it off in Space Settings › Lead.\(spared)"
                : "What waits for your click and can go does so at once. What the queue would warn you of, and what you said no to, still "
                    + "waits for you. You can turn it off in Space Settings › Lead.",
            lines: rights.compactMap { right in
                known[right.rawValue].map { setting in
                    AskCard.Line(
                        id: line(right), thing: line(right), title: setting.title, detail: setting.gives(.flag(true), values),
                        warnings: setting.warnings(.flag(true), values), startsTicked: right != .leadSkipsLocalReview,
                        needs: right == .leadSkipsLocalReview && rights.contains(.leadStartsQueue) ? line(.leadStartsQueue) : nil
                    )
                }
            },
            yes: "Allow"
        )
    }

    static func day(_ date: Date) -> String { date.formatted(.dateTime.month(.wide).day()) }

    static func time(_ date: Date) -> String { date.formatted(.dateTime.month(.wide).day().hour().minute()) }

    /// The day too, when it isn't that of `now`.
    static func time(_ date: Date, from now: Date) -> String {
        Calendar.current.isDate(date, inSameDayAs: now) ? date.formatted(date: .omitted, time: .shortened) : time(date)
    }

    /// Beside the switch of a right that has an end, or had one.
    static func state(until end: Date, at now: Date) -> String? {
        end > now ? "On until \(time(end)). To keep it on for good, turn it off, then on again."
            : now.timeIntervalSince(end) < endIsNews ? "It was on until \(time(end))." : nil
    }

    private static let endIsNews: TimeInterval = 7 * 24 * 3600
}

/// "Always…", on the row of the agent whose merges the user keeps agreeing to.
struct SidebarRuleOffer: Hashable {
    let right: MergeRight
    let yeses: Int
    /// When the rule before it ended.
    let ended: Date?

    var line: String {
        ended.map { "Merging without asking ended on \(MergeRule.day($0))" } ?? "You said yes \(yeses) times in a row"
    }
}
