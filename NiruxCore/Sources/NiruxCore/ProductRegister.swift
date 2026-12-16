import Foundation

/// A space's product tasks (docs/design/product.md), and the rules that hold between them.
public struct ProductRegister: Codable, Equatable, Sendable {
    public typealias Item = ProductTask

    public struct Problem: LocalizedError, Equatable, Sendable, CustomStringConvertible {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
        public var description: String { message }
    }

    public enum Priority: String, Codable, CaseIterable, Sendable {
        case high, normal, low

        public var next: Self {
            switch self {
            case .high: .normal
            case .normal: .low
            case .low: .high
            }
        }
    }

    public struct Brief: Equatable, Sendable {
        public var title: String
        public var detail: String
        public var criteria: [ProductTask.Criterion]
        public var priority: Priority
        public var linearURL: String

        public init(
            title: String, detail: String = "", criteria: [ProductTask.Criterion] = [], priority: Priority = .normal, linearURL: String = ""
        ) {
            self.title = title
            self.detail = detail
            self.criteria = criteria
            self.priority = priority
            self.linearURL = linearURL
        }

        public var linear: LinearLink? { LinearLink(linearURL) }
        public var linearKey: String? { linear?.key }

        /// The criteria a person checks, as they edit them: one per line.
        public var criteriaText: String { criteria.filter { $0.means == .attestation }.map(\.text).joined(separator: "\n") }

        /// `text` as criteria. Left as it was, it keeps each criterion whole, with its own lines.
        public mutating func setCriteria(from text: String) {
            guard text != criteriaText else { return }
            let lines = text.split(whereSeparator: \.isNewline).map { ProductTask.Criterion($0.trimmingCharacters(in: .whitespaces)) }
            criteria = lines.filter { !$0.text.isEmpty } + criteria.filter { $0.means != .attestation }
        }

        /// What Nirux reads for itself before a delivery, beside what a person checks.
        public var fact: ProductTask.Criterion.Means? {
            get { criteria.map(\.means).first { $0 != .attestation } }
            set {
                guard newValue != fact else { return }
                criteria.removeAll { $0.means != .attestation }
                switch newValue {
                case .merged: criteria.append(.init("Its pull requests are merged", means: .merged))
                case .nightly: criteria.append(.init("A nightly carries it", means: .nightly))
                case .attestation, nil: break
                }
            }
        }

        func validated() throws -> Self {
            let clean = Self(
                title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                detail: detail.trimmingCharacters(in: .whitespacesAndNewlines),
                criteria: criteria
                    .map { .init($0.text.trimmingCharacters(in: .whitespacesAndNewlines), means: $0.means) }
                    .filter { !$0.text.isEmpty },
                priority: priority, linearURL: linearURL.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            guard !clean.title.isEmpty else { throw Problem("Enter a title.") }
            guard Set(clean.criteria.map(\.text)).count == clean.criteria.count else { throw Problem("Write each criterion once.") }
            guard clean.linearURL.isEmpty || clean.linearKey != nil else {
                throw Problem("Use an issue link like https://linear.app/team/issue/ABC-123.")
            }
            return clean
        }
    }

    public struct Session: Codable, Equatable, Sendable {
        public let id: String
        public let title: String
        public init(id: String, title: String) {
            self.id = id
            self.title = title
        }
    }

    /// What a person saw of one criterion.
    public struct Check: Equatable, Sendable {
        public let criterion: String
        public let passed: Bool
        public let seen: ProductTask.Witness
        public let date: Date
    }

    public struct Delivery: Equatable, Sendable {
        public let version: String
        public let date: Date
    }

    public internal(set) var items: [Item] = []
    public init() {}
    init(items: [Item]) { self.items = items }

    public func item(_ id: UUID) -> Item? { items.first { $0.id == id } }

    public struct Delegation: Equatable, Sendable {
        public let id: UUID
        public let reference: String
        public let current: String
        public let planned: String?
    }

    /// The plan may carry the original brief or the user's own wording. Keep both choices with the same open steps.
    public func delegation(for id: UUID, from line: Plan.Line? = nil, includingProposal: Bool = false) throws -> Delegation {
        let item = try items[editableIndex(id)]
        if !includingProposal || line != nil { try item.requireTaken() }
        guard var line else {
            return Delegation(id: id, reference: item.reference, current: item.delegation, planned: nil)
        }
        guard line.id == item.dayID else { throw Problem("This line belongs to another task.") }
        let planned = line.taskDescription
        line.title = item.brief.title
        line.detail = item.delegationDetail
        return Delegation(id: id, reference: item.reference, current: line.taskDescription, planned: planned)
    }

    private func unique(_ brief: Brief, except id: UUID) throws -> Brief {
        let clean = try brief.validated()
        if let key = clean.linearKey, let other = items.first(where: { $0.id != id && [$0.brief.linearKey, $0.issue?.key].contains(key) }) {
            throw taken(key, by: other)
        }
        return clean
    }

    private func taken(_ key: String, by other: Item) -> Problem { Problem("\(key) already belongs to \(other.reference) · \(other.brief.title).") }

    /// Notes which Linear issue a task's `link` names (`ProductTask.identify`): two keys can name the same one. What was
    /// read through a link the task has no more is dropped.
    public mutating func identify(_ id: UUID, as issue: LinearIssue, through link: LinearLink, at date: Date) throws {
        let index = try index(id)
        guard items[index].brief.linear == link else { return }
        if let other = items.first(where: { $0.id != id && $0.issue?.id == issue.id }) { throw taken(issue.identifier, by: other) }
        items[index].identify(issue, at: date)
    }

    public mutating func add(_ brief: Brief, id: UUID, by author: Item.Author = .user, at date: Date) throws {
        guard item(id) == nil else { throw Problem("This task already exists.") }
        guard author == .user || author == .lead else { throw Problem("An agent proposes a brief through the Lead.") }
        var item = Item(id: id, number: items.count + 1, events: [.init(date: date, by: author, change: .created)])
        let clean = try unique(brief, except: id)
        try item.write(clean, by: author, at: date)
        items.append(item)
    }

    private func index(_ id: UUID) throws -> Int {
        guard let index = items.firstIndex(where: { $0.id == id }) else { throw Problem("This task is missing.") }
        return index
    }

    func editableIndex(_ id: UUID) throws -> Int {
        let index = try index(id)
        try items[index].requireOpen()
        return index
    }

    public mutating func edit(_ id: UUID, brief: Brief, by author: Item.Author = .user, at date: Date) throws {
        let index = try editableIndex(id)
        var item = items[index]
        try item.write(try unique(brief, except: id), by: author, at: date)
        items[index] = item
    }

    /// The tasks `item` waits for: neither delivered nor dropped.
    public func outstanding(for item: Item) -> [Item] {
        let ids = Set(item.prerequisites)
        return items.filter { ids.contains($0.id) && $0.delivery == nil && !$0.isDropped }
    }

    /// A change to one task, once it fits the others.
    public mutating func record(_ change: Item.Change, on id: UUID, by author: Item.Author = .user, at date: Date) throws {
        let index = try index(id)
        switch change {
        case .brief, .linked: throw Problem("Edit the brief.")
        case .after(let tasks) where tasks != items[index].prerequisites: try checkPrerequisites(tasks, of: id)
        case .checked, .delivered:
            try items[index].requireOpen()
            if let first = outstanding(for: items[index]).first { throw Problem("Deliver \(first.reference) first.") }
        default: break
        }
        try items[index].record(change, by: author, at: date)
    }

    private func checkPrerequisites(_ ids: [UUID], of id: UUID) throws {
        guard Set(ids).count == ids.count else { throw Problem("Choose each prerequisite once.") }
        let links = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.prerequisites) })
        var seen = Set<UUID>()
        var queue = ids
        while let next = queue.popLast() {
            if next == id { throw Problem("These tasks would wait for each other.") }
            guard let parents = links[next] else { throw Problem("A prerequisite is missing.") }
            if seen.insert(next).inserted { queue += parents }
        }
    }

    /// Notes what is read of a task's pull requests (`ProductTask.settle`).
    public mutating func settle(_ id: UUID, _ found: [Item.Evidence.PullRequest], at date: Date) throws {
        try items[index(id)].settle(found, at: date)
    }
}

extension ProductTask {
    fileprivate mutating func write(_ brief: Brief, by author: Author, at date: Date) throws {
        try record(.brief(title: brief.title, detail: brief.detail, criteria: brief.criteria), by: author, at: date)
        for change in [Change.priority(to: brief.priority), .linked(url: brief.linearURL)] { try record(change, by: author, at: date) }
    }
}
