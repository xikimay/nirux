import Foundation
import NiruxCore

/// A task's journal on a Nirux Cloud server (NiruxShellView+CloudJournal).
struct CloudJournal: Codable, Equatable {
    /// Another server set in Settings starts a journal of its own there.
    let server: URL
    /// The task's title: the server starts it under the one it has then.
    var title: String
    var line: NiruxCloud.Line
    struct QuestionOwner: Codable, Equatable {
        let shellPID: pid_t
        let claude: ProcessInstance
        var turnEndedAt: TimeInterval?
    }
    var questionOwner: QuestionOwner?
    /// Saved before writing. A refused retry keeps the marker from the earlier partial paste.
    var pendingPaste: Int?
    /// Its task's folder, read when the server starts it.
    var cwd: String?

    /// When its task left the server's page.
    var retiredAt: Date?

    func ownerExited(in snapshot: ProcessSnapshot) -> Bool {
        guard let questionOwner, !snapshot.isEmpty else { return false }
        return !snapshot.contains(questionOwner.claude)
    }

    mutating func apply(_ event: NiruxCloud.Line.Event) {
        line = line.after(event)
        if line.isLost { pendingPaste = nil }
    }

    /// Read back from a last run: it launches anew.
    var relaunched: CloudJournal {
        var journal = self
        journal.apply(.launched(keys: UUID()))
        return journal
    }
}
