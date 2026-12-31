import NiruxCore
import XCTest
@testable import Nirux

/// The user's go for a merge, from the keys they type in a real terminal to
/// the list ⌘P opens (docs/design/agreements.md).
@MainActor
final class AgreementsFlowTests: XCTestCase {
    private static let pushed = String(repeating: "c", count: 40)
    private static let head = String(repeating: "a", count: 40)

    @MainActor
    private struct Asked {
        let harness: UIFlowHarness
        let task: WorkspaceState
        let pty: PtySession
        let standIn: AgentStandIn

        /// The verdict the list shows once #12 merged.
        func verdict(head: String = AgreementsFlowTests.head, file: StaticString = #filePath, line: UInt = #line) throws -> String {
            let now = Date().timeIntervalSince1970
            let merge = Agreement.Merge(
                pullRequest: .init(repository: "acme/widgets", number: 12), title: "Dim the lamp", url: "https://github.com/acme/widgets/pull/12",
                head: head, openedAt: now - 60, mergedAt: now + 1
            )
            harness.shell.sideEffects.readMerges = { _, _ in ([merge], nil) }
            harness.runPaletteCommand(NiruxShellView.agreementsTitle)
            func row() -> PaletteAction? { harness.shell.commandPalette?.filteredActions.first { $0.title == "Merged #12 Dim the lamp" } }
            harness.waitUntil("the merge in the list", file: file, line: line) { row() != nil }
            return try XCTUnwrap(row(), file: file, line: line).subtitle
        }

        func type(_ text: String) {
            for character in text { pty.sendRaw(String(character)) }
        }
    }

    /// A task's Claude that ended its turn on `question`, its pull request #12
    /// on screen. `last`: what its message ends on, `question` else.
    /// `isClassified`: the turn-end classifier runs, a setting. `pushes`: a
    /// commit was pushed since GitHub was read.
    private func withQuestion(
        _ question: String = "Shall I merge #12?", ending last: String? = nil, isClassified: Bool = true, pushes: Bool = false,
        _ body: (Asked) throws -> Void
    ) throws {
        try UIFlowHarness.run { harness in
            try UIFlowHarness.git(["remote", "add", "origin", "https://github.com/acme/widgets.git"], at: harness.repo)
            harness.shell.addWorkspace(title: "Lamp", cwd: harness.repo)
            let task = try XCTUnwrap(harness.shell.workspaces.first { $0.title == "Lamp" })
            // As a launch does, and before #12 was opened: the list leaves out what is older than the log.
            AgreementLog.shared.begin(spaceIDs: [task.profileID], at: Date().timeIntervalSince1970 - 3600)
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            let context = GitContext(branch: "feat/lamp", identity: GitIdentity(repositoryRoot: harness.repo, head: Self.head))
            let pullRequest = PRInfo(
                number: 12, state: .open, isDraft: false, ciStatus: nil, checks: [], reviewDecision: nil, mergeable: nil,
                url: "https://github.com/acme/widgets/pull/12", additions: nil, deletions: nil, changedFiles: nil, headRefOid: Self.head
            )
            task.updateGitContext(context)
            XCTAssertTrue(task.applyPullRequestInfo(pullRequest, for: context))
            if pushes {
                let pushed = harness.repo + "/.git/refs/remotes/origin/feat/lamp"
                try FileManager.default.createDirectory(atPath: (pushed as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try Self.pushed.write(toFile: pushed, atomically: true, encoding: .utf8)
                task.updateGitContext(GitContext(branch: "feat/lamp", identity: GitIdentity(repositoryRoot: harness.repo, head: Self.pushed)))
                XCTAssertNil(task.prInfo)
            }
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            standIn.launch(in: column)
            harness.waitUntil("its agent") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
            let now = Date().timeIntervalSince1970
            let agentUUID = column.agentUUID
            func hook(_ name: AgentHookEvent.Name, at time: TimeInterval, message: String? = nil) -> AgentHookEvent {
                AgentHookEvent(kind: .claude, name: name, agentUUID: agentUUID, sessionID: "s", finalMessage: message, timestamp: time)
            }
            _ = pty.applyAgentHook(hook(.userPromptSubmit, at: now), isUserFocused: false)
            var stop = hook(.stop, at: now + 0.001, message: isClassified ? question : nil)
            stop.lastQuestion = last ?? question
            let turnEnd = pty.applyAgentHook(stop, isUserFocused: false).turnEnd
            if isClassified {
                pty.applyTurnEndVerdict(.asks(TurnEndQuestion(text: question, isYesNo: true)), for: try XCTUnwrap(turnEnd), isUserFocused: false)
            }
            try body(Asked(harness: harness, task: task, pty: pty, standIn: standIn))
        }
    }

    func testATypedYesToAMergeIsNotedBeforeTheAgentHasIt() throws {
        try withQuestion { asked in
            let tell = try XCTUnwrap(asked.pty.onUserMessage)
            var lineWhenNoted: String?
            asked.pty.onUserMessage = { [weak pty = asked.pty] message in
                lineWhenNoted = pty?.typedInput.typedLine
                tell(message)
            }
            // The same head, read again since the question.
            let context = try XCTUnwrap(asked.task.gitContext)
            _ = asked.task.applyPullRequestInfo(asked.task.prInfo, for: context, readStartedAt: Date().timeIntervalSince1970 + 1)
            asked.type("yess")
            asked.pty.sendRaw("\r")
            XCTAssertEqual(lineWhenNoted, "yess", "its Enter is still to come")
            XCTAssertTrue(try asked.verdict().hasPrefix("You agreed "))
        }
    }

    func testAYesIsFoundWithoutTheClassifier() throws {
        try withQuestion(isClassified: false) { asked in
            asked.type("yes")
            asked.pty.sendRaw("\r")
            XCTAssertTrue(try asked.verdict().hasPrefix("You agreed "))
        }
    }

    /// The classifier quoted the first question, the user answers the last.
    func testAYesToTheMessagesLastQuestionAgreesToNoOther() throws {
        try withQuestion(ending: "Shall I wait for the review first?") { asked in
            asked.type("yes")
            asked.pty.sendRaw("\r")
            XCTAssertTrue(try asked.verdict().hasPrefix("You wrote to “Lamp” at "))
        }
    }

    func testADraftLeftUnderADialogIsPartOfTheAnswer() throws {
        try withQuestion { asked in
            asked.type("after CI, ")
            asked.pty.applyAgentHook(
                AgentHookEvent(kind: .claude, name: .permissionRequest, sessionID: "s", toolName: "Bash", timestamp: Date().timeIntervalSince1970),
                isUserFocused: false
            )
            XCTAssertTrue(asked.pty.dialogWaitsForKeys)
            asked.pty.sendRaw("\r")
            XCTAssertFalse(asked.pty.dialogWaitsForKeys)
            asked.type("ok")
            XCTAssertEqual(asked.pty.typedInput.typedLine, "after CI, ok")
        }
    }

    /// GitHub isn't read again yet.
    func testAYesJustAfterAPushIsForThePushedHead() throws {
        try withQuestion(pushes: true) { asked in
            asked.type("yes")
            asked.pty.sendRaw("\r")
            XCTAssertTrue(try asked.verdict(head: Self.pushed).hasPrefix("You agreed "))
        }
    }

    func testAYesForTheHeadBeforeAPushIsNotOneForTheMerge() throws {
        try withQuestion { asked in
            asked.type("oui")
            asked.pty.sendRaw("\r")
            XCTAssertTrue(try asked.verdict(head: String(repeating: "b", count: 40)).hasPrefix("Changed since your yes "))
        }
    }

    func testAStopToAnotherQuestionRefusesNoMerge() throws {
        try withQuestion("Shall I keep renaming the files?") { asked in
            asked.type("stop")
            asked.pty.sendRaw("\r")
            XCTAssertTrue(try asked.verdict().hasPrefix("You wrote to “Lamp” at "))
        }
    }

    func testAPastedYesOnlySaysTheUserWrote() throws {
        try withQuestion { asked in
            asked.pty.sendRaw("\u{1B}[200~yes\u{1B}[201~")
            asked.pty.sendRaw("\r")
            XCTAssertTrue(try asked.verdict().hasPrefix("You wrote to “Lamp” at "))
        }
    }

    func testTheYesButtonAgrees() throws {
        try withQuestion { asked in
            let uuid = try XCTUnwrap(asked.task.columns.first?.agentUUID)
            let question = try XCTUnwrap(asked.pty.agentQuestion(foreground: asked.pty.foregroundProcess(snapshot: asked.harness.shownReading())))
            // A click is refused while its terminal prints, as a slow shell still may.
            asked.harness.waitUntil("Claude could take the answer") {
                asked.pty.acceptsQuickAnswer(
                    to: question.since, foreground: asked.pty.foregroundProcess(snapshot: asked.harness.shownReading())
                )
            }
            XCTAssertTrue(asked.harness.shell.answerTurnQuestion(agentUUID: uuid, turnEndedAt: question.since, answer: "yes"))
            XCTAssertTrue(try asked.verdict().hasPrefix("You agreed "))
        }
    }

    func testAMessageNiruxTypesIsNotTheUsers() throws {
        try withQuestion { asked in
            asked.pty.sendRaw("\u{1B}[200~[Nirux Mission] yes\u{1B}[201~\r", typedByNirux: true)
            asked.pty.sendRaw("\r", typedByNirux: true)
            XCTAssertTrue(try asked.verdict().hasPrefix("No agreement found · "))
        }
    }

    func testARowOpensTheAgentTheUserAnswered() throws {
        try withQuestion { asked in
            asked.type("yes")
            asked.pty.sendRaw("\r")
            asked.harness.shell.addWorkspace(title: "Elsewhere", cwd: asked.harness.repo)
            _ = try asked.verdict()
            let palette = try XCTUnwrap(asked.harness.shell.commandPalette)
            asked.harness.press(.returnKey, in: palette.panel)
            XCTAssertIdentical(asked.harness.shell.activeWorkspace, asked.task)
        }
    }

    /// Codex says it asks, not which keys answer: any may, the first is enough.
    func testALetterThatAnswersCodexIsNoted() throws {
        try UIFlowHarness.run { harness in
            let printer = AgentPrinter(folder: try temporaryFolder("nirux-codex-answer"))
            let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
            workspace.addColumn(command: try printer.command(named: "codex"), agentUUID: UUID().uuidString, cwd: harness.repo)
            let pty = try XCTUnwrap(workspace.columns.last?.pty)
            var told = 0
            pty.onUserMessage = { _ in told += 1 }
            harness.waitUntil("its agent") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "codex" }
            pty.sendRaw("y")
            XCTAssertEqual(told, 0, "a letter of a prompt")
            try printer.say(AgentPrinter.status("state=blocked:kind=permission:app=codex"))
            harness.waitUntil("its dialog") { pty.foregroundProcess(snapshot: harness.shownReading()).map(pty.showsDialog) == true }
            for key in ["y", "e", "s"] { pty.sendRaw(key) }
            XCTAssertEqual(told, 1)

            let said = pty.saidChanges
            for state in ["working", "blocked:kind=permission"] { try printer.say(AgentPrinter.status("state=\(state):app=codex")) }
            harness.waitUntil("its next dialog") { pty.saidChanges == said + 2 }
            pty.sendRaw("n")
            XCTAssertEqual(told, 2)
        }
    }

    /// From Remote Control: the conversation has them, and no Enter here.
    func testAMessageSentFromElsewhereIsNoted() throws {
        let transcript = try temporaryFolder("nirux-elsewhere").appendingPathComponent("lead.jsonl")
        let now = Date().timeIntervalSince1970
        func stamp(_ time: TimeInterval) -> String {
            Date(timeIntervalSince1970: time).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        }
        func line(_ id: String, at time: TimeInterval) -> String {
            #"{"type":"user","origin":{"kind":"human"},"promptId":"\#(id)","sessionId":"s","timestamp":"\#(stamp(time))","#
                + #""message":{"role":"user","content":"…"}}"#
        }
        let queued = #"{"type":"attachment","sessionId":"s","timestamp":"\#(stamp(now - 10))","attachment":{"type":"queued_command","#
            + #""prompt":"…","commandMode":"prompt","origin":{"kind":"human"},"humanTurn":true,"timestamp":"\#(stamp(now - 10))"}}"#
        let pty = PtySession()
        var told: [TimeInterval] = []
        pty.onUserMessage = { told.append($0.at.rounded()) }
        pty.sendRaw("[Nirux Mission] fix it\r", typedByNirux: true)
        pty.sendRaw("Go through the open tasks\r")
        // Under a wrapper that hides the agent: not noted by its Enter.
        pty.sendRaw("\r")
        let lines = [
            line("resumed", at: now - 500), line("launch", at: now - 99), line("elsewhere", at: now - 20), queued,
            line("here", at: Date().timeIntervalSince1970), line("daily", at: Date().timeIntervalSince1970), line("just after", at: now + 3),
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: transcript)
        pty.applyAgentHook(
            AgentHookEvent(kind: .claude, name: .sessionStart, sessionID: "s", transcriptPath: transcript.path, timestamp: now - 100),
            isUserFocused: false
        )
        pty.readTranscriptPrompts()
        XCTAssertEqual(told, [now - 20, now - 10, now + 3].map { $0.rounded() })
    }

    /// `claude "merge #12"`, typed in a shell: only the conversation shows it.
    func testThePromptTheUserLaunchedAnAgentWithIsNoted() throws {
        let start = Date().timeIntervalSince1970 + 1
        for byNirux in [false, true] {
            let transcript = try temporaryFolder("nirux-launched").appendingPathComponent("lead.jsonl")
            let stamp = Date(timeIntervalSince1970: start + 1).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            let line = #"{"type":"user","origin":{"kind":"human"},"promptId":"p","sessionId":"s","timestamp":"\#(stamp)","#
                + #""message":{"role":"user","content":"…"}}"#
            try Data((line + "\n").utf8).write(to: transcript)
            let pty = PtySession()
            var told = 0
            pty.onUserMessage = { _ in told += 1 }
            pty.sendRaw("claude 'merge #12'\r", typedByNirux: byNirux)
            pty.applyAgentHook(
                AgentHookEvent(kind: .claude, name: .sessionStart, sessionID: "s", transcriptPath: transcript.path, timestamp: start),
                isUserFocused: false
            )
            pty.readTranscriptPrompts()
            XCTAssertEqual(told, byNirux ? 0 : 1)
        }
    }

    /// Its tasks go on in General, without what was said to them.
    func testADeletedSpacesMessagesMayBeMissing() throws {
        try UIFlowHarness.run { harness in
            let log = AgreementLog.shared
            let general = WorkspaceProfile.defaultID
            log.begin(spaceIDs: [general])
            let space = harness.shell.workspaceStore.createProfile(named: "Lamps").id
            log.flush()
            XCTAssertEqual(log.lines.load(spaceID: space).count, 1, "noted from its start")
            func verdict(openedAt: TimeInterval) -> Agreement.Verdict? {
                let merge = Agreement.Merge(
                    pullRequest: .init(repository: "acme/widgets", number: Int(openedAt)), title: "", url: "", head: "h1",
                    openedAt: openedAt, mergedAt: openedAt + 10
                )
                return log.judge([merge], read: [], isWhole: true, spaceID: general, others: [], at: openedAt).judged.last?.verdict
            }
            let opened = Date().timeIntervalSince1970
            XCTAssertEqual(verdict(openedAt: opened + 100), Agreement.Verdict.none)
            harness.shell.deleteSpace(profileID: space)
            XCTAssertEqual(verdict(openedAt: opened), .unclear)
        }
    }
}
