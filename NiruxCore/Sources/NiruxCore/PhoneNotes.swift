import Foundation

/// One pairing's reading positions and unsent text. Following a task never subscribes it to notifications.
public struct PhoneNotes: Codable, Equatable, Sendable {
    private enum Position: Codable, Equatable, Sendable {
        case awaitingJournal
        case through(Int)

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            self = value.decodeNil() ? .awaitingJournal : .through(try value.decode(Int.self))
        }

        func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self {
            case .awaitingJournal: try value.encodeNil()
            case .through(let seq): try value.encode(seq)
            }
        }
    }

    private var positions: [String: Position] = [:]
    private var drafts: [String: [String: String]] = [:]

    public var space: String?
    public private(set) var leadScopes: [String: NiruxCloud.LeadScope]?

    public private(set) var retiredLeads: Set<String>?

    public mutating func rememberLeads(_ scopes: [String: NiruxCloud.LeadScope], listed: Set<String>?) {
        if let listed, let known = leadScopes {
            retireLeads(Set(known.keys).subtracting(listed))
        }
        // Never reinterpret a dedicated journal as an ordinary task on a later listing.
        if !scopes.isEmpty { leadScopes = (leadScopes ?? [:]).merging(scopes) { old, _ in old } }
    }

    public mutating func retireLeads(_ tasks: Set<String>) {
        let removed = tasks.subtracting(retiredLeads ?? [])
        guard !removed.isEmpty else { return }
        retiredLeads = (retiredLeads ?? []).union(removed)
        for task in removed { holdLeadDrafts(in: task) }
        pending?.removeAll { removed.contains($0.task) && $0.phase != .unconfirmed }
    }

    var pending: [Letter]?
    var attachments: [String: [String: [UUID]]]?
    var recovered: [RecoveredDraft]?

    public init() {}

    public func follows(_ task: String) -> Bool { positions[task] != nil }

    public mutating func toggle(_ task: String, through seq: Int?) {
        positions[task] = follows(task) ? nil : seq.map(Position.through) ?? .awaitingJournal
    }

    public mutating func startIfNeeded(_ task: String, through seq: Int) {
        if positions[task] == .awaitingJournal { positions[task] = .through(seq) }
    }

    public mutating func read(_ task: String, through seq: Int) {
        guard follows(task) else { return }
        if case .through(let position) = positions[task], position >= seq { return }
        positions[task] = .through(seq)
    }

    public func hasNews(_ task: String, in journal: [NiruxCloud.Entry]) -> Bool {
        guard case .through(let position) = positions[task] else { return false }
        for entry in journal.reversed() {
            if entry.seq <= position { break }
            switch entry.data {
            case .message:
                if NiruxCloud.Reading(seq: position).next([entry]).reading.said != nil { return true }
            case .steps, .waitOpened, .permissionRequested: return true
            default: continue
            }
        }
        return false
    }

    public func text(_ task: String, wait: String? = nil) -> String {
        drafts[task]?[wait ?? ""] ?? ""
    }

    public func hasDraft(_ task: String) -> Bool {
        drafts[task] != nil || attachments?[task] != nil || recoveredDrafts.contains { $0.task == task }
    }

    public func draftReplies(_ task: String) -> [String] {
        let keys = (drafts[task]?.keys.map { $0 } ?? []) + (attachments?[task]?.keys.map { $0 } ?? [])
        return Set(keys).filter { !$0.isEmpty }.sorted()
    }

    public mutating func edit(_ text: String, in task: String, wait: String? = nil) {
        drafts[task, default: [:]][wait ?? ""] = text.isEmpty ? nil : text
        if drafts[task]?.isEmpty == true { drafts[task] = nil }
    }

    public mutating func keep(_ tasks: Set<String>) {
        positions = positions.filter { tasks.contains($0.key) }
        attachments = attachments?.filter { tasks.contains($0.key) || leadScopes?[$0.key] != nil }
        drafts = drafts.filter { tasks.contains($0.key) || leadScopes?[$0.key] != nil }
    }
}
