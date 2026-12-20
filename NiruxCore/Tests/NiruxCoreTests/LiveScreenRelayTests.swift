import Foundation
@testable import NiruxCore
import Testing

private struct LocalSocket: ScreenSocket {
    enum Failure: Error { case overflow, closed }

    let incoming: AsyncStream<String>
    let outgoing: AsyncStream<String>.Continuation
    let close: @Sendable () -> Void

    static func pair() -> (mac: Self, phone: Self) {
        // The relay can release a viewer and forward the next watch before the Mac reads either.
        let mac = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(2))
        let phone = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let close: @Sendable () -> Void = {
            mac.continuation.finish()
            phone.continuation.finish()
        }
        return (Self(incoming: mac.stream, outgoing: phone.continuation, close: close),
                Self(incoming: phone.stream, outgoing: mac.continuation, close: close))
    }

    func send(_ text: String) async throws {
        struct Header: Decodable { let type: String }
        let header = try JSONDecoder().decode(Header.self, from: Data(text.utf8))
        #expect(!text.contains("synthetic writing"))
        #expect(!text.contains("test-bearer"))
        #expect(!text.contains("test-key"))
        if header.type == "listen" { return }
        switch outgoing.yield(text) {
        case .enqueued: return
        case .dropped: throw Failure.overflow
        case .terminated: throw Failure.closed
        @unknown default: throw ScreenFailure.invalid
        }
    }

    func receive() async throws -> String {
        var iterator = incoming.makeAsyncIterator()
        guard let next = await iterator.next() else {
            try Task.checkCancellation()
            throw Failure.closed
        }
        return next
    }

    func cancel() { close() }
}

@MainActor
struct LiveScreenRelayTests {
    private func roundTrip(_ pair: ScreenFixture, label: String) async throws {
        let sockets = LocalSocket.pair()
        let scope = pair.scope
        var reads = 0
        var ended = 0
        var deliveries = 0
        let producer = Task {
            try await pair.client(phone: false).serveScreens(for: pair.grant, on: sockets.mac) { asked in
                #expect(asked == scope)
                reads += 1
                if reads == 1 || reads == 4 { return nil }
                return .init(turn: asked.turn, after: 12, text: "synthetic writing \(label) \(reads)")
            } ended: { ended += 1 }
        }
        defer { producer.cancel() }
        do {
            try await pair.client(phone: true).watchScreen(scope, grant: pair.grant, signer: pair.signer, open: { _ in sockets.phone }) { preview in
                deliveries += 1
                #expect(deliveries == reads)
                if deliveries == 1 || deliveries == 4 {
                    #expect(preview == nil)
                } else {
                    #expect(preview == LiveScreenPreview(turn: scope.turn, after: 12, text: "synthetic writing \(label) \(deliveries)"))
                }
                if deliveries == 4 { throw CancellationError() }
            }
        } catch is CancellationError {}
        _ = await producer.result
        #expect(ended == 1)
        #expect(reads == 4)
        #expect(deliveries == 4)
    }

    @Test func twoViewersAndAFreshReconnect() async throws {
        let first = ScreenFixture()
        let second = ScreenFixture(id: "dev_synthetic2")
        async let one: Void = roundTrip(first, label: "one")
        async let two: Void = roundTrip(second, label: "two")
        _ = try await (one, two)
        try await roundTrip(first, label: "reconnected")
    }

    @Test func endAndNextWatchCanBothArriveBeforeTheMacReads() async throws {
        let sockets = LocalSocket.pair()
        let end = #"{"type":"end","id":"previous"}"#
        let watch = #"{"type":"watch","id":"next"}"#
        try await sockets.phone.send(end)
        try await sockets.phone.send(watch)
        #expect(try await sockets.mac.receive() == end)
        #expect(try await sockets.mac.receive() == watch)
        sockets.phone.close()
    }

    @Test func endReturnsToTheSameListenerWithAFreshChallenge() async throws {
        let pair = ScreenFixture()
        let sockets = LocalSocket.pair()
        var ends = 0
        let producer = Task {
            try await pair.client(phone: false).serveScreens(for: pair.grant, on: sockets.mac) { _ in
                Issue.record("No pull")
                return nil
            } ended: { ends += 1 }
        }
        defer { producer.cancel() }
        var previous: ScreenChallenge?
        for index in 0...1 {
            let watch = ScreenWatch(pair.grant, pair.scope)
            try await sockets.phone.write(watch)
            let challenge = try JSONDecoder().decode(ScreenChallenge.self, from: await sockets.phone.read())
            #expect(ends == index)
            #expect(challenge.id == watch.id)
            #expect(challenge.id != previous?.id)
            #expect(challenge.nonce != previous?.nonce)
            previous = challenge
            try await sockets.phone.write(["type": "end", "id": watch.id])
        }
        sockets.phone.close()
        _ = await producer.result
        #expect(ends == 2)
    }

    @Test func cancellationAndInvalidProofNeverTouchTheSource() async throws {
        for cancel in [true, false] {
            let pair = ScreenFixture()
            let sockets = LocalSocket.pair()
            var ended = 0
            let producer = Task {
                try await pair.client(phone: false).serveScreens(for: pair.grant, on: sockets.mac) { _ in
                    Issue.record("No authorized pull")
                    return nil
                } ended: { ended += 1 }
            }
            defer { producer.cancel() }
            let watch = ScreenWatch(pair.grant, pair.scope)
            try await sockets.phone.write(watch)
            let challenge = try JSONDecoder().decode(ScreenChallenge.self, from: await sockets.phone.read())
            if cancel {
                producer.cancel()
            } else {
                let forged = try ScreenSession(pair.grant, watch, challenge).pull(1, signer: ScreenFixture().signer)
                try await sockets.phone.write(forged)
            }
            _ = await producer.result
            #expect(ended == 1)
        }
    }
}
