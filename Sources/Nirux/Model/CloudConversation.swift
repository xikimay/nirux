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

    /// The id `session` goes by here, where `here` held it: a new one for Codex once more was said here than the machine knows.
    /// Why: Codex shows a conversation from an index that only reads on, so a file rewritten under it still shows what it said before.
    func id(of session: NiruxCloud.Session, over here: String) throws -> String {
        guard agent == .codex else { return session.id }
        guard let file = try rollout(of: here) else { return here }
        let said = try Self.named(session.id, Data(contentsOf: file), before: here), theirs = Data(session.transcript.utf8)
        let isSame = Self.goesOn(theirs, from: said)
            || Self.goesOn(said, from: theirs) && !Self.isSaid(in: said, since: .init(session: session.id, transcript: theirs))
        // Why: named after both, it is the same on a retry, and never one a machine that added nothing brought here before.
        return isSame ? here : UUID(naming: theirs + Data(here.utf8)).uuidString.lowercased()
    }

    /// What puts `session` where the CLI reads it, as `id`. `sent`: as `CloudTask.conversationWrites` takes it.
    func writes(_ session: NiruxCloud.Session, as id: String, sent: [String: String]) throws -> [CloudTask.Write] {
        switch agent {
        case .codex:
            let transcript = Self.named(id, Data(session.transcript.utf8), before: session.id)
            return [.init(url: try rollout(for: session, as: id), data: transcript, put: Self.grow)]
        case .agy:
            return [.init(url: try database(of: session.id), data: try Self.packed(session)) { try AgyConversation.install($0, in: $1) }]
        default:
            let memory = ProjectMemory.locate(folder: cwd, home: home, environment: environment).directory
            return try CloudTask.conversationWrites(session, projectFolder: claudeFolder, memory: memory, sent: sent)
        }
    }

    /// The file Codex or Antigravity keeps all of `session` in.
    func file(of session: String) throws -> URL {
        let file = agent == .codex ? try rollout(of: session) : try database(of: session)
        guard let file, FileManager.default.fileExists(atPath: file.path) else {
            let folder = agent == .codex ? rollouts : AgyConversation.folder(home: home)
            throw CloudTask.Failure("Its \(agent.name) conversation isn’t in \(folder.path.tildePath(home: home)).")
        }
        // Why: a fork's file starts where it left the other conversation, and points there for what came before.
        let isFork = try agent == .codex
            && Self.meta(Data(contentsOf: file, options: .mappedIfSafe).prefix { $0 != UInt8(ascii: "\n") })?["history_base"] is [String: Any]
        guard !isFork else {
            throw CloudTask.Failure("Its Codex conversation is a fork: what was said before is in another one, which a copy leaves out.")
        }
        return file
    }

    /// Refuses while a program here still runs `session`: what it writes next would be lost, or lose what came back.
    func requireClosed(_ session: String) throws {
        switch agent {
        case .codex: try rollout(of: session).map { try Self.requireClosed($0, agent: agent) }
        case .agy: try Self.requireClosed(database(of: session), agent: agent)
        default: break
        }
    }

    /// The conversations that hold what this Mac said in `session` after each of `helds`, whole. Codex's is `session` itself, which
    /// stays as it is; the others get an id of their own.
    /// `folder`: where Claude Code kept it when that isn't the task's own.
    func setAside(_ session: String, since helds: [CloudCopy.Held], alsoIn folder: String?) throws -> [String] {
        switch agent {
        case .codex:
            guard let said = try rollout(of: session).map({ try Data(contentsOf: $0) }) else { return [] }
            return helds.allSatisfy { Self.isSaid(in: Self.named($0.session, said, before: session), since: $0) } ? [session] : []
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
    private func rollout(for session: NiruxCloud.Session, as id: String) throws -> URL {
        guard let meta = Self.meta(Data(session.transcript.utf8.prefix { $0 != UInt8(ascii: "\n") })), meta["id"] as? String == session.id,
              let began = (meta["timestamp"] as? String).flatMap(TranscriptSearch.date)
        else { throw CloudTask.Failure("The server sent another Codex conversation than the one it named.") }
        if let file = try rollout(of: id) { return file }
        let name = DateFormatter()
        name.locale = Locale(identifier: "en_US_POSIX")
        name.dateFormat = "yyyy/MM/dd/'rollout-'yyyy-MM-dd'T'HH-mm-ss'-'"
        return rollouts.appendingPathComponent(name.string(from: began) + id + ".jsonl")
    }

    /// What a conversation's first `line` says of it, in Codex's file.
    private static func meta(_ line: Data) -> [String: Any]? { line.withUnsafeBytes(TranscriptSearch.object)?["payload"] as? [String: Any] }

    private static func packed(_ session: NiruxCloud.Session) throws -> Data {
        guard let packed = Data(base64Encoded: session.transcript) else {
            throw CloudTask.Failure("The server sent an Antigravity conversation Nirux can’t read.")
        }
        return packed
    }

    private static func requireClosed(_ file: URL, agent: CodingAgent) throws {
        let holders = OpenFiles.holders(of: file.path), program = holders.first(where: OpenFiles.hasTerminal)
        guard let holder = program ?? holders.first else { return }
        // Why: Codex's background server lets go of a conversation a minute after the last window that shows it closed.
        let ask = agent == .codex && program == nil ? "Close it wherever it is open, wait a minute" : "Quit it"
        throw CloudTask.Failure("\(agent.name) still has this conversation open (process \(holder)). \(ask), then try again.")
    }

    /// Codex's conversation `before`, under `id`.
    private static func named(_ id: String, _ rollout: Data, before: String) -> Data {
        let end = rollout.firstIndex(of: UInt8(ascii: "\n")) ?? rollout.endIndex
        let meta = String(decoding: rollout[..<end], as: UTF8.self).replacingOccurrences(of: "\"\(before)\"", with: "\"\(id)\"")
        return Data(meta.utf8) + rollout[end...]
    }

    private static func goesOn(_ rollout: Data, from start: Data) -> Bool { rollout.prefix(start.count) == start }

    private static func isSaid(in rollout: Data, since held: CloudCopy.Held) -> Bool {
        CloudAside.isSaid(in: rollout, since: [held]) { $0["type"] as? String == "response_item" }
    }

    /// Adds to the conversation in `file`, and never changes what it says.
    private static func grow(_ rollout: Data, _ file: URL) throws {
        let said = FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : Data()
        guard !goesOn(said, from: rollout) else { return }
        guard goesOn(rollout, from: said) else { throw CloudReturn.saidMore }
        try rollout.write(to: file, options: .atomic)
    }
}
