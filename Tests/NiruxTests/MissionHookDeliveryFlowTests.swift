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
        harness.waitUntil("its claude") { column.pty?.foregroundProcess(snapshot: ProcessSnapshot())?.name == "claude" }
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
            harness.waitUntil("its claude") { column.pty?.foregroundProcess(snapshot: ProcessSnapshot())?.name == "claude" }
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
            harness.waitUntil("the shell in front") { column.pty?.foregroundProcess(snapshot: ProcessSnapshot())?.agent != .claude }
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
        harness.waitUntil("its claude") { column.pty?.foregroundProcess(snapshot: ProcessSnapshot())?.name == "claude" }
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
