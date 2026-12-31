import AppKit
import NiruxCore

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
    /// Their token was saved, or a pairing sheet closed.
    var onPhonesChanged: (() -> Void)?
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
    var screens: LiveScreenAccess?
    var canShareScreen: () -> Bool = { false }
    var screenServer: (URL) -> Void = { _ in }
    private var screenCode: NSAlert?
    private var expiration: Task<Void, Never>?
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
        closeScreenCode()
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
        onPhonesChanged?()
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
            self?.onPhonesChanged?()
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
            if found.paired.contains(where: { $0.screenKey != nil }) { screenServer(client.server) }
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
            self.closeScreenCode()
            try? self.screens?.remove(device.id, on: server)
            self.ask {
                _ = try await client.removeDevice(device.id)
                return ""
            } failure: { "\(name) wasn’t removed. " + $0 }
        }
    }

    func closeScreenCode() {
        expiration?.cancel()
        expiration = nil
        guard let alert = screenCode else { return }
        screenCode = nil
        alert.accessoryView = nil
        alert.window.sheetParent?.endSheet(alert.window, returnCode: .cancel)
    }

    @objc private func screenAction(_ sender: NSButton) {
        guard let window = list.window, screenCode == nil, let screens,
              let server = displayed?.server, server == readServer(), screens.server == server,
              let device = paired.first(where: { $0.id == sender.identifier?.rawValue }) else { return }
        let existing = screens.grants[device.id]
        let alert = NSAlert()
        alert.messageText = "Live text for “\(label(for: device))”"
        alert.informativeText = "Only link an iPhone you control. Live text may contain secrets. A new code replaces this iPhone’s previous link."
        let allow = alert.addButton(withTitle: "Show Code")
        allow.isEnabled = canShareScreen()
        if !allow.isEnabled { alert.informativeText += " Turn on live text sharing first." }
        alert.addButton(withTitle: "Cancel")
        if existing != nil { alert.addButton(withTitle: "Remove Live Access") }
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard let self, server == readServer(), screens.server == server, paired.contains(device),
                  screens.grants[device.id]?.channel == existing?.channel else { return }
            if answer == .alertThirdButtonReturn {
                do {
                    try screens.remove(device.id, on: server)
                    refresh(saying: "Live access removed. This iPhone is still paired.")
                } catch { render(displayed, status: "") }
            } else if answer == .alertFirstButtonReturn, canShareScreen(), let grant = screens.offer(device, now: Date()) {
                showCode(grant, for: device, in: window)
            }
        }
    }

    private func showCode(_ grant: LiveScreenGrant, for device: NiruxCloud.Device, in window: NSWindow) {
        guard let text = try? grant.code(), let image = DevicePairingSheet.qrImage(text) else { return show("Couldn’t create a live text code.") }
        let alert = NSAlert()
        alert.messageText = "Scan with “\(label(for: device))”"
        alert.informativeText = "On this iPhone, choose Add a Nirux and scan this code. Choose Allow here to get the six digits to enter on the iPhone. The code expires in two minutes."
        let qr = NSImageView(image: image)
        qr.imageScaling = .scaleProportionallyUpOrDown
        qr.frame = NSRect(x: 0, y: 0, width: 300, height: 300)
        qr.setAccessibilityLabel("Live text QR code")
        alert.accessoryView = qr
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Cancel")
        screenCode = alert
        let expires = ContinuousClock.now + .seconds(120)
        expiration = Task { [weak self, weak alert] in
            try? await Task.sleep(until: expires, clock: .continuous)
            if !Task.isCancelled, self?.screenCode === alert { self?.closeScreenCode() }
        }
        alert.beginSheetModal(for: window) { [weak self, weak alert] answer in
            guard let self, let alert, screenCode === alert else { return }
            expiration?.cancel()
            screenCode = nil
            alert.accessoryView = nil
            guard answer == .alertFirstButtonReturn, canShareScreen(), .now < expires,
                  grant.server == readServer(), paired.contains(device), let screens else { return }
            do {
                try screens.confirm(grant, for: device)
                let approved = NSAlert()
                approved.messageText = grant.approvalCode
                approved.informativeText = "Live text allowed. Enter these digits on the iPhone before the code expires."
                approved.addButton(withTitle: "Done")
                approved.beginSheetModal(for: window)
                refresh(saying: "Live text allowed.")
            } catch { show("The Keychain couldn’t save this link. Scan a new code.") }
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

    @objc private func retryScreenRemoval() {
        guard let screens, screens.server == readServer() else { return }
        do {
            try screens.retryRemoval()
            render(displayed, status: "Live access removed.")
        } catch { render(displayed, status: "") }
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
            if device.screenKey != nil, let screens, screens.installation != nil, screens.server == pairings?.server {
                let button = NSButton(title: "Live Text…", target: self, action: #selector(screenAction(_:)))
                button.identifier = remove.identifier
                button.bezelStyle = .rounded
                button.controlSize = .small
                button.setAccessibilityLabel("Live text for \(name)")
                row.insertArrangedSubview(button, at: 1)
                title.preferredMaxLayoutWidth = 270
            }
            row.spacing = 8
            list.addArrangedSubview(row)
        }
        if let screens, screens.server == pairings?.server, screens.removalPending {
            list.addArrangedSubview(NSButton(title: "Retry Live Access Removal", target: self, action: #selector(retryScreenRemoval)))
            show([status, "Live access stopped here. The Keychain couldn’t remove the link. Retry before restarting."].filter { !$0.isEmpty }.joined(separator: " "))
        } else {
            show(status)
        }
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
