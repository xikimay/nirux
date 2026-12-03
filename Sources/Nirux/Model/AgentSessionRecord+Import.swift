import Foundation
import NiruxCore

extension AgentSessionRecord {
    /// A conversation the import list brings in, as the history keeps it:
    /// ended, with a conversation to resume, in the checkout
    /// `AgentSessionResume.plan` brings back. A folder gone from inside its
    /// repository resumes in the main checkout; one outside it (a removed
    /// worktree) comes back from the branch the conversation started on.
    /// Nil for an agent Nirux doesn't resume.
    static func imported(
        _ conversation: FirstRunScan.Conversation, checkoutRoot: (String) -> String? = checkoutRoot(containing:)
    ) -> AgentSessionRecord? {
        guard let agent = CodingAgent(rawValue: conversation.agent.rawValue), SessionHistory.agents.contains(agent) else { return nil }
        let at = conversation.lastActivity.timeIntervalSince1970
        var record = AgentSessionRecord(
            schemaVersion: AgentSessionLedger.schemaVersion, agent: agent, sessionID: conversation.sessionID,
            startedAt: at, lastStartAt: at, lastActivityAt: at, endedAt: at, status: .idle, hasConversation: true
        )
        record.name = conversation.title
        record.cwd = conversation.folder
        if agent == .claude { record.transcriptPath = conversation.transcriptPath }
        if let repository = conversation.repository {
            let worktreeRoot = conversation.folderExists
                ? checkoutRoot(conversation.folder) ?? repository
                : SpaceRouting.contains(repository, conversation.folder) ? repository : conversation.folder
            record.checkout = Checkout(branch: conversation.branch ?? "HEAD", worktreeRoot: worktreeRoot, mainCheckout: repository)
        }
        return record
    }
}
