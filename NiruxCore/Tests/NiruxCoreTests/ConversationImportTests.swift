import Foundation
import NiruxCore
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
        _ conversations: [FirstRunScan.Conversation], known: Set<String> = [], open: Set<String> = [], codexRunning: Bool = false
    ) -> ConversationImport {
        let scan = FirstRunScan(installedAgents: [.claude, .codex], conversations: conversations, repositories: [], runningAgents: 0)
        return ConversationImport.list(
            scan, isKnown: { known.contains($0.sessionID) }, openClaudeSessions: open, codexRunning: codexRunning, now: now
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
        let rows = list([
            conversation("held", repository: "/code/web", hoursAgo: 1),
            conversation("free", repository: "/code/web", hoursAgo: 1),
            conversation("codex-now", agent: .codex, repository: "/code/web", hoursAgo: 0.1),
            conversation("codex-earlier", agent: .codex, repository: "/code/web", hoursAgo: 1),
        ], open: ["held"], codexRunning: true).rows

        #expect(rows.map(\.availability) == [.openElsewhere, .ready, .openElsewhere, .ready])
        #expect(rows.map(\.isPreselected) == [false, true, false, true])
        let quiet = list([conversation("codex-now", agent: .codex, repository: "/code/web", hoursAgo: 0.1)]).rows
        #expect(quiet.map(\.availability) == [.ready], "no codex runs")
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
        let imported = ConversationImport.list(scan, isKnown: { _ in false }, openClaudeSessions: [], codexRunning: false, now: now)

        #expect(scan.repositories.count == 1)
        #expect(imported.groups.map { $0.rows.count } == [2])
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
