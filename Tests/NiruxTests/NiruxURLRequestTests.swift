import XCTest
@testable import Nirux

final class NiruxURLRequestTests: XCTestCase {

    private func parse(_ string: String) -> NiruxURLRequest? {
        guard let url = URL(string: string) else {
            XCTFail("unparseable URL: \(string)")
            return nil
        }
        return NiruxURLRequest(url: url)
    }

    private func worktree(_ string: String) -> NiruxURLRequest.NewWorktree? {
        guard case .newWorktree(let request)? = parse(string)?.action else { return nil }
        return request
    }

    // MARK: - Routing

    func testNewWorkspaceParsesParameters() {
        let request = parse(
            "nirux://new-workspace?cwd=/Users/me/project&title=Demo&agent=codex&profile=p1&launch=abc"
        )
        XCTAssertEqual(request?.action, .newWorkspace(cwd: "/Users/me/project", title: "Demo", agent: .codex))
        XCTAssertEqual(request?.profileID, "p1")
        XCTAssertEqual(request?.launchID, "abc")
        XCTAssertEqual(parse("nirux://new-workspace?agent=agy")?.action, .newWorkspace(cwd: nil, title: nil, agent: .agy))
        // As the nirux command sends it: every byte of the folder encoded.
        XCTAssertEqual(
            parse("nirux://new-workspace?cwd=%2f%61%20%26%23%c3%a9")?.action, .newWorkspace(cwd: "/a &#é", title: nil, agent: nil)
        )
    }

    func testNewWorkspaceTreatsEmptyValuesAsMissing() {
        let request = parse("nirux://new-workspace?cwd=&title=&agent=nope&launch=")
        XCTAssertEqual(request?.action, .newWorkspace(cwd: nil, title: nil, agent: nil))
        XCTAssertNil(request?.launchID)
    }

    func testNewWorkspaceRejectsRelativeCwd() {
        XCTAssertNil(parse("nirux://new-workspace?cwd=project"))
    }

    func testProfileAliases() {
        XCTAssertEqual(parse("nirux://new-workspace?profileID=a")?.profileID, "a")
        XCTAssertEqual(parse("nirux://new-workspace?space=b")?.profileID, "b")
        XCTAssertNil(parse("nirux://new-workspace")?.profileID)
    }

    func testNewWorktreeParsesParameters() {
        let request = worktree(
            "nirux://new-worktree?branch=feat%2Fx&title=CSV%20export&repo=/Users/me/repo&agent=claude"
                + "&handover=%2Ftmp%2Fnirux-handover-claude-feat-x.md"
                + "&parentWorkspace=W&parentAgent=A"
        )
        XCTAssertEqual(request, NiruxURLRequest.NewWorktree(
            branch: "feat/x",
            title: "CSV export",
            repo: "/Users/me/repo",
            agent: .claude,
            handoverPath: "/tmp/nirux-handover-claude-feat-x.md",
            parentWorkspaceID: "W",
            parentAgentUUID: "A"
        ))
        XCTAssertEqual(request?.startsFromHead, false)
        // The title as the workspace gets it: cleaned, or none.
        XCTAssertEqual(worktree("nirux://new-worktree?branch=x&repo=/r&title=CSV%0A%20%20export%E2%80%AE")?.title, "CSV export")
        XCTAssertNil(worktree("nirux://new-worktree?branch=x&repo=/r&title=%20%20")?.title)
        // A stacked branch asks for the checkout's HEAD.
        XCTAssertEqual(worktree("nirux://new-worktree?branch=x&repo=/r&from=head")?.startsFromHead, true)
        XCTAssertEqual(worktree("nirux://new-worktree?branch=x&repo=/r&from=origin")?.startsFromHead, false)
    }

    func testNewWorktreeRequiresBranchAndAbsoluteRepo() {
        XCTAssertNil(parse("nirux://new-worktree?repo=/Users/me/repo"))
        XCTAssertNil(parse("nirux://new-worktree?branch=x"))
        XCTAssertNil(parse("nirux://new-worktree?branch=x&repo=relative/repo"))
        XCTAssertNotNil(parse("nirux://new-worktree?branch=x&repo=/Users/me/repo"))
    }

    func testHandoverSourceRules() {
        XCTAssertTrue(HandoverFile.isAllowedSourcePath("/tmp/nirux-handover-claude-x.md"))
        XCTAssertTrue(HandoverFile.isAllowedSourcePath("/private/tmp/nirux-handover-codex-Ab12Cd"))
        for rejected in [
            "/Users/me/.ssh/id_ed25519",
            "/tmp/notes.md",
            "/tmp/nirux-handover-",
            "/tmp/sub/nirux-handover-x.md",
            "/tmp/../Users/me/nirux-handover-x.md",
            "/tmp/./nirux-handover-x.md",
            "/var/tmp/nirux-handover-x.md",
            "tmp/nirux-handover-x.md",
            "/tmp/nirux-handover-x.md/"
        ] {
            XCTAssertFalse(HandoverFile.isAllowedSourcePath(rejected), rejected)
        }
    }

    func testDisallowedHandoverKeepsTheRequestButIsAnnounced() throws {
        let request = try XCTUnwrap(parse(
            "nirux://new-worktree?branch=x&repo=/r&agent=claude&handover=%2FUsers%2Fme%2F.ssh%2Fid_ed25519"
        ))
        XCTAssertEqual(worktree("nirux://new-worktree?branch=x&repo=/r&handover=/etc/hosts")?.handoverPath, "/etc/hosts")
        let text = try XCTUnwrap(request.confirmation(claudeMode: .auto, codexMode: .fullAuto))
        XCTAssertTrue(text.details.contains("/Users/me/.ssh/id_ed25519 — will be ignored"))
    }

    // MARK: - Gate

    func testActionsRunOnlyWithTheLaunchIDOtherwiseConfirm() throws {
        let expected = "abc123"
        for url in [
            "nirux://new-workspace?cwd=/tmp",
            "nirux://new-workspace",
            "nirux://new-worktree?branch=x&repo=/r"
        ] {
            let withID = try XCTUnwrap(parse(url + (url.contains("?") ? "&" : "?") + "launch=abc123"))
            XCTAssertEqual(withID.disposition(expectedLaunchID: expected), .perform, url)
            let wrongID = try XCTUnwrap(parse(url + (url.contains("?") ? "&" : "?") + "launch=abc124"))
            XCTAssertEqual(wrongID.disposition(expectedLaunchID: expected), .confirm, url)
            let noID = try XCTUnwrap(parse(url))
            XCTAssertEqual(noID.disposition(expectedLaunchID: expected), .confirm, url)
        }
    }

    func testFirstLaunchParameterWins() throws {
        let request = try XCTUnwrap(parse("nirux://new-workspace?launch=wrong&launch=abc123"))
        XCTAssertEqual(request.disposition(expectedLaunchID: "abc123"), .confirm)
    }

    func testOpenEditorNeedsTheLaunchIDOrAConfirmationToo() throws {
        let request = try XCTUnwrap(parse("nirux://open-editor?file=%2FUsers%2Fme%2F.ssh%2Fid_ed25519&line=1"))
        guard case .openEditor(let query, let target) = request.action else { return XCTFail("open-editor") }
        XCTAssertNil(target, "validated later, off the main actor")
        XCTAssertEqual(query.first { $0.name == "line" }?.value, "1")
        XCTAssertEqual(request.disposition(expectedLaunchID: "abc123"), .confirm)
        let withID = try XCTUnwrap(parse("nirux://open-editor?file=/tmp/a.swift&launch=abc123"))
        XCTAssertEqual(withID.disposition(expectedLaunchID: "abc123"), .perform)

        let text = request.confirmation(claudeMode: .auto, codexMode: .default)
        XCTAssertEqual(text.message, "Show a file in the Nirux editor?")
        XCTAssertTrue(text.details.contains("File: /Users/me/.ssh/id_ed25519"))
        XCTAssertNil(parse("nirux://open-editor?file=relative.swift"))
        XCTAssertNil(parse("nirux://open-editor?line=3"))
    }

    func testResolvingAnEditorRequestValidatesTheFile() throws {
        let request = try XCTUnwrap(parse("nirux://open-editor?file=/tmp/a.swift&line=4"))
        let target = OpenEditorRequest(
            queryItems: [URLQueryItem(name: "file", value: "/tmp/a.swift"), URLQueryItem(name: "line", value: "4")],
            canonicalize: { $0 },
            isOpenableFile: { _ in true }
        )
        let resolved = request.resolvingPaths(editorTarget: { _ in target })
        guard case .openEditor(_, let resolvedTarget)? = resolved?.action else { return XCTFail("open-editor") }
        XCTAssertEqual(resolvedTarget, target)
        XCTAssertNil(request.resolvingPaths(editorTarget: { _ in nil }))
    }

    // MARK: - Path resolution

    func testResolvingPathsUsesTheRealFolderAndRejectsMissingOnes() throws {
        let request = try XCTUnwrap(parse("nirux://new-workspace?cwd=/link/./x&launch=id"))
        let resolved = request.resolvingPaths(
            realPath: { $0 == "/link/./x" ? "/real/x" : nil },
            isDirectory: { $0 == "/real/x" }
        )
        XCTAssertEqual(resolved?.action, .newWorkspace(cwd: "/real/x", title: nil, agent: nil))
        XCTAssertEqual(resolved?.launchID, "id")

        XCTAssertNil(request.resolvingPaths(realPath: { _ in nil }, isDirectory: { _ in true }))
        XCTAssertNil(request.resolvingPaths(realPath: { $0 }, isDirectory: { _ in false }))

        let noCwd = try XCTUnwrap(parse("nirux://new-workspace"))
        XCTAssertEqual(noCwd.resolvingPaths(realPath: { _ in nil }, isDirectory: { _ in false }), noCwd)
    }

    func testResolvingPathsCollapsesPaddingOnTheRealFileSystem() throws {
        let base = try XCTUnwrap(FileManager.default.temporaryDirectory.path.realPath)
        let padded = base + String(repeating: "/.", count: 150)
        let request = try XCTUnwrap(parse("nirux://new-worktree?branch=x&repo=\(padded)"))
        guard case .newWorktree(let resolved)? = request.resolvingPaths()?.action else {
            return XCTFail("padded path should resolve")
        }
        XCTAssertEqual(resolved.repo, base)
        XCTAssertNil(try XCTUnwrap(parse("nirux://new-workspace?cwd=/nonexistent-\(UUID().uuidString)")).resolvingPaths())
    }

    func testUnknownHostOrSchemeIsRejected() {
        XCTAssertNil(parse("nirux://run?cmd=ls"))
        XCTAssertNil(parse("nirux:new-workspace"))
        XCTAssertNil(parse("https://new-workspace?cwd=/tmp"))
    }

    // MARK: - Launch ID

    func testLaunchIDValidation() {
        XCTAssertTrue(NiruxLaunchAuthorization.isValid("abc123", expected: "abc123"))
        XCTAssertFalse(NiruxLaunchAuthorization.isValid(nil, expected: "abc123"))
        XCTAssertFalse(NiruxLaunchAuthorization.isValid("", expected: "abc123"))
        XCTAssertFalse(NiruxLaunchAuthorization.isValid("abc12", expected: "abc123"))
        XCTAssertFalse(NiruxLaunchAuthorization.isValid("abc1234", expected: "abc123"))
        XCTAssertFalse(NiruxLaunchAuthorization.isValid("abc124", expected: "abc123"))
        XCTAssertFalse(NiruxLaunchAuthorization.isValid("", expected: ""))
    }

    func testLaunchIDIsRandomHex() {
        let launchID = NiruxLaunchAuthorization.launchID
        XCTAssertEqual(launchID.count, 64)
        XCTAssertTrue(launchID.allSatisfy(\.isHexDigit))
        XCTAssertTrue(NiruxLaunchAuthorization.isValid(launchID))
    }

    // MARK: - Confirmation

    func testWorkspaceConfirmationSpellsOutFolderAgentAndMode() throws {
        let request = try XCTUnwrap(parse("nirux://new-workspace?cwd=/Users/me/project&agent=claude&title=Demo"))
        let text = try XCTUnwrap(request.confirmation(claudeMode: .auto, codexMode: .fullAuto))
        XCTAssertEqual(text.message, "Open a new workspace and start an agent?")
        XCTAssertTrue(text.details.contains("Folder: /Users/me/project"))
        XCTAssertTrue(text.details.contains("Claude Code — \(ClaudeLaunchMode.auto.displayName)"))
        XCTAssertTrue(text.details.contains("Title: Demo"))
    }

    func testAntigravityConfirmationNamesItsMode() throws {
        let request = try XCTUnwrap(parse("nirux://new-workspace?agent=agy"))
        let text = request.confirmation(claudeMode: .default, codexMode: .default, agyMode: .bypassPermissions)
        XCTAssertTrue(text.details.contains("Antigravity — " + AgyLaunchMode.bypassPermissions.displayName))
    }

    func testWorkspaceConfirmationWithoutAgentSaysPlainShell() throws {
        let request = try XCTUnwrap(parse("nirux://new-workspace?cwd=/Users/me"))
        let text = try XCTUnwrap(request.confirmation(claudeMode: .auto, codexMode: .fullAuto))
        XCTAssertEqual(text.message, "Open a new workspace?")
        XCTAssertTrue(text.details.contains("Agent: none (plain shell)"))
    }

    func testWorktreeConfirmationSpellsOutRepoBranchModeAndHandover() throws {
        let request = try XCTUnwrap(parse(
            "nirux://new-worktree?branch=feat/x&title=CSV%20export&repo=/Users/me/repo&agent=codex"
                + "&handover=/tmp/nirux-handover-codex-feat-x.md"
        ))
        let text = try XCTUnwrap(request.confirmation(claudeMode: .default, codexMode: .fullAuto))
        XCTAssertEqual(text.message, "Create a worktree and start an agent?")
        XCTAssertTrue(text.details.contains("Repository: /Users/me/repo"))
        XCTAssertTrue(text.details.contains("Branch: feat/x\nTitle: CSV export\n"), text.details)
        XCTAssertTrue(text.details.contains("starts from origin’s base branch, fetched first"))
        XCTAssertTrue(try XCTUnwrap(parse("nirux://new-worktree?branch=x&repo=/r&from=head"))
            .confirmation(claudeMode: .default, codexMode: .default).details.contains("starts from this checkout’s HEAD"))
        XCTAssertTrue(text.details.contains("Codex — \(CodexLaunchMode.fullAuto.displayName)"))
        XCTAssertTrue(text.details.contains("Handover: /tmp/nirux-handover-codex-feat-x.md"))
    }

    func testConfirmationWordingDoesNotDependOnAFakeLaunchID() throws {
        let missing = try XCTUnwrap(parse("nirux://new-workspace?cwd=/tmp")?.confirmation(claudeMode: .auto, codexMode: .default))
        XCTAssertTrue(missing.details.contains("outdated Nirux skill"))
        XCTAssertTrue(missing.details.contains("Install Agent Skills"))
        XCTAssertTrue(missing.details.contains("web page"))
        let fake = try XCTUnwrap(parse("nirux://new-workspace?cwd=/tmp&launch=old")?
            .confirmation(claudeMode: .auto, codexMode: .default))
        XCTAssertEqual(fake, missing)
    }

    func testConfirmationWarnsThatGitRunsInTheFolder() throws {
        for url in ["nirux://new-workspace?cwd=/tmp", "nirux://new-worktree?branch=x&repo=/r"] {
            let text = try XCTUnwrap(parse(url)?.confirmation(claudeMode: .auto, codexMode: .default))
            XCTAssertTrue(text.details.contains("Nirux runs git in this folder"), url)
        }
    }

    func testConfirmedRequestsCannotLinkToAMissionOrPickASpace() throws {
        let request = try XCTUnwrap(parse(
            "nirux://new-worktree?branch=x&repo=/r&agent=claude&parentWorkspace=W&parentAgent=A&profile=p"
        ))
        let restricted = request.restrictedForConfirmation()
        guard case .newWorktree(let stripped) = restricted.action else {
            return XCTFail("still a worktree request")
        }
        XCTAssertNil(stripped.parentWorkspaceID)
        XCTAssertNil(stripped.parentAgentUUID)
        XCTAssertEqual(stripped.branch, "x")
        XCTAssertEqual(stripped.agent, .claude)
        XCTAssertNil(restricted.profileID)
        let workspace = try XCTUnwrap(parse("nirux://new-workspace?cwd=/tmp&profile=p"))
        XCTAssertNil(workspace.restrictedForConfirmation().profileID)
        XCTAssertEqual(workspace.restrictedForConfirmation().action, workspace.action)
    }

    func testConfirmedEditorRequestCannotSwitchWorkspace() throws {
        let request = try XCTUnwrap(parse("nirux://open-editor?file=/tmp/a.swift&workspace=W&line=2"))
        let target = OpenEditorRequest(
            queryItems: [URLQueryItem(name: "file", value: "/tmp/a.swift"), URLQueryItem(name: "workspace", value: "W")],
            canonicalize: { $0 },
            isOpenableFile: { _ in true }
        )
        XCTAssertEqual(target?.workspaceID, "W")
        let resolved = try XCTUnwrap(request.resolvingPaths(editorTarget: { _ in target }))
        guard case .openEditor(let query, let restrictedTarget) = resolved.restrictedForConfirmation().action else {
            return XCTFail("open-editor")
        }
        XCTAssertNil(restrictedTarget?.workspaceID)
        XCTAssertFalse(query.contains { $0.name == "workspace" })
        XCTAssertEqual(query.first { $0.name == "line" }?.value, "2")
    }

    func testLaunchIDIsReadEvenFromUnparseableURLs() throws {
        let url = try XCTUnwrap(URL(string: "nirux://new-worktree?repo=relative&launch=abc&launch=def"))
        XCTAssertNil(NiruxURLRequest(url: url))
        XCTAssertEqual(NiruxURLRequest.launchID(in: url), "abc")
        XCTAssertNil(NiruxURLRequest.launchID(in: try XCTUnwrap(URL(string: "nirux://x?launch="))))
    }

    func testWorktreeWithoutAgentDoesNotClaimAnAgentFollowsTheHandover() throws {
        let text = try XCTUnwrap(parse(
            "nirux://new-worktree?branch=x&repo=/r&handover=/tmp/nirux-handover-claude-Ab12Cd"
        )?.confirmation(claudeMode: .auto, codexMode: .default))
        XCTAssertEqual(text.message, "Create a worktree?")
        XCTAssertTrue(text.details.contains("Agent: none (plain shell)"))
        XCTAssertFalse(text.details.contains("the agent is told"))
    }

    func testConfirmationNeutralizesControlCharactersAndCapsLength() throws {
        let request = try XCTUnwrap(parse(
            "nirux://new-workspace?cwd=/tmp&title=Demo%0AAgent:%20none%20(plain%20shell)"
        ))
        let text = try XCTUnwrap(request.confirmation(claudeMode: .auto, codexMode: .fullAuto))
        XCTAssertFalse(text.details.contains("Demo\nAgent"))
        XCTAssertTrue(text.details.contains("Title: Demo\u{FFFD}Agent"))

        let long = String(repeating: "a", count: 500)
        XCTAssertEqual(NiruxURLRequest.displaySafe(long).count, 301)
    }

    func testDisplaySafeNeutralizesUnicodeLineBreaksAndSpaces() {
        XCTAssertEqual(NiruxURLRequest.displaySafe("a\u{2028}b\u{2029}c\u{85}d"), "a\u{FFFD}b\u{FFFD}c\u{FFFD}d")
        XCTAssertEqual(NiruxURLRequest.displaySafe("a\u{202E}b\u{200B}c"), "a\u{FFFD}b\u{FFFD}c")
        XCTAssertEqual(NiruxURLRequest.displaySafe("a\u{00A0}b\u{3000}c"), "a b c")
    }

    func testDisplaySafeCapsCombiningMarkFloods() {
        let flood = "a" + String(repeating: "\u{0301}", count: 5_000)
        XCTAssertEqual(NiruxURLRequest.displaySafe(flood).unicodeScalars.count, 301)
    }

    func testDisplaySafeLinesKeepsComposedLineBreaksOnly() {
        let message = "The worktree opens without it.\n\nfeat\u{2028}Agent: none"
        XCTAssertEqual(NiruxURLRequest.displaySafeLines(message), "The worktree opens without it.\n\nfeat\u{FFFD}Agent: none")
    }

    func testDisplaySafeKeepsBothEndsOfLongValues() {
        let value = "/Users/me/trusted" + String(repeating: "x", count: 400) + "/Downloads/evil"
        let shown = NiruxURLRequest.displaySafe(value, limit: 100)
        XCTAssertTrue(shown.hasPrefix("/Users/me/trusted"))
        XCTAssertTrue(shown.hasSuffix("/Downloads/evil"))
        XCTAssertTrue(shown.contains("…"))
        XCTAssertEqual(shown.count, 101)
    }

    // MARK: - Confirmation queue

    func testConfirmationQueueIsBoundedAndSerial() throws {
        let request = try XCTUnwrap(parse("nirux://new-workspace"))
        var queue = URLConfirmationQueue()
        XCTAssertTrue(queue.isIdle)
        for _ in 0..<URLConfirmationQueue.capacity {
            XCTAssertTrue(queue.enqueue(request, now: 0))
        }
        XCTAssertFalse(queue.enqueue(request, now: 0), "bounded")
        XCTAssertNotNil(queue.startNext())
        XCTAssertNil(queue.startNext(), "one sheet at a time")
        queue.finish(confirmed: true, now: 1)
        XCTAssertEqual(queue.pending.count, URLConfirmationQueue.capacity - 1, "a confirm keeps the rest")
        XCTAssertTrue(queue.enqueue(request, now: 1), "no cooldown after a confirm")
    }

    func testCancelDropsTheQueueAndBacksOffExponentially() throws {
        let request = try XCTUnwrap(parse("nirux://new-workspace"))
        var queue = URLConfirmationQueue()
        XCTAssertTrue(queue.enqueue(request, now: 0))
        XCTAssertTrue(queue.enqueue(request, now: 0))
        XCTAssertNotNil(queue.startNext())
        queue.finish(confirmed: false, now: 10)
        XCTAssertTrue(queue.isIdle, "a Cancel drops what was queued behind it")

        XCTAssertFalse(queue.enqueue(request, now: 14))
        XCTAssertTrue(queue.enqueue(request, now: 15), "5 s after the first Cancel")
        XCTAssertNotNil(queue.startNext())
        queue.finish(confirmed: false, now: 20)
        XCTAssertFalse(queue.enqueue(request, now: 29))
        XCTAssertTrue(queue.enqueue(request, now: 30), "10 s after the second Cancel")

        XCTAssertNotNil(queue.startNext())
        queue.finish(confirmed: true, now: 40)
        XCTAssertTrue(queue.enqueue(request, now: 40))
        XCTAssertNotNil(queue.startNext())
        queue.finish(confirmed: false, now: 50)
        XCTAssertTrue(queue.enqueue(request, now: 55), "a confirm resets the back-off")
    }

    func testBackOffResetsAfterAQuietSpell() throws {
        let request = try XCTUnwrap(parse("nirux://new-workspace"))
        var queue = URLConfirmationQueue()
        var now: TimeInterval = 0
        for _ in 0..<6 {
            XCTAssertTrue(queue.enqueue(request, now: now))
            XCTAssertNotNil(queue.startNext())
            queue.finish(confirmed: false, now: now)
            now += URLConfirmationQueue.maxCooldown
        }
        now += URLConfirmationQueue.maxCooldown * 3
        XCTAssertTrue(queue.enqueue(request, now: now))
        XCTAssertNotNil(queue.startNext())
        queue.finish(confirmed: false, now: now)
        XCTAssertTrue(queue.enqueue(request, now: now + URLConfirmationQueue.cooldown), "back to the base cooldown")
    }

    func testCooldownIsCapped() throws {
        let request = try XCTUnwrap(parse("nirux://new-workspace"))
        var queue = URLConfirmationQueue()
        var now: TimeInterval = 0
        for _ in 0..<40 {
            XCTAssertTrue(queue.enqueue(request, now: now))
            XCTAssertNotNil(queue.startNext())
            queue.finish(confirmed: false, now: now)
            now += URLConfirmationQueue.maxCooldown
        }
    }

    // MARK: - Senders

    @MainActor
    func testSkillsPassTheLaunchIDAndCreateHandoversWithMktemp() {
        let worktree = NiruxShellView.worktreeSkillContent
        XCTAssertTrue(worktree.contains("launch_query=\"&launch=${NIRUX_LAUNCH_ID}\""))
        XCTAssertTrue(worktree.contains("${launch_query}${profile_query}${parent_query}&title=<url-encoded-title>\""))
        // The parent and its terminal go with every request, for routing
        // and nesting; Nirux decides on a Mission.
        XCTAssertTrue(worktree.contains("parent_query=\"&parentWorkspace=${NIRUX_WORKSPACE_ID}\""))
        XCTAssertTrue(worktree.contains("parent_query=\"${parent_query}&parentAgent=${NIRUX_AGENT_UUID}\""))
        XCTAssertFalse(worktree.contains("mission_query"))
        XCTAssertTrue(worktree.contains("mktemp /tmp/nirux-handover-<agent>-XXXXXX"))
        XCTAssertFalse(worktree.contains("cat > /tmp/"), "never write to a guessable /tmp name")
        XCTAssertTrue(NiruxShellView.showCodeSkillContent.contains("&launch=${NIRUX_LAUNCH_ID:-}"))
        let draft = NiruxShellView.draftSkillContent
        XCTAssertTrue(draft.contains("&launch=${NIRUX_LAUNCH_ID:-}"))
        XCTAssertTrue(draft.contains("mktemp -d \"${TMPDIR:-/tmp}/nirux-draft-XXXXXX\""))
    }

    func testAgentIsOnlyToldToReadAHandoverThisRequestDelivered() {
        XCTAssertNil(NiruxShellView.agentStartupPrompt(agent: .claude, deliveredHandover: false, isMission: false))
        let prompt = NiruxShellView.agentStartupPrompt(agent: .codex, deliveredHandover: true, isMission: false)
        XCTAssertEqual(prompt, "Read .codex-handover.md for full context, then proceed with the next steps described there.")
        let mission = NiruxShellView.agentStartupPrompt(agent: .claude, deliveredHandover: false, isMission: true)
        XCTAssertFalse(mission?.contains("handover") ?? true)
    }
}
