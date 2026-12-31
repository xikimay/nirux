import Foundation

/// Rights to merge given until a moment, on a card the user opens (docs/design/agreements.md, "The rule";
/// Specs/Agreements/Rule.tla).
struct MergeRule: Equatable {
    static let kind = "rule"
    /// Those in a row that the right would have spared the user, before Nirux offers it.
    static let yeses = 3
    static let days = 30
    /// The yeses in a row are within this too.
    static let lifetime = TimeInterval(days) * 24 * 3600

    let rights: [MergeRight]
    /// On the minute, as its card says it.
    let end: Date

    init(_ rights: [MergeRight], until end: Date) {
        (self.rights, self.end) = (rights, Date(timeIntervalSince1970: (end.timeIntervalSince1970 / 60).rounded(.down) * 60))
    }

    /// Nil for what no card of Nirux's asked.
    init?(_ ask: Ask, _ lines: [String]) {
        guard ask.subject.kind == Self.kind, let end = ask.option.flatMap(TimeInterval.init) else { return nil }
        self.init(lines.compactMap(MergeRight.init), until: Date(timeIntervalSince1970: end))
    }

    static func subject(ofSpace spaceID: String) -> Ask.Subject { .init(kind: kind, scope: spaceID) }

    /// `merges`: what the user would not have been asked about.
    func card(_ values: SetupSetting.Values, sparing merges: [String], inSpace spaceID: String, named space: String) -> AskCard {
        let known = SetupSetting.named(inSpace: spaceID)
        let spared = merges.isEmpty ? "" : " With it, you wouldn’t have been asked about "
            + merges.formatted(.list(type: .and).locale(Locale(identifier: "en_US"))) + "."
        return AskCard(
            subject: Self.subject(ofSpace: spaceID), option: String(Int(end.timeIntervalSince1970)), verb: "could merge without asking",
            question: "Merge without asking in “\(space)”, until \(Self.day(end))?",
            text: "Until \(Self.time(end)), or until you turn it off in Space Settings › Lead.\(spared)",
            lines: rights.compactMap { right in
                known[right.rawValue].map { setting in
                    AskCard.Line(
                        id: right.rawValue, thing: right.rawValue, title: setting.title, detail: setting.gives(.flag(true), values),
                        warnings: setting.warnings(.flag(true), values)
                    )
                }
            },
            yes: "Allow"
        )
    }

    static func day(_ date: Date) -> String { date.formatted(.dateTime.month(.wide).day()) }

    static func time(_ date: Date) -> String { date.formatted(.dateTime.month(.wide).day().hour().minute()) }

    /// Beside the switch of a right that has an end, or had one.
    static func state(until end: Date, at now: Date) -> String {
        end > now ? "On until \(time(end)). To keep it on for good, turn it off, then on again." : "It was on until \(time(end))."
    }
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
