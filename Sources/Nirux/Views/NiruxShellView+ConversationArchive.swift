import Foundation

// MARK: - Conversations kept (SpaceConversations)

extension NiruxShellView {
    static let conversationArchiveInterval: TimeInterval = 3600
    nonisolated static let conversationArchiveQueue = DispatchQueue(label: "Nirux.ConversationArchive", qos: .utility)

    /// A pass at launch, then hourly: each copies what went quiet since.
    func startConversationArchive() {
        guard conversationArchiveTimer == nil else { return }
        let stateDirectory = Persistence.stateDirectory
        conversationArchiveTimer = Timer.scheduledTimer(withTimeInterval: Self.conversationArchiveInterval, repeats: true) { _ in
            Self.keepConversations(stateDirectory: stateDirectory)
        }
        Self.keepConversations(stateDirectory: stateDirectory)
    }

    nonisolated private static func keepConversations(stateDirectory: URL) {
        conversationArchiveQueue.async {
            for (spaceID, pass) in SpaceConversations.keep(stateDirectory: stateDirectory, now: Date())
            where !pass.copied.isEmpty || !pass.failed.isEmpty || pass.deleted > 0 {
                NiruxDebugLog.log("Conversations: \(spaceID) copied \(pass.copied.count), failed \(pass.failed.count), deleted \(pass.deleted)")
            }
        }
    }
}
