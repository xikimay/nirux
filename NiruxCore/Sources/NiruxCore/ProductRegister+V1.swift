import Foundation

extension ProductRegister {
    /// The register as schema 1 wrote it: each task's state, without its history.
    struct V1: Codable, Equatable {
        struct File: Codable {
            let schemaVersion: Int
            let register: V1
        }

        struct Brief: Codable, Equatable {
            let title, detail, criterion: String
            let priority: Priority
            let linearURL: String
        }

        struct Session: Codable, Equatable {
            let id, title: String
        }

        struct Check: Codable, Equatable {
            let criterion: String
            let passed: Bool
            let note: String
            let date: Date
        }

        struct Delivery: Codable, Equatable {
            let version: String
            let date: Date
        }

        struct Item: Codable, Equatable {
            let id: UUID
            let number: Int
            let brief: Brief
            let prerequisites: [UUID]
            let sessions: [Session]
            let checks: [Check]
            let needsCheck: Bool
            let delivery: Delivery?
        }

        let items: [Item]

        /// The same tasks as journals; nil when they don't read back as the same state.
        var journals: ProductRegister? {
            let register = ProductRegister(items: items.map(\.journal))
            return V1(register) == self ? register : nil
        }
    }
}

extension ProductRegister.V1 {
    init(_ register: ProductRegister) {
        items = register.items.map(Item.init)
    }
}

extension ProductRegister.V1.Item {
    init(_ task: ProductTask) {
        self.init(
            id: task.id, number: task.number,
            brief: .init(
                title: task.brief.title, detail: task.brief.detail, criterion: task.brief.criteria.map(\.text).joined(separator: "\n"),
                priority: task.brief.priority, linearURL: task.brief.linearURL
            ),
            prerequisites: task.prerequisites, sessions: task.sessions.map { .init(id: $0.id, title: $0.title) },
            checks: task.checks.map { .init(criterion: $0.criterion, passed: $0.passed, note: $0.seen.note, date: $0.date) },
            needsCheck: task.check == nil, delivery: task.delivery.map { .init(version: $0.version, date: $0.date) }
        )
    }

    /// What schema 1 gave no date to has `ProductTask.undated`.
    var journal: ProductTask {
        typealias Change = ProductTask.Change
        let criteria = brief.criterion.isEmpty ? [] : [ProductTask.Criterion(brief.criterion)]
        var events: [ProductTask.Event] = []
        func add(_ change: Change, by author: ProductTask.Author = .user, at date: Date = ProductTask.undated) {
            events.append(.init(date: date, by: author, change: change))
        }
        add(.created)
        add(.brief(title: brief.title, detail: brief.detail, criteria: criteria))
        if brief.priority != .normal { add(.priority(to: brief.priority)) }
        if !brief.linearURL.isEmpty { add(.linked(url: brief.linearURL)) }
        if !prerequisites.isEmpty { add(.after(tasks: prerequisites)) }
        for session in sessions { add(.session(id: session.id, title: session.title)) }
        for check in checks { add(.checked(criterion: check.criterion, passed: check.passed, seen: .init(note: check.note)), at: check.date) }
        if needsCheck, let last = checks.last(where: { $0.criterion == brief.criterion }) {
            add(.again(criterion: last.criterion), by: .nirux, at: last.date)
        }
        if let delivery { add(.delivered(version: delivery.version), at: delivery.date) }
        return ProductTask(id: id, number: number, events: events)
    }
}
