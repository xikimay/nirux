import NiruxCore
import XCTest
@testable import NiruxPhoneModel

@MainActor
final class ScreenProbe {
    let live = LiveTask(id: "a", journal: [.init(seq: 1, data: .unread("task.created"))])
    var offer: String? = "opaque"
    var delayReturn = false
    var pending: CheckedContinuation<Void, Never>?
    var subscribers: [ScreenFeed.Receive] = []
    var finishes: [AsyncStream<Void>.Continuation] = []
    var ended = 0

    var feed: ScreenFeed {
        ScreenFeed(id: { _, _ in self.offer }) { _, _, receive in
            let (events, finish) = AsyncStream<Void>.makeStream()
            self.subscribers.append(receive)
            self.finishes.append(finish)
            for await _ in events {}
            if self.delayReturn {
                await withCheckedContinuation { self.pending = $0 }
            }
            self.ended += 1
        }
    }

    func text(_ scope: ScreenFeed.Scope?) -> String? {
        live.screen.preview(for: scope, journal: live.journal)
    }

    func open(in list: TaskList) async throws -> ScreenFeed.Scope {
        let task = try XCTUnwrap(list.tasks.first { $0.id == live.id })
        list.screenFeed = feed
        let scope = try XCTUnwrap(list.screenScope(for: task, visit: list.notes.readings.visit(task.id)))
        let before = subscribers.count
        live.screen.watch(scope, task: task, list: list)
        try await waitUntil("the live screen to open") { self.subscribers.count > before }
        return scope
    }
}

extension PhoneTaskListTests {
    private func screenList(host: String = "test.invalid", agent: String = "codex") async throws -> TaskList {
        let list = try list(host: host)
        let now = Date.now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let task = #"""
        {"id":"a","title":"Test","owner":"mac","wanted":"mac","status":"working","agent":"\#(agent)",
         "directMessagesV1":{"target":"\#(UUID())","mode":"send"},
         "directInterruptV1":{"turn":"\#(UUID())","seenAt":"\#(now)"}}
        """#
        await server.list(.rows([task]))
        await server.serve(["a": "[]"])
        await list.load()
        addTeardownBlock { @MainActor [root] in
            list.notes.finishSaving()
            try? FileManager.default.removeItem(at: root)
        }
        return list
    }

    func testScreenNeedsItsOwnOfferForTheCurrentVisit() async throws {
        for agent in ["claude", "codex", "agy", "unknown"] {
            let list = try await screenList(host: "\(agent).invalid", agent: agent)
            let task = try XCTUnwrap(list.tasks.first)
            let visit = try XCTUnwrap(list.notes.readings.visit("a"))
            XCTAssertNotNil(list.stopOffer(task))
            XCTAssertNil(list.screenScope(for: task, visit: visit))
            let probe = ScreenProbe()
            list.screenFeed = probe.feed
            XCTAssertNil(list.screenScope(for: task, visit: UUID()))
            XCTAssertNotNil(list.screenScope(for: task, visit: visit))
            probe.offer = nil
            XCTAssertNil(list.screenScope(for: task, visit: visit))
            XCTAssertTrue(probe.subscribers.isEmpty)
        }
    }

    func testScreenRequiresTheTurnAndChecksAuthorizationAgainBeforeOpening() async throws {
        let list = try await screenList()
        let probe = ScreenProbe()
        let task = try XCTUnwrap(list.tasks.first)
        let visit = try XCTUnwrap(list.notes.readings.visit("a"))
        list.screenFeed = probe.feed
        let scope = try XCTUnwrap(list.screenScope(for: task, visit: visit))
        probe.live.screen.watch(scope, task: task, list: list)
        probe.offer = nil
        await server.list(.rows([row("a", space: "garden", order: 0)]))
        await list.load()
        let current = try XCTUnwrap(list.tasks.first)
        let next = try XCTUnwrap(list.notes.readings.visit("a"))
        XCTAssertNotEqual(visit, next)
        probe.offer = "new"
        XCTAssertNil(list.screenScope(for: current, visit: next))
        XCTAssertTrue(probe.subscribers.isEmpty)
    }

    func testScreenReplacesSnapshotsAndLeavesMessagesQuestionsAndStopAlone() async throws {
        let list = try await screenList()
        let probe = ScreenProbe()
        let live = probe.live
        let scope = try await probe.open(in: list)
        list.notes.value.edit("Draft", in: "a")
        let before = list.notes.value
        defer { live.screen.stop() }
        let send = probe.subscribers[0]
        for index in 1...250 {
            send(.init(turn: scope.turn, after: 0, text: "Screen \(index)"))
            XCTAssertEqual(probe.text(scope), "Screen \(index)")
        }
        XCTAssertEqual(before, list.notes.value)
        XCTAssertTrue(live.moments.isEmpty)
        XCTAssertEqual(live.journal.count, 1)
        let task = try XCTUnwrap(list.tasks.first)
        XCTAssertNotNil(list.stopOffer(task))
        let target = try XCTUnwrap(list.destination("a"))
        let message = NiruxCloud.DirectMessage(id: UUID(), to: target, text: "Draft", images: [])
        XCTAssertNil(list.enqueue(message, in: "a"))
        try await waitUntil("the message to leave") { list.sendingDirect.isEmpty }
        let sent = await server.directRequests
        XCTAssertEqual(sent, [message.id])
        live.take([.init(seq: 2, data: .message(from: .agent, text: "Which?", answers: nil)), .init(seq: 3, data: .waitOpened("w"))])
        XCTAssertEqual(live.digest.question?.id, "w")
        XCTAssertNil(probe.text(scope))
    }

    func testScreenHandoffChecksTheExactAgentBoundaryInEitherOrder() async throws {
        let list = try await screenList()
        let probe = ScreenProbe()
        let scope = try await probe.open(in: list)
        defer { probe.live.screen.stop() }
        let send = probe.subscribers[0]
        let same = LiveScreenPreview(turn: scope.turn, after: 0, text: "Same")
        send(same)
        probe.live.take([.init(seq: 2, data: .message(from: .user, text: "Same", answers: nil)),
                         .init(seq: 3, data: .steps([.tool("Read", target: "x")], skipped: 0))])
        XCTAssertEqual(probe.text(scope), "Same")
        probe.live.take([.init(seq: 4, data: .steps([.text("Same")], skipped: 0))])
        XCTAssertNil(probe.text(scope))
        send(same)
        XCTAssertNil(probe.text(scope))
        send(.init(turn: scope.turn, after: 5, text: "Next"))
        XCTAssertNil(probe.text(scope))
        probe.live.take([.init(seq: 5, data: .message(from: .agent, text: "Same", answers: nil))])
        XCTAssertEqual(probe.text(scope), "Next")
        probe.live.take([.init(seq: 6, data: .message(from: .agent, text: "Next", answers: nil))])
        XCTAssertNil(probe.text(scope))
        send(.init(turn: scope.turn, after: 6, text: "New"))
        XCTAssertEqual(probe.text(scope), "New")
        probe.live.take([.init(seq: 8, data: .status("working"))])
        XCTAssertNil(probe.text(scope))
    }

    func testScreenCanClearAndResumeBeforeTheLinkReturns() async throws {
        let list = try await screenList()
        let probe = ScreenProbe()
        let scope = try await probe.open(in: list)
        let send = probe.subscribers[0]
        let frame = LiveScreenPreview(turn: scope.turn, after: 0, text: "Visible")
        send(frame)
        XCTAssertEqual(probe.text(scope), "Visible")
        send(nil)
        XCTAssertNil(probe.text(scope))
        send(frame)
        XCTAssertEqual(probe.text(scope), "Visible")
        send(.init(turn: UUID(), after: 0, text: "Wrong turn"))
        XCTAssertNil(probe.text(scope))
        send(frame)
        probe.finishes[0].finish()
        try await waitUntil("the disconnected screen to clear") { probe.text(scope) == nil }
        send(frame)
        XCTAssertNil(probe.text(scope))
    }

    func testScreenIgnoresLateCallbacksAndReturnEvenAfterReopeningTheSameTask() async throws {
        let list = try await screenList()
        let probe = ScreenProbe()
        let scope = try await probe.open(in: list)
        let old = probe.subscribers[0]
        old(.init(turn: scope.turn, after: 0, text: "First"))
        probe.delayReturn = true
        probe.live.screen.stop()
        XCTAssertNil(probe.text(scope))
        try await waitUntil("the old reader to notice cancellation") { probe.pending != nil }
        defer { probe.live.screen.stop() }
        let reopened = try await probe.open(in: list)
        XCTAssertEqual(scope, reopened)
        probe.subscribers[1](.init(turn: scope.turn, after: 0, text: "Again"))
        old(nil)
        old(.init(turn: scope.turn, after: 0, text: "Late"))
        probe.delayReturn = false
        probe.pending?.resume()
        try await waitUntil("the old reader to return") { probe.ended == 1 }
        XCTAssertEqual(probe.text(scope), "Again")
    }

    func testScreenRevalidatesThePairingVisitAndOpaqueConversation() async throws {
        let first = try await screenList()
        let second = try await screenList(host: "second.invalid")
        let probe = ScreenProbe()
        let scope = try await probe.open(in: first)
        let send = probe.subscribers[0]
        send(.init(turn: scope.turn, after: 0, text: "First"))
        let next = try await probe.open(in: second)
        XCTAssertNotEqual(scope.pairing, next.pairing)
        probe.subscribers[1](.init(turn: next.turn, after: 0, text: "Second"))
        send(nil)
        XCTAssertNil(probe.text(scope))
        XCTAssertEqual(probe.text(next), "Second")
        probe.offer = "different installation"
        probe.subscribers[1](.init(turn: next.turn, after: 0, text: "Revoked"))
        XCTAssertNil(probe.text(next))
        let replacement = try await probe.open(in: second)
        probe.subscribers[2](.init(turn: replacement.turn, after: 0, text: "Current"))
        second.setSelected(false)
        probe.subscribers[2](.init(turn: replacement.turn, after: 0, text: "Late"))
        XCTAssertNil(probe.text(replacement))
        try await waitUntil("all readers to cancel") { probe.ended == 3 }
    }

    func testScreenCannotCarryOverToANewTurnOrWithdrawnTask() async throws {
        let list = try await screenList()
        let probe = ScreenProbe()
        let scope = try await probe.open(in: list)
        let task = try XCTUnwrap(list.tasks.first)
        let turn = UUID()
        let seen = Date.now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let row = #"""
        {"id":"a","title":"Test","owner":"mac","wanted":"mac","status":"working","agent":"codex",
         "directMessagesV1":{"target":"\#(try XCTUnwrap(task.directMessagesV1?.target))","mode":"send"},
         "directInterruptV1":{"turn":"\#(turn)","seenAt":"\#(seen)"}}
        """#
        await server.list(.rows([row]))
        await list.load()
        probe.subscribers[0](.init(turn: scope.turn, after: 0, text: "Previous"))
        XCTAssertNil(probe.text(scope))
        let next = try await probe.open(in: list)
        XCTAssertEqual(scope.visit, next.visit)
        XCTAssertEqual(next.turn, turn)
        probe.subscribers[1](.init(turn: turn, after: 0, text: "Next"))
        XCTAssertEqual(probe.text(next), "Next")
        list.forget()
        probe.subscribers[1](.init(turn: turn, after: 0, text: "Late"))
        XCTAssertNil(probe.text(next))
        try await waitUntil("both readers to cancel") { probe.ended == 2 }
    }
}
