import Foundation

/// A nirux-cloud server as its API answers, in the shapes of its
/// packages/protocol. Cloudflare Access stands in front of it and lets a
/// request in with a service token.
public enum NiruxCloud {
    /// Which copy of a task may run its agent (specs/Handoff.tla).
    public enum Side: String, Codable, Sendable {
        case mac, cloud
    }

    public enum TaskStatus: String, Codable, Sendable {
        case working
        case needsYou = "needs-you"
        case idle, stopped
    }

    /// A task of GET /tasks: its last status, the side holding it and the
    /// side that asked for it last.
    public struct TaskSummary: Codable, Equatable, Sendable {
        public let id: String
        public let title: String
        public let status: TaskStatus
        public let owner: Side
        public let wanted: Side
    }

    /// An Access service token: both halves go with every request.
    public struct ServiceToken: Codable, Equatable, Sendable {
        public let clientID: String
        public let clientSecret: String

        public init(clientID: String, clientSecret: String) {
            self.clientID = clientID
            self.clientSecret = clientSecret
        }
    }

    /// The address typed, as the server's URL: https ("https://" added when
    /// no scheme is typed), with a host and no credentials, query, fragment
    /// or trailing slash. Plain http only for this Mac, where nothing
    /// crosses a network.
    public static func serverURL(_ typed: String) -> URL? {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let withScheme = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard var parts = URLComponents(string: withScheme), let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil
        else { return nil }
        let scheme = parts.scheme?.lowercased()
        guard scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1"].contains(host)) else { return nil }
        parts.scheme = scheme
        parts.host = host
        parts.query = nil
        parts.fragment = nil
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        return parts.url
    }
}
