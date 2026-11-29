import Foundation

/// A task handed to Nirux Cloud: until it comes back, its agent runs there
/// and not here, as only one copy may (specs/Handoff.tla in nirux-cloud).
struct CloudTask: Codable, Equatable {
    /// Its id on the server.
    let id: String
    let server: URL
    /// The Claude conversation it took along.
    let sessionID: String
    /// The hidden branch holding its code; nil for a folder task.
    let branch: String?
    let taken: CloudSnapshot.Taken
    /// Resume Here asked for it back.
    var returning = false
}

extension CloudTask {
    struct Failure: LocalizedError, Equatable {
        let errorDescription: String?
        init(_ description: String) { errorDescription = description }
    }

    /// The conversation as it goes online: its transcript, and the text
    /// files of the project's memory folder.
    static func session(id: String, transcript: URL, memory: URL, archive: Data?) throws -> NiruxCloud.Session {
        let notes = (FileManager.default.enumerator(at: memory, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects ?? [])
            .compactMap { $0 as? URL }
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .reduce(into: [String: String]()) { notes, file in
                let path = String(file.standardizedFileURL.path.dropFirst(memory.standardizedFileURL.path.count + 1))
                notes[path] = try? String(contentsOf: file, encoding: .utf8)
            }
        let session = NiruxCloud.Session(
            id: id, transcript: try String(contentsOf: transcript, encoding: .utf8), memory: notes,
            archive: archive?.base64EncodedString()
        )
        let size = session.transcript.utf8.count + notes.values.reduce(0) { $0 + $1.utf8.count } + (session.archive?.utf8.count ?? 0)
        guard size <= CloudSnapshot.maxUploadBytes else {
            let total = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            throw Failure("The conversation and the files come to \(total): Cloudflare takes at most 100 MB in one request.")
        }
        return session
    }

    /// Puts a conversation back where Claude Code reads it: the transcript
    /// in `projectFolder`, the notes in `memory`, never outside it.
    static func restore(_ session: NiruxCloud.Session, projectFolder: URL, memory: URL) throws {
        let notes = try session.memory.map { path, text in
            let parts = path.split(separator: "/")
            guard !path.hasPrefix("/"), !parts.isEmpty, !parts.contains("..") else {
                throw Failure("The server sent a memory file outside the memory folder.")
            }
            return (memory.appendingPathComponent(path), text)
        }
        for (url, text) in [(projectFolder.appendingPathComponent(session.id + ".jsonl"), session.transcript)] + notes {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url, options: .atomic)
        }
    }
}
