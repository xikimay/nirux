import AppKit
import XCTest
@testable import Nirux

/// The Linear section of a Product task against a stand-in for Linear: a made-up workspace, no network, no Keychain
/// item of the app (docs/design/product.md).
@MainActor
final class ProductLinearTests: XCTestCase {
    final class Keys: LinearKeyStore, @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [String: (key: String, access: String)]
        private var trouble: (reads: Bool, renewals: Bool) = (false, false)
        private var readsLeft: Int?
        private var frozen = false
        private let answered = DispatchSemaphore(value: 0)

        init(_ kept: [String: String] = [:]) { self.kept = kept.mapValues { ($0, UUID().uuidString) } }
        func fail(reads: Bool = false, renewals: Bool = false) { lock.withLock { trouble = (reads, renewals) } }
        func access(for workspace: String) throws -> String? {
            try lock.withLock {
                if trouble.reads { throw KeychainSecrets.Failure(status: errSecInteractionNotAllowed) }
                return kept[workspace]?.access
            }
        }
        func renewAccess(for workspace: String) throws {
            try lock.withLock {
                if trouble.renewals { throw KeychainSecrets.Failure(status: errSecInteractionNotAllowed) }
                kept[workspace]?.access = UUID().uuidString
            }
        }
        /// At the `read`th key read from now on, the user is asked first, until `answer()`.
        func ask(atRead read: Int) { lock.withLock { readsLeft = read } }
        var isAsking: Bool { lock.withLock { readsLeft == 0 } }
        func answer() { answered.signal() }
        /// Asked on the main thread, which then waits for the user too.
        var hasFrozenNirux: Bool { lock.withLock { frozen } }
        func key(for workspace: String) -> String? {
            let key = lock.withLock {
                readsLeft = readsLeft.map { $0 - 1 }
                return kept[workspace]?.key
            }
            if isAsking {
                if Thread.isMainThread { lock.withLock { frozen = true } } else { answered.wait() }
            }
            return key
        }
        func save(_ key: String, for workspace: String) { lock.withLock { kept[workspace] = (key, UUID().uuidString) } }
        func deleteKey(for workspace: String) { lock.withLock { kept[workspace] = nil } }
    }

    /// One workspace, "demo", that a key opens.
    final class LinearStandIn: @unchecked Sendable {
        struct Issue {
            var id, key, title, state: String
            var isOffLimits = false
            var team = "t1"
            var workspace = "demo"
            var archived = false
            var trashed = false
        }

        static let statuses = [("Todo", "unstarted"), ("In Progress", "started"), ("In Review", "started"), ("Done", "completed"), ("Canceled", "canceled")]

        private let lock = NSLock()
        private var issues: [Issue] = []
        private var refusal: (status: Int, headers: [String: String])?
        private var isOffline = false
        private var queries: [String] = []
        private var references: [String] = []
        private var written: [String] = []
        private var attempts = 0
        private var writing: Writing = .allowed

        enum Writing {
            case allowed, refused
            /// Linear does it, and its answer never comes.
            case unanswered
        }

        /// What was asked, oldest first.
        var asked: [String] { lock.withLock { queries } }
        var singleReads: [String] { lock.withLock { references } }
        func sees(_ request: URLRequest) -> Bool {
            let body = request.httpBody ?? Data()
            let text = String(decoding: body, as: UTF8.self)
            let isWrite = text.contains("issueUpdate")
            if isWrite { lock.withLock { attempts += 1 } }
            if text.contains("issue(id:"), let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let id = (object["variables"] as? [String: String])?["id"] { lock.withLock { references.append(id) } }
            return isWrite
        }
        var writesAsked: Int { lock.withLock { attempts } }
        /// The statuses set, oldest first.
        var sent: [String] { lock.withLock { written } }
        func write(_ writing: Writing) { lock.withLock { self.writing = writing } }
        func move(_ id: String, to state: String) {
            lock.withLock { issues = issues.map { issue in issue.id == id ? .init(id: id, key: issue.key, title: issue.title, state: state) : issue } }
        }
        func set(_ issues: Issue...) { lock.withLock { self.issues = issues } }
        func refuse(_ status: Int?, _ headers: [String: String] = [:]) { lock.withLock { refusal = status.map { ($0, headers) } } }
        func goOffline(_ offline: Bool = true) { lock.withLock { isOffline = offline } }

        func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
            try lock.withLock {
                let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
                let query = body?["query"] as? String ?? ""
                let variables = body?["variables"] as? [String: Any]
                queries.append(query)
                if isOffline { throw URLError(.notConnectedToInternet) }
                let key = request.value(forHTTPHeaderField: "Authorization") ?? ""
                let refused = refusal ?? (key.hasPrefix("lin_api_made_up") ? nil : (401, [:]))
                let url = try XCTUnwrap(request.url)
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: refused?.status ?? 200, httpVersion: nil, headerFields: refused?.headers))
                if refused != nil { return (Data(), response) }
                let data: [String: Any]
                if query.contains("organization") {
                    let name = key.hasSuffix("elsewhere") ? "Elsewhere" : "Demo"
                    data = ["viewer": ["name": "Ana"], "organization": ["name": name, "urlKey": name.lowercased()]]
                } else if query.hasPrefix("mutation") {
                    if writing == .refused { return (Data(), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil))) }
                    let index = try XCTUnwrap(issues.firstIndex { $0.id == variables?["id"] as? String })
                    issues[index].state = try XCTUnwrap(variables?["status"] as? String)
                    written.append(issues[index].state)
                    if writing == .unanswered { throw URLError(.networkConnectionLost) }
                    data = ["issueUpdate": ["issue": Self.json(issues[index])]]
                } else if query.contains("states(") {
                    data = ["team": ["states": ["nodes": Self.statuses.enumerated().map { index, status in
                        ["id": status.0, "name": status.0, "type": status.1, "position": index]
                    }]]]
                } else if let wanted = variables?["id"] as? String {
                    guard let issue = issues.first(where: { $0.key == wanted || $0.id == wanted }) else {
                        return (try JSONSerialization.data(withJSONObject: ["errors": [["message": "Entity not found: Issue"]]]), response)
                    }
                    if issue.isOffLimits { return (try JSONSerialization.data(withJSONObject: ["errors": [["message": "Not yours"]]]), response) }
                    data = ["issue": Self.json(issue)]
                } else {
                    let ids = ((variables?["filter"] as? [String: Any])?["id"] as? [String: Any])?["in"] as? [String] ?? []
                    data = ["issues": ["nodes": issues.filter { ids.contains($0.id) }.map(Self.json)]]
                }
                return (try JSONSerialization.data(withJSONObject: ["data": data]), response)
            }
        }

        private static func json(_ issue: Issue) -> [String: Any] {
            [
                "id": issue.id, "identifier": issue.key, "url": "https://linear.app/\(issue.workspace)/issue/\(issue.key)/pair", "title": issue.title,
                "state": ["id": issue.state, "name": issue.state], "team": ["id": issue.team, "name": "Demo"], "assignee": ["displayName": "Ana"],
                "archivedAt": issue.archived ? "2026-12-01" : NSNull(), "trashed": issue.trashed
            ]
        }
    }

    /// Holds the answers of Linear while it is closed.
    actor Gate {
        private var isOpen = true
        private var holdsWrites = false
        private var held: [CheckedContinuation<Void, Never>] = []

        func close() { isOpen = false }
        func holdWrites() { holdsWrites = true }
        func open() {
            (isOpen, holdsWrites) = (true, false)
            held.forEach { $0.resume() }
            held = []
        }
        func pass(isWrite: Bool) async {
            if !isOpen || holdsWrites && isWrite { await withCheckedContinuation { held.append($0) } }
        }
    }

    let linear = LinearStandIn()
    let gate = Gate()

    func waitFor(_ work: @escaping @Sendable () async -> Void) {
        let done = expectation(description: "done")
        Task {
            await work()
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
    }

    private func transport(through gate: Gate) -> NiruxCloudClient.Transport {
        { [linear] in
            await gate.pass(isWrite: linear.sees($0))
            return try linear.answer($0)
        }
    }

    private func withProduct(
        _ keys: Keys, links: [String] = ["DEM-12"], _ body: (UIFlowHarness, ProductRegister.Store, ProductRegisterView) throws -> Void
    ) throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.linearKeys = keys
            shell.linearTransport = transport(through: gate)
            shell.sideEffects.appIsActive = { true }
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: shell.activeProfileID))
            try store.update { register in
                for key in links {
                    let brief = ProductRegister.Brief(title: "Task of \(key)", criteria: ["Both reply"], linearURL: "https://linear.app/demo/issue/\(key)")
                    try register.add(brief, id: UUID(), at: Date(timeIntervalSinceNow: -600))
                }
            }
            shell.showProductRegister()
            try body(harness, store, try XCTUnwrap(shell.productRegister))
        }
    }

    func shows(_ text: String, in view: NSView) -> Bool {
        UIFlowHarness.descendant(of: view, as: NSTextField.self) { $0.stringValue.hasPrefix(text) } != nil
    }

    func press(_ title: String, in view: NSView) throws {
        try XCTUnwrap(UIFlowHarness.descendant(of: view, as: NSButton.self) { $0.title == title }, title).performClick(nil)
    }

    /// Answers the sheet the section opened.
    private func answer(_ harness: UIFlowHarness, _ action: String, key: String? = nil) throws {
        harness.waitUntil("the sheet opens") { harness.window.attachedSheet != nil }
        let sheet = try XCTUnwrap(harness.window.attachedSheet)
        let root = try XCTUnwrap(sheet.contentView)
        if let key { try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSSecureTextField.self) { _ in true }).stringValue = key }
        try press(action, in: root)
        harness.waitUntil("the sheet is answered") { harness.window.attachedSheet !== sheet }
    }

    private func saysInSheet(_ harness: UIFlowHarness, _ text: String) {
        harness.waitUntil("the form opens again: \(text)") {
            harness.window.attachedSheet?.contentView.map { root in
                UIFlowHarness.descendant(of: root, as: NSTextField.self) { $0.stringValue.contains(text) } != nil
            } == true
        }
    }

    func testNothingIsAskedUntilAKeyOfThatWorkspaceConnectsIt() throws {
        linear.set(.init(id: "a1", key: "DEM-12", title: "Pair two Macs", state: "Done"))
        let keys = Keys()
        try withProduct(keys) { harness, store, view in
            let before = try store.load()
            view.readLinear(at: view.linear.next)
            XCTAssertTrue(shows("Connect to see issue status", in: view))
            XCTAssertEqual(linear.asked, [])

            try press("Connect…", in: view)
            try answer(harness, "Connect", key: "wrong")
            saysInSheet(harness, "Linear refused the key")
            try answer(harness, "Connect", key: "lin_api_made_up_elsewhere")
            saysInSheet(harness, "This key opens “Elsewhere”, not “demo”.")
            XCTAssertNil(keys.key(for: "demo"))
            XCTAssertEqual(try store.load(), before)
            try answer(harness, "Connect", key: " lin_api_made_up\n")
            harness.waitUntil("the issue is read") { shows("Done  ·  Ana", in: view) && shows("Pair two Macs", in: view) }
            XCTAssertEqual(keys.key(for: "demo"), "lin_api_made_up")

            let item = try XCTUnwrap(view.selected)
            XCTAssertEqual(item.issue?.id, "a1")
            XCTAssertEqual(item.stage, .brief, "done in Linear proves nothing here")
            XCTAssertEqual(item.events.dropLast(), before.items.first?.events[...])
            XCTAssertTrue(linear.asked.allSatisfy { $0.hasPrefix("query") }, "nothing is written")
            let folder = store.fileURL.deletingLastPathComponent()
            for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
                let data = try? Data(contentsOf: folder.appendingPathComponent(name))
                XCTAssertNil(data?.range(of: Data("lin_api".utf8)), name)
            }
        }
    }

    func testOfflineKeepsTheLastReadingAndDisconnectForgetsItButNotTheLink() throws {
        linear.set(.init(id: "a1", key: "DEM-12", title: "Pair two Macs", state: "Todo"))
        let keys = Keys(["demo": "lin_api_made_up"])
        try withProduct(keys) { harness, store, view in
            harness.waitUntil("the issue is read") { shows("Todo  ·  Ana", in: view) }
            linear.goOffline()
            harness.shell.dismissProduct()
            harness.shell.showProductRegister()
            let view = try XCTUnwrap(harness.shell.productRegister)
            harness.waitUntil("offline is said") { shows("Linear can’t be reached.", in: view) }
            XCTAssertTrue(shows("Todo  ·  Ana  ·  read ", in: view))

            linear.goOffline(false)
            linear.set(.init(id: "a1", key: "OPS-4", title: "Pair two Macs", state: "In Progress"))
            view.readLinear(at: view.linear.next)
            harness.waitUntil("it reads again, under its new key") { shows("In Progress  ·  Ana", in: view) }
            XCTAssertFalse(shows("Linear can’t be reached.", in: view))
            XCTAssertNotNil(UIFlowHarness.descendant(of: view, as: NSButton.self) { $0.title == "↗  OPS-4" })

            try press("Disconnect…", in: view)
            try answer(harness, "Disconnect")
            harness.waitUntil("it is disconnected") { shows("Connect to see issue status", in: view) }
            XCTAssertNil(keys.key(for: "demo"))
            XCTAssertFalse(shows("In Progress", in: view))
            let copy = store.fileURL.deletingLastPathComponent().appendingPathComponent("linear.json")
            XCTAssertEqual(LinearReadings(contentsOf: copy), LinearReadings())
            XCTAssertEqual(try store.load().items.first?.brief.linearURL, "https://linear.app/demo/issue/DEM-12")
            let asked = linear.asked.count
            view.readLinear(at: view.linear.next)
            XCTAssertNil(view.linear.asking)
            XCTAssertEqual(linear.asked.count, asked)
        }
    }

    /// Product opened again over `copy`, another space's or one a restart finds, with Linear out of reach.
    private func reopenedOffline(_ harness: UIFlowHarness, over copy: Data, of store: ProductRegister.Store) throws -> ProductRegisterView {
        linear.refuse(nil)
        linear.goOffline()
        harness.shell.dismissProduct()
        harness.shell.linearFailures = [:]
        try copy.write(to: copyURL(store))
        harness.shell.showProductRegister()
        let view = try XCTUnwrap(harness.shell.productRegister)
        harness.waitUntil("nothing is being asked") { view.linear.asking == nil }
        view.render()
        return view
    }

    private func copyURL(_ store: ProductRegister.Store) -> URL {
        store.fileURL.deletingLastPathComponent().appendingPathComponent("linear.json")
    }

    private func showsTheIssue(_ view: ProductRegisterView) -> Bool { shows("Pair two Macs, privately", in: view) || shows("Todo  ·  Ana", in: view) }

    func testWhatAKeyReadGoesWithThatKey() throws {
        linear.set(.init(id: "a1", key: "DEM-12", title: "Pair two Macs, privately", state: "Todo"))
        let keys = Keys(["demo": "lin_api_made_up"])
        try withProduct(keys) { harness, store, view in
            harness.waitUntil("the issue is read") { showsTheIssue(view) && view.linear.asking == nil }
            let copy = try Data(contentsOf: copyURL(store))
            let sameKey = try reopenedOffline(harness, over: copy, of: store)
            XCTAssertTrue(showsTheIssue(sameKey), "offline, the same key still shows it")

            keys.fail(reads: true)
            sameKey.readLinear(at: sameKey.linear.next)
            XCTAssertFalse(showsTheIssue(sameKey), "in an open sheet too, once no key can be told")
            XCTAssertNotNil(UIFlowHarness.descendant(of: sameKey, as: NSButton.self) { $0.title == "Disconnect…" }, "the key may still be there")
            let noKeychain = try reopenedOffline(harness, over: copy, of: store)
            XCTAssertTrue(shows("The Keychain doesn’t answer", in: noKeychain))
            XCTAssertFalse(showsTheIssue(noKeychain))
            keys.fail()
            noKeychain.readLinear(at: noKeychain.linear.next)
            XCTAssertTrue(showsTheIssue(noKeychain), "a Keychain that doesn't answer forgets nothing")

            keys.save("lin_api_made_up_2", for: "demo")
            let otherKey = try reopenedOffline(harness, over: copy, of: store)
            XCTAssertTrue(shows("Linear can’t be reached.", in: otherKey))
            XCTAssertFalse(showsTheIssue(otherKey), "another key hasn't read it")
            XCTAssertEqual(LinearReadings(contentsOf: copyURL(store)), LinearReadings())

            keys.deleteKey(for: "demo")
            let asked = linear.asked.count
            let noKey = try reopenedOffline(harness, over: copy, of: store)
            XCTAssertTrue(shows("Connect to see issue status", in: noKey))
            XCTAssertFalse(showsTheIssue(noKey))
            XCTAssertEqual(LinearReadings(contentsOf: copyURL(store)), LinearReadings())
            XCTAssertEqual(linear.asked.count, asked)
            XCTAssertEqual(try store.load().items.first?.brief.linearKey, "DEM-12")
            XCTAssertEqual(try store.load().items.first?.issue?.id, "a1", "the link stays")
        }
    }

    func testAKeyLinearRefusesShowsNothingItReadAlsoAfterARestart() throws {
        XCTAssertTrue(ProductRegisterView.LinearFailure(LinearClient.Failure.forbidden, at: Date()).isRefusedKey)
        for isLocked in [false, true] {
            linear.goOffline(false)
            linear.set(.init(id: "a1", key: "DEM-12", title: "Pair two Macs, privately", state: "Todo"))
            let keys = Keys(["demo": "lin_api_made_up"])
            try withProduct(keys) { harness, store, view in
                harness.waitUntil("the issue is read") { showsTheIssue(view) && view.linear.asking == nil }
                let copy = try Data(contentsOf: copyURL(store))
                if isLocked { waitFor { [gate] in await gate.close() } }
                linear.refuse(401)
                view.readLinear(at: view.linear.next)
                if isLocked {
                    let asking = try XCTUnwrap(view.linear.asking)
                    keys.fail(reads: true, renewals: true)
                    waitFor { [gate] in
                        await gate.open()
                        await asking.value
                    }
                    XCTAssertFalse(showsTheIssue(view))
                    keys.fail()
                    view.readLinear(at: view.linear.next)
                }
                harness.waitUntil("the key is refused") { shows("Linear refused the key", in: view) && view.linear.asking == nil }
                XCTAssertFalse(showsTheIssue(view))
                XCTAssertNotNil(UIFlowHarness.descendant(of: view, as: NSButton.self) { $0.title == "Connect…" })
                XCTAssertEqual(LinearReadings(contentsOf: copyURL(store)), LinearReadings())
                XCTAssertFalse(showsTheIssue(try reopenedOffline(harness, over: copy, of: store)), "locked: \(isLocked)")
                XCTAssertEqual(keys.key(for: "demo"), "lin_api_made_up", "it may be tried again")
            }
        }
    }

    func testAClosedTaskIsReadOnceByEachKey() throws {
        linear.set(.init(id: "a1", key: "DEM-12", title: "Pair two Macs, privately", state: "Todo"))
        let keys = Keys(["demo": "lin_api_made_up"])
        try withProduct(keys) { harness, store, view in
            harness.waitUntil("the issue is read") { showsTheIssue(view) && view.linear.asking == nil }
            let id = try XCTUnwrap(view.selected?.id)
            view.show(try store.update { try $0.record(.dropped(why: "Not now"), on: id, at: Date()) }, selecting: id)
            let asked = linear.asked.count
            view.readLinear(at: view.linear.next)
            XCTAssertNil(view.linear.asking)
            keys.save("lin_api_made_up_2", for: "demo")
            for _ in 0..<2 {
                view.readLinear(at: view.linear.next)
                harness.waitUntil("the new key has read it") { showsTheIssue(view) && view.linear.asking == nil }
            }
            XCTAssertEqual(linear.asked.count, asked + 1)
        }
    }

    func testAnIssueTheKeyNoLongerReadsIsForgotten() throws {
        linear.set(.init(id: "a1", key: "DEM-12", title: "Pair two Macs, privately", state: "Todo"))
        try withProduct(Keys(["demo": "lin_api_made_up"])) { harness, store, view in
            harness.waitUntil("the issue is read") { showsTheIssue(view) && view.linear.asking == nil }
            linear.set()
            view.readLinear(at: view.linear.next)
            harness.waitUntil("it is out of reach") { shows("Linear shows no such issue to this key.", in: view) }
            XCTAssertFalse(showsTheIssue(view))
            XCTAssertFalse(showsTheIssue(try reopenedOffline(harness, over: Data(contentsOf: copyURL(store)), of: store)))
        }
    }

    func testARefusalOfAKeyReplacedMeanwhileIsNotTheNewOnes() throws {
        linear.set(.init(id: "a1", key: "DEM-12", title: "Pair two Macs, privately", state: "Todo"))
        let keys = Keys(["demo": "revoked"])
        waitFor { [gate] in await gate.close() }
        try withProduct(keys) { harness, _, view in
            let asking = try XCTUnwrap(view.linear.asking)
            keys.save("lin_api_made_up", for: "demo")
            linear.refuse(401)
            waitFor { [gate] in
                await gate.open()
                await asking.value
            }
            XCTAssertNil(harness.shell.linearFailures["demo"])
            linear.refuse(nil)
            view.readLinear(at: view.linear.next)
            harness.waitUntil("the new key reads") { showsTheIssue(view) }
        }
    }

    func testARefusalIsNotInsistedOn() throws {
        linear.set(.init(id: "a1", key: "DEM-12", title: "Pair two Macs", state: "Todo"))
        linear.refuse(429, ["Retry-After": "5400"])
        try withProduct(Keys(["demo": "lin_api_made_up"])) { harness, _, view in
            harness.waitUntil("Linear rate limit reached") { shows("Linear rate limit reached", in: view) }
            let asked = linear.asked.count
            let shell = harness.shell
            shell.dismissProduct()
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            XCTAssertNil(view.linear.asking)
            XCTAssertTrue(shows("Linear rate limit reached", in: view), "opened again, it still waits")
            XCTAssertNotNil(UIFlowHarness.descendant(of: view, as: NSButton.self) { $0.title == "Disconnect…" })
            view.readLinear(at: Date(timeIntervalSinceNow: 5300))
            XCTAssertNil(view.linear.asking, "it was told 5,400 seconds")

            linear.refuse(401)
            let later = Date(timeIntervalSinceNow: 5500)
            shell.sideEffects.appIsActive = { false }
            view.readLinear(at: later)
            XCTAssertNil(view.linear.asking, "behind another app, it asks nothing")
            shell.sideEffects.appIsActive = { true }
            view.readLinear(at: later)
            harness.waitUntil("the key is refused") { shows("Linear refused the key", in: view) }
            XCTAssertEqual(linear.asked.count, asked + 1)
            try press("Connect…", in: view)
            try answer(harness, "Connect", key: "wrong")
            saysInSheet(harness, "Linear refused the key")
            view.readLinear(at: .distantFuture.addingTimeInterval(-1))
            XCTAssertNil(view.linear.asking, "a refused key waits for another one")
            XCTAssertEqual(linear.asked.count, asked + 2, "only the new one was tried")
            linear.refuse(nil)
            try answer(harness, "Connect", key: "lin_api_made_up_2")
            harness.waitUntil("the new key reads") { shows("Todo  ·  Ana", in: view) }
        }
    }

    func testALinkThatLeadsNowhereOrToAnotherTasksIssueSaysSo() throws {
        linear.set(
            .init(id: "a1", key: "DEM-12", title: "Pair two Macs", state: "Todo"), .init(id: "c3", key: "DEM-15", title: "", state: "", isOffLimits: true)
        )
        try withProduct(Keys(["demo": "lin_api_made_up"]), links: ["DEM-15", "DEM-12", "DEM-13"]) { harness, store, view in
            harness.waitUntil("one is off limits") { shows("Linear answered: Not yours", in: view) }
            view.select(view.register.items[1].id)
            XCTAssertTrue(shows("Todo  ·  Ana", in: view), "the others are read")
            let other = try XCTUnwrap(view.register.items.last)
            view.select(other.id)
            XCTAssertTrue(shows("Linear shows no such issue to this key.", in: view))
            let asked = linear.asked.count
            view.readLinear(at: view.linear.next)
            harness.waitUntil("the minute after") { view.linear.asking == nil }
            XCTAssertEqual(linear.asked.count, asked + 1, "only the issue it knows")
            linear.set(.init(id: "a1", key: "DEM-12", title: "Pair two Macs", state: "Todo"), .init(id: "a1", key: "DEM-14", title: "Pair", state: "Todo"))
            let saved = try store.update {
                try $0.edit(other.id, brief: .init(title: "Other", linearURL: "https://linear.app/demo/issue/DEM-14"), at: Date())
            }
            view.show(saved, selecting: other.id)
            harness.waitUntil("the same issue under an old key") { shows("DEM-14 already belongs to P-2 · Task of DEM-12.", in: view) }
            XCTAssertNil(try store.load().items.last?.issue)
        }
    }

    func testAnAnswerToAnOldLinkOrAForgottenKeyIsDropped() throws {
        linear.set(.init(id: "a1", key: "DEM-12", title: "Pair two Macs", state: "Todo"), .init(id: "b2", key: "DEM-14", title: "Route", state: "Todo"))
        let replacement = Gate()
        waitFor { [gate] in
            await gate.close()
            await replacement.close()
        }
        try withProduct(Keys(["demo": "lin_api_made_up"])) { harness, store, view in
            defer {
                waitFor { [gate] in
                    await gate.open()
                    await replacement.open()
                }
            }
            harness.waitUntil("the original request reaches Linear") { !linear.singleReads.isEmpty }
            XCTAssertEqual(linear.singleReads, ["DEM-12"])
            let first = try XCTUnwrap(view.linear.asking)
            let id = try XCTUnwrap(view.selected?.id)
            let saved = try store.update {
                try $0.edit(id, brief: .init(title: "Route", linearURL: "https://linear.app/demo/issue/DEM-14"), at: Date())
            }
            harness.shell.linearTransport = transport(through: replacement)
            view.show(saved, selecting: id)
            waitFor { [gate] in
                await gate.open()
                await first.value
            }
            harness.shell.updateSidebar()
            harness.waitUntil("the new request reaches Linear") { linear.singleReads.count >= 2 }
            XCTAssertEqual(linear.singleReads, ["DEM-12", "DEM-14"])
            XCTAssertEqual(linear.asked.count, 1)
            XCTAssertNil(view.selected?.issue, "DEM-12 no longer belongs to this task")
            XCTAssertEqual(view.register, saved)
            XCTAssertEqual(try store.load(), saved)
            XCTAssertEqual(view.linear.readings, LinearReadings())
            XCTAssertEqual(LinearReadings(contentsOf: view.linearCopy), LinearReadings())

            let current = try XCTUnwrap(view.linear.asking)
            waitFor {
                await replacement.open()
                await current.value
            }
            XCTAssertNil(view.linear.asking)
            XCTAssertEqual(view.selected?.issue?.id, "b2")
            XCTAssertEqual(try store.load().item(id)?.issue?.id, "b2")
            XCTAssertEqual(view.linear.readings.issues.map(\.key), ["b2"])
            XCTAssertEqual(LinearReadings(contentsOf: view.linearCopy), view.linear.readings)

            harness.shell.linearTransport = transport(through: gate)
            waitFor { [gate] in await gate.close() }
            view.readLinear(at: view.linear.next)
            let second = try XCTUnwrap(view.linear.asking)
            try press("Disconnect…", in: view)
            try answer(harness, "Disconnect")
            waitFor { [gate] in
                await gate.open()
                await second.value
            }
            XCTAssertEqual(view.linear.readings, LinearReadings())
            XCTAssertEqual(LinearReadings(contentsOf: view.linearCopy), LinearReadings())
            XCTAssertTrue(shows("Connect to see issue status", in: view))
        }
    }

    func testACheckBeingWrittenIsNotHeldUpByWhatLinearSays() throws {
        linear.set(.init(id: "a1", key: "DEM-12", title: "Pair two Macs", state: "Todo"))
        waitFor { [gate] in await gate.close() }
        try withProduct(Keys(["demo": "lin_api_made_up"])) { harness, _, view in
            view.verify(try XCTUnwrap(view.selected))
            harness.waitUntil("the sheet opens") { harness.window.attachedSheet != nil }
            let asking = try XCTUnwrap(view.linear.asking)
            waitFor { [gate] in
                await gate.open()
                await asking.value
            }
            XCTAssertEqual(view.selected?.issue?.id, "a1")
            let root = try XCTUnwrap(harness.window.attachedSheet?.contentView)
            try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSPopUpButton.self)).selectItem(withTitle: "Passed")
            try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSTextView.self) { $0.isEditable }).string = "On two Macs"
            try answer(harness, "Record")
            XCTAssertEqual(view.selected?.check?.passed, true)
        }
    }

    /// Product on the issue DEM-12, “Todo”, with its stage sent to Linear.
    func withStatusSent(
        _ keys: Keys = Keys(["demo": "lin_api_made_up"]), links: [String] = ["DEM-12"],
        _ body: (UIFlowHarness, ProductRegister.Store, ProductRegisterView) throws -> Void
    ) throws {
        linear.set(
            .init(id: "a1", key: "DEM-12", title: "Pair two Macs", state: "Todo"), .init(id: "b2", key: "DEM-13", title: "Route", state: "Todo")
        )
        try withProduct(keys, links: links) { harness, store, view in
            harness.waitUntil("the issue is read") { shows("Todo  ·  Ana", in: view) }
            keys.ask(atRead: 1)
            try press("Send its stage…", in: view)
            keys.answer()
            saysInSheet(harness, "can still be overwritten")
            try answer(harness, "Turn on")
            harness.waitUntil("it says what it sends") {
                shows("Nirux sends  In progress → In Progress  ·  To test → In Review  ·  Delivered → Done", in: view) && view.linear.asking == nil
            }
            XCTAssertEqual(linear.sent, [], "turning it on sends nothing")
            XCTAssertFalse(keys.hasFrozenNirux)
            try body(harness, store, view)
        }
    }

    private func change(_ view: ProductRegisterView, _ store: ProductRegister.Store, _ change: (inout ProductRegister, UUID) throws -> Void) throws {
        let id = try XCTUnwrap(view.selected?.id)
        view.show(try store.update { try change(&$0, id) }, selecting: id)
    }

    func link(_ view: ProductRegisterView, _ store: ProductRegister.Store) throws {
        try change(view, store) { try $0.record(.session(id: "mac", title: "Mac"), on: $1, at: Date()) }
    }

    func readAgain(_ harness: UIFlowHarness, _ view: ProductRegisterView) {
        harness.waitUntil("it is done") { view.linear.asking == nil }
        view.readLinear(at: max(Date(), view.linear.next))
        harness.waitUntil("it is read again") { view.linear.asking == nil }
    }

    func testEachStageIsSentOnceUpToTheDeliveryAndStopsWhenAsked() throws {
        try withStatusSent { harness, store, view in
            try link(view, store)
            harness.waitUntil("Build is sent at once") { shows("In Progress  ·  Ana", in: view) }
            readAgain(harness, view)
            XCTAssertEqual(linear.sent, ["In Progress"])

            try change(view, store) { register, id in
                try register.record(.checked(criterion: "Both reply", passed: true, seen: .init(note: "On two Macs")), on: id, at: Date())
                try register.record(.delivered(version: "1.2"), on: id, at: Date())
            }
            harness.waitUntil("the delivery is sent, though the task is closed") { linear.sent == ["In Progress", "Done"] && view.linear.asking == nil }
            let asked = linear.asked.count
            view.readLinear(at: view.linear.next)
            XCTAssertNil(view.linear.asking, "a closed task has nothing more to say")
            XCTAssertEqual(linear.asked.count, asked)

            try press("Stop sending", in: view)
            try change(view, store) { try $0.record(.reopened(why: "One Mac lost it"), on: $1, at: Date()) }
            readAgain(harness, view)
            XCTAssertEqual(linear.sent.count, 2)
            XCTAssertFalse(shows("Nirux sends", in: view))
            XCTAssertEqual(LinearSync(contentsOf: view.linearSyncFile), LinearSync())
        }
    }

    func testAStatusChangedInLinearWaitsForTheUser() throws {
        try withStatusSent { harness, store, view in
            linear.move("a1", to: "Canceled")
            try link(view, store)
            harness.waitUntil("it asks") { shows("Linear says Canceled. This stage says In Progress.", in: view) }
            XCTAssertEqual(linear.sent, [])
            view.selection.id = nil
            view.setFrameSize(NSSize(width: view.frame.width, height: 420))
            view.layoutSubtreeIfNeeded()
            try press("Linear differs  ·  1", in: view)
            XCTAssertNotNil(view.selected, "found from the list")
            let keep = try XCTUnwrap(UIFlowHarness.descendant(of: view, as: NSButton.self) { $0.title == "Keep Canceled" })
            XCTAssertTrue(view.inspector.documentVisibleRect.contains(keep.frame), "in sight")

            linear.move("a1", to: "Todo")
            try press("Send In Progress", in: view)
            harness.waitUntil("it changed again since: it asks again") { shows("Linear says Todo. This stage says In Progress.", in: view) }
            XCTAssertEqual(linear.sent, [])
            try press("Keep Todo", in: view)
            readAgain(harness, view)
            XCTAssertEqual(linear.sent, [])
            XCTAssertFalse(shows("Linear says", in: view))

            linear.move("a1", to: "Canceled")
            try change(view, store) { register, id in
                try register.record(.checked(criterion: "Both reply", passed: true, seen: .init(note: "On two Macs")), on: id, at: Date())
            }
            harness.waitUntil("it asks") { shows("Linear says Canceled. This stage says In Review.", in: view) }
            try press("Send In Review", in: view)
            harness.waitUntil("the user’s word goes") { shows("In Review  ·  Ana", in: view) }
            XCTAssertEqual(linear.sent, ["In Review"])
            XCTAssertNil(UIFlowHarness.descendant(of: view, as: NSButton.self) { $0.title.hasPrefix("Linear differs") })
        }
    }

    func testTheListFollowsWhatDiffersInAnotherTask() throws {
        try withStatusSent(links: ["DEM-12", "DEM-13"]) { harness, store, view in
            @MainActor func differs() -> Bool { UIFlowHarness.descendant(of: view, as: NSButton.self) { $0.title == "Linear differs  ·  1" } != nil }
            let first = try XCTUnwrap(view.selected?.id)
            let saved = try store.update { try $0.record(.session(id: "mac", title: "Mac"), on: first, at: Date()) }
            linear.move("a1", to: "Canceled")
            view.show(saved, selecting: try XCTUnwrap(saved.items.last?.id))
            harness.waitUntil("the list says so") { differs() }
            linear.refuse(401)
            readAgain(harness, view)
            XCTAssertFalse(differs(), "nothing to settle it with")
            linear.refuse(nil)
            try press("Connect…", in: view)
            try answer(harness, "Connect", key: "lin_api_made_up_2")
            harness.waitUntil("with another key, it says so again") { differs() }
            linear.move("a1", to: "In Progress")
            readAgain(harness, view)
            XCTAssertFalse(differs(), "settled in Linear")
            XCTAssertEqual(linear.sent, [])
        }
    }

    func testOfflineItWaitsAndALostAnswerIsNotSentTwice() throws {
        try withStatusSent { harness, store, view in
            linear.goOffline()
            try link(view, store)
            harness.waitUntil("offline is said") { shows("Linear can’t be reached.", in: view) }
            harness.shell.dismissProduct()
            linear.goOffline(false)
            linear.write(.unanswered)
            harness.shell.showProductRegister()
            let view = try XCTUnwrap(harness.shell.productRegister)
            harness.waitUntil("sent once back, without an answer") { linear.sent == ["In Progress"] && view.linear.asking == nil }
            linear.write(.allowed)
            readAgain(harness, view)
            XCTAssertTrue(shows("In Progress  ·  Ana", in: view))
            XCTAssertEqual(linear.sent, ["In Progress"])

            try change(view, store) { register, id in
                try register.record(.checked(criterion: "Both reply", passed: true, seen: .init(note: "On two Macs")), on: id, at: Date())
            }
            harness.waitUntil("Proof is sent") { linear.sent.last == "In Review" && view.linear.asking == nil }
            linear.goOffline()
            harness.shell.dismissProduct()
            harness.shell.showProductRegister()
            let reopened = try XCTUnwrap(harness.shell.productRegister)
            harness.waitUntil("offline again") { shows("Linear can’t be reached.", in: reopened) }
            XCTAssertTrue(shows("In Review  ·  Ana  ·  read ", in: reopened))
            try change(reopened, store) { try $0.record(.delivered(version: "1.2"), on: $1, at: Date()) }
            XCTAssertEqual(reopened.linearConflicts, [], "what it sent itself is no one else’s change")
            harness.waitUntil("still offline") { reopened.linear.asking == nil }
            linear.goOffline(false)
            linear.write(.unanswered)
            readAgain(harness, reopened)
            XCTAssertEqual(linear.sent.last, "Done")
            linear.write(.allowed)
            try change(reopened, store) { try $0.record(.reopened(why: "One Mac lost it"), on: $1, at: Date()) }
            harness.waitUntil("the stage after the lost answer goes too") { linear.sent.last == "In Progress" && reopened.linear.asking == nil }
            XCTAssertEqual(linear.sent.count, 4)
        }
    }

    /// Two tasks reach Build, and `change` happens while the status of the first is on its way.
    private func whileOneIsSent(_ change: (ProductRegister.Store, ProductRegisterView) throws -> Void, then check: (ProductRegisterView) -> Void) throws {
        try withStatusSent(links: ["DEM-12", "DEM-13"]) { harness, store, view in
            waitFor { [gate] in await gate.holdWrites() }
            try buildBoth(view, store)
            harness.waitUntil("the first one leaves") { linear.writesAsked == 1 }
            let sending = try XCTUnwrap(view.linear.asking)
            try change(store, view)
            waitFor { [gate] in
                await gate.open()
                await sending.value
            }
            readAgain(harness, view)
            XCTAssertEqual(linear.writesAsked, 1)
            XCTAssertEqual(linear.sent, ["In Progress"], "the one that had left")
            check(view)
        }
    }

    private func buildBoth(_ view: ProductRegisterView, _ store: ProductRegister.Store) throws {
        let ids = view.register.items.map(\.id)
        let saved = try store.update { register in
            for id in ids { try register.record(.session(id: "mac", title: "Mac"), on: id, at: Date()) }
        }
        view.show(saved, selecting: ids[0])
    }

    func testTwoStagesReachedTogetherAreBothSentAtOnce() throws {
        try withStatusSent(links: ["DEM-12", "DEM-13"]) { harness, store, view in
            try buildBoth(view, store)
            harness.waitUntil("both are sent") { linear.sent == ["In Progress", "In Progress"] && view.linear.asking == nil }
            XCTAssertEqual(view.linearConflicts, [])
        }
    }

    func testStoppedWhileItSendsItSendsNoMore() throws {
        try whileOneIsSent { _, view in
            try press("Stop sending", in: view)
        } then: { view in
            XCTAssertEqual(LinearSync(contentsOf: view.linearSyncFile), LinearSync())
        }
    }

    func testEachStatusIsSentOverWhatLinearSaysJustBefore() throws {
        try whileOneIsSent { _, _ in
            linear.move("b2", to: "Canceled")
        } then: { view in
            XCTAssertEqual(view.linearConflicts.count, 1)
        }
    }

    func testATaskUnlinkedMeanwhileSendsNothing() throws {
        try whileOneIsSent { store, view in
            let ids = view.register.items.map(\.id)
            let unlinked = try store.update { register in
                for id in ids { try register.edit(id, brief: .init(title: "Here alone", criteria: ["Both reply"]), at: Date()) }
            }
            view.show(unlinked, selecting: ids[0])
        } then: { view in
            XCTAssertEqual(view.linearConflicts, [])
        }
    }

    func testAStatusThatNeverLeftIsNotTakenForOneNiruxSent() throws {
        try withStatusSent(links: ["DEM-12", "DEM-13"]) { harness, store, view in
            linear.write(.unanswered)
            try buildBoth(view, store)
            harness.waitUntil("the answer to the first is lost") { linear.writesAsked == 1 && view.linear.asking == nil }
            linear.write(.allowed)
            linear.move("b2", to: "In Progress")
            let ids = view.register.items.map(\.id)
            let checked = try store.update { register in
                for id in ids {
                    try register.record(.checked(criterion: "Both reply", passed: true, seen: .init(note: "On two Macs")), on: id, at: Date())
                }
            }
            view.show(checked, selecting: ids[0])
            readAgain(harness, view)
            XCTAssertEqual(linear.sent, ["In Progress", "In Review"])
            XCTAssertEqual(view.linearConflicts, [ids[1]], "a person moved the second one")
        }
    }

    func reachProof(_ view: ProductRegisterView, _ store: ProductRegister.Store) throws {
        try change(view, store) { register, id in
            try register.record(.checked(criterion: "Both reply", passed: true, seen: .init(note: "On two Macs")), on: id, at: Date())
        }
    }

    private func holdSendingKey(
        _ keys: Keys, _ harness: UIFlowHarness,
        start: () throws -> Void, meanwhile: () throws -> Void
    ) throws {
        keys.ask(atRead: 2)
        defer { keys.answer() }
        try start()
        harness.waitUntil("the Keychain asks") { keys.isAsking }
        try meanwhile()
    }

    private func whileTheKeychainAsks(_ change: (Keys, ProductRegister.Store, ProductRegisterView) throws -> Void, thenSends sent: [String]) throws {
        let keys = Keys(["demo": "lin_api_made_up"])
        try withStatusSent(keys) { harness, store, view in
            try holdSendingKey(keys, harness) {
                try link(view, store)
            } meanwhile: { try change(keys, store, view) }
            harness.waitUntil("the old send finished") { view.linear.asking == nil }
            XCTAssertEqual(linear.writesAsked, 0)
            XCTAssertEqual(linear.singleReads, ["DEM-12"])
            readAgain(harness, view)
            XCTAssertEqual(linear.sent, sent)
        }
    }

    func testAStatusChangedWhileTheKeychainAsksIsAConflict() throws {
        let keys = Keys(["demo": "lin_api_made_up"])
        try withStatusSent(keys, links: ["DEM-12", "DEM-13"]) { harness, store, view in
            XCTAssertEqual(linear.singleReads, ["DEM-12", "DEM-13"])
            try holdSendingKey(keys, harness) {
                try link(view, store)
            } meanwhile: { linear.move("a1", to: "Canceled") }
            harness.waitUntil("the last read finished") { view.linear.asking == nil }
            XCTAssertEqual(linear.writesAsked, 0)
            XCTAssertEqual(linear.singleReads, ["DEM-12", "DEM-13", "a1"])
            XCTAssertTrue(shows("Linear says Canceled. This stage says In Progress.", in: view))
            XCTAssertEqual(view.linearConflicts, [try XCTUnwrap(view.selected?.id)])

            try holdSendingKey(keys, harness) {
                try press("Send In Progress", in: view)
            } meanwhile: { linear.move("a1", to: "Todo") }
            harness.waitUntil("the override was checked") { view.linear.asking == nil }
            XCTAssertEqual(linear.writesAsked, 0, "the user agreed to replace Canceled alone")
            XCTAssertTrue(shows("Linear says Todo. This stage says In Progress.", in: view))
            XCTAssertEqual(LinearReadings(contentsOf: view.linearCopy).issues["a1"]?.issue.state.name, "Todo")
            try press("Keep Todo", in: view)
            readAgain(harness, view)
            XCTAssertEqual(linear.writesAsked, 0)
            XCTAssertEqual(view.linearConflicts, [])
        }
    }

    func testAlreadyAtTheTargetWhileTheKeychainAsksAgreesWithoutWriting() throws {
        let keys = Keys(["demo": "lin_api_made_up"])
        try withStatusSent(keys) { harness, store, view in
            try holdSendingKey(keys, harness) {
                try link(view, store)
            } meanwhile: { linear.move("a1", to: "In Progress") }
            harness.waitUntil("the last read finished") { view.linear.asking == nil }
            XCTAssertEqual(linear.writesAsked, 0)
            XCTAssertTrue(shows("In Progress  ·  Ana", in: view))
            XCTAssertEqual(view.linearStep(try XCTUnwrap(view.selected)), .none)
            linear.move("a1", to: "Canceled")
            readAgain(harness, view)
            XCTAssertEqual(view.linearConflicts, [], "the stage was already agreed")
        }
    }

    func testTheLastReadHonorsRetryAfterWithoutAttemptingAWrite() throws {
        let keys = Keys(["demo": "lin_api_made_up"])
        try withStatusSent(keys) { harness, store, view in
            try holdSendingKey(keys, harness) {
                try link(view, store)
            } meanwhile: { linear.refuse(429, ["Retry-After": "5400"]) }
            harness.waitUntil("the read was refused") { view.linear.asking == nil }
            XCTAssertEqual(linear.writesAsked, 0)
            XCTAssertTrue(shows("Linear rate limit reached", in: view))
            linear.refuse(nil)
            let asked = linear.asked.count
            view.readLinear(at: Date(timeIntervalSinceNow: 5300))
            XCTAssertNil(view.linear.asking)
            XCTAssertEqual(linear.asked.count, asked)
            view.readLinear(at: Date(timeIntervalSinceNow: 5500))
            harness.waitUntil("it can read again") { view.linear.asking == nil }
            XCTAssertEqual(linear.sent, ["In Progress"])
        }
    }

    func testTheLastReadCannotSendForAMissingArchivedOrMovedIssue() throws {
        let keys = Keys(["demo": "lin_api_made_up"])
        try withStatusSent(keys) { harness, store, view in
            let issue = LinearStandIn.Issue(id: "a1", key: "DEM-12", title: "Pair two Macs", state: "Todo")
            var otherTeam = issue, elsewhere = issue, archived = issue, trashed = issue, hidden = issue
            otherTeam.team = "t2"
            elsewhere.workspace = "elsewhere"
            archived.archived = true
            trashed.trashed = true
            hidden.isOffLimits = true
            for answer in [archived, trashed, hidden, nil, elsewhere, otherTeam] {
                linear.set(issue)
                let asked = linear.asked.count
                try holdSendingKey(keys, harness) {
                    if view.selected?.stage == .brief { try link(view, store) } else { view.readLinear(at: view.linear.next) }
                } meanwhile: {
                    if let answer { linear.set(answer) } else { linear.set() }
                }
                harness.waitUntil("the last read finished") { view.linear.asking == nil }
                XCTAssertEqual(linear.writesAsked, 0)
                XCTAssertEqual(linear.asked.count, asked + 2, "one batch, one check, no loop")
                if answer == nil { XCTAssertNil(view.linear.readings.issues["a1"]) }
            }
        }
    }

    private func duringLastRead(
        _ change: (Keys, ProductRegister.Store, ProductRegisterView) throws -> Void,
        then check: (ProductRegisterView) -> Void = { _ in }
    ) throws {
        let keys = Keys(["demo": "lin_api_made_up"])
        try withStatusSent(keys) { harness, store, view in
            let before = linear.singleReads.count
            try holdSendingKey(keys, harness) {
                try link(view, store)
            } meanwhile: { waitFor { [gate] in await gate.close() } }
            harness.waitUntil("the issue is being checked by id") { linear.singleReads.count > before }
            let sending = try XCTUnwrap(view.linear.asking)
            defer {
                waitFor { [gate] in
                    await gate.open()
                    await sending.value
                }
                XCTAssertEqual(linear.writesAsked, 0)
                check(view)
            }
            try change(keys, store, view)
        }
    }

    func testTheLastReadMustStillHaveAccessAndConsent() throws {
        try duringLastRead { keys, _, _ in keys.save("lin_api_made_up_2", for: "demo") }
        try duringLastRead { keys, _, _ in keys.fail(reads: true) }
        try duringLastRead { _, _, view in view.shell?.dismissProduct() }
        try duringLastRead { _, _, view in try press("Stop sending", in: view) }
        try duringLastRead { _, _, view in
            view.shell?.linearFailures["demo"] = .init(LinearClient.Failure.rateLimited(retryAfter: 5400), at: Date())
        }
    }

    func testTheLastReadMustStillHaveTheSameStageAndLink() throws {
        try duringLastRead { _, store, view in
            try reachProof(view, store)
        }
        try duringLastRead { _, store, view in
            let brief = try XCTUnwrap(view.selected?.brief)
            let issue = try XCTUnwrap(view.linear.readings.issues["a1"]?.issue)
            let link = try XCTUnwrap(brief.linear)
            try change(view, store) { register, id in
                try register.edit(id, brief: .init(title: "Here alone", criteria: ["Both reply"]), at: Date())
                try register.edit(id, brief: brief, at: Date())
                try register.identify(id, as: issue, through: link, at: Date())
            }
        }
    }

    func testRetryAfterAppliesToTheWorkspaceEvenWhenTheStageChanged() throws {
        try duringLastRead { _, store, view in
            try reachProof(view, store)
            linear.refuse(429, ["Retry-After": "5400"])
        } then: { view in
            linear.refuse(nil)
            view.readLinear(at: Date(timeIntervalSinceNow: 5300))
            XCTAssertNil(view.linear.asking)
            XCTAssertTrue(shows("Linear rate limit reached", in: view))
        }
    }

    func testReturningToThePreviousStatusDuringTheLastReadAfterALostReplyIsAConflict() throws {
        let keys = Keys(["demo": "lin_api_made_up"])
        try withStatusSent(keys) { harness, store, view in
            linear.write(.unanswered)
            try link(view, store)
            harness.waitUntil("the answer was lost") { linear.sent == ["In Progress"] && view.linear.asking == nil }
            linear.write(.allowed)
            try holdSendingKey(keys, harness) {
                try reachProof(view, store)
            } meanwhile: { linear.move("a1", to: "Todo") }
            harness.waitUntil("the second status was checked") { view.linear.asking == nil }
            XCTAssertTrue(shows("Linear says Todo. This stage says In Review.", in: view))
            readAgain(harness, view)
            XCTAssertEqual(linear.writesAsked, 1)
        }
    }

    func testAKeyReplacedJustBeforeItSendsReadsFirst() throws {
        try whileTheKeychainAsks({ keys, _, _ in keys.save("lin_api_made_up_2", for: "demo") }, thenSends: ["In Progress"])
    }

    func testATaskUnlinkedJustBeforeItSendsSendsNothing() throws {
        try whileTheKeychainAsks({ _, store, view in
            try change(view, store) { try $0.edit($1, brief: .init(title: "Here alone", criteria: ["Both reply"]), at: Date()) }
        }, thenSends: [])
    }

    func testProductClosedMeanwhileNeitherSendsNorUndoesWhatWasStoppedSince() throws {
        try whileTheKeychainAsks({ _, _, view in view.shell?.dismissProduct() }, thenSends: [])
        try withStatusSent { harness, store, view in
            waitFor { [gate] in await gate.holdWrites() }
            try link(view, store)
            harness.waitUntil("it leaves") { linear.writesAsked == 1 }
            let sending = try XCTUnwrap(view.linear.asking)
            linear.goOffline()
            harness.shell.dismissProduct()
            harness.shell.showProductRegister()
            let reopened = try XCTUnwrap(harness.shell.productRegister)
            harness.waitUntil("it is open again") { shows("Linear can’t be reached.", in: reopened) && reopened.linear.asking == nil }
            try press("Stop sending", in: reopened)
            harness.waitUntil("nothing is being read") { reopened.linear.asking == nil }
            linear.goOffline(false)
            waitFor { [gate] in
                await gate.open()
                await sending.value
            }
            XCTAssertEqual(linear.sent, ["In Progress"], "the one that had left")
            XCTAssertEqual(LinearSync(contentsOf: reopened.linearSyncFile), LinearSync())
        }
    }

    func testReopeningProductWhileAWriteIsInFlightDoesNotSendItTwice() throws {
        try withStatusSent { harness, store, view in
            waitFor { [gate] in await gate.holdWrites() }
            try link(view, store)
            harness.waitUntil("the first write left") { linear.writesAsked == 1 }
            let sending = try XCTUnwrap(view.linear.asking)
            harness.shell.dismissProduct()
            harness.shell.showProductRegister()
            let reopened = try XCTUnwrap(harness.shell.productRegister)
            harness.waitUntil("the new view checked the issue") { reopened.linear.asking == nil || linear.writesAsked > 1 }
            waitFor { [gate] in
                await gate.open()
                await sending.value
            }
            readAgain(harness, reopened)
            XCTAssertEqual(linear.writesAsked, 1)
            XCTAssertTrue(shows("In Progress  ·  Ana", in: reopened))
        }
    }

    func testAKeyThatOnlyReadsSaysSoAndKeepsReading() throws {
        try withStatusSent { harness, store, view in
            linear.write(.refused)
            try link(view, store)
            harness.waitUntil("it says why") { shows("This key can’t change the issue", in: view) }
            readAgain(harness, view)
            XCTAssertEqual(linear.writesAsked, 1, "not insisted on")
            XCTAssertNotNil(UIFlowHarness.descendant(of: view, as: NSButton.self) { $0.title == "Disconnect…" }, "it still reads")
            linear.move("a1", to: "In Progress")
            readAgain(harness, view)
            XCTAssertTrue(shows("In Progress  ·  Ana", in: view))
            XCTAssertFalse(shows("This key can’t change the issue", in: view), "someone did it there")
            try reachProof(view, store)
            harness.waitUntil("the next stage is tried") { shows("This key can’t change the issue", in: view) }
            XCTAssertEqual(linear.writesAsked, 2)

            let side = try XCTUnwrap(ProductRegister.Store(spaceID: "side")).linearSyncFile
            harness.shell.profiles.append(WorkspaceProfile(id: "side", name: "Side", colorHex: "#E0AF68"))
            try view.linear.sync.write(to: side)
            try press("Disconnect…", in: view)
            try answer(harness, "Disconnect")
            harness.waitUntil("it is disconnected") { shows("Connect to see issue status", in: view) }
            for file in [view.linearSyncFile, side] {
                XCTAssertEqual(LinearSync(contentsOf: file), LinearSync(), "connected again, no space sends anything by itself")
            }
        }
    }

    func testALateRefusalDoesNotAuthorizeOverwritingAHumanChange() throws {
        try withStatusSent { harness, store, view in
            waitFor { [gate] in await gate.holdWrites() }
            linear.write(.refused)
            try link(view, store)
            harness.waitUntil("the write left") { linear.writesAsked == 1 }
            try reachProof(view, store)
            linear.move("a1", to: "In Progress")
            waitFor { [gate] in await gate.open() }
            readAgain(harness, view)
            XCTAssertTrue(shows("Linear says In Progress. This stage says In Review.", in: view))
            XCTAssertEqual(linear.writesAsked, 1)
        }
    }

    func testAStatusLinearRefusedIsNotTakenForOneNiruxSent() throws {
        try withStatusSent { harness, store, view in
            linear.write(.refused)
            try link(view, store)
            harness.waitUntil("it is refused") { shows("This key can’t change the issue", in: view) && view.linear.asking == nil }
            linear.move("a1", to: "In Progress")
            try reachProof(view, store)
            harness.waitUntil("a person moved it") { shows("Linear says In Progress. This stage says In Review.", in: view) }
            XCTAssertEqual(linear.writesAsked, 1)
        }
    }

    func testSettlingOneTaskInsistsOnNoStatusLinearRefusedForAnother() throws {
        try withStatusSent(links: ["DEM-12", "DEM-13"]) { harness, store, view in
            linear.write(.refused)
            linear.move("b2", to: "Canceled")
            try buildBoth(view, store)
            let other = view.register.items.map(\.id)[1]
            harness.waitUntil("one is refused, the other differs") { view.linearConflicts == [other] && view.linear.refusals.count == 1 }
            view.select(other)
            try press("Keep Canceled", in: view)
            readAgain(harness, view)
            XCTAssertEqual(view.linearConflicts, [])
            XCTAssertEqual(linear.writesAsked, 1)
            view.select(view.register.items[0].id)
            XCTAssertTrue(shows("This key can’t change the issue", in: view))
            try press("Stop sending", in: view)
            XCTAssertFalse(shows("This key can’t change the issue", in: view))
        }
    }

    private enum Moment { case atRest, whileItIsRead, whileItsStatusIsSent, beforeThatIsAnswered }

    private func linkAgain(_ moment: Moment) throws {
        try withStatusSent { harness, store, view in
            let isHeld = moment == .whileItsStatusIsSent || moment == .beforeThatIsAnswered
            if isHeld { waitFor { [gate] in await gate.holdWrites() } }
            let brief = try XCTUnwrap(view.selected?.brief)
            try link(view, store)
            harness.waitUntil("it leaves") { linear.writesAsked == 1 && (view.linear.asking == nil) != isHeld }
            if moment == .whileItIsRead {
                waitFor { [gate] in await gate.close() }
                view.readLinear(at: view.linear.next)
                XCTAssertNotNil(view.linear.asking)
            }
            try change(view, store) { try $0.edit($1, brief: .init(title: "Here alone", criteria: ["Both reply"]), at: Date()) }
            if moment == .atRest || moment == .whileItsStatusIsSent {
                waitFor { [gate] in await gate.open() }
                readAgain(harness, view)
            }
            try change(view, store) { register, id in
                try register.edit(id, brief: brief, at: Date())
                try register.record(.checked(criterion: "Both reply", passed: true, seen: .init(note: "On two Macs")), on: id, at: Date())
            }
            waitFor { [gate] in await gate.open() }
            readAgain(harness, view)
            XCTAssertTrue(shows("In Progress  ·  Ana", in: view))
            readAgain(harness, view)
            XCTAssertEqual(linear.sent, ["In Progress"])
            XCTAssertEqual(view.linearConflicts, [])
        }
    }

    func testAnIssueLinkedAgainStartsAgain() throws { try linkAgain(.atRest) }
    func testAnIssueLinkedAgainWhileItIsReadStartsAgain() throws { try linkAgain(.whileItIsRead) }
    func testAnIssueUnlinkedWhileItsStatusIsSentStartsAgain() throws { try linkAgain(.whileItsStatusIsSent) }
    func testAnIssueLinkedAgainBeforeItsStatusIsAnsweredStartsAgain() throws { try linkAgain(.beforeThatIsAnswered) }

    func testEachWorkspaceKeepsItsOwnKeyInTheKeychain() throws {
        let service = "com.xikimay.nirux.tests.linear-\(UUID().uuidString)"
        let keychain = LinearKeychain(service: service)
        addTeardownBlock { for workspace in ["demo", "other"] { try? keychain.deleteKey(for: workspace) } }
        XCTAssertNil(try keychain.key(for: "demo"))
        try keychain.renewAccess(for: "demo")
        XCTAssertNil(try keychain.access(for: "demo"))
        try keychain.save("one", for: "demo")
        try keychain.save("two", for: "other")
        var accesses = [try XCTUnwrap(keychain.access(for: "demo")), try XCTUnwrap(keychain.access(for: "other"))]
        XCTAssertEqual(try keychain.access(for: "demo"), accesses[0])
        try keychain.save("three", for: "demo")
        accesses.append(try XCTUnwrap(keychain.access(for: "demo")))
        try keychain.renewAccess(for: "demo")
        accesses.append(try XCTUnwrap(keychain.access(for: "demo")))
        XCTAssertEqual(Set(accesses).count, 4, "another key, or a refused one, shows nothing read before")
        XCTAssertEqual([try keychain.key(for: "demo"), try keychain.key(for: "other")], ["three", "two"])
        try keychain.deleteKey(for: "demo")
        XCTAssertNil(try keychain.access(for: "demo"))
        XCTAssertEqual(try keychain.access(for: "other"), accesses[1])
    }
}
