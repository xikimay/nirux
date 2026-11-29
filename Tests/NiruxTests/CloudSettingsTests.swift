import AppKit
import XCTest
@testable import Nirux

/// Settings › Nirux Cloud keeps the server's address in the settings and its
/// Access token in the Keychain only; nothing about the cloud shows before a
/// server is saved.
final class CloudSettingsTests: XCTestCase {
    private let keychain = CloudTokenKeychain(service: "com.xikimay.nirux.tests.cloud-\(UUID().uuidString)")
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
            type("nirux.example.com", token, in: pane)
            pane.connectButton.performClick(nil)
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

    @MainActor
    func testAFailedSettingsWriteLeavesTheKeychainAsItWas() throws {
        try withCloudSettings(writable: false) { _, pane, asked in
            type("nirux.example.com", token, in: pane)
            pane.connectButton.performClick(nil)
            XCTAssertEqual(pane.statusLabel.stringValue, "Nirux couldn’t write its settings file. Check the disk, then try again.")
            XCTAssertFalse(keychain.hasToken(for: server))
            XCTAssertEqual(asked.tokens, [])
        }
    }

    @MainActor
    func testAFailedCheckKeepsWhatWasSaved() throws {
        try withCloudSettings(answer: { throw NiruxCloudClient.Failure.signInAsked }) { _, pane, _ in
            type("nirux.example.com", token, in: pane)
            pane.connectButton.performClick(nil)
            let failure = "Saved, but nirux.example.com didn’t list its tasks. "
                + (NiruxCloudClient.Failure.signInAsked.errorDescription ?? "")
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

            pane.disconnectButton.performClick(nil)
            XCTAssertFalse(keychain.hasToken(for: server))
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
    func testOpenNiruxCloudShowsOnlyOnceAServerIsSaved() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            XCTAssertNil(shell.columnPaletteActions().first { $0.title == "Open Nirux Cloud" })
            XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.cloudServer = "http://localhost:9" })
            let open = try XCTUnwrap(shell.columnPaletteActions().first { $0.title == "Open Nirux Cloud" })
            XCTAssertEqual(open.subtitle, "localhost:9")
            open.action()
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let page = URL(string: try XCTUnwrap(workspace.columns[safe: workspace.focusedIndex]?.webViewColumn?.currentURL))
            XCTAssertEqual([page?.host, page?.port.map(String.init)], ["localhost", "9"])
        }
    }

    // MARK: - Helpers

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
            for server in [server, otherServer] { try? keychain.delete(for: server) }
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
        app.cloudTokens = keychain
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
