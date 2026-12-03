import Foundation
import NiruxCore

extension AgentSessionRecord {
    /// A conversation the import list brings in, as the history keeps it:
    /// ended, with a conversation to resume, in `checkoutRoot`
    /// (`ConversationImport.checkoutRoot`), which `AgentSessionResume.plan`
    /// brings back from the branch the conversation started on when it is
    /// gone. Nil for an agent the history doesn't list.
    static func imported(_ conversation: FirstRunScan.Conversation, checkoutRoot: String?) -> AgentSessionRecord? {
        guard let agent = CodingAgent(rawValue: conversation.agent.rawValue), SessionHistory.agents.contains(agent) else { return nil }
        let at = conversation.lastActivity.timeIntervalSince1970
        var record = AgentSessionRecord(
            schemaVersion: AgentSessionLedger.schemaVersion, agent: agent, sessionID: conversation.sessionID,
            startedAt: at, lastStartAt: at, lastActivityAt: at, endedAt: at, status: .idle, hasConversation: true
        )
        record.name = conversation.title
        record.cwd = conversation.folder
        if agent == .claude { record.transcriptPath = conversation.transcriptPath }
        if let repository = conversation.repository, let checkoutRoot {
            record.checkout = Checkout(branch: conversation.branch ?? "HEAD", worktreeRoot: checkoutRoot, mainCheckout: repository)
        }
        return record
    }
}
