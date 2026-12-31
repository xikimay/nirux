import os
import XCTest
@testable import Nirux

/// A nirux-cloud and this Mac's Keychain, as the user changes them.
final class StandInCloud: Sendable {
    struct State {
        /// Nil: the Keychain has none.
        var token: NiruxCloud.ServiceToken? = .init(clientID: "mac.access", clientSecret: "s3cr3t")
        var isKeychainLocked = false
        var hasPhonesToken = true
        /// An item of its own: the Keychain may refuse it alone.
        var isPhonesTokenLocked = false
        /// Every request fails so.
        var failure: URLError.Code?
        /// Every request is answered so, when it isn't 200.
        var status = 200
        /// What the server says of iPhones; nil: it is from before them.
        var phones: Bool? = true
        var isPaired = false
        var refusesPhones = false
        /// The answer to this request waits, as it was when asked.
        var held: String?
        var keychainReads = 0
        var requests: [String] = []
    }

    let state = OSAllocatedUnfairLock(initialState: State())

    func change(_ change: @Sendable (inout State) -> Void) { state.withLock(change) }

    @MainActor
    func stand(in shell: NiruxShellView) {
        shell.sideEffects.cloudToken = { [state] _ in
            XCTAssertFalse(Thread.isMainThread, "the Keychain may ask the user first")
            return try state.withLock {
                $0.keychainReads += 1
                if $0.isKeychainLocked { throw CocoaError(.fileReadNoPermission) }
                return $0.token
            }
        }
        shell.sideEffects.phonesToken = { [state] _ in
            XCTAssertFalse(Thread.isMainThread, "the Keychain may ask the user first")
            return try state.withLock {
                $0.keychainReads += 1
                if $0.isKeychainLocked || $0.isPhonesTokenLocked { throw CocoaError(.fileReadNoPermission) }
                return $0.hasPhonesToken ? .init(clientID: "phones.access", clientSecret: "s3cr3t") : nil
            }
        }
        shell.sideEffects.cloudTransport = { [state] request in
            let url = try XCTUnwrap(request.url)
            let isPhone = request.value(forHTTPHeaderField: "CF-Access-Client-Id") == "phones.access"
            var now = state.withLock {
                $0.requests.append("\(request.httpMethod ?? "GET") \(url.lastPathComponent)")
                return $0
            }
            while state.withLock({ $0.held == url.lastPathComponent }) { try await Task.sleep(for: .milliseconds(5)) }
            if isPhone, now.refusesPhones { now.status = 403 }
            if let failure = now.failure { throw URLError(failure) }
            let body = switch url.lastPathComponent {
            case _ where now.status != 200: ""
            case "protocol": #"{"version": 7\#(now.phones.map { #", "phones": \#($0)"# } ?? "")}"#
            case "devices" where now.isPaired:
                #"[{"id": "dev_0123456789", "state": "approved", "createdAt": "2026-01-01T00:00:00Z", "expiresAt": "2026-01-01T00:05:00Z"}]"#
            default: "[]"
            }
            return (Data(body.utf8), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: now.status, httpVersion: nil, headerFields: nil)))
        }
    }
}

/// From nothing to the user's tasks on their iPhone, with an agent that only calls read_setup and change_setup.
@MainActor
final class PhoneSetupFlowTests: XCTestCase {
    private static let server = URL(string: "https://cloud.example.com")

    @MainActor
    private struct Setup {
        let harness: UIFlowHarness
        let task: WorkspaceState
        let agentUUID: String
        let cloud = StandInCloud()
        let app = NiruxApp()

        var shell: NiruxShellView { harness.shell }

        /// Its line on the iPhone: where the user stands, then the next step.
        func read() throws -> String {
            let answer = try harness.callLeadTool(SetupTool.name, from: task, agentUUID: agentUUID)
            XCTAssertFalse(answer.isError, answer.text)
            for secret in ["cloud.example.com", "mac.access", "s3cr3t"] { XCTAssertFalse(answer.text.contains(secret), answer.text) }
            return try XCTUnwrap(answer.text.components(separatedBy: "\n").first { $0.hasPrefix("- iPhone and Nirux Cloud: ") })
        }

        func change(_ arguments: [String: Any]) throws -> (text: String, isError: Bool) {
            try harness.callLeadTool(ChangeSetupTool.name, arguments, from: task, agentUUID: agentUUID)
        }

        /// What the setup card shows: its lines' titles, and the button of the first.
        var card: (titles: [String], button: String?)? {
            guard case .ask(_, let card)? = shell.askRequests.first?.kind else { return nil }
            return (card.lines.map(\.title), card.lines.first?.button)
        }

        var heard: String { shell.pendingLeadNotices.last?.text ?? "" }

        /// The heartbeats until the card asks for `title`.
        func waitForCard(_ title: String?) {
            harness.waitUntil("the card to ask: \(title ?? "nothing")") {
                shell.setupPhone.readAt = nil
                shell.followAsks()
                return card?.titles.first == title
            }
        }
    }

    private func withTask(_ body: (Setup) throws -> Void) throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            harness.shell.sideEffects.windowShows = { _ in true }
            harness.shell.addWorkspace(title: "Task", cwd: harness.worktree, profileID: lead.space)
            let task = try XCTUnwrap(harness.shell.workspaces.first { $0.title == "Task" })
            let setup = Setup(harness: harness, task: task, agentUUID: try XCTUnwrap(task.columns.first?.agentUUID))
            setup.cloud.stand(in: harness.shell)
            setup.app.shell = harness.shell
            defer { setup.app.shell = nil }
            try body(setup)
        }
    }

    /// One card takes the user through what is theirs; each step done names the next to the agent.
    func testEachStepLeadsToTheNext() throws {
        try withTask { setup in
            let (shell, cloud) = (setup.shell, setup.cloud)
            var opened = [String]()
            shell.sideEffects.openCloudSettings = { opened.append("settings") }
            shell.sideEffects.pairPhone = { opened.append("pairing") }
            cloud.change { ($0.token, $0.phones, $0.hasPhonesToken) = (nil, false, false) }

            XCTAssertTrue(try setup.read().contains("1. no server is set; 2. this space's tasks don't show there. Step: “Connect your Nirux Cloud server”"))
            let asked = try setup.change(["user_steps": ["iphone"]])
            XCTAssertTrue(asked.text.contains("- Connect your Nirux Cloud server\nEnd your turn"), asked.text)
            XCTAssertEqual(setup.card?.button, "Open Settings…")
            try setup.harness.openAskCard().askLines.steps["step:iphone"]?.performClick(nil)

            XCTAssertTrue(setup.app.writeCloudServer(Self.server))
            setup.waitForCard("Enter your server’s token")
            XCTAssertTrue(setup.heard.hasSuffix("Done: Connect your Nirux Cloud server. The card still asks the user: Enter your server’s token."), setup.heard)
            XCTAssertTrue(try setup.read().contains("1. a server is set; 2. the Keychain has no token for it; "))

            cloud.change { ($0.token, $0.status) = (.init(clientID: "mac.access", clientSecret: "s3cr3t"), 403) }
            setup.waitForCard("Fix your server’s token")
            XCTAssertTrue(setup.heard.contains("Their server refuses the token this Mac has. The card still asks the user: Fix"), setup.heard)
            XCTAssertTrue(try setup.read().contains("2. it refuses this Mac's token; "))

            cloud.change { $0.status = 200 }
            setup.waitForCard("Set up iPhones on your server")
            XCTAssertTrue(setup.heard.contains("Done: Fix your server’s token."), setup.heard)

            cloud.change { $0.phones = true }
            setup.waitForCard("Enter the phones’ token")
            XCTAssertTrue(try setup.read().contains("2. it takes this Mac's token; 3. it pairs iPhones; 4. the phones' token isn't saved; "))

            cloud.change { ($0.hasPhonesToken, $0.refusesPhones) = (true, true) }
            setup.waitForCard("Fix the phones’ token")
            XCTAssertTrue(setup.heard.contains("Their server refuses the phones' token. The card still asks the user: Fix"), setup.heard)
            XCTAssertTrue(try setup.read().contains("4. it refuses the phones' token; "))

            cloud.change { $0.refusesPhones = false }
            setup.waitForCard("Pair your iPhone")
            XCTAssertTrue(setup.heard.contains("Done: Fix the phones’ token."), setup.heard)
            XCTAssertEqual(setup.card?.button, "Pair iPhone…")
            try setup.harness.openAskCard().askLines.steps["step:iphone"]?.performClick(nil)
            XCTAssertEqual(opened, ["settings", "pairing"])
            XCTAssertTrue(try setup.read().contains("5. no iPhone is paired; 6. this space's tasks don't show there. Step: “Pair your iPhone”"))

            cloud.change { $0.isPaired = true }
            setup.waitForCard(nil)
            XCTAssertTrue(setup.heard.contains("isn’t asked any more: Pair your iPhone. Next: “Show tasks in Nirux Cloud”, the user's click: change_setup"), setup.heard)
            XCTAssertTrue(try setup.read().contains(#"3. an iPhone is paired; 4. this space's tasks don't show there. Step: “Show tasks in Nirux Cloud”"#))
            XCTAssertTrue(cloud.state.withLock { $0.requests.allSatisfy { $0.hasPrefix("GET ") } }, "nothing goes to the server before the click")

            XCTAssertFalse(try setup.change(["settings": ["cloudJournal": true]]).isError)
            guard case .ask(_, let card)? = shell.askRequests.first?.kind else { return XCTFail("no card") }
            XCTAssertEqual(card.lines.map(\.warnings), [[SpaceDefaults.cloudSharing]], "what leaves the Mac")
            XCTAssertFalse(shell.spaceDefaults(setup.task.profileID).showsTasksInCloud)
            try setup.harness.openAskCard().answerButtons[.ask(.yes)]?.performClick(nil)
            XCTAssertTrue(setup.heard.hasSuffix("This space's tasks show on their iPhone, to read and answer there."), setup.heard)
            XCTAssertTrue(try setup.read().hasSuffix("3. an iPhone is paired; 4. this space's tasks show there."), "no step is left")
        }
    }

    /// Paired already, the call says what comes next, and asks for nothing.
    func testAPairedIPhoneIsntAskedFor() throws {
        try withTask { setup in
            XCTAssertTrue(setup.app.writeCloudServer(Self.server))
            setup.cloud.change { $0.isPaired = true }
            let said = try setup.change(["user_steps": ["iphone"]])
            XCTAssertTrue(said.text.hasPrefix("Done already: Pair your iPhone.\nNext: “Show tasks in Nirux Cloud”"), said.text)
            XCTAssertNil(setup.card)
            let both = try setup.change(["settings": ["cloudJournal": true], "user_steps": ["iphone"]])
            XCTAssertTrue(both.text.hasPrefix("Done already: Pair your iPhone.\nAsked the user on a card"), "the card has it: \(both.text)")
            setup.shell.setupPhone.readAt = nil
            try setup.harness.openAskCard().answerButtons[.ask(.yes)]?.performClick(nil)
            XCTAssertTrue(setup.heard.hasSuffix("read_setup says whether an iPhone shows them."), "what was read long ago isn't news: \(setup.heard)")
        }
    }

    /// What the user left out on the card isn't named as the next step once they paired.
    func testARefusedShareIsntTheNextStep() throws {
        try withTask { setup in
            XCTAssertTrue(setup.app.writeCloudServer(Self.server))
            XCTAssertFalse(try setup.change(["settings": ["cloudJournal": true, "dayPlan": true], "user_steps": ["iphone"]]).isError)
            let card = try setup.harness.openAskCard()
            card.askLines.boxes[SetupAsk.sharesTasks]?.performClick(nil)
            card.answerButtons[.ask(.yes)]?.performClick(nil)
            XCTAssertTrue(setup.heard.contains("They left out: Show tasks in Nirux Cloud: on."), setup.heard)
            setup.cloud.change { $0.isPaired = true }
            setup.waitForCard(nil)
            XCTAssertTrue(setup.heard.hasSuffix("isn’t asked any more: Pair your iPhone."), setup.heard)
        }
    }

    /// The server is set, whether or not it answers: the card doesn't ask for it again.
    func testAnUnreachableServerIsStillSet() throws {
        try withTask { setup in
            XCTAssertFalse(try setup.change(["user_steps": ["iphone"]]).isError)
            XCTAssertEqual(setup.card?.titles, ["Connect your Nirux Cloud server"])
            setup.cloud.change { $0.failure = .timedOut }
            XCTAssertTrue(setup.app.writeCloudServer(Self.server))
            setup.waitForCard("Pair your iPhone")
            XCTAssertTrue(setup.heard.contains("Done: Connect your Nirux Cloud server."), setup.heard)
        }
    }

    /// A check that couldn't be made says why, and is never a step left undone.
    func testWhatCouldntBeCheckedIsSaid() throws {
        try withTask { setup in
            let cloud = setup.cloud
            XCTAssertTrue(setup.app.writeCloudServer(Self.server))
            XCTAssertFalse(try setup.change(["user_steps": ["iphone"]]).isError)
            let news = setup.shell.pendingLeadNotices.count
            for (failure, status, why) in [
                (.notConnectedToInternet, 200, "This Mac is offline."), (.cannotFindHost, 200, "Nothing has the address they entered."),
                (.timedOut, 200, "Nirux couldn’t reach their Nirux Cloud server."), (nil, 502, "It answered 502"),
                (nil, 404, "isn’t a Nirux Cloud server"),
            ] as [(URLError.Code?, Int, String)] {
                cloud.change { ($0.failure, $0.status) = (failure, status) }
                let read = try setup.read()
                XCTAssertTrue(read.contains("1. a server is set; 2. Nirux couldn't check the rest: ") && read.contains(why), read)
                XCTAssertTrue(read.hasSuffix("Test Connection, in Settings › Nirux Cloud, says more and has Nirux check again. Then call read_setup."), read)
                setup.shell.followAsks()
                XCTAssertEqual(setup.card?.titles, ["Pair your iPhone"], "the card keeps the last step known")
            }
            XCTAssertEqual(setup.shell.pendingLeadNotices.count, news)
            cloud.change { ($0.failure, $0.status, $0.phones) = (nil, 200, nil) }
            XCTAssertTrue(try setup.read().contains("3. its nirux-cloud is from before iPhones; "))
        }
    }

    /// Each reading of a locked Keychain may ask the user: an agent that reads again doesn't. The server is asked again.
    func testReadingAgainSparesTheKeychain() throws {
        try withTask { setup in
            let cloud = setup.cloud
            func keychainReads() -> Int { cloud.state.withLock { $0.keychainReads } }
            XCTAssertFalse(try setup.read().contains("couldn't check"))
            XCTAssertEqual(keychainReads(), 0, "no server, no token to read")
            XCTAssertTrue(setup.app.writeCloudServer(Self.server))
            cloud.change { $0.isKeychainLocked = true }
            for _ in 1...2 {
                XCTAssertTrue(try setup.read().contains("couldn't check the rest: The Keychain didn’t give Nirux the server’s token"))
                XCTAssertEqual(keychainReads(), 1)
            }
            cloud.change { ($0.isKeychainLocked, $0.status) = (false, 403) }
            setup.app.noteCloudCheck(CloudCheck(server: try XCTUnwrap(Self.server), outcome: ""))
            XCTAssertTrue(try setup.read().contains("it refuses this Mac's token"), "checked in Settings since")
            cloud.change { $0.status = 200 }
            for _ in 1...2 { XCTAssertTrue(try setup.read().contains("no iPhone is paired")) }
            XCTAssertEqual(keychainReads(), 3, "each token once")
        }
    }

    /// The Keychain refuses the phones' token alone: only the server is asked again, for ten minutes or until the user acts on it.
    func testAPhonesTokenJustRefusedIsntReadAgain() throws {
        try withTask { setup in
            let (shell, cloud) = (setup.shell, setup.cloud), refused = "The Keychain didn’t give Nirux the phones’ token"
            func reads() -> Int { cloud.state.withLock { $0.keychainReads } }
            XCTAssertTrue(setup.app.writeCloudServer(Self.server))
            XCTAssertFalse(try setup.change(["user_steps": ["iphone"]]).isError)
            XCTAssertEqual(reads(), 2, "each token once")

            cloud.change { ($0.isPhonesTokenLocked, $0.requests) = (true, []) }
            shell.readSetupPhoneSoon()
            for _ in 1...2 { XCTAssertTrue(try setup.read().contains(refused)) }
            XCTAssertEqual(reads(), 3)
            XCTAssertEqual(cloud.state.withLock { $0.requests.filter { $0 == "GET devices" }.count }, 2, "the server is asked again")
            XCTAssertEqual(shell.setupPhone.readAt, shell.setupPhone.access?.refusal?.at, "the card's ten minutes start at the refusal")

            cloud.change { $0.status = 502 }
            XCTAssertTrue(try setup.read().contains("It answered 502"))
            cloud.change { $0.status = 200 }
            shell.setupPhone.readAt = nil
            shell.followAsks()
            setup.harness.waitUntil("the card's reading") { shell.setupPhone.isLocked }
            XCTAssertEqual(reads(), 3, "a server that was down meanwhile changes nothing to it")

            shell.setupPhone.access?.refusal?.at -= SetupPhone.rest
            XCTAssertTrue(try setup.read().contains(refused))
            XCTAssertEqual(reads(), 4, "ten minutes later")
            setup.app.noteCloudCheck(CloudCheck(server: try XCTUnwrap(Self.server), outcome: ""))
            XCTAssertTrue(try setup.read().contains(refused))
            XCTAssertEqual(reads(), 5, "checked in Settings since")
            cloud.change { $0.isPhonesTokenLocked = false }
            shell.readSetupPhoneSoon()
            XCTAssertTrue(try setup.read().contains("no iPhone is paired"), "saved in Settings since")
            XCTAssertEqual(reads(), 6)
        }
    }

    /// Saved in Settings, the phones' token takes the card to the pairing at the next heartbeat; the pairing sheet's end too.
    func testTheCardFollowsSettingsAtOnce() throws {
        try withTask { setup in
            let (shell, cloud, app) = (setup.shell, setup.cloud, setup.app)
            let server = try XCTUnwrap(Self.server), macs = MemoryTokens(), phones = MemoryTokens()
            app.claudeStatusLineStateReader = { .none }
            app.claudeStatusLineInstaller = { _ in }
            (app.cloudTokens, app.phoneTokens) = (macs, phones)
            app.connectCloud = { [transport = shell.sideEffects.cloudTransport] in NiruxCloudClient(server: $0, token: $1, transport: transport) }
            app.listCloudTasks = { _, _ in [] }
            try macs.save(.init(clientID: "mac.access", clientSecret: "s3cr3t"), for: server)
            XCTAssertTrue(app.writeCloudServer(server))
            cloud.change { $0.hasPhonesToken = false }
            XCTAssertFalse(try setup.change(["user_steps": ["iphone"]]).isError)
            XCTAssertEqual(setup.card?.titles, ["Enter the phones’ token"])
            @MainActor func waitForReading(_ title: String?) {
                setup.harness.waitUntil("the card to ask: \(title ?? "nothing")") {
                    shell.followAsks()
                    return setup.card?.titles.first == title
                }
            }

            app.showCloudSettings(nil)
            defer { app.settingsPanel?.close() }
            let devices = try XCTUnwrap(app.settingsCloudPane?.devices)
            devices.present = { _ in true }
            (devices.phoneIDField.stringValue, devices.phoneSecretField.stringValue) = ("phones.access", "s3cr3t")
            cloud.change { $0.hasPhonesToken = true }
            devices.saveButton.performClick(nil)
            XCTAssertNil(shell.setupPhone.readAt, "due now, not 30 seconds after the last one")
            waitForReading("Pair your iPhone")

            devices.addDevice()
            cloud.change { $0.isPaired = true }
            try XCTUnwrap(devices.sheet).close()
            XCTAssertNil(shell.setupPhone.readAt)
            waitForReading(nil)
        }
    }

    /// An answer from before the user's change in Settings isn't kept for the next 30 seconds.
    func testAReadingFromBeforeAChangeIsMadeAgain() throws {
        try withTask { setup in
            let (shell, cloud) = (setup.shell, setup.cloud)
            XCTAssertTrue(setup.app.writeCloudServer(Self.server))
            XCTAssertFalse(try setup.change(["user_steps": ["iphone"]]).isError)
            cloud.change { ($0.held, $0.requests) = ("devices", []) }
            shell.setupPhone.readAt = nil
            shell.followAsks()
            setup.harness.waitUntil("its list of phones asked for") { cloud.state.withLock { $0.requests.contains("GET devices") } }
            cloud.change { $0.isPaired = true }
            shell.readSetupPhoneSoon()
            cloud.change { $0.held = nil }
            setup.harness.waitUntil("the card gone") {
                shell.followAsks()
                return setup.card == nil
            }
        }
    }

    /// A server that hangs holds back neither the rest of the answer nor a second reading.
    func testASlowServerHoldsNothingBack() throws {
        try withTask { setup in
            XCTAssertTrue(setup.app.writeCloudServer(Self.server))
            setup.cloud.change { $0.held = "protocol" }
            setup.shell.setupPhonePatience = .zero
            for _ in 1...2 { XCTAssertTrue(try setup.read().contains("couldn't check the rest: the Keychain or their server hasn't answered yet.")) }
            setup.harness.waitUntil("its request") { setup.cloud.state.withLock { !$0.requests.isEmpty } }
            XCTAssertEqual(setup.cloud.state.withLock { $0.requests }, ["GET protocol"], "one reading in flight")
            setup.cloud.change { $0.held = nil }
            setup.harness.waitUntil("its answer") { !setup.shell.setupPhone.isReading }
            setup.shell.setupPhonePatience = .seconds(20)
            XCTAssertTrue(try setup.read().contains("no iPhone is paired"))
            setup.shell.setupPhonePatience = .zero
            setup.cloud.change { $0.held = "protocol" }
            XCTAssertTrue(try setup.read().contains("hasn't answered yet."), "what it said before isn't passed off as now")
            setup.cloud.change { $0.held = nil }
        }
    }
}
