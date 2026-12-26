import AppKit

// MARK: - Knowledge bricks (docs/design/knowledge-bricks.md)

/// Each space's bricks rechecked where their base branch moved, every few
/// minutes and once a day in full; the Lead's proposals checked and kept
/// for the user; the user's decisions in Knowledge written. All writes
/// go through one queue, the bricks' files first, then their state, then
/// what agents get.
extension NiruxShellView {
    static let knowledgeInterval: TimeInterval = 300
    nonisolated static let knowledgeQueue = DispatchQueue(label: "Nirux.Knowledge", qos: .utility)

    func startKnowledgeWatch() {
        guard knowledgeTimer == nil else { return }
        knowledgeTimer = Timer.scheduledTimer(withTimeInterval: Self.knowledgeInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.recheckKnowledge() }
        }
        knowledgeTimer?.tolerance = 30
        recheckKnowledge()
    }

    /// One timer pass per space at a time; a space without bricks costs a
    /// stat. Named spaces (the switch changed) get a pass even behind one
    /// under way: the queue runs it after, with the switch as it is now.
    func recheckKnowledge(spaceIDs: [String]? = nil) {
        for space in profiles where spaceIDs?.contains(space.id) ?? true {
            guard knowledgeChecks.insert(space.id).inserted || spaceIDs != nil else { continue }
            let spaceID = space.id
            let serves = SpaceDefaultsStore.defaults(forSpace: spaceID).servesKnowledge
            Self.knowledgeQueue.async {
                let pass = SpaceKnowledge.recheck(spaceID: spaceID, serves: serves)
                let waiting = SpaceKnowledge.waiting(spaceID: spaceID, serves: serves)
                DispatchQueue.main.async { @MainActor [weak self] in
                    guard let self else { return }
                    knowledgeChecks.remove(spaceID)
                    showWaitingBricks(waiting, inSpace: spaceID)
                    readKnowledge(inSpace: spaceID)
                    if pass != SpaceKnowledge.Pass() {
                        NiruxDebugLog.log("Knowledge: \(spaceID) closed \(pass.closed), suspected \(pass.suspected), failing \(pass.failing)")
                        knowledgeChanged(inSpace: spaceID)
                    }
                }
            }
        }
    }

    /// Knowledge, if it shows that space, shows its bricks as they are now.
    private func readKnowledge(inSpace spaceID: String, selecting id: String? = nil) {
        guard let view = knowledgeView, view.space.id == spaceID else { return }
        view.read(selecting: id)
    }

    /// Space Memory flags what rests on the space's bricks as they are now.
    private func knowledgeChanged(inSpace spaceID: String) {
        guard let settings = spaceSettings, settings.spaceID == spaceID, projectMemoryPanel?.isBusy != true else { return }
        loadProjectMemoryTab(spaceID: spaceID)
    }

    // MARK: The user's decisions

    /// What the user alone decides in Knowledge: no tool of an agent's reaches it.
    enum BrickDecision: Sendable {
        case validate, dismiss, reconfirm, retire, dismissFlag

        var title: String {
            switch self {
            case .validate: "Validate"
            case .dismiss, .dismissFlag: "Dismiss"
            case .reconfirm: "Still True"
            case .retire: "Retire Brick"
            }
        }

        func done(_ title: String) -> String {
            switch self {
            case .validate: "Validated “\(title)”"
            case .dismiss, .dismissFlag: "Dismissed “\(title)”"
            case .reconfirm: "Confirmed “\(title)”"
            case .retire: "Retired “\(title)”"
            }
        }
    }

    func decideBrick(
        _ decision: BrickDecision, _ id: String, inSpace spaceID: String,
        completion: @escaping @MainActor (Result<KnowledgeChange, any Error>) -> Void
    ) {
        changeKnowledge(inSpace: spaceID, { try Self.deciding(decision, id, in: $0, now: $1) }, completion: completion)
    }

    /// Takes `change`, about `id`, back.
    func undoKnowledge(_ change: KnowledgeChange, of id: String, inSpace spaceID: String) {
        changeKnowledge(inSpace: spaceID, { loaded, now in
            guard let undone = loaded.undoing(change) else {
                throw ProjectMemory.WriteError.failed("It changed since: there is nothing to undo.")
            }
            return SpaceKnowledge.checkingReopened(undone, since: loaded, now: now)
        }, selecting: id)
    }

    /// A proposal is validated only on proofs that still hold.
    nonisolated private static func deciding(
        _ decision: BrickDecision, _ id: String, in loaded: KnowledgeStore.Loaded, now: TimeInterval
    ) throws -> KnowledgeStore.Loaded {
        var decided = loaded
        let isDone: Bool
        switch decision {
        case .validate:
            if let brick = loaded.pending.first(where: { $0.id == id })?.brick {
                let refusal = loaded.refusal(of: brick, now: now, macOS: SpaceKnowledge.macOS, for: .validation)
                if case .alreadyAbout(_, let sentence, _)? = refusal {
                    throw ProjectMemory.WriteError.failed("“\(sentence)” stands on this subject already: retire it first, or dismiss this one.")
                }
                let anchor = SpaceKnowledge.anchor(key: brick.scope.anchor)
                guard anchor != nil || brick.scope.isSpace else { throw ProjectMemory.WriteError.failed("Its repository is unknown.") }
                if let problem = anchor.flatMap({ SpaceKnowledge.proofProblem(of: brick, anchor: $0, now: now) })
                    ?? refusal.map(text(of:)) {
                    throw ProjectMemory.WriteError.failed(problem)
                }
            }
            isDone = decided.validate(id, now: now) != nil
        case .dismiss: isDone = decided.dismiss(id, now: now)
        case .reconfirm: isDone = decided.reconfirm(id, now: now, macOS: SpaceKnowledge.macOS)
        case .retire: isDone = decided.close(id, because: "Retired by you.", now: now)
        case .dismissFlag: isDone = decided.dismissFlag(id)
        }
        guard isDone else { throw ProjectMemory.WriteError.failed("It was decided meanwhile.") }
        return decided
    }

    /// Saves what `change` makes of the space's bricks, on the knowledge
    /// queue, serves it and shows it, `id` selected.
    func changeKnowledge(
        inSpace spaceID: String,
        _ change: @escaping @Sendable (KnowledgeStore.Loaded, TimeInterval) throws -> KnowledgeStore.Loaded,
        selecting id: String? = nil, toastsFailure: Bool = true, completion: @escaping @MainActor (Result<KnowledgeChange, any Error>) -> Void = { _ in }
    ) {
        let serves = SpaceDefaultsStore.defaults(forSpace: spaceID).servesKnowledge
        Self.knowledgeQueue.async {
            let result = Result {
                guard let store = SpaceKnowledge.store(spaceID: spaceID) else {
                    throw ProjectMemory.WriteError.failed("This space can’t keep bricks.")
                }
                let (before, now) = (store.load(), Date().timeIntervalSince1970)
                if let reason = before.readOnlyReason { throw ProjectMemory.WriteError.failed(reason) }
                let after = try change(before, now)
                try store.save(after, since: before, now: now)
                try SpaceKnowledge.serve(after, in: store, serves: serves, now: now)
                return KnowledgeChange(from: before, to: after)
            }
            let waiting = SpaceKnowledge.waiting(spaceID: spaceID, serves: serves)
            DispatchQueue.main.async { @MainActor [weak self] in
                self?.showWaitingBricks(waiting, inSpace: spaceID)
                switch result {
                case .success(let change): self?.dropKeptFacts(goneIn: change, ofSpace: spaceID)
                case .failure(let error): if toastsFailure { self?.showToast(error.localizedDescription, tone: .error) }
                }
                completion(result)
                // Closed and opened again meanwhile, the place is another view.
                self?.readKnowledge(inSpace: spaceID, selecting: id)
                self?.knowledgeChanged(inSpace: spaceID)
            }
        }
    }

    // MARK: Codex, at its start

    /// Codex's instructions for a launch in `workspace`: in a space serving
    /// bricks, a file of the task's own, the brief at once and the bricks
    /// about its branch's changes written off the main thread as the column
    /// starts (a launch line read first gets the brief alone); else the
    /// brief file; nil when the user's Codex config sets its own. A resumed
    /// thread holds what it got.
    func codexInstructionsFile(for workspace: WorkspaceState, launchDirectory: String, resumes: Bool) -> String? {
        let injection = spaceBriefInjection(for: workspace)
        guard !Self.codexConfigSetsDeveloperInstructions(launchDirectory: launchDirectory) else { return nil }
        let spaceID = workspace.profileID
        guard !resumes, SpaceDefaultsStore.defaults(forSpace: spaceID).servesKnowledge, let store = SpaceKnowledge.store(spaceID: spaceID),
              FileManager.default.fileExists(atPath: store.servedURL.path)
        else { return injection?.codexInstructionsFile }
        let file = SpaceKnowledge.codexFile(in: store, task: workspace.id)
        let brief = injection == nil ? "" : SpaceKnowledge.codexBrief(in: store)
        do {
            try KnowledgeStore.writePrivately(Data(SpaceBrief.tomlBasicString(brief).utf8), to: file)
        } catch {
            return injection?.codexInstructionsFile
        }
        let task = workspace.id
        let withBrief = injection != nil
        DispatchQueue.global(qos: .userInitiated).async {
            SpaceKnowledge.writeCodexInstructions(spaceID: spaceID, task: task, launchDirectory: launchDirectory, withBrief: withBrief)
        }
        return file.path
    }

    // MARK: propose_brick

    func leadProposeBrick(
        _ arguments: [String: Any], in space: WorkspaceProfile, parent: NewTask.MissionParent, answer: @escaping LeadAnswer
    ) {
        guard case .success(let proposal) = LeadTools.brickProposal(arguments) else {
            return answer(LeadTools.problem(tool: LeadTools.proposeBrick, arguments: arguments) ?? "Invalid arguments.", true)
        }
        let lead = workspaces.first { $0.id == parent.workspaceID }
        let anchors = space.anchors.filter(\.isKnown)
        // As start_task names it; else owner/name, by the remotes.
        let matches = proposal.repo.map(anchors.named) ?? anchors.defaultAnchor.map { [anchors.canonical($0)] } ?? []
        if let name = proposal.repo, matches.count > 1 { return answer(LeadTools.ambiguousRepo(name, matches), true) }
        let named = matches.first
        let remote = named == nil ? proposal.repo.flatMap(GitHubRepository.init(ownerAndName:)) : nil
        let names = anchors.map(\.name).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.joined(separator: ", ")
        if let name = proposal.repo, named == nil, remote == nil, !anchors.isEmpty {
            return answer("This space has no repository named \(name): pass \(names), or its owner/name on GitHub.", true)
        }
        let leadFolder = lead?.cwd
        let spaceID = space.id
        let serves = SpaceDefaultsStore.defaults(forSpace: spaceID).servesKnowledge
        Self.knowledgeQueue.async {
            let read = remote.map { (remote: $0, context: BoardSections.readContext(anchors: anchors)) }
            // A space without anchors: the Lead's own repository.
            let anchor = anchors.isEmpty ? leadFolder.flatMap { FolderIdentity.identify($0, timeout: 10)?.anchor }
                : named ?? read.flatMap { BoardSections.anchors(naming: $0.remote, context: $0.context).first }
            guard let anchor, let key = anchor.key, let store = SpaceKnowledge.store(spaceID: spaceID) else {
                let unread = read.map { read in anchors.filter { BoardSections.commonDir(of: $0).map(read.context.unread.contains) ?? false } } ?? []
                let reply = if !unread.isEmpty {
                    "Nirux couldn’t read the remotes of \(unread.map(\.name).joined(separator: ", ")): try again, or pass its name (\(names))."
                } else if let read, !anchors.isEmpty {
                    "Nirux finds no repository of this space on \(read.remote.ownerAndName): pass its name (\(names))."
                } else {
                    "Nirux can’t tell which repository this brick is about: pass repo."
                }
                return DispatchQueue.main.async { answer(reply, true) }
            }
            let now = Date().timeIntervalSince1970
            // Commits in full: a short SHA can turn ambiguous later.
            guard let brick = SpaceKnowledge.resolvingCommits(of: KnowledgeBrick(
                sentence: proposal.sentence, subject: proposal.subject, scope: .init(anchor: key, name: anchor.name, paths: proposal.paths),
                proofs: proposal.proofs, macOS: proposal.macOS ? SpaceKnowledge.macOS : nil, replaces: proposal.replaces,
                restsOn: proposal.restsOn, proposedBy: "the Lead"
            ), anchor: anchor) else {
                let reply = "Nirux couldn’t resolve the commits of this brick in \(anchor.name): git didn’t answer. Try again later."
                return DispatchQueue.main.async { answer(reply, true) }
            }
            var loaded = store.load()
            let reply: (String, Bool)
            if let refusal = loaded.refusal(of: brick, now: now, macOS: SpaceKnowledge.macOS) {
                reply = (Self.text(of: refusal), true)
            } else if let failure = SpaceKnowledge.proofProblem(of: brick, anchor: anchor, now: now) {
                let lacksHistory = SpaceKnowledge.historyProof(of: brick, anchor: anchor) != nil
                reply = (failure + (lacksHistory ? " Or name a git repository of this space with repo." : ""), true)
            } else {
                loaded.state.proposals.append(BrickProposal(
                    brick: brick, proposedAt: now, leadWorkspaceID: parent.workspaceID, leadAgentUUID: parent.agentUUID
                ))
                do {
                    try store.save(loaded.state, now: now)
                    reply = ("Proposed to the user as \(brick.id), about \(anchor.name): they validate or dismiss it from Review on your row "
                        + "in the sidebar, or in Knowledge (⌃⌘K). Say so in one line of your reply to them. "
                        + "Until it is validated, no agent gets it.", false)
                } catch {
                    reply = ("Nirux couldn’t save the proposal: \(error.localizedDescription)", true)
                }
            }
            let waiting = SpaceKnowledge.waiting(spaceID: spaceID, serves: serves)
            DispatchQueue.main.async { @MainActor [weak self] in
                self?.showWaitingBricks(waiting, inSpace: spaceID)
                answer(reply.0, reply.1)
                if !reply.1 { self?.readKnowledge(inSpace: spaceID) }
            }
        }
    }

    nonisolated static func text(of refusal: KnowledgeStore.Loaded.Refusal) -> String {
        switch refusal {
        case .invalid(let problem): return problem
        case .alreadyPending(let since):
            return "You proposed this brick on \(LearnedRules.dayText(Date(timeIntervalSince1970: since))): it waits for the user. Don’t propose it again."
        case .dismissed(let at):
            return "The user dismissed this brick on \(LearnedRules.dayText(Date(timeIntervalSince1970: at))): don’t propose it again."
        case .exists(let status):
            return status == .open ? "This brick stands already: agents get it." : "This brick is \(status.title): \(status.reason ?? "")"
        case .takenBack: return "The user took back a fact this message asked for. Keep one only if they ask again."
        case .replacesUnknown(let id): return "No brick \(id) in this space to replace."
        case .replacesClosed(let id, let newer):
            return "\(id) no longer stands" + (newer.map { ": \($0) replaced it. Pass that one." } ?? ". Leave replaces out.")
        case .alreadyAbout(let id, let sentence, let status):
            guard status.isServed else {
                return "\(id) says it already, but agents no longer get it: it is \(status.title). “\(sentence)” Pass replaces: \(id) to keep it anew."
            }
            return "\(id) stands on this subject already: “\(sentence)” Pass replaces: \(id) if the user says it changed, or name another subject."
        case .restsOnUnknown(let id): return "No brick \(id) in this space to rest on."
        case .restsOnNotServed(let id, let status): return "\(id) is \(status.title): a brick can rest only on bricks agents get."
        case .tooManyPending: return "Enough bricks wait for the user already: propose this one once they decide."
        case .full: return "This space has \(KnowledgeStore.maxBricks) bricks: replace one (replaces), or the user retires one first."
        case .readOnly(let reason): return reason
        }
    }
}
