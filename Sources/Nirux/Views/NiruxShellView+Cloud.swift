import AppKit

// MARK: - Nirux Cloud

extension NiruxShellView {
    /// The server Settings › Nirux Cloud connected to, if any.
    static func currentCloudServer() -> URL? {
        Persistence.load()?.settings?.cloudServer.flatMap(NiruxCloud.serverURL)
    }

    /// The server's page in a browser column of the task shown, where the
    /// user signs in with Access; in the default browser while none shows.
    func openCloudPage(_ server: URL) {
        guard let workspace = activeWorkspace else { return sideEffects.openURL(server) }
        openWebView(url: server.absoluteString, in: workspace)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Open Nirux Cloud and Pair iPhone…, once Settings › Nirux Cloud has a
    /// server; Send Task Online… or Resume Task Here for the task shown, as
    /// its row offers.
    func cloudPaletteActions() -> [PaletteAction] {
        let held = activeWorkspace.flatMap { task in cloudOffer(for: task).map { (task, $0) } }
        let move = held.map { task, offer in
            let sending = if case .sendOnline = offer { true } else { false }
            return PaletteAction(
                icon: .symbol(sending ? "icloud.and.arrow.up" : "icloud.and.arrow.down"),
                title: sending ? "Send Task Online…" : "Resume Task Here", subtitle: task.title, shortcut: nil
            ) { [weak self, weak task] in
                guard let self, let task else { return }
                sending ? sendOnline(task) : resumeHere(task)
            }
        }
        guard let server = Self.currentCloudServer() else { return move.map { [$0] } ?? [] }
        return (move.map { [$0] } ?? []) + [
            PaletteAction(
                icon: .symbol("cloud"), title: "Open Nirux Cloud", subtitle: CloudSettingsPane.name(server), shortcut: nil
            ) { [weak self] in
                self?.openCloudPage(server)
            },
            PaletteAction(
                icon: .symbol("iphone"), title: CloudDevicesSection.pairTitle, subtitle: CloudSettingsPane.name(server),
                shortcut: nil, aliases: [
                    "Add a Device…", "Pair your iPhone with \(CloudSettingsPane.name(server))", "QR code", "Devices"
                ]
            ) {
                NSApp.sendAction(#selector(NiruxApp.showAddDevice(_:)), to: nil, from: nil)
            }
        ]
    }
}
