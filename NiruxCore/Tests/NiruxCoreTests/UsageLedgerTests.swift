import Foundation
@testable import NiruxCore
import Testing

struct UsageLedgerTests {
    @Test func refreshFollowsTheTranscriptsOfEveryAgentWrittenSinceItsStart() throws {
        let home = UsageFixture.temporaryFolder()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let sources = UsageSources(home: home)
        let project = sources.claudeProjects + "/-Users-dev-app"
        try UsageFixture.write([
            UsageFixture.claudeUser(cwd: "/Users/dev/app"),
            UsageFixture.claudeResponse(id: "m1", time: "2026-11-21T10:00:00.000Z", cacheWrite: 40_000)
        ], to: project + "/claude-1.jsonl")
        try UsageFixture.write([
            UsageFixture.claudeResponse(id: "s1", time: "2026-11-21T10:01:00.000Z", cacheRead: 9_000, sidechain: true)
        ], to: project + "/claude-1/subagents/agent-a.jsonl")
        let waiting = project + "/claude-waiting.jsonl"
        try UsageFixture.write([UsageFixture.claudeResponse(id: "w1", time: "2026-11-01T10:00:00.000Z", cacheRead: 9_000)], to: waiting)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -30 * 86_400)], ofItemAtPath: waiting)
        try UsageFixture.write([
            UsageFixture.claudeResponse(id: "ws1", time: "2026-11-21T10:02:00.000Z", cacheRead: 3_000, sidechain: true)
        ], to: project + "/claude-waiting/subagents/agent-b.jsonl")
        let old = project + "/claude-old.jsonl"
        try UsageFixture.write([UsageFixture.claudeResponse(id: "o1", time: "2026-10-01T10:00:00.000Z", cacheRead: 9_000)], to: old)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -30 * 86_400)], ofItemAtPath: old)
        let usage = ["input_tokens": 20_000, "cached_input_tokens": 15_000, "output_tokens": 200]
        try UsageFixture.write([
            UsageFixture.json(["type": "session_meta", "payload": ["id": "codex-1", "cwd": "/Users/dev/app/Sources"]]),
            UsageFixture.codexTokenCount(time: "2026-11-21T11:00:10.000Z", last: usage, total: usage)
        ], to: sources.codexSessions + "/2026/11/21/rollout-2026-11-21-codex-1.jsonl")
        try UsageFixture.write(
            [UsageFixture.agyResponse(time: "2026-11-21T12:00:00Z", input: 30_000, cacheRead: 50_000, output: 300)],
            to: sources.agyBrain + "/agy-1/.system_generated/logs/transcript_full.jsonl"
        )

        var ledger = UsageLedger(sources: sources, catalog: UsageCatalog(spaces: [.init(id: "space", repositories: ["/Users/dev/app"])]))
        let weekAgo = Date().timeIntervalSince1970 - 7 * 86_400
        // A budget smaller than any file: one read at a time, every file in turn.
        var refreshes = 1
        while !ledger.refresh(since: weekAgo, budget: 200) { refreshes += 1 }
        #expect(refreshes > 3)
        let sessions = ledger.sessions.sorted { $0.key.id < $1.key.id }
        #expect(sessions.map(\.key) == [
            UsageSessionKey(.agy, "agy-1"), UsageSessionKey(.claude, "claude-1"),
            UsageSessionKey(.claude, "claude-waiting"), UsageSessionKey(.codex, "codex-1")
        ])
        #expect(sessions.map(\.attribution.spaceID) == [nil, "space", nil, "space"])
        #expect(sessions.map(\.subagents) == [0, 1, 1, 0])
        #expect(sessions.map(\.contextTokens) == [80_000, 40_002, 9_002, 20_000])

        var caughtUp = ledger.refresh(since: weekAgo)
        #expect(caughtUp)
        #expect(ledger.sessions.sorted { $0.key.id < $1.key.id } == sessions)
        caughtUp = ledger.refresh(since: Date().timeIntervalSince1970 + 60)
        #expect(caughtUp)
        #expect(ledger.sessions.isEmpty)
    }

    @Test func aSessionGoesToItsRecordedTaskElseToTheInnermostTaskSpaceFolderOrWorktree() throws {
        let root = UsageFixture.temporaryFolder()
        defer { try? FileManager.default.removeItem(atPath: root) }
        // A worktree's .git file points into its checkout's git folder; a clone has a .git folder of its own.
        func worktree(_ name: String, of checkout: String) throws {
            try FileManager.default.createDirectory(atPath: "\(root)/\(checkout)/.git/worktrees/\(name)", withIntermediateDirectories: true)
            try UsageFixture.write(["gitdir: \(root)/\(checkout)/.git/worktrees/\(name)"], to: "\(root)/\(checkout).\(name)/.git")
        }
        try worktree("feat-a", of: "app")
        try worktree("feat-b", of: "app.ios")
        try FileManager.default.createDirectory(atPath: "\(root)/app.v1/.git", withIntermediateDirectories: true)
        let catalog = UsageCatalog(
            spaces: [
                .init(id: "space", repositories: ["\(root)/app"], folders: ["/sites/web"]),
                .init(id: "ios", repositories: ["\(root)/app.ios"])
            ],
            tasks: [
                .init(id: "lead", spaceID: "space", folder: "\(root)/app"),
                .init(id: "feature", spaceID: "space", folder: "\(root)/app.feat-x"),
                .init(id: "closed", spaceID: "space", folder: "\(root)/app.feat-x"),
                .init(id: "bound", spaceID: "other", folder: "/elsewhere")
            ],
            sessionTasks: [UsageSessionKey(.codex, "recorded"): "bound"]
        )
        let attributor = UsageAttributor(catalog)
        func attribution(_ cwd: String?, session: String = "any") -> UsageAttribution {
            attributor.attribution(UsageSessionKey(.codex, session), cwd: cwd)
        }
        #expect(attribution("\(root)/app/Sources", session: "recorded") == UsageAttribution(spaceID: "other", taskID: "bound"))
        #expect(attribution("\(root)/app/Sources") == UsageAttribution(spaceID: "space", taskID: "lead"))
        // A task's folder counts once it is gone; a worktree only while git says it is one.
        #expect(attribution("\(root)/app.feat-x/Sources") == UsageAttribution(spaceID: "space", taskID: "feature"))
        #expect(attribution("\(root)/app.feat-a/Sources") == UsageAttribution(spaceID: "space"))
        #expect(attribution("\(root)/app.ios.feat-b") == UsageAttribution(spaceID: "ios"))
        #expect(attribution("\(root)/app.v1") == UsageAttribution())
        #expect(attribution("\(root)/app.feat-gone") == UsageAttribution())
        #expect(attribution("/sites/web/blog") == UsageAttribution(spaceID: "space"))
        #expect(attribution("\(root)/app2") == UsageAttribution())
        #expect(attribution(nil) == UsageAttribution())
    }

    @Test func summariesSplitWhatSubagentsSpentAndFindColdRewritesPerStream() {
        func event(
            _ time: TimeInterval, cacheWrite: Int = 0, hour: Bool = false, cacheRead: Int = 0, input: Int = 0, subagent: String? = nil
        ) -> UsageEvent {
            let counts = TokenCounts(input: input, output: 10, cacheWrite: cacheWrite, cacheRead: cacheRead, hourCacheWrite: hour ? cacheWrite : 0)
            return UsageEvent(timestamp: time, model: "claude-opus-5-5", counts: counts, subagentID: subagent)
        }
        let claude = UsageSession(
            key: UsageSessionKey(.claude, "c"), attribution: UsageAttribution(spaceID: "space", taskID: "task"), subagents: 1,
            events: [
                event(0, cacheWrite: 30_000), event(100, cacheWrite: 30_000), event(1_100, cacheWrite: 50_000),
                event(200, cacheWrite: 25_000, subagent: "x"), event(1_000, cacheWrite: 25_000, subagent: "x")
            ]
        )
        let codex = UsageSession(key: UsageSessionKey(.codex, "x"), events: [event(500, input: 40_000), event(900, input: 40_000)])
        // Hour-long entries outlive a 20 minute pause, not a 2 hour one, and
        // a later 5 minute write brings the 5 minute lifetime back.
        let lead = UsageSession(
            key: UsageSessionKey(.claude, "lead"),
            events: [
                event(0, cacheWrite: 30_000, hour: true), event(1_200, cacheRead: 30_000), event(8_400, cacheWrite: 30_000, hour: true),
                event(8_500, cacheWrite: 25_000), event(9_700, cacheWrite: 25_000)
            ]
        )
        #expect([lead].summary(since: 0).coldRewrites == 2)
        #expect([lead].summary(since: 0).coldRewriteWeightedTokens == 30_000 * 2 + 25_000 * 1.25)

        let total = [claude, codex].summary(since: 0)
        #expect(total.calls == 7)
        #expect(total.sessions.count == 2)
        #expect(total.subagents == ["c/x"])
        #expect(total.subagentWeightedTokens == 2 * (25_000 * 1.25 + 50))
        // The session's own pause from 100 to 1,100 s; the subagent's from 200 to 1,000 s; Codex's from 500 to 900 s.
        #expect(total.coldRewrites == 3)
        #expect(total.coldRewriteWeightedTokens == 50_000 * 1.25 + 25_000 * 1.25 + 40_000)

        let recent = [claude, codex].summaries(since: 950) { session, _ in session.attribution.taskID }
        #expect(recent.keys.sorted() == ["task"])
        #expect(recent["task"]?.calls == 2)
        #expect(recent["task"]?.coldRewrites == 2)
        #expect(recent["task"]?.peakContextTokens == 50_000)
        #expect(TokenCounts(input: 1, output: 1, cacheRead: 40).weighted(model: "claude-sonnet-5-5") == 4)
        #expect(TokenCounts(input: 2, output: 1, cacheWrite: 4, cacheRead: 40, hourCacheWrite: 2).weighted(model: "claude-fable-5-2") == 29)
    }
}


extension UsageLedgerTests {
    private static func rollout(_ id: String, at path: String, responses: Int = 1) throws {
        var lines = [UsageFixture.json(["type": "session_meta", "payload": ["id": id, "cwd": "/Users/dev/app"]])]
        for index in 0..<responses {
            let usage = ["input_tokens": 20_000 + index, "cached_input_tokens": 15_000, "output_tokens": 200]
            lines.append(UsageFixture.codexTokenCount(time: "2026-12-06T10:00:00.000Z", last: usage, total: usage))
        }
        try UsageFixture.write(lines, to: path)
    }

    /// A resumed Codex thread goes on writing in its first day's folder.
    @Test func aRolloutWrittenSinceIsReadInAnOldDaysFolder() throws {
        let home = UsageFixture.temporaryFolder()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let sources = UsageSources(home: home)
        let day = sources.codexSessions + "/2025/11/25"
        try Self.rollout("resumed", at: day + "/rollout-2025-11-25-resumed.jsonl")
        let longAgo = Date(timeIntervalSinceNow: -40 * 86_400)
        for folder in [day, sources.codexSessions + "/2025/11", sources.codexSessions + "/2025"] {
            try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: folder)
        }
        var ledger = UsageLedger(sources: sources)
        let caughtUp = ledger.refresh(since: Date().timeIntervalSince1970 - 3_600)
        #expect(caughtUp)
        #expect(ledger.sessions.map(\.key) == [UsageSessionKey(.codex, "resumed")])
    }

    /// The rollouts read are the ones FileManager.subpaths finds.
    @Test func theRolloutsReadAreTheOnesSubpathsFinds() throws {
        let home = UsageFixture.temporaryFolder()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let sources = UsageSources(home: home)
        let elsewhere = home + "/elsewhere"
        let written = [
            sources.codexSessions + "/2026/12/06/rollout-plain.jsonl": "plain",
            sources.codexSessions + "/archive/2025/01/02/rollout-deep.jsonl": "deep",
            sources.codexSessions + "/2026/12/06/session-misnamed.jsonl": "misnamed",
            elsewhere + "/folder/rollout-in-linked-folder.jsonl": "in-linked-folder",
            elsewhere + "/rollout-linked-file.jsonl": "linked-file",
        ]
        for (path, id) in written { try Self.rollout(id, at: path) }
        try FileManager.default.createSymbolicLink(atPath: sources.codexSessions + "/linked", withDestinationPath: elsewhere + "/folder")
        try FileManager.default.createSymbolicLink(
            atPath: sources.codexSessions + "/2026/12/06/rollout-link.jsonl", withDestinationPath: elsewhere + "/rollout-linked-file.jsonl"
        )
        let found = (FileManager.default.subpaths(atPath: sources.codexSessions) ?? [])
            .filter { ($0 as NSString).lastPathComponent.hasPrefix("rollout-") && $0.hasSuffix(".jsonl") }
            .map { sources.codexSessions + "/" + $0 }
            .filter { FileStatus($0)?.isFile == true }
        var ledger = UsageLedger(sources: sources)
        let caughtUp = ledger.refresh(since: 0)
        #expect(caughtUp)
        #expect(Set(ledger.sessions.map(\.key.id)) == Set(found.compactMap { path in
            written.first { (try? FileManager.default.destinationOfSymbolicLink(atPath: $0.key)) == nil && URL(fileURLWithPath: $0.key).resolvingSymlinksInPath().path == URL(fileURLWithPath: path).resolvingSymlinksInPath().path }?.value
        }))
        #expect(Set(ledger.sessions.map(\.key.id)) == ["plain", "deep"])
    }

    /// A project's or a conversation's folder may be a link, as
    /// contentsOfDirectory followed them.
    @Test func linkedProjectAndConversationFoldersAreRead() throws {
        let home = UsageFixture.temporaryFolder()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let sources = UsageSources(home: home)
        let elsewhere = home + "/elsewhere"
        try UsageFixture.write([
            UsageFixture.claudeUser(cwd: "/Users/dev/app"),
            UsageFixture.claudeResponse(id: "m1", time: "2026-12-06T10:00:00.000Z", cacheWrite: 40_000)
        ], to: elsewhere + "/project/linked-claude.jsonl")
        let waiting = elsewhere + "/project/waiting.jsonl"
        try UsageFixture.write([UsageFixture.claudeResponse(id: "w1", time: "2026-11-01T10:00:00.000Z", cacheRead: 9_000)], to: waiting)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -30 * 86_400)], ofItemAtPath: waiting)
        try UsageFixture.write([
            UsageFixture.claudeResponse(id: "ws1", time: "2026-12-06T10:02:00.000Z", cacheRead: 3_000, sidechain: true)
        ], to: elsewhere + "/waiting-folder/subagents/agent-b.jsonl")
        try FileManager.default.createSymbolicLink(atPath: elsewhere + "/project/waiting", withDestinationPath: elsewhere + "/waiting-folder")
        try FileManager.default.createDirectory(atPath: sources.claudeProjects, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: sources.claudeProjects + "/-Users-dev-app", withDestinationPath: elsewhere + "/project")
        try UsageFixture.write(
            [UsageFixture.agyResponse(time: "2026-12-06T12:00:00Z", input: 30_000, cacheRead: 50_000, output: 300)],
            to: elsewhere + "/conversation/.system_generated/logs/transcript_full.jsonl"
        )
        try FileManager.default.createDirectory(atPath: sources.agyBrain, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: sources.agyBrain + "/agy-linked", withDestinationPath: elsewhere + "/conversation")
        var ledger = UsageLedger(sources: sources)
        let caughtUp = ledger.refresh(since: Date().timeIntervalSince1970 - 86_400)
        #expect(caughtUp)
        #expect(Set(ledger.sessions.map(\.key)) == [
            UsageSessionKey(.claude, "linked-claude"), UsageSessionKey(.claude, "waiting"), UsageSessionKey(.agy, "agy-linked")
        ])
    }

    /// Each call of a catch-up lists the transcripts again: one deleted
    /// meanwhile is gone when it ends, one written meanwhile is read.
    @Test func aCatchUpListsTheTranscriptsAtEachCall() throws {
        let home = UsageFixture.temporaryFolder()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let sources = UsageSources(home: home)
        let deleted = sources.codexSessions + "/2026/12/06/rollout-deleted.jsonl"
        try Self.rollout("deleted", at: deleted, responses: 8)
        var ledger = UsageLedger(sources: sources)
        let caughtUp = ledger.refresh(since: 0, budget: 400)
        #expect(!caughtUp)
        try FileManager.default.removeItem(atPath: deleted)
        try Self.rollout("late", at: sources.codexSessions + "/2026/12/06/rollout-late.jsonl", responses: 8)
        var calls = 1
        while !ledger.refresh(since: 0, budget: 400) { calls += 1 }
        #expect(calls > 1)
        #expect(ledger.sessions.map(\.key.id) == ["late"])
    }
}
