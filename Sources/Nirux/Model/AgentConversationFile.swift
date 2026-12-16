import Foundation

struct AgentConversationFile: Equatable, Sendable {
    let agent: CodingAgent
    let session: String
    let recordedPath: String?
    let store: String

    init?(agent: CodingAgent, session: String, recordedPath: String?, home: String, environment: [String: String]) {
        guard UUID(uuidString: session) != nil else { return nil }
        switch agent {
        case .claude:
            store = ProjectMemory.configDirectory(home: home, environment: environment) + "/projects"
        case .codex:
            store = environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.codex"
        default: return nil
        }
        self.agent = agent
        self.session = session.lowercased()
        self.recordedPath = recordedPath
    }

    /// An unreadable store leaves the resume to its CLI.
    var isMissing: Bool { exists == false }

    var exists: Bool? {
        let files = FileManager.default
        if let recordedPath, files.fileExists(atPath: recordedPath) { return true }
        guard store.hasPrefix("/") else { return nil }
        if agent == .claude {
            do {
                return try Self.claudeTranscriptExists(sessionID: session, in: store)
            } catch {
                return Self.fileNotFound(error) ? false : nil
            }
        }
        var readable = true
        for directory in ["sessions", "archived_sessions"] {
            let root = URL(fileURLWithPath: store).appendingPathComponent(directory)
            let entries = files.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) { _, error in
                if !Self.fileNotFound(error) { readable = false }
                return true
            }
            while let file = entries?.nextObject() as? URL {
                let name = file.lastPathComponent.lowercased()
                if name.hasPrefix("rollout-"), name.hasSuffix("-" + session + ".jsonl") { return true }
            }
        }
        return readable ? false : nil
    }

    private static func fileNotFound(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code)
    }

    /// Claude's own transcript of the session, in any project folder.
    static func claudeTranscriptExists(sessionID: String, in projects: String) throws -> Bool {
        try FileManager.default.contentsOfDirectory(atPath: projects).contains { folder in
            FileManager.default.fileExists(atPath: "\(projects)/\(folder)/\(sessionID).jsonl")
        }
    }
}
