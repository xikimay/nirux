import AppKit
import XCTest
@testable import Nirux

extension WorkspaceContextTests {
    func testGitObservationFailurePreservesCacheWhileNonRepositoryClearsIt() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fakeGit = directory.appendingPathComponent("git")
        let script = #"""
        #!/bin/sh
        case "$1 $2" in
            "rev-parse --show-toplevel")
                printf '%s\n' "$PWD"
                ;;
            "symbolic-ref --quiet")
                printf '%s\n' "feature/task"
                ;;
            "rev-parse --verify")
                printf '%s\n' "head-a"
                ;;
            "status --porcelain=v1")
                exit 75
                ;;
            *)
                exit 1
                ;;
        esac
        """#
        try script.write(to: fakeGit, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: fakeGit.path
        )

        let statusFailure = GitDetect.observe(at: directory.path, gitPath: fakeGit.path)
        XCTAssertEqual(statusFailure, .failure)
        XCTAssertEqual(
            GitDetect.observe(
                at: directory.path,
                gitPath: directory.appendingPathComponent("missing-git").path
            ),
            .failure
        )
        XCTAssertEqual(GitDetect.observe(at: directory.path), .notRepository)

        let workspace = WorkspaceState(title: "context", cwd: directory.path)
        let context = GitContext(
            branch: "feature/task",
            identity: GitIdentity(repositoryRoot: directory.path, head: "head-a")
        )
        let pullRequest = makePullRequest()
        XCTAssertTrue(workspace.updateGitContext(context))
        XCTAssertTrue(workspace.applyPullRequestInfo(pullRequest, for: context))

        let failedObservation = try XCTUnwrap(
            workspace.beginGitContextObservation(at: directory.path)
        )
        XCTAssertEqual(
            workspace.applyGitContextObservation(
                statusFailure,
                observation: failedObservation
            ),
            .unchanged
        )
        XCTAssertEqual(workspace.gitContext, context)
        XCTAssertEqual(workspace.prInfo, pullRequest)

        let nonRepositoryObservation = try XCTUnwrap(
            workspace.beginGitContextObservation(at: directory.path)
        )
        XCTAssertEqual(
            workspace.applyGitContextObservation(
                .notRepository,
                observation: nonRepositoryObservation
            ),
            .changed
        )
        XCTAssertNil(workspace.gitContext)
        XCTAssertNil(workspace.prInfo)
    }

    func testUnbornRepositoryInvalidatesPreviousRepositoryContext() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let committedRepository = root.appendingPathComponent("committed", isDirectory: true)
        let unbornRepository = root.appendingPathComponent("unborn", isDirectory: true)
        try FileManager.default.createDirectory(
            at: committedRepository,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: unbornRepository,
            withIntermediateDirectories: true
        )
        try initializeGitRepository(at: committedRepository)
        try runGit(["init", "-q"], at: unbornRepository)
        defer { try? FileManager.default.removeItem(at: root) }

        let previousContext = try XCTUnwrap(GitDetect.context(at: committedRepository.path))
        guard case .observed(let unbornContext) = GitDetect.observe(at: unbornRepository.path)
        else { return XCTFail("Expected an observed unborn repository") }
        XCTAssertNil(unbornContext.identity.head)
        XCTAssertEqual(
            URL(fileURLWithPath: unbornContext.identity.repositoryRoot).resolvingSymlinksInPath(),
            unbornRepository.resolvingSymlinksInPath()
        )

        let workspace = WorkspaceState(title: "context", cwd: committedRepository.path)
        let pullRequest = PRInfo(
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
        XCTAssertTrue(workspace.updateGitContext(previousContext))
        XCTAssertTrue(workspace.applyPullRequestInfo(pullRequest, for: previousContext))
        workspace.diffStats = "1 file changed"
        let observation = try XCTUnwrap(
            workspace.beginGitContextObservation(at: unbornRepository.path)
        )

        XCTAssertEqual(
            workspace.applyGitContextObservation(
                .observed(unbornContext),
                observation: observation
            ),
            .changed
        )
        XCTAssertEqual(workspace.gitContext, unbornContext)
        XCTAssertNil(workspace.prInfo)
        XCTAssertNil(workspace.diffStats)
    }

    func testAuthoritativeNonGitHubPushRemoteClearsCachedPullRequest() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try initializeGitRepository(at: directory)
        defer { try? FileManager.default.removeItem(at: directory) }

        let initial = try XCTUnwrap(GitDetect.context(at: directory.path))
        let branch = initial.branch
        try runGit(["remote", "add", "origin", "git@github.com:owner/repo.git"], at: directory)
        try runGit(["update-ref", "refs/remotes/origin/\(branch)", "HEAD"], at: directory)
        try runGit(["branch", "--set-upstream-to=origin/\(branch)"], at: directory)
        let repositoryContext = try XCTUnwrap(GitDetect.context(at: directory.path))
        XCTAssertEqual(
            repositoryContext.upstreamRepository,
            GitHubRepository(owner: "owner", name: "repo")
        )

        let workspace = WorkspaceState(title: "context", cwd: directory.path)
        let pullRequest = PRInfo(
            number: 42,
            state: .open,
            isDraft: false,
            ciStatus: nil,
            checks: [],
            reviewDecision: nil,
            mergeable: nil,
            url: "https://github.com/owner/repo/pull/42",
            additions: nil,
            deletions: nil,
            changedFiles: nil
        )
        XCTAssertTrue(workspace.updateGitContext(repositoryContext))
        XCTAssertTrue(workspace.applyPullRequestInfo(pullRequest, for: repositoryContext))

        try runGit(
            ["remote", "set-url", "--push", "origin", directory.path],
            at: directory
        )
        let absentContext = try XCTUnwrap(GitDetect.context(at: directory.path))
        XCTAssertEqual(absentContext.upstreamRepositoryObservation, .absent)

        XCTAssertTrue(workspace.updateGitContext(absentContext))
        XCTAssertNil(workspace.prInfo)
    }

    func testPullRequestIdentityPrefersConfiguredPushRemote() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try initializeGitRepository(at: directory)
        defer { try? FileManager.default.removeItem(at: directory) }

        let branch = try XCTUnwrap(GitDetect.context(at: directory.path)).branch
        try runGit(
            ["remote", "add", "company", "git@github.com:company/repo.git"],
            at: directory
        )
        try runGit(
            ["update-ref", "refs/remotes/company/\(branch)", "HEAD"],
            at: directory
        )
        try runGit(
            ["branch", "--set-upstream-to=company/\(branch)"],
            at: directory
        )
        try runGit(
            ["remote", "add", "fork", "git@github.com:developer/repo.git"],
            at: directory
        )
        try runGit(["config", "branch.\(branch).pushRemote", "fork"], at: directory)

        XCTAssertEqual(
            try XCTUnwrap(GitDetect.context(at: directory.path)).upstreamRepository,
            GitHubRepository(owner: "developer", name: "repo")
        )
    }

    func testHungGitObservationTimesOutAndAllowsRetry() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try initializeGitRepository(at: directory)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fakeGit = directory.appendingPathComponent("hung-git")
        let script = #"""
        #!/bin/sh
        trap '' TERM
        while :; do :; done
        """#
        try script.write(to: fakeGit, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: fakeGit.path
        )
        let context = try XCTUnwrap(GitDetect.context(at: directory.path))
        let workspace = WorkspaceState(title: "context", cwd: directory.path)
        XCTAssertTrue(workspace.updateGitContext(context))

        let startedAt = Date()
        let failure = GitDetect.observe(
            at: directory.path,
            gitPath: fakeGit.path,
            timeout: 0.1
        )
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 2)
        XCTAssertEqual(failure, .failure)

        let failedObservation = try XCTUnwrap(
            workspace.beginGitContextObservation(at: directory.path)
        )
        XCTAssertEqual(
            workspace.applyGitContextObservation(
                failure,
                observation: failedObservation
            ),
            .unchanged
        )
        let retryObservation = try XCTUnwrap(
            workspace.beginGitContextObservation(at: directory.path)
        )
        XCTAssertEqual(
            workspace.applyGitContextObservation(
                GitDetect.observe(at: directory.path),
                observation: retryObservation
            ),
            .unchanged
        )
        XCTAssertEqual(workspace.gitContext, context)
    }

    func testInaccessibleFocusedEditorDiffFailurePreservesCachedStats() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try initializeGitRepository(at: directory)
        defer { try? FileManager.default.removeItem(at: directory) }

        let workspace = WorkspaceState(title: "context", cwd: directory.path)
        let context = try XCTUnwrap(GitDetect.context(at: directory.path))
        XCTAssertTrue(workspace.updateGitContext(context))
        workspace.diffStats = "1 file changed"

        let inaccessibleEditorRoot = directory.appendingPathComponent(
            "missing-editor-root",
            isDirectory: true
        )
        workspace.addEditorColumn(workspaceCwd: inaccessibleEditorRoot.path)
        let observation = try XCTUnwrap(workspace.beginDiffStatsObservation(
            at: workspace.focusedWorkingDirectory,
            for: context
        ))
        let result = PRDetect.diffStats(cwd: inaccessibleEditorRoot.path)

        XCTAssertEqual(result, .failure)
        XCTAssertFalse(workspace.applyDiffStatsObservation(result, observation: observation))
        XCTAssertEqual(workspace.diffStats, "1 file changed")
    }

    func testSuccessfulCleanDiffClearsCachedStats() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try initializeGitRepository(at: directory)
        defer { try? FileManager.default.removeItem(at: directory) }

        let workspace = WorkspaceState(title: "context", cwd: directory.path)
        workspace.addEditorColumn(workspaceCwd: directory.path)
        let context = try XCTUnwrap(GitDetect.context(at: directory.path))
        XCTAssertTrue(workspace.updateGitContext(context))
        workspace.diffStats = "1 file changed"
        let observation = try XCTUnwrap(workspace.beginDiffStatsObservation(
            at: workspace.focusedWorkingDirectory,
            for: context
        ))
        let result = PRDetect.diffStats(cwd: directory.path)

        XCTAssertEqual(result, .observed(context: context, stats: nil))
        let editorRoot = directory.appendingPathComponent("editor", isDirectory: true)
        try FileManager.default.createDirectory(at: editorRoot, withIntermediateDirectories: true)
        workspace.addEditorColumn(workspaceCwd: editorRoot.path)
        XCTAssertFalse(workspace.applyDiffStatsObservation(result, observation: observation))
        XCTAssertEqual(workspace.diffStats, "1 file changed")

        workspace.focusedIndex = 1
        let currentObservation = try XCTUnwrap(workspace.beginDiffStatsObservation(
            at: workspace.focusedWorkingDirectory,
            for: context
        ))
        XCTAssertTrue(workspace.applyDiffStatsObservation(
            result,
            observation: currentObservation
        ))
        XCTAssertNil(workspace.diffStats)
    }

    func testNonRepositoryDiffIsConfirmedNotApplicable() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        XCTAssertEqual(PRDetect.diffStats(cwd: directory.path), .notApplicable)
    }

    func testDiffFromStaleGitIdentityPreservesCachedStats() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try initializeGitRepository(at: directory)
        defer { try? FileManager.default.removeItem(at: directory) }

        let workspace = WorkspaceState(title: "context", cwd: directory.path)
        let currentContext = try XCTUnwrap(GitDetect.context(at: directory.path))
        let staleContext = GitContext(
            branch: currentContext.branch,
            identity: GitIdentity(
                repositoryRoot: currentContext.identity.repositoryRoot,
                head: "stale-head",
                isDirty: currentContext.identity.isDirty
            ),
            upstreamRepository: currentContext.upstreamRepository
        )
        XCTAssertTrue(workspace.updateGitContext(staleContext))
        workspace.diffStats = "1 file changed"
        let observation = try XCTUnwrap(workspace.beginDiffStatsObservation(
            at: workspace.focusedWorkingDirectory,
            for: staleContext
        ))

        XCTAssertFalse(workspace.applyDiffStatsObservation(
            PRDetect.diffStats(cwd: directory.path),
            observation: observation
        ))
        XCTAssertEqual(workspace.diffStats, "1 file changed")
    }

    func testUpstreamReassignmentInvalidatesCachedAndInFlightPullRequest() throws {
        let workspace = WorkspaceState(title: "context", cwd: "/tmp")
        let identity = GitIdentity(repositoryRoot: "/repo", head: "head-a")
        let original = GitContext(
            branch: "feature/task",
            identity: identity,
            upstreamRepository: GitHubRepository(owner: "owner", name: "repo")
        )
        let reassigned = GitContext(
            branch: "feature/task",
            identity: identity,
            upstreamRepository: GitHubRepository(
                host: "ghe.example.com",
                owner: "owner",
                name: "repo"
            )
        )
        let pullRequest = PRInfo(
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

        XCTAssertTrue(workspace.updateGitContext(original))
        XCTAssertTrue(workspace.applyPullRequestInfo(pullRequest, for: original))
        let staleObservation = try XCTUnwrap(
            workspace.beginPullRequestObservation(for: original)
        )

        XCTAssertTrue(workspace.updateGitContext(reassigned))
        XCTAssertNil(workspace.prInfo)
        XCTAssertFalse(workspace.applyPullRequestInfo(
            pullRequest,
            for: original,
            observation: staleObservation
        ))
        XCTAssertNotNil(workspace.beginPullRequestObservation(for: reassigned))
    }

    func testUnknownUpstreamPreservesLastKnownPullRequestIdentity() throws {
        let workspace = WorkspaceState(title: "context", cwd: "/tmp")
        let upstream = GitHubRepository(owner: "owner", name: "repo")
        let originalIdentity = GitIdentity(repositoryRoot: "/repo", head: "head-a")
        let original = GitContext(
            branch: "feature/task",
            identity: originalIdentity,
            upstreamRepository: upstream
        )
        let unknownUpstream = GitContext(
            branch: "feature/task",
            identity: originalIdentity,
            upstreamRepositoryObservation: .failure
        )
        let pullRequest = makePullRequest()

        XCTAssertTrue(workspace.updateGitContext(original))
        XCTAssertTrue(workspace.applyPullRequestInfo(pullRequest, for: original))
        let pullRequestObservation = try XCTUnwrap(
            workspace.beginPullRequestObservation(for: original)
        )
        let unknownObservation = try XCTUnwrap(
            workspace.beginGitContextObservation(at: "/repo")
        )

        XCTAssertEqual(
            workspace.applyGitContextObservation(
                .observed(unknownUpstream),
                observation: unknownObservation
            ),
            .unchanged
        )
        XCTAssertEqual(workspace.gitContext, original)
        XCTAssertEqual(workspace.prInfo, pullRequest)
        XCTAssertTrue(workspace.isCurrentPullRequestObservation(
            pullRequestObservation,
            for: original
        ))

        let changedHead = GitContext(
            branch: "feature/task",
            identity: GitIdentity(repositoryRoot: "/repo", head: "head-b"),
            upstreamRepositoryObservation: .failure
        )
        let changedHeadObservation = try XCTUnwrap(
            workspace.beginGitContextObservation(at: "/repo")
        )
        XCTAssertEqual(
            workspace.applyGitContextObservation(
                .observed(changedHead),
                observation: changedHeadObservation
            ),
            .changed
        )
        let retainedIdentity = try XCTUnwrap(workspace.gitContext)
        XCTAssertEqual(retainedIdentity.upstreamRepository, upstream)
        XCTAssertNil(workspace.prInfo)
        XCTAssertTrue(workspace.applyPullRequestInfo(pullRequest, for: retainedIdentity))

        let confirmedReassignment = GitContext(
            branch: "feature/task",
            identity: retainedIdentity.identity,
            upstreamRepository: GitHubRepository(
                host: "ghe.example.com",
                owner: "owner",
                name: "repo"
            )
        )
        let reassignmentObservation = try XCTUnwrap(
            workspace.beginGitContextObservation(at: "/repo")
        )
        XCTAssertEqual(
            workspace.applyGitContextObservation(
                .observed(confirmedReassignment),
                observation: reassignmentObservation
            ),
            .changed
        )
        XCTAssertEqual(workspace.gitContext, confirmedReassignment)
        XCTAssertNil(workspace.prInfo)
    }

    func testWorkspaceContextShortcutsIgnoreOtherWindows() {
        let panel = NSObject()
        let otherWindow = NSObject()

        XCTAssertEqual(
            WorkspaceContextPanel.shortcutAction(
                keyCode: 0x35,
                modifierFlags: [],
                eventWindow: panel,
                panel: panel
            ),
            .cancel
        )
        XCTAssertNil(WorkspaceContextPanel.shortcutAction(
            keyCode: 0x35,
            modifierFlags: [],
            eventWindow: otherWindow,
            panel: panel
        ))
        XCTAssertEqual(
            WorkspaceContextPanel.shortcutAction(
                keyCode: 0x24,
                modifierFlags: .command,
                eventWindow: panel,
                panel: panel
            ),
            .save
        )
        XCTAssertNil(WorkspaceContextPanel.shortcutAction(
            keyCode: 0x24,
            modifierFlags: .command,
            eventWindow: otherWindow,
            panel: panel
        ))
    }

    func testContextTextNormalizationDropsBlankOptionalRows() {
        XCTAssertNil(WorkspaceState.normalizedContextText(" \n "))
        XCTAssertEqual(WorkspaceState.normalizedContextText("  Ship it  "), "Ship it")
    }

    private func render(_ workspace: WorkspaceInfo) -> SidebarWorkspaceCardRenderResult {
        SidebarWorkspaceCardRenderer(workspace: workspace, sidebarWidth: 260, yOffset: 400).render()
    }

    private func height(_ workspace: WorkspaceInfo) -> CGFloat {
        SidebarExpandedMetrics.workspaceHeight(for: workspace, sidebarWidth: 260)
    }

    func testPurposeHasItsOwnLineAndTheTitleKeepsTheFullContext() throws {
        let workspace = makeWorkspaceInfo(
            purpose: "Explain why this exists",
            summary: "Persistence is complete"
        )
        XCTAssertEqual(height(workspace) - height(makeWorkspaceInfo()), SidebarExpandedMetrics.statusRowHeight)

        let labels = render(workspace).views.compactMap { $0 as? NSTextField }
        let title = try XCTUnwrap(labels.first { $0.stringValue == "context" })
        XCTAssertEqual(
            title.toolTip,
            "context\nPhase: Active\nPurpose: Explain why this exists\nLast: Persistence is complete\nNo activity yet"
        )
        XCTAssertTrue(labels.contains { $0.stringValue == "Explain why this exists" })
    }

    /// A sub-task's row names the task it is under: its title's tooltip
    /// and VoiceOver.
    func testASubtaskNamesItsParent() throws {
        var workspace = makeWorkspaceInfo()
        workspace.parentTitle = "Parent task"
        let labels = render(workspace).views.compactMap { $0 as? NSTextField }
        let title = try XCTUnwrap(labels.first { $0.stringValue == "context" })
        XCTAssertEqual(title.toolTip, "context\nSub-task of “Parent task”\nPhase: Active\nNo activity yet")
        XCTAssertEqual(title.accessibilityLabel(), "context, Sub-task of “Parent task”")
    }

    /// The blocker is the status line's, in grey (amber is the user's, red
    /// what broke); the selected row prints the next step under it. The
    /// title's tooltip has both, whole.
    func testSidebarContextRowSaysTheBlockerOnItsStatusLine() throws {
        let workspace = makeWorkspaceInfo(
            nextStep: "Retry the deployment",
            blocker: "Waiting for API access"
        )
        let labels = render(workspace).views.compactMap { $0 as? NSTextField }
        let status = try XCTUnwrap(labels.first { $0.stringValue == "Blocked · Waiting for API access" })
        XCTAssertEqual(
            status.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor,
            Theme.Color.textSecondary
        )
        XCTAssertTrue(labels.contains { $0.stringValue.hasPrefix("Next") && $0.stringValue.hasSuffix("Retry the deployment") })
        XCTAssertEqual(
            height(workspace) - height(makeWorkspaceInfo()),
            SidebarExpandedMetrics.actionBlockHeight([.next("Retry the deployment")], width: 224, textWidth: 208)
                + status.frame.height - SidebarExpandedMetrics.statusRowHeight
        )
        let title = try XCTUnwrap(labels.first { $0.stringValue == "context" })
        XCTAssertTrue(title.toolTip?.contains("Blocker: Waiting for API access\nNext: Retry the deployment") == true)
    }

    func testSelectedRowShowsItsNextStepOnceBelowTheChip() throws {
        let workspace = makeWorkspaceInfo(nextStep: "Retry the deployment")
        let labels = render(workspace).views.compactMap { $0 as? NSTextField }

        XCTAssertEqual(labels.filter { $0.stringValue.hasSuffix("Retry the deployment") }.count, 1)
        XCTAssertGreaterThan(height(workspace), height(makeWorkspaceInfo()))
    }

    /// The next step under the status line is the selected card's.
    func testNextStepShowsOnTheSelectedCardOnly() {
        let other = WorkspaceInfo(
            id: "other", index: 1, title: "other", profileID: WorkspaceProfile.defaultID, isInactive: false,
            columnCount: 0, focusedColumn: 0, gitBranch: nil, notification: nil, isActive: false, columns: [],
            prInfo: nil, diffStats: nil, purpose: nil, nextStep: "Retry the deployment", blocker: nil, phase: .active,
            lastSummary: nil, lastActivityAt: nil
        )
        XCTAssertEqual(other.cardActions, [])
    }

    func testSidebarContextRowIsOmittedWhenActionFieldsAreBlank() {
        let workspace = makeWorkspaceInfo(nextStep: "  ", blocker: "\n")
        let labels = render(workspace).views.compactMap { ($0 as? NSTextField)?.stringValue }

        XCTAssertFalse(labels.contains { $0.hasPrefix("Blocker:") || $0.hasPrefix("Next") })
        XCTAssertEqual(height(workspace), height(makeWorkspaceInfo()))
    }
}

// MARK: - The repository reader against git

extension WorkspaceContextTests {
    /// In a linked worktree (a `.git` file) the reader finds the branch,
    /// the push remote and the changes git does, from a subfolder too.
    func testTheReaderAnswersAsGitInALinkedWorktree() throws {
        let root = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let main = try makeRepository(root, "main")
        try runGit(["remote", "add", "origin", "git@github.com:owner/repo.git"], at: main)
        try runGit(["remote", "add", "fork", "https://github.com/developer/repo.git"], at: main)
        let worktree = root.appendingPathComponent("task", isDirectory: true)
        try runGit(["worktree", "add", "-q", "-b", "feature/task", worktree.path], at: main)
        try runGit(["config", "branch.feature/task.remote", "origin"], at: main)
        try runGit(["config", "branch.feature/task.pushRemote", "fork"], at: main)

        let clean = try observedAsGitSays(worktree)
        XCTAssertEqual(clean.branch, "feature/task")
        XCTAssertEqual(clean.upstreamRepository, GitHubRepository(owner: "developer", name: "repo"))
        XCTAssertFalse(clean.identity.isDirty)

        try "new\n".write(to: worktree.appendingPathComponent("untracked.txt"), atomically: true, encoding: .utf8)
        let folder = worktree.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dirty = try observedAsGitSays(folder)
        XCTAssertTrue(dirty.identity.isDirty)
        XCTAssertEqual(dirty.identity.repositoryRoot, clean.identity.repositoryRoot)
    }

    /// A bare repository has no work tree, and a worktree of one reads its
    /// branch from it: the reader leaves both to git.
    func testTheReaderLeavesABareRepositoryToGit() throws {
        let root = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let main = try makeRepository(root, "main")
        let bare = root.appendingPathComponent("bare.git", isDirectory: true)
        try runGit(["clone", "-q", "--bare", main.path, bare.path], at: root)
        XCTAssertEqual(GitDetect.observe(at: bare.path), gitAlone(bare))

        let worktree = root.appendingPathComponent("topic", isDirectory: true)
        try runGit(["worktree", "add", "-q", "-b", "topic", worktree.path], at: bare)
        XCTAssertEqual(try observedAsGitSays(worktree).branch, "topic")
    }

    /// GIT_DIR names another repository than the folder's: git reads that
    /// one, its branch and its push remote.
    func testTheReaderLeavesGitDirInTheEnvironmentToGit() throws {
        let root = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeRepository(root, "folder")
        let named = try makeRepository(root, "named")
        try runGit(["checkout", "-q", "-b", "named-branch"], at: named)
        try runGit(["remote", "add", "origin", "git@github.com:owner/named.git"], at: named)
        try runGit(["config", "branch.named-branch.remote", "origin"], at: named)

        setenv("GIT_DIR", named.appendingPathComponent(".git").path, 1)
        defer { unsetenv("GIT_DIR") }
        let context = try observedAsGitSays(folder)
        XCTAssertEqual(context.branch, "named-branch")
        XCTAssertEqual(context.upstreamRepository, GitHubRepository(owner: "owner", name: "named"))
    }

    /// A config that includes another file: git reads it, and a change in
    /// the included file alone is seen too.
    func testTheReaderLeavesAnIncludeToGit() throws {
        let root = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try makeRepository(root, "repository")
        let branch = try observedAsGitSays(repository).branch
        try runGit(["remote", "add", "origin", "https://example.test/owner/plain.git"], at: repository)
        try runGit(["config", "branch.\(branch).remote", "origin"], at: repository)
        let included = repository.appendingPathComponent(".git/included.config")
        try "[remote \"origin\"]\n\tpushurl = git@github.com:owner/included.git\n".write(to: included, atomically: true, encoding: .utf8)
        try runGit(["config", "include.path", "included.config"], at: repository)
        XCTAssertEqual(try observedAsGitSays(repository).upstreamRepository, GitHubRepository(owner: "owner", name: "included"))

        try "[remote \"origin\"]\n\tpushurl = git@github.com:owner/changed-include.git\n".write(to: included, atomically: true, encoding: .utf8)
        XCTAssertEqual(try observedAsGitSays(repository).upstreamRepository, GitHubRepository(owner: "owner", name: "changed-include"))
    }

    /// What the reader doesn't read itself goes to git: a rewritten URL, a
    /// value continued on the next line, a branch named like a tag, a
    /// worktree's own config. What it reads (a push default, a push URL, a
    /// detached or unborn HEAD) says what git says.
    func testTheReaderLeavesUnusualRepositoriesToGit() throws {
        let root = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        let rewritten = try makeRepository(root, "rewritten")
        try runGit(["config", "url.https://github.com/.insteadOf", "gh:"], at: rewritten)
        try pushes(rewritten, to: "gh:owner/rewritten")
        XCTAssertEqual(try observedAsGitSays(rewritten).upstreamRepository, GitHubRepository(owner: "owner", name: "rewritten"))

        let continued = try makeRepository(root, "continued")
        try pushes(continued, to: "https://example.test/none.git")
        let config = try FileHandle(forWritingTo: continued.appendingPathComponent(".git/config"))
        try config.seekToEnd()
        try config.write(contentsOf: Data("[remote \"origin\"]\n\tpushurl = git@github.com:owner/\\\ncontinued.git\n".utf8))
        try config.close()
        XCTAssertEqual(try observedAsGitSays(continued).upstreamRepository, GitHubRepository(owner: "owner", name: "continued"))

        let tagged = try makeRepository(root, "tagged")
        try runGit(["tag", "same"], at: tagged)
        try runGit(["checkout", "-q", "-b", "same"], at: tagged)
        try pushes(tagged, to: "git@github.com:owner/tagged.git")
        XCTAssertEqual(try observedAsGitSays(tagged).branch, "heads/same", "git's short name beside a tag of the same name")

        let shared = try makeRepository(root, "shared")
        try runGit(["remote", "add", "origin", "git@github.com:owner/shared.git"], at: shared)
        try runGit(["remote", "add", "own", "git@github.com:owner/own.git"], at: shared)
        let own = root.appendingPathComponent("own", isDirectory: true)
        try runGit(["worktree", "add", "-q", "-b", "own-branch", own.path], at: shared)
        try runGit(["config", "extensions.worktreeConfig", "true"], at: shared)
        try runGit(["config", "--worktree", "branch.own-branch.pushRemote", "own"], at: own)
        try runGit(["config", "branch.own-branch.remote", "origin"], at: shared)
        XCTAssertEqual(try observedAsGitSays(own).upstreamRepository, GitHubRepository(owner: "owner", name: "own"))

        let plain = try makeRepository(root, "plain")
        try runGit(["remote", "add", "origin", "git@github.com:owner/origin.git"], at: plain)
        try runGit(["remote", "add", "fork", "git@github.com:owner/fork.git"], at: plain)
        try runGit(["config", "remote.fork.pushurl", "git@github.com:owner/fork-push.git"], at: plain)
        try runGit(["config", "remote.pushDefault", "fork"], at: plain)
        let branch = try observedAsGitSays(plain).branch
        try runGit(["config", "branch.\(branch).remote", "origin"], at: plain)
        XCTAssertEqual(try observedAsGitSays(plain).upstreamRepository, GitHubRepository(owner: "owner", name: "fork-push"))
        try runGit(["checkout", "-q", "--detach"], at: plain)
        XCTAssertEqual(try observedAsGitSays(plain).branch, "HEAD")

        let unborn = root.appendingPathComponent("unborn", isDirectory: true)
        try FileManager.default.createDirectory(at: unborn, withIntermediateDirectories: true)
        try runGit(["init", "-q"], at: unborn)
        XCTAssertNil(try observedAsGitSays(unborn).identity.head)
    }

    /// git shortens a branch to `heads/<name>` beside a ref of the same
    /// name wherever that ref is kept: packed, or in a reftable. A section
    /// spelled the old way (`[branch.name]`) is git's to read too.
    func testTheReaderLeavesPackedAndReftableNamesAndOldSectionsToGit() throws {
        let root = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        let packed = try makeRepository(root, "packed")
        try runGit(["tag", "same"], at: packed)
        try runGit(["pack-refs", "--all"], at: packed)
        try runGit(["checkout", "-q", "-b", "same"], at: packed)
        XCTAssertEqual(try observedAsGitSays(packed).branch, "heads/same")

        let reftable = root.appendingPathComponent("reftable", isDirectory: true)
        try FileManager.default.createDirectory(at: reftable, withIntermediateDirectories: true)
        try runGit(["init", "-q", "--ref-format=reftable"], at: reftable)
        try runGit(["-c", "user.name=Nirux Tests", "-c", "user.email=nirux@example.test", "commit", "-q", "--allow-empty", "-m", "initial"], at: reftable)
        try runGit(["tag", "same"], at: reftable)
        try runGit(["checkout", "-q", "-b", "same"], at: reftable)
        XCTAssertEqual(try observedAsGitSays(reftable).branch, "heads/same")

        let old = try makeRepository(root, "old")
        try runGit(["remote", "add", "origin", "git@github.com:owner/origin.git"], at: old)
        try runGit(["remote", "add", "fork", "git@github.com:owner/fork.git"], at: old)
        let branch = try observedAsGitSays(old).branch
        let config = try FileHandle(forWritingTo: old.appendingPathComponent(".git/config"))
        try config.seekToEnd()
        try config.write(contentsOf: Data("[branch.\(branch)]\n\tremote = origin\n\tpushRemote = fork\n".utf8))
        try config.close()
        XCTAssertEqual(try observedAsGitSays(old).upstreamRepository, GitHubRepository(owner: "owner", name: "fork"))
    }

    /// git finds the repository from the real folder: through a link into
    /// one, through a link in one repository into another, and past a
    /// `.git` folder that holds none.
    func testTheReaderFindsTheRepositoryGitFinds() throws {
        let root = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try makeRepository(root, "first")
        let second = try makeRepository(root, "second")
        try runGit(["checkout", "-q", "-b", "second-branch"], at: second)
        let inside = second.appendingPathComponent("inside", isDirectory: true)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)

        let outside = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: outside, withDestinationURL: inside)
        XCTAssertEqual(try observedAsGitSays(outside).branch, "second-branch")
        let across = first.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: across, withDestinationURL: inside)
        XCTAssertEqual(try observedAsGitSays(across).branch, "second-branch")

        let empty = first.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty.appendingPathComponent(".git"), withIntermediateDirectories: true)
        XCTAssertEqual(try observedAsGitSays(empty).identity.repositoryRoot, try observedAsGitSays(first).identity.repositoryRoot)
    }

    /// Configs written every way git reads them: the reader reads each as
    /// git does, or leaves it to git.
    func testTheReaderReadsOddConfigsAsGitDoes() throws {
        let root = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = "[remote \"origin\"]\n"
        let cases: [(name: String, config: String, pushesTo: String?)] = [
            ("one-line headers", "[branch \"%B\"] remote = up\n[remote \"up\"] url = git@github.com:owner/one-line.git\n", "one-line"),
            ("a remote default on its header's line",
             "[remote] pushDefault = fork\n[remote \"fork\"]\n\turl = git@github.com:owner/fork.git\n[branch \"%B\"]\n\tremote = origin\n"
                + origin + "\turl = git@github.com:owner/origin.git\n", "fork"),
            // git 2.46 and later reset the list there.
            ("an empty url", origin + "\turl = git@github.com:owner/reset.git\n\turl =\n\turl = git@github.com:owner/after.git\n", nil),
            ("a key with no =", origin + "\turl\n", nil),
            ("] and # in quotes", origin + "\turl = \"git@github.com:owner/quoted]#;.git\" # a comment ]\n", nil),
            ("tabs", "\t[branch\t\"%B\"]\n\t\tremote\t=\torigin\t\n" + origin + "\turl\t=\tgit@github.com:owner/tabs.git\t\n", "tabs"),
            ("a continued value", origin + "\turl = git@github.com:owner/\\\ncontinued.git\n", "continued"),
            ("several urls", origin + "\turl = git@github.com:owner/first.git\n\turl = git@github.com:owner/second.git\n", "first"),
            ("quotes before the value", origin + "\tpushurl = \"\" git@github.com:owner/after-quotes.git\n", "after-quotes"),
            ("lines ending in CR LF", origin.replacingOccurrences(of: "\n", with: "\r\n") + "\turl = git@github.com:owner/crlf.git\r\n", "crlf"),
            ("an escaped subsection", "[remote \"esc\\aped\"]\n\turl = git@github.com:owner/escaped.git\n[branch \"%B\"]\n\tremote = escaped\n", "escaped"),
            ("a lone carriage return", origin + "\turl = git@github.com:owner/cr.git\r[branch \"%B\"]\n\tremote = up\n", nil),
            ("a bad line", "[remote \"origin\"\n\turl = git@github.com:owner/bad.git\n", nil),
            ("a key before any section", "remote = origin\n", nil),
        ]
        for (index, (name, config, pushesTo)) in cases.enumerated() {
            let repository = try makeRepository(root, "case-\(index)")
            let branch = try observedAsGitSays(repository).branch
            let file = repository.appendingPathComponent(".git/config")
            let original = try String(contentsOf: file, encoding: .utf8)
            let pushes = config.contains("[branch") ? "" : "[branch \"\(branch)\"]\n\tremote = origin\n"
            try (config.replacingOccurrences(of: "%B", with: branch) + "\n" + pushes + original).write(to: file, atomically: true, encoding: .utf8)
            let read = GitDetect.observe(at: repository.path)
            XCTAssertEqual(read, gitAlone(repository), name)
            if let pushesTo, case .observed(let context) = read {
                XCTAssertEqual(context.upstreamRepository, GitHubRepository(owner: "owner", name: pushesTo), name)
            } else if pushesTo != nil {
                XCTFail("\(name): \(read)")
            }
        }
    }

    /// A config that is a link, and a file a worktree's config includes:
    /// git's answer follows a change in either.
    func testTheReaderSeesLinkedAndIncludedConfigsChange() throws {
        let root = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let linked = try makeRepository(root, "linked")
        let branch = try observedAsGitSays(linked).branch
        let config = linked.appendingPathComponent(".git/config")
        let original = try String(contentsOf: config, encoding: .utf8)
        let target = root.appendingPathComponent("linked.config")
        func pushes(to name: String) throws {
            try (original + "[branch \"\(branch)\"]\n\tremote = origin\n[remote \"origin\"]\n\turl = git@github.com:owner/\(name).git\n")
                .write(to: target, atomically: true, encoding: .utf8)
        }
        try pushes(to: "first")
        try FileManager.default.removeItem(at: config)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: target)
        XCTAssertEqual(try observedAsGitSays(linked).upstreamRepository, GitHubRepository(owner: "owner", name: "first"))
        try pushes(to: "second")
        XCTAssertEqual(try observedAsGitSays(linked).upstreamRepository, GitHubRepository(owner: "owner", name: "second"))

        let shared = try makeRepository(root, "shared")
        try runGit(["remote", "add", "one", "git@github.com:owner/one.git"], at: shared)
        try runGit(["remote", "add", "two", "git@github.com:owner/two.git"], at: shared)
        let own = root.appendingPathComponent("own", isDirectory: true)
        try runGit(["worktree", "add", "-q", "-b", "own-branch", own.path], at: shared)
        try runGit(["config", "extensions.worktreeConfig", "true"], at: shared)
        let included = root.appendingPathComponent("included.config")
        try "[branch \"own-branch\"]\n\tpushRemote = one\n".write(to: included, atomically: true, encoding: .utf8)
        try runGit(["config", "--worktree", "include.path", included.path], at: own)
        XCTAssertEqual(try observedAsGitSays(own).upstreamRepository, GitHubRepository(owner: "owner", name: "one"))
        try "[branch \"own-branch\"]\n\tpushRemote = two\n".write(to: included, atomically: true, encoding: .utf8)
        XCTAssertEqual(try observedAsGitSays(own).upstreamRepository, GitHubRepository(owner: "owner", name: "two"))
    }

    /// A config outside the repository is checked again once it changes,
    /// through a link too.
    func testAConfigIsCheckedAgainOnceItChanges() throws {
        let root = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target.config")
        let link = root.appendingPathComponent("gitconfig")
        try "[user]\n\tname = Test\n".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        for path in [target.path, link.path] {
            XCTAssertTrue(GitDetect.configCheck(at: path).simple, path)
        }
        try "[remote \"origin\"]\n\turl = git@github.com:owner/repo.git\n".write(to: target, atomically: true, encoding: .utf8)
        for path in [target.path, link.path] {
            XCTAssertFalse(GitDetect.configCheck(at: path).simple, path)
        }
        try "[include]\n\tpath = other.config\n".write(to: target, atomically: true, encoding: .utf8)
        for path in [target.path, link.path] {
            XCTAssertTrue(GitDetect.configCheck(at: path).includesFiles, path)
        }
    }

    /// HEAD on a tag or a remote branch, a branch named in bytes that
    /// aren't UTF-8, a packed tag beyond what the reader reads: git's answer.
    func testTheReaderLeavesOddHeadsToGit() throws {
        let root = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let elsewhere = try makeRepository(root, "elsewhere")
        try runGit(["tag", "v1"], at: elsewhere)
        try runGit(["update-ref", "refs/remotes/origin/main", "HEAD"], at: elsewhere)
        try runGit(["symbolic-ref", "HEAD", "refs/tags/v1"], at: elsewhere)
        XCTAssertEqual(try observedAsGitSays(elsewhere).branch, "v1")
        try runGit(["symbolic-ref", "HEAD", "refs/remotes/origin/main"], at: elsewhere)
        XCTAssertEqual(try observedAsGitSays(elsewhere).branch, "origin/main")

        let bytes = try makeRepository(root, "bytes")
        try Data("ref: refs/heads/caf".utf8 + [0xFF] + Data("\n".utf8)).write(to: bytes.appendingPathComponent(".git/HEAD"))
        XCTAssertEqual(GitDetect.observe(at: bytes.path), gitAlone(bytes))
        XCTAssertEqual(gitAlone(bytes), .failure)

        let packed = try makeRepository(root, "packed")
        let head = try XCTUnwrap(try observedAsGitSays(packed).identity.head)
        var refs = "# pack-refs with: peeled fully-peeled sorted \n"
        for index in 0..<140_000 { refs += head + " refs/tags/filler-" + String(format: "%07d", index) + "\n" }
        refs += head + " refs/tags/same\n"
        try refs.write(to: packed.appendingPathComponent(".git/packed-refs"), atomically: true, encoding: .utf8)
        XCTAssertGreaterThan(refs.utf8.count, 8 << 20)
        try runGit(["checkout", "-q", "-b", "same"], at: packed)
        XCTAssertEqual(try observedAsGitSays(packed).branch, "heads/same")
    }

    /// A pull request read answers the diff stats from the context when it
    /// saw no tracked change: that answer is as old as the context, so a
    /// tracked file changed since still gets its diff read.
    func testADiffAnsweredFromTheContextLeavesALaterChangeToRead() throws {
        let root = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try makeRepository(root, "repository")
        try "new\n".write(to: repository.appendingPathComponent("untracked.txt"), atomically: true, encoding: .utf8)
        let context = try observedAsGitSays(repository)
        XCTAssertTrue(context.identity.isDirty)
        XCTAssertFalse(context.identity.hasTrackedDiff)
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.gitRefresh = GitRefreshCoordinator(
                clock: { 1_000 }, makeWatcher: { _, _, _ in nil }, startObservation: { _, _, _ in true }, resolveLayout: { _, _ in }
            )
            shell.fetchPullRequest = { _, _, _, _, done in done(.failure) }
            let task = WorkspaceState(id: "task", title: "task", cwd: repository.path)
            shell.workspaceStore.appendWorkspace(task, activate: false)
            XCTAssertTrue(task.updateGitContext(context))
            let tiers: [(workspace: WorkspaceState, tier: GitRefreshTier)] = [(task, .background)]
            shell.gitRefresh.tick(tiers)

            try "edited\n".write(to: repository.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
            shell.gitRefresh.noteChange(.worktree, for: task)
            shell.refreshPRInfo(for: [task])
            // The next context read sees the change, in a context equal to the last.
            XCTAssertFalse(task.updateGitContext(try observedAsGitSays(repository)))
            shell.refreshDiffStats(for: shell.gitRefresh.diffStatsDue(tiers))
            XCTAssertTrue(waitUntil("the diff of the change") { task.diffStats?.contains("1 file changed") == true })
        }
    }

    /// The temporary folder is reached through a link (/var), as a
    /// symlinked project folder is.
    private func makeScratchFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func makeRepository(_ root: URL, _ name: String) throws -> URL {
        let directory = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try initializeGitRepository(at: directory)
        return directory
    }

    /// The current branch pushes to `url`, through origin.
    private func pushes(_ repository: URL, to url: String) throws {
        try runGit(["remote", "add", "origin", url], at: repository)
        let branch = try observedAsGitSays(repository).branch
        try runGit(["config", "branch.\(branch).remote", "origin"], at: repository)
    }

    /// git's answer alone: any git but /usr/bin/git leaves the reader out.
    private func gitAlone(_ directory: URL) -> GitContextDetectionResult {
        GitDetect.observe(at: directory.path, gitPath: "/usr/bin/../bin/git")
    }

    /// The reader's answer, which must be git's, its resolved root too.
    private func observedAsGitSays(_ directory: URL, file: StaticString = #filePath, line: UInt = #line) throws -> GitContext {
        let read = GitDetect.observe(at: directory.path)
        let byGit = gitAlone(directory)
        XCTAssertEqual(read, byGit, file: file, line: line)
        guard case .observed(let context) = read, case .observed(let gitContext) = byGit else {
            throw XCTSkip("not observed: \(read)")
        }
        XCTAssertEqual(context.identity.resolvedRepositoryRoot, gitContext.identity.resolvedRepositoryRoot, file: file, line: line)
        return context
    }
}
