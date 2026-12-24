import CryptoKit
import Foundation
import NiruxCore

/// A session as it goes to the server at a turn's end, read without touching its files. Files may move while it is read: the caller
/// drops a copy whose agent started a turn meanwhile, and tries one that failed again.
struct CloudCopy: Equatable, Sendable {
    /// How much of a conversation the server holds.
    struct Held: Codable, Equatable, Sendable {
        let session: String
        let bytes: Int
        /// Of those bytes: Claude Code only adds to a transcript, unless something else rewrote it. Nil when the server alone counted them.
        let digest: Data?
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
        let (from, rest, digest) = try Self.lines(of: source.transcript, past: held?.session == source.session ? held : nil)
        let most = limit / 4 * 3
        guard let gzip = try CloudSnapshot.runWithin(most, "/usr/bin/gzip", ["-cn"], in: "/", input: rest) else {
            throw CloudSnapshot.Failure("The conversation is too long to send: Nirux Cloud takes \(CloudSnapshot.size(most)) at most, compressed.")
        }
        let code: NiruxCloud.SessionCopy.Code
        if source.isFolder {
            let folder = URL(fileURLWithPath: source.cwd)
            let listing = try CloudSnapshot.listing(of: folder)
            guard let archive = try CloudSnapshot.archive(listing.files, in: folder, within: most) else {
                throw CloudSnapshot.Failure("This task’s files are too much to send: Nirux Cloud takes \(CloudSnapshot.size(most)) at most, compressed.")
            }
            code = .folder(archive: archive)
            nested = listing.nested
        } else {
            let read = try CloudSnapshot.code(in: source.cwd, limit: limit)
            code = .repository(url: read.url, base: read.base, branch: read.branch, head: read.head, tree: read.tree, pack: read.pack)
            nested = read.nested
        }
        sent = NiruxCloud.SessionCopy(
            after: after, through: through,
            session: .init(id: source.session, transcript: .init(from: from, gzip: gzip), memory: CloudTask.notes(in: source.memory)), code: code
        )
        self.held = Held(session: source.session, bytes: from + rest.count, digest: digest)
        try CloudTask.checkSize(sent)
    }

    /// The whole lines past what the server holds, or all of them when the transcript no longer starts with that, and its digest with them.
    private static func lines(of transcript: URL, past held: Held?) throws -> (from: Int, rest: Data, digest: Data) {
        let file = try FileHandle(forReadingFrom: transcript)
        defer { try? file.close() }
        let newline = UInt8(ascii: "\n")
        var known = SHA256(), left = held?.bytes ?? 0, last = newline
        while left > 0, let part = try file.read(upToCount: min(left, 1 << 20)), !part.isEmpty {
            known.update(data: part)
            left -= part.count
            last = part.last ?? last
        }
        let goesOn = left == 0 && held?.digest.map { $0 == Data(known.finalize()) } ?? (last == newline)
        let from = goesOn ? held?.bytes ?? 0 : 0
        var digest = goesOn ? known : SHA256()
        try file.seek(toOffset: UInt64(from))
        let rest = try file.readToEnd() ?? Data()
        let whole = rest.lastIndex(of: newline).map { Data(rest[...$0]) } ?? Data()
        digest.update(data: whole)
        return (from, whole, Data(digest.finalize()))
    }
}
