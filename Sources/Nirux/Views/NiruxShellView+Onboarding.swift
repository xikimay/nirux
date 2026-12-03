import AppKit

// MARK: - Getting Started checklist

extension NiruxShellView {
    /// Decides whether the checklist shows this launch, from the state on
    /// disk before anything saved. A fresh install also gets the sidebar
    /// open, where the checklist lives.
    func decideOnboardingChecklist(persisted: PersistedState?, hasUnreadableState: Bool) {
        onboardingState = OnboardingChecklist.launchState(
            persisted: persisted, hasUnreadableState: hasUnreadableState
        )
        guard OnboardingChecklist.shouldExpandSidebarAtLaunch(
            persisted: persisted, hasUnreadableState: hasUnreadableState
        ) else { return }
        // The checklist lives in the sidebar: shown, even in a narrow
        // window, until the window gets wide and narrow again.
        sidebarFold.choose(true)
        sidebar.isExpanded = true
        relayout(animated: false)
    }

    /// Every step as it is on disk now.
    func currentOnboardingChecklist() -> OnboardingChecklist {
        let home = sideEffects.homeDirectory()
        var hooks = AgentHookInstaller.status(home: URL(fileURLWithPath: home))
        hooks.waitsForFirstAgent = permissionsOnDemand?.hooksWait == true
        return OnboardingChecklist(
            agents: AgentCLILocator.locate(home: home),
            skills: AgentSkillsInstaller.status(of: Self.agentSkills, home: home),
            hooks: hooks,
            tools: InstallTools.locate(home: home)
        )
    }

    /// Re-reads every step and shows the card while the checklist is
    /// pending, or hides it.
    func refreshOnboardingChecklist() {
        sidebar.onboardingChecklist = onboardingState == .pending ? currentOnboardingChecklist() : nil
    }

    func handleOnboardingAction(_ action: OnboardingChecklistAction) {
        switch action {
        case .installSkills:
            installAgentSkills(confirmsSuccess: false)
        case .install(let installer):
            install(installer)
        case .checkAgain:
            refreshOnboardingChecklist()
        case .close:
            guard onboardingState == .pending else { return }
            onboardingState = currentOnboardingChecklist().closedState
            refreshOnboardingChecklist()
            saveState()
        }
    }

    /// Palette action: brings a closed checklist back, and shows it to users
    /// who were set up before it existed.
    func showOnboardingChecklist() {
        onboardingState = .pending
        saveState()
        refreshOnboardingChecklist()
        if !isSidebarExpanded { toggleSidebar() }
        sidebar.revealOnboardingCard()
    }

    /// Runs `installer` in a workspace of its own at the home folder, in
    /// General (no repository), in front. Pressed again, goes back to that
    /// terminal, and runs it again there if it ended (a failed download).
    /// An agent starts there once installed, to sign in, and Getting
    /// Started looks again then (`noticeInstalledAgent`).
    func install(_ installer: OnboardingInstaller, snapshot: @autoclosure () -> ProcessSnapshot = ProcessSnapshot()) {
        let key = installer.rawValue as NSString
        if let column = installTerminals.object(forKey: key), !column.isClosing,
           let workspace = workspaces.first(where: { !$0.isClosing && $0.columns.contains { $0 === column } }),
           let index = workspace.columns.firstIndex(where: { $0 === column }) {
            openWorkspace(id: workspace.id)
            focusColumnByIndex(index)
            // Its shell at its prompt: nothing runs in front of it.
            if let shellPID = column.pty?.shellPID, snapshot().foregroundInstance(shellPID: shellPID)?.pid == shellPID {
                sideEffects.launchAgent(column, installer.command)
            }
            return
        }
        addWorkspace(title: installer.title, cwd: sideEffects.homeDirectory(), profileID: WorkspaceProfile.defaultID)
        guard let workspace = activeWorkspace, let column = workspace.columns[safe: workspace.focusedIndex] else { return }
        installTerminals.setObject(column, forKey: key)
        sideEffects.launchAgent(column, installer.command)
    }

    /// An installer's terminal runs its agent: Getting Started looks again.
    func noticeInstalledAgent(snapshot: ProcessSnapshot) {
        let started = OnboardingInstaller.allCases.filter {
            $0.agent != nil && installTerminals.object(forKey: $0.rawValue as NSString)?.pty?.runningAgent(snapshot: snapshot) != nil
        }
        guard !started.isEmpty else { return }
        for installer in started { installTerminals.removeObject(forKey: installer.rawValue as NSString) }
        refreshOnboardingChecklist()
    }
}

extension InstallTools {
    /// The developer folder `xcode-select -p` names: the one chosen, else
    /// Xcode's, else the command line tools'.
    static var selectedDeveloperFolder: String {
        if let chosen = try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link") { return chosen }
        let xcode = "/Applications/Xcode.app/Contents/Developer"
        return FileManager.default.fileExists(atPath: xcode) ? xcode : "/Library/Developer/CommandLineTools"
    }

    /// This Mac's, read from the file system as `AgentCLILocator` reads the
    /// agents.
    static func locate(home: String, path: String = Shell.effectivePath, developerFolder: String = selectedDeveloperFolder) -> InstallTools {
        InstallTools(
            commandLineTools: AgentCLILocator.isExecutableFile(developerFolder + "/usr/bin/git"),
            homebrew: AgentCLILocator.executable(named: "brew", in: AgentCLILocator.searchDirectories(path: path, home: home)) != nil
        )
    }
}
