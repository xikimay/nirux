import Foundation

/// What the user said to a Lead from ⌘N, until its prompt takes it.
struct LeadWords: Codable, Equatable {
    let id: String
    let text: String
    /// The task on screen it may be about.
    let onScreen: String?
    let saidAt: TimeInterval

    /// As the Lead, whose last turn ended at `turnEndedAt`, reads it.
    func signed(turnEndedAt: TimeInterval) -> String {
        let source = ["From ⌘N", saidAt < turnEndedAt ? "sent before your last message" : nil, onScreen.map { "with “\($0)” on screen" }]
        return text + "\n\n(" + source.compactMap(\.self).joined(separator: ", ") + ".)"
    }
}
