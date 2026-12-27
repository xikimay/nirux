import CryptoKit
import NiruxCore
import XCTest
@testable import NiruxPhoneModel

extension PhoneTaskListTests {
    private func liveLink() async throws -> (TaskList, NiruxCloud.TaskSummary, () throws -> LiveScreenGrant) {
        addTeardownBlock { [root] in try? FileManager.default.removeItem(at: root) }
        let signer = P256.Signing.PrivateKey()
        let list = try list(device: "dev_synthetic1", key: signer)
        let phone = list.link.phone
        let device = try JSONDecoder().decode(NiruxCloud.Device.self, from: JSONSerialization.data(withJSONObject: [
            "id": phone.device, "state": "approved", "screenKey": signer.point.base64URL, "createdAt": "", "expiresAt": ""
        ]))
        func grant() throws -> LiveScreenGrant {
            try XCTUnwrap(LiveScreenGrant(server: phone.server, device: device, installation: UUID(), now: Date()))
        }
        let id = "task_synthetic1", target = UUID(), turn = UUID()
        let now = Date.now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let row = #"""
        {"id":"\#(id)","title":"Test","owner":"mac","wanted":"mac","agent":"codex","status":"working",
         "space":{"id":"space","name":"Space","order":0},
         "directMessagesV1":{"target":"\#(target)","mode":"send","seenAt":"\#(now)"},
         "directInterruptV1":{"turn":"\#(turn)","seenAt":"\#(now)"}}
        """#
        await server.list(.rows([row]))
        await server.serve([id: #"[{"seq":1,"type":"task.created"},{"seq":2,"type":"task.status","data":{"status":"working"}}]"#])
        await list.load()
        return (list, try XCTUnwrap(list.tasks.first), grant)
    }

    func testLiveLinkRejectsLateTextAndClearsWhenReconnectingToTheSameTurn() async throws {
        let (list, task, grant) = try await liveLink()
        list.screenGrant = try grant()
        let visit = try XCTUnwrap(list.notes.readings.visit(task.id))
        let turn = try XCTUnwrap(task.directInterruptV1?.turn)
        let old = LiveScreenPreview(turn: turn, after: 0, text: "Old")
        let fresh = LiveScreenPreview(turn: turn, after: 0, text: "Fresh")
        for fails in [false, true] {
            var deliveries = [ScreenFeed.Delivery]()
            let (events, finish) = AsyncStream<Void>.makeStream()
            let feed = ScreenFeed.live { _, _, _, receive in
                deliveries.append(receive)
                if deliveries.count == 1 {
                    try receive(old)
                    if fails { throw URLError(.networkConnectionLost) }
                    return
                }
                for await _ in events {}
            }
            list.screenFeed = feed
            let scope = try XCTUnwrap(list.screenScope(for: task, visit: visit))
            var received = [LiveScreenPreview?]()
            let reader = Task {
                await feed.watch(list, task) { value in
                    received.append(value)
                    // Probe the disconnect clear synchronously, before the retry can start.
                    if received.count == 2, value == nil {
                        try? deliveries[0](old)
                        try? deliveries[0](nil)
                    }
                }
            }
            defer {
                reader.cancel()
                finish.finish()
                deliveries.removeAll()
            }
            guard try await waitUntil("the second live connection", { deliveries.count == 2 }) else { return }
            XCTAssertEqual(list.screenScope(for: task, visit: visit), scope)
            XCTAssertEqual(received, [old, nil])
            received.removeAll()
            try deliveries[1](fresh)
            try? deliveries[0](old)
            try? deliveries[0](nil)
            XCTAssertEqual(received, [fresh])
            received.removeAll()
            try deliveries[1](nil)
            try deliveries[1](fresh)
            XCTAssertEqual(received, [nil, fresh])
        }
    }

    func testLiveLinkFollowsOneVerifiedPhoneAndTurnUntilAccessIsWithdrawn() async throws {
        let (list, task, grant) = try await liveLink()
        let id = task.id
        let turn = try XCTUnwrap(task.directInterruptV1?.turn)
        let target = try XCTUnwrap(task.directMessagesV1?.target)
        let visit = try XCTUnwrap(list.notes.readings.visit(id))
        let live = LiveTask(id: id, journal: list.journal(of: task))
        defer { live.screen.stop() }
        var deliveries = [ScreenFeed.Delivery]()
        var connections = [AsyncStream<Void>.Continuation]()
        var closed = 0
        list.screenFeed = .live { _, scope, _, receive in
            XCTAssertEqual(scope.turn, turn)
            XCTAssertEqual(scope.target, target)
            deliveries.append(receive)
            let (events, finish) = AsyncStream<Void>.makeStream()
            connections.append(finish)
            defer { closed += 1 }
            for await _ in events {}
        }
        func current() -> ScreenFeed.Scope? { list.screenScope(for: task, visit: visit) }
        func shown() -> String? { live.screen.preview(for: current(), journal: live.journal) }
        XCTAssertNil(current())
        list.screenGrant = try grant()
        let first = try XCTUnwrap(current())
        live.screen.watch(first, task: task, list: list)
        try await waitUntil("the verified link to start") { deliveries.count == 1 }
        let frame = LiveScreenPreview(turn: turn, after: 0, text: "Writing")
        try deliveries[0](frame)
        XCTAssertEqual(shown(), frame.text)
        try deliveries[0](.init(turn: UUID(), after: 0, text: "Late"))
        XCTAssertNil(shown())
        try deliveries[0](frame)
        list.screenGrant = try grant()
        XCTAssertNotEqual(first, current())
        XCTAssertNil(shown())
        try await waitUntil("replacement to cancel the old connection") { closed == 1 }
        XCTAssertThrowsError(try deliveries[0](frame))
        live.screen.watch(current(), task: task, list: list)
        try await waitUntil("the replacement to start") { deliveries.count == 2 }
        try deliveries[1](frame)
        XCTAssertEqual(shown(), frame.text)
        let recorded = NiruxCloud.Entry(seq: 3, data: .message(from: .agent, text: frame.text, answers: nil))
        live.take([recorded])
        list.takeJournal(live.journal, for: id)
        try deliveries[1](frame)
        XCTAssertNil(shown())
        try deliveries[1](.init(turn: turn, after: 3, text: "Next"))
        XCTAssertEqual(shown(), "Next")
        connections[1].finish()
        try await waitUntil("the interrupted connection to clear and reconnect") { deliveries.count == 3 }
        XCTAssertNil(shown())
        try deliveries[2](.init(turn: turn, after: 3, text: "Fresh"))
        XCTAssertEqual(shown(), "Fresh")
        list.setSelected(false)
        XCTAssertNil(shown())
        try await waitUntil("the inactive pairing to disconnect") { closed == 3 }
        XCTAssertThrowsError(try deliveries[2](frame))
    }
}
