import AppKit
import CoreImage.CIFilterBuiltins

/// Add a Device…: a sheet on Settings that asks the server for a pairing,
/// shows it as a QR code for the iPhone, then, once a phone claims it, the
/// code both screens show with Allow and Deny (nirux-cloud's
/// specs/Pairing.tla). Closing it before Allow cancels the pairing.
@MainActor
final class DevicePairingSheet: NSObject {
    enum Stage: Equatable {
        case asking
        case showing(NiruxCloud.PairingCode, expiresAt: Date)
        case claimed(NiruxCloud.Device)
        case paired(String)
        case denied
        /// Expired, or removed from another screen.
        case ended
        case failed(String)

        /// Whether the server still holds a pairing that closing cancels.
        var isOpen: Bool {
            switch self {
            case .asking, .showing, .claimed: true
            case .paired, .denied, .ended, .failed: false
            }
        }
    }

    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 460), styleMask: [.titled], backing: .buffered, defer: true)
    let titleLabel = NSTextField(labelWithString: "")
    let detailLabel = NSTextField(wrappingLabelWithString: "")
    let codeLabel = NSTextField(labelWithString: "")
    let qrView = NSImageView()
    let allowButton = NSButton(title: "Allow", target: nil, action: nil)
    let denyButton = NSButton(title: "Deny", target: nil, action: nil)
    let againButton = NSButton(title: "Show a New Code", target: nil, action: nil)
    let closeButton = NSButton(title: "Cancel", target: nil, action: nil)
    /// The sheet closed: Settings lists the phones again.
    var onClose: (() -> Void)?

    private let client: NiruxCloudClient
    private let phones: NiruxCloud.ServiceToken
    private var pairing: String?
    private var watch: Task<Void, Never>?
    /// Allow's or Deny's answer is on its way: closing leaves the pairing to it.
    private var settling = false
    /// The QR code shown, made once per pairing.
    private var qr: (url: URL, image: NSImage?)?
    private(set) var stage: Stage = .asking {
        didSet { show() }
    }

    init(client: NiruxCloudClient, phones: NiruxCloud.ServiceToken) {
        self.client = client
        self.phones = phones
        super.init()
        build()
    }

    /// Asks for a pairing and follows it until it settles.
    func start() {
        watch?.cancel()
        cancelOpenPairing()
        pairing = nil
        stage = .asking
        watch = Task { [weak self] in await self?.follow() }
    }

    func allow() {
        guard case .claimed(let device) = stage, let code = device.code else { return }
        settle(device.id) { try await $0.approveDevice(device.id, code: code) }
    }

    func deny() {
        guard case .claimed(let device) = stage else { return }
        settle(device.id) { try await $0.denyDevice(device.id) }
    }

    /// Ends the sheet; a pairing still open on the server is cancelled.
    func close() {
        watch?.cancel()
        cancelOpenPairing()
        panel.sheetParent?.endSheet(panel)
        onClose?()
    }

    private func cancelOpenPairing() {
        guard stage.isOpen, !settling, let pairing else { return }
        remove(pairing)
    }

    /// Asks for a pairing, when the server pairs phones, then follows it.
    private func follow() async {
        let offer: NiruxCloud.DeviceOffer
        do {
            if let obstacle = try await client.phones().obstacle(client.server) {
                if !Task.isCancelled { stage = .failed(obstacle) }
                return
            }
            offer = try await client.offerDevice()
        } catch {
            if !Task.isCancelled { stage = .failed(NiruxCloud.diagnosis(of: error, server: client.server)) }
            return
        }
        guard !Task.isCancelled else { return remove(offer.id) }
        pairing = offer.id
        let code = NiruxCloud.PairingCode(server: client.server, device: offer.id, secret: offer.secret, token: phones)
        let expiresAt = Self.date(offer.expiresAt) ?? Date().addingTimeInterval(120)
        stage = .showing(code, expiresAt: expiresAt)
        await poll(offer.id, until: expiresAt)
    }

    /// Reads where the pairing stands each second until it settles. A read
    /// that fails is asked again until the pairing would have expired anyway;
    /// one the server no longer has has ended.
    private func poll(_ id: String, until expiry: Date) async {
        var ends = expiry
        while stage.isOpen, (try? await Task.sleep(for: .seconds(1))) != nil {
            let device: NiruxCloud.Device
            do {
                device = try await client.device(id)
            } catch {
                guard !Task.isCancelled else { return }
                if case .answered(404, _)? = error as? NiruxCloudClient.Failure {
                    stage = .ended
                } else if ends.timeIntervalSinceNow > 0 {
                    show()
                } else {
                    cancelOpenPairing()
                    stage = .failed(NiruxCloud.diagnosis(of: error, server: client.server))
                }
                continue
            }
            guard !Task.isCancelled else { return }
            ends = Self.date(device.expiresAt) ?? ends
            apply(device)
        }
    }

    /// Allow or Deny: the poll stops, so only the server moves the sheet on.
    /// When the answer fails, the pairing is read again: the server may have
    /// taken it, or the claim expired meanwhile; a claim still waiting ends.
    /// When the read fails too, the sheet follows the pairing again.
    private func settle(_ id: String, _ answer: @escaping @Sendable (NiruxCloudClient) async throws -> NiruxCloud.Device) {
        watch?.cancel()
        settling = true
        allowButton.isEnabled = false
        denyButton.isEnabled = false
        Task { [weak self, client] in
            let failure: String?
            let now: NiruxCloud.Device?
            do {
                (now, failure) = (try await answer(client), nil)
            } catch {
                (now, failure) = (try? await client.device(id), NiruxCloud.diagnosis(of: error, server: client.server))
            }
            guard let self else { return }
            self.settling = false
            guard let failure else {
                if let now { self.apply(now) }
                return
            }
            if let now, now.state != .claimed { return self.apply(now) }
            guard now == nil, case .claimed(let device) = self.stage else {
                self.cancelOpenPairing()
                return self.stage = .failed(failure)
            }
            self.show()
            self.watch = Task { [weak self] in await self?.poll(id, until: Self.date(device.expiresAt) ?? Date()) }
        }
    }

    private func remove(_ id: String) {
        Task { [client] in _ = try? await client.removeDevice(id) }
    }

    /// Where the server says the pairing stands; a claim keeps the code it
    /// showed first, and a pairing settled stays so.
    private func apply(_ device: NiruxCloud.Device) {
        guard stage.isOpen else { return }
        switch device.state {
        case .offered: show()
        case .claimed: if case .claimed = stage {} else if device.code != nil { stage = .claimed(device) }
        case .approved: stage = .paired(device.name ?? "Your phone")
        case .denied: stage = .denied
        case .expired, .revoked: stage = .ended
        }
    }

    static func date(_ iso: String) -> Date? {
        let reader = ISO8601DateFormatter()
        reader.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = reader.date(from: iso) { return date }
        reader.formatOptions = [.withInternetDateTime]
        return reader.date(from: iso)
    }

    /// Black on white at eight pixels a module, whatever the appearance.
    static func qrImage(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let representation = NSCIImageRep(ciImage: output)
        let image = NSImage(size: representation.size)
        image.addRepresentation(representation)
        return image
    }

    // MARK: - Showing

    private func show() {
        let (title, detail): (String, String)
        var code = ""
        var buttons: (allow: Bool, again: Bool, close: String) = (false, false, "Cancel")
        var shown: NSImage?
        switch stage {
        case .asking:
            (title, detail) = ("Add a Device", "Asking \(NiruxCloud.name(client.server)) for a pairing…")
        case .showing(let pairing, let expiresAt):
            if qr?.url != pairing.url { qr = (pairing.url, Self.qrImage(pairing.url.absoluteString)) }
            shown = qr?.image
            let left = max(0, Int(expiresAt.timeIntervalSinceNow.rounded()))
            (title, detail) = (
                "Scan with your iPhone",
                "Open Nirux on your iPhone, tap Scan the Code, and scan this code there: never with another app. "
                    + "It works once, for \(left / 60):\(String(format: "%02d", left % 60)) more."
            )
        case .claimed(let device):
            code = device.code.map { "\($0.prefix(3)) \($0.dropFirst(3))" } ?? ""
            (title, detail) = (
                "“\(device.name ?? "A phone")” wants to pair",
                "Allow it only if your iPhone shows the same code. It can then follow and answer your tasks on "
                    + "\(NiruxCloud.name(client.server)), until you remove it here."
            )
            buttons.allow = true
        case .paired(let name):
            (title, detail) = ("Paired", "\(name) can now reach \(NiruxCloud.name(client.server)).")
            buttons.close = "Done"
        case .denied:
            (title, detail) = ("Denied", "That phone didn’t pair. The code it scanned no longer works.")
            buttons = (false, true, "Close")
        case .ended:
            (title, detail) = ("The pairing ended", "No phone was allowed in time, or the pairing was removed: show a new code to try again.")
            buttons = (false, true, "Close")
        case .failed(let reason):
            (title, detail) = ("Pairing failed", reason)
            buttons = (false, true, "Close")
        }
        titleLabel.stringValue = title
        detailLabel.stringValue = detail
        codeLabel.stringValue = code
        codeLabel.isHidden = code.isEmpty
        qrView.image = shown
        qrView.superview?.isHidden = shown == nil
        allowButton.isHidden = !buttons.allow
        denyButton.isHidden = !buttons.allow
        allowButton.isEnabled = buttons.allow
        denyButton.isEnabled = buttons.allow
        againButton.isHidden = !buttons.again
        closeButton.title = buttons.close
    }

    private func build() {
        titleLabel.font = Theme.Font.display
        detailLabel.alignment = .center
        detailLabel.preferredMaxLayoutWidth = 340
        codeLabel.font = Theme.Font.pairingCode
        qrView.imageScaling = .scaleProportionallyUpOrDown
        qrView.setAccessibilityLabel("Pairing QR code")
        let card = NSView()
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor.white.cgColor
        card.layer?.cornerRadius = Theme.Radius.panel
        qrView.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(qrView)
        NSLayoutConstraint.activate([
            qrView.widthAnchor.constraint(equalToConstant: 220), qrView.heightAnchor.constraint(equalToConstant: 220),
            qrView.centerXAnchor.constraint(equalTo: card.centerXAnchor), qrView.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            card.widthAnchor.constraint(equalToConstant: 252), card.heightAnchor.constraint(equalToConstant: 252)
        ])
        let actions: [(NSButton, Selector)] = [
            (denyButton, #selector(denyAction(_:))), (allowButton, #selector(allowAction(_:))),
            (againButton, #selector(againAction(_:))), (closeButton, #selector(closeAction(_:)))
        ]
        for (button, action) in actions {
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
        }
        closeButton.keyEquivalent = "\u{1b}"
        let buttons = NSStackView(views: [closeButton, againButton, denyButton, allowButton])
        buttons.spacing = 8
        let stack = NSStackView(views: [titleLabel, card, codeLabel, detailLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 20, right: 24)
        panel.contentView = stack
        show()
    }

    @objc private func allowAction(_ sender: Any?) { allow() }
    @objc private func denyAction(_ sender: Any?) { deny() }
    @objc private func againAction(_ sender: Any?) { start() }
    @objc private func closeAction(_ sender: Any?) { close() }
}
