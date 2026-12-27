import Foundation

/// A full replacement for the writing since the last durable agent text in this task.
public struct LiveScreenPreview: Sendable, Equatable {
    public let turn: UUID
    public let after: Int
    public let text: String

    public init(turn: UUID, after: Int, text: String) {
        self.turn = turn
        self.after = after
        self.text = text
    }

    public func matches(turn: UUID?, journal: [NiruxCloud.Entry]) -> Bool {
        self.turn == turn && Self.boundary(in: journal) == after
    }

    public static func boundary(in journal: [NiruxCloud.Entry]) -> Int? {
        guard journal.first?.data == .unread("task.created") else { return nil }
        var output = 0
        for (index, entry) in journal.enumerated() {
            guard entry.seq == index + 1 else { return nil }
            switch entry.data {
            case .unread("message"), .unread("steps"), .unread("task.role"): return nil
            case .role(let role) where role?.kind == .lead: return nil
            case .steps(let steps, _) where steps.contains(where: { if case .unread = $0 { true } else { false } }): return nil
            default: if entry.data.hasAgentText { output = entry.seq }
            }
        }
        return output
    }
}

extension NiruxCloud.EntryData {
    var hasAgentText: Bool {
        switch self {
        case .message(.agent, _, _, _): true
        case .steps(let steps, _): steps.contains { if case .text = $0 { true } else { false } }
        default: false
        }
    }
}
