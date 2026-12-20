import CryptoKit
import NiruxCore
import XCTest
@testable import NiruxPhoneModel

@MainActor
final class PhoneStopTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    /// Lazy: XCTest makes every test before it runs the first, and a turn goes stale in 30 s.
    private lazy var server = StopServer()

    private func list() async throws -> TaskList {
        let phone = NiruxCloud.PairedPhone(.init(
            server: URL(string: "https://stop.example.invalid")!, device: "phone", secret: "unused", token: .init(clientID: "test", clientSecret: "test")
        ))
        let token = try JSONDecoder().decode(NiruxCloud.DeviceToken.self, from: Data(#"{"token":"test","expiresAt":"2099-12-10T11:00:00.000Z"}"#.utf8))
        let link = PhoneLink(phone, key: P256.Signing.PrivateKey(), token: token, transport: { [server] in try server.answer($0) })
        let list = TaskList(link: link, gone: { _ in XCTFail("Unexpected unpair") })
        list.notes.restore(phone, in: NoteFiles(root: root, defaults: UserDefaults(suiteName: root.lastPathComponent)!, protection: []))
        list.stopPause = { _ in }
        addTeardownBlock { [root] in
            UserDefaults.standard.removePersistentDomain(forName: root.lastPathComponent)
            try? FileManager.default.removeItem(at: root)
        }
        await list.load()
        return list
    }

    private func shown(_ list: TaskList) -> AgentStop.State? {
        list.stopState(in: "a", status: list.tasks.first.flatMap(TaskList.status), history: ThreadHistory(list.journals["a"] ?? []))
    }

    private func offer(_ list: TaskList) -> NiruxCloud.DirectTurn? { list.tasks.first.flatMap { list.stopOffer($0) } }

    /// A Stop reads the list again on its own, and the last load wins.
    private func reload(_ list: TaskList) async throws {
        await list.load()
        try await waitUntil("the list to say what the server says") {
            list.tasks.first?.directInterruptV1?.turn == server.turn && list.tasks.first?.status == server.status
                && list.journals["a"]?.count == server.journal.count
        }
    }

    private func stop(_ list: TaskList) async throws {
        await list.stopTurn(try XCTUnwrap(offer(list)), in: "a")
    }

    func testAStopSendsBackTheTurnAndTheServersTimeAsTheyCame() async throws {
        let list = try await list()
        server.receipts = [.init(#""state":"interrupted""#)]
        try await stop(list)
        let sent = try XCTUnwrap(server.asked.first)
        XCTAssertEqual(Set(sent.keys), ["type", "id", "turn", "seenAt"])
        XCTAssertEqual(sent["type"], "interrupt")
        XCTAssertEqual(sent["turn"].flatMap(UUID.init(uuidString:)), server.turn)
        XCTAssertEqual(sent["seenAt"], server.seenAt)
        XCTAssertEqual(shown(list), .stopped)
    }

    func testAntigravityOffersTheSameStopInTheMenuAndThread() async throws {
        server.agent = "agy"
        let list = try await list()
        let task = try XCTUnwrap(list.tasks.first)
        XCTAssertEqual(task.agent, "agy")
        let turn = try XCTUnwrap(list.stopOffer(task))
        XCTAssertEqual(list.stopOffer(task.id, status: .working, history: ThreadHistory([])), turn)
        server.receipts = [.init(#""state":"interrupted""#)]
        await list.stopTurn(turn, in: task.id)
        XCTAssertEqual(shown(list), .stopped)
        XCTAssertNil(offer(list))
    }

    func testStopReachesTheOfferedTurnWhileReadingLiveText() async throws {
        server.target = UUID()
        let list = try await list()
        let probe = ScreenProbe()
        let scope = try await probe.open(in: list)
        defer { probe.live.screen.stop() }
        let task = try XCTUnwrap(list.tasks.first)
        let journal = probe.live.journal
        let receive = probe.subscribers[0]
        receive(.init(turn: scope.turn, after: 0, text: "In progress"))
        XCTAssertEqual(probe.text(scope), "In progress")
        server.receipts = [.init(#""state":"interrupted""#)]
        try await stop(list)
        XCTAssertEqual(server.asked.count, 1)
        XCTAssertEqual(server.asked.first?["turn"].flatMap(UUID.init(uuidString:)), server.turn)
        XCTAssertEqual(shown(list), .stopped)
        XCTAssertEqual(list.tasks.first, task)
        XCTAssertEqual(task.status, "working")
        XCTAssertEqual(probe.live.journal, journal)
        XCTAssertEqual(list.journals["a"], [])
        XCTAssertNil(list.screenScope(for: task, visit: scope.visit))
        XCTAssertNil(probe.text(scope), "The view may still hold the previous scope")
        receive(.init(turn: scope.turn, after: 0, text: "After Stop"))
        XCTAssertNil(probe.text(scope))
        try await waitUntil("the interrupted watch to finish") { probe.ended == 1 }

        server.turn = UUID()
        try await reload(list)
        let next = try await probe.open(in: list)
        XCTAssertEqual(next.visit, scope.visit)
        XCTAssertNotEqual(next.turn, scope.turn)
        probe.subscribers[1](.init(turn: next.turn, after: 0, text: "Next turn"))
        XCTAssertEqual(probe.text(next), "Next turn")
        receive(.init(turn: scope.turn, after: 0, text: "Late"))
        XCTAssertEqual(probe.text(next), "Next turn")
    }

    func testNewWorkInTheJournalDoesNotReopenTheStoppedTurn() async throws {
        server.target = UUID()
        let list = try await list()
        let probe = ScreenProbe()
        let scope = try await probe.open(in: list)
        defer { probe.live.screen.stop() }
        let frame = LiveScreenPreview(turn: scope.turn, after: 0, text: "Before Stop")
        probe.subscribers[0](frame)
        XCTAssertEqual(probe.text(scope), frame.text)
        server.receipts = [.init(#""state":"interrupted""#)]
        try await stop(list)
        XCTAssertEqual(shown(list), .stopped)
        XCTAssertEqual(list.tasks.first?.directInterruptV1?.turn, scope.turn)
        probe.live.take([.init(seq: 2, data: .status("stopped")), .init(seq: 3, data: .status("working"))])
        try await waitUntil("the interrupted watch to finish") { probe.ended == 1 }
        XCTAssertEqual(probe.subscribers.count, 1)
        probe.subscribers[0](frame)
        XCTAssertNil(probe.text(scope))
    }

    func testRefusedStopKeepsLiveTextForTheRunningTurn() async throws {
        server.target = UUID()
        let list = try await list()
        let probe = ScreenProbe()
        let scope = try await probe.open(in: list)
        defer { probe.live.screen.stop() }
        let receive = probe.subscribers[0]
        receive(.init(turn: scope.turn, after: 0, text: "Working"))
        server.receipts = [.init(#""state":"refused","reason":"question""#)]
        try await stop(list)
        XCTAssertEqual(shown(list), .refused(.question))
        let task = try XCTUnwrap(list.tasks.first)
        XCTAssertEqual(list.screenScope(for: task, visit: scope.visit), scope)
        XCTAssertEqual(probe.text(scope), "Working")
        receive(.init(turn: scope.turn, after: 0, text: "Still working"))
        XCTAssertEqual(probe.text(scope), "Still working")
    }

    func testNoButtonWithoutARunningTurnTheMacStillNames() async throws {
        let list = try await list()
        XCTAssertNotNil(offer(list))
        XCTAssertNil(list.stopOffer("a", status: .needsYou, history: ThreadHistory([])))
        server.seenAt = StopServer.time(-31)
        try await reload(list)
        XCTAssertNil(offer(list))
        server.turn = nil
        try await reload(list)
        XCTAssertNil(offer(list))
    }

    func testTheSameStopIsAskedAgainUntilItsOutcome() async throws {
        let list = try await list()
        server.receipts = [.init(error: URLError(.networkConnectionLost)), .init(#""state":"queued""#), .init(#""state":"claimed""#),
                           .init(#""state":"interrupted","reason":"resumed""#)]
        try await stop(list)
        XCTAssertEqual(server.asked.count, 4)
        XCTAssertEqual(Set(server.asked.map { $0["id"] }).count, 1)
        XCTAssertEqual(shown(list), .resumed)
    }

    func testAStopTakenWithoutAnAnswerIsUnconfirmedUntilTheJournalSays() async throws {
        server.target = UUID()
        let list = try await list()
        let probe = ScreenProbe()
        let scope = try await probe.open(in: list)
        defer { probe.live.screen.stop() }
        probe.subscribers[0](.init(turn: scope.turn, after: 0, text: "Working"))
        server.receipts = Array(repeating: .init(#""state":"claimed""#), count: 6)
        try await stop(list)
        XCTAssertEqual(shown(list), .unconfirmed)
        XCTAssertEqual(probe.text(scope), "Working")
        XCTAssertNil(offer(list))
        let id = try XCTUnwrap(list.stops["a"]?.id)
        server.journal = [#"{"seq":1,"type":"direct.interrupt","data":{"id":"\#(id)","state":"interrupted"}}"#]
        try await reload(list)
        XCTAssertEqual(shown(list), .stopped)
        XCTAssertNil(probe.text(scope))
    }

    func testOfflineSaysSoAtOnceAndKeepsNothingToSend() async throws {
        let list = try await list()
        server.receipts = [.init(error: URLError(.notConnectedToInternet))]
        try await stop(list)
        XCTAssertEqual(server.asked.count, 1)
        guard case .failed = shown(list) else { return XCTFail("\(String(describing: shown(list)))") }
    }

    func testARefusedRequestIsNotSentAgain() async throws {
        let list = try await list()
        server.receipts = [.init(#""error":"conversation unavailable""#, status: 409)]
        try await stop(list)
        XCTAssertEqual(server.asked.count, 1)
        XCTAssertNotNil(offer(list))
    }

    func testAnOutcomeLeavesOnceAnotherTurnRuns() async throws {
        let list = try await list()
        server.receipts = [.init(#""state":"expired""#)]
        try await stop(list)
        XCTAssertEqual(shown(list), .expired)
        server.turn = UUID()
        try await reload(list)
        XCTAssertNil(shown(list))
        XCTAssertNotNil(offer(list))
    }

    func testTheHomeOffersAStopOnlyWhereTheThreadDoes() async throws {
        let list = try await list()
        func offered() -> Bool { offer(list) != nil }
        XCTAssertTrue(offered())
        server.receipts = [.init(#""state":"interrupted""#)]
        try await stop(list)
        XCTAssertFalse(offered(), "a second Escape could reach something else")
        XCTAssertEqual(list.tasks.first.flatMap { list.askedStop($0) }, .stopped)
        server.turn = UUID()
        try await reload(list)
        XCTAssertTrue(offered())
        XCTAssertNil(list.tasks.first.flatMap { list.askedStop($0) })
        server.turn = nil
        try await reload(list)
        XCTAssertFalse(offered())
    }

    func testTheNextTurnCanBeStoppedOnceTheJournalEndedTheLastStop() async throws {
        let list = try await list()
        server.receipts = [.init(#""state":"queued""#)]
        list.stopPause = { [server] _ in
            server.journal = [#"{"seq":1,"type":"direct.interrupt","data":{"id":"\#(server.asked[0]["id"]!)","state":"interrupted"}}"#]
            await list.load()
        }
        try await stop(list)
        XCTAssertEqual(list.stops["a"]?.state, .stopped)
        // The status never left "working": only the turn tells.
        server.turn = UUID()
        try await reload(list)
        XCTAssertNil(shown(list))
        server.receipts = [.init(#""state":"interrupted""#)]
        try await stop(list)
        XCTAssertEqual(server.asked.count, 2)
    }

    func testAStopOfferedAgainIsSentWhileTheFirstStillWaitsToLook() async throws {
        let list = try await list()
        server.receipts = [.init(#""state":"queued""#), .init(#""state":"interrupted""#)]
        var second: Task<AgentStop.State?, Never>?
        list.stopPause = { @MainActor [server] _ in
            guard second == nil else { return }
            server.journal = [#"{"seq":1,"type":"direct.interrupt","data":{"id":"\#(server.asked[0]["id"]!)","state":"refused","reason":"agent-gone"}}"#]
            await list.load()
            guard let offer = list.tasks.first.flatMap({ list.stopOffer($0) }) else { return XCTFail("no button") }
            second = Task { await list.stopTurn(offer, in: "a") }
            _ = await second?.value
        }
        try await stop(list)
        XCTAssertEqual(server.asked.count, 2)
        XCTAssertEqual(list.stops["a"]?.state, .stopped)
    }

    func testAStopThatMayHaveArrivedIsNeverSaidNotToHaveStopped() async throws {
        for first in [Receipt(#""state":"claimed""#), Receipt(error: URLError(.timedOut))] {
            let list = try await list()
            server.receipts = [first, .init(#""error":"slow down""#, status: 429), .init(error: URLError(.notConnectedToInternet)),
                               .init(#""error":"conversation unavailable""#, status: 409)]
            try await stop(list)
            XCTAssertTrue(server.receipts.isEmpty)
            XCTAssertEqual(shown(list), .unconfirmed)
            XCTAssertNil(offer(list))
        }
    }

    func testAnOldReadingWithoutANetworkSaysSoAndNotThatTheTurnIsOver() async throws {
        let list = try await list()
        let seen = try XCTUnwrap(offer(list))
        list.readAt = .now.addingTimeInterval(-11)
        server.listingError = URLError(.notConnectedToInternet)
        guard case .failed = await list.stopTurn(seen, in: "a") else { return XCTFail("\(String(describing: shown(list)))") }
        XCTAssertTrue(server.asked.isEmpty)
    }

    func testAnOutcomeThatStoppedNothingLeavesWithTheTurn() async throws {
        let list = try await list()
        server.receipts = [.init(#""state":"expired""#)]
        try await stop(list)
        (server.turn, server.status) = (nil, "idle")
        try await reload(list)
        XCTAssertNil(shown(list))
    }

    func testAStopFromAnotherPhoneShowsOverAnOldOneFromHere() async throws {
        let list = try await list()
        server.receipts = [.init(#""state":"expired""#)]
        try await stop(list)
        server.turn = UUID()
        server.journal = [#"{"seq":1,"type":"direct.interrupt","data":{"id":"\#(UUID())","state":"claimed"}}"#]
        try await reload(list)
        XCTAssertEqual(shown(list), .requested)
        XCTAssertNil(offer(list))
    }

    func testAnOldReadingIsReadAgainAndAnotherTurnIsNeverStopped() async throws {
        let list = try await list()
        let seen = try XCTUnwrap(offer(list))
        list.readAt = .now.addingTimeInterval(-11)
        server.turn = UUID()
        await list.stopTurn(seen, in: "a")
        XCTAssertTrue(server.asked.isEmpty)
        try await reload(list)
        XCTAssertNotNil(offer(list), "the button comes back for the turn that runs")
    }

    func testAPermissionOpenOnTheMacKeepsTheReasonUntilItIsAnswered() async throws {
        let list = try await list()
        server.receipts = [.init(#""state":"queued""#)]
        list.stopPause = { [server] _ in
            server.status = "needs-you"
            server.journal = [#"{"seq":1,"type":"direct.interrupt","data":{"id":"\#(server.asked[0]["id"]!)","state":"refused","reason":"question"}}"#]
            await list.load()
        }
        try await stop(list)
        XCTAssertEqual(shown(list), .refused(.question))
        XCTAssertNil(offer(list))
        server.status = "working"
        server.journal.append(#"{"seq":2,"type":"task.status","data":{"status":"working"}}"#)
        try await reload(list)
        XCTAssertNil(shown(list))
        XCTAssertNotNil(offer(list))
    }

    func testAnOutcomeFromAnotherPhoneDoesNotHideTheNextTurnsStop() async throws {
        server.journal = [#"{"seq":1,"type":"direct.interrupt","data":{"id":"\#(UUID())","state":"interrupted"}}"#]
        let list = try await list()
        XCTAssertNil(shown(list))
        XCTAssertNotNil(offer(list))
        (server.turn, server.status) = (nil, "idle")
        try await reload(list)
        XCTAssertEqual(shown(list), .stopped)
    }

    func testAStopTheNetworkLostIsAskedAgainWithTheSameIDOnceTheListReads() async throws {
        let list = try await list()
        server.receipts = Array(repeating: .init(error: URLError(.timedOut)), count: 20) + [.init(#""state":"expired""#)]
        try await stop(list)
        XCTAssertEqual(shown(list), .unconfirmed)
        try await reload(list)
        try await waitUntil("the server to say the Stop never came") { shown(list) == .expired }
        XCTAssertEqual(Set(server.asked.map { $0["id"] }).count, 1)
        XCTAssertNotNil(offer(list))
    }

    func testALostStopTheServerDeclinesIsNotAskedForever() async throws {
        let list = try await list()
        server.receipts = Array(repeating: .init(error: URLError(.timedOut)), count: 20) + [.init(#""error":"id taken""#, status: 409)]
        try await stop(list)
        try await reload(list)
        try await waitUntil("the server's refusal to settle it") { list.stops["a"]?.isSettled == true }
        let asked = server.asked.count
        try await reload(list)
        XCTAssertEqual(server.asked.count, asked)
        XCTAssertEqual(shown(list), .unconfirmed)
    }

    func testATurnAlreadyStoppedIsNotOfferedFromAnOldReading() async throws {
        let list = try await list()
        server.receipts = [.init(#""state":"interrupted","reason":"resumed""#)]
        try await stop(list)
        XCTAssertEqual(shown(list), .resumed)
        XCTAssertNil(offer(list), "the list still names the turn that was stopped")
        server.turn = UUID()
        try await reload(list)
        XCTAssertEqual(shown(list), .resumed)
        XCTAssertNotNil(offer(list))
    }

    func testTheBarGoesBackToTheTurnThatRunsOnceTheUserReadThatItWentOn() async throws {
        let list = try await list()
        list.outcomeStays = .milliseconds(1)
        server.receipts = [.init(#""state":"interrupted","reason":"resumed""#)]
        let outcome = await list.stopTurn(try XCTUnwrap(offer(list)), in: "a")
        XCTAssertEqual(outcome, .resumed)
        server.journal = [#"{"seq":1,"type":"direct.interrupt","data":{"id":"\#(server.asked[0]["id"]!)","state":"interrupted","reason":"resumed"}}"#]
        server.turn = UUID()
        try await reload(list)
        try await waitUntil("the bar to speak of the new turn") { shown(list) == nil }
        XCTAssertNotNil(offer(list))
    }

    func testAResumedStopFromAnotherPhoneLeavesOnceTheNewTurnIsNamed() async throws {
        server.journal = [#"{"seq":1,"type":"direct.interrupt","data":{"id":"\#(UUID())","state":"interrupted","reason":"resumed"}}"#]
        let turn = server.turn
        server.turn = nil
        let list = try await list()
        XCTAssertEqual(shown(list), .resumed)
        server.turn = turn
        try await reload(list)
        XCTAssertNil(shown(list))
        XCTAssertNotNil(offer(list))
    }

    func testAStopFromAnotherPhoneTheAgentWentOnFromLeavesWithoutANewTurnToRead() async throws {
        server.journal = [#"{"seq":1,"type":"direct.interrupt","data":{"id":"\#(UUID())","state":"interrupted","reason":"resumed"}}"#]
        server.turn = nil
        let list = try await list()
        XCTAssertEqual(shown(list), .resumed)
        list.outcomeStays = .milliseconds(1)
        server.journal.append(#"{"seq":2,"type":"direct.interrupt","data":{"id":"\#(UUID())","state":"interrupted","reason":"resumed"}}"#)
        await list.load()
        try await waitUntil("the bar to leave on its deadline") { shown(list) == nil }
    }

    func testAnOutcomeFromAnotherPhoneLeavesWithItsTurn() async throws {
        let list = try await list()
        server.journal = [#"{"seq":1,"type":"direct.interrupt","data":{"id":"\#(UUID())","state":"expired"}}"#]
        try await reload(list)
        XCTAssertEqual(shown(list), .expired)
        server.turn = UUID()
        try await reload(list)
        XCTAssertNil(shown(list), "no status came between the two turns")
        XCTAssertNotNil(offer(list))
    }

    func testAStopThatCameTooLateSaysSoThenLeaves() async throws {
        let list = try await list()
        server.receipts = [.init(#""state":"refused","reason":"turn-over""#)]
        try await stop(list)
        XCTAssertEqual(shown(list), .refused(.turnOver), "the list still names the turn that ended")
        (server.turn, server.status) = (nil, "idle")
        try await reload(list)
        XCTAssertEqual(shown(list), .refused(.turnOver))
        let id = try XCTUnwrap(list.stops["a"]?.id)
        list.outcomes[id]?.isRead = true
        XCTAssertNil(shown(list))
        XCTAssertEqual(list.tasks.first.flatMap { list.askedStop($0, evenRead: true) }, .refused(.turnOver), "the home may not have said it yet")
    }

    func testAnOldOutcomeFromAnotherPhoneDoesNotStayBesideTheButton() async throws {
        let id = UUID()
        server.journal = [#"{"seq":1,"type":"direct.interrupt","data":{"id":"\#(id)","state":"uncertain"}}"#]
        let list = try await list()
        XCTAssertEqual(shown(list), .unconfirmed)
        list.outcomes[id]?.isRead = true
        XCTAssertNil(shown(list))
        XCTAssertNotNil(offer(list))
        server.turn = nil
        try await reload(list)
        XCTAssertEqual(shown(list), .unconfirmed, "nothing can be stopped: the doubt stays said")
        server.status = "idle"
        try await reload(list)
        XCTAssertNil(shown(list))
    }

    func testAMenuLeftOpenSendsTheOfferTheListHasNow() async throws {
        let list = try await list()
        let opened = try XCTUnwrap(offer(list))
        server.seenAt = StopServer.time(-1)
        try await reload(list)
        server.receipts = [.init(#""state":"interrupted""#)]
        await list.stopTurn(opened, in: "a")
        XCTAssertEqual(server.asked.first?["seenAt"], server.seenAt)
        XCTAssertNotEqual(opened.seenAt, server.seenAt)
    }

    func testATurnTheMacNoLongerNamesIsNotSaidToBeOver() async throws {
        let list = try await list()
        let seen = try XCTUnwrap(offer(list))
        list.readAt = .now.addingTimeInterval(-11)
        server.turn = nil
        guard case .failed = await list.stopTurn(seen, in: "a") else { return XCTFail("\(String(describing: shown(list)))") }
        XCTAssertTrue(server.asked.isEmpty)
        try await reload(list)
        guard case .failed = shown(list) else { return XCTFail("the agent still works") }
        server.status = "idle"
        try await reload(list)
        XCTAssertNil(shown(list))
    }

    func testAnUnconfirmedStopStaysSaidWhenAPermissionOfItsTurnIsAnswered() async throws {
        let list = try await list()
        server.receipts = [.init(#""state":"uncertain""#)]
        try await stop(list)
        server.journal = [#"{"seq":1,"type":"direct.interrupt","data":{"id":"\#(server.asked[0]["id"]!)","state":"uncertain"}}"#,
                          #"{"seq":2,"type":"task.status","data":{"status":"working"}}"#]
        try await reload(list)
        XCTAssertNil(offer(list), "its turn still runs")
        XCTAssertEqual(shown(list), .unconfirmed)
    }

    func testAnUnconfirmedStopStaysSaidWhileItsAgentWorksAndNoTurnIsNamed() async throws {
        let list = try await list()
        server.receipts = [.init(#""state":"uncertain""#)]
        try await stop(list)
        server.journal = [#"{"seq":1,"type":"direct.interrupt","data":{"id":"\#(server.asked[0]["id"]!)","state":"uncertain"}}"#,
                          #"{"seq":2,"type":"task.status","data":{"status":"working"}}"#]
        server.turn = nil
        try await reload(list)
        XCTAssertEqual(shown(list), .unconfirmed)
        server.status = "idle"
        try await reload(list)
        XCTAssertNil(shown(list))
    }

    func testASecondStopOfATurnIsNotOfferedAThird() async throws {
        let list = try await list()
        server.receipts = [.init(#""state":"refused","reason":"already-asked""#)]
        try await stop(list)
        XCTAssertEqual(shown(list), .refused(.alreadyAsked))
        XCTAssertNil(offer(list))
    }

    func testTheJournalKeepsAnOutcomeUntilTheAgentMovesOn() throws {
        func left(_ state: NiruxCloud.DirectInterrupt.State, _ reason: NiruxCloud.DirectReason? = nil, then next: NiruxCloud.EntryData) -> Bool {
            ThreadHistory([.init(seq: 1, data: .interrupt(.init(UUID(), state, reason))), .init(seq: 2, data: next)]).stop == nil
        }
        XCTAssertFalse(left(.interrupted, then: .waitOpened("w")))
        XCTAssertFalse(left(.interrupted, then: .status("idle")))
        XCTAssertTrue(left(.interrupted, then: .status("working")))
        XCTAssertFalse(left(.interrupted, .resumed, then: .status("working")))
        XCTAssertTrue(left(.interrupted, .resumed, then: .waitOpened("w")))
        XCTAssertFalse(left(.refused, .question, then: .status("needs-you")))
        XCTAssertTrue(left(.refused, .question, then: .status("working")))
        XCTAssertFalse(left(.refused, .question, then: .waitOpened("w")))
        XCTAssertTrue(left(.uncertain, then: .waitOpened("w")))
        XCTAssertTrue(left(.claimed, then: .status("idle")), "nobody else will finish it")
    }
}

private typealias Receipt = StopServer.Receipt

private final class StopServer: @unchecked Sendable {
    struct Receipt {
        var fields = ""
        var status = 200
        var error: URLError?

        init(_ fields: String, status: Int = 200) { (self.fields, self.status) = (fields, status) }
        init(error: URLError) { self.error = error }
    }

    static func time(_ offset: TimeInterval) -> String {
        Date.now.addingTimeInterval(offset).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    var turn: UUID? = UUID()
    var target: UUID?
    var agent = "claude"
    var seenAt = time(0)
    var status = "working"
    var journal: [String] = []
    var receipts: [Receipt] = []
    var listingError: URLError?
    private var last = Receipt(error: URLError(.timedOut))
    private(set) var asked: [[String: String]] = []

    func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        func response(_ text: String, _ status: Int = 200) -> (Data, URLResponse) {
            (Data(text.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        switch url.lastPathComponent {
        case "tasks":
            if let listingError { throw listingError }
            let offer = turn.map { #","directInterruptV1":{"turn":"\#($0)","seenAt":"\#(seenAt)"}"# } ?? ""
            let direct = target.map { #","directMessagesV1":{"target":"\#($0)","mode":"send"}"# } ?? ""
            return response(#"[{"id":"a","title":"Test","owner":"mac","wanted":"mac","agent":"\#(agent)","status":"\#(status)"\#(offer)\#(direct)}]"#)
        case "journal":
            let after = url.query().flatMap { Int($0.split(separator: "=").last ?? "") } ?? 0
            return response("[" + journal.dropFirst(after).joined(separator: ",") + "]")
        case "direct":
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: String])
            asked.append(body)
            let receipt = receipts.isEmpty ? last : receipts.removeFirst()
            last = receipt
            if let error = receipt.error { throw error }
            return response(#"{"id":"\#(body["id"] ?? "")",\#(receipt.fields)}"#, receipt.status)
        default: throw URLError(.badURL)
        }
    }
}
