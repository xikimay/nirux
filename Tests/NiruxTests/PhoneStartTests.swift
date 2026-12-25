import CryptoKit
import NiruxCore
import XCTest
@testable import NiruxPhoneModel

@MainActor
final class PhoneStartTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let server = StartServer()

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    /// Each call is the app launched again over the same files.
    private func launch() throws -> TaskList {
        let phone = NiruxCloud.PairedPhone(.init(
            server: URL(string: "https://example.invalid")!, device: "one", secret: "unused", token: .init(clientID: "test", clientSecret: "test")
        ))
        let token = try JSONDecoder().decode(NiruxCloud.DeviceToken.self, from: Data(#"{"token":"test","expiresAt":"2099-12-10T11:00:00.000Z"}"#.utf8))
        let link = PhoneLink(phone, key: P256.Signing.PrivateKey(), token: token, transport: { [server] in try await server.answer($0) })
        let list = TaskList(link: link, gone: { _ in })
        list.notes.restore(phone, in: NoteFiles(root: root, defaults: UserDefaults(suiteName: root.lastPathComponent)!, protection: []))
        return list
    }

    private func ready(_ text: String = "Renew the invoices") async throws -> TaskList {
        let list = try launch()
        await list.loadStarts()
        list.notes.value.start?.text = text
        return list
    }

    func testAServerWithoutStartsOffersNoEntry() async throws {
        await server.set { $0.supports = false }
        let list = try launch()
        await list.loadStarts()
        XCTAssertNil(list.start)
    }

    func testARequestOpensItsSessionOnceTheMacSharesIt() async throws {
        let list = try await ready()
        XCTAssertEqual(list.startOption()?.space.id, "studio", "the only space")
        await list.startSession()
        XCTAssertEqual(list.start?.receipt?.state, .queued)
        XCTAssertNil(list.startedTask)
        await server.settle("started", task: "task_1")
        await list.loadStarts()
        XCTAssertEqual(list.startedTask, "task_1")
        list.closeStart()
        XCTAssertEqual(list.start, PhoneStart())
    }

    func testALostAnswerSendsTheSameRequestAfterARelaunch() async throws {
        await server.set { $0.losesAnswers = true }
        let first = try await ready()
        await first.startSession()
        XCTAssertNotNil(first.starts.problem)
        first.notes.finishSaving()
        await server.set { $0.losesAnswers = false; $0.hidesReceipts = true }
        let second = try launch()
        await second.loadStarts()
        XCTAssertTrue(second.start?.isOut == true)
        await second.startSession()
        await second.sendStart()
        let sent = await server.sent
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(Set(sent).count, 1, "one id, so one session")
        XCTAssertEqual(second.start?.receipt?.state, .queued)
    }

    func testAnAwayMacGetsNothingAndTheRequestStays() async throws {
        let list = try await ready()
        await server.set { $0.active = false }
        await list.startSession()
        XCTAssertEqual(list.start?.receipt?.state, .cancelled, "its id can start nothing later")
        XCTAssertNotNil(list.starts.problem)
        XCTAssertEqual(list.start?.text, "Renew the invoices")
        XCTAssertEqual(list.starts.listing?.obstacles(to: nil), [.away(mac: "Studio Mac")])
        await server.set { $0.active = true }
        await list.loadStarts()
        await list.startSession()
        XCTAssertEqual(list.start?.receipt?.state, .queued)
        let sent = await server.sent
        XCTAssertEqual(Set(sent).count, 2)
    }

    func testTheHomeSaysWhichMacItsAgentsAreOnOnceNoneIsHeard() async throws {
        @Sendable func away(source: String) -> String {
            #"""
            {"source":"\#(source)","id":"w1","title":"Iris","space":{"id":"studio","name":"Studio","order":0},
            "away":true,"seenAt":"2026-12-19T13:00:00.000Z"}
            """#
        }
        let studio = AwayMac.named("Studio Mac", since: Date(timeIntervalSince1970: 1_797_685_200))
        let cases: [(String, @Sendable (inout StartServer.Setup) -> Void, AwayMac?)] = [
            ("asleep", { _ in }, studio),
            ("no agent missing", { $0.listing = #"{"tasks":[],"agents":[]}"# }, nil),
            ("just awake", { $0.active = true }, nil),
            ("two Macs awake", { $0.active = true; $0.macs = ["mac", "other"] }, nil),
            ("two Macs", { $0.macs = ["mac", "other"] }, .unnamed),
            ("switch off", { $0.on = false }, .unnamed),
            ("no Mac heard for 30 days", { $0.macs = [] }, .unnamed),
            ("a server without starts", { $0.supports = false }, .unnamed),
            ("two Macs, their agents kept", {
                $0.macs = ["mac", "other"]
                $0.listing = #"{"tasks":[],"agents":[\#(away(source: "other"))]}"#
            }, studio),
            ("back awake, its agents not told yet", {
                $0.active = true
                $0.listing = #"{"tasks":[],"agents":[\#(away(source: "mac"))]}"#
            }, nil),
            ("a Mac without starts, its agents kept", { $0.listing = #"{"tasks":[],"agents":[\#(away(source: "old"))]}"# }, .unnamed)
        ]
        for (name, change, expected) in cases {
            await server.set { setup in
                setup = .init(active: false, listing: StartServer.Setup.silent)
                change(&setup)
            }
            let list = try launch()
            await list.load()
            XCTAssertNil(list.awayMac, "\(name): the starts aren't read yet")
            await list.loadStarts()
            XCTAssertEqual(list.awayMac, expected, name)
        }
    }

    func testAnOldReadingSaysNothingOfTheMac() async throws {
        await server.set { $0 = .init(active: false, listing: StartServer.Setup.silent) }
        let list = try launch()
        await list.load()
        await list.loadStarts()
        XCTAssertNotNil(list.awayMac)
        list.readAt? += 3600
        XCTAssertNil(list.awayMac)
        await server.set { $0.drops = true }
        await list.loadStarts()
        XCTAssertEqual(list.awayMac, .unnamed)
        await list.load()
        XCTAssertNotEqual(list.awayMac, .unnamed, "one failure doesn't undo a reading of this minute")
        list.setSelected(false)
        XCTAssertNil(list.awayMac)
        list.setSelected(true)
        XCTAssertNil(list.awayMac)
        await list.load()
        XCTAssertNotNil(list.awayMac)
        await server.set { $0.listing = nil }
        await list.load()
        XCTAssertNil(list.awayMac)
    }

    func testAnOldReadingDoesNotKeepAMacAwake() async throws {
        await server.set {
            $0 = .init(active: true, listing: #"""
            {"tasks":[],"agents":[{"source":"mac","id":"w1","title":"Iris","space":{"id":"studio","name":"Studio","order":0},
            "away":true,"seenAt":"2026-12-19T13:00:00.000Z"}]}
            """#)
        }
        let list = try launch()
        await list.load()
        await list.loadStarts()
        XCTAssertNil(list.awayMac)
        await server.set { $0.drops = true }
        await list.loadStarts()
        XCTAssertNil(list.awayMac, "one failure doesn't undo a reading of this minute")
        list.readAt? += 3600
        XCTAssertEqual(list.awayMac, .named("Studio Mac", since: Date(timeIntervalSince1970: 1_797_685_200)))
    }

    func testARequestWaitsForAChoiceOnceItsMacIsAwayThenStartsOnAMachine() async throws {
        await server.set { $0.hasMachine = true }
        let list = try await ready("")
        list.writeStart("Renew the invoices")
        XCTAssertEqual(list.start?.destination?.machine, nil)
        XCTAssertNil(list.spareMachine)
        await server.set { $0.active = false }
        await list.loadStarts()
        XCTAssertNil(list.startOption(), "written for the Mac")
        XCTAssertNil(list.spareMachine, "the home has read nothing since")
        await server.set { $0.listing = StartServer.Setup.silent }
        await list.load()
        XCTAssertEqual(list.spareMachine, "box")
        let option = try XCTUnwrap(list.starts.listing?.options.first)
        list.notes.value.start?.destination = option.destination(keeping: list.start?.destination?.with(\.machine, "m1"))
        await list.startSession()
        XCTAssertEqual(list.startedTask, "task_1", "at once")
        let machines = await server.machines
        XCTAssertEqual(machines, ["m1"])
    }

    func testARequestWrittenBeforeTheListingNeverMovesToAMachine() async throws {
        await server.set { $0.hasMachine = true }
        let list = try launch()
        list.notes.value.start = PhoneStart()
        list.writeStart("Renew the invoices")
        XCTAssertNil(list.start?.destination)
        await list.loadStarts()
        await server.set { $0.active = false }
        await list.loadStarts()
        XCTAssertNil(list.startOption())
        await list.startSession()
        XCTAssertFalse(list.start?.isOut == true)
        let machines = await server.machines
        XCTAssertEqual(machines, [])
    }

    func testARepositoryOnlyTheMacHasNeverTurnsIntoANewFolder() async throws {
        await server.set { $0.hasMachine = true; $0.active = false; $0.places = ["notes"] }
        let list = try await ready()
        XCTAssertEqual(list.startChoice()?.destination.place, "notes")
        XCTAssertNil(list.startOption())
        await server.set { $0.active = true }
        await list.loadStarts()
        XCTAssertEqual(list.start?.destination, .init(source: "mac", space: "studio", place: "notes", agent: .claude), "its Mac is back")
    }

    func testASessionIsAwayOnceItsMachineIsNotHeard() async throws {
        @Sendable func listing(heard: Bool, _ status: String) -> String {
            #"{"tasks":[{"id":"t","title":"Invoices","owner":"cloud","wanted":"cloud","lastSeq":0,"status":"\#(status)","#
                + #""machine":{"id":"m1","name":"box","active":\#(heard),"seenAt":"2026-12-19T13:00:00.000Z"}}],"agents":[]}"#
        }
        let list = try await ready()
        for (heard, status, expected) in [(true, "working", TaskList.Activity.working), (false, "working", .away), (false, "idle", .away), (false, "stopped", .stopped)] {
            await server.set { $0.listing = listing(heard: heard, status) }
            await list.load()
            let session = try XCTUnwrap(list.tasks.first)
            XCTAssertEqual(session.machine?.name, "box")
            XCTAssertEqual(list.activity(session), expected, "\(heard) \(status)")
        }
        let thread = ThreadState(owner: .cloud, status: .stopped, waits: [], dialogOnMac: false, isAway: true) { $0.answered }
        XCTAssertEqual(thread.activity, .stopped, "its journal is newer than the list")
    }

    func testAStopPromisesALaterMessageOnlyOnAMachineThatTakesOne() async throws {
        let list = try await ready()
        for (capability, promises) in [("", false), (#","machineStopV1":true"#, true)] {
            await server.set {
                $0.listing = #"{"tasks":[{"id":"t","title":"Invoices","owner":"cloud","wanted":"cloud","status":"working","#
                    + #""machine":{"id":"m1","name":"box","active":true\#(capability)} }],"agents":[]}"#
            }
            await list.load()
            XCTAssertEqual(try XCTUnwrap(list.tasks.first).stopWarning.contains("You can message it later"), promises)
        }
    }

    func testAMachineThatRefusesSaysWhyAndKeepsTheWords() async throws {
        await server.set { $0.hasMachine = true; $0.active = false; $0.refusal = "Its agent isn’t ready." }
        let list = try await ready()
        await list.startSession()
        XCTAssertEqual(list.starts.problem, "box refused: Its agent isn’t ready.")
        XCTAssertFalse(list.start?.isOut == true)
        XCTAssertEqual(list.start?.text, "Renew the invoices")

        for (reason, said) in [
            ("agent-not-ready", "The agent isn’t ready on box."), ("no-repository", "box refused: Its agent isn’t ready."),
            ("not-offered", "The Mac no longer takes sessions there. Nothing started. Choose again, then press Start.")
        ] {
            await server.set { $0.reason = reason }
            await list.startSession()
            XCTAssertEqual(list.starts.problem, said)
        }
    }

    func testAnUncertainStartIsNeverSentAgain() async throws {
        let list = try await ready()
        await list.startSession()
        await server.settle("uncertain")
        await list.loadStarts()
        await list.startSession()
        let sent = await server.sent
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(list.start?.canClose == true)
        await server.settle("started", task: "task_1")
        await list.loadStarts()
        XCTAssertEqual(list.startedTask, "task_1", "the Mac answered late")
    }

    func testACancelledRequestKeepsItsWords() async throws {
        let list = try await ready()
        await list.startSession()
        await list.cancelStart()
        XCTAssertEqual(list.start?.receipt?.state, .cancelled)
        XCTAssertEqual(list.start?.text, "Renew the invoices")
        XCTAssertFalse(list.start?.isOut == true)
    }

    func testSeveralSpacesNeedAChoiceThatNothingReplaces() async throws {
        await server.set { $0.spaces = ["home", "studio"] }
        let list = try await ready()
        XCTAssertNil(list.startOption())
        let home = try XCTUnwrap(list.starts.listing?.options.first)
        list.notes.value.start?.destination = home.destination()
        XCTAssertEqual(list.startOption()?.space.id, home.space.id)
        await server.set { $0.spaces = ["studio"] }
        await list.loadStarts()
        XCTAssertNil(list.startOption(), "the one picked is gone: another is never picked for it")
    }

    func testARepositoryNoLongerOfferedIsNotReplaced() async throws {
        await server.set { $0.places = ["site", "nirux"] }
        let list = try await ready("")
        list.writeStart("Renew the invoices")
        XCTAssertEqual(list.start?.destination?.place, "site")
        await server.set { $0.places = ["nirux"] }
        await list.loadStarts()
        XCTAssertNil(list.startOption())
        await list.startSession()
        XCTAssertNil(list.start?.request)
        XCTAssertNil(list.starts.problem)
    }

    func testTwoMacsWithTheSameSpaceNeedAChoice() async throws {
        await server.set { $0.macs = ["mac", "other"] }
        let list = try await ready()
        XCTAssertNil(list.startOption())
        await server.set { $0.macs = ["mac"] }
        await list.loadStarts()
        list.writeStart("Renew the invoices")
        await server.set { $0.macs = ["other", "mac"] }
        await list.loadStarts()
        XCTAssertEqual(list.startOption()?.source, "mac", "written for that one")
    }

    func testARequestTheServerForgotCanBeCleared() async throws {
        let list = try await ready()
        await list.startSession()
        await server.settle("claimed")
        await list.loadStarts()
        XCTAssertFalse(list.start?.canClose == true)
        await server.set { $0.hidesReceipts = true }
        await list.loadStarts()
        XCTAssertEqual(list.start?.receipt?.state, .uncertain)
        XCTAssertTrue(list.start?.canClose == true)
    }

    func testStartPressedTwiceSendsOnceAndBlamesNothing() async throws {
        let list = try await ready()
        async let first: Void = list.startSession()
        async let second: Void = list.startSession()
        _ = await (first, second)
        await list.startSession()
        let sent = await server.sent
        XCTAssertEqual(sent.count, 1)
        XCTAssertNil(list.starts.problem)
    }

    func testAReadingCutShortIsNoFailure() async throws {
        let list = try await ready()
        await server.set { $0.drops = true }
        let reading = Task { await list.loadStarts() }
        reading.cancel()
        await reading.value
        XCTAssertNil(list.starts.failure)
        await list.loadStarts()
        XCTAssertNotNil(list.starts.failure)
    }

    func testAServerThatStoppedTakingStartsSaysSo() async throws {
        let first = try await ready()
        first.notes.finishSaving()
        await server.set { $0.supports = false }
        let second = try launch()
        await second.loadStarts()
        XCTAssertEqual(second.start?.text, "Renew the invoices")
        XCTAssertNotNil(second.starts.failure)
    }

    func testNothingGoesWithoutItsCopyOnDisk() async throws {
        let list = try await ready()
        list.notes.finishSaving()
        try FileManager.default.removeItem(at: root)
        try Data().write(to: root)
        await list.startSession()
        XCTAssertNotNil(list.starts.problem)
        let sent = await server.sent
        XCTAssertEqual(sent, [])
    }
}

/// nirux-cloud's /starts for a phone, in memory: one request per id.
private actor StartServer {
    struct Setup {
        static let silent = #"{"tasks":[],"agents":[],"complete":false}"#
        var supports = true
        var active = true
        var macs = ["mac"]
        var places: [String] = []
        var losesAnswers = false
        var hidesReceipts = false
        var drops = false
        var spaces = ["studio"]
        var on = true
        var hasMachine = false
        /// Why the machine takes nothing.
        var refusal: String?
        var reason: String?
        /// The answer to GET /tasks; none: the server fails.
        var listing: String?
    }

    private var setup = Setup()
    private(set) var sent: [String] = []
    private(set) var machines: [String] = []
    private var receipts: [String: (state: String, task: String?)] = [:]

    func set(_ change: @Sendable (inout Setup) -> Void) { change(&setup) }

    func settle(_ state: String, task: String? = nil) {
        for id in receipts.keys { receipts[id] = (state, task) }
    }

    private func receipt(_ id: String) -> [String: Any] {
        var receipt: [String: Any] = ["id": id, "state": receipts[id]?.state ?? "", "at": "2026-12-19T13:00:00.000Z"]
        receipt["taskId"] = receipts[id]?.task
        return receipt
    }

    func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        func reply(_ object: Any, _ status: Int = 200) throws -> (Data, URLResponse) {
            (try JSONSerialization.data(withJSONObject: object), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        if url.path == "/tasks" {
            guard let listing = setup.listing else { throw URLError(.timedOut) }
            return (Data(listing.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        guard url.path == "/starts" else { return try reply(["version": 7, "macStartsV1": setup.supports] as [String: Any]) }
        guard request.httpMethod == "POST" else {
            if setup.drops { throw URLError(.cancelled) }
            let places = setup.places.map { ["id": $0, "name": $0] }
            let spaces = setup.spaces.map { ["id": $0, "name": $0, "order": 0, "places": places, "agents": ["claude"]] as [String: Any] }
            let macs = setup.macs.map { source -> [String: Any] in [
                "source": source, "active": setup.active, "seenAt": "2026-12-19T13:00:00.000Z",
                "offer": (setup.on ? ["on": true, "name": "Studio Mac", "spaces": spaces] : ["on": false, "name": "Studio Mac"]) as [String: Any]
            ] }
            let machines = [
                "id": "m1", "name": "box", "system": "Its words", "agents": [["agent": "claude", "ready": true]], "active": true, "seenAt": "2026-12-19T13:00:00.000Z"
            ] as [String: Any]
            return try reply(["macs": macs, "machines": setup.hasMachine ? [machines] : [], "starts": setup.hidesReceipts ? [] : receipts.keys.map(receipt)])
        }
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        if body["type"] as? String == "cancel" {
            let id = try XCTUnwrap(body["id"] as? String)
            if receipts[id].map({ $0.state == "queued" }) ?? true { receipts[id] = ("cancelled", nil) }
            return try reply(receipt(id))
        }
        let id = try XCTUnwrap((body["start"] as? [String: Any])?["id"] as? String)
        sent.append(id)
        if let machine = (body["start"] as? [String: Any])?["machine"] as? String {
            if let refusal = setup.refusal { return try reply(["error": refusal, "reason": setup.reason].compactMapValues(\.self), 409) }
            machines.append(machine)
            receipts[id] = ("started", "task_1")
        }
        if receipts[id] == nil {
            guard setup.active else { return try reply(["error": "this start is not available"], 409) }
            receipts[id] = ("queued", nil)
        }
        if setup.losesAnswers { throw URLError(.networkConnectionLost) }
        return try reply(receipt(id))
    }
}
