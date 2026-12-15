import Foundation

public struct ProductRegister: Codable, Equatable, Sendable {
    public struct Problem: LocalizedError, Equatable, Sendable {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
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

    public struct Brief: Codable, Equatable, Sendable {
        public var title: String
        public var detail: String
        public var criterion: String
        public var priority: Priority
        public var linearURL: String

        public init(title: String, detail: String = "", criterion: String = "", priority: Priority = .normal, linearURL: String = "") {
            self.title = title
            self.detail = detail
            self.criterion = criterion
            self.priority = priority
            self.linearURL = linearURL
        }

        public var linearKey: String? {
            guard let url = URL(string: linearURL), url.scheme?.lowercased() == "https",
                  url.host?.lowercased() == "linear.app", url.user == nil, url.password == nil, url.port == nil,
                  url.pathComponents.count >= 4, url.pathComponents[2] == "issue" else { return nil }
            let key = url.pathComponents[3].uppercased()
            guard key.wholeMatch(of: /[A-Z][A-Z0-9]*-[0-9]+/) != nil else { return nil }
            return key
        }

        fileprivate func validated() throws -> Self {
            let clean = Self(
                title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                detail: detail.trimmingCharacters(in: .whitespacesAndNewlines),
                criterion: criterion.trimmingCharacters(in: .whitespacesAndNewlines),
                priority: priority, linearURL: linearURL.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            guard !clean.title.isEmpty else { throw Problem("Enter a title.") }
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

    public struct Check: Codable, Equatable, Sendable {
        public let criterion: String
        public let passed: Bool
        public let note: String
        public let date: Date
    }

    public struct Delivery: Codable, Equatable, Sendable {
        public let version: String
        public let date: Date
    }

    public struct Item: Identifiable, Codable, Equatable, Sendable {
        public let id: UUID
        public let number: Int
        public fileprivate(set) var brief: Brief
        public fileprivate(set) var prerequisites: [UUID] = []
        public fileprivate(set) var sessions: [Session] = []
        public fileprivate(set) var checks: [Check] = []
        public fileprivate(set) var needsCheck = true
        public fileprivate(set) var delivery: Delivery?

        public enum Stage: String, Sendable, CaseIterable {
            case brief, build, proof, delivered
        }

        public var reference: String { "P-\(number)" }
        private static let dayPrefix = "product-"
        public var dayID: String { Self.dayPrefix + id.uuidString }
        public static func productID(forDayID id: String) -> UUID? {
            guard id.hasPrefix(dayPrefix) else { return nil }
            return UUID(uuidString: String(id.dropFirst(dayPrefix.count)))
        }
        public var check: Check? { needsCheck ? nil : checks.last }

        public var stage: Stage {
            if delivery != nil { return .delivered }
            if check?.passed == true { return .proof }
            return sessions.isEmpty && checks.isEmpty ? .brief : .build
        }

        public var delegation: String {
            [brief.title, delegationDetail].compactMap { $0 }.joined(separator: "\n\n")
        }

        public var delegationDetail: String? {
            var parts = [brief.detail]
            if !brief.criterion.isEmpty { parts.append("Delivery criterion\n\(brief.criterion)") }
            if let check, !check.passed { parts.append("Failed verification\n\(check.note)") }
            let text = parts.filter { !$0.isEmpty }.joined(separator: "\n\n")
            return text.isEmpty ? nil : text
        }

        public func matches(_ query: String) -> Bool {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            return term.isEmpty || [reference, brief.title, brief.detail, brief.criterion, brief.linearURL]
                .contains { $0.localizedCaseInsensitiveContains(term) }
        }
    }

    public private(set) var items: [Item] = []
    public init() {}

    public func item(_ id: UUID) -> Item? { items.first { $0.id == id } }

    public struct Delegation: Equatable, Sendable {
        public let id: UUID
        public let reference: String
        public let current: String
        public let planned: String?
    }

    /// The plan may carry the original brief or the user's own wording. Keep both choices with the same open steps.
    public func delegation(for id: UUID, from line: Plan.Line? = nil) throws -> Delegation {
        let item = try items[editableIndex(id)]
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
        if let key = clean.linearKey, let other = items.first(where: { $0.id != id && $0.brief.linearKey == key }) {
            throw Problem("\(key) already belongs to \(other.reference) · \(other.brief.title).")
        }
        return clean
    }

    public mutating func add(_ brief: Brief, id: UUID) throws {
        guard item(id) == nil else { throw Problem("This task already exists.") }
        items.append(Item(id: id, number: items.count + 1, brief: try unique(brief, except: id)))
    }

    private func editableIndex(_ id: UUID) throws -> Int {
        guard let index = items.firstIndex(where: { $0.id == id }) else { throw Problem("This task is missing.") }
        guard items[index].delivery == nil else { throw Problem("This task has already been delivered.") }
        return index
    }

    public mutating func edit(_ id: UUID, brief: Brief) throws {
        let index = try editableIndex(id)
        let clean = try unique(brief, except: id)
        let old = items[index].brief
        if clean.criterion != old.criterion || clean.detail != old.detail || clean.title != old.title {
            items[index].needsCheck = true
        }
        items[index].brief = clean
    }

    public func outstanding(for item: Item) -> [Item] {
        let ids = Set(item.prerequisites)
        return items.filter { ids.contains($0.id) && $0.delivery == nil }
    }

    public mutating func setPrerequisites(_ ids: [UUID], for id: UUID) throws {
        let index = try editableIndex(id)
        guard items[index].prerequisites != ids else { return }
        guard Set(ids).count == ids.count else { throw Problem("Choose each prerequisite once.") }
        let links = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.prerequisites) })
        var seen = Set<UUID>()
        var queue = ids
        while let next = queue.popLast() {
            if next == id { throw Problem("These tasks would wait for each other.") }
            guard let parents = links[next] else { throw Problem("A prerequisite is missing.") }
            if seen.insert(next).inserted { queue += parents }
        }
        items[index].prerequisites = ids
        items[index].needsCheck = true
    }

    private func readyIndex(_ id: UUID) throws -> Int {
        let index = try editableIndex(id)
        if let first = outstanding(for: items[index]).first { throw Problem("Deliver \(first.reference) first.") }
        return index
    }

    public mutating func attach(_ session: Session, to id: UUID) throws {
        let index = try editableIndex(id)
        guard !items[index].sessions.contains(where: { $0.id == session.id }) else { return }
        items[index].sessions.append(session)
        items[index].needsCheck = true
    }

    public mutating func verify(_ id: UUID, passed: Bool, note: String, at date: Date) throws {
        let index = try readyIndex(id)
        let criterion = items[index].brief.criterion
        guard !criterion.isEmpty else { throw Problem("Add a delivery criterion first.") }
        let evidence = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !evidence.isEmpty else { throw Problem("Record what you observed.") }
        items[index].checks.append(Check(criterion: criterion, passed: passed, note: evidence, date: date))
        items[index].needsCheck = false
    }

    public mutating func deliver(_ id: UUID, version: String, at date: Date) throws {
        let index = try readyIndex(id)
        guard items[index].check?.passed == true else { throw Problem("Verify the current brief before delivery.") }
        let release = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !release.isEmpty else { throw Problem("Enter the release or destination.") }
        items[index].delivery = Delivery(version: release, date: date)
    }
}
