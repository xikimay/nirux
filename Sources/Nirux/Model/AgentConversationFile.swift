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
            store = Self.codexHome(home: home, environment: environment)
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
        let home = URL(fileURLWithPath: store)
        return try? Self.rollout(of: session, under: home.appendingPathComponent("sessions"), home.appendingPathComponent("archived_sessions")) != nil
    }

    static func codexHome(home: String, environment: [String: String]) -> String {
        environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.codex"
    }

    /// The file of Codex's thread `session` under `roots`; throws when none is found and a folder there can't be read.
    static func rollout(of session: String, under roots: URL...) throws -> URL? {
        var unreadable: Error?
        for root in roots {
            let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) { _, error in
                if !fileNotFound(error) { unreadable = error }
                return true
            }
            while let file = entries?.nextObject() as? URL {
                let name = file.lastPathComponent.lowercased()
                if name.hasPrefix("rollout-"), name.hasSuffix("-" + session.lowercased() + ".jsonl") { return file }
            }
        }
        if let unreadable { throw unreadable }
        return nil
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
