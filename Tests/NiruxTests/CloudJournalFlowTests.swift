import AppKit
import XCTest
import os
@testable import Nirux

@MainActor
final class CloudJournalDirectFlowTests: XCTestCase {
    func testDirectClaudeWaitsForAnEmptyPromptAndReportsPartialPasteOnce() throws {
        try withClaudeTask { harness, task, cloud, worker in
            cloud.version = 7
            cloud.direct = true
            let shell = harness.shell
            let column = try XCTUnwrap(task.columns.first)
            let wait = try question(in: task, harness, cloud)
            let key = try XCTUnwrap(task.cloudJournal?.line.key)
            sync(harness, until: "the proven session") { cloud.offered != nil }
            let target = try XCTUnwrap(cloud.offered)
            let saved = try XCTUnwrap(Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudJournal)
            XCTAssertEqual(saved.conversation?.target.uuidString, target)
            try hook(.userPromptSubmit, of: column, in: shell)
            cloud.directText = "Please check again"
            let before = cloud.polls
            sync(harness, until: "the busy agent has consulted its inbox") { cloud.polls > before }
            XCTAssertEqual(cloud.takes, 0)
            var pastes: [String] = []
            shell.sideEffects.pasteCloudAnswer = { _, text, _, done in
                pastes.append(text)
                done(.init(outcome: .cancelled, written: 1), Date().timeIntervalSince1970)
            }
            try hook(.stop, of: column, in: shell, saying: "Finished")
            sync(harness, seeing: cloud, until: "interrupted paste recorded") { cloud.outcomes == ["uncertain"] }
            XCTAssertEqual(cloud.takes, 1)
            XCTAssertEqual(pastes, [TypedPromptSanitizer.bracketedPaste(for: "Please check again")!])
            XCTAssertEqual(shell.toast?.message, "Part of the message from your iPhone stayed in the prompt of “\(task.title)”, unsent")
            XCTAssertFalse(worker.typed.contains("Please check again"))
            XCTAssertFalse(cloud.entries.contains { $0.type == "wait.closed" && $0.fields["wait"] as? String == wait && $0.fields["by"] != nil })
            XCTAssertEqual(task.cloudJournal?.line.key, key)
            try show(task, false)
            sync(harness, until: "the next poll revoked the address") { cloud.offered == nil }
        }
    }

    func testDirectClaudeDeliversOnlyAfterARealGrantAndObservesTheNextTurn() throws {
        try withClaudeTask { harness, task, cloud, worker in
            cloud.version = 7
            cloud.direct = true
            _ = try question(in: task, harness, cloud)
            cloud.directText = "Check my notebook"
            try takes("Check my notebook", worker, in: task, harness)
            sync(harness, seeing: cloud, until: "delivered") { cloud.outcomes == ["delivered"] }
            sync(harness, seeing: cloud, until: "the agent started") { cloud.outcomes.last == "active" }
            XCTAssertEqual(cloud.takes, 1)
            XCTAssertEqual(worker.input.components(separatedBy: "Check my notebook").count, 2)
        }
    }

    func testDirectRevokingSharingDuringTheClaimPreventsThePaste() throws {
        try withClaudeTask { harness, task, cloud, worker in
            cloud.version = 7
            cloud.direct = true
            _ = try question(in: task, harness, cloud)
            cloud.onTake = { try self.show(task, false) }
            cloud.directText = "Stay private"
            sync(harness, seeing: cloud, until: "the claim was refused and retired") { cloud.outcomes == ["refused"] && cloud.offered == nil }
            XCTAssertEqual(cloud.takes, 1)
            XCTAssertFalse(worker.typed.contains("Stay private"))
        }
    }

    /// A phone's message has restarted the Codex that was stopped.
    private func withResumedCodex(
        _ body: (UIFlowHarness, ColumnState, JournalCloud, _ thread: String, _ queued: () -> [CodexQueue.Request]) throws -> Void
    ) throws {
        let rollout = RolloutFile(in: try rolloutFolder(), startedAt: "12-00-00")
        try rollout.append([CodexRollout.user("Check the trail")])
        try withTask(.codex, workerCommand: { $0.command(named: "codex", arguments: ["resume", rollout.thread]) }) { harness, task, cloud, worker in
            let shell = harness.shell
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            let codex = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot()))
            shell.sessionLedger.record(AgentSessionObservation(
                agent: .codex, sessionID: rollout.thread, event: .stop, source: nil, timestamp: Date().timeIntervalSince1970,
                agentProcess: codex.instance, name: nil, cwd: task.cwd,
                transcriptPath: rollout.url.path, checkout: nil, pullRequest: nil, workspaceID: task.id, workspaceTitle: task.title,
                agentUUID: column.agentUUID, columnIndex: 0
            ), spaceID: task.profileID)
            cloud.version = 7
            (cloud.direct, cloud.stops) = (true, true)
            cloud.supportsPresence = true
            task.isResident = true
            try allowProfiles(task)
            try show(task, true)
            sync(harness, until: "the live conversation") { cloud.mode == "send" }
            let target = try XCTUnwrap(cloud.offered)
            XCTAssertEqual(kill(codex.instance.pid, SIGTERM), 0)
            sync(harness, until: "a stopped conversation offers only resume") { cloud.mode == "resume" }
            sync(harness, until: "the stopped profile refers to the same resume offer") {
                cloud.snapshots.last?.first?["resumeTarget"] as? String == target
            }
            XCTAssertNil(cloud.snapshots.last?.first?["thread"])
            XCTAssertEqual(cloud.snapshots.last?.first?["cli"] as? String, "codex")
            XCTAssertEqual(cloud.snapshots.last?.first?["status"] as? String, "stopped")
            XCTAssertEqual(cloud.offered, target)
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
            harness.restartedAgent = worker.command(named: "codex", arguments: ["resume", rollout.thread])
            var requests: [CodexQueue.Request] = []
            shell.sideEffects.queueCodexMessage = { request, done in requests.append(request); done(.queued) }
            cloud.directText = "Check the elevation"
            sync(harness, until: "the exact conversation restarted") {
                column.pty?.runningAgent(snapshot: harness.shownReading()) == .codex && !shell.resumingTasks.contains(task.id)
            }
            let launch = try XCTUnwrap(harness.terminalRestarts.last)
            XCTAssertTrue(launch.contains("resume") && launch.contains(rollout.thread), launch)
            XCTAssertFalse(launch.contains("Check the elevation"))
            try body(harness, column, cloud, rollout.thread) { requests }
            XCTAssertEqual(cloud.takes, 1)
            XCTAssertEqual(harness.terminalRestarts.count, 1)
        }
    }

    func testDirectResumeRestartsOnlyTheRecordedCodexThreadAndWaitsForItsPrompt() throws {
        try withResumedCodex { harness, column, cloud, thread, queued in
            column.pty?.onProgramStatus?(.init(state: .idle, kind: nil, message: nil, agent: .codex))
            sync(harness, seeing: cloud, until: "one submission to the resumed thread") { cloud.outcomes == ["delivered"] }
            XCTAssertEqual(queued().map(\.thread), [thread])
            XCTAssertEqual(queued().map(\.message), ["Check the elevation"])
        }
    }

    /// The phone hears what last kept the message, not what did before.
    func testDirectResumeSaysWhyItGaveUp() throws {
        try withResumedCodex { harness, column, cloud, _, queued in
            let pty = try XCTUnwrap(column.pty)
            @MainActor func box() -> DirectMailbox? { harness.shell.cloudJournalCenter.mail.values.first { $0.resuming != nil } }
            box()?.resuming?.until = .distantFuture
            pty.onProgramStatus?(.init(state: .blocked, kind: "permission", message: nil, agent: .codex))
            sync(harness, until: "its dialog") { box()?.resuming?.reason == .question }
            kill(try XCTUnwrap(pty.foregroundProcess(snapshot: harness.shownReading())).instance.pid, SIGKILL)
            sync(harness, until: "its end") { box()?.resuming?.reason == .agentGone }
            box()?.resuming?.until = .distantPast
            sync(harness, seeing: cloud, until: "given up") { cloud.outcomes == ["refused"] }
            XCTAssertEqual(cloud.reasons, ["agent-gone"])
            XCTAssertTrue(queued().isEmpty)
        }
    }

    func testDirectOfflineOfferSurvivesOnlyTheSameCodexProcess() throws {
        for replace in [false, true] {
            let session = UUID().uuidString.lowercased()
            let args = ["resume", session]
            try withTask(.codex, workerCommand: { $0.command(named: "codex", arguments: args) }) { harness, task, cloud, worker in
                let shell = harness.shell
                shell.cloudJournalCenter.retryDelay = 0
                let pty = try XCTUnwrap(task.columns.first?.pty)
                let original = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot()))
                var requests: [String] = []
                shell.sideEffects.queueCodexMessage = { request, done in requests.append(request.message); done(.queued) }
                cloud.version = 7
                cloud.direct = true
                try show(task, true)
                sync(harness, until: "first process offers send") { cloud.mode == "send" }
                let target = try XCTUnwrap(cloud.offered)
                let line = try XCTUnwrap(task.cloudJournal?.line.key)
                let box = try XCTUnwrap(shell.cloudJournalCenter.mail[line])
                harness.waitUntil("poll returned") { !box.busy }
                cloud.queuedTarget = target
                cloud.directText = "Only for the first process"
                cloud.isDown = true
                let polls = cloud.polls
                if replace {
                    XCTAssertEqual(kill(original.instance.pid, SIGTERM), 0)
                    harness.waitUntil("original exited") { !ProcessSnapshot().contains(original.instance) }
                    pty.sendRaw("(" + worker.command(named: "codex", arguments: args) + ")\r")
                    harness.waitUntil("another process resumed the same thread") {
                        guard let next = pty.foregroundProcess(snapshot: harness.shownReading()) else { return false }
                        return next.name == "codex" && next.instance != original.instance
                    }
                }
                pty.onProgramStatus?(.init(state: .idle, kind: nil, message: nil, agent: .codex))
                sync(harness, until: "offline request") { cloud.missed > 0 }
                XCTAssertEqual(cloud.polls, polls)
                cloud.isDown = false
                box.next = .distantPast
                sync(harness, until: "back online") { cloud.polls > polls && cloud.mode == "send" }
                harness.waitUntil("delivery settled") { !box.busy }
                XCTAssertEqual(cloud.offered == target, !replace)
                XCTAssertEqual(cloud.takes, replace ? 0 : 1)
                XCTAssertEqual(requests, replace ? [] : ["Only for the first process"])
            }
        }
    }

    func testDirectCodexUsesOnlyTheProvenQueueAndWaitsForActivity() throws {
        try withCodexTask(prompt: "Review") { harness, task, cloud, worker in
            cloud.version = 7
            cloud.direct = true
            let shell = harness.shell
            try show(task, true)
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            let codex = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot()))
            let thread = UUID().uuidString.lowercased()
            var requests: [CodexQueue.Request] = []
            shell.sideEffects.queueCodexMessage = { request, done in
                requests.append(request)
                done(.queued)
            }
            sync(harness, until: "published") { cloud.started.count == 1 }
            XCTAssertNil(cloud.offered)
            pty.onProgramStatus?(.init(state: .working, kind: nil, message: nil, agent: .codex))
            let event = try XCTUnwrap(AgentHookEvent(kind: .codex, payload: [
                "type": "agent-turn-complete", "thread-id": thread, "input-messages": ["Review"], "last-assistant-message": "Done"
            ], env: ["NIRUX_AGENT_UUID": try XCTUnwrap(column.agentUUID)], now: Date().timeIntervalSince1970, emitterProcess: codex.instance))
            shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event))])
            cloud.directText = "Try once"
            sync(harness, until: "Codex proved its thread") { cloud.offered != nil }
            XCTAssertTrue(requests.isEmpty)
            pty.onProgramStatus?(.init(state: .done, kind: nil, message: nil, agent: .codex))
            sync(harness, seeing: cloud, until: "CLI delivery") { cloud.outcomes == ["delivered"] }
            XCTAssertEqual(requests.map(\.thread), [thread])
            XCTAssertEqual(requests.map(\.message), ["Try once"])
            XCTAssertFalse(worker.typed.contains("Try once"))
            cloud.directText = "Then this"
            let polls = cloud.polls
            sync(harness, until: "a poll before its turn starts") { cloud.polls > polls + 1 }
            XCTAssertEqual(cloud.takes, 1)
            pty.onProgramStatus?(.init(state: .working, kind: nil, message: nil, agent: .codex))
            sync(harness, seeing: cloud, until: "activity after delivery") { cloud.outcomes.last == "active" }
            XCTAssertEqual(cloud.takes, 1)
        }
    }
}

/// A space with "Show tasks in Nirux Cloud" on keeps each task's journal and
/// card on the server: where its agent stands, what it says and does, who may
/// answer it. Off, nothing leaves the Mac.
@MainActor
final class CloudJournalPublishingFlowTests: XCTestCase {
    func testNothingLeavesTheMacUntilItsSpaceShowsItsTasks() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            for _ in 0..<3 { shell.syncCloudJournals(snapshot: harness.shownReading()) }
            XCTAssertTrue(shell.cloudJournalCenter.tokens.isEmpty, "off by default: no token read")
            XCTAssertTrue(shell.cloudJournalCenter.performing.isEmpty && shell.cloudJournalCenter.protocolRequests.isEmpty, "nothing asked")
            XCTAssertNil(task.cloudJournal)
            XCTAssertFalse(AgentHookCenter.shared.journalsFinalMessages, "final messages still dropped")

            shell.showSpaceSettings(profileID: task.profileID, tab: .defaults)
            let toggle = try XCTUnwrap(shell.spaceSettings).defaults.cloudSwitch
            XCTAssertTrue(toggle.accessibilityHelp()?.contains("click Paste it") == true)
            toggle.state = .on
            toggle.sendAction(toggle.action, to: toggle.target)
            sync(harness, until: "its status on the server") { cloud.entries.contains { $0.type == "task.status" } }
            XCTAssertEqual(cloud.started.map(\.title), [task.title])
            XCTAssertEqual(cloud.started.map(\.owner), ["mac"])
            XCTAssertEqual(cloud.started.first?.workspace, ["kind": "folder"], "no repository")
            XCTAssertFalse(cloud.entries.contains { $0.type == "task.space" }, "protocol 2 takes no space")
            XCTAssertTrue(AgentHookCenter.shared.journalsFinalMessages)

            harness.shell.saveState()
            let saved = try XCTUnwrap(Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudJournal)
            XCTAssertEqual(saved.server, Self.server)
            XCTAssertEqual(saved.line.taskID, cloud.started.first?.id, "a relaunch goes on with the same task")
        }
    }

    func testAnAgentPublishesItsCharacterAndReleaseOnceOnProtocolSeven() throws {
        try withClaudeTask { harness, task, cloud, _ in
            try show(task, true)
            task.isResident = true
            task.character = .init(shape: .shield, light: .coral)
            cloud.version = 6
            sync(harness, until: "the space is visible on the older server") { cloud.entries.contains { $0.type == "task.space" } }
            @MainActor func roles() -> [Any] { cloud.entries.filter { $0.type == "task.role" }.compactMap { $0.fields["role"] } }
            XCTAssertTrue(roles().isEmpty)
            cloud.version = 7
            harness.shell.cloudJournalCenter.recheck(Self.server)
            sync(harness, until: "the server knows the agent") { !roles().isEmpty }
            let role = try XCTUnwrap(roles().first as? [String: Any])
            XCTAssertEqual(role["kind"] as? String, "agent")
            XCTAssertEqual(role["character"] as? [String: String], ["shape": "shield", "light": "coral"])
            task.character = .init(shape: .round, light: .mint)
            sync(harness, until: "its new character") { roles().count == 2 }
            task.isResident = false
            sync(harness, until: "the agent is a regular task again") { roles().last is NSNull }
            XCTAssertEqual(roles().count, 3)
            task.isResident = true
            sync(harness, until: "the same task is promoted again") { roles().count == 4 }
            let promoted = try XCTUnwrap(roles().last as? [String: Any])
            XCTAssertEqual(promoted["kind"] as? String, "agent")
            XCTAssertEqual(promoted["character"] as? [String: String], ["shape": "round", "light": "mint"])
            XCTAssertEqual(cloud.started.count, 1)
        }
    }

    func testPromotedAntigravityAndGrokShareOnlyTheirIdentityWithoutAJournal() throws {
        for agent in [CodingAgent.agy, .grok] {
            try withTask(agent, workerCommand: { $0.command(named: agent.rawValue) }) { harness, task, cloud, _ in
                let shell = harness.shell
                task.isResident = true
                task.character = .init(shape: .shield, light: .coral)
                cloud.version = 7
                cloud.supportsPresence = true
                shell.syncCloudJournals(snapshot: harness.shownReading())
                XCTAssertTrue(shell.cloudJournalCenter.tokens.isEmpty)
                try show(task, true)
                sync(harness, until: "the server supports profiles") { shell.cloudJournalCenter.presence[Self.server]?.supported == true }
                shell.syncCloudJournals(snapshot: harness.shownReading())
                XCTAssertFalse(try XCTUnwrap(shell.cloudJournalCenter.presence[Self.server]).pending)
                XCTAssertTrue(cloud.snapshots.isEmpty)
                shell.showSpaceSettings(profileID: task.profileID, tab: .defaults)
                let toggle = try XCTUnwrap(shell.spaceSettings).defaults.profilesSwitch
                XCTAssertTrue(toggle.isEnabled && toggle.state == .off)
                toggle.state = .on
                toggle.sendAction(toggle.action, to: toggle.target)
                let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: task.profileID))
                XCTAssertEqual(store.load().defaults.cloudAgentProfiles, true)
                shell.cloudJournalCenter.settings.removeAll()
                sync(harness, until: "the promoted agent is visible") { !cloud.snapshots.isEmpty }
                let first = try XCTUnwrap(cloud.snapshots.first)
                let row = try XCTUnwrap(first.first)
                XCTAssertEqual(first.count, 1)
                XCTAssertEqual(row["id"] as? String, task.id)
                XCTAssertEqual(row["cli"] as? String, agent.rawValue)
                XCTAssertEqual(row["character"] as? [String: String], ["shape": "shield", "light": "coral"])
                XCTAssertEqual((row["space"] as? NSDictionary)?["id"] as? String, task.profileID)
                XCTAssertTrue(Set(row.allKeys.compactMap { $0 as? String }).isSubset(of: ["id", "title", "cli", "status", "space", "character"]))
                task.title = "Renamed"
                task.character = .init(shape: .drop, light: .sky)
                sync(harness, until: "the same agent renamed") { cloud.snapshots.last?.first?["title"] as? String == "Renamed" }
                XCTAssertEqual(cloud.snapshots.last?.first?["id"] as? String, task.id)
                XCTAssertEqual(cloud.snapshots.last?.first?["character"] as? [String: String], ["shape": "drop", "light": "sky"])
                task.isResident = false
                sync(harness, until: "demoted") { cloud.snapshots.last?.isEmpty == true }
                task.isResident = true
                sync(harness, until: "promoted again") { cloud.snapshots.last?.count == 1 }
                toggle.state = .off
                toggle.sendAction(toggle.action, to: toggle.target)
                XCTAssertNil(store.load().defaults.cloudAgentProfiles)
                XCTAssertTrue(store.load().defaults.showsTasksInCloud)
                sync(harness, until: "profile consent revoked") { cloud.snapshots.last?.isEmpty == true }
                toggle.state = .on
                toggle.sendAction(toggle.action, to: toggle.target)
                sync(harness, until: "profile consent renewed") { cloud.snapshots.last?.count == 1 }
                try show(task, false)
                sync(harness, until: "last space hidden") { cloud.snapshots.last?.isEmpty == true }
                XCTAssertTrue(cloud.started.isEmpty && cloud.entries.isEmpty)
                XCTAssertNil(task.cloudJournal)
            }
        }
    }

    func testAntigravityShowsItsThreadToAServerThatKeepsItAndNeverWhatWasTyped() throws {
        let home = try rolloutFolder()
        let conversation = UUID().uuidString.lowercased()
        let transcript = home.appendingPathComponent(".gemini/antigravity-cli/brain/\(conversation)/.system_generated/logs/transcript_full.jsonl")
        func append(_ lines: [[String: Any]]) throws {
            try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
            let old = (try? Data(contentsOf: transcript)) ?? Data()
            try (old + AgyTranscript.file(lines)).write(to: transcript)
        }
        try withTask(.agy, workerCommand: { $0.command(named: "agy") }) { harness, task, cloud, _ in
            let shell = harness.shell
            shell.sideEffects.homeDirectory = { home.path }
            cloud.version = 7
            cloud.supportsPresence = true
            cloud.direct = true
            task.isResident = true
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            let column = try XCTUnwrap(task.columns.first)
            column.onAgentAttention = { _ in }
            let pty = try XCTUnwrap(column.pty)
            let agy = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot()))
            @MainActor func says(_ state: AgentProgramStatus.State, _ kind: String? = nil) {
                pty.onProgramStatus?(.init(state: state, kind: kind, message: nil, agent: .agy))
            }
            @MainActor func statuses() -> [String] { cloud.entries.filter { $0.type == "task.status" }.compactMap { $0.fields["status"] as? String } }
            @MainActor func messages() -> [String] { cloud.entries.filter { $0.type == "message" }.compactMap { $0.fields["text"] as? String } }
            let event = try XCTUnwrap(AgentHookEvent(
                kind: .agy, payload: ["hookEventName": "SessionStart", "conversationId": conversation, "cwd": task.cwd, "lastUserInput": "TYPED one"],
                env: ["NIRUX_AGENT_UUID": try XCTUnwrap(column.agentUUID)], now: Date().timeIntervalSince1970, emitterProcess: agy.instance
            ))
            shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event))])
            says(.working)
            try append([AgyTranscript.typed("TYPED one"), AgyTranscript.said("Reading.", calling: "read_file", ["Path": task.cwd + "/note.txt"])])
            try show(task, true)
            try allowProfiles(task)
            shell.cloudJournalCenter.settings.removeAll()

            sync(harness, until: "the older server has the profile") { cloud.snapshots.last?.first?["cli"] as? String == "agy" }
            XCTAssertNil(cloud.snapshots.last?.first?["journal"])
            XCTAssertTrue(cloud.started.isEmpty, "it would hide the thread")

            cloud.keepsAgyThreads = true
            shell.cloudJournalCenter.recheck(Self.server)
            sync(harness, until: "the updated server links its thread") {
                cloud.snapshots.last?.first?["thread"] as? Bool == true && cloud.started.map(\.agent) == ["agy"]
            }
            sync(harness, until: "its turn so far") { cloud.steps.count == 2 && statuses() == ["working"] }
            XCTAssertEqual(cloud.steps, [["kind": "text", "text": "Reading."], ["kind": "tool", "tool": "Read", "target": "note.txt"]])

            says(.blocked, "permission")
            sync(harness, until: "a dialog in its terminal") {
                statuses() == ["working", "needs-you"] && cloud.snapshots.last?.first?["status"] as? String == "needs-you"
            }
            pty.sendRaw("\u{1B}[B")
            harness.waitUntil("an arrow in the dialog") { harness.shell.updateSidebar(); return pty.cachedAgentState != .needsAttention }
            sync(harness, until: "a heartbeat after") { true }
            XCTAssertEqual(statuses().last, "needs-you", "the dialog still waits")
            says(.working)
            sync(harness, until: "the dialog answered") { statuses().last == "working" }

            try append([AgyTranscript.said("Three ideas to keep.")])
            says(.done)
            sync(harness, until: "its answer") { messages() == ["Three ideas to keep."] && statuses().last == "idle" }
            sync(harness, until: "its card at rest") { cloud.snapshots.last?.first?["status"] as? String == "idle" }
            XCTAssertEqual(statuses(), ["working", "needs-you", "working", "idle"], "a turn's end never needs the user")

            says(.working)
            sync(harness, until: "another turn") { statuses().last == "working" }
            try append([AgyTranscript.typed("TYPED two"), AgyTranscript.said("Half an answer")])
            says(.error)
            sync(harness, until: "the turn failed") { statuses().last == "idle" && cloud.steps.last?["text"] as? String == "Half an answer" }
            XCTAssertEqual(statuses().filter { $0 == "needs-you" }.count, 1)
            XCTAssertEqual(messages(), ["Three ideas to keep."])

            says(.working)
            try append([AgyTranscript.typed("TYPED three"), AgyTranscript.said("The key:\nAKIAIOSFODNN7EXAMPLE\nKeep it safe.")])
            says(.done)
            says(.working)
            try append([AgyTranscript.typed("TYPED four"), AgyTranscript.called("run_command", ["CommandLine": "ls"])])
            sync(harness, until: "an answer another turn followed at once") { messages().count == 2 }
            XCTAssertEqual(messages().last, "The key:\n[withheld: it looks like a secret]\nKeep it safe.")

            XCTAssertFalse(cloud.entries.contains { $0.type == "wait.opened" }, "a turn's end asks nothing")
            XCTAssertFalse(cloud.bodies.isEmpty)
            for secret in ["TYPED", "THOUGHT"] { XCTAssertFalse(cloud.bodies.contains { $0.contains(secret) }, secret) }

            cloud.keepsAgyThreads = false
            shell.cloudJournalCenter.recheck(Self.server)
            sync(harness, until: "back on an older server, the profile alone") {
                task.cloudJournal == nil && cloud.snapshots.last?.first.map { $0["journal"] == nil } == true
            }
            XCTAssertEqual(cloud.started.count, 1)
        }
    }

    func testAContinuedAntigravityConversationShowsTheTurnsOfItsProcess() throws {
        for isKnownBefore in [true, false] { try continuedConversation(isKnownBefore: isKnownBefore) }
    }

    private func continuedConversation(isKnownBefore: Bool) throws {
        let home = try rolloutFolder()
        let conversation = UUID().uuidString.lowercased()
        let logs = home.appendingPathComponent(".gemini/antigravity-cli/brain/\(conversation)/.system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try withTask(.agy, workerCommand: { $0.command(named: "agy") }) { harness, task, cloud, _ in
            let shell = harness.shell
            shell.sideEffects.homeDirectory = { home.path }
            cloud.version = 7
            cloud.keepsAgyThreads = true
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            let column = try XCTUnwrap(task.columns.first)
            column.onAgentAttention = { _ in }
            let pty = try XCTUnwrap(column.pty)
            let agy = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot()))
            pty.onProgramStatus?(.init(state: .working, kind: nil, message: nil, agent: .agy))
            try show(task, true)
            sync(harness, until: "its thread") { task.cloudJournal?.line.taskID != nil }

            // `agy --continue`: its conversation is known once its first turn is over.
            let before = [AgyTranscript.typed("TYPED", at: Date(timeIntervalSince1970: agy.instance.startedAt - 3600)), AgyTranscript.said("Yesterday's answer.")]
            let today = [AgyTranscript.typed("TYPED"), AgyTranscript.called("run_command", ["CommandLine": "ls"]), AgyTranscript.said("Today's answer.")]
            @MainActor func write(_ turns: [[String: Any]]) throws {
                try AgyTranscript.file(turns).write(to: logs.appendingPathComponent("transcript_full.jsonl"))
            }
            try write(isKnownBefore ? before : before + today)
            let stop = try XCTUnwrap(AgentHookEvent(
                kind: .agy, payload: ["hookEventName": "Stop", "conversationId": conversation, "cwd": task.cwd],
                env: ["NIRUX_AGENT_UUID": try XCTUnwrap(column.agentUUID)], now: Date().timeIntervalSince1970, emitterProcess: agy.instance
            ))
            shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(stop))])
            if isKnownBefore {
                sync(harness, until: "its transcript read") { task.cloudJournal.map { shell.cloudJournalCenter.stepReaders[$0.line.key] != nil } == true }
                try write(before + today)
            }
            pty.onProgramStatus?(.init(state: .done, kind: nil, message: nil, agent: .agy))
            sync(harness, until: "the turn it ran") { cloud.entries.contains { $0.type == "message" } }
            XCTAssertEqual(cloud.entries.filter { $0.type == "message" }.map { $0.fields["text"] as? String }, ["Today's answer."])
            XCTAssertEqual(cloud.steps, [["kind": "tool", "tool": "Bash", "target": "ls"]])
        }
    }

    func testANewConversationInARunningAntigravityGoesOnInItsThreadAndResumes() throws {
        let home = try rolloutFolder()
        let (first, second) = (UUID().uuidString.lowercased(), UUID().uuidString.lowercased())
        try withTask(.agy, workerCommand: { $0.command(named: "agy") }) { harness, task, cloud, _ in
            let shell = harness.shell
            shell.sideEffects.homeDirectory = { home.path }
            cloud.version = 7
            cloud.keepsAgyThreads = true
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            let column = try XCTUnwrap(task.columns.first)
            column.onAgentAttention = { _ in }
            let pty = try XCTUnwrap(column.pty)
            let agy = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot()))
            @MainActor func messages() -> [String] { cloud.entries.filter { $0.type == "message" }.compactMap { $0.fields["text"] as? String } }
            @MainActor func hears(_ name: String, _ conversation: String) throws {
                let event = try XCTUnwrap(AgentHookEvent(
                    kind: .agy,
                    payload: ["hookEventName": name, "conversationId": conversation, "rootConversationId": conversation, "cwd": task.cwd], env: ["NIRUX_AGENT_UUID": try XCTUnwrap(column.agentUUID)],
                    now: Date().timeIntervalSince1970, emitterProcess: agy.instance
                ))
                shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event))])
            }
            @MainActor func runs(_ conversation: String, answering text: String) throws {
                let logs = home.appendingPathComponent(".gemini/antigravity-cli/brain/\(conversation)/.system_generated/logs")
                try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
                try AgyTranscript.file([AgyTranscript.typed("TYPED"), AgyTranscript.said(text)]).write(to: logs.appendingPathComponent("transcript_full.jsonl"))
                try hears("SessionStart", conversation)
                for state in [AgentProgramStatus.State.working, .done] { pty.onProgramStatus?(.init(state: state, kind: nil, message: nil, agent: .agy)) }
            }
            try show(task, true)
            try runs(first, answering: "One.")
            sync(harness, until: "the first conversation's answer") { messages() == ["One."] }
            try runs(second, answering: "Two.")
            try hears("Stop", first)
            sync(harness, until: "the new conversation's answer") { messages() == ["One.", "Two."] }
            XCTAssertEqual(cloud.started.count, 1)
            let saved = try XCTUnwrap(shell.persistedState().workspaces.first { $0.id == task.id }?.columns.first)
            XCTAssertEqual(saved.agySessionID, second, "a relaunch resumes the conversation in the terminal")
        }
    }

    func testClaudeTakingOverFromAntigravityGetsItsOwnThread() throws {
        try withClaudeTask { harness, task, cloud, _ in
            cloud.version = 7
            cloud.keepsAgyThreads = true
            let before = NiruxCloud.Line(key: UUID()).after(.launched(keys: UUID())).after(.started(taskID: "task_synthetic1"))
            task.cloudJournal = CloudJournal(server: Self.server, title: task.title, agent: .agy, line: before)
            cloud.copies = (1, "mac", "mac")
            task.cloudJournal?.copy = .init(number: 1, left: .init(
                held: .init(session: "one", bytes: 0, digest: Data()), code: .init(commit: nil, head: nil, content: ""), notes: [:]
            ))
            let center = harness.shell.cloudJournalCenter
            center.retryDelay = 30
            center.copies.removals[before.key] = .init(next: .distantPast, failures: 7)
            cloud.removalsFail = true
            try show(task, true)
            sync(harness, until: "a removal failed") { center.copies.removals[before.key]?.failures == 8 }
            let next = try XCTUnwrap(center.copies.removals[before.key]?.next)
            XCTAssertLessThanOrEqual(next.timeIntervalSinceNow, 30, "asked again as soon as any other write")
            XCTAssertEqual(harness.shell.cloudCopies(on: Self.server).toRemove, 1, "Settings says so")
            XCTAssertEqual(cloud.started.count, 0, "its copy first")

            cloud.removalsFail = false
            center.copies.removals[before.key] = .init(next: .distantPast, failures: 8)
            sync(harness, until: "Claude's thread") { cloud.started.map(\.agent) == ["claude"] && task.cloudJournal?.agent == .claude }
            XCTAssertEqual(cloud.removals, ["number=1", "number=1"])
        }
    }

    func testClaudeInFrontOfASuspendedAntigravityLeavesItsThread() throws {
        try withTask(.agy, workerCommand: { $0.command(named: "agy") }) { harness, task, cloud, worker in
            cloud.version = 7
            cloud.keepsAgyThreads = true
            cloud.supportsPresence = true
            task.isResident = true
            let pty = try XCTUnwrap(task.columns.first?.pty)
            try show(task, true)
            try allowProfiles(task)
            harness.shell.cloudJournalCenter.settings.removeAll()
            sync(harness, until: "its thread") { cloud.snapshots.last?.first?["thread"] as? Bool == true && task.cloudJournal?.line.taskID != nil }
            let thread = task.cloudJournal?.line.taskID
            pty.sendRaw(Data([26]))
            harness.waitUntil("the shell in front") { pty.foregroundProcess(snapshot: harness.shownReading()).map { Shell.isShell($0.name) } == true }
            sync(harness, until: "its card without a status") { cloud.snapshots.last?.first.map { $0["status"] == nil } == true }
            XCTAssertEqual(cloud.snapshots.last?.first?["thread"] as? Bool, true, "suspended, its thread still opens")
            pty.sendRaw("(" + worker.command(named: "claude") + ")\r")
            harness.waitUntil("Claude in front") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
            sync(harness, until: "a heartbeat with Claude in front") { true }
            XCTAssertEqual(task.cloudJournal?.line.taskID, thread)
            XCTAssertFalse(cloud.entries.contains { $0.fields["status"] as? String == "stopped" })
        }
    }

    func testAnotherAntigravityInTheSameTerminalStartsWithoutTheFirstsDialogNorTurnsRunElsewhere() throws {
        let home = try rolloutFolder()
        let conversation = UUID().uuidString.lowercased()
        let logs = home.appendingPathComponent(".gemini/antigravity-cli/brain/\(conversation)/.system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try withTask(.agy, workerCommand: { $0.command(named: "agy") }) { harness, task, cloud, worker in
            let shell = harness.shell
            shell.sideEffects.homeDirectory = { home.path }
            cloud.version = 7
            cloud.keepsAgyThreads = true
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            let column = try XCTUnwrap(task.columns.first)
            column.onAgentAttention = { _ in }
            let pty = try XCTUnwrap(column.pty)
            @MainActor func binds(_ agy: ForegroundProcess) throws {
                let event = try XCTUnwrap(AgentHookEvent(
                    kind: .agy, payload: ["hookEventName": "Stop", "conversationId": conversation, "cwd": task.cwd],
                    env: ["NIRUX_AGENT_UUID": try XCTUnwrap(column.agentUUID)], now: Date().timeIntervalSince1970, emitterProcess: agy.instance
                ))
                shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event))])
            }
            @MainActor func statuses() -> [String] { cloud.entries.compactMap { $0.fields["status"] as? String } }
            let first = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot()))
            try binds(first)
            let typed = [AgyTranscript.typed("TYPED", at: Date(timeIntervalSince1970: first.instance.startedAt))]
            let transcript = logs.appendingPathComponent("transcript_full.jsonl")
            try AgyTranscript.file(typed).write(to: transcript)
            pty.onProgramStatus?(.init(state: .blocked, kind: "permission", message: nil, agent: .agy))
            try show(task, true)
            sync(harness, until: "its dialog") { statuses().last == "needs-you" }

            kill(first.instance.pid, SIGKILL)
            harness.waitUntil("the shell in front") { pty.foregroundProcess(snapshot: harness.shownReading()).map { Shell.isShell($0.name) } == true }
            try AgyTranscript.file(typed + [AgyTranscript.said("Said in another app.")]).write(to: transcript)
            harness.waitUntil("a later second") { Date().timeIntervalSince1970.rounded(.down) > first.instance.startedAt.rounded(.down) }
            pty.sendRaw("(" + worker.command(named: "agy") + ")\r")
            harness.waitUntil("another agy") { pty.foregroundProcess(snapshot: harness.shownReading()).map { $0.name == "agy" && $0.instance != first.instance } == true }
            try binds(try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())))
            sync(harness, until: "followed again") { task.cloudJournal?.questionOwner.map { $0.process != first.instance } == true }
            sync(harness, until: "its state written") { !["needs-you", "stopped"].contains(statuses().last) }
            pty.onProgramStatus?(.init(state: .working, kind: nil, message: nil, agent: .agy))
            pty.onProgramStatus?(.init(state: .done, kind: nil, message: nil, agent: .agy))
            sync(harness, until: "a heartbeat after its turn") { statuses().last == "idle" }
            XCTAssertFalse(String(describing: task.cloudJournal).contains("another app"))
            XCTAssertFalse(cloud.bodies.contains { $0.contains("another app") })
        }
    }

    func testPresenceKeepsItsSourceAcrossRelaunchAndWithdrawsWithoutAWorker() throws {
        try withCodexTask(prompt: "Review") { harness, task, cloud, _ in
            let shell = harness.shell
            let center = shell.cloudJournalCenter
            cloud.version = 7
            try show(task, true)
            task.isResident = true
            sync(harness, until: "the v7 server has its journal") { cloud.entries.contains { $0.type == "task.space" } }
            XCTAssertTrue(cloud.snapshots.isEmpty)
            cloud.supportsPresence = true
            try allowProfiles(task)
            center.recheck(Self.server)
            sync(harness, until: "the same Codex journal is linked") { cloud.snapshots.last?.first?["thread"] as? Bool == true }
            let key = try XCTUnwrap(task.cloudJournal?.line.key.uuidString.lowercased())
            XCTAssertEqual(cloud.snapshots.last?.first?["journal"] as? String, key)
            let source = try XCTUnwrap(cloud.sources.last)
            let version = try XCTUnwrap(cloud.revisions.last)
            let presence = try CloudPresence(server: Self.server)
            XCTAssertTrue(presence.pending)
            presence.supported = true
            center.presence[Self.server] = presence
            let missing = ProcessSnapshot(entries: [])
            harness.waitUntil("an unreadable process table keeps the identity alone") {
                shell.syncCloudJournals(snapshot: missing)
                return cloud.snapshots.last?.first?["thread"] == nil
            }
            XCTAssertEqual(cloud.sources.last, source)
            XCTAssertGreaterThan(try XCTUnwrap(cloud.revisions.last), version)
            XCTAssertEqual(cloud.snapshots.last?.first?["id"] as? String, task.id)
            XCTAssertNil(cloud.snapshots.last?.first?["status"])
            let pid = try XCTUnwrap(task.columns.first?.pty?.shellPID)
            let replacement = ProcessSnapshot(entries: [
                .init(pid: pid, parentPID: 1, processGroupID: pid, terminalForegroundProcessGroupID: 901, name: "zsh", startedAt: 1, arguments: ["zsh"]),
                .init(pid: 901, parentPID: pid, processGroupID: 901, terminalForegroundProcessGroupID: 901,
                      name: "agy", startedAt: 2, arguments: ["agy", "private-argument"])
            ])
            harness.waitUntil("the replacement has no access to the old conversation") {
                shell.syncCloudJournals(snapshot: replacement)
                return cloud.snapshots.last?.first?["cli"] as? String == "agy"
            }
            XCTAssertNil(cloud.snapshots.last?.first?["thread"])
            XCTAssertEqual(cloud.snapshots.last?.first?["journal"] as? String, key)
            XCTAssertEqual(cloud.snapshots.last?.first?["id"] as? String, task.id)
            XCTAssertEqual(cloud.started.count, 1)
            for program in ["zsh", "unrecognized"] {
                let direct = ProcessSnapshot(entries: [
                    .init(pid: pid, parentPID: 1, processGroupID: pid, terminalForegroundProcessGroupID: pid,
                          name: program, startedAt: 1, arguments: [program, "private-argument"])
                ])
                let status: String? = program == "zsh" ? "stopped" : nil
                harness.waitUntil("the program at the shell PID determines whether the agent stopped") {
                    shell.syncCloudJournals(snapshot: direct)
                    guard let row = cloud.snapshots.last?.first else { return false }
                    return row["cli"] == nil && row["status"] as? String == status
                }
                XCTAssertNil(cloud.snapshots.last?.first?["thread"])
                XCTAssertEqual(cloud.snapshots.last?.first?["id"] as? String, task.id)
            }
            task.isClosing = true
            defer { task.isClosing = false }
            harness.waitUntil("a close is acknowledged even with no process table") {
                shell.syncCloudJournals(snapshot: missing)
                return cloud.snapshots.last?.isEmpty == true && !presence.pending
            }
            XCTAssertFalse(try CloudPresence(server: Self.server).pending)
        }
    }

    func testPresenceKeepsTheConfirmedQuestionOfASuspendedAgent() throws {
        try withClaudeTask { harness, task, cloud, _ in
            task.isResident = true
            cloud.version = 7
            cloud.supportsPresence = true
            try allowProfiles(task)
            let wait = try question(in: task, harness, cloud)
            let column = try XCTUnwrap(task.columns.first)
            let claude = try XCTUnwrap(column.lastForegroundAgent)
            let pid = try XCTUnwrap(column.pty?.shellPID)
            let away = ProcessSnapshot(entries: terminal(pid, claude: claude, front: pid))
            task.title = "Suspended"
            harness.waitUntil("the suspended agent is still linked to its own question") {
                harness.shell.syncCloudJournals(snapshot: away)
                return cloud.snapshots.last?.first?["title"] as? String == task.title
            }
            XCTAssertEqual(cloud.snapshots.last?.first?["thread"] as? Bool, true)
            XCTAssertNil(cloud.snapshots.last?.first?["status"])
            XCTAssertEqual(task.cloudJournal?.line.runner?.waits, [wait])
            let owner = task.cloudJournal?.questionOwner
            let key = try XCTUnwrap(task.cloudJournal?.line.key.uuidString.lowercased())
            try allowProfiles(task, false)
            harness.waitUntil("revocation leaves the original task alone") {
                harness.shell.syncCloudJournals(snapshot: away)
                return cloud.snapshots.last?.isEmpty == true && cloud.journalOnly == [key]
            }
            XCTAssertEqual(task.cloudJournal?.questionOwner, owner)
            XCTAssertEqual(task.cloudJournal?.line.runner?.waits, [wait])
            XCTAssertEqual(cloud.started.count, 1)
        }
    }
}

@MainActor
private extension XCTestCase {
    func set(_ control: NSSwitch, _ on: Bool) {
        XCTAssertTrue(control.isEnabled)
        control.state = on ? .on : .off
        control.sendAction(control.action, to: control.target)
    }

    func withSharedLead(
        _ agent: CodingAgent = .claude, command: String? = nil, thread: String = UUID().uuidString.lowercased(),
        beforeSharing: (UIFlowHarness, PtySession) throws -> Void = { _, _ in },
        _ body: (UIFlowHarness, WorkspaceState, ColumnState, JournalCloud, AgentStandIn) throws -> Void
    ) throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead().workspace
            let column = try XCTUnwrap(lead.leadTerminal)
            let worker = AgentStandIn()
            defer {
                worker.remove()
                AgentHookCenter.shared.resolver = nil
                AgentHookCenter.shared.onTurnSaid = nil
                AgentHookCenter.shared.journalsFinalMessages = false
            }
            let command = command ?? worker.command(named: agent.rawValue, launchPrompt: agent == .codex ? "Review" : nil)
            column.launch("exec /bin/zsh -fic " + "(\(command)); source /dev/stdin".shellQuoted, agent: agent)
            harness.waitUntil("Lead prompt") { column.pty?.foregroundProcess(snapshot: harness.shownReading())?.name == agent.rawValue }
            let pty = try XCTUnwrap(column.pty)
            (shell.missionWaits.enterPatience, pty.promptPatience) = (0.02, 60)
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            AgentHookCenter.shared.onTurnSaid = { [weak shell] resolution, words, conversation in
                shell?.cloudJournalSaid(words, of: conversation, by: resolution.column, in: resolution.workspace)
            }
            column.onAgentAttention = { _ in }
            if agent == .codex {
                let pty = try XCTUnwrap(column.pty)
                let front = try XCTUnwrap(pty.foregroundProcess(snapshot: harness.shownReading()))
                let event = try XCTUnwrap(AgentHookEvent(kind: .codex, payload: [
                    "type": "agent-turn-complete", "thread-id": thread,
                    "input-messages": ["Review"], "last-assistant-message": "Done"
                ], env: ["NIRUX_AGENT_UUID": try XCTUnwrap(column.agentUUID)], now: Date().timeIntervalSince1970, emitterProcess: front.instance))
                shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event))])
                pty.onProgramStatus?(.init(state: .done, kind: nil, message: nil, agent: .codex))
                shell.sideEffects.queueLeadMessage = { _, _, done in
                    XCTFail("Unexpected queue submission")
                    done(.refused("Test"))
                }
            } else {
                try hook(.sessionStart, of: column, in: shell)
            }
            try beforeSharing(harness, XCTUnwrap(column.pty))
            let cloud = JournalCloud()
            cloud.version = 7
            cloud.supportsPresence = true
            cloud.direct = true
            cloud.leads = true
            XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.cloudServer = Self.server.absoluteString })
            shell.sideEffects.cloudToken = { _ in .init(clientID: "test", clientSecret: "test") }
            shell.sideEffects.cloudTransport = { request in try await MainActor.run { try cloud.answer(request) } }
            shell.cloudJournalCenter.retryDelay = 0
            let intended = try XCTUnwrap(shell.leadDestination(lead, snapshot: harness.shownReading()))
            XCTAssertEqual(intended.worker, lead.leadAgentUUID)
            XCTAssertFalse(NiruxShellView.isTask(lead))
            XCTAssertEqual(shell.showsInCloud(lead), false)
            var finished = false
            Task {
                let reason = await shell.shareLead(in: lead.profileID, server: Self.server) { phones, _, _ in
                    XCTAssertEqual(phones.count, 2)
                    XCTAssertNotEqual(phones.first?.leadLabel, phones.last?.leadLabel)
                    return phones.last
                }
                XCTAssertNil(reason)
                finished = true
            }
            harness.waitUntil("explicit approval") { finished }
            _ = try XCTUnwrap(lead.cloudJournal)
            sync(harness, until: "the first Lead offer") { cloud.offered != nil }
            XCTAssertThrowsError(try shell.cloudWorker(lead).get())
            XCTAssertNil(shell.persistedState().workspaces.first { $0.id == lead.id }?.cloudJournal)
            XCTAssertEqual(cloud.chosen, "dev_fiction00002")
            XCTAssertTrue(cloud.started.isEmpty)
            XCTAssertTrue(cloud.snapshots.isEmpty)
            try body(harness, lead, column, cloud, worker)
        }
    }
}

@MainActor
final class CloudJournalLeadFlowTests: XCTestCase {
    func testLeadWaitsForIdleAndRechecksTheClaimBeforeSubmission() throws {
        try withSharedLead { harness, lead, column, cloud, worker in
            let shell = harness.shell
            try hook(.userPromptSubmit, of: column, in: shell)
            let polls = cloud.polls
            cloud.directText = "Check my notebook"
            sync(harness, until: "working with a fresh offer") { cloud.polls > polls }
            XCTAssertEqual(cloud.takes, 0)
            XCTAssertNotNil(cloud.offered)
            try hook(.stop, of: column, in: shell, saying: "Ready.")
            try takes("Check my notebook", worker, in: lead, harness)
            sync(harness, seeing: cloud, until: "the Lead gets one message") { cloud.outcomes == ["delivered"] }
            XCTAssertEqual(cloud.takes, 1)
            XCTAssertTrue(worker.input.contains("Check my notebook"))
            XCTAssertEqual(cloud.checks, 2)
            let saved = LeadConversations()
            saved.restore([:])
            let journal = try XCTUnwrap(lead.cloudJournal)
            let share = try XCTUnwrap(shell.leadShare(lead, journal: journal))
            let intent = try XCTUnwrap(saved.withdrawals[share.scope.access.generation])
            let attempt = try XCTUnwrap(intent.directAttempts?.first)
            XCTAssertFalse(try share.recordAttempt(attempt))
            XCTAssertFalse(cloud.entries.contains { ["agent.session", "steps", "wait.opened"].contains($0.type) })
            XCTAssertNil(shell.cloudAnswerWait(lead, snapshot: harness.shownReading()))
        }
    }

    /// A slow check of its access takes nothing from the time its Enter has.
    func testASlowAccessCheckHoldsNoEnter() throws {
        try withSharedLead { harness, _, column, cloud, worker in
            let shell = harness.shell
            try hook(.userPromptSubmit, of: column, in: shell)
            try hook(.stop, of: column, in: shell, saying: "Ready.")
            let pty = try XCTUnwrap(column.pty)
            shell.missionWaits.enterPatience = 0
            cloud.onTake = { pty.promptPatience = 0.2 }
            defer { cloud.onTake = nil }
            let transport = shell.sideEffects.cloudTransport
            shell.sideEffects.cloudTransport = { request in
                let answer = try await transport(request)
                if await cloud.checks == 2 { try await Task.sleep(for: .seconds(0.4)) }
                return answer
            }
            cloud.directText = "Check my notebook"
            sync(harness, seeing: cloud, until: "its Enter") { worker.input.hasSuffix("Check my notebook\u{1B}[201~\n") }
        }
    }

    /// Its access is checked again between the paste and its Enter.
    func testLeadTakesAMessageIntoItsTurnAndSharesItsReply() throws {
        let folder = try temporaryFolder("nirux-mid-turn")
        let claude = WorkingClaude(printer: AgentPrinter(folder: folder))
        try withSharedLead(command: claude.command()) { harness, _, column, cloud, _ in
            setenv("CLAUDE_CONFIG_DIR", folder.path, 1)
            defer { unsetenv("CLAUDE_CONFIG_DIR") }
            let shell = harness.shell
            let pty = try XCTUnwrap(column.pty)
            let front = try XCTUnwrap(pty.foregroundProcess(snapshot: harness.shownReading()))
            try claude.record(WorkingClaude.busy(), of: front.instance)
            try hook(.userPromptSubmit, of: column, in: shell, transcript: claude.transcript.path, promptID: "turn")
            for (words, expires) in [("Check my notebook", true), ("And the second page", false)] {
                harness.waitUntil("its empty prompt") { pty.saysItWorks(front) && pty.promptShows(nil, of: front) }
                cloud.expiresOnceChecked = expires
                try claude.printer.answer(paste: WorkingClaude.screen(words), enter: WorkingClaude.screen())
                let outcomes = cloud.outcomes
                cloud.directText = words
                if !expires {
                    sync(harness, until: "its Enter") { claude.printer.received.hasSuffix("\(words)\u{1B}[201~\n") }
                    try hook(.userPromptSubmit, of: column, in: shell, transcript: claude.transcript.path, promptID: "turn")
                }
                sync(harness, seeing: cloud, until: "typed in its turn") { cloud.outcomes == outcomes + [expires ? "uncertain" : "delivered"] }
                if expires {
                    XCTAssertFalse(claude.printer.received.contains("\n"))
                    (cloud.directText, cloud.expireClaim) = (nil, false)
                    pty.sendRaw("\r")
                    try claude.reads(enteredAt: pty.lastInputAt)
                }
            }
            XCTAssertEqual(cloud.takes, 2)

            let enteredAt = pty.lastInputAt
            try claude.reads(enteredAt: enteredAt)
            try claude.reads(enteredAt: enteredAt, from: "task-notification")
            try hook(.stop, of: column, in: shell, saying: "Checked.", transcript: claude.transcript.path)
            sync(harness, until: "its reply on the phone") { cloud.entries.contains { $0.fields["text"] as? String == "Checked." } }
        }
    }

    /// Its access is checked again once a wait is over, before the paste.
    func testLeadWithdrawnWhileAMessageWaitsGetsNothing() throws {
        let folder = try temporaryFolder("nirux-mid-turn")
        let claude = WorkingClaude(printer: AgentPrinter(folder: folder))
        try withSharedLead(command: claude.command()) { harness, _, column, cloud, _ in
            setenv("CLAUDE_CONFIG_DIR", folder.path, 1)
            defer { unsetenv("CLAUDE_CONFIG_DIR") }
            let shell = harness.shell
            let pty = try XCTUnwrap(column.pty)
            let front = try XCTUnwrap(pty.foregroundProcess(snapshot: harness.shownReading()))
            try hook(.userPromptSubmit, of: column, in: shell, transcript: claude.transcript.path, promptID: "turn")
            try hook(.stop, of: column, in: shell, saying: "Ready.")
            try claude.record(WorkingClaude.idling(), of: front.instance)
            try claude.printer.say(WorkingClaude.done + WorkingClaude.screen())
            pty.promptPatience = 60
            var (isHeld, looks) = (false, 0)
            shell.sideEffects.sharesTerminalInput = { _, _ in
                if isHeld { looks += 1 }
                return isHeld
            }
            cloud.onTake = { isHeld = true }
            defer { cloud.onTake = nil }
            cloud.directText = "Check my notebook"
            sync(harness, seeing: cloud, until: "the grant") { cloud.takes == 1 }
            // No heartbeat runs from here: only the wait looks.
            let before = looks
            harness.waitUntil("a look that finds it held") { looks > before }
            XCTAssertEqual(cloud.checks, 1)
            cloud.expireClaim = true
            isHeld = false
            sync(harness, seeing: cloud, until: "its access checked again") { cloud.checks == 2 }
            let polls = cloud.polls
            sync(harness, until: "the next offer") { cloud.polls > polls }
            pty.sendRaw("d")
            harness.waitUntil("all it was sent") { claude.printer.received.hasSuffix("d") }
            XCTAssertEqual(cloud.takes, 1)
            XCTAssertFalse(claude.printer.received.contains("Check my notebook"))
        }
    }

    func testLeadKeepsTheAnswerToAPromptQueuedBeforeSharing() throws {
        let claude = WorkingClaude(printer: AgentPrinter(folder: try temporaryFolder("nirux-mid-turn")))
        var queuedAt: TimeInterval = 0
        let queues: (UIFlowHarness, PtySession) throws -> Void = { harness, pty in
            let column = try XCTUnwrap(harness.shell.workspaces.compactMap(\.leadTerminal).first { $0.pty === pty })
            try self.hook(.userPromptSubmit, of: column, in: harness.shell, transcript: claude.transcript.path, promptID: "first")
            pty.sendRaw("Between us\r")
            queuedAt = pty.lastInputAt
            try self.hook(.userPromptSubmit, of: column, in: harness.shell, transcript: claude.transcript.path, promptID: "first")
        }
        try withSharedLead(command: claude.command(), beforeSharing: queues) { harness, _, column, cloud, _ in
            let pty = try XCTUnwrap(column.pty)
            @MainActor func stops(saying words: String) throws {
                try hook(.stop, of: column, in: harness.shell, saying: words, transcript: claude.transcript.path)
            }
            try stops(saying: "Reviewed.")
            try claude.opensTurn("queued", enteredAt: queuedAt, queued: true)
            try stops(saying: "Private.")
            pty.sendRaw("Go on\r")
            try hook(.userPromptSubmit, of: column, in: harness.shell, transcript: claude.transcript.path, promptID: "next")
            try claude.opensTurn("next", enteredAt: pty.lastInputAt, queued: false)
            try stops(saying: "Going on.")
            sync(harness, until: "the last reply on the phone") { cloud.entries.contains { $0.fields["text"] as? String == "Going on." } }
            XCTAssertFalse(cloud.entries.contains { $0.fields["text"] as? String == "Private." })
        }
    }

    func testLeadExpiredClaimBlocksDeliveryWithoutRevokingTheThread() throws {
        try withSharedLead { harness, lead, column, cloud, worker in
            let shell = harness.shell
            let journal = try XCTUnwrap(lead.cloudJournal)
            try hook(.userPromptSubmit, of: column, in: shell)
            try hook(.stop, of: column, in: shell, saying: "Ready.")
            let polls = cloud.polls
            cloud.expireClaim = true
            cloud.directText = "Expired"
            sync(harness, until: "the original Lead renews its offer") { cloud.checks == 1 && cloud.polls >= polls + 2 }
            XCTAssertEqual(cloud.takes, 1)
            XCTAssertEqual(cloud.deletes, 0)
            XCTAssertNotNil(shell.leadShare(lead, journal: journal))
            XCTAssertFalse(worker.typed.contains("Expired"))
        }
    }

    func testLeadRemovalDuringTakeBlocksDeliveryAndSurvivesOffline() throws {
        try withSharedLead { harness, lead, column, cloud, worker in
            let shell = harness.shell
            try hook(.userPromptSubmit, of: column, in: shell)
            try hook(.stop, of: column, in: shell, saying: "Ready.")
            let old = try XCTUnwrap(lead.cloudJournal)
            let space = lead.profileID
            cloud.onTake = { [weak cloud, weak shell] in
                cloud?.isDown = true
                shell?.stopSharingLead(in: space)
            }
            cloud.directText = "Never pasted"
            sync(harness, until: "revoked while offline") { cloud.missed > 0 }
            XCTAssertNil(lead.cloudJournal)
            XCTAssertNil(shell.cloudJournalCenter.mail[old.line.key])
            XCTAssertEqual(cloud.deletes, 0)
            XCTAssertTrue(cloud.outcomes.isEmpty)
            XCTAssertFalse(worker.typed.contains("Never pasted"))
            XCTAssertEqual(cloud.takes, 1)
            let restored = LeadConversations()
            restored.restore([:])
            XCTAssertEqual(restored.withdrawals.count, 1)
            XCTAssertTrue(restored.active.isEmpty)
            XCTAssertNil(shell.leadShare(lead, journal: old))
            var blocked = false
            Task {
                let reason = await shell.shareLead(in: space, server: Self.server) { _, _, _ in
                    XCTFail("An offline withdrawal still owns this space")
                    return nil
                }
                blocked = reason != nil
            }
            harness.waitUntil("new activation blocked") { blocked }
            XCTAssertNil(lead.cloudJournal)
            cloud.isDown = false
            sync(harness, until: "withdrawal acknowledged") { shell.cloudJournalCenter.leads.withdrawals.isEmpty }
            XCTAssertEqual(cloud.deletes, 1)
            XCTAssertEqual(cloud.takes, 1)
            XCTAssertTrue(cloud.outcomes.isEmpty)
            XCTAssertFalse(worker.typed.contains("Never pasted"))
        }
    }

    func testLeadOnlyAnswersAnOpenQuestionOnce() throws {
        try withSharedLead { harness, lead, column, cloud, worker in
            let shell = harness.shell
            try hook(.userPromptSubmit, of: column, in: shell)
            try hook(.stop, of: column, in: shell, saying: "Internal update?")
            column.pty?.typePromptFromUser("Report\r")
            try hook(.userPromptSubmit, of: column, in: shell)
            try hook(.stop, of: column, in: shell, saying: "Should I send the report?")
            sync(harness, until: "the Lead asks") { cloud.entries.contains { $0.type == "wait.opened" } }
            let wait = try XCTUnwrap(cloud.entries.first { $0.type == "wait.opened" }?.fields["wait"] as? String)
            XCTAssertFalse(cloud.entries.contains { $0.fields["text"] as? String == "Internal update?" })
            let seq = cloud.answer("Keep it here", to: wait)
            cloud.onCheckAnswer = {
                let restored = LeadConversations()
                restored.restore([:])
                XCTAssertEqual(restored.withdrawals.values.first?.lastAnswer, seq)
            }
            try takes("Keep it here", worker, in: lead, harness)
            try hook(.stop, of: column, in: shell, saying: "Which folder?") // before Nirux looks again
            sync(harness, until: "the answer closes its own question") { cloud.entries.contains { $0.fields["by"] as? Int == seq } }
            sync(harness, until: "the next one opens") { cloud.entries.count { $0.type == "wait.opened" } == 2 }
            XCTAssertEqual(cloud.checkedAnswers, [seq, seq])
            XCTAssertEqual(worker.input.components(separatedBy: "Keep it here").count, 2)
            let restored = LeadConversations()
            restored.restore([:])
            XCTAssertEqual(restored.withdrawals.values.first?.lastAnswer, seq)
            XCTAssertNil(shell.cloudAnswerWait(lead, snapshot: harness.shownReading()))
        }
    }

    func testLeadQuestionWithdrawnWhileCheckingTheAnswer() throws {
        try withSharedLead { harness, lead, column, cloud, worker in
            let shell = harness.shell
            column.pty?.typePromptFromUser("Report\r")
            try hook(.userPromptSubmit, of: column, in: shell)
            try hook(.stop, of: column, in: shell, saying: "Send the report?")
            sync(harness, until: "the question opens") { cloud.entries.contains { $0.type == "wait.opened" } }
            let id = try XCTUnwrap(cloud.entries.first { $0.type == "wait.opened" }?.fields["wait"] as? String)
            let seq = cloud.answer("Withdrawn answer", to: id)
            cloud.onCheckAnswer = { [weak shell, weak column] in
                guard let shell, let column else { return }
                try self.hook(.userPromptSubmit, of: column, in: shell)
            }
            sync(harness, until: "question withdrawn") { cloud.entries.contains { $0.type == "wait.closed" } }
            XCTAssertEqual(cloud.checkedAnswers, [seq])
            XCTAssertFalse(cloud.entries.contains { $0.fields["by"] as? Int == seq })
            XCTAssertFalse(worker.typed.contains("Withdrawn answer"))
            XCTAssertNil(lead.cloudJournal?.line.runner?.toGive.first)
        }
    }

    func testLeadSameProcessReturnsButAnExitPausesTheShare() throws {
        try withSharedLead { harness, lead, column, cloud, _ in
            let shell = harness.shell
            let old = try XCTUnwrap(lead.cloudJournal)
            let share = try XCTUnwrap(shell.leadShare(lead, journal: old))
            let pty = try XCTUnwrap(column.pty)
            let pid = try XCTUnwrap(pty.shellPID)
            let claude = try XCTUnwrap(pty.foregroundProcess(snapshot: harness.shownReading()))
            let away = terminal(pid, claude: claude, front: pid)
            shell.readsProcesses = { ProcessSnapshot(entries: away) }
            shell.syncCloudJournals(snapshot: ProcessSnapshot(entries: away))
            XCTAssertNil(shell.leadShare(lead, journal: old))
            XCTAssertEqual(lead.cloudJournal?.leadGeneration, old.leadGeneration)
            shell.readsProcesses = { ProcessSnapshot() }
            XCTAssertTrue(shell.leadShare(lead, journal: old) === share)
            XCTAssertTrue(shell.workspaceStore.renameProfile(id: lead.profileID, to: "Client"))
            shell.syncCloudJournals(snapshot: harness.shownReading())
            XCTAssertTrue(shell.leadShare(lead, journal: old) === share)
            XCTAssertEqual(kill(claude.instance.pid, SIGTERM), 0)
            harness.waitUntil("stand-in exited") { !ProcessSnapshot().contains(claude.instance) }
            sync(harness, until: "stopped Lead paused") { lead.cloudJournal == nil }
            XCTAssertNil(shell.leadShare(lead, journal: old))
            XCTAssertTrue(shell.cloudJournalCenter.retiring.isEmpty)
            XCTAssertNotNil(shell.leadSharePause(in: lead.profileID))
            XCTAssertEqual(cloud.deletes, 0)
        }
    }

    /// `session`'s Claude, started in place of the Lead's, which is stopped first; a turn later, it waits at its prompt.
    private func restartLeadClaude(_ harness: UIFlowHarness, _ column: ColumnState, session: String) throws -> AgentStandIn {
        let standIn = AgentStandIn()
        addTeardownBlock { standIn.remove() }
        let last = column.pty?.foregroundProcess(snapshot: harness.shownReading())?.instance
        column.restartTerminal(running: standIn.command()) { _ in true }
        try greetLeadClaude(harness, column, session: session, after: last)
        return standIn
    }

    private func greetLeadClaude(_ harness: UIFlowHarness, _ column: ColumnState, session: String, after last: ProcessInstance?) throws {
        harness.waitUntil("the Lead's next Claude") {
            let front = column.pty?.foregroundProcess(snapshot: harness.shownReading())
            return front?.name == "claude" && front?.instance != last
        }
        try hook(.sessionStart, of: column, in: harness.shell, session: session)
        try hook(.userPromptSubmit, of: column, in: harness.shell, session: session)
        try hook(.stop, of: column, in: harness.shell, saying: "Back.", session: session)
    }

    /// Quits and opens Nirux again, what it saved all it knows: the Lead's Claude resumes.
    private func reopenNirux(_ harness: UIFlowHarness, space: String) throws -> (column: ColumnState, claude: AgentStandIn) {
        let shell = harness.shell
        let center = shell.cloudJournalCenter
        let standIn = AgentStandIn()
        addTeardownBlock { standIn.remove() }
        var resumed: String?
        shell.sideEffects.startRestoredAgent = { column, _, launch in
            resumed = launch.sessionID
            column.launch(standIn.command(), agent: launch.agent)
        }
        shell.pauseLeadShares()
        XCTAssertTrue(shell.saveState())
        (center.leads.consents, center.leads.withdrawals, center.mail, center.server) = ([:], [:], [:], nil)
        center.recheck(Self.server)
        shell.restoreState()
        let column = try XCTUnwrap(shell.leadWorkspace(inSpace: space)?.leadTerminal)
        try greetLeadClaude(harness, column, session: XCTUnwrap(resumed), after: nil)
        return (column, standIn)
    }

    func testLeadStaysSharedOnceNiruxReopens() throws {
        try withSharedLead { harness, lead, column, cloud, worker in
            let shell = harness.shell
            let space = lead.profileID
            let generation = cloud.generation
            let target = try XCTUnwrap(lead.cloudJournal?.conversation?.target)
            column.pty?.typePromptFromUser("Report\r")
            try hook(.userPromptSubmit, of: column, in: shell)
            try hook(.stop, of: column, in: shell, saying: "On it.")
            let old = try XCTUnwrap(lead.cloudJournal)
            cloud.onFinish = { _ in throw URLError(.networkConnectionLost) }
            cloud.send("Pack the tent", to: target)
            try takes("Pack the tent", worker, in: lead, harness)
            sync(harness, until: "a message the server doesn't know delivered") {
                shell.cloudJournalCenter.mail[old.line.key]?.receipt?.state == .delivered
            }
            cloud.isDown = true
            cloud.onFinish = nil
            try hook(.stop, of: column, in: shell, saying: "Reported.")

            let back = try reopenNirux(harness, space: space)
            XCTAssertNil(shell.leadShare(lead, journal: old))
            let shares = shell.cloudJournalCenter.leads
            cloud.isDown = false
            sync(harness, until: "what the server supports") { shares.capabilities[Self.server] != nil }
            cloud.isDown = true
            sync(harness, until: "the pairing not checked") { shares.setbacks[space] != nil }
            XCTAssertEqual(shell.leadSharePause(in: space), shares.setbacks[space]?.problem)
            cloud.isDown = false
            sync(harness, seeing: cloud, until: "the last run's receipt") { cloud.outcomes == ["delivered"] }
            cloud.send("Check my notebook", to: target)
            try takes("Check my notebook", back.claude, in: XCTUnwrap(shell.leadWorkspace(inSpace: space)), harness)
            sync(harness, seeing: cloud, until: "the message for this conversation") { cloud.outcomes == ["delivered", "delivered"] }

            XCTAssertEqual(cloud.generation, generation)
            XCTAssertEqual(cloud.offered, target.uuidString)
            XCTAssertEqual(cloud.requests.filter { $0 == "POST /leads" }.count, 1)
            XCTAssertEqual(cloud.deletes, 0)
            XCTAssertTrue(harness.alerts.isEmpty)
            XCTAssertNil(shell.leadSharePause(in: space))
            XCTAssertEqual(back.claude.input.components(separatedBy: "Check my notebook").count, 2)
            XCTAssertFalse(back.claude.typed.contains("Pack the tent"))
            XCTAssertFalse(worker.typed.contains("Check my notebook"))
            XCTAssertEqual(cloud.entries.filter { $0.type == "message" }.compactMap { $0.fields["text"] as? String }, ["On it.", "Reported."])
        }
    }

    func testLeadsNewConversationKeepsTheThreadButNotItsOldMessages() throws {
        try withSharedLead { harness, lead, column, cloud, worker in
            let generation = cloud.generation
            let target = try XCTUnwrap(lead.cloudJournal?.conversation?.target)
            try hook(.userPromptSubmit, of: column, in: harness.shell)
            cloud.send("For the last conversation", to: target)
            let second = try restartLeadClaude(harness, column, session: UUID().uuidString.lowercased())
            sync(harness, seeing: cloud, until: "the old message declined") { cloud.outcomes == ["refused"] }
            let sinceChecked = try XCTUnwrap(cloud.requests.lastIndex(of: "GET /devices"))
            let asked = cloud.requests[sinceChecked...].first { $0.hasSuffix("/journal") || $0.hasSuffix("/direct/mac") }
            XCTAssertEqual(asked?.hasSuffix("/journal"), true, "the thread is read before its messages")
            @MainActor func notices() -> Int { cloud.entries.count { $0.fields["text"] as? String == LeadConversations.Share.movedNotice } }
            XCTAssertEqual(notices(), 1)

            let third = try restartLeadClaude(harness, column, session: UUID().uuidString.lowercased())
            let polls = cloud.polls
            sync(harness, until: "the third conversation offered") { cloud.polls > polls && lead.cloudJournal != nil }
            XCTAssertEqual(notices(), 1, "nothing was said since")
            cloud.send("For this one", to: target)
            try takes("For this one", third, in: lead, harness)
            sync(harness, seeing: cloud, until: "the new message delivered") { cloud.outcomes == ["refused", "delivered"] }
            XCTAssertTrue(third.input.contains("For this one"))
            for input in [worker.typed, second.typed, third.typed] { XCTAssertFalse(input.contains("For the last conversation")) }
            XCTAssertEqual(cloud.generation, generation)
            XCTAssertEqual(cloud.deletes, 0)
        }
    }

    func testLeadQuestionFromBeforeAPauseClosesWithoutItsAnswer() throws {
        try withSharedLead { harness, lead, column, cloud, worker in
            let shell = harness.shell
            column.pty?.typePromptFromUser("Report\r")
            try hook(.userPromptSubmit, of: column, in: shell)
            try hook(.stop, of: column, in: shell, saying: "Send the report?")
            sync(harness, until: "the question opens") { cloud.entries.contains { $0.type == "wait.opened" } }
            let wait = try XCTUnwrap(cloud.entries.first { $0.type == "wait.opened" }?.fields["wait"] as? String)
            shell.pauseLeadShare(in: lead.profileID)
            cloud.answer("Send it", to: wait)
            sync(harness, until: "the question closed") { cloud.entries.contains { $0.type == "wait.closed" } }
            XCTAssertFalse(cloud.entries.contains { $0.fields["by"] != nil })
            cloud.send("Go on", to: try XCTUnwrap(lead.cloudJournal?.conversation?.target))
            try takes("Go on", worker, in: lead, harness)
            sync(harness, seeing: cloud, until: "a free message") { cloud.outcomes == ["delivered"] }
            XCTAssertTrue(cloud.checkedAnswers.isEmpty)
            XCTAssertTrue(worker.input.contains("Go on"))
            XCTAssertFalse(worker.typed.contains("Send it"))
        }
    }

    private func assertLeadSharingEnds(
        _ reason: String, line: UInt = #line, _ end: (UIFlowHarness, WorkspaceState, ColumnState, JournalCloud) throws -> Void
    ) throws {
        try withSharedLead { harness, lead, column, cloud, _ in
            let shell = harness.shell
            let shares = shell.cloudJournalCenter.leads
            XCTAssertNotNil(Persistence.load()?.settings?.leadShares?[lead.profileID], line: line)
            let kept = shares.consents
            shell.pauseLeadShare(in: lead.profileID)
            try end(harness, lead, column, cloud)
            sync(harness, until: "ended: \(reason)") { cloud.deletes == 1 && shares.withdrawals.isEmpty }
            XCTAssertTrue(shares.consents.isEmpty, reason, line: line)
            XCTAssertNil(Persistence.load()?.settings?.leadShares, reason, line: line)
            XCTAssertEqual(cloud.requests.filter { $0 == "POST /leads" }.count, 1, reason, line: line)
            // An older save, read back, gives no removed thread its yes back.
            let restored = LeadConversations()
            restored.restore(kept)
            XCTAssertTrue(restored.consents.isEmpty, reason, line: line)
        }
    }

    func testAPausedLeadShareEndsWithTheUsersSwitchItsPairingItsServerOrItsLead() throws {
        try assertLeadSharingEnds("turned off") { harness, lead, _, _ in
            harness.shell.showSpaceSettings(profileID: lead.profileID, tab: .defaults)
            let pane = try XCTUnwrap(harness.shell.spaceSettings).defaults
            XCTAssertEqual(pane.conversationSwitch.state, .on)
            XCTAssertTrue(pane.conversationScope.stringValue.contains("Paused."))
            let center = harness.shell.cloudJournalCenter
            center.turnedDown[Self.server] = (try XCTUnwrap(center.tokens[Self.server]?.answer.get()), .distantFuture)
            XCTAssertEqual(harness.shell.leadSharePause(in: lead.profileID)?.contains("turned the token down"), true)
            center.turnedDown[Self.server] = nil
            set(pane.conversationSwitch, false)
        }
        for state in ["revoked", "removed"] {
            try assertLeadSharingEnds(state) { _, _, _, cloud in
                let phone = cloud.devices.removeLast()
                if state == "revoked" { cloud.devices.append(phone.merging(["state": state]) { $1 }) }
            }
        }
        try assertLeadSharingEnds("another server") { harness, _, _, _ in
            let app = NiruxApp()
            app.shell = harness.shell
            defer { app.shell = nil }
            XCTAssertTrue(app.writeCloudServer(URL(string: "https://other.example.com")))
        }
        try assertLeadSharingEnds("no Lead") { harness, lead, _, _ in
            harness.alertResponses = [.alertSecondButtonReturn]
            harness.shell.stopLead(spaceID: lead.profileID)
            harness.waitUntil("the Lead to close") { harness.shell.leadWorkspace(inSpace: lead.profileID) == nil }
        }
        try assertLeadSharingEnds("no team") { harness, lead, _, _ in
            harness.shell.changeSpaceDefaults(spaceID: lead.profileID) { $0.team = false }
        }
    }

    /// The pairing still holds: the same star, another thread, once the last one is gone from the server.
    func testLeadGetsAnotherThreadWhenTheServerClosesItOrItsAgentChanges() throws {
        for agent in [CodingAgent.claude, .codex] {
            try withSharedLead { harness, lead, column, cloud, _ in
                let shell = harness.shell
                let first = try XCTUnwrap(shell.cloudJournalCenter.leads.active[lead.profileID])
                let created = cloud.requests.count
                cloud.onCreate = { [unowned cloud] in cloud.leadTask = "task_fiction00002" }
                if agent == .claude {
                    cloud.closed = first.scope.task
                } else {
                    let codex = AgentStandIn()
                    addTeardownBlock { codex.remove() }
                    column.restartTerminal(running: codex.command(named: "codex", launchPrompt: "Review")) { _ in true }
                    harness.waitUntil("Codex") { column.pty?.foregroundProcess(snapshot: harness.shownReading())?.name == "codex" }
                    let front = try XCTUnwrap(column.pty?.foregroundProcess(snapshot: harness.shownReading()))
                    let event = try XCTUnwrap(AgentHookEvent(kind: .codex, payload: [
                        "type": "agent-turn-complete", "thread-id": UUID().uuidString.lowercased(),
                        "input-messages": ["Review"], "last-assistant-message": "Done"
                    ], env: ["NIRUX_AGENT_UUID": try XCTUnwrap(column.agentUUID)], now: Date().timeIntervalSince1970, emitterProcess: front.instance))
                    shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event))])
                }
                sync(harness, until: "another thread") {
                    shell.cloudJournalCenter.leads.active[lead.profileID].map { $0.scope.task != first.scope.task } == true
                }
                let second = try XCTUnwrap(shell.cloudJournalCenter.leads.active[lead.profileID])
                XCTAssertEqual(second.scope.access.identity, first.scope.access.identity)
                XCTAssertEqual(second.scope.access.deviceId, first.scope.access.deviceId)
                XCTAssertNotEqual(second.scope.access.target, first.scope.access.target)
                XCTAssertEqual(second.scope.agent, agent.rawValue)
                let changes = cloud.requests.dropFirst(created).filter { $0.contains("/leads") }
                XCTAssertEqual(changes, ["DELETE /leads/\(first.scope.access.generation.uuidString.lowercased())", "POST /leads"])
            }
        }
    }

    func testLeadRenewalUsesTheSameStarAndAnIndependentGrant() throws {
        try withSharedLead { harness, lead, _, cloud, _ in
            let shell = harness.shell
            let old = try XCTUnwrap(lead.cloudJournal)
            let first = try XCTUnwrap(shell.leadShare(lead, journal: old))
            shell.stopSharingLead(in: lead.profileID)
            sync(harness, until: "first grant retired") { shell.cloudJournalCenter.leads.withdrawals.isEmpty }
            cloud.leadTask = "task_fiction00002"
            var finished = false
            Task {
                let original = cloud.devices
                let selected = original[0]
                let revoked = selected.merging(["state": "revoked"]) { $1 }
                let renamed = selected.merging(["name": "Other phone"]) { $1 }
                let reapproved = selected.merging(["approvedAt": "2026-12-17"]) { $1 }
                for changed in [[original[1]], [revoked], [selected, selected], [selected, revoked], [renamed], [reapproved]] {
                    let refused = await shell.shareLead(in: lead.profileID, server: Self.server) { phones, _, _ in
                        cloud.devices = changed
                        return phones.first
                    }
                    cloud.devices = original
                    XCTAssertEqual(refused, "Pairing changed. Choose a paired iPhone again.")
                    XCTAssertNil(lead.cloudJournal)
                    XCTAssertEqual(cloud.requests.filter { $0 == "POST /leads" }.count, 1)
                }
                let reason = await shell.shareLead(in: lead.profileID, server: Self.server) { phones, _, _ in phones.first }
                XCTAssertNil(reason)
                finished = true
            }
            harness.waitUntil("another approved phone") { finished }
            let other = try XCTUnwrap(shell.cloudJournalCenter.leads.active[lead.profileID])
            XCTAssertEqual(other.scope.access.identity, first.scope.access.identity)
            XCTAssertNotEqual(other.scope.access.generation, first.scope.access.generation)
            XCTAssertNotEqual(other.scope.access.target, first.scope.access.target)
            XCTAssertNotEqual(other.scope.task, first.scope.task)
            XCTAssertNotEqual(other.scope.access.deviceId, first.scope.access.deviceId)
            XCTAssertEqual(other.scope.access.deviceId, "dev_fiction00001")
            XCTAssertEqual(cloud.requests.filter { $0 == "POST /leads" }.count, 2)
            XCTAssertNil(shell.leadShare(lead, journal: old))
        }
    }

    func testLeadCodexDeliversOnlyToTheBoundQueueAndSharesItsReply() throws {
        try withSharedLead(.codex) { harness, lead, column, cloud, worker in
            let shell = harness.shell
            let session = try XCTUnwrap(lead.cloudJournal?.conversation?.session)
            var submitted: [String] = []
            shell.sideEffects.queueLeadMessage = { request, authorize, done in
                XCTAssertEqual(request.thread, session)
                Task {
                    guard await authorize() else { return done(.refused("Unexpected withdrawal")) }
                    submitted.append(request.message)
                    done(.queued)
                }
            }
            var receipts: [[String: String]] = []
            cloud.onFinish = { [weak cloud] receipt in
                guard receipt["state"] == "delivered" else { return }
                receipts.append(receipt)
                if receipts.count == 1 {
                    cloud?.isDown = true
                    throw URLError(.networkConnectionLost)
                }
            }
            cloud.directText = "Check that"
            sync(harness, until: "the queue accepted the message but the receipt was lost") { cloud.missed > 0 }
            XCTAssertEqual(submitted, ["Check that"])
            cloud.isDown = false
            sync(harness, seeing: cloud, until: "the original receipt is acknowledged") { !cloud.outcomes.isEmpty }
            XCTAssertEqual(receipts.count, 2)
            XCTAssertEqual(receipts.first, receipts.last)
            XCTAssertEqual(cloud.takes, 1)
            XCTAssertEqual(submitted, ["Check that"])
            XCTAssertEqual(cloud.outcomes, ["delivered"])
            XCTAssertFalse(worker.typed.contains("Check that"))
            let front = try XCTUnwrap(column.pty?.foregroundProcess(snapshot: harness.shownReading()))
            let event = try XCTUnwrap(AgentHookEvent(kind: .codex, payload: [
                "type": "agent-turn-complete", "thread-id": session, "input-messages": ["Review"] + submitted, "last-assistant-message": "Checked."
            ], env: ["NIRUX_AGENT_UUID": try XCTUnwrap(column.agentUUID)], now: Date().timeIntervalSince1970, emitterProcess: front.instance))
            shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event))])
            sync(harness, until: "visible final reply") { cloud.entries.contains { $0.fields["text"] as? String == "Checked." } }
            XCTAssertEqual(cloud.checks, 2)
        }
    }

    func testLeadsJournalGoesOnWhileAMessageIsHandedOver() throws {
        try withSharedLead(.codex) { harness, _, column, cloud, _ in
            var handOver: (() -> Void)?
            harness.shell.sideEffects.queueLeadMessage = { _, _, done in handOver = { done(.queued) } }
            cloud.directText = "Check that"
            sync(harness, until: "its hand-over") { handOver != nil }
            column.pty?.onProgramStatus?(.init(state: .working, kind: nil, message: nil, agent: .codex))
            sync(harness, until: "at work on the phone") { cloud.entries.last { $0.type == "task.status" }?.fields["status"] as? String == "working" }
            XCTAssertEqual(cloud.outcomes, [])
            handOver?()
            sync(harness, seeing: cloud, until: "handed over") { cloud.outcomes == ["delivered"] }
        }
    }

    /// Sharing begins during a turn, and the phone's message comes during its last answer.
    func testLeadCodexTakesAMessageIntoItsTurnAndSharesItsReply() throws {
        let words = "CI failed on PR #12: why?"
        try withSharedLeadCodexAtWork { harness, column, cloud, printer, ends in
            let pty = try XCTUnwrap(column.pty)
            pty.codexPatience = 5
            cloud.directText = words
            sync(harness, seeing: cloud, until: "typed in its turn") { cloud.outcomes == ["delivered"] }
            harness.waitUntil("its Enter") { printer.received == "\u{1B}[200~\(words) \u{1B}[201~\n" }
            XCTAssertEqual(cloud.checks, 2)
            try ends("Typed before sharing", "Private.")
            heartbeat(harness, cloud)
            pty.sendRaw("\r")
            try ends("Queued before sharing", "Private.")
            try ends(words, "Checked.")
            try idles(harness, pty, cloud, printer)
            pty.sendRaw("\r")
            try ends(MissionPromptText.prefix + " Done.", "Noted.")
            pty.sendRaw("\r")
            try ends("Typed on the Mac", "Typed.")
            sync(harness, until: "the last reply on the phone") { cloud.entries.contains { $0.fields["text"] as? String == "Typed." } }
            let shared = cloud.entries.compactMap { $0.fields["text"] as? String }
            XCTAssertEqual(shared.filter { ["Private.", "Checked.", "Noted.", "Typed."].contains($0) }, ["Checked.", "Typed."])
        }
    }

    /// It tells no end of a turn stopped with Esc, and is idle before it tells another's.
    func testLeadCodexSharesOnlyWhatFollowsItsFirstIdle() throws {
        try withSharedLeadCodexAtWork { harness, column, cloud, printer, ends in
            let pty = try XCTUnwrap(column.pty)
            pty.sendRaw("\r")
            pty.sendRaw("\u{1B}")
            try idles(harness, pty, cloud, printer)
            try ends("Typed before sharing", "Private.")
            pty.sendRaw("Go on\r")
            try ends("Go on", "Going on.")
            sync(harness, until: "its reply on the phone") { cloud.entries.contains { $0.fields["text"] as? String == "Going on." } }
            XCTAssertFalse(cloud.entries.contains { $0.fields["text"] as? String == "Private." })
        }
    }

    /// Codex says it is idle, and the phone's line sees it.
    private func idles(_ harness: UIFlowHarness, _ pty: PtySession, _ cloud: JournalCloud, _ printer: AgentPrinter) throws {
        try printer.say(AgentPrinter.status("state=idle:app=codex"))
        harness.waitUntil("its turn over") { pty.foregroundProcess(snapshot: ProcessSnapshot()).map(pty.saysItsTurnRuns) == false }
        heartbeat(harness, cloud)
    }

    private func heartbeat(_ harness: UIFlowHarness, _ cloud: JournalCloud) {
        let polls = cloud.polls
        sync(harness, until: "a heartbeat") { cloud.polls > polls }
    }

    /// A shared Codex Lead that worked when sharing began; `ends` ends a turn on an input with a reply.
    private func withSharedLeadCodexAtWork(
        _ body: (UIFlowHarness, ColumnState, JournalCloud, AgentPrinter, _ ends: @MainActor (_ input: String, _ reply: String) throws -> Void) throws -> Void
    ) throws {
        let printer = AgentPrinter(folder: try temporaryFolder("nirux-mid-turn"))
        let rollout = RolloutFile(in: try rolloutFolder(), startedAt: "12-00-00")
        let command = try rollout.held() + "; " + printer.command(named: "codex", arguments: "Review")
        let works: (UIFlowHarness, PtySession) throws -> Void = { harness, pty in
            try printer.say(AgentPrinter.status("state=working:app=codex"))
            harness.waitUntil("its turn") {
                let reading = ProcessSnapshot()
                guard let front = pty.foregroundProcess(snapshot: reading) else { return false }
                return pty.worksAtPrompt(front, runningSince: Date().timeIntervalSince1970, snapshot: reading)
            }
        }
        try withSharedLead(.codex, command: command, thread: rollout.thread, beforeSharing: works) { harness, _, column, cloud, _ in
            try body(harness, column, cloud, printer) { input, reply in
                let front = try XCTUnwrap(column.pty?.foregroundProcess(snapshot: harness.shownReading()))
                let event = try XCTUnwrap(AgentHookEvent(kind: .codex, payload: [
                    "type": "agent-turn-complete", "thread-id": rollout.thread, "input-messages": ["Review", input], "last-assistant-message": reply
                ], env: ["NIRUX_AGENT_UUID": try XCTUnwrap(column.agentUUID)], now: Date().timeIntervalSince1970, emitterProcess: front.instance))
                harness.shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event))])
            }
        }
    }

    func testLeadCodexRevocationAtDequeuePreventsHandoff() throws {
        try withSharedLead(.codex) { harness, lead, _, cloud, worker in
            let shell = harness.shell
            let space = lead.profileID
            let session = try XCTUnwrap(lead.cloudJournal?.conversation?.session)
            var denied = false
            shell.sideEffects.queueLeadMessage = { [weak shell] request, authorize, done in
                XCTAssertEqual(request.thread, session)
                shell?.stopSharingLead(in: space)
                Task {
                    denied = await !authorize()
                    done(.refused("Withdrawn"))
                }
            }
            cloud.directText = "Queue me"
            sync(harness, until: "dequeue rechecks approval") { denied }
            XCTAssertEqual(cloud.takes, 1)
            XCTAssertFalse(worker.typed.contains("Queue me"))
            XCTAssertFalse(cloud.outcomes.contains("delivered"))
        }
    }

    /// The cut leaves the secret out of the message, not the message's right to go.
    func testLeadMessageThatHeldASecretStaysOnTheMac() throws {
        try withSharedLead { harness, _, column, cloud, _ in
            let filler = String(repeating: "Checked. ", count: 200)
            for words in [filler + "\nAPI_TOKEN=abcd1234efgh5678\n" + filler + "\nShall I keep it?", "Ready."] {
                column.pty?.typePromptFromUser("Report\r")
                try hook(.userPromptSubmit, of: column, in: harness.shell)
                try hook(.stop, of: column, in: harness.shell, saying: words)
            }
            sync(harness, until: "the next message") { cloud.entries.contains { $0.fields["text"] as? String == "Ready." } }
            XCTAssertEqual(cloud.entries.filter { $0.type == "message" }.count, 1)
        }
    }

    func testLeadPrivateMessagesAreWithheld() {
        for text in ["[Nirux] Restart", "[Nirux Mission] A question", "<USER_REQUEST>private", "<ADDITIONAL_METADATA>",
                     "NIRUX_LEAD=1", "/Users/test/work", "-----BEGIN PRIVATE KEY-----", "token=abc123456789xyz"] {
            XCTAssertNil(NiruxShellView.sharedLeadMessage(text))
        }
        XCTAssertEqual(NiruxShellView.sharedLeadMessage("Ready."), "Ready.")
    }

    func testLeadAloneSharesOnlyItsCardWithExplicitConsentAndRenewsWhileAway() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let center = shell.cloudJournalCenter
            let lead = try harness.makeLead()
            let workspace = lead.workspace
            workspace.title = "Private conversation and permission"
            workspace.character = .init(shape: .shield, light: .coral)
            let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: lead.space))
            let cloud = JournalCloud()
            cloud.version = 7
            cloud.direct = true
            let token = NiruxCloud.ServiceToken(clientID: "test", clientSecret: "test")
            shell.sideEffects.cloudToken = { _ in token }
            shell.sideEffects.cloudTransport = { request in try await MainActor.run { try cloud.answer(request) } }
            let app = NiruxApp()
            app.shell = shell
            defer { app.shell = nil }

            shell.showSpaceSettings(profileID: lead.space, tab: .defaults)
            let pane = try XCTUnwrap(shell.spaceSettings).defaults
            let toggle = pane.leadProfileSwitch
            XCTAssertFalse(toggle.isEnabled)
            XCTAssertTrue(app.writeCloudServer(Self.server))
            XCTAssertFalse(toggle.isEnabled)
            set(pane.cloudSwitch, true)
            XCTAssertEqual(toggle.state, .off)
            XCTAssertFalse(shell.workspaces.contains { shell.showsInCloud($0) == true })
            XCTAssertFalse(shell.needsCloudPresence)
            set(toggle, true)
            let id = try XCTUnwrap(store.load().defaults.cloudLeadProfileID)
            XCTAssertNil(store.load().defaults.cloudAgentProfiles)
            XCTAssertTrue(id.hasPrefix("lead-"))
            XCTAssertFalse(id.contains(workspace.id))
            XCTAssertTrue(shell.needsCloudPresence)
            XCTAssertFalse(NiruxShellView.isTask(workspace))
            XCTAssertEqual(shell.showsInCloud(workspace), false)
            shell.startStuckWatch()
            defer {
                shell.stopStuckWatch()
                shell.stopCloudJournalsAway()
            }
            shell.followCloudJournalsAway(soon: true)
            XCTAssertNotNil(center.awayTick)
            let empty = ProcessSnapshot(entries: [])
            harness.waitUntil("the older server has no profiles") {
                shell.syncCloudJournalsAway(snapshot: empty)
                return center.protocols[Self.server] == 7
            }
            XCTAssertTrue(cloud.snapshots.isEmpty)
            cloud.supportsPresence = true
            center.recheck(Self.server)
            harness.waitUntil("the Lead alone is visible without a process table") {
                shell.syncCloudJournalsAway(snapshot: empty)
                return cloud.snapshots.last?.count == 1
            }
            let row = try XCTUnwrap(cloud.snapshots.last?.first)
            XCTAssertEqual(Set(row.allKeys.compactMap { $0 as? String }), ["id", "title", "space"])
            XCTAssertEqual(row["id"] as? String, id)
            XCTAssertEqual(row["title"] as? String, "Lead")
            let space = try XCTUnwrap(row["space"] as? NSDictionary)
            XCTAssertEqual(Set(space.allKeys.compactMap { $0 as? String }), ["id", "name", "order"])
            XCTAssertEqual(space["id"] as? String, lead.space)
            XCTAssertEqual(space["name"] as? String, "Tools")
            let presence = try XCTUnwrap(center.presence[Self.server])
            XCTAssertTrue(presence.journals.isEmpty)
            XCTAssertTrue(cloud.journalOnly.isEmpty)
            let client = NiruxCloudClient(server: Self.server, token: token, transport: shell.sideEffects.cloudTransport)
            let later = Date().addingTimeInterval(60)
            harness.waitUntil("the same card renewed before the two-minute expiry") {
                shell.syncCloudPresence(server: Self.server, client: client, snapshot: empty, now: later)
                return cloud.snapshots.count == 2
            }
            XCTAssertEqual(cloud.snapshots.first, cloud.snapshots.last)
            XCTAssertEqual(cloud.sources.first, cloud.sources.last)
            XCTAssertEqual(cloud.revisions, [1, 2])

            set(toggle, false)
            harness.waitUntil("the last card withdrawn") {
                shell.syncCloudJournalsAway(snapshot: empty)
                return cloud.snapshots.last?.isEmpty == true && !presence.pending
            }
            XCTAssertFalse(shell.needsCloudPresence)
            XCTAssertNil(store.load().defaults.cloudLeadProfileID)
            set(toggle, true)
            sync(harness, until: "the same card back") { cloud.snapshots.last == [row] }
            set(pane.cloudSwitch, false)
            sync(harness, until: "space sharing withdrawn") { !presence.pending }
            XCTAssertNil(store.load().defaults.cloudLeadProfileID)
            XCTAssertTrue(cloud.snapshots.last?.isEmpty == true)
            XCTAssertTrue(cloud.requests.allSatisfy { $0 == "GET /protocol" || $0.hasPrefix("PUT /agents/") })
            XCTAssertTrue(cloud.started.isEmpty && cloud.entries.isEmpty && cloud.polls == 0)
            XCTAssertNil(workspace.cloudJournal)
        }
    }

    func testAgentProfilesAndShowAllDoNotGrantOrTransferLeadConsent() throws {
        try withTask(.agy, workerCommand: { $0.command(named: "agy") }) { harness, task, cloud, _ in
            let shell = harness.shell
            let app = NiruxApp()
            app.shell = shell
            defer { app.shell = nil }
            let lead = try XCTUnwrap(shell.leadWorkspace(inSpace: task.profileID))
            lead.isResident = true
            task.isResident = true
            cloud.version = 7
            cloud.supportsPresence = true
            XCTAssertTrue(app.writeCloudAllSpaces(true))
            try allowProfiles(task)
            shell.showSpaceSettings(profileID: task.profileID, tab: .defaults)
            let pane = try XCTUnwrap(shell.spaceSettings).defaults
            let toggle = pane.leadProfileSwitch
            XCTAssertEqual(pane.profilesSwitch.state, .on)
            XCTAssertTrue(toggle.isEnabled && toggle.state == .off)
            sync(harness, until: "only Antigravity") { cloud.snapshots.last?.count == 1 }
            XCTAssertEqual(cloud.snapshots.last?.first?["id"] as? String, task.id)
            set(toggle, true)
            sync(harness, until: "the Lead too") { cloud.snapshots.last?.count == 2 }
            let id = try XCTUnwrap(shell.cloudSharing(inSpace: task.profileID).leadID)
            let otherSpace = shell.workspaceStore.createProfile(named: "Other", select: false)
            lead.profileID = otherSpace.id
            defer { lead.profileID = task.profileID }
            sync(harness, until: "another space did not inherit the card") { cloud.snapshots.last?.count == 1 }
            lead.profileID = task.profileID
            sync(harness, until: "back in the shared space") { cloud.snapshots.last?.count == 2 }
            lead.isClosing = true
            defer { lead.isClosing = false }
            sync(harness, until: "the closing Lead withdrawn") { cloud.snapshots.last?.count == 1 }
            lead.isClosing = false
            let other = URL(string: "https://other.invalid")!
            let next = JournalCloud()
            next.version = 7
            next.supportsPresence = true
            shell.sideEffects.cloudToken = { _ in .init(clientID: "test", clientSecret: "test") }
            shell.sideEffects.cloudTransport = { request in try await MainActor.run { try next.answer(request) } }
            XCTAssertTrue(app.writeCloudServer(other))
            XCTAssertEqual(toggle.state, .off)
            sync(harness, until: "only ordinary profiles on the new server") { next.snapshots.last?.count == 1 }
            XCTAssertEqual(next.snapshots.last?.first?["id"] as? String, task.id)
            set(toggle, true)
            sync(harness, until: "new server explicitly enabled") { next.snapshots.last?.count == 2 }
            XCTAssertNotEqual(shell.cloudSharing(inSpace: task.profileID).leadID, id)
            XCTAssertTrue(app.writeCloudAllSpaces(false))
            sync(harness, until: "the space hidden") { next.snapshots.last?.isEmpty == true }
            XCTAssertTrue(toggle.isEnabled, "the permission can still be revoked while paused")
            set(toggle, false)
            XCTAssertNil(shell.cloudSharing(inSpace: task.profileID).leadID)
            XCTAssertTrue(app.writeCloudAllSpaces(true))
            sync(harness, until: "the Lead stays private") { next.snapshots.last?.count == 1 }
            XCTAssertEqual(next.snapshots.last?.first?["id"] as? String, task.id)
        }
    }
}

extension CloudJournalPublishingFlowTests {
    func testPresenceRetriesOnlyTheLatestSharingDecisionAndKeepsTheLeadPrivateByDefault() throws {
        try withTask(.agy, workerCommand: { $0.command(named: "agy") }) { harness, task, cloud, _ in
            let center = harness.shell.cloudJournalCenter
            center.showsAllSpaces = true
            cloud.version = 7
            cloud.supportsPresence = true
            let lead = try XCTUnwrap(harness.shell.workspaces.first(where: \.isLead))
            lead.isResident = true
            task.isResident = true
            sync(harness, until: "all spaces still require consent") { center.presence[Self.server]?.supported == true }
            harness.shell.syncCloudJournals(snapshot: harness.shownReading())
            XCTAssertFalse(try XCTUnwrap(center.presence[Self.server]).pending)
            XCTAssertTrue(cloud.snapshots.isEmpty)
            try allowProfiles(task)
            sync(harness, until: "only the resident is visible") { !cloud.snapshots.isEmpty }
            XCTAssertEqual(cloud.snapshots.last?.compactMap { $0["id"] as? String }, [task.id])
            cloud.isDown = true
            task.title = "Never shared"
            sync(harness, until: "connection lost") { cloud.missed > 0 }
            center.showsAllSpaces = false
            cloud.isDown = false
            sync(harness, until: "the source is empty") { cloud.snapshots.last?.isEmpty == true }
            XCTAssertFalse(cloud.snapshots.flatMap { $0 }.contains { $0["title"] as? String == "Never shared" })
            XCTAssertTrue(cloud.started.isEmpty)
        }
    }

    func testATaskShowsItsRepositoryAndSpaceToAServerThatTakesThem() throws {
        try withClaudeTask { harness, task, cloud, _ in
            for arguments in [
                ["init", "-q", "-b", "invoices"], ["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "--allow-empty", "-m", "init"],
                ["remote", "add", "origin", "git@github.com:acme/books.git"],
            ] { try UIFlowHarness.git(arguments, at: task.cwd) }
            try show(task, true)
            sync(harness, until: "the task on the server") { cloud.entries.contains { $0.type == "task.status" } }
            cloud.version = 3
            harness.shell.cloudJournalCenter.retryAt[Self.server.absoluteString] = Date()
            sync(harness, until: "its space once the server takes spaces") { cloud.entries.contains { $0.type == "task.space" } }
            XCTAssertEqual(cloud.started.first?.workspace, ["kind": "repository", "url": "https://github.com/acme/books.git", "branch": "invoices"])
            let index = try XCTUnwrap(harness.shell.profiles.firstIndex { $0.id == task.profileID })
            @MainActor func spaces() -> [NSDictionary] { cloud.entries.filter { $0.type == "task.space" }.compactMap { $0.fields["space"] as? NSDictionary } }
            XCTAssertEqual(spaces(), [["id": task.profileID, "name": harness.shell.profiles[index].name, "order": index]])

            let long = "Accounts " + String(repeating: "x", count: 250)
            XCTAssertTrue(harness.shell.workspaceStore.renameProfile(id: task.profileID, to: long))
            harness.shell.profiles.insert(WorkspaceProfile(id: "earlier", name: "Earlier", colorHex: "#9ECE6A"), at: index)
            sync(harness, until: "the new name and place on the server") { spaces().count == 2 }
            XCTAssertEqual(spaces().last, ["id": task.profileID, "name": String(long.prefix(200)), "order": index + 1], "as long as the server takes")
            for _ in 0..<3 { harness.shell.syncCloudJournals(snapshot: harness.shownReading()) }
            sync(harness, until: "nothing left to write") { task.cloudJournal?.line.kept.isEmpty == true }
            XCTAssertEqual(spaces().count, 2, "said once")
        }
    }

    func testClaudesStepsReachAServerThatTakesThemAsTheyLand() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            let column = try XCTUnwrap(task.columns.first)
            let transcript = URL(fileURLWithPath: task.cwd).appendingPathComponent("session.jsonl")
            func append(_ lines: [[String: Any]]) throws {
                let handle = try FileHandle(forWritingTo: transcript)
                defer { try? handle.close() }
                try handle.seekToEnd()
                for line in lines { try handle.write(contentsOf: JSONSerialization.data(withJSONObject: line) + Data("\n".utf8)) }
            }
            func said(_ parts: [[String: Any]]) -> [String: Any] { ["type": "assistant", "message": ["model": "claude-opus-5-5", "content": parts]] }
            func call(_ tool: String, _ input: [String: Any]) -> [String: Any] { ["type": "tool_use", "name": tool, "input": input] }
            let output: [String: Any] = ["type": "user", "message": ["content": [["type": "tool_result", "content": "secret file body"]]]]

            XCTAssertTrue(FileManager.default.createFile(atPath: transcript.path, contents: nil))
            try append([said([call("Read", ["file_path": task.cwd + "/before.md"])])])
            try show(task, true)
            cloud.version = 3
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            AgentHookCenter.shared.onTurnSaid = { [weak shell] resolution, words, conversation in
                shell?.cloudJournalSaid(words, of: conversation, by: resolution.column, in: resolution.workspace)
            }
            column.onAgentAttention = { _ in }
            sync(harness, until: "the task on the server") { cloud.entries.contains { $0.type == "task.space" } }
            try hook(.sessionStart, of: column, in: shell, transcript: transcript.path)
            try hook(.userPromptSubmit, of: column, in: shell, transcript: transcript.path)
            sync(harness, until: "a heartbeat") { true }
            try append([said([call("Read", ["file_path": task.cwd + "/early.md"])])])
            sync(harness, until: "the server read again") { shell.cloudJournalCenter.performing.isEmpty }
            XCTAssertTrue(cloud.steps.isEmpty, "not to a server from before steps")

            cloud.version = 4
            shell.cloudJournalCenter.retryAt[Self.server.absoluteString] = Date()
            sync(harness, until: "the server takes steps") { shell.cloudJournalCenter.protocols[Self.server] == 4 }
            try append([
                said([["type": "text", "text": "Checking the totals."]]),
                said([call("Bash", ["command": "curl -H 'Authorization: Bearer abc123def' https://books.example.com/api"])]),
                output,
                said([call("WebFetch", ["url": "https://books.example.com/report?token=abc123def#top"])]),
                said([call("Read", ["file_path": task.cwd + "/notes.md"])]),
                ["type": "assistant", "isSidechain": true, "message": ["content": [call("Grep", ["pattern": "helper"])]]],
            ])
            sync(harness, until: "the steps on the server") { cloud.steps.count == 4 }
            XCTAssertEqual(cloud.steps, [
                ["kind": "text", "text": "Checking the totals."],
                ["kind": "tool", "tool": "Bash", "target": "curl"],
                ["kind": "tool", "tool": "WebFetch", "target": "https://books.example.com/report"],
                ["kind": "tool", "tool": "Read", "target": "notes.md"],
            ], "from the first read on, the main thread only, no secret, no output")

            try append([said([call("Edit", ["file_path": task.cwd + "/totals.csv"])]), said([["type": "text", "text": "Totals fixed."]])])
            try hook(.stop, of: column, in: shell, saying: "Totals fixed.")
            sync(harness, until: "the turn's message") { cloud.entries.contains { $0.type == "message" } }
            XCTAssertEqual(cloud.steps.last, ["kind": "tool", "tool": "Edit", "target": "totals.csv"], "its final message is no step")
            let lastStep = try XCTUnwrap(cloud.entries.last { $0.type == "steps" }).seq
            XCTAssertLessThan(lastStep, try XCTUnwrap(cloud.entries.first { $0.type == "message" }).seq, "the turn's steps before its message")

            try append([["type": "user", "message": ["content": "Now the report."]], said([call("Read", ["file_path": task.cwd + "/report.md"])])])
            sync(harness, until: "the next turn's step") { cloud.steps.count == 6 }
            XCTAssertEqual(cloud.steps.last, ["kind": "tool", "tool": "Read", "target": "report.md"], "the last turn's final words stay out")

            try append([
                said([["type": "text", "text": "Report read."]]),
                ["type": "user", "origin": ["kind": "task-notification"], "message": ["content": "<task-notification>build done</task-notification>"]],
                said([call("Read", ["file_path": task.cwd + "/build.log"])]),
            ])
            sync(harness, until: "the step a notification woke") { cloud.steps.count == 7 }
            XCTAssertEqual(cloud.steps.last, ["kind": "tool", "tool": "Read", "target": "build.log"], "whoever starts the turn, the last one's words stay out")

            let cleared = URL(fileURLWithPath: task.cwd).appendingPathComponent("cleared.jsonl")
            try hook(.userPromptSubmit, of: column, in: shell, transcript: cleared.path)
            sync(harness, until: "a heartbeat on the new conversation") { true }
            XCTAssertTrue(FileManager.default.createFile(atPath: cleared.path, contents: nil))
            let first: [String: Any] = said([call("Glob", ["pattern": "*.csv"])])
            try FileHandle(forWritingTo: cleared).write(contentsOf: JSONSerialization.data(withJSONObject: first) + Data("\n".utf8))
            sync(harness, until: "the new conversation's first step") { cloud.steps.count == 8 }
            XCTAssertEqual(cloud.steps.last, ["kind": "tool", "tool": "Glob", "target": "*.csv"], "a conversation written after its hook, read from its start")
        }
    }

    func testCodexsStepsComeFromItsThreadsRollout() throws {
        let folder = try rolloutFolder()
        let rollout = RolloutFile(in: folder, startedAt: "09-30-00"), subagent = RolloutFile(in: folder, startedAt: "09-31-00")
        try subagent.append([CodexRollout.user("Check the tests"), CodexRollout.ran("swift test")])
        try withCodexTask(prompt: "Ship it", beforeWorker: rollout.held() + "\n" + subagent.held(on: 4)) { harness, task, cloud, _ in
            try rollout.append([
                CodexRollout.user("Ship it"),
                CodexRollout.said("Checking the login page."),
                CodexRollout.ran("curl -H 'Authorization: Bearer abc123def' https://api.example.com"),
            ])
            let shell = harness.shell
            cloud.version = 4
            try show(task, true)
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            AgentHookCenter.shared.onTurnSaid = { [weak shell] resolution, words, conversation in
                shell?.cloudJournalSaid(words, of: conversation, by: resolution.column, in: resolution.workspace)
            }
            let column = try XCTUnwrap(task.columns.first)
            column.onAgentAttention = { _ in }
            let codex = try XCTUnwrap(column.pty?.foregroundProcess(snapshot: ProcessSnapshot()))

            sync(harness, until: "the first turn's steps, before Codex proves its thread, from the rollout it started first") { cloud.steps.count == 2 }
            XCTAssertEqual(cloud.steps, [["kind": "text", "text": "Checking the login page."], ["kind": "tool", "tool": "Bash", "target": "curl"]])

            try rollout.append([
                ["type": "FileChange", "changes": [task.cwd + "/login.swift": ["type": "update"]]], CodexRollout.said("Shall I deploy?", phase: "final_answer"),
            ])
            let event = try XCTUnwrap(AgentHookEvent(kind: .codex, payload: [
                "type": "agent-turn-complete", "thread-id": rollout.thread, "input-messages": ["Ship it"], "last-assistant-message": "Shall I deploy?"
            ], env: ["NIRUX_AGENT_UUID": try XCTUnwrap(column.agentUUID)], now: Date().timeIntervalSince1970, emitterProcess: codex.instance))
            shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event))])
            sync(harness, until: "the turn's message") { cloud.entries.contains { $0.type == "message" } }
            XCTAssertEqual(cloud.steps.last, ["kind": "tool", "tool": "Edit", "target": "login.swift"], "its final answer is no step")
            let lastStep = try XCTUnwrap(cloud.entries.last { $0.type == "steps" }).seq
            XCTAssertLessThan(lastStep, try XCTUnwrap(cloud.entries.first { $0.type == "message" }).seq, "the turn's steps before its message")

            try rollout.append([CodexRollout.user("Yes"), CodexRollout.said("Deploying."), CodexRollout.ran("git push")])
            sync(harness, until: "the proven thread's next turn") { cloud.steps.count == 5 }
            XCTAssertEqual(Array(cloud.steps.suffix(2)), [["kind": "text", "text": "Deploying."], ["kind": "tool", "tool": "Bash", "target": "git push"]])

            // At work with Nirux in the background: its steps as they land.
            let center = shell.cloudJournalCenter
            column.pty?.onProgramStatus?(.init(state: .working, kind: nil, message: nil, agent: .codex))
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
            let goingAway = center.awayTick?.id
            XCTAssertNotNil(goingAway, "a sync on going away")
            harness.waitUntil("Codex at work: the next sync planned") { center.awayTick.map { $0.id != goingAway } ?? false }
            shell.stopStuckWatch()
            shell.startStuckWatch()
            try rollout.append([CodexRollout.said("Tagging."), CodexRollout.ran("git tag v2")])
            harness.waitUntil("its steps as they land, no heartbeat, before the away watch", timeout: 15) { cloud.steps.count == 7 }
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            shell.stopHeartbeat()
        }
    }

    func testAResumedCodexsStepsStartWhereItsRolloutEnded() throws {
        let folder = try rolloutFolder()
        let rollout = RolloutFile(in: folder, startedAt: "09-30-00"), older = RolloutFile(in: folder, startedAt: "08-00-00")
        try rollout.append([CodexRollout.user("Ship it"), CodexRollout.ran("make")])
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: rollout.url.path)
        let holds = rollout.held() + "\n" + older.held(on: 4)
        try withTask(.codex, beforeWorker: holds, workerCommand: { $0.command(named: "codex", arguments: ["resume", rollout.thread]) }) { harness, task, cloud, _ in
            cloud.version = 4
            try show(task, true)
            sync(harness, until: "its rollout read") { !harness.shell.cloudJournalCenter.stepReaders.isEmpty }
            try older.append([CodexRollout.user("Another thread"), CodexRollout.ran("ls")])
            try rollout.append([CodexRollout.user("Deploy it"), CodexRollout.ran("git push")])
            sync(harness, until: "the step after the resume") { !cloud.steps.isEmpty }
            XCTAssertEqual(cloud.steps, [["kind": "tool", "tool": "Bash", "target": "git push"]], "nothing from before")
        }
    }

    func testATaskKeepsWritingWhileNiruxIsInTheBackground() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let shell = harness.shell
            let center = shell.cloudJournalCenter
            let transcript = URL(fileURLWithPath: task.cwd).appendingPathComponent("session.jsonl")
            XCTAssertTrue(FileManager.default.createFile(atPath: transcript.path, contents: nil))
            cloud.version = 4
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            let column = try XCTUnwrap(task.columns.first)
            column.onAgentAttention = { _ in }
            // Its token fresh: no token read lands after the sync on going away.
            @MainActor func goAway() {
                center.tokens[Self.server] = center.tokens[Self.server].map { ($0.answer, Date()) }
                NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
                let goingAway = center.awayTick?.id
                XCTAssertNotNil(goingAway, "a sync on going away")
                harness.waitUntil("the sync on going away") { center.awayTick?.id != goingAway }
            }
            try show(task, false)
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
            try hook(.sessionStart, of: column, in: shell, transcript: transcript.path)
            XCTAssertNil(center.awayTick, "nothing shown in Nirux Cloud: a hook plans nothing")
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            shell.stopHeartbeat()
            try show(task, true)
            sync(harness, until: "the task on the server") { cloud.entries.contains { $0.type == "task.status" } }
            let saved = Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudJournal?.line.taskID
            XCTAssertEqual(saved, cloud.started.first?.id, "saved once started: a crash starts no second task")

            // A turn starting in the background, as a Mission message does.
            goAway()
            XCTAssertNil(center.awayTick, "nothing to write, nothing to read")
            try hook(.userPromptSubmit, of: column, in: shell, transcript: transcript.path)
            harness.waitUntil("its Claude at work on the server, no heartbeat", timeout: 15) {
                cloud.entries.contains { $0.type == "task.status" && $0.fields["status"] as? String == "working" }
            }
            let planned = center.awayTick?.id
            harness.waitUntil("the next sync planned") { center.awayTick?.id != planned }
            XCTAssertNotNil(center.awayTick, "Claude at work: read again in 2 s")
            let step: [String: Any] = ["type": "assistant", "message": ["model": "claude-opus-5-5", "content": [["type": "tool_use", "name": "Read", "input": ["file_path": task.cwd + "/notes.md"]]]]]
            let handle = try FileHandle(forWritingTo: transcript)
            try handle.write(contentsOf: JSONSerialization.data(withJSONObject: step) + Data("\n".utf8))
            try handle.close()
            harness.waitUntil("its step on the server as it lands, no heartbeat", timeout: 15) { cloud.entries.contains { $0.type == "steps" } }
            let endedAt = Date().timeIntervalSince1970
            try hook(.stop, of: column, in: shell, saying: "Shall I renew it?", at: endedAt, transcript: transcript.path)
            let wait = NiruxShellView.cloudTurnStop(endedAt)
            harness.waitUntil("its question on the server, no heartbeat", timeout: 15) {
                cloud.entries.contains { $0.type == "wait.opened" && $0.fields["wait"] as? String == wait }
            }
            harness.waitUntil("nothing left to write, no heartbeat") { task.cloudJournal?.line.kept.isEmpty == true }

            // Seen on the Mac, then answered from the phone.
            let key = try XCTUnwrap(task.cloudJournal?.line.key.uuidString)
            @MainActor func inFront() {
                NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
                shell.stopHeartbeat()
                shell.syncCloudJournals(snapshot: harness.shownReading())
                harness.waitUntil("nothing on its way or left to write") { center.performing.isEmpty && task.cloudJournal?.line.kept.isEmpty == true }
            }
            inFront()
            XCTAssertNil(center.awayTick, "the heartbeat takes over")
            shell.syncCloudJournalsAway(snapshot: harness.shownReading())
            XCTAssertNil(center.awayTick, "an away watch pass landing in front starts nothing")
            center.reads[key] = (endedAt, Date().addingTimeInterval(300))
            goAway()
            XCTAssertEqual(center.awayTick?.at.timeIntervalSinceNow ?? 0, 300, accuracy: 10, "its next read in five minutes")
            XCTAssertNil(center.awayTick?.activity, "App Nap may put it off")
            center.awayTick?.at = Date().addingTimeInterval(-1)
            shell.followCloudJournalsAway(soon: true)
            XCTAssertGreaterThan(center.awayTick?.at.timeIntervalSinceNow ?? 0, 0, "a sync App Nap holds past its time gives way to one soon")
            inFront()
            let line = try XCTUnwrap(task.cloudJournal?.line.key)
            center.copies.waits[line] = .init(turn: endedAt, until: Date().addingTimeInterval(60), outages: 1, hasFailed: false)
            goAway()
            XCTAssertEqual(center.awayTick?.at.timeIntervalSinceNow ?? 0, 60, accuracy: 10, "its copy tried again in a minute")
            inFront()
            center.copies.waits[line] = nil
            center.reads[key] = (endedAt, Date().addingTimeInterval(5))
            center.retryAt[key] = Date().addingTimeInterval(300)
            goAway()
            XCTAssertEqual(center.awayTick?.at.timeIntervalSinceNow ?? 0, 300, accuracy: 10, "a failed read tried again in five minutes")
            inFront()
            center.retryAt[key] = nil
            center.reads[key] = (endedAt, Date().addingTimeInterval(20))
            goAway()
            XCTAssertNotNil(center.awayTick?.activity, "its next read in 20 seconds, App Nap held off")
            shell.cloudJournalSaid(.init(text: "One more thing"), of: nil, by: column, in: task)
            shell.syncCloudJournalsAway(snapshot: harness.shownReading())
            harness.waitUntil("the away watch's pass written, before that read", timeout: 10) { task.cloudJournal?.line.kept.isEmpty == true }
            inFront()
            center.recheck(Self.server)
            shell.cloudJournalSaid(.init(text: "Back again"), of: nil, by: column, in: task)
            goAway()
            harness.waitUntil("written once its server's protocol is known, before the away watch", timeout: 15) {
                task.cloudJournal?.line.kept.isEmpty == true
            }
            inFront()
            center.reads[key] = nil
            center.retryAt[key] = Date().addingTimeInterval(5)
            goAway()
            harness.waitUntil("a failed read tried again in seconds, no heartbeat", timeout: 15) { center.reads[key] != nil }
            inFront()
            center.retryDelay = 3
            cloud.isDown = true
            shell.cloudJournalSaid(.init(text: "Still there?"), of: nil, by: column, in: task)
            goAway()
            harness.waitUntil("a write while the server is out") { cloud.missed > 0 }
            cloud.isDown = false
            harness.waitUntil("a failed write tried again in seconds, no heartbeat", timeout: 15) { task.cloudJournal?.line.kept.isEmpty == true }
            inFront()
            center.retryAt[key] = nil
            // Its read overdue, its token a minute old.
            center.reads[key] = (endedAt, Date().addingTimeInterval(-1))
            center.tokens[Self.server] = center.tokens[Self.server].map { ($0.answer, .distantPast) }
            // A paste that ends when the test says.
            let paste = shell.sideEffects.pasteCloudAnswer
            let held = HeldPaste()
            shell.sideEffects.pasteCloudAnswer = { pty, text, claude, done in
                paste(pty, text, claude) { result, typedAt in held.end = { done(result, typedAt) } }
            }
            // Slow reads, each back after the next one was due.
            let transport = shell.sideEffects.cloudTransport
            shell.sideEffects.cloudTransport = { request in
                let answer = try await transport(request)
                if request.httpMethod == "GET", request.url?.path.hasSuffix("/journal") == true { try await Task.sleep(for: .seconds(3)) }
                return answer
            }
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
            harness.waitUntil("a read on its way, before the answer and the away watch", timeout: 15) { center.performing.contains(key) }
            cloud.answer("Yes, renew it", to: wait)
            harness.waitUntil("the answer typed at its prompt, before the away watch", timeout: 25) { worker.typed.contains("Yes, renew it") }
            harness.waitUntil("its paste ending, no read on its way") { held.end != nil && center.performing.isEmpty }
            shell.stopCloudJournalsAway()
            shell.stopStuckWatch()
            shell.startStuckWatch()
            held.end?()
            held.end = nil
            harness.waitUntil("its Enter") { worker.input.hasSuffix("Yes, renew it\u{1B}[201~\n") }
            try submitTyped(in: column, shell)
            harness.waitUntil("its wait closed on the server, before the away watch", timeout: 15) {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["wait"] as? String == wait }
            }

            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            shell.stopHeartbeat()
            try hook(.userPromptSubmit, of: column, in: shell)
            XCTAssertNil(center.awayTick, "a turn starting in front is the heartbeat's")
        }
    }

    func testShowAllMySpacesShowsEveryTaskWhateverItsSpaceSays() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            let app = NiruxApp()
            app.shell = shell
            app.claudeStatusLineStateReader = { .none }
            app.claudeStatusLineInstaller = { _ in }
            defer {
                app.settingsPanel?.close()
                app.shell = nil
            }
            app.showSettings(nil)
            app.settingsController?.select(.app("cloud"))
            let box = try XCTUnwrap(app.settingsCloudPane).allSpacesBox
            XCTAssertEqual(box.state, .off)
            box.performClick(nil)
            sync(harness, until: "the task on the server, its space's switch off") { cloud.entries.contains { $0.type == "task.status" } }
            let lead = try XCTUnwrap(shell.workspaces.first(where: \.isLead))
            XCTAssertNil(lead.cloudJournal)
            XCTAssertEqual(shell.showsInCloud(lead), false)
            XCTAssertEqual(Persistence.load()?.settings?.showsAllSpacesInCloud, true)

            shell.showSpaceSettings(profileID: task.profileID, tab: .defaults)
            let toggle = try XCTUnwrap(shell.spaceSettings).defaults.cloudSwitch
            XCTAssertTrue(toggle.state == .on && !toggle.isEnabled, "on for every space")

            shell.cloudJournalCenter.showsAllSpaces = false
            shell.restoreCloudJournals(from: Persistence.load())
            XCTAssertTrue(shell.cloudJournalCenter.showsAllSpaces, "read again at launch")

            box.performClick(nil)
            XCTAssertTrue(toggle.state == .off && toggle.isEnabled, "the space's own switch again")
            sync(harness, until: "the task stopped there") {
                cloud.entries.last { $0.type == "task.status" }?.fields["status"] as? String == "stopped"
            }
        }
    }

    func testAServerFromBeforeMacTasksShowsNone() throws {
        try withClaudeTask { harness, task, cloud, _ in
            cloud.version = 1
            try show(task, true)
            sync(harness, until: "the server's protocol") { harness.shell.cloudJournalCenter.protocols[Self.server] == 1 }
            sync(harness, until: "a heartbeat after") { true }
            let center = harness.shell.cloudJournalCenter
            XCTAssertTrue(center.protocolRequests.isEmpty, "not asked again")
            XCTAssertEqual(cloud.requests, ["GET /protocol"])
            XCTAssertNil(task.cloudJournal)
            XCTAssertFalse(AgentHookCenter.shared.journalsFinalMessages, "final messages still dropped")
            harness.shell.showSpaceSettings(profileID: task.profileID, tab: .defaults)
            let note = try XCTUnwrap(harness.shell.spaceSettings).defaults.cloudProblemLabel
            harness.waitUntil("the protocol warning") { note.stringValue.contains("update nirux-cloud") }

            cloud.version = 2
            let app = NiruxApp()
            app.shell = harness.shell
            app.noteCloudCheck(CloudCheck(server: Self.server, outcome: "Connected"))
            XCTAssertNil(center.protocols[Self.server])
            sync(harness, until: "the upgraded server receives the task") { cloud.entries.contains { $0.type == "task.status" } }
        }
    }

    func testAProtocolReplyPredatingTestConnectionCannotDelayTheUpgrade() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            let center = shell.cloudJournalCenter
            let server = Self.server
            let app = NiruxApp()
            app.shell = shell
            defer { app.shell = nil }
            shell.sideEffects.cloudTransport = { request in
                try await MainActor.run {
                    let reply = try cloud.answer(request)
                    if request.url?.path == "/protocol", cloud.version == 1 {
                        cloud.version = NiruxShellView.cloudProtocol
                        app.noteCloudCheck(CloudCheck(server: server, outcome: "Connected"))
                    }
                    return reply
                }
            }
            cloud.version = 1
            try show(task, true)
            sync(harness, until: "the task shown after the stale reply") { cloud.entries.contains { $0.type == "task.status" } }
            XCTAssertEqual(center.protocols[server], NiruxShellView.cloudProtocol)
            XCTAssertNil(center.retryAt[server.absoluteString])
        }
    }
}

@MainActor
private func close(_ task: WorkspaceState, _ harness: UIFlowHarness) throws {
    harness.shell.closeWorkspace(at: try XCTUnwrap(harness.shell.workspaces.firstIndex { $0 === task }))
    harness.waitUntil("the task gone") { !harness.shell.workspaces.contains { $0 === task } }
}

@MainActor
final class CloudJournalCopyFlowTests: XCTestCase {
    /// A task whose Claude ends turns as `end` says, its transcript growing by `line`.
    private func withCopiedTask(
        direct: Bool = false,
        _ body: (UIFlowHarness, WorkspaceState, JournalCloud, _ prompt: @escaping @MainActor () throws -> Void, _ end: (_ line: String) throws -> Void) throws -> Void
    ) throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            shell.cloudJournalCenter.retryDelay = 0
            cloud.copies = (0, "mac", "mac")
            if direct { (cloud.version, cloud.direct) = (7, true) }
            _ = try question(in: task, harness, cloud)
            let column = try XCTUnwrap(task.columns.first)
            let project = CloudTask.claudeProjectFolder(cwd: task.cwd, home: harness.home)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            let transcript = project.appendingPathComponent(try XCTUnwrap(column.agentUUID) + ".jsonl").path
            FileManager.default.createFile(atPath: transcript, contents: nil)
            @MainActor func prompt() throws { try hook(.userPromptSubmit, of: column, in: shell, transcript: transcript) }
            try body(harness, task, cloud, prompt) { line in
                try WorkingClaude.write(line, to: URL(fileURLWithPath: transcript))
                try prompt()
                try hook(.stop, of: column, in: shell, saying: "Done.", transcript: transcript)
            }
        }
    }

    /// A Codex or Antigravity task whose conversation is known, on a server that keeps copies of all three; `end` ends a turn that said a line.
    /// `hooked`: whether its hooks say which conversation it is in.
    private func withFollowedSession(
        of agent: CodingAgent, hooked: Bool = true,
        _ body: (UIFlowHarness, WorkspaceState, JournalCloud, CloudConversation, _ end: @escaping @MainActor (_ line: String) throws -> Void) throws -> Void
    ) throws {
        let printer = AgentPrinter(folder: try temporaryFolder("nirux-followed")), session = UUID().uuidString.lowercased()
        let command = try printer.command(named: agent.rawValue, arguments: agent == .codex ? "Review" : "")
        try withTask(agent, workerCommand: { _ in command }) { harness, task, cloud, _ in
            let shell = harness.shell, column = try XCTUnwrap(task.columns.first), pty = try XCTUnwrap(column.pty)
            let codexHome = harness.home + "/.codex-work"
            let kept = CloudConversation(agent: agent, cwd: task.cwd, home: harness.home, environment: ["CODEX_HOME": codexHome])
            shell.changeSpaceDefaults(spaceID: task.profileID) { $0.environment = [.init(name: "CODEX_HOME", value: codexHome)] }
            let front = try XCTUnwrap(pty.foregroundProcess(snapshot: harness.shownReading()))
            shell.cloudJournalCenter.retryDelay = 0
            (cloud.keepsAgyThreads, cloud.copies, cloud.otherCopies) = (true, (0, "mac", "mac"), ["codexCopiesV1", "agyCopiesV1"])
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            try show(task, true)
            if agent == .agy, hooked {
                try report(.agy, ["hookEventName": "SessionStart", "conversationId": session, "cwd": task.cwd], from: front.instance, of: column, in: shell)
            }
            var said: [String] = []
            try body(harness, task, cloud, kept) { line in
                said.append(line)
                let transcript = try agent == .agy ? ConversationFiles.packed(session, said) : ConversationFiles.rollout(session, said)
                for write in try kept.writes(.init(id: session, transcript: transcript, memory: [:], archive: nil), as: session, sent: [:]) { try write.install() }
                for state in ["working", "done"] {
                    try printer.say(AgentPrinter.status("state=\(state)" + (agent == .agy ? ":app=antigravity" : ":app=codex")))
                    harness.waitUntil("it says \(state)") { pty.programStatus(of: front)?.state.rawValue == state }
                    if agent == .agy, hooked, state == "working" {
                        try self.report(.agy, Self.agyStop(in: session), from: front.instance, of: column, in: shell)
                    }
                }
                if agent == .codex {
                    try self.report(.codex, [
                        "type": "agent-turn-complete", "thread-id": session, "input-messages": ["Review"], "last-assistant-message": line
                    ], from: front.instance, of: column, in: shell)
                }
            }
        }
    }

    private static func agyStop(in conversation: String) -> [String: Any] {
        ["hookEventName": "Stop", "conversationId": conversation, "rootConversationId": conversation]
    }

    private func report(
        _ kind: CodingAgent, _ payload: [String: Any], at time: TimeInterval = Date().timeIntervalSince1970, from process: ProcessInstance,
        of column: ColumnState, in shell: NiruxShellView
    ) throws {
        let event = try XCTUnwrap(AgentHookEvent(
            kind: kind, payload: payload, env: ["NIRUX_AGENT_UUID": try XCTUnwrap(column.agentUUID)], now: time,
            emitterProcess: process
        ))
        shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event))])
    }

    /// Heartbeats with nothing left on its way: what would go now has gone.
    private func settle(_ harness: UIFlowHarness) {
        for _ in 0..<3 { sync(harness, until: "no copy on its way") { harness.shell.cloudJournalCenter.copies.leaving == nil } }
    }

    func testEachTurnsEndLeavesOneCopyWhileTheSwitchIsOn() throws {
        try withCopiedTask { harness, task, cloud, prompt, end in
            let copies = harness.shell.cloudJournalCenter.copies
            func ask(_ copy: NSDictionary?) -> [Int?] {
                [copy?["after"] as? Int, copy?.value(forKeyPath: "session.transcript.from") as? Int]
            }
            try end("one")
            sync(harness, until: "the turn on the server") { task.cloudJournal?.line.settled == cloud.entries.count }
            settle(harness)
            XCTAssertEqual(cloud.sentCopies, [], "off at first")

            copies.server = Self.server
            sync(harness, until: "the copy") { task.cloudJournal?.copy.number == 1 }
            XCTAssertEqual(ask(cloud.sentCopies.last), [0, 0])
            XCTAssertEqual(cloud.sentCopies.last?["through"] as? Int, cloud.entries.count)
            XCTAssertEqual(cloud.sentCopies.last?.value(forKeyPath: "session.id") as? String, task.columns.first?.agentUUID)
            XCTAssertEqual(cloud.sentCopies.last?.value(forKeyPath: "code.kind") as? String, "folder")
            settle(harness)
            XCTAssertEqual(cloud.sentCopies.count, 1, "once per turn")

            try end("two")
            sync(harness, until: "the next copy") { task.cloudJournal?.copy.number == 2 }
            XCTAssertEqual(ask(cloud.sentCopies.last), [1, 4], "only the lines after the first")

            cloud.losesCopyAnswer = true
            try end("three")
            sync(harness, until: "the lost one found on the server") { task.cloudJournal?.copy.number == 3 }
            settle(harness)
            XCTAssertEqual(cloud.sentCopies.map(ask).suffix(2), [[2, 8], [2, 8]], "not sent a third time")
            try end("four")
            sync(harness, until: "the copy after it") { task.cloudJournal?.copy.number == 4 }
            XCTAssertEqual(ask(cloud.sentCopies.last), [3, 14], "from where the lost one ended")

            let sent = cloud.sentCopies.count
            cloud.onRead = { [weak cloud] in
                guard copies.leaving != nil else { return }
                cloud?.onRead = nil
                try prompt()
            }
            try end("five")
            sync(harness, until: "a prompt while the copy is read") { cloud.onRead == nil }
            settle(harness)
            XCTAssertEqual(cloud.sentCopies.count, sent, "the turn it was read at is over")

            copies.server = nil
            try end("six")
            sync(harness, until: "the turn on the server") { task.cloudJournal?.line.settled == cloud.entries.count }
            settle(harness)
            XCTAssertEqual(cloud.sentCopies.count, sent, "off again")
        }
    }

    func testACopyRefusedWaitsForTheNextTurnsEndAndSaysWhyOnce() throws {
        try withCopiedTask { harness, task, cloud, _, end in
            let shell = harness.shell
            shell.cloudJournalCenter.copies.server = Self.server
            try end("one")
            sync(harness, until: "a copy") { task.cloudJournal?.copy.number == 1 }

            let copies = shell.cloudJournalCenter.copies
            for (turn, refusals, why) in [("three", [413, 413], "answered 413"), ("four", [503, 413, 503, 413], "answered 413"), ("five", [409, 409], "refused it")] {
                let sent = cloud.sentCopies.count
                cloud.copyRefusals = refusals
                try end(turn)
                sync(harness, until: "every try") { cloud.copyRefusals.isEmpty }
                settle(harness)
                XCTAssertEqual(cloud.sentCopies.count, sent + refusals.count)
                XCTAssertEqual(copies.told.union(copies.notices.values.map(\.matter)).filter { $0.contains(why) }.count, 1, turn)
            }
            cloud.copyRefusals = [503, 503, 503]
            try end("six")
            sync(harness, until: "the server up again") { task.cloudJournal?.copy.number == 2 }
            XCTAssertTrue(copies.notices.isEmpty, "no longer true")
        }
    }

    func testACopyStopsWithItsSwitchAndBeforeAnAnswerClaudeNeverGot() throws {
        try withCopiedTask { harness, task, cloud, _, end in
            let shell = harness.shell, copies = shell.cloudJournalCenter.copies
            try end("one")
            sync(harness, until: "the turn on the server") { task.cloudJournal?.line.settled == cloud.entries.count }
            let answer = cloud.answer("/deploy", to: try XCTUnwrap(task.cloudJournal?.line.runner?.waits.first))
            sync(harness, until: "the answer read") { task.cloudJournal?.line.settled == answer }

            let transport = shell.sideEffects.cloudTransport
            shell.sideEffects.cloudTransport = { request in
                if request.httpMethod == "PUT" { try await Task.sleep(for: .seconds(3_600)) }
                return try await transport(request)
            }
            copies.server = Self.server
            sync(harness, until: "a copy on its way") { task.cloudJournal?.copy.sent.isEmpty == false }
            copies.server = nil
            harness.waitUntil("its upload stopped") { copies.leaving == nil }
            XCTAssertTrue(copies.waits.isEmpty)
            XCTAssertEqual(cloud.sentCopies, [])

            shell.sideEffects.cloudTransport = transport
            copies.server = Self.server
            sync(harness, until: "the copy") { task.cloudJournal?.copy.number == 1 }
            XCTAssertEqual(cloud.sentCopies.last?["through"] as? Int, answer - 1)

            let line = try XCTUnwrap(task.cloudJournal?.line)
            task.cloudJournal?.line = line.after(.agent(.status(.working)))
            sync(harness, until: "another status on the server") { task.cloudJournal?.line.settled ?? 0 > answer }
            settle(harness)
            XCTAssertEqual(cloud.sentCopies.count, 1, "the same turn’s end")
        }
    }

    func testTurningTheSwitchOffRemovesTheCopyOnceTheServerSaysSo() throws {
        try withCopiedTask { harness, task, cloud, _, end in
            let shell = harness.shell, copies = shell.cloudJournalCenter.copies
            copies.server = Self.server
            try end("one")
            sync(harness, until: "a copy") { task.cloudJournal?.copy.number == 1 }
            XCTAssertTrue(shell.cloudCopies(on: Self.server) == (1, 0))

            var forgotten: [URL] = []
            shell.sideEffects.forgetCloudToken = { forgotten.append($0) }
            cloud.removalsFail = true
            copies.server = nil
            let journal = try XCTUnwrap(task.cloudJournal)
            copies.departed.insert(journal.line.key)
            XCTAssertTrue(shell.cloudCopies(on: Self.server) == (1, 0), "a machine goes on from it")
            copies.departed.remove(journal.line.key)
            sync(harness, until: "two tries") { cloud.removals.count >= 2 }
            XCTAssertTrue(shell.cloudCopies(on: Self.server) == (1, 1), "not before the server says so")
            cloud.copies = (2, "mac", "mac")
            cloud.removalsFail = false
            sync(harness, until: "no copy left") { shell.cloudCopies(on: Self.server) == (0, 0) }
            let state = Persistence.stateDirectory.path
            XCTAssertEqual(chmod(state, 0), 0)
            shell.forgetTokenOfFormerServer(Self.server)
            XCTAssertEqual(chmod(state, 0o700), 0)
            XCTAssertEqual(forgotten, [], "the server in use, also while the settings can’t be read")
            XCTAssertEqual(cloud.removals.suffix(2), ["number=1", "number=2"], "a copy whose answer was lost goes too")
            let asked = cloud.removals.count
            try end("two")
            sync(harness, until: "the turn on the server") { task.cloudJournal?.line.settled == cloud.entries.count }
            settle(harness)
            XCTAssertEqual(cloud.sentCopies.count, 1)
            XCTAssertEqual(cloud.removals.count, asked, "asked once more would be for nothing")

            copies.server = Self.server
            sync(harness, until: "a copy again") { task.cloudJournal?.copy.number == 4 }
            XCTAssertEqual(cloud.sentCopies.last?["after"] as? Int, 3)
            XCTAssertEqual(cloud.sentCopies.last?.value(forKeyPath: "session.transcript.from") as? Int, 0)
        }
    }

    func testASwitchTurnedOnAgainLeavesACopyThoughTheRemovalsAnswerWasLost() throws {
        try withCopiedTask { harness, task, cloud, _, end in
            let copies = harness.shell.cloudJournalCenter.copies
            copies.server = Self.server
            try end("one")
            sync(harness, until: "a copy") { task.cloudJournal?.copy.number == 1 }
            harness.shell.cloudJournalCenter.retryDelay = 3_600
            cloud.losesRemovalAnswer = true
            copies.server = nil
            sync(harness, until: "the removal's answer lost") { copies.removals.values.contains { !$0.isAsking } }
            XCTAssertEqual(cloud.copies?.number, 2)
            copies.server = Self.server
            sync(harness, until: "a copy again") { task.cloudJournal?.copy.number == 3 }
            XCTAssertEqual(cloud.sentCopies.last?.value(forKeyPath: "session.transcript.from") as? Int, 0)
        }
    }

    func testAClosedSessionsCopyIsLeftWithoutAToken() throws {
        try withCopiedTask { harness, task, cloud, _, end in
            let shell = harness.shell, center = shell.cloudJournalCenter
            center.copies.server = Self.server
            try end("one")
            sync(harness, until: "a copy") { task.cloudJournal?.copy.number == 1 }
            cloud.removalsFail = true
            try close(task, harness)
            sync(harness, until: "a removal asked") { !cloud.removals.isEmpty }
            shell.sideEffects.cloudToken = { _ in nil }
            center.tokens = [:]
            sync(harness, until: "nothing left to retire") { center.retiring.isEmpty }
        }
    }

    func testACopyGoesWithTheTaskTheServerErased() throws {
        try withCopiedTask(direct: true) { harness, task, cloud, _, end in
            let shell = harness.shell
            shell.cloudJournalCenter.copies.server = Self.server
            try end("one")
            sync(harness, until: "a copy") { task.cloudJournal?.copy.number == 1 }
            cloud.taskDeleted = true
            let line = try XCTUnwrap(task.cloudJournal?.line)
            task.cloudJournal?.line = line.after(.lost)
            shell.cloudJournalCenter.copies.server = nil
            shell.cloudJournalCenter.copies.typed.insert(line.key)
            sync(harness, until: "no copy left") { shell.cloudCopies(on: Self.server) == (0, 0) }
            XCTAssertEqual(cloud.removals, [])
            XCTAssertEqual(shell.cloudJournalCenter.copies.typed, [], "no machine has it any more")
        }
    }

    func testAFormerServersTokenGoesWithItsLastCopy() throws {
        try withCopiedTask { harness, task, cloud, _, end in
            let shell = harness.shell, center = shell.cloudJournalCenter
            var forgotten: [URL] = []
            shell.sideEffects.forgetCloudToken = { forgotten.append($0) }
            center.copies.server = Self.server
            try end("one")
            sync(harness, until: "a copy") { task.cloudJournal?.copy.number == 1 }
            cloud.removalsFail = true
            XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.cloudServer = "https://other.example.com" })
            center.server = (URL(string: "https://other.example.com"), Date())
            sync(harness, until: "a removal asked") { !cloud.removals.isEmpty }
            XCTAssertEqual(forgotten, [], "needed to ask again")
            cloud.copies = (2, "mac", "mac")
            cloud.removalsFail = false
            sync(harness, until: "the copy removed") { shell.cloudCopies(on: Self.server).held == 0 }
            XCTAssertEqual(forgotten, [Self.server])

            XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.cloudServer = nil })
            shell.forgetTokenOfFormerServer(Self.server)
            XCTAssertEqual(forgotten.count, 2, "none in use")
        }
    }

    func testAClosedSessionsCopyIsAskedForUntilItIsGoneOrAMachines() throws {
        for (state, isGone, left) in [((1, "mac", "mac"), false, 2), ((1, "mac", "cloud"), false, 1), ((1, "mac", "mac"), true, 1)] {
            try withCopiedTask(direct: true) { harness, task, cloud, _, end in
                let center = harness.shell.cloudJournalCenter
                center.copies.server = Self.server
                try end("one")
                sync(harness, until: "a copy") { task.cloudJournal?.copy.number == 1 }
                cloud.removalsFail = true
                try close(task, harness)
                sync(harness, until: "its journal closed") { cloud.entries.last { $0.type == "task.status" }?.fields["status"] as? String == "stopped" }
                sync(harness, until: "a removal asked") { !cloud.removals.isEmpty }
                for index in center.retiring.indices { center.retiring[index].retiredAt?.addTimeInterval(-8 * 86_400) }
                sync(harness, until: "a heartbeat after") { true }
                XCTAssertEqual(center.retiring.count, 1, "asked for as long as it takes")
                XCTAssertTrue(center.mail.isEmpty && center.reads.isEmpty, "nothing else wakes this Mac for it")
                harness.shell.saveState()
                XCTAssertNotNil(Persistence.load()?.retiringCloudJournals?.elements.first?.copy.oldest)
                cloud.copies = state
                cloud.taskDeleted = isGone
                cloud.removalsFail = false
                sync(harness, until: "nothing left to retire") { center.retiring.isEmpty }
                XCTAssertEqual(cloud.copies?.number, left)
            }
        }
    }

    /// The Mac may sleep between the server's word and its reading.
    func testTheServersWordDatesFromTheAsking() throws {
        try withCopiedTask(direct: true) { harness, task, _, _, end in
            let shell = harness.shell, copies = shell.cloudJournalCenter.copies
            copies.server = Self.server
            try end("one")
            sync(harness, until: "a copy") { task.cloudJournal?.copy.number == 1 }
            let line = try XCTUnwrap(task.cloudJournal?.line.key)
            sync(harness, until: "no poll under way") { shell.cloudJournalCenter.mail[line]?.busy == false }
            copies.heardHere[line] = nil
            let transport = shell.sideEffects.cloudTransport
            let asked = OSAllocatedUnfairLock<TimeInterval?>(initialState: nil)
            shell.sideEffects.cloudTransport = { request in
                if request.url?.path.hasSuffix("/direct/mac") == true {
                    guard asked.withLock({ $0 }) == nil else { throw URLError(.timedOut) }
                    asked.withLock { $0 = Date().timeIntervalSince1970 }
                }
                return try await transport(request)
            }
            sync(harness, until: "the server's word") { copies.heardHere[line] != nil }
            XCTAssertLessThanOrEqual(try XCTUnwrap(copies.heardHere[line]), try XCTUnwrap(asked.withLock { $0 }))
        }
    }

    /// Cancelled, Send Online leaves the task its thread, its open question and its copy there: a new thread would be a second one on
    /// the phone. The yes closes them.
    func testSendOnlineChangesNothingThereBeforeTheYes() throws {
        try withCopiedTask(direct: true) { harness, task, cloud, _, end in
            let shell = harness.shell, center = shell.cloudJournalCenter
            center.copies.server = Self.server
            cloud.supportsPresence = true
            task.isResident = true
            try allowProfiles(task)
            try end("one")
            sync(harness, until: "a copy, and the agent on the phone") {
                task.cloudJournal?.copy.number == 1 && cloud.snapshots.last?.first?["thread"] as? Bool == true
            }
            let thread = try XCTUnwrap(task.cloudJournal?.line.key), published = cloud.snapshots.count
            let wait = try XCTUnwrap(cloud.entries.last { $0.type == "wait.opened" }?.fields["wait"] as? String)
            @MainActor func closed() -> Bool { cloud.entries.contains { $0.type == "wait.closed" && $0.fields["wait"] as? String == wait } }

            harness.alertResponses = [.alertSecondButtonReturn]
            shell.sendOnline(task)
            XCTAssertEqual(shell.cloudLine(task)?.text, "Not sent yet · checking the server")
            shell.syncCloudJournals(snapshot: harness.shownReading())
            sync(harness, until: "Cancel") { shell.cloudMoves[task.id] == nil }
            XCTAssertEqual(harness.alerts, ["Send “\(task.title)” online?"])
            settle(harness)
            XCTAssertEqual(task.cloudJournal?.line.key, thread)
            XCTAssertTrue(center.retiring.isEmpty)
            XCTAssertFalse(closed())
            XCTAssertEqual(cloud.removals, [])
            XCTAssertTrue(cloud.snapshots.dropFirst(published).allSatisfy { $0.first?["thread"] as? Bool == true })

            shell.sendOnline(task)
            sync(harness, until: "the task online, its question closed, its copy removed") {
                task.cloudTask?.id != nil && closed() && cloud.removals == ["number=1"] && center.retiring.isEmpty
            }
            XCTAssertNil(task.cloudJournal)
        }
    }

    /// Its thread lives on until the yes, and no heartbeat reads it while the question is up.
    func testSendOnlineSendsNothingOnceAMachineTookTheSession() throws {
        for isAsking in [false, true] {
            try withCopiedTask { harness, task, cloud, _, end in
                harness.shell.cloudJournalCenter.copies.server = Self.server
                try end("one")
                sync(harness, until: "a copy") { task.cloudJournal?.copy.number == 1 && task.cloudJournal?.line.settled == cloud.entries.count }
                let thread = try XCTUnwrap(task.cloudJournal?.line.key)
                if !isAsking { cloud.takeSession() }
                refused(task, harness, "Couldn’t send the task online: Its session goes on on Nirux Cloud already.") {
                    if isAsking { cloud.takeSession() }
                }
                XCTAssertEqual(harness.alerts.count, isAsking ? 1 : 0)
                sync(harness, until: "Claude stopped here for the machine") { task.cloudTask?.departure != nil && harness.shell.cloudMoves[task.id] == nil }
                XCTAssertEqual(task.cloudJournal?.line.key, thread)
            }
        }
    }

    func testAMessageThatCameWhileSendOnlineAskedIsGiven() throws {
        try withCopiedTask { harness, task, cloud, prompt, end in
            let shell = harness.shell
            let busy = "Claude is busy. Send the task online once it waits at its prompt, with nothing typed."
            refused(task, harness, "Nothing was sent. " + busy) { try? prompt() }
            try end("one")
            sync(harness, until: "its question") { task.cloudJournal?.line.settled == cloud.entries.count }

            let waits = "Couldn’t send the task online: A message from Nirux Cloud waits for Claude."
            refused(task, harness, waits) { cloud.send("Also the changelog", to: UUID()) }
            let asked = harness.alerts.count
            refused(task, harness, waits)
            cloud.settleMessage("claimed")
            refused(task, harness, waits)
            XCTAssertEqual(harness.alerts.count, asked, "nothing is asked while one waits")
            cloud.settleMessage("delivered")

            let wait = try XCTUnwrap(task.cloudJournal?.line.runner?.waits.first)
            let pty = try XCTUnwrap(task.columns.first?.pty)
            let asking = Date().timeIntervalSince1970
            var answer: Int?
            refused(task, harness, waits) { answer = cloud.answer("Yes, renew it", to: wait) }
            refused(task, harness, waits)
            XCTAssertEqual(harness.alerts.count, asked + 1)
            sync(harness, until: "its Enter") { pty.lastEnter(since: asking) != nil }
            try submitTyped(in: XCTUnwrap(task.columns.first), shell)
            sync(harness, until: "the answer given") { cloud.entries.contains { $0.type == "wait.closed" && $0.fields["by"] as? Int == answer } }
            XCTAssertNil(shell.cloudMoves[task.id])
        }
    }

    func testSendOnlineReadsAThreadNotReadSinceTheLaunch() throws {
        try withCopiedTask { harness, task, cloud, _, end in
            try end("one")
            sync(harness, until: "its question") { task.cloudJournal?.line.settled == cloud.entries.count }
            let journal = try XCTUnwrap(task.cloudJournal), wait = try XCTUnwrap(journal.line.runner?.waits.first)
            harness.shell.cloudJournalCenter.retryAt[journal.line.key.uuidString] = .distantFuture
            task.cloudJournal = try JSONDecoder().decode(CloudJournal.self, from: JSONEncoder().encode(journal)).relaunched

            harness.alertResponses = [.alertSecondButtonReturn]
            harness.shell.sendOnline(task)
            harness.waitUntil("Cancel") { harness.shell.cloudMoves[task.id] == nil }
            XCTAssertEqual(harness.alerts.count, 1)
            cloud.answer("Yes, renew it", to: wait)
            refused(task, harness, "Couldn’t send the task online: A message from Nirux Cloud waits for Claude.")
            XCTAssertEqual(harness.alerts.count, 1)
            XCTAssertNil(task.cloudJournal?.line.runner)
        }
    }

    func testSendOnlineSendsATaskWhoseThreadWasDeletedThere() throws {
        try withCopiedTask { harness, task, cloud, _, end in
            try end("one")
            sync(harness, until: "its question") { task.cloudJournal?.line.settled == cloud.entries.count }
            harness.whileAlertIsUp = { _ in cloud.taskDeleted = true }
            harness.shell.sendOnline(task)
            harness.waitUntil("the task online") { task.cloudTask?.id != nil && harness.shell.cloudMoves[task.id] == nil }
        }
    }

    /// Send Online, its question answered yes after `meanwhile`.
    private func refused(_ task: WorkspaceState, _ harness: UIFlowHarness, _ words: String, _ meanwhile: @escaping @MainActor () -> Void = {}) {
        harness.whileAlertIsUp = { _ in meanwhile() }
        harness.shell.sendOnline(task)
        harness.waitUntil("its refusal: \(words)") { harness.shell.cloudMoves[task.id] == nil }
        XCTAssertEqual(harness.shell.toast?.message, words)
        XCTAssertNil(task.cloudTask)
        XCTAssertEqual(harness.terminalRestarts, [])
    }

    /// The machine went on from the first copy: this Mac's second turn is its own.
    func testAMachinesSessionStopsClaudeHereAndResumeHereKeepsThisMacsWorkApart() throws {
        try withCopiedTask(direct: true) { harness, task, cloud, _, end in
            let shell = harness.shell, folder = URL(fileURLWithPath: task.cwd)
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty), session = try XCTUnwrap(column.agentUUID)
            func said(_ words: String) -> String { #"{"type":"user","sessionId":"\#(session)","message":{"role":"user","content":"\#(words)"}}"# }
            func write(_ words: String, to name: String, in folder: URL) throws { try Data(words.utf8).write(to: folder.appendingPathComponent(name)) }
            func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
            shell.cloudJournalCenter.copies.server = Self.server
            try write("one\n", to: "notes.md", in: folder)
            try write("clash.md\n", to: ".gitignore", in: folder)
            try write("mine\n", to: "clash.md", in: folder)
            try end(said("one"))
            sync(harness, until: "a copy") { task.cloudJournal?.copy.number == 1 }
            XCTAssertNotNil(task.cloudJournal?.conversation, "a phone can write to it")
            let line = try XCTUnwrap(task.cloudJournal?.line.key)
            sync(harness, until: "the server says it is still here") { shell.cloudJournalCenter.copies.heardHere[line] != nil }

            cloud.copies = (2, "machine", "cloud")
            try write("here\n", to: "here.md", in: folder)
            try end(said("two"))
            sync(harness, until: "Claude is stopping here") { shell.cloudMoves[task.id] != nil }
            // Why: on a busy Mac, another heartbeat comes before the task that stops it runs.
            shell.syncCloudJournals(snapshot: harness.shownReading())
            sync(harness, until: "Claude stopped here") { task.cloudTask?.departure != nil && shell.cloudMoves[task.id] == nil }
            XCTAssertEqual(harness.terminalRestarts, [NiruxShellView.onlineNotice(Self.server)])
            XCTAssertNil(task.cloudJournal?.conversation)
            harness.waitUntil("no Claude in the terminal") { pty.foregroundProcess(snapshot: harness.shownReading())?.name != "claude" }
            XCTAssertEqual(shell.cloudLine(task)?.headline, "On Nirux Cloud")
            XCTAssertEqual(shell.cloudLine(task)?.action, "Resume Here")
            sync(harness, until: "the notice") { shell.toast?.message.contains("its Claude stopped here") == true }
            let written = cloud.entries.count
            shell.hearDeparture(of: try XCTUnwrap(task.cloudJournal?.line.key))
            settle(harness)
            XCTAssertEqual(cloud.entries.count, written, "the journal is the machine’s")
            XCTAssertTrue(shell.cloudJournalCenter.copies.departed.isEmpty, "old news once it stopped")
            XCTAssertNil(shell.cloudJournalCenter.retiring.first)
            shell.cloudJournalCenter.copies.server = nil
            settle(harness)
            XCTAssertEqual(cloud.removals, [], "a machine goes on from it")
            XCTAssertEqual(shell.cloudCopies(on: Self.server).toRemove, 0)
            shell.cloudJournalCenter.copies.server = Self.server
            shell.saveState()
            XCTAssertEqual(Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudTask, task.cloudTask)

            let machine = try rolloutFolder()
            try write("one\ntwo from the phone\n", to: "notes.md", in: machine)
            try write("theirs\n", to: "clash.md", in: machine)
            let theirs = [said("one"), said("from the phone")].joined(separator: "\n") + "\n"
            cloud.returned = ["id": session, "transcript": theirs, "memory": [:],
                              "code": ["kind": "folder", "archive": try CloudSnapshot.archive(machine).base64EncodedString()]]
            let worker = AgentStandIn()
            defer { worker.remove() }
            harness.restartedAgent = worker.command()
            task.cloudAside.code = ["nirux/aside/earlier"]
            shell.resumeHere(task)
            harness.waitUntil("the ignored file in its way") { shell.cloudMoves[task.id] == nil }
            XCTAssertEqual(task.cloudTask?.failure, CloudSnapshot.changedHere.localizedDescription)
            XCTAssertEqual(text(folder.appendingPathComponent("clash.md")), "mine\n")
            try FileManager.default.removeItem(at: folder.appendingPathComponent("clash.md"))
            try write("here since\n", to: "here.md", in: folder)
            shell.resumeHere(task)
            harness.waitUntil("the session back") { task.cloudTask == nil && shell.cloudMoves[task.id] == nil }
            let project = CloudTask.claudeProjectFolder(cwd: task.cwd, home: harness.home)
            XCTAssertEqual(text(project.appendingPathComponent(session + ".jsonl")), theirs)
            XCTAssertEqual(text(folder.appendingPathComponent("notes.md")), "one\ntwo from the phone\n")
            XCTAssertNil(text(folder.appendingPathComponent("here.md")))
            XCTAssertTrue(try XCTUnwrap(harness.terminalRestarts.last).contains("--resume"))

            let aside = task.cloudAside, conversation = try XCTUnwrap(aside.conversations.first)
            XCTAssertEqual(aside.code.first, "nirux/aside/earlier", "not seen yet")
            XCTAssertEqual(aside.code.dropFirst().map { text(URL(fileURLWithPath: $0).appendingPathComponent("here.md")) }, ["here\n", "here since\n"])
            XCTAssertTrue(text(project.appendingPathComponent(conversation + ".jsonl"))?.contains(#""content":"two""#) == true)
            shell.saveState()
            XCTAssertEqual(Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudAside, aside)
            let journal = task.cloudJournal
            task.cloudJournal = nil
            XCTAssertEqual(shell.cloudAsideLine(task)?.action, "Show It…", "even once its space isn’t shared")
            task.cloudJournal = journal
            let index = try XCTUnwrap(shell.workspaces.firstIndex { $0 === task }), snapshot = harness.shownReading()
            let working = ColumnInfo(
                index: 0, processName: "claude", abbreviatedCwd: nil, isFocused: true, isWebView: false, webTitle: nil, terminalTitle: nil,
                agentStatus: .working, isEditor: false, editorFileName: nil
            )
            let rows = [[], [working]].map { shell.sidebarWorkspaceInfo(at: index, columns: $0, isActive: true, parentTitle: nil, snapshot: snapshot) }
            XCTAssertEqual(rows.map(\.cloud?.action), ["Show It…", nil], "what Claude does comes first")
            XCTAssertEqual(rows[1].rowSummary.mark, .working)
            shell.resumeHere(task)
            XCTAssertTrue(try XCTUnwrap(harness.alertDetails.last).contains("claude --resume \(conversation)"))
            XCTAssertNil(shell.cloudAsideLine(task), "seen")

            harness.waitUntil("Claude back in the terminal") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
            try end(said("three"))
            sync(harness, until: "the next copy") { task.cloudJournal?.copy.number == 3 }
            XCTAssertEqual(cloud.sentCopies.last?["after"] as? Int, 2)
            XCTAssertEqual(cloud.sentCopies.last?.value(forKeyPath: "session.transcript.from") as? Int, theirs.utf8.count, "a delta to the machine’s")
            XCTAssertEqual(cloud.started.count, 1, "the same task goes on")
            XCTAssertNil(task.cloudTask)
            sync(harness, until: "a phone writing to it again") { task.cloudJournal?.conversation?.session == session }
        }
    }

    /// As above for the two other agents. What tells a session left is Claude's to test.
    func testACodexOrAntigravitySessionComesBackIntoItsOwnCLI() throws {
        for (agent, resume) in [(CodingAgent.codex, "codex resume"), (.agy, "agy --conversation")] {
            let printer = AgentPrinter(folder: try temporaryFolder("nirux-returned")), command = try printer.command(named: agent.rawValue)
            try withTask(agent, workerCommand: { _ in command }) { harness, task, cloud, worker in
                let shell = harness.shell, folder = URL(fileURLWithPath: task.cwd), session = UUID().uuidString.lowercased()
                let codexHome = harness.home + "/.codex-work"
                let kept = CloudConversation(agent: agent, cwd: task.cwd, home: harness.home, environment: ["CODEX_HOME": codexHome])
                shell.changeSpaceDefaults(spaceID: task.profileID) { $0.environment = [.init(name: "CODEX_HOME", value: codexHome)] }
                func conversation(_ words: String...) throws -> NiruxCloud.Session {
                    let transcript = try agent == .agy ? ConversationFiles.packed(session, words) : ConversationFiles.rollout(session, words)
                    return .init(id: session, transcript: transcript, memory: [:], archive: nil)
                }
                func say(_ said: NiruxCloud.Session) throws { for write in try kept.writes(said, as: session, sent: [:]) { try write.install() } }
                /// What each conversation here says, the machine's first.
                @MainActor func words() throws -> [String] {
                    guard agent == .codex else {
                        let folder = AgyConversation.folder(home: harness.home)
                        return try ([session] + task.cloudAside.conversations).map { try ConversationFiles.steps(folder.appendingPathComponent($0 + ".db")).joined(separator: ", ") }
                    }
                    let root = URL(fileURLWithPath: codexHome + "/sessions")
                    return try ([XCTUnwrap(task.cloudJournal?.copy.left?.local)] + task.cloudAside.conversations).map { id in
                        let file = try XCTUnwrap(AgentConversationFile.rollout(of: id, under: root))
                        return ["Here", "Since", "On the machine"].filter { (try? String(contentsOf: file, encoding: .utf8).contains($0)) == true }.joined(separator: ", ")
                    }
                }
                shell.cloudJournalCenter.retryDelay = 0
                var record = AgentSessionRecord(schemaVersion: 1, agent: agent, sessionID: session,
                                                startedAt: 1, lastStartAt: 1, lastActivityAt: 1, status: .idle, hasConversation: true)
                record.agentModel = "chosen-model"
                shell.sessionLedger.importSession(record, spaceID: task.profileID)
                (cloud.keepsAgyThreads, cloud.copies) = (true, (1, "mac", "mac"))
                try show(task, true)
                sync(harness, until: "its thread") { task.cloudJournal?.line.taskID != nil }
                let copied = try conversation("Here")
                task.cloudJournal?.copy = .init(number: 1, left: .init(
                    held: try kept.held(copied), code: .init(commit: nil, head: nil, content: try CloudSnapshot.digest(of: folder)), notes: [:]
                ))
                try say(conversation("Here", "Since"))

                let pty = try XCTUnwrap(task.columns.first?.pty), front = try XCTUnwrap(pty.foregroundProcess(snapshot: harness.shownReading()))
                pty.sendRaw("half a prompt")
                harness.waitUntil("the draft") { pty.hasPromptDraft }
                cloud.copies = (2, "machine", "cloud")
                shell.hearDeparture(of: try XCTUnwrap(task.cloudJournal?.line.key))
                sync(harness, until: "why it waits") { shell.cloudCopyLine(task)?.detail == "Quit \(agent.name) here: words may be at its prompt" }
                XCTAssertEqual(harness.terminalRestarts, [])
                pty.sendRaw("\r")
                for state in ["working", "idle"] {
                    try printer.say(AgentPrinter.status("state=\(state)" + (agent == .agy ? ":app=antigravity" : ":app=codex")))
                    harness.waitUntil("it says \(state)") { pty.programStatus(of: front)?.state.rawValue == state }
                }
                sync(harness, until: "it stopped here") { task.cloudTask?.departure != nil && shell.cloudMoves[task.id] == nil }
                harness.waitUntil("it is gone") { pty.foregroundProcess(snapshot: harness.shownReading())?.name != agent.rawValue }
                XCTAssertTrue(shell.cloudLine(task)?.explanation?.contains("Its \(agent.name) stopped here") == true)
                shell.saveState()
                XCTAssertEqual(Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudTask, task.cloudTask)

                // As in a window that isn't Nirux's.
                let open = agent == .agy ? AgyConversation.folder(home: harness.home).appendingPathComponent(session + ".db")
                    : try XCTUnwrap(AgentConversationFile.rollout(of: session, under: URL(fileURLWithPath: codexHome + "/sessions")))
                let holder = try ConversationFiles.hold(open)
                addTeardownBlock { kill(holder, SIGKILL) }
                shell.resumeHere(task)
                harness.waitUntil("why it can't come back yet") { shell.cloudMoves[task.id] == nil }
                let row = shell.cloudLine(task)
                XCTAssertEqual(row?.headline, "Couldn’t come back")
                XCTAssertEqual(row?.detail, "\(agent.name) still has this conversation open (process \(holder)). Quit it, then try again.")
                XCTAssertEqual(cloud.copies?.owner, "cloud", "the session goes on on the server, asked nothing")
                kill(holder, SIGKILL)
                harness.waitUntil("it quit") { OpenFiles.holders(of: open.path).isEmpty }

                let machine = try rolloutFolder(), theirs = try conversation("Here", "On the machine")
                try Data("theirs\n".utf8).write(to: machine.appendingPathComponent("notes.md"))
                cloud.returned = ["id": session, "transcript": theirs.transcript, "memory": [:],
                                  "code": ["kind": "folder", "archive": try CloudSnapshot.archive(machine).base64EncodedString()]]
                let id = try kept.id(of: theirs, over: session)
                (record.sessionID, record.lastActivityAt) = (UUID().uuidString.lowercased(), 2)
                (record.workspaceID, record.agentUUID) = (task.id, task.columns.first?.agentUUID)
                shell.sessionLedger.importSession(record, spaceID: task.profileID)
                task.wake = AgentWake(at: Date().timeIntervalSince1970 + 3_600, reason: "look again", cli: .codex)
                task.wake?.callerThread = .session(session)
                harness.restartedAgent = worker.command(named: agent.rawValue, arguments: [agent == .agy ? "--conversation" : "resume", id])
                shell.resumeHere(task)
                harness.waitUntil("the session back") { shell.cloudMoves[task.id] == nil }
                XCTAssertNil(task.cloudTask, task.cloudTask?.failure ?? "")
                XCTAssertTrue(try XCTUnwrap(harness.terminalRestarts.last).contains(id))
                XCTAssertTrue(try XCTUnwrap(harness.terminalRestarts.last).hasPrefix("command \(agent.rawValue) "))
                XCTAssertTrue(try XCTUnwrap(harness.terminalRestarts.last).contains("chosen-model"), "on the model it ran on")
                XCTAssertEqual(try words(), ["Here, On the machine", "Here, Since"])
                harness.waitUntil("its CLI in front") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == agent.rawValue }
                let latest = shell.previousSession(of: task, agentUUID: try XCTUnwrap(task.columns.first?.agentUUID), agent: agent)
                XCTAssertEqual(latest?.sessionID, id, "the one it leaves from next, even with no turn here")
                XCTAssertEqual(latest?.agentModel, "chosen-model")
                XCTAssertEqual(task.wake?.callerThread, .session(id), "it wakes where it goes on")
                shell.saveState()
                let saved = try XCTUnwrap(Persistence.load()?.workspaces.first { $0.id == task.id }?.columns.first)
                XCTAssertEqual(agent == .agy ? saved.agySessionID : saved.codexSessionID, id, "a relaunch finds it before its next turn")
                XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("notes.md"), encoding: .utf8), "theirs\n")
                XCTAssertEqual(task.cloudJournal?.copy.left?.held, try kept.held(theirs), "the next copy follows the machine's")
                let aside = try XCTUnwrap(task.cloudAside.conversations.first)
                shell.resumeHere(task)
                XCTAssertTrue(try XCTUnwrap(harness.alertDetails.last).contains("\(resume) \(aside)"))

                harness.restartedAgent = ":"
                cloud.copies = (3, "machine", "cloud")
                shell.hearDeparture(of: try XCTUnwrap(task.cloudJournal?.line.key))
                sync(harness, until: "it left again") { task.cloudTask?.departure != nil && shell.cloudMoves[task.id] == nil }
                XCTAssertEqual(task.cloudTask?.sessionID, id, "the one it was here")

                task.cloudTask?.sessionID = UUID().uuidString.lowercased() // never written here
                task.cloudTask?.departure?.conversation = nil
                cloud.taskDeleted = true
                shell.resumeHere(task)
                harness.waitUntil("the server’s answer") { shell.cloudMoves[task.id] == nil }
                XCTAssertEqual(shell.cloudLine(task)?.action, "Restart \(agent.name)", task.cloudTask?.failure ?? "")
                XCTAssertEqual(task.cloudTask?.sessionID, id, "the one this Mac has")

                let other = UUID().uuidString.lowercased()
                task.cloudTask?.sessionID = other
                task.cloudTask?.departure?.conversation = other
                task.cloudTask?.departure?.aside = CloudAside(conversations: [other], agent: agent)
                harness.restartedAgent = worker.command(named: agent.rawValue, arguments: [agent == .agy ? "--conversation" : "resume", other])
                shell.resumeHere(task)
                harness.waitUntil("the session here") { shell.cloudMoves[task.id] == nil }
                XCTAssertNil(task.cloudTask, task.cloudTask?.failure ?? "")
                XCTAssertNil(shell.cloudAsideLine(task), "nothing but the one that runs")
                XCTAssertEqual(task.wake?.callerThread, .session(id), "it isn’t the thread that asked")
            }
        }
    }

    func testAnAntigravitySessionThatLeftComesBackOnceClaudeTookItsTerminal() throws {
        try withTask(.agy, workerCommand: { $0.command(named: "agy") }) { harness, task, cloud, worker in
            let shell = harness.shell, pty = try XCTUnwrap(task.columns.first?.pty), session = UUID().uuidString.lowercased()
            (cloud.version, cloud.keepsAgyThreads, cloud.direct, cloud.copies) = (7, true, true, (2, "machine", "cloud"))
            try show(task, true)
            sync(harness, until: "its thread") { task.cloudJournal?.line.taskID != nil && task.cloudJournal?.questionOwner != nil }
            let other = UUID().uuidString
            var earlier = AgentSessionRecord(schemaVersion: 1, agent: .agy, sessionID: UUID().uuidString.lowercased(),
                                             startedAt: 1, lastStartAt: 1, lastActivityAt: 1, status: .idle, hasConversation: true)
            (earlier.workspaceID, earlier.agentUUID) = (task.id, other)
            shell.sessionLedger.importSession(earlier, spaceID: task.profileID)
            task.addColumn(agentUUID: other)
            task.cloudJournal?.copy = .init(number: 1, left: .init(
                held: .init(session: session, bytes: 0, digest: Data()), code: .init(commit: nil, head: nil, content: ""), notes: [:]
            ))
            kill(try XCTUnwrap(pty.foregroundProcess(snapshot: harness.shownReading())).instance.pid, SIGKILL)
            harness.waitUntil("the shell in front") { pty.foregroundProcess(snapshot: harness.shownReading()).map { Shell.isShell($0.name) } == true }
            pty.sendRaw("(" + worker.command(named: "claude") + ")\r")
            harness.waitUntil("Claude in front") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
            sync(harness, until: "it is known to have left") { task.cloudTask?.departure != nil && shell.cloudMoves[task.id] == nil }
            XCTAssertEqual(task.cloudTask?.sessionID, session)
            XCTAssertNil(task.cloudTask?.departure?.conversation, "the one of the other terminal is over")
            XCTAssertEqual(harness.terminalRestarts, [], "Claude is the user's")
        }
    }

    /// The switch's yes named Claude: the others are asked about once, at the first turn's end that would leave one.
    func testCodexAndAntigravitySessionsLeaveCopiesOnceAYesNamedThem() throws {
        for agent in [CodingAgent.codex, .agy] {
            try withFollowedSession(of: agent) { harness, task, cloud, kept, end in
                let shell = harness.shell, copies = shell.cloudJournalCenter.copies
                copies.server = Self.server
                try end("one")
                sync(harness, until: "the question") { shell.copiesOffer != nil }
                let card = try XCTUnwrap(shell.copiesOffer?.card)
                XCTAssertTrue(card.text.hasPrefix("Copies for Codex and Antigravity too?"), card.text)
                settle(harness)
                XCTAssertEqual(cloud.sentCopies, [], "no answer yet")
                XCTAssertIdentical(shell.copiesOffer?.card, card, "one question")

                card.primaryButton.performClick(nil)
                XCTAssertNil(shell.copiesOffer)
                XCTAssertEqual(Persistence.load()?.settings?.copiesAnswers, ["codex": true, "agy": true])
                for number in 1...2 {
                    if number == 2 { try end("two") }
                    sync(harness, until: "copy \(number)") { task.cloudJournal?.copy.number == number }
                    let sent = try XCTUnwrap(cloud.sentCopies.last?["session"] as? NSDictionary)
                    XCTAssertEqual(sent["memory"] as? [String: String], [:])
                    XCTAssertEqual(sent.value(forKeyPath: "transcript.from") as? Int, number == 1 || agent == .agy ? 0 : cloud.copiedAt.first)
                    let back = NiruxCloud.Session(id: try XCTUnwrap(sent["id"] as? String), transcript: cloud.copiedText, memory: [:], archive: nil)
                    XCTAssertEqual(try kept.held(back), task.cloudJournal?.copy.left?.held)
                    XCTAssertEqual(try kept.setAside(back.id, since: [kept.held(back)], alsoIn: nil), [], "it holds all that was said here")
                    settle(harness)
                    XCTAssertEqual(cloud.sentCopies.count, number, "once per turn")
                }

                let pty = try XCTUnwrap(task.columns.first?.pty)
                var tries = 0
                cloud.onRead = {
                    guard copies.leaving != nil else { return }
                    tries += 1
                    if tries == 1 { pty.sendRaw("\r") }
                }
                try end("three")
                sync(harness, until: "copy 3") { task.cloudJournal?.copy.number == 3 }
                XCTAssertGreaterThan(tries, 1, "a prompt sent during the first may be in it")

                copies.server = nil
                sync(harness, until: "the copy removed") { task.cloudJournal?.copy.oldest == nil }
                XCTAssertEqual(cloud.removals, ["number=3"])
            }
        }
    }

    /// After `/resume`, only a hook says which conversation a turn was in: without one, the conversation Nirux knows leaves what it got.
    func testAnAntigravityTurnNoHookNamesLeavesOnlyWhatItsKnownConversationGot() throws {
        try withFollowedSession(of: .agy) { harness, task, cloud, kept, end in
            let shell = harness.shell, copies = shell.cloudJournalCenter.copies
            let column = try XCTUnwrap(task.columns.first), pty = try XCTUnwrap(column.pty)
            let front = try XCTUnwrap(pty.foregroundProcess(snapshot: harness.shownReading())).instance
            (copies.server, copies.answers) = (Self.server, ["agy": true])
            @MainActor func write(in conversation: String) throws {
                let transcript = URL(fileURLWithPath: shell.agyTranscript(of: conversation))
                try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
                try AgyTranscript.file([AgyTranscript.typed("Go on")]).write(to: transcript)
            }
            /// Ends a turn that no hook names, and tells when it ran.
            @MainActor func turn(_ state: AgentProgramStatus.State, in conversation: String? = nil) throws -> TimeInterval {
                _ = pty.applyProgramStatus(.init(state: .working, kind: nil, message: nil, agent: .agy), from: front, isUserFocused: false)
                let ran = Date().timeIntervalSince1970
                if let conversation { try write(in: conversation) }
                _ = pty.applyProgramStatus(.init(state: state, kind: nil, message: nil, agent: .agy), from: front, isUserFocused: false)
                return ran
            }
            @MainActor func sent() -> [String?] { cloud.sentCopies.map { $0.value(forKeyPath: "session.id") as? String } }

            try end("one")
            sync(harness, until: "its copy") { task.cloudJournal?.copy.number == 1 }
            let first = try XCTUnwrap(sent().first ?? nil), resumed = UUID().uuidString.lowercased()
            _ = try turn(.idle, in: first)
            _ = try turn(.done)
            sync(harness, until: "the copy of a turn stopped with Esc, a !command after it") { task.cloudJournal?.copy.number == 2 }

            let there = NiruxCloud.Session(id: resumed, transcript: try ConversationFiles.packed(resumed, ["two"]), memory: [:], archive: nil)
            for write in try kept.writes(there, as: resumed, sent: [:]) { try write.install() }
            shell.sideEffects.wallNow = { Date().addingTimeInterval(11) }
            for (state, conversation) in [(AgentProgramStatus.State.idle, resumed), (.done, nil)] {
                _ = try turn(state, in: conversation)
                settle(harness)
                XCTAssertEqual(sent(), [first, first], conversation.map { "stopped in \($0)" } ?? "a !command writes nothing")
            }
            let ran = try turn(.done, in: resumed)
            try write(in: first)
            sync(harness, until: "the copy of what the first got in the background") { task.cloudJournal?.copy.number == 3 }
            try report(.agy, Self.agyStop(in: resumed), at: ran, from: front, of: column, in: shell)
            sync(harness, until: "the copy of the resumed one, its hook read late") { task.cloudJournal?.copy.number == 4 }
            XCTAssertEqual(sent(), [first, first, first, resumed])
            XCTAssertNil(shell.toast)
        }
    }

    func testNotNowKeepsCopiesToClaudeAndIsNeverAskedAgain() throws {
        try withFollowedSession(of: .agy) { harness, task, cloud, _, end in
            let shell = harness.shell, copies = shell.cloudJournalCenter.copies
            cloud.otherCopies = ["agyCopiesV1"]
            copies.server = Self.server
            try end("one")
            sync(harness, until: "the question") { shell.copiesOffer != nil }
            shell.copiesOffer?.card.secondaryButton.performClick(nil)
            XCTAssertNil(shell.copiesOffer)
            shell.restoreCloudJournals(from: Persistence.load())
            copies.server = Self.server
            try end("two")
            settle(harness)
            XCTAssertNil(shell.copiesOffer)
            XCTAssertEqual(cloud.sentCopies, [])
            XCTAssertEqual(copies.setting(for: Self.server), .init(isOn: true, covered: [.claude], unasked: [], declined: [.agy]))
        }
    }

    func testASessionThatCantLeaveACopySaysWhy() throws {
        try withFollowedSession(of: .agy) { harness, task, cloud, _, end in
            harness.shell.cloudJournalCenter.copies.server = Self.server
            harness.shell.cloudJournalCenter.copies.answers = ["agy": true]
            harness.shell.sideEffects.cloudArchiveLimit = 400
            try end("one")
            sync(harness, until: "why") { harness.shell.toast?.message.contains("The conversation is too long to send") == true }
            XCTAssertEqual(cloud.sentCopies, [])
        }
        try withFollowedSession(of: .agy, hooked: false) { harness, task, cloud, _, end in
            let shell = harness.shell, copies = shell.cloudJournalCenter.copies
            copies.server = Self.server
            copies.answers = ["agy": true]
            try end("one")
            sync(harness, until: "a server that takes its copies") { task.cloudJournal?.line.taskID != nil && copies.leaves(.agy, on: Self.server) }
            settle(harness)
            XCTAssertNil(shell.toast, "its hook may still come")
            shell.sideEffects.wallNow = { Date().addingTimeInterval(11) }
            sync(harness, until: "why") { shell.toast?.message.contains("unless Nirux’s hook is off there") == true }
            XCTAssertEqual(cloud.sentCopies, [])
        }
        try withTask(.codex, workerCommand: { $0.command(named: "codex") }) { harness, task, cloud, _ in
            let pty = try XCTUnwrap(task.columns.first?.pty)
            pty.noteCodexStatus(.init(state: .done, kind: nil, message: nil, agent: .codex), from: pty.foregroundProcess(snapshot: harness.shownReading())?.instance)
            (cloud.copies, cloud.otherCopies) = ((0, "mac", "mac"), ["codexCopiesV1"])
            harness.shell.cloudJournalCenter.copies.server = Self.server
            harness.shell.cloudJournalCenter.copies.answers = ["codex": true]
            try show(task, true)
            sync(harness, until: "why") { harness.shell.toast?.message.contains("its Codex was started without a message") == true }
        }
        try withFollowedSession(of: .codex) { harness, task, cloud, _, end in
            let shell = harness.shell, column = try XCTUnwrap(task.columns.first), pty = try XCTUnwrap(column.pty)
            let front = try XCTUnwrap(pty.foregroundProcess(snapshot: harness.shownReading())).instance
            shell.cloudJournalCenter.copies.server = Self.server
            shell.cloudJournalCenter.copies.answers = ["codex": true]
            try end("one")
            sync(harness, until: "its copy") { task.cloudJournal?.copy.number == 1 }
            for state in [AgentProgramStatus.State.working, .done] {
                pty.noteCodexStatus(.init(state: state, kind: nil, message: nil, agent: .codex), from: front)
            }
            try report(.codex, [
                "type": "agent-turn-complete", "thread-id": UUID().uuidString.lowercased(), "input-messages": ["Something else"]
            ], from: front, of: column, in: shell)
            settle(harness)
            XCTAssertNil(shell.toast, "its own conversation’s end may still come")
            shell.sideEffects.wallNow = { Date().addingTimeInterval(11) }
            sync(harness, until: "why") { shell.toast?.message.contains("it was in another Codex conversation") == true }
            XCTAssertEqual(cloud.sentCopies.count, 1)
        }
    }

    /// An older CLI than the machine's may refuse the conversation: it ends at once, and its terminal says why.
    func testACLIThatEndsAtOnceOnceBackSaysSoOnItsRow() throws {
        try withCopiedTask(direct: true) { harness, task, cloud, _, end in
            let shell = harness.shell, column = try XCTUnwrap(task.columns.first), session = try XCTUnwrap(column.agentUUID)
            shell.cloudJournalCenter.copies.server = Self.server
            try end("one")
            sync(harness, until: "a copy") { task.cloudJournal?.copy.number == 1 }
            cloud.copies = (2, "machine", "cloud")
            try end("two")
            sync(harness, until: "it stopped here") { task.cloudTask?.departure != nil && shell.cloudMoves[task.id] == nil }
            let machine = try rolloutFolder()
            cloud.returned = ["id": session, "transcript": "theirs\n", "memory": [:],
                              "code": ["kind": "folder", "archive": try CloudSnapshot.archive(machine).base64EncodedString()]]
            harness.restartedAgent = "echo 'made by a newer version'; false"
            shell.resumeHere(task)
            harness.waitUntil("its row says so") { column.shellLaunch?.didNotStart == true }
            XCTAssertNil(task.cloudTask, "its files and conversation are here")
            XCTAssertEqual(harness.terminalRestarts.count, 2, "tried once")
            XCTAssertTrue(try XCTUnwrap(column.shellLaunch?.command).contains(session), "Start again tries the same conversation")
        }
    }

    func testAPollThatSaysTheSessionLeftTakesNoMessage() throws {
        try withCopiedTask(direct: true) { harness, task, cloud, _, end in
            harness.shell.cloudJournalCenter.copies.server = Self.server
            try end("one")
            sync(harness, until: "a copy and an open conversation") { task.cloudJournal?.copy.number == 1 && cloud.offered != nil }
            cloud.copies = (1, "mac", "cloud")
            cloud.directText = "Check again"
            sync(harness, until: "Claude stopped here") { task.cloudTask?.departure != nil && harness.shell.cloudMoves[task.id] == nil }
            XCTAssertEqual(cloud.takes, 0)
            XCTAssertEqual(cloud.sentCopies.count, 1)
        }
    }

    /// Typed words are the user's: Claude goes on until they are gone.
    func testTypedWordsKeepClaudeAndAQuitWhileItStopsLeavesALineThatSpeaks() throws {
        try withCopiedTask(direct: true) { harness, task, cloud, _, end in
            let shell = harness.shell, pty = try XCTUnwrap(task.columns.first?.pty)
            shell.cloudJournalCenter.copies.server = Self.server
            try end("one")
            sync(harness, until: "a copy") { task.cloudJournal?.copy.number == 1 }
            pty.sendRaw("half a prompt")
            harness.waitUntil("the draft") { pty.hasPromptDraft }

            cloud.copies = (1, "mac", "cloud")
            sync(harness, until: "why it waits") { shell.cloudCopyLine(task)?.detail == "Claude stops here once its prompt is empty" }
            settle(harness)
            XCTAssertNil(task.cloudTask)
            XCTAssertEqual(harness.terminalRestarts, [])

            let line = try XCTUnwrap(task.cloudJournal?.line)
            task.cloudJournal?.line = line.after(.lost)
            var saved: PersistedWorkspace?
            let restart = shell.sideEffects.restartTaskTerminal
            shell.sideEffects.restartTaskTerminal = { column, command, canStop, starts in
                saved = Persistence.load()?.workspaces.first { $0.id == task.id }
                restart(column, command, canStop, starts)
            }
            try RecordedClaudeScreen.named("narrow 28").show(on: pty)
            XCTAssertTrue(pty.hasPromptDraft, "deleted, not sent")
            sync(harness, until: "Claude stopped here") { task.cloudTask?.departure != nil && shell.cloudMoves[task.id] == nil }
            XCTAssertNotNil(saved?.cloudTask?.departure)
            XCTAssertEqual(saved?.cloudJournal?.line.isLost, false)
            XCTAssertEqual(saved?.cloudJournal?.line.taskID, "task_synthetic1")
            XCTAssertEqual(harness.terminalRestarts.count, 1)
            XCTAssertNil(shell.cloudCopyLine(task))
        }
    }

    /// With no Claude to poll, a refused write tells: the server is asked, again when it doesn't answer.
    func testAProgramThatFollowedClaudeInItsTerminalStaysAndCanBeStopped() throws {
        try withCopiedTask(direct: true) { harness, task, cloud, _, end in
            let shell = harness.shell, column = try XCTUnwrap(task.columns.first), pty = try XCTUnwrap(column.pty)
            shell.cloudJournalCenter.copies.server = Self.server
            try end("one")
            sync(harness, until: "a copy") { task.cloudJournal?.copy.number == 1 }
            XCTAssertEqual(kill(try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance.pid, SIGTERM), 0)
            harness.waitUntil("Claude gone") { pty.foregroundProcess(snapshot: harness.shownReading())?.name != "claude" }
            pty.sendRaw("/bin/sleep 600\n")
            harness.waitUntil("its server") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "sleep" }
            cloud.copies = (2, "machine", "mac")
            cloud.pollFailures = 1
            let line = try XCTUnwrap(task.cloudJournal?.line)
            task.cloudJournal?.line = line.after(.lost)
            sync(harness, until: "the session elsewhere") { task.cloudTask?.departure != nil && shell.cloudMoves[task.id] == nil }
            XCTAssertEqual(cloud.pollFailures, 0)
            XCTAssertEqual(harness.terminalRestarts, [])
            XCTAssertEqual(pty.foregroundProcess(snapshot: harness.shownReading())?.name, "sleep")
            shell.updateSidebar(snapshot: harness.shownReading())
            XCTAssertNil(column.cloudOverlay, "Ctrl-C still reaches it")

            @MainActor func refused(_ words: String) {
                shell.resumeHere(task)
                harness.waitUntil(words) { shell.cloudMoves[task.id] == nil }
                XCTAssertTrue(task.cloudTask?.failure?.contains(words) == true, task.cloudTask?.failure ?? "no failure")
            }
            refused("sleep runs in this session’s terminal")
            XCTAssertEqual(kill(try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance.pid, SIGTERM), 0)
            sync(harness, until: "the cover back") { column.cloudOverlay != nil }
            let claude = AgentStandIn()
            defer { claude.remove() }
            try run(claude.command(), as: .claude, in: column, harness)
            sync(harness, until: "a Claude started there within reach") { column.cloudOverlay == nil }
            refused("Claude Code runs in this session’s terminal")
            XCTAssertEqual(kill(try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance.pid, SIGKILL), 0)
            harness.waitUntil("it left") { pty.foregroundProcess(snapshot: harness.shownReading())?.name != "claude" }

            _ = try BoardConfigSuggestionsTests.git(["init", "--quiet", "--initial-branch=other", "."], at: task.cwd)
            let online = try XCTUnwrap(task.cloudTask), left = try XCTUnwrap(online.departure?.left)
            let code = CloudSnapshot.Taken(commit: nil, head: "a1", content: "a2", localBranch: "refs/heads/fix/csv")
            task.cloudTask?.departure = .init(left: .init(held: left.held, code: code, notes: [:]))
            refused("is on the branch fix/csv")
            XCTAssertFalse(cloud.requests.contains { $0.hasSuffix("/request") }, "the machine goes on")
        }
    }

    func testAnyTerminalOfTheTaskTakesTheSessionBackOnceItsOwnIsClosed() throws {
        try withCopiedTask(direct: true) { harness, task, cloud, _, end in
            let shell = harness.shell
            shell.cloudJournalCenter.copies.server = Self.server
            try end("one")
            sync(harness, until: "a copy") { task.cloudJournal?.copy.number == 1 }
            for _ in 0..<2 { task.addColumn(agentUUID: UUID().uuidString) }
            task.closeColumn(at: 0)
            harness.waitUntil("its terminal closed") { task.openColumns.count == 2 }
            let codex = AgentStandIn()
            defer { codex.remove() }
            try run(codex.command(named: "codex", launchPrompt: "Review"), as: .codex, in: task.openColumns[0], harness)
            let line = try XCTUnwrap(task.cloudJournal?.line)
            task.cloudJournal?.line = line.after(.lost)
            cloud.copies = (1, "mac", "cloud")
            sync(harness, until: "the session elsewhere") { task.cloudTask?.departure != nil && shell.cloudMoves[task.id] == nil }
            XCTAssertEqual(task.cloudTask?.workerID, task.openColumns.last?.agentUUID, "never another agent’s")
            XCTAssertEqual(harness.terminalRestarts, [])
            XCTAssertNil(shell.cloudCopyLine(task))
            XCTAssertEqual(shell.cloudLine(task)?.action, "Resume Here")
        }
    }

    private func run(_ command: String, as agent: CodingAgent, in column: ColumnState, _ harness: UIFlowHarness) throws {
        let pty = try XCTUnwrap(column.pty)
        column.launch("exec /bin/zsh -fic " + command.shellQuoted, agent: agent)
        harness.waitUntil(agent.name) { pty.foregroundProcess(snapshot: harness.shownReading())?.name == agent.rawValue }
    }

    func testTheClaudeThatRunsIsTheOneStopped() throws {
        try withCopiedTask(direct: true) { harness, task, cloud, _, end in
            let shell = harness.shell, first = try XCTUnwrap(task.columns.first?.pty)
            shell.cloudJournalCenter.copies.server = Self.server
            try end("one")
            sync(harness, until: "a copy") { task.cloudJournal?.copy.number == 1 }
            XCTAssertEqual(kill(try XCTUnwrap(first.foregroundProcess(snapshot: harness.shownReading())).instance.pid, SIGKILL), 0)
            harness.waitUntil("Claude left") { first.foregroundProcess(snapshot: harness.shownReading())?.name != "claude" }
            task.addColumn(agentUUID: UUID().uuidString)
            let second = try XCTUnwrap(task.openColumns.last), claude = AgentStandIn()
            defer { claude.remove() }
            try run(claude.command(), as: .claude, in: second, harness)
            let line = try XCTUnwrap(task.cloudJournal?.line)
            task.cloudJournal?.line = line.after(.lost)
            cloud.copies = (1, "mac", "cloud")
            sync(harness, until: "Claude stopped here") { task.cloudTask?.departure != nil && shell.cloudMoves[task.id] == nil }
            XCTAssertEqual(task.cloudTask?.workerID, second.agentUUID)
            XCTAssertEqual(harness.terminalRestarts, [NiruxShellView.onlineNotice(Self.server)])
        }
    }

    func testOfTwoClaudesTheOneInTheSessionsTerminalIsStopped() throws {
        try withCopiedTask(direct: true) { harness, task, cloud, _, end in
            let shell = harness.shell, own = try XCTUnwrap(task.columns.first), pty = try XCTUnwrap(own.pty)
            shell.cloudJournalCenter.copies.server = Self.server
            try end("one")
            sync(harness, until: "a copy") { task.cloudJournal?.copy.number == 1 }
            let asked = try XCTUnwrap(pty.foregroundProcess(snapshot: harness.shownReading())).instance
            XCTAssertEqual(kill(asked.pid, SIGKILL), 0)
            harness.waitUntil("Claude left") { pty.foregroundProcess(snapshot: harness.shownReading())?.name != "claude" }
            task.addColumn(agentUUID: UUID().uuidString)
            task.moveColumn(at: 1, to: 0)
            let claudes = [AgentStandIn(), AgentStandIn()]
            defer { claudes.forEach { $0.remove() } }
            for (claude, column) in zip(claudes, task.columns) { try run(claude.command(), as: .claude, in: column, harness) }
            task.cloudJournal?.questionOwner = .init(shellPID: try XCTUnwrap(pty.shellPID), process: asked, turnEndedAt: 1)
            shell.followDeparture(of: task, snapshot: harness.shownReading())
            harness.waitUntil("Claude stopped here") { task.cloudTask?.departure != nil && shell.cloudMoves[task.id] == nil }
            XCTAssertEqual(task.cloudTask?.workerID, own.agentUUID)
            XCTAssertEqual(task.columns.first?.pty?.foregroundProcess(snapshot: harness.shownReading())?.name, "claude")
        }
    }

    func testASessionTheServerLostGoesOnFromHere() throws {
        try withCopiedTask(direct: true) { harness, task, cloud, _, end in
            let shell = harness.shell, session = try XCTUnwrap(task.columns.first?.agentUUID)
            shell.cloudJournalCenter.copies.server = Self.server
            try end("one")
            sync(harness, until: "a copy") { task.cloudJournal?.copy.number == 1 }
            cloud.copies = (1, "mac", "cloud")
            sync(harness, until: "Claude stopped here") { task.cloudTask?.departure != nil && shell.cloudMoves[task.id] == nil }

            cloud.taskDeleted = true
            shell.resumeHere(task)
            harness.waitUntil("the server’s answer") { shell.cloudMoves[task.id] == nil }
            XCTAssertEqual(shell.cloudLine(task)?.action, "Restart Claude")
            XCTAssertNil(task.cloudJournal, "another task on the server once it runs")
            let claude = AgentStandIn()
            defer { claude.remove() }
            harness.restartedAgent = claude.command()
            shell.resumeHere(task)
            harness.waitUntil("the session back") { task.cloudTask == nil && shell.cloudMoves[task.id] == nil }
            XCTAssertTrue(try XCTUnwrap(harness.terminalRestarts.last).contains("--resume '\(session)'"), harness.terminalRestarts.last ?? "")
        }
    }

    func testARefusedLineSpeaksAgainWhileItsSessionIsHere() throws {
        try withCopiedTask(direct: true) { harness, task, cloud, _, end in
            harness.shell.cloudJournalCenter.copies.server = Self.server
            try end("one")
            sync(harness, until: "a copy") { task.cloudJournal?.copy.number == 1 }
            let copies = harness.shell.cloudJournalCenter.copies, line = try XCTUnwrap(task.cloudJournal?.line)
            task.cloudJournal?.line = line.after(.lost)
            cloud.losesPolls = true
            copies.server = nil
            settle(harness)
            harness.waitUntil("no removal on its way") { copies.removals.isEmpty }
            XCTAssertEqual(cloud.removals, [], "not before it is known where the session is")
            cloud.losesPolls = false
            copies.asks = [:]
            sync(harness, until: "the server asked") { task.cloudJournal?.line.isLost == false }
            sync(harness, until: "the copy removed") { task.cloudJournal?.copy.number == 2 }
            copies.server = Self.server
            try end("two")
            sync(harness, until: "the next copy") { task.cloudJournal?.copy.number == 3 }
            XCTAssertNil(task.cloudTask)
            XCTAssertEqual(cloud.started.count, 1, "the same task goes on")
        }
    }

    func testCopiesWithoutAnAnswerKeepTheFirstAndTheLast() {
        func left(_ bytes: Int) -> CloudCopy.Left {
            .init(held: .init(session: "s", bytes: bytes, digest: Data()), code: .init(commit: nil, head: nil, content: ""), notes: [:])
        }
        var copy = CloudJournal.Copy()
        for bytes in [1] + Array(1...20) { copy.send(left(bytes)) }
        XCTAssertEqual(copy.sent.map(\.held.bytes), [1, 14, 15, 16, 17, 18, 19, 20])
        XCTAssertEqual(copy.oldest, left(1))
    }
}

/// The end of a turn is a wait any screen answers, the answer typed at
/// Claude's prompt: when it may be typed, and what closes the wait.
@MainActor
final class CloudJournalReplyFlowTests: XCTestCase {
    func testAnOverlongImageReplyLeavesTheWaitOpenForACorrection() throws {
        try withClaudeTask { harness, task, cloud, worker in
            cloud.version = 7
            let wait = try question(in: task, harness, cloud)
            let id = UUID()
            let bad = cloud.answer(String(repeating: "🌕", count: 7_601), to: wait, images: [id])
            sync(harness, until: "the Mac declines the incompatible answer") {
                harness.shell.cloudAnswerWait(task, snapshot: harness.shownReading())?.headline == "Image reply too long"
            }
            XCTAssertFalse(cloud.requests.contains { $0.contains("/images/") })
            XCTAssertFalse(cloud.entries.contains { $0.type == "wait.closed" })
            XCTAssertFalse(worker.typed.contains("🌕"))
            let correction = cloud.answer("Use the corrected answer", to: wait)
            try takes("Use the corrected answer", worker, in: task, harness)
            sync(harness, until: "only the corrected answer reaches the agent") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["by"] as? Int == correction }
                    && worker.input.contains("Use the corrected answer")
            }
            XCTAssertFalse(cloud.entries.contains { $0.type == "wait.closed" && $0.fields["by"] as? Int == bad })
            XCTAssertNil(harness.shell.cloudAnswerWait(task, snapshot: harness.shownReading()))
        }
    }

    func testAPhotoReplyReachesOnlyItsTurnWithTheDownloadedFile() throws {
        try withClaudeTask { harness, task, cloud, worker in
            cloud.version = 7
            harness.shell.cloudJournalCenter.retryDelay = 0
            let wait = try question(in: task, harness, cloud)
            let id = UUID()
            let image = Data([137, 80, 78, 71])
            let path = "/tasks/task_synthetic1/images/\(id.uuidString.lowercased())"
            XCTAssertEqual(cloud.entries.filter { $0.type == "side.speaks" }.compactMap { $0.fields["protocol"] as? Int }, [7])
            cloud.answer("/clear", to: wait, images: [id])
            let answer = cloud.answer("", to: wait, images: [id])
            sync(harness, until: "the photo is requested") { cloud.requests.contains("GET \(path)") }
            XCTAssertFalse(worker.typed.contains(id.uuidString))
            XCTAssertFalse(cloud.entries.contains { $0.type == "wait.closed" })
            let shell = harness.shell
            let key = try XCTUnwrap(task.cloudJournal?.line.key)
            let shares = shell.sideEffects.sharesTerminalInput
            shell.sideEffects.sharesTerminalInput = { _, _ in true }
            cloud.pictures[path] = image
            sync(harness, until: "the files wait for exclusive input") {
                if case .ready(answer, _) = shell.cloudJournalCenter.pictures[key] { true } else { false }
            }
            guard case .ready(_, let paths) = shell.cloudJournalCenter.pictures[key] else { return XCTFail() }
            let missing = try XCTUnwrap(paths.first)
            try FileManager.default.removeItem(at: missing)
            defer { try? FileManager.default.removeItem(at: missing.deletingLastPathComponent()) }
            let requests = cloud.requests.count
            cloud.pictures[path] = nil
            shell.sideEffects.sharesTerminalInput = shares
            sync(harness, until: "the missing attachment is requested again") {
                cloud.requests.dropFirst(requests).contains("GET \(path)")
            }
            XCTAssertFalse(worker.typed.contains(id.uuidString))
            XCTAssertFalse(cloud.entries.contains { $0.type == "wait.closed" })
            cloud.pictures[path] = image
            try takes("\(id.uuidString).png", worker, in: task, harness)
            sync(harness, until: "the photo reaches the waiting agent") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["by"] as? Int == answer }
                    && worker.input.contains("\(id.uuidString).png")
            }
            XCTAssertFalse(worker.typed.contains("/clear"))
            let file = try XCTUnwrap(worker.input.components(separatedBy: .newlines)
                .first(where: { $0.contains(id.uuidString) })?.components(separatedBy: "\u{1B}").first)
            let url = URL(fileURLWithPath: file)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            XCTAssertEqual(try Data(contentsOf: url), image)
            XCTAssertEqual(worker.input.components(separatedBy: id.uuidString).count, 2)
        }
    }

    func testQuietClaudeStopAcceptsAContinuationWithoutAskingForOne() throws {
        try withClaudeTask { harness, task, cloud, worker in
            cloud.version = 7
            let wait = try question(in: task, harness, cloud, saying: "Tests passed.")
            let digest = try cloud.digest()
            XCTAssertNil(digest.question)
            XCTAssertEqual(digest.current.map(\.id), [wait])
            cloud.answer("Continue", to: wait)
            try takes("Continue", worker, in: task, harness)
        }
    }

    func testAnAnswerFromAnyScreenIsTypedAtClaudesPrompt() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let wait = try question(in: task, harness, cloud)
            XCTAssertEqual(cloud.entries.filter { $0.type == "message" }.map { $0.fields["text"] as? String }, ["Shall I renew it?"])

            cloud.answer(" /clear", to: wait)
            cloud.answer("!rm -rf build", to: wait)
            cloud.answer("& fix the tests", to: wait)
            cloud.answer("\u{FEFF}!rm -rf build", to: wait)
            cloud.answer("＃ remember this", to: wait)
            let answer = cloud.answer("Yes, renew it", to: wait)
            try takes("Yes, renew it", worker, in: task, harness)
            XCTAssertFalse(["/clear", "rm -rf", "fix the tests", "remember this"].contains(where: worker.typed.contains), "commands never typed: \(worker.typed)")
            sync(harness, until: "its wait closed by that answer") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["wait"] as? String == wait && $0.fields["by"] as? Int == answer }
            }
            for _ in 0..<3 { harness.shell.syncCloudJournals(snapshot: harness.shownReading()) }
            XCTAssertEqual(worker.input.components(separatedBy: "Yes, renew it").count, 2, "typed once")
        }
    }

    /// A journal saved before tasks of other agents showed reads back as a
    /// Claude task's, with its question's owner.
    func testAJournalSavedBeforeCodexTasksReadsAsAClaudeTasks() throws {
        let owner = CloudJournal.QuestionOwner(shellPID: 42, process: ProcessInstance(pid: 43, startedAt: 1), turnEndedAt: 7)
        let journal = CloudJournal(server: Self.server, title: "Review invoices", agent: .codex, line: .init(key: UUID()), questionOwner: owner)
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(journal)) as? [String: Any])
        XCTAssertNotNil((saved["questionOwner"] as? [String: Any])?["claude"], "the key saves hold")
        saved["agent"] = nil
        XCTAssertNotNil(saved.removeValue(forKey: "copy"))
        let read = try JSONDecoder().decode(CloudJournal.self, from: JSONSerialization.data(withJSONObject: saved))
        XCTAssertEqual(read.agent, .claude)
        XCTAssertEqual(read.questionOwner, owner)
    }

    func testAFinalMessagesSecretsAreWithheld() throws {
        let words = "The key:\nAKIAIOSFODNN7EXAMPLE\nShall I keep it?"
        let shown = ["The key:\n[withheld: it looks like a secret]\nShall I keep it?"]
        @MainActor func messages(_ cloud: JournalCloud) -> [String] {
            cloud.entries.filter { $0.type == "message" }.compactMap { $0.fields["text"] as? String }
        }
        try withClaudeTask { harness, task, cloud, _ in
            _ = try question(in: task, harness, cloud, saying: words)
            XCTAssertEqual(messages(cloud), shown, "Claude")
        }
        let thread = UUID().uuidString
        try withCodexTask(prompt: "Ship it") { harness, task, cloud, _ in
            let shell = harness.shell
            try show(task, true)
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            AgentHookCenter.shared.onTurnSaid = { [weak shell] resolution, words, conversation in
                shell?.cloudJournalSaid(words, of: conversation, by: resolution.column, in: resolution.workspace)
            }
            let column = try XCTUnwrap(task.columns.first)
            column.onAgentAttention = { _ in }
            let codex = try XCTUnwrap(column.pty?.foregroundProcess(snapshot: ProcessSnapshot()))
            sync(harness, until: "the task on the server") { cloud.entries.contains { $0.type == "task.status" } }
            let event = try XCTUnwrap(AgentHookEvent(kind: .codex, payload: [
                "type": "agent-turn-complete", "thread-id": thread, "input-messages": ["Ship it"], "last-assistant-message": words
            ], env: ["NIRUX_AGENT_UUID": try XCTUnwrap(column.agentUUID)], now: Date().timeIntervalSince1970, emitterProcess: codex.instance))
            shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event))])
            sync(harness, until: "its message on the server") { !messages(cloud).isEmpty }
            XCTAssertEqual(messages(cloud), shown, "Codex")
        }
    }

    /// A Codex task shows as a Claude one does, its turn ends those of the
    /// conversation Nirux started it on; each answer goes into Codex's own
    /// queue, never typed, and once, whatever Codex says of it, while that
    /// Codex is in front. A Claude started in its terminal later isn't it.
    func testACodexTaskTakesItsAnswersThroughItsQueue() throws {
        let thread = UUID().uuidString
        try withCodexTask(prompt: "Ship it") { harness, task, cloud, worker in
            cloud.version = 7
            let shell = harness.shell
            try show(task, true)
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            AgentHookCenter.shared.onTurnSaid = { [weak shell] resolution, words, conversation in
                shell?.cloudJournalSaid(words, of: conversation, by: resolution.column, in: resolution.workspace)
            }
            let column = try XCTUnwrap(task.columns.first)
            column.onAgentAttention = { _ in }
            let pty = try XCTUnwrap(column.pty)
            let codex = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot()))
            var handed: [CodexQueue.Request] = []
            var outcomes: [CodexQueue.Outcome] = []
            shell.sideEffects.queueCodexMessage = { request, done in
                handed.append(request)
                done(outcomes.isEmpty ? .queued : outcomes.removeFirst())
            }
            @MainActor func says(_ state: AgentProgramStatus.State) {
                pty.onProgramStatus?(.init(state: state, kind: nil, message: nil, agent: .codex))
            }
            /// Codex says `thread`'s turn on `input` is over with `words`: the stop it waits at.
            @MainActor func completes(_ thread: String, after input: String, saying words: String) throws -> String {
                let endedAt = Date().timeIntervalSince1970
                let event = try XCTUnwrap(AgentHookEvent(kind: .codex, payload: [
                    "type": "agent-turn-complete", "thread-id": thread, "input-messages": [input], "last-assistant-message": words
                ], env: ["NIRUX_AGENT_UUID": try XCTUnwrap(column.agentUUID)], now: endedAt, emitterProcess: codex.instance))
                shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event))])
                return NiruxShellView.cloudTurnStop(endedAt)
            }
            @MainActor func opened(_ wait: String) -> Bool { cloud.entries.contains { $0.type == "wait.opened" && $0.fields["wait"] as? String == wait } }
            @MainActor func closed(_ wait: String) -> [String: Any]? { cloud.entries.first { $0.type == "wait.closed" && $0.fields["wait"] as? String == wait }?.fields }
            @MainActor func turn(saying words: String) throws -> String {
                says(.working)
                let wait = try completes(thread, after: "Go on", saying: words)
                says(.done)
                sync(harness, until: "the question \(words)") { opened(wait) }
                return wait
            }
            sync(harness, until: "the task on the server") { cloud.entries.contains { $0.type == "task.status" } }
            XCTAssertEqual(cloud.started.map(\.agent), ["codex"])

            says(.working)
            _ = try completes("title-thread", after: "Write a title for: Ship it", saying: "Fix the login page")
            let first = try completes(thread, after: "Ship it", saying: "Shall I deploy?")
            sync(harness, until: "its message on the server") { cloud.entries.contains { $0.type == "message" } }
            XCTAssertFalse(opened(first), "no question while Codex says it works")
            says(.done)
            sync(harness, until: "its question on the server") { opened(first) }
            XCTAssertEqual(cloud.entries.filter { $0.type == "message" }.map { $0.fields["text"] as? String }, ["Shall I deploy?"])
            XCTAssertEqual(try cloud.digest().question?.id, first)
            outcomes = [.refused("no such thread"), .unconfirmed]
            cloud.answer("/deploy", to: first)
            cloud.answer("Yes, deploy", to: first)
            sync(harness, until: "Codex refused the answer") { handed.count == 1 }
            let staging = cloud.answer("Deploy to staging", to: first)
            sync(harness, until: "an answer Codex didn't confirm counts as given") { closed(first)?["by"] as? Int == staging }

            // A turn ending, then answered from the phone, with Nirux in the background.
            let center = shell.cloudJournalCenter
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
            says(.working)
            let second = try completes(thread, after: "Go on", saying: "Which region?")
            harness.waitUntil("its message on the server, no heartbeat", timeout: 15) {
                center.performing.isEmpty && cloud.entries.contains { $0.type == "message" && $0.fields["text"] as? String == "Which region?" }
            }
            XCTAssertFalse(opened(second), "no question while Codex says it works")
            shell.stopStuckWatch()
            shell.startStuckWatch()
            says(.done)
            harness.waitUntil("its question on the server, before the away watch", timeout: 15) { opened(second) }
            var handOff: (@MainActor @Sendable (CodexQueue.Outcome) -> Void)?
            shell.sideEffects.queueCodexMessage = { request, done in
                handed.append(request)
                handOff = done
            }
            let region = cloud.answer("eu-west", to: second)
            harness.waitUntil("the answer handed to Codex, no heartbeat", timeout: 15) { handOff != nil && center.performing.isEmpty }
            shell.stopCloudJournalsAway()
            shell.stopStuckWatch()
            shell.startStuckWatch()
            handOff?(.queued)
            handOff = nil
            harness.waitUntil("the answer Codex queued closes the question, before the away watch", timeout: 15) { closed(second)?["by"] as? Int == region }
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            shell.stopHeartbeat()

            let third = try turn(saying: "Shall I tag it?")
            var finish: (@MainActor @Sendable (CodexQueue.Outcome) -> Void)?
            shell.sideEffects.queueCodexMessage = { request, done in
                handed.append(request)
                finish = done
            }
            let photo = UUID()
            let path = "/tasks/task_synthetic1/images/\(photo.uuidString.lowercased())"
            let pixel = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="))
            cloud.pictures[path] = pixel
            let caption = String(repeating: "界", count: NiruxCloud.Picture.maxCaption - 6) + "Tag v2"
            let tag = cloud.answer(caption, to: third, images: [photo])
            sync(harness, until: "the answer on its way") { finish != nil }
            for _ in 0..<3 { shell.syncCloudJournals(snapshot: harness.shownReading()) }
            XCTAssertEqual(shell.cloudAnswerWait(task, snapshot: harness.shownReading())?.headline, "Handing the answer from Nirux Cloud to Codex")
            let saved = try XCTUnwrap(Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudJournal)
            XCTAssertEqual(saved.pendingPaste, tag)
            XCTAssertEqual(cloud.entries.filter { $0.type == "side.speaks" }.compactMap { $0.fields["protocol"] as? Int }, [7])
            let queued = try XCTUnwrap(handed.last?.message)
            XCTAssertTrue(queued.hasSuffix(caption))
            let file = try XCTUnwrap(queued.components(separatedBy: .newlines).first { $0.hasSuffix("\(photo.uuidString).png") })
            let folder = URL(fileURLWithPath: file).deletingLastPathComponent()
            defer { try? FileManager.default.removeItem(at: folder) }
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, 0o700)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), pixel)
            XCTAssertEqual(CloudStepParser.target(of: "Read", input: ["file_path": file], cwd: task.cwd, home: nil), "[attached image]")
            shell.cloudJournalCenter.pictures.removeAll()
            task.cloudJournal = saved.relaunched
            shell.cloudJournalCenter.pasting.removeAll()
            sync(harness, until: "an answer found handed after a relaunch counts as given") { closed(third)?["by"] as? Int == tag }
            finish?(.queued)
            let decoded = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: URL(fileURLWithPath: file))))
            XCTAssertEqual(decoded.pixelsWide, 1)
            XCTAssertEqual(cloud.requests.filter { $0 == "GET \(path)" }.count, 1)
            let fourth = try turn(saying: "Saved.\n" + file)
            XCTAssertNil(try cloud.digest().question)
            XCTAssertEqual(try cloud.digest().current.map(\.id), [fourth])
            XCTAssertFalse(cloud.entries.contains { String(describing: $0.fields).contains(folder.lastPathComponent) })
            says(.working)
            says(.idle)
            sync(harness, until: "a turn started at the Mac, even one stopped at once, closes the question unanswered") { closed(fourth) != nil }
            XCTAssertNil(closed(fourth)?["by"] as? Int)
            cloud.answer("No", to: fourth)

            let paused = try turn(saying: "Shall I bump the version?")
            pty.sendRaw(Data([26]))
            harness.waitUntil("the shell has the terminal back") {
                let snapshot = ProcessSnapshot()
                return snapshot.contains(codex.instance) && pty.foregroundInstance(snapshot: snapshot)?.pid == pty.shellPID
            }
            cloud.answer("Bump it", to: paused)
            sync(harness, until: "the answer waits for Codex back in front") {
                shell.cloudAnswerWait(task, snapshot: harness.shownReading())?.detail == "Bring the original Codex to the foreground"
            }
            XCTAssertNil(shell.cloudAnswerWait(task, snapshot: harness.shownReading())?.answer, "nothing to click")
            XCTAssertEqual(handed.map(\.thread), Array(repeating: thread, count: 4))
            XCTAssertEqual(handed.map(\.message), ["Yes, deploy", "Deploy to staging", "eu-west", queued], "each once")
            XCTAssertFalse(worker.typed.contains("deploy"), "never typed")

            XCTAssertEqual(kill(codex.instance.pid, SIGKILL), 0)
            @MainActor func status() -> String? { cloud.entries.last { $0.type == "task.status" }?.fields["status"] as? String }
            sync(harness, until: "the task stopped with its Codex") { status() == "stopped" }
            pty.sendRaw("(" + worker.command(named: "claude") + ")\r")
            harness.waitUntil("a Claude in its terminal") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
            for _ in 0..<3 { shell.syncCloudJournals(snapshot: harness.shownReading()) }
            sync(harness, until: "the journal written with a Claude in front") { shell.cloudJournalCenter.performing.isEmpty }
            XCTAssertEqual(status(), "stopped", "a Claude isn't the Codex task's agent")
        }
    }

    /// The user's draft at Claude's prompt holds an answer; the prompt the
    /// user then sends leaves that turn's end, its answer never delivered.
    func testTheUsersDraftHoldsAnAnswerUntilClaudeMovesOn() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let wait = try question(in: task, harness, cloud)
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            pty.sendRaw("half a prompt")
            harness.waitUntil("the draft") { pty.hasPromptDraft }
            let answer = cloud.answer("Yes, renew it", to: wait)
            sync(harness, until: "the answer read") { task.cloudJournal?.line.runner?.toGive.map(\.seq) == [answer] }
            sync(harness, until: "a heartbeat with the answer read") { true }
            XCTAssertFalse(worker.typed.contains("Yes, renew it"), worker.typed)

            try hook(.userPromptSubmit, of: column, in: harness.shell)
            sync(harness, until: "its wait closed, nothing delivered") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["wait"] as? String == wait && $0.fields["by"] == nil }
            }
            XCTAssertFalse(worker.typed.contains("Yes, renew it"), worker.typed)
        }
    }

    /// Claude Code's offer beside its prompt would take an answer or a
    /// message from the phone: neither goes in while it is there, and the
    /// answer's row keeps Paste it, which shows the terminal first.
    func testClaudesOfferHoldsWhatThePhoneSends() throws {
        try withClaudeTask { harness, task, cloud, worker in
            cloud.version = 7
            cloud.direct = true
            let shell = harness.shell
            let pty = try showClaudesOffer(in: task, harness)
            let wait = try question(in: task, harness, cloud)
            cloud.directText = "Check my notebook"
            let polls = cloud.polls
            harness.waitUntil("its terminal quiet, its turn still the last") {
                pty.acceptsQuickAnswer(to: pty.agentLastTurnEndedAt, foreground: pty.foregroundProcess(snapshot: harness.shownReading()))
            }
            let box = try XCTUnwrap(shell.cloudJournalCenter.mail[try XCTUnwrap(task.cloudJournal).line.key])
            sync(harness, until: "the inbox read") {
                box.next = .distantPast
                return cloud.polls > polls + 1
            }
            XCTAssertEqual(cloud.takes, 0, "the message stays on the server")

            cloud.directText = nil
            let answer = cloud.answer("Renew it", to: wait)
            waitForAnswer(answer, in: task, harness)
            shell.syncCloudJournals(snapshot: harness.shownReading())
            let row = try XCTUnwrap(shell.cloudAnswerWait(task, snapshot: harness.shownReading()))
            XCTAssertEqual(row.text, "Claude’s offer holds an answer from Nirux Cloud · Paste it")
            let link = try XCTUnwrap(row.answer)
            shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0 !== task }))
            shell.pasteCloudAnswer(link)
            XCTAssertTrue(shell.activeWorkspace === task, "the click shows the offer first")
            XCTAssertEqual(task.cloudJournal?.line.runner?.toGive.first?.seq, answer)
            XCTAssertEqual(worker.typed, "")

            try RecordedClaudeScreen.named("narrow 28").show(on: pty)
            try takes("Renew it", worker, in: task, harness)
        }
    }

    /// Pasted on the offer, or on a screen Nirux takes for it, an answer
    /// stays, to paste again; the next turn closes its question as ever.
    func testAnAnswerPastedOnClaudesOfferIsKept() throws {
        for goesOn in [false, true] {
            try withClaudeTask { harness, task, cloud, worker in
                let shell = harness.shell
                let pty = try showClaudesOffer(in: task, harness)
                let wait = try question(in: task, harness, cloud)
                let answer = cloud.answer("Renew it", to: wait)
                waitForAnswer(answer, in: task, harness)
                // On screen already, the click pastes.
                shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0 === task }))
                // The offer may be gone by the end of the paste it took.
                let writer = shell.sideEffects.pasteCloudAnswer
                let box = try RecordedClaudeScreen.named("narrow 28")
                shell.sideEffects.pasteCloudAnswer = { pty, bytes, owner, done in
                    writer(pty, bytes, owner) { result, typedAt in
                        if !goesOn { box.show(on: pty) }
                        done(result, typedAt)
                    }
                }
                @MainActor func row() throws -> SidebarCloudLine { try XCTUnwrap(shell.cloudAnswerWait(task, snapshot: harness.shownReading())) }
                shell.pasteCloudAnswer(try XCTUnwrap(row().answer))
                harness.waitUntil("the paste over") { worker.typed.contains("Renew it") && shell.cloudJournalCenter.pasting.isEmpty }
                XCTAssertEqual(try row().text, goesOn ? "Claude’s offer holds an answer from Nirux Cloud · Paste it" : "Answer from Nirux Cloud waits · Paste it")
                XCTAssertEqual(task.cloudJournal?.line.runner?.toGive.first?.seq, answer)

                box.show(on: pty)
                if goesOn {
                    let next = try question(in: task, harness, cloud, saying: "And the other one?")
                    XCTAssertNotEqual(next, wait)
                    XCTAssertEqual(task.cloudJournal?.line.runner?.waits, [next])
                } else {
                    shell.pasteCloudAnswer(try XCTUnwrap(row().answer))
                    sync(harness, until: "the answer given") {
                        cloud.entries.contains { $0.type == "wait.closed" && $0.fields["by"] as? Int == answer }
                    }
                    harness.waitUntil("pasted again") { worker.typed.components(separatedBy: "Renew it").count == 3 }
                }
            }
        }
    }

    /// An answer already in the box when the offer draws stays there: no
    /// Enter, which would accept the offer, and the phone hears it wasn't given.
    /// Drawn after its Enter, the offer says nothing of the answer.
    func testAnAnswerInTheBoxWhenClaudesOfferDrawsStaysUnsent() throws {
        for isEntered in [false, true] {
            try checkOffer(drawnAfterTheEnter: isEntered)
        }
    }

    private func checkOffer(drawnAfterTheEnter isEntered: Bool) throws {
        try withClaudeTask { harness, task, cloud, worker in
            let shell = harness.shell
            let pty = try XCTUnwrap(task.columns.first?.pty)
            let offer = try RecordedClaudeScreen.named("offer narrow 28")
            let wait = try question(in: task, harness, cloud)
            if isEntered { pty.shortenPatienceAtEnter(to: 1) } else { pty.promptPatience = 1 }
            let writer = shell.sideEffects.pasteCloudAnswer
            shell.sideEffects.pasteCloudAnswer = { pty, bytes, owner, done in
                writer(pty, bytes, owner) { result, typedAt in
                    if !isEntered { offer.show(on: pty) }
                    done(result, typedAt)
                }
            }
            cloud.answer("Renew it", to: wait)
            if isEntered {
                sync(harness, until: "its Enter") { worker.input.hasSuffix("\u{1B}[201~\n") }
                offer.show(on: pty)
            }
            sync(harness, until: "pasted by itself, the offer drawn") {
                worker.typed.contains("\u{1B}[201~") && shell.cloudJournalCenter.pasting.isEmpty
            }
            XCTAssertEqual(worker.input.hasSuffix("\n"), isEntered)
            let notice = isEntered ? "may be unsent: check the prompt" : "unsent: answer Claude’s offer there, then press Enter"
            XCTAssertTrue(shell.toast?.message.contains(notice) == true, shell.toast?.message ?? "no toast")
            XCTAssertNil(shell.cloudAnswerWait(task, snapshot: harness.shownReading()))
            sync(harness, until: "closed unanswered") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["wait"] as? String == wait && $0.fields["by"] == nil }
            }
        }
    }

    /// Given only once Claude took it, whoever pressed Enter: left in its box by
    /// a key typed on the Mac, or an Enter Claude dropped, both sides hear it.
    func testAnAnswerIsGivenOnlyOnceClaudeTookIt() throws {
        let left = "The answer from Nirux Cloud is in the prompt of “Review invoices”, unsent: send it from there"
        let maybe = "The answer from Nirux Cloud may be unsent: check the prompt of “Review invoices”"
        let cases: [(key: String?, isShown: Bool, notice: String?)] = [
            ("x", true, left), ("\r", false, nil), (nil, false, nil), (nil, true, left), (nil, false, maybe)
        ]
        for (key, isShown, notice) in cases {
            let isTaken = notice == nil
            try withClaudeTask { harness, task, cloud, worker in
                let shell = harness.shell
                let pty = try XCTUnwrap(task.columns.first?.pty)
                let wait = try question(in: task, harness, cloud)
                if !isTaken { pty.shortenPatienceAtEnter(to: 0.3) }
                let writer = shell.sideEffects.pasteCloudAnswer
                shell.sideEffects.pasteCloudAnswer = { pty, bytes, owner, done in
                    writer(pty, bytes, owner) { result, typedAt in
                        if let key { pty.sendRaw(key) }
                        if isShown { pty.terminalSession.receive(WorkingClaude.screen("Renew it")) }
                        done(result, typedAt)
                    }
                }
                let answer = cloud.answer("Renew it", to: wait)
                if isTaken { try takes("Renew it", worker, in: task, harness) }
                sync(harness, until: "its question closed") { cloud.entries.contains { $0.type == "wait.closed" } }
                XCTAssertEqual(cloud.entries.last { $0.type == "wait.closed" }?.fields["by"] as? Int, isTaken ? answer : nil)
                XCTAssertEqual(shell.toast?.message, notice)
                if !isTaken { XCTAssertEqual(task.cloudJournal?.line.runner?.given, answer - 1, "not in the conversation") }
            }
        }
    }

    private func showClaudesOffer(in task: WorkspaceState, _ harness: UIFlowHarness) throws -> PtySession {
        let pty = try XCTUnwrap(task.columns.first?.pty)
        try RecordedClaudeScreen.named("offer narrow 28").show(on: pty)
        return pty
    }

    func testAPasteItLinkOnlyGivesTheAnswerShownOnThatTurn() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let shell = harness.shell
            let firstWait = try question(in: task, harness, cloud)
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            let claude = try XCTUnwrap(column.lastForegroundAgent)
            pty.sendRaw("first draft")
            let first = cloud.answer("Old answer", to: firstWait)
            waitForAnswer(first, in: task, harness)
            let journal = try XCTUnwrap(task.cloudJournal).line.key
            pty.sendRaw("\r")
            try hook(.userPromptSubmit, of: column, in: shell)
            let end = Date().timeIntervalSince1970
            try hook(.stop, of: column, in: shell, saying: "Another question?", at: end)
            let nextWait = NiruxShellView.cloudTurnStop(end)
            sync(harness, until: "the new question opens") {
                cloud.entries.contains { $0.type == "wait.opened" && $0.fields["wait"] as? String == nextWait }
            }
            pty.sendRaw("second draft")
            let second = cloud.answer("New answer", to: nextWait)
            waitForAnswer(second, in: task, harness)
            harness.waitUntil("the only hold is the draft") {
                Date().timeIntervalSince1970 - pty.lastAgentActivityAt >= AgentStatusMachine.quietBeforeQuickAnswer
                    && pty.acceptsCloudAnswer(to: end, foreground: claude, clicked: true)
            }
            shell.syncCloudJournals(snapshot: harness.shownReading())
            shell.pasteCloudAnswer(CloudAnswerLink(journal: journal, sequence: first))
            XCTAssertEqual(task.cloudJournal?.line.runner?.toGive.first?.seq, second)
            shell.pasteCloudAnswer(CloudAnswerLink(journal: journal, sequence: second))
            harness.waitUntil("the clicked answer typed") { worker.typed.contains("New answer") && shell.cloudJournalCenter.pasting.isEmpty }
            XCTAssertFalse(worker.typed.contains("Old answer"))
            XCTAssertNil(shell.toast, "a click leaves Enter to the user")
        }
    }

    func testShortcutDuringATurnNeedsAClickEvenWithNoDraft() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let shell = harness.shell
            _ = try question(in: task, harness, cloud)
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            let claude = try XCTUnwrap(column.lastForegroundAgent)
            try hook(.userPromptSubmit, of: column, in: shell)
            try hook(.permissionRequest, of: column, in: shell)
            pty.sendRaw(Data([7]))
            try hook(.stop, of: column, in: shell)
            let end = Date().timeIntervalSince1970
            try hook(.stop, of: column, in: shell, saying: "Continue?", at: end, continued: true)
            let name = NiruxShellView.cloudTurnStop(end)
            sync(harness, until: "the turn with the shortcut opens its wait") {
                cloud.entries.contains { $0.type == "wait.opened" && $0.fields["wait"] as? String == name }
            }
            let answer = cloud.answer("Explicit answer", to: name)
            waitForAnswer(answer, in: task, harness)
            harness.waitUntil("a clean prompt eligible for an ordinary quick answer") {
                pty.acceptsQuickAnswer(to: end, foreground: claude)
            }
            shell.syncCloudJournals(snapshot: harness.shownReading())
            XCTAssertEqual(task.cloudJournal?.line.runner?.toGive.first?.seq, answer)
            shell.pasteCloudAnswer(CloudAnswerLink(journal: try XCTUnwrap(task.cloudJournal).line.key, sequence: answer))
            harness.waitUntil("the click typed the answer") { worker.typed.contains("Explicit answer") }
            pty.sendRaw("\r")
            try hook(.userPromptSubmit, of: column, in: shell)
            let nextEnd = Date().timeIntervalSince1970
            try hook(.stop, of: column, in: shell, saying: "One more?", at: nextEnd)
            let next = NiruxShellView.cloudTurnStop(nextEnd)
            sync(harness, until: "the next turn opens its own wait") {
                cloud.entries.contains { $0.type == "wait.opened" && $0.fields["wait"] as? String == next }
            }
            cloud.answer("Ordinary answer", to: next)
            try takes("Ordinary answer", worker, in: task, harness)
        }
    }

    func testClosingVimWaitsForPasteIt() throws {
        try returningToPrompt(shortcut: 7)
    }

    func testForegroundingClaudeWaitsForPasteIt() throws {
        try returningToPrompt(shortcut: 26)
    }

    func testDraftsBeforeAndAfterVimWaitForTheClick() throws {
        try returningToPrompt(shortcut: 7, initial: "Original draft", edit: "Edited draft")
    }

    private func returningToPrompt(shortcut: UInt8, initial: String = "", edit: String? = nil) throws {
        let program = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-prompt-\(UUID().uuidString).pl")
        try Self.promptProgram.write(to: program, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: program) }
        try withClaudeTask(workerCommand: { worker in
            "set +m; stty -icanon -echo -isig min 1 time 0; exec -a claude /usr/bin/perl "
                + program.path.shellQuoted + " " + worker.received.path.shellQuoted
        }) { harness, task, cloud, worker in
            let shell = harness.shell
            let index = try XCTUnwrap(shell.workspaces.firstIndex { $0 === task })
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            let screen = { pty.terminalSession.readViewportText() ?? "" }
            shell.switchToWorkspace(index)
            if !shell.isSidebarExpanded { shell.toggleSidebar() }
            guard harness.waitUntil("the foreground Claude drew its prompt", {
                pty.foregroundProcess(snapshot: harness.shownReading())?.interactiveAgent == .claude && screen().contains("main · 42%")
            }) else { return }
            let wait = try question(in: task, harness, cloud)
            let claude = try XCTUnwrap(column.lastForegroundAgent)
            if !initial.isEmpty {
                pty.sendRaw(initial)
                harness.waitUntil("the original draft") { worker.input.contains(initial) && pty.hasPromptDraft }
            }
            var received: Int?
            if shortcut != 26 {
                let seq = cloud.answer("Renew it", to: wait)
                waitForAnswer(seq, in: task, harness)
                received = seq
            }
            pty.sendRaw(Data([shortcut]))
            if shortcut == 7 {
                harness.waitUntil("Vim editing the draft with the terminal open") {
                    let snapshot = ProcessSnapshot()
                    return snapshot.tree(of: claude.instance.pid).contains { $0.name == "vim" }
                        && snapshot.sharesTerminalInput(claude.instance)
                }
                harness.waitUntil("all prompt checks except the editor allow the click") {
                    Date().timeIntervalSince1970 - pty.lastAgentActivityAt >= AgentStatusMachine.quietBeforeQuickAnswer
                        && pty.acceptsCloudAnswer(to: pty.agentLastTurnEndedAt, foreground: claude, clicked: true)
                }
            } else {
                harness.waitUntil("the shell has the terminal back") {
                    let snapshot = ProcessSnapshot()
                    return snapshot.contains(claude.instance) && pty.foregroundInstance(snapshot: snapshot)?.pid == pty.shellPID
                }
            }
            harness.waitUntil("the previous request finished") { shell.cloudJournalCenter.performing.isEmpty }
            if shortcut == 26 {
                let command = cloud.answer("/clear", to: wait)
                let snapshot = harness.shownReading()
                let key = try XCTUnwrap(task.cloudJournal).line.key.uuidString
                shell.cloudJournalCenter.reads[key] = nil
                shell.syncCloudJournals(snapshot: snapshot)
                harness.waitUntil("the suspended question reads the command") { task.cloudJournal?.line.runner?.toGive.first?.seq == command }
                XCTAssertNil(shell.cloudAnswerWait(task, snapshot: snapshot)?.answer, "a command is never offered for paste")
            }
            let answer = received ?? cloud.answer("Renew it", to: wait)
            let link = CloudAnswerLink(journal: try XCTUnwrap(task.cloudJournal).line.key, sequence: answer)
            if shortcut == 26 {
                harness.waitUntil("the answer appears on the row while Claude is suspended") {
                    let snapshot = harness.shownReading()
                    shell.syncCloudJournals(snapshot: snapshot)
                    return shell.cloudAnswerWait(task, snapshot: snapshot)?.answer == link
                }
            }
            shell.pasteCloudAnswer(link)
            harness.waitUntil("the click while Claude was away finished") { !pty.isPasting }
            guard task.cloudJournal?.line.runner?.toGive.first?.seq == answer else {
                return XCTFail("the click delivered to Vim or the shell while Claude was away")
            }
            if shortcut == 26 {
                pty.sendRaw("fg\r")
            } else if let edit {
                pty.sendRaw(":call setline(1, '" + edit + "') | wq\r")
            } else {
                pty.sendRaw(":q!\r")
            }
            harness.waitUntil("the returning worker could accept the click") {
                let snapshot = ProcessSnapshot()
                return pty.foregroundProcess(snapshot: snapshot) == claude && !snapshot.sharesTerminalInput(claude.instance)
                    && (shortcut != 26 || worker.input.contains("[resumed]"))
                    && screen().contains("prompt: " + (edit ?? initial))
                    && pty.acceptsCloudAnswer(to: pty.agentLastTurnEndedAt, foreground: claude, clicked: true)
            }
            shell.syncCloudJournals(snapshot: harness.shownReading())
            XCTAssertEqual(task.cloudJournal?.line.runner?.toGive.first?.seq, answer)
            XCTAssertFalse(worker.typed.contains("Renew it"))
            let sidebar = shell.sidebar
            @MainActor func linkArea() -> SidebarHitArea? {
                sidebar.hitAreas.first { area in
                    if case .link(let url, _) = area.region { return url == link.url }
                    return false
                }
            }
            harness.waitUntil("the Paste it link on the task row") {
                shell.updateSidebar()
                return linkArea() != nil && pty.acceptsCloudAnswer(to: pty.agentLastTurnEndedAt, foreground: claude, clicked: true)
            }
            let row = shell.sidebarWorkspaceInfo(at: index, columns: [], isActive: true, parentTitle: nil, snapshot: harness.shownReading())
            XCTAssertEqual(row.rowSummary.status.text, "Answer from Nirux Cloud waits · Paste it")
            XCTAssertEqual(row.rowSummary.status.linkText, "Paste it")
            let frame = try XCTUnwrap(linkArea()).frame
            let point = sidebar.contentDocumentView.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
            if edit != nil { pty.sendRaw(" added after the row appeared") }
            sidebar.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: try XCTUnwrap(sidebar.window).windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 0)))
            sync(harness, until: "the click closes the wait by its answer") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["by"] as? Int == answer }
            }
            shell.pasteCloudAnswer(link)
            pty.sendRaw("!")
            harness.waitUntil("the worker saw the key following the paste") { worker.input.hasSuffix("!") }
            XCTAssertTrue(worker.typed.hasSuffix("\u{1B}[200~Renew it\u{1B}[201~!"))
            XCTAssertEqual(worker.input.components(separatedBy: "Renew it").count, 2)
        }
    }

    private static let promptProgram = #"""
        use utf8;
        binmode STDOUT, ":encoding(UTF-8)";
        STDOUT->autoflush(1);
        open(my $log, ">", $ARGV[0]) or die $!;
        $log->autoflush(1);
        my $file = "$ARGV[0].draft";
        my $draft = "";
        sub draw {
            print "\e[2J\e[Hprompt: $draft\r\nmain · 42%";
        }
        draw();
        while (sysread(STDIN, my $key, 1)) {
            print $log $key;
            if ($key eq "\x07") {
                open(my $out, ">", $file) or die $!;
                print $out $draft;
                close($out);
                system("/usr/bin/vim", "-Nu", "NONE", "-i", "NONE", "-n", $file);
                open(my $in, "<", $file) or die $!;
                chomp($draft = <$in> // "");
                close($in);
                unlink($file);
            } elsif ($key eq "\x1a") {
                kill "STOP", $$;
                system("stty", "-icanon", "-echo", "-isig", "min", "1", "time", "0") == 0 or die "stty";
                print $log "[resumed]";
            } elsif ($key eq "\x15") {
                $draft = "";
            } else {
                $draft .= $key;
            }
            draw();
        }
        """#

    func testAnEditorOrSuspendedClaudeKeepsItsQuestion() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let wait = try question(in: task, harness, cloud)
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            let claude = try XCTUnwrap(column.lastForegroundAgent)
            let shellPID = try XCTUnwrap(pty.shellPID)
            let answer = cloud.answer("Renew it", to: wait)
            waitForAnswer(answer, in: task, harness)
            harness.waitUntil("Claude could take the answer") { pty.acceptsQuickAnswer(to: pty.agentLastTurnEndedAt, foreground: claude) }
            let held = try XCTUnwrap(task.cloudJournal).line
            let pid = claude.instance.pid
            let editor: pid_t = 999_999
            for (front, group) in [(shellPID, editor), (editor, editor), (pid, pid)] {
                let entries = terminal(shellPID, claude: claude, editor: editor, editorGroup: group, front: front)
                harness.shell.syncCloudJournals(snapshot: ProcessSnapshot(entries: entries))
                XCTAssertEqual(task.cloudJournal?.line, held, "the live wait and pending answer survive")
            }
            try takes("Renew it", worker, in: task, harness)
            sync(harness, until: "the wait closed by its answer") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["by"] as? Int == answer }
            }
        }
    }

    func testSuspendedWorkerKeepsItsQuestionBesideAnotherShellWithoutAMission() throws {
        try withClaudeTask { harness, task, cloud, worker in
            task.beginTask(at: task.cwd, mission: nil)
            let wait = try question(in: task, harness, cloud)
            let column = try XCTUnwrap(task.columns.first)
            let claude = try XCTUnwrap(column.lastForegroundAgent)
            let shellPID = try XCTUnwrap(column.pty?.shellPID)
            task.addColumn()
            harness.waitUntil("the second shell running") { task.columns.last?.pty?.shellPID != nil }
            let away = ProcessSnapshot(entries: terminal(shellPID, claude: claude, front: shellPID))
            harness.shell.syncCloudJournals(snapshot: away)
            XCTAssertNil(harness.shell.taskWorker(task, snapshot: away))
            XCTAssertEqual(task.cloudJournal?.line.runner?.waits, [wait])
            cloud.answer("Renew it", to: wait)
            try takes("Renew it", worker, in: task, harness)
        }
    }

    func testAnotherForegroundClaudeCannotTakeTheSuspendedWorkersQuestion() throws {
        try withClaudeTask { harness, task, cloud, worker in
            task.beginTask(at: task.cwd, mission: nil)
            task.isResident = true
            cloud.version = 7
            cloud.supportsPresence = true
            try allowProfiles(task)
            let wait = try question(in: task, harness, cloud)
            let owner = try XCTUnwrap(task.cloudJournal?.questionOwner)
            let first = try XCTUnwrap(task.columns.first)
            let claude = try XCTUnwrap(first.lastForegroundAgent)
            let shellPID = try XCTUnwrap(first.pty?.shellPID)
            task.addColumn()
            let other = try XCTUnwrap(task.columns.last)
            let second = try XCTUnwrap(other.pty)
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            standIn.launch(in: other)
            harness.waitUntil("Claude in the second column") { second.foregroundProcess(snapshot: ProcessSnapshot())?.name == "claude" }
            let otherShell = try XCTUnwrap(second.shellPID)
            let otherClaude = try XCTUnwrap(second.foregroundProcess(snapshot: ProcessSnapshot()))
            let away = ProcessSnapshot(entries: terminal(shellPID, claude: claude, front: shellPID)
                + terminal(otherShell, claude: otherClaude, front: otherClaude.instance.pid))
            XCTAssertTrue(harness.shell.taskWorker(task, snapshot: away) === other)
            task.title = "Original Claude suspended"
            harness.waitUntil("the second column can only be shown as a profile") {
                harness.shell.syncCloudJournals(snapshot: away)
                return cloud.snapshots.last?.first?["title"] as? String == task.title
            }
            XCTAssertNil(cloud.snapshots.last?.first?["thread"])
            XCTAssertEqual(task.cloudJournal?.questionOwner, owner)
            XCTAssertEqual(task.cloudJournal?.line.runner?.waits, [wait])
            let answer = cloud.answer("Renew it", to: wait)
            try takes("Renew it", worker, in: task, harness)
            sync(harness, until: "A's answer closes A's wait") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["by"] as? Int == answer }
            }
            XCTAssertFalse(standIn.typed.contains("Renew it"))
            XCTAssertFalse(cloud.entries.contains { $0.type == "task.status" && $0.fields["status"] as? String == "stopped" })
        }
    }

    func testAReplacementClaudeInTheSameColumnCannotInheritTheQuestion() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let shell = harness.shell
            let wait = try question(in: task, harness, cloud)
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            let first = try XCTUnwrap(column.lastForegroundAgent)
            let shellPID = try XCTUnwrap(pty.shellPID)
            pty.sendRaw("draft")
            waitForAnswer(cloud.answer("For the first Claude", to: wait), in: task, harness)
            let link = try XCTUnwrap(shell.cloudAnswerWait(task, snapshot: harness.shownReading())?.answer)
            let second = ForegroundProcess(instance: ProcessInstance(pid: 999_998, startedAt: Date().timeIntervalSince1970),
                                           name: "claude", arguments: ["claude"])
            let replacement = terminal(shellPID, claude: second, front: second.instance.pid)
            let alone = ProcessSnapshot(entries: replacement)
            XCTAssertNil(shell.cloudAnswerWait(task, snapshot: alone), "the first Claude exited before the replacement reported")
            let both = replacement + terminal(shellPID, claude: first, front: second.instance.pid).dropFirst()
            shell.readsProcesses = { ProcessSnapshot(entries: both) }
            let resolution = try XCTUnwrap(shell.resolveAgentColumn(uuid: try XCTUnwrap(column.agentUUID)))
            let prior = try XCTUnwrap(task.cloudJournal).line
            _ = AgentHookCenter.shared.apply(AgentHookEvent(kind: .claude, name: .stop, agentUUID: try XCTUnwrap(column.agentUUID),
                sessionID: "replacement", emitterProcess: second.instance, finalMessage: "Only from the second Claude",
                timestamp: Date().timeIntervalSince1970), to: resolution)
            shell.syncCloudJournals(snapshot: shell.readsProcesses())
            XCTAssertEqual(task.cloudJournal?.line, prior, "the second Claude cannot publish into the first one's journal")
            shell.pasteCloudAnswer(link)
            harness.waitUntil("the refused click finished") { !pty.isPasting }
            XCTAssertEqual(task.cloudJournal?.line.runner?.waits, [wait])
            pty.sendRaw("first marker")
            harness.waitUntil("the worker read past the refused click") { worker.input.hasSuffix("first marker") }
            XCTAssertFalse(worker.typed.contains("For the first Claude"))
            shell.readsProcesses = { ProcessSnapshot() }
            let returned = harness.shownReading()
            shell.syncCloudJournals(snapshot: returned)
            XCTAssertEqual(shell.cloudAnswerWait(task, snapshot: returned)?.answer, link)
            shell.pasteCloudAnswer(link)
            harness.waitUntil("the original Claude received its answer after fg without a new Stop") {
                worker.typed.contains("first marker\u{1B}[200~For the first Claude\u{1B}[201~")
                    && task.cloudJournal?.line.runner?.waits == []
            }
            try hook(.stop, of: column, in: shell, saying: "A later turn")
            shell.syncCloudJournals(snapshot: returned)
            XCTAssertEqual(task.cloudJournal?.line.runner?.waits, [NiruxShellView.cloudTurnStop(pty.agentLastTurnEndedAt)])
            shell.readsProcesses = { ProcessSnapshot(entries: replacement) }
            shell.syncCloudJournals(snapshot: alone)
            let stopped = try XCTUnwrap(task.cloudJournal).line
            XCTAssertEqual(stopped.runner?.waits, [])
            shell.syncCloudJournals(snapshot: alone)
            XCTAssertEqual(task.cloudJournal?.line, stopped, "a replacement cannot reopen the dead Claude's last stop")
        }
    }

    func testTheClaudeUnderALauncherCanReceiveItsCloudAnswer() throws {
        try withClaudeTask(workerCommand: { worker in
            let child = "(" + worker.command() + "); exit $?"
            return "exec -a claude /bin/zsh -fc " + child.shellQuoted
        }) { harness, task, cloud, worker in
            let column = try XCTUnwrap(task.columns.first)
            let leader = try XCTUnwrap(column.pty?.foregroundProcess(snapshot: harness.shownReading()))
            func reader() -> ProcessInstance? {
                ProcessSnapshot().tree(of: leader.instance.pid).first { $0.name == "cat" }?.process
            }
            harness.waitUntil("the launcher's terminal reader") { reader() != nil }
            let child = try XCTUnwrap(reader())
            XCTAssertNotEqual(child, leader.instance)
            let wait = try question(in: task, harness, cloud, emitter: child)
            XCTAssertEqual(task.cloudJournal?.questionOwner?.process, child)
            cloud.answer("Through the launcher", to: wait)
            try takes("Through the launcher", worker, in: task, harness, emitter: child)
        }
    }

    func testPeerDescriptorsAreReadOnlyForAnAnswerReadyToType() throws {
        try withClaudeTask { harness, task, cloud, worker in
            var checks = 0
            harness.shell.sideEffects.sharesTerminalInput = { snapshot, process in
                checks += 1
                return snapshot.sharesTerminalInput(process)
            }
            let wait = try question(in: task, harness, cloud)
            XCTAssertEqual(checks, 0)
            cloud.answer("Renew it", to: wait)
            try takes("Renew it", worker, in: task, harness)
            XCTAssertGreaterThan(checks, 0)
        }
    }

    func testOnlyAPeerReadingTheTerminalHoldsAnAnswer() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pipe = folder.appendingPathComponent("control")
        let phase = folder.appendingPathComponent("phase")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        let control = try FileHandle(forUpdating: pipe)
        defer { try? control.close() }
        let peer = """
        set +m
        /bin/sh -c 'echo ready > "$1"; read -r line; exec 3</dev/tty; echo editing > "$1"; read -r line; exec 3<&-; echo done > "$1"; read -r line' \
            sh \(phase.path.shellQuoted) < \(pipe.path.shellQuoted) >/dev/null 2>&1 &
        """
        try withClaudeTask(beforeWorker: peer) { harness, task, cloud, worker in
            @MainActor func waitForPeer(_ expected: String) {
                harness.waitUntil("peer " + expected) { (try? String(contentsOf: phase, encoding: .utf8)) == expected + "\n" }
            }
            waitForPeer("ready")
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            let snapshot = harness.shownReading()
            let claude = try XCTUnwrap(pty.foregroundProcess(snapshot: snapshot))
            guard !snapshot.sharesTerminalInput(claude.instance) else { return XCTFail("a pipe-only peer must allow delivery") }
            let wait = try question(in: task, harness, cloud)
            let answer = cloud.answer("Renew it", to: wait)
            waitForAnswer(answer, in: task, harness)
            let shellPID = try XCTUnwrap(pty.shellPID)
            let beforeEditor = ProcessSnapshot(entries: terminal(shellPID, claude: claude, front: claude.instance.pid))
            try control.write(contentsOf: Data("open\n".utf8))
            waitForPeer("editing")
            harness.waitUntil("Claude could take an answer") { pty.acceptsQuickAnswer(to: pty.agentLastTurnEndedAt, foreground: claude) }
            harness.shell.syncCloudJournals(snapshot: beforeEditor)
            XCTAssertEqual(task.cloudJournal?.line.runner?.toGive.first?.seq, answer, "an older heartbeat cannot type into the editor")
            harness.shell.syncCloudJournals(snapshot: harness.shownReading())
            XCTAssertEqual(task.cloudJournal?.line.runner?.toGive.first?.seq, answer, "the terminal peer holds the answer")
            try control.write(contentsOf: Data("close\n".utf8))
            waitForPeer("done")
            try takes("Renew it", worker, in: task, harness)
            try control.write(contentsOf: Data("exit\n".utf8))
        }
    }

    private func restoredClaude(_ task: WorkspaceState, _ harness: UIFlowHarness, _ cloud: JournalCloud) throws -> CloudJournal {
        task.isResident = true
        try show(task, true)
        try allowProfiles(task)
        cloud.version = 7
        cloud.supportsPresence = true
        cloud.direct = true
        let pty = try XCTUnwrap(task.columns.first?.pty)
        let front = try XCTUnwrap(pty.foregroundProcess(snapshot: harness.shownReading()))
        XCTAssertNil(pty.agentTurnEmitter)
        let journal = CloudJournal(
            server: Self.server, title: task.title, agent: .claude,
            line: .init(key: UUID()).after(.launched(keys: UUID())).after(.started(taskID: "task_synthetic1")),
            questionOwner: .init(shellPID: try XCTUnwrap(pty.shellPID), process: front.instance, turnEndedAt: 10), cwd: task.cwd
        )
        return try JSONDecoder().decode(CloudJournal.self, from: JSONEncoder().encode(journal)).relaunched
    }

    func testReturnedClaudeLinksItsRestoredJournalWithoutDeliveringAnAnswer() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let shell = harness.shell
            let original = try restoredClaude(task, harness, cloud)
            task.cloudJournal = original
            guard case .returned? = shell.cloudAgent(in: task, snapshot: harness.shownReading()) else { return XCTFail("Expected returned") }
            shell.sideEffects.pasteCloudAnswer = { _, _, _, _ in XCTFail("A restored answer needs a click") }
            let wait = "turn-10000"
            cloud.open(wait)
            let answer = cloud.answer("Keep for the original turn", to: wait)
            waitForAnswer(answer, in: task, harness)
            for title in ["Original", "Renamed"] {
                task.title = title
                sync(harness, until: "published \(title)") { cloud.snapshots.last?.first?["title"] as? String == title }
                let profile = try XCTUnwrap(cloud.snapshots.last?.first)
                XCTAssertEqual(profile["journal"] as? String, original.line.key.uuidString.lowercased())
                XCTAssertEqual(profile["thread"] as? Bool, true)
                XCTAssertNil(profile["resumeTarget"])
                XCTAssertNil(shell.cloudJournalCenter.workers[original.line.key])
                guard case .returned? = shell.cloudAgent(in: task, snapshot: harness.shownReading()) else { return XCTFail("Lost owner") }
                XCTAssertEqual(task.cloudJournal?.line.taskID, original.line.taskID)
                XCTAssertEqual(task.cloudJournal?.questionOwner, original.questionOwner)
                XCTAssertEqual(task.cloudJournal?.line.runner?.waits, [wait])
                XCTAssertEqual(task.cloudJournal?.line.runner?.toGive.first?.seq, answer)
                XCTAssertNil(task.cloudJournal?.conversation)
                XCTAssertNil(task.cloudJournal?.pendingPaste)
            }
            XCTAssertEqual(cloud.entries.filter { $0.type.hasPrefix("wait.") }.map(\.type), ["wait.opened"])
            XCTAssertTrue(cloud.started.isEmpty)
            XCTAssertEqual(cloud.polls, 0)
            XCTAssertTrue(worker.typed.isEmpty)
        }
    }

    func testReturnedClaudeRequiresTheOriginalTerminalProcessAndConversation() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            let original = try restoredClaude(task, harness, cloud)
            let owner = try XCTUnwrap(original.questionOwner)
            let column = try XCTUnwrap(task.columns.first)
            let worker = try XCTUnwrap(column.agentUUID)
            let presence = try CloudPresence(server: Self.server)
            presence.supported = true
            shell.cloudJournalCenter.presence[Self.server] = presence
            let client = NiruxCloudClient(
                server: Self.server, token: .init(clientID: "test", clientSecret: "test"), transport: shell.sideEffects.cloudTransport
            )
            @MainActor func check(_ title: String, linked: Bool = false, change: (inout CloudJournal) -> Void) {
                var journal = original
                change(&journal)
                task.cloudJournal = journal
                task.title = title
                harness.waitUntil(title) {
                    shell.syncCloudPresence(server: Self.server, client: client, snapshot: harness.shownReading(), now: Date())
                    return cloud.snapshots.last?.first?["title"] as? String == title
                }
                let profile = cloud.snapshots.last?.first
                XCTAssertEqual(profile?["thread"] as? Bool == true, linked, title)
                XCTAssertNil(profile?["resumeTarget"])
                XCTAssertEqual(task.cloudJournal, journal)
            }
            check("Same Claude", linked: true) { _ in }
            check("Unconfirmed journal") { $0.line = .init(key: UUID()) }
            check("Unknown owner") { $0.questionOwner = nil }
            check("Reused PID") {
                let prior = ProcessInstance(pid: owner.process.pid, startedAt: owner.process.startedAt - 1)
                $0.questionOwner = .init(shellPID: owner.shellPID, process: prior, turnEndedAt: 10)
            }
            check("Lost journal") { $0.apply(.lost) }
            check("Interrupted paste") { $0.pendingPaste = 2 }
            task.addColumn()
            harness.waitUntil("the other shell") { task.columns.count == 2 && task.columns.last?.pty?.shellPID != nil }
            let other = try XCTUnwrap(task.columns.last?.pty?.shellPID)
            check("Another terminal") { $0.questionOwner = .init(shellPID: other, process: owner.process, turnEndedAt: 10) }
            let session = UUID().uuidString
            let binding = CloudJournal.Conversation(worker: worker, session: session, target: UUID(), process: owner.process)
            check("Unconfirmed session") { $0.conversation = binding }
            let snapshot = harness.shownReading()
            let front = try XCTUnwrap(column.pty?.foregroundProcess(snapshot: snapshot))
            _ = column.admitClaudeHook(.init(kind: .claude, name: .sessionStart, agentUUID: worker, sessionID: session,
                                             emitterProcess: owner.process, timestamp: Date().timeIntervalSince1970),
                                       foregroundProcess: front, snapshot: snapshot)
            check("Confirmed session", linked: true) { $0.conversation = binding }
            check("No proof for a new session") { _ in }
            check("Other conversation") {
                $0.conversation = .init(worker: worker, session: UUID().uuidString, target: binding.target, process: owner.process)
            }
            check("Other worker") {
                $0.conversation = .init(worker: UUID().uuidString, session: session, target: binding.target, process: owner.process)
            }
            check("Unverified process") {
                $0.conversation = binding
                $0.conversation?.process = nil
            }
        }
    }

    func testARelaunchedJournalUpdatesItsRoleWithoutMovingTheQuestionToAnotherShell() throws {
        try withClaudeTask { harness, task, cloud, worker in
            cloud.version = 7
            let shell = harness.shell
            let wait = try question(in: task, harness, cloud)
            harness.waitUntil("the question written") { shell.cloudJournalCenter.performing.isEmpty }
            let column = try XCTUnwrap(task.columns.first)
            let current = try XCTUnwrap(column.lastForegroundAgent)
            let currentShell = try XCTUnwrap(column.pty?.shellPID)
            let old = ForegroundProcess(instance: .init(pid: 999_998, startedAt: 1), name: "claude", arguments: ["claude"])
            let owner = CloudJournal.QuestionOwner(shellPID: 999_997, process: old.instance, turnEndedAt: task.cloudJournal?.questionOwner?.turnEndedAt)
            let both = terminal(owner.shellPID, claude: old, front: old.instance.pid)
                + terminal(currentShell, claude: current, front: current.instance.pid)
            shell.readsProcesses = { ProcessSnapshot(entries: both) }
            task.cloudJournal?.questionOwner = owner
            let saved = try JSONEncoder().encode(XCTUnwrap(task.cloudJournal))
            task.cloudJournal = try JSONDecoder().decode(CloudJournal.self, from: saved).relaunched
            XCTAssertEqual(task.cloudJournal?.line.step, .resume)
            XCTAssertNil(task.cloudJournal?.pendingPaste)
            cloud.answer("Original terminal only", to: wait)
            let before = cloud.entries.count
            task.isResident = true
            task.character = .init(shape: .shield, light: .coral)

            @MainActor func heartbeat() {
                shell.syncCloudJournals(snapshot: shell.readsProcesses())
                harness.waitUntil("the journal step finished") { shell.cloudJournalCenter.performing.isEmpty }
            }
            harness.waitUntil("the agent's role while its original terminal is away") {
                if cloud.entries.count == before { shell.syncCloudJournals(snapshot: shell.readsProcesses()) }
                return cloud.entries.count > before && shell.cloudJournalCenter.performing.isEmpty
            }
            let role = try XCTUnwrap(cloud.entries.dropFirst(before).first?.fields["role"] as? [String: Any])
            XCTAssertEqual(role["kind"] as? String, "agent")
            XCTAssertEqual(role["character"] as? [String: String], ["shape": "shield", "light": "coral"])
            let requests = cloud.requests.count
            heartbeat()
            XCTAssertEqual(cloud.requests.count, requests)
            task.character = .init(shape: .round, light: .mint)
            heartbeat()
            let changed = try XCTUnwrap(cloud.entries.last?.fields["role"] as? [String: Any])
            XCTAssertEqual(changed["character"] as? [String: String], ["shape": "round", "light": "mint"])
            task.isResident = false
            heartbeat()
            XCTAssertEqual(cloud.entries.dropFirst(before).map(\.type), ["task.role", "task.role", "task.role"])
            XCTAssertTrue(cloud.entries.last?.fields["role"] is NSNull)
            XCTAssertEqual(task.cloudJournal?.line.step, .resume)
            XCTAssertNil(task.cloudJournal?.line.runner)
            XCTAssertEqual(task.cloudJournal?.questionOwner, owner)
            XCTAssertFalse(worker.typed.contains("Original terminal only"))

            try show(task, false)
            task.isResident = true
            heartbeat()
            XCTAssertNil(task.cloudJournal)
            XCTAssertEqual(cloud.entries.filter { $0.type == "task.role" }.count, 3)
        }
    }

    func testResumeWaitsForClaudeToReturnFromTheEditor() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let wait = try question(in: task, harness, cloud)
            let shell = harness.shell
            harness.waitUntil("the wait written") { shell.cloudJournalCenter.performing.isEmpty }
            XCTAssertTrue(shell.saveState())
            task.cloudJournal = try XCTUnwrap(Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudJournal).relaunched
            let column = try XCTUnwrap(task.columns.first)
            let claude = try XCTUnwrap(column.lastForegroundAgent)
            let shellPID = try XCTUnwrap(column.pty?.shellPID)
            let editor: pid_t = 999_999
            let entries = terminal(shellPID, claude: claude, editor: editor, editorGroup: editor, front: editor)
            let answer = cloud.answer("Renew it", to: wait)
            shell.readsProcesses = { ProcessSnapshot(entries: entries) }
            shell.syncCloudJournals(snapshot: ProcessSnapshot(entries: entries))
            harness.waitUntil("the resume attempt finished") { shell.cloudJournalCenter.performing.isEmpty }
            XCTAssertEqual(task.cloudJournal?.line.step, .resume)
            XCTAssertFalse(cloud.entries.contains { $0.type == "wait.closed" })
            shell.readsProcesses = { ProcessSnapshot() }
            try takes("Renew it", worker, in: task, harness)
            sync(harness, until: "the wait closed by its answer") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["by"] as? Int == answer }
            }
        }
    }

    func testClaudeLeavingTheProcessTableClosesItsQuestion() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let wait = try question(in: task, harness, cloud)
            let claude = try XCTUnwrap(task.columns.first?.lastForegroundAgent)
            XCTAssertEqual(kill(claude.instance.pid, SIGTERM), 0)
            sync(harness, until: "the question closed and Claude stopped") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["wait"] as? String == wait && $0.fields["by"] == nil }
                    && cloud.entries.last { $0.type == "task.status" }?.fields["status"] as? String == "stopped"
            }
        }
    }

    private func waitForAnswer(_ seq: Int, in task: WorkspaceState, _ harness: UIFlowHarness) {
        harness.waitUntil("the answer read and ready for delivery") {
            if task.cloudJournal?.line.runner?.toGive.first?.seq == seq { return true }
            harness.shell.syncCloudJournals(snapshot: harness.shownReading())
            return false
        }
    }

    func testAutomaticEnterCannotWaitInTheQueueForAPermissionDialog() throws {
        try withClaudeTask(workerCommand: { $0.command(holdable: true) }) { harness, task, cloud, worker in
            let shell = harness.shell
            let wait = try question(in: task, harness, cloud)
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            let fd = try XCTUnwrap(pty.duplicateDescriptorForTests())
            defer { Darwin.close(fd) }
            worker.hold()
            defer { worker.release() }
            var marker: UInt8 = 35
            XCTAssertEqual(write(fd, &marker, 1), 1)
            harness.waitUntil("the worker took its last read before the hold") { worker.input.hasSuffix("#") }
            let writer = shell.sideEffects.pasteCloudAnswer
            var completePaste: (() -> Void)?
            shell.sideEffects.pasteCloudAnswer = { pty, bytes, owner, done in
                writer(pty, bytes, owner) { result, typedAt in
                    completePaste = { done(result, typedAt) }
                }
            }
            let seq = cloud.answer("When ready", to: wait)
            sync(harness, until: "the paste fit in the queue") { completePaste != nil }
            let flags = fcntl(fd, F_GETFL)
            XCTAssertEqual(fcntl(fd, F_SETFL, flags | O_NONBLOCK), 0)
            var filler: UInt8 = 120
            while write(fd, &filler, 1) == 1 {}
            let full = errno
            XCTAssertEqual(fcntl(fd, F_SETFL, flags), 0)
            XCTAssertEqual(full, EAGAIN)
            try XCTUnwrap(completePaste)()
            completePaste = nil
            shell.sideEffects.pasteCloudAnswer = writer
            harness.waitUntil("no Enter could go in") { shell.cloudJournalCenter.pasting.isEmpty }
            try hook(.permissionRequest, of: column, in: shell)
            XCTAssertTrue(pty.dialogWaitsForKeys)
            worker.release()
            sync(harness, until: "the worker drained the queue and the question closed") {
                !pty.isPasting && worker.input.contains("When ready") && cloud.entries.contains { $0.type == "wait.closed" }
            }
            XCTAssertFalse(cloud.entries.contains { $0.fields["by"] as? Int == seq }, "unsent")
            pty.sendRaw("!")
            harness.waitUntil("the worker read past any pending Enter") { worker.input.hasSuffix("!") }
            let input = worker.input
            let end = try XCTUnwrap(input.range(of: "When ready\u{1B}[201~")).upperBound
            XCTAssertFalse(input[end...].contains(where: \.isNewline), "a delayed Enter could accept the dialog")
        }
    }

    func testAPartialLongPasteWaitsForAnExplicitRetry() throws {
        try withClaudeTask(workerCommand: { $0.command(holdable: true) }) { harness, task, cloud, worker in
            let shell = harness.shell
            let wait = try question(in: task, harness, cloud)
            let pty = try XCTUnwrap(task.columns.first?.pty)
            let words = String(repeating: "a", count: 256) + String(repeating: "木", count: 7744)
            let seq = cloud.answer(words, to: wait)
            let link = CloudAnswerLink(journal: try XCTUnwrap(task.cloudJournal).line.key, sequence: seq)
            func recorded() -> Data { (try? Data(contentsOf: worker.received)) ?? Data() }
            worker.hold()
            defer { worker.release() }
            let cancel = OSAllocatedUnfairLock(initialState: false)
            let writer = shell.sideEffects.pasteCloudAnswer
            shell.sideEffects.pasteCloudAnswer = { pty, bytes, owner, done in
                pty.pasteInBackground(bytes, keepingInFront: owner, cancelled: { cancel.withLock { $0 } }, done: done)
            }
            sync(harness, until: "the worker has read the opening bytes of the paste") { recorded().starts(with: "\u{1B}[200~".utf8) }
            XCTAssertTrue(pty.isPasting)
            XCTAssertEqual(task.cloudJournal?.line.runner?.toGive.first?.seq, seq)
            cancel.withLock { $0 = true }
            worker.release()
            harness.waitUntil("the incomplete write returned") { !pty.isPasting && shell.cloudJournalCenter.pasting.isEmpty }
            let row = try XCTUnwrap(shell.cloudAnswerWait(task, snapshot: harness.shownReading()))
            XCTAssertEqual(row.text, "Answer from Nirux Cloud may be partly pasted · Paste again")
            let retry = try XCTUnwrap(row.answer)
            XCTAssertEqual(CloudAnswerLink.parse(retry.url), retry)
            shell.sideEffects.pasteCloudAnswer = writer
            shell.pasteCloudAnswer(link)
            shell.syncCloudJournals(snapshot: harness.shownReading())
            XCTAssertTrue(shell.cloudJournalCenter.pasting.isEmpty, "only Paste again can repeat a partial write")
            shell.pasteCloudAnswer(retry)
            sync(harness, until: "the entire retry reached the terminal and closed the question") {
                recorded().range(of: Data((words + "\u{1B}[201~").utf8)) != nil && cloud.entries.contains { $0.type == "wait.closed" && $0.fields["by"] as? Int == seq }
            }
            pty.sendRaw("!")
            harness.waitUntil("the worker read past the retry") { recorded().last == 33 }
            let expected = Data((words + "\u{1B}[201~!").utf8)
            XCTAssertTrue(recorded().suffix(expected.count) == expected)
            XCTAssertNil(task.cloudJournal?.pendingPaste)
        }
    }

    func testAPendingPasteKeepsItsQuestionThroughABackgroundDialog() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            let wait = try question(in: task, harness, cloud)
            let column = try XCTUnwrap(task.columns.first)
            let uuid = try XCTUnwrap(column.agentUUID)
            let resolution = try XCTUnwrap(shell.resolveAgentColumn(uuid: uuid))
            let pty = try XCTUnwrap(column.pty)
            let owner = try XCTUnwrap(pty.agentTurnEmitter)
            let seq = cloud.answer("Original turn only", to: wait)
            var attempts = 0
            shell.sideEffects.pasteCloudAnswer = { _, _, _, done in
                attempts += 1
                done(.init(outcome: .cancelled, written: 1), 0)
            }
            sync(harness, until: "the first paste stopped partway") { attempts == 1 }
            let retry = try XCTUnwrap(shell.cloudAnswerWait(task, snapshot: harness.shownReading())?.answer)
            @MainActor func background(_ name: AgentHookEvent.Name) {
                _ = AgentHookCenter.shared.apply(AgentHookEvent(kind: .claude, name: name, agentUUID: uuid, sessionID: uuid,
                    emitterProcess: owner, toolName: "Read", toolKey: "notes", agentID: "reader", timestamp: Date().timeIntervalSince1970), to: resolution)
            }
            background(.permissionRequest)
            XCTAssertTrue(pty.dialogWaitsForKeys)
            shell.syncCloudJournals(snapshot: harness.shownReading())
            XCTAssertEqual(task.cloudJournal?.line.runner?.waits, [wait])
            XCTAssertEqual(shell.cloudAnswerWait(task, snapshot: harness.shownReading())?.detail, "Finish the terminal dialog")
            shell.pasteCloudAnswer(retry)
            XCTAssertEqual(attempts, 1)
            harness.waitUntil("journal writes settled before relaunch") { shell.cloudJournalCenter.performing.isEmpty }
            XCTAssertTrue(shell.saveState())
            task.cloudJournal = try XCTUnwrap(Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudJournal).relaunched
            sync(harness, until: "the journal was read with the dialog still open") { task.cloudJournal?.line.runner != nil }
            XCTAssertEqual(task.cloudJournal?.line.runner?.waits, [wait])
            background(.postToolUse)
            shell.syncCloudJournals(snapshot: harness.shownReading())
            XCTAssertEqual(task.cloudJournal?.line.runner?.waits, [wait], "the background tool ended while the main prompt was unconfirmed")
            _ = AgentHookCenter.shared.apply(AgentHookEvent(kind: .claude, name: .notification, agentUUID: uuid, sessionID: uuid,
                emitterProcess: owner, notificationType: "idle_prompt", timestamp: Date().timeIntervalSince1970), to: resolution)
            sync(harness, until: "the original question offers its retry again") {
                shell.cloudAnswerWait(task, snapshot: harness.shownReading())?.answer == retry
            }
            try hook(.userPromptSubmit, of: column, in: shell)
            try hook(.stop, of: column, in: shell, saying: "Another turn")
            shell.syncCloudJournals(snapshot: harness.shownReading())
            XCTAssertEqual(task.cloudJournal?.line.runner?.waits, [wait])
            XCTAssertEqual(task.cloudJournal?.pendingPaste, seq)
            let later = shell.cloudAnswerWait(task, snapshot: harness.shownReading())
            XCTAssertNil(later?.answer)
            XCTAssertEqual(later?.detail, "Waiting to confirm Claude’s turn")
            shell.pasteCloudAnswer(retry)
            XCTAssertEqual(attempts, 1, "the later turn cannot take the old retry")
            let pid = try XCTUnwrap(pty.shellPID)
            let gone = ProcessSnapshot(entries: [.init(pid: pid, parentPID: 1, processGroupID: pid, terminalForegroundProcessGroupID: pid,
                                                       name: "zsh", startedAt: 1, arguments: ["zsh"])])
            shell.syncCloudJournals(snapshot: gone)
            XCTAssertNil(task.cloudJournal?.pendingPaste)
            XCTAssertEqual(task.cloudJournal?.line.runner?.waits, [])
        }
    }

    func testRelaunchAfterSavingAPasteRequiresPasteAgain() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let shell = harness.shell
            let wait = try question(in: task, harness, cloud)
            let seq = cloud.answer("After relaunch", to: wait)
            let writer = shell.sideEffects.pasteCloudAnswer
            var starts = 0
            shell.sideEffects.pasteCloudAnswer = { _, _, _, _ in starts += 1 }
            sync(harness, until: "the saved write is about to start") { starts == 1 }
            let saved = try XCTUnwrap(Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudJournal)
            XCTAssertEqual(saved.pendingPaste, seq)
            cloud.isDown = true
            task.cloudJournal = saved.relaunched
            shell.cloudJournalCenter.pasting.removeAll()
            let key = saved.line.key.uuidString
            sync(harness, until: "the offline journal read failed") { shell.cloudJournalCenter.retryAt[key] != nil }
            let offline = try XCTUnwrap(shell.cloudAnswerWait(task, snapshot: harness.shownReading()))
            XCTAssertEqual(offline.text, "Answer from Nirux Cloud may be partly pasted · waiting for Nirux Cloud")
            XCTAssertNil(offline.answer)
            cloud.isDown = false
            shell.cloudJournalCenter.retryAt[key] = nil
            sync(harness, until: "the saved journal was read back") { task.cloudJournal?.line.runner != nil }
            shell.syncCloudJournals(snapshot: harness.shownReading())
            XCTAssertEqual(starts, 1)
            let row = try XCTUnwrap(shell.cloudAnswerWait(task, snapshot: harness.shownReading()))
            XCTAssertEqual(row.detail, "Paste again")
            shell.sideEffects.pasteCloudAnswer = writer
            shell.pasteCloudAnswer(try XCTUnwrap(row.answer))
            sync(harness, until: "the explicit retry closes its wait") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["by"] as? Int == seq }
            }
            harness.waitUntil("the worker reads its retry") { worker.typed.contains("After relaunch") }
            harness.waitUntil("the server accepted the close") { shell.cloudJournalCenter.performing.isEmpty }
            task.cloudJournal = try XCTUnwrap(Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudJournal).relaunched
            sync(harness, until: "the completed paste is read back at the same prompt") { task.cloudJournal?.line.runner != nil }
            XCTAssertEqual(task.cloudJournal?.line.runner?.toGive, [], "a completed paste stays given even before the user presses Enter")
        }
    }

    private func relaunchWithPartialPaste(in task: WorkspaceState, _ harness: UIFlowHarness, _ cloud: JournalCloud) throws -> String {
        let wait = try question(in: task, harness, cloud)
        harness.shell.sideEffects.pasteCloudAnswer = { _, _, _, done in done(.init(outcome: .cancelled, written: 1), 0) }
        let seq = cloud.answer("Check the amount", to: wait)
        sync(harness, until: "the paste stopped partway") { task.cloudJournal?.pendingPaste == seq }
        let saved = try XCTUnwrap(Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudJournal)
        XCTAssertEqual(saved.pendingPaste, seq)
        task.cloudJournal = saved.relaunched
        return wait
    }

    func testClaudeExitingAfterAnOfflineRelaunchClearsThePartialPaste() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            let wait = try relaunchWithPartialPaste(in: task, harness, cloud)
            let owner = try XCTUnwrap(task.cloudJournal?.questionOwner)
            cloud.isDown = true
            shell.cloudJournalCenter.recheck(Self.server)
            sync(harness, until: "the offline protocol check has failed") {
                shell.cloudJournalCenter.retryAt[Self.server.absoluteString] != nil
            }
            XCTAssertEqual(shell.cloudAnswerWait(task, snapshot: harness.shownReading())?.detail, "waiting for Nirux Cloud")
            XCTAssertEqual(kill(owner.process.pid, SIGTERM), 0)
            harness.waitUntil("the original Claude exited") { !ProcessSnapshot().contains(owner.process) }
            shell.syncCloudJournals(snapshot: ProcessSnapshot(entries: []))
            XCTAssertNotNil(task.cloudJournal?.pendingPaste, "an unreadable process table cannot confirm an exit")
            let snapshot = harness.shownReading()
            XCTAssertNil(shell.cloudAnswerWait(task, snapshot: snapshot), "the row reflects the exit before the heartbeat syncs the journal")
            shell.syncCloudJournals(snapshot: snapshot)
            XCTAssertNil(task.cloudJournal?.pendingPaste)
            XCTAssertNil(shell.cloudAnswerWait(task, snapshot: snapshot))
            XCTAssertFalse(cloud.entries.contains { $0.type == "wait.closed" })
            cloud.isDown = false
            shell.cloudJournalCenter.recheck(Self.server)
            sync(harness, until: "the original question closed unanswered after reconnection") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["wait"] as? String == wait && $0.fields["by"] == nil }
            }
        }
    }

    func testADeletedCloudTaskClearsThePartialPaste() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            _ = try relaunchWithPartialPaste(in: task, harness, cloud)
            XCTAssertEqual(shell.cloudAnswerWait(task, snapshot: harness.shownReading())?.detail, "waiting for Nirux Cloud")
            cloud.taskDeleted = true
            sync(harness, until: "the server confirmed the journal was lost") { task.cloudJournal?.line.isLost == true }
            var lost = try XCTUnwrap(task.cloudJournal)
            XCTAssertNil(lost.line.step)
            XCTAssertNil(lost.pendingPaste)
            XCTAssertNil(shell.cloudAnswerWait(task, snapshot: harness.shownReading()))
            lost.pendingPaste = 1
            XCTAssertNil(lost.relaunched.pendingPaste, "an older save can hold a marker on a lost journal")
        }
    }

    func testAnEditorTakingTheTerminalDuringTheSaveHoldsThePaste() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let shell = harness.shell
            let wait = try question(in: task, harness, cloud)
            let pty = try XCTUnwrap(task.columns.first?.pty)
            pty.sendRaw("draft ")
            let seq = cloud.answer("After the editor", to: wait)
            waitForAnswer(seq, in: task, harness)
            let link = try XCTUnwrap(shell.cloudAnswerWait(task, snapshot: harness.shownReading())?.answer)
            var foundReader = false
            shell.sideEffects.sharesTerminalInput = { _, _ in
                foundReader = Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudJournal?.pendingPaste == seq
                return foundReader
            }
            shell.pasteCloudAnswer(link)
            XCTAssertTrue(foundReader, "the reader check sees the saved marker")
            XCTAssertNil(task.cloudJournal?.pendingPaste)
            XCTAssertNil(Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudJournal?.pendingPaste)
            pty.sendRaw("!")
            harness.waitUntil("the worker read past the refused paste") { worker.input.hasSuffix("!") }
            XCTAssertFalse(worker.typed.contains("After the editor"))
            shell.sideEffects.sharesTerminalInput = { $0.sharesTerminalInput($1) }
            let writer = shell.sideEffects.pasteCloudAnswer
            var refused = false
            shell.sideEffects.pasteCloudAnswer = { _, _, _, done in
                done(.init(outcome: .closed, written: 0), 0)
                refused = true
            }
            shell.pasteCloudAnswer(link)
            XCTAssertTrue(refused, "the writer reported a zero-byte refusal")
            XCTAssertNil(task.cloudJournal?.pendingPaste, "the terminal accepted zero bytes")
            shell.sideEffects.pasteCloudAnswer = writer
            shell.pasteCloudAnswer(link)
            harness.waitUntil("the zero-byte refusal can be retried") { worker.typed.contains("After the editor") }
        }
    }

    /// An answer is typed only once saved as given: a save that fails holds it.
    func testAnAnswerWaitsUntilItsGivingIsSaved() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let wait = try question(in: task, harness, cloud)
            let state = Persistence.stateDirectory.path
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: state)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state) }
            let answer = cloud.answer("Yes, renew it", to: wait)
            sync(harness, until: "the answer read") { task.cloudJournal?.line.runner?.toGive.map(\.seq) == [answer] }
            sync(harness, until: "a heartbeat with the answer read") { true }
            XCTAssertEqual(task.cloudJournal?.line.runner?.toGive.map(\.seq), [answer], "not given")
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state)
            try takes("Yes, renew it", worker, in: task, harness)
        }
    }

    /// An answer typed stays delivered after a relaunch before the server
    /// heard of it: Claude, gone on, is never offered it again.
    func testAnAnswerTypedStaysDeliveredAfterARelaunch() throws {
        try withClaudeTask { harness, task, cloud, worker in
            let shell = harness.shell
            shell.cloudJournalCenter.retryDelay = 0
            let wait = try question(in: task, harness, cloud)
            harness.waitUntil("no request on its way") { shell.cloudJournalCenter.performing.isEmpty }
            // Words still to write when the answer comes don't hold it back.
            let line = try XCTUnwrap(task.cloudJournal).line.after(.agent(.said("Renewing needs your OK.")))
            task.cloudJournal?.line = line
            cloud.losesWaitCloses = true
            let answer = cloud.answer("Yes, renew it", to: wait)
            try takes("Yes, renew it", worker, in: task, harness)
            sync(harness, until: "the answer recorded") { task.cloudJournal?.line.runner?.toGive.isEmpty == true }
            harness.waitUntil("its close lost") { shell.cloudJournalCenter.performing.isEmpty }
            task.cloudJournal = try XCTUnwrap(Persistence.load()?.workspaces.first { $0.id == task.id }?.cloudJournal).relaunched
            cloud.losesWaitCloses = false
            shell.syncCloudJournals(snapshot: harness.shownReading())
            harness.waitUntil("its journal read back") { task.cloudJournal?.line.runner != nil }
            XCTAssertEqual(task.cloudJournal?.line.runner?.toGive.map(\.seq), [], "never offered again")
            XCTAssertTrue(cloud.entries.contains { $0.type == "wait.closed" && $0.fields["by"] as? Int == answer }, "delivered")
        }
    }
}

@MainActor
final class CloudJournalLifecycleFlowTests: XCTestCase {
    func testTurningTheSwitchOffClosesItsQuestion() throws {
        try leavingThePage { _, task, _ in try show(task, false) }
    }

    func testClosingATaskClosesItsQuestion() throws {
        try leavingThePage { harness, task, _ in try close(task, harness) }
    }

    /// Its journal goes on once the server is back, after a relaunch.
    func testATaskClosedWhileTheServerIsOutSaysSoAfterARelaunch() throws {
        try leavingThePage { harness, task, cloud in
            let center = harness.shell.cloudJournalCenter
            center.retryDelay = 0
            let wait = try XCTUnwrap(task.cloudJournal?.line.runner?.waits.first)
            let seq = cloud.answer("Before closing", to: wait)
            harness.shell.sideEffects.pasteCloudAnswer = { _, _, _, done in done(.init(outcome: .cancelled, written: 1), 0) }
            sync(harness, until: "the task has a partial paste") { task.cloudJournal?.pendingPaste == seq }
            cloud.isDown = true
            try close(task, harness)
            sync(harness, until: "a try while the server is out") { cloud.missed > 0 }
            harness.waitUntil("the offline request finished") { center.performing.isEmpty }
            XCTAssertTrue(harness.shell.saveState())
            center.retiring = try XCTUnwrap(Persistence.load()?.retiringCloudJournals).elements.map(\.relaunched)
            center.tokens[Self.server]?.readAt = .distantPast
            let token = harness.shell.sideEffects.cloudToken
            harness.shell.sideEffects.cloudToken = { _ in throw CocoaError(.fileReadUnknown) }
            sync(harness, until: "the failed Keychain read is cached") {
                if case .failure? = center.tokens[Self.server]?.answer { return true }
                return false
            }
            XCTAssertEqual(center.retiring.count, 1, "kept")
            XCTAssertNil(try XCTUnwrap(center.retiring.first).pendingPaste, "retirement clears a partial paste")
            let readsAfterRecovery = OSAllocatedUnfairLock(initialState: 0)
            harness.shell.sideEffects.cloudToken = { server in
                readsAfterRecovery.withLock { $0 += 1 }
                return try token(server)
            }
            cloud.isDown = false
            harness.shell.syncCloudJournals(snapshot: harness.shownReading())
            XCTAssertEqual(readsAfterRecovery.withLock { $0 }, 0, "the failed read is held until the next refresh")
            center.tokens[Self.server]?.readAt = .distantPast
        }
    }

    /// A token Access turns down stops the space's tasks and says so by the
    /// switch; they go on once Settings holds another.
    func testATokenTurnedDownWaitsForAnother() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            let center = shell.cloudJournalCenter
            _ = try question(in: task, harness, cloud)
            cloud.turnsTokensDown = true
            try hook(.userPromptSubmit, of: try XCTUnwrap(task.columns.first), in: shell)
            sync(harness, until: "the token turned down") { center.turnedDown[Self.server] != nil }
            sync(harness, until: "a heartbeat after") { true }
            XCTAssertTrue(center.performing.isEmpty, "nothing sent with it")
            XCTAssertFalse(AgentHookCenter.shared.journalsFinalMessages, "final messages dropped meanwhile")
            shell.showSpaceSettings(profileID: task.profileID, tab: .defaults)
            let note = try XCTUnwrap(shell.spaceSettings).defaults.cloudProblemLabel
            harness.waitUntil("the refusal shown") { !note.isHidden }
            XCTAssertTrue(note.stringValue.contains("turned the token down"), note.stringValue)

            cloud.turnsTokensDown = false
            shell.sideEffects.cloudToken = { $0 == Self.server ? NiruxCloud.ServiceToken(clientID: "4f2e.access", clientSecret: "n3w") : nil }
            center.tokens[Self.server]?.readAt = .distantPast
            sync(harness, until: "Claude working on the server") {
                cloud.entries.last { $0.type == "task.status" }?.fields["status"] as? String == "working"
            }
            XCTAssertNil(center.turnedDown[Self.server])
        }
    }

    func testChainedWriteUsesTheOriginalTokenAfterTheCachedTokenChanges() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            let center = shell.cloudJournalCenter
            let server = Self.server
            let old = try XCTUnwrap(try shell.sideEffects.cloudToken(server))
            let new = NiruxCloud.ServiceToken(clientID: "maple.access", clientSecret: "replacement")
            shell.sideEffects.cloudTransport = { request in
                try await MainActor.run {
                    let id = request.value(forHTTPHeaderField: "CF-Access-Client-Id")
                    if request.url?.path == "/tasks" {
                        // The start succeeds with the old client. Its chained write still uses that client.
                        center.tokens[server] = (.success(new), Date())
                    } else if request.httpMethod == "POST" {
                        cloud.turnsTokensDown = id == old.clientID
                        if !cloud.turnsTokensDown { XCTAssertEqual(id, new.clientID) }
                    }
                    return try cloud.answer(request)
                }
            }
            try show(task, true)
            sync(harness, until: "the task start is in flight") { center.performing.contains(task.cloudJournal?.line.key.uuidString ?? "") }
            harness.waitUntil("the chained write refused") { center.turnedDown[server] != nil }
            XCTAssertEqual(center.turnedDown[server]?.token, old)
            sync(harness, until: "the replacement token writes the status") { cloud.entries.contains { $0.type == "task.status" } }
        }
    }

    func testARefusalBelongsToTheClientThatSentTheRequest() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            let center = shell.cloudJournalCenter
            let server = Self.server
            let old = try XCTUnwrap(try shell.sideEffects.cloudToken(server))
            let new = NiruxCloud.ServiceToken(clientID: "maple.access", clientSecret: "replacement")
            shell.sideEffects.cloudTransport = { request in
                try await MainActor.run {
                    let id = request.value(forHTTPHeaderField: "CF-Access-Client-Id")
                    if request.url?.path != "/tasks", request.httpMethod == "POST" {
                        cloud.turnsTokensDown = id == old.clientID
                        if !cloud.turnsTokensDown { XCTAssertEqual(id, new.clientID) }
                    }
                    return try cloud.answer(request)
                }
            }
            try show(task, true)
            sync(harness, until: "the task start is in flight") { center.performing.contains(task.cloudJournal?.line.key.uuidString ?? "") }
            shell.sideEffects.cloudToken = { $0 == server ? new : nil }
            harness.waitUntil("the chained write refused") { center.turnedDown[server] != nil }
            XCTAssertEqual(center.turnedDown[server]?.token, old)
            XCTAssertEqual(try center.tokens[server]?.answer.get(), old)
            shell.showSpaceSettings(profileID: task.profileID, tab: .defaults)
            let defaults = try XCTUnwrap(shell.spaceSettings).defaults
            harness.waitUntil("Settings read the replacement token") { defaults.cloudProblemRead == nil }
            XCTAssertTrue(defaults.cloudProblemLabel.isHidden, "Settings already holds the replacement")
            center.tokens[server]?.readAt = .distantPast
            sync(harness, until: "the replacement token writes the status") { cloud.entries.contains { $0.type == "task.status" } }
        }
    }

    func testSpaceSettingsReportsADeniedKeychainReadOffTheMainThread() throws {
        try withClaudeTask { harness, task, _, _ in
            try show(task, true)
            let main = OSAllocatedUnfairLock(initialState: false)
            harness.shell.sideEffects.cloudToken = { _ in
                main.withLock { $0 = Thread.isMainThread }
                throw CocoaError(.fileReadNoPermission)
            }
            harness.shell.showSpaceSettings(profileID: task.profileID, tab: .defaults)
            let pane = try XCTUnwrap(harness.shell.spaceSettings).defaults
            harness.waitUntil("the token read completed") { pane.cloudProblemRead == nil }
            XCTAssertFalse(main.withLock { $0 })
            XCTAssertFalse(pane.cloudProblemLabel.isHidden)
            XCTAssertTrue(pane.cloudProblemLabel.stringValue.contains(CocoaError(.fileReadNoPermission).localizedDescription))
        }
    }

    func testAServerChangeReplacesThePendingKeychainWarning() throws {
        try withClaudeTask { harness, task, _, _ in
            let shell = harness.shell
            let next = URL(string: "https://spruce.example.com")!
            try show(task, true)
            let started = OSAllocatedUnfairLock(initialState: false)
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }
            shell.sideEffects.cloudToken = { server in
                if server == next { return nil }
                started.withLock { $0 = true }
                gate.wait()
                throw CocoaError(.fileReadNoPermission)
            }
            shell.showSpaceSettings(profileID: task.profileID, tab: .defaults)
            let pane = try XCTUnwrap(shell.spaceSettings).defaults
            harness.waitUntil("the old server's read started") { started.withLock { $0 } }
            let oldRead = try XCTUnwrap(pane.cloudProblemRead)
            let app = NiruxApp()
            app.shell = shell
            XCTAssertTrue(app.writeCloudServer(next))
            harness.waitUntil("the new server's warning") { pane.cloudProblemRead == nil }
            var oldFinished = false
            Task {
                await oldRead.value
                oldFinished = true
            }
            gate.signal()
            harness.waitUntil("the old server's warning task finished") { oldFinished }
            XCTAssertFalse(pane.cloudProblemLabel.isHidden)
            XCTAssertTrue(pane.cloudProblemLabel.stringValue.contains("holds no token"))
        }
    }

    func testJournalHeartbeatsReadTheKeychainOffMain() throws {
        try withClaudeTask { harness, task, _, _ in
            let shell = harness.shell
            let read = shell.sideEffects.cloudToken
            let main = OSAllocatedUnfairLock(initialState: true)
            shell.sideEffects.cloudToken = { server in
                main.withLock { $0 = Thread.isMainThread }
                return try read(server)
            }
            try show(task, true)
            sync(harness, until: "the heartbeat cached the token") { shell.cloudJournalCenter.tokens[Self.server] != nil }
            XCTAssertFalse(main.withLock { $0 })
        }
    }

    func testAProtocolRefusalBelongsToTheTokenSent() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            let center = shell.cloudJournalCenter
            let server = Self.server
            let old = try XCTUnwrap(try shell.sideEffects.cloudToken(server))
            let new = NiruxCloud.ServiceToken(clientID: "maple.access", clientSecret: "replacement")
            shell.sideEffects.cloudTransport = { request in
                try await MainActor.run {
                    cloud.turnsTokensDown = request.value(forHTTPHeaderField: "CF-Access-Client-Id") == old.clientID
                    if cloud.turnsTokensDown { center.tokens[server] = (.success(new), Date()) }
                    return try cloud.answer(request)
                }
            }
            try show(task, true)
            sync(harness, until: "the protocol request started") { center.protocolRequests[server] != nil }
            harness.waitUntil("the protocol refused") { center.turnedDown[server] != nil }
            XCTAssertEqual(center.turnedDown[server]?.token, old)
            sync(harness, until: "the task shown with the replacement token") { cloud.entries.contains { $0.type == "task.status" } }
        }
    }

    /// A start whose answer was lost may have made the task: closed, it
    /// still says it stopped there.
    func testATaskWhoseStartWentUnansweredSaysItStopped() throws {
        try withClaudeTask { harness, task, cloud, _ in
            harness.shell.cloudJournalCenter.retryDelay = 0
            cloud.losesStartAnswers = true
            try show(task, true)
            sync(harness, until: "the task made, its answer lost") { !cloud.started.isEmpty }
            try close(task, harness)
            cloud.losesStartAnswers = false
            sync(harness, until: "Claude stopped there") {
                cloud.entries.last { $0.type == "task.status" }?.fields["status"] as? String == "stopped"
            }
        }
    }

    /// The task starts over at once on the server set; the old one hears it
    /// stopped once it answers again.
    func testAnotherServerShowsTheTaskThereAtOnce() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let shell = harness.shell
            shell.cloudJournalCenter.retryDelay = 0
            let wait = try question(in: task, harness, cloud)
            let other = URL(string: "https://other.example.com")!
            let otherCloud = JournalCloud()
            let token = NiruxCloud.ServiceToken(clientID: "4f2e.access", clientSecret: "s3cr3t")
            shell.sideEffects.cloudToken = { [Self.server, other].contains($0) ? token : nil }
            shell.sideEffects.cloudTransport = { request in
                try await MainActor.run { try (request.url?.host == other.host ? otherCloud : cloud).answer(request) }
            }
            cloud.isDown = true
            let app = NiruxApp()
            app.shell = shell
            shell.cloudJournalCenter.protocols[other] = 1
            shell.cloudJournalCenter.retryAt[other.absoluteString] = Date().addingTimeInterval(600)
            XCTAssertTrue(app.writeCloudServer(other))
            sync(harness, until: "its question on the server set") { otherCloud.entries.contains { $0.type == "wait.opened" } }
            XCTAssertEqual(task.cloudJournal?.server, other)
            cloud.isDown = false
            sync(harness, until: "its question closed on the old one, Claude stopped there") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["wait"] as? String == wait && $0.fields["by"] == nil }
                    && cloud.entries.last { $0.type == "task.status" }?.fields["status"] as? String == "stopped"
            }
        }
    }

    /// A switch whose file can't be read leaves the task as it is.
    func testASwitchThatCantBeReadLeavesTheTaskAsItIs() throws {
        try withClaudeTask { harness, task, cloud, _ in
            _ = try question(in: task, harness, cloud)
            let file = try XCTUnwrap(SpaceDefaultsStore(spaceID: task.profileID)).fileURL
            for contents in [#"{"cloudJournal": "on"}"#, "{"] {
                try Data(contents.utf8).write(to: file)
                for _ in 0..<3 { sync(harness, until: "a heartbeat") { true } }
                XCTAssertNotNil(task.cloudJournal, contents)
                XCTAssertTrue(harness.shell.cloudJournalCenter.retiring.isEmpty, "nothing retiring: \(contents)")
            }
        }
    }

    /// A journal its server can't take for a week goes.
    func testAJournalRetiringForAWeekGoes() throws {
        try withClaudeTask { harness, task, cloud, _ in
            let center = harness.shell.cloudJournalCenter
            _ = try question(in: task, harness, cloud)
            cloud.isDown = true
            try close(task, harness)
            sync(harness, until: "a try while the server is out") { cloud.missed > 0 }
            sync(harness, until: "a heartbeat after") { true }
            XCTAssertEqual(center.retiring.count, 1, "kept while the server is out")
            center.retiring[0].retiredAt?.addTimeInterval(-7 * 86_400)
            sync(harness, until: "the journal gone") { center.retiring.isEmpty }
        }
    }

    /// Once `leave` takes the task off the page, its question closes
    /// unanswered, it shows as stopped, and nothing more is written or typed.
    private func leavingThePage(_ leave: (UIFlowHarness, WorkspaceState, JournalCloud) throws -> Void) throws {
        try withClaudeTask { harness, task, cloud, worker in
            let wait = try question(in: task, harness, cloud)
            try leave(harness, task, cloud)
            sync(harness, until: "its question closed unanswered, Claude stopped") {
                cloud.entries.contains { $0.type == "wait.closed" && $0.fields["wait"] as? String == wait && $0.fields["by"] == nil }
                    && cloud.entries.last { $0.type == "task.status" }?.fields["status"] as? String == "stopped"
            }
            let center = harness.shell.cloudJournalCenter
            sync(harness, until: "nothing left to retire") { center.retiring.isEmpty }
            cloud.answer("Yes, renew it", to: wait)
            sync(harness, until: "a heartbeat after") { true }
            XCTAssertNil(task.cloudJournal)
            XCTAssertTrue(center.performing.isEmpty, "nothing read or written")
        }
    }
}

/// A stand-in Claude Code in the middle of a turn: it says it works, as 2.1.353
/// does, and draws its prompt box.
@MainActor
struct WorkingClaude {
    let printer: AgentPrinter
    var transcript: URL { printer.folder.appending(path: "transcript.jsonl") }

    nonisolated static let working = AgentPrinter.status("state=working:app=claude-code")
    nonisolated static let blocked = AgentPrinter.status("state=blocked:kind=permission:app=claude-code")
    nonisolated static let idle = AgentPrinter.status("state=idle:app=claude-code")
    nonisolated static let done = AgentPrinter.status("state=done:app=claude-code")
    static let rule = String(repeating: "─", count: 30) + "\r\n"
    static func screen(_ box: String = "", above: String = "") -> String {
        "\u{1B}[2J\u{1B}[H● Reading the notes\r\n\r\n\(above)\(rule)❯\u{A0}\(box)\r\n\(rule)  ⏸ manual mode on"
    }

    func command() throws -> String {
        try Data().write(to: transcript)
        try FileManager.default.createDirectory(at: printer.folder.appending(path: "sessions"), withIntermediateDirectories: true)
        // Read there where the system lets one read its environment, else in Nirux's.
        return "export CLAUDE_CONFIG_DIR=\(printer.folder.path.shellQuoted); "
            + (try printer.command(named: "claude", printing: Self.working + Self.screen()))
    }

    /// Its session record; `json` nil: none.
    func record(_ json: String?, of claude: ProcessInstance) throws {
        let file = printer.folder.appending(path: "sessions/\(claude.pid).json")
        try? FileManager.default.removeItem(at: file)
        if let json { try Data(json.utf8).write(to: file) }
    }

    static func idling() -> String { #"{"status":"idle","statusUpdatedAt":\#(Date().timeIntervalSince1970 * 1000)}"# }
    static func busy(_ more: String = "") -> String { #"{"status":"busy","statusUpdatedAt":\#(Date().timeIntervalSince1970 * 1000)\#(more)}"# }

    /// It reads, into its turn, a message queued with the Enter of `time`.
    func reads(enteredAt time: TimeInterval, from origin: String = "human") throws {
        try write(#"{"type":"attachment","timestamp":"\#(Self.stamp(time + 0.005))","#
            + #""attachment":{"type":"queued_command","prompt":"x","origin":{"kind":"\#(origin)"}}}"#)
    }

    /// It opens a turn with a prompt sent with the Enter of `time`, queued until then or not.
    func opensTurn(_ id: String, enteredAt time: TimeInterval, queued: Bool) throws {
        let now = Self.stamp(Date().timeIntervalSince1970)
        if queued {
            try write(#"{"type":"queue-operation","operation":"enqueue","timestamp":"\#(Self.stamp(time + 0.005))","content":"x"}"#)
            try write(#"{"type":"queue-operation","operation":"dequeue","timestamp":"\#(now)"}"#)
        }
        try write(Self.prompt(id, from: queued ? "queued" : "typed", at: now))
    }

    static func prompt(_ id: String, from source: String = "typed", at stamp: String = stamp(Date().timeIntervalSince1970)) -> String {
        #"{"type":"user","origin":{"kind":"human"},"promptId":"\#(id)","promptSource":"\#(source)","#
            + #""timestamp":"\#(stamp)","message":{"role":"user","content":"x"}}"#
    }

    /// It stops its turn at an Esc.
    func stops() throws {
        try write(#"{"type":"user","timestamp":"\#(Self.stamp(Date().timeIntervalSince1970))","message":{"role":"user","content":"#
            + #"[{"type":"text","text":"[Request interrupted by user]"}]}}"#)
    }

    private static func stamp(_ time: TimeInterval) -> String {
        Date(timeIntervalSince1970: time).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    private func write(_ line: String) throws { try Self.write(line, to: transcript) }

    static func write(_ line: String, to transcript: URL) throws {
        let handle = try FileHandle(forWritingTo: transcript)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + "\n").utf8))
    }
}

/// A message from the phone to an agent at work goes into its turn, if its
/// empty prompt is all it shows; its Enter, if nothing happened since.
@MainActor
final class DirectMidTurnFlowTests: XCTestCase {
    private static let text = "Check my notebook"

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    private struct Turn {
        let harness: UIFlowHarness
        let task: WorkspaceState
        let column: ColumnState
        let pty: PtySession
        let front: ForegroundProcess
        let cloud: JournalCloud
        let printer: AgentPrinter
        var claude: WorkingClaude { WorkingClaude(printer: printer) }
        var shell: NiruxShellView { harness.shell }
        var received: String { printer.received }
        var box: DirectMailbox? { task.cloudJournal.flatMap { shell.cloudJournalCenter.mail[$0.line.key] } }

        /// Its terminal's clock stands still: what just happened there stays recent.
        func stopClock() {
            let now = pty.clock()
            pty.clock = { now }
        }

        /// The message left in its box goes, sent from the Mac, then `read`: as before it came.
        func clear(saying words: String, read: () throws -> Void) throws {
            cloud.directText = nil
            (pty.midTurnPause, pty.codexPatience) = (0.02, 5)
            pty.sendRaw("\r")
            try read()
            try printer.say(words)
            harness.waitUntil("its prompt again") {
                printer.hasSaidAll && pty.saysItWorks(front) && pty.promptShows(nil, of: front) && !pty.hasPromptDraft
            }
            shell.presentToast("Cleared", tone: .info)
        }
    }

    private func withClaudeAtWork(_ body: (Turn) throws -> Void) throws {
        let folder = try temporaryFolder("nirux-mid-turn")
        let printer = AgentPrinter(folder: folder)
        let command = try WorkingClaude(printer: printer).command()
        try withTask(.claude, workerCommand: { _ in command }) { harness, task, cloud, _ in
            setenv("CLAUDE_CONFIG_DIR", folder.path, 1)
            defer { unsetenv("CLAUDE_CONFIG_DIR") }
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            pty.midTurnPause = 0.02
            cloud.version = 7
            (cloud.direct, cloud.stops) = (true, true)
            _ = try question(in: task, harness, cloud)
            sync(harness, until: "the proven session") { cloud.offered != nil }
            let front = try XCTUnwrap(pty.foregroundProcess(snapshot: harness.shownReading()))
            let turn = Turn(harness: harness, task: task, column: column, pty: pty, front: front, cloud: cloud, printer: printer)
            try start(turn)
            try body(turn)
        }
    }

    /// A turn of its begins, its prompt empty.
    private func start(_ turn: Turn) throws {
        try turn.claude.record(WorkingClaude.busy(), of: turn.front.instance)
        try submit(turn)
        turn.harness.waitUntil("its empty prompt") { turn.pty.saysItWorks(turn.front) && turn.pty.promptShows(nil, of: turn.front) }
    }

    private func submit(_ turn: Turn) throws {
        try hook(.userPromptSubmit, of: turn.column, in: turn.shell, transcript: turn.claude.transcript.path, promptID: "turn")
    }

    /// Heartbeats until `words` and their Enter reached it, `times` in all.
    private func enters(_ turn: Turn, _ words: String = text, times: Int = 1) {
        poll(turn, until: "“\(words)” and its Enter") {
            turn.received.components(separatedBy: "\u{1B}[200~\(words)\u{1B}[201~\n").count == times + 1
        }
    }

    /// Heartbeats, the next poll due at once, until `done`.
    private func poll(_ turn: Turn, until what: String, _ done: @escaping @MainActor () -> Bool) {
        sync(turn.harness, seeing: turn.cloud, until: what) {
            turn.box?.next = .distantPast
            return done()
        }
    }

    /// A poll that starts now: one already on its way tells of the turn before.
    private func pollOnce(_ turn: Turn, _ why: String) {
        turn.harness.waitUntil("the last poll's end: \(why)") { turn.box?.busy == false }
        let before = turn.cloud.polls
        poll(turn, until: "a poll: \(why)") { turn.cloud.polls > before }
        turn.harness.waitUntil("its end: \(why)") { turn.box?.busy == false }
    }

    /// Nirux's Esc, as its Enter, goes only to the agent it was for.
    func testEscGoesToNoOtherProgram() throws {
        try withClaudeAtWork { turn in
            XCTAssertNotNil(turn.pty.sendInterrupt(keepingInFront: turn.front.instance))
            turn.harness.waitUntil("the Esc read") { turn.received.hasSuffix("\u{1B}") }
            XCTAssertEqual(kill(turn.front.instance.pid, SIGSTOP), 0)
            turn.harness.waitUntil("its shell in front") { turn.pty.foregroundProcess(snapshot: turn.harness.shownReading())?.name != "claude" }
            XCTAssertNil(turn.pty.sendInterrupt(keepingInFront: turn.front.instance))
        }
    }

    /// Ends the turn as its agent does, or starts the next.
    private func say(_ words: String, _ turn: Turn) throws {
        try turn.printer.say(words)
        turn.harness.waitUntil("all said") { turn.printer.hasSaidAll && turn.pty.readWritten() == true }
    }

    private func offeredTurn(_ turn: Turn, _ why: String) -> String? {
        pollOnce(turn, why)
        return turn.cloud.turns.last ?? nil
    }

    /// A phone asks to stop the turn offered, until `outcome`: what the
    /// agent does once the Esc reached it, nil where none may.
    private func checkStop(_ turn: Turn, _ why: String, _ outcome: String, atEsc act: (@MainActor () throws -> Void)?) throws {
        XCTAssertNotNil(offeredTurn(turn, why), why)
        let (received, outcomes) = (turn.received, turn.cloud.stopOutcomes)
        turn.cloud.askStop()
        if let act {
            poll(turn, until: "the Esc: \(why)") { turn.received != received }
            XCTAssertEqual(turn.cloud.stopOutcomes, outcomes, why)
            try act()
        }
        poll(turn, until: "\(outcome): \(why)") { turn.cloud.stopOutcomes.count > outcomes.count }
        XCTAssertEqual(turn.cloud.stopOutcomes, outcomes + [outcome], why)
        XCTAssertEqual(turn.received.dropFirst(received.count), act == nil ? "" : "\u{1B}", why)
    }

    func testLiveScreenLinkChecksTheWholeWatchBeforeEachPull() throws {
        try withClaudeAtWork { turn in
            _ = try livePull(turn.shell, turn.task, turn.pty, turn.front)
            let journal = try XCTUnwrap(turn.task.cloudJournal)
            let binding = try XCTUnwrap(journal.conversation)
            let mailbox = try XCTUnwrap(turn.box)
            let mark = try XCTUnwrap(turn.pty.stoppableTurn(of: turn.front))
            let id = try XCTUnwrap(mailbox.name(of: mark))
            let task = try XCTUnwrap(journal.line.taskID)
            let after = try XCTUnwrap(turn.cloud.entries.last { $0.type == "message" }?.seq)
            XCTAssertEqual(journal.line.liveScreenAfter, after)
            let reference = ScreenReference()
            @MainActor func pull(_ space: String, _ target: UUID, _ turnID: UUID) throws -> LiveScreenPreview? {
                let row = try JSONDecoder().decode(NiruxCloud.TaskSummary.self, from: JSONSerialization.data(withJSONObject: [
                    "id": task, "title": "Synthetic", "owner": "mac", "wanted": "mac", "status": "working",
                    "space": ["id": space, "name": "Synthetic", "order": 0],
                    "directMessagesV1": ["mode": "send", "target": target.uuidString, "seenAt": "now"],
                    "directInterruptV1": ["turn": turnID.uuidString, "seenAt": "now"]
                ]))
                let request = try XCTUnwrap(LiveScreenScope(row))
                return try turn.shell.sampleScreen(request, server: Self.server, reference: reference)
            }
            let space = turn.task.profileID
            XCTAssertNil(try pull(space, binding.target, id))
            try say(WorkingClaude.screen(above: "The sea moves\r\n"), turn)
            XCTAssertEqual(try pull(space, binding.target, id), .init(turn: id, after: after, text: "The sea"))
            XCTAssertThrowsError(try pull(space + "x", binding.target, id))
            XCTAssertNil(try pull(space, binding.target, id))
            XCTAssertThrowsError(try pull(space, UUID(), id))
            XCTAssertThrowsError(try pull(space, binding.target, UUID()))
            XCTAssertNil(mailbox.name(of: nil))
            XCTAssertThrowsError(try pull(space, binding.target, id))
            XCTAssertEqual(mailbox.name(of: mark), id)
        }
    }

    func testLiveScreenPullsCoalesceOutputAndRecheckAccessAfterReading() throws {
        try withClaudeAtWork { turn in
            var captures = 0
            var revoke = false
            let shell = turn.shell
            let reader = LiveScreenReader { pty, surface in
                captures += 1
                let screen = TerminalScreenText.strictActiveScreen(pty.terminalSession, on: surface)
                if revoke { shell.noteAway(missing: [.screenUnlocked]) }
                return screen
            }
            let read = try liveReader(shell, turn.task, turn.pty, turn.front, reader: reader)
            try say(WorkingClaude.screen(above: "Before watching\r\n"), turn)
            XCTAssertEqual(captures, 0)
            XCTAssertNil(read())
            let idle = CFAbsoluteTimeGetCurrent()
            for _ in 0..<12 { XCTAssertNil(read()) }
            XCTAssertEqual(captures, 1)
            print("Live screen unchanged ms per pull", (CFAbsoluteTimeGetCurrent() - idle) * 1000 / 12)
            let burst = (1...24).map { WorkingClaude.screen(above: "Before watching wave \($0) grows\r\n") }
            try say(burst.joined(), turn)
            let start = CFAbsoluteTimeGetCurrent()
            XCTAssertEqual(read(), "wave 24")
            print("Live screen burst ms per pull", (CFAbsoluteTimeGetCurrent() - start) * 1000)
            XCTAssertEqual(captures, 2)
            revoke = true
            try say(WorkingClaude.screen(above: "Before watching wave 24 grows higher now\r\n"), turn)
            XCTAssertNil(read())
            XCTAssertEqual(captures, 3)
            XCTAssertNil(read())
            XCTAssertEqual(captures, 3)
        }
    }

    func testLiveScreenEachPhoneAndReconnectStartsPrivate() throws {
        try withClaudeAtWork { turn in
            let pull = try livePull(turn.shell, turn.task, turn.pty, turn.front)
            let first = LiveScreenReader()
            XCTAssertNil(pull(first))
            try say(WorkingClaude.screen(above: "The sea mov\r\n"), turn)
            XCTAssertEqual(pull(first), "The sea")
            let second = LiveScreenReader()
            XCTAssertNil(pull(second))
            XCTAssertEqual(pull(first), "The sea")
            try say(WorkingClaude.screen(above: "The sea moves toward us\r\n"), turn)
            XCTAssertEqual(pull(second), "toward")
            XCTAssertEqual(pull(first), "The sea moves toward")
            let reconnected = LiveScreenReader()
            XCTAssertNil(pull(reconnected))
            try say(WorkingClaude.screen(above: "The sea moves toward us beyond shore\r\n"), turn)
            XCTAssertEqual(pull(reconnected), "beyond")
            XCTAssertEqual(pull(second), "toward us beyond")
        }
    }

    func testLiveScreenStartsPrivateAfterDurableOutputLockAndDisable() throws {
        try withClaudeAtWork { turn in
            let shell = turn.shell
            let pull = try livePull(shell, turn.task, turn.pty, turn.front)
            var reader = LiveScreenReader()
            XCTAssertNil(pull(reader))
            try say(WorkingClaude.screen(above: "We go at\r\n"), turn)
            XCTAssertEqual(pull(reader), "We go")

            // Link replaces the reader when the journal commits agent text.
            reader = LiveScreenReader()
            XCTAssertNil(pull(reader))
            try say(WorkingClaude.screen(above: "We go at 6 am\r\n"), turn)
            XCTAssertEqual(pull(reader), "6")

            shell.noteAway(missing: [.screenUnlocked])
            XCTAssertNil(pull(reader))
            try say(WorkingClaude.screen(above: "We go at 6 am on\r\n"), turn)
            shell.noteAway(missing: [])
            XCTAssertNil(pull(reader))
            try say(WorkingClaude.screen(above: "We go at 6 am on May 1\r\n"), turn)
            XCTAssertEqual(pull(reader), "May")

            let app = NiruxApp()
            app.shell = shell
            defer { app.shell = nil }
            XCTAssertTrue(app.writeCloudLiveScreens(false))
            try say(WorkingClaude.screen(above: "We go at 6 am on May 10\r\n"), turn)
            XCTAssertTrue(app.writeCloudLiveScreens(true))
            XCTAssertNil(pull(reader), "even if no pull observed the disabled state")
            reader = LiveScreenReader()
            XCTAssertNil(pull(reader))
            try say(WorkingClaude.screen(above: "We go at 6 am on May 10 and 11\r\n"), turn)
            XCTAssertEqual(pull(reader), "and")
        }
    }

    func testLiveScreenResetsAfterExceedingTheUTF8Limit() throws {
        try withCodexAtWork { turn, _ in
            var body = "• Ready"
            let reader = LiveScreenReader { _, _ in body + "\n›\nesc to interrupt" }
            let read = try liveReader(turn.shell, turn.task, turn.pty, turn.front, reader: reader)
            @MainActor func append(_ words: String) throws -> String? {
                body += words
                try say(".", turn)
                return read()
            }
            XCTAssertNil(read())
            let limit = String(repeating: "é ", count: 5458) + "é"
            XCTAssertEqual(try append(" " + limit + " x")?.utf8.count, 16_376)
            XCTAssertNil(try append(" y"))
            XCTAssertNil(try append(" z"))
            XCTAssertEqual(try append(" new words"), "new")
        }
    }

    func testLiveScreenRequiresDirectInterruptAndTheSameTurnOnEveryPull() throws {
        try withClaudeAtWork { turn in
            let center = turn.shell.cloudJournalCenter
            var captures = 0
            let reader = LiveScreenReader { pty, surface in
                captures += 1
                return TerminalScreenText.strictActiveScreen(pty.terminalSession, on: surface)
            }
            let read = try liveReader(turn.shell, turn.task, turn.pty, turn.front, reader: reader)
            XCTAssertNil(read())
            try say(WorkingClaude.screen(above: "The sea moves\r\n"), turn)
            XCTAssertEqual(read(), "The sea")
            center.stopServers.remove(Self.server)
            XCTAssertNil(read())
            center.stopServers.insert(Self.server)
            XCTAssertNil(read())
            try say(WorkingClaude.screen(above: "The sea moves toward us\r\n"), turn)
            XCTAssertEqual(read(), "toward")
            center.directServers.remove(Self.server)
            XCTAssertNil(read())
            center.directServers.insert(Self.server)
            XCTAssertNil(read())
            let before = captures
            let old = try XCTUnwrap(turn.pty.stoppableTurn(of: turn.front))
            try say(WorkingClaude.idle, turn)
            try say(WorkingClaude.working, turn)
            try start(turn)
            XCTAssertNotEqual(try XCTUnwrap(turn.pty.stoppableTurn(of: turn.front)), old)
            try say(WorkingClaude.screen(above: "The sea moves toward us beyond shore\r\n"), turn)
            XCTAssertNil(read())
            XCTAssertEqual(captures, before)
        }
    }

    func testLiveScreenRejectsLeadIdentityEvenAfterTheSpaceIsGone() throws {
        try withClaudeAtWork { turn in
            let task = turn.task
            let read = try liveReader(turn.shell, task, turn.pty, turn.front)
            XCTAssertNil(read())
            try say(WorkingClaude.screen(above: "The sea moves\r\n"), turn)
            XCTAssertEqual(read(), "The sea")
            task.cloudJournal?.leadGeneration = UUID()
            XCTAssertNil(read())
            task.cloudJournal?.leadGeneration = nil
            XCTAssertNil(read())
            try say(WorkingClaude.screen(above: "The sea moves toward us\r\n"), turn)
            XCTAssertEqual(read(), "toward")
            task.leadAgentUUID = turn.column.agentUUID
            XCTAssertFalse(task.isLead)
            XCTAssertNil(read())
            task.leadAgentUUID = nil
            XCTAssertNil(read())
            try say(WorkingClaude.screen(above: "The sea moves toward us beyond shore\r\n"), turn)
            XCTAssertEqual(read(), "beyond")
            var environment = try XCTUnwrap(turn.column.launchEnvironment)
            environment[LeadChannel.environmentKey] = "1"
            turn.column.setLaunch(directory: task.cwd, environment: environment)
            XCTAssertNil(read())
        }
    }

    func testLiveScreenClaudeClearsOnEditorSpaceAndTurnChanges() throws {
        try withClaudeAtWork { turn in
            let shell = turn.shell
            let read = try liveReader(shell, turn.task, turn.pty, turn.front)
            XCTAssertNil(read())
            try say(WorkingClaude.screen(above: "The sea moves\r\n"), turn)
            XCTAssertEqual(read(), "The sea")
            XCTAssertEqual(read(), "The sea")
            let shares = shell.sideEffects.sharesTerminalInput
            shell.sideEffects.sharesTerminalInput = { _, _ in true }
            XCTAssertNil(read())
            shell.sideEffects.sharesTerminalInput = shares
            XCTAssertNil(read())
            try say(WorkingClaude.screen(above: "The sea moves toward us\r\n"), turn)
            XCTAssertEqual(read(), "toward")
            turn.column.surfaceChanged(attached: false)
            turn.column.surfaceChanged(attached: true)
            XCTAssertNil(read(), "a replacement can reuse the same address")
            XCTAssertNil(read(), "the new surface starts private")
            try show(turn.task, false)
            XCTAssertNil(read())
            try show(turn.task, true)
            XCTAssertNil(read())
            try say(WorkingClaude.screen(above: "The sea moves toward us beyond shore\r\n"), turn)
            XCTAssertEqual(read(), "beyond")
            try say(WorkingClaude.idle, turn)
            XCTAssertNil(read())
        }
    }

    private func paintCodex(_ text: String, _ turn: Turn) throws {
        try say("\u{1B}[2J\u{1B}[H\(text)\r\n› Ask Codex to do anything\r\nesc to interrupt", turn)
    }

    func testLiveScreenCodexRestartsPrivatelyAfterAnAmbiguousRedraw() throws {
        try withCodexAtWork { turn, _ in
            let pull = try livePull(turn.shell, turn.task, turn.pty, turn.front)
            for (before, redraw) in [
                ("I was already here\r\nI", "I was already here\r\nA new beginning"),
                ("Status\r\nEarlier private result\r\nStatus", "Status\r\nEarlier private result\r\nA new beginning"),
                ("Reading\r\nEarlier private result\r\nWriting", "Writing\r\nEarlier private result\r\nA new beginning"),
                ("⠋ Working\r\nEarlier private result\r\n⠙", "⠙ Working\r\nEarlier private result\r\nA new beginning")
            ] {
                let reader = LiveScreenReader()
                try paintCodex(before, turn)
                XCTAssertNil(pull(reader))
                try paintCodex(redraw, turn)
                XCTAssertNil(pull(reader))
                try paintCodex(redraw + " in private", turn)
                XCTAssertNil(pull(reader))
                try paintCodex(redraw + " in private then fresh words", turn)
                XCTAssertEqual(pull(reader), "then fresh")
            }
        }
    }

    func testLiveScreenCodexRejectsNewTargetAndDraft() throws {
        try withCodexAtWork { turn, _ in
            let read = try liveReader(turn.shell, turn.task, turn.pty, turn.front)
            try paintCodex("• The river", turn)
            XCTAssertNil(read())
            try paintCodex("• The river flows past town", turn)
            XCTAssertEqual(read(), "flows past")
            let original = try XCTUnwrap(turn.task.cloudJournal?.conversation)
            turn.task.cloudJournal?.conversation = .init(worker: original.worker, session: original.session, target: UUID(), process: original.process)
            XCTAssertNil(read())
            turn.task.cloudJournal?.conversation = original
            XCTAssertNil(read())
            turn.pty.sendRaw("private")
            try paintCodex("• The river flows past town to the sea", turn)
            XCTAssertNil(read())
        }
    }

    /// The turn keeps its name until it ends, and one Esc stops it and no other.
    func testAStopEndsTheTurnItNames() throws {
        try withClaudeAtWork { turn in
            let name = try XCTUnwrap(offeredTurn(turn, "its turn"))
            let shares = turn.shell.sideEffects.sharesTerminalInput
            turn.shell.sideEffects.sharesTerminalInput = { _, _ in true }
            XCTAssertNil(offeredTurn(turn, "a tool reads the terminal"))
            turn.shell.sideEffects.sharesTerminalInput = shares
            XCTAssertEqual(offeredTurn(turn, "the same turn"), name)
            turn.cloud.losesStopOutcome = true
            try checkStop(turn, "at work", "interrupted") {
                try turn.claude.stops()
                try self.say(WorkingClaude.idle + WorkingClaude.screen(), turn)
            }
            XCTAssertNotEqual(turn.pty.cachedAgentState, .working)
            XCTAssertNil(offeredTurn(turn, "at rest"))
            try say(WorkingClaude.working, turn)
            try start(turn)
            XCTAssertNotEqual(try XCTUnwrap(offeredTurn(turn, "its next turn")), name)
            // Its background agent works on after its Stop.
            try hook(.stop, of: turn.column, in: turn.shell)
            XCTAssertTrue(turn.pty.saysItWorks(turn.front))
            XCTAssertNil(offeredTurn(turn, "its prompt free"))
        }
    }

    /// What to do instead goes in right after the Stop.
    func testAMessageFollowsAStop() throws {
        try withClaudeAtWork { turn in
            try checkStop(turn, "at work", "interrupted") {
                try turn.claude.stops()
                try turn.claude.record(WorkingClaude.idling(), of: turn.front.instance)
                try self.say(WorkingClaude.idle + WorkingClaude.screen(), turn)
            }
            try turn.printer.answer(paste: WorkingClaude.screen(Self.text), enter: WorkingClaude.screen())
            turn.cloud.directText = Self.text
            enters(turn)
            try submit(turn)
            poll(turn, until: "the message") { turn.cloud.outcomes == ["delivered"] }
        }
    }

    /// A terminal whose output isn't read any more holds both keys, and the
    /// interface doesn't wait for it as long as for an agent that draws.
    func testAStuckTerminalTakesNoKey() throws {
        try withClaudeAtWork { turn in
            let isFree = DispatchSemaphore(value: 0)
            defer {
                turn.cloud.onStopTaken = nil
                for _ in 0..<2 { isFree.signal() }
            }
            turn.pty.promptPatience = 60
            turn.cloud.onStopTaken = { turn.pty.readQueue.async { isFree.wait() } }
            try checkStop(turn, "stuck", "refused", atEsc: nil)
            isFree.signal()
            checkUnsent(turn, "stuck") { $0.pty.readQueue.async { isFree.wait() } }
        }
    }

    /// Told as the agent shows it: gone on with the message it held, its
    /// prompt given back, over just before, or not shown.
    func testAStopTellsWhatBecameOfTheTurn() throws {
        try withClaudeAtWork { turn in
            let cloud = turn.cloud
            try turn.printer.answer(paste: WorkingClaude.screen(Self.text), enter: WorkingClaude.screen())
            cloud.directText = Self.text
            enters(turn)
            try submit(turn)
            poll(turn, until: "the message") { cloud.outcomes == ["delivered"] }
            let enteredAt = turn.pty.lastInputAt
            let name = offeredTurn(turn, "a message not read yet")
            try checkStop(turn, "a message not read yet", "interrupted resumed") {
                try turn.claude.stops()
                try turn.claude.opensTurn("next", enteredAt: enteredAt, queued: true)
            }
            XCTAssertEqual(turn.pty.cachedAgentState, .working)
            poll(turn, until: "its message read") { cloud.outcomes == ["delivered", "active"] }
            XCTAssertNotEqual(offeredTurn(turn, "the turn of that message"), name)
            try checkStop(turn, "its end crossed the Esc", "refused turn-over") {
                try self.say(WorkingClaude.done, turn)
                try self.hook(.stop, of: turn.column, in: turn.shell)
            }
            try say(WorkingClaude.working, turn)
            try start(turn)
            try checkStop(turn, "the same, a draft in its box", "refused turn-over") {
                try self.say(WorkingClaude.idle + WorkingClaude.screen("my draft"), turn)
                try self.hook(.stop, of: turn.column, in: turn.shell, at: turn.pty.agentTurnInterruptedAt - 0.01)
            }
            try say(WorkingClaude.working + WorkingClaude.screen(), turn)
            try start(turn)
            try checkStop(turn, "before its first word", "interrupted returned") {
                try self.say(WorkingClaude.idle + WorkingClaude.screen("Clean up"), turn)
            }
            XCTAssertTrue(turn.pty.hasPromptDraft)
            try say(WorkingClaude.working + WorkingClaude.screen(), turn)
            try start(turn)
            try checkStop(turn, "Claude hangs", "uncertain") {}
            XCTAssertNil(offeredTurn(turn, "a second Esc"))
        }
    }

    /// Granted, yet nothing goes to an agent that ended that turn, asks
    /// something, or left the front.
    func testAStopPressesNothingOnceItsTurnIsOverOrWaits() throws {
        try withClaudeAtWork { turn in
            let cloud = turn.cloud
            turn.pty.sendRaw("my draft")
            turn.harness.waitUntil("a draft") { turn.received.hasSuffix("my draft") }
            defer { cloud.onStopTaken = nil }
            cloud.onStopTaken = { try self.say(WorkingClaude.blocked, turn) }
            try checkStop(turn, "a dialog", "refused question", atEsc: nil)
            try checkStop(turn, "still that dialog", "refused question", atEsc: nil)
            let line = try XCTUnwrap(turn.task.cloudJournal?.line.key)
            cloud.onStopTaken = { turn.shell.cloudJournalCenter.pasting.insert(line) }
            try say(WorkingClaude.working, turn)
            try checkStop(turn, "a paste on its way", "refused", atEsc: nil)
            turn.shell.cloudJournalCenter.pasting.remove(line)
            cloud.onStopTaken = { try self.hook(.stop, of: turn.column, in: turn.shell) }
            try checkStop(turn, "its turn over", "refused turn-over", atEsc: nil)
            cloud.onStopTaken = { XCTAssertEqual(kill(turn.front.instance.pid, SIGSTOP), 0) }
            try start(turn)
            try checkStop(turn, "suspended", "refused agent-gone", atEsc: nil)
        }
    }

    /// Typed is not read: the phone hears "read" when Claude's transcript
    /// shows it, and only then may the next message go.
    func testAMessageGoesIntoTheTurnAndTheNextOnceClaudeReadIt() throws {
        try withClaudeAtWork { turn in
            let cloud = turn.cloud
            try turn.printer.answer(paste: WorkingClaude.screen(Self.text), enter: WorkingClaude.screen("Press up to edit queued messages"))
            turn.pty.midTurnPause = 0.2
            let paste = turn.shell.sideEffects.pasteCloudAnswer
            var pastedAt = TimeInterval.infinity
            turn.shell.sideEffects.pasteCloudAnswer = { pty, text, process, done in
                paste(pty, text, process) { result, at in
                    pastedAt = Date().timeIntervalSince1970
                    done(result, at)
                }
            }
            cloud.directText = Self.text
            enters(turn)
            try submit(turn)
            poll(turn, until: "sent in the middle of the turn") { cloud.outcomes == ["delivered"] }
            XCTAssertGreaterThanOrEqual(turn.pty.lastInputAt - pastedAt, 0.2, "a dialog open before the paste has said so")
            XCTAssertGreaterThanOrEqual(PtySession().midTurnPause, 0.15)
            XCTAssertLessThanOrEqual(PtySession().codexPatience, 0.8)
            XCTAssertNil(turn.shell.toast)

            let enteredAt = turn.pty.lastInputAt
            cloud.directText = "And the second page"
            turn.box?.watch?.until = 0
            pollOnce(turn, "queued, not read")
            XCTAssertEqual(cloud.outcomes, ["delivered"])
            XCTAssertEqual(cloud.takes, 1)
            try turn.printer.say(WorkingClaude.blocked)
            turn.harness.waitUntil("a dialog") { !turn.pty.saysItWorks(turn.front) }
            turn.box?.watch?.until = 0
            pollOnce(turn, "a dialog that stays")
            XCTAssertNotNil(turn.box?.watch, "its turn isn’t over")

            try turn.printer.answer(paste: WorkingClaude.screen("And the second page"), enter: WorkingClaude.screen())
            try turn.claude.reads(enteredAt: enteredAt)
            try turn.printer.say(WorkingClaude.working + WorkingClaude.screen())
            enters(turn, "And the second page")
            try submit(turn)
            poll(turn, until: "read, then the next") { cloud.outcomes == ["delivered", "active", "delivered"] }
            XCTAssertEqual(turn.received.components(separatedBy: Self.text).count, 2, "typed once")

            // The turn is over with the message unread, put back or dropped: the next turn doesn't wait for it.
            let ends: [() throws -> Void] = [
                { turn.pty.sendRaw("\u{1B}") }, { try self.hook(.stop, of: turn.column, in: turn.shell, saying: "Done.") }
            ]
            for end in ends {
                turn.box?.watch = .init(
                    id: UUID(), process: turn.front.instance, since: Date().timeIntervalSince1970, turnBefore: turn.pty.agentLastTurnEndedAt, until: 0
                )
                try end()
                try submit(turn)
                XCTAssertTrue(turn.pty.saysItWorks(turn.front))
                poll(turn, until: "no longer watched") { turn.box?.watch == nil }
            }
        }
    }

    /// Granted while its agent redraws, or ends its turn: it goes a moment later.
    func testAMessageGrantedWhileThePromptIsHiddenStillGoes() throws {
        try withClaudeAtWork { turn in
            let cloud = turn.cloud
            let shows: [(why: String, act: () throws -> Void)] = [
                ("its prompt again", { try turn.printer.say(WorkingClaude.screen()) }),
                ("the end of its turn", {
                    try turn.printer.say(AgentPrinter.status("state=done:app=claude-code") + WorkingClaude.screen())
                    try self.hook(.stop, of: turn.column, in: turn.shell, saying: "Done.")
                })
            ]
            defer { cloud.onTake = nil }
            for (index, (why, act)) in shows.enumerated() {
                if index > 0 {
                    try turn.claude.reads(enteredAt: turn.pty.lastInputAt)
                    poll(turn, until: "the last one read") { turn.box?.watch == nil }
                }
                try turn.printer.answer(paste: WorkingClaude.screen(Self.text), enter: WorkingClaude.screen())
                cloud.onTake = {
                    try turn.printer.say("\u{1B}[2J")
                    while !turn.printer.hasSaidAll || turn.pty.readWritten() != true { usleep(500) }
                }
                cloud.directText = Self.text
                poll(turn, until: "granted") { cloud.takes == index + 1 }
                try act()
                enters(turn, times: index + 1)
                try submit(turn)
                poll(turn, until: why) { cloud.outcomes.filter { $0 != "active" } == Array(repeating: "delivered", count: index + 1) }
            }
        }
    }

    /// Nothing is taken, nor typed, while one thing says no.
    func testAMessageWaitsWhileAnythingElseThanTheEmptyPromptShows() throws {
        try withClaudeAtWork { turn in
            let claude = turn.claude
            let process = turn.front.instance
            let asksToAnswer = WorkingClaude.rule + " ❯ 1. Yes\r\n   2. No\r\n\r\n"
            let holds: [(why: String, hold: () throws -> Void, release: () throws -> Void)] = [
                ("it said nothing through its terminal", { try claude.printer.say(AgentPrinter.status("state=clear")) },
                 { try claude.printer.say(WorkingClaude.working) }),
                ("it says a dialog shows", { try claude.printer.say(WorkingClaude.blocked) }, { try claude.printer.say(WorkingClaude.working) }),
                ("a menu above the box", { try claude.printer.say(WorkingClaude.screen(above: asksToAnswer)) },
                 { try claude.printer.say(WorkingClaude.screen()) }),
                ("words in the box", { try claude.printer.say(WorkingClaude.screen("draft")) }, { try claude.printer.say(WorkingClaude.screen()) }),
                ("a screen without the box", { try claude.printer.say("\u{1B}[2J\u{1B}[Hvim") }, { try claude.printer.say(WorkingClaude.screen()) }),
                ("no session record", { try claude.record(nil, of: process) }, { try claude.record(WorkingClaude.busy(), of: process) }),
                ("an unreadable one", { try claude.record("{", of: process) }, { try claude.record(WorkingClaude.busy(), of: process) }),
                ("one that waits", { try claude.record(WorkingClaude.busy(#","waitingFor":"dialog open""#), of: process) },
                 { try claude.record(WorkingClaude.busy(), of: process) }),
                ("a dialog its hook tells of", { try self.hook(.permissionRequest, of: turn.column, in: turn.shell) },
                 {
                     try self.hook(.stop, of: turn.column, in: turn.shell)
                     try self.submit(turn)
                 }),
                ("a turn a wake began", { turn.column.wakeWent(at: Date().timeIntervalSince1970) }, { turn.column.wakeTurn = nil })
            ] + ["/clear", "！ls", "& later", "# note"].map { text in
                ("the words \(text)", { turn.cloud.directText = text }, { turn.cloud.directText = Self.text })
            }
            @MainActor func mayType() -> Bool {
                turn.cloud.directText ?? Self.text == Self.text && turn.column.wakeTurn == nil
                    && turn.pty.worksAtPrompt(turn.front, runningSince: Date().timeIntervalSince1970, snapshot: ProcessSnapshot())
                    && turn.pty.promptShows(nil, of: turn.front) && !turn.pty.dialogWaitsForKeys && !turn.pty.hasPromptDraft
            }
            @MainActor func check(_ why: String, _ hold: () throws -> Void) rethrows {
                XCTAssertTrue(mayType(), "before \(why)")
                try hold()
                turn.harness.waitUntil(why) { !mayType() }
                if turn.cloud.directText == nil { turn.cloud.directText = Self.text }
                pollOnce(turn, why)
                XCTAssertEqual(turn.cloud.takes, 0, why)
                XCTAssertFalse(turn.received.contains("\u{1B}[200~"), why)
            }
            for (why, hold, release) in holds {
                try check(why, hold)
                try release()
                turn.harness.waitUntil("over: \(why)") { mayType() }
            }
            check("a key typed on the Mac") { turn.pty.sendRaw("d") }
            turn.harness.waitUntil("the Mac's draft as it was") { turn.received.hasSuffix("d") }

            try hook(.stop, of: turn.column, in: turn.shell)
            XCTAssertTrue(turn.pty.saysItWorks(turn.front))
            XCTAssertFalse(
                turn.pty.worksAtPrompt(turn.front, runningSince: Date().timeIntervalSince1970, snapshot: ProcessSnapshot()), "its hooks say it is over"
            )
        }
    }

    /// What the last Enter sent opens a turn.
    private func opensTurn(_ turn: Turn) throws {
        try turn.claude.reads(enteredAt: turn.pty.lastInputAt)
        try submit(turn)
    }

    /// Its turn ends, its prompt empty.
    private func rest(_ turn: Turn) throws {
        try hook(.stop, of: turn.column, in: turn.shell)
        try turn.claude.record(WorkingClaude.idling(), of: turn.front.instance)
        try say(WorkingClaude.done + WorkingClaude.screen(), turn)
    }

    /// A message held at rest, once granted, by what passes by itself is typed once it did.
    func testAMessageToAnAgentAtRestWaitsForWhatPassesByItself() throws {
        try withClaudeAtWork { turn in
            let cloud = turn.cloud
            turn.pty.promptPatience = 60
            defer { cloud.onTake = nil }
            var receiver: Int32 = -1
            let passing: [(why: String, comes: @MainActor () throws -> Void, goes: @MainActor () throws -> Void)] = [
                ("words just printed", {
                    turn.stopClock()
                    try self.say(" ", turn)
                }, {}),
                ("hooks not read", { receiver = try self.holdHooks() }, { close(receiver) }),
                ("a key just typed", {
                    turn.stopClock()
                    turn.pty.sendRaw("d")
                }, {
                    turn.pty.sendRaw("\r")
                    try self.opensTurn(turn)
                    try self.rest(turn)
                })
            ]
            for (index, (why, comes, goes)) in passing.enumerated() {
                try rest(turn)
                cloud.onTake = comes
                cloud.directText = Self.text
                // The receipt set at the grant shows once the first look is over.
                poll(turn, until: "a first look: \(why)") { cloud.takes == index + 1 && turn.box?.receipt != nil }
                XCTAssertEqual(cloud.outcomes.count, 2 * index, "it waits: \(why)")
                try goes()
                turn.pty.clock = { Date() }
                enters(turn, times: index + 1)
                try opensTurn(turn)
                poll(turn, until: "typed: \(why)") { cloud.outcomes.count > 2 * index }
                XCTAssertEqual(cloud.outcomes.last, "delivered", why)
                poll(turn, until: "read: \(why)") { cloud.outcomes.last == "active" }
                XCTAssertEqual(turn.received.components(separatedBy: "\u{1B}[200~").count, index + 2, why)
            }
            XCTAssertEqual(cloud.takes, passing.count)
        }
    }

    /// What doesn't pass by itself declines it at once, what doesn't pass in
    /// time later: nothing is typed, and the phone hears why.
    func testADeclinedMessageSaysWhy() throws {
        try withClaudeAtWork { turn in
            let cloud = turn.cloud
            defer { cloud.onTake = nil }
            var receiver: Int32 = -1
            let holds: [(why: String, reason: String?, patience: TimeInterval, act: @MainActor () throws -> Void)] = [
                ("a dialog", "question", 60, { try self.hook(.permissionRequest, of: turn.column, in: turn.shell) }),
                ("a draft", "draft", 60, {
                    turn.pty.sendRaw("d")
                    try self.say(WorkingClaude.screen("d"), turn)
                }),
                ("a key that left no text", nil, 60, { turn.pty.sendRaw("\u{07}") }),
                ("hooks never read", "turn-running", 0.1, { receiver = try self.holdHooks() }),
                ("another program in front", "agent-gone", 60, {
                    XCTAssertEqual(kill(turn.front.instance.pid, SIGSTOP), 0)
                    turn.harness.waitUntil("its shell in front") { turn.pty.foregroundProcess(snapshot: turn.harness.shownReading())?.name != "claude" }
                })
            ]
            for (index, (why, reason, patience, act)) in holds.enumerated() {
                turn.pty.sendRaw("\r")
                try opensTurn(turn)
                try rest(turn)
                turn.pty.promptPatience = patience
                cloud.onTake = act
                cloud.directText = Self.text
                poll(turn, until: why) { cloud.outcomes.count > index }
                if receiver >= 0 { close(receiver) }
                receiver = -1
                XCTAssertEqual(cloud.reasons, holds.prefix(index + 1).map(\.reason), why)
            }
            XCTAssertEqual(cloud.outcomes, holds.map { _ in "refused" })
            XCTAssertFalse(turn.received.contains("\u{1B}[200~"))
        }
    }

    /// Between the paste and its Enter, anything new leaves the message in the
    /// box, unsent: the phone knows, the Mac says it, and it is never typed again.
    func testAnythingNewSinceThePasteHoldsItsEnter() throws {
        let pasted = WorkingClaude.screen(Self.text)
        let holds: [(why: String, answer: String, act: @MainActor (Turn) throws -> Void)] = [
            ("it says a dialog shows", pasted + WorkingClaude.blocked, { _ in }),
            ("it no longer says anything", pasted + AgentPrinter.status("state=clear"), { _ in }),
            ("it says its turn is over", pasted + AgentPrinter.status("state=done:app=claude-code"), { _ in }),
            ("other words in the box", WorkingClaude.screen(Self.text + " again"), { _ in }),
            ("a dialog drawn over the box", "\u{1B}[2J\u{1B}[H" + WorkingClaude.rule + " ❯ 1. Yes\r\n   2. No", { _ in }),
            ("a dialog its hook tells of", pasted, { try self.hook(.permissionRequest, of: $0.column, in: $0.shell) }),
            ("the end of its turn", pasted, { try self.hook(.stop, of: $0.column, in: $0.shell, saying: "Done.") }),
            ("a dialog written, not read yet", pasted, { turn in
                turn.harness.waitUntil("the message in its box") { turn.pty.promptShows(Self.text, of: turn.front) }
                let printer = turn.printer
                turn.pty.midTurnPause = 0
                turn.pty.readQueue.async {
                    for text in [" ", " ", " ", " ", WorkingClaude.blocked] {
                        try? printer.say(text)
                        while !printer.hasSaidAll { usleep(500) }
                    }
                }
            }),
            ("the next turn", pasted, {
                try self.hook(.stop, of: $0.column, in: $0.shell)
                try self.submit($0)
            }),
            ("a record that waits", pasted, {
                try $0.claude.record(WorkingClaude.busy(#","waitingFor":"dialog open""#), of: $0.front.instance)
            }),
            ("no record", pasted, { try $0.claude.record(nil, of: $0.front.instance) }),
            ("a key typed on the Mac", pasted, { $0.pty.sendRaw("d") }),
            ("another program in front", pasted, { turn in
                XCTAssertEqual(kill(turn.front.instance.pid, SIGSTOP), 0)
                turn.harness.waitUntil("its shell in front") { turn.pty.foregroundProcess(snapshot: turn.harness.shownReading())?.name != "claude" }
            })
        ]
        let stillWriting = ["a dialog written, not read yet", "another program in front"]
        let last: [(why: String, answer: String, act: @MainActor (Turn) throws -> Void)] = [
            ("the task no longer shared", pasted, { try self.show($0.task, false) })
        ]
        for holds in [holds, last] {
            try withClaudeAtWork { turn in
                turn.pty.promptPatience = 0.3
                for (index, (why, answer, act)) in holds.enumerated() {
                    if index > 0 {
                        try turn.claude.record(WorkingClaude.busy(), of: turn.front.instance)
                        try hook(.stop, of: turn.column, in: turn.shell)
                        try turn.clear(saying: WorkingClaude.working + WorkingClaude.screen()) {
                            try turn.claude.reads(enteredAt: turn.pty.lastInputAt)
                            try submit(turn)
                        }
                    }
                    try turn.printer.answer(paste: answer)
                    checkUnsent(turn, why, isSeen: stillWriting.contains(why) ? nil : answer.hasPrefix(pasted), since: act)
                    let takes = turn.cloud.takes
                    turn.cloud.directText = Self.text
                    turn.box?.next = .distantPast
                    turn.shell.syncCloudJournals(snapshot: turn.harness.shownReading())
                    turn.harness.waitUntil("the next heartbeat’s work: \(why)") { turn.box?.busy != true }
                    XCTAssertEqual(turn.cloud.takes, takes, "behind a draft: \(why)")
                }
            }
        }
    }

    /// Claude drops an Enter that comes while it reads a picture of the paste:
    /// at rest another goes while its box still shows the message, and the phone
    /// hears "delivered" only once Claude took it.
    func testADroppedEnterIsPressedAgain() throws {
        for tookTheFirst in [false, true] { // told of only after the second
            try withClaudeAtWork { turn in
                try rest(turn)
                turn.shell.missionWaits.enterPatience = 0.5
                var told = 0
                let tell = turn.pty.onUserMessage
                turn.pty.onUserMessage = {
                    told += 1
                    tell?($0)
                }
                try turn.printer.answer(paste: WorkingClaude.screen(Self.text))
                turn.cloud.directText = Self.text
                enters(turn)
                let first = turn.pty.lastInputAt
                poll(turn, until: "a second Enter") { turn.received.hasSuffix("\u{1B}[200~\(Self.text)\u{1B}[201~\n\n") }
                XCTAssertEqual(turn.cloud.outcomes, [])
                try say(WorkingClaude.working + WorkingClaude.screen(), turn)
                try submitTyped(in: turn.column, turn.shell, at: tookTheFirst ? first + 0.001 : Date().timeIntervalSince1970)
                poll(turn, until: "taken") { turn.cloud.outcomes == ["delivered"] }
                XCTAssertNil(turn.shell.toast)
                XCTAssertFalse(turn.pty.hasPromptDraft, "nothing holds the next message")
                XCTAssertEqual(told, 1, "one message")
            }
        }
    }

    /// The user presses Enter too: Claude took Nirux's, or dropped it and took theirs.
    func testAnEnterOnTheMacAfterwardsHidesNothing() throws {
        for tookNiruxs in [true, false] {
            try withClaudeAtWork { turn in
                try turn.printer.answer(paste: WorkingClaude.screen(Self.text), enter: WorkingClaude.screen())
                turn.cloud.directText = Self.text
                enters(turn)
                let sentAt = turn.pty.lastInputAt
                turn.pty.sendRaw("\r")
                try submitTyped(in: turn.column, turn.shell, at: (tookNiruxs ? sentAt : turn.pty.lastInputAt) + 0.001)
                poll(turn, until: "taken and read") { turn.cloud.outcomes == ["delivered", "active"] }
            }
        }
    }

    /// Taken back from Claude's queue for another prompt, it was never read.
    func testAMessageTheUserTakesBackIsNeverActive() throws {
        try withClaudeAtWork { turn in
            try turn.printer.answer(paste: WorkingClaude.screen(Self.text), enter: WorkingClaude.screen())
            turn.cloud.directText = Self.text
            enters(turn)
            try submit(turn)
            poll(turn, until: "queued") { turn.cloud.outcomes == ["delivered"] }
            turn.pty.sendRaw("Something else")
            turn.pty.sendRaw("\r")
            try submitTyped(in: turn.column, turn.shell)
            XCTAssertTrue(turn.pty.readPrompt(enteredAt: turn.pty.lastInputAt))
            pollOnce(turn, "the other prompt read")
            XCTAssertEqual(turn.cloud.outcomes, ["delivered"])
        }
    }

    /// Slow, it may tell of the prompt before it clears its box.
    func testAMessageClaudeIsSlowToClearIsDelivered() throws {
        try withClaudeAtWork { turn in
            try rest(turn)
            turn.shell.missionWaits.enterPatience = 60
            try turn.printer.answer(paste: WorkingClaude.screen(Self.text))
            turn.cloud.directText = Self.text
            enters(turn)
            try submit(turn)
            let (read, looks) = (turn.shell.readsProcesses, OSAllocatedUnfairLock(initialState: 0))
            turn.shell.readsProcesses = {
                looks.withLock { $0 += 1 }
                return read()
            }
            turn.shell.missionWaits.enterPatience = 0
            turn.harness.waitUntil("looks at its old box") { looks.withLock { $0 } > 1 }
            try say(WorkingClaude.working + WorkingClaude.screen(), turn)
            poll(turn, until: "taken") { turn.cloud.outcomes == ["delivered"] }
            XCTAssertEqual(turn.received.count { $0 == "\n" }, 1)
        }
    }

    /// A terminal that stops answering, once the Enter is in or before it at rest, is waited for.
    func testABusyTerminalIsWaitedFor() throws {
        for isEntered in [true, false] {
            try withClaudeAtWork { turn in
                if !isEntered { try rest(turn) }
                let isFree = DispatchSemaphore(value: 0)
                defer { isFree.signal() }
                let paste = turn.shell.sideEffects.pasteCloudAnswer
                turn.shell.sideEffects.pasteCloudAnswer = { pty, text, process, done in
                    paste(pty, text, process) { result, at in
                        if !isEntered { pty.readQueue.async { isFree.wait() } }
                        done(result, at)
                    }
                }
                try turn.printer.answer(paste: WorkingClaude.screen(Self.text), enter: WorkingClaude.screen())
                turn.cloud.directText = Self.text
                if isEntered {
                    enters(turn)
                    turn.pty.readQueue.async { isFree.wait() }
                } else {
                    poll(turn, until: "pasted") { turn.received.hasSuffix("\u{1B}[201~") }
                }
                var (seenAt, stalls) = (ProcessInfo.processInfo.systemUptime, 0)
                turn.harness.waitUntil("more looks than an agent at work gets, each holding the main thread 50 ms") {
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - seenAt >= 0.05 { stalls += 1 }
                    seenAt = now
                    return stalls > PtySession.readWrittenTries
                }
                isFree.signal()
                if !isEntered { enters(turn) }
                try submit(turn)
                poll(turn, until: "taken") { turn.cloud.outcomes == ["delivered"] }
            }
        }
    }

    /// Left in its box, a message is said unsent on both sides, and nothing joins it.
    /// How many Enters fit before the limit is the machine's: that another goes
    /// is `testADroppedEnterIsPressedAgain`'s.
    func testAMessageClaudeNeverTookIsSaidUnsent() throws {
        let cases: [(why: String, isMidTurn: Bool, box: String, patience: TimeInterval, reason: String?, presses: ClosedRange<Int>)] = [
            ("every Enter dropped", false, Self.text, 0.02, "returned", 1...(.max)),
            ("no time left for another", false, Self.text, 0.3, "returned", 1...1),
            ("its Enter dropped in a turn", true, Self.text, 0.02, "returned", 1...1),
            ("never shown in its box", false, "", 60, nil, 0...0)
        ]
        for (why, isMidTurn, box, patience, reason, presses) in cases {
            try withClaudeAtWork { turn in
                if !isMidTurn { try rest(turn) }
                turn.shell.missionWaits.enterPatience = patience
                if presses.upperBound > 0 { turn.pty.shortenPatienceAtEnter(to: 0.5) } else { turn.pty.promptPatience = 0.5 }
                try turn.printer.answer(paste: WorkingClaude.screen(box))
                turn.cloud.directText = Self.text
                if isMidTurn {
                    enters(turn)
                    try submit(turn) // another's: a wake's
                }
                poll(turn, until: why) { turn.cloud.outcomes == ["uncertain"] }
                XCTAssertEqual(turn.cloud.reasons, [reason], why)
                XCTAssertEqual(turn.shell.toast?.message, "The message from your iPhone stayed in the prompt of “\(turn.task.title)”, unsent", why)
                XCTAssertTrue(presses.contains(turn.received.count { $0 == "\n" }), why)
                turn.cloud.directText = "And the second page"
                pollOnce(turn, "behind that draft: \(why)")
                XCTAssertEqual(turn.cloud.takes, 1, why)
            }
        }
    }

    /// Never in its box, or that box out of sight since, another's prompt
    /// proves nothing either: the Mac says where to look.
    func testAMessageNothingConfirmsIsSaidMaybeUnsent() throws {
        for (box, isMidTurn) in [(Self.text, true), ("", false)] {
            try withClaudeAtWork { turn in
                if !isMidTurn { try rest(turn) }
                turn.shell.missionWaits.enterPatience = 0.02
                turn.pty.shortenPatienceAtEnter(to: 0.5)
                try turn.printer.answer(paste: WorkingClaude.screen(box), enter: isMidTurn ? "\u{1B}[2J" : nil)
                turn.cloud.directText = Self.text
                enters(turn)
                try submit(turn)
                poll(turn, until: "unconfirmed") { turn.cloud.outcomes == ["uncertain"] }
                XCTAssertEqual(turn.cloud.reasons, [nil])
                XCTAssertEqual(turn.shell.toast?.message, "The message from your iPhone may be unsent: check the prompt of “\(turn.task.title)”")
            }
        }
    }

    /// The user clears the message Claude left in its box: neither another's
    /// prompt nor their own next one is that message.
    func testAMessageTheUserClearsIsNotDelivered() throws {
        for words in [nil, "Run the tests"] {
            try withClaudeAtWork { turn in
                try rest(turn)
                (turn.shell.missionWaits.enterPatience, turn.pty.promptPatience) = (60, 2)
                try turn.printer.answer(paste: WorkingClaude.screen(Self.text))
                turn.cloud.directText = Self.text
                enters(turn)
                turn.pty.sendRaw("\u{7F}")
                try say(WorkingClaude.screen(), turn)
                if let words {
                    for keys in [words, "\r"] { turn.pty.sendRaw(keys) }
                    try submitTyped(in: turn.column, turn.shell)
                } else {
                    try submit(turn)
                }
                poll(turn, until: "unconfirmed") { turn.cloud.outcomes == ["uncertain"] }
                let notice = "The message from your iPhone may be unsent: check the prompt of “\(turn.task.title)”"
                XCTAssertEqual(turn.shell.toast?.message, words == nil ? notice : nil)
            }
        }
    }

    /// Its Enter never comes once `act` ran, after the paste.
    /// `isSeen`: its prompt shows the message; nil when `act` may leave output not read yet.
    private func checkUnsent(
        _ turn: Turn, _ why: String, staysThere: Bool = true, isSeen: Bool? = false, since act: @escaping @MainActor (Turn) throws -> Void
    ) {
        let (outcomes, takes, received) = (turn.cloud.outcomes, turn.cloud.takes, turn.received)
        let paste = turn.shell.sideEffects.pasteCloudAnswer
        defer { turn.shell.sideEffects.pasteCloudAnswer = paste }
        turn.shell.sideEffects.pasteCloudAnswer = { pty, text, process, done in
            paste(pty, text, process) { result, at in
                turn.harness.waitUntil("the paste read: \(why)") {
                    turn.received.dropFirst(received.count).contains("\u{1B}[201~") && (isSeen != true || turn.pty.promptShows(Self.text, of: turn.front))
                }
                do { try act(turn) } catch { XCTFail("\(why): \(error)") }
                done(result, at)
            }
        }
        turn.cloud.directText = Self.text
        poll(turn, until: why) { turn.cloud.outcomes == outcomes + ["uncertain"] }
        let notice = "The message from your iPhone stayed in the prompt of “\(turn.task.title)”, unsent"
        let told = turn.shell.toast?.message
        if staysThere { XCTAssertEqual(told, notice, why) } else { XCTAssertFalse(told?.contains("unsent") == true, why) }
        if let isSeen { XCTAssertEqual(turn.cloud.reasons.last, isSeen ? "returned" : .some(nil), why) }
        XCTAssertEqual(turn.cloud.takes, takes + 1, why)
        let typed = turn.received.dropFirst(received.count)
        XCTAssertEqual(typed.components(separatedBy: "\u{1B}[200~").count, 2, why)
        if staysThere { XCTAssertFalse(typed.contains("\n") || typed.contains("\r"), why) }
    }

    private static func codex(_ words: String) -> String { AgentPrinter.status(words + ":app=codex") }

    /// A Codex that proved its thread, then works again.
    private func withCodexAtWork(_ body: (Turn, RolloutFile) throws -> Void) throws {
        let rollout = RolloutFile(in: try rolloutFolder(), startedAt: "12-00-00")
        let printer = AgentPrinter(folder: try temporaryFolder("nirux-mid-turn"))
        let command = try printer.command(named: "codex", arguments: "Review")
        try withTask(.codex, beforeWorker: rollout.held(), workerCommand: { _ in command }) { harness, task, cloud, _ in
            let shell = harness.shell
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            (pty.midTurnPause, pty.codexPatience) = (0.02, 5)
            cloud.version = 7
            (cloud.direct, cloud.stops) = (true, true)
            shell.sideEffects.queueCodexMessage = { _, done in
                XCTFail("queued for the end of its turn")
                done(.refused("Test"))
            }
            try show(task, true)
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            let front = try XCTUnwrap(pty.foregroundProcess(snapshot: harness.shownReading()))
            let event = try XCTUnwrap(AgentHookEvent(kind: .codex, payload: [
                "type": "agent-turn-complete", "thread-id": rollout.thread, "input-messages": ["Review"], "last-assistant-message": "Done"
            ], env: ["NIRUX_AGENT_UUID": try XCTUnwrap(column.agentUUID)], now: Date().timeIntervalSince1970, emitterProcess: front.instance))
            shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event))])
            sync(harness, until: "the proven thread") { cloud.offered != nil }
            try printer.say(Self.codex("state=working"))
            harness.waitUntil("its next turn") {
                pty.worksAtPrompt(front, runningSince: Date().timeIntervalSince1970, snapshot: ProcessSnapshot())
            }
            try body(Turn(harness: harness, task: task, column: column, pty: pty, front: front, cloud: cloud, printer: printer), rollout)
        }
    }

    /// A space ends the paste: at a last `@` word, Enter would pick from a menu.
    /// The next message goes once the thread's rollout shows this one.
    func testACodexTurnTakesAMessageAndTheNextOnceItReadIt() throws {
        try withCodexAtWork { turn, rollout in
            let cloud = turn.cloud
            try rollout.append([CodexRollout.user("Look at @READ")])
            cloud.directText = "Look at @READ"
            poll(turn, until: "sent in the middle of the turn") { cloud.outcomes == ["delivered"] }
            turn.harness.waitUntil("its Enter") { turn.received == "\u{1B}[200~Look at @READ \u{1B}[201~\n" }
            cloud.directText = "And the second page"
            try rollout.append([CodexRollout.ran("make"), CodexRollout.user("Look at README.md"), CodexRollout.said("Look at @READ")])
            turn.box?.watch?.until = 0
            pollOnce(turn, "queued, not read")
            XCTAssertEqual(cloud.outcomes, ["delivered"])
            XCTAssertEqual(cloud.takes, 1)

            try rollout.append([CodexRollout.user("Look at @READ")])
            poll(turn, until: "read, then the next") { cloud.outcomes == ["delivered", "active", "delivered"] }
            turn.harness.waitUntil("its Enter") { turn.received.hasSuffix("\u{1B}[200~And the second page \u{1B}[201~\n") }
        }
    }

    func testAStopTellsWhatBecameOfCodexsTurn() throws {
        try withCodexAtWork { turn, rollout in
            for (events, outcome) in [(["turn_aborted"], "interrupted"), (["turn_aborted", "task_started"], "interrupted resumed"),
                                      (["task_complete"], "refused turn-over")] {
                try checkStop(turn, events.joined(separator: ", "), outcome) {
                    for event in events { try rollout.append(events: event) }
                    // Gone on at once, it may never say that it rested.
                    if !outcome.hasSuffix("resumed") { try self.say(Self.codex("state=idle") + Self.codex("state=working"), turn) }
                }
            }
            defer { turn.cloud.onStopTaken = nil }
            turn.cloud.onStopTaken = { try self.say(Self.codex("state=blocked:kind=permission"), turn) }
            try checkStop(turn, "a dialog", "refused question", atEsc: nil)
            turn.cloud.onStopTaken = nil
            try say(Self.codex("state=working"), turn)
            try checkStop(turn, "Codex hangs", "uncertain") {}
            XCTAssertNil(offeredTurn(turn, "a second Esc"))
            try say(Self.codex("state=idle"), turn)
            XCTAssertNil(offeredTurn(turn, "at rest"))
        }
    }

    /// Codex's queue waits for a turn's end after a Stop: the message is typed.
    /// An Esc on the Mac may leave a draft, which no message joins.
    func testAMessageAfterAStopIsTypedToCodex() throws {
        try withCodexAtWork { turn, rollout in
            let (cloud, idle) = (turn.cloud, Self.codex("state=idle"))
            let stops: @MainActor () throws -> Void = {
                try rollout.append(events: "turn_aborted")
                try self.say(idle, turn)
            }
            turn.column.wakeWent(at: Date().timeIntervalSince1970)
            try checkStop(turn, "at work", "interrupted", atEsc: stops)
            XCTAssertNil(turn.column.wakeTurn, "a wake’s turn is over")
            cloud.directText = Self.text
            enters(turn, "\(Self.text) ")
            try say(Self.codex("state=working"), turn)
            poll(turn, until: "typed") { cloud.outcomes.last == "delivered" }
            poll(turn, until: "its turn") { cloud.outcomes.last == "active" }
            poll(turn, until: "it shows at work") {
                try? turn.printer.say(".")
                return turn.pty.cachedAgentState == .working
            }
            try checkStop(turn, "again", "interrupted", atEsc: stops)
            XCTAssertEqual(turn.pty.cachedAgentState, .idle, "nobody waits for the user")
            try say(Self.codex("state=working"), turn)
            var queued: [String] = []
            turn.shell.sideEffects.queueCodexMessage = { request, done in
                queued.append(request.message)
                done(.queued)
            }
            turn.pty.sendRaw("\u{1B}")
            try say(idle, turn)
            let received = turn.received
            cloud.directText = Self.text
            poll(turn, until: "queued") { queued == [Self.text] }
            XCTAssertEqual(turn.received, received)
        }
    }

    func testAMessageWaitsWhileCodexShowsADialogOrADraft() throws {
        try withCodexAtWork { turn, rollout in
            turn.cloud.directText = Self.text
            let moved = rollout.url.deletingLastPathComponent().appending(path: "moved.jsonl")
            try FileManager.default.moveItem(at: rollout.url, to: moved)
            pollOnce(turn, "nothing would say it read it")
            try FileManager.default.moveItem(at: moved, to: rollout.url)
            try turn.printer.say(Self.codex("state=blocked:kind=permission"))
            turn.harness.waitUntil("its dialog") { !turn.pty.saysItWorks(turn.front) }
            pollOnce(turn, "a dialog")
            try turn.printer.say(Self.codex("state=working"))
            turn.pty.sendRaw("d")
            turn.harness.waitUntil("it works again") {
                turn.pty.worksAtPrompt(turn.front, runningSince: Date().timeIntervalSince1970, snapshot: ProcessSnapshot())
            }
            pollOnce(turn, "a draft")
            XCTAssertEqual(turn.cloud.takes, 0)
            turn.harness.waitUntil("the Mac's draft as it was") { turn.received == "d" }
        }
    }

    func testAnythingNewSinceThePasteHoldsCodexsEnter() throws {
        @MainActor func says(_ words: [String]) -> @MainActor (Turn) throws -> Void {
            { turn in
                let before = turn.pty.saidChanges
                for word in words { try turn.printer.say(Self.codex(word)) }
                turn.harness.waitUntil("\(words) read") { turn.pty.saidChanges == before + words.count }
            }
        }
        let cases: [(why: String, act: @MainActor (Turn) throws -> Void)] = [
            ("a dialog", says(["state=blocked:kind=permission"])), ("the end of its turn", says(["state=done"])),
            ("a dialog already closed", says(["state=blocked:kind=permission", "state=working"])),
            ("a key typed on the Mac", { $0.pty.sendRaw("d") }),
            ("a dialog may hide by now", { $0.pty.codexPatience = 0 })
        ]
        let gone: [(why: String, act: @MainActor (Turn) throws -> Void)] = [
            ("sent with a key on the Mac", { turn in
                turn.pty.codexPatience = 0
                turn.pty.sendRaw("\r")
            }),
            ("gone with its Codex", { turn in
                kill(turn.front.instance.pid, SIGKILL)
                turn.harness.waitUntil("its end") { !ProcessSnapshot().contains(turn.front.instance) }
            })
        ]
        try withCodexAtWork { turn, _ in
            for (index, (why, act)) in cases.enumerated() {
                if index > 0 { try turn.clear(saying: Self.codex("state=working")) { turn.pty.noteCodexRead(enteredAt: turn.pty.lastInputAt) } }
                checkUnsent(turn, why, since: act)
            }
            for (why, act) in gone {
                try turn.clear(saying: Self.codex("state=working")) { turn.pty.noteCodexRead(enteredAt: turn.pty.lastInputAt) }
                checkUnsent(turn, why, staysThere: false, since: act)
            }
        }
    }
}

@MainActor
private extension XCTestCase {
    nonisolated static let server = URL(string: "https://nirux.example.com")!

    func liveReader(
        _ shell: NiruxShellView, _ task: WorkspaceState, _ pty: PtySession, _ front: ForegroundProcess,
        reader: LiveScreenReader = LiveScreenReader()
    ) throws -> @MainActor () -> String? {
        let pull = try livePull(shell, task, pty, front)
        return { pull(reader) }
    }

    func livePull(
        _ shell: NiruxShellView, _ task: WorkspaceState, _ pty: PtySession, _ front: ForegroundProcess
    ) throws -> @MainActor (LiveScreenReader) -> String? {
        shell.liveScreens.sessionAvailable = { true }
        shell.setLiveScreenInstallation(UUID(), for: Self.server)
        let app = NiruxApp()
        app.shell = shell
        XCTAssertTrue(app.writeCloudLiveScreens(true))
        app.shell = nil
        let journal = try XCTUnwrap(task.cloudJournal)
        let binding = try XCTUnwrap(journal.conversation)
        let turn = try XCTUnwrap(pty.stoppableTurn(of: front))
        return { shell.liveScreenText(in: task, journal: journal, binding: binding, turn: turn, reader: $0) }
    }

    func terminal(_ shell: pid_t, claude: ForegroundProcess, editor: pid_t? = nil, editorGroup: pid_t? = nil, front: pid_t) -> [ProcessSnapshot.Entry] {
        let pid = claude.instance.pid
        return [
            .init(pid: shell, parentPID: 1, processGroupID: shell, terminalForegroundProcessGroupID: front,
                  name: "zsh", startedAt: 1, arguments: ["zsh"]),
            .init(pid: pid, parentPID: shell, processGroupID: pid, terminalForegroundProcessGroupID: front,
                  name: claude.name, startedAt: claude.instance.startedAt, arguments: claude.arguments),
        ] + (editor.map {
            [.init(pid: $0, parentPID: pid, processGroupID: editorGroup ?? $0, terminalForegroundProcessGroupID: front,
                   name: "vim", startedAt: 2, arguments: ["vim"])]
        } ?? [])
    }

    func allowProfiles(_ task: WorkspaceState, _ on: Bool = true) throws {
        let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: task.profileID))
        var defaults = store.load().defaults
        defaults.cloudAgentProfiles = on ? true : nil
        _ = try store.save(defaults).get()
    }

    /// Space Settings › Defaults, "Show tasks in Nirux Cloud", for `task`'s space.
    func show(_ task: WorkspaceState, _ on: Bool) throws {
        let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: task.profileID))
        var defaults = store.load().defaults
        defaults.cloudJournal = on ? true : nil
        XCTAssertNoThrow(try store.save(defaults).get())
    }

    func question(
        in task: WorkspaceState, _ harness: UIFlowHarness, _ cloud: JournalCloud,
        emitter: ProcessInstance? = nil, saying words: String = "Shall I renew it?"
    ) throws -> String {
        let shell = harness.shell
        try show(task, true)
        AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
        AgentHookCenter.shared.onTurnSaid = { [weak shell] resolution, words, conversation in
            shell?.cloudJournalSaid(words, of: conversation, by: resolution.column, in: resolution.workspace)
        }
        sync(harness, until: "the task on the server") { cloud.entries.contains { $0.type == "task.status" } }

        let column = try XCTUnwrap(task.columns.first)
        column.onAgentAttention = { _ in }
        try hook(.sessionStart, of: column, in: shell, emitter: emitter)
        try hook(.userPromptSubmit, of: column, in: shell, emitter: emitter)
        let endedAt = Date().timeIntervalSince1970
        try hook(.stop, of: column, in: shell, saying: words, at: endedAt, emitter: emitter)
        let wait = NiruxShellView.cloudTurnStop(endedAt)
        sync(harness, until: "its question on the server") { cloud.entries.contains { $0.type == "wait.opened" && $0.fields["wait"] as? String == wait } }
        return wait
    }

    /// Heartbeats until `done`: the rows read each agent's status, then
    /// the journals sync.
    func sync(_ harness: UIFlowHarness, seeing cloud: JournalCloud? = nil, until what: String, _ done: @escaping @MainActor () -> Bool) {
        waitUntil(cloud.map { "\(what) (outcomes: \($0.outcomes))" } ?? what) {
            harness.shell.updateSidebar()
            harness.shell.syncCloudJournals(snapshot: harness.shownReading())
            return done()
        }
    }

    /// Once `words` and their Enter reached `claude`, its hook tells of the prompt.
    func takes(
        _ words: String, _ claude: AgentStandIn, in task: WorkspaceState, _ harness: UIFlowHarness, emitter: ProcessInstance? = nil
    ) throws {
        sync(harness, until: "“\(words)” and its Enter") { claude.input.hasSuffix("\(words)\u{1B}[201~\n") }
        try hook(
            .userPromptSubmit, of: XCTUnwrap(task.columns.first), in: harness.shell, emitter: emitter,
            session: task.cloudJournal?.conversation?.session
        )
    }

    /// Claude submits what was typed: a line of its transcript says so, then its hook.
    func submitTyped(in column: ColumnState, _ shell: NiruxShellView, at time: TimeInterval = Date().timeIntervalSince1970) throws {
        let transcript = try XCTUnwrap(column.pty?.transcriptPath), id = UUID().uuidString
        try WorkingClaude.write(WorkingClaude.prompt(id), to: URL(fileURLWithPath: transcript))
        try hook(.userPromptSubmit, of: column, in: shell, at: time, transcript: transcript, promptID: id)
    }

    /// A hook event of `column`'s Claude, through the app's drain; a turn's end `saying` its last message.
    func hook(
        _ name: AgentHookEvent.Name, of column: ColumnState, in shell: NiruxShellView, saying message: String? = nil,
        at timestamp: TimeInterval = Date().timeIntervalSince1970, continued: Bool = false, emitter: ProcessInstance? = nil,
        transcript: String? = nil, promptID: String? = nil, session: String? = nil
    ) throws {
        let agentUUID = try XCTUnwrap(column.agentUUID)
        let claude = try XCTUnwrap(column.pty?.foregroundProcess(snapshot: ProcessSnapshot()))
        var event = AgentHookEvent(
            kind: .claude, name: name, agentUUID: agentUUID, sessionID: session ?? agentUUID, emitterProcess: emitter ?? claude.instance,
            source: name == .sessionStart ? "startup" : nil, promptID: promptID, transcriptPath: transcript,
            finalMessage: message.flatMap { TurnEndText.excerpt($0) }, stopHookActive: continued, timestamp: timestamp
        )
        event.withheldMessage = message.flatMap(TurnEndText.withheldExcerpt)
        shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event))])
    }

    /// A task whose worker is a stand-in Claude, on a state where
    /// Settings › Nirux Cloud has `server`.
    func withClaudeTask(beforeWorker: String = "", workerCommand: (AgentStandIn) -> String = { $0.command() }, _ body: (UIFlowHarness, WorkspaceState, JournalCloud, AgentStandIn) throws -> Void) throws {
        try withTask(.claude, beforeWorker: beforeWorker, workerCommand: workerCommand, body)
    }

    /// A receiver writes to the hooks' queue, until the descriptor closes.
    func holdHooks() throws -> Int32 {
        let queue = AgentHookCenter.eventsURL
        XCTAssertNil(QueueFile.append(Data(), to: queue))
        let receiver = open(queue.path, O_RDONLY)
        XCTAssertEqual(flock(receiver, LOCK_EX), 0)
        return receiver
    }

    /// A folder for rollouts, removed at the test's end.
    func rolloutFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    /// The same, with a stand-in `codex <prompt>`.
    func withCodexTask(
        prompt: String, beforeWorker: String = "", _ body: (UIFlowHarness, WorkspaceState, JournalCloud, AgentStandIn) throws -> Void
    ) throws {
        try withTask(.codex, beforeWorker: beforeWorker, workerCommand: { $0.command(named: "codex", launchPrompt: prompt) }, body)
    }

    func withTask(
        _ agent: CodingAgent, beforeWorker: String = "", workerCommand: (AgentStandIn) -> String,
        _ body: (UIFlowHarness, WorkspaceState, JournalCloud, AgentStandIn) throws -> Void
    ) throws {
        try UIFlowHarness.run { harness in
            addTeardownBlock { @MainActor in
                AgentHookCenter.shared.resolver = nil
                AgentHookCenter.shared.onTurnSaid = nil
                AgentHookCenter.shared.journalsFinalMessages = false
            }
            XCTAssertTrue(Persistence.updateSettings(liveLayout: harness.shell.persistedState()) { $0.cloudServer = Self.server.absoluteString })
            let cloud = JournalCloud()
            harness.shell.sideEffects.cloudToken = { $0 == Self.server ? NiruxCloud.ServiceToken(clientID: "4f2e.access", clientSecret: "s3cr3t") : nil }
            harness.shell.sideEffects.cloudTransport = { request in try await MainActor.run { try cloud.answer(request) } }

            let lead = try harness.makeLead()
            let worker = AgentStandIn()
            defer { worker.remove() }
            let started = try harness.callLeadTool(LeadTools.startTask, ["description": "Review invoices", "repo": LeadTools.noRepository], lead: lead)
            XCTAssertFalse(started.isError, started.text)
            let task = try XCTUnwrap(harness.shell.workspaces.first { $0.title == "Review invoices" })
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            // Keep the worker's job table in the same interactive zsh through Ctrl-Z and fg.
            let script = "(\(beforeWorker)\n\(workerCommand(worker))); source /dev/stdin"
            column.launch("exec /bin/zsh -fic " + script.shellQuoted, agent: agent)
            harness.waitUntil(agent.name) { pty.foregroundProcess(snapshot: harness.shownReading())?.name == agent.rawValue }
            (harness.shell.missionWaits.enterPatience, pty.promptPatience) = (0.02, 60)
            try body(harness, task, cloud, worker)
        }
    }
}

/// A Codex thread's rollout a test writes, as Codex 0.174 does.
private struct RolloutFile {
    let thread = UUID().uuidString.lowercased()
    let url: URL

    /// Named as one started at `time` today.
    init(in folder: URL, startedAt time: String) {
        url = folder.appendingPathComponent("rollout-2026-12-11T\(time)-\(thread).jsonl")
    }

    /// The shell line that opens it on `descriptor`, made if need be, for the Codex launched next.
    func held(on descriptor: Int = 3) -> String { "exec \(descriptor)>>" + url.path.shellQuoted }

    func append(_ items: [[String: Any]]) throws { try append(items.map(CodexRollout.completed)) }

    func append(events: String...) throws {
        try append(events.map { try JSONSerialization.data(withJSONObject: ["type": "event_msg", "payload": ["type": $0]]) })
    }

    private func append(_ lines: [Data]) throws {
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        for line in lines { try handle.write(contentsOf: line + Data("\n".utf8)) }
    }
}

/// nirux-cloud's API for tasks a Mac runs, in memory: one key writes one
/// entry.
/// A message from the phone to an Antigravity: at rest it is typed; at work,
/// its own hook takes it before the next model call.
@MainActor
final class DirectAntigravityFlowTests: XCTestCase {
    private nonisolated static let text = "Check my notebook"

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    private struct Agy {
        let harness: UIFlowHarness
        let task: WorkspaceState
        let column: ColumnState
        let pty: PtySession
        let front: ForegroundProcess
        let cloud: JournalCloud
        let printer: AgentPrinter
        let conversation: String
        let transcript: URL
        var shell: NiruxShellView { harness.shell }
        var box: DirectMailbox? { task.cloudJournal.flatMap { shell.cloudJournalCenter.mail[$0.line.key] } }
        var isPasted: Bool { printer.received.contains("\u{1B}[200~") }

        static func status(_ state: String) -> String { AgentPrinter.status("state=\(state):app=antigravity") }

        func says(_ state: String) throws {
            try printer.say(Self.status(state))
            harness.waitUntil("it says \(state)") { printer.hasSaidAll && pty.programStatus(of: front)?.state.rawValue == state.components(separatedBy: ":")[0] }
        }

        /// What its PreInvocation hook tells the model.
        func asksHook(_ conversation: String? = nil, of process: ProcessInstance? = nil) throws -> [String] {
            let payload = ["hookEventName": "PreInvocation", "conversationId": conversation ?? self.conversation, "rootConversationId": self.conversation]
            let answer = AgyMessageHook.output(payload: payload, from: process ?? front.instance, after: nil, now: Date().timeIntervalSince1970)
            let steps = try answer.map { try JSONSerialization.jsonObject(with: $0) as? [String: [[String: String]]] }
            return (steps??["injectSteps"] ?? []).compactMap { $0["userMessage"] }
        }

        func bind(_ session: String) throws {
            let start = try XCTUnwrap(AgentHookEvent(
                kind: .agy, payload: ["hookEventName": "SessionStart", "conversationId": session, "rootConversationId": session, "cwd": task.cwd],
                env: ["NIRUX_AGENT_UUID": try XCTUnwrap(column.agentUUID)], now: Date().timeIntervalSince1970, emitterProcess: front.instance
            ))
            shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(start))])
        }

        func append(_ steps: [[String: Any]]) throws {
            let file = try FileHandle(forWritingTo: transcript)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: AgyTranscript.file(steps))
        }

        func shows(_ steps: [[String: Any]]) throws { try AgyTranscript.file(steps).write(to: transcript) }
    }

    private func withPersonalLead(
        beforeSharing: (Agy, SpaceSettingsDefaultsPane) throws -> Void = { _, _ in },
        _ body: (Agy, WorkspaceState, JournalCloud) throws -> Void
    ) throws {
        try withSharedLead(.codex, beforeSharing: { harness, _ in
            let store = harness.shell.workspaceStore
            XCTAssertTrue(store.renameProfile(id: store.activeProfileID, to: "Nirux"))
        }) { harness, codex, _, other, _ in
            let shell = harness.shell
            let space = shell.workspaceStore.createProfile(named: "Personal")
            shell.changeSpaceDefaults(spaceID: space.id) { $0.leadAgent = .agy }
            shell.startLead(spaceID: space.id)
            let lead = try XCTUnwrap(shell.leadWorkspace(inSpace: space.id))
            XCTAssertTrue(space.anchors.isEmpty)
            XCTAssertEqual(lead.cwd, harness.home)
            let column = try XCTUnwrap(lead.leadTerminal)
            let printer = AgentPrinter(folder: try temporaryFolder("nirux-agy"))
            let command = try printer.command(named: "agy", printing: Agy.status("idle"))
            column.launch("exec /bin/zsh -fic " + "(\(command)); source /dev/stdin".shellQuoted, agent: .agy)
            let pty = try XCTUnwrap(column.pty)
            harness.waitUntil("Antigravity prompt") {
                guard let front = pty.foregroundProcess(snapshot: harness.shownReading()), front.name == "agy" else { return false }
                return pty.programStatus(of: front)?.state == .idle
            }
            let front = try XCTUnwrap(pty.foregroundProcess(snapshot: harness.shownReading()))
            let conversation = UUID().uuidString.lowercased()
            let transcript = URL(fileURLWithPath: shell.agyTranscript(of: conversation))
            try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
            let cloud = JournalCloud()
            cloud.version = 7
            cloud.leads = true
            cloud.direct = true
            cloud.supportsPresence = true
            cloud.leadTask = "task_fiction00002"
            shell.sideEffects.cloudTransport = { request in
                try await MainActor.run {
                    let path = try XCTUnwrap(request.url?.path)
                    let isCodex = path.hasPrefix("/tasks/\(other.leadTask)/") || path == "/leads/\(other.generation)"
                    return try (isCodex ? other : cloud).answer(request)
                }
            }
            let agy = Agy(harness: harness, task: lead, column: column, pty: pty, front: front, cloud: cloud, printer: printer,
                          conversation: conversation, transcript: transcript)
            shell.showSpaceSettings(profileID: space.id, tab: .defaults)
            let pane = try XCTUnwrap(shell.spaceSettings).defaults
            try beforeSharing(agy, pane)
            try agy.bind(conversation)
            cloud.agyLeads = true
            cloud.keepsAgyThreads = false
            harness.alertMenuChoices = [2]
            harness.alertResponses = [.alertSecondButtonReturn]
            set(pane.conversationSwitch, true)
            harness.waitUntil("Personal Lead approved") { pane.conversationSwitch.state == .on }
            XCTAssertEqual(harness.alerts.last, "Share the Lead thread in “Personal”?")
            XCTAssertEqual(harness.alertMenuTitles.last?.count, 3)
            XCTAssertEqual(cloud.chosen, other.chosen)
            XCTAssertNotEqual(cloud.generation, other.generation)
            sync(harness, until: "both Leads offered") { cloud.offered != nil && other.offered != nil }
            XCTAssertNotEqual(cloud.offered, other.offered)
            XCTAssertEqual(shell.cloudJournalCenter.leads.active.count, 2)
            XCTAssertEqual(lead.cloudJournal?.agent, .agy)
            XCTAssertTrue(cloud.started.isEmpty)
            XCTAssertNil(shell.persistedState().workspaces.first { $0.id == lead.id }?.cloudJournal)
            try body(agy, codex, other)
        }
    }

    func testPersonalLeadAndCodexRecheckTheSamePhoneUsingBothFullLists() throws {
        try withPersonalLead { agy, codex, other in
            for cloud in [other, agy.cloud] {
                let requests = cloud.requests.filter { $0.hasPrefix("GET /devices") || $0 == "POST /leads" }
                XCTAssertEqual(requests, ["GET /devices", "GET /devices", "POST /leads"])
                XCTAssertEqual(cloud.chosen, "dev_fiction00002")
            }
            let shell = agy.shell
            let space = agy.task.profileID
            shell.stopSharingLead(in: space)
            poll(agy, until: "Personal withdrawn") {
                !shell.cloudJournalCenter.leads.withdrawals.values.contains { $0.space == space }
            }
            var finished = false
            Task { [shell] in
                let problem = await shell.shareLead(in: space, server: Self.server) { phones, _, _ in
                    agy.cloud.onDevices = { [weak shell] in shell?.stopSharingLead(in: space) }
                    return phones.last
                }
                XCTAssertEqual(problem, "The Lead or server changed. Choose the iPhone again.")
                finished = true
            }
            agy.harness.waitUntil("cancelled during pairing check") { finished }
            XCTAssertEqual(agy.cloud.requests.filter { $0 == "POST /leads" }.count, 1)
            XCTAssertNil(agy.task.cloudJournal)
            XCTAssertNotNil(shell.leadShare(codex, journal: try XCTUnwrap(codex.cloudJournal)))
        }
    }

    func testPersonalLeadChecksReadinessAndServerBeforeChoosingAPhone() throws {
        try withPersonalLead(beforeSharing: { agy, pane in
            let toggle = pane.conversationSwitch
            self.set(pane.cloudSwitch, true)
            self.set(pane.profilesSwitch, true)
            self.set(pane.leadProfileSwitch, true)
            self.sync(agy.harness, until: "only a card") { agy.cloud.snapshots.last?.count == 1 }
            XCTAssertNil(agy.task.cloudJournal)
            XCTAssertEqual(toggle.state, .off)
            self.set(toggle, true)
            agy.harness.waitUntil("unidentified conversation") { pane.conversationScope.stringValue.contains("hasn’t identified") }
            try agy.bind(agy.conversation)
            agy.cloud.keepsAgyThreads = true
            self.set(toggle, true)
            agy.harness.waitUntil("legacy server refusal") { pane.conversationScope.stringValue.contains("Update Nirux Cloud") }
            let reason = pane.conversationScope.stringValue
            pane.refreshCloudSwitch()
            pane.view.layoutSubtreeIfNeeded()
            XCTAssertEqual(pane.conversationScope.stringValue, reason)
            XCTAssertGreaterThan(pane.conversationScope.frame.width, 0)
            XCTAssertGreaterThanOrEqual(pane.conversationScope.frame.height, pane.conversationScope.intrinsicContentSize.height)
            XCTAssertFalse(agy.cloud.requests.contains("GET /devices"))
            XCTAssertTrue(agy.harness.alerts.isEmpty)
            agy.cloud.agyLeads = true
            agy.harness.alertResponses = [.alertSecondButtonReturn]
            self.set(toggle, true)
            agy.harness.waitUntil("no phone selected") { toggle.isEnabled && !agy.harness.alerts.isEmpty }
            XCTAssertEqual(toggle.state, .off)
            XCTAssertFalse(agy.cloud.requests.contains("POST /leads"))
        }) { agy, codex, other in
            let pane = try XCTUnwrap(agy.shell.spaceSettings).defaults
            XCTAssertFalse(pane.conversationScope.stringValue.contains("Update Nirux Cloud"))
            let old = try XCTUnwrap(agy.task.cloudJournal)
            self.set(pane.conversationSwitch, false)
            self.sync(agy.harness, until: "Personal withdrawn") { agy.cloud.deletes == 1 && pane.conversationSwitch.isEnabled }
            XCTAssertNil(agy.shell.leadShare(agy.task, journal: old))
            XCTAssertEqual(pane.leadProfileSwitch.state, .on)
            XCTAssertEqual(other.deletes, 0)
            XCTAssertNotNil(agy.shell.leadShare(codex, journal: try XCTUnwrap(codex.cloudJournal)))
        }
    }

    func testPersonalLeadAcceptsPhoneMessagesAndPhotoAnswersOnlyAtRest() throws {
        try withPersonalLead(beforeSharing: { agy, _ in
            agy.pty.typePromptFromUser("old prompt\r")
            try agy.says("working")
            try agy.shows([AgyTranscript.typed("old prompt"), AgyTranscript.said("old answer")])
        }) { agy, codex, other in
            let cloud = agy.cloud
            cloud.directText = Self.text
            let polls = cloud.polls
            poll(agy, until: "still on server") { cloud.polls > polls + 1 }
            XCTAssertEqual(cloud.takes, 0)
            XCTAssertEqual(try agy.asksHook(), [])
            try agy.append([AgyTranscript.said("old turn finished?")])
            try agy.says("done")
            try takes(agy)
            poll(agy, until: "delivered to Personal") { cloud.outcomes == ["delivered"] }
            XCTAssertEqual(cloud.checks, 2)
            XCTAssertEqual(agy.printer.received.components(separatedBy: Self.text).count, 2)
            poll(agy, until: "agent read it") { cloud.outcomes.last == "active" }
            try agy.append([
                AgyTranscript.typed(Self.text), AgyTranscript.said("private update", calling: "run_command", ["CommandLine": "secret"]),
                AgyTranscript.said("Which notebook should I open?")
            ])
            try agy.says("done")
            poll(agy, until: "question") { cloud.entries.contains { $0.type == "wait.opened" } }
            let wait = try XCTUnwrap(cloud.digest().question)
            let image = UUID()
            let path = "/tasks/\(cloud.leadTask)/images/\(image.uuidString.lowercased())"
            cloud.pictures[path] = Data([137, 80, 78, 71])
            let seq = cloud.answer("The blue one", to: wait.id, images: [image])
            try takes(agy, "The blue one")
            poll(agy, until: "question answered once") { cloud.entries.contains { $0.fields["by"] as? Int == seq } }
            XCTAssertEqual(cloud.checkedAnswers, [seq, seq])
            XCTAssertEqual(cloud.requests.filter { $0 == "GET \(path)" }.count, 1)
            XCTAssertEqual(agy.printer.received.components(separatedBy: "The blue one").count, 2)
            XCTAssertTrue(agy.printer.received.contains(image.uuidString))
            try agy.append([AgyTranscript.typed("The blue one"), AgyTranscript.said("Opened the blue notebook.")])
            try agy.says("done")
            poll(agy, until: "reply") { cloud.entries.contains { $0.fields["text"] as? String == "Opened the blue notebook." } }
            XCTAssertTrue(cloud.steps.isEmpty)
            XCTAssertEqual(cloud.entries.compactMap { $0.fields["text"] as? String },
                           ["Which notebook should I open?", "The blue one", "Opened the blue notebook."])
            let sent = cloud.bodies.joined()
            for word in ["old", "private update", "run_command", Self.text, "THOUGHT", "nirux-reply-", agy.conversation] {
                XCTAssertFalse(sent.contains(word), word)
            }
            XCTAssertFalse(other.bodies.joined().contains("notebook"))
            agy.shell.stopSharingLead(in: codex.profileID)
            poll(agy, until: "only Codex withdrawn") { other.deletes == 1 }
            XCTAssertNotNil(agy.shell.leadShare(agy.task, journal: try XCTUnwrap(agy.task.cloudJournal)))
        }
    }

    func testPersonalLeadKeepsInternalAndUnfinishedTurnsPrivate() throws {
        try withPersonalLead { agy, _, _ in
            let pane = try XCTUnwrap(agy.shell.spaceSettings).defaults
            agy.pty.typePromptFromUser("Missing reply\r")
            try agy.says("working")
            try agy.says("done")
            poll(agy, until: "unverified reply") { pane.conversationScope.stringValue.contains("couldn’t verify") }
            pane.refreshCloudSwitch()
            XCTAssertTrue(pane.conversationScope.stringValue.contains("couldn’t verify"))
            XCTAssertEqual(pane.conversationSwitch.state, .on)
            try agy.shows([])
            let privateTurns: [(input: [String: Any], answer: [String: Any], end: String, internalPrompt: Bool)] = [
                (AgyTranscript.typed("notice"), AgyTranscript.said("Internal reply?"), "done", true),
                (AgyTranscript.given("instructions"), AgyTranscript.said("Hook reply?"), "done", false),
                (AgyTranscript.typed("question"), AgyTranscript.said("Interrupted?"), "idle", false),
                (AgyTranscript.typed("question"), AgyTranscript.said("Failed?"), "error", false),
                (AgyTranscript.typed("question"), AgyTranscript.said("Call?", calling: "run_command", ["CommandLine": "ls"]), "done", false),
                (AgyTranscript.typed("question"), AgyTranscript.said("AKIAIOSFODNN7EXAMPLE\nQuestion?"), "done", false),
                (AgyTranscript.typed("question"), AgyTranscript.said("<INSTRUCTIONS> Private?"), "done", false)
            ]
            for step in privateTurns {
                agy.pty.sendRaw("question\r", typedByNirux: step.internalPrompt)
                try agy.says("working")
                var input = step.input
                input["created_at"] = Date().formatted(.iso8601)
                try agy.append([input, step.answer])
                try agy.says(step.end)
                agy.shell.syncCloudJournals(snapshot: agy.harness.shownReading())
            }
            XCTAssertTrue(pane.conversationScope.stringValue.contains("privacy filter"))
            agy.pty.typePromptFromUser("local question\r")
            try agy.says("working")
            try agy.append([AgyTranscript.typed("local question"), AgyTranscript.said("A new reply.")])
            try agy.says("done")
            poll(agy, until: "local question answered") { agy.cloud.entries.contains { $0.fields["text"] as? String == "A new reply." } }
            XCTAssertFalse(pane.conversationScope.stringValue.contains("privacy filter"))
            XCTAssertEqual(agy.cloud.entries.compactMap { $0.fields["text"] as? String }, ["A new reply."])
            XCTAssertTrue(agy.cloud.steps.isEmpty)
            XCTAssertFalse(agy.cloud.entries.contains { $0.type == "wait.opened" })
            XCTAssertFalse(agy.cloud.bodies.joined().contains("local question"))
        }
    }

    func testPersonalLeadSwitchAndReturnDuringClaimLosesTheClaimedMessage() throws {
        try withPersonalLead { agy, codex, other in
            let leads = agy.shell.cloudJournalCenter.leads
            let share = try XCTUnwrap(leads.active[agy.task.profileID])
            defer { agy.cloud.onTake = nil }
            agy.cloud.onTake = {
                try agy.bind(UUID().uuidString.lowercased())
                try agy.bind(agy.conversation)
                XCTAssertNil(leads.active[agy.task.profileID])
                agy.cloud.onTake = nil
            }
            agy.cloud.directText = Self.text
            poll(agy, until: "the message claimed") { agy.cloud.takes == 1 }
            let polls = agy.cloud.polls
            poll(agy, until: "shared again") { agy.cloud.polls > polls && leads.active[agy.task.profileID] != nil }
            XCTAssertFalse(leads.active[agy.task.profileID] === share)
            XCTAssertEqual(leads.active[agy.task.profileID]?.scope, share.scope)
            XCTAssertEqual(agy.cloud.takes, 1)
            XCTAssertEqual(agy.cloud.deletes, 0)
            XCTAssertFalse(agy.isPasted)
            XCTAssertEqual(try agy.asksHook(), [])
            XCTAssertNotNil(agy.shell.leadShare(codex, journal: try XCTUnwrap(codex.cloudJournal)))
            XCTAssertEqual(other.deletes, 0)
        }
    }

    func testPersonalLeadRevocationDuringQuestionProofBlocksTheAnswer() throws {
        try withPersonalLead { agy, _, _ in
            agy.pty.typePromptFromUser("Review\r")
            try agy.says("working")
            try agy.shows([AgyTranscript.typed("Review"), AgyTranscript.said("Which notebook?")])
            try agy.says("done")
            poll(agy, until: "question") { agy.cloud.entries.contains { $0.type == "wait.opened" } }
            let wait = try XCTUnwrap(agy.cloud.digest().question)
            let space = agy.task.profileID
            let shell = agy.shell
            agy.cloud.onCheckAnswer = { [weak shell] in shell?.stopSharingLead(in: space) }
            let seq = agy.cloud.answer("Never paste", to: wait.id)
            poll(agy, until: "grant withdrawn") { agy.cloud.deletes == 1 }
            XCTAssertEqual(agy.cloud.checkedAnswers, [seq])
            XCTAssertFalse(agy.isPasted)
            XCTAssertEqual(try agy.asksHook(), [])
        }
    }

    func testPersonalLeadCancellationKeepsRemovalBehindCreation() throws {
        try withPersonalLead { agy, _, _ in
            let shell = agy.shell
            let space = agy.task.profileID
            let pane = try XCTUnwrap(shell.spaceSettings).defaults
            set(pane.conversationSwitch, false)
            poll(agy, until: "first withdrawal complete") { pane.conversationSwitch.isEnabled && agy.cloud.deletes == 1 }
            agy.cloud.leadTask = "task_fiction00003"
            agy.cloud.onCreate = { [weak shell] in
                let shell = try XCTUnwrap(shell)
                shell.stopSharingLead(in: space)
                shell.settleLeadWithdrawals(now: Date())
                XCTAssertTrue(shell.cloudJournalCenter.leads.removing.isEmpty)
            }
            agy.harness.alertMenuChoices = [1]
            agy.harness.alertResponses = [.alertSecondButtonReturn]
            set(pane.conversationSwitch, true)
            poll(agy, until: "second generation withdrawn") { pane.conversationSwitch.isEnabled && agy.cloud.deletes == 2 }
            XCTAssertEqual(pane.conversationSwitch.state, .off)
            XCTAssertTrue(pane.conversationScope.stringValue.contains("Choose the iPhone again"))
            XCTAssertNil(agy.task.cloudJournal)
        }
    }

    func testPersonalLeadExpiredClaimWithholdsEnterAndReportsUncertainty() throws {
        try withPersonalLead { agy, _, _ in
            agy.cloud.expiresOnceChecked = true
            agy.cloud.directText = Self.text
            poll(agy, until: "claim expired after paste") { agy.cloud.outcomes == ["uncertain"] }
            XCTAssertEqual(agy.cloud.checks, 2)
            XCTAssertEqual(agy.cloud.takes, 1)
            agy.harness.waitUntil("unsent paste") { agy.printer.received.contains(Self.text) }
            XCTAssertFalse(agy.printer.received.contains("\n"))
            XCTAssertEqual(try agy.asksHook(), [])
        }
    }

    func testPersonalLeadStaysSharedWhenOnlyItsNextAgentChanges() throws {
        try withPersonalLead { agy, codex, other in
            try agy.says("working")
            try agy.says("blocked:kind=permission")
            agy.cloud.directText = Self.text
            poll(agy, until: "dialog on Mac") { agy.cloud.entries.contains { $0.fields["status"] as? String == "needs-you" } }
            XCTAssertFalse(agy.cloud.entries.contains { $0.type == "wait.opened" })
            agy.shell.changeSpaceDefaults(spaceID: agy.task.profileID) { $0.leadAgent = .codex }
            let polls = agy.cloud.polls
            poll(agy, until: "still offered") { agy.cloud.polls > polls }
            XCTAssertEqual(agy.cloud.deletes, 0)
            XCTAssertEqual(agy.cloud.takes, 0)
            XCTAssertFalse(agy.isPasted)
            XCTAssertEqual(other.deletes, 0)
            XCTAssertNotNil(agy.shell.leadShare(codex, journal: try XCTUnwrap(codex.cloudJournal)))
        }
    }

    func testPersonalLeadServerDowngradeLeavesCodexActive() throws {
        try withPersonalLead { agy, codex, other in
            agy.cloud.agyLeads = false
            agy.cloud.keepsAgyThreads = true
            agy.shell.cloudJournalCenter.recheck(Self.server)
            agy.cloud.directText = Self.text
            let pane = try XCTUnwrap(agy.shell.spaceSettings).defaults
            poll(agy, until: "only Antigravity paused") { pane.conversationScope.stringValue.contains("no longer supports Antigravity") }
            XCTAssertNil(agy.task.cloudJournal)
            XCTAssertEqual(pane.conversationSwitch.state, .on)
            XCTAssertEqual(agy.cloud.takes, 0)
            XCTAssertFalse(agy.isPasted)
            XCTAssertNotNil(agy.shell.leadShare(codex, journal: try XCTUnwrap(codex.cloudJournal)))
            agy.cloud.agyLeads = true
            agy.shell.cloudJournalCenter.recheck(Self.server)
            try takes(agy)
            poll(agy, until: "delivered once the server is back") { agy.cloud.outcomes == ["delivered"] }
            XCTAssertEqual([agy.cloud.deletes, other.deletes], [0, 0])
            XCTAssertFalse(pane.conversationScope.stringValue.contains("Paused."))
        }
    }

    func testPersonalLeadExitWithQueuedMessageLeavesNothingForTheHook() throws {
        try withPersonalLead { agy, codex, _ in
            try agy.says("working")
            let polls = agy.cloud.polls
            agy.cloud.directText = Self.text
            poll(agy, until: "message still waiting") { agy.cloud.polls > polls + 1 }
            XCTAssertEqual(kill(agy.front.instance.pid, SIGTERM), 0)
            agy.harness.waitUntil("Antigravity exited") { !ProcessSnapshot().contains(agy.front.instance) }
            poll(agy, until: "Personal paused") { agy.task.cloudJournal == nil }
            XCTAssertEqual(agy.cloud.takes, 0)
            XCTAssertEqual(try agy.asksHook(), [])
            XCTAssertNotNil(agy.shell.leadShare(codex, journal: try XCTUnwrap(codex.cloudJournal)))
        }
    }

    private func withAgy(stops: Bool = false, holding: Bool = false, _ body: (Agy) throws -> Void) throws {
        let home = try rolloutFolder()
        let conversation = UUID().uuidString.lowercased()
        let logs = home.appendingPathComponent(".gemini/antigravity-cli/brain/\(conversation)/.system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let printer = AgentPrinter(folder: try temporaryFolder("nirux-agy"))
        let command = try printer.command(named: "agy", printing: Agy.status("idle"))
        try withTask(.agy, workerCommand: { _ in command }) { harness, task, cloud, _ in
            let shell = harness.shell
            shell.sideEffects.homeDirectory = { home.path }
            (cloud.version, cloud.keepsAgyThreads, cloud.direct) = (7, true, true)
            (cloud.stops, cloud.supportsHolding) = (stops, holding)
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            pty.midTurnPause = 0.02
            let front = try XCTUnwrap(pty.foregroundProcess(snapshot: harness.shownReading()))
            let start = try XCTUnwrap(AgentHookEvent(
                kind: .agy, payload: ["hookEventName": "SessionStart", "conversationId": conversation, "cwd": task.cwd],
                env: ["NIRUX_AGENT_UUID": try XCTUnwrap(column.agentUUID)], now: Date().timeIntervalSince1970, emitterProcess: front.instance
            ))
            shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(start))])
            let agy = Agy(
                harness: harness, task: task, column: column, pty: pty, front: front, cloud: cloud, printer: printer,
                conversation: conversation, transcript: logs.appendingPathComponent("transcript_full.jsonl")
            )
            try show(task, true)
            sync(harness, until: "its conversation offered") { cloud.offered != nil }
            try body(agy)
        }
    }

    /// Heartbeats, the next poll due at once, until `done`.
    private func poll(_ agy: Agy, until what: String, _ done: @escaping @MainActor () -> Bool) {
        sync(agy.harness, seeing: agy.cloud, until: what) {
            agy.box?.next = .distantPast
            return done()
        }
    }

    /// `words` and their Enter reach it, and its turn begins.
    private func takes(_ agy: Agy, _ words: String = text) throws {
        poll(agy, until: "“\(words)” and its Enter") { agy.printer.received.hasSuffix("\(words)\u{1B}[201~\n") }
        try agy.says("working")
    }

    /// A message its hook may take.
    private func hand(_ agy: Agy) throws {
        try agy.says("working")
        agy.cloud.directText = Self.text
        poll(agy, until: "left for its hook") { agy.box?.handed != nil }
    }

    func testLiveScreenAntigravityClearsWhenTheShellTakesOver() throws {
        try withAgy(stops: true) { agy in
            try agy.says("working")
            let read = try liveReader(agy.shell, agy.task, agy.pty, agy.front)
            @MainActor func paint(_ text: String) throws {
                try agy.printer.say("\u{1B}[2J\u{1B}[H\(text)\r\n⢿  Generating...\r\n────\r\n>\r\n────\r\nesc to cancel")
                agy.harness.waitUntil("its screen") { agy.printer.hasSaidAll && agy.pty.readWritten() == true }
            }
            try paint("The trees")
            XCTAssertNil(read())
            try paint("The trees move in the wind")
            XCTAssertEqual(read(), "move in the")
            XCTAssertEqual(kill(agy.front.instance.pid, SIGSTOP), 0)
            agy.harness.waitUntil("the shell") { agy.pty.foregroundProcess(snapshot: agy.harness.shownReading())?.name == "zsh" }
            XCTAssertNil(read())
        }
    }

    func testAStopReachesAntigravityWhileItsHookWaits() throws {
        try withAgy(stops: true, holding: true) { agy in
            let cloud = agy.cloud
            try hand(agy)
            let id = try XCTUnwrap(agy.box?.handed?.id.uuidString)
            let address = try XCTUnwrap(cloud.offered)
            let turn = try XCTUnwrap(cloud.turns.last ?? nil)
            cloud.directText = "Next message"
            poll(agy, until: "the same message held") { cloud.held == id }
            XCTAssertEqual(cloud.offered, address)
            XCTAssertEqual(cloud.turns.last ?? nil, turn)
            XCTAssertEqual(cloud.outcomes, [])
            cloud.askStop()
            poll(agy, until: "Esc") { agy.printer.received == "\u{1B}" }
            XCTAssertEqual(cloud.held, id)
            XCTAssertEqual(cloud.takes, 1)
            try agy.says("idle")
            XCTAssertEqual(try agy.asksHook(), [])
            poll(agy, until: "both receipts") { cloud.outcomes == ["refused"] && cloud.stopOutcomes == ["interrupted"] }
            XCTAssertEqual(agy.printer.received, "\u{1B}")
            XCTAssertEqual(cloud.takes, 1)
        }
    }

    func testAnOlderServerGetsNoPollWhileTheHookWaits() throws {
        try withAgy(stops: true) { agy in
            try hand(agy)
            let count = agy.cloud.polls
            agy.box?.next = .distantPast
            sync(agy.harness, until: "a heartbeat") { agy.box?.next != .distantPast && agy.box?.busy == false }
            XCTAssertEqual(agy.cloud.polls, count)
            XCTAssertEqual(try agy.asksHook(), [Self.text])
        }
    }

    func testRemovingThePhoneWithdrawsTheMessageFromTheHook() throws {
        try withAgy(holding: true) { agy in
            try hand(agy)
            agy.cloud.expireClaim = true
            poll(agy, until: "withdrawn") { agy.box?.handed == nil }
            agy.harness.waitUntil("poll over") { agy.box?.busy == false }
            XCTAssertEqual(try agy.asksHook(), [])
            XCTAssertEqual(agy.cloud.outcomes, [])
            XCTAssertEqual(agy.cloud.takes, 1)
        }
    }

    func testLosingTheMessageClaimDoesNotLoseTheStop() throws {
        try withAgy(stops: true, holding: true) { agy in
            let cloud = agy.cloud
            try hand(agy)
            XCTAssertEqual(try agy.asksHook(), [Self.text])
            cloud.askStop()
            poll(agy, until: "Esc") { agy.printer.received == "\u{1B}" }
            var finished = false
            cloud.onFinish = { receipt in
                XCTAssertEqual(receipt["state"], "uncertain")
                finished = true
                throw NiruxCloudClient.Failure.answered(status: 409, reason: nil)
            }
            try agy.says("idle")
            poll(agy, until: "both receipts tried") { finished && cloud.stopOutcomes == ["interrupted"] }
            XCTAssertEqual(cloud.takes, 1)
            XCTAssertEqual(agy.printer.received, "\u{1B}")
        }
    }

    func testOnlyIdleConfirmsAntigravityStopped() throws {
        try withAgy(stops: true) { agy in
            let cloud = agy.cloud
            for end in ["done", "error", nil] {
                let before = agy.printer.received
                let count = cloud.stopOutcomes.count
                try agy.says("working")
                poll(agy, until: "the turn offered") { (cloud.turns.last ?? nil) != nil }
                cloud.askStop()
                poll(agy, until: "Esc") { agy.printer.received == before + "\u{1B}" }
                if let end {
                    try agy.says(end)
                    try agy.says("idle")
                }
                poll(agy, until: "Stop settled") { cloud.stopOutcomes.count > count }
                XCTAssertEqual(cloud.stopOutcomes.last, end == nil ? "uncertain" : "refused turn-over")
                let polls = cloud.polls
                poll(agy, until: "no second Esc") { cloud.polls > polls }
                XCTAssertNil(cloud.turns.last ?? nil)
            }
        }
    }

    func testAStopSkipsADialogAndTheNextAntigravityTurn() throws {
        try withAgy(stops: true) { agy in
            let cloud = agy.cloud
            defer { cloud.onStopTaken = nil }
            @MainActor func beforeGrant(_ states: String...) throws {
                let before = agy.pty.saidChanges
                try agy.printer.say(states.map { Agy.status($0) }.joined())
                agy.harness.waitUntil("terminal read before grant") { agy.pty.saidChanges == before + states.count }
            }
            try agy.says("working")
            poll(agy, until: "turn offered") { (cloud.turns.last ?? nil) != nil }
            let turn = try XCTUnwrap(cloud.turns.last ?? nil)
            cloud.onStopTaken = { try beforeGrant("blocked:kind=permission") }
            cloud.askStop()
            poll(agy, until: "dialog refused") { cloud.stopOutcomes == ["refused question"] }
            try agy.says("working")
            cloud.onStopTaken = { try beforeGrant("done", "working") }
            cloud.askStop()
            poll(agy, until: "another turn") { cloud.stopOutcomes.last == "refused turn-over" }
            poll(agy, until: "a new name") { (cloud.turns.last ?? nil).map { $0 != turn } == true }
            XCTAssertEqual(agy.printer.received, "")
        }
    }

    func testAMessageGoesIntoTheTurnThroughItsHookOnceAndTheNextOnceItWasRead() throws {
        try withAgy { agy in
            let prompt = AgyTranscript.typed("TYPED")
            try agy.shows([prompt])
            try hand(agy)
            XCTAssertTrue(agy.cloud.entries.contains { $0.type == "side.speaks" }, "the server takes a message for a Mac that speaks its protocol")
            XCTAssertEqual(try agy.asksHook(UUID().uuidString), [], "a subagent's hook")
            XCTAssertEqual(try agy.asksHook(of: .init(pid: 1, startedAt: 0)), [], "the same conversation in another process")
            XCTAssertEqual(try agy.asksHook(), [Self.text])
            XCTAssertEqual(try agy.asksHook(), [], "once")

            agy.cloud.directText = "And the second page"
            let same = AgyTranscript.typed("<USER_REQUEST>\n\(Self.text)\n</USER_REQUEST>")
            try agy.shows([prompt, same])
            agy.box?.next = .distantPast
            sync(agy.harness, until: "a heartbeat") { agy.box?.next != .distantPast && agy.box?.busy == false }
            XCTAssertEqual(agy.cloud.outcomes, [], "taken, not read")
            try agy.shows([prompt, same, AgyTranscript.given(Self.text)])
            poll(agy, until: "read, then the next") { agy.cloud.outcomes == ["active"] && agy.box?.handed != nil }
            XCTAssertEqual(try agy.asksHook(), ["And the second page"])
            XCTAssertFalse(agy.isPasted)
        }
    }

    func testAMessageItsTurnLeavesIsTypedAtItsEnd() throws {
        try withAgy { agy in
            try hand(agy)
            try agy.says("done")
            try takes(agy)
            poll(agy, until: "typed") { agy.cloud.outcomes == ["delivered"] }
            XCTAssertEqual(try agy.asksHook(), [], "no longer its hook's")
            poll(agy, until: "its next turn") { agy.cloud.outcomes == ["delivered", "active"] }

            try hand(agy)
            try show(agy.task, false)
            sync(agy.harness, until: "no longer shared") { agy.task.cloudJournal == nil }
            XCTAssertEqual(try agy.asksHook(), [])
        }
    }

    func testAMessageWaitsWhileItsTurnCannotBeRead() throws {
        try withAgy { agy in
            try hand(agy)
            agy.harness.waitUntil("the last heartbeat over") { agy.box?.busy == false }
            let read = agy.shell.readsProcesses
            let processes = agy.harness.shownReading()
            agy.shell.readsProcesses = { ProcessSnapshot(entries: []) }
            agy.box?.next = .distantPast
            agy.shell.syncCloudJournals(snapshot: processes)
            XCTAssertEqual(agy.box?.busy, true)
            agy.harness.waitUntil("its turn looked at") { agy.box?.busy == false }
            agy.shell.readsProcesses = read
            XCTAssertEqual(agy.cloud.outcomes, [])
            XCTAssertEqual(try agy.asksHook(), [Self.text])
        }
    }

    func testAMessageIsWithdrawnOnceTheServerClosedItsTask() throws {
        try withAgy { agy in
            try hand(agy)
            agy.cloud.taskDeleted = true
            try agy.says("blocked:kind=permission")
            sync(agy.harness, until: "its journal lost") { agy.task.cloudJournal?.line.isLost == true }
            sync(agy.harness, until: "withdrawn") { agy.box?.handed == nil }
            XCTAssertEqual(try agy.asksHook(), [])
        }
    }

    /// Nothing takes a message its user no longer waits for.
    func testAMessageIsWithdrawnOnAStopOrAnExit() throws {
        let ends: [(why: String, taken: Bool, outcome: String, reason: String?, act: (Agy) throws -> Void)] = [
            ("a Stop", false, "refused", "turn-over", { try $0.says("idle") }),
            ("a Stop once its hook took it", true, "uncertain", nil, { try $0.says("idle") }),
            ("an error", false, "refused", nil, { try $0.says("error") }),
            ("its exit", false, "refused", "agent-gone", { agy in
                kill(agy.front.instance.pid, SIGKILL)
                agy.harness.waitUntil("its shell") { agy.pty.foregroundProcess(snapshot: agy.harness.shownReading())?.name != "agy" }
            })
        ]
        try withAgy(stops: true) { agy in
            agy.pty.promptPatience = 0.3
            for (why, taken, outcome, reason, act) in ends {
                agy.cloud.outcomes = []
                try hand(agy)
                if taken { XCTAssertEqual(try agy.asksHook(), [Self.text]) }
                try act(agy)
                if why == "a Stop" { XCTAssertEqual(try agy.asksHook(), [], "at once") }
                poll(agy, until: why) { agy.cloud.outcomes == [outcome] }
                XCTAssertEqual(agy.cloud.reasons.last, .some(reason), why)
                XCTAssertEqual(try agy.asksHook(), [], why)
                XCTAssertFalse(agy.isPasted, why)
            }
        }
    }

    /// A line begun on the Mac when the turn ends may still be sent: the message goes into the turn it opens.
    func testAMessageItsHookDidNotTakeWaitsForALineToBeSent() throws {
        try withAgy { agy in
            agy.pty.promptPatience = 60
            try hand(agy)
            agy.pty.sendRaw("d")
            // No longer just typed.
            agy.pty.clock = { Date(timeIntervalSinceNow: 2) }
            try agy.says("done")
            poll(agy, until: "taken back") { agy.box?.handed == nil }
            XCTAssertEqual(agy.cloud.outcomes, [])
            agy.pty.sendRaw("\r")
            try agy.says("working")
            poll(agy, until: "left for its hook again") { agy.box?.handed != nil }
            XCTAssertEqual(try agy.asksHook(), [Self.text])
            XCTAssertFalse(agy.isPasted)
        }
    }

    func testAMessageReadBehindMuchOutputIsSaidReadOnAStop() throws {
        try withAgy { agy in
            try hand(agy)
            XCTAssertEqual(try agy.asksHook(), [Self.text])
            let output = String(repeating: "x", count: NiruxShellView.cloudStepBudget)
            try agy.shows([AgyTranscript.said(output), AgyTranscript.said(output), AgyTranscript.given(Self.text)])
            try agy.says("idle")
            poll(agy, until: "read") { !agy.cloud.outcomes.isEmpty }
            XCTAssertEqual(agy.cloud.outcomes, ["active"])
        }
    }

    /// At rest too, its Enter follows the paste only if nothing came between.
    func testAnythingAnAntigravitySaysSinceThePasteHoldsItsEnter() throws {
        let holds: [(why: String, answer: String, act: (Agy) -> Void)] = [
            ("a dialog", Agy.status("blocked:kind=permission"), { _ in }),
            ("a dialog already answered", Agy.status("blocked:kind=permission") + Agy.status("idle"), { _ in }),
            ("a turn", Agy.status("working"), { _ in }),
            ("a key typed on the Mac", "", { $0.pty.sendRaw("d") })
        ]
        try withAgy { agy in
            let paste = agy.shell.sideEffects.pasteCloudAnswer
            defer { agy.shell.sideEffects.pasteCloudAnswer = paste }
            for (why, answer, act) in holds {
                agy.cloud.outcomes = []
                agy.shell.presentToast("Cleared", tone: .info)
                try agy.printer.answer(paste: answer)
                agy.shell.sideEffects.pasteCloudAnswer = { pty, text, process, done in
                    paste(pty, text, process) { result, at in
                        agy.harness.waitUntil("the paste read: \(why)") { !agy.printer.awaitsPaste }
                        act(agy)
                        done(result, at)
                    }
                }
                let enters = agy.printer.received.filter { $0 == "\n" }.count
                agy.cloud.directText = Self.text
                poll(agy, until: why) { agy.cloud.outcomes == ["uncertain"] }
                XCTAssertEqual(agy.printer.received.filter { $0 == "\n" }.count, enters, why)
                XCTAssertEqual(agy.shell.toast?.message, "The message from your iPhone stayed in the prompt of “\(agy.task.title)”, unsent", why)
                try agy.says("done")
                agy.pty.sendRaw("\r")
                agy.harness.waitUntil("its prompt sent") { agy.printer.received.filter { $0 == "\n" }.count == enters + 1 }
                try agy.says("working")
                try agy.says("done")
            }
        }
    }

    func testAMessageAntigravityWouldRunIsNeverTyped() throws {
        try withAgy { agy in
            for text in ["/clear", "!ls", "& later", "# note", "！ls"] {
                agy.cloud.directText = text
                let before = agy.cloud.polls
                poll(agy, until: "polls behind \(text)") { agy.cloud.polls > before + 1 }
                XCTAssertEqual(agy.cloud.takes, 0, text)
                XCTAssertFalse(agy.isPasted, text)
            }
            agy.cloud.directText = Self.text
            try takes(agy)
            poll(agy, until: "an ordinary message") { agy.cloud.outcomes == ["delivered"] }
        }
    }

    func testAnEnterAntigravityDoesNotAnswerIsUnconfirmed() throws {
        try withAgy { agy in
            agy.shell.missionWaits.startWait = 0.3
            agy.cloud.directText = Self.text
            poll(agy, until: "no turn") { agy.cloud.outcomes == ["uncertain"] }
            XCTAssertEqual(agy.printer.received.filter { $0 == "\n" }.count, 1)
            XCTAssertEqual(agy.shell.toast?.message, "The message from your iPhone may be unsent: check the prompt of “\(agy.task.title)”")
        }
    }

    func testAMessageWaitsBehindADialogOrADraft() throws {
        let holds: [(why: String, hold: (Agy) throws -> Void)] = [
            ("a dialog", { try $0.says("working"); try $0.says("blocked:kind=permission") }),
            ("a draft", { try $0.says("done"); $0.pty.sendRaw("d") })
        ]
        try withAgy { agy in
            for (why, hold) in holds {
                agy.cloud.directText = nil
                try hold(agy)
                agy.cloud.directText = Self.text
                let before = agy.cloud.polls
                poll(agy, until: "polls behind \(why)") { agy.cloud.polls > before + 1 }
                XCTAssertEqual(agy.cloud.takes, 0, why)
                XCTAssertNil(agy.box?.handed, why)
                XCTAssertFalse(agy.isPasted, why)
            }
        }
    }
}

@MainActor
private final class HeldPaste {
    var end: (() -> Void)?
}

@MainActor
private final class JournalCloud {
    struct Entry {
        let seq: Int
        let type: String
        let fields: [String: Any]
    }

    var version = 2
    var supportsPresence = false
    var keepsAgyThreads = false
    var agyLeads = false
    private(set) var bodies: [String] = []
    private(set) var snapshots: [[NSDictionary]] = []
    private(set) var journalOnly: [String] = []
    private(set) var sources: [String] = []
    private(set) var revisions: [Int] = []
    var leads = false
    var chosen: String?
    var devices = ["dev_fiction00001", "dev_fiction00002"].map {
        ["id": $0, "name": "Same phone", "createdAt": "2026-12-16", "expiresAt": "2026-12-17",
         "state": "approved", "screenKey": "synthetic-screen-key-\($0)"]
    }
    var onDevices: (() -> Void)?
    var generation = ""
    var secret = ""
    var deletes = 0
    var checks = 0
    var expireClaim = false
    var expiresOnceChecked = false
    var checkedAnswers: [Int] = []
    var onCheckAnswer: (() throws -> Void)?
    var onCreate: (() throws -> Void)?
    var leadTask = "task_fiction00001"
    /// The Lead thread the server ended by itself.
    var closed: String?
    var direct = false
    var mode: String?
    var offered: String?
    var directText: String? { didSet { if directText != nil { directID = UUID().uuidString } } }
    var queuedTarget: String?
    var polls = 0
    /// Knows a phone's Stop, else refuses a poll that names a turn.
    var stops = false
    var supportsHolding = false
    private(set) var held: String?
    /// The turn each poll offers.
    private(set) var turns: [String?] = []
    private(set) var asked: (id: String, turn: String)?
    private var stopIsTaken = false
    var onStopTaken: (() throws -> Void)?
    /// Its next outcome fails as a lost connection does.
    var losesStopOutcome = false
    private(set) var stopOutcomes: [String] = []

    /// A phone asks to stop the turn offered last.
    func askStop() { asked = turns.last?.map { (UUID().uuidString, $0) } }

    var onTake: (() throws -> Void)?
    var onFinish: (([String: String]) throws -> Void)?
    var takes = 0
    var outcomes: [String] = []
    private var directID = UUID().uuidString
    /// Why, for each outcome.
    private(set) var reasons: [String?] = []
    private var receipts: [String: String] = [:]
    var pictures: [String: Data] = [:]
    /// Out: each request fails as a lost connection does.
    var isDown = false
    var taskDeleted = false
    /// The newest copy's number, who made it and who has the session; nil keeps none.
    var copies: (number: Int, by: String, owner: String)?
    private var copiedBytes = 0
    /// How long the conversation was with each copy, and the last one's.
    private(set) var copiedAt: [Int] = []
    private(set) var copiedText = ""
    /// What a machine gives back once asked: its copy is the newest.
    var returned: [String: Any]?
    /// How many times a poll fails first.
    var pollFailures = 0
    /// Refuses the copies, a 409 as if the Mac had left the newest.
    var copyRefusals: [Int] = []
    /// Takes the next copy, its answer lost on the way.
    var losesCopyAnswer = false
    /// What it says of the other agents' copies.
    var otherCopies: [String] = []
    private(set) var sentCopies: [NSDictionary] = []
    /// The query of each request to remove one.
    private(set) var removals: [String] = []
    var removalsFail = false
    var losesPolls = false
    /// Takes the next removal, its answer lost on the way.
    var losesRemovalAnswer = false
    /// Each reading of the journal.
    var onRead: (() throws -> Void)?
    /// The task made, the answer to its start lost on the way.
    var losesStartAnswers = false
    /// Access turns the token down: every request gets a bare 403.
    var turnsTokensDown = false
    /// Each wait.closed write fails as a lost connection does.
    var losesWaitCloses = false
    private(set) var missed = 0
    private(set) var started: [(id: String, title: String, agent: String, owner: String, workspace: NSDictionary?)] = []
    private(set) var entries: [Entry] = []
    var steps: [NSDictionary] { entries.filter { $0.type == "steps" }.flatMap { $0.fields["steps"] as? [NSDictionary] ?? [] } }
    private(set) var requests: [String] = []
    private var keys: [String: Int] = [:]

    private func json(_ entry: Entry) -> [String: Any] { ["seq": entry.seq, "type": entry.type, "data": entry.fields] }

    private func settleStop(_ outcome: String) {
        (asked, stopIsTaken) = (nil, false)
        stopOutcomes.append(outcome)
    }

    func digest() throws -> NiruxCloud.Digest {
        let data = try JSONSerialization.data(withJSONObject: entries.map(json))
        return NiruxCloud.Digest(try JSONDecoder().decode([NiruxCloud.Entry].self, from: data))
    }

    /// A screen answers `wait` with `text`; its number.
    @discardableResult
    func answer(_ text: String, to wait: String, images: [UUID] = []) -> Int {
        entries.append(Entry(seq: entries.count + 1, type: "message", fields: [
            "from": "user", "text": text, "answers": wait, "images": images.map(\.uuidString)
        ]))
        return entries.count
    }

    /// The phone's message to `target`, queued in the thread.
    func send(_ text: String, to target: UUID) {
        directText = text
        entries.append(Entry(seq: entries.count + 1, type: "direct.message", fields: [
            "id": directID, "target": target.uuidString, "mode": "send", "text": text, "images": [String]()
        ]))
    }

    /// A machine goes on with the session from its newest copy.
    func takeSession() {
        copies = copies.map { ($0.number, $0.by, "cloud") }
        entries.append(Entry(seq: entries.count + 1, type: "owner.changed", fields: ["to": "cloud"]))
    }

    func settleMessage(_ state: String) {
        entries.append(Entry(seq: entries.count + 1, type: "direct.receipt", fields: ["id": directID, "state": state]))
    }

    func open(_ wait: String) {
        entries.append(Entry(seq: entries.count + 1, type: "wait.opened", fields: ["wait": wait]))
    }

    func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        guard !isDown else {
            missed += 1
            throw URLError(.notConnectedToInternet)
        }
        let url = try XCTUnwrap(request.url)
        let method = request.httpMethod ?? "GET"
        requests.append("\(method) \(url.path)")
        if let body = request.httpBody { bodies.append(String(decoding: body, as: UTF8.self)) }
        if turnsTokensDown { return (Data(), HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)!) }
        var parts = url.path.split(separator: "/").map(String.init)
        let body = try request.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        func reply(_ object: Any, status: Int = 200) throws -> (Data, URLResponse) {
            (try JSONSerialization.data(withJSONObject: object), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        if leads {
            switch (method, parts) {
            case ("GET", ["devices"]):
                onDevices?()
                return try reply(devices)
            case ("GET", _) where parts.first == "devices":
                let device = try XCTUnwrap(devices.first { $0["id"] == parts.last })
                return try reply(device.filter { $0.key != "screenKey" })
            case ("POST", ["leads"]):
                let body = try XCTUnwrap(body)
                chosen = body["deviceId"] as? String
                secret = try XCTUnwrap(body["secret"] as? String)
                generation = try XCTUnwrap(body["generation"] as? String)
                XCTAssertEqual(Set(body.keys), ["secret", "deviceId", "space", "id", "generation", "line", "agent", "title", "target"])
                var scope = body.filter { ["id", "deviceId", "generation", "target"].contains($0.key) }
                scope["source"] = CloudTask.digest(secret)
                let space = try XCTUnwrap(body["space"])
                entries = [
                    Entry(seq: 1, type: "task.created", fields: [:]), Entry(seq: 2, type: "task.space", fields: ["space": space]),
                    Entry(seq: 3, type: "task.role", fields: ["role": ["kind": "lead"]]),
                    Entry(seq: 4, type: "side.speaks", fields: ["side": "mac", "protocol": 7])
                ]
                try onCreate?()
                return try reply(["id": leadTask, "title": "Lead", "owner": "mac", "wanted": "mac",
                                  "status": "idle", "space": space, "agent": try XCTUnwrap(body["agent"]), "role": ["kind": "lead"], "leadConversationV1": scope], status: 201)
            case ("DELETE", _) where parts.first == "leads":
                XCTAssertEqual(parts.last, generation)
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Nirux-Source"), secret)
                deletes += 1
                return try reply([:], status: 204)
            default: break
            }
            if parts.first == "tasks" {
                if parts[1] == closed { return try reply(["error": "conversation unavailable"], status: 409) }
                XCTAssertEqual(parts[1], leadTask)
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Nirux-Source"), secret)
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Nirux-Lead"), generation)
                if parts.last == "check" {
                    checkedAnswers.append(try XCTUnwrap(body?["seq"] as? Int))
                    try onCheckAnswer?()
                    return try reply(["current": true])
                }
                parts[1] = "task_synthetic1"
            }
        }
        if let picture = pictures[url.path], method == "GET" {
            return (picture, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!)
        }
        if direct, url.path.hasSuffix("/direct/mac"), let body {
            if losesPolls { throw URLError(.networkConnectionLost) }
            if taskDeleted { return try reply(["error": "task not found"], status: 404) }
            switch body["type"] as? String {
            case "poll":
                polls += 1
                guard pollFailures == 0 else {
                    pollFailures -= 1
                    return try reply(["error": "unavailable"], status: 503)
                }
                offered = (body["capability"] as? [String: Any])?["target"] as? String
                mode = (body["capability"] as? [String: Any])?["mode"] as? String
                if let queuedTarget, offered != queuedTarget || mode != "send" { directText = nil }
                let turn = body["turn"] as? String
                guard stops || turn == nil else { return try reply(["error": "invalid request"], status: 400) }
                turns.append(turn)
                XCTAssertFalse(stopIsTaken, "a poll records a Stop not finished as uncertain")
                if let asked, asked.turn != turn { settleStop("refused turn-over") }
                var mail = asked.map { ["interrupt": ["id": $0.id, "turn": $0.turn] as [String: Any]] } ?? [:]
                if let copies { mail["copy"] = ["owner": copies.owner, "number": copies.number, "by": copies.by] }
                held = body["holding"] as? String
                if let held {
                    XCTAssertTrue(supportsHolding)
                    if expireClaim { mail["receipt"] = ["id": held, "state": "uncertain"] }
                    return try reply(mail)
                }
                if let mode, let offered, let directText {
                    mail["head"] = ["target": offered, "mode": mode, "id": directID, "text": directText, "images": []]
                }
                return try reply(mail)
            case "take-interrupt":
                stopIsTaken = true
                try onStopTaken?()
                return try reply(["granted": true, "receipt": ["id": XCTUnwrap(body["id"] as? String), "state": "claimed"]])
            case "finish-interrupt":
                if losesStopOutcome {
                    losesStopOutcome = false
                    throw URLError(.networkConnectionLost)
                }
                let receipt = body.filter { ["id", "state", "reason"].contains($0.key) }
                XCTAssertEqual(receipt["id"] as? String, asked?.id)
                settleStop([receipt["state"], receipt["reason"]].compactMap { $0 as? String }.joined(separator: " "))
                return try reply(["receipt": receipt])
            case "check":
                checks += 1
                if expireClaim { return try reply(["error": "conversation unavailable"], status: 409) }
                expireClaim = expiresOnceChecked
                return try reply(["current": true])
            case "take":
                takes += 1
                try onTake?()
                directText = nil
                return try reply(["granted": true, "receipt": ["id": directID, "state": "claimed"]])
            case "finish":
                try onFinish?(XCTUnwrap(body as? [String: String]))
                let (id, state, reason) = (try XCTUnwrap(body["id"] as? String), try XCTUnwrap(body["state"] as? String), body["reason"] as? String)
                guard stops || reason == nil else { return try reply(["error": "invalid request"], status: 400) }
                // As on the server, the same receipt sent again changes nothing.
                if receipts.updateValue(state, forKey: id) != state {
                    outcomes.append(state)
                    reasons.append(reason)
                }
                return try reply(["receipt": ["id": id, "state": state]])
            default: throw URLError(.badURL)
            }
        }
        switch (method, parts) {
        case ("GET", ["protocol"]):
            let agy = Dictionary(uniqueKeysWithValues: ((keepsAgyThreads ? ["agyThreadsV1"] : []) + otherCopies).map { ($0, true) })
            return try reply(["version": version, "phones": leads, "agentPresence": supportsPresence ? 1 : 0, "directMessagesV1": direct,
                              "directInterruptV1": stops, "directHoldingV1": supportsHolding, "leadConversationV1": leads,
                              "agyLeadConversationV1": agyLeads, "copiesV1": copies != nil].merging(agy) { $1 })
        case ("PUT", ["tasks", "task_synthetic1", "copy"]):
            sentCopies.append(try XCTUnwrap(body) as NSDictionary)
            let newest = try XCTUnwrap(copies)
            let refusal = copyRefusals.isEmpty ? nil : copyRefusals.removeFirst()
            if let refusal, refusal != 409 { return try reply(["error": "too large"], status: refusal) }
            guard refusal == nil, newest.owner == "mac", body?["after"] as? Int == newest.number else {
                return try reply(["owner": newest.owner, "number": newest.number, "by": newest.by, "transcript": copiedBytes], status: 409)
            }
            copies = (newest.number + 1, "mac", "mac")
            let part = try XCTUnwrap((body as NSDictionary?)?.value(forKeyPath: "session.transcript") as? [String: Any])
            let gzip = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(part["gzip"] as? String)))
            let from = try XCTUnwrap(part["from"] as? Int), added = try CloudSnapshot.run("/usr/bin/gzip", ["-dc"], in: "/", input: gzip)
            copiedText = String(copiedText.prefix(from)) + String(decoding: added, as: UTF8.self)
            copiedBytes = from + added.count
            copiedAt.append(copiedBytes)
            if losesCopyAnswer {
                losesCopyAnswer = false
                throw URLError(.networkConnectionLost)
            }
            return try reply(["number": newest.number + 1, "at": "2026-12-24T04:00:00.000Z"])
        case ("DELETE", ["tasks", "task_synthetic1", "copy"]):
            let newest = try XCTUnwrap(copies)
            removals.append(try XCTUnwrap(url.query))
            // As a server without the route does.
            guard !removalsFail else { return try reply([:], status: 404) }
            guard !taskDeleted else { return try reply(["error": "no such task"], status: 404) }
            guard newest.owner == "mac", url.query == "number=\(newest.number)" else {
                return try reply(["owner": newest.owner, "number": newest.number, "by": newest.by, "transcript": copiedBytes], status: 409)
            }
            copies = (newest.number + 1, "mac", "mac")
            copiedBytes = 0
            if losesRemovalAnswer { throw URLError(.networkConnectionLost) }
            return try reply(["number": newest.number + 1])
        case ("PUT", _) where parts.first == "agents":
            let secret = try XCTUnwrap(body?["secret"] as? String)
            let source = try XCTUnwrap(parts.last)
            XCTAssertEqual(source, CloudTask.digest(secret))
            journalOnly = body?["journalOnly"] as? [String] ?? []
            sources.append(source)
            revisions.append(try XCTUnwrap(body?["revision"] as? Int))
            snapshots.append(try XCTUnwrap(body?["agents"] as? [NSDictionary]))
            return try reply(["revision": body?["revision"] ?? 0])
        case ("POST", ["tasks"]):
            let id = "task_synthetic1"
            if started.isEmpty {
                started.append((id, body?["title"] as? String ?? "", body?["agent"] as? String ?? "", body?["owner"] as? String ?? "", body?["workspace"] as? NSDictionary))
            }
            if losesStartAnswers { throw URLError(.timedOut) }
            return try reply(["task": ["id": id]], status: 201)
        case ("POST", ["tasks", "import"]):
            return try reply(["task": ["id": "task_sentonline"]], status: 201)
        case (_, ["tasks", "task_synthetic1", "request"]) where taskDeleted, (_, ["tasks", "task_synthetic1", "session"]) where taskDeleted:
            return try reply(["error": "task not found"], status: 404)
        case ("GET", ["tasks"]) where copies != nil:
            guard !taskDeleted else { return try reply([Any]()) }
            let owner = try XCTUnwrap(copies).owner
            return try reply([["id": "task_synthetic1", "title": "Review invoices", "owner": owner, "wanted": owner, "status": "idle",
                               "copy": ["number": copies?.number as Any, "at": "2026-12-24T04:00:00.000Z", "complete": true]] as [String: Any]])
        case ("POST", ["tasks", "task_synthetic1", "request"]):
            copies = (try XCTUnwrap(copies).number, "machine", "mac")
            return try reply(["seq": entries.count])
        case ("GET", ["tasks", "task_synthetic1", "session"]):
            XCTAssertEqual(url.query, "side=mac&code=1")
            let session = try XCTUnwrap(returned)
            copiedBytes = (session["transcript"] as? String)?.utf8.count ?? 0
            return try reply(["session": session])
        case ("POST", ["tasks", "task_synthetic1", "journal"]):
            if taskDeleted { return try reply(["error": "task not found"], status: 404) }
            if copies?.owner == "cloud" { return try reply(["error": "task is not on this side"], status: 409) }
            let data = try XCTUnwrap(body?["data"] as? [String: Any])
            if losesWaitCloses, data["type"] as? String == "wait.closed" { throw URLError(.networkConnectionLost) }
            let key = try XCTUnwrap(body?["key"] as? String)
            if let seq = keys[key] { return try reply(json(entries[seq - 1])) }
            entries.append(Entry(seq: entries.count + 1, type: try XCTUnwrap(data["type"] as? String), fields: data["data"] as? [String: Any] ?? [:]))
            keys[key] = entries.count
            return try reply(json(entries[entries.count - 1]))
        case ("GET", ["tasks", "task_synthetic1", "journal"]):
            if taskDeleted { return try reply(["error": "task not found"], status: 404) }
            let after = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "after" }?.value.flatMap(Int.init) ?? 0
            try onRead?()
            return try reply(entries.filter { $0.seq > after }.map(json))
        default:
            return try reply(["error": "not found"], status: 404)
        }
    }
}
