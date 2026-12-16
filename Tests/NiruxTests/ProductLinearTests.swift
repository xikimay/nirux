import AppKit
import XCTest
@testable import Nirux

/// The Linear section of a Product task against a stand-in for Linear: a made-up workspace, no network, no Keychain
/// item of the app (docs/design/product.md).
@MainActor
final class ProductLinearTests: XCTestCase {
    private final class Keys: LinearKeyStore, @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [String: (key: String, access: String)]
        private var trouble: (reads: Bool, renewals: Bool) = (false, false)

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
        func key(for workspace: String) -> String? { lock.withLock { kept[workspace]?.key } }
        func save(_ key: String, for workspace: String) { lock.withLock { kept[workspace] = (key, UUID().uuidString) } }
        func deleteKey(for workspace: String) { lock.withLock { kept[workspace] = nil } }
    }

    /// One workspace, "demo", that a key opens.
    private final class LinearStandIn: @unchecked Sendable {
        struct Issue {
            var id, key, title, state: String
            var isOffLimits = false
        }

        private let lock = NSLock()
        private var issues: [Issue] = []
        private var refusal: (status: Int, headers: [String: String])?
        private var isOffline = false
        private var queries: [String] = []

        /// What was asked, oldest first.
        var asked: [String] { lock.withLock { queries } }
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
                } else if let wanted = variables?["id"] as? String {
                    guard let issue = issues.first(where: { $0.key == wanted }) else {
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
                "id": issue.id, "identifier": issue.key, "url": "https://linear.app/demo/issue/\(issue.key)/pair", "title": issue.title,
                "state": ["name": issue.state], "assignee": ["displayName": "Ana"]
            ]
        }
    }

    /// Holds the answers of Linear while it is closed.
    private actor Gate {
        private var isOpen = true
        private var held: [CheckedContinuation<Void, Never>] = []

        func close() { isOpen = false }
        func open() {
            isOpen = true
            held.forEach { $0.resume() }
            held = []
        }
        func pass() async { if !isOpen { await withCheckedContinuation { held.append($0) } } }
    }

    private let linear = LinearStandIn()
    private let gate = Gate()

    private func waitFor(_ work: @escaping @Sendable () async -> Void) {
        let done = expectation(description: "done")
        Task {
            await work()
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
    }

    private func withProduct(
        _ keys: Keys, links: [String] = ["DEM-12"], _ body: (UIFlowHarness, ProductRegister.Store, ProductRegisterView) throws -> Void
    ) throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.linearKeys = keys
            shell.linearTransport = { [linear, gate] in
                await gate.pass()
                return try linear.answer($0)
            }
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

    private func shows(_ text: String, in view: NSView) -> Bool {
        UIFlowHarness.descendant(of: view, as: NSTextField.self) { $0.stringValue.hasPrefix(text) } != nil
    }

    private func press(_ title: String, in view: NSView) throws {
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
            XCTAssertTrue(shows("Connect to read its status here", in: view))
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
            harness.waitUntil("it is disconnected") { shows("Connect to read its status here", in: view) }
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
            XCTAssertTrue(shows("Connect to read its status here", in: noKey))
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
            harness.waitUntil("Linear asks to wait") { shows("Linear asks to wait", in: view) }
            let asked = linear.asked.count
            let shell = harness.shell
            shell.dismissProduct()
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            XCTAssertNil(view.linear.asking)
            XCTAssertTrue(shows("Linear asks to wait", in: view), "opened again, it still waits")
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
        waitFor { [gate] in await gate.close() }
        try withProduct(Keys(["demo": "lin_api_made_up"])) { harness, store, view in
            let id = try XCTUnwrap(view.selected?.id)
            let saved = try store.update {
                try $0.edit(id, brief: .init(title: "Route", linearURL: "https://linear.app/demo/issue/DEM-14"), at: Date())
            }
            let first = try XCTUnwrap(view.linear.asking)
            view.show(saved, selecting: id)
            waitFor { [gate] in
                await gate.open()
                await first.value
            }
            XCTAssertNil(view.selected?.issue, "that was DEM-12’s")
            view.readLinear()
            harness.waitUntil("the new link is read") { view.selected?.issue?.id == "b2" && view.linear.asking == nil }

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
            XCTAssertTrue(shows("Connect to read its status here", in: view))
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
