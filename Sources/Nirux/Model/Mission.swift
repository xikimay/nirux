import Foundation

/// A small, explicit parent/child handoff created with a Nirux worktree.
/// The event list is a durable mailbox for correlated questions, responses,
/// the child's explicit completion result, and the parent's instructions.
struct Mission: Codable, Equatable {
    enum Status: String, Codable {
        case active
        case completed
    }

    let id: String
    var parentWorkspaceID: String
    var parentAgentUUID: String
    let childWorkspaceID: String
    let childAgentUUID: String
    /// `CodingAgent`'s raw value, or "agent" when the child started none.
    var childAgentKind: String
    let branch: String
    var status: Status
    let createdAt: TimeInterval
    var updatedAt: TimeInterval
    var events: [MissionEvent]
    /// The parent is a space's Lead (docs/design/spaces.md, "The Lead"): the
    /// Mission works even with Mission handoffs off in Settings. Nil (an
    /// older build's record) means no.
    var reportsToLead: Bool?
    /// The parent is a task's agent, which started this sub-task with its
    /// tools (`start_task`, see TaskTools): the Mission works with Mission
    /// handoffs off too. Nil means no.
    var reportsToTask: Bool?
    /// The parent is a space's Lead telling a task of its space that
    /// doesn't report to it: the Mission carries the Lead's instructions
    /// only, never the task's questions or result, and code counting a
    /// parent's Missions or a child's leaves it out. Nil means no.
    var oneWay: Bool?
    /// The parent started the child and wrote its first prompt (a Lead's or
    /// a task's start_task, an agent's worktree request): until the user
    /// types to the child, its turn-end questions are the parent's. Nil:
    /// the user started it (⌘N), or an older build's record.
    var startedByParent: Bool?
    /// What Nirux itself tells the parent of its child: a launch that didn't
    /// start (`MissionEvent.Kind.didNotStart`). Kept out of `events`, which
    /// a build before them decodes with `Kind` closed. Nil: none.
    var notices: [MissionEvent]?

    var childAgent: CodingAgent? { CodingAgent(rawValue: childAgentKind) }

    /// Its events, its notices with them.
    var allEvents: [MissionEvent] { events + (notices ?? []) }

    /// A restarted worker has no blocking ask to receive these answers.
    mutating func deliverOutstandingAnswersToPrompt() {
        let round = events.lastIndex { $0.kind == .completed }.map { $0 + 1 } ?? 0
        let received = Set(events.compactMap { $0.kind == .response && $0.childConsumedAt != nil ? $0.inReplyTo : nil })
        for index in round..<events.count where events[index].kind == .question && !received.contains(events[index].id) {
            events[index].expectsTypedAnswer = true
        }
    }

    /// Carried whatever the Mission handoffs setting: a Lead's task, a
    /// sub-task a task's agent started with its tools, or a Lead's tells.
    var isAlwaysCarried: Bool { reportsToLead == true || reportsToTask == true || oneWay == true }

    /// Whether Nirux carries this Mission's messages, given the Mission
    /// handoffs setting.
    func isCarried(handoffsEnabled: Bool) -> Bool {
        handoffsEnabled || isAlwaysCarried
    }

    /// When it last became active: its start, or the first instruction its
    /// child took after its last completion; nil when a resume reopened it.
    var activeSince: TimeInterval? {
        guard let completed = events.last(where: { $0.kind == .completed })?.timestamp else { return createdAt }
        return events.compactMap { $0.kind == .instruction ? $0.childConsumedAt : nil }.filter { $0 > completed }.min()
    }

    /// A tell or an answer Nirux will still bring its child.
    func messageForChild(now: TimeInterval, handoffsEnabled: Bool) -> MissionEvent? {
        guard isCarried(handoffsEnabled: handoffsEnabled) else { return nil }
        return events.first { [.instruction, .response].contains($0.kind) && MissionStore.isPendingDelivery($0, in: self, now: now) }
    }

    /// Whether its child may ask or report: it is active, or the turn that
    /// reads one of its tells runs (a hook took it, `claimed`: Nirux
    /// records it at that turn's end).
    func takesReports(claimed: () -> Set<String>) -> Bool {
        guard status != .active else { return true }
        let pending = events.filter(\.isUntypedInstruction)
        guard !pending.isEmpty else { return false }
        let claimed = claimed()
        return pending.contains { claimed.contains($0.id) }
    }

    var waitingQuestion: MissionEvent? {
        waitingQuestions.min { $0.isAsked(before: $1) }
    }

    var waitingQuestions: [MissionEvent] { status == .active ? events.filter(isWaiting) : [] }

    func isWaiting(_ question: MissionEvent) -> Bool {
        question.kind == .question && question.parentConsumedAt == nil
            && !events.contains { $0.kind == .response && $0.inReplyTo == question.id }
    }

    /// The space's Lead that sent `instruction`, if one did.
    func lead(sending instruction: MissionEvent) -> NewTask.MissionParent? {
        instruction.leadSender ?? (reportsToLead == true || oneWay == true
            ? NewTask.MissionParent(workspaceID: parentWorkspaceID, agentUUID: parentAgentUUID) : nil)
    }

    /// The agent its child runs, when Nirux delivers its parent's messages:
    /// typed into Claude Code or Antigravity, or handed to Codex's queue.
    var deliveryAgent: CodingAgent? {
        childAgent.flatMap { $0.receivesMissionMessages ? $0 : nil }
    }
}

/// An explicit mailbox event. `deliveredAt` is set once the app has acted
/// on the event (a notification, the child's card, typing it into a prompt
/// is then retried from the ledger), so a relaunch doesn't act twice.
struct MissionEvent: Codable, Equatable {
    enum Kind: String, Codable {
        case question
        case completed
        case response
        /// Parent → child (`tell`): typed into the child's prompt once it
        /// is free, which sets `childConsumedAt`.
        case instruction
        /// Internal inbox acknowledgement: from the parent for a question or
        /// completion, from the child for a response. It updates the target
        /// event and is not retained as a user-visible Mission event.
        case acknowledged
        /// Nirux → parent: its child's agent didn't start
        /// (`ShellLaunch.notStarted`), once per launch. Only in
        /// `Mission.notices`: in `events`, an older build, whose `Kind` is
        /// closed, couldn't read its ledger at all.
        case didNotStart
    }

    let id: String
    let missionID: String
    let childWorkspaceID: String
    let childAgentUUID: String
    let parentWorkspaceID: String?
    let parentAgentUUID: String?
    let kind: Kind
    let message: String
    /// Question/completion event this response or acknowledgement targets.
    let inReplyTo: String?
    let timestamp: TimeInterval
    var deliveredAt: TimeInterval?
    /// Separate from `deliveredAt`: whether the parent agent CLI has
    /// consumed this child event. UI display must not consume an agent inbox.
    var parentConsumedAt: TimeInterval?
    /// Set on a response once the child's `ask` has printed it, or Nirux
    /// typed it into the child's prompt. Asking the same question again
    /// replays the answer for a short window (a rerun after a cut-off
    /// command), then starts a new exchange. Set on an instruction once
    /// Nirux typed it into the child's prompt.
    var childConsumedAt: TimeInterval?
    /// Set on a question or a completion once Nirux typed it into the
    /// parent's prompt. Builds before it ignore the key.
    var parentTypedAt: TimeInterval?
    /// The child's prompt receives the answer when its ask returned or its worker restarted.
    var expectsTypedAnswer: Bool?
    /// On a response: the user wrote it in Nirux, not the parent agent.
    var answeredByUser: Bool?
    /// On a question: what blocks the child (`ask --kind`). Nil: it didn't say.
    var questionKind: QuestionKind?
    /// On a question: the answer the child would pick (`ask --recommend`),
    /// one line; for an `access` question, what is needed and where.
    var recommendation: String?
    /// On a response: it is the question's recommendation, accepted.
    var acceptedRecommendation: Bool?
    /// On a question: the parent (a space's Lead, `ask_user`) handed it to
    /// the user, for this reason. Its row turns amber at once.
    var handedToUserBecause: String?
    /// When, epoch seconds; nil on one an older build handed over.
    var handedToUserAt: TimeInterval?
    /// On a question: when it stopped waiting because its child took a
    /// prompt after it, unanswered (`MissionStore.retireQuestions`).
    var retiredAt: TimeInterval?
    /// On a question: when the user put it aside (Dismiss). It still waits for
    /// its answer, from them or its parent.
    var dismissedAt: TimeInterval?
    /// On an instruction: Nirux types it at the child's next free prompt
    /// until then (`MissionEventCLI.instructionLifetime` after it was sent).
    /// Nil on one an older build recorded, which had an hour.
    var typableUntil: TimeInterval?
    /// On an instruction: the conversation its child's `claude` held when
    /// Nirux recorded it. A `claude` holding it after a restart (resuming
    /// it) takes it too.
    var childSessionID: String?
    /// On an instruction still untyped `MissionEventCLI.instructionHeldNotice`
    /// after it was sent: when its sender heard what held it.
    var heldNoticeAt: TimeInterval?
    /// On an instruction Nirux gave up untyped (its time ran out, or its
    /// child can't take it any more): when, its sender told.
    var expiredAt: TimeInterval?
    /// On an instruction: its sender took it back untyped (`withdraw_tell`),
    /// at `expiredAt`, which older builds stop at too.
    var withdrawn: Bool?
    /// On an instruction: the space's Lead that sent it on this Mission,
    /// whose parent is another agent. Its held and given-up lines go to
    /// the Lead, and Nirux types it under a line saying it's the Lead's.
    var leadSender: NewTask.MissionParent?

    /// What blocks a child that asks, so the parent or the user settles it
    /// in one step. Open: a kind a later build adds decodes here too, as its
    /// raw value, instead of making the whole ledger unreadable.
    struct QuestionKind: RawRepresentable, Codable, Hashable {
        let rawValue: String

        /// A choice the task leaves open.
        static let decision = QuestionKind(rawValue: "decision")
        /// Something only a person can give: a login, a secret, a permission.
        static let access = QuestionKind(rawValue: "access")
        /// The task contradicts the code or itself.
        static let specMismatch = QuestionKind(rawValue: "spec-mismatch")
        /// The kinds `ask --kind` takes.
        static let known = [decision, access, specMismatch]

        init(rawValue: String) {
            self.rawValue = rawValue
        }

        init(from decoder: Decoder) throws {
            rawValue = try decoder.singleValueContainer().decode(String.self)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
    }

    /// The recommendation a reply may send as the answer.
    var acceptableRecommendation: String? {
        Self.acceptable(recommendation, of: questionKind)
    }

    /// `recommendation` if a reply may send it as the answer: an access
    /// question's says what is needed, which accepting doesn't give, and a
    /// kind this build doesn't know may be like it.
    static func acceptable(_ recommendation: String?, of kind: QuestionKind?) -> String? {
        guard let kind else { return recommendation }
        return [.decision, .specMismatch].contains(kind) ? recommendation : nil
    }

    /// Of two questions a child waits on, the one to show: the user has dealt with one they put aside.
    func isAsked(before other: MissionEvent) -> Bool {
        (dismissedAt == nil ? 0 : 1, timestamp) < (other.dismissedAt == nil ? 0 : 1, other.timestamp)
    }

    /// An instruction neither typed, given up nor withdrawn yet.
    var isUntypedInstruction: Bool { kind == .instruction && childConsumedAt == nil && expiredAt == nil }

    /// Until when Nirux may type this instruction.
    var instructionDeadline: TimeInterval {
        typableUntil ?? timestamp + MissionEventCLI.olderInstructionLifetime
    }

    init(
        id: String,
        missionID: String,
        childWorkspaceID: String,
        childAgentUUID: String,
        parentWorkspaceID: String? = nil,
        parentAgentUUID: String? = nil,
        kind: Kind,
        message: String,
        inReplyTo: String? = nil,
        timestamp: TimeInterval,
        deliveredAt: TimeInterval? = nil,
        parentConsumedAt: TimeInterval? = nil,
        childConsumedAt: TimeInterval? = nil,
        parentTypedAt: TimeInterval? = nil,
        expectsTypedAnswer: Bool? = nil,
        answeredByUser: Bool? = nil
    ) {
        self.id = id
        self.missionID = missionID
        self.childWorkspaceID = childWorkspaceID
        self.childAgentUUID = childAgentUUID
        self.parentWorkspaceID = parentWorkspaceID
        self.parentAgentUUID = parentAgentUUID
        self.kind = kind
        self.message = message
        self.inReplyTo = inReplyTo
        self.timestamp = timestamp
        self.deliveredAt = deliveredAt
        self.parentConsumedAt = parentConsumedAt
        self.childConsumedAt = childConsumedAt
        self.parentTypedAt = parentTypedAt
        self.expectsTypedAnswer = expectsTypedAnswer
        self.answeredByUser = answeredByUser
    }
}

struct MissionCreationRequest {
    let id: String
    let parentWorkspaceID: String
    let parentAgentUUID: String
    let childWorkspaceID: String
    let childAgentUUID: String
    let childAgentKind: String
    let branch: String
    /// The parent is a space's Lead (see `Mission.reportsToLead`).
    var reportsToLead = false
    /// The parent is a task's agent and its tools (see `Mission.reportsToTask`).
    var reportsToTask = false
    /// A Lead's tells to a task that doesn't report to it (see `Mission.oneWay`).
    var oneWay = false
    /// See `Mission.startedByParent`.
    var startedByParent = false
}

/// Durable mission state. Writes are immediate because this store is also
/// the restart-safe delivery ledger for pending child events.
@MainActor
final class MissionStore {
    static let shared = MissionStore()

    private(set) var missions: [Mission] = []
    let fileURL: URL
    private let persistsToDisk: Bool
    /// The ids of the letters hooks took and Nirux hasn't recorded yet.
    private let claimedLetters: () -> Set<String>
    private enum LedgerState: Equatable {
        case notLoaded
        case available
        case unavailable
    }
    var hasLoadedLedger: Bool { ledgerState == .available }
    private var ledgerState: LedgerState

    nonisolated static var defaultFileURL: URL {
        fileURL(in: Persistence.stateDirectory)
    }

    nonisolated static func fileURL(in stateDirectory: URL) -> URL {
        stateDirectory.appendingPathComponent("missions.json")
    }

    init(
        fileURL: URL = MissionStore.defaultFileURL, persistsToDisk: Bool = true,
        claimedLetters: @escaping () -> Set<String> = MissionWaitHook.claimedLetters
    ) {
        self.fileURL = fileURL
        self.persistsToDisk = persistsToDisk
        self.claimedLetters = claimedLetters
        ledgerState = persistsToDisk ? .notLoaded : .available
    }

    @discardableResult
    func load() -> Bool {
        guard persistsToDisk else {
            ledgerState = .available
            return true
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            missions = []
            ledgerState = .available
            return true
        }
        do {
            let data = try Data(contentsOf: fileURL)
            missions = try JSONDecoder().decode([Mission].self, from: data)
            ledgerState = .available
            return true
        } catch {
            ledgerState = .unavailable
            NSLog("[MissionStore] Failed to load missions: %@", error.localizedDescription)
            return false
        }
    }

    func ensureLoaded() -> Bool {
        ledgerState == .available || load()
    }

    @discardableResult
    func create(
        _ request: MissionCreationRequest,
        enabled: Bool,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> Mission? {
        guard enabled || request.reportsToLead || request.reportsToTask || request.oneWay,
              ensureLoaded(),
              Self.isIdentifier(request.id),
              Self.isIdentifier(request.parentWorkspaceID),
              Self.isIdentifier(request.parentAgentUUID),
              Self.isIdentifier(request.childWorkspaceID),
              Self.isIdentifier(request.childAgentUUID),
              !request.childAgentKind.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !request.branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !missions.contains(where: { $0.id == request.id })
        else { return nil }

        let mission = Mission(
            id: request.id,
            parentWorkspaceID: request.parentWorkspaceID,
            parentAgentUUID: request.parentAgentUUID,
            childWorkspaceID: request.childWorkspaceID,
            childAgentUUID: request.childAgentUUID,
            childAgentKind: request.childAgentKind,
            branch: request.branch,
            status: .active,
            createdAt: now,
            updatedAt: now,
            events: [],
            reportsToLead: request.reportsToLead ? true : nil,
            reportsToTask: request.reportsToTask ? true : nil,
            oneWay: request.oneWay ? true : nil,
            startedByParent: request.startedByParent ? true : nil
        )
        var updated = missions
        updated.append(mission)
        return commit(updated) ? mission : nil
    }

    /// Switch all routes into this terminal together, including a Lead's one-way tells.
    func resumeWorker(workspaceID: String, agentUUID: String, missionID: String?, as agent: CodingAgent) -> Bool {
        guard ensureLoaded() else { return false }
        var updated = missions
        let routes = updated.indices.filter { updated[$0].childWorkspaceID == workspaceID && updated[$0].childAgentUUID == agentUUID }
        guard missionID == nil || routes.contains(where: { updated[$0].id == missionID }) else { return false }
        for index in routes {
            updated[index].childAgentKind = agent.rawValue
            if updated[index].id == missionID { updated[index].status = .active }
            let events = updated[index].events
            updated[index].deliverOutstandingAnswersToPrompt()
            for event in events.indices where events[event].isUntypedInstruction {
                updated[index].events[event].childSessionID = nil
            }
        }
        return updated == missions || commit(updated)
    }

    func prepareAnswersForResume(missionID: String, agentUUID: String) -> Bool {
        guard ensureLoaded() else { return false }
        guard let index = missions.firstIndex(where: { $0.id == missionID && $0.childAgentUUID == agentUUID }) else { return true }
        var updated = missions
        updated[index].deliverOutstandingAnswersToPrompt()
        return updated[index] == missions[index] || commit(updated)
    }

    /// A worker's conversation became its space's Lead, which reports to
    /// nobody: its Missions as a child end, and nothing still waiting on
    /// either side of them is typed.
    func endChildMissions(workspaceID: String, agentUUID: String, at now: TimeInterval) -> Bool {
        endMissions(at: now) { $0.childWorkspaceID == workspaceID && $0.childAgentUUID == agentUUID }
    }

    /// End all active waits for the closing sub-task in one ledger write.
    /// Only committed transitions are returned for parent notification.
    func endFollowedMissions(of workspaceID: String, at now: TimeInterval) -> [Mission]? {
        guard ensureLoaded() else { return nil }
        let followed = missions.filter { $0.childWorkspaceID == workspaceID && $0.reportsToTask == true && $0.status == .active }
        let ids = Set(followed.map(\.id))
        guard ids.isEmpty || endMissions(at: now, where: { ids.contains($0.id) }) else { return nil }
        return followed
    }

    private func endMissions(at now: TimeInterval, where ends: (Mission) -> Bool) -> Bool {
        guard ensureLoaded() else { return false }
        let updated = missions.map { original -> Mission in
            guard ends(original) else { return original }
            var mission = original
            mission.status = .completed
            for index in mission.events.indices {
                let event = mission.events[index]
                switch event.kind {
                case .question, .completed:
                    guard event.parentConsumedAt == nil else { continue }
                    mission.events[index].parentConsumedAt = now
                    if event.kind == .question { mission.events[index].retiredAt = now }
                case .instruction:
                    guard event.childConsumedAt == nil, event.expiredAt == nil else { continue }
                    mission.events[index].expiredAt = now
                case .response, .acknowledged, .didNotStart:
                    continue
                }
            }
            if mission != original { mission.updatedAt = now }
            return mission
        }
        return updated == missions || commit(updated)
    }

    /// A task's conversation became its space's Lead: the Missions it
    /// parented report to the Lead's agent now, as the Lead's own tasks.
    func reparentMissions(
        fromWorkspace workspaceID: String, agentUUID: String, toLead leadID: String, leadAgentUUID: String, at now: TimeInterval
    ) -> Bool {
        guard ensureLoaded() else { return false }
        let updated = missions.map { original -> Mission in
            guard original.parentWorkspaceID == workspaceID, original.parentAgentUUID == agentUUID, original.oneWay != true
            else { return original }
            var mission = original
            mission.parentWorkspaceID = leadID
            mission.parentAgentUUID = leadAgentUUID
            mission.reportsToLead = true
            mission.reportsToTask = nil
            mission.updatedAt = now
            return mission
        }
        return updated == missions || commit(updated)
    }

    struct AcceptedEvent {
        let mission: Mission
        let event: MissionEvent
    }

    enum ProcessingResult {
        case rejected
        case persistenceFailed
        case accepted(AcceptedEvent?)
    }

    /// Validate routing identities against the recorded Mission. Child
    /// reports must match the child; responses, instructions and
    /// acknowledgements must match the parent, and a response or an
    /// acknowledgement must reference a real pending child event.
    func accept(_ incoming: MissionEvent, enabled: Bool) -> AcceptedEvent? {
        guard case let .accepted(event) = process(incoming, enabled: enabled) else { return nil }
        return event
    }

    // This single transition keeps validation and its in-memory mutation
    // adjacent so persistence commits exactly one candidate Mission ledger.
    /// `fromUser` is the trusted UI path (`respond`): only it may mark a
    /// response as the user's; `lead`, the app's (a Lead's `tell`): only it
    /// may mark an instruction as a Lead's. `replacing`: the parent's
    /// untyped answer this one takes the place of (`whyAnswerStays`).
    func process(
        _ incoming: MissionEvent, enabled: Bool, fromUser: Bool = false, lead: NewTask.MissionParent? = nil, replacing: MissionEvent? = nil
    ) -> ProcessingResult {
        guard ensureLoaded() else { return .persistenceFailed }
        guard incoming.deliveredAt == nil,
              incoming.parentConsumedAt == nil,
              incoming.childConsumedAt == nil,
              incoming.parentTypedAt == nil,
              Self.isIdentifier(incoming.id),
              Self.isIdentifier(incoming.missionID),
              Self.isIdentifier(incoming.childWorkspaceID),
              Self.isIdentifier(incoming.childAgentUUID),
              let index = missions.firstIndex(where: { $0.id == incoming.missionID }),
              missions[index].isCarried(handoffsEnabled: enabled),
              missions[index].childWorkspaceID == incoming.childWorkspaceID,
              missions[index].childAgentUUID == incoming.childAgentUUID
        else { return .rejected }

        if let existing = missions[index].events.first(where: { $0.id == incoming.id }) {
            let pending = existing.deliveredAt == nil
                ? AcceptedEvent(mission: missions[index], event: existing)
                : nil
            return .accepted(pending)
        }

        let message = incoming.message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MissionEventCLI.fits(message, limit: MissionEventCLI.maxMessageLength) else {
            return .rejected
        }
        // A recommendation this build can't carry (a later CLI's) stays out;
        // the question goes through.
        let recommendation = incoming.kind == .question ? incoming.recommendation.flatMap(MissionEventCLI.recommendation) : nil

        var updated = missions
        let fromParent = incoming.parentWorkspaceID == missions[index].parentWorkspaceID
            && incoming.parentAgentUUID == missions[index].parentAgentUUID

        switch incoming.kind {
        case .question, .completed:
            guard missions[index].takesReports(claimed: claimedLetters),
                  missions[index].oneWay != true,
                  incoming.parentWorkspaceID == nil,
                  incoming.parentAgentUUID == nil,
                  incoming.inReplyTo == nil
            else { return .rejected }

        case .response:
            guard missions[index].status == .active,
                  fromParent,
                  let questionID = incoming.inReplyTo,
                  let questionIndex = missions[index].events.firstIndex(where: {
                      $0.id == questionID && $0.kind == .question
                  }),
                  !missions[index].events.contains(where: {
                      $0.kind == .response && $0.inReplyTo == questionID && $0.id != replacing?.id
                  }),
                  incoming.acceptedRecommendation != true
                      || missions[index].events[questionIndex].acceptableRecommendation == message
            else { return .rejected }
            updated[index].events[questionIndex].parentConsumedAt = incoming.timestamp
            updated[index].events.removeAll { $0.id == replacing?.id }

        case .instruction:
            // Any status: a follow-up after `completed` reopens the Mission
            // once it is typed (see `markInstructionTyped`).
            guard fromParent, incoming.inReplyTo == nil else { return .rejected }

        case .acknowledged:
            return processAcknowledgement(incoming, missionIndex: index)

        case .didNotStart:
            // Nirux records it itself (`noteDidNotStart`), never from the queue.
            return .rejected
        }

        var event = MissionEvent(
            id: incoming.id,
            missionID: incoming.missionID,
            childWorkspaceID: incoming.childWorkspaceID,
            childAgentUUID: incoming.childAgentUUID,
            parentWorkspaceID: incoming.parentWorkspaceID,
            parentAgentUUID: incoming.parentAgentUUID,
            kind: incoming.kind,
            message: message,
            inReplyTo: incoming.inReplyTo,
            timestamp: incoming.timestamp,
            deliveredAt: nil,
            parentConsumedAt: nil,
            // A Claude Code child's `ask` ends its turn (MissionEventCLI.ask):
            // the store decides from the recorded child, not from the queue.
            expectsTypedAnswer: incoming.kind == .question
                && missions[index].childAgent == .claude ? true : nil,
            answeredByUser: incoming.kind == .response && fromUser ? true : nil
        )
        if event.kind == .instruction {
            event.typableUntil = event.timestamp + MissionEventCLI.instructionLifetime
            event.leadSender = lead
        }
        if event.kind == .question {
            // A kind this build doesn't know (a later CLI's) may not be an
            // answer: it stays out with its recommendation.
            let known = incoming.questionKind.map(MissionEvent.QuestionKind.known.contains) ?? true
            event.questionKind = known ? incoming.questionKind : nil
            event.recommendation = known ? recommendation : nil
        }
        if event.kind == .response, incoming.acceptedRecommendation == true {
            event.acceptedRecommendation = true
        }
        updated[index].events.append(event)
        updated[index].updatedAt = event.timestamp
        if event.kind == .completed {
            let answered = Set(updated[index].events.compactMap { candidate in
                candidate.kind == .response ? candidate.inReplyTo : nil
            })
            for eventIndex in updated[index].events.indices
            where updated[index].events[eventIndex].kind == .question
                && updated[index].events[eventIndex].parentConsumedAt == nil
                && !answered.contains(updated[index].events[eventIndex].id) {
                updated[index].events[eventIndex].parentConsumedAt = event.timestamp
            }
            updated[index].status = .completed
        } else if event.kind == .question {
            // Asked about a tell its turn reads.
            updated[index].status = .active
        }
        guard commit(updated) else { return .persistenceFailed }
        return .accepted(AcceptedEvent(mission: missions[index], event: event))
    }

    /// Acknowledgements update their target and are not retained: the parent
    /// consumes a question or completion, the child receives a response.
    private func processAcknowledgement(
        _ incoming: MissionEvent, missionIndex index: Int
    ) -> ProcessingResult {
        let mission = missions[index]
        let fromChild = incoming.parentWorkspaceID == nil && incoming.parentAgentUUID == nil
        guard fromChild
                || (incoming.parentWorkspaceID == mission.parentWorkspaceID
                    && incoming.parentAgentUUID == mission.parentAgentUUID)
        else { return .rejected }
        let targetKinds: Set<MissionEvent.Kind> = fromChild ? [.response] : [.question, .completed]
        guard let targetID = incoming.inReplyTo,
              let targetIndex = mission.events.firstIndex(where: {
                  $0.id == targetID && targetKinds.contains($0.kind)
              })
        else { return .rejected }
        let consumedAt: WritableKeyPath<MissionEvent, TimeInterval?> =
            fromChild ? \.childConsumedAt : \.parentConsumedAt
        guard mission.events[targetIndex][keyPath: consumedAt] == nil else { return .accepted(nil) }
        var updated = missions
        updated[index].events[targetIndex][keyPath: consumedAt] = incoming.timestamp
        return commit(updated) ? .accepted(nil) : .persistenceFailed
    }

    /// Trusted UI response path: the user answers instead of the parent. It
    /// uses the same validation and persistence as a parent-agent CLI
    /// response, then returns the accepted event for the caller to act on.
    /// `acceptingRecommendation`: `message` is the question's recommendation,
    /// accepted (Accept).
    func respond(
        to questionID: String,
        message: String,
        acceptingRecommendation: Bool = false,
        enabled: Bool,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> AcceptedEvent? {
        guard let mission = missions.first(where: { candidate in
            candidate.events.contains(where: { $0.id == questionID && $0.kind == .question })
        }) else { return nil }
        var response = MissionEvent(
            id: UUID().uuidString,
            missionID: mission.id,
            childWorkspaceID: mission.childWorkspaceID,
            childAgentUUID: mission.childAgentUUID,
            parentWorkspaceID: mission.parentWorkspaceID,
            parentAgentUUID: mission.parentAgentUUID,
            kind: .response,
            message: message,
            inReplyTo: questionID,
            timestamp: now
        )
        response.acceptedRecommendation = acceptingRecommendation ? true : nil
        guard case let .accepted(accepted) = process(response, enabled: enabled, fromUser: true) else { return nil }
        return accepted
    }

    /// The Lead's `ask_user`: a question that still waits for an answer
    /// goes to the user, with the Lead's reason. Nil when there is no such
    /// question, or the ledger couldn't be saved.
    func handToUser(questionID: String, because why: String, now: TimeInterval = Date().timeIntervalSince1970) -> Mission? {
        guard ensureLoaded(),
              let missionIndex = missions.firstIndex(where: { $0.events.contains { $0.id == questionID && $0.kind == .question } }),
              missions[missionIndex].status == .active,
              !missions[missionIndex].events.contains(where: { $0.kind == .response && $0.inReplyTo == questionID }),
              let eventIndex = missions[missionIndex].events.firstIndex(where: { $0.id == questionID })
        else { return nil }
        var updated = missions
        updated[missionIndex].events[eventIndex].handedToUserBecause = why
        updated[missionIndex].events[eventIndex].handedToUserAt = now
        updated[missionIndex].updatedAt = now
        return commit(updated) ? updated[missionIndex] : nil
    }

    /// The user's Dismiss on a question that still waits. False when it no longer does, or the ledger couldn't be saved.
    func dismissQuestion(_ questionID: String, at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard ensureLoaded() else { return false }
        for (index, mission) in missions.enumerated() where mission.status == .active {
            guard let question = mission.events.firstIndex(where: { $0.id == questionID && mission.isWaiting($0) }) else { continue }
            var updated = missions
            updated[index].events[question].dismissedAt = now
            return commit(updated)
        }
        return false
    }

    func isWaiting(onQuestion questionID: String) -> Bool {
        missions.contains { mission in mission.status == .active && mission.events.contains { $0.id == questionID && mission.isWaiting($0) } }
    }

    func response(to questionID: String) -> MissionEvent? {
        missions.lazy.flatMap(\.events).first(where: {
            $0.kind == .response && $0.inReplyTo == questionID
        })
    }

    func pendingEvents() -> [AcceptedEvent] {
        missions.flatMap { mission in
            mission.events.compactMap { event in
                event.deliveredAt == nil ? AcceptedEvent(mission: mission, event: event) : nil
            }
        }.sorted { $0.event.timestamp < $1.event.timestamp }
    }

    /// The child took the instruction in at `timestamp`: it has work
    /// again, so its Mission is active, even after `completed`. Not when
    /// the child completed after that: a hook's tell is recorded at the end
    /// of the turn that read it, and that turn's result answered it.
    @discardableResult
    func markInstructionTyped(
        eventID: String, at timestamp: TimeInterval = Date().timeIntervalSince1970
    ) -> Bool {
        for missionIndex in missions.indices {
            guard let eventIndex = missions[missionIndex].events.firstIndex(where: {
                $0.id == eventID && $0.kind == .instruction && $0.childConsumedAt == nil
            }) else { continue }
            var updated = missions
            updated[missionIndex].events[eventIndex].childConsumedAt = timestamp
            if !updated[missionIndex].events.contains(where: { $0.kind == .completed && $0.timestamp > timestamp }) {
                updated[missionIndex].status = .active
            }
            updated[missionIndex].updatedAt = max(updated[missionIndex].updatedAt, timestamp)
            let mission = updated[missionIndex]
            return commit(Self.retiringQuestions(
                in: updated, childWorkspaceID: mission.childWorkspaceID, childAgentUUID: mission.childAgentUUID, before: timestamp,
                seenIn: mission.id
            ))
        }
        return false
    }

    /// The user typed a prompt to the child at `promptedAt`: the questions it
    /// asked before stop waiting. False when none waited, or the ledger
    /// isn't written.
    @discardableResult
    func retireQuestions(childWorkspaceID: String, childAgentUUID: String, before promptedAt: TimeInterval) -> Bool {
        guard ensureLoaded() else { return false }
        let updated = Self.retiringQuestions(
            in: missions, childWorkspaceID: childWorkspaceID, childAgentUUID: childAgentUUID, before: promptedAt
        )
        return updated != missions && commit(updated)
    }

    /// `missions` with the questions the child asked before `promptedAt`
    /// and nobody answered retired, as its completion retires them: the
    /// prompt it took since answered them or moved it on. `seenIn`: only
    /// that Mission's questions its parent or the user saw (typed into the
    /// parent's prompt, handed to the user), for a parent's tell, which says
    /// nothing of one it never saw. Asked again, a question starts a new
    /// exchange.
    private static func retiringQuestions(
        in missions: [Mission], childWorkspaceID: String, childAgentUUID: String, before promptedAt: TimeInterval,
        seenIn missionID: String? = nil
    ) -> [Mission] {
        missions.map { mission in
            guard mission.childWorkspaceID == childWorkspaceID, mission.childAgentUUID == childAgentUUID,
                  missionID.map({ $0 == mission.id }) ?? true
            else { return mission }
            var mission = mission
            // An answered one was consumed with its answer.
            for index in mission.events.indices where mission.events[index].kind == .question
                && mission.events[index].parentConsumedAt == nil && mission.events[index].timestamp < promptedAt
                && (missionID == nil || mission.events[index].parentTypedAt != nil || mission.events[index].handedToUserBecause != nil) {
                mission.events[index].parentConsumedAt = promptedAt
                mission.events[index].retiredAt = promptedAt
            }
            return mission
        }
    }

    /// Messages Nirux may type into an agent's prompt, oldest first: a
    /// child's question or completion into its parent's, an answer or an
    /// instruction into the child's. Questions and completions are typed
    /// within `MissionEventCLI.parentMessageLifetime` (a parent busy longer
    /// leaves the question to the user, see `waitingQuestion`), instructions
    /// until `MissionEvent.instructionDeadline` unless given up; an answer is typed whenever the child is
    /// free, since the child ended its turn to wait for it. Launch selection
    /// also counts replies the previous worker's blocking ask didn't receive.
    func pendingPromptDeliveries(now: TimeInterval = Date().timeIntervalSince1970, includingBlockingAnswers: Bool = false) -> [AcceptedEvent] {
        missions.flatMap { mission in
            mission.allEvents.compactMap { event -> AcceptedEvent? in
                guard Self.isPendingDelivery(event, in: mission, now: now, includingBlockingAnswers: includingBlockingAnswers) else { return nil }
                return AcceptedEvent(mission: mission, event: event)
            }
        }.sorted { $0.event.timestamp < $1.event.timestamp }
    }

    func pendingPromptDelivery(_ pending: AcceptedEvent, now: TimeInterval = Date().timeIntervalSince1970) -> AcceptedEvent? {
        guard let mission = missions.first(where: { $0.id == pending.mission.id }),
              let event = mission.allEvents.first(where: { $0.id == pending.event.id }),
              Self.isPendingDelivery(event, in: mission, now: now)
        else { return nil }
        return AcceptedEvent(mission: mission, event: event)
    }

    /// The answer waiting to be typed into this child's prompt, if any.
    func pendingAnswer(childWorkspaceID: String, childAgentUUID: String) -> AcceptedEvent? {
        missions.lazy
            .filter { $0.childWorkspaceID == childWorkspaceID && $0.childAgentUUID == childAgentUUID }
            .flatMap { mission in
                mission.events.lazy.filter {
                    $0.kind == .response && Self.isPendingDelivery($0, in: mission, now: 0)
                }.map { AcceptedEvent(mission: mission, event: $0) }
            }
            .first
    }

    /// Whether Nirux will type `event` into its recipient's prompt.
    nonisolated static func isPendingDelivery(_ event: MissionEvent, in mission: Mission, now: TimeInterval, includingBlockingAnswers: Bool = false) -> Bool {
        switch event.kind {
        case .instruction:
            return event.childConsumedAt == nil && event.expiredAt == nil && now < event.instructionDeadline
        case .response:
            // Not once the child completed after asking: a `tell` may have
            // reopened the Mission since, for other work.
            guard mission.status == .active, event.childConsumedAt == nil,
                  let question = mission.events.first(where: { $0.id == event.inReplyTo && $0.kind == .question }),
                  question.expectsTypedAnswer == true || (includingBlockingAnswers && (mission.childAgent == .codex || mission.childAgent == .agy))
            else { return false }
            return !mission.events.contains { $0.kind == .completed && $0.timestamp > question.timestamp }
        case .question, .completed:
            return event.parentTypedAt == nil && now - event.timestamp < MissionEventCLI.parentMessageLifetime
                && awaitsParentReceipt(event, in: mission)
        case .didNotStart:
            return event.parentTypedAt == nil && now - event.timestamp < MissionEventCLI.parentMessageLifetime
        case .acknowledged:
            return false
        }
    }

    /// A question or final report still owed to the parent. Only automatic prompt delivery expires.
    nonisolated static func awaitsParentReceipt(_ event: MissionEvent, in mission: Mission) -> Bool {
        switch event.kind {
        case .question:
            // Not once its parent handed it to the user (`ask_user`).
            return mission.status == .active && event.parentConsumedAt == nil
                && event.handedToUserBecause == nil
                && !mission.events.contains { $0.kind == .response && $0.inReplyTo == event.id }
        case .completed:
            // Not once the child got more work from the parent: it moved on.
            // A Lead's result waits for its group (`MissionResultBatch`): work
            // sent meanwhile was sent without it.
            let held = mission.reportsToLead == true ? MissionResultBatch.window : 0
            return event.parentConsumedAt == nil
                && !mission.events.contains {
                    $0.kind == .instruction && $0.timestamp > event.timestamp + held && $0.childConsumedAt != nil
                }
        default:
            return false
        }
    }

    /// The message is in its recipient's prompt, or its hook's claim was
    /// read. Recorded after typing: after a failed save, what holds it is
    /// its claim on the hook's path, and on the typing path
    /// `NiruxShellView.finishTyping`'s hold in memory, which a relaunch
    /// drops, so it can be typed again then. A completion the parent read
    /// this way is consumed, as if `receive` had printed it; a question
    /// stays open until it is answered.
    @discardableResult
    func markTyped(
        _ delivery: AcceptedEvent, at timestamp: TimeInterval = Date().timeIntervalSince1970
    ) -> Bool {
        let eventID = delivery.event.id
        if delivery.event.kind == .instruction { return markInstructionTyped(eventID: eventID, at: timestamp) }
        if delivery.event.kind == .didNotStart { return markNoticeTyped(eventID: eventID, missionID: delivery.mission.id, at: timestamp) }
        guard let missionIndex = missions.firstIndex(where: { $0.id == delivery.mission.id }),
              let eventIndex = missions[missionIndex].events.firstIndex(where: { $0.id == eventID })
        else { return false }
        var updated = missions
        switch delivery.event.kind {
        case .response:
            guard updated[missionIndex].events[eventIndex].childConsumedAt == nil else { return false }
            updated[missionIndex].events[eventIndex].childConsumedAt = timestamp
        case .question, .completed:
            guard updated[missionIndex].events[eventIndex].parentTypedAt == nil else { return false }
            updated[missionIndex].events[eventIndex].parentTypedAt = timestamp
            if delivery.event.kind == .completed, updated[missionIndex].events[eventIndex].parentConsumedAt == nil {
                updated[missionIndex].events[eventIndex].parentConsumedAt = timestamp
            }
        case .instruction, .acknowledged, .didNotStart:
            return false
        }
        return commit(updated)
    }

    private func markNoticeTyped(eventID: String, missionID: String, at timestamp: TimeInterval) -> Bool {
        guard let missionIndex = missions.firstIndex(where: { $0.id == missionID }),
              let noticeIndex = missions[missionIndex].notices?.firstIndex(where: { $0.id == eventID && $0.parentTypedAt == nil })
        else { return false }
        var updated = missions
        updated[missionIndex].notices?[noticeIndex].parentTypedAt = timestamp
        return commit(updated)
    }

    /// Tells the Lead that started the task of `childAgentUUID` in
    /// `childWorkspaceID` that its launch `launchID` didn't start
    /// (`message`), once: the notice's id is the launch's. Nil when there
    /// is no such Mission, it holds the notice already, or the ledger isn't
    /// written (the next pass tries again).
    @discardableResult
    func noteDidNotStart(
        launchID: UUID, childWorkspaceID: String, childAgentUUID: String, message: String, at now: TimeInterval
    ) -> AcceptedEvent? {
        let id = launchID.uuidString
        guard ensureLoaded(),
              let index = missions.lastIndex(where: {
                  $0.childWorkspaceID == childWorkspaceID && $0.childAgentUUID == childAgentUUID
                      && $0.reportsToLead == true && $0.startedByParent == true
              }),
              missions[index].notices?.contains(where: { $0.id == id }) != true
        else { return nil }
        let notice = MissionEvent(
            id: id, missionID: missions[index].id, childWorkspaceID: childWorkspaceID, childAgentUUID: childAgentUUID,
            kind: .didNotStart, message: message, timestamp: now
        )
        var updated = missions
        updated[index].notices = (missions[index].notices ?? []) + [notice]
        return commit(updated) ? AcceptedEvent(mission: missions[index], event: notice) : nil
    }

    /// The oldest question this child asked that nobody answered yet, in an
    /// active Mission: the child waits for it. One the user put aside comes last.
    func waitingQuestion(childWorkspaceID: String, childAgentUUID: String) -> AcceptedEvent? {
        missions.lazy
            .filter { $0.childWorkspaceID == childWorkspaceID && $0.childAgentUUID == childAgentUUID }
            .compactMap { mission in mission.waitingQuestion.map { AcceptedEvent(mission: mission, event: $0) } }
            .min { $0.event.isAsked(before: $1.event) }
    }

    /// Whether this child ended its turn to wait for an answer. Not to a
    /// question the user put aside: what it says after is news again.
    func isAsking(childWorkspaceID: String, childAgentUUID: String) -> Bool {
        waitingQuestion(childWorkspaceID: childWorkspaceID, childAgentUUID: childAgentUUID).map { $0.event.dismissedAt == nil } ?? false
    }

    /// The instructions not typed nor given up yet, for the sweep that
    /// tells their senders (`NiruxShellView.sweepWaitingInstructions`).
    func untypedInstructions() -> [AcceptedEvent] {
        guard ensureLoaded() else { return [] }
        return missions.flatMap { mission in
            mission.events.filter(\.isUntypedInstruction).map { AcceptedEvent(mission: mission, event: $0) }
        }
    }

    /// Records the conversation an instruction is for (`MissionEvent.childSessionID`),
    /// unless one is already.
    @discardableResult
    func noteConversation(_ sessionID: String, ofInstruction eventID: String) -> Bool {
        guard ensureLoaded(),
              let missionIndex = missions.firstIndex(where: { $0.events.contains { $0.id == eventID } }),
              let eventIndex = missions[missionIndex].events.firstIndex(where: { $0.id == eventID && $0.kind == .instruction }),
              missions[missionIndex].events[eventIndex].childSessionID == nil
        else { return false }
        var updated = missions
        updated[missionIndex].events[eventIndex].childSessionID = sessionID
        return commit(updated)
    }

    /// Marks the instructions whose sender heard they still wait, and those
    /// Nirux gave up. False when the ledger isn't written.
    func noteInstructions(heldNotice: Set<String>, expired: Set<String>, at now: TimeInterval) -> Bool {
        guard ensureLoaded() else { return false }
        var updated = missions
        for missionIndex in updated.indices {
            for eventIndex in updated[missionIndex].events.indices where updated[missionIndex].events[eventIndex].kind == .instruction {
                let id = updated[missionIndex].events[eventIndex].id
                if heldNotice.contains(id) { updated[missionIndex].events[eventIndex].heldNoticeAt = now }
                if expired.contains(id) { updated[missionIndex].events[eventIndex].expiredAt = now }
            }
        }
        return commit(updated)
    }

    /// Whether a Mission holds the event `eventID`.
    func holds(_ eventID: String) -> Bool {
        missions.contains { $0.events.contains { $0.id == eventID } }
    }

    /// Its sender takes back the instruction `eventID`. False when it is
    /// typed or over already, or the ledger isn't written: nothing changed.
    func withdrawInstruction(_ eventID: String, at now: TimeInterval) -> Bool {
        guard ensureLoaded(),
              let missionIndex = missions.firstIndex(where: { $0.events.contains { $0.id == eventID } }),
              let eventIndex = missions[missionIndex].events.firstIndex(where: { $0.id == eventID && $0.isUntypedInstruction })
        else { return false }
        var updated = missions
        updated[missionIndex].events[eventIndex].expiredAt = now
        updated[missionIndex].events[eventIndex].withdrawn = true
        return commit(updated)
    }

    @discardableResult
    func markDelivered(
        eventID: String, at timestamp: TimeInterval = Date().timeIntervalSince1970
    ) -> Bool {
        for missionIndex in missions.indices {
            guard let eventIndex = missions[missionIndex].events.firstIndex(where: { $0.id == eventID }),
                  missions[missionIndex].events[eventIndex].deliveredAt == nil
            else { continue }
            var updated = missions
            updated[missionIndex].events[eventIndex].deliveredAt = timestamp
            return commit(updated)
        }
        return false
    }

    private static func isIdentifier(_ value: String) -> Bool {
        UUID(uuidString: value) != nil
    }

    private func commit(_ updated: [Mission]) -> Bool {
        guard ledgerState == .available else { return false }
        guard persistsToDisk else {
            missions = updated
            return true
        }
        do {
            let data = try JSONEncoder().encode(updated)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
            missions = updated
            return true
        } catch {
            NSLog("[MissionStore] Failed to save missions: %@", error.localizedDescription)
            return false
        }
    }
}
