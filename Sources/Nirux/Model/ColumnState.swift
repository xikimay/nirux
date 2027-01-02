import AppKit
import GhosttyTerminal

// DropTargetView lives in Views/ColumnInternalViews.swift — NSView
// subclasses don't belong in the model layer.

/// A single column in a workspace — terminal or webview
@MainActor
final class ColumnState {
    /// Stable identity (unlike ObjectIdentifier, never reused after close).
    let id = UUID()
    let view: NSView
    var terminalView: TerminalView?
    /// Called on the main thread just before its shell starts: its
    /// workspace may give it a size first (see
    /// `NiruxShellView.sizeTerminalOffScreen`).
    var onShellStarting: (() -> Void)?
    /// Its terminal has a Ghostty surface.
    private(set) var hasSurface = false
    private(set) var surfaceGeneration = UUID()
    var webViewColumn: WebViewColumn?
    var editorColumn: EditorColumn?
    var noteTurn: AgentNoteTurn?
    /// A wake went into its Claude and the turn it started isn't over:
    /// when it went, and the last key its terminal had then
    /// (`PtySession.lastInputAt`). In memory only, as the turn.
    var wakeTurn: (wokeAt: TimeInterval, inputAt: TimeInterval, codexPromptDigest: String?)?

    func wakeWent(at now: TimeInterval, codexPrompt: String? = nil) {
        wakeTurn = (now, pty?.lastInputAt ?? 0, codexPrompt.map(CodexLaunch.promptDigest))
    }

    /// The turn `claude` ended here at `time`: when the wake before it
    /// went, if one did, and whether the turn is that wake's own: the
    /// Claude it went into, and no key in its terminal since (the user's
    /// Esc or prompt, a message Nirux typed). Either way that wake is over.
    func takeWakeTurn(endedAt time: TimeInterval, by claude: ProcessInstance?) -> (wokeAt: TimeInterval, isItsOwn: Bool)? {
        guard let turn = wakeTurn, turn.wokeAt <= time else { return nil }
        wakeTurn = nil
        let itsClaude = claude.map { $0.startedAt <= turn.wokeAt } ?? true
        return (turn.wokeAt, itsClaude && turn.inputAt == pty?.lastInputAt)
    }

    /// The workspace's front editor column (`WorkspaceState.front`), not one of its row.
    var isFront = false {
        didSet { editorColumn?.isFront = isFront }
    }
    /// The Project Board this column shows.
    private(set) var projectBoard: ProjectBoardController?
    /// The branch this column reviews.
    private(set) var branchReview: BranchReviewController?
    /// A waiting task's only column, until it starts: what it waits for.
    private(set) var waitingTask: WaitingTaskView?
    /// Column width as a fraction of the columns viewport (0.15…2.0).
    /// Freeform (drag the resize handles); the ColumnWidth presets are just
    /// named stops the width cycler snaps to.
    var widthFraction: CGFloat = ColumnWidth.half.fraction {
        didSet { if oldValue == ColumnWidth.full.fraction { unfitFraction = nil } }
    }
    /// Its width in the row, kept while it is the front column
    /// (`WorkspaceState.bringToFront`): it docks back at it.
    var rowWidthFraction: CGFloat?
    /// The width a fit to the window (`toggleFit`) comes back to, while
    /// the column stays fitted.
    private(set) var unfitFraction: CGFloat?
    private(set) var pty: PtySession?
    /// Close in flight: ⌘W removes the column after its exit animation.
    var isClosing = false
    var onCwdChanged: ((String) -> Void)?
    var onTitleChanged: (() -> Void)?
    /// Fires when the agent asks for attention (hook-routed turn end /
    /// permission prompt while the user isn't watching this column).
    /// The agent asks for the user (alert), with why when known.
    var onAgentAttention: ((AgentAttentionReason?) -> Void)?
    var onLaunchFailure: ((ColumnState) -> Void)?
    /// An agent that says its state (OSC 7501) reported its turn over:
    /// Codex or Antigravity done or idle. A Mission message may go to it.
    var onProgramTurnOver: (() -> Void)?
    /// The user typed a prompt to its agent (`PtySession.onUserPrompt`).
    var onUserPrompt: ((TimeInterval) -> Void)?
    /// See `PtySession.onUserMessage`.
    var onUserMessage: ((PtySession.UserMessage) -> Void)?

    /// Fires when the user cmd-clicks an http(s) link in the terminal —
    /// the workspace opens it in a browser column.
    var onOpenURL: ((String) -> Void)?

    /// Fires when the user cmd-clicks a file: link in the terminal — the
    /// workspace routes it into an editor column at the optional line.
    var onOpenFile: ((String, Int?) -> Void)?

    /// Fires (main queue) when the terminal prints a local dev-server URL.
    /// The workspace decides whether it becomes a proposal chip.
    var onLocalServerURLDetected: ((LocalServerURL) -> Void)?
    var onLocalServerChipOpen: ((LocalServerURL, _ isIsolated: Bool) -> Void)?
    var onLocalServerChipDismiss: ((LocalServerURL) -> Void)?
    private var localServerChip: LocalServerChipView?

    /// Stable identity injected into the terminal environment as
    /// NIRUX_AGENT_UUID — Claude/Codex hook events carry it back so
    /// AgentHookCenter can route them to THIS column. Persisted across
    /// restarts; survives shell restarts (same terminal spec).
    let agentUUID: String?

    private var codexSessionTracker = ForegroundSessionTracker.codex
    private var agySessionTracker = ForegroundSessionTracker.agy
    private var claudeSessionTracker = ClaudeSessionTracker()
    /// State this agent column was restored from — saved as-is while its
    /// launch command hasn't started the agent yet (see
    /// `NiruxShellView.isLaunchingRestoredAgent`), then dropped.
    var restoredColumn: PersistedColumn?
    /// The restored agent this column starts when it resumes; no shell runs
    /// until then (ColumnState+DeferredAgent.swift).
    private(set) var deferredAgent: DeferredAgentLaunch?
    /// The user asked the column to resume its agent (its notice).
    var onResumeDeferredAgent: (() -> Void)?
    var deferredAgentOverlay: ShellExitedOverlay?
    /// Over the terminal while Nirux Cloud holds its task (ColumnState+Cloud.swift).
    var cloudOverlay: CloudTaskOverlay?
    /// Over the terminal while the user looks at an agent its session started (NiruxShellView+SessionAgents.swift).
    var agentView: SessionAgentView?
    /// Agents whose transcript was lost while it was read.
    var unreadableAgents: Set<String> = []

    /// Terminal title from OSC 0/2 (agent context, vim filename, etc.)
    var terminalTitle: String? {
        didSet { title = terminalTitle ?? "" }
    }

    // MARK: - Header (pushes the terminal down)
    /// A terminal column's header; the other types own theirs.
    private(set) var terminalHeader: ColumnHeaderView?
    /// The column's header, whatever its type (see `ColumnHeaderView`).
    var header: ColumnHeaderView? {
        terminalHeader ?? webViewColumn?.header ?? editorColumn?.header ?? projectBoard?.view.header
            ?? branchReview?.view.header
    }
    /// What a terminal is and where, for Global Search and Session History
    /// ("claude · ~/repo", "claude (not resumed) · ~/repo"): its title and
    /// its folder's last two parts. Empty before its first refresh.
    var titleText: String {
        guard pty != nil else { return "" }
        let shown = deferredAgent == nil || title.isEmpty ? title : "\(title) (not resumed)"
        return [shown, folder.abbreviatedPath(maxComponents: 2)].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// The terminal header's title, kept while a sleeping column has no
    /// header yet (`updateHeaderTitle`).
    private(set) var title = "" { didSet { showHeaderTitle() } }

    /// Who its agent is in its workspace's squad: the header shows them, not
    /// what runs.
    var seat: (name: String, role: String, face: NSImage)? {
        didSet {
            showHeaderTitle()
            if let face = seat?.face { terminalHeader?.icon = .image(face) }
        }
    }

    struct SquadReturn: Equatable {
        let thread: String
        let member: String
        let needsReconnect: Bool
    }

    var squadReturn: SquadReturn? {
        didSet {
            let help = squadReturn.flatMap { $0.needsReconnect ? SidebarSquad.reconnectHelp($0.member) : nil }
            terminalHeader?.titleLabel.setAccessibilityHelp(help)
            terminalHeader?.titleToolTip = help ?? (folder.isEmpty ? nil : folder)
            showHeaderTitle()
        }
    }

    private func showHeaderTitle() {
        if squadReturn?.needsReconnect == true {
            terminalHeader?.title = "Private · Reconnect needed"
            terminalHeader?.context = ""
            return
        }
        terminalHeader?.title = squadReturn.map { "Private · \($0.member)" } ?? seat?.name ?? title
        terminalHeader?.context = seat?.role ?? (squadReturn == nil ? "" : title)
    }

    /// The terminal's folder, whole, as last read (`updateHeaderTitle`): its
    /// title's tooltip, off the bar, which the command bar's task names.
    private(set) var folder = ""

    /// Height reserved for the terminal's header.
    var headerHeight: CGFloat {
        pty != nil ? ColumnHeaderView.height : 0
    }

    /// The header shows the column has the focus.
    func setHeaderFocused(_ isFocused: Bool) {
        header?.isFocused = isFocused
    }

    /// Session History treats this column as the holder while the old Lead is stopping.
    var relaunchingLeadSessionID: String?
    /// A Claude conversation this column was handed to resume (a Lead
    /// relaunched or promoted): saves name it until its `claude` holds it,
    /// so a quit meanwhile resumes it rather than the session it replaces.
    var handedClaudeSessionID: String?
    var leadSafetyAtLaunch: ClaudeSpaceSettings.File?
    /// Spec needed to respawn the shell after it exits.
    private var terminalSpec: (cwd: String, shell: ShellLine, environment: [String: String])?
    /// The first shell start is on its way (or done): a column restored
    /// without its agent starts one only when the agent resumes.
    private(set) var isShellStartScheduled = false
    /// What the scheduled shell runs as its command (`runAsShellCommand`).
    private var scheduledCommand: String?
    private var shellExitedOverlay: ShellExitedOverlay?
    /// Nirux ends the shell to start it again (`restartTerminal`): its exit
    /// shows no "Session ended", and nothing else starts it meanwhile.
    private(set) var isRestartingShell = false
    private(set) var shellGeneration = 0
    /// The agent launch this shell runs as its command, followed until the
    /// agent runs (ColumnState+ShellLaunch.swift).
    var shellLaunch: ShellLaunch?
    // A hung-up shell can exit before its jobs. Keep their identities
    // across retries, when a fresh process tree can no longer find them.
    private var restartProcesses: [ProcessInstance: String] = [:]
    var isShowingShellExit: Bool { shellExitedOverlay?.isHidden == false }
    /// An agent died mid-turn in the shell that still runs here
    /// (ColumnState+StuckAgent.swift).
    var agentExitOverlay: ShellExitedOverlay?
    /// The agent last seen in the foreground, and when: gone from the
    /// process table once it leaves, it exited rather than being suspended.
    var lastForegroundAgent: ForegroundProcess?
    /// Reads the process table where a terminal's own report needs it
    /// (tests give an empty one, as an ENOMEM read gives).
    var readsProcesses: () -> ProcessSnapshot = { ProcessSnapshot() }
    var lastForegroundAgentSeenAt: TimeInterval = 0
    /// The user asked to resume the agent that died mid-turn.
    var onResumeExitedAgent: (() -> Void)?
    /// The agent's state as light, laid over the column in its workspace's
    /// strip once it first shows (`WorkspaceState.light(for:)`).
    var light: EdgeGlowView?
    /// The column's shadow, under every column of its strip
    /// (`WorkspaceState.shadow(for:)`).
    var shadow: ColumnShadowView?
    /// Its card fades in (`NiruxShellView.addColumn`).
    var isArriving = false
    /// Passes in or out its card took, the last one owning it (`pass`).
    var passes = 0
    /// Moves on their way that lift its card over a neighbour (`lift`),
    /// a drop's glide included (`settle`).
    var lifts = 0
    /// The pointer holds its card by its header (`raise`).
    var isDragged = false
    /// Times its card was taken or let go, the last one owning its scale
    /// (`raise`, `settle`).
    var drags = 0
    /// Moves on their way that pass over its card, and the shade they dim
    /// it with (`lift`).
    var dims = 0
    var passShadeView: PassShadeView?

    /// ⌘F find bar, created on first use, and the terminal search it
    /// drives; a browser column's bar drives its `pageFind`
    /// (ColumnState+Find.swift).
    var findBar: FindBar?
    var terminalSearch: TerminalSearchSession?

    /// Claude session transcript this column follows, its latest usage and
    /// the header label showing it (ColumnState+AgentUsage.swift).
    var claudeTranscript: ClaudeTranscriptFollow?
    var agentUsage: ClaudeSessionUsage?
    var usageLabel: ColumnHeaderLabel?

    private func setupHeader() {
        let header = ColumnHeaderView()
        header.icon = .symbol(Theme.Symbol.terminal)
        header.menuProvider = { Self.terminalMenu() }
        header.isHidden = true
        header.titleToolTip = folder.isEmpty ? nil : folder
        view.addSubview(header)
        terminalHeader = header
        showHeaderTitle()
    }

    /// The terminal's ⋯ menu.
    private static func terminalMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ColumnHeaderView.columnItem(
            "Find in Terminal…", mainMenuAction: #selector(NiruxApp.showFind(_:))
        ) { $0.showFind() })
        menu.addItem(.separator())
        ColumnHeaderView.columnMenuItems().forEach(menu.addItem)
        return menu
    }

    /// Update the header's title, the title or the process, and its
    /// tooltip, the folder. The snapshot is only evaluated for shell
    /// titles, which fall back to the foreground process name.
    func updateHeaderTitle(snapshot: @autoclosure () -> ProcessSnapshot) {
        guard pty != nil else { return }
        if let deferredAgent {
            title = deferredAgent.launch.agent.rawValue
        } else if let termTitle = terminalTitle, !termTitle.isEmpty, !Shell.isShell(termTitle) {
            title = termTitle
        } else {
            title = pty?.foregroundProcessName(snapshot: snapshot()) ?? "shell"
        }
        // An agent waiting to resume: the folder it will launch in.
        let path = deferredAgent != nil ? launchDirectory : pty?.childCwd
        folder = path?.abbreviatedPath(maxComponents: .max) ?? ""
        if squadReturn?.needsReconnect != true { terminalHeader?.titleToolTip = folder.isEmpty ? nil : folder }
    }

    /// The terminal header's agent icon and status, from the sidebar's
    /// reading of the column, what blocks its agent on the user, and its
    /// task's station.
    func updateHeaderAgentState(_ column: ColumnInfo, wait: AgentWait?, now: TimeInterval, station: BoardStages.Station?) {
        guard let header = terminalHeader else { return }
        header.icon = seat.map { .image($0.face) } ?? .terminal(processName: column.deferredAgent?.agent.rawValue ?? column.processName)
        if isShowingShellExit || isShowingAgentExit || cloudOverlay != nil { leaveAgent() }
        agentView?.take(column.agents)
        header.status = agentView.map { .sessionAgent($0.agent.state) } ?? .agent(column, wait: wait, now: now, station: station)
    }

    /// Position the header and optionally resize terminal to fit. Called from layoutAndScroll.
    func layoutWithHeader(width: CGFloat, height: CGFloat, resizeTerminal: Bool = true) {
        if width > 0, height > 0 { ensureTerminalViews() }
        let barHeight = headerHeight
        terminalHeader?.isHidden = (barHeight == 0)

        if barHeight > 0, let header = terminalHeader {
            // Header at the top of the column (NSView: y=0 is bottom).
            let frame = NSRect(x: 0, y: height - barHeight, width: width, height: barHeight)
            if header.frame != frame {
                header.frame = frame
                header.needsLayout = true
            }
            header.layoutSubtreeIfNeeded()
        }

        // Terminal fills the remaining space below the header
        if resizeTerminal, let terminal = terminalView {
            terminal.frame = NSRect(x: 0, y: 0, width: width, height: height - barHeight)
            shellExitedOverlay?.frame = terminal.frame
            agentExitOverlay?.frame = terminal.frame
            deferredAgentOverlay?.frame = terminal.frame
            cloudOverlay?.frame = terminal.frame
            agentView?.frame = terminal.frame
        }
        roundTerminal()
        layoutFindBar()
    }

    /// Show (or hide, with nil) the "open this dev server" chip, the
    /// header's last accessory: it keeps its room before the usage label.
    func setLocalServerChip(_ url: LocalServerURL?) {
        if url != nil { ensureTerminalViews() }
        if localServerChip == nil {
            guard url != nil, let header = terminalHeader else { return }
            let chip = LocalServerChipView(frame: .zero)
            chip.onOpen = { [weak self] url, isIsolated in self?.onLocalServerChipOpen?(url, isIsolated) }
            chip.onDismiss = { [weak self] url in self?.onLocalServerChipDismiss?(url) }
            header.accessories.append(chip)
            localServerChip = chip
        }
        localServerChip?.configure(url: url)
        terminalHeader?.layoutNow()
    }

    /// True if this column is a WebView (not a terminal)
    var isWebView: Bool { webViewColumn != nil }

    /// True if this column is an Editor (Monaco-backed)
    var isEditor: Bool { editorColumn != nil }

    var isProjectBoard: Bool { projectBoard != nil }

    var isBranchReview: Bool { branchReview != nil }

    /// Escape a file path for safe pasting into a shell. Read by scalar: one
    /// `Character` can hold a letter and a `;`. Control characters go, at
    /// the cost of the path: the terminal acts on them (⌃C, Return) before
    /// the shell reads a quote.
    static func shellEscape(_ path: String) -> String {
        let plain = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/.-_"))
        let typed = path.unicodeScalars.filter { $0.properties.generalCategory != .control }
        return typed.allSatisfy(plain.contains) ? String(typed) : String(typed).shellQuoted
    }

    convenience init(cwd: String, environment: [String: String] = [:]) {
        self.init(cwd: cwd, shell: Self.plainShell, environment: environment)
    }

    /// A program a terminal starts, and its arguments.
    struct ShellLine: Equatable {
        let program: String
        let arguments: [String]
    }

    private static let plainShell = ShellLine(program: PtySession.defaultShell, arguments: ["-l"])

    /// Init for a terminal that runs a command immediately (e.g. claude --resume <id>).
    /// When the command exits, drops into an interactive shell.
    convenience init(cwd: String, command: String, environment: [String: String] = [:]) {
        // Match a normal terminal launch: interactive + login shell. This
        // ensures PATH/bootstrap logic from .zprofile/.zshrc is available
        // when Nirux restores command-backed columns after a Finder relaunch.
        self.init(cwd: cwd, shell: Self.commandShell(command), environment: environment)
    }

    /// A restored agent column whose agent waits to resume: its terminal
    /// and notice come with its first layout, its shell starts with the
    /// agent's launch command later (`startDeferredAgent`).
    convenience init(cwd: String, deferredAgent: DeferredAgentLaunch, environment: [String: String] = [:]) {
        self.init(cwd: cwd, shell: nil, environment: environment)
        self.deferredAgent = deferredAgent
    }

    /// The terminal's background opacity (Settings › Appearance ›
    /// Terminals); 1, opaque on the canvas fill.
    private(set) var terminalOpacity: Double = 1
    /// Whether the shell last said the column is on screen.
    private var terminalOnScreen = false
    /// The desktop's blur under the terminal, in place of the canvas fill,
    /// so that nothing of the window lies between them: below 100 %, on
    /// screen, once the terminal draws.
    private(set) var terminalFrost: NSVisualEffectView?

    /// Builds the terminal, its header and a sleeping agent's notice, once:
    /// a sleeping agent's column waits for its first layout.
    func ensureTerminalViews() {
        guard pty != nil, terminalView == nil else { return }
        let terminal = TerminalView(frame: .zero)
        terminal.autoresizingMask = []
        terminal.delegate = self
        // libghostty-spm takes drops on the terminal itself: Nirux's own
        // drop view underneath keeps them (paths into the PTY, none while
        // the agent waits to resume).
        terminal.unregisterDraggedTypes()
        view.addSubview(terminal)
        terminalView = terminal
        setupHeader()
        if let deferredAgent {
            showDeferredAgentNotice(deferredAgent)
            updateHeaderTitle(snapshot: ProcessSnapshot())
        }
    }

    /// Gives the terminal its Ghostty controller, once: a sleeping agent's
    /// gets it when it wakes, or on screen under a see-through terminal.
    func ensureTerminalController() {
        ensureTerminalViews()
        guard let terminal = terminalView, terminal.controller == nil, let ptySession = pty else { return }
        let cwd = terminalSpec?.cwd ?? ""
        let controller = TerminalAppearance.makeController()
        if terminalOpacity != 1 {
            controller.setTerminalConfiguration(TerminalOpacity.configuration(
                terminalOpacity, userSetsContrast: TerminalOpacity.setsContrast(controller.currentConfigSource)
            ))
        }
        terminal.controller = controller
        terminal.configuration = TerminalSurfaceOptions(
            backend: .inMemory(ptySession.terminalSession),
            workingDirectory: cwd
        )
    }

    /// Shows the terminal's background at `opacity` over the desktop's blur
    /// (`TerminalOpacity`), with the minimum contrast its own config allows;
    /// a sleeping terminal keeps it for its controller; a column without a
    /// terminal stays opaque.
    func showTerminalOpacity(_ opacity: Double, onScreen: Bool) {
        guard pty != nil else { return }
        terminalOnScreen = onScreen
        if opacity != terminalOpacity {
            terminalOpacity = opacity
            if let controller = terminalView?.controller {
                controller.setTerminalConfiguration(TerminalOpacity.configuration(
                    opacity, userSetsContrast: TerminalOpacity.setsContrast(controller.currentConfigSource)
                ))
            }
        }
        guard terminalView != nil else { return }
        // A sleeping column's terminal too: the frost waits for its surface.
        if opacity < 1, onScreen { ensureTerminalController() }
        updateTerminalFrost()
    }

    /// The frost goes in once the terminal can draw over it: before its
    /// first frame the opaque fill stays, rather than the bare blur.
    private func updateTerminalFrost() {
        let wanted = terminalOpacity < 1 && terminalOnScreen && hasSurface
        guard wanted != (terminalFrost != nil) else { return }
        if wanted {
            let frost = NSVisualEffectView()
            MainWindowContent.makeDesktopFrost(frost, in: view.bounds)
            // Blending behind the window ignores the column's rounded
            // clip: the mask holds the corners.
            frost.maskImage = Self.frostMask
            view.addSubview(frost, positioned: .below, relativeTo: nil)
            terminalFrost = frost
            view.layer?.backgroundColor = NSColor.clear.cgColor
        } else {
            terminalFrost?.removeFromSuperview()
            terminalFrost = nil
            view.layer?.backgroundColor = Theme.Color.canvas.cgColor
        }
        shadow?.isCardClear = isCardClear
    }

    /// The desktop's blur shows through the card (`terminalFrost`).
    var isCardClear: Bool { terminalFrost != nil }

    private static let frostMask = GlassView.mask(
        radius: Theme.Radius.column, in: CGSize(width: CGFloat.infinity, height: .infinity), curve: .circular
    )

    /// The terminal's surface came or went.
    func surfaceChanged(attached: Bool) {
        surfaceGeneration = UUID()
        hasSurface = attached
        updateTerminalFrost()
        roundTerminal()
    }

    /// The card's bottom corners on the terminal's own layer, rounded as
    /// the compositor draws Ghostty's surface: nothing of it lies in the
    /// corners its column clips. Ghostty swaps the layer for its own once
    /// the surface comes.
    private func roundTerminal() {
        guard let layer = terminalView?.layer else { return }
        layer.roundCardCorners(top: false)
        layer.masksToBounds = true
    }

    /// A column's view, opaque under its content in the canvas's colour,
    /// which showed there before the window could be translucent: a
    /// terminal before its first frame, or a page still loading, never
    /// lets the desktop through; only a terminal below 100 % does
    /// (`showTerminalOpacity`).
    private static func filled<View: NSView>(_ view: View) -> View {
        view.wantsLayer = true
        view.layer?.backgroundColor = Theme.Color.canvas.cgColor
        return view
    }

    /// `command` run by an interactive login shell, after the user's
    /// startup files and their direnv hook (it runs before a prompt, and -c
    /// draws none); then `userShell` takes the terminal. A shell that takes
    /// `-l` only (`Shell.loginFlagOnly`) has zsh run the command.
    static func commandShell(_ command: String, userShell: String = PtySession.defaultShell) -> ShellLine {
        let loginFlagOnly = Shell.loginFlagOnly.contains((userShell as NSString).lastPathComponent)
        let runner = loginFlagOnly ? "/bin/zsh" : userShell
        return ShellLine(
            program: runner,
            arguments: ["-i", "-l", "-c", direnvHook(of: runner) + command + "; exec \(userShell.shellQuoted)" + (loginFlagOnly ? " -l" : " -i -l")]
        )
    }

    /// What runs direnv's prompt hook in `shell`, when the startup files
    /// installed it.
    private static func direnvHook(of shell: String) -> String {
        switch (shell as NSString).lastPathComponent {
        case "zsh", "bash": "typeset -f _direnv_hook >/dev/null && _direnv_hook; "
        case "fish": "functions -q __direnv_export_eval && __direnv_export_eval; "
        default: ""
        }
    }

    /// Shared terminal init — pass extra shell args for command mode, nil
    /// to start no shell yet.
    private init(cwd: String, shell: ShellLine?, environment: [String: String]) {
        terminalSpec = (cwd, shell ?? Self.plainShell, environment)
        agentUUID = environment["NIRUX_AGENT_UUID"]
        let dropView = Self.filled(DropTargetView())
        view = dropView

        let ptySession = PtySession()
        pty = ptySession

        // File drop → paste escaped path(s) into PTY, once one runs.
        dropView.acceptsFileDrops = { [weak self] in self?.isAwaitingResume != true && self?.cloudOverlay == nil && self?.agentView == nil }
        dropView.onFileDrop = { [weak ptySession] urls in
            let paths = urls.map { Self.shellEscape($0.path) }.joined(separator: " ")
            if let data = paths.data(using: .utf8) {
                ptySession?.sendRaw(data)
            }
        }

        if shell != nil { ensureTerminalController() }

        // Forward cwd changes
        ptySession.onCwdChanged = { [weak self] path in
            self?.onCwdChanged?(path)
        }

        // Forward title changes (OSC 0/2)
        ptySession.onTitleChanged = { [weak self] title in
            self?.terminalTitle = title
            self?.onTitleChanged?()
        }

        // Forward OSC 9 (turn complete for sessions without hook coverage)
        ptySession.onOsc9Received = { [weak self] in
            self?.onAgentAttention?(nil)
        }
        ptySession.onApprovalsAbandoned = { [weak self] requests in
            requests.forEach { AgentHookCenter.shared.release($0, agentUUID: self?.agentUUID) }
        }
        ptySession.onUserPrompt = { [weak self] typedAt in
            self?.onUserPrompt?(typedAt)
        }
        ptySession.onUserMessage = { [weak self] in self?.onUserMessage?($0) }
        // Only the agent's own, in front: any program can print the sequence.
        ptySession.onProgramStatus = { [weak self, weak ptySession] status in
            guard let self, let ptySession else { return }
            guard status.agent != .codex else { return noteCodexStatus(status, in: ptySession) }
            // One read on an empty process table goes to the agy last seen in front.
            let snapshot = readsProcesses()
            guard let agy = snapshot.isEmpty ? lastForegroundAgent : ptySession.foregroundProcess(snapshot: snapshot),
                  agy.agent == status.agent, ptySession.programStatus(of: agy) != status
            else { return }
            let isUserFocused = agentUUID.flatMap { AgentHookCenter.shared.resolver?($0) }?.isUserFocused ?? false
            if let reason = ptySession.applyProgramStatus(status, from: agy.instance, isUserFocused: isUserFocused) {
                onAgentAttention?(reason)
            }
            if [.done, .idle, .error].contains(status.state) { onProgramTurnOver?() }
        }

        ptySession.onLocalServerURL = { [weak self] url in
            self?.onLocalServerURLDetected?(url)
        }

        // Shell exit → show the restart overlay over the (still visible)
        // terminal. Scrollback survives a restart.
        ptySession.onProcessExit = { [weak self] in
            self?.shellExited()
        }

        if let shell { scheduleShellStart(cwd: cwd, shell: shell, environment: environment) }
    }

    /// A resumed agent starts once its terminal has a grid, by the deadline at the latest. A new
    /// column keeps its deadline while AppKit lays out the window and wires its callbacks. Weak:
    /// a column closed meanwhile forks no shell.
    private func scheduleShellStart(cwd: String, shell: ShellLine, environment: [String: String], resuming: Bool = false) {
        isShellStartScheduled = true
        let start: @MainActor @Sendable () -> Void = { [weak self, weak pty] in
            guard let pty, pty.shellPID == nil, !pty.hasExited else { return }
            pty.onInitialViewport = nil
            self?.onShellStarting?()
            let line = self?.scheduledCommand.map { Self.commandShell($0) } ?? shell
            self?.scheduledCommand = nil
            pty.start(shell: line.program, args: line.arguments, cwd: cwd, cols: 80, rows: 24, environment: environment)
        }
        if resuming {
            pty?.onInitialViewport = { start() }
            if pty?.hasInitialViewport == true { DispatchQueue.main.async(execute: start) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: start)
    }

    /// Its agent rests as a task's does: nothing tells it to go on (`DeferredAgentLaunch.goesOn`).
    func letDeferredAgentRest() {
        guard deferredAgent?.goesOn == true else { return }
        deferredAgent?.goesOn = false
        if let notice = deferredAgent?.notice { deferredAgentOverlay?.configure(notice) }
    }

    /// The row stops saying what its agent had asked before a relaunch. The conversation still has it.
    func dismissRestingQuestion() -> Bool {
        guard deferredAgent?.asked != nil else { return false }
        deferredAgent?.asked = nil
        restoredColumn?.lastAgentQuestion = nil
        // It waited for the user: no relaunch tells it to go on.
        if restoredColumn?.lastAgentStatus == .working { restoredColumn?.lastAgentStatus = .idle }
        return true
    }

    /// Take the agent this column waits to start: its notice goes and the
    /// column no longer waits. Nil when nothing waits.
    func takeDeferredAgent() -> DeferredAgentLaunch? {
        guard let deferredAgent else { return nil }
        self.deferredAgent = nil
        ensureTerminalController()
        hideDeferredAgentNotice()
        return deferredAgent
    }

    /// Runs `command` as the command of this column's shell, as a restored
    /// agent does: nothing is typed, and a shell takes the terminal after it.
    /// A shell not started yet starts with it; a running one is hung up and
    /// started again with it.
    func runAsShellCommand(_ command: String, waitingFor jobs: RestartJobs) {
        guard let pty, pty.shellPID == nil, !pty.hasExited else { return restartTerminal(running: command, waitingFor: jobs) { _ in true } }
        guard isShellStartScheduled else { return startShell(command: command) }
        scheduledCommand = command
    }

    /// Start the shell of a column created without one.
    func startShell(command: String? = nil) {
        guard !isShellStartScheduled, let spec = terminalSpec else { return }
        ensureTerminalController()
        let shell = command.map { Self.commandShell($0) } ?? Self.plainShell
        terminalSpec = (spec.cwd, shell, spec.environment)
        scheduleShellStart(cwd: spec.cwd, shell: shell, environment: spec.environment, resuming: true)
    }

    /// Where, and with what environment, the column's shell starts.
    var launchDirectory: String? { terminalSpec?.cwd }
    var launchEnvironment: [String: String]? { terminalSpec?.environment }

    /// Directory and environment for the next shell in this terminal.
    func setLaunch(directory: String, environment: [String: String]) {
        guard let spec = terminalSpec else { return }
        terminalSpec = (directory, spec.shell, environment)
    }

    /// WebView column
    convenience init(url: String) {
        self.init(webView: WebViewColumn(url: url))
    }

    init(webView: WebViewColumn) {
        agentUUID = nil
        view = Self.filled(NSView())

        webView.autoresizingMask = [.width, .height]
        view.addSubview(webView)
        webViewColumn = webView
    }

    /// Editor column (Monaco-backed). Scoped to a workspace cwd.
    init(editorWorkspaceCwd: String) {
        agentUUID = nil
        view = Self.filled(NSView())

        let editor = EditorColumn(workspaceCwd: editorWorkspaceCwd)
        editor.autoresizingMask = [.width, .height]
        view.addSubview(editor)
        editorColumn = editor
    }

    /// Project Board column: a project's branches, agents and pull requests.
    init(projectBoard: ProjectBoardController) {
        agentUUID = nil
        view = Self.filled(NSView())

        let board = projectBoard.view
        board.autoresizingMask = [.width, .height]
        view.addSubview(board)
        self.projectBoard = projectBoard
    }

    /// A waiting task's column: no terminal, what it waits for.
    init(waitingTask: WaitingTaskView) {
        agentUUID = nil
        view = Self.filled(NSView())

        waitingTask.frame = view.bounds
        waitingTask.autoresizingMask = [.width, .height]
        view.addSubview(waitingTask)
        self.waitingTask = waitingTask
    }

    init(thread: SquadThreadView) {
        agentUUID = nil
        view = thread
        widthFraction = ColumnWidth.full.fraction
    }

    /// Branch Review column: one branch, read-only.
    init(branchReview: BranchReviewController) {
        agentUUID = nil
        view = Self.filled(NSView())

        let review = branchReview.view
        review.autoresizingMask = [.width, .height]
        view.addSubview(review)
        self.branchReview = branchReview
    }

    /// Snap to the next preset (same cycle order as before: from any
    /// freeform width, jump to whatever preset follows the nearest one).
    func cycleWidth() {
        let all = ColumnWidth.allCases
        let nearest = all.indices.min(by: {
            abs(all[$0].fraction - widthFraction) < abs(all[$1].fraction - widthFraction)
        }) ?? 0
        widthFraction = all[(nearest + 1) % all.count].fraction
        NiruxDebugLog.log("cycleWidth -> \(widthFraction)")
    }

    /// Fills the window or, filling it, goes back to the width it had
    /// (`ColumnWidth.fitToggled`).
    func toggleFit() {
        (widthFraction, unfitFraction) = ColumnWidth.fitToggled(widthFraction, unfit: unfitFraction)
    }

    /// A saved width, and the one its fit comes back to.
    func restoreWidth(_ fraction: CGFloat, unfit: CGFloat?) {
        widthFraction = fraction
        unfitFraction = fraction == ColumnWidth.full.fraction ? unfit : nil
    }

    /// AgentHookCenter entry point: the agent in this column just asked for
    /// attention — forward to the workspace-level notification wiring.
    func notifyAgentAttention(reason: AgentAttentionReason?) {
        onAgentAttention?(reason)
    }

    func prepareCodexResume(sessionID: String) {
        codexSessionTracker.prepareResume(sessionID: sessionID)
    }

    func captureCodexSession(
        sessionID: String?,
        soleInputDigest: String? = nil,
        emitterProcess: ProcessInstance?,
        snapshot: ProcessSnapshot
    ) -> Bool {
        guard let place = hookEmitterPlace(emitterProcess, snapshot: snapshot) else { return false }
        return codexSessionTracker.capture(
            sessionID: sessionID, soleInputDigest: soleInputDigest, emitterBelongsToForegroundJob: place.inForegroundJob,
            foregroundProcess: place.foreground
        )
    }

    /// Binds the conversation the column's `agy` reports in its hooks: its
    /// own, not a nested agy's that its shell tool started in its job.
    func captureAgySession(
        sessionID: String?,
        rootSessionID: String? = nil,
        at time: TimeInterval = 0,
        eventName: AgentHookEvent.Name = .sessionStart,
        emitterProcess: ProcessInstance?,
        snapshot: ProcessSnapshot
    ) -> Bool {
        guard let place = hookEmitterPlace(emitterProcess, snapshot: snapshot),
              place.foreground?.headlessAgent != .agy else { return false }
        return agySessionTracker.capture(
            sessionID: sessionID,
            rootSessionID: rootSessionID,
            eventName: eventName,
            at: time,
            terminalTurn: pty?.agyTurn.flatMap { $0.process == place.foreground?.instance ? $0.span : nil },
            emitterBelongsToForegroundJob: emitterProcess == place.foreground?.instance,
            foregroundProcess: place.foreground
        )
    }

    /// The Antigravity conversation this column's `agy` process proved it runs.
    func boundAgySessionID(of process: ProcessInstance) -> String? {
        agySessionTracker.boundSessionID(for: process)
    }

    /// Whether `agy`'s last turn ended with no hook naming its conversation,
    /// as a `!command` does (1.6.4): a `/resume` before it went unseen.
    func endedUnnamedTurn(_ agy: ProcessInstance) -> Bool {
        guard let turn = pty?.agyTurn, turn.process == agy, turn.ended != nil else { return false }
        return agySessionTracker.namedAt.map { $0 < turn.startedAt } ?? true
    }

    /// The last conversation of an `agy` here, gone or not.
    var lastAgyConversation: String? { agySessionTracker.lastSessionID ?? restoredAgy?.conversation }
    var lastAgyAt: TimeInterval? { pty?.agyTurn?.saidAt ?? restoredAgy?.at }
    /// The one its terminal had before Nirux restarted, back at its shell at `at`.
    var restoredAgy: (conversation: String, at: TimeInterval)?

    /// The process in front, and whether a hook's emitter runs in its job.
    private func hookEmitterPlace(
        _ emitterProcess: ProcessInstance?, snapshot: ProcessSnapshot
    ) -> (foreground: ForegroundProcess?, inForegroundJob: Bool)? {
        guard let pty else { return nil }
        let inForegroundJob = emitterProcess.map { pty.isProcessInForegroundJob($0, snapshot: snapshot) } ?? false
        return (pty.foregroundProcess(snapshot: snapshot), inForegroundJob)
    }

    func prepareAgyResume(sessionID: String) {
        agySessionTracker.prepareResume(sessionID: sessionID)
    }

    func persistedAgySessionID(foregroundProcess: ForegroundProcess?) -> String? {
        if let sessionID = agySessionTracker.sessionID(for: foregroundProcess) {
            return sessionID
        }
        if let foregroundProcess, foregroundProcess.interactiveAgent == .agy,
           let resumed = NiruxShellView.resumedConversation(ofAgy: foregroundProcess.arguments),
           UUID(uuidString: resumed) != nil {
            agySessionTracker.bindIfUnbound(sessionID: resumed, process: foregroundProcess.instance)
            return resumed
        }
        if foregroundProcess == nil, case .agy(.session(let sessionID)?, _, _)? = deferredAgent?.launch {
            return sessionID
        }
        return nil
    }

    func persistedCodexSessionID(foregroundProcess: ForegroundProcess?) -> String? {
        codexSessionTracker.sessionID(for: foregroundProcess)
    }

    /// The Codex thread this column's `codex` process proved it runs.
    func boundCodexSessionID(of process: ProcessInstance) -> String? {
        codexSessionTracker.boundSessionID(for: process)
    }

    /// Codex says each state once (its own cache): every one is kept, a
    /// restarted codex's first too, which may equal the last of the one
    /// before. One read on an empty process table belongs to the codex in
    /// front then, which is checked where it is read.
    private func noteCodexStatus(_ status: AgentProgramStatus, in pty: PtySession) {
        let snapshot = ProcessSnapshot()
        let front = pty.foregroundProcess(snapshot: snapshot)
        guard snapshot.isEmpty || front?.agent == status.agent else { return }
        pty.noteCodexStatus(status, from: snapshot.isEmpty ? nil : front?.instance)
        if [.done, .idle].contains(status.state) { onProgramTurnOver?() }
    }

    /// Why a Mission message can't go into the queue of this column's Codex
    /// now (`AgentStatusMachine.codexQueueRefusal`), or `.noConversation`
    /// while its `codex` proved no thread; nil when it can.
    func codexMissionRefusal(runningSince: TimeInterval, snapshot: ProcessSnapshot) -> AgentPromptRefusal? {
        guard let pty else { return .noClaude }
        if let refusal = pty.codexQueueRefusal(runningSince: runningSince, snapshot: snapshot) { return refusal }
        guard let codex = pty.foregroundProcess(snapshot: snapshot), provenCodexSessionID(of: codex) != nil else { return .noConversation }
        return nil
    }

    /// Whether this column's `codex` will never prove a thread: one started
    /// without a prompt, and not resumed (`CodexLaunch.canProve`).
    func runsUnprovableCodex(snapshot: ProcessSnapshot) -> Bool {
        guard let codex = pty?.foregroundProcess(snapshot: snapshot), codex.interactiveAgent == .codex else { return false }
        return provenCodexSessionID(of: codex) == nil && !CodexLaunch.canProve(codex)
    }

    /// The thread `process`, this column's `codex`, started with its
    /// launch prompt or resumed (see `ForegroundSessionTracker`): the one a
    /// Mission message goes to.
    func provenCodexSessionID(of process: ForegroundProcess) -> String? {
        codexSessionTracker.provenSessionID(for: process)
    }

    /// The session `foreground`, this column's `claude`, reported in its hooks.
    func claudeSessionID(of foreground: ForegroundProcess) -> String? {
        claudeSessionTracker.boundSessionID(for: foreground.instance)
    }

    func prepareClaudeResume(sessionID: String) {
        claudeSessionTracker.prepareResume(sessionID: sessionID)
    }

    /// Whether a Claude hook event comes from this column's own `claude`
    /// (see ClaudeSessionTracker) — and bind the session it reports.
    func admitClaudeHook(
        _ event: AgentHookEvent,
        foregroundProcess: ForegroundProcess?,
        snapshot: ProcessSnapshot
    ) -> ClaudeSessionTracker.Admission {
        let emitter = ClaudeSessionTracker.Emitter.placing(
            event.emitterProcess,
            foreground: foregroundProcess,
            shellPID: pty?.shellPID ?? 0,
            snapshot: snapshot
        )
        if let process = event.emitterProcess {
            // Another `claude` the launched one runs (its Bash tool, an MCP server): not the column's.
            if let launched = launchedClaude(under: foregroundProcess, snapshot: snapshot), launched.instance != process,
               !snapshot.tree(of: process.pid).contains(where: { $0.process == launched.instance }) { return .rejected }
            noteLaunchedClaude(process, under: foregroundProcess, snapshot: snapshot)
        }
        let admission = claudeSessionTracker.admit(
            event.name,
            sessionID: event.sessionID,
            source: event.source,
            emitter: emitter,
            foregroundProcess: foregroundProcess
        )
        // Follow the transcript of the session now bound to the foreground
        // `claude` — never one a subagent, teammate or nested run reports.
        if admission != .rejected, event.agentID == nil,
           let sessionID = event.sessionID,
           let foregroundProcess,
           claudeSessionTracker.boundSessionID(for: foregroundProcess.instance) == sessionID {
            if let path = event.transcriptPath.flatMap(AgentHookEvent.validTranscriptPath) {
                followClaudeTranscript(at: path, sessionID: sessionID, process: foregroundProcess.instance)
            }
        }
        return admission
    }

    /// Whether the column's `claude` runs on the login Nirux's own `claude
    /// -p` uses, as its hooks last said (`AgentHookEvent.onNiruxAccount`),
    /// of which process (another `claude` in the column starts unknown)
    /// and from which folder.
    /// `emitter`: the `claude` that said so, under its launcher when one is in front.
    private var claudeAccount: (process: ProcessInstance, emitter: ProcessInstance, onNiruxAccount: Bool, cwd: String?)?

    func noteClaudeAccount(onNiruxAccount: Bool, of process: ProcessInstance, emitter: ProcessInstance? = nil, cwd: String?) {
        claudeAccount = (process, emitter ?? process, onNiruxAccount, cwd)
    }

    /// Whether `emitter`, which sent a hook, is the column's `claude` on the
    /// login Nirux's own `claude -p` uses.
    func usesNiruxLogin(_ emitter: ProcessInstance?) -> Bool {
        claudeAccount.map { $0.onNiruxAccount && $0.emitter == emitter } ?? false
    }

    /// True when the foreground `claude` explicitly reported running on another login
    /// than Nirux's own (`onNiruxAccount == false`).
    func isClaudeOnOtherAccount(foregroundProcess: ForegroundProcess?) -> Bool {
        guard let claudeAccount, let foregroundProcess, foregroundProcess.instance == claudeAccount.process else { return false }
        return !claudeAccount.onNiruxAccount
    }

    /// Whether that login failed its last turn.
    var failedSignedOut: Bool {
        pty?.agentTurnFailure.map { $0.isSignedOut && $0.signInHeardAt == nil && usesNiruxLogin($0.emitter) } ?? false
    }

    /// The same, its `claude` still there.
    func isSignedOut(snapshot: ProcessSnapshot) -> Bool {
        guard failedSignedOut, let pty, let emitter = pty.agentTurnFailure?.emitter else { return false }
        return snapshot.isEmpty || pty.foregroundProcess(snapshot: snapshot).map { snapshot.ownsEmitter(emitter, foreground: $0) } ?? false
    }

    /// What the `claude` in front said, when it works in `repositoryRoot`
    /// (a `claude` of another project says nothing of this one). Nil: none
    /// in front, one that hasn't said, or one working elsewhere. It fails
    /// safe: nothing of the project goes to a model.
    func isClaudeOnNiruxAccount(foregroundProcess: ForegroundProcess?, inRepository repositoryRoot: String) -> Bool? {
        guard let claudeAccount, let foregroundProcess, foregroundProcess.instance == claudeAccount.process,
              let cwd = claudeAccount.cwd
        else { return nil }
        let root = (repositoryRoot as NSString).resolvingSymlinksInPath
        let folder = (cwd as NSString).resolvingSymlinksInPath
        guard folder.isInside(root) else { return nil }
        return claudeAccount.onNiruxAccount
    }

    /// Whether the event was fired by the column's own `claude` (or the real
    /// one under its launcher) for the session it confirmed (#23, #28): the
    /// sidebar may answer its PermissionRequest, and the session history
    /// may record it.
    func isFromOwnClaude(
        _ event: AgentHookEvent,
        foregroundProcess: ForegroundProcess?,
        snapshot: ProcessSnapshot
    ) -> Bool {
        guard let foregroundProcess, let sessionID = event.sessionID, !sessionID.isEmpty else { return false }
        let emitter = ClaudeSessionTracker.Emitter.placing(
            event.emitterProcess,
            foreground: foregroundProcess,
            shellPID: pty?.shellPID ?? 0,
            snapshot: snapshot
        )
        return claudeSessionTracker.approvableSessionID(emitter: emitter, foregroundProcess: foregroundProcess)
            == sessionID
    }

    /// The session the column's `claude` confirmed, if it still runs.
    func confirmedClaudeSessionID(foregroundProcess: ForegroundProcess?) -> String? {
        foregroundProcess.flatMap { claudeSessionTracker.confirmedSessionID(of: $0) }
    }

    /// The conversation a `claude` of this column confirmed through its own
    /// hooks, known even after it exited.
    func lastConfirmedClaudeSessionID(of process: ProcessInstance) -> String? {
        claudeSessionTracker.lastConfirmedSessionID(of: process)
    }

    func claudeHooksFired(by process: ProcessInstance) -> Bool {
        claudeSessionTracker.hasFiredHooks(process)
    }

    /// The last `claude` whose hooks came from under a launcher in front.
    private var launchedClaude: ForegroundProcess?

    private func noteLaunchedClaude(_ emitter: ProcessInstance, under launcher: ForegroundProcess?, snapshot: ProcessSnapshot) {
        guard launcher?.agent == nil, pty?.isProcessInForegroundJob(emitter, snapshot: snapshot) == true else { return }
        let arguments = snapshot.resolvedArguments(of: emitter.pid, maxArgs: 32)
        if arguments.isEmpty, launchedClaude?.instance == emitter { return }
        launchedClaude = ForegroundProcess(instance: emitter, name: CodingAgent.claude.rawValue, arguments: arguments)
    }

    /// The `claude` whose hooks reached this column, while `launcher`
    /// (npx's `node`) runs it in front: not one another agent there, or a
    /// script's `claude -p`, runs.
    func launchedClaude(under launcher: ForegroundProcess?, snapshot: ProcessSnapshot) -> ForegroundProcess? {
        guard let launcher, launcher.agent == nil, let pty, let launchedClaude,
              pty.isProcessInForegroundJob(launchedClaude.instance, snapshot: snapshot),
              let first = snapshot.firstDescendant(of: launcher.instance.pid, where: {
                  $0.agent != nil || $0.instance == launchedClaude.instance
              }), first.instance == launchedClaude.instance
        else { return nil }
        // A failed read cannot turn a known `claude -p` into an interactive one.
        let process = first.arguments.isEmpty ? launchedClaude : first
        return !process.arguments.isEmpty && process.interactiveAgent == .claude ? process : nil
    }

    /// The program whose state this column shows: the `claude` under the
    /// launcher in front, else what is in front. What Nirux types goes by
    /// the latter alone.
    func shownProcess(inFront foreground: ForegroundProcess?, snapshot: ProcessSnapshot) -> ForegroundProcess? {
        launchedClaude(under: foreground, snapshot: snapshot) ?? foreground
    }

    /// Whether the `claude` in front, or under the launcher in front, fired
    /// hooks here.
    func claudeHooksFired(inFront foreground: ForegroundProcess, snapshot: ProcessSnapshot) -> Bool {
        claudeHooksFired(by: foreground.instance) || launchedClaude(under: foreground, snapshot: snapshot) != nil
    }

    func persistedClaudeRestore(foregroundProcess: ForegroundProcess?) -> ClaudeSessionTracker.Restore? {
        claudeSessionTracker.restore(for: foregroundProcess)
    }

    /// Drop Codex/Claude/agy session bindings whose process was replaced, so
    /// the next save cannot hand a dead session to its successor.
    func invalidateAgentSessionsIfProcessChanged(
        foregroundProcess: ForegroundProcess?
    ) -> Bool {
        let codexChanged = codexSessionTracker.invalidateBinding(ifProcessChangedTo: foregroundProcess)
        let claudeChanged = claudeSessionTracker.invalidateBinding(ifProcessChangedTo: foregroundProcess)
        let agyChanged = agySessionTracker.invalidateBinding(ifProcessChangedTo: foregroundProcess)
        return codexChanged || claudeChanged || agyChanged
    }

    // MARK: - Shell exit / restart

    private func showShellExitedOverlay() {
        // Column closing also detaches the view — no overlay on a dead column.
        guard !isRestartingShell, view.window != nil, let terminal = terminalView else { return }
        // The overlay would cover the find bar while its field kept the
        // keyboard, and Enter would navigate instead of restarting.
        closeFindBar()
        // The shell went with the agent's notice.
        agentExitOverlay?.isHidden = true
        if shellExitedOverlay == nil {
            let overlay = ShellExitedOverlay()
            overlay.onRestart = { [weak self] in self?.restartShell() }
            view.addSubview(overlay)
            shellExitedOverlay = overlay
        }
        shellExitedOverlay?.frame = terminal.frame
        shellExitedOverlay?.isHidden = false
    }

    /// A launch's shell that ended before its agent ran (Ctrl-C in the
    /// startup files) gives the terminal to the user's shell, as its
    /// command would have; any other end shows "Session ended".
    private func shellExited() {
        guard let launch = shellLaunch, !launch.didNotStart, launch.shellGeneration == shellGeneration,
              !isRestartingShell, !isClosing, let spec = terminalSpec
        else { return showShellExitedOverlay() }
        markDidNotStart(.shellEnded)
        terminalSpec = (spec.cwd, Self.plainShell, spec.environment)
        restartShell()
    }

    /// Respawn the shell with the original spec after it exited, or running
    /// `command` in its place. No-op while the shell is alive. The new shell
    /// starts at the last known grid size and the terminal surface keeps its
    /// scrollback.
    func restartShell(running command: String? = nil) {
        guard !isRestartingShell, pty?.hasExited == true, let spec = terminalSpec else { return }
        ensureTerminalController()
        shellExitedOverlay?.isHidden = true
        let size = pty?.lastSize ?? (cols: 80, rows: 24)
        let line = command.map { Self.commandShell($0) } ?? spec.shell
        pty?.start(
            shell: line.program,
            args: line.arguments,
            cwd: spec.cwd,
            cols: size.cols > 0 ? size.cols : 80,
            rows: size.rows > 0 ? size.rows : 24,
            environment: spec.environment
        )
    }

    enum RestartJobs {
        case allDescendants, onTerminal
    }

    /// A restored column starts directly. A live terminal waits for its
    /// shell and jobs to exit before the caller can authorize the new launch.
    func restartTerminal(
        running command: String, waitingFor jobs: RestartJobs = .allDescendants, canStop: @MainActor () -> Bool = { true },
        starts: @escaping @MainActor @Sendable (_ stillRunning: [String]) -> Bool
    ) {
        guard !isRestartingShell, terminalSpec != nil else { return }
        let shellName = (PtySession.defaultShell as NSString).lastPathComponent
        var processes: [(process: ProcessInstance, name: String)] = pty?.shellPID.map { pid in
            let snapshot = ProcessSnapshot()
            if jobs == .onTerminal, let attached = snapshot.treeOnTerminal(of: pid) { return attached }
            return snapshot.tree(of: pid)
        } ?? []
        if let pid = pty?.shellPID, !processes.contains(where: { $0.process.pid == pid }),
           let shell = ProcessInstance.running(pid: pid) {
            processes.append((shell, shellName))
        }
        guard canStop(), let spec = terminalSpec else { return }
        shellGeneration += 1
        restoredColumn = nil
        defer { terminalSpec = (spec.cwd, Self.plainShell, spec.environment) }
        if takeDeferredAgent() != nil {
            if starts([]) { startShell(command: command) }
            return
        }
        for (process, name) in processes { restartProcesses[process] = name }
        isRestartingShell = true
        let hangUps = pty?.hangUpAgainIfMissed()
        NiruxShellView.waitForExit(restartProcesses.map { (process: $0.key, name: $0.value) }) { [weak self] stillRunning in
            hangUps?.cancel()
            guard let self else { return }
            self.isRestartingShell = false
            let remaining = stillRunning.isEmpty && self.pty?.hasExited != true ? [shellName] : stillRunning
            if remaining.isEmpty { self.restartProcesses.removeAll() }
            guard starts(remaining), remaining.isEmpty else {
                if self.pty?.hasExited == true { self.showShellExitedOverlay() }
                return
            }
            self.restartShell(running: command)
        }
    }
}

// MARK: - Surface

extension ColumnState: TerminalSurfaceLifecycleDelegate {
    func terminalDidAttachSurface(_ surface: TerminalSurface) { surfaceChanged(attached: true) }
    func terminalDidDetachSurface() { surfaceChanged(attached: false) }
}

extension ColumnState: TerminalSurfaceResizeDelegate {
    func terminalDidResize(columns: Int, rows: Int) { pty?.noteLaidOutGrid(cols: columns, rows: rows) }
}

// MARK: - Clipboard confirmation

extension ColumnState: TerminalSurfaceClipboardConfirmationDelegate {
    /// Ghostty asks before a paste it deems unsafe (several lines into a
    /// program without bracketed paste) and, as configured, before a
    /// program reads or writes the clipboard (OSC 52); unanswered, it
    /// refuses. Pastes and writes go through, as with libghostty-spm 1.3.1;
    /// a program asking to read the clipboard gets an empty answer.
    func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardConfirmationRequest) {
        request.respond(allow: request.kind != .osc52Read)
    }
}

// MARK: - Link opening (cmd+click / hover)

extension ColumnState: TerminalSurfaceOpenURLDelegate {
    /// Ghostty auto-detects URLs (plain text and OSC 8 hyperlinks) and
    /// forwards cmd+click here. Web links open inside Nirux as a browser
    /// column; file: links (Claude Code emits OSC 8 file:// links for
    /// paths) open inside Nirux as an editor column; anything else
    /// (mailto:, custom schemes) goes to the system handler. Routing is
    /// deferred one run-loop turn: mutating columns/focus synchronously from
    /// Ghostty's mouse callback can invalidate its event state and crash.
    func terminalDidRequestOpenURL(_ url: String, kind: TerminalOpenURLKind) {
        guard let target = TerminalLinkTarget.parse(url) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.openTerminalLink(target)
        }
    }

    private func openTerminalLink(_ target: TerminalLinkTarget) {
        switch target {
        case .web(let url):
            onOpenURL?(url.absoluteString)
        case .file(let url):
            guard let file = FileLink.parse(url) else { return }
            // Resolve symlinks so the editor's size/content checks see the
            // real target; hand non-text targets (directories, FIFOs,
            // images…) to the system like before this route existed.
            let resolved = URL(fileURLWithPath: file.path).resolvingSymlinksInPath().path
            if FileLink.opensInEditor(path: resolved) {
                onOpenFile?(resolved, file.line)
            } else {
                NSWorkspace.shared.open(url)
            }
        case .external(let url):
            NSWorkspace.shared.open(url)
        }
    }
}

extension ColumnState: TerminalSurfaceHoverLinkDelegate {
    func terminalDidUpdateHoverLink(_ url: String?) {
        (url == nil ? NSCursor.arrow : .pointingHand).set()
    }
}

enum ColumnWidth: CaseIterable {
    case full, twoThirds, half, third, quarter

    /// A fit's width, and the one to come back to: a column filling the
    /// window goes back to `unfit` (half without one); any other fills it.
    static func fitToggled(_ fraction: CGFloat, unfit: CGFloat?) -> (fraction: CGFloat, unfit: CGFloat?) {
        abs(fraction - full.fraction) < 0.001 ? (unfit ?? half.fraction, nil) : (full.fraction, fraction)
    }

    var fraction: CGFloat {
        switch self {
        case .full: 1.0
        case .twoThirds: 2.0 / 3.0
        case .half: 1.0 / 2.0
        case .third: 1.0 / 3.0
        case .quarter: 1.0 / 4.0
        }
    }
}
