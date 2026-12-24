import CryptoKit
import NiruxCore
import XCTest
@testable import NiruxPhoneModel

@MainActor
final class PhoneMoveTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private lazy var server = MoveServer()

    private func list() async throws -> TaskList {
        let phone = NiruxCloud.PairedPhone(.init(
            server: URL(string: "https://move.example.invalid")!, device: "phone", secret: "unused", token: .init(clientID: "test", clientSecret: "test")
        ))
        let token = try JSONDecoder().decode(NiruxCloud.DeviceToken.self, from: Data(#"{"token":"test","expiresAt":"2099-12-10T11:00:00.000Z"}"#.utf8))
        let link = PhoneLink(phone, key: P256.Signing.PrivateKey(), token: token, transport: { [server] in
            let answer = try server.answer($0)
            if $0.url?.lastPathComponent == "continue", server.asked.count == 1 { await server.gate?.pass() }
            return answer
        })
        let list = TaskList(link: link, gone: { _ in XCTFail("Unexpected unpair") })
        list.notes.restore(phone, in: NoteFiles(root: root, defaults: UserDefaults(suiteName: root.lastPathComponent)!, protection: []))
        addTeardownBlock { [root] in
            UserDefaults.standard.removePersistentDomain(forName: root.lastPathComponent)
            try? FileManager.default.removeItem(at: root)
        }
        await read(list)
        return list
    }

    private func read(_ list: TaskList) async {
        await list.loadStarts()
        await list.load()
    }

    private func offer(_ list: TaskList) -> SessionMove.Offer? { list.tasks.first.flatMap(list.moveOffer) }

    private func move(_ list: TaskList) async throws -> Bool {
        let machine = try XCTUnwrap(offer(list)?.machines.first)
        return await list.move(try XCTUnwrap(list.tasks.first), to: machine)
    }

    func testASessionGoesOnFromItsLastCopyOnAMachineThatHasItsAgent() async throws {
        let list = try await list()
        XCTAssertEqual(offer(list)?.machines.map(\.name), ["Studio box"], "neither the one without Claude nor the silent one")
        let moved = try await move(list)
        XCTAssertTrue(moved)
        XCTAssertEqual(server.asked.map { $0["machine"] as? String }, ["m1"])
        XCTAssertEqual(server.asked.map { $0["number"] as? Int }, [3])
        XCTAssertEqual(list.tasks.first?.owner, .cloud)
        XCTAssertNil(offer(list))
    }

    func testOnlyASessionWhoseMacIsAwayIsOffered() async throws {
        server.macs = [(isActive: true, isOn: true)]
        let list = try await list()
        XCTAssertNil(offer(list), "its Mac answers")

        for macs in [[(isActive: false, isOn: false)], [(isActive: true, isOn: true), (isActive: false, isOn: true)]] {
            server.macs = macs
            server.awayAgent = macs.count == 1 ? nil : "mac1"
            server.heard = 60
            await read(list)
            XCTAssertNil(offer(list), "one is heard from once an hour, the other may be its Mac")
            server.heard = 700
            await read(list)
            XCTAssertNotNil(offer(list))
        }

        server.copy = nil
        await read(list)
        XCTAssertNil(offer(list), "nothing to go on from")
    }

    func testALostAnswerAsksForTheSameMoveAgain() async throws {
        let list = try await list()
        server.outcome = .lost
        var moved = try await move(list)
        XCTAssertFalse(moved)
        XCTAssertNotNil(list.moves["a"]?.problem)
        XCTAssertFalse(list.isMoving("a"), "it can be asked again")
        server.outcome = .taken
        moved = try await move(list)
        XCTAssertTrue(moved)
        XCTAssertEqual(Set(server.asked.compactMap { $0["id"] as? String }).count, 1)
    }

    func testARefusalSaysWhyAndTheNextMoveIsAnother() async throws {
        let list = try await list()
        (server.outcome, server.reason) = (.refused, "mac-heard")
        let moved = try await move(list)
        XCTAssertFalse(moved)
        XCTAssertEqual(list.moves["a"]?.problem, "Your Mac answered a moment ago. Try again in two minutes.")
        (server.copy, server.reason) = (4, "newer-copy")
        _ = try await move(list)
        XCTAssertEqual(list.moves["a"]?.problem, "Your Mac left a newer copy. Try again to go on from it.")
        XCTAssertEqual(offer(list)?.copy?.number, 4, "read again")
        server.outcome = .taken
        _ = try await move(list)
        XCTAssertEqual(server.asked.map { $0["number"] as? Int }, [3, 3, 4])
        XCTAssertEqual(Set(server.asked.compactMap { $0["id"] as? String }).count, 3)
    }

    func testAReasonThisAppDoesntKnowIsSaidInTheServersWords() async throws {
        let list = try await list()
        server.outcome = .refused
        _ = try await move(list)
        XCTAssertEqual(list.moves["a"]?.problem?.contains("its words"), true)
        server.reason = "machine-away"
        _ = try await move(list)
        XCTAssertEqual(list.moves["a"]?.problem, "Studio box is out of reach. Try again later.")
    }

    func testARemovedCopyIsSaidThoughNothingIsOfferedAnyMore() async throws {
        let list = try await list()
        (server.outcome, server.reason) = (.refused, "no-copy")
        server.onContinue = { [server] in server.copy = nil }
        _ = try await move(list)
        XCTAssertEqual(list.moves["a"]?.problem, "The server has no copy of this session any more. It goes on once your Mac is back.")
        XCTAssertEqual(offer(list)?.machines, [])
        list.outcomeStays = .zero
        await read(list)
        XCTAssertNil(offer(list), "read by now")
    }

    func testAProblemGoesOnceTheMacWasBack() async throws {
        let list = try await list()
        server.outcome = .lost
        _ = try await move(list)
        XCTAssertNotNil(list.moves["a"]?.problem)
        await read(list)
        XCTAssertNotNil(list.moves["a"]?.problem, "the same Mac away, the same copy")
        server.macs = [(isActive: true, isOn: true)]
        await read(list)
        XCTAssertEqual(offer(list)?.machines, [], "the time to read it")
        list.outcomeStays = .zero
        await read(list)
        XCTAssertNil(offer(list))
        server.macs = [(isActive: false, isOn: true)]
        await read(list)
        XCTAssertNotNil(offer(list))
        XCTAssertNil(list.moves["a"]?.problem)

        server.outcome = .taken
        let moved = try await move(list)
        XCTAssertTrue(moved)
        XCTAssertEqual(Set(server.asked.compactMap { $0["id"] as? String }).count, 1, "its answer was lost: the same move")
        XCTAssertNil(list.moves["a"])
    }

    func testARefusalStaysToBeReadOnceNoMachineIsLeft() async throws {
        let list = try await list()
        server.outcome = .refused
        server.onContinue = { [server] in server.isMachineActive = false }
        _ = try await move(list)
        XCTAssertEqual(offer(list)?.machines, [])
        XCTAssertEqual(list.moves["a"]?.problem?.contains("its words"), true)
    }

    func testASessionOnItsWayTakesNoOtherMoveAndNoMessage() async throws {
        let list = try await list()
        let task = try XCTUnwrap(list.tasks.first), address = try XCTUnwrap(list.destination("a"))
        let machine = try XCTUnwrap(offer(list)?.machines.first)
        let refused = NiruxCloud.DirectMessage(id: UUID(), to: address, text: "Refused", images: [])
        list.notes.value.edit(refused.text, in: "a")
        XCTAssertTrue(list.notes.value.stage(refused, in: "a"))
        list.notes.value.failed(try XCTUnwrap(list.notes.value.letters.first), reason: "Refused")
        let gate = Gate()
        server.gate = gate
        server.outcome = .unlisted
        let first = Task { await list.move(task, to: machine) }
        try await waitUntil("the move on its way") { self.server.asked.count == 1 }
        server.isMachineActive = false
        await read(list)
        XCTAssertNotNil(offer(list), "still shown, its machine silent")
        let second = await list.move(task, to: machine)
        XCTAssertFalse(second)
        list.notes.value.edit("Later", in: "a")
        XCTAssertNotNil(list.enqueue(.init(id: UUID(), to: address, text: "Later", images: []), in: "a"))
        list.retryDirect(refused.id)
        XCTAssertEqual(list.notes.value.letters.first?.phase, .failed("Refused"))
        XCTAssertEqual(server.asked.count, 1)

        await gate.open()
        let moved = await first.value
        XCTAssertTrue(moved)
        XCTAssertNil(list.moves["a"], "the list read since says where it is")
    }

    func testAMessageStillOnThisIPhoneLeavesFirst() async throws {
        let list = try await list()
        server.isTakingMessages = false
        list.notes.value.edit("Before you go", in: "a")
        let address = try XCTUnwrap(list.destination("a"))
        XCTAssertNil(list.enqueue(.init(id: UUID(), to: address, text: "Before you go", images: []), in: "a"))
        try await waitUntil("a send lost") { list.sendingDirect.isEmpty }
        var moved = try await move(list)
        XCTAssertFalse(moved)
        XCTAssertNotNil(list.moves["a"]?.problem)
        server.mode = "resume"
        await read(list)
        try await waitUntil("a send lost again") { list.sendingDirect.isEmpty }
        moved = try await move(list)
        XCTAssertFalse(moved, "held for the mode it was written for")
        server.mode = "send"
        await read(list)
        try await waitUntil("a third") { list.sendingDirect.isEmpty }
        (server.isTakingMessages, server.isRefusingMessages) = (true, true)
        moved = try await move(list)
        XCTAssertFalse(moved, "refused on its way out")
        XCTAssertEqual(server.asked.count, 0)

        list.retryDirect(try XCTUnwrap(list.notes.value.letters.first).id)
        try await waitUntil("refused again") { list.sendingDirect.isEmpty }
        moved = try await move(list)
        XCTAssertTrue(moved, "the thread said so before the move")
    }

    func testAStopAskedOfTheMacSaysNothingOfTheMachine() async throws {
        let list = try await list()
        server.status = "working"
        list.stops["a"] = AgentStop(id: UUID(), offer: .init(turn: UUID(), seenAt: "2026-12-24T04:00:00.000Z"), state: .unconfirmed)
        await read(list)
        XCTAssertEqual(try list.askedStop(XCTUnwrap(list.tasks.first)), .unconfirmed)
        _ = try await move(list)
        XCTAssertNil(try list.askedStop(XCTUnwrap(list.tasks.first)))
    }

    func testWhatIsWrittenStaysInItsFieldWhenTheSessionMoves() {
        let wait = NiruxCloud.Wait(id: "w", ask: .reply(said: nil), answered: false)
        let direct = ThreadState.Input.direct(.init(target: UUID(), mode: .send)), reply = ThreadState.Input.reply(wait)
        XCTAssertEqual(direct.kept(by: .cloud) { $0 == nil }, .message)
        XCTAssertEqual(ThreadState.Input.readOnly.kept(by: .cloud) { $0 == nil }, .message, "a draft kept from before")
        XCTAssertEqual(reply.kept(by: .cloud) { _ in true }, reply)
        XCTAssertEqual(reply.kept(by: .cloud) { $0 == nil }, .message)
        XCTAssertNil(reply.kept(by: .cloud) { _ in false })
        XCTAssertNil(ThreadState.Input.message.kept(by: .mac) { $0 == nil }, "the Mac's own address takes it")
    }
}

private actor Gate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func pass() async {
        if !isOpen { await withCheckedContinuation { waiters.append($0) } }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

/// nirux-cloud for one session whose Mac may be away.
private final class MoveServer: @unchecked Sendable {
    /// `unlisted`: taken, and the list doesn't say it yet.
    enum Outcome { case taken, unlisted, lost, refused }

    var macs = [(isActive: false, isOn: true)]
    var copy: Int? = 3
    /// How long ago the Mac last renewed the session's address.
    var heard: TimeInterval = 60
    /// The Mac whose agents aren't heard any more.
    var awayAgent: String?
    var outcome = Outcome.taken
    /// Why it refuses: one no app knows yet, unless a test names one.
    var reason = "later"
    var status = "idle"
    var isMachineActive = true
    var isTakingMessages = true
    var isRefusingMessages = false
    var mode = "send"
    var gate: Gate?
    var onContinue: (() -> Void)?
    private(set) var asked: [[String: Any]] = []
    private var runsOn: String?
    private let target = UUID()

    private var row: [String: Any] {
        var row: [String: Any] = ["id": "a", "title": "Test", "agent": "claude", "status": status]
        row["owner"] = runsOn == nil ? "mac" : "cloud"
        row["wanted"] = row["owner"]
        row["copy"] = copy.map { ["number": $0, "at": "2026-12-24T04:00:00.000Z", "complete": true] as [String: Any] }
        row["machine"] = runsOn.map { ["id": $0, "name": "Studio box", "active": true] as [String: Any] }
        let seen = Date.now.addingTimeInterval(-heard).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        row["directMessagesV1"] = runsOn == nil ? ["target": target.uuidString, "mode": mode, "seenAt": seen] : nil
        return row
    }

    func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        func reply(_ object: Any, _ status: Int = 200) throws -> (Data, URLResponse) {
            (try JSONSerialization.data(withJSONObject: object), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        switch url.lastPathComponent {
        case "protocol": return try reply(["version": 7, "macStartsV1": true, "machinesV1": true, "copiesV1": true] as [String: Any])
        case "tasks":
            let agents = awayAgent.map { [
                "source": $0, "id": "w1", "title": "Iris", "space": ["id": "s", "name": "Studio", "order": 0],
                "away": true, "seenAt": "2026-12-24T04:00:00.000Z"
            ] as [String: Any] }
            return try reply(["tasks": [row], "agents": agents.map { [$0] } ?? []])
        case "journal": return try reply([])
        case "starts":
            func box(_ id: String, _ name: String, _ agent: String, active: Bool) -> [String: Any] {
                ["id": id, "name": name, "system": "Its words", "agents": [["agent": agent, "ready": true]], "active": active]
            }
            let macs = macs.enumerated().map { index, mac -> [String: Any] in [
                "source": "mac\(index)", "active": mac.isActive, "seenAt": "2026-12-24T04:00:00.000Z",
                "offer": (mac.isOn ? ["on": true, "name": "Studio Mac", "spaces": []] : ["on": false, "name": "Studio Mac"]) as [String: Any]
            ] }
            let machines = [box("m1", "Studio box", "claude", active: isMachineActive), box("m2", "Codex box", "codex", active: true), box("m3", "Off box", "claude", active: false)]
            return try reply(["macs": macs, "machines": machines, "starts": []] as [String: Any])
        case "direct":
            guard isTakingMessages else { throw URLError(.networkConnectionLost) }
            let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
            let message = try XCTUnwrap(sent["message"] as? [String: Any])
            guard !isRefusingMessages else { return try reply(["error": "its words"], 422) }
            return try reply(["id": try XCTUnwrap(message["id"] as? String), "state": "queued"])
        case "continue":
            onContinue?()
            asked.append(try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any]))
            switch outcome {
            case .refused: return try reply(["error": "its words", "reason": reason], 409)
            case .lost: throw URLError(.networkConnectionLost)
            case .unlisted: return try reply(row)
            case .taken:
                runsOn = asked.last?["machine"] as? String
                return try reply(row)
            }
        default: throw URLError(.badURL)
        }
    }
}
