import XCTest
@testable import Nirux

final class OnboardingChecklistTests: XCTestCase {
    private func workspace(_ id: String) -> PersistedWorkspace {
        PersistedWorkspace(
            id: id, title: id, cwd: "/tmp", columns: [], focusedColumnIndex: 0,
            profileID: nil, isInactive: false
        )
    }

    private func state(
        workspaces: [PersistedWorkspace],
        onboarding: OnboardingChecklistState? = nil,
        sidebarExpanded: Bool? = nil
    ) -> PersistedState {
        PersistedState(
            workspaces: workspaces,
            activeWorkspaceIndex: 0,
            settings: PersistedSettings(sidebarExpanded: sidebarExpanded, onboardingChecklist: onboarding)
        )
    }

    private func checklist(
        claude: Bool = true, codex: Bool = false, agy: Bool = false,
        skills: AgentSkillsStatus = .installed,
        hooksClaude: Bool = true, hooksCodex: Bool = true, installsHooks: Bool = true, hooksWait: Bool = false,
        tools: InstallTools = InstallTools()
    ) -> OnboardingChecklist {
        OnboardingChecklist(
            agents: AgentCLIAvailability(
                claudePath: claude ? "/opt/homebrew/bin/claude" : nil,
                codexPath: codex ? "/opt/homebrew/bin/codex" : nil,
                agyPath: agy ? "/Users/me/.local/bin/agy" : nil
            ),
            skills: skills,
            hooks: AgentHooksStatus(claude: hooksClaude, codex: hooksCodex, installsHooks: installsHooks, waitsForFirstAgent: hooksWait),
            tools: tools
        )
    }

    // MARK: - Launch decision

    func testFreshInstallShowsChecklistAndOpensSidebar() {
        XCTAssertEqual(OnboardingChecklist.launchState(persisted: nil), .pending)
        XCTAssertTrue(OnboardingChecklist.shouldExpandSidebarAtLaunch(persisted: nil))
    }

    func testExistingUserWithWorkspacesNeverSeesChecklist() {
        let existing = state(workspaces: [workspace("main"), workspace("feature")])
        XCTAssertNil(OnboardingChecklist.launchState(persisted: existing))
        XCTAssertFalse(OnboardingChecklist.shouldExpandSidebarAtLaunch(persisted: existing))

        let collapsedSidebar = state(workspaces: [workspace("main")], sidebarExpanded: false)
        XCTAssertNil(OnboardingChecklist.launchState(persisted: collapsedSidebar))
    }

    func testUnreadableStateIsNotAFreshInstall() {
        // state.json and every backup exist but none decodes (a newer
        // build's format): the user isn't new, so no card, no forced sidebar.
        XCTAssertNil(OnboardingChecklist.launchState(persisted: nil, hasUnreadableState: true))
        XCTAssertFalse(OnboardingChecklist.shouldExpandSidebarAtLaunch(persisted: nil, hasUnreadableState: true))
    }

    func testStateFileWithoutWorkspacesCountsAsFreshInstall() {
        // Settings saved before the first workspace save (the Settings
        // window) write a state with no workspaces.
        let settingsOnly = state(workspaces: [])
        XCTAssertEqual(OnboardingChecklist.launchState(persisted: settingsOnly), .pending)
        XCTAssertTrue(OnboardingChecklist.shouldExpandSidebarAtLaunch(persisted: settingsOnly))
    }

    func testSavedStateWinsOverWorkspaceHeuristic() {
        let pending = state(workspaces: [workspace("ws 1")], onboarding: .pending, sidebarExpanded: true)
        XCTAssertEqual(OnboardingChecklist.launchState(persisted: pending), .pending)

        let completed = state(workspaces: [], onboarding: .completed)
        XCTAssertEqual(OnboardingChecklist.launchState(persisted: completed), .completed)
        XCTAssertFalse(OnboardingChecklist.shouldExpandSidebarAtLaunch(persisted: completed))

        let dismissed = state(workspaces: [workspace("ws 1")], onboarding: .dismissed)
        XCTAssertEqual(OnboardingChecklist.launchState(persisted: dismissed), .dismissed)
    }

    func testPendingChecklistKeepsTheUsersSidebarPreference() {
        let collapsed = state(workspaces: [workspace("ws 1")], onboarding: .pending, sidebarExpanded: false)
        XCTAssertEqual(OnboardingChecklist.launchState(persisted: collapsed), .pending)
        XCTAssertFalse(OnboardingChecklist.shouldExpandSidebarAtLaunch(persisted: collapsed))

        let noPreference = state(workspaces: [workspace("ws 1")], onboarding: .pending)
        XCTAssertTrue(OnboardingChecklist.shouldExpandSidebarAtLaunch(persisted: noPreference))
    }

    // MARK: - Persistence

    func testOnboardingStateRoundTripsThroughSettings() throws {
        for value in [OnboardingChecklistState.pending, .completed, .dismissed] {
            let data = try JSONEncoder().encode(PersistedSettings(onboardingChecklist: value))
            XCTAssertEqual(try JSONDecoder().decode(PersistedSettings.self, from: data).onboardingChecklist, value)
        }
    }

    func testLegacySettingsDecodeWithoutOnboardingState() throws {
        let data = Data(#"{"sidebarExpanded": true}"#.utf8)
        let settings = try JSONDecoder().decode(PersistedSettings.self, from: data)
        XCTAssertNil(settings.onboardingChecklist)
        XCTAssertEqual(settings.sidebarExpanded, true)
        let encoded = try XCTUnwrap(String(bytes: try JSONEncoder().encode(settings), encoding: .utf8))
        XCTAssertFalse(encoded.contains("onboardingChecklist"))
    }

    func testUnknownOnboardingStateDoesNotBreakTheStateFile() throws {
        let data = Data(#"{"sidebarExpanded": false, "onboardingChecklist": "snoozed"}"#.utf8)
        var settings = try JSONDecoder().decode(PersistedSettings.self, from: data)
        XCTAssertNil(settings.onboardingChecklist)
        XCTAssertEqual(settings.sidebarExpanded, false)

        // Saved back untouched, so a newer build finds its value again...
        let reencoded = try XCTUnwrap(String(bytes: try JSONEncoder().encode(settings), encoding: .utf8))
        XCTAssertTrue(reencoded.contains(#""onboardingChecklist":"snoozed""#))
        // ...unless this build records its own.
        settings.onboardingChecklist = .dismissed
        let replaced = try XCTUnwrap(String(bytes: try JSONEncoder().encode(settings), encoding: .utf8))
        XCTAssertTrue(replaced.contains(#""onboardingChecklist":"dismissed""#))
    }

    func testSavingNeverAddsTheKeyForExistingUsers() {
        let saved = PersistedSettings(sidebarExpanded: true)
        XCTAssertNil(OnboardingChecklist.settings(saved, recording: nil).onboardingChecklist)
        XCTAssertEqual(OnboardingChecklist.settings(saved, recording: .pending).onboardingChecklist, .pending)

        let closed = PersistedSettings(onboardingChecklist: .completed)
        XCTAssertEqual(OnboardingChecklist.settings(closed, recording: nil).onboardingChecklist, .completed)
        XCTAssertEqual(OnboardingChecklist.settings(closed, recording: .pending).onboardingChecklist, .pending)
    }

    // MARK: - Completion

    func testCompletionNeedsAnAgentAndCurrentSkills() {
        XCTAssertTrue(checklist().isComplete)
        XCTAssertTrue(checklist(claude: false, codex: true).isComplete)
        XCTAssertFalse(checklist(claude: false, codex: false).isComplete)
        XCTAssertFalse(checklist(skills: .missing).isComplete)
        XCTAssertFalse(checklist(skills: .outdated).isComplete)
        // Hooks never hold completion back: the user can't act on them here.
        XCTAssertTrue(checklist(hooksClaude: false, hooksCodex: false, installsHooks: false).isComplete)
    }

    func testClosingRecordsCompletedOrDismissed() {
        XCTAssertEqual(checklist().closedState, .completed)
        XCTAssertEqual(checklist(skills: .missing).closedState, .dismissed)
        XCTAssertEqual(checklist(claude: false).closedState, .dismissed)
    }

    // MARK: - Rows

    func testMissingAgentsOfferInstallsAndRecheck() {
        let links: [OnboardingChecklistRow.Control] = [
            .link("Claude Code ↗", OnboardingChecklist.claudeProjectURL),
            .link("Codex ↗", OnboardingChecklist.codexProjectURL),
            .action("Check again", .checkAgain)
        ]
        let row = checklist(claude: false, codex: false, tools: InstallTools(homebrew: true)).agentRow
        XCTAssertEqual(row.mark, .todo)
        XCTAssertTrue(row.detail?.contains("Already installed? Close this checklist.") == true)
        XCTAssertEqual(row.controls, [
            .button("Install Claude Code", .install(.claude)), .button("Install Codex", .install(.codex))
        ] + links)
        XCTAssertEqual(
            checklist(claude: false, codex: false).agentRow.controls, [.button("Install Claude Code", .install(.claude))] + links,
            "Codex installs with Homebrew"
        )
    }

    func testMissingCommandLineToolsAddAStep() {
        XCTAssertEqual(checklist().rows.map(\.title), [
            "Claude Code found", "Set Up Nirux", "GitHub account found", "Skills installed", "Status hooks installed"
        ])
        XCTAssertNil(checklist(claude: false).setUpRow, "no agent to do it")
        let missing = checklist(tools: InstallTools(commandLineTools: false))
        XCTAssertEqual(missing.rows[1].title, "Install Apple's command line tools")
        XCTAssertEqual(missing.rows[1].controls.first, .button("Install Tools", .install(.commandLineTools)))
        XCTAssertFalse(missing.isComplete, "no \"You're all set\" over an open step")
    }

    /// A project may do without GitHub: its row offers, and holds nothing back.
    func testGitHubIsOfferedAndOptional() {
        let missing = checklist(tools: InstallTools(gitHub: .missing(canInstall: true)))
        XCTAssertEqual(missing.gitHubRow.controls, [.button("Connect", .install(.gitHub))])
        XCTAssertEqual(
            checklist(tools: InstallTools(homebrew: true, gitHub: .missing(canInstall: false))).gitHubRow.controls, [.link("Homebrew ↗", OnboardingChecklist.homebrewURL)],
            "a Homebrew elsewhere puts gh where Nirux doesn't look"
        )
        let signedOut = checklist(tools: InstallTools(gitHub: .signedOut))
        XCTAssertEqual(signedOut.gitHubRow.controls, [.button("Sign In", .install(.gitHub))], "another account's Homebrew may have installed it")
        XCTAssertEqual([missing, signedOut].map(\.gitHubRow.mark), [.off, .off])
        XCTAssertEqual([missing, signedOut].map(\.isComplete), [true, true])
        XCTAssertTrue(OnboardingInstaller.gitHub.command(environment: ["GH_CONFIG_DIR": "/gh"]).hasSuffix(
            "&& env -u GH_TOKEN -u GITHUB_TOKEN -u XDG_CONFIG_HOME gh auth login --hostname github.com"
        ), "it signs in where Nirux looks")
    }

    func testInstallToolsAreReadFromTheFileSystem() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        defer { try? FileManager.default.removeItem(atPath: root) }
        func locate(environment: [String: String] = [:], gitHubFolder: String = "/bin") -> InstallTools {
            InstallTools.locate(
                home: root + "/home", path: root + "/bin", developerFolder: root + "/CommandLineTools", environment: environment,
                gitHubCLIs: [root + gitHubFolder + "/gh"]
            )
        }
        XCTAssertEqual(locate(), InstallTools(commandLineTools: false, homebrew: false, gitHub: .missing(canInstall: false)))
        for file in ["/CommandLineTools/usr/bin/git", "/bin/brew"] {
            let path = root + file
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: Data(), attributes: [.posixPermissions: 0o755]))
        }
        XCTAssertEqual(locate(), InstallTools(commandLineTools: true, homebrew: true, gitHub: .missing(canInstall: true)))
        XCTAssertEqual(locate(gitHubFolder: "/elsewhere").gitHub, .missing(canInstall: false))
        XCTAssertTrue(FileManager.default.createFile(atPath: root + "/bin/gh", contents: Data(), attributes: [.posixPermissions: 0o755]))
        XCTAssertEqual(locate().gitHub, .signedOut)
        XCTAssertEqual(locate(environment: ["GH_TOKEN": "token"]).gitHub, .signedIn)
    }

    func testFoundAgentsNameWhatWasFound() {
        XCTAssertEqual(checklist(claude: true, codex: false).agentRow.title, "Claude Code found")
        XCTAssertEqual(checklist(claude: false, codex: true).agentRow.title, "Codex found")
        XCTAssertEqual(checklist(claude: true, codex: true).agentRow.title, "Claude Code and Codex found")
        let agyOnly = checklist(claude: false, agy: true)
        XCTAssertEqual(agyOnly.agentRow.title, "Antigravity found")
        XCTAssertTrue(agyOnly.isComplete, "agy starts tasks too")
        // Where it was found, since the lookup can't run shell startup files.
        XCTAssertTrue(checklist(claude: true).agentRow.detail?.hasPrefix("At /opt/homebrew/bin/claude.") == true)
        XCTAssertTrue(checklist(claude: false, codex: true).agentRow.detail?.hasPrefix("At /opt/homebrew/bin/codex.") == true)
        for row in [checklist(claude: true).agentRow, checklist(claude: false, codex: true).agentRow] {
            XCTAssertEqual(row.mark, .done)
            XCTAssertTrue(row.controls.isEmpty)
        }
    }

    func testSkillsRowOffersInstallOrUpdate() {
        XCTAssertEqual(checklist(skills: .missing).skillsRow.controls, [.button("Install", .installSkills)])
        XCTAssertEqual(checklist(skills: .outdated).skillsRow.title, "Update Skills")
        XCTAssertEqual(checklist(skills: .outdated).skillsRow.controls, [.button("Update", .installSkills)])
        XCTAssertTrue(checklist(skills: .outdated).skillsRow.detail?.contains("Update replaces them") == true)
        let installed = checklist(skills: .installed).skillsRow
        XCTAssertEqual(installed.mark, .done)
        XCTAssertTrue(installed.controls.isEmpty)
    }

    func testHooksRowExplainsWhatIsWrittenAndLinksTheReadme() {
        let learnMore = OnboardingChecklistRow.Control.link(
            "How status hooks work ↗", OnboardingChecklist.hooksDocumentationURL
        )
        let installed = checklist().hooksRow
        XCTAssertEqual(installed.mark, .done)
        XCTAssertEqual(installed.title, "Status hooks installed")
        XCTAssertTrue(installed.detail?.contains("~/.claude/settings.json") == true)
        XCTAssertTrue(installed.detail?.contains("~/.codex/config.toml") == true)
        XCTAssertEqual(installed.controls, [learnMore])

        XCTAssertEqual(checklist(hooksCodex: false).hooksRow.title, "Status hooks installed for Claude Code")
        XCTAssertEqual(checklist(hooksClaude: false).hooksRow.title, "Status hooks installed for Codex")

        let failed = checklist(hooksClaude: false, hooksCodex: false).hooksRow
        XCTAssertEqual(failed.mark, .off)
        XCTAssertEqual(failed.title, "Status hooks not installed")

        let devBuild = checklist(hooksClaude: false, hooksCodex: false, installsHooks: false).hooksRow
        XCTAssertEqual(devBuild.title, "Status hooks off in this build")
        XCTAssertTrue(devBuild.detail?.contains("NIRUX_SKIP_HOOK_INSTALL") == true)
        XCTAssertEqual(devBuild.controls, [learnMore])

        let waiting = checklist(hooksClaude: false, hooksCodex: false, hooksWait: true).hooksRow
        XCTAssertEqual(waiting.mark, .off)
        XCTAssertEqual(waiting.title, "Status hooks on first launch")
        XCTAssertTrue(waiting.detail?.contains("~/.claude/settings.json") == true)
        XCTAssertEqual(checklist(hooksClaude: false, hooksCodex: false, installsHooks: false, hooksWait: true).hooksRow.title,
                       "Status hooks off in this build")
        XCTAssertEqual(checklist(hooksWait: true).hooksRow.title, "Status hooks installed", "already there from before")
    }

    /// Homebrew another account owns (a shared Mac), even in a folder this
    /// one can write, or in a folder it can't, offers no Install Codex.
    func testInstallToolsOfferHomebrewOnlyWhereItBelongsToThisAccount() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tools-\(UUID().uuidString)").path
        let bin = root + "/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin)
            try? FileManager.default.removeItem(atPath: root)
        }
        XCTAssertTrue(FileManager.default.createFile(atPath: bin + "/brew", contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755]))
        XCTAssertTrue(InstallTools.locate(home: root, path: bin, developerFolder: root).homebrew)
        XCTAssertFalse(InstallTools.locate(home: root, path: bin, developerFolder: root, files: AnotherAccountsFiles()).homebrew)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: bin)
        XCTAssertFalse(InstallTools.locate(home: root, path: bin, developerFolder: root).homebrew)
    }

    func testShortcutsUseAppVocabulary() {
        XCTAssertEqual(OnboardingChecklist.shortcuts.map(\.key), ["⌘P", "⌘T", "⌘N"])
        XCTAssertEqual(OnboardingChecklist.shortcuts.map(\.label), ["palette", "terminal", "task"])
    }
}

/// Answers as if another account owned every file.
private final class AnotherAccountsFiles: FileManager, @unchecked Sendable {
    override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        try super.attributesOfItem(atPath: path).merging([.ownerAccountID: NSNumber(value: getuid() + 1)]) { $1 }
    }
}
