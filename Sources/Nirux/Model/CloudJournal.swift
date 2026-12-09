import Foundation
import NiruxCore

/// A task's journal on a Nirux Cloud server (NiruxShellView+CloudJournal).
struct CloudJournal: Codable, Equatable {
    /// Another server set in Settings starts a journal of its own there.
    let server: URL
    var line: NiruxCloud.Line

    /// Read back from a last run: it launches anew.
    var relaunched: CloudJournal {
        CloudJournal(server: server, line: line.after(.launched(keys: UUID())))
    }
}
