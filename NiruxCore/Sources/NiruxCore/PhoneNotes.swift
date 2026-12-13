import Foundation

/// One pairing's reading positions and unsent text. Following a task never subscribes it to notifications.
public struct PhoneNotes: Codable, Equatable, Sendable {
    private var positions: [String: Int] = [:]
    private var drafts: [String: [String: String]] = [:]

    public init() {}

    public func follows(_ task: String) -> Bool { positions[task] != nil }

    public mutating func toggle(_ task: String, through seq: Int) {
        positions[task] = follows(task) ? nil : seq
    }

    public mutating func read(_ task: String, through seq: Int) {
        if let position = positions[task], position < seq { positions[task] = seq }
    }

    public func hasNews(_ task: String, in journal: [NiruxCloud.Entry]) -> Bool {
        guard let position = positions[task] else { return false }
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

    public func hasDraft(_ task: String) -> Bool { drafts[task] != nil }

    public func draftReplies(_ task: String) -> [String] {
        drafts[task]?.keys.filter { !$0.isEmpty }.sorted() ?? []
    }

    public mutating func edit(_ text: String, in task: String, wait: String? = nil) {
        drafts[task, default: [:]][wait ?? ""] = text.isEmpty ? nil : text
        if drafts[task]?.isEmpty == true { drafts[task] = nil }
    }

    public mutating func keep(_ tasks: Set<String>) {
        positions = positions.filter { tasks.contains($0.key) }
        drafts = drafts.filter { tasks.contains($0.key) }
    }
}
