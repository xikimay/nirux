import AppKit
import GhosttyTerminal
import Network
import NiruxCore

/// What shell commands do outside Nirux's own window: launch an agent
/// through its shell, write the agent skills into the home
/// folder, read browser cookies through the Keychain, wait on an app-modal
/// alert, open a link, rerun CI jobs on GitHub. Tests swap members for
/// doubles, so every palette command can run in CI without launching an
/// agent, touching the real ~/.claude, asking for the Keychain, waiting on
/// a click or reaching GitHub.
@MainActor
struct ShellSideEffects {
    var listTaskModels: @MainActor (CodingAgent, [String: String]) async throws -> [AgentModels.Choice] = { agent, environment in
        try await Task.detached(priority: .userInitiated) {
            try AgentModels.listedChoices(for: agent, environment: environment)
        }.value
    }

    var validateTaskAgent: @Sendable (TaskAgentSelection, [String: String]) throws -> TaskAgentSelection = {
        try AgentModels.validate($0, environment: $1)
    }
    var quotaUsesPlan: @Sendable (CodingAgent, String, [String: String], String, String) -> Bool = { agent, executable, overrides, cwd, home in
        let environment = ProcessInfo.processInfo.environment.merging(overrides) { _, value in value }
        return QuotaAccess.usesPlan(agent, executable: executable, environment: environment, cwd: cwd, home: home)
    }
    var quotaAllowsAgySquad: @Sendable (String, String, [String: String]) -> Bool = { executable, home, overrides in
        let environment = ProcessInfo.processInfo.environment.merging(overrides) { _, value in value }
        return (try? AgySquad.check(executable: executable, home: home, environment: environment)) != nil
    }
    var taskExecutable: @MainActor (CodingAgent, [String: String]) -> String? = { AgentCLILocator.executable(for: $0, environment: $1) }
    var computerName: @MainActor () -> String = { Host.current().localizedName ?? "Mac" }
    var generateTaskNames: TaskNameSuggestion.Generator = TaskNameSuggestion.generate
    /// A repository's open issues assigned to the user (a stranger's issue
    /// is no task to offer), as `gh issue list --json number,title` writes
    /// them; nil without gh, signed out, or off GitHub.
    var listOpenIssues: @Sendable (_ folder: String) -> Data? = { folder in
        let call = GitHub.CLI.Call(
            ["issue", "list", "--state", "open", "--assignee", "@me", "--limit", "2", "--json", "number,title"],
            in: URL(fileURLWithPath: folder), timeout: 8, maxStandardOutputBytes: 64 * 1024
        )
        return try? GitHub.CLI.run(call).flatMap(\.result).get()
    }

    /// Where an app is installed, nil when it isn't: the user's own editors.
    var applicationURL: @MainActor (_ bundleID: String) -> URL? = {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
    }
    /// Opens `url` in the app at `application`, then says whether it did.
    var openInApplication: @MainActor (
        _ url: URL, _ application: URL, _ done: @escaping @MainActor @Sendable (Bool) -> Void
    ) -> Void = { url, application, done in
        NSWorkspace.shared.open([url], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration()) { app, error in
            let opened = app != nil && error == nil
            Task { @MainActor in done(opened) }
        }
    }
    var revealInFinder: @MainActor (_ file: URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    var copyText: @MainActor (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Runs just before Nirux reads whether a long Mission paste's agent is
    /// still in front for its Enter: tests end that agent there.
    var willPressEnter: @MainActor (_ pty: PtySession) -> Void = { _ in }

    /// Runs an agent's launch command as a terminal column's shell's command
    /// (`ColumnState.launch`); `agent`: the agent it starts, if any;
    /// `setup`: the setup script's line, run before it.
    var runAgentLaunch: @MainActor (ColumnState, String, CodingAgent?, String?, ColumnState.RestartJobs, String?) -> Void = {
        column, command, agent, setup, jobs, sessionID in column.launch(command, agent: agent, sessionID: sessionID, setup: setup, waitingFor: jobs)
    }

    func launchAgent(
        _ column: ColumnState, _ command: String, _ agent: CodingAgent?, _ setup: String?,
        sessionID: String? = nil, waitingFor jobs: ColumnState.RestartJobs = .allDescendants
    ) {
        runAgentLaunch(column, command, agent, setup, jobs, sessionID)
    }

    /// Ends a terminal's shell and starts it again running an agent's
    /// launch command (Restart Lead, see `ColumnState.restartTerminal`).
    var restartTerminal: @MainActor (
        _ column: ColumnState, _ command: String, _ starts: @escaping @MainActor @Sendable ([String]) -> Bool
    ) -> Void = { column, command, starts in
        column.restartTerminal(running: command, starts: starts)
    }

    var pasteCloudAnswer: (PtySession, String, ProcessInstance, @escaping @MainActor @Sendable (PtySession.PasteResult, TimeInterval) -> Void) -> Void = {
        pty, paste, process, done in
        pty.pasteInBackground(paste, keepingInFront: process, cancelled: { false }, done: done)
    }
    var sharesTerminalInput: (ProcessSnapshot, ProcessInstance) -> Bool = { $0.sharesTerminalInput($1) }
    /// How Nirux Cloud's API is reached.
    var cloudLive: NiruxCloudClient.Live = NiruxCloudClient.live
    var cloudTransport: NiruxCloudClient.Transport = NiruxCloudClient.network
    /// The longest archive the server takes, in base64 (`NiruxCloud.maxArchiveLength`).
    var cloudArchiveLimit = NiruxCloud.maxArchiveLength
    var cloudToken: @Sendable (URL) throws -> NiruxCloud.ServiceToken? = { try CloudTokenKeychain().token(for: $0) }
    var phonesToken: @Sendable (URL) throws -> NiruxCloud.ServiceToken? = { try CloudTokenKeychain.phones().token(for: $0) }
    var forgetCloudToken: (URL) throws -> Void = { try CloudTokenKeychain().delete(for: $0) }

    /// Task switches can still be refused when a draft arrives during handover.
    var restartTaskTerminal: @MainActor (
        _ column: ColumnState, _ command: String, _ canStop: @MainActor () -> Bool, _ starts: @escaping @MainActor @Sendable ([String]) -> Bool
    ) -> Void = { column, command, canStop, starts in
        column.restartTerminal(running: command, canStop: canStop, starts: starts)
    }

    var wallNow: @MainActor () -> Date = Date.init
    var atWallTime: @MainActor (Date, @escaping @MainActor @Sendable () -> Void) -> Void = { date, action in
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + max(0, date.timeIntervalSinceNow), execute: action)
    }
    var checkFinishedUndo: @MainActor (NiruxShellView.ClosedFinishedTask, @escaping @MainActor @Sendable (String?, Bool, Set<String>) -> Void) -> Void = { task, done in
        let (checkout, files) = (task.checkout, task.files)
        NiruxShellView.waitForExit(task.processes) { running in
            NiruxShellView.offMain({
                let missing = Set(files.filter { $0.value.isMissing }.keys)
                return (checkout.refusal(), missing)
            }) { done($0.0, running.isEmpty, $0.1) }
        }
    }

    /// Starts a restored agent column's shell with the agent's launch
    /// command (see `DeferredAgentLaunch`).
    var startRestoredAgent: @MainActor (_ column: ColumnState, _ command: String, _ launch: AgentLaunch) -> Void = { column, command, launch in
        column.launch(command, agent: launch.agent, sessionID: launch.sessionID)
    }

    /// Off in a dark wake, which ends within seconds and would cut a turn again.
    var isScreenOn: @MainActor () -> Bool = { CGDisplayIsActive(CGMainDisplayID()) != 0 && CGDisplayIsAsleep(CGMainDisplayID()) == 0 }

    var batteryCharge: @MainActor () -> Int? = { chargeOnBattery() }

    /// When the Mac last went to sleep.
    var sleptAt: @MainActor () -> TimeInterval = {
        var (time, size) = (timeval(), MemoryLayout<timeval>.size)
        guard sysctlbyname("kern.sleeptime", &time, &size, nil, 0) == 0 else { return 0 }
        return TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / 1_000_000
    }

    /// Asks with a DNS lookup of Claude's API, which sends nothing of the user's.
    var askNetwork: @MainActor () async -> NetworkAnswer = {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                monitor.pathUpdateHandler = nil
                monitor.cancel()
                guard path.status == .satisfied else { return continuation.resume(returning: .offline) }
                var found: UnsafeMutablePointer<addrinfo>?
                let resolves = getaddrinfo("api.anthropic.com", "443", nil, &found) == 0
                found.map(freeaddrinfo)
                continuation.resume(returning: resolves ? .answers : .connected)
            }
            monitor.start(queue: DispatchQueue(label: "Nirux.network"))
        }
    }

    /// Tells a terminal the display it is on (see `TerminalDisplayID`).
    var sendTerminalDisplay: @MainActor (_ session: InMemoryTerminalSession, _ display: CGDirectDisplayID) -> Void = {
        TerminalDisplayID.send($1, to: $0)
    }

    /// The home folder: agent skills install into it, the Getting Started
    /// checklist reads it, a workspace with no folder of its own opens in it.
    var homeDirectory: @MainActor () -> String = { NSHomeDirectory() }

    /// The agent CLIs a Nirux terminal would find.
    var installedAgents: @MainActor (_ home: String) -> AgentCLIAvailability = { AgentCLILocator.locate(home: $0) }
    var gitHubStatus: @MainActor (_ home: String) -> GitHubCLIStatus = { InstallTools.locate(home: $0).gitHub }

    /// Writes Nirux's hooks into the agents' settings and reads back what
    /// they hold. Tests replace it: they never touch the real ~/.claude.
    var writeAgentHooks: @MainActor () -> AgentHooksStatus = {
        AgentHookInstaller.installAll(claudeStatusLine: NiruxApp.savedClaudeStatusLineOption())
        return AgentHookInstaller.status()
    }

    /// Where Claude Code's managed settings live (see ProjectMemory).
    var claudeManagedSettings: @MainActor () -> ProjectMemory.ManagedFolders = { .system }

    /// Moves a deleted memory's file to the Trash. Called off the main
    /// thread.
    var trash: ProjectMemory.Trash = ProjectMemory.systemTrash

    /// Chromium browsers to offer the cookie import for: those that ran
    /// here. The click says when none of their profiles has cookies.
    var cookieBrowsers: @MainActor () -> [CookieImporter.Browser] = { CookieImporter.browsersToOffer() }

    /// Their profiles with a cookie database, read once the user asked, off
    /// the main thread (a macOS privacy prompt or a stalled volume would
    /// hold it), handed back on it.
    var cookieSources: @MainActor (_ completion: @escaping @MainActor @Sendable ([CookieImporter.Source]) -> Void) -> Void = {
        ShellSideEffects.readCookieSources(then: $0)
    }

    /// What a first launch finds on this Mac (`FirstRunScan`), read off the
    /// main thread, handed back on it.
    var firstRunScan: @MainActor (_ home: String, _ found: @escaping @MainActor @Sendable (FirstRunScan) -> Void) -> Void = { home, found in
        Task { found(await Task.detached(priority: .userInitiated) { FirstRunScan.onThisMac(home: home) }.value) }
    }

    /// How long reading the profiles may take before the import stops
    /// waiting and can be asked again.
    var cookieReadTimeout: TimeInterval = 20

    /// Reads the browser's key from the Keychain and imports the profile's
    /// cookies.
    var importCookies: @MainActor (CookieImporter.Source) async throws -> CookieImporter.ImportResult = { source in
        try await CookieImporter.importCookies(from: source, into: WebViewColumn.sharedDataStore)
    }

    /// Zero during a press, otherwise seconds since the last left mouse-up,
    /// including one a button's or a menu's tracking took from the app.
    var secondsSinceMouseUp: @MainActor () -> TimeInterval = {
        if NSEvent.pressedMouseButtons & 1 != 0 { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseUp)
    }

    /// A drag's own ticks (`HeldPress`) on or off: tests post theirs.
    var runsDragTicks: @MainActor (_ on: Bool) -> Void = { on in
        if on { NSEvent.startPeriodicEvents(afterDelay: 0.15, withPeriod: HeldPress.tickPeriod) } else { NSEvent.stopPeriodicEvents() }
    }

    /// This build's number (`CFBundleVersion`); 0 for a development build.
    var installedBuild: @MainActor () -> Int = { Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0 }

    /// Where the card after an update keeps the last build it showed: in the
    /// state folder, which `NIRUX_STATE_DIR` moves.
    var whatsNewSeenFile = Persistence.stateDirectory.appendingPathComponent("whats-new-seen")

    /// macOS's "Reduce motion" (System Settings › Accessibility › Display).
    var reducesMotion: @MainActor () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// The transparency level drawn: the one picked, made opaque where macOS
    /// asks (Reduce transparency, Increase contrast; CI's runners do).
    var drawnTransparency: @MainActor (InterfaceTransparency) -> InterfaceTransparency = { $0.effectiveNow() }

    /// `step` after a motion's `duration`, on time once the change is
    /// committed (`ColumnState.afterCommit`). Tests run the steps
    /// themselves, rather than waiting a time.
    var afterCommit: @MainActor (_ duration: CFTimeInterval, _ step: @escaping @MainActor () -> Void) -> Void = {
        ColumnState.afterCommit($0, $1)
    }

    /// macOS draws its glass (26 and later), which refracts what passes
    /// under it. CI's macOS 15 draws none.
    var drawsGlass: @MainActor () -> Bool = { GlassView.systemHasGlass }

    /// Nirux is the app in front. Tests set it: an xctest never is.
    var appIsActive: @MainActor () -> Bool = { NSApp.isActive }

    /// Pops `menu` up at `point` in `view` (a test's own records it: a
    /// real pop-up waits for the user).
    var popUpMenu: @MainActor (_ menu: NSMenu, _ point: NSPoint, _ view: NSView) -> Void = { menu, point, view in
        menu.popUp(positioning: nil, at: point, in: view)
    }

    /// Whether any of the window shows on screen: not minimized, not
    /// covered, its display not asleep.
    var windowShows: @MainActor (NSWindow?) -> Bool = { $0?.occlusionState.contains(.visible) ?? false }

    /// Takes a line of the stale-rows log (see `SidebarStaleLog`).
    /// Nothing, until the shell follows the system: the app's writes it
    /// to the system log, a test's shell writes none.
    var logSidebarState: @MainActor (String) -> Void = { _ in }

    /// Takes a line about a Mission message waiting too long for a prompt
    /// (`waitingMissionMessages`): the app's shell writes it to the system
    /// log, a test's shell writes none.
    var logMissionWait: @MainActor (String) -> Void = { _ in }

    var recordMissionHold: @MainActor (String, MissionHold.Record) -> Void = { _, _ in }
    var notifyMissionHold: @MainActor (String, String, Int, String) -> Void = { _, _, _, _ in }

    /// Hands a Mission message to a running Codex's own queue
    /// (`CodexQueue`); `done` comes on the main queue.
    var queueCodexMessage: @MainActor (
        _ request: CodexQueue.Request, _ done: @escaping @MainActor @Sendable (CodexQueue.Outcome) -> Void
    ) -> Void = { CodexQueue.send($0, done: $1) }

    var queueLeadMessage: @MainActor (
        CodexQueue.Request, @escaping @MainActor @Sendable () async -> Bool, @escaping @MainActor @Sendable (CodexQueue.Outcome) -> Void
    ) -> Void = { CodexQueue.send($0, authorize: $1, done: $2) }

    /// Calls back at each click or scroll the app receives, until stopped;
    /// the events go on as they were. Keys come through the app's key
    /// interceptor, which consumes the terminals' own. Tests watch
    /// nothing.
    var watchUserInput: @MainActor (@escaping @MainActor () -> Void) -> Any? = { seen in
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel]) { event in
            MainActor.assumeIsolated { seen() }
            return event
        }
    }
    var stopWatchingUserInput: @MainActor (Any) -> Void = { NSEvent.removeMonitor($0) }

    /// Hands each scroll the app receives to `takes` before the view under
    /// the pointer; one it takes goes no further (`StripSwipe`). Stopped by
    /// `stopWatchingUserInput`.
    var watchScrolls: @MainActor (@escaping @MainActor (NSEvent) -> Bool) -> Any? = { takes in
        NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            MainActor.assumeIsolated { takes(event) } ? nil : event
        }
    }

    /// Whether System Settings' "Swipe between pages" scrolls with two
    /// fingers, which the strip's swipe follows.
    var swipesBetweenPages: @MainActor () -> Bool = { NSEvent.isSwipeTrackingFromScrollEventsEnabled }

    /// Tells a column's terminal whether it is on screen, so it draws or
    /// rests (see `NiruxShellView.syncTerminalOcclusion`).
    var setSurfaceVisible: @MainActor (ColumnState, Bool) -> Void = { column, visible in
        column.terminalView?.setSurfaceVisible(visible)
    }

    var openCloudSettings: @MainActor () -> Void = { NSApp.sendAction(#selector(NiruxApp.showCloudSettings(_:)), to: nil, from: nil) }
    var pairPhone: @MainActor () -> Void = { NSApp.sendAction(#selector(NiruxApp.showAddDevice(_:)), to: nil, from: nil) }

    /// Opens a link in the default browser.
    var openURL: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }

    /// See `Agreement.readMerges`. Called off the main thread.
    var readMerges: @Sendable (_ repository: String, _ since: TimeInterval) -> (merges: [Agreement.Merge], failure: GitHub.CLI.Failure?) = {
        Agreement.readMerges(of: $0, since: $1)
    }

    /// Reads a repository for `change_setup`. Called off the main thread.
    var gitHub: GitHub.CLI.Runner = GitHub.CLI.installed

    /// Reruns the failed jobs of a GitHub Actions run: nil once GitHub
    /// accepted it, else why not. Called off the main thread.
    var rerunFailedJobs: @Sendable (CIFailure.Run) -> String? = { CIFailure.rerun($0) }

    /// Reads a failed run to tell a flaky failure from a real one (`gh`,
    /// the local repository, a model: see `CITriageInvestigation`). Tests
    /// replace it: a flow test reaches neither GitHub nor `claude`.
    /// The second parameter says, before anything goes to the model,
    /// whether the triage is still on.
    var investigateCIFailure: @Sendable (
        CITriageInvestigation.Request, _ isStillWanted: @escaping @Sendable () async -> Bool
    ) async -> CITriageInvestigation.Outcome = { request, isStillWanted in
        await CITriageInvestigation.investigate(request, isStillWanted: isStillWanted)
    }

    /// The native notification of a pull request whose checks failed, with
    /// why the failure looks flaky when it does. Tests replace it: xctest
    /// must never reach UNUserNotificationCenter.
    var notifyCIFailure: @MainActor (_ banner: CIFailureBanner, _ flakyReason: String?) -> Void = { banner, flakyReason in
        NiruxNotifier.shared.postCIFailure(
            workspaceID: banner.workspaceID, workspaceTitle: banner.workspaceTitle, pullRequest: banner.pullRequest,
            checkNames: banner.checkNames, flakyReason: flakyReason
        )
    }

    /// Looks for the claude Branch Review's Explain runs, and its account
    /// (`claude --help`, `claude auth status`). Called off the main thread.
    var checkExplain: @Sendable () -> BranchReview.ExplainAvailability = { BranchReview.ExplainAvailability.check() }

    /// How long routing a new workspace waits for git (see SpaceRouting).
    /// Tests on a busy machine wait longer.
    var routingTimeout: TimeInterval = FolderIdentity.routingTimeout
    /// How long a Lead's create_space or edit_space may wait for git to name
    /// its folders: within the call's wait, or nothing changes.
    var leadAnchorWait: TimeInterval = 20

    /// The native notification for a setup script that failed (workspace
    /// id, workspace title). Tests replace it: xctest must never reach
    /// UNUserNotificationCenter.
    var notifySetupFailure: @MainActor (_ workspaceID: String, _ title: String) -> Void = { workspaceID, title in
        NiruxNotifier.shared.postSetupFailure(workspaceID: workspaceID, workspaceTitle: title)
    }

    /// Posts what went wrong with a session an iPhone started (its
    /// workspace id when it opened, the reason).
    var notifyPhoneStart: @MainActor (_ workspaceID: String?, _ reason: String) -> Void = {
        NiruxNotifier.shared.postPhoneStart(workspaceID: $0, reason: $1)
    }

    /// Posts the notification of a Mission question that came to the user
    /// (workspace id, title, column, question). Tests replace it: xctest
    /// must never reach UNUserNotificationCenter.
    var notifyMissionQuestion: @MainActor (_ workspaceID: String, _ title: String, _ column: Int, _ question: String) -> Void = {
        workspaceID, title, column, question in
        NiruxNotifier.shared.postMissionEvent(
            workspaceID: workspaceID, workspaceTitle: title, columnIndex: column, kind: .question, message: question
        )
    }

    /// Through this nonisolated function's `@Sendable` parameter, so the
    /// read doesn't inherit the caller's main-actor isolation (see
    /// MergeQueueDriver.runOffMain).
    nonisolated static func readCookieSources(then completion: @escaping @MainActor @Sendable ([CookieImporter.Source]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let sources = CookieImporter.availableSources()
            DispatchQueue.main.async { @MainActor in completion(sources) }
        }
    }

    /// Shows an app-modal alert and waits for its answer.
    var runModal: @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }

    /// Asks for a folder ("Add Repository…", "Add Folder…"): a sheet on
    /// `window` when there is one. `completion` gets nil on Cancel.
    var chooseFolder: @MainActor (
        _ prompt: String, _ window: NSWindow?, _ completion: @escaping @MainActor (String?) -> Void
    ) -> Void = { prompt, window, completion in
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = prompt
        guard let window else {
            return completion(panel.runModal() == .OK ? panel.url?.path : nil)
        }
        panel.beginSheetModal(for: window) { response in
            completion(response == .OK ? panel.url?.path : nil)
        }
    }

    /// Quits Nirux, through `applicationShouldTerminate`, from the next
    /// turn of the run loop. Never from a main-queue block: a quit that waits
    /// (`.terminateLater`) runs AppKit's modal loop inside it, and the main
    /// queue never runs another block until that one ends, so the answer it
    /// waits for would never come.
    var requestQuit: @MainActor () -> Void = {
        // The main run loop runs it on the main thread; Swift 6.1 types the
        // block as nonisolated.
        RunLoop.main.perform(inModes: [.default, .modalPanel]) {
            MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
    }

    /// Brings Nirux to the front for a question it may ask while hidden.
    /// Tests leave the app where it is.
    var comeToFront: @MainActor () -> Void = {
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Asks whether to stop the running merge queues and quit, `confirm`
    /// on the destructive button: a sheet on the window when it is on
    /// screen, else an alert. `answer` gets true to quit. Never waits in
    /// the caller: AppKit waits for the answer.
    var confirmQuitWithMergeQueue: @MainActor (
        _ message: String, _ details: String, _ confirm: String, _ window: NSWindow?,
        _ answer: @escaping @MainActor (Bool) -> Void
    ) -> Void = { message, details, confirm, window, answer in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = details
        alert.addButton(withTitle: "Keep Running")
        alert.addButton(withTitle: confirm).hasDestructiveAction = true
        guard let window, window.isVisible, !window.isMiniaturized, window.attachedSheet == nil else {
            answer(alert.runModal() == .alertSecondButtonReturn)
            return
        }
        alert.beginSheetModal(for: window) { response in
            answer(response == .alertSecondButtonReturn)
        }
    }
}

extension NiruxShellView {
    /// An app-modal alert, through `sideEffects` so tests can answer it.
    @discardableResult
    func runModal(_ alert: NSAlert) -> NSApplication.ModalResponse {
        sideEffects.runModal(alert)
    }
}
