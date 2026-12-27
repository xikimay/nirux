import AppKit
import NiruxCore
import XCTest
@testable import Nirux

/// Mission messages a waiter hook takes in place of typing
/// (NiruxShellView+MissionHooks, docs/design/mission-delivery.md): a task's
/// question for its Lead, whose `claude` is a stand-in, in a real window on
/// throwaway state (see UIFlowHarness). Hook events go through the real drain.
@MainActor
final class MissionHookDeliveryFlowTests: XCTestCase {
    @MainActor
    private struct Parent {
        let shell: NiruxShellView
        let column: ColumnState
        let standIn: AgentStandIn
        let session: String
        let mission: Mission
        let question: MissionEvent
        let transcript: URL

        var mailbox: MissionMailbox { MissionWaitHook.mailbox }

        /// When Nirux recorded the question as in the Lead's hands.
        var deliveredAt: TimeInterval? {
            MissionStore.shared.missions.first { $0.id == mission.id }?.events.first { $0.id == question.id }?.parentTypedAt
        }

        var typed: Bool { standIn.input.contains("Keep the old date= parameter?") }

        var claude: ForegroundProcess? { column.pty?.foregroundProcess(snapshot: ProcessSnapshot()) }

        /// A hook of the Lead's `claude`, through the app's drain.
        func hook(_ name: AgentHookEvent.Name) throws {
            let claude = try XCTUnwrap(claude)
            let event = AgentHookEvent(
                kind: .claude, name: name, agentUUID: column.agentUUID, sessionID: session, emitterProcess: claude.instance,
                source: name == .sessionStart ? "startup" : nil, timestamp: Date().timeIntervalSince1970
            )
            shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event))])
        }

        /// The Lead's waiter claims what waits, as its claude runs the session;
        /// `byGone`: a claude no longer running took it, at `time`.
        func claim(byGone: Bool = false, at time: TimeInterval = Date().timeIntervalSince1970) throws -> MissionMailbox.Letter {
            if !byGone { try mailbox.noteRunning(session, in: try XCTUnwrap(claude).instance.pid) }
            try mailbox.noteTranscript(transcript.path, of: session)
            return try XCTUnwrap(mailbox.claim(session, at: time).first)
        }

        /// The transcripts Nirux reads off the main thread are read.
        func checked() {
            waitUntil("the transcript read") { shell.missionWaits.checkingClaims.isEmpty }
        }

        /// The model reads `letter`: its turn's line in the transcript.
        func read(_ letter: MissionMailbox.Letter) throws {
            let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .gmt, formatOptions: [.withInternetDateTime, .withFractionalSeconds])
            let line: [String: Any] = ["type": "user", "timestamp": stamp, "content": MissionWaitHook.preamble + " " + letter.text]
            try (String(decoding: try JSONSerialization.data(withJSONObject: line, options: [.withoutEscapingSlashes]), as: UTF8.self) + "\n")
                .write(to: transcript, atomically: true, encoding: .utf8)
        }
    }

    /// A Lead whose `claude` sits at a free prompt, on a confirmed
    /// conversation, and a question from one of its tasks.
    private func makeParent(_ harness: UIFlowHarness, standIn: AgentStandIn) throws -> Parent {
        let shell = harness.shell
        AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
        addTeardownBlock { @MainActor in AgentHookCenter.shared.resolver = nil }
        let lead = try harness.makeLead()
        let agentUUID = UUID().uuidString
        lead.workspace.addColumn(command: standIn.command(), agentUUID: agentUUID, cwd: harness.repo)
        let column = try XCTUnwrap(lead.workspace.columns.first { $0.agentUUID == agentUUID })
        // A turn's end would post a system notification, which xctest can't.
        column.onAgentAttention = { _ in }
        harness.waitUntil("its claude") { column.pty?.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
        let workspaceID = UUID().uuidString
        let mission = try XCTUnwrap(MissionStore.shared.create(MissionCreationRequest(
            id: UUID().uuidString, parentWorkspaceID: lead.workspace.id, parentAgentUUID: agentUUID,
            childWorkspaceID: workspaceID, childAgentUUID: UUID().uuidString, childAgentKind: "claude",
            branch: "feat/export", reportsToLead: true
        ), enabled: true))
        shell.addWorkspace(
            title: "Export CSV", cwd: harness.repo, profileID: lead.space, workspaceID: workspaceID,
            initialAgentUUID: mission.childAgentUUID, missionID: mission.id, reportsToLead: true
        )
        let question = MissionEvent(
            id: UUID().uuidString, missionID: mission.id,
            childWorkspaceID: mission.childWorkspaceID, childAgentUUID: mission.childAgentUUID,
            kind: .question, message: "Keep the old date= parameter?", timestamp: Date().timeIntervalSince1970
        )
        guard case .accepted = MissionStore.shared.process(question, enabled: false) else { throw XCTSkip("the question wasn't recorded") }
        let parent = Parent(
            shell: shell, column: column, standIn: standIn, session: UUID().uuidString, mission: mission, question: question,
            transcript: URL(fileURLWithPath: harness.root + "/transcript-\(UUID().uuidString).jsonl")
        )
        try parent.hook(.sessionStart)
        try parent.hook(.userPromptSubmit)
        try parent.hook(.stop)
        XCTAssertEqual(shell.conversation(of: column, foreground: parent.claude), parent.session)
        return parent
    }

    /// A notice of Nirux's own (a merge queue that ended) goes to the Lead's
    /// waiter as a Mission message does, past a draft Nirux sees at its
    /// prompt: a `!` command's Enter fires no hook that empties the box, so
    /// typing waited all night of 2026-11-28. Kept until the model read it,
    /// never typed, and not listed as waiting meanwhile.
    func testALeadNoticeGoesToTheWaiterPastADraft() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            let shell = parent.shell
            let pty = try XCTUnwrap(parent.column.pty)
            pty.sendRaw("!git worktree list\r")
            XCTAssertEqual(pty.missionPromptRefusal(runningSince: Date().timeIntervalSince1970, snapshot: ProcessSnapshot()), .draft)
            let waiter = try parent.mailbox.arm(parent.session)
            // The task's question goes to the waiter first.
            shell.typeMissionMessages()
            let lead = NewTask.MissionParent(workspaceID: parent.mission.parentWorkspaceID, agentUUID: try XCTUnwrap(parent.column.agentUUID))
            shell.tellProposer(lead, "The merge queue of o/r finished: 1 merged.")
            let notice = try XCTUnwrap(shell.pendingLeadNotices.first)
            XCTAssertEqual(parent.mailbox.places()[notice.waitID], .waiting(conversation: parent.session))

            let stalled = notice.queuedAt + NiruxShellView.missionMessageStallAge
            shell.checkMissionWaits(snapshot: ProcessSnapshot(), now: stalled)
            XCTAssertNil(shell.missionWaits.shown[parent.column.id], "the hook has it: nothing waits")
            XCTAssertEqual(parent.mailbox.places()[notice.waitID], .waiting(conversation: parent.session), "not withdrawn")

            try parent.mailbox.noteRunning(parent.session, in: try XCTUnwrap(parent.claude).instance.pid)
            try parent.mailbox.noteTranscript(parent.transcript.path, of: parent.session)
            let letter = try XCTUnwrap(parent.mailbox.claim(parent.session, at: Date().timeIntervalSince1970).first { $0.id == notice.waitID })
            XCTAssertEqual(letter.text, "[Nirux Mission] The merge queue of o/r finished: 1 merged.")
            shell.typeLeadNotices()
            XCTAssertEqual(shell.pendingLeadNotices, [notice], "kept until the model read it")
            try parent.read(letter)
            try parent.hook(.stop)
            waitUntil("read") { shell.pendingLeadNotices.isEmpty }
            XCTAssertNil(parent.mailbox.places()[notice.waitID])
            XCTAssertFalse(standIn.input.contains("The merge queue"), "never typed")
            withExtendedLifetime(waiter) {}
        }
    }

    /// That a task's agent didn't start goes to the Lead's waiter as a
    /// task's message does: never typed, in its hands once read.
    func testALaunchThatDidNotStartGoesToTheWaiter() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            let store = MissionStore.shared
            let started = try XCTUnwrap(store.create(MissionCreationRequest(
                id: UUID().uuidString, parentWorkspaceID: parent.mission.parentWorkspaceID, parentAgentUUID: parent.mission.parentAgentUUID,
                childWorkspaceID: UUID().uuidString, childAgentUUID: UUID().uuidString, childAgentKind: "claude",
                branch: "fix/parser", reportsToLead: true, startedByParent: true
            ), enabled: true))
            let notice = try XCTUnwrap(store.noteDidNotStart(
                launchID: UUID(), childWorkspaceID: started.childWorkspaceID, childAgentUUID: started.childAgentUUID,
                message: "claude didn't start: its terminal ended", at: Date().timeIntervalSince1970
            )).event
            @MainActor func typedAt() -> TimeInterval? {
                store.missions.first { $0.id == started.id }?.notices?.first { $0.id == notice.id }?.parentTypedAt
            }
            let waiter = try parent.mailbox.arm(parent.session)
            parent.shell.typeMissionMessages()
            XCTAssertEqual(parent.mailbox.places()[notice.id], .waiting(conversation: parent.session))
            try parent.mailbox.noteRunning(parent.session, in: try XCTUnwrap(parent.claude).instance.pid)
            try parent.mailbox.noteTranscript(parent.transcript.path, of: parent.session)
            let letter = try XCTUnwrap(parent.mailbox.claim(parent.session, at: Date().timeIntervalSince1970).first { $0.id == notice.id })
            XCTAssertEqual(
                letter.text,
                "[Nirux Mission] In \"fix/parser\", claude didn't start: its terminal ended. Its terminal says why; Start again is on its row."
            )
            try parent.read(letter)
            try parent.hook(.stop)
            waitUntil("recorded") { typedAt() != nil }
            parent.shell.typeMissionMessages()
            waitUntil("the delivery pass finished typing") { parent.shell.missionWaits.typing.isEmpty }
            let marker = "end-of-delivery"
            try XCTUnwrap(parent.column.pty).sendRaw(marker)
            waitUntil("the Lead read the trailing marker") { standIn.input.contains(marker) }
            XCTAssertFalse(standIn.input.contains("didn't start"), "never typed")
            withExtendedLifetime(waiter) {}
        }
    }

    /// Posted while a waiter waits on the Lead's conversation, never typed;
    /// in its hands once a turn's end finds it read in the transcript.
    func testAQuestionTheWaiterTookCountsOnceTheModelReadIt() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            var waiter = try parent.mailbox.arm(parent.session)
            parent.shell.typeMissionMessages()
            XCTAssertEqual(parent.mailbox.places()[parent.question.id], .waiting(conversation: parent.session))
            XCTAssertFalse(parent.typed, "nothing typed into a free prompt")

            let letter = try parent.claim()
            XCTAssertTrue(letter.text.hasPrefix("[Nirux Mission] Question from"), letter.text)
            waiter = nil
            parent.shell.typeMissionMessages()
            try parent.hook(.stop)
            parent.checked()
            XCTAssertFalse(parent.typed, "the hook has it")
            XCTAssertNil(parent.deliveredAt, "a turn that didn't read it proves nothing")

            try parent.read(letter)
            try parent.hook(.stop)
            waitUntil("recorded") { parent.deliveredAt != nil }
            XCTAssertTrue(parent.mailbox.claims().isEmpty)
            parent.shell.typeMissionMessages()
            XCTAssertFalse(parent.typed, "delivered once")
            XCTAssertNil(waiter)
        }
    }

    /// missions.json can't be written when a turn's end finds the claim
    /// read: the claim holds the message, so no pass posts or types it
    /// again, the user hears of it once, and Nirux records it on its own
    /// once the ledger can be written.
    func testAClaimWhoseRecordFailedHoldsItsMessageUntilRecorded() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            parent.shell.missionWaits.recordWaits = 0.1...0.4
            let waiter = try parent.mailbox.arm(parent.session)
            parent.shell.typeMissionMessages()
            try parent.read(try parent.claim())
            let ledger = MissionStore.shared.fileURL
            let saved = try Data(contentsOf: ledger)
            // A folder in its place: the ledger can't be written.
            try FileManager.default.removeItem(at: ledger)
            try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: false)
            let unblock = { if rmdir(ledger.path) == 0 { try? saved.write(to: ledger) } }
            defer { unblock() }
            let toasts = parent.shell.toastGeneration
            try parent.hook(.stop)
            parent.checked()
            XCTAssertNil(parent.deliveredAt)
            XCTAssertEqual(parent.shell.toastGeneration, toasts + 1)
            try parent.hook(.stop)
            XCTAssertTrue(parent.shell.missionWaits.checkingClaims.isEmpty, "a turn's end doesn't read the transcript again")
            parent.shell.typeMissionMessages()
            guard case .claimed? = parent.mailbox.places()[parent.question.id] else {
                return XCTFail("the claim went: \(String(describing: parent.mailbox.places()[parent.question.id]))")
            }
            waitUntil("a second try") { (parent.shell.missionWaits.unrecordedClaims[parent.question.id] ?? 0) > 0.1 }
            XCTAssertEqual(parent.shell.toastGeneration, toasts + 1, "told once")

            unblock()
            waitUntil("recorded") { parent.deliveredAt != nil }
            XCTAssertTrue(parent.mailbox.claims().isEmpty)
            withExtendedLifetime(waiter) {}
        }
    }

    /// Esc ends the turn that read it with no Stop: the session's end
    /// records it rather than sending it again.
    func testASessionEndRecordsAClaimTheModelRead() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            let waiter = try parent.mailbox.arm(parent.session)
            parent.shell.typeMissionMessages()
            let letter = try parent.claim()
            try parent.read(letter)
            try parent.hook(.sessionEnd)
            waitUntil("recorded") { parent.deliveredAt != nil }
            XCTAssertTrue(parent.mailbox.claims().isEmpty)
            withExtendedLifetime(waiter) {}
        }
    }

    /// A session that ends before the model read its claim frees it.
    func testASessionEndFreesAClaimTheModelDidntRead() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            let waiter = try parent.mailbox.arm(parent.session)
            parent.shell.typeMissionMessages()
            _ = try parent.claim()
            try parent.hook(.sessionEnd)
            parent.checked()
            XCTAssertTrue(parent.mailbox.claims().isEmpty)
            XCTAssertNil(parent.mailbox.places()[parent.question.id].flatMap { if case .claimed = $0 { $0 } else { nil } })
            withExtendedLifetime(waiter) {}
        }
    }

    /// A pass finds the claude that claimed gone: what the model read counts,
    /// and isn't sent again.
    func testAPassRecordsAReadClaimWhoseClaudeIsGone() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            let waiter = try parent.mailbox.arm(parent.session)
            parent.shell.typeMissionMessages()
            try parent.read(try parent.claim(byGone: true))
            parent.shell.typeMissionMessages()
            waitUntil("recorded") { parent.deliveredAt != nil }
            XCTAssertTrue(parent.mailbox.claims().isEmpty)
            XCTAssertNil(parent.mailbox.places()[parent.question.id])
            XCTAssertFalse(parent.typed)
            withExtendedLifetime(waiter) {}
        }
    }

    /// Ctrl-Z: the task's claude whose waiter took a tell is stopped, the
    /// shell in front; the tell isn't typed too once it is back.
    func testAStoppedClaudeKeepsTheTellItsWaiterTook() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            defer { AgentHookCenter.shared.resolver = nil }
            let lead = try harness.makeLead()
            let mission = try XCTUnwrap(MissionStore.shared.create(MissionCreationRequest(
                id: UUID().uuidString, parentWorkspaceID: lead.workspace.id, parentAgentUUID: UUID().uuidString,
                childWorkspaceID: UUID().uuidString, childAgentUUID: UUID().uuidString, childAgentKind: "claude",
                branch: "feat/export", reportsToLead: true
            ), enabled: true))
            shell.addWorkspace(
                title: "Export CSV", cwd: harness.repo, profileID: lead.space, workspaceID: mission.childWorkspaceID,
                missionID: mission.id, reportsToLead: true
            )
            let task = try XCTUnwrap(shell.workspaces.first { $0.id == mission.childWorkspaceID })
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            task.addColumn(command: standIn.command(), agentUUID: mission.childAgentUUID, cwd: harness.repo)
            let column = try XCTUnwrap(task.columns.first { $0.agentUUID == mission.childAgentUUID })
            column.onAgentAttention = { _ in }
            harness.waitUntil("its claude") { column.pty?.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
            let session = UUID().uuidString
            for name in [AgentHookEvent.Name.sessionStart, .userPromptSubmit, .stop] {
                let claude = try XCTUnwrap(column.pty?.foregroundProcess(snapshot: ProcessSnapshot()))
                shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(AgentHookEvent(
                    kind: .claude, name: name, agentUUID: mission.childAgentUUID, sessionID: session, emitterProcess: claude.instance,
                    source: name == .sessionStart ? "startup" : nil, timestamp: Date().timeIntervalSince1970
                )))])
            }
            let tell = MissionEvent(
                id: UUID().uuidString, missionID: mission.id, childWorkspaceID: mission.childWorkspaceID, childAgentUUID: mission.childAgentUUID,
                parentWorkspaceID: mission.parentWorkspaceID, parentAgentUUID: mission.parentAgentUUID,
                kind: .instruction, message: "Now the docs.", timestamp: Date().timeIntervalSince1970
            )
            guard case .accepted = MissionStore.shared.process(tell, enabled: true) else { return XCTFail("the tell wasn't recorded") }
            let mailbox = MissionWaitHook.mailbox
            let waiter = try mailbox.arm(session)
            shell.typeMissionMessages()
            XCTAssertEqual(mailbox.places()[tell.id], .waiting(conversation: session))
            // Stands for that claude: a process started before the claim, then stopped.
            let suspended = Process()
            suspended.executableURL = URL(fileURLWithPath: "/bin/sleep")
            suspended.arguments = ["60"]
            try suspended.run()
            defer {
                kill(suspended.processIdentifier, SIGCONT)
                suspended.terminate()
            }
            try mailbox.noteRunning(session, in: suspended.processIdentifier)
            XCTAssertEqual(mailbox.claim(session, at: Date().timeIntervalSince1970).count, 1)
            kill(suspended.processIdentifier, SIGSTOP)
            kill(try XCTUnwrap(column.pty?.foregroundProcess(snapshot: ProcessSnapshot())).instance.pid, SIGTERM)
            harness.waitUntil("the shell in front") { column.pty?.foregroundProcess(snapshot: harness.shownReading())?.agent != .claude }
            shell.typeMissionMessages()
            guard case .claimed? = mailbox.places()[tell.id] else {
                return XCTFail("the claim went: \(String(describing: mailbox.places()[tell.id]))")
            }
            withExtendedLifetime(waiter) {}
        }
    }

    /// A task of the Lead's whose `claude` (a stand-in) sits at a free
    /// prompt with a waiter armed, and the Lead's tell posted to it.
    @MainActor
    private struct TellTask {
        let shell: NiruxShellView
        let mission: Mission
        let tell: MissionEvent
        let session: String
        let claude: ProcessInstance
        let transcript: URL
        let standIn: AgentStandIn

        var mailbox: MissionMailbox { MissionWaitHook.mailbox }
        var current: Mission? { MissionStore.shared.missions.first { $0.id == mission.id } }
        var takenAt: TimeInterval? { current?.events.first { $0.id == tell.id }?.childConsumedAt }

        func hook(_ name: AgentHookEvent.Name) throws {
            shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(AgentHookEvent(
                kind: .claude, name: name, agentUUID: mission.childAgentUUID, sessionID: session, emitterProcess: claude,
                source: name == .sessionStart ? "startup" : nil, timestamp: Date().timeIntervalSince1970
            )))])
        }

        /// The waiter takes the tell at `claimedAt`; the model reads it at `readAt`.
        func claimAndRead(claimedAt: TimeInterval, readAt: TimeInterval) throws {
            try mailbox.noteRunning(session, in: claude.pid)
            try mailbox.noteTranscript(transcript.path, of: session)
            let letter = try XCTUnwrap(mailbox.claim(session, at: claimedAt).first)
            let stamp = ISO8601DateFormatter.string(
                from: Date(timeIntervalSince1970: readAt), timeZone: .gmt, formatOptions: [.withInternetDateTime, .withFractionalSeconds]
            )
            let line: [String: Any] = ["type": "user", "timestamp": stamp, "content": MissionWaitHook.preamble + " " + letter.text]
            try (String(decoding: try JSONSerialization.data(withJSONObject: line, options: [.withoutEscapingSlashes]), as: UTF8.self) + "\n")
                .write(to: transcript, atomically: true, encoding: .utf8)
        }

        /// The child's result, as its `--mission completed` sends it.
        func complete(_ message: String, at time: TimeInterval) -> Bool {
            MissionStore.shared.accept(MissionEvent(
                id: UUID().uuidString, missionID: mission.id, childWorkspaceID: mission.childWorkspaceID,
                childAgentUUID: mission.childAgentUUID, kind: .completed, message: message, timestamp: time
            ), enabled: true) != nil
        }

        /// The turn ends: Nirux records the tell the model read.
        func stop() throws {
            try hook(.stop)
            waitUntil("the tell recorded") { takenAt != nil }
        }
    }

    private func makeTellTask(_ harness: UIFlowHarness, completedFirst: Bool = false) throws -> TellTask {
        let shell = harness.shell
        AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
        addTeardownBlock { @MainActor in AgentHookCenter.shared.resolver = nil }
        let lead = try harness.makeLead()
        let mission = try XCTUnwrap(MissionStore.shared.create(MissionCreationRequest(
            id: UUID().uuidString, parentWorkspaceID: lead.workspace.id, parentAgentUUID: lead.agentUUID,
            childWorkspaceID: UUID().uuidString, childAgentUUID: UUID().uuidString, childAgentKind: "claude",
            branch: "feat/export", reportsToLead: true
        ), enabled: true))
        shell.addWorkspace(
            title: "Export CSV", cwd: harness.repo, profileID: lead.space, workspaceID: mission.childWorkspaceID,
            missionID: mission.id, reportsToLead: true
        )
        let task = try XCTUnwrap(shell.workspaces.first { $0.id == mission.childWorkspaceID })
        let standIn = AgentStandIn()
        addTeardownBlock { standIn.remove() }
        task.addColumn(command: standIn.command(), agentUUID: mission.childAgentUUID, cwd: harness.repo)
        let column = try XCTUnwrap(task.columns.first { $0.agentUUID == mission.childAgentUUID })
        column.onAgentAttention = { _ in }
        harness.waitUntil("its claude") { column.pty?.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
        let now = Date().timeIntervalSince1970
        let tell = MissionEvent(
            id: UUID().uuidString, missionID: mission.id, childWorkspaceID: mission.childWorkspaceID, childAgentUUID: mission.childAgentUUID,
            parentWorkspaceID: mission.parentWorkspaceID, parentAgentUUID: mission.parentAgentUUID,
            kind: .instruction, message: "Wrap up and report.", timestamp: now - 40
        )
        let fixture = TellTask(
            shell: shell, mission: mission, tell: tell, session: UUID().uuidString,
            claude: try XCTUnwrap(column.pty?.foregroundProcess(snapshot: ProcessSnapshot())).instance,
            transcript: URL(fileURLWithPath: harness.root + "/transcript-\(UUID().uuidString).jsonl"), standIn: standIn
        )
        for name in [AgentHookEvent.Name.sessionStart, .userPromptSubmit, .stop] { try fixture.hook(name) }
        if completedFirst { XCTAssertTrue(fixture.complete("The export.", at: now - 50)) }
        guard case .accepted = MissionStore.shared.process(tell, enabled: true) else { throw XCTSkip("the tell wasn't recorded") }
        return fixture
    }

    /// The Lead takes back a tell its task's waiter hasn't claimed: the letter
    /// goes. Unrecorded, it is typed after all; claimed, it stays the hook's.
    func testTheLeadWithdrawsATellFromTheWaiter() throws {
        try UIFlowHarness.run { harness in
            let task = try makeTellTask(harness)
            let waiter = try task.mailbox.arm(task.session)
            let workspace = try XCTUnwrap(task.shell.workspaces.first { $0.id == task.mission.parentWorkspaceID })
            let lead = UIFlowHarness.Lead(space: workspace.profileID, workspace: workspace, agentUUID: task.mission.parentAgentUUID)
            @MainActor func withdraw(_ id: String) throws -> (text: String, isError: Bool) {
                try harness.callLeadTool(LeadTools.withdrawTell, ["message": id], lead: lead)
            }
            @MainActor func waiting() -> [String] {
                task.shell.workspaces.first { $0.id == task.mission.childWorkspaceID }
                    .map { task.shell.waitingTells(to: $0, from: workspace.id).map(\.id) } ?? []
            }
            @MainActor func post(_ message: String) throws -> String {
                let tell = MissionEvent(
                    id: UUID().uuidString, missionID: task.mission.id, childWorkspaceID: task.mission.childWorkspaceID,
                    childAgentUUID: task.mission.childAgentUUID, parentWorkspaceID: task.mission.parentWorkspaceID,
                    parentAgentUUID: task.mission.parentAgentUUID, kind: .instruction, message: message, timestamp: Date().timeIntervalSince1970
                )
                XCTAssertNotNil(MissionStore.shared.accept(tell, enabled: true))
                task.shell.typeMissionMessages()
                XCTAssertEqual(task.mailbox.places()[tell.id], .waiting(conversation: task.session))
                return tell.id
            }
            task.shell.typeMissionMessages()
            XCTAssertEqual(task.mailbox.places()[task.tell.id], .waiting(conversation: task.session))
            XCTAssertFalse(try withdraw(task.tell.id).isError)
            XCTAssertNil(task.mailbox.places()[task.tell.id])
            XCTAssertTrue(task.mailbox.claim(task.session, at: Date().timeIntervalSince1970).isEmpty, "nothing left for the waiter")

            let claimed = try post("And the tests.")
            XCTAssertEqual(waiting(), [claimed], "no hook claimed it yet")
            XCTAssertEqual(task.mailbox.claim(task.session, at: Date().timeIntervalSince1970).map(\.id), [claimed])
            XCTAssertEqual(waiting(), [])
            let late = try withdraw(claimed)
            XCTAssertEqual(late.text, "Nothing changed: “Export CSV”’s Claude Code has it already, brought in by Nirux's hook.")
            XCTAssertEqual(MissionStore.shared.untypedInstructions().map(\.event.id), [claimed], "still the hook's to deliver")

            let unrecorded = try post("Then the docs.")
            let ledger = MissionStore.shared.fileURL
            let saved = try Data(contentsOf: ledger)
            try FileManager.default.removeItem(at: ledger)
            try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: false)
            let failed = try withdraw(unrecorded)
            XCTAssertEqual(rmdir(ledger.path), 0)
            try saved.write(to: ledger)
            XCTAssertTrue(failed.isError && failed.text.hasPrefix("Nothing changed: Nirux couldn't record it"), failed.text)
            XCTAssertNil(task.shell.missionWaits.handedToHooks[unrecorded], "the stuck watch has it typed")
            task.shell.checkMissionWaits(snapshot: ProcessSnapshot(), now: Date().timeIntervalSince1970 + NiruxShellView.missionWaitLogAge)
            harness.waitUntil("typed after all") { task.standIn.input.contains("Then the docs.") }
            XCTAssertFalse(task.standIn.input.contains(task.tell.message), task.standIn.input)
            withExtendedLifetime(waiter) {}
        }
    }

    /// The Lead's second reply takes the first one's letter from the task's
    /// waiter; claimed, the first stays.
    func testASecondReplyTakesTheFirstFromTheWaiter() throws {
        try UIFlowHarness.run { harness in
            let task = try makeTellTask(harness)
            let workspace = try XCTUnwrap(task.shell.workspaces.first { $0.id == task.mission.parentWorkspaceID })
            let lead = UIFlowHarness.Lead(space: workspace.profileID, workspace: workspace, agentUUID: task.mission.parentAgentUUID)
            let waiter = try task.mailbox.arm(task.session)
            let question = MissionEvent(
                id: UUID().uuidString, missionID: task.mission.id, childWorkspaceID: task.mission.childWorkspaceID,
                childAgentUUID: task.mission.childAgentUUID, kind: .question, message: "UTC or local?", timestamp: Date().timeIntervalSince1970
            )
            XCTAssertNotNil(MissionStore.shared.accept(question, enabled: true))
            @MainActor func reply(_ message: String) throws -> (text: String, isError: Bool) {
                try harness.callLeadTool(LeadTools.reply, ["question": question.id, "message": message], lead: lead)
            }
            XCTAssertFalse(try reply("UTC").isError)
            let first = try XCTUnwrap(MissionStore.shared.response(to: question.id))
            XCTAssertEqual(task.mailbox.places()[first.id], .waiting(conversation: task.session))
            let replaced = try reply("Local")
            XCTAssertTrue(replaced.text.hasPrefix("Replaced your first answer, never typed. "), replaced.text)
            XCTAssertNil(task.mailbox.places()[first.id])
            let second = try XCTUnwrap(MissionStore.shared.response(to: question.id))
            let claimed = task.mailbox.claim(task.session, at: Date().timeIntervalSince1970).map(\.id)
            XCTAssertTrue(claimed.contains(second.id) && !claimed.contains(first.id), "\(claimed)")

            let late = try reply("UTC")
            XCTAssertEqual(late.text, "Nothing changed: “Export CSV”’s Claude Code has it already, brought in by Nirux's hook.")
            XCTAssertEqual(MissionStore.shared.response(to: question.id)?.message, "Local")
            withExtendedLifetime(waiter) {}
        }
    }

    /// A question reaches the Lead, typed or through its hook, naming at its
    /// end the tells its task hadn't got when it asked.
    func testAQuestionNamesTheTellsItCrossed() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            let tell = MissionEvent(
                id: UUID().uuidString, missionID: parent.mission.id, childWorkspaceID: parent.mission.childWorkspaceID,
                childAgentUUID: parent.mission.childAgentUUID, parentWorkspaceID: parent.mission.parentWorkspaceID,
                parentAgentUUID: parent.mission.parentAgentUUID, kind: .instruction, message: "Drop the date= parameter.",
                timestamp: Date().timeIntervalSince1970
            )
            XCTAssertNotNil(MissionStore.shared.accept(tell, enabled: true))
            let line = WaitingTell.crossingLine(
                [WaitingTell(id: tell.id, message: tell.message, sentAt: tell.timestamp)], now: Date().timeIntervalSince1970
            )
            parent.shell.typeMissionMessages()
            harness.waitUntil("the question typed") { parent.typed && standIn.input.hasSuffix(line + "\u{1B}[201~\n") }

            try parent.hook(.userPromptSubmit)
            try parent.hook(.stop)
            let waiter = try parent.mailbox.arm(parent.session)
            XCTAssertNotNil(MissionStore.shared.accept(MissionEvent(
                id: UUID().uuidString, missionID: parent.mission.id, childWorkspaceID: parent.mission.childWorkspaceID,
                childAgentUUID: parent.mission.childAgentUUID, kind: .completed, message: "Kept it.", timestamp: Date().timeIntervalSince1970
            ), enabled: true))
            parent.shell.typeMissionMessages()
            XCTAssertEqual(parent.mailbox.waiting(for: parent.session).map { $0.text.hasSuffix("completed: Kept it." + line) }, [true])
            withExtendedLifetime(waiter) {}
        }
    }

    /// The turn that read a tell its waiter took sends the task's result:
    /// recorded at that turn's end, from when the model read it, the tell
    /// leaves the Mission completed.
    func testATellAnsweredByTheResultOfItsTurnLeavesTheMissionCompleted() throws {
        try UIFlowHarness.run { harness in
            let task = try makeTellTask(harness)
            let waiter = try task.mailbox.arm(task.session)
            task.shell.typeMissionMessages()
            XCTAssertEqual(task.mailbox.places()[task.tell.id], .waiting(conversation: task.session))
            let now = Date().timeIntervalSince1970
            try task.claimAndRead(claimedAt: now - 30, readAt: now - 20)
            XCTAssertTrue(task.complete("Wrapped up.", at: now - 10))
            try task.stop()
            XCTAssertEqual(task.current?.status, .completed, "its result answered it")
            XCTAssertEqual(try XCTUnwrap(task.takenAt), now - 20, accuracy: 0.01)
            withExtendedLifetime(waiter) {}
        }
    }

    /// A result its turn sent before the model read the tell (the waiter
    /// claims in the background) doesn't answer it: the Mission reopens.
    func testAResultSentBeforeTheModelReadTheTellLeavesItsMissionOpen() throws {
        try UIFlowHarness.run { harness in
            let task = try makeTellTask(harness)
            let waiter = try task.mailbox.arm(task.session)
            task.shell.typeMissionMessages()
            let now = Date().timeIntervalSince1970
            try task.claimAndRead(claimedAt: now - 30, readAt: now - 10)
            XCTAssertTrue(task.complete("The earlier work.", at: now - 20))
            try task.stop()
            XCTAssertEqual(task.current?.status, .active, "the tell is new work")
            withExtendedLifetime(waiter) {}
        }
    }

    /// A tell to a Mission already completed: the turn that reads it may
    /// report (through the CLI too) before Nirux records it at that turn's
    /// end, and its result stands.
    func testTheTurnReadingATellReportsOnItsCompletedMission() throws {
        try UIFlowHarness.run { harness in
            let task = try makeTellTask(harness, completedFirst: true)
            XCTAssertEqual(task.current?.status, .completed)
            let env = [
                "NIRUX_MISSION_HANDOFFS": "1",
                "NIRUX_MISSION_ID": task.mission.id,
                "NIRUX_WORKSPACE_ID": task.mission.childWorkspaceID,
                "NIRUX_AGENT_UUID": task.mission.childAgentUUID,
            ]
            let eventsURL = URL(fileURLWithPath: harness.root + "/cli-events.jsonl")
            XCTAssertEqual(MissionEventCLI.run(
                kind: .completed, arguments: ["--message", "Too early."], environment: env,
                eventsURL: eventsURL, missionsURL: MissionStore.shared.fileURL
            ), 4, "refused while unclaimed")
            let waiter = try task.mailbox.arm(task.session)
            task.shell.typeMissionMessages()
            let now = Date().timeIntervalSince1970
            try task.claimAndRead(claimedAt: now - 30, readAt: now - 20)
            XCTAssertEqual(MissionEventCLI.run(
                kind: .completed, arguments: ["--message", "Wrapped up."], environment: env,
                eventsURL: eventsURL, missionsURL: MissionStore.shared.fileURL
            ), 0, "CLI accepts completed while claimed")
            XCTAssertTrue(task.complete("Wrapped up.", at: now - 10), "its report is taken")
            try task.stop()
            XCTAssertEqual(task.current?.status, .completed)
            XCTAssertEqual(task.current?.events.filter { $0.kind == .completed }.map(\.message), ["The export.", "Wrapped up."])
            withExtendedLifetime(waiter) {}
        }
    }

    /// A tell to a Mission already completed: a question asked during the
    /// turn that reads it reopens the Mission and stays unanswered at Stop.
    func testTheTurnReadingATellCanAskOnItsCompletedMission() throws {
        try UIFlowHarness.run { harness in
            let task = try makeTellTask(harness, completedFirst: true)
            XCTAssertEqual(task.current?.status, .completed)
            let waiter = try task.mailbox.arm(task.session)
            task.shell.typeMissionMessages()
            let now = Date().timeIntervalSince1970
            try task.claimAndRead(claimedAt: now - 30, readAt: now - 20)
            let question = try XCTUnwrap(MissionStore.shared.accept(MissionEvent(
                id: UUID().uuidString, missionID: task.mission.id, childWorkspaceID: task.mission.childWorkspaceID,
                childAgentUUID: task.mission.childAgentUUID, kind: .question, message: "Keep the old flag?", timestamp: now - 15
            ), enabled: true))
            XCTAssertEqual(task.current?.status, .active, "a question reopens it")
            try task.stop()
            XCTAssertEqual(task.current?.status, .active)
            XCTAssertNil(task.current?.events.first { $0.id == question.event.id }?.retiredAt, "not retired by the tell it asked about")
            withExtendedLifetime(waiter) {}
        }
    }

    /// A waiter that leaves before it claims hands the question back to
    /// typing, and the letter Nirux took back goes once typed.
    func testWhatNoWaiterTookIsTypedAndLeavesNothingOwed() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            var waiter = try parent.mailbox.arm(parent.session)
            parent.shell.typeMissionMessages()
            XCTAssertEqual(parent.mailbox.places()[parent.question.id], .waiting(conversation: parent.session))
            waiter = nil
            XCTAssertNil(waiter)
            parent.shell.typeMissionMessages()
            harness.waitUntil("the question typed into its prompt") { parent.typed }
            XCTAssertNotNil(parent.deliveredAt)
            XCTAssertNil(parent.mailbox.places()[parent.question.id])
        }
    }

    /// Notices queued in one instant (a relaunch's) are letters of their own.
    func testLeadNoticesQueuedTogetherAreLettersOfTheirOwn() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            let shell = parent.shell
            let waiter = try parent.mailbox.arm(parent.session)
            let agentUUID = try XCTUnwrap(parent.column.agentUUID)
            let at = Date().timeIntervalSince1970
            shell.pendingLeadNotices += ["first", "second"].map {
                LeadNotice(workspaceID: parent.mission.parentWorkspaceID, agentUUID: agentUUID, text: "[Nirux Mission] \($0)", queuedAt: at)
            }
            shell.typeLeadNotices()
            let texts = Set(parent.mailbox.waiting(for: parent.session).map(\.text))
            XCTAssertTrue(texts.isSuperset(of: ["[Nirux Mission] first", "[Nirux Mission] second"]), "\(texts)")
            withExtendedLifetime(waiter) {}
        }
    }

    /// A notice whose claim its session dropped unread goes again; one Nirux
    /// no longer holds (past its hour) leaves the mailbox.
    func testALeadNoticeGoesAgainUnreadAndLeavesOnceDropped() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            let shell = parent.shell
            let waiter = try parent.mailbox.arm(parent.session)
            shell.typeMissionMessages()
            let lead = NewTask.MissionParent(workspaceID: parent.mission.parentWorkspaceID, agentUUID: try XCTUnwrap(parent.column.agentUUID))
            shell.tellProposer(lead, "The merge queue of o/r finished: 2 merged.")
            let notice = try XCTUnwrap(shell.pendingLeadNotices.first)
            _ = try parent.claim(byGone: true)
            shell.typeLeadNotices()
            waitUntil("posted again") { parent.mailbox.places()[notice.waitID] == .waiting(conversation: parent.session) }
            XCTAssertEqual(shell.pendingLeadNotices, [notice])

            shell.pendingLeadNotices = []
            shell.checkMissionWaits(snapshot: ProcessSnapshot(), now: Date().timeIntervalSince1970)
            XCTAssertNil(parent.mailbox.places()[notice.waitID])
            XCTAssertFalse(standIn.input.contains("The merge queue"))
            withExtendedLifetime(waiter) {}
        }
    }

    /// A notice a claude's waiter claimed waits for that claim to settle
    /// whatever runs in the column meanwhile: a Codex started there doesn't
    /// get it too.
    func testAClaimedLeadNoticeIsntQueuedToACodexMeanwhile() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            let agentUUID = UUID().uuidString
            let prompt = "Check the space."
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            lead.workspace.addColumn(command: standIn.command(named: "codex", launchPrompt: prompt), agentUUID: agentUUID, cwd: harness.repo)
            let column = try XCTUnwrap(lead.workspace.columns.first { $0.agentUUID == agentUUID })
            column.onAgentAttention = { _ in }
            let pty = try XCTUnwrap(column.pty)
            harness.waitUntil("its codex") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "codex" }
            let codex = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot()))
            _ = column.captureCodexSession(
                sessionID: "thread", soleInputDigest: CodexLaunch.promptDigest(prompt), emitterProcess: codex.instance, snapshot: ProcessSnapshot()
            )
            pty.onProgramStatus?(AgentProgramStatus(state: .done, kind: nil, message: nil, agent: .codex))
            var queued: [CodexQueue.Request] = []
            shell.sideEffects.queueCodexMessage = { request, done in queued.append(request); done(.queued) }
            let notice = { (text: String) in
                LeadNotice(workspaceID: lead.workspace.id, agentUUID: agentUUID, text: "[Nirux Mission] \(text)", queuedAt: Date().timeIntervalSince1970)
            }

            shell.pendingLeadNotices = [notice("First.")]
            shell.typeLeadNotices()
            XCTAssertEqual(queued.count, 1, "a Codex takes a notice no hook holds")

            // A claude of the column took it in an earlier conversation.
            let claimed = notice("Second.")
            let conversation = UUID().uuidString
            let mailbox = MissionWaitHook.mailbox
            try mailbox.post(.init(id: claimed.waitID, text: claimed.text, postedAt: claimed.queuedAt), to: conversation)
            try mailbox.noteRunning(conversation, in: codex.instance.pid)
            XCTAssertEqual(mailbox.claim(conversation, at: Date().timeIntervalSince1970).count, 1)
            shell.pendingLeadNotices = [claimed]
            shell.typeLeadNotices()
            XCTAssertEqual(queued.count, 1, "its claim isn't settled")
            XCTAssertEqual(shell.pendingLeadNotices, [claimed])
        }
    }

    /// A notice Nirux drops, here for a conversation that is no longer its
    /// claude's, takes its letter back: no waiter claims what Nirux held back.
    func testADroppedLeadNoticeTakesItsLetterBack() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            let shell = parent.shell
            let waiter = try parent.mailbox.arm(parent.session)
            var notice = LeadNotice(
                workspaceID: parent.mission.parentWorkspaceID, agentUUID: try XCTUnwrap(parent.column.agentUUID),
                text: "[Nirux Mission] Go on.", queuedAt: Date().timeIntervalSince1970
            )
            notice.forSessionID = parent.session
            shell.pendingLeadNotices = [notice]
            shell.typeLeadNotices()
            XCTAssertEqual(parent.mailbox.places()[notice.waitID], .waiting(conversation: parent.session))

            // Another conversation in that claude.
            let claude = try XCTUnwrap(parent.claude)
            let other = AgentHookEvent(
                kind: .claude, name: .sessionStart, agentUUID: parent.column.agentUUID, sessionID: UUID().uuidString,
                emitterProcess: claude.instance, source: "clear", timestamp: Date().timeIntervalSince1970
            )
            shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(other))])
            shell.typeLeadNotices()
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty)
            XCTAssertNil(parent.mailbox.places()[notice.waitID])
            withExtendedLifetime(waiter) {}
        }
    }

    /// A letter of that id already taken back to typing: a post the mailbox
    /// refuses leaves it to typing, not to a hook.
    func testAPostRefusedForALetterTakenBackLeavesItToTyping() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            let waiter = try parent.mailbox.arm(parent.session)
            let id = "notice-" + UUID().uuidString
            try parent.mailbox.post(.init(id: id, text: "x", postedAt: Date().timeIntervalSince1970), to: parent.session)
            XCTAssertEqual(try parent.mailbox.retract(id, from: parent.session), .retracted)
            let handed = parent.shell.leaveToHook(
                id, sentTo: nil, in: parent.column, foreground: parent.claude, places: [:], now: Date().timeIntervalSince1970,
                enabled: true, text: { "x" }
            )
            XCTAssertFalse(handed, "owed to typing")
            XCTAssertNil(parent.shell.missionWaits.handedToHooks[id])
            withExtendedLifetime(waiter) {}
        }
    }

    /// A notice the model read needs no ledger, though it left Nirux's list
    /// meanwhile: an unreadable missions.json holds nothing and says nothing.
    func testAReadLeadNoticeNeedsNoLedger() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            let shell = parent.shell
            let waiter = try parent.mailbox.arm(parent.session)
            let lead = NewTask.MissionParent(workspaceID: parent.mission.parentWorkspaceID, agentUUID: try XCTUnwrap(parent.column.agentUUID))
            shell.tellProposer(lead, "The merge queue of o/r finished: 1 merged.")
            let notice = try XCTUnwrap(shell.pendingLeadNotices.first)
            try parent.mailbox.noteRunning(parent.session, in: try XCTUnwrap(parent.claude).instance.pid)
            try parent.mailbox.noteTranscript(parent.transcript.path, of: parent.session)
            let letter = try XCTUnwrap(parent.mailbox.claim(parent.session, at: Date().timeIntervalSince1970).first { $0.id == notice.waitID })
            try parent.read(letter)
            shell.pendingLeadNotices = []
            let ledger = MissionStore.shared.fileURL
            let saved = try Data(contentsOf: ledger)
            try Data("not a ledger".utf8).write(to: ledger)
            XCTAssertFalse(MissionStore.shared.load())
            defer {
                try? saved.write(to: ledger)
                MissionStore.shared.load()
            }
            let toasts = shell.toastGeneration
            try parent.hook(.stop)
            waitUntil("its claim settled") { !parent.mailbox.claims().contains { $0.letter.id == notice.waitID } }
            XCTAssertEqual(shell.toastGeneration, toasts)
            withExtendedLifetime(waiter) {}
        }
    }

    /// A notice taken back from a waiter that left, typed but left in the
    /// prompt (a key came before its Enter): its letter goes all the same.
    func testALeadNoticeTakenBackAndLeftInThePromptLeavesNothingOwed() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            let shell = parent.shell
            var waiter = try parent.mailbox.arm(parent.session)
            let lead = NewTask.MissionParent(workspaceID: parent.mission.parentWorkspaceID, agentUUID: try XCTUnwrap(parent.column.agentUUID))
            // Longer than the input queue: pasted as read, then Enter.
            let words = String(repeating: "landed ", count: 200) + "end."
            shell.tellProposer(lead, words)
            let notice = try XCTUnwrap(shell.pendingLeadNotices.first)
            XCTAssertEqual(parent.mailbox.places()[notice.waitID], .waiting(conversation: parent.session))
            waiter = nil
            XCTAssertNil(waiter)
            let pty = try XCTUnwrap(parent.column.pty)
            shell.sideEffects.willPressEnter = { (typed: PtySession) in if typed === pty { typed.sendRaw("x") } }
            shell.typeLeadNotices()
            harness.waitUntil("pasted") { standIn.input.contains("landed end.") }
            harness.waitUntil("nothing owed") { parent.mailbox.places()[notice.waitID] == nil }
            XCTAssertFalse(standIn.input.contains("end.\u{1B}[201~\r"), "no Enter")
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty)
        }
    }

    /// The same for a Lead notice, which the waiter left before it claimed.
    func testALeadNoticeNoWaiterTookIsTypedAndLeavesNothingOwed() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            let shell = parent.shell
            var waiter = try parent.mailbox.arm(parent.session)
            let lead = NewTask.MissionParent(workspaceID: parent.mission.parentWorkspaceID, agentUUID: try XCTUnwrap(parent.column.agentUUID))
            shell.tellProposer(lead, "The merge queue of o/r stopped on #7 (checks).")
            let notice = try XCTUnwrap(shell.pendingLeadNotices.first)
            XCTAssertEqual(parent.mailbox.places()[notice.waitID], .waiting(conversation: parent.session))
            waiter = nil
            XCTAssertNil(waiter)
            shell.typeLeadNotices()
            harness.waitUntil("the notice typed into its prompt") { standIn.input.contains("The merge queue of o/r stopped on #7") }
            harness.waitUntil("nothing owed") { parent.mailbox.places()[notice.waitID] == nil }
        }
    }

    /// At launch, a claim whose claude went with the last run, unread, goes
    /// again rather than counting.
    func testAtLaunchAClaimNoModelReadGoesAgain() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            let waiter = try parent.mailbox.arm(parent.session)
            parent.shell.typeMissionMessages()
            _ = try parent.claim(byGone: true)
            parent.shell.restoreState()
            parent.checked()
            XCTAssertTrue(parent.mailbox.claims().isEmpty)
            XCTAssertNil(parent.deliveredAt)
            withExtendedLifetime(waiter) {}
        }
    }

    func testRestoreWithAnUnreadableLedgerSettlesOnlyTheLeadNotice() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            let shell = parent.shell
            let waiter = try parent.mailbox.arm(parent.session)
            shell.typeMissionMessages()
            let lead = NewTask.MissionParent(workspaceID: parent.mission.parentWorkspaceID, agentUUID: try XCTUnwrap(parent.column.agentUUID))
            shell.tellProposer(lead, "The merge queue finished.")
            let notice = try XCTUnwrap(shell.pendingLeadNotices.first)
            _ = try parent.claim(byGone: true)
            let claims = parent.mailbox.claims()
            XCTAssertEqual(Set(claims.map(\.letter.id)), [parent.question.id, notice.waitID])
            try parent.read(try XCTUnwrap(claims.first { $0.letter.id == notice.waitID }).letter)
            shell.pendingLeadNotices.removeAll()

            let ledger = MissionStore.shared.fileURL
            let saved = try Data(contentsOf: ledger)
            defer { try? saved.write(to: ledger) }
            // On launch there are no Missions in memory to deliver.
            try FileManager.default.removeItem(at: ledger)
            XCTAssertTrue(MissionStore.shared.load())
            try Data("not a ledger".utf8).write(to: ledger)
            XCTAssertFalse(MissionStore.shared.load())
            shell.settleMissionMailbox()
            parent.checked()
            XCTAssertEqual(parent.mailbox.claims().map(\.letter.id), [parent.question.id])

            try saved.write(to: ledger)
            shell.settleMissionMailbox()
            parent.checked()
            XCTAssertTrue(parent.mailbox.claims().isEmpty)
            XCTAssertNil(parent.deliveredAt, "its unread question can go again")
            withExtendedLifetime(waiter) {}
        }
    }

    /// At launch, a claim the model read before its claude went counts,
    /// even days old: the sweep after the claims' checks leaves it to them.
    func testAtLaunchAClaimTheModelReadCountsEvenDaysOld() throws {
        try UIFlowHarness.run { harness in
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let parent = try makeParent(harness, standIn: standIn)
            let waiter = try parent.mailbox.arm(parent.session)
            parent.shell.typeMissionMessages()
            try parent.read(try parent.claim(byGone: true, at: Date().timeIntervalSince1970 - 2 * MissionMailbox.lifetime))
            parent.shell.restoreState()
            waitUntil("recorded") { parent.deliveredAt != nil }
            XCTAssertTrue(parent.mailbox.claims().isEmpty)
            XCTAssertFalse(parent.typed)
            withExtendedLifetime(waiter) {}
        }
    }
}
