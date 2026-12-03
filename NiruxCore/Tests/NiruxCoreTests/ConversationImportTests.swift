import Foundation
@testable import NiruxCore
import Testing

struct ConversationImportTests {
    private let now = Date()

    private func conversation(
        _ id: String, agent: FirstRunScan.Agent = .claude, repository: String?, folderExists: Bool = true, hoursAgo: Double
    ) -> FirstRunScan.Conversation {
        FirstRunScan.Conversation(
            agent: agent, sessionID: id, transcriptPath: "/t/\(id).jsonl", folder: repository ?? "/notes",
            folderExists: folderExists, branch: nil, repository: repository, title: nil,
            lastActivity: now.addingTimeInterval(-hoursAgo * 3600)
        )
    }

    private func list(
        _ conversations: [FirstRunScan.Conversation], known: Set<String> = [], open: Set<String> = [], codexHeld: Set<String>? = []
    ) -> ConversationImport {
        let scan = FirstRunScan(installedAgents: [.claude, .codex], conversations: conversations, repositories: [], runningAgents: 0)
        return ConversationImport.list(
            scan, isKnown: { known.contains($0.sessionID) }, openClaudeSessions: open, codexHeldFiles: codexHeld, now: now
        )
    }

    @Test func groupsByRepositoryNewestFirstWithoutRepositoryLast() {
        let imported = list([
            conversation("loose", repository: nil, hoursAgo: 1),
            conversation("web-1", repository: "/code/web", hoursAgo: 2),
            conversation("api-1", repository: "/code/api", hoursAgo: 3),
            conversation("web-2", repository: "/code/web", hoursAgo: 4),
            conversation("known", repository: "/code/api", hoursAgo: 5),
        ], known: ["known"])

        #expect(imported.groups.map(\.repository) == ["/code/web", "/code/api", nil])
        #expect(imported.groups.map { $0.rows.map(\.conversation.sessionID) } == [["web-1", "web-2"], ["api-1"], ["loose"]])
    }

    @Test func checksTheNewestReadyOnesOfTheLastTwoDays() {
        let recent = (0..<8).map { conversation("recent-\($0)", repository: "/code/web", hoursAgo: Double($0)) }
        let imported = list(recent + [
            conversation("gone", repository: nil, folderExists: false, hoursAgo: 0.5),
            conversation("old", repository: "/code/web", hoursAgo: 49),
        ])

        let checked = imported.rows.filter(\.isPreselected).map(\.conversation.sessionID)
        #expect(checked == (0..<ConversationImport.preselectedLimit).map { "recent-\($0)" })
        #expect(imported.rows.first { $0.conversation.sessionID == "gone" }?.availability == .noFolder)
        #expect(imported.rows.first { $0.conversation.sessionID == "old" }?.isPreselected == false)
    }

    @Test func aConversationAnAgentMayHoldIsNotReady() {
        let conversations = [
            conversation("held", repository: "/code/web", hoursAgo: 1),
            conversation("free", repository: "/code/web", hoursAgo: 1),
            conversation("codex-held", agent: .codex, repository: "/code/web", hoursAgo: 30),
            conversation("codex-free", agent: .codex, repository: "/code/web", hoursAgo: 0.1),
        ]
        let rows = list(conversations, open: ["held"], codexHeld: ["/t/codex-held.jsonl", "/t/other.jsonl"]).rows

        #expect(rows.map(\.availability) == [.openElsewhere, .ready, .openElsewhere, .ready], "idle for hours, still held")
        #expect(rows.map(\.isPreselected) == [false, true, false, true])
        let unknown = list(conversations, codexHeld: nil).rows
        #expect(unknown.map(\.availability) == [.ready, .ready, .openElsewhere, .openElsewhere], "Codex's files can't be read")
    }

    /// Claude records real paths: a removed worktree under /private/var and
    /// its main checkout still on disk are one repository, one group.
    @Test func aRepositoryNamedThroughPrivateIsOneGroup() throws {
        let home = "/private" + FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(atPath: home + "/repo/.git", withIntermediateDirectories: true)
        for (id, cwd, branch) in [("in-repo", home + "/repo", "main"), ("in-gone", home + "/repo.feat-gone", "feat/gone")] {
            let line: [String: Any] = ["type": "user", "cwd": cwd, "sessionId": id, "gitBranch": branch]
            let url = URL(fileURLWithPath: home + "/.claude/projects/-repo/\(id).jsonl")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (JSONSerialization.data(withJSONObject: line) + Data("\n".utf8)).write(to: url)
        }
        let scan = FirstRunScan.reading(home: home, now: now, files: .default)
        let imported = ConversationImport.list(scan, isKnown: { _ in false }, openClaudeSessions: [], codexHeldFiles: [], now: now)

        #expect(scan.repositories.count == 1)
        #expect(imported.groups.map { $0.rows.count } == [2])
    }

    /// Where Resume brings each conversation back: the checkout it ran in;
    /// for a folder gone, a worktree still there, the main checkout, or the
    /// removed worktree as a whole.
    @Test func findsTheCheckoutEachConversationRanIn() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: home) }
        let repo = home + "/code/web", kept = home + "/code/web.feat-kept"
        for folder in [repo + "/.git/worktrees/kept", repo + "/src", kept + "/src", home + "/.git"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try Data("gitdir: \(repo)/.git/worktrees/kept\n".utf8).write(to: URL(fileURLWithPath: kept + "/.git"))
        try Data("../..\n".utf8).write(to: URL(fileURLWithPath: repo + "/.git/worktrees/kept/commondir"))
        func root(_ folder: String, branch: String? = nil) -> String? {
            let found = FirstRunScan.Conversation(
                agent: .claude, sessionID: "s", transcriptPath: "/t", folder: folder, folderExists: false, branch: branch,
                repository: RepositoryLocator(home: home, files: .default).repository(of: folder, branch: branch), title: nil, lastActivity: now
            )
            return ConversationImport.checkoutRoot(of: found, home: home, files: .default)
        }

        #expect(root(repo + "/src") == repo)
        #expect(root(kept + "/src") == kept)
        #expect(root(repo + "/deleted/inner") == repo, "inside the main checkout")
        #expect(root(kept + "/deleted") == kept, "inside a worktree still there")
        #expect(root(home + "/code/web.feat-gone/src", branch: "feat/gone") == home + "/code/web.feat-gone", "a removed worktree")
        #expect(root(home + "/notes/gone") == nil, "no repository")
        #expect(root(repo + "/.claude/worktrees/feat/src", branch: "feat") == repo + "/.claude/worktrees/feat", "claude --worktree")
    }

    /// A folder gone from a repository named through /private finds it as
    /// a folder still there does.
    @Test func aDeletedSubfolderUnderPrivateNamesItsRepositoryOnce() throws {
        let home = "/private" + FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(atPath: home + "/repo/.git", withIntermediateDirectories: true)
        let locator = RepositoryLocator(home: home, files: .default)
        #expect(locator.repository(of: home + "/repo/scratch") == locator.repository(of: home + "/repo"))
    }

    /// Each worktree no conversation of the week ran in comes with its
    /// branch, its newest conversation (found by its folder, as Claude Code
    /// names it from the real path) and its last activity.
    @Test func quietWorktreesComeWithTheirBranchConversationAndActivity() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: home) }
        let files = FileManager.default
        let repo = home + "/code/web"
        let days = { (count: Double) in self.now.addingTimeInterval(-count * 86_400) }
        func worktree(_ name: String, head: String, activeDaysAgo: Double) throws -> String {
            let path = repo + "." + name, admin = repo + "/.git/worktrees/" + name
            try files.createDirectory(atPath: admin + "/logs", withIntermediateDirectories: true)
            try files.createDirectory(atPath: path + "/src", withIntermediateDirectories: true)
            try Data("gitdir: \(admin)\n".utf8).write(to: URL(fileURLWithPath: path + "/.git"))
            try Data("\(path)/.git\n".utf8).write(to: URL(fileURLWithPath: admin + "/gitdir"))
            for (file, text) in [("HEAD", head + "\n"), ("logs/HEAD", "0 1 commit\n"), ("index", "")] {
                try Data(text.utf8).write(to: URL(fileURLWithPath: admin + "/" + file))
                try files.setAttributes([.modificationDate: days(activeDaysAgo)], ofItemAtPath: admin + "/" + file)
            }
            return (path as NSString).standardizingPath
        }
        let quiet = try worktree("quiet", head: "ref: refs/heads/feat/quiet", activeDaysAgo: 40)
        let fresh = try worktree("fresh", head: String(repeating: "a", count: 40), activeDaysAgo: 0)
        let busy = try worktree("busy", head: "ref: refs/heads/busy", activeDaysAgo: 1)
        let real = try #require(ConversationImport.claudeProjectNames(of: quiet).max { $0.count < $1.count })
        let transcript = home + "/.claude/projects/" + real + "/q1.jsonl"
        try files.createDirectory(atPath: (transcript as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let cwd = try #require((quiet + "/src").realPath)
        try Data(("{\"type\":\"custom-title\",\"customTitle\":\"Old plan\",\"sessionId\":\"q1\"}\n"
            + "{\"type\":\"user\",\"cwd\":\"\(cwd)\",\"sessionId\":\"q1\",\"gitBranch\":\"feat/quiet\"}\n").utf8)
            .write(to: URL(fileURLWithPath: transcript))
        try files.setAttributes([.modificationDate: days(35)], ofItemAtPath: transcript)
        let locator = RepositoryLocator(home: home, files: files)
        let ran = FirstRunScan.Conversation(
            agent: .claude, sessionID: "b1", transcriptPath: "/t", folder: busy + "/src", folderExists: true,
            branch: "busy", repository: repo, title: nil, lastActivity: days(1)
        )
        let scan = FirstRunScan(
            installedAgents: [.claude], conversations: [ran],
            repositories: [FirstRunScan.Repository(root: repo, worktrees: locator.worktrees(of: repo))], runningAgents: 0
        )

        let found = ConversationImport.worktrees(of: scan, home: home, now: now, files: files)
        #expect(found.map(\.path) == [fresh, quiet], "the busy one comes with its conversation")
        #expect(found.map(\.branch) == [nil, "feat/quiet"])
        let conversation = try #require(found.last?.conversation)
        #expect([conversation.sessionID, conversation.title, conversation.repository] == ["q1", "Old plan", repo])
        #expect(abs((found.last?.lastActivity ?? .distantPast).timeIntervalSince(days(35))) < 2, "its conversation, newer than git's record")

        func rows(known: Set<String> = [], open: Set<String> = []) -> [ConversationImport.WorktreeRow] {
            ConversationImport.list(
                scan, worktrees: found, isKnown: { known.contains($0.sessionID) }, openClaudeSessions: open, codexHeldFiles: [], now: now
            ).groups.flatMap(\.worktrees)
        }
        #expect(rows().map(\.worktree.path) == [fresh, quiet], "the most recently active first")
        #expect(rows().map(\.isQuiet) == [false, true])
        #expect(ConversationImport.worktrees(of: scan, knownFolders: [fresh + "/src/../src"], home: home, now: now, files: files).map(\.path) == [quiet],
                "Nirux has a folder in it")
        #expect(rows(known: ["q1"]).map(\.worktree.path) == [fresh], "its conversation is in Nirux")
        #expect(rows(open: ["q1"]).map(\.availability) == [.ready, .openElsewhere])
        try files.removeItem(atPath: fresh)
        #expect(ConversationImport.worktrees(of: scan, home: home, now: now, files: files).map(\.path) == [quiet], "removed since the scan")
    }

    /// Claude Code 2.1.335 makes each UTF-16 unit a dash, and adds a hash
    /// after the first 200 characters.
    @Test func namesAConversationsFolderAsClaudeCodeDoes() {
        #expect(ConversationImport.claudeProjectNames(of: "/w/a.b \u{E9}\u{1F600}") == ["-w-a-b----"])
        let long = "/" + String(repeating: "x", count: 250)
        #expect(ConversationImport.claudeProjectNames(of: long) == ["-" + String(repeating: "x", count: 199)])
    }

    @Test func readsTheSessionsLiveClaudesHold() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: home) }
        let sessions = home + "/.claude/sessions"
        try FileManager.default.createDirectory(atPath: sessions, withIntermediateDirectories: true)
        let started = now.addingTimeInterval(-60)
        func record(_ pid: Int, _ sessionID: String, startedAt: Date? = nil) throws {
            var object: [String: Any] = ["pid": pid, "sessionId": sessionID, "status": "idle"]
            object["startedAt"] = startedAt.map { $0.timeIntervalSince1970 * 1000 }
            try JSONSerialization.data(withJSONObject: object).write(to: URL(fileURLWithPath: "\(sessions)/\(pid).json"))
        }
        try record(10, "live", startedAt: started)
        try record(11, "crashed", startedAt: started)
        try record(12, "reused-pid", startedAt: started.addingTimeInterval(-3600))
        try record(13, "no-start")
        try Data("not json".utf8).write(to: URL(fileURLWithPath: sessions + "/14.json"))
        try FileManager.default.createDirectory(atPath: sessions + "/15.json", withIntermediateDirectories: true)

        let running: [Int32: Date] = [10: started, 12: started, 13: now.addingTimeInterval(-3600)]
        let open = ConversationImport.openClaudeSessions(home: home, files: .default) { pid, startedAt in
            guard let process = running[pid] else { return false }
            return startedAt.timeIntervalSince(process) >= -1
        }

        #expect(open == ["live", "no-start"])
    }
}
