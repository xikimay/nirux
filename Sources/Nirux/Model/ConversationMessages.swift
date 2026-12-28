import CryptoKit
import Foundation
import NiruxCore

/// The messages of one Claude conversation (`TranscriptSearch.message(in:)`),
/// out of the tool output they are a few thousandths of. The app keeps them
/// in a file beside the conversation's copy (`ConversationArchive`), brought
/// up to date by each pass, so that the history search reads megabytes and
/// not gigabytes. See "Agent history search" in docs/design/projects.md.
struct ConversationMessages: Equatable, Sendable {
    /// Where the session started: the first `cwd` a line gives, with the
    /// branch that line names.
    struct Start: Codable, Equatable, Sendable {
        let cwd: String
        let branch: String?
    }

    private(set) var start: Start?
    private(set) var titles = TranscriptSearch.Titles()
    /// A JSON object each, oldest first, which `message(in:)` reads.
    private(set) var lines = Data()

    /// A line of the transcript, or of its copy.
    mutating func read(_ bytes: UnsafeRawBufferPointer) {
        guard bytes.count <= TranscriptSearch.maxLineBytes, !TranscriptSearch.isSkippablePrefix(bytes), !titles.read(bytes)
        else { return }
        if start == nil { start = Self.start(in: bytes) }
        guard !TranscriptSearch.isToolResult(bytes), TranscriptSearch.mayContainMessage(bytes),
              let object = TranscriptSearch.object(bytes), let message = TranscriptSearch.message(in: object)
        else { return }
        var kept = ["role": message.role == .user ? "user" : "claude", "text": message.text]
        kept["timestamp"] = message.timestamp.map(HistorySearch.isoTimestamp)
        kept["branch"] = object["gitBranch"] as? String
        guard let line = try? JSONSerialization.data(withJSONObject: kept, options: .withoutEscapingSlashes) else { return }
        lines.append(line)
        lines.append(0x0A)
    }

    /// The message of one of `lines`, and the branch its transcript named.
    static func message(in line: UnsafeRawBufferPointer) -> (message: TranscriptSearch.Message, branch: String?)? {
        guard let kept = TranscriptSearch.object(line) as? [String: String], let text = kept["text"] else { return nil }
        let timestamp = kept["timestamp"].flatMap(TranscriptSearch.date)
        return (.init(role: kept["role"] == "user" ? .user : .claude, text: text, timestamp: timestamp), kept["branch"])
    }

    static func start(in line: UnsafeRawBufferPointer) -> Start? {
        guard line.containsBytes(cwdKey), let object = TranscriptSearch.object(line),
              let cwd = object["cwd"] as? String, cwd.hasPrefix("/") else { return nil }
        return Start(cwd: cwd, branch: object["gitBranch"] as? String)
    }

    private static let cwdKey = Array(#""cwd":""#.utf8)
}

extension ConversationMessages: TranscriptLineParser {
    mutating func consume(line: Data) { line.withUnsafeBytes { read($0) } }
}

// MARK: - The file

extension ConversationMessages {
    /// How far into its transcript the messages go.
    struct Mark: Codable, Equatable, Sendable {
        /// After a newline.
        let offset: Int
        /// Of the bytes before `offset`: a transcript that was only appended
        /// to still has them there.
        let fingerprint: String?
        /// The transcript's modification time then, in seconds, which its
        /// copy carries too.
        let modified: Int

        /// Whole, as read from a copy: no place in a transcript.
        init(copyModified: Date) {
            self.init(offset: 0, fingerprint: nil, modified: Int(copyModified.timeIntervalSince1970))
        }

        init(offset: Int, fingerprint: String?, modified: Int) {
            self.offset = offset
            self.fingerprint = fingerprint
            self.modified = modified
        }

        func holds(forTranscriptAt path: String) -> Bool {
            fingerprint != nil && fingerprint == Self.fingerprint(ofTranscriptAt: path, before: offset)
        }

        static func fingerprint(ofTranscriptAt path: String, before offset: Int) -> String? {
            let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            guard descriptor >= 0 else { return nil }
            defer { close(descriptor) }
            var bytes = Data(count: min(offset, 4096))
            let count = bytes.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, off_t(offset - $0.count)) }
            return count == bytes.count ? digest(bytes) : nil
        }
    }

    struct Kept: Equatable, Sendable {
        var messages: ConversationMessages
        var mark: Mark
    }

    /// The file's first line; `lines` follow.
    private struct Header: Codable {
        /// Raised when what is a message changes (`TranscriptSearch.message`):
        /// every file is then made again.
        static let currentVersion = 1

        var version = currentVersion
        let mark: Mark
        let start: Start?
        let titles: TranscriptSearch.Titles
        /// Of `lines`.
        let digest: String
    }

    private static let maxFileBytes = 256 << 20

    /// Nil when the file is missing, damaged or of another version.
    static func kept(at url: URL) -> Kept? {
        guard let data = RegularFileRead.read(url, maxBytes: maxFileBytes).contents, let newline = data.firstIndex(of: 0x0A),
              let header = try? JSONDecoder().decode(Header.self, from: data[..<newline]), header.version == Header.currentVersion
        else { return nil }
        let lines = Data(data[(newline + 1)...])
        guard header.digest == digest(lines) else { return nil }
        return Kept(messages: ConversationMessages(start: header.start, titles: header.titles, lines: lines), mark: header.mark)
    }

    static func write(_ kept: Kept, to url: URL) throws {
        let messages = kept.messages
        var data = try JSONEncoder().encode(
            Header(mark: kept.mark, start: messages.start, titles: messages.titles, digest: digest(messages.lines))
        )
        data.append(0x0A)
        try PrivateFileWrite.write(data + messages.lines, to: url)
    }

    private static func digest(_ data: Data) -> String { Data(SHA256.hash(data: data)).base64EncodedString() }
}

// MARK: - Bringing them up to date

extension ConversationMessages {
    struct Reading: Sendable {
        var messages = ConversationMessages()
        /// As `TranscriptSearch.Reading` says them of the transcript.
        var isPartial = false
        var isCut = false
        var end = 0
        var modified = 0
    }

    /// The conversation of the transcript at `path`: `kept`, then what was
    /// written since; all of it from the transcript when `kept` isn't its
    /// beginning. Nil when the transcript can't be read.
    static func read(
        transcriptAt path: String, after kept: Kept?, budget: inout TranscriptSearch.Budget,
        maxBytes: Int = .max, onlyEnded: Bool = false
    ) -> Reading? {
        let kept = kept.flatMap { $0.mark.holds(forTranscriptAt: path) ? $0 : nil }
        var messages = kept?.messages ?? ConversationMessages()
        guard let read = TranscriptSearch.readLines(
            transcriptAt: path, from: kept?.mark.offset ?? 0, budget: &budget, maxBytes: maxBytes, onlyEnded: onlyEnded,
            line: { messages.read($0) }
        ) else { return nil }
        return Reading(messages: messages, isPartial: read.isPartial, isCut: read.isCut, end: read.end, modified: read.modified)
    }

    /// The messages of each conversation in `archive`, brought up to date:
    /// of a `live` transcript, from what was written since; of a copy whose
    /// transcript is gone, once. A transcript written to meanwhile waits for
    /// the next pass. Returns how many files were written.
    static func update(_ archive: ConversationArchive, live: [ConversationArchive.Transcript]) -> Int {
        var budget = TranscriptSearch.Budget(bytes: .max, deadline: .infinity)
        var written = 0
        func write(_ kept: Kept?, to url: URL) {
            guard let kept, (try? archive.createFolder()) != nil, (try? Self.write(kept, to: url)) != nil else { return }
            written += 1
        }
        for transcript in live {
            guard let url = archive.messagesURL(sessionID: transcript.sessionID) else { continue }
            let kept = kept(at: url)
            let modified = HistorySearch.regularFileModified(transcript.path)
            guard let reading = read(transcriptAt: transcript.path, after: kept, budget: &budget, onlyEnded: true) else { continue }
            let fingerprint = Mark.fingerprint(ofTranscriptAt: transcript.path, before: reading.end)
            let mark = Mark(offset: reading.end, fingerprint: fingerprint, modified: reading.modified)
            // One rewritten since it was read would pass for what was read.
            guard modified == HistorySearch.regularFileModified(transcript.path) else { continue }
            if mark != kept?.mark { write(Kept(messages: reading.messages, mark: mark), to: url) }
        }
        let liveSessions = Set(live.map { $0.sessionID.lowercased() })
        for (sessionID, session) in archive.kept() where !liveSessions.contains(sessionID) {
            guard let modified = session.copyModified, let url = archive.messagesURL(sessionID: sessionID) else { continue }
            let mark = Mark(copyModified: modified)
            if let kept = kept(at: url), kept.mark.modified >= mark.modified { continue }
            write(archive.read(sessionID: sessionID, into: ConversationMessages()).map { Kept(messages: $0, mark: mark) }, to: url)
        }
        return written
    }
}
