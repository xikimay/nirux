import Foundation
@testable import NiruxCore
import Testing

struct FirstRunScanTests {
    /// A home with a repository, one of its worktrees, a folder outside any
    /// repository, and the home itself under git (dotfiles).
    private struct Home {
        let path: String
        let now = Date()

        init() throws {
            path = FileManager.default.temporaryDirectory.appendingPathComponent("first-run-\(UUID().uuidString)").path
            try folder(".git")
            try folder("code/app/.git/worktrees/app-feature")
            try folder("code/app/.git/worktrees/gone")
            try folder("code/app/src")
            try folder("code/app-feature")
            try folder("notes")
            try write("code/app-feature/.git", "gitdir: ../app/.git/worktrees/app-feature\n")
            try write("code/app/.git/worktrees/app-feature/commondir", "../..\n")
            try write("code/app/.git/worktrees/app-feature/gitdir", path + "/code/app-feature/.git\n")
            try write("code/app/.git/worktrees/gone/gitdir", path + "/code/app-gone/.git\n")
        }

        func folder(_ relative: String) throws {
            try FileManager.default.createDirectory(atPath: path + "/" + relative, withIntermediateDirectories: true)
        }

        func write(_ relative: String, _ text: String, daysAgo: Double = 0) throws {
            let file = path + "/" + relative
            try folder((relative as NSString).deletingLastPathComponent)
            try Data(text.utf8).write(to: URL(fileURLWithPath: file))
            try FileManager.default.setAttributes(
                [.modificationDate: now.addingTimeInterval(-daysAgo * 86400)], ofItemAtPath: file
            )
        }

        func json(_ object: [String: Any]) -> String {
            String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self) + "\n"
        }

        /// A Claude Code transcript: a snapshot line, then a prompt in `cwd`
        /// copied from the conversation it resumed.
        func claude(_ id: String, cwd: String, extra: [String: Any] = [:], lines: [[String: Any]] = [], daysAgo: Double) throws {
            let prompt = ["type": "user", "cwd": cwd, "sessionId": "resumed-\(id)", "isSidechain": false, "entrypoint": "cli"]
                .merging(extra) { $1 }
            let text = json(["type": "file-history-snapshot"]) + json(prompt) + lines.map(json).joined()
            try write(".claude/projects/-code/\(id).jsonl", text, daysAgo: daysAgo)
        }

        func codex(_ id: String, cwd: String, source: Any? = "cli", branch: String? = nil, daysAgo: Double) throws {
            let day = DateFormatter()
            day.calendar = Calendar(identifier: .gregorian)
            day.locale = Locale(identifier: "en_US_POSIX")
            day.dateFormat = "yyyy/MM/dd"
            let date = now.addingTimeInterval(-daysAgo * 86400)
            let git: [String: Any] = branch.map { ["branch": $0] } ?? [:]
            var payload: [String: Any] = ["id": id, "cwd": cwd, "git": git]
            payload["source"] = source
            let meta = json(["type": "session_meta", "payload": payload])
            try write(".codex/sessions/\(day.string(from: date))/rollout-\(id).jsonl", meta, daysAgo: daysAgo)
        }

        func scan() -> FirstRunScan { FirstRunScan.reading(home: path, now: now, files: .default) }
    }

    /// Records the paths the scan asks the file system about.
    private final class RecordingFiles: FileManager, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        var paths: [String] { lock.withLock { asked } }

        private func note(_ path: String) { lock.withLock { asked.append(path) } }

        override func fileExists(atPath path: String) -> Bool {
            note(path)
            return super.fileExists(atPath: path)
        }

        override func fileExists(atPath path: String, isDirectory: UnsafeMutablePointer<ObjCBool>?) -> Bool {
            note(path)
            return super.fileExists(atPath: path, isDirectory: isDirectory)
        }

        override func contentsOfDirectory(atPath path: String) throws -> [String] {
            note(path)
            return try super.contentsOfDirectory(atPath: path)
        }

        override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
            note(path)
            return try super.attributesOfItem(atPath: path)
        }

        override func contents(atPath path: String) -> Data? {
            note(path)
            return super.contents(atPath: path)
        }
    }

    /// Opening anything in Documents, Desktop, Downloads or iCloud Drive
    /// would have macOS ask the user for access: those are named from their
    /// paths. None of them exists here, so only the paths can name them.
    @Test func namesRepositoriesInGuardedFoldersWithoutOpeningThem() throws {
        let home = try Home()
        defer { try? FileManager.default.removeItem(atPath: home.path) }
        try home.claude("documents", cwd: home.path + "/Documents/site", extra: ["gitBranch": "main"], daysAgo: 0.1)
        try home.claude("documents-worktree", cwd: home.path + "/Documents/site.feat-nav", extra: ["gitBranch": "feat/nav"], daysAgo: 0.2)
        try home.claude("downloads", cwd: home.path + "/Downloads/unpacked", daysAgo: 0.3)
        let icloud = home.path + "/Library/Mobile Documents/com~apple~CloudDocs/notes"
        try home.codex("icloud", cwd: icloud, branch: "main", daysAgo: 0.4)
        try home.write("code/desk-wt/.git", "gitdir: \(home.path)/Desktop/desk/.git/worktrees/desk-wt\n")
        try home.claude("desktop-worktree", cwd: home.path + "/code/desk-wt", daysAgo: 0.5)

        let files = RecordingFiles()
        let scan = FirstRunScan.reading(home: home.path, now: home.now, files: files)
        let site = home.path + "/Documents/site"
        #expect(scan.conversations.map(\.repository) == [site, site, nil, icloud, home.path + "/Desktop/desk"])
        let allThere = scan.conversations.allSatisfy(\.folderExists)
        #expect(allThere, "a guarded folder isn't checked")
        let siteWorktrees = scan.repositories.first { $0.root == site }?.worktrees
        #expect(siteWorktrees == [])
        let guarded = ["/Desktop", "/Documents", "/Downloads", "/Library/Mobile Documents"].map { home.path + $0 }
        #expect(!files.paths.isEmpty)
        let opened = files.paths.filter { path in guarded.contains { path.hasPrefix($0) } }
        #expect(opened == [])
    }

    @Test func listsRecentConversationsWithTheirRepository() throws {
        let home = try Home()
        defer { try? FileManager.default.removeItem(atPath: home.path) }
        try home.claude("in-repo", cwd: home.path + "/code/app/src", lines: [
            ["type": "ai-title", "aiTitle": "Fix the login"], ["type": "custom-title", "customTitle": "Login bug"],
            ["type": "ai-title", "aiTitle": "Fix the login page"],
        ], daysAgo: 0.1)
        try home.claude("in-worktree", cwd: home.path + "/code/app-feature", lines: [["type": "ai-title", "aiTitle": "Feature"]], daysAgo: 0.2)
        try home.claude("deleted-in-repo", cwd: home.path + "/code/app/deleted/inner", daysAgo: 0.3)
        try home.claude("deleted-worktree", cwd: home.path + "/code/app.feat-login", extra: ["gitBranch": "feat/login"], daysAgo: 0.35)
        try home.claude("deleted-elsewhere", cwd: home.path + "/code/app-gone", extra: ["gitBranch": "app-gone"], daysAgo: 0.4)
        try home.claude("outside-git", cwd: home.path + "/notes", daysAgo: 0.5)
        try home.codex("codex-1", cwd: home.path + "/code/app", branch: "main", daysAgo: 1.5)

        let scan = home.scan()

        #expect(scan.conversations.map(\.sessionID) == [
            "in-repo", "in-worktree", "deleted-in-repo", "deleted-worktree", "deleted-elsewhere", "outside-git", "codex-1",
        ])
        let app = home.path + "/code/app"
        #expect(scan.conversations.map(\.repository) == [app, app, app, app, nil, nil, app])
        #expect(scan.conversations.map(\.folderExists) == [true, true, false, false, false, true, true])
        #expect(scan.conversations.map(\.agent) == [.claude, .claude, .claude, .claude, .claude, .claude, .codex])
        #expect(scan.conversations.map(\.branch) == [nil, nil, nil, "feat/login", "app-gone", nil, "main"])
        #expect(scan.conversations[0].title == "Login bug", "the title the user gave wins over Claude's")
        #expect(scan.conversations[1].title == "Feature")
        #expect(scan.conversations[0].transcriptPath == home.path + "/.claude/projects/-code/in-repo.jsonl")
        #expect(scan.repositories == [FirstRunScan.Repository(root: app, worktrees: [home.path + "/code/app-feature"])])
    }

    /// Dates as FileManager builds them, through the reference date, and a
    /// file named ".jsonl" as its own session.
    @Test func filesAreDatedAndNamedAsFoundationDoes() throws {
        let home = try Home()
        defer { try? FileManager.default.removeItem(atPath: home.path) }
        try home.claude("", cwd: home.path + "/notes", daysAgo: 0.1)
        #expect(home.scan().conversations.map(\.sessionID) == [".jsonl"])

        var random = SeededRandom(state: 5)
        let folder = home.path + "/dated"
        try home.folder("dated")
        for index in 0..<500 {
            let path = folder + "/\(index)"
            FileManager.default.createFile(atPath: path, contents: nil)
            let stamp = timespec(tv_sec: Int.random(in: 0..<4_000_000_000, using: &random), tv_nsec: Int.random(in: 0..<1_000_000_000, using: &random))
            var times = [stamp, stamp]
            utimensat(AT_FDCWD, path, &times, 0)
        }
        for (path, modified) in FirstRunScan.recentFiles(in: [folder], since: .distantPast, files: .default, named: { _ in true }) {
            let expected = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
            #expect(modified.timeIntervalSinceReferenceDate.bitPattern == expected?.timeIntervalSinceReferenceDate.bitPattern, "\(path)")
        }
    }

    @Test func aSubmoduleIsItsOwnRepository() throws {
        let home = try Home()
        defer { try? FileManager.default.removeItem(atPath: home.path) }
        try home.folder("code/app/.git/modules/lib")
        try home.write("code/app/vendor/lib/.git", "gitdir: ../../.git/modules/lib\n")
        try home.claude("in-submodule", cwd: home.path + "/code/app/vendor/lib", daysAgo: 0)

        #expect(home.scan().conversations.map(\.repository) == [home.path + "/code/app/vendor/lib"])
    }

    @Test func leavesOutOldScriptedAndSubagentRuns() throws {
        let home = try Home()
        defer { try? FileManager.default.removeItem(atPath: home.path) }
        try home.claude("recent", cwd: home.path + "/notes", daysAgo: 6.5)
        try home.claude("old", cwd: home.path + "/notes", daysAgo: 7.5)
        try home.claude("print-mode", cwd: home.path + "/notes", extra: ["entrypoint": "sdk-cli"], daysAgo: 0)
        try home.claude("agent-sdk", cwd: home.path + "/notes", extra: ["entrypoint": "sdk-ts"], daysAgo: 0)
        try home.claude("subagent", cwd: home.path + "/notes", extra: ["isSidechain": true], daysAgo: 0)
        try home.codex("exec", cwd: home.path + "/notes", source: "exec", daysAgo: 0)
        try home.codex("mcp", cwd: home.path + "/notes", source: "mcp", daysAgo: 0)
        try home.codex("review", cwd: home.path + "/notes", source: ["subagent": "review"], daysAgo: 0)
        try home.codex("vscode", cwd: home.path + "/notes", source: "vscode", daysAgo: 0.1)
        try home.codex("no-source", cwd: home.path + "/notes", source: nil, daysAgo: 0.2)
        try home.codex("old-codex", cwd: home.path + "/notes", daysAgo: 8)
        try home.write(".claude/projects/-code/no-folder.jsonl", home.json(["type": "summary"]))

        #expect(home.scan().conversations.map(\.sessionID) == ["vscode", "no-source", "recent"])
    }

    @Test func aResumedConversationRunsAsItsOwnLinesSay() throws {
        let home = try Home()
        defer { try? FileManager.default.removeItem(atPath: home.path) }
        let folder = home.path + "/code/app"
        let copied = ["type": "user", "cwd": folder, "sessionId": "earlier", "entrypoint": "cli", "gitBranch": "old"]
        try home.write(".claude/projects/-code/scripted.jsonl", home.json(copied)
            + home.json(["type": "user", "cwd": folder, "sessionId": "scripted", "entrypoint": "sdk-cli"]))
        try home.write(".claude/projects/-code/typed.jsonl", home.json(copied.merging(["entrypoint": "sdk-cli"]) { $1 })
            + home.json(["type": "user", "cwd": folder, "sessionId": "typed", "entrypoint": "cli", "gitBranch": "new"]))

        let scan = home.scan()
        #expect(scan.conversations.map(\.sessionID) == ["typed"])
        #expect(scan.conversations.map(\.branch) == ["new"])
    }

    @Test func readsTheLatestTitleFromALongTranscript() throws {
        let home = try Home()
        defer { try? FileManager.default.removeItem(atPath: home.path) }
        let filler = home.json(["type": "assistant", "message": String(repeating: "x", count: 1000)])
        let lines = [["type": "custom-title", "customTitle": "First name"]]
        try home.claude("long", cwd: home.path + "/notes", lines: lines, daysAgo: 0)
        let path = home.path + "/.claude/projects/-code/long.jsonl"
        let handle = try #require(FileHandle(forWritingAtPath: path))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((String(repeating: filler, count: 200) + home.json(["type": "custom-title", "customTitle": "Renamed"])).utf8))
        try handle.close()

        #expect(home.scan().conversations.first?.title == "Renamed")
    }

    @Test func findsTheFolderPastAFirstPromptLongerThanARead() throws {
        let home = try Home()
        defer { try? FileManager.default.removeItem(atPath: home.path) }
        let image = String(repeating: "A", count: 300_000)
        try home.claude("pasted", cwd: home.path + "/notes", extra: ["message": ["content": image]], daysAgo: 0)
        try home.codex("big-meta", cwd: home.path + "/notes", source: "cli", daysAgo: 0)
        let rollout = try #require(FileManager.default.enumerator(atPath: home.path + "/.codex/sessions")?.allObjects
            .compactMap { $0 as? String }.first { $0.hasSuffix(".jsonl") })
        let meta = home.json(["type": "session_meta", "payload": ["id": "big-meta", "cwd": home.path + "/notes", "source": "cli", "base_instructions": image]])
        try home.write(".codex/sessions/" + rollout, meta)

        #expect(Set(home.scan().conversations.map(\.sessionID)) == ["pasted", "big-meta"])
    }

    @Test func aWorktreeWhoseRepositoryMovedHasNone() throws {
        let home = try Home()
        defer { try? FileManager.default.removeItem(atPath: home.path) }
        try home.folder("code/orphan")
        try home.write("code/orphan/.git", "gitdir: /nowhere/.git/worktrees/orphan\n")
        try home.claude("orphan", cwd: home.path + "/code/orphan", daysAgo: 0)

        #expect(home.scan().conversations.map(\.repository) == [nil])
    }

    @Test func aHomeWithoutAgentsFindsNothing() throws {
        let home = try Home()
        defer { try? FileManager.default.removeItem(atPath: home.path) }
        let scan = FirstRunScan.reading(home: home.path, now: Date(), files: .default, installedAgents: [], runningAgents: 0)
        #expect(scan == FirstRunScan(installedAgents: [], conversations: [], repositories: [], runningAgents: 0))
    }
}
