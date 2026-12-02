import Foundation

/// What a fresh install asks of the Mac only once it serves, rather than at
/// launch: the permission to notify, at the first notification Nirux has to
/// show; its hooks in the agents' settings (~/.claude, ~/.codex, ~/.gemini),
/// as the first agent starts in one of its terminals. An install from before
/// this asks for both at launch, as it always did.
public struct PermissionsOnDemand: Codable, Equatable, Sendable {
    /// The permission to notify waits for the first notification.
    public var notificationsWait: Bool
    /// The hooks wait for the first agent Nirux starts.
    public var hooksWait: Bool

    public init(notificationsWait: Bool, hooksWait: Bool) {
        self.notificationsWait = notificationsWait
        self.hooksWait = hooksWait
    }

    public static let fresh = PermissionsOnDemand(notificationsWait: true, hooksWait: true)

    /// This launch's, from the state on disk before anything saved: the
    /// record; with no state at all, a fresh install's. Nil for a state
    /// without a record (a build from before, a state that can't be read):
    /// both at launch.
    public static func atLaunch(saved: PermissionsOnDemand?, hasStoredState: Bool) -> PermissionsOnDemand? {
        saved ?? (hasStoredState ? nil : .fresh)
    }

    private enum CodingKeys: String, CodingKey {
        case notificationsWait, hooksWait
    }

    /// A key missing reads as asked.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        notificationsWait = (try? container.decodeIfPresent(Bool.self, forKey: .notificationsWait)) ?? false
        hooksWait = (try? container.decodeIfPresent(Bool.self, forKey: .hooksWait)) ?? false
    }
}
