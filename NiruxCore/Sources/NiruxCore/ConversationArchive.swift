import Compression
import Foundation

/// Nirux's own copy of a space's Claude conversations, in
/// `<space dir>/conversations/`, one LZFSE file per session named by its
/// id: the why behind a line outlives Claude's cleanup of its transcripts
/// (30 days by default). A copy keeps what `claude --resume` reads: the
/// conversation's chain (every line with a `uuid`: prompts, replies, tool
/// calls and results, attachments) without `toolUseResult`, the result
/// again in the form Claude's interface draws, and the session's titles
/// and pull request. Request logs and file snapshots are left out: a copy
/// weighs about a tenth of its transcript.
///
/// A transcript is copied once it has been quiet for `quietPeriod`, and
/// again whenever it changed since. A copy carries its transcript's
/// modification time and is deleted `retention` after it. Folder 0700,
/// files 0600; nothing leaves the Mac.
///
/// Beside the copies, the app keeps each conversation's messages for the
/// history search (`messagesURL`), those of a live one too. They go with
/// the copy, or with the transcript when there is no copy yet.
public struct ConversationArchive: Equatable, Sendable {
    public static let folderName = "conversations"
    public static let quietPeriod: TimeInterval = 3600
    public static let defaultRetention: TimeInterval = 365 * 86_400
    static let fileExtension = ".jsonl.lzfse"
    static let messagesExtension = ".messages.jsonl"
    /// Lines that aren't in the chain but say what the session was.
    static let keptTypes: Set<String> = ["summary", "custom-title", "ai-title", "agent-name", "pr-link"]
    /// A longer line (an image, a huge tool result) is left out, and with it
    /// what came before it in a resume.
    static let maxLineBytes = 64 << 20

    public let folder: URL
    /// How long after its transcript's last write a copy is kept.
    public let retention: TimeInterval

    public init(spaceFolder: URL, retention: TimeInterval = defaultRetention) {
        folder = spaceFolder.appendingPathComponent(Self.folderName, isDirectory: true)
        self.retention = retention
    }

    public struct Transcript: Equatable, Sendable {
        public let sessionID: String
        public let path: String

        public init(sessionID: String, path: String) {
            self.sessionID = sessionID
            self.path = path
        }
    }

    public struct Pass: Equatable, Sendable {
        public var copied: [String] = []
        public var failed: [String] = []
        public var deleted = 0
        /// The transcripts within `retention`, quiet or not.
        public var live: [Transcript] = []
        /// Conversations whose messages the app wrote.
        public var messages = 0
    }

    /// A live session's transcript can be hundreds of megabytes: a cancel
    /// is heard each one read.
    static let cancellableReadBudget = 1 << 20

    /// A session's conversation: this copy while it holds the transcript as
    /// it is (a tenth of its bytes) or once the transcript is gone, else the
    /// transcript. Nil when neither can be read, or once `isCancelled`,
    /// asked between reads of `cancellableReadBudget`.
    public func read<Parser: TranscriptLineParser>(
        sessionID: String, transcriptPath: String?, into parser: Parser, isCancelled: () -> Bool = { false }
    ) -> Parser? {
        let source = transcriptPath.flatMap(FileState.init(path:))
        if let url = copyURL(sessionID: sessionID), let copy = FileState(path: url.path),
           source == nil || copy.modified.seconds == source?.modified.seconds,
           let parsed = read(sessionID: sessionID, into: parser, isCancelled: isCancelled) {
            return parsed
        }
        guard let transcriptPath, source != nil, !isCancelled() else { return nil }
        var reader = TranscriptLineReader(path: transcriptPath, parser: parser, maxLineBytes: Self.maxLineBytes)
        while !reader.readAppended(budget: Self.cancellableReadBudget) {
            if isCancelled() { return nil }
        }
        return reader.parser
    }

    /// Hands each line of a session's copy to `parser`, about until it
    /// `isDone`; nil without a readable copy, or once `isCancelled`.
    public func read<Parser: TranscriptLineParser>(
        sessionID: String, into parser: Parser, isCancelled: () -> Bool = { false }, isDone: (Parser) -> Bool = { _ in false }
    ) -> Parser? {
        var parser = parser
        var pending = Data()
        let read = decompress(sessionID: sessionID, isCancelled: { isDone(parser) || isCancelled() }) { chunk in
            if pending.isEmpty {
                var start = chunk.startIndex
                while let newline = chunk.firstIndex(of: 0x0A, from: start) {
                    parser.consume(line: chunk[start..<newline])
                    start = chunk.index(after: newline)
                }
                if start < chunk.endIndex {
                    pending.append(chunk[start...])
                }
                return
            }
            let scanStart = pending.endIndex
            pending.append(chunk)
            guard let firstNewline = pending.firstIndex(of: 0x0A, from: scanStart) else { return }
            parser.consume(line: pending[pending.startIndex..<firstNewline])
            var start = pending.index(after: firstNewline)
            while let newline = pending.firstIndex(of: 0x0A, from: start) {
                parser.consume(line: pending[start..<newline])
                start = pending.index(after: newline)
            }
            if start < pending.endIndex {
                pending.removeSubrange(..<start)
            } else if pending.count <= 256 * 1024 {
                pending.removeAll(keepingCapacity: true)
            } else {
                pending = Data()
            }
        }
        return read || isDone(parser) ? parser : nil
    }

    /// Writes a session's copy out as the transcript `claude --resume`
    /// reads, 0600; false without a readable copy.
    public func restore(sessionID: String, to url: URL) -> Bool {
        do {
            try PrivateFileWrite.write(to: url) { handle in
                var failure: Error?
                let isWhole = decompress(sessionID: sessionID, isCancelled: { failure != nil }) { chunk in
                    do { try handle.write(contentsOf: chunk) } catch { failure = error }
                }
                if let failure { throw failure }
                // Only a whole copy replaces what is at `url`.
                guard isWhole else { throw ReadShort() }
            }
            return true
        } catch {
            return false
        }
    }

    /// The copy's bytes, a megabyte at a time; false once `isCancelled`.
    private func decompress(sessionID: String, isCancelled: () -> Bool = { false }, _ body: (Data) -> Void) -> Bool {
        guard let url = copyURL(sessionID: sessionID) else { return false }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            let filter = try InputFilter(.decompress, using: .lzfse) { try handle.read(upToCount: $0) }
            while let chunk = try filter.readData(ofLength: 1 << 20), !chunk.isEmpty {
                if isCancelled() { return false }
                autoreleasepool { body(chunk) }
            }
            return true
        } catch {
            return false
        }
    }

    public struct Usage: Equatable, Sendable {
        public var copies = 0
        public var bytes: Int64 = 0

        public init(copies: Int = 0, bytes: Int64 = 0) {
            self.copies = copies
            self.bytes = bytes
        }
    }

    /// Nil for anything but a session id, which names the file.
    public func copyURL(sessionID: String) -> URL? { fileURL(sessionID, Self.fileExtension) }

    /// The messages of the session's conversation, which the app writes.
    public func messagesURL(sessionID: String) -> URL? { fileURL(sessionID, Self.messagesExtension) }

    private func fileURL(_ sessionID: String, _ suffix: String) -> URL? {
        UUID(uuidString: sessionID).map { folder.appendingPathComponent($0.uuidString.lowercased() + suffix) }
    }

    /// The last write of the transcript a session's copy holds; nil without
    /// a copy.
    public func copyModified(sessionID: String) -> Date? {
        copyURL(sessionID: sessionID).flatMap { FileState(path: $0.path)?.modifiedDate }
    }

    public struct Kept: Equatable, Sendable {
        /// Nil when only the messages are there.
        public var copyModified: Date?
    }

    /// The sessions the folder holds a copy or the messages of.
    public func kept() -> [String: Kept] {
        files().reduce(into: [:]) { kept, file in
            if let sessionID = Self.sessionID(file.name, Self.fileExtension) {
                kept[sessionID] = Kept(copyModified: FileState(file.info).modifiedDate)
            } else if let sessionID = Self.sessionID(file.name, Self.messagesExtension) {
                kept[sessionID] = kept[sessionID] ?? Kept()
            }
        }
    }

    private static func sessionID(_ name: String, _ suffix: String) -> String? {
        name.hasSuffix(suffix) ? UUID(uuidString: String(name.dropLast(suffix.count)))?.uuidString.lowercased() : nil
    }

    /// Copies each quiet transcript whose copy is missing or older, then
    /// deletes the copies past `retention`, and the messages left with
    /// neither a copy nor one of `transcripts`.
    public func update(_ transcripts: [Transcript], now: Date) -> Pass {
        var pass = Pass()
        for transcript in transcripts {
            guard let url = copyURL(sessionID: transcript.sessionID),
                  let source = FileState(path: transcript.path),
                  now.timeIntervalSince(source.modifiedDate) < retention
            else { continue }
            pass.live.append(transcript)
            guard now.timeIntervalSince(source.modifiedDate) >= Self.quietPeriod,
                  FileState(path: url.path)?.modified.seconds != source.modified.seconds
            else { continue }
            do {
                try createFolder()
                try Self.copy(transcript.path, as: source, to: url)
                pass.copied.append(transcript.sessionID)
            } catch {
                pass.failed.append(transcript.sessionID)
            }
        }
        pass.deleted = deleteExpired(now: now)
        deleteMessagesWithoutCopy(except: pass.live.map(\.sessionID))
        return pass
    }

    /// The folder the copies and the messages are written to, 0700.
    public func createFolder() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// The copies of sessions now kept in another space, with their
    /// messages. Returns how many copies were deleted.
    public func delete(sessionIDs: [String]) -> Int {
        for url in sessionIDs.compactMap(messagesURL(sessionID:)) { unlink(url.path) }
        return sessionIDs.compactMap(copyURL(sessionID:)).filter { unlink($0.path) == 0 }.count
    }

    /// The messages of sessions without a copy, but for `sessionIDs`.
    public func deleteMessagesWithoutCopy(except sessionIDs: [String] = []) {
        let spared = Set(sessionIDs.map { $0.lowercased() })
        for (sessionID, session) in kept() where session.copyModified == nil && !spared.contains(sessionID) {
            _ = messagesURL(sessionID: sessionID).map { unlink($0.path) }
        }
    }

    /// The copies, and what they and the messages take on disk.
    public func usage() -> Usage {
        files().reduce(into: Usage()) { usage, file in
            let isCopy = file.name.hasSuffix(Self.fileExtension)
            guard isCopy || file.name.hasSuffix(Self.messagesExtension) else { return }
            usage.copies += isCopy ? 1 : 0
            usage.bytes += Int64(file.info.st_size)
        }
    }

    /// Every copy with its messages, what a write cut short left, then the
    /// folder once empty. Returns how many copies were deleted.
    public func deleteAll() -> Int {
        let deleted = files().filter { file in
            unlink(folder.appendingPathComponent(file.name).path) == 0 && file.name.hasSuffix(Self.fileExtension)
        }.count
        rmdir(folder.path)
        return deleted
    }

    /// The folder's regular files.
    private func files() -> [(name: String, info: stat)] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).compactMap { name in
            var info = stat()
            guard lstat(folder.appendingPathComponent(name).path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            return (name, info)
        }
    }

    /// Copies past `retention`, and what a copy cut short left behind (by
    /// its status change: a copy under way already has its transcript's
    /// modification time, and with it its creation).
    private func deleteExpired(now: Date) -> Int {
        var deleted = 0
        for (name, info) in files() {
            let path = folder.appendingPathComponent(name).path
            let isExpired = name.hasSuffix(Self.fileExtension)
                ? now.timeIntervalSince(FileState(info).modifiedDate) >= retention
                : name.hasPrefix(".") && name.hasSuffix(".tmp")
                    && now.timeIntervalSince1970 - TimeInterval(info.st_ctimespec.tv_sec) >= Self.quietPeriod
            if isExpired, unlink(path) == 0 { deleted += 1 }
        }
        return deleted
    }

    private struct ReadShort: Error {}

    private static func copy(_ path: String, as source: FileState, to url: URL) throws {
        var reader = TranscriptLineReader(path: path, parser: ConversationLines(), maxLineBytes: maxLineBytes)
        try PrivateFileWrite.write(to: url) { handle in
            let filter = try OutputFilter(.compress, using: .lzfse) { data in
                if let data { try handle.write(contentsOf: data) }
            }
            var isAtEnd = false
            while !isAtEnd {
                isAtEnd = reader.readAppended()
                // An empty write ends the stream.
                guard !reader.parser.kept.isEmpty else { continue }
                try filter.write(reader.parser.kept)
                reader.parser.kept.removeAll(keepingCapacity: true)
            }
            try filter.finalize()
            // A read that failed midway stops short of the end, as does a
            // transcript replaced or appended to meanwhile.
            guard reader.readOffset == source.size, FileState(path: path) == source else { throw ReadShort() }
            var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), source.modified.timespec]
            guard futimens(handle.fileDescriptor, &times) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    struct FileState: Equatable {
        struct Time: Equatable {
            let seconds: Int
            let nanoseconds: Int
            var timespec: Darwin.timespec { Darwin.timespec(tv_sec: seconds, tv_nsec: nanoseconds) }
        }

        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modified: Time

        var modifiedDate: Date {
            Date(timeIntervalSince1970: TimeInterval(modified.seconds) + TimeInterval(modified.nanoseconds) / 1e9)
        }

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modified = Time(seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
        }

        /// A regular file readable without following symlinks.
        init?(path: String) {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, access(path, R_OK) == 0 else { return nil }
            self.init(info)
        }
    }
}

/// What a copy keeps of each transcript line (see `ConversationArchive`).
struct ConversationLines: TranscriptLineParser {
    var kept = Data()
    private static let uuidKey = Data(#""uuid":"#.utf8)
    private static let uuidWord = Data(#""uuid""#.utf8)
    private static let typePrefix = Data(#"{"type":""#.utf8)
    private static let toolUseResultWord = Data(#""toolUseResult""#.utf8)
    private static let keptTypeMarkers = ConversationArchive.keptTypes.map { Data("\"\($0)\"".utf8) }
    private static let unicodeEscape = Data([0x5C, 0x75])

    mutating func consume(line: Data) {
        // A key or a type spelled with an escape is read whole.
        if !line.contains(Self.unicodeEscape) {
            if Self.isProgressOrSnapshot(line) {
                guard line.contains(Self.uuidWord) else { return }
            } else if line.starts(with: Self.typePrefix) {
                if !line.contains(Self.uuidWord) {
                    let typeStart = line.index(line.startIndex, offsetBy: Self.typePrefix.count)
                    let typeEnd = line.firstIndex(of: 0x22, from: typeStart) ?? line.endIndex
                    let typeName = String(decoding: line[typeStart..<typeEnd], as: UTF8.self)
                    if !ConversationArchive.keptTypes.contains(typeName),
                       !Self.keptTypeMarkers.contains(where: { line.contains($0) }) {
                        return
                    }
                }
            } else {
                let mayKeep = line.contains(Self.uuidWord) || Self.keptTypeMarkers.contains { line.contains($0) }
                guard mayKeep else { return }
            }
        }
        guard var object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            // Foundation refuses some JSON that Node writes (a lone surrogate
            // where a cut went through an emoji): such a line stays whole.
            if line.contains(Self.uuidKey) {
                kept.append(line)
                kept.append(0x0A)
            }
            return
        }
        guard object["uuid"] != nil || (object["type"] as? String).map(ConversationArchive.keptTypes.contains) == true
        else { return }
        if !line.contains(Self.toolUseResultWord) || object.removeValue(forKey: "toolUseResult") == nil {
            kept.append(line)
        } else if let slim = try? JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes) {
            kept.append(slim)
        } else {
            return
        }
        kept.append(0x0A)
    }
}
