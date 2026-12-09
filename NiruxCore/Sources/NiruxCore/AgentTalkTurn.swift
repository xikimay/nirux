import Foundation

/// A turn another agent's message started in its Claude (`agentUUID`; any
/// of its Claudes when nil): when it went, and the user's last key in its
/// terminal then (`inputAt`). Nil while its Claude launches, when it went
/// to no one Claude, or after a relaunch: no key frees it, only its end.
public struct AgentTalkTurn: Codable, Hashable, Sendable {
    public var startedAt: TimeInterval
    public var agentUUID: String?
    public var inputAt: TimeInterval?

    public init(startedAt: TimeInterval, agentUUID: String?, inputAt: TimeInterval?) {
        self.startedAt = startedAt
        self.agentUUID = agentUUID
        self.inputAt = inputAt
    }
}
