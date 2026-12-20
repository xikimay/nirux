import CryptoKit
import Foundation

extension NiruxCloud {
    public struct LeadConversation: Codable, Hashable, Sendable {
        public let source: String
        public let id: String
        public let deviceId: String
        public let generation: UUID
        public let target: UUID

        public var identity: String { "agent:\(source):\(id)" }
    }

    /// The public fields a phone must keep together across a refresh.
    public struct LeadScope: Codable, Hashable, Sendable {
        public let task: String
        public let space: String
        public let agent: String
        public let access: LeadConversation

        public init?(_ row: TaskSummary, device: String) {
            guard let access = row.leadConversationV1, access.deviceId == device, access.generation != access.target,
                  access.source.wholeMatch(of: /[0-9a-f]{64}/) != nil,
                  access.id.hasPrefix(SharedAgent.leadPrefix), access.id.count > SharedAgent.leadPrefix.count,
                  access.id.count <= 100, !access.id.contains(":"),
                  device.wholeMatch(of: /dev_[0-9A-Za-z]{10,40}/) != nil,
                  row.id.wholeMatch(of: /task_[0-9A-Za-z]{10,40}/) != nil,
                  let space = row.space, !space.id.isEmpty, space.order >= 0, !space.name.isEmpty,
                  row.role == Role(.lead), row.title == "Lead", row.owner == .mac, row.wanted == .mac,
                  let agent = row.agent, Agent(rawValue: agent) != nil,
                  let status = row.status.flatMap(Status.init(rawValue:)) else { return nil }
            if let direct = row.directMessagesV1 {
                guard status != .stopped, direct.mode == .send, direct.target == access.target, let seen = direct.seenAt,
                      (try? Date(seen, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))) != nil else { return nil }
            }
            self.access = access
            self.agent = agent
            self.space = space.id
            task = row.id
        }
    }

    public struct LeadStart: Encodable, Sendable {
        let secret: String
        let deviceId: String
        let space: Space
        let id: String
        let generation: String
        let line: String
        let agent: Agent
        let title = "Lead"
        let target: String

        public init(secret: String, device: String, space: Space, id: String, generation: UUID, line: UUID, agent: Agent, target: UUID) {
            self.secret = secret
            deviceId = device
            self.space = space
            self.id = id
            self.generation = generation.uuidString.lowercased()
            self.line = line.uuidString.lowercased()
            self.agent = agent
            self.target = target.uuidString.lowercased()
        }

        func matches(_ row: TaskSummary) -> Bool {
            guard let scope = LeadScope(row, device: deviceId) else { return false }
            let source = SHA256.hash(data: Data(secret.utf8)).map { String(format: "%02x", $0) }.joined()
            return row.space == space && scope.agent == agent.rawValue && scope.access.id == id && scope.access.source == source
                && scope.access.generation.uuidString.lowercased() == generation && scope.access.target.uuidString.lowercased() == target
        }
    }
}

extension NiruxCloudClient {
    public func startLead(_ lead: NiruxCloud.LeadStart) async throws -> NiruxCloud.TaskSummary {
        guard bearer == nil else { throw CancellationError() }
        let row: NiruxCloud.TaskSummary = try await send("POST", "leads", body: lead, timeout: 15)
        guard lead.matches(row), row.status != "stopped" else { throw Failure.unreadable("Unexpected Lead binding") }
        return row
    }

    public func leads(includingAgy: Bool = false) async throws -> [NiruxCloud.TaskSummary] {
        guard bearer != nil else { throw CancellationError() }
        let query = includingAgy ? [URLQueryItem(name: "agy", value: "1")] : []
        let rows: [NiruxCloud.TaskSummary] = try await send("GET", "leads", query: query, timeout: 15)
        return rows.filter { includingAgy || $0.agent != NiruxCloud.Agent.agy.rawValue }
    }

    public func revokeLead(_ generation: UUID, secret: String) async throws {
        guard bearer == nil else { throw CancellationError() }
        var request = try request("DELETE", "leads/" + generation.uuidString.lowercased(), query: [], body: nil, timeout: 15)
        request.setValue(secret, forHTTPHeaderField: "X-Nirux-Source")
        let (data, response) = try await transport(request)
        try Self.check(response, data)
        guard (response as? HTTPURLResponse)?.statusCode == 204 else { throw Failure.unreadable("Unconfirmed removal") }
    }

    /// Bind every page, attachment and retry to the same journal. The private source proof stays on the Mac.
    public func forLead(
        _ scope: NiruxCloud.LeadScope, secret: String? = nil,
        checking check: @escaping @Sendable () async throws -> Void
    ) -> Self {
        Self(server: server, token: token, bearer: bearer, transport: { request in
            let prefix = server.appending(path: "tasks/\(scope.task)").path + "/"
            guard let url = request.url, url.path.hasPrefix(prefix), (bearer == nil) == (secret != nil) else {
                throw CancellationError()
            }
            let route = String(url.path.dropFirst(prefix.count))
            switch (request.httpMethod, route, secret != nil) {
            case ("GET", "journal", _), ("POST", "journal", true),
                 ("POST", "direct/mac", true), ("POST", "commands/check", true),
                 ("POST", "direct", false), ("POST", "commands", false): break
            case ("GET", _, _), ("PUT", _, false):
                guard route.hasPrefix("images/"), UUID(uuidString: String(route.dropFirst(7))) != nil else { throw CancellationError() }
            default: throw CancellationError()
            }
            var bound = request
            bound.setValue(scope.access.generation.uuidString.lowercased(), forHTTPHeaderField: "X-Nirux-Lead")
            bound.setValue(secret, forHTTPHeaderField: "X-Nirux-Source")
            bound.cachePolicy = .reloadIgnoringLocalCacheData
            try await check()
            let result = try await transport(bound)
            try await check()
            if let http = result.1 as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               request.httpMethod != "PUT", http.statusCode != 200 {
                throw Failure.unreadable("Unexpected Lead response status")
            }
            return result
        }, follow: { _, _ in throw CancellationError() })
    }

    public func checkDirect(_ message: NiruxCloud.DirectMessage, in task: String, line: UUID) async throws -> Bool {
        let request = ["type": "check", "line": line.uuidString.lowercased(), "id": message.id.uuidString.lowercased(),
                       "target": message.target.uuidString.lowercased()]
        let reply: Current = try await send("POST", "tasks/\(task)/direct/mac", body: request, timeout: 12)
        return reply.current
    }

    public func checkAnswer(_ seq: Int, in task: String, line: UUID, target: UUID) async throws -> Bool {
        struct Check: Encodable {
            let line: String
            let target: String
            let seq: Int
        }
        let body = Check(line: line.uuidString.lowercased(), target: target.uuidString.lowercased(), seq: seq)
        let reply: Current = try await send("POST", "tasks/\(task)/commands/check", body: body, timeout: 12)
        return reply.current
    }

    private struct Current: Decodable { let current: Bool }
}

extension NiruxCloud.LeadScope {
    public func validate(_ entries: [NiruxCloud.Entry], after: Int = 0) throws {
        let invalid = NiruxCloudClient.Failure.unreadable("Unexpected Lead journal")
        guard after >= 4 || (after == 0 && entries.count >= 4) else { throw invalid }
        for (index, entry) in entries.enumerated() {
            guard entry.seq == after + index + 1 else { throw invalid }
            switch (entry.seq, entry.data) {
            case (1, .unread("task.created")): continue
            case (2, .space(let named)) where named.id == space: continue
            case (3, .role(.some(let role))) where role == .init(.lead): continue
            case (4..., .speaks(.mac, 7)): continue
            case (5..., .direct(let message)) where message.target == access.target && message.mode == .send && message.valid: continue
            case (5..., .receipt), (5..., .interrupt), (5..., .message(.agent, _, nil, _)), (5..., .message(.user, _, _, _)),
                 (5..., .status), (5..., .waitOpened), (5..., .waitClosed), (5..., .permissionRequested), (5..., .permissionAnswered): continue
            default: throw invalid
            }
        }
    }
}
