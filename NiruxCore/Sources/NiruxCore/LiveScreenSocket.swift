import Foundation

protocol ScreenSocket: Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> String
    func cancel()
}

private final class ScreenConnection: ScreenSocket {
    let session: URLSession
    let socket: URLSessionWebSocketTask

    init(_ request: URLRequest) {
        session = URLSession(configuration: NiruxCloudClient.stateless, delegate: StayOnServer(), delegateQueue: nil)
        socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 24 * 1024
        socket.resume()
    }

    func send(_ text: String) async throws {
        try await socket.send(.string(text))
    }

    func receive() async throws -> String {
        guard case .string(let text) = try await socket.receive() else { throw ScreenFailure.invalid }
        return text
    }

    func cancel() {
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }
}

extension ScreenSocket {
    func write(_ value: some Encodable) async throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= 24 * 1024 else { throw ScreenFailure.invalid }
        try Task.checkCancellation()
        try await send(String(decoding: data, as: UTF8.self))
    }

    func read(limit: Int = 2048) async throws -> Data {
        let text = try await receive()
        try Task.checkCancellation()
        guard text.utf8.count <= limit else { throw ScreenFailure.invalid }
        return Data(text.utf8)
    }

    /// Cancel the underlying I/O on expiry too. Cancelling a task waiting in receive alone can leave it suspended.
    func within<Value: Sendable>(_ duration: Duration, _ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: duration)
                cancel()
                throw ScreenFailure.expired
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return value
        }
    }
}

extension NiruxCloudClient {
    typealias OpenScreen = @Sendable (URLRequest) -> any ScreenSocket

    func screenRequest(for grant: LiveScreenGrant, phone: Bool) async throws -> URLRequest {
        guard grant.valid, server == grant.server, phone == (bearer != nil),
              try await capabilities().offersLiveScreen else { throw ScreenFailure.unsupported }
        try Task.checkCancellation()
        return try webSocketRequest(phone ? "screen/phone" : "screen/mac", name: LiveScreenGrant.protocolName)
    }

    /// One listener belongs to one verified device. An authenticated pull permits one read and at most one frame.
    @MainActor public func serveScreens(
        for grant: LiveScreenGrant, read: @escaping (LiveScreenScope) throws -> LiveScreenPreview?, ended: () -> Void
    ) async throws {
        let request = try await screenRequest(for: grant, phone: false)
        try await serveScreens(for: grant, on: ScreenConnection(request), read: read, ended: ended)
    }

    @MainActor func serveScreens(
        for grant: LiveScreenGrant, on socket: any ScreenSocket, read: @escaping (LiveScreenScope) throws -> LiveScreenPreview?, ended: () -> Void
    ) async throws {
        struct Header: Decodable { let type, id: String }
        defer { socket.cancel() }
        try await withTaskCancellationHandler {
            let listen = ["type": "listen", "deviceId": grant.device, "channel": grant.channel.uuidString.lowercased()]
            try await socket.within(.seconds(10)) { try await socket.write(listen) }
            while true {
                let request = try await socket.within(.seconds(300)) { try await socket.read() }
                let watch = try JSONDecoder().decode(ScreenWatch.self, from: request)
                let challenge = ScreenChallenge(watch)
                let session = try ScreenSession(grant, watch, challenge)
                defer { ended() }
                try await socket.within(.seconds(2)) { try await socket.write(challenge) }
                var earliest = ContinuousClock.now
                for seq in 1...4096 {
                    let data = try await socket.within(.seconds(2)) { try await socket.read() }
                    let header = try JSONDecoder().decode(Header.self, from: data)
                    if header.type == "end", header.id == watch.id { break }
                    try session.check(JSONDecoder().decode(ScreenPull.self, from: data), expecting: seq)
                    try await Task.sleep(until: earliest, clock: .continuous)
                    try Task.checkCancellation()
                    earliest = ContinuousClock.now + .milliseconds(250)
                    let frame = try session.frame(read(session.scope), seq: seq)
                    try await socket.within(.seconds(2)) { try await socket.write(frame) }
                }
            }
        } onCancel: { socket.cancel() }
    }

    func watchScreen(
        _ scope: LiveScreenScope, grant: LiveScreenGrant, signer: any DeviceKey,
        open: OpenScreen = { ScreenConnection($0) },
        receive: @escaping @MainActor @Sendable (LiveScreenPreview?) throws -> Void
    ) async throws {
        guard signer.point == grant.point else { throw ScreenFailure.invalid }
        let socket = open(try await screenRequest(for: grant, phone: true))
        defer { socket.cancel() }
        try await withTaskCancellationHandler {
            let watch = ScreenWatch(grant, scope)
            let challenge = try await socket.within(.seconds(6)) {
                try await socket.write(watch)
                return try JSONDecoder().decode(ScreenChallenge.self, from: await socket.read())
            }
            let session = try ScreenSession(grant, watch, challenge)
            for seq in 1...4096 {
                let start = ContinuousClock.now
                let frame = try await socket.within(.milliseconds(1500)) {
                    try await socket.write(session.pull(seq, signer: signer))
                    return try JSONDecoder().decode(ScreenFrame.self, from: await socket.read(limit: 24 * 1024))
                }
                let preview = try session.open(frame, expecting: seq)
                try Task.checkCancellation()
                try await receive(preview)
                try await Task.sleep(until: start + .milliseconds(250), clock: .continuous)
            }
        } onCancel: { socket.cancel() }
    }
}
