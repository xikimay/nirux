import Foundation
import NiruxCore

/// A task's conversations as its agent's CLI keeps them on this Mac: one comes back from the server into the CLI's own file.
struct CloudConversation: Sendable {
    let agent: CodingAgent
    let cwd: String
    let home: String
    var environment = ProcessInfo.processInfo.environment

    /// How much of `session` the server holds.
    func held(_ session: NiruxCloud.Session) throws -> CloudCopy.Held {
        guard agent == .agy else { return .init(session: session.id, transcript: Data(session.transcript.utf8)) }
        return try .init(session: session.id, bytes: session.transcript.utf8.count,
                         digest: AgyConversation.digest(of: Self.packed(session), session: session.id) ?? Data())
    }

    /// What puts `session` where the CLI reads it. `sent`: as `CloudTask.conversationWrites` takes it.
    func writes(_ session: NiruxCloud.Session, sent: [String: String]) throws -> [CloudTask.Write] {
        switch agent {
        case .codex:
            let file = try rollout(for: session)
            return [.init(url: file, data: Data(session.transcript.utf8)) {
                try Self.requireClosed($1, agent: .codex)
                try $0.write(to: $1, options: .atomic)
            }]
        case .agy:
            return [.init(url: try database(of: session.id), data: try Self.packed(session)) {
                try Self.requireClosed($1, agent: .agy)
                try AgyConversation.install($0, in: $1)
            }]
        default:
            let memory = ProjectMemory.locate(folder: cwd, home: home, environment: environment).directory
            return try CloudTask.conversationWrites(session, projectFolder: claudeFolder, memory: memory, sent: sent)
        }
    }

    /// Refuses while a program here still runs `session`: what it writes next would be lost, or lose what came back.
    func requireClosed(_ session: String) throws {
        switch agent {
        case .codex: try rollout(of: session).map { try Self.requireClosed($0, agent: agent) }
        case .agy: try Self.requireClosed(database(of: session), agent: agent)
        default: break
        }
    }

    /// The conversations that hold what this Mac said in `session` after each of `helds`, whole, each under an id of its own.
    /// `folder`: where Claude Code kept it when that isn't the task's own.
    func setAside(_ session: String, since helds: [CloudCopy.Held], alsoIn folder: String?) throws -> [String] {
        switch agent {
        case .codex:
            return try rollout(of: session).flatMap { try Self.setAside($0, session, since: helds) }.map { [$0] } ?? []
        case .agy:
            let file = try database(of: session)
            guard FileManager.default.fileExists(atPath: file.path), let digest = try AgyConversation.digest(of: file),
                  !helds.contains(where: { $0.digest == digest }) else { return [] }
            return [try AgyConversation.copyAside(file, digest: digest)]
        default:
            // Why: one kept elsewhere may be in the task's own folder too, where the machine's takes its place.
            return try [folder.map { URL(fileURLWithPath: $0) }, claudeFolder].compactMap(\.self).compactMap {
                try CloudAside.conversation(session, in: $0, since: helds, to: claudeFolder)
            }
        }
    }

    private var claudeFolder: URL { CloudTask.claudeProjectFolder(cwd: cwd, home: home, environment: environment) }

    private var codexHome: URL { URL(fileURLWithPath: AgentConversationFile.codexHome(home: home, environment: environment)) }
    private var rollouts: URL { codexHome.appendingPathComponent("sessions") }

    private func rollout(of session: String) throws -> URL? {
        if let file = try AgentConversationFile.rollout(of: Self.known(session), under: rollouts) { return file }
        guard try AgentConversationFile.rollout(of: session, under: codexHome.appendingPathComponent("archived_sessions")) == nil else {
            throw CloudTask.Failure("Codex archived this conversation here. Run “codex unarchive \(session)”, then try again.")
        }
        return nil
    }

    private func database(of session: String) throws -> URL { try AgyConversation.folder(home: home).appendingPathComponent(Self.known(session) + ".db") }

    private static func known(_ session: String) throws -> String {
        guard UUID(uuidString: session) != nil else { throw CloudTask.Failure("The server sent a conversation id its CLI doesn’t use.") }
        return session
    }

    /// The file it is in, or the one Codex would have given it here.
    private func rollout(for session: NiruxCloud.Session) throws -> URL {
        let line = Data(session.transcript.utf8.prefix { $0 != UInt8(ascii: "\n") })
        guard let meta = line.withUnsafeBytes(TranscriptSearch.object)?["payload"] as? [String: Any], meta["id"] as? String == session.id,
              let began = (meta["timestamp"] as? String).flatMap(TranscriptSearch.date)
        else { throw CloudTask.Failure("The server sent another Codex conversation than the one it named.") }
        if let file = try rollout(of: session.id) { return file }
        let name = DateFormatter()
        name.locale = Locale(identifier: "en_US_POSIX")
        name.dateFormat = "yyyy/MM/dd/'rollout-'yyyy-MM-dd'T'HH-mm-ss'-'"
        return rollouts.appendingPathComponent(name.string(from: began) + session.id + ".jsonl")
    }

    private static func packed(_ session: NiruxCloud.Session) throws -> Data {
        guard let packed = Data(base64Encoded: session.transcript) else {
            throw CloudTask.Failure("The server sent an Antigravity conversation Nirux can’t read.")
        }
        return packed
    }

    private static func requireClosed(_ file: URL, agent: CodingAgent) throws {
        let holders = OpenFiles.holders(of: file.path)
        if let holder = holders.first(where: { agent != .codex || OpenFiles.hasTerminal($0) }) {
            throw CloudTask.Failure("\(agent.name) still has this conversation open (process \(holder)). Quit it, then try again.")
        }
        // Why: Codex's background server keeps a conversation open after its terminal closed, and reads a replaced file again.
        guard let server = holders.first, CodexTurnEnd.last(inRolloutAt: file.path) == nil else { return }
        throw CloudTask.Failure("Codex still works in this conversation in the background (process \(server)). Let it finish or quit it, then try again.")
    }

    private static func setAside(_ rollout: URL, _ session: String, since helds: [CloudCopy.Held]) throws -> String? {
        let said = try Data(contentsOf: rollout)
        guard CloudAside.isSaid(in: said, since: helds, where: { $0["type"] as? String == "response_item" }) else { return nil }
        let id = UUID(naming: said).uuidString.lowercased(), end = said.firstIndex(of: UInt8(ascii: "\n")) ?? said.endIndex
        let name = rollout.lastPathComponent.dropLast(session.count + ".jsonl".count) + id + ".jsonl"
        let copy = rollout.deletingLastPathComponent().appendingPathComponent(String(name))
        // Why: one kept before may have gone on since.
        guard !FileManager.default.fileExists(atPath: copy.path) else { return id }
        let meta = String(decoding: said[..<end], as: UTF8.self).replacingOccurrences(of: "\"\(session)\"", with: "\"\(id)\"")
        try (Data(meta.utf8) + said[end...]).write(to: copy, options: .atomic)
        return id
    }
}
