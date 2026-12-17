import AppKit

/// What resuming recorded sessions keeps on the shell (see
/// `resumeSession`).
@MainActor
final class SessionResumeState {
    /// Sessions a Resume is under way for (git reads, the confirmation,
    /// the worktree coming back): picking one again meanwhile does nothing.
    var inFlight: Set<String> = []

    /// One serial queue per repository: a Resume plans, and brings its
    /// worktree back, after the one before it in the same repository. Two
    /// `git worktree add` on one path break each other inside git, and a
    /// plan made meanwhile would open a folder still being checked out.
    /// Other repositories don't wait.
    private var queues: [String: DispatchQueue] = [:]

    func queue(for record: AgentSessionRecord) -> DispatchQueue {
        guard let repository = record.checkout.map({ $0.mainCheckout ?? $0.worktreeRoot }) else {
            return .global(qos: .userInitiated)
        }
        if let queue = queues[repository] { return queue }
        let queue = DispatchQueue(label: "nirux.session-resume", qos: .userInitiated)
        queues[repository] = queue
        return queue
    }

    /// A closed column releases its session reservation.
    private struct Launch {
        weak var column: ColumnState?
        let sessionID: String
        let at: TimeInterval
    }

    private var launches: [Launch] = []
    /// How long Resume reserves the session while its agent starts.
    static let launchGrace: TimeInterval = 30
    static let startupHoldLimit: TimeInterval = 10 * 60

    func noteLaunch(of sessionID: String, in column: ColumnState, now: TimeInterval) {
        launches.removeAll { $0.column === column || !holds($0, now: now) }
        launches.append(Launch(column: column, sessionID: sessionID, at: now))
    }

    /// Its agent ended: the column holds no session it launched.
    func forgetLaunch(in column: ColumnState) {
        launches.removeAll { $0.column === column }
    }

    func launchedSession(in column: ColumnState, now: TimeInterval) -> String? {
        launches.last { $0.column === column && holds($0, now: now) }?.sessionID
    }

    /// Its column holds the session for `launchGrace`, and on while its
    /// launch waits on the shell's startup (a passphrase, a question).
    private func holds(_ launch: Launch, now: TimeInterval) -> Bool {
        guard let column = launch.column else { return false }
        let age = now - launch.at
        return age <= Self.launchGrace || (age < Self.startupHoldLimit && column.shellLaunch?.waitsOnStartup(at: now) == true)
    }
}

/// Where a Resume as a task of its own goes: the space it hands over once
/// the workspace opens, so that a space made for it never stays empty when
/// the Resume stops at its question or fails.
typealias ResumeTaskSpace = @MainActor @Sendable (_ open: @escaping @MainActor @Sendable (_ spaceID: String) -> Void) -> Void

/// A Resume as a task of its own (the import list's).
struct ResumeAsTask {
    let space: ResumeTaskSpace
    /// A worktree's own row: a workspace open in it by then takes the
    /// conversation as a new column, as a Resume from the history would.
    var worktree: String?
}

// MARK: - Past sessions in ⌘P, and Resume

extension NiruxShellView {
    /// The current space's ended sessions, the most recently active first,
    /// left out when a column holds them (its workspace's row leads there),
    /// listed with the space's workspaces, the first few only when nothing
    /// is typed. Picking one resumes it.
    func sessionsPaletteSection(snapshot: ProcessSnapshot, now: TimeInterval) -> PaletteSection {
        let spaceID = activeProfileID
        let holders = agentSessionHolders(snapshot: snapshot)
        let agentNames = keptAgentNames()
        let records = sessionLedger
            .sessions(inSpace: spaceID, orOf: keptAgents(inSpace: spaceID), matching: AgentSessionLedger.Query(state: .ended))
            .lazy
            .filter { $0.isResumable && HeldAgentSession.find($0.sessionID, in: holders) == nil }
            .prefix(SessionHistory.paletteLimit)
        let rows = records.map { record in
            let agentName = record.workspaceID.flatMap { agentNames[$0] }
            return PaletteAction(
                icon: .agent(record.agent),
                title: SessionHistory.title(of: record, agentName: agentName),
                subtitle: SessionHistory.subtitle(of: record, now: now) { $0.abbreviatedPath() },
                shortcut: nil,
                ranking: SessionHistory.candidate(of: record, agentName: agentName)
            ) { [weak self] in
                self?.resumeSession(record, spaceID: spaceID)
            }
        }
        return PaletteSection(
            title: SessionHistory.paletteSectionTitle, rows: Array(rows), leadsWhenEmpty: true,
            emptyQueryLimit: SessionHistory.paletteEmptyQueryLimit,
            fold: PaletteFold { PaletteFold.Summary(title: SessionHistory.moreSessionsTitle(count: $0.count), subtitle: "") }
        )
    }

    /// What each column still open holds (see `HeldAgentSession`).
    func agentSessionHolders(snapshot: ProcessSnapshot) -> [AgentSessionHolder] {
        let now = ProcessInfo.processInfo.systemUptime
        let open = workspaces.filter { !$0.isClosing }
        let columns = Dictionary(open.flatMap(\.columns).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return Self.agentSessionHolders(in: open, snapshot: snapshot).compactMap { holder in
            guard let column = columns[holder.columnID], !column.isClosing else { return nil }
            var holder = holder
            holder.launchedSessionID = column.relaunchingLeadSessionID ?? sessionResume.launchedSession(in: column, now: now)
            return holder
        }
    }

    /// Every column's agents: the sessions their hooks confirmed, else the
    /// arguments they run with (the session a launch resumes); the session
    /// a restored column will resume; the one an agent died on mid-turn.
    static func agentSessionHolders(in workspaces: [WorkspaceState], snapshot: ProcessSnapshot) -> [AgentSessionHolder] {
        // The agents whose launch line names the session it resumes.
        let agentNames = Set(CodingAgent.launchable.map(\.rawValue))
        return workspaces.flatMap { workspace in
            workspace.columns.map { column in
                var holder = AgentSessionHolder(workspaceID: workspace.id, columnID: column.id)
                holder.deferredSessionID = column.deferredAgent?.launch.sessionID
                guard let pty = column.pty else { return holder }
                if let exit = pty.agentMidTurnExit, exit.agent == .claude { holder.exitedSessionID = exit.sessionID }
                guard let shellPID = pty.shellPID else { return holder }
                let foreground = pty.foregroundProcess(snapshot: snapshot)
                let confirmed = foreground.map {
                    [
                        column.confirmedClaudeSessionID(foregroundProcess: $0), column.boundCodexSessionID(of: $0.instance),
                        column.boundAgySessionID(of: $0.instance)
                    ].compactMap { $0 } + GrokCLI.sessionIDs(of: $0)
                } ?? []
                if confirmed.isEmpty {
                    holder.liveText = snapshot.descendantArguments(of: shellPID, named: agentNames).flatMap { $0 }
                        + (foreground?.arguments ?? [])
                } else {
                    // After `/clear` or `/resume`, the job in front left the
                    // session its arguments name. One stopped behind it
                    // with ^Z still holds its own.
                    holder.liveText = snapshot.descendantArguments(of: shellPID, named: agentNames, outsideForegroundJob: true)
                        .flatMap { $0 } + confirmed
                }
                return holder
            }
        }
    }

    /// Resume a recorded session of `spaceID`. A column that holds it gets
    /// the focus instead (a restored one, or one whose agent died on it,
    /// resumes it then). Otherwise `AgentSessionResume.plan` picks the
    /// folder, off the main thread; a plan with a warning asks first; a
    /// removed worktree comes back; then the agent resumes in a new column
    /// of the session's workspace, else of a workspace open on that folder,
    /// else of a new workspace. `asTask`: in a new workspace, as a task of
    /// its own (an imported conversation), in the space it hands over
    /// instead of `spaceID`; a worktree's own row joins a workspace open in
    /// it.
    func resumeSession(_ record: AgentSessionRecord, spaceID: String, asTask: ResumeAsTask? = nil) {
        // A row may have been listed a while ago.
        let record = sessionLedger.session(agent: record.agent, sessionID: record.sessionID) ?? record
        guard record.isResumable else { return showToast("This session’s id can’t be resumed", tone: .error) }
        if goToHeldSession(record) { return }
        guard sessionResume.inFlight.insert(record.key).inserted else {
            return showToast("Already resuming “\(sessionTitle(of: record))”…")
        }
        planResume(record, spaceID: spaceID, asTask: asTask)
    }

    private func planResume(_ record: AgentSessionRecord, spaceID: String, asTask: ResumeAsTask?) {
        sessionResume.queue(for: record).async {
            let plan = AgentSessionResume.planOnDisk(for: record, now: Date().timeIntervalSince1970)
            DispatchQueue.main.async { [weak self] in
                self?.continueResume(record, spaceID: spaceID, asTask: asTask, plan: plan)
            }
        }
    }

    private func continueResume(
        _ record: AgentSessionRecord,
        spaceID: String,
        asTask: ResumeAsTask?,
        plan: Result<AgentSessionResume.Plan, AgentSessionResume.Unavailable>
    ) {
        switch plan {
        case .failure(let reason):
            sessionResume.inFlight.remove(record.key)
            showToast(SessionHistory.message(reason, agent: record.agent), tone: .error)
        case .success(let plan):
            guard let warning = plan.warning else { return performResume(record, spaceID: spaceID, asTask: asTask, plan: plan) }
            // An app-modal alert, from the run loop rather than from this
            // main-queue block: the main queue would run no other block
            // until the alert is answered.
            RunLoop.main.perform(inModes: [.default]) { [weak self] in
                // On the main thread, which Swift 6.1 doesn't infer for this block.
                MainActor.assumeIsolated {
                    self?.confirmResume(record, spaceID: spaceID, asTask: asTask, plan: plan, warning: warning)
                }
            }
        }
    }

    private func confirmResume(
        _ record: AgentSessionRecord, spaceID: String, asTask: ResumeAsTask?, plan: AgentSessionResume.Plan, warning: String
    ) {
        // Return and Escape cancel: the alert comes after the git reads,
        // under keys meant for a terminal.
        guard confirmDestructiveClose(
            message: "Resume “\(sessionTitle(of: record))”?", details: [warning], confirmTitle: "Resume"
        ) else {
            sessionResume.inFlight.remove(record.key)
            return
        }
        performResume(record, spaceID: spaceID, asTask: asTask, plan: plan)
    }

    private func performResume(_ record: AgentSessionRecord, spaceID: String, asTask: ResumeAsTask?, plan: AgentSessionResume.Plan) {
        guard case .recreatedWorktree(let mainCheckout, let ref) = plan.place else {
            sessionResume.inFlight.remove(record.key)
            return openResumedSession(record, spaceID: spaceID, asTask: asTask, directory: plan.directory)
        }
        let path = plan.directory
        // Checkout hooks and large repositories can take a while.
        showToast("Bringing the worktree back at \(path.abbreviatedPath())…")
        sessionResume.queue(for: record).async {
            let recreation = AgentSessionResume.recreateWorktree(at: path, ref: ref, mainCheckout: mainCheckout)
            // A failing post-checkout hook leaves the worktree behind.
            let isBack = FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent(".git"))
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                switch recreation {
                case .alreadyBack:
                    // It appeared after the plan, while the question was up:
                    // plan from what is there now (its branch may differ).
                    return planResume(record, spaceID: spaceID, asTask: asTask)
                case .done:
                    showToast("The worktree is back at \(path.abbreviatedPath())")
                case .failed(let error):
                    guard isBack else {
                        sessionResume.inFlight.remove(record.key)
                        return showToast("Couldn’t bring the worktree back: \(error)", tone: .error)
                    }
                    showToast("The worktree is back, but git reported: \(error)", tone: .error)
                }
                sessionResume.inFlight.remove(record.key)
                openResumedSession(record, spaceID: spaceID, asTask: asTask, directory: path)
            }
        }
    }

    /// The agent resumes in `directory`: in a new column of the workspace
    /// it ran in, else of a workspace of `spaceID` open on that folder,
    /// else of a new workspace, in the space its folder belongs to, else
    /// `spaceID` (docs/design/spaces.md, "Routing"). `asTask`: in a new
    /// workspace, marked imported, in the folder the conversation ran in
    /// when it is still there inside `directory`, unless its worktree has
    /// one open by then.
    private func openResumedSession(_ record: AgentSessionRecord, spaceID: String, asTask: ResumeAsTask?, directory: String) {
        // Resumed meanwhile, by a restored column or another Resume.
        if goToHeldSession(record) { return }
        let open = asTask == nil ? workspaces.filter { !$0.isClosing } : []
        if let existing = open.first(where: { $0.id == record.workspaceID })
            ?? open.first(where: { $0.profileID == spaceID && AgentSessionResume.isSamePath($0.cwd, directory) }) {
            existing.addColumn(cwd: directory)
            guard let added = existing.columns[safe: existing.focusedIndex] else { return }
            focusWorkspace(id: existing.id, column: existing.focusedIndex)
            return launchResumedSession(record, in: existing, column: added, directory: directory)
        }
        // In flight again while git names the folder's repository: a second
        // Resume meanwhile would open a second workspace.
        guard sessionResume.inFlight.insert(record.key).inserted else { return }
        let folder = asTask == nil ? directory : Self.folderRanIn(record, inside: directory)
        let route: @MainActor @Sendable (String) -> Void = { [weak self] spaceID in
            self?.routeWorkspace(folder: folder, startedFromSpaceID: spaceID) { [weak self] decision in
                guard let self else { return }
                self.sessionResume.inFlight.remove(record.key)
                if self.goToHeldSession(record) { return }
                // A workspace already there in the space it goes to (its
                // repository's, or one opened during the hop).
                let existing = asTask == nil ? self.workspaces.first(where: {
                    !$0.isClosing && $0.profileID == decision.spaceID && AgentSessionResume.isSamePath($0.cwd, folder)
                }) : asTask?.worktree.flatMap(self.workspaceOpen(in:))
                if let existing {
                    existing.addColumn(cwd: folder)
                    guard let added = existing.columns[safe: existing.focusedIndex] else { return }
                    self.focusWorkspace(id: existing.id, column: existing.focusedIndex)
                    return self.launchResumedSession(record, in: existing, column: added, directory: folder)
                }
                self.addWorkspace(title: self.sessionTitle(of: record), cwd: folder, profileID: decision.spaceID, isImported: asTask != nil)
                guard let added = self.activeWorkspace, let first = added.columns.first else { return }
                self.launchResumedSession(record, in: added, column: first, directory: folder)
            }
        }
        if let asTask { asTask.space(route) } else { route(spaceID) }
    }

    /// `record`'s folder when it is still there inside `directory` (a
    /// package of a monorepo), else `directory`.
    private static func folderRanIn(_ record: AgentSessionRecord, inside directory: String) -> String {
        var isDirectory: ObjCBool = false
        guard let cwd = record.cwd.map({ ($0 as NSString).standardizingPath }),
              ProjectBoard.contains((directory as NSString).standardizingPath, cwd),
              FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory), isDirectory.boolValue
        else { return directory }
        return cwd
    }

    private func launchResumedSession(
        _ record: AgentSessionRecord, in workspace: WorkspaceState, column: ColumnState, directory: String
    ) {
        guard let launch = Self.launch(of: record.agent, resume: .session(record.sessionID), model: record.agentModel, in: workspace) else { return }
        resumeProduct(record, in: workspace)
        // An imported conversation joins the history as its agent starts.
        sessionLedger.importSession(record, spaceID: workspace.profileID)
        let command = resumeLaunchCommand(launch, workingDirectory: directory, in: workspace, column: column)
        sideEffects.launchAgent(column, command, record.agent, nil, sessionID: launch.sessionID)
        updateSidebar()
        focusActiveTerminal(in: window)
    }

    /// The launch line that resumes `launch` in `column`, with the space's
    /// brief: restores and Resume share it. A resumed conversation keeps
    /// the system prompt it recorded until it compacts, then rebuilds it
    /// from the flags of this launch. `workingDirectory` tells Codex the
    /// folder, which it would otherwise ask about when the one it recorded
    /// differs. The column then holds the session (see
    /// `SessionResumeState`), and the id in the agent's arguments proves it
    /// until its hooks do.
    func resumeLaunchCommand(
        _ launch: AgentLaunch, workingDirectory: String? = nil, in workspace: WorkspaceState, column: ColumnState,
        settingsFiles: [String: String]? = nil
    ) -> String {
        prepareSessionResume(launch, in: column)
        return agentCommand(
            launch, in: workspace, column: column, launchDirectory: workingDirectory ?? column.launchDirectory ?? workspace.cwd,
            resumeDirectory: workingDirectory, settingsFiles: settingsFiles
        )
    }

    func prepareSessionResume(_ launch: AgentLaunch, in column: ColumnState) {
        guard let sessionID = launch.sessionID else { return }
        sessionResume.noteLaunch(of: sessionID, in: column, now: ProcessInfo.processInfo.systemUptime)
        switch launch {
        case .claude: column.prepareClaudeResume(sessionID: sessionID)
        case .codex: column.prepareCodexResume(sessionID: sessionID)
        case .agy: column.prepareAgyResume(sessionID: sessionID)
        case .grok: break
        }
    }

    /// Brings forward the column that holds the session: a restored one
    /// resumes it then, as does one whose agent died on it. False when no
    /// column holds it.
    @discardableResult
    private func goToHeldSession(_ record: AgentSessionRecord) -> Bool {
        let held = HeldAgentSession.find(record.sessionID, in: agentSessionHolders(snapshot: ProcessSnapshot()))
            ?? recordedColumn(of: record)
        guard let held, goTo(held) else { return false }
        if held.state == .running, sessionLedger.isSuspendedClaude(record) {
            showToast("Claude is suspended in this terminal")
        }
        return true
    }

    func otherHolder(of sessionID: String, agent: CodingAgent, outside column: ColumnState, snapshot: ProcessSnapshot) -> HeldAgentSession? {
        let others = agentSessionHolders(snapshot: snapshot).filter { $0.columnID != column.id }
        if let held = HeldAgentSession.find(sessionID, in: others) { return held }
        guard let record = sessionLedger.session(agent: agent, sessionID: sessionID), let held = recordedColumn(of: record),
              held.columnID != column.id else { return nil }
        return held
    }

    /// The column the history still has the session running in, when
    /// neither its hooks nor its arguments say so: while its agent is
    /// stopped with `^Z`, or an editor opened from it is in front (and, for
    /// Codex, after `fg` until its next turn).
    func recordedColumn(of record: AgentSessionRecord) -> HeldAgentSession? {
        guard record.isActive, let agentUUID = record.agentUUID else { return nil }
        for workspace in workspaces where !workspace.isClosing {
            if let column = workspace.columns.first(where: { $0.agentUUID == agentUUID && !$0.isClosing }) {
                return HeldAgentSession(workspaceID: workspace.id, columnID: column.id, state: .running)
            }
        }
        return nil
    }

    /// Brings forward the column that holds a session; false once it is gone.
    @discardableResult
    func goTo(_ held: HeldAgentSession) -> Bool {
        guard let workspace = workspaces.first(where: { $0.id == held.workspaceID && !$0.isClosing }),
              let index = workspace.columns.firstIndex(where: { $0.id == held.columnID && !$0.isClosing })
        else { return false }
        focusWorkspace(id: workspace.id, column: index)
        let column = workspace.columns[index]
        switch held.state {
        case .running:
            break
        case .restored:
            if resumeDeferredAgent(column, in: workspace) { updateSidebar() }
        case .exited:
            resumeExitedAgent(in: workspace, column: column)
        }
        return true
    }
}
