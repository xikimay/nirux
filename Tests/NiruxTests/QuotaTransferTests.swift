import Foundation
import XCTest
@testable import Nirux

@MainActor
final class QuotaTransferTests: XCTestCase {
    private let now: TimeInterval = 1_800_000_000

    private func attempt() throws -> QuotaTransfer {
        let plans = PlanFixture.standings([.init(.claude, used: 100), .init(.codex, used: 5)], now: now)
        let handoff = try XCTUnwrap(QuotaHandoff(from: .claude, standings: plans, now: now))
        let origin = QuotaHandoffSource(column: UUID(), process: .init(pid: 31, startedAt: now - 100), space: "space", since: now)
        return QuotaTransfer(id: UUID(), task: "task", worker: "worker", mission: "mission", source: origin,
                             handoff: handoff, automatic: true, prompt: "[Nirux] Check the pending changes", started: now)
    }

    func testCrashAtEachWriteKeepsTheGenerationAndExcludesAnotherWorker() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("journal")
        var journal = QuotaTransferJournal(url: url)
        let record = try attempt()
        XCTAssertTrue(journal.reserve(record))
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)
        for phase in [QuotaTransfer.Phase.launching, .uncertain, .accepted, .committed] {
            journal = QuotaTransferJournal(url: url)
            XCTAssertTrue(journal.holds(record.task))
            XCTAssertFalse(journal.reserve(try attempt()))
            let saved = try XCTUnwrap(journal.records[record.task])
            XCTAssertEqual(saved.id, record.id)
            XCTAssertTrue(journal.change(saved, to: phase) {
                if phase == .launching { $0.sentAt = now }
                if phase == .accepted { $0.conversation = "new" }
            })
            XCTAssertFalse(journal.change(saved, to: .launching))
        }
        let restored = QuotaTransferJournal(url: url)
        XCTAssertFalse(restored.holds(record.task))
        XCTAssertEqual(restored.records[record.task]?.conversation, "new")
        try Data("{".utf8).write(to: url)
        var broken = QuotaTransferJournal(url: url)
        XCTAssertTrue(broken.holds(record.task))
        XCTAssertFalse(broken.reserve(record))
        XCTAssertEqual(try Data(contentsOf: url), Data("{".utf8))
    }

    func testFailedIntentLeavesThePreviousReservation() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("journal")
        var journal = QuotaTransferJournal(url: url)
        let record = try attempt()
        XCTAssertTrue(journal.reserve(record))
        try FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        XCTAssertFalse(journal.change(record, to: .launching))
        XCTAssertEqual(journal.records[record.task], record)
        XCTAssertFalse(journal.reserve(try attempt()))
    }

    func testOnlyTheIntendedThreadCanConfirm() throws {
        var record = try attempt()
        record.phase = .launching
        record.sentAt = now
        let front = ForegroundProcess(instance: .init(pid: 32, startedAt: now), name: "codex", arguments: ["codex", record.prompt])
        func receipt(at time: TimeInterval, prompt: String, emitter: Bool = true) -> String? {
            var event = AgentHookEvent(kind: .codex, name: .turnComplete, agentUUID: record.worker, workspaceID: record.task,
                                       sessionID: "thread", emitterProcess: front.instance, timestamp: time)
            event.soleInputDigest = CodexLaunch.promptDigest(prompt)
            return record.receipt(event, foreground: front, ownsEmitter: emitter)
        }
        XCTAssertNil(receipt(at: now - 1, prompt: record.prompt))
        XCTAssertNil(receipt(at: now, prompt: "other"))
        XCTAssertNil(receipt(at: now, prompt: record.prompt, emitter: false))
        XCTAssertEqual(receipt(at: now, prompt: record.prompt), "thread")
        record.phase = .uncertain
        XCTAssertEqual(receipt(at: now, prompt: record.prompt), "thread")
        record.revoked = true
        XCTAssertNil(receipt(at: now, prompt: record.prompt))
    }

    func testCodexNeedsItsOwnFirstUserItemAfterLaunch() throws {
        var record = try attempt()
        record.sentAt = now
        let thread = UUID().uuidString
        let stamp = Date(timeIntervalSince1970: now).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let start = #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"task_started"}}"#
        let message = #"{"type":"event_msg","payload":{"thread_id":"\#(thread)","type":"item_completed","item":{"type":"UserMessage","content":[{"text":"\#(record.prompt)"}]}}}"#
        let rollout = Data((start + "\n" + message + "\n").utf8)
        XCTAssertFalse(record.codexReceipt(in: Data(start.utf8), thread: thread))
        XCTAssertFalse(record.codexReceipt(in: Data(message.utf8), thread: thread))
        XCTAssertFalse(record.codexReceipt(in: rollout, thread: UUID().uuidString))
        XCTAssertTrue(record.codexReceipt(in: rollout, thread: thread))
        record.sentAt = now + 30
        XCTAssertFalse(record.codexReceipt(in: rollout, thread: thread))
    }

    func testAccountAndModeChecksFailClosed() throws {
        for name in ["OPENAI_API_KEY", "CODEX_HOME", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_USE_VERTEX"] {
            XCTAssertFalse(QuotaAccess.allows([name: "other"]))
        }
        let claude = Data(#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty"}"#.utf8)
        XCTAssertTrue(QuotaAccess.subscription(.claude, output: claude, error: Data()))
        XCTAssertFalse(QuotaAccess.subscription(.claude, output: Data(#"{"loggedIn":true}"#.utf8), error: Data()))
        XCTAssertTrue(QuotaAccess.subscription(.codex, output: Data(), error: Data("Logged in using ChatGPT\n".utf8)))
        XCTAssertFalse(QuotaAccess.subscription(.codex, output: Data("Logged in using an API key".utf8), error: Data()))
    }

    func testAReplacementMayChangeNoMoreThanItsPredecessor() throws {
        func prior(_ arguments: String..., claudeMode: ClaudeLaunchMode? = nil, rollout: String? = nil) -> QuotaAccess.Prior {
            let front = ForegroundProcess(instance: .init(pid: 51, startedAt: now), name: arguments[0], arguments: arguments)
            return QuotaAccess.prior(of: front, claudeMode: claudeMode, codexRollout: rollout)
        }
        XCTAssertEqual(prior("codex", "--sandbox", "read-only"), .readOnly)
        XCTAssertEqual(prior("claude", "--permission-mode", "plan"), .readOnly)
        XCTAssertEqual(prior("claude"), .unknown)
        XCTAssertEqual(prior("claude", claudeMode: .auto), .auto, "what its hooks say, with no flag")
        XCTAssertEqual(prior("claude", "--permission-mode", "auto", claudeMode: .plan), .readOnly, "the mode it changed to")

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        func turn(_ sandbox: String) -> String { #"{"type":"turn_context","payload":{"sandbox_policy":{"type":"\#(sandbox)"}}}"# }
        for (turns, access) in [(["read-only", "workspace-write"], QuotaAccess.Prior.workspaceEdits), (["workspace-write", "new-kind"], .unknown)] {
            try Data((turns.map(turn) + [#"{"type":"event_msg","payload":{"text":"\"turn_context\""}}"#]).joined(separator: "\n").utf8).write(to: url)
            XCTAssertEqual(prior("codex", "--sandbox", "read-only", rollout: url.path), access)
        }

        for (configured, access, launched) in [
            (AgentLaunch.claude(resume: nil, mode: .auto), QuotaAccess.Prior.auto, AgentLaunch.claude(resume: nil, mode: .manual)),
            (.claude(resume: nil, mode: .auto), .readOnly, .claude(resume: nil, mode: .plan)),
            (.claude(resume: nil, mode: .acceptEdits), .unknown, .claude(resume: nil, mode: .plan)),
            (.codex(resume: nil, mode: .fullAuto), .auto, .codex(resume: nil, mode: .workspaceWrite)),
            (.codex(resume: nil, mode: .default), .workspaceEdits, .codex(resume: nil, mode: .workspaceWrite)),
            (.codex(resume: nil, mode: .readOnly), .auto, .codex(resume: nil, mode: .readOnly)),
            (.agy(resume: nil, mode: .auto), .workspaceEdits, .agy(resume: nil, mode: .acceptEdits)),
            (.agy(resume: nil, mode: .auto, model: "gemini-pro"), .readOnly, .agy(resume: nil, mode: .plan, model: "gemini-pro"))
        ] {
            XCTAssertEqual(QuotaAccess.launch(configured, prior: access), launched)
        }
        for skipsChecks in [AgentLaunch.codex(resume: nil, mode: .bypass), .claude(resume: nil, mode: .bypassPermissions),
                            .agy(resume: nil, mode: .bypassPermissions)] {
            XCTAssertNil(QuotaAccess.launch(skipsChecks, prior: .auto))
        }
    }

    func testIncompleteToolCallAndItsResult() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let call = #"{"type":"response_item","payload":{"type":"function_call","call_id":"c"}}"#
        let output = #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"c"}}"#
        let failure = #"{"timestamp":"2026-01-01T10:00:00.000Z","type":"event_msg","payload":{"type":"task_complete","error":{"codex_error_info":"usage_limit_exceeded"}}}"#
        for (lines, held) in [([call, failure], true), ([call, output, failure], false)] {
            try Data(lines.joined(separator: "\n").utf8).write(to: url)
            XCTAssertEqual(CodexTurnEnd.last(inRolloutAt: url.path)?.unverifiedCall, held)
        }
    }

    func testAgyAccessReceiptAndJournalMigration() throws {
        for key in ["GOOGLE_API_KEY", "GEMINI_API_KEY", "GOOGLE_CLOUD_PROJECT", "AGY_CONFIG_DIR"] {
            XCTAssertFalse(QuotaAccess.allows([key: "x"], for: .agy))
        }
        XCTAssertTrue(QuotaAccess.subscription(.agy, output: Data("1.6.7\n".utf8), error: Data()))
        XCTAssertFalse(QuotaAccess.subscription(.agy, output: Data("1.5.9\n".utf8), error: Data()))

        let agyQuota = AgyQuota(buckets: [.init(group: "Gemini Models", window: "5h", fraction: 0.8, resetsAt: now + 3600)], reportedAt: now, modelsByGroup: ["Gemini Models": ["gemini-pro"]])
        let standings = PlanFixture.standings([.init(.claude, used: 100)], now: now)
            + PlanStanding.all(limits: [], agy: agyQuota, running: [], now: now, calendar: .current)
        let dest = QuotaContinuityDestination(provider: .agy, model: "gemini-pro", modelGroup: "Gemini Models")
        let handoff = try XCTUnwrap(QuotaHandoff(from: .claude, to: dest, standings: standings, now: now))
        let origin = QuotaHandoffSource(column: UUID(), process: .init(pid: 31, startedAt: now - 100), space: "space", since: now)
        var record = QuotaTransfer(id: UUID(), task: "task", worker: "worker", mission: "mission", source: origin,
                                   handoff: handoff, automatic: true, prompt: "[Nirux] Continue this task", started: now)
        record.phase = .launching
        record.sentAt = now
        let session = UUID().uuidString
        let front = ForegroundProcess(instance: .init(pid: 70, startedAt: now), name: "agy", arguments: ["agy", "--model", "gemini-pro", "-i", record.prompt])
        let wrongPromptFront = ForegroundProcess(instance: .init(pid: 70, startedAt: now), name: "agy", arguments: ["agy", "-i", "other"])
        let mainEvent = AgentHookEvent(
            kind: .agy, payload: ["hookEventName": "SessionStart", "conversationId": session, "rootConversationId": session],
            env: ["NIRUX_AGENT_UUID": record.worker, "NIRUX_WORKSPACE_ID": record.task], now: now, emitterProcess: front.instance
        )
        let subagentEvent = AgentHookEvent(
            kind: .agy, payload: ["hookEventName": "SessionStart", "conversationId": UUID().uuidString, "rootConversationId": session],
            env: ["NIRUX_AGENT_UUID": record.worker, "NIRUX_WORKSPACE_ID": record.task], now: now, emitterProcess: front.instance
        )
        XCTAssertEqual(record.receipt(try XCTUnwrap(mainEvent), foreground: front, ownsEmitter: true), session)
        XCTAssertNil(record.receipt(try XCTUnwrap(mainEvent), foreground: wrongPromptFront, ownsEmitter: true))
        XCTAssertNil(record.receipt(try XCTUnwrap(subagentEvent), foreground: front, ownsEmitter: true))

        // Verify durable wait + v1 legacy dictionary migration
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("journal.json")
        let legacy = try JSONEncoder().encode([record.task: record])
        try PrivateFileWrite.write(legacy, to: url)
        var migrated = QuotaTransferJournal(url: url)
        XCTAssertFalse(migrated.unreadable)
        XCTAssertEqual(migrated.records[record.task]?.id, record.id)
        let wait = QuotaWait(
            id: UUID(), task: "waiting-task", space: "space", worker: "w2", source: .claude,
            sourceProcess: nil, sourceSession: nil, sourceFailedAt: now, attempted: [.claude],
            waitingSince: now, nextCheckAt: now + 600, lastCheckedAt: now, needsRecheck: false,
            code: "hold:capacity", reason: QuotaHold.capacity.description, skippedReasons: [], role: .local
        )
        XCTAssertTrue(migrated.recordWait(wait))
        let reloaded = QuotaTransferJournal(url: url)
        XCTAssertEqual(reloaded.waits["waiting-task"], wait)
        XCTAssertEqual(wait.diagnostic, QuotaHold.capacity.description, "no code of its own in front of the user")
    }
}
