import AppKit
import os

// MARK: - Conversations kept (SpaceConversations)

extension NiruxShellView {
    static let conversationArchiveInterval: TimeInterval = 3600
    nonisolated static let conversationArchiveQueue = DispatchQueue(label: "Nirux.ConversationArchive", qos: .utility)
    nonisolated static let conversationArchiveLog = Logger(subsystem: "com.xikimay.nirux", category: "conversations")

    /// A pass at launch, then hourly: each copies what went quiet since.
    func startConversationArchive() {
        guard conversationArchiveTimer == nil else { return }
        let stateDirectory = Persistence.stateDirectory
        conversationArchiveTimer = Timer.scheduledTimer(withTimeInterval: Self.conversationArchiveInterval, repeats: true) { _ in
            Self.keepConversations(stateDirectory: stateDirectory)
        }
        conversationArchiveTimer?.tolerance = 120
        Self.keepConversations(stateDirectory: stateDirectory)
    }

    /// Space Settings › General, "Keep conversations". Off, it offers to
    /// remove what was kept.
    func setKeepsConversations(_ on: Bool, spaceID: String) {
        changeSpaceDefaults(spaceID: spaceID) { $0.keepsConversations = on ? nil : false }
        refreshSpaceSettingsGeneral()
        guard !on, let archive = SpaceConversations.archive(spaceID: spaceID, stateDirectory: Persistence.stateDirectory) else { return }
        Self.onArchiveQueue({
            archive.deleteMessagesWithoutCopy()
            return archive.usage()
        }, done: { [weak self] usage in
            guard let self else { return }
            self.showConversations(usage, spaceID: spaceID)
            guard usage.conversations > 0, let settings = self.spaceSettings, settings.spaceID == spaceID else { return }
            let alert = NSAlert()
            alert.messageText = "Remove the conversations Nirux kept?"
            alert.informativeText = SpaceSettingsGeneralPane.keptText(usage)
                + " Nirux makes no new copy either way, and Claude Code’s own conversations stay."
            alert.addButton(withTitle: "Keep Them")
            alert.addButton(withTitle: "Remove").hasDestructiveAction = true
            settings.ask(alert) { response in
                guard response == .alertSecondButtonReturn else { return }
                Self.onArchiveQueue({
                    _ = archive.deleteAll()
                    return archive.usage()
                }, done: { [weak self] usage in self?.showConversations(usage, spaceID: spaceID) })
            }
        })
    }

    /// What the copies of the space in Space Settings take, read off the
    /// main thread.
    func refreshSpaceSettingsConversations() {
        guard let spaceID = spaceSettings?.spaceID,
              let archive = SpaceConversations.archive(spaceID: spaceID, stateDirectory: Persistence.stateDirectory)
        else { return }
        Self.onArchiveQueue({ archive.usage() }) { [weak self] usage in self?.showConversations(usage, spaceID: spaceID) }
    }

    private func showConversations(_ usage: ConversationArchive.Usage, spaceID: String) {
        spaceSettingsConversations[spaceID] = usage
        refreshSpaceSettingsGeneral()
    }

    /// `work` after any pass under way, then `done` with what it returned,
    /// on the main thread.
    nonisolated private static func onArchiveQueue<Result: Sendable>(
        _ work: @escaping @Sendable () -> Result, done: @escaping @MainActor @Sendable (Result) -> Void
    ) {
        conversationArchiveQueue.async {
            let result = work()
            DispatchQueue.main.async { @MainActor in done(result) }
        }
    }

    nonisolated private static func keepConversations(stateDirectory: URL) {
        conversationArchiveQueue.async {
            let retention = SpaceConversations.retention(home: NSHomeDirectory(), environment: ProcessInfo.processInfo.environment)
            for (spaceID, pass) in SpaceConversations.keep(stateDirectory: stateDirectory, retention: retention, now: Date())
            where !pass.copied.isEmpty || !pass.failed.isEmpty || pass.deleted > 0 || pass.messages > 0 {
                conversationArchiveLog.notice("""
                    \(spaceID, privacy: .public): copied \(pass.copied.count), failed \(pass.failed, privacy: .public), \
                    deleted \(pass.deleted), messages of \(pass.messages)
                    """)
            }
        }
    }
}
