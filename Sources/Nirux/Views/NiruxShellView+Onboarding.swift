import AppKit
import NiruxCore

// MARK: - Getting Started checklist

extension NiruxShellView {
    /// Decides whether the checklist shows this launch, from the state on
    /// disk before anything saved. A fresh install also gets the sidebar
    /// open, where the checklist lives, and the first-run screen.
    func decideOnboardingChecklist(persisted: PersistedState?, hasUnreadableState: Bool) {
        firstRunHelloDue = persisted == nil && !hasUnreadableState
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

    // MARK: - The first-run screen

    /// On a fresh install, once the window is up: the first-run screen over
    /// it, scanning what this Mac already has. Continue leaves the app as a
    /// first launch had it, Getting Started open.
    func showFirstRunHelloIfDue() {
        guard firstRunHelloDue else { return }
        firstRunHelloDue = false
        let hello = FirstRunHelloView(moves: { [weak self] in self?.interfaceMoves ?? false }, afterCommit: sideEffects.afterCommit)
        hello.frame = bounds
        hello.autoresizingMask = [.width, .height]
        hello.onContinue = { [weak self] in self?.dismissFirstRunHello() }
        hello.taskAgent = FirstRunScan.Agent(rawValue: defaultTaskAgent(forSpace: activeProfileID).rawValue)
        hello.onPickProject = { [weak self] in self?.pickFirstProject($0) }
        // The import list of what the screen found: nothing scanned twice.
        hello.onImport = { [weak self] scan in
            self?.dismissFirstRunHello()
            self?.showConversationImport(scan: scan)
        }
        addSubview(hello, positioned: .above, relativeTo: nil)
        firstRunHello = hello
        window?.makeFirstResponder(hello)
        // Once launch has committed its first frame: the motion starts on
        // screen, and the scan with it.
        sideEffects.afterCommit(0) { [weak self, weak hello] in
            guard let self, let hello else { return }
            hello.arrive()
            sideEffects.firstRunScan(sideEffects.homeDirectory()) { [weak hello] in hello?.show($0) }
        }
    }

    func dismissFirstRunHello() {
        guard let hello = firstRunHello else { return }
        firstRunHello = nil
        hello.leave()
        focusActiveTerminal(in: window)
    }

    private var interfaceMoves: Bool { animatesInterface && !sideEffects.reducesMotion() }

    /// Every step as it is on disk now.
    func currentOnboardingChecklist() -> OnboardingChecklist {
        let home = sideEffects.homeDirectory()
        var hooks = AgentHookInstaller.status(home: URL(fileURLWithPath: home))
        hooks.waitsForFirstAgent = permissionsOnDemand?.hooksWait == true
        return OnboardingChecklist(
            agents: sideEffects.installedAgents(home),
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
        case .setUpNirux:
            setUpNirux()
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
    /// terminal without running it again. Closed, or back at its prompt after
    /// it ran, the next press starts afresh (a failed download, a cancelled
    /// sign-in). An agent starts there once installed, to sign in, and Getting
    /// Started looks again then (`noticeInstalledAgent`).
    func install(_ installer: OnboardingInstaller, snapshot: ProcessSnapshot = ProcessSnapshot()) {
        let key = installer.rawValue as NSString
        guard !returnToInstallTerminal(key, snapshot: snapshot) else { return }
        addWorkspace(title: installer.title, cwd: sideEffects.homeDirectory(), profileID: WorkspaceProfile.defaultID)
        guard let workspace = activeWorkspace, let column = workspace.columns[safe: workspace.focusedIndex] else { return }
        installTerminals.setObject(column, forKey: key)
        // Its agent starts as the install ends: its hooks are there first.
        if installer.agent != nil { writeHooksForFirstAgent() }
        sideEffects.launchAgent(column, installer.command(environment: ProcessInfo.processInfo.environment), installer.agent, nil)
    }

    /// Brings back in front the terminal `key` started, while what it runs
    /// may still run.
    func returnToInstallTerminal(_ key: NSString, snapshot: ProcessSnapshot) -> Bool {
        guard let column = installTerminals.object(forKey: key), !column.isClosing,
              !(startedInstalls.contains(column) && Self.isAtPrompt(column, snapshot: snapshot) == true),
              let workspace = workspaces.first(where: { !$0.isClosing && $0.columns.contains { $0 === column } }),
              let index = workspace.columns.firstIndex(where: { $0 === column })
        else { return false }
        openWorkspace(id: workspace.id)
        focusColumnByIndex(index)
        return true
    }

    /// Nil when `snapshot` doesn't hold its shell.
    private static func isAtPrompt(_ column: ColumnState, snapshot: ProcessSnapshot) -> Bool? {
        column.pty.flatMap { pty in pty.foregroundInstance(snapshot: snapshot).map { $0.pid == pty.shellPID } }
    }

    /// An installer's terminal runs its agent: Getting Started looks again.
    func noticeInstalledAgent(snapshot: ProcessSnapshot) {
        let terminals = installTerminals.objectEnumerator()?.allObjects as? [ColumnState] ?? []
        for column in terminals where Self.isAtPrompt(column, snapshot: snapshot) == false { startedInstalls.add(column) }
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
    /// Another account's Homebrew (a Mac shared by two) installs nothing
    /// for this one, even with its folders open to a group: its locks stay
    /// its owner's.
    static func locate(
        home: String, path: String = Shell.effectivePath, developerFolder: String = selectedDeveloperFolder, files: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        gitHubCLIs: [String] = GitHub.CLI.candidates(environment: ProcessInfo.processInfo.environment, stateDirectory: Persistence.stateDirectory)
    ) -> InstallTools {
        let brew = AgentCLILocator.executable(named: "brew", in: AgentCLILocator.searchDirectories(path: path, home: home))
        let isOwnFolder = { (folder: String) in
            files.isWritableFile(atPath: folder)
                && (try? files.attributesOfItem(atPath: folder)[.ownerAccountID] as? NSNumber)?.uint32Value == getuid()
        }
        let ownBrewFolder = brew.map { ($0 as NSString).deletingLastPathComponent }.flatMap { isOwnFolder($0) ? $0 : nil }
        return InstallTools(
            commandLineTools: AgentCLILocator.isExecutableFile(developerFolder + "/usr/bin/git"),
            homebrew: ownBrewFolder != nil,
            gitHub: GitHub.CLI.installedPath(among: gitHubCLIs) == nil
                ? .missing(canInstall: ownBrewFolder.map { gitHubCLIs.contains($0 + "/gh") } ?? false)
                : NiruxShellView.gitHubCLISignedIn(environment: environment, home: home) ? .signedIn : .signedOut
        )
    }
}

extension FirstRunScan {
    /// This Mac's scan: the agent CLIs where a Nirux terminal finds them,
    /// the user's agents running now.
    nonisolated static func onThisMac(home: String) -> FirstRunScan {
        let found = AgentCLILocator.locate(home: home)
        let paths: [(Agent, String?)] = [(.claude, found.claudePath), (.codex, found.codexPath), (.agy, found.agyPath), (.grok, found.grokPath)]
        return reading(
            home: home, now: Date(), files: .default, installedAgents: paths.compactMap { $0.1 == nil ? nil : $0.0 },
            runningAgents: runningAgents()
        )
    }

    /// A process as the running count reads it: its controlling terminal
    /// (-1 for none), its name and its arguments.
    typealias RunningProcess = (terminal: Int32, name: String, arguments: [String])

    /// This account's agent conversations open now: the terminals an agent
    /// runs in.
    nonisolated static func runningAgents() -> Int {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: getuid())]
        let table = ProcessSnapshot.readProcessTable { buffer, size in
            sysctl(&mib, u_int(mib.count), buffer, &size, nil, 0) == 0 ? 0 : errno
        }
        return runningAgents(in: table.compactMap { process -> RunningProcess? in
            var process = process
            guard process.kp_eproc.e_tdev != -1, Int32(process.kp_proc.p_stat) != SZOMB else { return nil }
            let name = withUnsafePointer(to: &process.kp_proc.p_comm) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN)) { String(cString: $0) }
            }
            return (process.kp_eproc.e_tdev, name, ProcessSnapshot.arguments(of: process.kp_proc.p_pid, maxArgs: 32))
        })
    }

    /// One per terminal holding a conversation: a runtime and the agent it
    /// starts are one, an app's agent without a terminal (an SDK host, a
    /// server) none.
    nonisolated static func runningAgents(in processes: [RunningProcess]) -> Int {
        Set(processes.filter { $0.terminal != -1 && isInteractiveAgent(name: $0.name, arguments: $0.arguments) }.map(\.terminal)).count
    }

    /// An agent the screen names, holding a conversation: not a scripted
    /// run (`claude -p`, `codex exec`). Named by its arguments first, as
    /// Nirux names a terminal's process: a native Claude Code's `p_comm` is
    /// its version, a runtime's is `node`.
    nonisolated static func isInteractiveAgent(name: String, arguments: [String]) -> Bool {
        guard let agent = Agent(rawValue: ProcessSnapshot.execName(from: arguments) ?? name),
              let cli = CodingAgent(rawValue: agent.rawValue) else { return false }
        return !cli.isHeadless(arguments)
    }
}
