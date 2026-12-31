import AppKit

/// Settings › Nirux Cloud: the user's nirux-cloud server and its Access
/// service token. Connect saves both, then lists the server's tasks to show
/// the token gets in; Disconnect deletes the token. The address lives in the
/// settings, the token in the Keychain only (`CloudTokenKeychain`): its
/// fields are never filled from there, and left empty, Connect keeps it.
@MainActor
final class CloudSettingsPane: NSObject {
    typealias ListTasks = @Sendable (URL, NiruxCloud.ServiceToken) async throws -> [NiruxCloud.TaskSummary]

    let addressField = NSTextField()
    let clientIDField = NSTextField()
    let clientSecretField = NSSecureTextField()
    let statusLabel = SettingsForm.hint("")
    let connectButton = NSButton(title: "Connect", target: nil, action: nil)
    let testButton = NSButton(title: "Test Connection", target: nil, action: nil)
    let openButton = NSButton(title: "Open Nirux Cloud", target: nil, action: nil)
    let disconnectButton = NSButton(title: "Disconnect…", target: nil, action: nil)
    private(set) lazy var allSpacesBox = SettingsForm.checkbox("Show all my spaces", target: self, action: #selector(allSpacesAction(_:)))
    private(set) lazy var startsBox = SettingsForm.checkbox("Let paired iPhones start sessions", target: self, action: #selector(startsAction(_:)))
    private(set) lazy var copiesBox = SettingsForm.checkbox(
        "Leave a copy of each session on the server", target: self, action: #selector(copiesAction(_:))
    )
    let copiesLabel = SettingsForm.hint("")
    private lazy var copiesHint = SettingsForm.indented(copiesLabel)
    let copiesQuestion = SettingsForm.hint("")
    private(set) lazy var includeButton = NSButton(title: "Include Them", target: self, action: #selector(includeInCopiesAction(_:)))
    private(set) lazy var notNowButton = NSButton(title: "Not Now", target: self, action: #selector(includeInCopiesAction(_:)))
    private lazy var copiesChoice: NSView = {
        let buttons = NSStackView(views: [includeButton, notNowButton])
        buttons.edgeInsets.left = SettingsForm.checkboxTextIndent
        let choice = NSStackView(views: [SettingsForm.indented(copiesQuestion), buttons])
        choice.orientation = .vertical
        choice.alignment = .leading
        return choice
    }()
    let copiesLeftLabel = SettingsForm.hint("")
    private lazy var copiesLeftHint = SettingsForm.indented(copiesLeftLabel)
    private(set) lazy var liveBox = SettingsForm.checkbox("Share live agent text from this Mac", target: self, action: #selector(liveAction(_:)))
    private lazy var liveHint = SettingsForm.hint(
        "An authorized iPhone can read new text in shared tasks while it watches. Visible text may contain secrets. "
            + "This end-to-end encrypted view gives no keyboard access.",
        under: liveBox
    )
    private(set) lazy var view = build()
    var onTokenSaved: (() -> Void)?
    /// The status changed height: the window fits the pane again.
    var onResize: (() -> Void)? {
        didSet { devices?.onResize = onResize }
    }
    /// Devices: phones paired with the server, when the app gives the phones' Keychain.
    let devices: CloudDevicesSection?
    /// Asks before Disconnect deletes the token; tests answer for the user.
    lazy var confirmDisconnect: (URL, @escaping (Bool) -> Void) -> Void = { [weak self] server, answer in
        self?.askToDisconnect(server, answer: answer)
    }

    private let keychain: any CloudTokenStore
    private let readServer: () -> URL?
    private let writeServer: (URL?) -> Bool
    private let listTasks: ListTasks
    private let openPage: (URL) -> Void
    /// How many tasks run on a server: its token stays while any does.
    private let tasksOnline: (URL) -> Int
    /// The last check's outcome, which the app keeps: it outlives the window.
    private let lastCheck: () -> CloudCheck?
    private let noteCheck: (CloudCheck) -> Void
    /// Settings › Nirux Cloud, "Show all my spaces"; the write says whether
    /// it took.
    private let readAllSpaces: () -> Bool
    private let writeAllSpaces: (Bool) -> Bool
    private let observers = ObserverBag()
    private let readLive: () -> Bool?
    private let writeLive: (Bool) -> Bool
    /// Nil hides the switch: the server isn't known to keep copies.
    private let readCopies: () -> CloudCopies.Setting?
    private let writeCopies: (Bool) -> Bool
    private let includeInCopies: ([NiruxCloud.Agent], Bool) -> Bool
    /// How many copies a server holds, and how many of them it was asked to remove.
    private let countCopies: (URL) -> (held: Int, toRemove: Int)
    private let readStarts: () -> Bool
    private let writeStarts: (Bool) -> Bool
    /// The check the last Connect started.
    private var check: Task<Void, Never>?

    private static let fieldWidth: CGFloat = 360
    private static let settingsFailure = "Nirux couldn’t write its settings file. Check the disk, then try again."

    init(
        keychain: any CloudTokenStore, readServer: @escaping () -> URL?, writeServer: @escaping (URL?) -> Bool,
        listTasks: @escaping ListTasks, openPage: @escaping (URL) -> Void, tasksOnline: @escaping (URL) -> Int = { _ in 0 },
        lastCheck: @escaping () -> CloudCheck? = { nil }, noteCheck: @escaping (CloudCheck) -> Void = { _ in },
        readAllSpaces: @escaping () -> Bool = { false }, writeAllSpaces: @escaping (Bool) -> Bool = { _ in true },
        readStarts: @escaping () -> Bool = { false }, writeStarts: @escaping (Bool) -> Bool = { _ in true },
        readCopies: @escaping () -> CloudCopies.Setting? = { nil }, writeCopies: @escaping (Bool) -> Bool = { _ in false },
        includeInCopies: @escaping ([NiruxCloud.Agent], Bool) -> Bool = { _, _ in false },
        countCopies: @escaping (URL) -> (held: Int, toRemove: Int) = { _ in (0, 0) },
        readLive: @escaping () -> Bool? = { nil }, writeLive: @escaping (Bool) -> Bool = { _ in false },
        devices: CloudDevicesSection? = nil
    ) {
        self.devices = devices
        self.keychain = keychain
        self.readServer = readServer
        self.writeServer = writeServer
        self.listTasks = listTasks
        self.openPage = openPage
        self.tasksOnline = tasksOnline
        self.lastCheck = lastCheck
        self.noteCheck = noteCheck
        self.readAllSpaces = readAllSpaces
        self.writeAllSpaces = writeAllSpaces
        self.readLive = readLive
        self.writeLive = writeLive
        self.readCopies = readCopies
        self.writeCopies = writeCopies
        self.includeInCopies = includeInCopies
        self.countCopies = countCopies
        self.readStarts = readStarts
        self.writeStarts = writeStarts
        super.init()
        let center = NotificationCenter.default
        observers.add(center.addObserver(forName: .liveScreenAvailabilityDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshLiveSharing()
                self?.onResize?()
            }
        }, on: center)
        observers.add(center.addObserver(forName: .cloudCopiesAvailabilityDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshCopies()
                self?.onResize?()
            }
        }, on: center)
    }

    /// "nirux.example.com": the address without its scheme.
    static func name(_ server: URL) -> String {
        NiruxCloud.name(server)
    }

    // MARK: - Actions

    /// Saves the address and the token typed, or the one in use (a new
    /// address takes it along), then lists the server's tasks with it.
    /// Nothing is written before the address and the token are whole. The
    /// address goes first, and back when the Keychain refuses the token: a
    /// token already there is never overwritten for nothing.
    func connect() {
        guard let server = NiruxCloud.serverURL(addressField.stringValue) else {
            return show("Enter the server’s https:// address (http:// only for a server on this Mac).")
        }
        let clientID = clientIDField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let clientSecret = clientSecretField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clientID.isEmpty == clientSecret.isEmpty else { return show("Enter both the Client ID and the Client Secret.") }
        let typed = clientID.isEmpty ? nil : NiruxCloud.ServiceToken(clientID: clientID, clientSecret: clientSecret)
        let previous = readServer()
        let found: NiruxCloud.ServiceToken?
        do {
            // Why: the one kept to have a former server's copies removed is that server's own.
            let kept = countCopies(server).held == 0 ? nil : try keychain.token(for: server)
            found = try typed ?? kept ?? previous.flatMap(keychain.token(for:)) ?? keychain.token(for: server)
        } catch {
            return keychainFailed(error, "read")
        }
        guard let token = found else { return show("Enter the Client ID and the Client Secret of the server’s service token.") }
        guard previous == server || writeServer(server) else { return show(Self.settingsFailure) }
        if typed != nil || previous != server {
            do {
                try keychain.save(token, for: server)
                onTokenSaved?()
            } catch {
                if previous != server { _ = writeServer(previous) }
                return keychainFailed(error, "save")
            }
        }
        let former = previous.flatMap { $0 != server && tasksOnline($0) == 0 ? $0 : nil }
        let note = former.map { former in
            let name = Self.name(former)
            guard countCopies(former).held == 0 else {
                devices?.forget(former)
                return "The Keychain keeps the token of \(name) until your sessions’ copies there are removed. "
            }
            return forget(former) ? "" : "The Keychain kept the token of \(name): delete “Nirux Cloud service token” for it in Keychain Access. "
        } ?? ""
        addressField.stringValue = server.absoluteString
        clientIDField.stringValue = ""
        clientSecretField.stringValue = ""
        showControls()
        devices?.serverChanged()
        startCheck(server, token, note: note, failure: "Saved, but ")
    }

    /// Forgets the address, then deletes its token, once the user says so.
    /// When the Keychain keeps the token, the address comes back, so
    /// Disconnect can try again.
    func disconnect() {
        guard let server = readServer() else { return }
        let online = tasksOnline(server)
        guard online == 0 else {
            return show("\(online == 1 ? "A task still runs" : "\(online) tasks still run") on \(Self.name(server)): "
                + "bring \(online == 1 ? "it" : "them") back with Resume Here before disconnecting.")
        }
        confirmDisconnect(server) { [weak self] confirmed in
            guard let self, confirmed else { return }
            guard self.writeServer(nil) else { return self.show(Self.settingsFailure) }
            self.check?.cancel()
            do {
                try self.keychain.delete(for: server)
            } catch {
                _ = self.writeServer(server)
                Self.log(error, "delete")
                return self.show("The Keychain didn’t delete the token: \(error.localizedDescription) \(Self.name(server)) stays connected; try again.")
            }
            let phonesKept = self.devices?.forget(server) == false
            self.addressField.stringValue = ""
            self.showControls()
            self.devices?.serverChanged()
            self.show("Disconnected: the token is no longer in the Keychain." + (phonesKept
                ? " The Keychain kept the phones’ token: delete “Nirux Cloud phones’ token” for it in Keychain Access." : ""))
        }
    }

    /// Checks the saved address and token again, saving nothing: after a
    /// change on Cloudflare's side, say.
    func test() {
        guard let server = readServer() else { return show("Enter the server’s address and its token, then Connect.") }
        let found: NiruxCloud.ServiceToken?
        do {
            found = try keychain.token(for: server)
        } catch {
            return keychainFailed(error, "read")
        }
        guard let token = found else { return show("No service token for \(Self.name(server)) in the Keychain: enter it, then Connect.") }
        startCheck(server, token, note: "", failure: "")
    }

    @objc func connectAction(_ sender: Any?) {
        connect()
    }

    @objc func testAction(_ sender: Any?) {
        test()
    }

    @objc func openAction(_ sender: Any?) {
        readServer().map(openPage)
    }

    @objc func disconnectAction(_ sender: Any?) {
        disconnect()
    }

    @objc func allSpacesAction(_ sender: NSButton) {
        guard writeAllSpaces(sender.state == .on) else {
            sender.state = readAllSpaces() ? .on : .off
            return show(Self.settingsFailure)
        }
    }

    @objc func liveAction(_ sender: NSButton) {
        if !writeLive(sender.state == .on) { show(Self.settingsFailure) }
        refreshLiveSharing()
    }

    func refreshLiveSharing() {
        let enabled = readLive()
        liveBox.state = enabled == true ? .on : .off
        liveBox.isHidden = enabled == nil
        liveHint.isHidden = liveBox.isHidden
    }

    @objc func copiesAction(_ sender: NSButton) {
        if !writeCopies(sender.state == .on) { show(Self.settingsFailure) }
        refreshCopies()
    }

    /// Answers for the agents the question on screen names.
    @objc func includeInCopiesAction(_ sender: NSButton) {
        guard let agents = readCopies()?.unasked, copiesQuestion.stringValue == Self.copiesQuestion(agents) else { return refreshCopies() }
        if !includeInCopies(agents, sender === includeButton) { show(Self.settingsFailure) }
        refreshCopies()
    }

    private static func copiesQuestion(_ agents: [NiruxCloud.Agent]) -> String {
        "You turned this on for Claude sessions: \(agents.names) sessions stay on this Mac. Include them too?"
    }

    private func refreshCopies() {
        let setting = readCopies(), covered = setting?.covered ?? [], declined = setting?.declined ?? [], unasked = setting?.unasked ?? []
        copiesBox.state = setting?.isOn == true ? .on : .off
        copiesBox.isHidden = setting == nil
        copiesHint.isHidden = copiesBox.isHidden
        copiesLabel.stringValue = "At each turn’s end, for the \(covered.names) sessions shared here: the conversation, secrets the agent read included, "
            + "Claude’s memory notes and the code origin lacks, committed or not. Files git ignores stay here. When you turn this off, close a "
            + "session or stop sharing it, Nirux asks the server to remove its copy."
            + (declined.isEmpty ? "" : " \(declined.names) sessions stay on this Mac: to include them, turn this off, then on.")
        copiesBox.setAccessibilityHelp(copiesLabel.stringValue)
        copiesQuestion.stringValue = Self.copiesQuestion(unasked)
        copiesChoice.isHidden = unasked.isEmpty
        let left = readServer().map { countCopies($0).toRemove } ?? 0
        copiesLeftLabel.stringValue = "The server hasn’t confirmed yet that it removed \(left == 1 ? "a copy" : "\(left) copies"). Nirux asks again until it does."
        copiesLeftHint.isHidden = left == 0
    }

    @objc func startsAction(_ sender: NSButton) {
        guard writeStarts(sender.state == .on) else {
            sender.state = readStarts() ? .on : .off
            return show(Self.settingsFailure)
        }
    }

    /// `note` comes first in what the check says; `failure` begins a failed one.
    private func startCheck(_ server: URL, _ token: NiruxCloud.ServiceToken, note: String, failure: String) {
        check?.cancel()
        show(note + "Checking \(Self.name(server))…")
        let (listTasks, noteCheck) = (listTasks, noteCheck)
        check = Task { [weak self] in
            let outcome: String
            do {
                let count = try await listTasks(server, token).count
                outcome = "Connected to \(Self.name(server)): "
                    + (count == 0 ? "no task there yet." : count == 1 ? "1 task there." : "\(count) tasks there.")
            } catch {
                outcome = failure + "\(Self.name(server)) didn’t list its tasks. " + NiruxCloud.diagnosis(of: error, server: server)
            }
            guard !Task.isCancelled else { return }
            noteCheck(CloudCheck(server: server, outcome: note + outcome))
            self?.show(note + outcome)
        }
    }

    private func askToDisconnect(_ server: URL, answer: @escaping (Bool) -> Void) {
        guard let window = view.window else { return answer(false) }
        let alert = NSAlert()
        alert.messageText = "Disconnect from \(Self.name(server))?"
        alert.informativeText = "Disconnecting deletes this Mac’s server and phone tokens from the Keychain. Paired phones keep access. "
            + "Cloudflare shows secrets only once. To reconnect, you’ll need the secrets or new tokens."
            + (countCopies(server).held == 0 ? "" : " The copies of your sessions stay on the server: to remove them, turn them off and wait before "
                + "disconnecting.")
        alert.addButton(withTitle: "Disconnect")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { answer($0 == .alertFirstButtonReturn) }
    }

    /// Deletes the token kept for `server`; false, logged, when the Keychain refuses.
    @discardableResult
    private func forget(_ server: URL) -> Bool {
        do {
            try keychain.delete(for: server)
            devices?.forget(server)
            return true
        } catch {
            Self.log(error, "delete")
            return false
        }
    }

    private func keychainFailed(_ error: Error, _ action: String) {
        Self.log(error, action)
        show("The Keychain didn’t \(action) the token: \(error.localizedDescription)")
    }

    /// Never the token: its server isn't named either.
    private static func log(_ error: Error, _ action: String) {
        let status = (error as? CloudTokenKeychain.Failure)?.status ?? 0
        NSLog("[Nirux] Nirux Cloud: the Keychain refused to %@ a service token: OSStatus %d", action, status)
    }

    // MARK: - Showing

    private func show(_ status: String) {
        statusLabel.stringValue = status
        onResize?()
    }

    /// The buttons and placeholders for the server saved.
    private func showControls() {
        let server = readServer()
        let saved = server.map(keychain.hasToken(for:)) == true
        clientIDField.placeholderString = saved ? "Saved in the Keychain" : "1a2b3c4d5e.access"
        clientSecretField.placeholderString = saved ? "Saved in the Keychain" : nil
        openButton.isEnabled = server != nil
        testButton.isEnabled = saved
        disconnectButton.isEnabled = server != nil
        startsBox.isEnabled = server != nil
        startsBox.state = readStarts() ? .on : .off
        refreshCopies()
        refreshLiveSharing()
    }

    private func build() -> NSView {
        addressField.placeholderString = "https://nirux.example.com"
        let server = readServer()
        addressField.stringValue = server?.absoluteString ?? ""
        let rows: [(String, NSTextField)] = [("Server", addressField), ("Client ID", clientIDField), ("Client Secret", clientSecretField)]
        let grid = NSGridView(views: rows.map { title, field in
            let label = NSTextField(labelWithString: title)
            field.setAccessibilityTitleUIElement(label)
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: Self.fieldWidth).isActive = true
            return [label, field]
        })
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.columnSpacing = 8
        grid.rowSpacing = 8
        let actions: [(NSButton, Selector)] = [
            (connectButton, #selector(connectAction(_:))), (testButton, #selector(testAction(_:))),
            (openButton, #selector(openAction(_:))), (disconnectButton, #selector(disconnectAction(_:)))
        ]
        for (button, action) in actions {
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
        }
        let buttons = NSStackView(views: actions.map(\.0))
        buttons.spacing = 8
        showControls()
        allSpacesBox.state = readAllSpaces() ? .on : .off
        statusLabel.stringValue = server.map { server in
            lastCheck().flatMap { $0.server == server ? $0.outcome : nil } ?? (keychain.hasToken(for: server)
                ? "Saved: \(Self.name(server)), with its token in the Keychain."
                : "No service token for \(Self.name(server)) in the Keychain: enter it, then Connect.")
        } ?? "Not connected."
        return SettingsForm.pane([
            [
                SettingsForm.header("Nirux Cloud"),
                SettingsForm.hint(
                    "Run tasks on your server while your Mac sleeps. Sign in through Cloudflare Access in your browser."
                ),
                SettingsForm.hint(
                    "For this Mac, create a token in Zero Trust › Access › Service credentials. Add it to the server’s Service "
                        + "Auth policy. Enter its ID and secret below."
                )
            ],
            [
                grid,
                SettingsForm.hint(
                    "Connect saves the token in your login Keychain and lists tasks over HTTPS (HTTP only on this Mac). "
                        + "Leave both fields blank to reuse the saved token, even on a different server."
                ),
                buttons, statusLabel
            ],
            devices?.views ?? [],
            [
                allSpacesBox,
                SettingsForm.hint(
                    "Share Claude, Codex and Antigravity tasks in every space. Turn off to choose per space. Agent profiles, Lead cards and "
                        + "Lead threads each need separate approval in Space Settings › Defaults.",
                    under: allSpacesBox
                ),
                startsBox,
                SettingsForm.hint(
                    "In the spaces shared here, with Claude or Codex and this Mac’s usual permissions. Nirux must be open and the Mac awake. "
                        + "Another server needs its own approval.",
                    under: startsBox
                ),
                copiesBox, copiesHint, copiesChoice, copiesLeftHint,
                liveBox, liveHint
            ],
            [
                SettingsForm.hint(
                    "Test Connection lists tasks again. Tasks stay local until shared or sent."
                ),
                SettingsForm.hint(
                    "⌘P › Send Task Online… transfers Claude’s code and conversation. Choose Resume Here on the task to bring "
                        + "it back."
                )
            ]
        ])
    }
}

/// What the last Connect found on a server.
struct CloudCheck: Equatable {
    let server: URL
    let outcome: String
}
