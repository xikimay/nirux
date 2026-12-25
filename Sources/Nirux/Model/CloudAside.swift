import CryptoKit
import Foundation

/// What this Mac did in a session after the copy a machine went on from, kept apart before the machine's work takes its place.
/// Named after what it holds: doing it again makes nothing new.
struct CloudAside: Codable, Equatable, Sendable {
    /// The branches that hold its code, or the folders.
    var code: [String] = []
    /// The conversations that hold its words.
    var conversations: [String] = []
    /// The agent of each that isn't Claude's.
    var agents: [String: CodingAgent]?

    init(code: [String] = [], conversations: [String] = [], agent: CodingAgent = .claude) {
        (self.code, self.conversations) = (code, conversations)
        agents = agent == .claude || conversations.isEmpty ? nil : Dictionary(conversations.map { ($0, agent) }) { first, _ in first }
    }

    var isEmpty: Bool { self == CloudAside() }

    mutating func add(_ other: CloudAside) {
        for name in other.code where !code.contains(name) { code.append(name) }
        for id in other.conversations where !conversations.contains(id) { conversations.append(id) }
        if let theirs = other.agents { agents = (agents ?? [:]).merging(theirs) { $1 } }
    }

    /// What opens each conversation.
    var commands: [String] {
        conversations.map { id in
            let agent = agents?[id] ?? .claude
            return [agent.rawValue, agent.resumeArgument, id].compactMap(\.self).joined(separator: " ")
        }
    }
}

extension CloudTask {
    /// This task with what the Mac did since the copy kept apart, and `taken` as the Mac is now, for the machine's work to replace.
    /// `session`: the conversation that comes back, in the copy `number`.
    func settingAside(for session: String, number: Int, title: String, cwd: String, home: String) throws -> CloudTask {
        // Why: once that copy's return began, what is here may already be the machine's. A later copy starts over.
        guard let departure, restoreTarget == nil || departure.returning != number else { return self }
        let left = departure.left
        let (now, code) = try left.code.head == nil
            ? CloudAside.folder(URL(fileURLWithPath: cwd).resolvingSymlinksInPath(), since: left.code)
            : CloudAside.repository(cwd, since: left.code, known: taken.content, title: title)
        // Why: a copy whose answer was lost may have held another conversation.
        let held = left.held.session == session ? left.held : CloudCopy.Held(session: session, transcript: Data())
        let said = try CloudConversation(agent: agent, cwd: cwd, home: home).setAside(since: held, alsoIn: departure.folder)
        let another = departure.conversation.flatMap { $0 == session ? nil : $0 }
        var task = self
        (task.sessionID, task.taken, task.restoreTarget) = (session, now, nil)
        task.departure?.returning = number
        task.departure?.aside.add(CloudAside(code: [code].compactMap { $0 }, conversations: said + [another].compactMap { $0 }, agent: agent))
        return task
    }

    /// Frees the index for the machine's work. Only once what it held is set aside, and saved so.
    func unstage(in cwd: String) throws {
        guard departure?.left.code.head != nil, restoreTarget == nil else { return }
        try CloudSnapshot.git(["read-tree", "HEAD"], in: cwd)
    }
}

extension CloudAside {
    /// Refuses a repository where the machine's work couldn't take the place of `left`: another branch, or a merge under way.
    static func requireBranch(of left: CloudSnapshot.Taken, in cwd: String) throws {
        guard left.head != nil else { return }
        let here = try "refs/heads/" + CloudSnapshot.place(of: cwd).branch
        guard here == left.localBranch else {
            let name = left.localBranch?.replacingOccurrences(of: "refs/heads/", with: "") ?? ""
            throw CloudTask.Failure("This session’s work is on the branch \(name). Switch to it here, then try again.")
        }
    }

    /// The code in `cwd`, and the branch that holds it if it changed since `left`: its commits, what was staged, then the files.
    /// Those of `known` count even where a .gitignore leaves them out.
    static func repository(
        _ cwd: String, since left: CloudSnapshot.Taken, known: String, title: String
    ) throws -> (now: CloudSnapshot.Taken, branch: String?) {
        @discardableResult
        func git(_ arguments: [String]) throws -> String { try CloudSnapshot.git(arguments, in: cwd, environment: CloudSnapshot.identity) }
        try requireBranch(of: left, in: cwd)
        let head = try git(["rev-parse", "HEAD"])
        let staged = try git(["write-tree"]), content = try CloudSnapshot.tree(in: cwd, staged: staged, known: known)
        let now = CloudSnapshot.Taken(commit: nil, head: head, content: content, localBranch: left.localBranch)
        let committed = try CloudSnapshot.entries(in: head, cwd: cwd), files = try CloudSnapshot.entries(in: content, cwd: cwd)
        let isStagedOnly = try CloudSnapshot.entries(in: staged, cwd: cwd).contains { files[$0] != $1 && committed[$0] != $1 }
        var name: String?
        if isStagedOnly || head != left.head || content != left.content {
            var tip = head
            for (tree, what) in [(staged, "what was staged"), (content, "the files")] where try tree != git(["rev-parse", tip + "^{tree}"]) {
                tip = try git(["commit-tree", tree, "-p", tip, "-m", "Nirux Cloud: \(what) here when the session came back"])
            }
            let id = CloudTask.digest([head, staged, content].joined(separator: " "))
            let aside = CloudSnapshot.branch(title: title, taskID: id, under: "nirux/aside/")
            if (try? git(["rev-parse", "--verify", "--quiet", "refs/heads/" + aside])) == nil { try git(["branch", "--no-track", aside, tip]) }
            name = aside
        }
        return (now, name)
    }

    /// The files of `folder`, and the folder beside it that holds them if they changed since `left`.
    static func folder(_ folder: URL, since left: CloudSnapshot.Taken) throws -> (now: CloudSnapshot.Taken, folder: String?) {
        let now = try CloudSnapshot.takeFolder(folder)
        guard now.content != left.content else { return (now, nil) }
        let files = FileManager.default, parent = folder.deletingLastPathComponent()
        let aside = parent.appendingPathComponent("\(folder.lastPathComponent) aside \(now.content.prefix(8))")
        if !files.fileExists(atPath: aside.path) {
            let making = parent.appendingPathComponent(".nirux-" + UUID().uuidString)
            defer { try? files.removeItem(at: making) }
            try files.createDirectory(at: making, withIntermediateDirectories: false)
            for path in try CloudSnapshot.files(of: folder) {
                let copy = making.appendingPathComponent(path)
                try files.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
                try files.copyItem(at: folder.appendingPathComponent(path), to: copy)
            }
            try files.moveItem(at: making, to: aside)
        }
        return (now, aside.path)
    }

    /// The conversation that holds this Mac's of `source`, whole, if something was said in it after `held`.
    static func conversation(in source: URL, since held: CloudCopy.Held, to folder: URL) throws -> String? {
        let transcript = source.appendingPathComponent(held.session + ".jsonl")
        guard FileManager.default.fileExists(atPath: transcript.path) else { return nil }
        let said = try Data(contentsOf: transcript)
        guard holds(added(to: said, since: held), where: {
            TranscriptSearch.message(in: $0) != nil || $0["type"] as? String == "assistant" && !TranscriptSearch.isAside($0)
        }) else { return nil }
        let id = UUID(naming: said).uuidString.lowercased()
        // Why: the files its lines name stay in the folder of the session they come from.
        func field(_ session: String) -> String { #""sessionId":"\#(session)""# }
        let copy = String(decoding: said, as: UTF8.self).replacingOccurrences(of: field(held.session), with: field(id))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(copy.utf8).write(to: folder.appendingPathComponent(id + ".jsonl"), options: .atomic)
        return id
    }
}

extension CloudAside {
    /// What `said` holds past `held`; all of it when it doesn't start with that.
    static func added(to said: Data, since held: CloudCopy.Held) -> Data {
        let goesOn = said.count >= held.bytes && CloudCopy.Held(session: held.session, transcript: said.prefix(held.bytes)) == held
        return said.dropFirst(goesOn ? held.bytes : 0)
    }

    static func holds(_ lines: Data, where isSaid: ([String: Any]) -> Bool) -> Bool {
        var found = false
        lines.forEachLine { line in
            guard !found, let object = line.withUnsafeBytes(TranscriptSearch.object) else { return }
            found = isSaid(object)
        }
        return found
    }
}

extension UUID {
    /// The same for the same `data`.
    init(naming data: Data) {
        var bytes = Array(SHA256.hash(data: data).prefix(16))
        (bytes[6], bytes[8]) = (bytes[6] & 0x0F | 0x80, bytes[8] & 0x3F | 0x80)
        self = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}
