import AppKit
import XCTest
@testable import Nirux

/// Settings › Nirux Cloud keeps the server's address in the settings and its
/// Access token in the Keychain only; nothing about the cloud shows before a
/// server is saved.
final class CloudSettingsTests: XCTestCase {
    private let keychain = CloudTokenKeychain(service: "com.xikimay.nirux.tests.cloud-\(UUID().uuidString)")
    private let phonesKeychain = CloudTokenKeychain(service: "com.xikimay.nirux.tests.cloud-phones-\(UUID().uuidString)")
    private let server = URL(string: "https://nirux.example.com")!
    private let otherServer = URL(string: "https://cloud.example.org")!
    private let token = NiruxCloud.ServiceToken(clientID: "4f2e9a.access", clientSecret: "s3cr3t-0f-the-token")
    private let listed = try? JSONDecoder().decode([NiruxCloud.TaskSummary].self, from: Data("""
        [{"id":"task_0000000001","title":"Market study","status":"idle","owner":"cloud","wanted":"cloud"},
         {"id":"task_0000000002","title":"Fix the login page","status":"working","owner":"cloud","wanted":"cloud"}]
        """.utf8))

    @MainActor
    func testConnectKeepsTheTokenInTheKeychainOnly() throws {
        try withCloudSettings { app, pane, asked in
            XCTAssertEqual(pane.devices?.addButton.isEnabled, false)
            type("nirux.example.com", token, in: pane)
            pane.connectButton.performClick(nil)
            XCTAssertEqual(pane.devices?.addButton.isEnabled, true, "Devices follows Connect")
            waitUntil("the check, now “\(pane.statusLabel.stringValue)”") {
                pane.statusLabel.stringValue == "Connected to nirux.example.com: 2 tasks there."
            }
            XCTAssertEqual(asked.tokens, [token])
            XCTAssertEqual(NiruxShellView.currentCloudServer(), server)
            XCTAssertEqual(try keychain.token(for: server), token)
            XCTAssertEqual(
                [pane.addressField.stringValue, pane.clientIDField.stringValue, pane.clientSecretField.stringValue],
                ["https://nirux.example.com", "", ""]
            )
            XCTAssertEqual(pane.clientSecretField.placeholderString, "Saved in the Keychain")
            XCTAssertTrue(pane.openButton.isEnabled && pane.disconnectButton.isEnabled)
            let files = FileManager.default.enumerator(at: Persistence.stateDirectory, includingPropertiesForKeys: nil)?
                .compactMap { ($0 as? URL).flatMap { try? Data(contentsOf: $0) } } ?? []
            XCTAssertFalse(files.isEmpty)
            for half in [token.clientID, token.clientSecret] {
                XCTAssertFalse(files.contains { $0.range(of: Data(half.utf8)) != nil }, "\(half) in the state folder")
            }

            let rotated = NiruxCloud.ServiceToken(clientID: token.clientID, clientSecret: "n3w-s3cr3t")
            type("nirux.example.com", rotated, in: pane)
            pane.connectButton.performClick(nil)
            waitUntil("the second check, now “\(pane.statusLabel.stringValue)”") { asked.tokens.count == 2 }
            XCTAssertEqual(try keychain.token(for: server), rotated)
        }
    }

    /// Test Connection checks the saved address and token again, and saves nothing.
    @MainActor
    func testTestConnectionChecksTheSavedTokenAgain() throws {
        try withCloudSettings(saved: server) { _, pane, asked in
            XCTAssertTrue(pane.testButton.isEnabled)
            pane.testButton.performClick(nil)
            waitUntil("the check, now “\(pane.statusLabel.stringValue)”") {
                pane.statusLabel.stringValue == "Connected to nirux.example.com: 2 tasks there."
            }
            XCTAssertEqual(asked.tokens, [token])
        }
    }

    /// The token belongs to its server: a new address takes the one in use
    /// along, over any other the Keychain still had for it.
    @MainActor
    func testANewAddressTakesTheSavedToken() throws {
        try withCloudSettings(saved: server) { _, pane, asked in
            try keychain.save(NiruxCloud.ServiceToken(clientID: "old.access", clientSecret: "old"), for: otherServer)
            XCTAssertEqual(pane.addressField.stringValue, "https://nirux.example.com")
            XCTAssertEqual(pane.statusLabel.stringValue, "Saved: nirux.example.com, with its token in the Keychain.")
            pane.addressField.stringValue = "https://cloud.example.org/"
            pane.connectButton.performClick(nil)
            waitUntil("the check, now “\(pane.statusLabel.stringValue)”") {
                pane.statusLabel.stringValue == "Connected to cloud.example.org: 2 tasks there."
            }
            XCTAssertEqual(asked.tokens, [token])
            XCTAssertEqual(NiruxShellView.currentCloudServer(), otherServer)
            XCTAssertEqual(try keychain.token(for: otherServer), token)
            XCTAssertFalse(keychain.hasToken(for: server))
        }
    }

    @MainActor
    func testConnectWritesNothingUntilTheAddressAndTheTokenAreWhole() throws {
        try withCloudSettings { _, pane, asked in
            let refusals = [
                ("http://nirux.example.com", token, "Enter the server’s https:// address (http:// only for a server on this Mac)."),
                ("nirux.example.com", NiruxCloud.ServiceToken(clientID: token.clientID, clientSecret: " "),
                 "Enter both the Client ID and the Client Secret."),
                ("nirux.example.com", NiruxCloud.ServiceToken(clientID: "", clientSecret: ""),
                 "Enter the Client ID and the Client Secret of the server’s service token.")
            ]
            for (address, typed, reason) in refusals {
                type(address, typed, in: pane)
                pane.connectButton.performClick(nil)
                XCTAssertEqual(pane.statusLabel.stringValue, reason)
            }
            XCTAssertNil(Persistence.load())
            XCTAssertFalse(keychain.hasToken(for: server))
            XCTAssertEqual(asked.tokens, [])
        }
    }

    /// Not even an older token of that address goes: Cloudflare shows a
    /// secret once.
    @MainActor
    func testAFailedSettingsWriteLeavesTheKeychainAsItWas() throws {
        try withCloudSettings(writable: false) { _, pane, asked in
            let older = NiruxCloud.ServiceToken(clientID: "older.access", clientSecret: "older")
            try keychain.save(older, for: server)
            type("nirux.example.com", token, in: pane)
            pane.connectButton.performClick(nil)
            XCTAssertEqual(pane.statusLabel.stringValue, "Nirux couldn’t write its settings file. Check the disk, then try again.")
            XCTAssertEqual(try keychain.token(for: server), older)
            XCTAssertEqual(asked.tokens, [])
        }
    }

    @MainActor
    func testConnectSaysWhatTheKeychainRefused() throws {
        let tokens = RefusingTokens(keychain)
        try withCloudSettings(saved: server, tokens: tokens) { _, pane, asked in
            tokens.refuses = ["read"]
            pane.connectButton.performClick(nil)
            XCTAssertTrue(pane.statusLabel.stringValue.hasPrefix("The Keychain didn’t read the token:"), pane.statusLabel.stringValue)

            tokens.refuses = ["save"]
            type("https://cloud.example.org", token, in: pane)
            pane.connectButton.performClick(nil)
            XCTAssertTrue(pane.statusLabel.stringValue.hasPrefix("The Keychain didn’t save the token:"), pane.statusLabel.stringValue)
            XCTAssertEqual(NiruxShellView.currentCloudServer(), server, "the address back as it was")
            XCTAssertFalse(keychain.hasToken(for: otherServer))
            XCTAssertEqual(asked.tokens, [])
        }
    }

    /// The token kept, Disconnect stays on hand to try again.
    @MainActor
    func testDisconnectKeepsTheServerWhenTheKeychainKeepsTheToken() throws {
        let tokens = RefusingTokens(keychain)
        try withCloudSettings(saved: server, tokens: tokens) { _, pane, _ in
            tokens.refuses = ["delete"]
            pane.confirmDisconnect = { _, answer in answer(true) }
            pane.disconnectButton.performClick(nil)
            XCTAssertTrue(pane.statusLabel.stringValue.hasPrefix("The Keychain didn’t delete the token:"), pane.statusLabel.stringValue)
            XCTAssertEqual(NiruxShellView.currentCloudServer(), server)
            XCTAssertTrue(pane.disconnectButton.isEnabled && keychain.hasToken(for: server))
        }
    }

    @MainActor
    func testANewAddressSaysWhenTheOldTokenStays() throws {
        let tokens = RefusingTokens(keychain)
        try withCloudSettings(saved: server, tokens: tokens) { _, pane, _ in
            tokens.refuses = ["delete"]
            pane.addressField.stringValue = "https://cloud.example.org"
            pane.connectButton.performClick(nil)
            waitUntil("the check, now “\(pane.statusLabel.stringValue)”") {
                pane.statusLabel.stringValue == "The Keychain kept the token of nirux.example.com: delete “Nirux Cloud service token” "
                    + "for it in Keychain Access. Connected to cloud.example.org: 2 tasks there."
            }
            XCTAssertTrue(keychain.hasToken(for: server) && keychain.hasToken(for: otherServer))
        }
    }

    /// Closed before the server answers, Settings says the answer when it opens again.
    @MainActor
    func testTheCheckOutlivesTheWindow() throws {
        try withCloudSettings(answer: { throw NiruxCloudClient.Failure.refused }) { app, pane, _ in
            type("nirux.example.com", token, in: pane)
            pane.connectButton.performClick(nil)
            app.settingsPanel?.close()
            waitUntil("the check") { app.cloudCheck != nil }
            app.showSettings(nil)
            app.settingsController?.select(.app("cloud"))
            let reopened = try XCTUnwrap(app.settingsCloudPane)
            XCTAssertFalse(reopened === pane)
            XCTAssertEqual(
                reopened.statusLabel.stringValue,
                "Saved, but nirux.example.com didn’t list its tasks. " + NiruxCloud.diagnosis(of: NiruxCloudClient.Failure.refused, server: server)
            )
        }
    }

    /// ⌘P › Pair iPhone…: Settings › Nirux Cloud, with the pairing sheet over it.
    @MainActor
    func testAddADeviceShowsThePairingSheetOverSettings() throws {
        try withCloudSettings(saved: server) { app, pane, _ in
            try phonesKeychain.save(NiruxCloud.ServiceToken(clientID: "phones.access", clientSecret: "ph0nes"), for: server)
            app.settingsController?.select(.app("general"))
            app.showAddDevice(nil)
            let sheet = try XCTUnwrap(app.settingsCloudPane?.devices?.sheet)
            XCTAssertTrue(app.settingsPanel?.attachedSheet === sheet.panel)
            XCTAssertEqual(app.settingsController?.selection, .app("cloud"))
            sheet.close()
            XCTAssertNil(app.settingsPanel?.attachedSheet)
        }
    }

    @MainActor
    func testOpenNiruxCloudOpensTheServersPage() {
        var opened: [URL] = []
        let pane = CloudSettingsPane(
            keychain: keychain, readServer: { [server] in server }, writeServer: { _ in true }, listTasks: { _, _ in [] },
            openPage: { opened.append($0) }
        )
        _ = pane.view
        pane.openButton.performClick(nil)
        XCTAssertEqual(opened, [server])
    }

    /// The Keychain is shared by every copy of Nirux: only the installed app
    /// on the real state reads, writes and deletes the real item.
    @MainActor
    func testOnlyTheInstalledAppTouchesItsToken() {
        let installed = "com.xikimay.nirux.cloud-access"
        let app = URL(fileURLWithPath: "/Applications/Nirux.app")
        XCTAssertEqual(CloudTokenKeychain.service(environment: [:], bundleURL: app), installed)
        XCTAssertEqual(CloudTokenKeychain.service(environment: ["NIRUX_STATE_DIR": "/tmp/nirux-dev"], bundleURL: app), installed + ".state:/tmp/nirux-dev")
        let checkout = URL(fileURLWithPath: "/tmp/checkout/.build/debug")
        XCTAssertEqual(CloudTokenKeychain.service(environment: [:], bundleURL: checkout), installed + ".build:/tmp/checkout/.build/debug")
        XCTAssertNotEqual(CloudTokenKeychain().service, installed, "this test run")
        XCTAssertNotEqual((NiruxApp().cloudTokens as? CloudTokenKeychain)?.service, installed)
    }

    @MainActor
    func testAFailedCheckKeepsWhatWasSaved() throws {
        try withCloudSettings(answer: { throw NiruxCloudClient.Failure.signInAsked }) { _, pane, _ in
            type("nirux.example.com", token, in: pane)
            pane.connectButton.performClick(nil)
            let failure = "Saved, but nirux.example.com didn’t list its tasks. "
                + NiruxCloud.diagnosis(of: NiruxCloudClient.Failure.signInAsked, server: server)
            waitUntil("the check, now “\(pane.statusLabel.stringValue)”") { pane.statusLabel.stringValue == failure }
            XCTAssertEqual(NiruxShellView.currentCloudServer(), server)
            XCTAssertEqual(try keychain.token(for: server), token)
        }
    }

    /// The address goes first: a token deleted while its address stays would
    /// be lost (Cloudflare shows a secret once).
    @MainActor
    func testDisconnectDeletesTheTokenOnceTheUserSaysSo() throws {
        try withCloudSettings(saved: server) { _, pane, _ in
            var confirm = false
            pane.confirmDisconnect = { _, answer in answer(confirm) }
            pane.disconnectButton.performClick(nil)
            XCTAssertTrue(keychain.hasToken(for: server))
            XCTAssertEqual(NiruxShellView.currentCloudServer(), server)

            confirm = true
            let state = Persistence.stateDirectory.path
            XCTAssertEqual(chmod(state, 0o500), 0)
            pane.disconnectButton.performClick(nil)
            XCTAssertEqual(chmod(state, 0o700), 0)
            XCTAssertEqual(pane.statusLabel.stringValue, "Nirux couldn’t write its settings file. Check the disk, then try again.")
            XCTAssertTrue(keychain.hasToken(for: server))

            try phonesKeychain.save(NiruxCloud.ServiceToken(clientID: "phones.access", clientSecret: "ph0nes"), for: server)
            pane.disconnectButton.performClick(nil)
            XCTAssertFalse(keychain.hasToken(for: server))
            XCTAssertFalse(phonesKeychain.hasToken(for: server), "the phones' token goes with the server")
            XCTAssertNil(NiruxShellView.currentCloudServer())
            XCTAssertEqual(pane.addressField.stringValue, "")
            XCTAssertFalse(pane.openButton.isEnabled || pane.disconnectButton.isEnabled)
        }
    }

    /// Its tasks online could never come back without the token.
    @MainActor
    func testDisconnectWaitsForTheTasksOnline() throws {
        defer { try? keychain.delete(for: server) }
        try keychain.save(token, for: server)
        let pane = CloudSettingsPane(
            keychain: keychain, readServer: { [server] in server }, writeServer: { _ in XCTFail("no write"); return false },
            listTasks: { _, _ in [] }, openPage: { _ in }, tasksOnline: { _ in 2 }
        )
        _ = pane.view
        pane.confirmDisconnect = { _, _ in XCTFail("nothing to ask") }
        pane.disconnect()
        XCTAssertEqual(pane.statusLabel.stringValue, "2 tasks still run on nirux.example.com: bring them back with Resume Here before disconnecting.")
        XCTAssertTrue(keychain.hasToken(for: server))
    }

    @MainActor
    func testCopiesLeftToRemoveShowAndKeepTheirServersToken() throws {
        defer { try? keychain.delete(for: server) }
        try keychain.save(token, for: server)
        var held = (held: 3, toRemove: 2)
        let other = try XCTUnwrap(URL(string: "https://other.example.com"))
        defer { try? keychain.delete(for: other) }
        var current = server
        let pane = CloudSettingsPane(
            keychain: keychain, readServer: { current }, writeServer: { _ in true }, listTasks: { _, _ in [] }, openPage: { _ in },
            readCopies: { .init(isOn: false, covered: [.claude], unasked: [], declined: []) }, countCopies: { [server] in $0 == server ? held : (0, 0) }
        )
        _ = pane.view
        func refresh() { NotificationCenter.default.post(name: .cloudCopiesAvailabilityDidChange, object: nil) }
        refresh()
        XCTAssertFalse(pane.copiesLeftLabel.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(pane.copiesLeftLabel.stringValue.contains("removed 2 copies"))
        type(other.absoluteString, token, in: pane)
        pane.connect()
        XCTAssertTrue(keychain.hasToken(for: server), "needed to ask again")
        XCTAssertTrue(pane.statusLabel.stringValue.hasPrefix("The Keychain keeps the token of nirux.example.com until your sessions’ copies there are removed."))
        current = other
        try keychain.save(.init(clientID: "b.access", clientSecret: "b"), for: other)
        type(server.absoluteString, .init(clientID: "", clientSecret: ""), in: pane)
        pane.connect()
        XCTAssertEqual(try keychain.token(for: server), token, "its own, not the one in use")

        current = server
        held = (0, 0)
        refresh()
        XCTAssertTrue(pane.copiesLeftLabel.isHiddenOrHasHiddenAncestor)
        type(other.absoluteString, token, in: pane)
        pane.connect()
        XCTAssertFalse(keychain.hasToken(for: server))
    }

    @MainActor
    func testOpenNiruxCloudShowsOnlyOnceAServerIsSaved() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            XCTAssertNil(shell.columnPaletteActions().first { $0.title == "Open Nirux Cloud" || $0.title == "Pair iPhone…" })
            XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.cloudServer = "http://localhost:9" })
            let open = try XCTUnwrap(shell.columnPaletteActions().first { $0.title == "Open Nirux Cloud" })
            XCTAssertEqual(open.subtitle, "localhost:9")
            let pair = try XCTUnwrap(shell.columnPaletteActions().first { $0.title == "Pair iPhone…" })
            for query in ["Add a Device", "QR code", "Pair iPhone", "localhost:9"] {
                XCTAssertNotNil(PaletteRanking.score(query: query, candidate: pair.rankingCandidate), query)
            }
            open.action()
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let page = URL(string: try XCTUnwrap(workspace.columns[safe: workspace.focusedIndex]?.webViewColumn?.currentURL))
            XCTAssertEqual([page?.host, page?.port.map(String.init)], ["localhost", "9"])
        }
    }

    // MARK: - Helpers

    /// The Keychain, refusing the actions a test names.
    private final class RefusingTokens: CloudTokenStore {
        let keychain: CloudTokenKeychain
        var refuses: Set<String> = []

        init(_ keychain: CloudTokenKeychain) {
            self.keychain = keychain
        }

        func hasToken(for server: URL) -> Bool { keychain.hasToken(for: server) }

        func token(for server: URL) throws -> NiruxCloud.ServiceToken? {
            try refuse("read")
            return try keychain.token(for: server)
        }

        func save(_ token: NiruxCloud.ServiceToken, for server: URL) throws {
            try refuse("save")
            try keychain.save(token, for: server)
        }

        func delete(for server: URL) throws {
            try refuse("delete")
            try keychain.delete(for: server)
        }

        private func refuse(_ action: String) throws {
            if refuses.contains(action) { throw CloudTokenKeychain.Failure(status: errSecInteractionNotAllowed) }
        }
    }

    /// The tokens Connect checked with.
    @MainActor
    private final class Asked {
        var tokens: [NiruxCloud.ServiceToken] = []
    }

    @MainActor
    private func type(_ address: String, _ typed: NiruxCloud.ServiceToken, in pane: CloudSettingsPane) {
        pane.addressField.stringValue = address
        pane.clientIDField.stringValue = typed.clientID
        pane.clientSecretField.stringValue = typed.clientSecret
    }

    /// Settings › Nirux Cloud on a state folder and a Keychain service of the
    /// test's own, `saved` already connected, the folder a file when not
    /// `writable`; the server lists `listed`.
    @MainActor
    private func withCloudSettings(
        saved: URL? = nil,
        writable: Bool = true,
        tokens: (any CloudTokenStore)? = nil,
        answer: @escaping @Sendable () throws -> Void = {},
        _ body: (NiruxApp, CloudSettingsPane, Asked) throws -> Void
    ) throws {
        let stateDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-cloud-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        let previousStateDirectory = ProcessInfo.processInfo.environment["NIRUX_STATE_DIR"]
        setenv("NIRUX_STATE_DIR", stateDirectory.path, 1)
        defer {
            if let previousStateDirectory {
                setenv("NIRUX_STATE_DIR", previousStateDirectory, 1)
            } else {
                unsetenv("NIRUX_STATE_DIR")
            }
            try? FileManager.default.removeItem(at: stateDirectory)
            for server in [server, otherServer] {
                try? keychain.delete(for: server)
                try? phonesKeychain.delete(for: server)
            }
        }
        if let saved {
            try keychain.save(token, for: saved)
            XCTAssertTrue(Persistence.updateSettings(liveLayout: nil) { $0.cloudServer = saved.absoluteString })
        }
        if !writable {
            try FileManager.default.removeItem(at: stateDirectory)
            try Data("not a directory".utf8).write(to: stateDirectory)
        }
        _ = NSApplication.shared
        let app = NiruxApp()
        app.claudeStatusLineStateReader = { .none }
        app.claudeStatusLineInstaller = { _ in }
        let asked = Asked()
        let listed = try XCTUnwrap(listed)
        app.cloudTokens = tokens ?? keychain
        app.phoneTokens = phonesKeychain
        app.connectCloud = { NiruxCloudClient(server: $0, token: $1) { _ in throw URLError(.cannotFindHost) } }
        app.listCloudTasks = { _, token in
            await MainActor.run { asked.tokens.append(token) }
            try answer()
            return listed
        }
        app.showSettings(nil)
        defer { app.settingsPanel?.close() }
        app.settingsController?.select(.app("cloud"))
        try body(app, try XCTUnwrap(app.settingsCloudPane), asked)
    }
}
