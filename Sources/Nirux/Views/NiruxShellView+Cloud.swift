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

    /// Open Nirux Cloud, once Settings › Nirux Cloud has a server.
    func cloudPaletteActions() -> [PaletteAction] {
        guard let server = Self.currentCloudServer() else { return [] }
        return [
            PaletteAction(
                icon: .symbol("cloud"), title: "Open Nirux Cloud", subtitle: CloudSettingsPane.name(server), shortcut: nil
            ) { [weak self] in
                self?.openCloudPage(server)
            }
        ]
    }
}
