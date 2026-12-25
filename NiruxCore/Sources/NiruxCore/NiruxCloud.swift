import Foundation

/// A nirux-cloud server as its API answers, in the shapes of its
/// packages/protocol. Cloudflare Access stands in front of it and lets a
/// request in with a service token.
public enum NiruxCloud {
    /// Which copy of a task may run its agent (specs/Handoff.tla).
    public enum Side: String, Codable, Sendable {
        case mac, cloud
    }

    /// A task of GET /tasks: the side holding it, the side that asked for it
    /// last, and what its agent does there ("working", "needs-you", "idle",
    /// "stopped"; an older server says nothing), with its agent (an `Agent`,
    /// or one a newer server has) and the space it is in when the server says.
    public struct TaskSummary: Codable, Equatable, Sendable {
        public let id: String
        public var title: String
        public let owner: Side
        public let wanted: Side
        public let status: String?
        public var agent: String?
        public var space: Space?
        public var role: Role?
        public var directMessagesV1: DirectTarget?
        public var leadConversationV1: LeadConversation?
        /// Nil while nothing can be stopped from a phone.
        public var directInterruptV1: DirectTurn?
        public var copy: NewestCopy?
        /// Where an online task runs, from a server with `machinesV1`.
        public var machine: MachineSummary?

        public struct MachineSummary: Codable, Equatable, Sendable {
            public let id: String
            public let name: String
            /// Whether the server still hears from it.
            public let active: Bool
            /// Whether a session takes messages again after a Stop there: with an older machine, it is over.
            public let machineStopV1: Bool?
        }

        public var requiresLeadAccess: Bool { role?.kind == .lead || leadConversationV1 != nil }

        /// "An agent" when the record names none this knows.
        public var agentName: String { agent.flatMap(Agent.init(rawValue:))?.name ?? "An agent" }

        /// Whether each word of `query` is in the task's title, space, agent
        /// or place, whatever their case and accents.
        public func matches(_ query: String) -> Bool {
            let said = [title, space?.name ?? "", role?.kind.rawValue ?? "", agentName, owner == .mac ? "on your Mac" : "online Cloud \(machine?.name ?? "")"]
            return query.split(whereSeparator: \.isWhitespace).allSatisfy { word in said.contains { $0.localizedStandardContains(word) } }
        }
    }

    public struct Role: Codable, Equatable, Sendable {
        public static let firstProtocol = 7
        public enum Kind: String, Codable, Sendable { case lead, agent }

        public let kind: Kind
        public let character: AgentCharacter?

        public init(_ kind: Kind, character: AgentCharacter? = nil) {
            self.kind = kind
            self.character = character
        }

        public init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            kind = try fields.decode(Kind.self, forKey: .kind)
            // A newer shape or light must not hide a task from an older phone.
            character = try? fields.decode(AgentCharacter.self, forKey: .character)
        }
    }

    /// Where a task's code lives on the server's side.
    public enum Workspace: Codable, Equatable, Sendable {
        /// A branch of a repository the server clones.
        case repository(url: String, branch: String)
        /// A folder of its own, which travels as `Session.archive`.
        case folder

        private enum CodingKeys: String, CodingKey { case kind, url, branch }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            switch try container.decode(String.self, forKey: .kind) {
            case "repository":
                self = .repository(url: try container.decode(String.self, forKey: .url), branch: try container.decode(String.self, forKey: .branch))
            case "folder":
                self = .folder
            case let kind:
                throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "unknown workspace \(kind)")
            }
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .repository(let url, let branch):
                try container.encode("repository", forKey: .kind)
                try container.encode(url, forKey: .url)
                try container.encode(branch, forKey: .branch)
            case .folder:
                try container.encode("folder", forKey: .kind)
            }
        }
    }

    /// A space as the server's page groups tasks under it: `order` is its
    /// place in the sidebar (packages/protocol's Space).
    public struct Space: Codable, Equatable, Sendable {
        public let id: String
        public let name: String
        public let order: Int

        public init(id: String, name: String, order: Int) {
            self.id = id
            self.name = name
            self.order = order
        }
    }

    /// The longest `Session.archive` the server takes, in base64 characters
    /// (packages/protocol's maxArchiveLength): it refuses more with 400.
    public static let maxArchiveLength = 32 * 1024 * 1024

    /// A Claude conversation as it changes hands: its transcript, the
    /// project's memory files by path under the memory folder, and a folder
    /// task's files as a tar.gz in base64.
    public struct Session: Codable, Equatable, Sendable {
        public let id: String
        public let transcript: String
        public let memory: [String: String]
        public let archive: String?
        /// Instead of `archive`, from a machine that went on from a Mac's copy.
        public let code: SessionCopy.Code?

        public init(id: String, transcript: String, memory: [String: String], archive: String?, code: SessionCopy.Code? = nil) {
            self.id = id
            self.transcript = transcript
            self.memory = memory
            self.archive = archive
            self.code = code
        }
    }

    /// POST /tasks/import: a task the server takes over, owned by it.
    public struct ImportTask: Encodable, Equatable, Sendable {
        public let title: String
        public let agent = "claude"
        public let workspace: Workspace
        public let session: Session

        public init(title: String, workspace: Workspace, session: Session) {
            self.title = title
            self.workspace = workspace
            self.session = session
        }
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
        let hasScheme = trimmed.range(of: "^[A-Za-z][A-Za-z0-9+.-]*://", options: .regularExpression) != nil
        let withScheme = hasScheme ? trimmed : "https://" + trimmed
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

    /// `title` as a server takes a task's: 1 to 200 UTF-16 units, cut
    /// between characters.
    public static func taskTitle(_ title: String) -> String {
        let cut = fitted(title)
        return cut.isEmpty ? "Untitled task" : cut
    }

    /// `text` trimmed and cut between characters to `limit` UTF-16 units,
    /// as a server counts them: 200 in a title or a space's name.
    public static func fitted(_ text: String, to limit: Int = 200) -> String {
        var cut = ""
        for character in text.trimmingCharacters(in: .whitespacesAndNewlines) {
            guard cut.utf16.count + character.utf16.count <= limit else { break }
            cut.append(character)
        }
        return cut
    }
}

extension NiruxCloud.TaskSummary {
    /// A space this side can't read leaves the task readable, without its space.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let lead = try container.decodeIfPresent(NiruxCloud.LeadConversation.self, forKey: .leadConversationV1)
        let direct = if lead != nil {
            try container.decodeIfPresent(NiruxCloud.DirectTarget.self, forKey: .directMessagesV1)
        } else {
            try? container.decodeIfPresent(NiruxCloud.DirectTarget.self, forKey: .directMessagesV1)
        }
        self.init(
            id: try container.decode(String.self, forKey: .id), title: try container.decode(String.self, forKey: .title),
            owner: try container.decode(NiruxCloud.Side.self, forKey: .owner), wanted: try container.decode(NiruxCloud.Side.self, forKey: .wanted),
            status: try container.decodeIfPresent(String.self, forKey: .status), agent: try container.decodeIfPresent(String.self, forKey: .agent),
            space: try? container.decodeIfPresent(NiruxCloud.Space.self, forKey: .space),
            role: try? container.decodeIfPresent(NiruxCloud.Role.self, forKey: .role),
            directMessagesV1: direct, leadConversationV1: lead,
            directInterruptV1: try? container.decodeIfPresent(NiruxCloud.DirectTurn.self, forKey: .directInterruptV1),
            copy: try? container.decodeIfPresent(NiruxCloud.NewestCopy.self, forKey: .copy),
            machine: try? container.decodeIfPresent(MachineSummary.self, forKey: .machine)
        )
    }
}
