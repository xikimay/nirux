import CryptoKit
import Foundation
import NiruxCore

/// A session as it goes to the server at a turn's end, read without touching its files. Files may move while it is read: the caller
/// drops a copy whose agent started a turn meanwhile, and tries one that failed again.
struct CloudCopy: Equatable, Sendable {
    /// How much of a conversation the server holds.
    struct Held: Codable, Hashable, Sendable {
        let session: String
        let bytes: Int
        /// Of those bytes: a CLI only adds to a transcript, unless something else rewrote it. Of its steps for Antigravity, whose file
        /// is rewritten.
        let digest: Data

        init(session: String, bytes: Int, digest: Data) { (self.session, self.bytes, self.digest) = (session, bytes, digest) }

        /// All of `transcript`.
        init(session: String, transcript: Data) { self.init(session: session, bytes: transcript.count, digest: Data(SHA256.hash(data: transcript))) }
    }

    /// Where a session keeps what a copy takes.
    struct Source: Sendable {
        var agent = CodingAgent.claude
        let session: String
        let transcript: URL
        /// Claude's notes; the other agents keep none a copy takes.
        let memory: URL?
        let cwd: String
        /// A task without a repository.
        let isFolder: Bool
    }

    /// What tells, once a machine went on from a copy, what this Mac did after it.
    struct Left: Codable, Equatable, Sendable {
        let held: Held
        let code: CloudSnapshot.Taken
        /// Each memory note's digest.
        let notes: [String: String]
        /// The conversation that holds it here, when that isn't the one of its id.
        var here: String?

        /// The conversation here that the server's `session` goes on from.
        func local(of session: String) -> String { session == held.session ? here ?? session : session }
        var local: String { local(of: held.session) }
    }

    let sent: NiruxCloud.SessionCopy
    let left: Left
    /// What the server holds of the conversation once it has `sent`.
    var held: Held { left.held }
    /// The repositories nested in the code: their files stay here.
    let nested: [String]

    init(of source: Source, after: Int, through: Int, held: Held?, limit: Int = NiruxCloud.maxArchiveLength) throws {
        let most = limit / 4 * 3
        // Why: Antigravity rewrites its file, so each copy takes all of it.
        guard let (from, rest, digest) = try source.agent == .agy ? AgyConversation.packed(source.transcript, within: most).map({ (0, $0.text, $0.digest) })
            : Self.lines(of: source.transcript, past: held?.session == source.session ? held : nil),
            let gzip = try CloudSnapshot.runWithin(most, "/usr/bin/gzip", ["-cn"], in: "/", input: rest) else {
            throw CloudSnapshot.Failure("The conversation is too long to send: Nirux Cloud takes \(CloudSnapshot.size(most)) at most, compressed.")
        }
        let code: NiruxCloud.SessionCopy.Code
        let taken: CloudSnapshot.Taken
        if source.isFolder {
            let folder = URL(fileURLWithPath: source.cwd)
            // Why: read before the archive, a change made meanwhile counts as made after the copy.
            taken = try .init(commit: nil, head: nil, content: CloudSnapshot.digest(of: folder))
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
            taken = .init(commit: nil, head: read.head, content: read.tree, localBranch: "refs/heads/" + read.branch)
        }
        let notes = source.memory.map(CloudTask.notes) ?? [:]
        sent = NiruxCloud.SessionCopy(
            after: after, through: through, session: .init(id: source.session, transcript: .init(from: from, gzip: gzip), memory: notes), code: code
        )
        left = Left(
            held: Held(session: source.session, bytes: from + rest.count, digest: digest), code: taken, notes: notes.mapValues(CloudTask.digest)
        )
        try CloudTask.checkSize(sent)
    }

    /// The whole lines past what the server holds, or all of them when the transcript no longer starts with that, and its digest with them.
    private static func lines(of transcript: URL, past held: Held?) throws -> (from: Int, rest: Data, digest: Data) {
        let file = try FileHandle(forReadingFrom: transcript)
        defer { try? file.close() }
        var known = SHA256(), left = held?.bytes ?? 0
        while left > 0, let part = try file.read(upToCount: min(left, 1 << 20)), !part.isEmpty {
            known.update(data: part)
            left -= part.count
        }
        let goesOn = left == 0 && held?.digest == Data(known.finalize())
        let from = goesOn ? held?.bytes ?? 0 : 0
        var digest = goesOn ? known : SHA256()
        try file.seek(toOffset: UInt64(from))
        let rest = try file.readToEnd() ?? Data()
        let whole = rest.lastIndex(of: UInt8(ascii: "\n")).map { Data(rest[...$0]) } ?? Data()
        digest.update(data: whole)
        return (from, whole, Data(digest.finalize()))
    }
}
