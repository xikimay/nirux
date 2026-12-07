import AppKit
import XCTest
@testable import Nirux

@MainActor
final class WorkspaceContextTests: XCTestCase {
    func testPhaseLabelsAreHumanReadableAndNotColorOnly() {
        XCTAssertEqual(WorkspacePhase.active.displayName, "Active")
        XCTAssertEqual(WorkspacePhase.waiting.displayName, "Waiting")
        XCTAssertEqual(WorkspacePhase.blocked.symbol, "!")
        XCTAssertEqual(WorkspacePhase.done.symbol, "✓")
    }

    func testAutomaticPhaseDerivationUsesAttentionPriority() {
        XCTAssertEqual(
            WorkspacePhase.derived(
                isInactive: false,
                hasBlocker: false,
                agentStatuses: [.working, .needsAttention],
                pullRequestState: .open
            ),
            .waiting
        )
        XCTAssertEqual(
            WorkspacePhase.derived(
                isInactive: false,
                hasBlocker: true,
                agentStatuses: [.working],
                pullRequestState: nil
            ),
            .blocked
        )
        XCTAssertEqual(
            WorkspacePhase.derived(
                isInactive: true,
                hasBlocker: false,
                agentStatuses: [],
                pullRequestState: nil
            ),
            .parked
        )
        XCTAssertEqual(
            WorkspacePhase.derived(
                isInactive: true,
                hasBlocker: false,
                agentStatuses: [.needsAttention],
                pullRequestState: nil
            ),
            .waiting,
            "live attention must remain visible even in the inactive group"
        )
        XCTAssertEqual(
            WorkspacePhase.derived(
                isInactive: false,
                hasBlocker: false,
                agentStatuses: [],
                pullRequestState: .open
            ),
            .review
        )
    }

    func testAutomaticSummaryCompactsWhitespaceAndPreservesManualContent() {
        let workspace = WorkspaceState(title: "context", cwd: "/tmp")

        XCTAssertTrue(workspace.recordAgentActivity(
            at: 20,
            automaticSummary: "  Implemented the panel.\n\nTests are next.  "
        ))
        XCTAssertEqual(workspace.lastSummary, "Implemented the panel. Tests are next.")
        XCTAssertEqual(workspace.lastActivityAt, 20)

        workspace.lastSummary = "Keep my summary"
        workspace.lastSummaryIsManual = true
        XCTAssertTrue(workspace.recordAgentActivity(at: 30, automaticSummary: "Agent replacement"))
        XCTAssertEqual(workspace.lastSummary, "Keep my summary")
        XCTAssertEqual(workspace.lastActivityAt, 30)

        XCTAssertFalse(workspace.recordAgentActivity(at: 10, automaticSummary: "Stale replacement"))
        XCTAssertEqual(workspace.lastSummary, "Keep my summary")
        XCTAssertEqual(workspace.lastActivityAt, 30)
    }

    /// A pull request seen merged clears what the Lead wrote (nothing
    /// tells it), not what the user wrote.
    func testAMergedPullRequestClearsTheLeadsContext() {
        let workspace = WorkspaceState(title: "context", cwd: "/tmp")
        XCTAssertEqual(workspace.setContextByLead(.blocker, "waits for #212"), .set("waits for #212"))
        workspace.setContextByHand(.nextStep, "my own note", presented: nil)
        workspace.prInfo = makePullRequest()
        XCTAssertEqual(workspace.blocker, "waits for #212", "open: still the Lead's to clear")
        workspace.prInfo = PRInfo(
            number: 42, state: .merged, isDraft: false, ciStatus: "SUCCESS", checks: [], reviewDecision: nil,
            mergeable: nil, url: "https://example.test/pull/42", additions: nil, deletions: nil, changedFiles: nil
        )
        XCTAssertNil(workspace.blocker)
        XCTAssertFalse(workspace.blockerIsFromLead)
        XCTAssertEqual(workspace.nextStep, "my own note")
    }

    /// What a task's thread keeps reaches the shell as it happens, with
    /// who did it: the Lead's and the user's context, a merge clearing the
    /// Lead's, the goal, each status line, each turn end.
    func testWhatTheThreadKeepsReachesItWithItsAuthor() throws {
        let workspace = WorkspaceState(title: "context", cwd: "/tmp")
        var events: [TaskThread.Event] = []
        workspace.onThreadEvent = { events.append($0) }
        @MainActor func took() -> [String] {
            defer { events.removeAll() }
            return events.map { [$0.kind.rawValue, $0.by?.rawValue ?? "·", $0.text ?? "cleared"].joined(separator: " ") }
        }

        _ = workspace.setContextByLead(.nextStep, "write tests")
        _ = workspace.setContextByLead(.nextStep, "write tests")
        workspace.setContextByHand(.blocker, "no API key", presented: nil)
        _ = workspace.setContextByLead(.blocker, "something else")
        XCTAssertEqual(took(), ["nextStep lead write tests", "blocker user no API key"], "nothing for a field left as it was")
        workspace.clearLeadContext()
        XCTAssertEqual(took(), ["nextStep nirux cleared"], "the user's blocker stays")
        workspace.setPurpose("Exports CSV", by: .user)
        workspace.setPurpose(" Exports CSV ", by: .user)
        XCTAssertEqual(took(), ["goal user Exports CSV"])

        for (turn, status) in [(10.0, TurnStatus.line("export half done")), (20, .line("export half done")), (30, .unchanged)] {
            workspace.awaitTurnStatus(turnEndedAt: turn)
            workspace.settleTurnStatus(status, turnEndedAt: turn)
        }
        XCTAssertEqual(events.map(\.time), [10, 20], "at its turn's end; a repeat is dropped at read")
        XCTAssertEqual(took(), ["status nirux export half done", "status nirux export half done"])
        workspace.setSummaryByHand("my own summary")
        workspace.awaitTurnStatus(turnEndedAt: 40)
        workspace.settleTurnStatus(.line("export done"), turnEndedAt: 40)
        XCTAssertEqual(took(), ["status user my own summary"], "the user's summary stays")

        let stop = try XCTUnwrap(AgentHookEvent(kind: .claude, payload: ["hook_event_name": "Stop"], env: [:], now: 50))
        let prompt = try XCTUnwrap(AgentHookEvent(kind: .claude, payload: ["hook_event_name": "UserPromptSubmit"], env: [:], now: 60))
        workspace.recordAgentHookActivity(stop)
        workspace.recordAgentHookActivity(prompt)
        XCTAssertEqual(events.map { "\($0.time) \($0.detail ?? "")" }, ["50.0 claude"])
        XCTAssertEqual(took(), ["turnEnd · cleared"])
    }

    func testUserPromptUpdatesActivityWithoutReplacingSummaryOrCountingToolUse() throws {
        let workspace = WorkspaceState(title: "context", cwd: "/tmp")
        workspace.lastSummary = "Keep the completed work summary"

        let prompt = try XCTUnwrap(AgentHookEvent(
            kind: .claude,
            payload: ["hook_event_name": "UserPromptSubmit"],
            env: [:],
            now: 20
        ))
        XCTAssertTrue(workspace.recordAgentHookActivity(prompt))
        XCTAssertEqual(workspace.lastActivityAt, 20)
        XCTAssertEqual(workspace.lastSummary, "Keep the completed work summary")

        let toolUse = try XCTUnwrap(AgentHookEvent(
            kind: .claude,
            payload: ["hook_event_name": "PreToolUse", "tool_name": "Bash"],
            env: [:],
            now: 30
        ))
        XCTAssertFalse(workspace.recordAgentHookActivity(toolUse))
        XCTAssertEqual(workspace.lastActivityAt, 20)
        XCTAssertEqual(workspace.lastSummary, "Keep the completed work summary")
    }

    /// Claude's idle reminder, its compaction while idle, a session resumed
    /// (as Nirux restores them at launch) or ended are no work of the
    /// agent's: the card's age stays its last turn. A new session's start
    /// is work beginning.
    func testIdleReminderCompactionResumeAndEndLeaveTheCardsAge() throws {
        let workspace = WorkspaceState(title: "context", cwd: "/tmp")
        let stop = try XCTUnwrap(AgentHookEvent(kind: .claude, payload: ["hook_event_name": "Stop"], env: [:], now: 20))
        XCTAssertTrue(workspace.recordAgentHookActivity(stop))
        let idle: [[String: Any]] = [
            ["hook_event_name": "Notification", "notification_type": "idle_prompt", "message": "Claude is waiting for your input"],
            ["hook_event_name": "SessionStart", "source": "compact"],
            ["hook_event_name": "SessionStart", "source": "resume"],
            ["hook_event_name": "SessionEnd", "reason": "other"]
        ]
        for payload in idle {
            let event = try XCTUnwrap(AgentHookEvent(kind: .claude, payload: payload, env: [:], now: 3_000))
            XCTAssertFalse(workspace.recordAgentHookActivity(event))
        }
        XCTAssertEqual(workspace.lastActivityAt, 20)
        let real: [[String: Any]] = [
            ["hook_event_name": "Notification", "notification_type": "permission_prompt"],
            ["hook_event_name": "SessionStart", "source": "clear"],
            ["hook_event_name": "SessionStart", "source": "startup"]
        ]
        for (index, payload) in real.enumerated() {
            let event = try XCTUnwrap(AgentHookEvent(kind: .claude, payload: payload, env: [:], now: 3_100 + Double(index)))
            XCTAssertTrue(workspace.recordAgentHookActivity(event))
            XCTAssertEqual(workspace.lastActivityAt, 3_100 + Double(index))
        }
    }

    func testGitContextChangesRejectStalePRMetadata() {
        let workspace = WorkspaceState(title: "context", cwd: "/tmp")
        let pullRequest = PRInfo(
            number: 42,
            state: .merged,
            isDraft: false,
            ciStatus: "SUCCESS",
            checks: [],
            reviewDecision: "APPROVED",
            mergeable: "MERGEABLE",
            url: "https://example.test/pull/42",
            additions: 5,
            deletions: 2,
            changedFiles: 1
        )

        let original = GitContext(
            branch: "feature/task",
            identity: GitIdentity(repositoryRoot: "/repo/one", head: "head-a")
        )
        let newCommit = GitContext(
            branch: "feature/task",
            identity: GitIdentity(repositoryRoot: "/repo/one", head: "head-b")
        )
        let otherRepository = GitContext(
            branch: "feature/task",
            identity: GitIdentity(repositoryRoot: "/repo/two", head: "head-b")
        )

        XCTAssertTrue(workspace.updateGitContext(original))
        XCTAssertTrue(workspace.applyPullRequestInfo(pullRequest, for: original))
        workspace.diffStats = "1 file changed"
        XCTAssertEqual(workspace.effectivePhase, .done)

        XCTAssertFalse(workspace.updateGitContext(original))
        // The root resolved otherwise (a resolution that failed once): the same context, its pull request kept.
        let resolved = GitIdentity(repositoryRoot: "/repo/one", resolvedRepositoryRoot: "/private/repo/one", head: "head-a")
        XCTAssertFalse(workspace.updateGitContext(GitContext(branch: "feature/task", identity: resolved)))
        XCTAssertEqual(workspace.prInfo, pullRequest)
        XCTAssertEqual(workspace.diffStats, "1 file changed")

        XCTAssertTrue(workspace.updateGitContext(newCommit))
        XCTAssertNil(workspace.prInfo)
        XCTAssertNil(workspace.diffStats)
        XCTAssertEqual(workspace.effectivePhase, .active)
        XCTAssertFalse(workspace.applyPullRequestInfo(pullRequest, for: original))
        XCTAssertNil(workspace.prInfo)

        XCTAssertTrue(workspace.applyPullRequestInfo(pullRequest, for: newCommit))
        workspace.diffStats = "1 file changed"
        XCTAssertTrue(workspace.updateGitContext(otherRepository))
        XCTAssertNil(workspace.prInfo)
        XCTAssertNil(workspace.diffStats)

        workspace.prInfo = pullRequest
        workspace.diffStats = "1 file changed"
        XCTAssertTrue(workspace.updateGitContext(nil))
        XCTAssertNil(workspace.prInfo)
        XCTAssertNil(workspace.diffStats)
    }

    /// An untracked file, then a tracked file's change: the context reads
    /// equal, and the one kept says a tracked file changed, which diff stats
    /// skip git on.
    func testAnEqualContextKeepsATrackedChange() throws {
        let workspace = WorkspaceState(title: "context", cwd: "/tmp")
        func context(trackedChange: Bool) -> GitContext {
            GitContext(branch: "task", identity: GitIdentity(repositoryRoot: "/repo", head: "head", isDirty: true, hasTrackedDiff: trackedChange))
        }
        for trackedChange in [false, true] {
            let observation = try XCTUnwrap(workspace.beginGitContextObservation(at: "/repo"))
            workspace.applyGitContextObservation(.observed(context(trackedChange: trackedChange)), observation: observation)
        }
        XCTAssertEqual(workspace.gitContext?.identity.hasTrackedDiff, true)
    }

    func testOlderGitObservationCannotReplaceNewerContext() throws {
        let workspace = WorkspaceState(title: "context", cwd: "/tmp")
        let oldContext = GitContext(
            branch: "feature/task",
            identity: GitIdentity(repositoryRoot: "/repo", head: "head-a")
        )
        let newContext = GitContext(
            branch: "feature/task",
            identity: GitIdentity(repositoryRoot: "/repo", head: "head-b")
        )
        let olderObservation = try XCTUnwrap(
            workspace.beginGitContextObservation(at: "/repo/old")
        )
        let newerObservation = try XCTUnwrap(
            workspace.beginGitContextObservation(at: "/repo/new")
        )

        XCTAssertEqual(
            workspace.applyGitContextObservation(
                .observed(newContext),
                observation: newerObservation
            ),
            .changed
        )
        workspace.prInfo = PRInfo(
            number: 42,
            state: .open,
            isDraft: false,
            ciStatus: nil,
            checks: [],
            reviewDecision: nil,
            mergeable: nil,
            url: "https://example.test/pull/42",
            additions: nil,
            deletions: nil,
            changedFiles: nil
        )
        XCTAssertEqual(
            workspace.applyGitContextObservation(
                .observed(oldContext),
                observation: olderObservation
            ),
            .stale
        )
        XCTAssertEqual(workspace.gitContext, newContext)
        XCTAssertEqual(workspace.prInfo?.number, 42)
    }

    func testOlderPullRequestObservationCannotReplaceNewerResult() throws {
        let workspace = WorkspaceState(title: "context", cwd: "/tmp")
        let oldContext = GitContext(
            branch: "feature/task",
            identity: GitIdentity(repositoryRoot: "/repo", head: "head-a"),
            upstreamRepository: GitHubRepository(owner: "owner", name: "repo")
        )
        let newContext = GitContext(
            branch: "feature/task",
            identity: GitIdentity(repositoryRoot: "/repo", head: "head-b"),
            upstreamRepository: GitHubRepository(owner: "owner", name: "repo")
        )
        let open = PRInfo(
            number: 41,
            state: .open,
            isDraft: false,
            ciStatus: nil,
            checks: [],
            reviewDecision: nil,
            mergeable: nil,
            url: "https://example.test/pull/41",
            additions: nil,
            deletions: nil,
            changedFiles: nil
        )
        let merged = PRInfo(
            number: 41,
            state: .merged,
            isDraft: false,
            ciStatus: "SUCCESS",
            checks: [],
            reviewDecision: "APPROVED",
            mergeable: "MERGEABLE",
            url: "https://example.test/pull/41",
            additions: nil,
            deletions: nil,
            changedFiles: nil
        )

        XCTAssertTrue(workspace.updateGitContext(oldContext))
        let olderObservation = try XCTUnwrap(
            workspace.beginPullRequestObservation(for: oldContext)
        )
        XCTAssertTrue(workspace.updateGitContext(newContext))
        let newerObservation = try XCTUnwrap(
            workspace.beginPullRequestObservation(for: newContext)
        )
        XCTAssertTrue(workspace.applyPullRequestInfo(
            merged,
            for: newContext,
            observation: newerObservation
        ))
        XCTAssertFalse(workspace.applyPullRequestInfo(
            open,
            for: oldContext,
            observation: olderObservation
        ))
        XCTAssertEqual(workspace.prInfo, merged)
        XCTAssertEqual(workspace.effectivePhase, .done)
    }

    func testGitCleanlinessChangeClearsTerminalStateButRetainsOpenReview() {
        let workspace = WorkspaceState(title: "context", cwd: "/tmp")
        let cleanContext = GitContext(
            branch: "feature/task",
            identity: GitIdentity(repositoryRoot: "/repo", head: "head-a", isDirty: false)
        )
        let dirtyContext = GitContext(
            branch: "feature/task",
            identity: GitIdentity(repositoryRoot: "/repo", head: "head-a", isDirty: true)
        )
        let merged = PRInfo(
            number: 41,
            state: .merged,
            isDraft: false,
            ciStatus: nil,
            checks: [],
            reviewDecision: nil,
            mergeable: nil,
            url: "https://example.test/pull/41",
            additions: nil,
            deletions: nil,
            changedFiles: nil
        )
        let open = PRInfo(
            number: 42,
            state: .open,
            isDraft: false,
            ciStatus: nil,
            checks: [],
            reviewDecision: nil,
            mergeable: nil,
            url: "https://example.test/pull/42",
            additions: nil,
            deletions: nil,
            changedFiles: nil
        )

        XCTAssertTrue(workspace.updateGitContext(cleanContext))
        XCTAssertTrue(workspace.applyPullRequestInfo(merged, for: cleanContext))
        XCTAssertEqual(workspace.effectivePhase, .done)
        XCTAssertTrue(workspace.updateGitContext(dirtyContext))
        XCTAssertNil(workspace.prInfo)
        XCTAssertEqual(workspace.effectivePhase, .active)

        XCTAssertTrue(workspace.updateGitContext(cleanContext))
        XCTAssertTrue(workspace.applyPullRequestInfo(open, for: cleanContext))
        XCTAssertTrue(workspace.updateGitContext(dirtyContext))
        XCTAssertEqual(workspace.prInfo, open)
        XCTAssertEqual(workspace.effectivePhase, .review)
        XCTAssertFalse(workspace.applyPullRequestInfo(merged, for: dirtyContext))
        XCTAssertEqual(workspace.prInfo, open)
    }

    func testChangedGitObservationSchedulesRefreshAndRejectsStaleRequest() throws {
        let workspace = WorkspaceState(title: "context", cwd: "/tmp")
        let staleContext = GitContext(
            branch: "feature/task",
            identity: GitIdentity(repositoryRoot: "/repo", head: "head-a")
        )
        let currentContext = GitContext(
            branch: "feature/task",
            identity: GitIdentity(repositoryRoot: "/repo", head: "head-b")
        )
        var refreshContexts: [GitContext?] = []
        workspace.onGitContextChanged = { refreshContexts.append(workspace.gitContext) }
        let staleObservation = try XCTUnwrap(
            workspace.beginGitContextObservation(at: "/repo/stale")
        )
        let currentObservation = try XCTUnwrap(
            workspace.beginGitContextObservation(at: "/repo/current")
        )

        XCTAssertEqual(
            workspace.applyGitContextObservation(
                .observed(currentContext),
                observation: currentObservation
            ),
            .changed
        )
        XCTAssertEqual(refreshContexts, [currentContext])
        XCTAssertEqual(
            workspace.applyGitContextObservation(
                .observed(staleContext),
                observation: staleObservation
            ),
            .stale
        )
        XCTAssertEqual(refreshContexts, [currentContext])

        let unchangedObservation = try XCTUnwrap(
            workspace.beginGitContextObservation(at: "/repo/current")
        )
        XCTAssertEqual(
            workspace.applyGitContextObservation(
                .observed(currentContext),
                observation: unchangedObservation
            ),
            .unchanged
        )
        XCTAssertEqual(refreshContexts, [currentContext])
    }

    func testFocusedEditorRootReplacesTerminalRootAndSchedulesRefresh() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let terminalRoot = directory.appendingPathComponent("terminal", isDirectory: true)
        let editorRoot = directory.appendingPathComponent("editor", isDirectory: true)
        try FileManager.default.createDirectory(at: terminalRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: editorRoot, withIntermediateDirectories: true)
        try initializeGitRepository(at: terminalRoot)
        try initializeGitRepository(at: editorRoot)
        defer { try? FileManager.default.removeItem(at: directory) }
        let canonicalPath: (String) -> String = {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
        }

        do {
            let workspace = WorkspaceState(title: "context", cwd: terminalRoot.path)
            var focusedRepositoryRoots: [String] = []
            workspace.onFocusedColumnChanged = { [weak workspace] in
                guard let root = workspace?.focusedWorkingDirectory,
                      let context = GitDetect.context(at: root)
                else { return XCTFail("Expected focused column Git context") }
                focusedRepositoryRoots.append(context.identity.repositoryRoot)
            }

            workspace.addEditorColumn(workspaceCwd: editorRoot.path)
            XCTAssertEqual(
                canonicalPath(workspace.focusedWorkingDirectory),
                canonicalPath(editorRoot.path)
            )
            XCTAssertEqual(
                focusedRepositoryRoots.map(canonicalPath),
                [canonicalPath(editorRoot.path)]
            )

            workspace.focusedIndex = 0
            XCTAssertEqual(
                canonicalPath(workspace.focusedWorkingDirectory),
                canonicalPath(terminalRoot.path)
            )
            XCTAssertEqual(
                focusedRepositoryRoots.map(canonicalPath),
                [canonicalPath(editorRoot.path), canonicalPath(terminalRoot.path)]
            )
        }
    }

    func testFocusedEditorDoesNotRewritePersistedWorkspaceCwd() {
        let workspace = WorkspaceState(title: "context", cwd: "/repo/terminal")

        workspace.addEditorColumn(workspaceCwd: "/repo/editor")

        XCTAssertEqual(workspace.focusedWorkingDirectory, "/repo/editor")
        XCTAssertEqual(
            NiruxShellView.persistedWorkspaceCwd(for: workspace),
            "/repo/terminal"
        )
    }

    func testFocusedBrowserRetainsLastObservedRepositoryDirectory() {
        let workspace = WorkspaceState(title: "context", cwd: "/workspace/home")
        let context = GitContext(
            branch: "feature/task",
            identity: GitIdentity(repositoryRoot: "/repo/terminal", head: "head-a")
        )
        XCTAssertTrue(workspace.updateGitContext(context))

        workspace.addColumn(webViewURL: "https://example.test")

        XCTAssertEqual(workspace.focusedWorkingDirectory, "/repo/terminal")
        XCTAssertEqual(workspace.gitContext, context)
    }

    func testBackgroundTerminalCwdEventDoesNotClaimGitObservation() throws {
        let workspace = WorkspaceState(title: "context", cwd: "/tmp")
        let backgroundTerminal = workspace.columns[0]
        workspace.addEditorColumn(workspaceCwd: "/tmp/editor")
        let editorContext = GitContext(
            branch: "editor/task",
            identity: GitIdentity(repositoryRoot: "/repo/editor", head: "editor-head")
        )
        XCTAssertTrue(workspace.updateGitContext(editorContext))
        let pendingFocusedObservation = try XCTUnwrap(
            workspace.beginGitContextObservation(at: workspace.focusedWorkingDirectory)
        )

        backgroundTerminal.onCwdChanged?("/repo/terminal")

        XCTAssertEqual(
            workspace.applyGitContextObservation(
                .observed(editorContext),
                observation: pendingFocusedObservation
            ),
            .unchanged
        )
        XCTAssertEqual(workspace.gitContext, editorContext)
    }

    func testRepeatedSlowPollsCoalesceUntilObservationsFinish() throws {
        let workspace = WorkspaceState(title: "context", cwd: "/tmp")
        let context = GitContext(
            branch: "feature/task",
            identity: GitIdentity(repositoryRoot: "/repo", head: "head-a"),
            upstreamRepository: GitHubRepository(owner: "owner", name: "repo")
        )

        let gitObservation = try XCTUnwrap(
            workspace.beginGitContextObservation(at: "/repo")
        )
        XCTAssertNil(workspace.beginGitContextObservation(at: "/repo"))
        XCTAssertEqual(
            workspace.applyGitContextObservation(
                .observed(context),
                observation: gitObservation
            ),
            .changed
        )
        XCTAssertNotNil(workspace.beginGitContextObservation(at: "/repo"))

        let pullRequestObservation = try XCTUnwrap(
            workspace.beginPullRequestObservation(for: context)
        )
        XCTAssertNil(workspace.beginPullRequestObservation(for: context))
        XCTAssertTrue(workspace.finishPullRequestObservation(pullRequestObservation))
        XCTAssertNotNil(workspace.beginPullRequestObservation(for: context))
    }

    /// A request made while an observation runs gets one of its own: the
    /// running one may have read the checkout before the change behind the
    /// request.
    func testARequestDuringAnObservationGetsANewOne() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-observe-\(UUID().uuidString)").path
        let repo = root + "/repo"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try UIFlowHarness.git(["init", "-q", "-b", "one"], at: repo)
        try UIFlowHarness.git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "--allow-empty", "-m", "init"], at: repo)
        try UIFlowHarness.git(["branch", "two"], at: repo)
        // git status asks this hook after reading the branch: it holds each
        // observation there until `go` exists.
        let hook = root + "/fsmonitor"
        try """
        #!/bin/sh
        touch '\(root)/held'
        while [ -d '\(root)' ] && [ ! -e '\(root)/go' ]; do sleep 0.01; done
        exit 1
        """.write(toFile: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        try UIFlowHarness.git(["config", "core.fsmonitor", hook], at: repo)
        func branch(_ result: GitContextDetectionResult?) -> String? {
            guard case .observed(let context)? = result else { return nil }
            return context.branch
        }

        var first: GitContextDetectionResult?
        var second: GitContextDetectionResult?
        GitDetect.contextAsync(at: repo, startFolder: repo) { first = $0 }
        waitUntil("the first observation held") { FileManager.default.fileExists(atPath: root + "/held") }
        try UIFlowHarness.git(["symbolic-ref", "HEAD", "refs/heads/two"], at: repo)
        GitDetect.contextAsync(at: repo, startFolder: repo) { second = $0 }
        FileManager.default.createFile(atPath: root + "/go", contents: nil)
        waitUntil("both answered") { first != nil && second != nil }
        XCTAssertEqual(branch(first), "one")
        XCTAssertEqual(branch(second), "two")
    }
}
