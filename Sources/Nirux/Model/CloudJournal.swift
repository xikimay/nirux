import Foundation
import NiruxCore

/// A task's journal on a Nirux Cloud server (NiruxShellView+CloudJournal).
struct CloudJournal: Codable, Equatable {
    /// Another server set in Settings starts a journal of its own there.
    let server: URL
    /// The task's title: the server starts it under the one it has then.
    var title: String
    var line: NiruxCloud.Line
    /// When its task left the server's page.
    var retiredAt: Date?

    /// Read back from a last run: it launches anew.
    var relaunched: CloudJournal {
        var journal = self
        journal.line = line.after(.launched(keys: UUID()))
        return journal
    }
}
