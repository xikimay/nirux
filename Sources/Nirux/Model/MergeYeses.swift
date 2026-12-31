import Foundation

/// A merge queue's place: its project and the repository it merges into.
struct MergeQueueKey: Hashable {
    let projectID: String
    let repository: GitHubRepository
}

/// A line of a merge card: a pull request at the head it shows.
struct MergeVersion: Hashable, Sendable {
    static let kind = "merge"

    let number: Int
    let head: String

    init(number: Int, head: String) { (self.number, self.head) = (number, head) }

    init(_ entry: MergeQueue.ConfirmedEntry) { self.init(number: entry.number, head: entry.head) }

    /// Nil for what no card of Nirux's wrote.
    init?(line: String) {
        let parts = line.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, let number = Int(parts[0]), number > 0, let head = GitHub.objectID(String(parts[1])) else { return nil }
        (self.number, self.head) = (number, head)
    }

    var line: String { "\(number)@\(head)" }

    static func names(_ versions: [MergeVersion]) -> String {
        versions.map { "#\($0.number) at \(WorktreeCleanup.short($0.head))" }.joined(separator: ", ")
    }
}

/// The user's yeses of this run to merges, clicked or typed, until GitHub is
/// asked for the merge (docs/design/agreements.md, "The receipt";
/// Specs/Agreements/Receipts.tla).
struct MergeYeses {
    struct Yes {
        enum Stage {
            /// GitHub is read once more before a queue starts with it.
            case answering
            /// Nothing used it: it stands for its version, without another
            /// card, until the user's no.
            case standing
            /// A queue was given it.
            case lent
            /// That queue asked GitHub for the merge.
            case used
        }

        /// The version agreed to, then the queue's own updates of it.
        var heads: [String]
        /// Its card, with this line alone; nil: typed, to a question that
        /// warned of nothing.
        let card: AskCard?
        let isTyped: Bool
        /// Whose card it was, or who it was typed to; nil: no agent asked.
        let asker: Ask.Asker?
        /// Who else had this yes: whose card a typed one answered, or who the
        /// user said it to before.
        let cardAsker: Ask.Asker?
        /// Shared by all that one answer agreed to.
        let answer: String
        let at: TimeInterval
        var stage: Stage
    }

    private var yeses: [MergeQueueKey: [Int: Yes]] = [:]

    subscript(_ key: MergeQueueKey) -> [Int: Yes] { yeses[key] ?? [:] }

    /// Those an Undo may still be shown for.
    var unused: [MergeQueueKey: [Int: Yes]] {
        yeses.mapValues { $0.filter { $0.value.stage != .used } }.filter { !$0.value.isEmpty }
    }

    /// `card`: the one that showed them; nil: typed. Said again, a yes still
    /// covers what its card showed.
    mutating func note(
        _ versions: [MergeVersion], on card: AskCard?, by asker: Ask.Asker?, answering cardAsker: Ask.Asker? = nil, answer: String,
        at time: TimeInterval, as stage: Yes.Stage, in key: MergeQueueKey
    ) {
        for version in versions {
            var alone = card
            alone?.lines.removeAll { $0.id != version.line }
            let said = yeses[key]?[version.number].flatMap { yes in
                card == nil && stage == .standing && yes.stage == .standing && yes.heads.contains(version.head) ? yes : nil
            }
            let other = cardAsker ?? said.flatMap { $0.asker == asker ? $0.cardAsker : $0.asker }
            yeses[key, default: [:]][version.number] = Yes(
                heads: [version.head], card: alone ?? said?.card, isTyped: card == nil, asker: asker, cardAsker: other == asker ? nil : other,
                answer: answer, at: time, stage: stage
            )
        }
    }

    /// Nothing came of this answer yet.
    mutating func stand(_ answer: String, in key: MergeQueueKey) {
        move(to: .standing, in: key) { $1.answer == answer && $1.stage == .answering }
    }

    /// A queue starts or goes on with these; a yes to another head is over.
    mutating func lend(_ versions: [MergeVersion], to key: MergeQueueKey) {
        for version in versions {
            guard let yes = yeses[key]?[version.number] else { continue }
            if yes.heads.contains(version.head) {
                yeses[key]?[version.number]?.stage = .lent
            } else if yes.stage != .answering {
                yeses[key]?[version.number] = nil
            }
        }
    }

    /// GitHub is asked to merge these, their heads with the queue's own
    /// updates on top. `isRefused`: it said no, and the yes stands again.
    mutating func use(_ merges: [(number: Int, heads: [String])], isRefused: Bool, in key: MergeQueueKey) {
        for merge in merges {
            guard var yes = yeses[key]?[merge.number], !Set(yes.heads).isDisjoint(with: merge.heads) else { continue }
            yes.heads += merge.heads.filter { !yes.heads.contains($0) }
            yes.stage = isRefused ? .standing : .used
            yeses[key]?[merge.number] = yes
        }
    }

    /// When the user agreed to this merge, if nothing used that yet.
    func agreedAt(_ part: MergeQueue.MergePart, in key: MergeQueueKey) -> TimeInterval? {
        yeses[key]?[part.number].flatMap { $0.stage != .used && !Set($0.heads).isDisjoint(with: part.heads) ? $0.at : nil }
    }

    /// The user's no to these; nil: to all of the queue.
    mutating func takeBack(_ numbers: Set<Int>?, in key: MergeQueueKey) {
        yeses[key] = numbers.flatMap { numbers in yeses[key]?.filter { !numbers.contains($0.key) } }
    }

    mutating func forget(spaceID: String) {
        yeses = yeses.filter { $0.key.projectID != spaceID }
    }

    func covers(_ card: AskCard, in key: MergeQueueKey) -> Bool {
        card.lines.allSatisfy { line in
            guard let version = MergeVersion(line: line.id), let yes = yeses[key]?[version.number], yes.stage == .standing,
                  yes.heads.contains(version.head) else { return false }
            guard let agreed = yes.card else { return card.warnings.isEmpty && line.warnings.isEmpty }
            return agreed.option == card.option && agreed.terms == card.terms && Set(card.warnings).isSubset(of: agreed.warnings)
                && Set(line.warnings).isSubset(of: agreed.lines.flatMap(\.warnings))
        }
    }

    private mutating func move(to stage: Yes.Stage, in key: MergeQueueKey, where isMoved: (Int, Yes) -> Bool) {
        for (number, yes) in yeses[key] ?? [:] where isMoved(number, yes) { yeses[key]?[number]?.stage = stage }
    }
}
