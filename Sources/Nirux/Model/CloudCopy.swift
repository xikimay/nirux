import Foundation
import NiruxCore

/// A session as it goes to the server at a turn's end, read without touching its files.
struct CloudCopy: Equatable, Sendable {
    /// How much of a conversation the server holds.
    struct Held: Codable, Equatable, Sendable {
        let session: String
        let bytes: Int
    }

    /// Where a Claude session keeps what a copy takes.
    struct Source: Sendable {
        let session: String
        let transcript: URL
        let memory: URL
        let cwd: String
        /// A task without a repository.
        let isFolder: Bool
    }

    let sent: NiruxCloud.SessionCopy
    /// What the server holds of the conversation once it has `sent`.
    let held: Held
    /// The repositories nested in the code: their files stay here.
    let nested: [String]

    init(of source: Source, after: Int, through: Int, held: Held?, limit: Int = NiruxCloud.maxArchiveLength) throws {
        let (from, rest) = try Self.lines(of: source.transcript, past: held.flatMap { $0.session == source.session ? $0.bytes : nil } ?? 0)
        let most = limit / 4 * 3
        guard let gzip = try CloudSnapshot.runWithin(most, "/usr/bin/gzip", ["-cn"], in: "/", input: rest) else {
            throw CloudSnapshot.Failure("The conversation is too long to send: Nirux Cloud takes \(CloudSnapshot.size(most)) at most, compressed.")
        }
        let code: NiruxCloud.SessionCopy.Code
        if source.isFolder {
            let archive = try CloudSnapshot.archive(URL(fileURLWithPath: source.cwd))
            guard archive.count <= most else { throw CloudSnapshot.Oversize(archive: archive.count, limit: limit) }
            (code, nested) = (.folder(archive: archive), [])
        } else {
            let read = try CloudSnapshot.code(in: source.cwd, limit: limit)
            code = .repository(url: read.url, base: read.base, branch: read.branch, head: read.head, tree: read.tree, pack: read.pack)
            nested = read.nested
        }
        sent = NiruxCloud.SessionCopy(
            after: after, through: through,
            session: .init(id: source.session, transcript: .init(from: from, gzip: gzip), memory: CloudTask.notes(in: source.memory)), code: code
        )
        self.held = Held(session: source.session, bytes: from + rest.count)
    }

    /// The whole lines past `known` bytes, from the start again when the transcript no longer has a line ending there.
    private static func lines(of transcript: URL, past known: Int) throws -> (from: Int, rest: Data) {
        let file = try FileHandle(forReadingFrom: transcript)
        defer { try? file.close() }
        let newline = UInt8(ascii: "\n")
        func endsALine(at offset: Int) throws -> Bool {
            try file.seek(toOffset: UInt64(offset - 1))
            return try file.read(upToCount: 1)?.first == newline
        }
        let from = try known > 0 && endsALine(at: known) ? known : 0
        try file.seek(toOffset: UInt64(from))
        let rest = try file.readToEnd() ?? Data()
        return (from, rest.lastIndex(of: newline).map { Data(rest[...$0]) } ?? Data())
    }
}
