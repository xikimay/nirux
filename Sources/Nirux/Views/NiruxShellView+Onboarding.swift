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
        return OnboardingChecklist(
            agents: AgentCLILocator.locate(home: home),
            skills: AgentSkillsInstaller.status(of: Self.agentSkills, home: home),
            hooks: AgentHookInstaller.status(home: URL(fileURLWithPath: home)),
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

    /// Runs `installer` in a new terminal, in front. An agent starts there
    /// once installed, to sign in, and Getting Started finds it then
    /// (`noticeInstalledAgent`).
    func install(_ installer: OnboardingInstaller) {
        if activeWorkspace.map({ !$0.isWaitingTask }) == true {
            addColumn()
        } else {
            addWorkspace(cwd: sideEffects.homeDirectory())
        }
        guard let workspace = activeWorkspace, let column = workspace.columns[safe: workspace.focusedIndex] else { return }
        if installer != .commandLineTools { agentInstall = column }
        sideEffects.launchAgent(column, installer.command)
    }

    /// The installer's terminal runs its agent: Getting Started finds it.
    func noticeInstalledAgent(snapshot: ProcessSnapshot) {
        guard let column = agentInstall, column.pty?.runningAgent(snapshot: snapshot) != nil else { return }
        agentInstall = nil
        refreshOnboardingChecklist()
    }
}

extension InstallTools {
    /// Where xcode-select looks for the developer folder, in order.
    static var developerFolders: [String] {
        [try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link")].compactMap { $0 }
            + ["/Applications/Xcode.app/Contents/Developer", "/Library/Developer/CommandLineTools"]
    }

    /// This Mac's, read from the file system as `AgentCLILocator` reads the
    /// agents.
    static func locate(home: String, path: String = Shell.effectivePath, developerFolders: [String] = developerFolders) -> InstallTools {
        InstallTools(
            commandLineTools: developerFolders.contains { AgentCLILocator.isExecutableFile($0 + "/usr/bin/git") },
            homebrew: AgentCLILocator.executable(named: "brew", in: AgentCLILocator.searchDirectories(path: path, home: home)) != nil
        )
    }
}
