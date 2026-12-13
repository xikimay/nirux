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
        /// `note`: why Allow or Deny didn't reach the server, when it didn't.
        case claimed(NiruxCloud.Device, note: String?)
        /// Allow or Deny went out; the server hasn't settled the pairing yet.
        /// `failure`: why the answer got no reply, when it got none.
        case answered(NiruxCloud.Device, failure: String?)
        /// Allow or Deny went out, and the server couldn't be read until the
        /// claim's expiry: what it took is unknown.
        case unanswered(String)
        case paired(String)
        case denied
        /// Expired, or removed from another screen.
        case ended
        case failed(String)

        /// Whether the server may still move the pairing on.
        var isOpen: Bool {
            switch self {
            case .asking, .showing, .claimed, .answered: true
            case .unanswered, .paired, .denied, .ended, .failed: false
            }
        }

        /// Whether closing cancels the pairing: not once Allow or Deny went
        /// out, which the server may have taken.
        var cancels: Bool {
            switch self {
            case .asking, .showing, .claimed: true
            case .answered, .unanswered, .paired, .denied, .ended, .failed: false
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
    var onClose: (() -> Void)?
    /// Close can list the phones before an answer reaches the server.
    var onRefresh: (() -> Void)?

    private let client: NiruxCloudClient
    /// The server as phones reach it, with the token the QR code hands them.
    private let phones: NiruxCloudClient
    private var pairing: String?
    private var watch: Task<Void, Never>?
    /// The QR code shown, made once per pairing.
    private var qr: (url: URL, image: NSImage?)?
    private(set) var stage: Stage = .asking {
        didSet { show() }
    }

    init(client: NiruxCloudClient, phones: NiruxCloudClient) {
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
        guard case .claimed(let device, _) = stage, let code = device.code else { return }
        settle(device) { try await $0.approveDevice(device.id, code: code) }
    }

    func deny() {
        guard case .claimed(let device, _) = stage else { return }
        settle(device) { try await $0.denyDevice(device.id) }
    }

    /// Ends the sheet; a pairing still open on the server is cancelled.
    func close() {
        watch?.cancel()
        cancelOpenPairing()
        panel.sheetParent?.endSheet(panel)
        onClose?()
        onRefresh?()
    }

    private func cancelOpenPairing() {
        guard stage.cancels, let pairing else { return }
        remove(pairing)
    }

    /// Asks for a pairing, when phones get through to the server, then follows it.
    private func follow() async {
        do {
            if let obstacle = try await phones.phones().obstacle(client.server) {
                if !Task.isCancelled { stage = .failed(obstacle) }
                return
            }
        } catch {
            if !Task.isCancelled { stage = .failed("Phones don’t get through yet. " + NiruxCloud.diagnosis(of: error, server: client.server)) }
            return
        }
        let offer: NiruxCloud.DeviceOffer
        do {
            offer = try await client.offerDevice()
        } catch {
            if !Task.isCancelled { stage = .failed(NiruxCloud.diagnosis(of: error, server: client.server)) }
            return
        }
        guard !Task.isCancelled else { return remove(offer.id) }
        pairing = offer.id
        let code = NiruxCloud.PairingCode(server: client.server, device: offer.id, secret: offer.secret, token: phones.token)
        let expiresAt = Self.date(offer.expiresAt) ?? Date().addingTimeInterval(120)
        stage = .showing(code, expiresAt: expiresAt)
        await poll(offer.id, until: expiresAt)
    }

    /// Reads where the pairing stands each second until it settles. A read
    /// that fails is asked again until the pairing would have expired anyway,
    /// then left to the server; one the server says it no longer has has ended.
    private func poll(_ id: String, until expiry: Date) async {
        var ends = expiry
        while stage.isOpen, (try? await Task.sleep(for: .seconds(1))) != nil {
            let device: NiruxCloud.Device
            do {
                device = try await client.device(id)
            } catch {
                guard !Task.isCancelled else { return }
                if error as? NiruxCloudClient.Failure == .answered(status: 404, reason: "device not found") {
                    stage = .ended
                } else if ends.timeIntervalSinceNow > 0 {
                    show()
                } else if case .answered = stage {
                    stage = .unanswered(NiruxCloud.diagnosis(of: error, server: client.server))
                } else {
                    stage = .failed(NiruxCloud.diagnosis(of: error, server: client.server))
                }
                continue
            }
            guard !Task.isCancelled else { return }
            ends = Self.date(device.expiresAt) ?? ends
            apply(device)
        }
    }

    /// Allow or Deny, sent whether or not the sheet stays open. One that
    /// didn't reach the server can be asked again; one the API refused, on a
    /// claim still waiting, ends it, so the phone can scan a new code; any
    /// other may still land, so only the server settles it. Until it does,
    /// or the claim expires, the sheet follows the pairing.
    private func settle(_ device: NiruxCloud.Device, _ answer: @escaping @Sendable (NiruxCloudClient) async throws -> NiruxCloud.Device) {
        watch?.cancel()
        stage = .answered(device, failure: nil)
        let sent = Task { [client] in try await answer(client) }
        watch = Task { [weak self, client, onRefresh] in
            let now: NiruxCloud.Device?
            let failure: Error?
            do {
                (now, failure) = (try await sent.value, nil)
            } catch {
                now = Task.isCancelled ? nil : try? await client.device(device.id)
                failure = error
            }
            guard !Task.isCancelled else {
                onRefresh?()
                return
            }
            guard let self else { return }
            if let now { self.apply(now) }
            guard case .answered = self.stage else { return }
            if let failure {
                let reason = NiruxCloud.diagnosis(of: failure, server: client.server)
                switch Unanswered(failure) {
                case .unsent: self.stage = .claimed(device, note: reason)
                case .refused where now?.state == .claimed:
                    self.remove(device.id)
                    return self.stage = .failed(reason)
                case .refused, .unknown: self.stage = .answered(device, failure: reason)
                }
            }
            await self.poll(device.id, until: Self.date(device.expiresAt) ?? Date())
        }
    }

    /// What an answer that failed did to the pairing.
    private enum Unanswered {
        /// It never left the Mac, Access or the API's token gate stopped it, or
        /// the way to the API answered: nothing changed.
        case unsent
        /// The API refused it, saying why; an earlier send may still have landed.
        case refused
        /// It may have landed.
        case unknown

        init(_ error: Error) {
            if let cut = error as? URLError {
                self = [.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost].contains(cut.code) ? .unsent : .unknown
                return
            }
            switch error as? NiruxCloudClient.Failure {
            case .signInAsked?, .refused?, .answered(403, "Cloudflare Access refused this request")?, .answered(408, _)?,
                 .answered(429, _)?, .answered(400..<500, nil)?:
                self = .unsent
            case .answered(400..<500, _?)?: self = .refused
            default: self = .unknown
            }
        }
    }

    private func remove(_ id: String) {
        Task { [client] in _ = try? await client.removeDevice(id) }
    }

    /// Where the server says the pairing stands; a claim keeps the code it
    /// showed first, an answer sent waits for the server to settle it, and
    /// a pairing settled stays so.
    private func apply(_ device: NiruxCloud.Device) {
        guard stage.isOpen else { return }
        switch device.state {
        case .offered: show()
        case .claimed:
            switch stage {
            case .claimed, .answered: show()
            default: if device.code != nil { stage = .claimed(device, note: nil) }
            }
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
        case .claimed(let device, _), .answered(let device, _):
            code = device.code.map { "\($0.prefix(3)) \($0.dropFirst(3))" } ?? ""
            let name = NiruxCloud.name(client.server)
            title = "“\(device.name ?? "A phone")” wants to pair"
            switch stage {
            case .answered(_, let failure):
                detail = failure.map { "\($0) Waiting to see whether \(name) took your answer…" } ?? "Waiting for \(name) to take your answer…"
                buttons.close = "Close"
            case .claimed(_, let note?):
                detail = "\(note) Answer again only if your iPhone still shows the same code."
                buttons.allow = true
            default:
                detail = "Allow it only if your iPhone shows the same code. It can then follow and answer your tasks on \(name), "
                    + "until you remove it here."
                buttons.allow = true
            }
        case .paired(let name):
            (title, detail) = ("Paired", "\(name) can now reach \(NiruxCloud.name(client.server)).")
            buttons.close = "Done"
        case .denied:
            (title, detail) = ("Denied", "That phone didn’t pair. The code it scanned no longer works.")
            buttons = (false, true, "Close")
        case .ended:
            (title, detail) = ("The pairing ended", "No phone was allowed in time, or the pairing was removed: show a new code to try again.")
            buttons = (false, true, "Close")
        case .unanswered(let reason):
            (title, detail) = (
                "No answer from \(NiruxCloud.name(client.server))",
                "\(reason) It may have taken your answer: Devices lists the phones it let in."
            )
            buttons.close = "Close"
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
