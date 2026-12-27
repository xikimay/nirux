import CryptoKit
import Foundation

/// A task handed to Nirux Cloud: until it comes back, its agent runs there
/// and not here, as only one copy may (specs/Handoff.tla in nirux-cloud).
struct CloudTask: Codable, Equatable {
    /// Its id on the server.
    var id: String?
    let server: URL
    /// The conversation it took along.
    var sessionID: String
    /// The hidden branch on origin holding its code, when it went that way.
    let branch: String?
    var taken: CloudSnapshot.Taken
    /// Each memory note's digest as it went online (`CloudTask.digest`).
    var memorySent: [String: String] = [:]
    /// Resume Here asked for it back.
    var returning = false
    var workerID: String?
    var phase: Phase?
    var priorTaskIDs: Set<String>?
    var restoreTarget: String?
    var repositoryURL: String?
    /// Why its last move failed, until the next one starts.
    var failure: String?
    /// Nil in the record of a task sent online: Claude's, always.
    var copiedAgent: CodingAgent?
    var agent: CodingAgent { copiedAgent ?? .claude }

    /// For a session a machine went on with, from the copy this Mac left.
    struct Departure: Codable, Equatable {
        let left: CloudCopy.Left
        /// The one this Mac was in when it heard.
        var conversation: String?
        /// Where Claude Code kept the copied one here, when that isn't under the task's folder.
        var folder: String?
        /// Where this Mac's later work is.
        var aside = CloudAside()
        /// The copy whose return began.
        var returning: Int?
    }
    var departure: Departure?

    /// How its code travels.
    enum Transport: Equatable {
        /// A folder with a `.git` of its own, through the server
        /// (`CloudSnapshot.repositoryArchive`).
        case repository
        /// Pushed to origin on a hidden branch, which the server clones.
        case hiddenBranch(String)
        /// The task's folder, without git.
        case folder
    }

    var transport: Transport {
        if let branch { return .hiddenBranch(branch) }
        return taken.head == nil ? .folder : .repository
    }

    enum Phase: String, Codable {
        /// No import can still take effect, or the returned files have been installed.
        case local
        /// The request may have reached the server. Its absence from a list proves nothing.
        case importing
    }
}

extension CloudTask {
    struct Failure: LocalizedError, Equatable {
        let errorDescription: String?
        init(_ description: String) { errorDescription = description }
    }

    /// Where Claude Code keeps the transcripts of a conversation launched
    /// in `cwd`: `<config>/projects/<cwd, each non-alphanumeric as "-">`.
    static func claudeProjectFolder(cwd: String, home: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        URL(fileURLWithPath: ProjectMemory.configDirectory(home: home, environment: environment))
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(ProjectMemory.encodedProjectName(cwd.realPath ?? cwd), isDirectory: true)
    }

    /// The text files of the project's memory folder, by path under it.
    static func notes(in memory: URL) -> [String: String] {
        (FileManager.default.enumerator(at: memory, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects ?? [])
            .compactMap { $0 as? URL }
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .reduce(into: [String: String]()) { notes, file in
                let path = String(file.standardizedFileURL.path.dropFirst(memory.standardizedFileURL.path.count + 1))
                notes[path] = try? String(contentsOf: file, encoding: .utf8)
            }
    }

    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Refuses a request Cloudflare would: past `CloudSnapshot.maxUploadBytes` as sent.
    static func checkSize(_ body: some Encodable) throws {
        let size = try JSONEncoder().encode(body).count
        guard size > CloudSnapshot.maxUploadBytes else { return }
        let total = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
        throw Failure("The conversation and the files come to \(total) as sent: Cloudflare takes at most 100 MB in one request.")
    }

    /// Puts a conversation back where Claude Code reads it: the transcript
    /// in `projectFolder`, under the id Claude goes on with; a note in
    /// `memory` only where it changed online, beside the one here
    /// (".from-nirux-cloud") when it changed here too. `sent`: each note's
    /// digest as it went online.
    static func restore(_ session: NiruxCloud.Session, projectFolder: URL, memory: URL, sent: [String: String]) throws {
        let writes = try conversationWrites(session, projectFolder: projectFolder, memory: memory, sent: sent)
        for write in writes { try write.install() }
    }

    struct Write: Sendable {
        let url: URL
        let data: Data
        var put: @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }

        func install() throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try put(data, url)
        }
    }

    static func conversationWrites(
        _ session: NiruxCloud.Session, projectFolder: URL, memory: URL, sent: [String: String]
    ) throws -> [Write] {
        guard !session.id.isEmpty, session.id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
            throw Failure("The server sent a conversation id Claude Code doesn’t use.")
        }
        var writes = [(projectFolder.appendingPathComponent(session.id + ".jsonl"), session.transcript)]
        for (path, text) in session.memory {
            let parts = path.split(separator: "/")
            guard !path.hasPrefix("/"), !parts.isEmpty, !parts.contains("..") else {
                throw Failure("The server sent a memory note outside the memory folder.")
            }
            let online = digest(text)
            guard online != sent[path] else { continue }
            let url = memory.appendingPathComponent(path)
            guard url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(memory.resolvingSymlinksInPath().standardizedFileURL.path + "/") else {
                throw Failure("The server sent a memory note outside the memory folder.")
            }
            let here = (try? String(contentsOf: url, encoding: .utf8)).map(digest)
            let changedHereToo = here != nil && here != sent[path] && here != online
            writes.append((changedHereToo ? url.appendingPathExtension("from-nirux-cloud") : url, text))
        }
        let paths = Set(writes.map { $0.0.standardizedFileURL.path })
        guard paths.count == writes.count else { throw Failure("Two returned notes need the same file.") }
        return try writes.map { url, text in
            var parent = url.deletingLastPathComponent()
            var directory: ObjCBool = false
            while !FileManager.default.fileExists(atPath: parent.path, isDirectory: &directory) {
                guard !paths.contains(parent.standardizedFileURL.path), parent.path != "/" else {
                    throw Failure("A returned note conflicts with another file.")
                }
                parent.deleteLastPathComponent()
            }
            guard directory.boolValue, FileManager.default.isWritableFile(atPath: parent.path),
                  !FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) || !directory.boolValue else {
                throw Failure("Nirux can’t write the returned conversation or notes.")
            }
            return Write(url: url, data: Data(text.utf8))
        }
    }
}

struct CloudBranchCleanup: Codable, Hashable, Sendable {
    let checkout: String
    let repositoryURL: String?
    let branch: String
    let tip: String

    init?(task: CloudTask, cwd: String) {
        guard let branch = task.branch, let tip = task.restoreTarget ?? task.taken.commit else { return nil }
        checkout = AgentSessionRecord.mainCheckout(ofWorktreeAt: cwd) ?? cwd
        repositoryURL = task.repositoryURL ?? (try? CloudSnapshot.originURL(in: cwd))
        self.branch = branch
        self.tip = tip
    }

    func removeBranch() throws {
        guard branch.hasPrefix("nirux/online/"),
              try repositoryURL.map({ try CloudSnapshot.originURL(in: checkout) == CloudSnapshot.cloneURL(of: $0) }) ?? true else {
            throw CloudTask.Failure("The original repository is no longer at this checkout.")
        }
        try CloudSnapshot.deleteBranch(branch, at: tip, in: checkout)
    }
}
