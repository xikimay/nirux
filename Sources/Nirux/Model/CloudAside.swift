import CryptoKit
import Foundation

/// What this Mac did in a session after the copy a machine went on from, kept apart before the machine's work takes its place.
/// Named after what it holds: doing it again makes nothing new.
struct CloudAside: Codable, Equatable, Sendable {
    /// The branch that holds its code, or the folder.
    var code: String?
    /// The conversation that holds its words.
    var conversation: String?
}

extension CloudTask {
    /// This task with what the Mac did since the copy kept apart, and `taken` as the Mac is now, for the machine's work to replace.
    /// `session`: the conversation that comes back.
    func settingAside(for session: String, title: String, cwd: String, home: String) throws -> CloudTask {
        // Why: once the return began, what is here may already be the machine's.
        guard let departure, restoreTarget == nil else { return self }
        let left = departure.left
        let (now, code) = try left.code.head == nil
            ? CloudAside.folder(URL(fileURLWithPath: cwd).resolvingSymlinksInPath(), since: left.code)
            : CloudAside.repository(cwd, since: left.code, title: title)
        // Why: a copy whose answer was lost may have held another conversation.
        let held = left.held.session == session ? left.held : CloudCopy.Held(session: session, transcript: Data())
        let conversation = try CloudAside.conversation(in: Self.claudeProjectFolder(cwd: cwd, home: home), since: held)
        var task = self
        task.sessionID = session
        task.taken = now
        task.departure?.aside = CloudAside(code: code ?? departure.aside.code, conversation: conversation ?? departure.aside.conversation)
        return task
    }
}

extension CloudAside {
    /// The code in `cwd`, and the branch that holds it if it changed since `left`: its commits, what was staged, then the files.
    static func repository(_ cwd: String, since left: CloudSnapshot.Taken, title: String) throws -> (now: CloudSnapshot.Taken, branch: String?) {
        @discardableResult
        func git(_ arguments: [String]) throws -> String { try CloudSnapshot.git(arguments, in: cwd, environment: CloudSnapshot.identity) }
        let place = try CloudSnapshot.place(of: cwd)
        guard let branch = left.localBranch, "refs/heads/" + place.branch == branch else {
            let name = left.localBranch?.replacingOccurrences(of: "refs/heads/", with: "") ?? ""
            throw CloudTask.Failure("This session’s work is on the branch \(name). Switch to it here, then try again.")
        }
        let head = try git(["rev-parse", "HEAD"])
        let staged = try git(["write-tree"]), content = try CloudSnapshot.tree(in: cwd)
        let now = CloudSnapshot.Taken(commit: nil, head: head, content: content, localBranch: branch)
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

    /// The conversation that holds this Mac's, whole, if something was said in it after `held`.
    static func conversation(in folder: URL, since held: CloudCopy.Held) throws -> String? {
        let transcript = folder.appendingPathComponent(held.session + ".jsonl")
        guard FileManager.default.fileExists(atPath: transcript.path) else { return nil }
        let said = try Data(contentsOf: transcript)
        let goesOn = said.count >= held.bytes && CloudCopy.Held(session: held.session, transcript: said.prefix(held.bytes)) == held
        var isSaid = false
        said.dropFirst(goesOn ? held.bytes : 0).forEachLine { line in
            guard !isSaid, let object = line.withUnsafeBytes(TranscriptSearch.object) else { return }
            isSaid = TranscriptSearch.message(in: object) != nil || object["type"] as? String == "assistant" && !TranscriptSearch.isAside(object)
        }
        guard isSaid else { return nil }
        let id = UUID(naming: said).uuidString.lowercased()
        // Why: the files its lines name stay in the folder of the session they come from.
        func field(_ session: String) -> String { #""sessionId":"\#(session)""# }
        let copy = String(decoding: said, as: UTF8.self).replacingOccurrences(of: field(held.session), with: field(id))
        try Data(copy.utf8).write(to: folder.appendingPathComponent(id + ".jsonl"), options: .atomic)
        return id
    }
}

private extension UUID {
    init(naming data: Data) {
        var bytes = Array(SHA256.hash(data: data).prefix(16))
        (bytes[6], bytes[8]) = (bytes[6] & 0x0F | 0x80, bytes[8] & 0x3F | 0x80)
        self = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}
