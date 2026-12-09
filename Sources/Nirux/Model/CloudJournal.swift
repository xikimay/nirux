import Foundation
import NiruxCore

/// A task's journal on a Nirux Cloud server (NiruxShellView+CloudJournal).
struct CloudJournal: Codable, Equatable {
    /// Another server set in Settings starts a journal of its own there.
    let server: URL
    /// The task's title: the server starts it under the one it has then.
    var title: String
    var line: NiruxCloud.Line

    /// Read back from a last run: it launches anew.
    var relaunched: CloudJournal {
        CloudJournal(server: server, title: title, line: line.after(.launched(keys: UUID())))
    }
}
