import Foundation

extension NiruxCloudClient {
    public static let watchLimit = 16
    public typealias Live = @Sendable (URLRequest, [String], _ receive: (String) async throws -> Void) async throws -> Void

    /// A hint to read the journal. Only its complete HTTP pages can tell whether a wait still needs an answer.
    public func watchMac(
        after: [String: Int], over connect: Live = live, changed: @escaping @MainActor @Sendable () async -> Void
    ) async throws {
        struct Capabilities: Decodable { let liveMac: String? }
        let name = "nirux.journal.v2"
        guard bearer == nil, !after.isEmpty, after.count <= Self.watchLimit, after.values.allSatisfy({ $0 >= 0 }),
              server.scheme == "https", server.host != nil, server.user == nil, server.password == nil,
              server.query == nil, server.fragment == nil else { return }
        let capabilities: Capabilities = try await send("GET", "protocol", timeout: 15)
        guard capabilities.liveMac == name else { return }

        let request = try webSocketRequest("live/mac", name: name)
        let watches = try after.sorted { $0.key < $1.key }.map { id, seq in
            String(decoding: try JSONEncoder().encode(Watch(taskId: id, after: seq)), as: UTF8.self)
        }
        var cursors = after
        try Task.checkCancellation()
        try await connect(request, watches) { text in
            try Task.checkCancellation()
            let frame = try JSONDecoder().decode(Frame.self, from: Data(text.utf8))
            let entry = frame.entry
            guard frame.type == "entry", let seen = cursors[entry.taskId] else { throw Failure.unreadable("unexpected live entry") }
            guard entry.seq > seen else { return }
            guard entry.seq == seen + 1 else { throw Failure.unreadable("live journal gap") }
            cursors[entry.taskId] = entry.seq
            switch entry.type {
            case "task.status", "owner.requested", "owner.changed", "permission.requested", "wait.opened":
                await changed()
            default: break
            }
        }
    }

    func webSocketRequest(_ path: String, name: String) throws -> URLRequest {
        var request = try request("GET", path, query: [], body: nil, timeout: 90)
        guard let endpoint = request.url, var url = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw URLError(.badURL)
        }
        url.scheme = "wss"
        guard let secure = url.url else { throw URLError(.badURL) }
        request.url = secure
        request.setValue(name, forHTTPHeaderField: "Sec-WebSocket-Protocol")
        return request
    }

    private struct Watch: Encodable {
        let type = "watch"
        let taskId: String
        let after: Int
    }

    private struct Frame: Decodable {
        struct Entry: Decodable {
            let taskId: String
            let seq: Int
            let type: String
        }
        let type: String
        let entry: Entry
    }

    public static let live: Live = { request, watches, receive in
        let session = URLSession(configuration: stateless, delegate: StayOnServer(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 1024 * 1024
        try await withTaskCancellationHandler {
            socket.resume()
            for watch in watches { try await socket.send(.string(watch)) }
            while !Task.isCancelled {
                guard case .string(let text) = try await socket.receive() else { throw Failure.unreadable("binary live entry") }
                try await receive(text)
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }
}
