import XCTest
@testable import Nirux

final class WorkspaceClosePolicyTests: XCTestCase {
    private typealias LiveAgent = WorkspaceClosePolicy.LiveAgent

    private func agent(_ agent: CodingAgent = .claude, _ status: AgentStatus? = .idle) -> LiveAgent {
        LiveAgent(agent: agent, status: status)
    }

    private func context(
        isLast: Bool = false,
        isStarting: Bool = false,
        columns: Int = 1,
        agents: [LiveAgent] = [],
        worktree: Bool = false
    ) -> WorkspaceClosePolicy.Context {
        WorkspaceClosePolicy.Context(
            isLast: isLast,
            isStarting: isStarting,
            columnCount: columns,
            liveAgents: agents,
            isWorktreeBacked: worktree
        )
    }

    private func details(_ decision: WorkspaceClosePolicy.Decision) -> [String]? {
        guard case .confirm(let details) = decision else { return nil }
        return details
    }

    // MARK: - Workspace

    func testTheLastOrAStartingWorkspaceClosesOnceConfirmed() {
        XCTAssertEqual(
            details(WorkspaceClosePolicy.decision(for: context(isLast: true))),
            ["Nirux keeps one workspace open: a new one opens in its place."]
        )
        XCTAssertEqual(
            details(WorkspaceClosePolicy.decision(for: context(isStarting: true))),
            ["It is starting — closing it stops that. A worktree already made for it stays on disk."]
        )
    }

    func testTextNotSentIsNamedForEachAgent() {
        var (claude, codex) = (agent(.claude), agent(.codex, .working))
        (claude.unsent, codex.unsent) = (.read("fix the date filter"), .unread)
        XCTAssertEqual(details(WorkspaceClosePolicy.decision(for: context(agents: [claude, codex]))), [
            "2 agents are running (Claude idle, Codex working) — closing the workspace ends their sessions. "
                + "“fix the date filter”, left at Claude’s prompt and not sent, goes with it. "
                + "Nirux can’t read Codex’s prompt: any text typed there and not sent goes with it."
        ])
    }

    func testPlainSingleColumnWorkspaceClosesWithoutConfirmation() {
        XCTAssertEqual(WorkspaceClosePolicy.decision(for: context()), .close)
        // Worktree-backed alone is no reason for ceremony — nothing is lost.
        XCTAssertEqual(WorkspaceClosePolicy.decision(for: context(worktree: true)), .close)
    }

    func testIdleAgentRequiresConfirmation() {
        // Regression: the sidebar used to close a workspace whose agent sat
        // idle at its prompt without asking — ⌘W on the last column now
        // goes through the same policy, so this is the ⌘W guard too.
        let lines = details(WorkspaceClosePolicy.decision(for: context(agents: [agent(.claude, .idle)])))
        XCTAssertEqual(lines, ["Claude is idle — closing the workspace ends its session."])
    }

    func testAgentStatusIsNamedInTheDetail() {
        let working = details(WorkspaceClosePolicy.decision(for: context(agents: [agent(.codex, .working)])))
        XCTAssertEqual(working, ["Codex is working — closing the workspace ends its session."])
        let waiting = details(WorkspaceClosePolicy.decision(for: context(agents: [agent(.claude, .needsAttention)])))
        XCTAssertEqual(waiting, ["Claude is waiting for you — closing the workspace ends its session."])
    }

    func testSeveralAgentsAreListedTogether() {
        let lines = details(WorkspaceClosePolicy.decision(for: context(
            columns: 2,
            agents: [agent(.claude, .working), agent(.codex, .idle)]
        )))
        XCTAssertEqual(lines, [
            "2 agents are running (Claude working, Codex idle) — closing the workspace ends their sessions.",
            "All 2 columns will be closed."
        ])
    }

    func testMultiColumnRequiresConfirmation() {
        let lines = details(WorkspaceClosePolicy.decision(for: context(columns: 3)))
        XCTAssertEqual(lines, ["All 3 columns will be closed."])
    }

    func testWorktreeNoteAppendedOnlyWhenConfirming() {
        let lines = details(WorkspaceClosePolicy.decision(
            for: context(columns: 2, agents: [agent()], worktree: true)
        ))
        XCTAssertEqual(lines?.count, 3)
        XCTAssertEqual(lines?.last, "The git worktree stays on disk.")
    }

    // MARK: - Column

    func testColumnWithoutAgentClosesWithoutConfirmation() {
        XCTAssertNil(WorkspaceClosePolicy.columnConfirmation(for: nil))
    }

    func testColumnWithLiveAgentRequiresConfirmationInEveryStatus() {
        XCTAssertEqual(
            WorkspaceClosePolicy.columnConfirmation(for: agent(.claude, .idle)),
            ["Claude is idle — closing the column ends its session."]
        )
        XCTAssertEqual(
            WorkspaceClosePolicy.columnConfirmation(for: agent(.codex, .working)),
            ["Codex is working — closing the column ends its session."]
        )
        XCTAssertEqual(
            WorkspaceClosePolicy.columnConfirmation(for: agent(.claude, .needsAttention)),
            ["Claude is waiting for you — closing the column ends its session."]
        )
        XCTAssertEqual(
            WorkspaceClosePolicy.columnConfirmation(for: agent(.codex, nil)),
            ["Codex is running — closing the column ends its session."]
        )
    }

    // MARK: - Status trust

    func testIdleIsOnlyTrustedWhenClaudeHooksDriveIt() {
        // Hook-driven Claude: idle means its turn ended.
        XCTAssertEqual(LiveAgent(agent: .claude, machineStatus: .idle, hookAgent: .claude).status, .idle)
        // Output fallback: idle until the first keystroke, even while an
        // agent launched with a handover prompt works — don't claim idle.
        XCTAssertNil(LiveAgent(agent: .claude, machineStatus: .idle, hookAgent: nil).status)
        XCTAssertNil(LiveAgent(agent: .codex, machineStatus: .idle, hookAgent: .codex).status)
        // Busy states are kept — overstating activity only adds caution.
        XCTAssertEqual(LiveAgent(agent: .codex, machineStatus: .working, hookAgent: nil).status, .working)
        XCTAssertEqual(
            LiveAgent(agent: .claude, machineStatus: .needsAttention, hookAgent: .claude).status,
            .needsAttention
        )
    }

    // MARK: - Workspaces with a close in flight

    @MainActor
    private func makeStore(_ ids: [String]) -> WorkspaceStore {
        let store = WorkspaceStore()
        for id in ids {
            store.appendWorkspace(WorkspaceState(id: id, title: id, cwd: "/tmp/\(id)"), activate: false)
        }
        return store
    }

    @MainActor
    func testClosingWorkspacesDoNotCountAsRemaining() {
        // Regression: closeWorkspace keeps the workspace in the store for its
        // 0.35 s exit animation, so a quick second ⌘W saw two workspaces and
        // closed the last one too.
        let store = makeStore(["a", "b"])
        XCTAssertEqual(store.remainingWorkspaceCount, 2)
        store.workspaces[0].isClosing = true
        XCTAssertEqual(store.remainingWorkspaceCount, 1)
    }
}
