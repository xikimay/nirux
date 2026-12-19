import AppKit
import NiruxCore
import XCTest
@testable import Nirux

/// Sessions a paired iPhone starts on this Mac: what the Mac offers, what it
/// takes, and that a lost answer or a crash never starts one twice.
@MainActor
final class CloudStartsFlowTests: XCTestCase {
    private let server = URL(string: "https://nirux.example.com")!

    func testTheSwitchOffSaysSoAndStartsNothing() throws {
        try withShell { harness, cloud in
            let space = try NewTaskFlowTests.anchoredSpace(harness)
            let before = harness.shell.workspaces.count
            harness.shell.cloudJournalCenter.showsAllSpaces = true
            cloud.queue(request(in: space.id))
            sync(harness, until: "the offer") { !cloud.offers.isEmpty }
            XCTAssertEqual(cloud.offers.last, ["on": false, "name": "Studio Mac"])
            XCTAssertEqual(cloud.takes, [])
            XCTAssertEqual(harness.shell.workspaces.count, before)
        }
    }

    func testTheSwitchOffersTheSharedSpacesOnly() throws {
        try withShell { harness, cloud in
            let folder = SpaceAnchor(kind: .folder(path: harness.home), name: "Notes", isDefault: false)
            let space = try NewTaskFlowTests.anchoredSpace(harness, also: [folder])
            _ = harness.shell.workspaceStore.createProfile(named: "Private", anchors: [], select: false)
            try share(space.id)
            let app = NiruxApp()
            app.shell = harness.shell
            app.claudeStatusLineStateReader = { .none }
            app.claudeStatusLineInstaller = { _ in }
            defer {
                app.settingsPanel?.close()
                app.shell = nil
            }
            app.showSettings(nil)
            app.settingsController?.select(.app("cloud"))
            let box = try XCTUnwrap(app.settingsCloudPane).startsBox
            XCTAssertEqual(box.state, .off)
            box.performClick(nil)
            sync(harness, until: "the offer") { cloud.offers.last?["on"] as? Bool == true }
            let spaces = try XCTUnwrap(cloud.offers.last?["spaces"] as? [NSDictionary])
            XCTAssertEqual(spaces.map { $0["name"] as? String }, ["Repo"])
            XCTAssertEqual((spaces[0]["places"] as? [NSDictionary])?.map { $0["name"] as? String }, [space.anchors[0].name, "Notes"])
            XCTAssertEqual(spaces[0]["agents"] as? [String], ["claude", "codex"])
            XCTAssertFalse(String(describing: spaces).contains(harness.repo), "a path left the Mac")
            XCTAssertEqual(Persistence.load()?.settings?.phonesStartOn, server.absoluteString)

            try share(space.id, false)
            box.performClick(nil)
            sync(harness, until: "the withdrawal, with no task shown") { cloud.offers.last?["on"] as? Bool == false }
            XCTAssertFalse(harness.shell.needsCloudStarts)

            box.performClick(nil)
            XCTAssertTrue(app.writeCloudServer(URL(string: "https://other.example.com")))
            XCTAssertEqual(harness.shell.cloudStartOffer(on: URL(string: "https://other.example.com")!).on, false, "another server asks again")
        }
    }

    func testARequestStartsOneSessionBehindTheUsersAndItsTaskTakesItsID() throws {
        try withShell { harness, cloud in
            let shell = harness.shell
            let space = try NewTaskFlowTests.anchoredSpace(harness)
            try allow(shell, space.id)
            let other = shell.workspaceStore.createProfile(named: "Elsewhere", anchors: [], select: true)
            shell.addWorkspace(title: "Mine", profileID: other.id)
            let front = try XCTUnwrap(shell.activeWorkspace)
            let asked = request(in: space.id, place: try XCTUnwrap(shell.cloudStartOffer(on: server).spaces?.first?.places.first?.id))
            cloud.queue(asked)

            sync(harness, until: "the receipt") { cloud.ends[asked.id] == "started" }
            XCTAssertEqual(cloud.takes, [asked.id])
            let started = try XCTUnwrap(shell.workspaces.first { $0.id == asked.id.uuidString })
            XCTAssertEqual(started.profileID, space.id)
            XCTAssertEqual(started.title, "Renew the invoices")
            XCTAssertNotEqual(started.cwd.realPath, harness.repo.realPath, "a worktree of its own")
            XCTAssertTrue(shell.activeWorkspace === front, "it took the front")
            XCTAssertEqual(cloud.tasks, [], "shown before its agent is up")

            let worker = AgentStandIn()
            defer { worker.remove() }
            let column = try XCTUnwrap(started.columns.first)
            column.launch("exec /bin/zsh -fic " + worker.command().shellQuoted, agent: .claude)
            sync(harness, until: "its task") { cloud.tasks == [asked.id.uuidString.lowercased()] }

            shell.startStuckWatch()
            defer { shell.stopStuckWatch() }
            let due = try XCTUnwrap(shell.cloudStartsDue(now: Date()), "the background asks too")
            XCTAssertLessThanOrEqual(due.timeIntervalSinceNow, CloudStarts.pollInterval)

            cloud.queue(asked)
            shell.cloudJournalCenter.starts[server]?.syncSoon()
            let polls = cloud.offers.count
            sync(harness, until: "another poll") { cloud.offers.count > polls }
            XCTAssertEqual(shell.workspaces.filter { $0.title == started.title }.count, 1)
        }
    }

    func testASpaceWithoutRepositoryStartsInAFolderAndAGoneRepositoryIsRefused() throws {
        try withShell { harness, cloud in
            let shell = harness.shell
            let plain = shell.workspaceStore.createProfile(named: "Ideas", anchors: [], select: false)
            let gone = SpaceAnchor(kind: .gitRepository(commonDir: harness.home + "/gone/.git"), name: "gone", isDefault: true)
            let broken = shell.workspaceStore.createProfile(named: "Broken", anchors: [gone], select: false)
            try allow(shell, plain.id)
            try share(broken.id)
            let asked = request(in: plain.id)
            cloud.queue(asked)
            sync(harness, until: "the session") { cloud.ends[asked.id] == "started" }
            let started = try XCTUnwrap(shell.workspaces.first { $0.id == asked.id.uuidString })
            XCTAssertTrue(started.isFolderTask)

            shell.cloudJournalCenter.starts[server]?.syncSoon()
            let place = shell.cloudStartOffer(on: server).spaces?.first { $0.id == broken.id }?.places.first?.id
            let refused = request(in: broken.id, place: try XCTUnwrap(place))
            cloud.queue(refused)
            sync(harness, until: "the refusal") { cloud.ends[refused.id] == "refused" }
            XCTAssertTrue(cloud.details[refused.id]?.contains("gone") == true)
            XCTAssertFalse(shell.workspaces.contains { $0.id == refused.id.uuidString })
        }
    }

    func testAServerFromBeforeStartsGetsNone() throws {
        try withShell { harness, cloud in
            cloud.supports = false
            let space = try NewTaskFlowTests.anchoredSpace(harness)
            try allow(harness.shell, space.id)
            sync(harness, until: "the protocol") { harness.shell.cloudJournalCenter.protocols[self.server] != nil }
            sync(harness, until: "a heartbeat after") { true }
            XCTAssertFalse(cloud.requests.contains { $0.hasSuffix("/starts/mac") })
        }
    }

    // MARK: - Lost answers and crashes

    func testALostGrantStartsNothing() async throws {
        let (cloud, starts, asked) = try granting()
        cloud.losesGrants = true
        var begun = 0
        let shell = shell { _ in begun += 1; return .started }
        try await exchange(starts, cloud, shell) { cloud.takes == [asked.id] }
        cloud.losesGrants = false
        try await exchange(starts, cloud, shell) { cloud.ends[asked.id] == "refused" }
        XCTAssertEqual(begun, 0)
    }

    func testACrashOnceBegunNeverBeginsAgain() async throws {
        for opened in [true, false] {
            let (cloud, starts, asked) = try granting()
            var begun = 0
            let crashing = shell { _ in
                begun += 1
                return await withCheckedContinuation { self.crashed.append($0) }
            }
            try await exchange(starts, cloud, crashing) { begun == 1 }
            let relaunched = try CloudStarts(server: server)
            relaunched.supported = true
            XCTAssertTrue(relaunched.pending)
            let after = shell(opened: opened) { _ in begun += 1; return .started }
            try await exchange(relaunched, cloud, after) { cloud.ends[asked.id] != nil }
            XCTAssertEqual(cloud.ends[asked.id], opened ? "started" : "uncertain")
            XCTAssertEqual(begun, 1)
        }
    }

    func testAReceiptTheServerMissedGoesAgainAfterARelaunch() async throws {
        let (cloud, starts, asked) = try granting()
        cloud.losesEnds = true
        var begun = 0
        let shell = shell { _ in begun += 1; return .refused("No disk\u{7}") }
        try await exchange(starts, cloud, shell) { cloud.lostEnds > 0 }
        cloud.losesEnds = false
        let relaunched = try CloudStarts(server: server)
        relaunched.supported = true
        try await exchange(relaunched, cloud, shell) { cloud.ends[asked.id] == "refused" }
        XCTAssertEqual(cloud.details[asked.id], "No disk")
        XCTAssertEqual(begun, 1)
    }

    func testEachOfferGoesUnderAHigherRevisionEvenWithoutTheLedger() async throws {
        let (cloud, starts, _) = try granting()
        cloud.dropQueue()
        let on = shell { _ in .started }
        try await exchange(starts, cloud, on) { cloud.revisions.count > 1 }
        XCTAssertEqual(Set(cloud.revisions).count, 1, "the same offer")
        let last = try XCTUnwrap(cloud.revisions.last)
        try FileManager.default.removeItem(at: Persistence.stateDirectory.appendingPathComponent("CloudStarts"))
        let fresh = try CloudStarts(server: server)
        fresh.supported = true
        try await exchange(fresh, cloud, on) { cloud.revisions.contains { $0 > last } }
    }

    private var crashed: [CheckedContinuation<NiruxCloud.StartEnd, Never>] = []

    override func tearDown() async throws {
        crashed.forEach { $0.resume(returning: .uncertain) }
        crashed = []
    }

    private func granting() throws -> (StartCloud, CloudStarts, NiruxCloud.StartRequest) {
        useStateFolder(try temporaryFolder().path)
        let cloud = StartCloud()
        let asked = request(in: "space")
        cloud.queue(asked)
        let starts = try CloudStarts(server: server)
        starts.supported = true
        return (cloud, starts, asked)
    }

    private func shell(
        opened: Bool = false, start: @escaping @MainActor (NiruxCloud.StartRequest) async -> NiruxCloud.StartEnd
    ) -> CloudStarts.Shell {
        let space = NiruxCloud.StartOffer.Space(.init(id: "space", name: "Space", order: 0), places: [], agents: [.claude])
        return .init(offer: { .init(name: "Mac", spaces: [space]) }, opened: { _ in opened }, start: start, synced: { _ in })
    }

    private func exchange(_ starts: CloudStarts, _ cloud: StartCloud, _ shell: CloudStarts.Shell, until done: @escaping @MainActor () -> Bool) async throws {
        let client = client(cloud)
        try await waitUntil("the exchange") {
            starts.syncSoon()
            starts.sync(client, secret: "secret", now: Date(), retry: 0, shell: shell)
            return done()
        }
    }

    // MARK: - Fixtures

    private func request(in space: String, place: String? = nil) -> NiruxCloud.StartRequest {
        .init(id: UUID(), source: "source", space: space, place: place, agent: .claude, text: "Renew the invoices")
    }

    private func client(_ cloud: StartCloud) -> NiruxCloudClient {
        NiruxCloudClient(server: server, token: .init(clientID: "id", clientSecret: "secret"), transport: { request in
            try await MainActor.run { try cloud.answer(request) }
        })
    }

    private func share(_ space: String, _ on: Bool = true) throws {
        let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: space))
        var defaults = store.load().defaults
        defaults.cloudJournal = on ? true : nil
        _ = try store.save(defaults).get()
    }

    private func allow(_ shell: NiruxShellView, _ space: String) throws {
        try share(space)
        shell.cloudJournalCenter.startsServer = server
        shell.cloudJournalCenter.server = (server, Date())
    }

    private func withShell(_ body: (UIFlowHarness, StartCloud) throws -> Void) throws {
        try UIFlowHarness.run { harness in
            addTeardownBlock { @MainActor in AgentHookCenter.shared.journalsFinalMessages = false }
            let cloud = StartCloud()
            XCTAssertTrue(Persistence.updateSettings(liveLayout: harness.shell.persistedState()) { $0.cloudServer = self.server.absoluteString })
            harness.shell.sideEffects.cloudToken = { _ in NiruxCloud.ServiceToken(clientID: "id", clientSecret: "secret") }
            harness.shell.sideEffects.cloudTransport = { request in try await MainActor.run { try cloud.answer(request) } }
            try body(harness, cloud)
        }
    }

    private func sync(_ harness: UIFlowHarness, until what: String, _ done: @escaping @MainActor () -> Bool) {
        harness.waitUntil(what, timeout: .gitWork) {
            harness.shell.updateSidebar()
            harness.shell.syncCloudJournals(snapshot: harness.shownReading())
            return done()
        }
    }
}

/// nirux-cloud's POST /starts/mac, in memory: it gives a request once.
@MainActor
private final class StartCloud {
    var supports = true
    var losesGrants = false
    var losesEnds = false
    private(set) var lostEnds = 0
    private(set) var offers: [NSDictionary] = []
    private(set) var revisions: [Int] = []
    private(set) var takes: [UUID] = []
    private(set) var ends: [UUID: String] = [:]
    private(set) var details: [UUID: String] = [:]
    private(set) var tasks: [String] = []
    private(set) var requests: [String] = []
    private var waiting: [NiruxCloud.StartRequest] = []

    func queue(_ request: NiruxCloud.StartRequest) { waiting.append(request) }
    func dropQueue() { waiting = [] }

    func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        requests.append("\(request.httpMethod ?? "GET") \(url.path)")
        let body = try request.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        func reply(_ object: Any, _ status: Int = 200) throws -> (Data, URLResponse) {
            (try JSONSerialization.data(withJSONObject: object), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        switch url.path {
        case "/protocol":
            return try reply(["version": 7, "macStartsV1": supports] as [String: Any])
        case "/starts/mac":
            XCTAssertNotNil(request.value(forHTTPHeaderField: "X-Nirux-Source"))
            return try answerMac(body, reply)
        case "/tasks" where request.httpMethod == "POST":
            tasks.append(try XCTUnwrap(body["key"] as? String))
            return try reply(["task": ["id": "task_1"]], 201)
        case "/tasks/task_1/journal" where request.httpMethod == "POST":
            return try reply(["seq": 1, "type": "task.status", "data": ["status": "idle"]])
        default:
            return try reply([])
        }
    }

    private func answerMac(_ body: [String: Any], _ reply: (Any, Int) throws -> (Data, URLResponse)) throws -> (Data, URLResponse) {
        switch body["type"] as? String {
        case "poll":
            let offer = try XCTUnwrap(body["offer"] as? NSDictionary)
            offers.append(offer)
            revisions.append(try XCTUnwrap(body["revision"] as? Int))
            guard let head = waiting.first else { return try reply([:] as [String: Any], 200) }
            return try reply(["head": JSONSerialization.jsonObject(with: JSONEncoder().encode(head))], 200)
        case "take":
            let id = try id(body)
            guard waiting.contains(where: { $0.id == id }), !takes.contains(id) else { return try reply(["error": "gone"], 409) }
            waiting.removeAll { $0.id == id }
            takes.append(id)
            if losesGrants { throw URLError(.networkConnectionLost) }
            return try reply(["granted": true], 200)
        case "finish":
            if losesEnds {
                lostEnds += 1
                throw URLError(.networkConnectionLost)
            }
            let id = try id(body)
            ends[id] = body["state"] as? String
            details[id] = body["detail"] as? String
            return try reply([:] as [String: Any], 200)
        default:
            throw URLError(.badURL)
        }
    }

    private func id(_ body: [String: Any]) throws -> UUID { try XCTUnwrap((body["id"] as? String).flatMap(UUID.init)) }
}
