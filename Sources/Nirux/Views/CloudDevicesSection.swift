import AppKit

/// Settings › Nirux Cloud › Devices: the phones' service token, Pair
/// iPhone…, and the phones paired with the server, each with Remove…. A
/// phone gets in with a token of its own, never the Mac's: its QR code
/// carries the phones' one, which stays in the Keychain like the Mac's. The
/// list asks the server only while the pane shows.
@MainActor
final class CloudDevicesSection: NSObject {
    typealias Connect = @Sendable (URL, NiruxCloud.ServiceToken) -> NiruxCloudClient

    let phoneIDField = NSTextField()
    let phoneSecretField = NSSecureTextField()
    let saveButton = NSButton(title: "Save", target: nil, action: nil)
    static let pairTitle = "Pair iPhone…"
    let addButton = NSButton(title: CloudDevicesSection.pairTitle, target: nil, action: nil)
    let list = DeviceList()
    let statusLabel = SettingsForm.hint("")
    private(set) lazy var views = build()
    /// The section changed height: the window fits the pane again.
    var onResize: (() -> Void)?
    /// Asks before Remove…; tests answer for the user.
    lazy var confirmRemove: (NSAlert, @escaping (Bool) -> Void) -> Void = { [weak self] alert, answer in
        guard let window = self?.list.window else { return answer(false) }
        alert.beginSheetModal(for: window) { answer($0 == .alertFirstButtonReturn) }
    }
    /// Shows the pairing sheet, false when no window shows the pane; tests keep it off screen.
    lazy var present: (DevicePairingSheet) -> Bool = { [weak self] sheet in
        guard let window = self?.list.window else { return false }
        window.beginSheet(sheet.panel)
        return true
    }
    private(set) var sheet: DevicePairingSheet?
    private struct Pairings {
        let server: URL
        let devices: [NiruxCloud.Device]
    }

    private var displayed: Pairings?
    var paired: [NiruxCloud.Device] { displayed?.devices ?? [] }

    private let phones: any CloudTokenStore
    private let macs: any CloudTokenStore
    private let readServer: () -> URL?
    private let connect: Connect
    /// The list's request, which a newer one replaces; Save's and Remove's run to their end.
    private var listing: Task<Void, Never>?

    init(phones: any CloudTokenStore, macs: any CloudTokenStore, readServer: @escaping () -> URL?, connect: @escaping Connect) {
        self.phones = phones
        self.macs = macs
        self.readServer = readServer
        self.connect = connect
        super.init()
    }

    struct Unready: LocalizedError {
        let errorDescription: String?
    }

    /// The Mac's own client, once a server and its token are saved.
    private func client(for server: URL?) throws -> NiruxCloudClient {
        guard let server else {
            throw Unready(errorDescription: "Connect to your server first: phones pair with the server this Mac uses.")
        }
        let token: NiruxCloud.ServiceToken?
        do {
            token = try macs.token(for: server)
        } catch {
            throw Unready(errorDescription: "The Keychain didn’t read this Mac’s token: \(error.localizedDescription)")
        }
        guard let token else {
            throw Unready(errorDescription: "No service token for \(NiruxCloud.name(server)) in the Keychain: enter it above, then Connect.")
        }
        return connect(server, token)
    }

    /// Connect or Disconnect above changed the server: its controls and phones.
    func serverChanged() {
        render(nil, status: "")
        showControls()
        refresh()
    }

    /// Deletes the phones' token kept for `server`; false when the Keychain refuses.
    @discardableResult
    func forget(_ server: URL) -> Bool {
        (try? phones.delete(for: server)) != nil
    }

    // MARK: - Actions

    /// Saves the phones' token, then asks the server with it, as a phone would.
    func savePhonesToken() {
        guard let server = readServer() else { return show("Connect to your server first.") }
        let clientID = phoneIDField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let clientSecret = phoneSecretField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientID.isEmpty, !clientSecret.isEmpty else { return show("Enter both the phones’ Client ID and Client Secret.") }
        guard clientID != (try? macs.token(for: server))?.clientID else {
            return show("That is this Mac’s token. Phones need a token of their own, so a QR code never carries the Mac’s.")
        }
        let token = NiruxCloud.ServiceToken(clientID: clientID, clientSecret: clientSecret)
        do {
            try phones.save(token, for: server)
        } catch {
            return show("The Keychain didn’t save the phones’ token: \(error.localizedDescription)")
        }
        phoneIDField.stringValue = ""
        phoneSecretField.stringValue = ""
        showControls()
        ask { [connect] in
            let phones = try await connect(server, token).phones()
            return phones.obstacle(server) ?? "Saved: phones get through to \(NiruxCloud.name(server))."
        } failure: { "Saved, but phones don’t get through yet. " + $0 }
    }

    /// Opens the pairing sheet, once the server, the Mac's token and the
    /// phones' are saved; one at a time.
    func addDevice() {
        guard sheet == nil else { return }
        let client: NiruxCloudClient
        do {
            client = try self.client(for: readServer())
        } catch {
            return show(error.localizedDescription)
        }
        let server = client.server
        let token: NiruxCloud.ServiceToken?
        do {
            token = try phones.token(for: server)
        } catch {
            return show("The Keychain didn’t read the phones’ token: \(error.localizedDescription)")
        }
        guard let phonesToken = token else { return show("Enter the phones’ Client ID and Client Secret first, then Save.") }
        let sheet = DevicePairingSheet(client: client, phones: connect(server, phonesToken))
        sheet.onClose = { [weak self] in self?.sheet = nil }
        sheet.onRefresh = { [weak self] in
            guard let self, self.list.window != nil, self.readServer() == server else { return }
            self.refresh()
        }
        guard present(sheet) else { return NSSound.beep() }
        self.sheet = sheet
        sheet.start()
    }

    /// Lists the phones paired with the server, under `said` when the last request said something.
    func refresh(saying said: String = "") {
        listing?.cancel()
        guard let server = readServer() else { return render(nil, status: said) }
        let client: NiruxCloudClient
        do {
            client = try self.client(for: server)
        } catch {
            return render(nil, status: said.isEmpty ? error.localizedDescription : said)
        }
        listing = Task { [weak self] in
            let found: (paired: [NiruxCloud.Device], status: String)
            do {
                if let obstacle = try await client.phones().obstacle(client.server) {
                    found = ([], obstacle)
                } else {
                    let paired = try await client.devices().filter { $0.state == .approved }
                    found = (paired, paired.isEmpty ? "No phone paired yet." : "")
                }
            } catch {
                found = ([], "Nirux couldn’t list the phones. " + NiruxCloud.diagnosis(of: error, server: client.server))
            }
            guard !Task.isCancelled, let self, readServer() == client.server else { return }
            render(Pairings(server: client.server, devices: found.paired), status: said.isEmpty ? found.status : said)
        }
    }

    @objc func removeAction(_ sender: NSButton) {
        guard let server = displayed?.server, server == readServer(), sender.isDescendant(of: list),
              let device = paired.first(where: { $0.id == sender.identifier?.rawValue }) else { return }
        let name = label(for: device)
        let alert = NSAlert()
        alert.messageText = "Remove “\(name)” from \(NiruxCloud.name(server))?"
        alert.informativeText = "Access to all spaces on this server ends immediately. Pair again with a new QR code to restore it."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        confirmRemove(alert) { [weak self] confirmed in
            guard confirmed, let self, server == readServer(), sender.isDescendant(of: list) else { return }
            let client: NiruxCloudClient
            do {
                client = try self.client(for: server)
            } catch {
                return self.show(error.localizedDescription)
            }
            self.ask {
                _ = try await client.removeDevice(device.id)
                return ""
            } failure: { "\(name) wasn’t removed. " + $0 }
        }
    }

    @objc func saveAction(_ sender: Any?) { savePhonesToken() }
    @objc func addAction(_ sender: Any?) { addDevice() }

    /// A request that runs to its end, never cancelled; then the list again, under what it said.
    private func ask(_ request: @escaping @Sendable () async throws -> String, failure: @escaping (String) -> String) {
        guard let server = readServer() else { return show("Connect to your server first.") }
        Task { [weak self] in
            let said: String
            do {
                said = try await request()
            } catch {
                said = failure(NiruxCloud.diagnosis(of: error, server: server))
            }
            self?.refresh(saying: said)
        }
    }

    // MARK: - Showing

    private func label(for device: NiruxCloud.Device) -> String {
        let duplicate = paired.contains { $0.id != device.id && $0.pairingName == device.pairingName }
        return duplicate ? device.leadLabel : device.pairingName
    }

    private func show(_ status: String) {
        statusLabel.stringValue = status
        onResize?()
    }

    private func render(_ pairings: Pairings?, status: String) {
        displayed = pairings
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for device in paired {
            let name = label(for: device)
            let since = device.approvedAt.flatMap(DevicePairingSheet.date).map {
                " · paired " + $0.formatted(date: .abbreviated, time: .omitted)
            } ?? ""
            let remove = NSButton(title: "Remove…", target: self, action: #selector(removeAction(_:)))
            remove.bezelStyle = .rounded
            remove.controlSize = .small
            remove.identifier = NSUserInterfaceItemIdentifier(device.id)
            remove.setAccessibilityLabel("Remove \(name)")
            let title = NSTextField(wrappingLabelWithString: name + since)
            title.preferredMaxLayoutWidth = 390
            let row = NSStackView(views: [title, remove])
            row.spacing = 8
            list.addArrangedSubview(row)
        }
        show(status)
    }

    private func showControls() {
        let saved = readServer().map(phones.hasToken(for:)) == true
        phoneIDField.placeholderString = saved ? "Saved in the Keychain" : "9f8e7d6c5b.access"
        phoneSecretField.placeholderString = saved ? "Saved in the Keychain" : nil
        addButton.isEnabled = readServer() != nil
    }

    private func build() -> [NSView] {
        let rows: [(String, NSTextField)] = [("Phones’ Client ID", phoneIDField), ("Phones’ Client Secret", phoneSecretField)]
        let grid = NSGridView(views: rows.map { title, field in
            let label = NSTextField(labelWithString: title)
            field.setAccessibilityTitleUIElement(label)
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 300).isActive = true
            return [label, field]
        })
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.columnSpacing = 8
        grid.rowSpacing = 8
        for (button, action) in [(saveButton, #selector(saveAction(_:))), (addButton, #selector(addAction(_:)))] {
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
        }
        let buttons = NSStackView(views: [saveButton, addButton])
        buttons.spacing = 8
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 6
        list.onShow = { [weak self] in self?.refresh() }
        showControls()
        return [
            SettingsForm.header("Devices"),
            SettingsForm.hint(
                "Use a separate phone token, never this Mac’s. Add it to the same Service Auth policy and configure it on "
                    + "the server (deploy/README.md, Phones). This pane requests the paired phones list."
            ),
            grid, buttons,
            SettingsForm.hint(
                "Pairing lets an iPhone view and answer shared tasks. Share the Lead thread separately in Space Settings › Defaults."
            ),
            list, statusLabel
        ]
    }
}

/// The paired phones' rows: they ask the server each time the pane comes on screen.
final class DeviceList: NSStackView {
    var onShow: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { onShow?() }
    }
}
