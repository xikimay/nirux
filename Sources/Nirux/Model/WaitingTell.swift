import Foundation

/// A Lead's `tell` its task hasn't got yet, as list_tasks and the line
/// under that task's question or result name it.
struct WaitingTell: Equatable, Sendable {
    let id: String
    let message: String
    let sentAt: TimeInterval
    /// The merge it is held for (`tell`'s `after`); nil: a free prompt.
    var held: MergeWait?

    static let excerptLength = 80
    /// How many of a task's are named; the rest are counted.
    static let named = 5

    /// “merge origin/main” (sent 14:02, id 4F2C…).
    func name(now: TimeInterval) -> String {
        let sent = ProjectBoard.clockTime(Date(timeIntervalSince1970: sentAt), now: Date(timeIntervalSince1970: now))
        return "“\(AgentText.clean(MissionPromptText.quoted(message), maxLength: Self.excerptLength) ?? "")” (sent \(sent), id \(id))"
    }

    /// list_tasks' lines for `tells`, one task's.
    static func listLines(_ tells: [WaitingTell], now: TimeInterval) -> String {
        let lines = tells.prefix(named).map { tell in
            let name = tell.name(now: now)
            guard let held = tell.held else { return "not typed yet: your message \(name)" }
            return held.mergedAt == nil
                ? "held until \(held.awaitedLongName) merges: your message \(name)"
                : "\(held.awaitedLongName) merged, but your message \(name) couldn't go yet: "
                    + "Nirux tries again every \(Int(MergeWait.lookUpInterval / 60)) minutes for a day"
        }
        let more = tells.count > named ? ["and \(tells.count - named) more of your messages, not typed yet"] : []
        return (lines + more).map { "\n  " + $0 }.joined()
    }

    /// The line under a question or a result its Lead gets while `tells`
    /// still wait for that task; empty when none does.
    static func crossingLine(_ tells: [WaitingTell], now: TimeInterval) -> String {
        guard !tells.isEmpty else { return "" }
        let names = tells.prefix(named).map { $0.name(now: now) } + (tells.count > named ? ["\(tells.count - named) more"] : [])
        return "\nNot typed into it yet, so it wrote this without \(tells.count == 1 ? "your message" : "your messages") "
            + names.joined(separator: ", ") + ": withdraw_tell takes back what no longer applies."
    }
}
