import AppKit

// MARK: - Mission Worktrees

extension NiruxShellView {
    /// `nirux://new-worktree`: create a git worktree, move an optional
    /// handover file into it, and open a workspace. Its space is decided
    /// once the worktree exists (docs/design/spaces.md, "Routing"): its
    /// repository's space, else the parent's current space, else
    /// `requestedProfileID` (the space the requesting shell started in),
    /// else the default space, with the banner that says so.
    ///
    /// A new branch starts from origin's base branch, fetched first (see
    /// `newWorktreeStart`), unless `startsFromHead` (a stacked branch): then
    /// from `repoRoot`'s HEAD. `title` names the workspace; nil: the branch.
    func createWorktreeWorkspace(
        branch: String,
        title: String? = nil,
        repoRoot: String,
        agent: CodingAgent? = .claude,
        handoverPath: String? = nil,
        profileID requestedProfileID: String? = nil,
        parentWorkspaceID: String? = nil,
        parentAgentUUID: String? = nil,
        startsFromHead: Bool = false,
        startedOutsideNirux: Bool = false,
        confirmedCodexLaunch: ConfirmedCodexLaunch? = nil
    ) {
        // From outside Nirux, the user's click let it in.
        let call = startedOutsideNirux ? nil : Agreement.Call.toStart(at: Date().timeIntervalSince1970, by: parentWorkspaceID)
        let routesByAnchor = routesByAnchor
        // The space the repository goes to, decided as below, holds the
        // base branch its tasks start from (its board's).
        let spaces = workspaceStore.profiles
        let parentSpaceID = parentWorkspaceID.flatMap { id in workspaces.first { $0.id == id && !$0.isClosing }?.profileID }
        let stateDirectory = Persistence.stateDirectory
        DispatchQueue.global(qos: .userInitiated).async {
            let start = startsFromHead ? nil : Self.newWorktreeStart(branch: branch, repoRoot: repoRoot) {
                Self.baseBranch(
                    of: repoRoot, routesByAnchor: routesByAnchor, parentSpaceID: parentSpaceID,
                    requestedSpaceID: requestedProfileID, spaces: spaces, stateDirectory: stateDirectory
                )
            }
            let (checkout, error) = GitWorktree.createCheckout(branch: branch, repoRoot: repoRoot, newBranchStartPoint: start?.startPoint)
            let path = checkout?.path
            // A worktree an agent already works in (the branch was checked
            // out) never runs the setup script again. One opened from outside
            // Nirux runs none, and leaves it to a later request from Nirux.
            let firstSetup = !startedOutsideNirux && (path.map(SpaceSetupScript.claimFirstRun(worktree:)) ?? false)
            // Read back from the checkout: the session is named after the
            // branch it will actually work on (see `SessionName`).
            let checkedOutBranch = path.flatMap(GitWorktree.currentBranch(at:))
            // Move handover file into the worktree if provided. The path comes
            // from a URL: HandoverFile only accepts the user's own regular file
            // directly in /tmp, never a symlink or hard link.
            var deliveredHandover = false
            var handoverError: HandoverFile.TransferError?
            if let path, let handoverPath {
                switch HandoverFile.transfer(
                    from: handoverPath,
                    toDirectory: path,
                    filename: HandoverFile.filename(for: agent ?? .claude)
                ) {
                case .success:
                    deliveredHandover = true
                case .failure(let error): handoverError = error
                }
            }
            DispatchQueue.main.async { [weak self, deliveredHandover, handoverError] in
                guard let self else { return }
                // An agent retrying the same `open` after its handover was
                // delivered: focus the workspace the first request opened
                // instead of adding a duplicate agent in the same folder.
                if let handoverPath, handoverError == .cannotOpen(ENOENT),
                   let previousID = DeliveredHandovers.workspaceID(for: handoverPath),
                   self.workspaces.contains(where: { $0.id == previousID }) {
                    self.focusWorkspace(id: previousID, editorTakesKeyboard: false)
                    return
                }
                if let handoverPath, let handoverError {
                    NSLog("[Worktree] Ignored handover \(handoverPath): \(handoverError)")
                    self.presentProblem(
                        "Handover ignored for “\(branch)”",
                        "The worktree opens without it. \(handoverError.explanation)\n\n\(handoverPath)"
                    )
                }
                if let path {
                    let childWorkspaceID = UUID().uuidString
                    let childAgentUUID = UUID().uuidString
                    if deliveredHandover, let handoverPath {
                        DeliveredHandovers.record(handoverPath, workspaceID: childWorkspaceID)
                    }
                    var missionID: String?
                    var reportsToLead = false
                    // The workspace and terminal the skill names.
                    let requester = self.requestingTerminal(workspaceID: parentWorkspaceID, agentUUID: parentAgentUUID)
                    if let parent = self.validMissionParent(requester) {
                        let candidateID = UUID().uuidString
                        let request = MissionCreationRequest(
                            id: candidateID,
                            parentWorkspaceID: parent.workspaceID,
                            parentAgentUUID: parent.agentUUID,
                            childWorkspaceID: childWorkspaceID,
                            childAgentUUID: childAgentUUID,
                            childAgentKind: agent?.rawValue ?? "agent",
                            branch: branch,
                            reportsToLead: parent.isLead,
                            // The agent that asked wrote its handover.
                            startedByParent: true
                        )
                        if MissionStore.shared.create(
                            request,
                            enabled: Self.currentMissionHandoffsEnabled()
                        ) != nil {
                            missionID = candidateID
                            reportsToLead = parent.isLead
                        }
                    }
                    let decision = self.decideSpace(
                        identity: checkout, parentWorkspaceID: parentWorkspaceID, startedFromSpaceID: requestedProfileID
                    )
                    let openWorktree: @MainActor (CodingAgent?, CodexLaunchMode?) -> Void = {
                        [missionID, reportsToLead] agent, mode in
                        OwnAct(
                            kind: .start, title: title ?? branch, names: [branch, checkedOutBranch ?? branch], workspaceID: childWorkspaceID,
                            spaceID: decision.spaceID, call: call
                        ).note()
                        self.addWorkspace(
                            title: title ?? branch,
                            cwd: path,
                            agent: agent,
                            profileID: decision.spaceID,
                            workspaceID: childWorkspaceID,
                            initialAgentUUID: childAgentUUID,
                            missionID: missionID,
                            // It lists under that one, Missions on or off; under
                            // its task when that one is a sub-task: two levels at
                            // most. Its Mission, if any, stays with the asker.
                            parentWorkspaceID: requester.map { self.isSubtask($0.workspace) ? $0.workspace.parentWorkspaceID : $0.workspace.id }
                                ?? nil,
                            reportsToLead: reportsToLead,
                            deliveredHandover: deliveredHandover,
                            worktreeBranch: checkedOutBranch,
                            startedOutsideNirux: startedOutsideNirux,
                            codexMode: mode, startedByAgent: !startedOutsideNirux,
                            taskStart: TaskStart(at: Date().timeIntervalSince1970, askedBy: requester.flatMap { asker in
                                asker.column.agentUUID.map { NewTask.MissionParent(workspaceID: asker.workspace.id, agentUUID: $0) }
                            }),
                            setupScript: firstSetup ? self.setupScript(for: decision) : nil
                        )
                        self.saveState()
                        if decision.reason == .general { self.presentSpaceArrival(workspaceID: childWorkspaceID) }
                    }
                    // The first sheet approved the worktree and handover. Declining a different space's
                    // Codex mode leaves that work accessible in a plain terminal.
                    self.withConfirmedCodexLaunch(confirmedCodexLaunch, required: startedOutsideNirux && agent == .codex,
                                                  in: decision.spaceID, folder: path, ifDeclined: {
                        openWorktree(nil, nil)
                    }) { mode in openWorktree(agent, mode) }
                    // Above the banner, when there is one.
                    if let start, let fetchError = start.fetchError {
                        let from = start.startPoint == nil ? "the checkout’s HEAD" : "it as last fetched"
                        self.presentToast(
                            "Couldn’t fetch \(start.remoteBranchName): “\(branch)” starts from \(from). \(fetchError)", tone: .error
                        )
                    }
                    // A new branch's worktree can exist although git failed
                    // (a failing post-checkout hook): it opens, and git's
                    // error says what may be missing.
                    if let error {
                        NSLog("[Worktree] git reported a problem creating \(branch): \(error)")
                        self.presentProblem(
                            "“\(branch)” is open, but git reported a problem",
                            "The worktree may be incomplete.\n\n" + NewTaskPanel.lastLines(of: error, maxLines: 12)
                        )
                    }
                } else {
                    NSLog("[Worktree] Failed to create worktree for \(branch): \(error ?? "unknown")")
                    self.presentProblem(
                        "Couldn’t create worktree “\(branch)”",
                        error ?? "git worktree add failed"
                    )
                }
            }
        }
    }

    /// Non-blocking report for URL-driven actions that fail after the
    /// request was accepted (the agent's `open` already exited 0).
    func presentProblem(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = NiruxURLRequest.displaySafe(title)
        alert.informativeText = NiruxURLRequest.displaySafeLines(message)
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            runModal(alert)
        }
    }

    /// Where a `nirux://new-worktree` branch starts.
    struct NewWorktreeStart: Sendable {
        /// `refs/remotes/origin/<base>`; nil when it is missing after a
        /// failed fetch: the checkout's HEAD then.
        let startPoint: String?
        /// `origin/<base>`.
        let remoteBranchName: String
        /// Why origin's branch couldn't be fetched.
        let fetchError: String?
    }

    /// The board base branch of the space `repoRoot` goes to, decided as
    /// for its workspace (docs/design/spaces.md, "Routing"), for this repository.
    nonisolated static func baseBranch(
        of repoRoot: String, routesByAnchor: Bool, parentSpaceID: String?, requestedSpaceID: String?,
        spaces: [WorkspaceProfile], stateDirectory: URL
    ) -> String? {
        let identity = routesByAnchor ? FolderIdentity.identify(repoRoot, timeout: FolderIdentity.backgroundRoutingTimeout) : nil
        let spaceID = SpaceRouting.route(
            identity: identity, parentSpaceID: parentSpaceID, startedFromSpaceID: requestedSpaceID, spaces: spaces
        ).spaceID
        // General has no repository: whatever its board says is about none.
        guard spaceID != WorkspaceProfile.defaultID else { return nil }
        return boardBaseBranch(
            for: repoRoot, spaceID: spaceID, anchors: spaces.first { $0.id == spaceID }?.anchors ?? [],
            stateDirectory: stateDirectory
        )
    }

    /// The base branch a space's board sets for the repository holding
    /// `folder`: that repository anchor's config (docs/design/spaces.md, S12), or,
    /// in a space anchored to no repository, its one config, as before
    /// anchors: for any folder without anchors, for the repository of its
    /// default folder anchor with one. Nil when the board sets none for it.
    /// Runs git: off the main thread.
    nonisolated static func boardBaseBranch(
        for folder: String, spaceID: String, anchors: [SpaceAnchor], stateDirectory: URL
    ) -> String? {
        guard let loaded = BoardConfigStore(spaceID: spaceID, stateDirectory: stateDirectory)?.load(),
              loaded.status != .unreadable
        else { return nil }
        let timeout = FolderIdentity.backgroundRoutingTimeout
        guard !BoardSections.repositoryAnchors(anchors).isEmpty else {
            let legacy = loaded.entries.first { $0.slot == .legacy }?.config.baseBranch
            guard let defaultFolder = anchors.defaultAnchor?.folder else { return legacy }
            let repository = FolderIdentity.identify(defaultFolder, timeout: timeout)?.commonDir
            return repository != nil && FolderIdentity.identify(folder, timeout: timeout)?.commonDir == repository ? legacy : nil
        }
        guard let commonDir = FolderIdentity.identify(folder, timeout: timeout)?.commonDir else { return nil }
        // Placing schema 1's config needs the anchors' remotes; the others don't.
        let context = loaded.entries.contains { $0.slot == .legacy }
            ? BoardSections.readContext(anchors: anchors) : BoardSections.Context(anchors: anchors)
        return BoardSections.sections(loaded.entries, context: context).first { $0.commonDir == commonDir }?.config?.baseBranch
    }

    /// Origin's base branch (see `NewTask.resolveTarget`), fetched, for a
    /// branch that exists nowhere yet: one that exists opens as it is, with
    /// no fetch. Nil without origin, for a branch `create` finds, one a
    /// local branch or worktree has in another case, and what `create`
    /// refuses anyway: `create` then works as before.
    /// `baseBranch` (the space's board setting) is read only when needed.
    nonisolated static func newWorktreeStart(
        branch: String, repoRoot: String, baseBranch: () -> String?
    ) -> NewWorktreeStart? {
        // From a URL: nothing reaches git, let alone the network, before
        // `repoRoot` is a checkout's top level and `branch` a branch name
        // (a leading "-" would be an option).
        guard GitWorktree.repositoryTopLevelProblem(repoRoot) == nil,
              GitWorktree.isValidBranchName(branch, repoRoot: repoRoot),
              // Never `feat/x` next to a local `Feat/x`, which the filesystem
              // takes for the same: git refuses it, and its cleanup would
              // then delete that branch as its own (see `afterFailedNewBranch`).
              !GitWorktree.localBranchExistsIgnoringCase(branch, repoRoot: repoRoot),
              !GitWorktree.existingBranch(branch, repoRoot: repoRoot).remote,
              let target = NewTask.resolveTarget(folder: repoRoot, baseBranch: baseBranch()),
              let remoteBranch = target.remoteBranch, let name = target.remoteBranchName
        else { return nil }
        let fetchError = GitWorktree.fetch(branch: remoteBranch, repoRoot: target.repository)
        // Never fetched (a board base origin doesn't have, say): from HEAD.
        let startPoint = fetchError != nil && GitWorktree.commitID(of: target.startPoint, in: repoRoot) == nil
            ? nil : target.startPoint
        return NewWorktreeStart(startPoint: startPoint, remoteBranchName: name, fetchError: fetchError)
    }

    /// Types each pending Mission message into its recipient's prompt if
    /// that prompt is free (see `MissionStore.pendingPromptDeliveries`); the
    /// others wait for that agent's next turn end. Runs when a Mission event
    /// arrives and when a turn ends.
    /// `seenAtPrompt`: a column whose `claude`, with no prompt yet, the user
    /// says sits at its prompt (`typeWaitingMessagesNow`): one message goes
    /// in on their word.
    @discardableResult
    func typeMissionMessages(seenAtPrompt: UUID? = nil) -> TypedOnSight? {
        typeAgainOnceOffersDrew()
        queueSquadMail()
        queueLeadWords()
        var onSight = typeLeadNotices(seenAtPrompt: seenAtPrompt)
        typeRuleDecisions()
        let handoffsEnabled = Self.currentMissionHandoffsEnabled()
        guard MissionStore.shared.pendingPromptDeliveries().contains(where: { $0.mission.isCarried(handoffsEnabled: handoffsEnabled) })
        else { return onSight }
        // Apply what may still wait out a queue's drain debounce: a dialog
        // that opened, a prompt that went in, or the child's `completed`,
        // which must not close the Mission after a `tell` reopened it.
        guard hooksReadBeforeTyping() else { return onSight }
        guard MissionEventCenter.shared.drain() else {
            typeMissionMessagesSoon()
            return onSight
        }
        let snapshot = ProcessSnapshot()
        let now = Date().timeIntervalSince1970
        var typedAny = false
        lazy var places = MissionWaitHook.mailbox.places()
        lazy var hooksOn = Self.currentClaudeMissionHook()
        let deliveries = MissionStore.shared.pendingPromptDeliveries(now: now).filter { $0.mission.isCarried(handoffsEnabled: handoffsEnabled) }
        let results = resultBatch(deliveries)
        let held = results.held(now: now)
        scheduleResultRelease(at: results.nextRelease(now: now), now: now)
        var typedTogether = Set<String>()
        for delivery in deliveries where !held.contains(delivery.event.id) && !typedTogether.contains(delivery.event.id) {
            let mission = delivery.mission
            let recipientID = Self.goesToParent(delivery.event) ? mission.parentWorkspaceID : mission.childWorkspaceID
            guard !workerIsReserved(recipientID) else { continue }
            let childWorkspace = workspaces.first { $0.id == mission.childWorkspaceID }
            let parentWorkspace = workspaces.first { $0.id == mission.parentWorkspaceID }
            guard let recipient = missionRecipient(of: delivery), let pty = recipient.pty,
                  let agent = Self.recipientAgent(of: delivery, foreground: pty.foregroundProcess(snapshot: snapshot))
            else { continue }
            if agent == .codex {
                guard let delivery = MissionStore.shared.pendingPromptDelivery(delivery) else { continue }
                queueForCodex(delivery, childTitle: childWorkspace?.title, parentTitle: parentWorkspace?.title, snapshot: snapshot, now: now)
                continue
            }
            guard !missionWaits.typing.contains(delivery.event.id) else { continue }
            if agent == .claude, leaveToHook(
                delivery, in: recipient, foreground: pty.foregroundProcess(snapshot: snapshot), places: places, now: now, enabled: hooksOn,
                text: {
                    MissionStore.shared.pendingPromptDelivery(delivery).flatMap { missionText(for: $0, byHook: true) }
                }
            ) {
                if recipient.id == seenAtPrompt, onSight == nil { onSight = .typed }
                continue
            }
            let refusal = pty.missionPromptRefusal(
                runningSince: runningSince(of: delivery.event, in: recipient, snapshot: snapshot, now: now), snapshot: snapshot,
                seenByUser: recipient.id == seenAtPrompt, agent: agent
            )
            if recipient.id == seenAtPrompt, onSight == nil { onSight = .refused(refusal) }
            // Typed inside a paste still being written, it would garble both.
            guard refusal == nil, !pty.isPasting, let front = pty.foregroundProcess(snapshot: snapshot),
                  let delivery = MissionStore.shared.pendingPromptDelivery(delivery) else { continue }
            // A Lead's grouped results, in one prompt: one wake for them all.
            let together = results.together(with: delivery).enumerated().compactMap { index, item -> (MissionStore.AcceptedEvent, String)? in
                // A joined result the hook has, or may have claimed, isn't typed again.
                guard index == 0 || (!missionWaits.typing.contains(item.event.id) && missionWaits.handedToHooks[item.event.id] == nil
                          && !(agent == .claude && leaveToHook(
                              item, in: recipient, foreground: front, places: places, now: now,
                              enabled: hooksOn,
                              text: {
                                  MissionStore.shared.pendingPromptDelivery(item).flatMap { missionText(for: $0, byHook: true) }
                              }
                          ))),
                      let item = MissionStore.shared.pendingPromptDelivery(item),
                      let text = missionText(for: item, byHook: false)
                else { return nil }
                return (item, text)
            }
            // What one paste holds; the rest waits for the next pass.
            let fitting = Array(together.prefix(MissionResultBatch.fittingCount(together.map(\.1))))
            guard fitting.first?.0.event.id == delivery.event.id,
                  let text = TypedPromptSanitizer.sanitize(fitting.map(\.1).joined(separator: MissionResultBatch.separator))
            else { continue }
            let typedItems = fitting.map(\.0)
            // Those left out wait for the next pass, after this prompt's turn:
            // until the paste is written, no pass takes them.
            let leftOut = together.dropFirst(fitting.count).map(\.0)
            typedTogether.formUnion(together.map(\.0.event.id))
            let toChild = !Self.goesToParent(delivery.event)
            let byUser = delivery.event.answeredByUser == true
            // Its sender hears what stayed in the prompt: an agent, about its own message.
            let sender = toChild && !byUser
                ? delivery.event.leadSender ?? NewTask.MissionParent(workspaceID: mission.parentWorkspaceID, agentUUID: mission.parentAgentUUID)
                : nil
            let recipientTitle = MissionPromptText.quoted((toChild ? childWorkspace : parentWorkspace)?.title ?? mission.branch)
            missionWaits.typing.formUnion(together.map(\.0.event.id))
            let what = byUser ? "your answer" : typedItems.count > 1 ? "\(typedItems.count) task results" : "a Mission message"
            typeMissionPrompt(text, into: pty, of: front, typedByNirux: !byUser) { [weak self] typed in
                guard let self else { return }
                // Cut, only the first's start surely went in: the rest go again.
                for (index, item) in typedItems.enumerated() { self.finishTyping(item, typed == .cut && index > 0 ? .left : typed, at: now) }
                for item in leftOut { self.finishTyping(item, .left, at: now) }
                self.reportUnsent(typed, what: what, for: recipientTitle, telling: sender)
            } unanswered: { [weak self] in
                self?.reportUnanswered(what, by: recipientTitle, telling: sender)
            }
            missionWaits.noteTyped(into: recipient, at: now)
            if recipient.id == seenAtPrompt { onSight = .typed }
            typedAny = true
        }
        // The cards' "Asking …" and "Answer … ready" rows follow.
        if typedAny { updateSidebar(snapshot: snapshot) }
        return onSight
    }

    /// What became of the user's word that a column's `claude` sits at its
    /// prompt (`typeMissionMessages(seenAtPrompt:)`): one went in, or why
    /// none did (nil: its prompt looked free, yet it couldn't be typed).
    enum TypedOnSight: Equatable {
        case typed
        case refused(AgentPromptRefusal?)
    }

    /// Applies the hook queue before deciding what to type into a prompt: a
    /// dialog that opened, a prompt that went in. False when a receiver was
    /// writing to it, and Mission typing passes again in a moment.
    func hooksReadBeforeTyping() -> Bool {
        guard AgentHookCenter.shared.drain() else {
            typeMissionMessagesSoon()
            return false
        }
        return true
    }

    /// `MissionResultBatch` of `deliveries`: results to a Lead whose space
    /// groups them.
    func resultBatch(_ deliveries: [MissionStore.AcceptedEvent]) -> MissionResultBatch {
        MissionResultBatch(deliveries) { mission in
            guard let lead = workspaces.first(where: { $0.id == mission.parentWorkspaceID }), lead.isLead else { return false }
            return SpaceDefaultsStore.defaults(forSpace: lead.profileID).groupsResults
        }
    }

    /// A pass when the next waiting results are due, unless one comes by
    /// then.
    private func scheduleResultRelease(at release: TimeInterval?, now: TimeInterval) {
        guard let release, missionWaits.resultReleaseAt.map({ $0 <= now || $0 > release }) ?? true else { return }
        missionWaits.resultReleaseAt = release
        DispatchQueue.main.asyncAfter(deadline: .now() + (release - now)) { [weak self] in
            guard let self else { return }
            if self.missionWaits.resultReleaseAt == release { self.missionWaits.resultReleaseAt = nil }
            self.typeMissionMessages()
        }
    }

    /// Another pass, for the prompts this one leaves alone as their turn just
    /// ended (`PtySession.offerMayDraw`).
    private func typeAgainOnceOffersDrew() {
        let now = Date().timeIntervalSince1970
        let wait = workspaces.flatMap(\.columns).compactMap { $0.pty?.offerMayDraw(for: now) }.max() ?? 0
        guard wait > 0, !missionWaits.offerPassSoon else { return }
        missionWaits.offerPassSoon = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            self?.missionWaits.offerPassSoon = false
            self?.typeMissionMessages()
            self?.checkAgentWakes()
        }
    }

    func typeMissionMessagesSoon() {
        guard !missionWaits.typingPassSoon else { return }
        missionWaits.typingPassSoon = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.missionWaits.typingPassSoon = false
            self?.typeMissionMessages()
        }
    }

    nonisolated static func recipientAgent(of delivery: MissionStore.AcceptedEvent, foreground: ForegroundProcess?) -> CodingAgent? {
        guard goesToParent(delivery.event) else { return delivery.mission.deliveryAgent }
        return foreground?.interactiveAgent.flatMap { $0.receivesMissionMessages ? $0 : nil }
    }

    private func queueForCodex(
        _ delivery: MissionStore.AcceptedEvent, childTitle: String?, parentTitle: String?, snapshot: ProcessSnapshot,
        now: TimeInterval
    ) {
        let id = delivery.event.id
        guard !missionWaits.typing.contains(id), let column = missionRecipient(of: delivery),
              let text = missionText(for: delivery, byHook: false)
        else { return }
        let toParent = Self.goesToParent(delivery.event)
        let sender = toParent || delivery.event.answeredByUser == true ? nil : delivery.event.leadSender
            ?? NewTask.MissionParent(workspaceID: delivery.mission.parentWorkspaceID, agentUUID: delivery.mission.parentAgentUUID)
        let since = runningSince(of: delivery.event, in: column, snapshot: snapshot, now: now)
        missionWaits.typing.insert(id)
        let queued = queueForCodex(text, id: id, in: column, runningSince: since, snapshot: snapshot, now: now,
                                   title: (toParent ? parentTitle : childTitle) ?? delivery.mission.branch, sender: sender) { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .queued: self.finishTyping(delivery, .sent, at: now)
            case .unconfirmed: self.finishTyping(delivery, .cut, at: now)
            case .refused: self.missionWaits.typing.remove(id)
            }
        }
        if !queued { missionWaits.typing.remove(id) }
    }

    @discardableResult
    private func queueForCodex(
        _ text: String, id: String, in column: ColumnState, runningSince: TimeInterval, snapshot: ProcessSnapshot,
        now: TimeInterval, title: String, sender: NewTask.MissionParent?, isFromUser: Bool = false,
        authorize: (@MainActor @Sendable () async -> Bool)? = nil,
        done: @escaping @MainActor (CodexQueue.Outcome) -> Void
    ) -> Bool {
        guard missionWaits.tries[id, default: 0] < Self.missionTypingTries else { return false }
        let recipient = MissionPromptText.quoted(title)
        let what = isFromUser ? "your message" : "the Mission message"
        return enqueueForCodex(text, in: column, runningSince: runningSince, snapshot: snapshot, now: now, authorize: authorize,
                               stalled: { shell in
            if let sender {
                shell.tellProposer(sender, "Your message to “\(recipient)” is in its Codex's queue, but Codex hasn't started it yet: "
                    + "it starts it once that conversation is idle. Don't send it again.")
            }
            shell.showToast("Codex in “\(recipient)” hasn't started \(what) in its queue yet.")
        }) { [weak self] outcome in
            guard let self else { return }
            done(outcome)
            switch outcome {
            case .queued:
                self.updateSidebar()
            case .unconfirmed:
                if let sender {
                    self.tellProposer(sender, "Your message to “\(recipient)” may be in its Codex's queue: Codex didn't answer within "
                        + "\(Int(CodexQueue.timeout)) seconds, and Nirux won't hand it over again. Check “\(recipient)” before sending it again.")
                }
                self.showToast("Codex in “\(recipient)” didn't confirm \(what) Nirux handed it." + (isFromUser ? " Its text is back in ⌘N." : ""))
            case .refused(let why):
                self.missionWaits.tries[id, default: 0] += 1
                MissionWaitLog.logger.error(
                    "Codex didn't queue a Mission message: id=\(id.prefix(8), privacy: .public) why=\(why, privacy: .public)"
                )
            }
        }
    }

    @discardableResult
    func enqueueForCodex(
        _ text: String, in column: ColumnState, runningSince: TimeInterval, snapshot: ProcessSnapshot, now: TimeInterval,
        callerThread: AgentWake.CallerThread? = nil, authorize: (@MainActor @Sendable () async -> Bool)? = nil,
        stalled: @escaping @MainActor (NiruxShellView) -> Void,
        sending: (CodexQueue.Request) -> Void = { _ in }, done: @escaping @MainActor (CodexQueue.Outcome) -> Void
    ) -> Bool {
        guard !transfers.records.values.contains(where: { $0.phase.holdsMail && $0.worker == column.agentUUID }),
              !missionWaits.codexQueuing.contains(column.id),
              column.codexMissionRefusal(runningSince: runningSince, snapshot: snapshot) == nil, let pty = column.pty,
              let codex = pty.foregroundProcess(snapshot: snapshot), let thread = column.provenCodexSessionID(of: codex),
              callerThread?.matches(thread) ?? true, let command = CodexQueue.command(of: codex), let message = TypedPromptSanitizer.sanitize(text)
        else { return false }
        let columnID = column.id
        missionWaits.codexQueuing.insert(columnID)
        pty.noteDelivered(message)
        let request = CodexQueue.Request(
            command: command, thread: thread, message: message, codexHome: ProcessSnapshot.environment(of: codex.instance.pid)["CODEX_HOME"]
        )
        sending(request)
        let finish: @MainActor @Sendable (CodexQueue.Outcome) -> Void = { [weak self] outcome in
            guard let self else { return }
            missionWaits.codexQueuing.remove(columnID)
            if outcome == .queued || outcome == .unconfirmed { queuedCodexInputs[columnID] = (codex.instance, now) }
            done(outcome)
            if outcome == .queued { checkStarted(codex.instance, in: pty, since: now, notice: stalled) }
        }
        if let authorize { sideEffects.queueLeadMessage(request, authorize, finish) }
        else { sideEffects.queueCodexMessage(request, finish) }
        missionWaits.noteTyped(into: column, at: now)
        return true
    }

    /// Runs `notice` when `process`, a Codex, started no turn
    /// `MissionWaitState.startWait` after `sentAt`, when Nirux handed it a message.
    func checkStarted(
        _ process: ProcessInstance, in pty: PtySession, since sentAt: TimeInterval, notice: @escaping @MainActor (NiruxShellView) -> Void
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + missionWaits.startWait) { [weak self, weak pty] in
            guard let self, let pty, !pty.startedTurn(since: sentAt, by: process) else { return }
            notice(self)
        }
    }

    /// Records what became of a Mission message Nirux typed: typed once its
    /// Enter went in, and never typed again once any of it reached the
    /// prompt (a tell is given up then, an answer or a question counts as
    /// typed). One whose agent left before any of it did waits for the next
    /// free prompt. `takenAt`: when its recipient took it in, for a record
    /// that comes later (a hook's, at the end of the turn that read it).
    /// False when the record failed.
    @discardableResult
    func finishTyping(
        _ delivery: MissionStore.AcceptedEvent, _ typed: TypedMessage, at timestamp: TimeInterval, takenAt: TimeInterval? = nil
    ) -> Bool {
        let store = MissionStore.shared
        let id = delivery.event.id
        switch typed {
        case .left:
            break
        case .sent, .inPrompt, .beforeOffer, .userPressedEnter, .cut, .endedBeforeEnter:
            let recorded = !typed.isEntered && delivery.event.kind == .instruction
                ? store.noteInstructions(heldNotice: [], expired: [id], at: Date().timeIntervalSince1970)
                : store.markTyped(delivery, at: takenAt ?? (delivery.event.kind == .question ? timestamp : Date().timeIntervalSince1970))
            // Unrecorded, it stays out of reach: typed again, it would go in twice.
            guard recorded else {
                MissionWaitLog.logger.error("A delivered Mission message wasn't recorded: id=\(id.prefix(8), privacy: .public)")
                return false
            }
            letterTyped(id)
        }
        missionWaits.typing.remove(id)
        return true
    }

    /// Tells the user, and the message's `sender` when one is given, what
    /// of `what` stayed in `recipient`'s prompt unsent.
    func reportUnsent(_ typed: TypedMessage, what: String, for recipient: String, telling sender: NewTask.MissionParent?) {
        let (user, writer): (String, String)
        switch typed {
        case .sent, .left:
            return
        case .inPrompt(let why):
            user = "All of \(what) for “\(recipient)” is in its prompt, unsent: \(why). Press Enter there to send it."
            writer = "Your message to “\(recipient)” is in its prompt but wasn't sent: \(why). "
                + "It waits there for someone to press Enter or clear it."
        case .beforeOffer:
            user = "All of \(what) for “\(recipient)” is in its prompt, unsent: Claude Code makes an offer there. Answer the offer, then press Enter to send it."
            writer = "Your message to “\(recipient)” is in its prompt but wasn't sent: Claude Code makes an offer there, which Enter would accept. "
                + "It waits there for someone to answer the offer, then press Enter or clear it."
        case .userPressedEnter:
            user = "Enter was pressed at the prompt of “\(recipient)” before Nirux sent \(what): look there whether it went."
            writer = "Your message to “\(recipient)” was typed into its prompt, where someone typed too and pressed Enter: it may have gone "
                + "with their words. Look at “\(recipient)” before sending it again."
        case .cut:
            user = "Only the start of \(what) for “\(recipient)” went into its prompt: it stopped taking it. Clear it there."
            writer = "Your message to “\(recipient)” was cut off: only its start reached its prompt, and Nirux won't type it again. "
                + "Send it again (an answer's rest with tell) once its prompt is clear."
        case .endedBeforeEnter:
            user = "All of \(what) for “\(recipient)” went in, but its agent ended before Enter: it may not have read it."
            writer = "Your message to “\(recipient)” went into its prompt, but its agent ended before Enter: it may not have read it, "
                + "and Nirux won't type it again. Send it again once the task's agent is back."
        }
        if let sender { tellProposer(sender, writer) }
        showToast(user)
    }

    /// Tells them that nothing says the agent of `recipient` took `what`, its
    /// Enter pressed.
    func reportUnanswered(_ what: String, by recipient: String, telling sender: NewTask.MissionParent?) {
        if let sender {
            tellProposer(sender, "Your message to “\(recipient)” was typed into its prompt, but nothing says its agent took it: "
                + "it may still sit there. Look at “\(recipient)” before sending it again.")
        }
        showToast("Nothing says that “\(recipient)” took \(what): it may still be in its prompt, unsent.")
    }

    /// What became of a Mission message Nirux typed.
    enum TypedMessage: Equatable, Sendable {
        /// All of it, and its Enter.
        case sent
        /// None of it reached the prompt: its agent left, or its task closed.
        case left
        /// All of it is in the prompt: Nirux didn't press Enter, for `why`.
        case inPrompt(why: String)
        /// All of it is in the prompt, beside an offer of Claude Code's that
        /// came up since and would take the Enter (`ClaudePromptScreen`).
        case beforeOffer
        /// All of it went in, then words and an Enter of the user's: what it
        /// starts is theirs.
        case userPressedEnter
        /// Only its start reached the prompt.
        case cut
        /// All of it went in, and its agent ended before Enter.
        case endedBeforeEnter

        /// An Enter followed all of it: Nirux's, or the user's.
        var isEntered: Bool { self == .sent || self == .userPressedEnter }
    }

    /// Pastes `text` at the prompt of `front`, then sends it (`submitPaste`).
    /// `done` says what became of it, at its Enter if it had one; then
    /// `unanswered`, if nothing tells that the agent took it.
    /// `typedByNirux` false: the user's own words (an answer from the
    /// popover), their prompt.
    func typeMissionPrompt(
        _ text: String, into pty: PtySession, of front: ForegroundProcess, typedByNirux: Bool = true, isMidTurn: Bool = false,
        maySubmit: @escaping @MainActor @Sendable (ProcessSnapshot) -> Bool = { _ in true },
        done: @escaping @MainActor @Sendable (TypedMessage) -> Void, unanswered: @escaping @MainActor @Sendable () -> Void
    ) {
        guard let text = TypedPromptSanitizer.sanitize(text),
              let paste = TypedPromptSanitizer.bracketedPaste(for: text, to: front.interactiveAgent) else { return done(.left) }
        let process = front.instance
        pty.pasteInBackground(paste, keepingInFront: process, typedByNirux: typedByNirux, cancelled: { false }) { [weak self] result, typedAt in
            guard result.outcome == .pasted else { return done(result.written > 0 ? .cut : .left) }
            guard let self else { return done(.inPrompt(why: "Nirux is closing")) }
            Task {
                var isSent = false
                let end = await self.submitPaste(
                    of: text, typedAt: typedAt, to: front, in: pty, isMidTurn: isMidTurn,
                    while: { snapshot in
                        self.sideEffects.willPressEnter(pty)
                        return self.isOpen(pty) && (isSent || maySubmit(snapshot))
                    },
                    press: { isAgain in
                        guard pty.pressEnter(keepingInFront: process, typedByNirux: typedByNirux, isAgain: isAgain) else { return false }
                        if !isSent {
                            isSent = true
                            done(.sent)
                        }
                        return true
                    }
                )
                // Sent by the user's own Enter, when not by Nirux's.
                if !isSent { done(end == .left ? self.unsent(text, in: pty, of: front, since: typedAt) : .sent) }
                if end == .unconfirmed { unanswered() }
            }
        }
    }

    func isOpen(_ pty: PtySession) -> Bool {
        workspaces.contains { !$0.isClosing && $0.columns.contains { $0.pty === pty } }
    }

    /// Why a message all pasted at the prompt of `front` got no Enter.
    private func unsent(_ text: String, in pty: PtySession, of front: ForegroundProcess, since typedAt: TimeInterval) -> TypedMessage {
        guard isOpen(pty) else { return .left }
        let snapshot = readsProcesses()
        if !snapshot.isEmpty, !snapshot.contains(front.instance) { return .endedBeforeEnter }
        if !pty.keepsPaste(text, since: typedAt, of: front) { return .userPressedEnter }
        if snapshot.isEmpty { return .inPrompt(why: "Nirux couldn't read the running processes") }
        if pty.showsClaudeOffer(of: pty.foregroundProcess(snapshot: snapshot)) { return .beforeOffer }
        if PtySession.sessionRecord(of: front.instance).showsWait(of: front.instance) {
            return .inPrompt(why: "Claude Code shows a screen of its own")
        }
        return .inPrompt(why: "something else came up there, or Nirux couldn't read it")
    }

    /// The column a Mission message is typed into: the parent's for a
    /// question, a completion or a notice, the child's for the rest.
    func missionRecipient(of delivery: MissionStore.AcceptedEvent) -> ColumnState? {
        missionEnd(delivery.mission, parent: Self.goesToParent(delivery.event))?.column
    }

    nonisolated static func goesToParent(_ event: MissionEvent) -> Bool {
        [.question, .completed, .didNotStart].contains(event.kind)
    }

    /// A Mission's parent or child: its workspace, and the column its agent
    /// runs in, if it still has one.
    func missionEnd(_ mission: Mission, parent: Bool) -> (workspace: WorkspaceState, column: ColumnState?)? {
        guard let workspace = workspaces.first(where: { $0.id == (parent ? mission.parentWorkspaceID : mission.childWorkspaceID) })
        else { return nil }
        let agentUUID = parent ? mission.parentAgentUUID : mission.childAgentUUID
        return (workspace, workspace.columns.first { $0.agentUUID == agentUUID })
    }

    /// A `tell` goes only to the `claude` that ran when it was sent, or one
    /// holding the conversation it was sent to (a restart resuming it). The
    /// rest goes to whichever runs now: the child ended its turn to wait for
    /// its answer, and a parent restored since resumed its conversation.
    func runningSince(of event: MissionEvent, in column: ColumnState?, snapshot: ProcessSnapshot, now: TimeInterval) -> TimeInterval {
        // A conversation not known (an older build, or none confirmed yet) counts as the same.
        guard event.kind == .instruction, let sentTo = event.childSessionID else { return now }
        let held = column.flatMap { conversation(of: $0, foreground: $0.pty?.foregroundProcess(snapshot: snapshot)) }
        return held == sentTo ? now : event.timestamp
    }

    /// The conversation `column`'s `claude` (`foreground`) confirmed through
    /// its own hooks, its `codex` proved, or its `agy` reported, while it
    /// runs; the one it will resume, while it waits to.
    func conversation(of column: ColumnState, foreground: ForegroundProcess?) -> String? {
        if let resumes = column.deferredAgent?.launch.sessionID { return resumes }
        if let foreground, foreground.agent == .codex { return column.provenCodexSessionID(of: foreground) }
        if let foreground, foreground.agent == .agy {
            return column.boundAgySessionID(of: foreground.instance) ?? Self.resumedConversation(ofAgy: foreground.arguments)
        }
        return column.confirmedClaudeSessionID(foregroundProcess: foreground)
    }

    /// The conversation `agy --conversation <id>` (or `=<id>`) resumes.
    nonisolated static func resumedConversation(ofAgy arguments: [String]) -> String? {
        AgyLaunch.resumedConversation(in: arguments)
    }

    private func mayDeliverSquadMail(
        _ notice: LeadNotice, in workspace: WorkspaceState, _ column: ColumnState, to process: ForegroundProcess, snapshot: ProcessSnapshot
    ) -> Bool {
        guard !column.isClosing, workspace.columns.contains(where: { $0 === column }),
              let current = column.pty?.foregroundProcess(snapshot: snapshot), current.instance == process.instance else { return false }
        return !holds(notice, in: workspace, column, foreground: current)
    }

    /// Hands each Lead notice to its Lead's waiter hook, as Mission
    /// messages go (a draft at the prompt holds none), or types it if the
    /// prompt is free; the others wait for its next turn end, an hour at
    /// most. One a hook has stays until the model read it, whatever agent
    /// runs meanwhile. A Lead that is gone drops its own, and its letter.
    /// `seenAtPrompt` as `typeMissionMessages` takes it, and what became of
    /// it.
    @discardableResult
    func typeLeadNotices(seenAtPrompt: UUID? = nil) -> TypedOnSight? {
        guard !pendingLeadNotices.isEmpty, hooksReadBeforeTyping() else { return nil }
        let snapshot = ProcessSnapshot()
        let now = Date().timeIntervalSince1970
        var onSight: TypedOnSight?
        lazy var places = MissionWaitHook.mailbox.places()
        lazy var hooksOn = Self.currentClaudeMissionHook()
        let notices = pendingLeadNotices
        pendingLeadNotices.removeAll()
        for notice in notices {
            guard isCurrentSquadMail(notice), now - notice.queuedAt < notice.lifetime,
                  let workspace = workspaces.first(where: { $0.id == notice.workspaceID && !$0.isClosing }),
                  let column = workspace.columns.first(where: { $0.agentUUID == notice.agentUUID })
            else {
                withdrawLetter(notice.waitID, at: places[notice.waitID])
                continue
            }
            if workerIsReserved(workspace.id, worker: notice.agentUUID) {
                withdrawLetter(notice.waitID, at: places[notice.waitID])
                pendingLeadNotices.append(notice)
                continue
            }
            guard let pty = column.pty, let process = pty.foregroundProcess(snapshot: snapshot),
                  let agent = process.interactiveAgent, agent.receivesMissionMessages else {
                pendingLeadNotices.append(notice)
                continue
            }
            guard notice.isFor(agentStartedAt: process.instance.startedAt) || workspace.runsRestartedLead(process) else {
                withdrawLetter(notice.waitID, at: places[notice.waitID])
                continue
            }
            if notice.squadID == nil, let session = notice.forSessionID {
                // The conversation its hooks name, else the one its launch
                // line resumed: a fresh claude after a failed resume drops it.
                let current = column.persistedClaudeRestore(foregroundProcess: process)?.sessionID
                guard current.map({ $0 == session }) ?? process.arguments.contains(session) else {
                    withdrawLetter(notice.waitID, at: places[notice.waitID])
                    continue
                }
            }
            // Asked whatever agent runs: one that isn't its claude takes a
            // letter back, or leaves it to the claim being settled. So does
            // a squad that waits for the user.
            let isHeld = holds(notice, in: workspace, column, foreground: process)
            if leaveToHook(
                notice.waitID, sentTo: notice.forSessionID, in: column, foreground: process, places: places, now: now,
                enabled: hooksOn && !isHeld && !notice.isFromUser, text: { notice.text }
            ) {
                pendingLeadNotices.append(notice)
                if column.id == seenAtPrompt, onSight == nil { onSight = .typed }
                continue
            }
            if isHeld {
                pendingLeadNotices.append(notice)
                continue
            }
            if agent == .codex {
                pendingLeadNotices.append(notice)
                let authorize: (@MainActor @Sendable () async -> Bool)?
                if notice.squadID != nil {
                    authorize = { [weak self] in
                        guard let self, self.hooksReadBeforeTyping() else { return false }
                        return self.mayDeliverSquadMail(notice, in: workspace, column, to: process, snapshot: ProcessSnapshot())
                    }
                } else { authorize = nil }
                queueForCodex(notice.text, id: notice.waitID, in: column, runningSince: now, snapshot: snapshot,
                              now: now, title: workspace.title, sender: nil, isFromUser: notice.isFromUser, authorize: authorize) { [weak self] outcome in
                    if case .refused = outcome { return }
                    self?.pendingLeadNotices.removeAll { $0.id == notice.id }
                    if notice.isFromUser, outcome == .unconfirmed { self?.giveBackWords(of: workspace) { $0.id == notice.id } }
                    self?.noteTaken(notice)
                    self?.letterTyped(notice.waitID)
                }
                continue
            }
            let refusal = pty.missionPromptRefusal(runningSince: now, snapshot: snapshot, seenByUser: column.id == seenAtPrompt, agent: agent)
            if column.id == seenAtPrompt, onSight == nil { onSight = .refused(refusal) }
            guard refusal == nil, let text = TypedPromptSanitizer.sanitize(notice.text) else {
                pendingLeadNotices.append(notice)
                continue
            }
            let lead = MissionPromptText.quoted(workspace.title)
            missionWaits.typing.insert(notice.id)
            let what = notice.isFromUser ? "your message" : "a message"
            typeMissionPrompt(text, into: pty, of: process, typedByNirux: !notice.isFromUser, maySubmit: { [weak self] snapshot in
                notice.squadID == nil || self?.mayDeliverSquadMail(notice, in: workspace, column, to: process, snapshot: snapshot) == true
            }) { [weak self] typed in
                guard let self else { return }
                self.missionWaits.typing.remove(notice.id)
                if notice.isFromUser, [.cut, .endedBeforeEnter].contains(typed) {
                    self.giveBackWords(of: workspace) { $0.id == notice.id }
                }
                let changed = notice.squadID != nil && !typed.isEntered
                    && !self.mayDeliverSquadMail(notice, in: workspace, column, to: process, snapshot: ProcessSnapshot())
                if typed == .left || changed {
                    if self.isCurrentSquadMail(notice) { self.pendingLeadNotices.append(notice) }
                } else {
                    self.noteTaken(notice)
                    self.letterTyped(notice.waitID)
                }
                self.reportUnsent(typed, what: what, for: lead, telling: nil)
            } unanswered: { [weak self] in
                self?.reportUnanswered(what, by: lead, telling: nil)
            }
            missionWaits.noteTyped(into: column, at: now)
            if column.id == seenAtPrompt { onSight = .typed }
        }
        return onSight
    }

    static func currentMissionHandoffsEnabled() -> Bool {
        PersistedSettings.effective(Persistence.load()?.settings).missionHandoffsEnabled
    }

    /// A ⌘N task's Mission, reporting to `parent` (see
    /// `NewTask.Request.reportsTo`); nil when that parent can't take one.
    /// `reportsToTask`: a task's agent asked for it with its tools, which
    /// answer through the app, so its terminal needs no Mission variables
    /// and the setting doesn't matter; it must still be open, and no Lead's.
    func createMission(
        parent: NewTask.MissionParent, childWorkspaceID: String, childAgentUUID: String,
        agent: CodingAgent, branch: String, reportsToTask: Bool = false, startedByParent: Bool = false
    ) -> Mission? {
        let valid = reportsToTask
            ? requestingTerminal(workspaceID: parent.workspaceID, agentUUID: parent.agentUUID).flatMap { requester in
                requester.workspace.isLead ? nil : (workspaceID: requester.workspace.id, agentUUID: parent.agentUUID, isLead: false)
            }
            : validMissionParent(workspaceID: parent.workspaceID, agentUUID: parent.agentUUID)
        guard let valid else { return nil }
        let request = MissionCreationRequest(
            id: UUID().uuidString,
            parentWorkspaceID: valid.workspaceID,
            parentAgentUUID: valid.agentUUID,
            childWorkspaceID: childWorkspaceID,
            childAgentUUID: childAgentUUID,
            childAgentKind: agent.rawValue,
            branch: branch,
            reportsToLead: valid.isLead,
            reportsToTask: reportsToTask,
            startedByParent: startedByParent
        )
        return MissionStore.shared.create(request, enabled: Self.currentMissionHandoffsEnabled())
    }

    /// The parent a new worktree's Mission reports to: any agent's column
    /// with Mission handoffs on, a space's Lead whatever the setting.
    private func validMissionParent(
        workspaceID: String?, agentUUID: String?
    ) -> (workspaceID: String, agentUUID: String, isLead: Bool)? {
        validMissionParent(requestingTerminal(workspaceID: workspaceID, agentUUID: agentUUID))
    }

    /// A Mission's parent: a Lead, or Missions on, and a terminal that can
    /// answer its child (`terminalCarriesMissions`).
    private func validMissionParent(
        _ requester: (workspace: WorkspaceState, column: ColumnState)?
    ) -> (workspaceID: String, agentUUID: String, isLead: Bool)? {
        // The state file read last.
        guard let requester, let agentUUID = requester.column.agentUUID,
              Self.terminalCarriesMissions(requester.column.launchEnvironment),
              requester.workspace.isLead || Self.currentMissionHandoffsEnabled()
        else { return nil }
        return (requester.workspace.id, agentUUID, requester.workspace.isLead)
    }

    /// The open workspace a request names, and its terminal that sent it:
    /// a workspace id alone (a hand-written URL, an old copy of the skill)
    /// links nothing.
    func requestingTerminal(workspaceID: String?, agentUUID: String?) -> (workspace: WorkspaceState, column: ColumnState)? {
        guard let workspaceID, let agentUUID, UUID(uuidString: workspaceID) != nil, UUID(uuidString: agentUUID) != nil,
              let workspace = workspaces.first(where: { $0.id == workspaceID && !$0.isClosing }),
              let column = workspace.columns.first(where: { $0.agentUUID == agentUUID })
        else { return nil }
        return (workspace, column)
    }

    /// A terminal started with the Mission variables and a `NIRUX_CLI_PATH`
    /// still there: its agent can answer a child. One started before
    /// Missions were turned on, or whose Nirux was moved since, can't (the
    /// skill used to check both itself).
    nonisolated static func terminalCarriesMissions(_ environment: [String: String]?) -> Bool {
        guard environment?["NIRUX_MISSION_HANDOFFS"] == "1", let cli = environment?["NIRUX_CLI_PATH"] else { return false }
        guard FileManager.default.isExecutableFile(atPath: cli) else {
            NSLog("[Mission] No Mission: the asking terminal's Nirux is gone (%@)", cli)
            return false
        }
        return true
    }
}

/// Handover paths already moved into a worktree, so a retried request for
/// the same handover can be recognized (bounded; newest kept).
@MainActor
private enum DeliveredHandovers {
    private static var workspaceByPath: [(path: String, workspaceID: String)] = []

    static func record(_ path: String, workspaceID: String) {
        workspaceByPath.removeAll { $0.path == path }
        workspaceByPath.append((path, workspaceID))
        if workspaceByPath.count > 32 { workspaceByPath.removeFirst() }
    }

    static func workspaceID(for path: String) -> String? {
        workspaceByPath.last { $0.path == path }?.workspaceID
    }
}

/// A line for a Lead (see `NiruxShellView.pendingLeadNotices`).
struct LeadNotice: Equatable {
    /// Its own: notices queued in one instant (a relaunch's) share a mailbox.
    var id = UUID().uuidString
    var waitID: String { Self.idPrefix + id }
    private static let idPrefix = "notice-"

    /// Whether a message id is a notice's (`waitID`), not a Mission event's.
    static func isNotice(_ id: String) -> Bool { id.hasPrefix(idPrefix) }
    let workspaceID: String
    let agentUUID: String
    let text: String
    /// Epoch seconds.
    let queuedAt: TimeInterval
    /// Only an agent started by then takes it: the one that saw what it
    /// answers. Nil: any.
    var forAgentStartedBy: TimeInterval?
    /// Only this Claude conversation takes it (a relaunch's resumed one):
    /// a fresh `claude` after a failed resume doesn't. Nil: any.
    var forSessionID: String?
    /// How long it waits for a free prompt.
    var lifetime = MissionEventCLI.parentMessageLifetime
    /// The user's words (`LeadWords`): typed as theirs, never handed to a hook.
    var isFromUser = false
    /// The thread owns the receipt. workspaceID names the terminal's workspace.
    var squadID: String?

    /// Whether the agent started at `agentStartedAt` (nil: not known)
    /// takes it.
    func isFor(agentStartedAt: TimeInterval?) -> Bool {
        guard let forAgentStartedBy, let agentStartedAt else { return true }
        return agentStartedAt <= forAgentStartedBy
    }
}
