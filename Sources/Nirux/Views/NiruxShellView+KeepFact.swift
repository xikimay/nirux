import AppKit
import NiruxCore

// MARK: - Keep this (docs/design/knowledge-bricks.md)

/// A fact an agent kept at the user's request, said on its row for a while.
struct KeptFact {
    static let news: TimeInterval = 3600
    let brick: KnowledgeBrick
    let spaceID: String
    let at: TimeInterval
    let change: KnowledgeChange
}

/// The last one, and how many more.
struct SidebarKeptFact: Hashable {
    let id: String
    let title: String
    let sentence: String
    let others: Int

    var line: String { "Kept: \(title)" + (others > 0 ? " and \(others) more" : "") }
}

extension NiruxShellView {
    func keepFact(_ request: LeadChannel.Request, answer: @escaping LeadAnswer) {
        guard let (caller, column) = requestingTerminal(workspaceID: request.workspaceID, agentUUID: request.agentUUID) else {
            return answer("Only an agent Nirux started can keep a fact.", true)
        }
        guard !caller.startedOutsideNirux else {
            return answer("This workspace was opened by a link from outside Nirux: its agents can't keep facts.", true)
        }
        let asked: KeepFactTool.Arguments
        switch KeepFactTool.parse(request.argumentObject) {
        case .success(let arguments): asked = arguments
        case .failure(let problem): return answer(problem.message, true)
        }
        let snapshot = ProcessSnapshot()
        let foreground = column.pty?.foregroundProcess(snapshot: snapshot)
        let transcript = foreground.flatMap { callingTranscript(of: column, agent: $0, thread: request.callerThreadID, snapshot: snapshot) }
        let input = column.pty?.typedInput
        let author = foreground?.agent?.productName ?? "An agent"
        let (task, agentUUID, spaceID, folder) = (caller.id, request.agentUUID, caller.profileID, caller.cwd)
        DispatchQueue.global(qos: .userInitiated).async {
            let read = KeepFactTool.evidence(for: asked, in: transcript, input: input, folder: folder, now: Date().timeIntervalSince1970)
            DispatchQueue.main.async { @MainActor [weak self] in
                guard let self else { return }
                let evidence: KeepFactTool.Evidence
                switch read {
                case .success(let found): evidence = found
                case .failure(let problem): return answer(problem.message, true)
                }
                changeKnowledge(inSpace: spaceID, { loaded, now in
                    let brick = KnowledgeBrick(
                        sentence: asked.fact, subject: asked.subject, scope: asked.replaces.flatMap { loaded.bricks[$0]?.scope } ?? .space,
                        proofs: evidence.proofs, replaces: asked.replaces, proposedBy: author
                    )
                    try Self.checkFact(brick, in: loaded, now: now, for: evidence.step, askedAt: evidence.at)
                    if let document = evidence.document { try SpaceKnowledge.store(spaceID: spaceID)?.keepDocument(document) }
                    var changed = loaded
                    if evidence.step == .keeping {
                        changed.keep(brick, now: now, askedAt: evidence.at)
                    } else {
                        changed.state.proposals.append(BrickProposal(
                            brick: brick, proposedAt: now, leadWorkspaceID: task, leadAgentUUID: agentUUID,
                            isRequested: evidence.step == .request ? true : nil, askedAt: evidence.at
                        ))
                    }
                    return changed
                }, toastsFailure: false) { [weak self] result in
                    switch result {
                    case .failure(let error): answer(error.localizedDescription, true)
                    case .success(let change):
                        guard let brick = change.added.first else { return answer("Nirux couldn't keep this fact.", true) }
                        if evidence.step == .keeping {
                            let fact = KeptFact(brick: brick, spaceID: spaceID, at: Date().timeIntervalSince1970, change: change)
                            self?.keptFacts[task, default: []].append(fact)
                            self?.updateSidebar()
                        }
                        answer(KeepFactTool.answer(brick.id, on: evidence, serves: SpaceDefaultsStore.defaults(forSpace: spaceID).servesKnowledge), false)
                    }
                }
            }
        }
    }

    /// With the secrets memory_search would withhold.
    nonisolated private static func checkFact(
        _ brick: KnowledgeBrick, in loaded: KnowledgeStore.Loaded, now: TimeInterval, for step: KnowledgeStore.Loaded.Step, askedAt: TimeInterval
    ) throws {
        let secret = brick.words.contains(where: HistorySearch.holdsSecret) ? KnowledgeBrick.secretProblem : nil
        if let problem = secret ?? loaded.refusal(of: brick, now: now, macOS: SpaceKnowledge.macOS, for: step, askedAt: askedAt).map(text(of:)) {
            throw ProjectMemory.WriteError.failed(problem)
        }
    }

    /// The transcript of the conversation the user types in, when that is
    /// the one that calls: a Codex subagent's own holds what it was told.
    private func callingTranscript(
        of column: ColumnState, agent: ForegroundProcess, thread: String?, snapshot: ProcessSnapshot
    ) -> KeepFactTool.Transcript? {
        switch agent.agent {
        case .claude:
            return column.pty?.transcriptPath.map { .init(agent: .claude, path: $0) }
        case .codex:
            let rollouts = Self.rollouts(heldBy: agent.instance, in: snapshot)
            guard let thread, column.provenCodexSessionID(of: agent).map({ $0 == thread }) ?? (Set(rollouts).count == 1) else { return nil }
            return rollouts.first { $0.hasSuffix("-\(thread).jsonl") }.map { .init(agent: .codex, path: $0) }
        case .agy:
            // The column learns of a `/resume` at its turn's end only: the
            // conversation names itself.
            return (thread ?? conversation(of: column, foreground: agent)).flatMap(UUID.init(uuidString:)).map {
                .init(agent: .agy, path: agyTranscript(of: $0.uuidString.lowercased()))
            }
        case .grok, .gemini, .opencode, nil:
            return nil
        }
    }

    /// The user says how a fact of theirs reads now.
    func replaceFact(
        _ id: String, by brick: KnowledgeBrick, inSpace spaceID: String,
        completion: @escaping @MainActor (Result<KnowledgeChange, any Error>) -> Void
    ) {
        changeKnowledge(inSpace: spaceID, { loaded, now in
            guard loaded.state(of: id).closedAt == nil else { throw ProjectMemory.WriteError.failed("It was decided meanwhile.") }
            try Self.checkFact(brick, in: loaded, now: now, for: .keeping, askedAt: now)
            var changed = loaded
            changed.keep(brick, now: now)
            return changed
        }, selecting: brick.id, completion: completion)
    }

    // MARK: On its row

    func keptFact(of workspace: WorkspaceState, now: TimeInterval) -> SidebarKeptFact? {
        let facts = (keptFacts[workspace.id] ?? []).filter { now - $0.at < KeptFact.news }
        return facts.last.map { last in
            SidebarKeptFact(id: last.brick.id, title: last.brick.title, sentence: last.brick.sentence, others: facts.count - 1)
        }
    }

    func undoKeptFact(_ id: String, workspaceID: String) {
        guard let fact = keptFacts[workspaceID]?.last(where: { $0.brick.id == id }) else { return }
        undoKnowledge(fact.change, of: id, inSpace: fact.spaceID)
    }

    /// A fact undone, replaced or retired is no news.
    func dropKeptFacts(goneIn change: KnowledgeChange, ofSpace spaceID: String) {
        let left = keptFacts.mapValues { $0.filter { $0.spaceID != spaceID || change.leavesStanding($0.brick.id) } }
        guard left.values.map(\.count) != keptFacts.values.map(\.count) else { return }
        keptFacts = left
        updateSidebar()
    }
}
