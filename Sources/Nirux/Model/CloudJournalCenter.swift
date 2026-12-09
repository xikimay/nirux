import Foundation
import NiruxCore

/// A task's journal on a Nirux Cloud server (NiruxShellView+CloudJournal).
struct CloudJournal: Codable, Equatable {
    /// Another server set in Settings starts a journal of its own there.
    let server: URL
    var line: NiruxCloud.Line
}

/// What the shell keeps between heartbeats for the tasks it shows in Nirux
/// Cloud.
@MainActor
final class CloudJournalCenter {
    /// Space Settings › Defaults, "Show tasks in Nirux Cloud", per space.
    var settings: [String: FileBackedValue<Bool>] = [:]
    /// Settings › Nirux Cloud's server and its client, and when they were
    /// read: the server is in the state file, its token in the Keychain.
    var link: (server: URL?, client: NiruxCloudClient?, readAt: Date)?
    /// The workspaces shown at the last heartbeat: one that leaves the
    /// list leaves the server's page.
    var shown: Set<String> = []
    /// The protocol each server speaks; tasks a Mac runs need 2.
    var protocols: [URL: Int] = [:]
    /// Workspaces whose step, or servers whose protocol, is on its way.
    var performing: Set<String> = []
    /// When a failed request may go again, per workspace or server.
    var retryAt: [String: Date] = [:]
    /// When each task's journal is read next, for the turn end Claude
    /// waits at (`since`, when it ended).
    var reads: [String: (since: TimeInterval, next: Date)] = [:]
}
