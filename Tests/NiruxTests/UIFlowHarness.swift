import AppKit
import WebKit
import XCTest
@testable import Nirux

/// A Nirux window on throwaway state, for tests that drive the real UI:
/// the command palette, the sidebar menus and the panels they open. Use it
/// through `UIFlowHarness.run`.
///
/// Nothing a command does may leave the test:
/// - NIRUX_STATE_DIR points at a temporary folder (state, spaces, briefs,
///   URL history), and stays there until the window and everything it
///   deferred are gone;
/// - HOME points at a fake home folder, so the terminals' shells and git
///   read no startup or config file of the user's;
/// - merge queues lock their repository in a temporary folder, never the
///   Mac's, which ignores both;
/// - agent launches, the home folder, browser cookies and app-modal alerts
///   go through `ShellSideEffects` doubles that record what they got;
/// - the workspace sits in a temporary git repository with no remote, so
///   git, gh and the worktree clean-up never reach the network; gh finds
///   no login in the fake home, and no token in the environment.
///
/// Every wait is a bounded spin of the main run loop, never a fixed sleep:
/// work a panel sends off the main thread really runs, so a closure that
/// traps there (as in #46) crashes the test run.
@MainActor
final class UIFlowHarness {
    /// Main checkout: one commit holding README.md and `searchTarget`, plus
    /// an uncommitted change to README.md (the editor diff has something to
    /// show).
    let repo: String
    /// A linked worktree of `repo`, on `worktreeBranch`.
    let worktree: String
    let worktreeBranch = "feat/flow"
    /// Fake home folder: agent skills install here, the checklist reads it,
    /// the shells start with it.
    let home: String
    let stateDirectory: String
    /// Holds every path above, resolved (`/private/var/…`) as a shell
    /// reports its working directory.
    let root: String
    /// A committed file, the only one holding `searchNeedle`.
    static let searchTarget = "docs/search-target.txt"
    static let searchNeedle = "flow-harness-needle"
    /// The tokens gh would log in with, cleared for the tests (its
    /// configuration folder is an empty one, see TestBootstrap).
    nonisolated static let gitHubLogin = ["GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN"]

    let shell: NiruxShellView
    let window: NSWindow

    /// Shell commands requested for new agent launches, in order.
    private(set) var agentLaunches: [String] = []
    /// Launch lines of restored agents resuming, in order.
    private(set) var restoredAgentLaunches: [String] = []
    /// Launch lines of terminals restarted for an agent (Restart Lead), in
    /// order.
    private(set) var terminalRestarts: [String] = []
    /// What a restarted terminal runs in place of the agent's launch line.
    var restartedAgent = ":"
    /// `messageText` of every app-modal alert, in order.
    private(set) var alerts: [String] = []
    /// `informativeText` of every app-modal alert, in order.
    private(set) var alertDetails: [String] = []
    /// Answers to the next alerts, in order; the first button once empty.
    var alertResponses: [NSApplication.ModalResponse] = []
    /// Runs while an alert is up, before its answer: what changes meanwhile.
    var whileAlertIsUp: ((NSAlert) -> Void)?
    /// Items to pick, in order, in the next alerts that show a pop-up menu.
    var alertMenuChoices: [Int] = []
    /// The items of every alert's pop-up menu, in order.
    private(set) var alertMenuTitles: [[String]] = []
    /// Every alert's default (Return) button, "" for none, in order.
    private(set) var alertDefaultButtons: [String] = []
    /// Texts put on the clipboard, in order.
    private(set) var copiedTexts: [String] = []
    /// Links opened in the default browser, in order.
    private(set) var openedURLs: [URL] = []
    /// Folders the folder picker double returns, in order; Cancel once
    /// empty.
    var chosenFolders: [String] = []
    /// Workspaces whose setup script failure was notified.
    private(set) var setupFailures: [String] = []
    /// What went wrong with the sessions an iPhone started.
    private(set) var phoneStartNotices: [String] = []
    /// Workspaces whose Mission question came to the user and was notified.
    private(set) var missionQuestionNotices: [String] = []
    /// CI failures notified: each with why it looks flaky, when it does.
    private(set) var ciFailureNotices: [(banner: CIFailureBanner, flakyReason: String?)] = []
    /// Browser profiles the cookie double reports.
    var cookieSources: [CookieImporter.Source] = []
    /// Browsers the menu offers; the sources' browsers when nil.
    var offeredBrowsers: [CookieImporter.Browser]?
    /// The cookie double never answers the profile read.
    var cookieSourcesNeverAnswer = false
    /// Profiles the cookie double was asked to import from.
    private(set) var cookieImports: [CookieImporter.Source] = []
    /// What the cookie double throws instead of importing.
    var cookieImportError: CookieImporter.ImportError?

    /// Palette commands and sidebar menu items the current test ran, for
    /// the coverage checks (see UIFlowTestCase).
    static var itemsRun: [UIFlowCoverage.Kind: Set<String>] = [:]

    private let windowsBefore: Set<ObjectIdentifier>
    private var modalWatchdog: Timer?

    /// Runs `body` on a fresh harness, then tears it down. The environment
    /// comes back only once the shell is gone, so nothing it deferred (a
    /// save, a shell start) can reach the real state or home folder.
    static func run(
        file: StaticString = #filePath, line: UInt = #line, _ body: @MainActor (UIFlowHarness) throws -> Void
    ) throws {
        let environment = IsolatedEnvironment()
        defer { environment.restore() }
        weak var released: NiruxShellView?
        // Before the restore, even when `body` throws.
        defer {
            let deadline = Date().addingTimeInterval(10)
            while released != nil, Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            XCTAssertNil(released, "the shell outlived its test: work it deferred could reach the real state", file: file, line: line)
            waitForChildProcesses()
        }
        try autoreleasepool {
            let harness = try UIFlowHarness(root: environment.root)
            released = harness.shell
            defer { harness.closeWindows() }
            try body(harness)
        }
    }

    /// Waits (5 s at most) until no process the test started still runs:
    /// a git or gh a background thread is spawning reads the environment,
    /// which must not change under it.
    private static func waitForChildProcesses() {
        let deadline = Date().addingTimeInterval(5)
        while liveChildProcessCount() > 0, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    /// Every child, running or ended and not reaped yet.
    static func childProcesses() -> Set<pid_t> {
        var pids = [pid_t](repeating: 0, count: 1024)
        let count = proc_listchildpids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return Set(pids.prefix(Int(max(count, 0)))).subtracting([0])
    }

    /// Children still running: `proc_pidinfo` no longer describes one that
    /// waits to be reaped.
    private static func liveChildProcessCount() -> Int {
        childProcesses().filter { pid in
            var info = proc_bsdinfo()
            return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0
        }.count
    }

    private init(root: String) throws {
        self.root = root
        repo = root + "/repo"
        worktree = root + "/repo.feat-flow"
        home = root + "/home"
        stateDirectory = root + "/state"
        try Self.makeRepository(repo, worktree: worktree, branch: worktreeBranch)

        windowsBefore = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        shell = NiruxShellView(
            frame: NSRect(x: 0, y: 0, width: 1200, height: 800), willRestoreState: false,
            rightsStore: .file(in: URL(fileURLWithPath: root).appendingPathComponent("rights"))
        )
        shell.stopHeartbeat()
        // Most stand-in agents draw no prompt box to wait for.
        shell.missionWaits.enterPatience = 0
        shell.mergeQueueLockFolder = URL(fileURLWithPath: root).appendingPathComponent("locks")
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = shell
        window.orderFront(nil)
        installDoubles()
        installModalWatchdog()

        // Fixture setup doesn't need the workspace's exit animation.
        if let homeWorkspace = shell.workspaces.first {
            shell.workspaceStore.removeWorkspace(homeWorkspace)?.containerView.removeFromSuperview()
        }
        shell.addWorkspace(title: "repo", cwd: repo)
    }

    /// Dismisses what the test left open and closes the windows it created.
    private func closeWindows() {
        modalWatchdog?.invalidate()
        // What watches a line typed there ends, and lets go of the shell.
        shell.workspaces.flatMap(\.columns).forEach { $0.pty?.markClosed() }
        shell.stopHeartbeat()
        shell.commandPalette?.dismiss()
        shell.searchPanel?.dismiss()
        shell.globalSearchPanel?.dismiss()
        shell.sessionHistoryPanel?.dismiss()
        shell.spaceSettings?.close()
        shell.filePickerPanel?.dismiss()
        shell.worktreeCleanupPanel?.dismiss()
        shell.conversationImportPanel?.dismiss()
        shell.newTaskPanel?.dismiss()
        shell.newSpacePanel?.dismiss()
        shell.missionReplyPopover?.close()
        for other in NSApp.windows where other !== window && !windowsBefore.contains(ObjectIdentifier(other)) {
            if let sheet = other.attachedSheet { other.endSheet(sheet) }
            other.orderOut(nil)
        }
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        window.close()
        window.contentView = nil
    }

    static func installArgumentRecorder(for agent: CodingAgent, in directory: String) throws -> String {
        let executable = URL(fileURLWithPath: directory + "/" + agent.rawValue)
        try "#!/bin/sh\nfor arg do printf '%s\\0' \"$arg\"; done\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return executable.path
    }

    private func installDoubles() {
        shell.mergeWaitLookUp = { _ in .success(nil) }
        shell.productLookup = { _ in .success(nil) }
        shell.productCheck = { _, _ in nil }
        shell.sideEffects.runAgentLaunch = { [weak self] _, command, _, setup, _, _ in
            self?.agentLaunches.append(setup.map { "\($0); \(command)" } ?? command)
        }
        shell.sideEffects.startRestoredAgent = { [weak self] _, command, _ in
            self?.restoredAgentLaunches.append(command)
        }
        shell.sideEffects.restartTaskTerminal = { [weak self] column, command, canStop, starts in
            guard let self else { return }
            column.restartTerminal(running: restartedAgent, canStop: {
                guard canStop() else { return false }
                terminalRestarts.append(command)
                return true
            }, starts: starts)
        }
        let restart = shell.sideEffects.restartTaskTerminal
        shell.sideEffects.restartTerminal = { column, command, starts in
            restart(column, command, { true }, starts)
        }
        shell.sideEffects.generateTaskNames = { _, _ in nil }
        shell.sideEffects.computerName = { "Studio Mac" }
        shell.sideEffects.notifyPhoneStart = { [weak self] _, reason in self?.phoneStartNotices.append(reason) }
        shell.sideEffects.listOpenIssues = { _ in nil }
        shell.sideEffects.writeAgentHooks = { AgentHooksStatus(claude: false, codex: false, installsHooks: false) }
        shell.sideEffects.homeDirectory = { [home] in home }
        shell.sideEffects.taskExecutable = { [root] agent, _ in
            agent == .grok ? nil : try? Self.installArgumentRecorder(for: agent, in: root)
        }
        shell.sideEffects.listTaskModels = { _, _ in [] }
        // Never UNUserNotificationCenter in xctest.
        shell.sideEffects.notifySetupFailure = { [weak self] workspaceID, _ in self?.setupFailures.append(workspaceID) }
        shell.sideEffects.notifyMissionQuestion = { [weak self] workspaceID, _, _, _ in self?.missionQuestionNotices.append(workspaceID) }
        shell.sideEffects.notifyCIFailure = { [weak self] banner, flakyReason in self?.ciFailureNotices.append((banner, flakyReason)) }
        // Neither GitHub nor a model: a test that turns the triage on brings its own reader.
        shell.sideEffects.investigateCIFailure = { _, _ in CITriageInvestigation.Outcome() }
        // The real Trash never gets a test's file.
        shell.sideEffects.trash = { url in try FileManager.default.removeItem(at: url) }
        shell.sideEffects.claudeManagedSettings = { [root] in
            ProjectMemory.ManagedFolders(
                preferences: URL(fileURLWithPath: root + "/managed-preferences"), settings: URL(fileURLWithPath: root + "/managed")
            )
        }
        shell.sideEffects.askNetwork = { .offline }
        shell.sideEffects.openURL = { [weak self] url in self?.openedURLs.append(url) }
        shell.sideEffects.comeToFront = {}
        shell.sideEffects.readMerges = { _, _ in ([], nil) }
        shell.sideEffects.gitHub = { _ in .failure(.ghMissing) }
        shell.sideEffects.rerunFailedJobs = { run in "Run \(run.id) of \(run.repository): refused by the flow test" }
        shell.sideEffects.checkExplain = { .unavailable("Explain doesn’t run in flow tests.") }
        shell.sideEffects.cookieBrowsers = { [weak self] in
            if let offered = self?.offeredBrowsers { return offered }
            let sources = self?.cookieSources ?? []
            return CookieImporter.Browser.allCases.filter { browser in sources.contains { $0.browser == browser } }
        }
        shell.sideEffects.cookieSources = { [weak self] completion in
            guard let self, !cookieSourcesNeverAnswer else { return }
            completion(cookieSources)
        }
        shell.sideEffects.importCookies = { [weak self] source in
            self?.cookieImports.append(source)
            if let error = self?.cookieImportError { throw error }
            return CookieImporter.ImportResult(imported: 2, failed: 0, source: source)
        }
        // A busy CI machine: routing must not fall back for want of git.
        shell.sideEffects.routingTimeout = 10
        shell.sideEffects.chooseFolder = { [weak self] _, _, completion in
            guard let self, !chosenFolders.isEmpty else { return completion(nil) }
            completion(chosenFolders.removeFirst())
        }
        shell.sideEffects.copyText = { [weak self] in self?.copiedTexts.append($0) }
        shell.sideEffects.runModal = { [weak self] alert in
            guard let self else { return .alertFirstButtonReturn }
            alerts.append(alert.messageText)
            alertDetails.append(alert.informativeText)
            alertDefaultButtons.append(alert.buttons.first { $0.keyEquivalent == "\r" }?.title ?? "")
            if let menu = alert.accessoryView as? NSPopUpButton {
                alertMenuTitles.append(menu.itemTitles)
                if !alertMenuChoices.isEmpty { menu.selectItem(at: alertMenuChoices.removeFirst()) }
            }
            whileAlertIsUp?(alert)
            return alertResponses.isEmpty ? .alertFirstButtonReturn : alertResponses.removeFirst()
        }
    }

    /// An app-modal window opened without the `runModal` double would wait
    /// for a click forever and hang the CI job: stop it and fail instead.
    /// The timer only fires in the modal run loop mode, so only then.
    private func installModalWatchdog() {
        let timer = Timer(timeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let modal = NSApp.modalWindow else { return }
                let texts = modal.contentView.map(Self.texts(in:)) ?? []
                XCTFail("an app-modal window bypassed ShellSideEffects.runModal: \(texts)")
                NSApp.stopModal(withCode: .cancel)
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        modalWatchdog = timer
    }

    private static func texts(in view: NSView) -> [String] {
        let own = (view as? NSTextField).map { [$0.stringValue] } ?? []
        return own + view.subviews.flatMap(texts(in:))
    }

    // MARK: - Palette

    /// Opens the palette, types `title` into it, selects that row with the
    /// arrow keys and presses Return, as a user would.
    func runPaletteCommand(_ title: String, file: StaticString = #filePath, line: UInt = #line) {
        if shell.commandPalette?.isVisible == true { shell.commandPalette?.dismiss() }
        shell.showCommandPalette()
        guard let palette = shell.commandPalette, palette.isVisible, let field = palette.searchField else {
            return XCTFail("the palette didn't open", file: file, line: line)
        }
        type(title, into: field)
        guard let position = palette.filteredActions.firstIndex(where: { $0.title == title }) else {
            return XCTFail("no palette command is titled \(title)", file: file, line: line)
        }
        for _ in 0..<position { press(.down, in: palette.panel) }
        guard palette.filteredActions[safe: palette.selectedIndex]?.title == title else {
            return XCTFail("the arrow keys didn't select \(title)", file: file, line: line)
        }
        press(.returnKey, in: palette.panel)
        // The palette closes, or turns to URL input, once the command ran.
        guard !palette.isVisible || palette.mode == .urlInput else {
            return XCTFail("Return didn't run \(title)", file: file, line: line)
        }
        Self.itemsRun[.paletteCommand, default: []].insert(title)
    }

    /// Every command the palette lists now.
    func paletteCommandTitles() -> [String] {
        paletteCommands().map(\.title)
    }

    /// A prompted session of `workspace`'s first column, in its space's ledger: Session History lists it.
    func recordSession(_ name: String, of workspace: WorkspaceState) {
        let now = Date().timeIntervalSince1970
        for (event, source) in [(AgentHookEvent.Name.sessionStart, "startup"), (.userPromptSubmit, nil)] {
            shell.sessionLedger.record(AgentSessionObservation(
                agent: .claude, sessionID: name, event: event, source: source, timestamp: now,
                agentProcess: ProcessInstance(pid: 4242, startedAt: 1), name: name, cwd: workspace.cwd,
                transcriptPath: nil, checkout: nil, pullRequest: nil, workspaceID: workspace.id,
                workspaceTitle: workspace.title, agentUUID: workspace.columns.first?.agentUUID, columnIndex: 0
            ), spaceID: workspace.profileID)
        }
    }

    func paletteCommands() -> [PaletteAction] {
        if shell.commandPalette?.isVisible == true { shell.commandPalette?.dismiss() }
        shell.showCommandPalette()
        defer { shell.commandPalette?.dismiss() }
        return shell.commandPalette?.actions ?? []
    }

    // MARK: - App

    /// Runs `body` with the app's key interceptor and menu bar on the
    /// harness window, as `applicationDidFinishLaunching` sets them up.
    func withApp(_ body: () throws -> Void) throws {
        let app = NiruxApp()
        app.shell = shell
        app.mainWindow = window
        let previousMenu = NSApp.mainMenu
        let previousDelegate = NSApp.delegate
        NSApp.mainMenu = app.makeMainMenu()
        // Menu items without a target reach the app delegate.
        NSApp.delegate = app
        let monitors = app.setupKeyInterceptor()
        defer {
            monitors.forEach(NSEvent.removeMonitor)
            NSApp.delegate = previousDelegate
            NSApp.mainMenu = previousMenu
        }
        try body()
    }

    // MARK: - Web pages

    /// Runs `script` in `webView`'s page and waits for it. Messages it posts
    /// to the app arrive first.
    static func run(_ script: String, in webView: WKWebView, file: StaticString = #filePath, line: UInt = #line) {
        let answer = PageAnswer()
        answer.isAsking = true
        webView.evaluateJavaScript(script) { _, _ in
            MainActor.assumeIsolated { answer.isAsking = false }
        }
        waitUntil("the page to run a script", timeout: 10, file: file, line: line) { !answer.isAsking }
    }

    /// Asks `webView`'s page `script` (its value a string) until `matches`
    /// accepts the answer, `timeout` at most: a page handles keys and finds
    /// after the call that sent them returns.
    static func waitForAnswer(
        _ description: String, to script: String, in webView: WKWebView, timeout: TimeInterval = 10,
        file: StaticString = #filePath, line: UInt = #line, matches: (String) -> Bool
    ) {
        let answer = PageAnswer()
        let seen = { answer.latest.map { "(the page answered \($0.debugDescription))" } ?? "(no answer)" }
        waitUntil("\(description) \(seen())", timeout: timeout, file: file, line: line) {
            if !answer.isAsking {
                answer.isAsking = true
                webView.evaluateJavaScript(script) { result, _ in
                    MainActor.assumeIsolated {
                        answer.latest = result as? String
                        answer.isAsking = false
                    }
                }
            }
            return answer.latest.map(matches) == true
        }
    }

    /// `editor`'s page once its Monaco editor exists (bridge.js posts
    /// monacoReady with it): the wait before any question to it, its first
    /// load slow on a busy runner.
    static func loadedPage(of editor: EditorColumn, file: StaticString = #filePath, line: UInt = #line) throws -> WKWebView {
        let webView = try XCTUnwrap(descendant(of: editor, as: WKWebView.self), file: file, line: line)
        waitForAnswer("the editor's page to load Monaco", to: monacoLoaded, in: webView, timeout: 30, file: file, line: line) { $0 == "loaded" }
        return webView
    }

    private static let monacoLoaded = "window.monaco && monaco.editor.getEditors().some(function (e) { "
        + "return e.getContainerDomNode().id === 'editor'; }) ? 'loaded' : ''"

    @MainActor
    private final class PageAnswer {
        var latest: String?
        var isAsking = false
    }

    // MARK: - Keyboard and fields

    enum Key {
        case returnKey, down, escape

        var code: UInt16 {
            switch self {
            case .returnKey: 0x24
            case .down: 0x7D
            case .escape: 0x35
            }
        }

        var characters: String {
            switch self {
            case .returnKey: "\r"
            case .down: String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))
            case .escape: "\u{1b}"
            }
        }
    }

    /// A key press, through the app's event dispatch: the panels read keys
    /// with local event monitors, which run for it.
    func press(_ key: Key, in target: NSWindow?) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: target?.windowNumber ?? 0,
            context: nil,
            characters: key.characters,
            charactersIgnoringModifiers: key.characters,
            isARepeat: false,
            keyCode: key.code
        ) else { return XCTFail("no key event") }
        NSApp.sendEvent(event)
    }

    /// A key press with modifiers, through the app's event dispatch and so
    /// its key interceptor. The test process never has a key window: a key
    /// the interceptor returns to AppKit reaches the menu, not the window's
    /// views. `isARepeat`: a held key's auto-repeat.
    func press(_ characters: String, keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags, isARepeat: Bool = false) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: isARepeat,
            keyCode: keyCode
        ) else { return XCTFail("no key event") }
        NSApp.sendEvent(event)
    }

    /// Replaces a field's text and tells its delegate, as typing does.
    func type(_ text: String, into field: NSTextField) {
        field.stringValue = text
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    }

    /// Types into a field and presses Return in it (its action).
    func submit(_ text: String, into field: NSTextField, file: StaticString = #filePath, line: UInt = #line) {
        field.stringValue = text
        guard let action = field.action else { return XCTFail("the field has no action", file: file, line: line) }
        NSApp.sendAction(action, to: field.target, from: field)
    }

    /// The text field with this placeholder in a visible window.
    func visibleField(placeholder: String) -> NSTextField? {
        for candidate in NSApp.windows where candidate.isVisible {
            guard let content = candidate.contentView else { continue }
            if let field = Self.descendant(of: content, as: NSTextField.self, where: { $0.placeholderString == placeholder }) {
                return field
            }
        }
        return nil
    }

    /// Waits for a visible field with this placeholder.
    func waitForField(placeholder: String, file: StaticString = #filePath, line: UInt = #line) -> NSTextField? {
        waitUntil("a field “\(placeholder)” on screen", file: file, line: line) {
            self.visibleField(placeholder: placeholder) != nil
        }
        return visibleField(placeholder: placeholder)
    }

    /// A browser profile for the cookie double.
    static func cookieSource(
        _ browser: CookieImporter.Browser, _ name: String = "Person 1", folder: String = "Default"
    ) -> CookieImporter.Source {
        CookieImporter.Source(browser: browser, profileFolder: folder, profileName: name, cookiesPath: "/nonexistent/\(folder)/Cookies")
    }

    static func descendant<View: NSView>(
        of root: NSView, as type: View.Type, where matches: (View) -> Bool = { _ in true }
    ) -> View? {
        if let view = root as? View, matches(view) { return view }
        for subview in root.subviews {
            if let found = descendant(of: subview, as: type, where: matches) { return found }
        }
        return nil
    }

    static func button(titled title: String, in root: NSView) -> NSButton? {
        descendant(of: root, as: NSButton.self) { $0.title == title }
    }

    /// Runs the item at `path` (titles, through submenus) of `menu`.
    func perform(_ path: [String], in menu: NSMenu, file: StaticString = #filePath, line: UInt = #line) {
        var current = menu
        for (depth, title) in path.enumerated() {
            guard let index = current.items.firstIndex(where: { $0.title == title }) else {
                return XCTFail("no menu item \(path[...depth].joined(separator: " ▸ "))", file: file, line: line)
            }
            let item = current.items[index]
            if depth == path.count - 1 {
                guard item.isEnabled else { return XCTFail("\(title) is disabled", file: file, line: line) }
                current.performActionForItem(at: index)
            } else if let submenu = item.submenu {
                current = submenu
            } else {
                return XCTFail("\(title) has no submenu", file: file, line: line)
            }
        }
        if let first = path.first { Self.itemsRun[.sidebarMenuItem, default: []].insert(first) }
    }

    // MARK: - Waiting

    /// The tests' one wait (`waitUntil`), for a test holding a harness.
    @discardableResult
    func waitUntil(
        _ description: String,
        timeout: TimeInterval = 30,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) -> Bool {
        NiruxTests.waitUntil(description, timeout: timeout, file: file, line: line, condition)
    }

    /// `NiruxShellView.shownReading`, for a test holding a harness.
    func shownReading() -> ProcessSnapshot { shell.shownReading() }

    /// Returns once each workspace's terminals run their shell, before a test
    /// closes them: a shell whose scheduled start fires during the close
    /// outlives its hang-up and holds the folder.
    func waitForShells(of workspaces: [WorkspaceState], file: StaticString = #filePath, line: UInt = #line) {
        let terminals = workspaces.map { $0.columns.compactMap(\.pty) }
        XCTAssertFalse(terminals.contains { $0.isEmpty }, "a workspace without a terminal", file: file, line: line)
        waitUntil("the shells started", file: file, line: line) { terminals.joined().allSatisfy { $0.shellPID != nil } }
    }

    /// The tests' one wait (`waitUntil`), as the harness's callers have it.
    @discardableResult
    static func waitUntil(
        _ description: @autoclosure () -> String,
        timeout: TimeInterval = 30,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) -> Bool {
        NiruxTests.waitUntil(description(), timeout: timeout, file: file, line: line, condition)
    }

    // MARK: - Clean-up

    /// A stub gh answering each branch's pull requests from
    /// `<root>/prs/<branch, "/" as "-">.json`, and a Trash of the test's
    /// own, returned.
    func stubCleanupTools() throws -> String {
        let gh = root + "/gh"
        try """
        #!/bin/sh
        while [ "$#" -gt 0 ]; do
            case "$1" in --head=*) branch="${1#--head=}";; --head) shift; branch="$1";; esac
            shift
        done
        file="$(dirname "$0")/prs/$(printf '%s' "$branch" | tr '/' '-').json"
        if [ -f "$file" ]; then cat "$file"; else echo '[]'; fi
        """.write(toFile: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh)
        try FileManager.default.createDirectory(atPath: root + "/prs", withIntermediateDirectories: true)
        var tools = WorktreeCleanup.Tools(ghPath: gh, timeout: 30)
        let trash = root + "/Trash"
        tools.trash = { url in
            try FileManager.default.createDirectory(atPath: trash, withIntermediateDirectories: true)
            let target = URL(fileURLWithPath: trash).appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        let stubbed = tools
        shell.worktreeCleanupTools = { stubbed }
        return trash
    }

    /// Pushed to GitHub as gh sees it: a worktree of the harness's
    /// repository on `branch` in `folder`, one commit ahead, with a merged
    /// pull request holding its tip.
    func mergedWorktree(_ branch: String, in folder: String, number: Int) throws {
        try UIFlowHarness.git(["worktree", "add", "-q", "-b", branch, folder], at: repo)
        try markBranchMerged(branch, in: folder, number: number)
    }

    func markBranchMerged(_ branch: String, in folder: String, number: Int) throws {
        try UIFlowHarness.git(
            ["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "--allow-empty", "-m", "work"], at: folder
        )
        try UIFlowHarness.git(["config", "branch.\(branch).pushRemote", "acme"], at: repo)
        let tip = try UIFlowHarness.git(["rev-parse", "HEAD"], at: folder).trimmingCharacters(in: .whitespacesAndNewlines)
        let pullRequest: [String: Any] = [
            "number": number, "state": "MERGED", "headRefOid": tip, "url": "https://github.com/acme/widgets/pull/\(number)",
            "headRepositoryOwner": ["login": "acme"], "headRepository": ["name": "widgets"]
        ]
        try JSONSerialization.data(withJSONObject: [pullRequest])
            .write(to: URL(fileURLWithPath: root + "/prs/" + branch.replacingOccurrences(of: "/", with: "-") + ".json"))
    }

    // MARK: - Repository

    private static func makeRepository(_ repo: String, worktree: String, branch: String) throws {
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        let readme = repo + "/README.md"
        try "# Flow\n".write(toFile: readme, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: repo + "/docs", withIntermediateDirectories: true)
        try "Find \(searchNeedle) here.\n".write(toFile: repo + "/" + searchTarget, atomically: true, encoding: .utf8)
        try git(["init", "-q", "-b", "main"], at: repo)
        try git(["add", "README.md", searchTarget], at: repo)
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "init"], at: repo)
        try git(["worktree", "add", "-q", "-b", branch, worktree], at: repo)
        try "# Flow\n\nEdited.\n".write(toFile: readme, atomically: true, encoding: .utf8)
    }

    /// Runs git in `directory`, never in a repository a GIT_* variable
    /// points at (`swift test` run from a git hook exports GIT_DIR) other
    /// than `environment`'s.
    @discardableResult
    static func git(_ arguments: [String], at directory: String, environment: [String: String] = [:]) throws -> String {
        let process = Process()
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }.merging(environment) { $1 }
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false"] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "git", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: text])
        }
        return text
    }
}

/// The temporary folders a harness works in, and the environment that
/// points at them: NIRUX_STATE_DIR, HOME (the shells' startup files, git's
/// config), and none of the variables that would lead them elsewhere
/// (GIT_DIR and the other GIT_* ones included).
@MainActor
private struct IsolatedEnvironment {
    let root: String
    private let saved: [String: String?]

    init() {
        // Memoized from HOME on first use: let the real one set it.
        _ = Shell.effectivePath
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-ui-flow-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = base.path.realPath ?? base.path
        for folder in ["home", "state"] {
            try? FileManager.default.createDirectory(atPath: root + "/" + folder, withIntermediateDirectories: true)
        }
        let environment = ProcessInfo.processInfo.environment
        // Claude Code's settings and memory come from the fake home only; gh
        // finds no login there, nor a token.
        let cleared = ["ZDOTDIR", "XDG_CONFIG_HOME", "RIPGREP_CONFIG_PATH", "CLAUDE_CONFIG_DIR"] + UIFlowHarness.gitHubLogin
            + environment.keys.filter { $0.hasPrefix("CLAUDE_CODE_") }
            + environment.keys.filter { $0.hasPrefix("GIT_") }
        let names = ["NIRUX_STATE_DIR", "HOME"] + cleared
        saved = Dictionary(uniqueKeysWithValues: names.map { ($0, environment[$0]) })
        setenv("NIRUX_STATE_DIR", root + "/state", 1)
        setenv("HOME", root + "/home", 1)
        cleared.forEach { unsetenv($0) }
    }

    func restore() {
        for (name, value) in saved {
            if let value { setenv(name, value, 1) } else { unsetenv(name) }
        }
        try? FileManager.default.removeItem(atPath: root)
    }
}

extension PtySession {
    /// `promptPatience` is `limit` from the Enter of the next pasted prompt on:
    /// before it, a slow machine has all its time.
    func shortenPatienceAtEnter(to limit: TimeInterval) {
        let told = onUserMessage
        onUserMessage = { [weak self] message in
            self?.promptPatience = limit
            told?(message)
        }
    }

    /// A prompt the user's click sends, its Enter with it.
    func typePromptFromUser(_ input: String) {
        notePromptFromClick()
        sendRaw(input)
    }
}

extension NiruxShellView {
    /// A reading of the processes that the shell counts as shown, as it does
    /// the one its hooks' events are applied with: a reading it began
    /// earlier then lands as one taken now (`newest`), not over what a test
    /// goes on to set from this one.
    func shownReading() -> ProcessSnapshot { noteShown(ProcessSnapshot()) }
}
