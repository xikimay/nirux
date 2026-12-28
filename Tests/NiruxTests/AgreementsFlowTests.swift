import NiruxCore
import XCTest
@testable import Nirux

/// The user's go for a merge, from the keys they type in a real terminal to
/// the list ⌘P opens (docs/design/agreements.md).
@MainActor
final class AgreementsFlowTests: XCTestCase {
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
            harness.shell.sideEffects.readMerges = { _, _ in .success([merge]) }
            harness.runPaletteCommand(NiruxShellView.agreementsTitle)
            func row() -> PaletteAction? { harness.shell.commandPalette?.filteredActions.first { $0.title == "#12 Dim the lamp" } }
            harness.waitUntil("the merge in the list", file: file, line: line) { row() != nil }
            return try XCTUnwrap(row(), file: file, line: line).subtitle
        }

        func type(_ text: String) {
            for character in text { pty.sendRaw(String(character)) }
        }
    }

    /// A task's Claude that ended its turn on `question`, its pull request #12 on screen.
    private func withQuestion(_ question: String = "Shall I merge #12?", _ body: (Asked) throws -> Void) throws {
        try UIFlowHarness.run { harness in
            try UIFlowHarness.git(["remote", "add", "origin", "https://github.com/acme/widgets.git"], at: harness.repo)
            harness.shell.addWorkspace(title: "Lamp", cwd: harness.repo)
            let task = try XCTUnwrap(harness.shell.workspaces.first { $0.title == "Lamp" })
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            let context = GitContext(branch: "feat/lamp", identity: GitIdentity(repositoryRoot: harness.repo, head: Self.head))
            let pullRequest = PRInfo(
                number: 12, state: .open, isDraft: false, ciStatus: nil, checks: [], reviewDecision: nil, mergeable: nil,
                url: "https://github.com/acme/widgets/pull/12", additions: nil, deletions: nil, changedFiles: nil, headRefOid: Self.head
            )
            task.updateGitContext(context)
            XCTAssertTrue(task.applyPullRequestInfo(pullRequest, for: context))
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
            let turnEnd = try XCTUnwrap(pty.applyAgentHook(hook(.stop, at: now + 0.001, message: question), isUserFocused: false).turnEnd)
            pty.applyTurnEndVerdict(.asks(TurnEndQuestion(text: question, isYesNo: true)), for: turnEnd, isUserFocused: false)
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
            asked.type("yess")
            asked.pty.sendRaw("\r")
            XCTAssertEqual(lineWhenNoted, "yess", "its Enter is still to come")
            XCTAssertTrue(try asked.verdict().hasPrefix("You agreed "))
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
            XCTAssertTrue(asked.harness.shell.answerTurnQuestion(agentUUID: uuid, turnEndedAt: question.since, answer: "yes"))
            XCTAssertTrue(try asked.verdict().hasPrefix("You agreed "))
        }
    }

    func testAMessageNiruxTypesIsNotTheUsers() throws {
        try withQuestion { asked in
            asked.pty.sendRaw("\u{1B}[200~[Nirux Mission] yes\u{1B}[201~\r", typedByNirux: true)
            asked.pty.sendRaw("\r", typedByNirux: true)
            XCTAssertFalse(try asked.verdict().hasPrefix("You "))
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
}
