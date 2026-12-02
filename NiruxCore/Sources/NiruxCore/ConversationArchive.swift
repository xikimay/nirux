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
public struct ConversationArchive: Sendable {
    public static let folderName = "conversations"
    public static let quietPeriod: TimeInterval = 3600
    public static let retention: TimeInterval = 365 * 86_400
    static let fileExtension = ".jsonl.lzfse"
    /// Lines that aren't in the chain but say what the session was.
    static let keptTypes: Set<String> = ["summary", "custom-title", "agent-name", "pr-link"]
    /// A longer line (an image, a huge tool result) is left out, and with it
    /// what came before it in a resume.
    static let maxLineBytes = 64 << 20

    public let folder: URL

    public init(spaceFolder: URL) {
        folder = spaceFolder.appendingPathComponent(Self.folderName, isDirectory: true)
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
    }

    /// Nil for anything but a session id, which names the file.
    public func copyURL(sessionID: String) -> URL? {
        UUID(uuidString: sessionID).map { folder.appendingPathComponent($0.uuidString.lowercased() + Self.fileExtension) }
    }

    /// Copies each quiet transcript whose copy is missing or older, then
    /// deletes the copies past `retention`.
    public func update(_ transcripts: [Transcript], now: Date) -> Pass {
        var pass = Pass()
        for transcript in transcripts {
            guard let url = copyURL(sessionID: transcript.sessionID),
                  let source = FileState(path: transcript.path),
                  (Self.quietPeriod..<Self.retention).contains(now.timeIntervalSince(source.modifiedDate)),
                  FileState(path: url.path)?.modified != source.modified
            else { continue }
            do {
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
                )
                try Self.copy(transcript.path, as: source, to: url)
                pass.copied.append(transcript.sessionID)
            } catch {
                pass.failed.append(transcript.sessionID)
            }
        }
        pass.deleted = deleteExpired(now: now)
        return pass
    }

    /// Copies past `retention`, and what a copy cut short left behind.
    private func deleteExpired(now: Date) -> Int {
        var deleted = 0
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            let path = folder.appendingPathComponent(name).path
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            let age = now.timeIntervalSince(FileState(info).modifiedDate)
            let isExpired = name.hasSuffix(Self.fileExtension) ? age >= Self.retention
                : name.hasPrefix(".") && name.hasSuffix(".tmp") && age >= Self.quietPeriod
            if isExpired, unlink(path) == 0 { deleted += 1 }
        }
        return deleted
    }

    private struct ChangedWhileCopied: Error {}

    private static func copy(_ path: String, as source: FileState, to url: URL) throws {
        var reader = TranscriptLineReader(path: path, parser: ConversationLines(), maxLineBytes: maxLineBytes)
        try PrivateFileWrite.write(to: url) { handle in
            let filter = try OutputFilter(.compress, using: .lzfse) { data in
                if let data { try handle.write(contentsOf: data) }
            }
            var isAtEnd = false
            while !isAtEnd {
                isAtEnd = reader.readAppended()
                try filter.write(reader.parser.kept)
                reader.parser.kept.removeAll(keepingCapacity: true)
            }
            try filter.finalize()
            guard FileState(path: path) == source else { throw ChangedWhileCopied() }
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

        /// A regular file that opens for reading, never through a link.
        init?(path: String) {
            let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { return nil }
            defer { close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            self.init(info)
        }
    }
}

/// What a copy keeps of each transcript line (see `ConversationArchive`).
struct ConversationLines: TranscriptLineParser {
    var kept = Data()

    mutating func consume(line: Data) {
        guard var object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              object["uuid"] != nil || (object["type"] as? String).map(ConversationArchive.keptTypes.contains) == true
        else { return }
        if object.removeValue(forKey: "toolUseResult") == nil {
            kept.append(line)
        } else if let slim = try? JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes) {
            kept.append(slim)
        } else {
            return
        }
        kept.append(0x0A)
    }
}
