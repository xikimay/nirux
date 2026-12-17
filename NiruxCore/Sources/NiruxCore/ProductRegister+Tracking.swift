import Foundation

extension ProductRegister {
    public struct Start: Codable, Equatable, Sendable {
        public let task: UUID
        public let reference: String
        public let workspace: String
    }

    /// The launch owns its workspace ID before any asynchronous work. Only an observed workspace becomes a session.
    public mutating func reserve(
        _ product: [String: Any], signature: String, taskID: UUID, workspace: String, at date: Date
    ) throws -> Start {
        let launch = try Self.key("launch", in: product)
        guard !workspace.isEmpty, !signature.isEmpty else { throw Problem("Missing launch identity.") }
        let existing = items.first { $0.launches.contains { $0.key == launch } }
        let target: Item
        if product["task"] != nil {
            guard Set(product.keys).isSubset(of: ["task", "launch"]), let task = try named(product) else {
                throw Problem("Use task and launch only for an existing brief.")
            }
            target = task
        } else {
            let key = try Self.key("key", in: product)
            guard Set(product.keys).isSubset(of: ["key", "launch", "title", "brief", "criteria"]) else {
                throw Problem("Use key, launch, title, brief and criteria for a new product request.")
            }
            let brief = try Self.proposal(product).validated()
            if let task = items.first(where: { $0.requestKey == key }) {
                let initial = task.events.first { if case .brief = $0.change { true } else { false } }
                guard initial?.change == .brief(title: brief.title, detail: brief.detail, criteria: brief.criteria) else {
                    throw Problem("Request key \(key) belongs to \(task.reference). Use that reference or a new key.")
                }
                target = task
            } else {
                guard existing == nil else { throw Problem("Launch \(launch) already belongs to another request.") }
                try add(brief, id: taskID, by: .lead, at: date)
                items[items.count - 1].add(.requested(key: key), by: .lead, at: date)
                target = items[items.count - 1]
            }
        }
        if let existing, let prior = existing.launches.first(where: { $0.key == launch }) {
            guard existing.id == target.id, prior.signature == signature else {
                throw Problem("Launch \(launch) already names different work on \(existing.reference). Choose a new launch key.")
            }
            return Start(task: target.id, reference: target.reference, workspace: prior.workspace)
        }
        let index = try editableIndex(target.id)
        items[index].add(.reserved(.init(key: launch, signature: signature, workspace: workspace)), by: .lead, at: date)
        return Start(task: target.id, reference: target.reference, workspace: workspace)
    }

    private static func key(_ field: String, in product: [String: Any]) throws -> String {
        guard let value = product[field] as? String, (1...96).contains(value.count),
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }) else {
            throw Problem("product.\(field) needs a stable key of 1–96 letters, digits, dots, underscores or hyphens.")
        }
        return value
    }

    public func checked(_ start: Start) throws -> Item {
        guard let task = item(start.task), task.launches.contains(where: { $0.workspace == start.workspace }) else {
            throw Problem("This launch no longer belongs to this space.")
        }
        try task.requireOpen()
        return task
    }

    public mutating func started(_ session: Session, on id: UUID, at date: Date) throws {
        let index = try editableIndex(id)
        guard !items[index].sessions.contains(where: { $0.id == session.id }) else { return }
        items[index].add(.session(id: session.id, title: session.title), by: .nirux, at: date)
    }

    public mutating func associate(_ sessions: [Session], on id: UUID, by author: Item.Author, suggest: Bool = false, at date: Date) throws {
        let index = try editableIndex(id)
        guard author == .lead || author == .user, !sessions.isEmpty, Set(sessions.map(\.id)).count == sessions.count else {
            throw Problem("Choose each session once.")
        }
        let known = Set(items[index].sessions.map(\.id))
        let links = sessions.filter { !known.contains($0.id) }
        let selected = Set(links.map(\.id))
        if author == .lead, items[index].events.contains(where: { event in
            switch event.change {
            case .declined(let id): selected.contains(id)
            case .associated(let prior): prior.contains { selected.contains($0.id) }
            default: false
            }
        }) {
            throw Problem("The user dismissed or undid a link. They can add it in Product.")
        }
        let proposed = Set(items[index].suggestions.map(\.id))
        if author == .lead && (suggest || links.contains(where: { proposed.contains($0.id) || !tasks(ofSession: $0.id).isEmpty })) {
            for link in links where !proposed.contains(link.id) {
                items[index].add(.suggested(link), by: .lead, at: date)
            }
        } else if !links.isEmpty {
            items[index].add(.associated(links), by: author, at: date)
        }
    }

    public mutating func undoLinks(on id: UUID, at date: Date) throws {
        let index = try editableIndex(id)
        guard items[index].canUndoLinks else { throw Problem("The task changed since these sessions were linked.") }
        items[index].add(.revertedLinks, by: .user, at: date)
    }
}
