import Foundation

/// A return is prepared before its target is checkpointed. Every write after that checkpoint can be replayed.
struct CloudReturn: Sendable {
    private enum Code: Sendable {
        case tip(String)
        case repository(head: String, tree: String)
        case folder(URL)

        /// `target`: the tip or the folder's digest.
        func taken(on branch: String?, as target: String) -> CloudSnapshot.Taken {
            switch self {
            case .tip: .init(commit: nil, head: target, content: target, localBranch: branch)
            case .repository(let head, let tree): .init(commit: nil, head: head, content: tree, localBranch: branch)
            case .folder: .init(commit: nil, head: nil, content: target)
            }
        }
    }

    private let folder: URL
    private let taken: CloudSnapshot.Taken
    private let code: Code
    private let conversation: [CloudTask.Write]
    /// Refuses while a program here runs the conversation, or once more was said in it than what is kept apart.
    private let requireReplaceable: @Sendable () throws -> Void
    private let retry: Bool
    /// What is installed, the same on a retry: a commit, a HEAD and a tree, a folder's digest.
    let target: String
    /// What the server holds, as installed here: the next copy follows it.
    let left: CloudCopy.Left

    init(
        session: NiruxCloud.Session, online: CloudTask, cwd: String, home: String, environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        folder = URL(fileURLWithPath: cwd).resolvingSymlinksInPath()
        taken = online.taken
        retry = online.restoreTarget != nil
        let kept = CloudConversation(agent: online.agent, cwd: cwd, home: home, environment: environment), held = try kept.held(session)
        conversation = try kept.writes(session, as: online.sessionID, sent: online.memorySent)
        let (id, departure) = (online.sessionID, online.departure)
        requireReplaceable = {
            guard let departure else { return }
            try kept.requireClosed(id)
            let here = departure.left.local(of: session.id)
            let said = try Set([id, here]).flatMap {
                try kept.setAside($0, since: [departure.left.held, held], alsoIn: departure.folder)
            }.filter { $0 != id }
            guard try kept.id(of: session, over: here) == id, said.allSatisfy(departure.aside.conversations.contains) else { throw Self.saidMore }
        }
        switch online.transport {
        case .repository where online.departure != nil:
            guard case .repository(let url, let base, let branch, let head, let tree, let pack)? = session.code else { throw Self.noCode }
            let copy = CloudSnapshot.Code(url: url, base: base, branch: branch, head: head, tree: tree, pack: pack)
            // Why: the branch follows the machine's from the HEAD of the copy, wherever this Mac took it since.
            let over = CloudSnapshot.Taken(commit: nil, head: online.departure?.left.code.head, content: online.taken.content)
            let returned = try CloudSnapshot.receive(copy, over: over, sessionID: online.sessionID, in: cwd)
            (code, target) = (.repository(head: returned.head, tree: returned.tree), returned.head + " " + returned.tree)
        case .hiddenBranch(let branch):
            let tip = try online.restoreTarget ?? CloudSnapshot.returnTip(branch, taken: online.taken, in: cwd)
            (code, target) = (.tip(tip), tip)
        case .repository:
            let returned = try Self.unpacked(Self.archive(of: session)) { stage in
                try CloudSnapshot.returnedRepository(stage, taken: online.taken, sessionID: online.sessionID, in: cwd)
            }
            (code, target) = (.repository(head: returned.head, tree: returned.tree), returned.head + " " + returned.tree)
        case .folder:
            let stage = try Self.unpacked(Self.archive(of: session), keep: true) { $0 }
            do {
                target = try CloudSnapshot.digest(of: stage)
            } catch {
                try? FileManager.default.removeItem(at: stage)
                throw error
            }
            code = .folder(stage)
        }
        left = CloudCopy.Left(
            held: held, code: code.taken(on: online.taken.localBranch, as: target),
            notes: session.memory.mapValues(CloudTask.digest), here: online.sessionID == session.id ? nil : online.sessionID
        )
        do {
            guard online.restoreTarget == nil || online.restoreTarget == target else { throw CloudTask.Failure("The returned files changed during recovery.") }
            try requireReplaceable()
        } catch {
            discard()
            throw error
        }
    }

    static let saidMore = CloudTask.Failure("More was said here meanwhile. Try again: it will be kept apart first.")
    private static let noCode = CloudTask.Failure("The server sent no files for this task.")

    private static func archive(of session: NiruxCloud.Session) throws -> Data {
        if case .folder(let archive)? = session.code { return archive }
        guard let archive = session.archive.flatMap({ Data(base64Encoded: $0) }) else { throw noCode }
        return archive
    }

    /// `archive` extracted to a folder of its own, removed after `body` unless `keep`.
    private static func unpacked<T>(_ archive: Data, keep: Bool = false, _ body: (URL) throws -> T) throws -> T {
        let stage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        var kept = false
        defer { if !kept { try? FileManager.default.removeItem(at: stage) } }
        try CloudSnapshot.extract(archive, to: stage)
        let result = try body(stage)
        kept = keep
        return result
    }

    func discard() {
        if case .folder(let stage) = code { try? FileManager.default.removeItem(at: stage) }
    }

    func apply() throws {
        switch code {
        case .tip(let tip): try CloudSnapshot.applyTip(tip, taken: taken, in: folder.path, retry: retry)
        case .repository(let head, let tree):
            try CloudSnapshot.applyReturn(head: head, tree: tree, taken: taken, in: folder.path, retry: retry)
        case .folder(let stage): try CloudSnapshot.installFolder(stage, into: folder, taken: taken, retry: retry)
        }
        try requireReplaceable()
        for write in conversation { try write.install() }
    }
}

/// How long Resume Here waits for the server to hand a task back, and what
/// the row says meanwhile, from the status the server gives its agent. A
/// runner asked for the task stops it, says "stopped" and hands over; a
/// status that stays where it was says why nothing comes.
enum CloudReturnWait {
    /// The most it waits in all. Asking again is safe.
    static let limit: TimeInterval = 600
    /// How long a status may stay put before the wait says why.
    static let quiet: TimeInterval = 120
    static let handOver: TimeInterval = 300

    static func step(status: String?, of agent: CodingAgent) -> String {
        switch status {
        case "working": "\(agent.name) ends its turn on the server"
        case "stopped": "the server hands it back"
        default: "\(agent.name) stops on the server"
        }
    }

    /// Why to stop waiting, `waited` seconds in, the server saying
    /// `status` for the last `unchanged`; nil: wait on.
    static func verdict(status: String?, of agent: CodingAgent, waited: TimeInterval, unchanged: TimeInterval) -> String? {
        switch status {
        case "idle" where unchanged >= quiet:
            return "\(agent.name) didn’t stop on the server within 2 minutes: its runner may not be running. Check it on the server "
                + "(docker compose logs runner), then retry."
        case "needs-you" where unchanged >= quiet:
            return "\(agent.name) waits for an answer on the server and didn’t stop: answer it in Nirux Cloud’s page, then retry."
        case "stopped" where unchanged >= handOver:
            return "\(agent.name) stopped on the server, but the hand-back didn’t come within 5 minutes: the server may have refused it "
                + "(an archive past its size limit). Check its runner’s log, then retry."
        default:
            guard waited >= limit else { return nil }
            return "The server hasn’t handed the task back within 10 minutes, so where it stands is unknown. "
                + "Retrying asks again: nothing moves twice."
        }
    }
}
