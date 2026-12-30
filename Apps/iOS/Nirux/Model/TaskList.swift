import Foundation
import NiruxCore
import Observation

/// A pairing's sessions and the journals read incrementally for them.
@MainActor @Observable
final class TaskList {
    private(set) var tasks: [NiruxCloud.TaskSummary] = []
    private var profiles: [NiruxCloud.AgentPresence] = []
    var cards: [NiruxCloud.AgentPresence] {
        guard !visits.isEmpty else { return profiles }
        return profiles.filter { card in
            !card.isLead || !visits.values.contains { $0.scope.access.identity == card.id && $0.scope.space == card.space.id }
        }
    }
    @ObservationIgnored private var leadExpiry: Task<Void, Never>?
    private(set) var visits: [String: LeadVisit] = [:] {
        didSet { if visits.isEmpty { leadExpiry?.cancel() } }
    }
    private var identities: [String: String] = [:]
    private var unpaired = false
    private var hidden: [String: PhonePairings.HiddenReply]
    private let saveHidden: ([String: PhonePairings.HiddenReply]) -> Bool
    private(set) var incomplete = false
    private(set) var silence: NiruxCloudClient.PhoneListing.Silence?
    /// The threads of the agents whose Mac isn't heard.
    private var awayTasks: Set<String> = []
    /// Nil until the server has said it.
    var serverVersion: Int?
    var serverTakesImages: Bool { serverVersion.map { $0 >= NiruxCloud.Picture.firstProtocol } ?? true }
    private(set) var isTakingPhoto = false
    private(set) var digests: [String: NiruxCloud.Digest] = [:]
    /// Nil until the first load ends.
    private(set) var failure: String?
    /// The number of the last load that read the task list, or failed to:
    /// 0 before the first.
    private(set) var landed = 0
    /// The number of the last load that read the task list.
    private(set) var listed = 0
    /// When a load last read the task list.
    var readAt: Date?
    var loaded: Bool { landed > 0 }
    /// Waits answered from here, until the agent closes them.
    private var sent: Set<Asked> = []

    private struct Answering: Hashable {
        let id: Asked
        let visit: UUID?
    }
    private var answering: Set<Answering> = []
    /// Why a wait's answer didn't go, until it goes.
    private var refusals: [Asked: String] = [:]
    /// A question can temporarily replace the free draft in the composer.
    private var messageAttempts: [String: (command: NiruxCloud.Command, key: UUID)] = [:]
    private var sendingMessages: Set<String> = []
    private(set) var permissionConflicts: [PermissionConflict] = []

    func acknowledge(_ conflict: PermissionConflict) {
        permissionConflicts.removeAll { $0.id == conflict.id }
    }

    /// The space picked: nil for all of them.
    var space: String? {
        get { notes.value.space }
        set { notes.value.space = newValue }
    }

    let notes = LocalNotes()
    var starts = SessionStarts()
    /// The last Stop asked from here, by task.
    var stops: [String: AgentStop] = [:]
    /// The last one asked from here, by task.
    var moves: [String: SessionMove] = [:]
    var outcomes: [UUID: StopOutcome] = [:]
    @ObservationIgnored var outcomeStays = Duration.seconds(6)
    @ObservationIgnored var deliveringStops: Set<UUID> = []
    @ObservationIgnored var stopPause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var sendingDirect: [String: Task<Void, Never>] = [:]
    var localFailures: [UUID: String] = [:]
    @ObservationIgnored var screenReader: Task<Void, Never>?
    var screenGrant: LiveScreenGrant? {
        didSet { if oldValue?.channel != screenGrant?.channel { screenReader?.cancel() } }
    }
    let link: PhoneLink
    var screenFeed: ScreenFeed?
    private let checkOwner: @MainActor (String) async -> OwnerCheck
    private let gone: (String?) -> Void
    private(set) var journals: [String: [NiruxCloud.Entry]] = [:]
    /// Tasks whose journal the last load couldn't read: their waits may be old.
    private(set) var unread: Set<String> = []
    /// The loads started, the newest one's number: an older one ending later is dropped.
    private(set) var loads = 0

    init(
        link: PhoneLink, checkOwner: @escaping @MainActor (String) async -> OwnerCheck = OwnerCheck.run,
        hidden: [String: PhonePairings.HiddenReply] = [:],
        saveHidden: @escaping ([String: PhonePairings.HiddenReply]) -> Bool = { _ in true },
        gone: @escaping (String?) -> Void
    ) {
        self.hidden = hidden
        self.saveHidden = saveHidden
        self.checkOwner = checkOwner
        self.link = link
        self.gone = gone
    }

    deinit { leadExpiry?.cancel() }

    /// The tasks' spaces, in the sidebar's order.
    var spaces: [NiruxCloud.Space] {
        Dictionary((tasks.compactMap(\.space) + cards.map(\.space)).map { ($0.id, $0) }) { _, last in last }.values
            .sorted { ($0.order, $0.name, $0.id) < ($1.order, $1.name, $1.id) }
    }

    /// The space shown: the one picked while it still has tasks.
    var shownSpace: NiruxCloud.Space? {
        guard let space else { return nil }
        return spaces.first { $0.id == space }
    }

    @ObservationIgnored private var lastThreads: [String: SessionRoute] = [:]
    /// What each thread last wrote to, for the way back to its space.
    @ObservationIgnored private var inputs: [String: ThreadState.Input] = [:]

    func remember(_ input: ThreadState.Input?, in id: String) { inputs[id] = input }

    /// The way back aims where the thread was left, unless that question closed with nothing left to send.
    private func returning(to route: SessionRoute) -> SessionRoute {
        guard case .reply(let wait) = inputs[route.id] else { return route.aiming(at: nil) }
        let asked = digests[route.id]?.question
        let open = asked?.id == wait.id && asked?.opened == wait.opened
        return route.aiming(at: open || notes.value.draftReplies(route.id).contains(wait.id) ? wait : nil)
    }

    func shortcuts(in space: String, here: String? = nil) -> [NiruxCloud.TaskSummary] {
        guard loaded, listed == landed, !incomplete, notes.activation != nil else { return [] }
        let candidates = tasks.filter {
            $0.space?.id == space && $0.role == nil && !$0.requiresLeadAccess &&
                $0.owner == $0.wanted && !unread.contains($0.id) && Self.status($0) != .stopped
        }
        let saved = lastThreads[space]
        func rank(_ task: NiruxCloud.TaskSummary) -> Int {
            if task.id == here { return 0 }
            if task.id == saved?.id { return 1 }
            if notes.value.hasDraft(task.id) { return 2 }
            return 3 + activity(task).priority
        }
        return Array(candidates.sorted { rank($0) < rank($1) }.prefix(2))
    }

    func didOpen(_ route: SessionRoute) {
        if let source = space(of: route)?.id { lastThreads[source] = nil }
    }

    /// Only a space switch leaves a thread to return to. Back leaves the list.
    func switchSpace(to target: String?, leaving route: SessionRoute?) -> SessionRoute? {
        guard notes.activation != nil, !unpaired else { return nil }
        space = target
        guard loaded, listed == landed, !incomplete else { return nil }
        if let route, let source = restorableSpace(route) {
            lastThreads[source] = source == target ? nil : route
        }
        guard let target, let saved = lastThreads.removeValue(forKey: target),
              restorableSpace(saved) == target else { return nil }
        return returning(to: saved)
    }

    /// Opens a shortcut over `path`, on the thread already there unless its visit has ended.
    func openShortcut(_ route: SessionRoute, over path: [SessionRoute]) -> [SessionRoute] {
        guard let target = restorableSpace(route), shortcuts(in: target, here: path.last?.id).contains(where: { $0.id == route.id }) else { return path }
        if let left = path.last, let source = restorableSpace(left), source != target { lastThreads[source] = left }
        guard let previous = path.firstIndex(where: { $0.id == route.id && $0.cardSpace == nil }) else { return path + [route] }
        return path[..<previous] + [path[previous].visit == route.visit ? path[previous] : route]
    }

    enum Filter: Hashable { case all, followed, needsYou, drafts }

    func toggleFollow(_ task: NiruxCloud.TaskSummary) {
        let position = unread.contains(task.id) ? nil : journals[task.id].map { $0.last?.seq ?? 0 }
        notes.value.toggle(task.id, through: position)
    }

    func hasNews(_ task: NiruxCloud.TaskSummary) -> Bool {
        notes.value.hasNews(task.id, in: journal(of: task))
    }

    struct Home {
        let agents: [AgentRow]
        let groups: [Group]
        let history: [Group]
        var portraits: [AgentRow] = []
        var leftovers: [PhoneNotes.Leftover] = []
        var newsCount = 0
        var requestCount = 0
        var taskCount: Int { groups.reduce(0) { $0 + $1.tasks.count } }
        var historyCount: Int { history.reduce(0) { $0 + $1.tasks.count } }
        var count: Int { agents.count + taskCount + historyCount + leftovers.count }
        var isEmpty: Bool { agents.isEmpty && groups.isEmpty && history.isEmpty && leftovers.isEmpty }
        var ordered: [NiruxCloud.TaskSummary] { agents.compactMap(\.task) + groups.flatMap(\.tasks) }
    }

    struct Group: Identifiable {
        let space: NiruxCloud.Space?
        let tasks: [NiruxCloud.TaskSummary]
        var id: String? { space?.id }
    }

    /// A search reaches outside the selected space, and so does `everywhere`.
    func found(_ query: String, everywhere: Bool = false) -> [NiruxCloud.TaskSummary] {
        if query.contains(where: { !$0.isWhitespace }) { return tasks.filter { $0.matches(query) } }
        guard !everywhere, let shownSpace else { return tasks }
        return tasks.filter { $0.space?.id == shownSpace.id }
    }

    func foundCards(_ query: String, everywhere: Bool = false) -> [NiruxCloud.AgentPresence] {
        if query.contains(where: { !$0.isWhitespace }) { return cards.filter { $0.matches(query) } }
        guard !everywhere, let shownSpace else { return cards }
        return cards.filter { $0.space.id == shownSpace.id }
    }

    private func foundLeftovers(_ query: String, everywhere: Bool) -> [PhoneNotes.Leftover] {
        let leftovers = notes.value.leftovers
        if query.contains(where: { !$0.isWhitespace }) {
            let names = Dictionary(uniqueKeysWithValues: spaces.map { ($0.id, $0.name) })
            return leftovers.filter { leftover in
                let said = ["Lead", names[leftover.space] ?? "", leftover.text]
                return query.split(whereSeparator: \.isWhitespace).allSatisfy { word in said.contains { $0.localizedStandardContains(word) } }
            }
        }
        guard !everywhere, let shownSpace else { return leftovers }
        return leftovers.filter { $0.space == shownSpace.id }
    }

    /// A resume can still be queued while the listing says "stopped".
    private var pendingSends: Set<String> {
        var pending = Set(sendingDirect.keys).union(sendingMessages).union(messageAttempts.keys)
        pending.formUnion(answering.map(\.id.task))
        for letter in notes.value.letters where letter.message != nil {
            switch letter.phase {
            case .recorded(.cancelled), .recorded(.delivered), .recorded(.active): break
            default: pending.insert(letter.task)
            }
        }
        return pending
    }

    var draftCount: Int { drafts.reduce(notes.value.leftovers.count) { $0 + $1.tasks.count } }

    /// The sessions with something unsent, whatever the space on screen.
    var drafts: [Group] {
        let saved = Dictionary(grouping: tasks.filter { notes.value.hasDraft($0.id) }, by: { $0.space?.id })
        return (spaces.map(Optional.some) + [nil]).compactMap { space in
            saved[space?.id].map { Group(space: space, tasks: $0) }
        }
    }

    func draft(of id: String) -> (text: String, photos: Int) {
        let saved = notes.value
        let waits = [nil] + saved.draftReplies(id).map(Optional.some)
        let recovered = saved.recoveredDrafts.filter { $0.task == id }
        let texts = waits.map { saved.text(id, wait: $0) } + recovered.map(\.text)
        return (
            texts.map { ThreadQuote.removing(from: $0).trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? "",
            waits.reduce(0) { $0 + saved.pictures(id, wait: $1).count } + recovered.reduce(0) { $0 + $1.images.count }
        )
    }

    /// The sessions of each space outside its history, once the whole list is known.
    var sessionCounts: [String: Int] {
        guard loaded, listed == landed, !incomplete else { return [:] }
        return home(.all, matching: "", everywhere: true).groups.reduce(into: [:]) { counts, group in
            if let space = group.space?.id { counts[space] = group.tasks.count }
        }
    }

    func home(_ filter: Filter, matching query: String, everywhere: Bool = false) -> Home {
        let matches = found(query, everywhere: everywhere)
        let profiles = foundCards(query, everywhere: everywhere)
        let kept = matches.filter { task in
            switch filter {
            case .all: true
            case .followed: notes.value.follows(task.id)
            case .drafts: notes.value.hasDraft(task.id)
            case .needsYou: needsYou(task)
            }
        }
        let bySpace = Dictionary(grouping: kept, by: { $0.space?.id })
        let visible = profiles.filter { card in
            switch filter {
            case .all: true
            case .followed, .drafts: false
            case .needsYou: activity(.card(card)) == .asking
            }
        }
        let cardsBySpace = Dictionary(grouping: visible, by: { $0.space.id })
        let pending = pendingSends
        var agents: [AgentRow] = []
        var groups: [Group] = []
        var history: [Group] = []
        for space in spaces.map(Optional.some) + [nil] {
            let rows = bySpace[space?.id] ?? []
            agents += rows.filter { $0.role != nil }.map { .journal(identities[$0.id] ?? $0.id, $0) }
            if let space { agents += (cardsBySpace[space.id] ?? []).map(AgentRow.card) }
            var ordinary: [NiruxCloud.TaskSummary] = []
            var stopped: [NiruxCloud.TaskSummary] = []
            for task in rows where task.role == nil {
                if Self.status(task) == .stopped, task.owner == task.wanted, !pending.contains(task.id) {
                    stopped.append(task)
                } else {
                    ordinary.append(task)
                }
            }
            if !ordinary.isEmpty {
                groups.append(Group(space: space, tasks: ordinary.sorted { activity($0).priority < activity($1).priority }))
            }
            if !stopped.isEmpty { history.append(Group(space: space, tasks: stopped)) }
        }
        return Home(
            agents: agents.sorted { activity($0).priority < activity($1).priority }, groups: groups, history: history,
            portraits: agents.filter(\.isLead) + agents.filter { !$0.isLead },
            leftovers: filter == .drafts ? foundLeftovers(query, everywhere: everywhere) : [],
            newsCount: matches.count(where: hasNews),
            requestCount: matches.count(where: needsYou) + profiles.count { activity(.card($0)) == .asking }
        )
    }

    enum Activity {
        case asking, received, working, idle, stopped, away, unknown

        init(status: NiruxCloud.Status?) {
            self = switch status {
            case .working: .working
            case .idle: .idle
            case .stopped: .stopped
            case .needsYou, nil: .unknown
            }
        }

        var priority: Int {
            switch self {
            case .asking: 0
            case .received: 1
            case .working: 2
            case .idle, .stopped, .away, .unknown: 3
            }
        }
    }

    func activity(_ agent: AgentRow) -> Activity {
        switch agent {
        case .journal(_, let task): return activity(task)
        case .card(let card) where card.isAway && card.status != NiruxCloud.Status.stopped.rawValue: return .away
        case .card(let card):
            return switch card.status.flatMap(NiruxCloud.Status.init(rawValue:)) {
            case .working: .working
            case .idle: .idle
            case .needsYou: .asking
            case .stopped: .stopped
            case nil: .unknown
            }
        }
    }

    func activity(_ task: NiruxCloud.TaskSummary) -> Activity {
        if task.role == nil, Self.status(task) == .stopped { return .stopped }
        if needsYou(task) { return .asking }
        if waits(task).contains(where: { isAnswered($0, in: task) }) { return .received }
        if isAway(task) { return .away }
        if Self.status(task) == .needsYou, !unread.contains(task.id) { return .idle }
        return Activity(status: Self.status(task))
    }

    /// Whether `task` is on a Mac or a machine that isn't heard any more.
    func isAway(_ task: NiruxCloud.TaskSummary) -> Bool {
        guard Self.status(task) != .stopped else { return false }
        guard task.owner == .mac else { return task.machine?.active == false }
        if awayTasks.contains(task.id) { return true }
        // Why: without a profile to say it, a Mac renews this address every 30 seconds while its agent works, less often once it doesn't.
        guard identities[task.id] == nil, Self.status(task) == .working,
              let heard = task.directMessagesV1?.seenAt.flatMap(ISO8601Timestamp.date) else { return false }
        return (readAt ?? .now).timeIntervalSince(heard) > 120
    }

    func waits(_ task: NiruxCloud.TaskSummary) -> [NiruxCloud.Wait] { digests[task.id]?.current ?? [] }

    func journal(of task: NiruxCloud.TaskSummary) -> [NiruxCloud.Entry] { journals[task.id] ?? [] }

    func isAnswered(_ wait: NiruxCloud.Wait, in task: NiruxCloud.TaskSummary) -> Bool {
        wait.answered || sent.contains(Asked(task, wait))
    }

    func isAnswering(_ wait: NiruxCloud.Wait, in task: NiruxCloud.TaskSummary) -> Bool {
        answering.contains(Answering(id: Asked(task, wait), visit: visits[task.id]?.id))
    }

    func refusal(_ wait: NiruxCloud.Wait, in task: NiruxCloud.TaskSummary) -> String? { refusals[Asked(task, wait)] }

    /// Whether `wait` of `task` is one of `waits` that still asks.
    func asks(_ wait: NiruxCloud.Wait, in task: NiruxCloud.TaskSummary, among waits: [NiruxCloud.Wait]) -> Bool {
        if task.requiresLeadAccess, !currentLead(task) || destination(task.id) == nil { return false }
        if case .reply = wait.ask, unread.contains(task.id) { return false }
        return waits.contains(wait) && !isAnswered(wait, in: task)
    }

    static func status(_ task: NiruxCloud.TaskSummary) -> NiruxCloud.Status? { task.status.flatMap(NiruxCloud.Status.init(rawValue:)) }

    func isHidden(_ wait: NiruxCloud.Wait, in task: NiruxCloud.TaskSummary) -> Bool {
        guard let key = PhonePairings.HiddenReply(wait) else { return false }
        return hidden[task.id] == key
    }

    func setHidden(_ hide: Bool, for wait: NiruxCloud.Wait, in task: NiruxCloud.TaskSummary) {
        guard notes.activation != nil, let key = PhonePairings.HiddenReply(wait),
              digests[task.id]?.question == wait, !isAnswered(wait, in: task), !isAnswering(wait, in: task) else { return }
        var updated = hidden
        updated[task.id] = hide ? key : nil
        if saveHidden(updated) { hidden = updated }
    }

    func needsYou(_ task: NiruxCloud.TaskSummary) -> Bool {
        if waits(task).contains(where: { suggests($0, in: task) }) { return true }
        guard Self.status(task) == .needsYou, !unread.contains(task.id), let digest = digests[task.id] else { return false }
        // Older Macs can signal a local dialog without publishing a wait.
        return digest.mayHaveLocalDialog || digest.hasTerminalDialog(agent: task.agent, owner: task.owner, status: .needsYou)
    }

    func takeJournal(_ journal: [NiruxCloud.Entry], for id: String, visit: LeadVisit? = nil) {
        guard visits[id] == visit, notes.value.leadScopes?[id] == visits[id]?.scope,
              notes.activation != nil, !unpaired, (journal.last?.seq ?? 0) >= (journals[id]?.last?.seq ?? 0) else { return }
        journals[id] = journal
        digests[id] = NiruxCloud.Digest(journal)
        unread.remove(id)
        reconcileDirect(id, journal: journal)
        noteOutcome(in: journal, of: id)
    }

    func binding(for agentID: String) -> AgentBinding? {
        let matches = identities.filter { $0.value == agentID }
        guard matches.count == 1, let taskID = matches.first?.key else { return nil }
        return binding(of: taskID)
    }

    func binding(of taskID: String) -> AgentBinding? {
        guard let agentID = identities[taskID] else { return nil }
        return AgentBinding(
            server: link.phone.server, device: link.phone.device, agentID: agentID,
            space: visits[taskID]?.scope.space, taskID: taskID, visit: visits[taskID]?.id
        )
    }

    func task(for binding: AgentBinding) -> NiruxCloud.TaskSummary? {
        guard binding.server == link.phone.server, binding.device == link.phone.device,
              identities[binding.taskID] == binding.agentID, visits[binding.taskID]?.scope.space == binding.space,
              visits[binding.taskID]?.id == binding.visit else { return nil }
        return tasks.first { $0.id == binding.taskID }
    }

    func setSelected(_ selected: Bool) {
        let leaving = !selected && notes.activation != nil
        if leaving {
            screenReader?.cancel()
            for id in visits.keys { withdrawLead(id) }
        }
        notes.setActive(selected)
        guard leaving else { return }
        loads += 1
        landed = 0
        listed = 0
        profiles = []
        identities = [:]
        tasks = []
        journals = [:]
        digests = [:]
        stops = [:]
        moves = [:]
        outcomes = [:]
        notes.finishSaving()
    }

    func forget() {
        screenReader?.cancel()
        unpaired = true
        lastThreads = [:]
        loads += 1
        profiles = []
        identities = [:]
        visits = [:]
        tasks = []
        journals = [:]
        digests = [:]
        stops = [:]
        moves = [:]
        outcomes = [:]
        permissionConflicts = []
        messageAttempts = [:]
        sent = []
        refusals = [:]
        localFailures = [:]
        notes.erase()
    }

    /// Why: a photo being taken is kept nowhere yet, and what a load finds can close its thread.
    func setTakingPhoto(_ taking: Bool) {
        guard taking != isTakingPhoto else { return }
        isTakingPhoto = taking
        loads += 1
        if !taking { Task { await load() } }
    }

    func load() async {
        guard notes.activation != nil, !unpaired, !isTakingPhoto else { return }
        loads += 1
        let load = loads
        let taken = moves.filter { $0.value.stage == .taken }
        do {
            let listing: NiruxCloudClient.PhoneListing?
            var trouble: (any Error)?
            do {
                listing = try await link.call { try await $0.phoneListing() }
            } catch let failure as NiruxCloudClient.Failure where failure.saysThePhoneIsGone {
                throw failure
            } catch {
                trouble = error
                listing = nil
            }
            guard !Task.isCancelled, load == loads else { return }
            let leads = try await readLeads()
            if let trouble, leads == nil { throw trouble }
            guard !Task.isCancelled, load == loads, let activation = notes.activation else { return }
            let sessions = PhoneSessions(
                listing, leads: leads ?? [], device: link.phone.device,
                known: notes.value.leadScopes ?? [:], retired: notes.value.retiredLeads ?? []
            )
            for id in visits.keys where sessions.scopes[id] == nil { withdrawLead(id) }
            visits = sessions.scopes.mapValues { scope in
                if let existing = visits[scope.task], existing.scope == scope { return existing }
                return LeadVisit(scope: scope)
            }
            notes.value.rememberLeads(sessions.scopes, listed: leads.map { Set($0.map(\.id)) })
            for task in sessions.tasks where task.requiresLeadAccess {
                if destination(task.id) == nil || task.directMessagesV1 == nil {
                    notes.value.holdLeadDrafts(in: task.id)
                }
            }
            (tasks, profiles, identities) = (sessions.tasks, sessions.cards, sessions.identities)
            notes.readings.reconcile(tasks: tasks, identities: identities, leads: visits)
            refreshLeadOffers()
            incomplete = listing?.complete != true
            (silence, awayTasks) = (listing?.silence, sessions.away)
            lastThreads = lastThreads.filter { restorableSpace($0.value) == $0.key }
            if let listing, listing.complete {
                var ids = Set(listing.tasks.filter { !$0.requiresLeadAccess }.map(\.id)).union(visits.keys)
                if let known = notes.value.leadScopes { ids.formUnion(Set(known.keys).subtracting(notes.value.retiredLeads ?? [])) }
                notes.value.keep(ids)
                let kept = hidden.filter { ids.contains($0.key) }
                if kept != hidden, saveHidden(kept) { hidden = kept }
                messageAttempts = messageAttempts.filter { ids.contains($0.key) }
            }
            flushOutbox()
            followStops(activation)
            (landed, self.listed, readAt) = (load, load, .now)
            settleMoves(taken)
            let pending = pendingSends
            let followed = tasks.filter {
                $0.requiresLeadAccess || Self.status($0) != .stopped || notes.value.follows($0.id) || pending.contains($0.id)
            }.map { ($0.id, journals[$0.id] ?? []) }
            let kept = Set(followed.map(\.0))
            journals = journals.filter { kept.contains($0.key) }
            digests = digests.filter { kept.contains($0.key) }
            // Why: each journal shows as it comes; one that can't be read keeps what was known of it.
            await withTaskGroup(of: (id: String, journal: [NiruxCloud.Entry], error: (any Error)?).self) { group in
                for (id, known) in followed {
                    let visit = visits[id]
                    group.addTask {
                        do {
                            let after = known.last?.seq ?? 0
                            let page = try await self.readJournal(id, after: after, activation: activation, visit: visit)
                            return (id, known + page, nil)
                        } catch {
                            return (id, known, error)
                        }
                    }
                }
                for await read in group {
                    if let failure = read.error as? NiruxCloudClient.Failure, failure.saysThePhoneIsGone {
                        group.cancelAll()
                        self.failure = reading(failure)
                        return
                    }
                    guard !Task.isCancelled, load == loads else { continue }
                    if read.error == nil {
                        takeJournal(read.journal, for: read.id, visit: visits[read.id])
                        if visits[read.id] != nil { flushOutbox() }
                        notes.value.startIfNeeded(read.id, through: read.journal.last?.seq ?? 0)
                    } else {
                        if visits[read.id] != nil { withdrawLead(read.id) }
                        unread.insert(read.id)
                    }
                    trouble = trouble ?? read.error
                }
            }
            guard !Task.isCancelled, load == loads else { return }
            let open = Set(digests.flatMap { task, digest in
                digest.current.map { Asked(task: task, wait: $0.id, opened: $0.opened) }
            })
            sent.formIntersection(open)
            refusals = refusals.filter { open.contains($0.key) }
            unread.formIntersection(kept)
            failure = trouble.map(reading)
        } catch let failure as NiruxCloudClient.Failure where failure.saysThePhoneIsGone {
            _ = reading(failure)
        } catch {
            guard !Task.isCancelled, load == loads else { return }
            lastThreads = [:]
            unread = Set(tasks.map(\.id))
            profiles = []
            tasks.removeAll { identities[$0.id] != nil }
            for id in identities.keys {
                journals[id] = nil
                digests[id] = nil
            }
            identities = [:]
            for id in visits.keys { withdrawLead(id) }
            notes.readings.reconcile(tasks: tasks, identities: identities, leads: visits)
            failure = reading(error)
            landed = load
        }
    }

    /// Wake open composers even if the next foreground refresh is still in flight.
    private func refreshLeadOffers() {
        leadExpiry?.cancel()
        guard !visits.isEmpty else { return }
        var delay = TimeInterval.infinity
        for task in tasks where task.requiresLeadAccess {
            guard let offer = task.directMessagesV1 else { continue }
            let remaining = link.leadOfferTimeLeft(offer)
            if remaining > 0 { delay = min(delay, remaining) }
            else { pauseLeadDelivery(task.id) }
        }
        guard delay.isFinite else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(delay))
        leadExpiry = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            if !Task.isCancelled, self?.isTakingPhoto == false { self?.refreshLeadOffers() }
        }
    }

    func pauseLeadDelivery(_ id: String) {
        guard visits[id] != nil, let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[index].directMessagesV1 = nil
        notes.value.holdLeadDrafts(in: id)
    }

    func withdrawLead(_ id: String) {
        guard let visit = visits.removeValue(forKey: id) else { return }
        if lastThreads[visit.scope.space]?.binding?.visit == visit.id { lastThreads[visit.scope.space] = nil }
        notes.value.holdLeadDrafts(in: id)
        tasks.removeAll { $0.id == id }
        identities[id] = nil
        notes.readings.withdraw(id)
        journals[id] = nil
        digests[id] = nil
        permissionConflicts.removeAll { $0.id.task == id }
    }

    private func isCurrent(_ activation: UUID) -> Bool {
        !unpaired && !Task.isCancelled && notes.activation == activation
    }

    private func check(_ activation: UUID) throws {
        guard isCurrent(activation) else { throw CancellationError() }
    }

    private func write<Result: Sendable>(
        _ activation: UUID,
        _ operation: @Sendable (NiruxCloudClient) async throws -> Result
    ) async throws -> Result {
        try check(activation)
        let result = try await link.call(checking: { try await self.check(activation) }, operation)
        // A receipt still confirms the original command after a switch.
        guard !unpaired else { throw CancellationError() }
        try Task.checkCancellation()
        return result
    }

    func refresh(after activation: UUID) {
        Task {
            guard isCurrent(activation) else { return }
            await load()
        }
    }

    private static let interrupted = String(localized: "The session changed. Check the original task before trying again.")

    enum ReplyTarget: Sendable {
        case wait(NiruxCloud.Wait)
        case message

        var question: NiruxCloud.Wait? { if case .wait(let wait) = self { wait } else { nil } }
    }

    func reply(
        _ text: String, pictures: [NiruxCloud.Picture], to task: NiruxCloud.TaskSummary, target: ReplyTarget, waits: () -> [NiruxCloud.Wait]
    ) async -> String? {
        let images = pictures.map(\.id)
        notes.recordSend(of: text, images: images, in: task.id, to: target.question, failure: nil)
        let failure = await deliver(text, pictures: pictures, to: task, target: target, waits: waits)
        notes.recordSend(of: text, images: images, in: task.id, to: target.question, failure: failure)
        return failure
    }

    private func deliver(
        _ text: String, pictures: [NiruxCloud.Picture], to task: NiruxCloud.TaskSummary, target: ReplyTarget, waits: () -> [NiruxCloud.Wait]
    ) async -> String? {
        guard !unpaired else { return String(localized: "This iPhone is no longer paired.") }
        guard let activation = notes.activation, isCurrent(activation) else { return Self.interrupted }
        let visit = visits[task.id]
        let origin = notes.readings.visit(task.id)
        if task.requiresLeadAccess || notes.value.leadScopes?[task.id] != nil {
            guard case .wait(let wait) = target,
                  canAnswer(task, wait: wait, command: .message(text, answers: wait.id, images: pictures.map(\.id))) else {
                return String(localized: "Lead question unavailable.")
            }
        }
        if case .wait(let wait) = target, !asks(wait, in: task, among: waits()) || isAnswering(wait, in: task) {
            return String(localized: "Question answered or closed.")
        }
        if !pictures.isEmpty, !NiruxCloud.Picture.captionFits(text) {
            return String(localized: "Shorten the reply or remove images. Draft kept.")
        }
        if !pictures.isEmpty, !serverTakesImages { return String(localized: "Update Nirux Cloud on your server to attach images.") }
        if case .message = target, !sendingMessages.insert(task.id).inserted { return String(localized: "A message is already on its way.") }
        defer { if case .message = target { sendingMessages.remove(task.id) } }
        do {
            for picture in pictures {
                try await withJournal(task.id, activation: activation, visit: visit, checking: {
                    guard visit != nil, case .wait(let wait) = target else { return true }
                    return self.canAnswer(task, wait: wait, command: .message(text, answers: wait.id, images: pictures.map(\.id)))
                }) { try await $0.upload(picture, to: task.id) }
            }
        } catch {
            let why = reading(error)
            return isCurrent(activation) ? String(localized: "Photo upload failed. \(why)") : Self.interrupted
        }
        guard isCurrent(activation), visits[task.id] == visit else { return Self.interrupted }
        // Why: the photos can take long enough for the session to be stopped or asked back.
        let now = tasks.first { $0.id == task.id } ?? task
        if let closing = now.closing(digests[task.id], status: LiveTask.status(in: journal(of: now)) ?? Self.status(now)) { return closing.reason }
        let ids = pictures.map(\.id)
        switch target {
        case .message:
            let command = NiruxCloud.Command.message(text, answers: nil, images: ids)
            let prior = messageAttempts[task.id]
            let key = prior.flatMap { $0.command == command ? $0.key : nil } ?? UUID()
            messageAttempts[task.id] = (command, key)
            let failure = await send(command, to: task, key: key, activation: activation)
            if failure == nil, isCurrent(activation), messageAttempts[task.id]?.key == key { messageAttempts[task.id] = nil }
            return failure
        case .wait(let wait):
            let message = NiruxCloud.Command.message(text, answers: wait.id, images: ids)
            let request = TaskRequest(task: task, wait: wait, visit: origin)
            let accepted = await answer(request, message, among: waits(), activation: activation)
            if accepted { return nil }
            guard isCurrent(activation) else { return Self.interrupted }
            return refusal(wait, in: task) ?? String(localized: "An answer is already on its way.")
        }
    }

    func answer(_ request: TaskRequest, allow: Bool) async -> Bool {
        guard let activation = notes.activation, request.canDecide(in: self) else { return false }
        let command = NiruxCloud.Command.permission(wait: request.wait.id, allow: allow)
        return await answer(request, command, among: waits(request.task), activation: activation)
    }

    private func answer(
        _ request: TaskRequest, _ command: NiruxCloud.Command, among waits: [NiruxCloud.Wait], activation: UUID
    ) async -> Bool {
        let task = request.task
        let wait = request.wait
        let asked = request.id
        let visit = visits[task.id]
        let pending = Answering(id: asked, visit: visit?.id)
        guard isCurrent(activation), canAnswer(task, wait: wait, command: command), !answering.contains(pending) else { return false }
        // Why: a sheet holds the wait it opened with; one answered or closed since takes no answer the agent won't read.
        guard asks(wait, in: task, among: waits) else {
            refusals[asked] = String(localized: "Request answered or closed.")
            return false
        }
        answering.insert(pending)
        defer { answering.remove(pending) }
        if command.needsOwner(of: wait) {
            let decision = await checkOwner(String(localized: "Let the agent of “\(task.title)” on \(NiruxCloud.name(link.phone.server)) push or merge."))
            guard isCurrent(activation), request.permissionOpen(in: self) else { return false }
            switch decision {
            case .confirmed: break
            case .cancelled: return false
            case .failed(let why):
                refusals[asked] = why
                return false
            }
        }
        let unsettled = notes.value.sentReply(to: wait.id, in: task.id)
        if visit != nil, case .message(let text, _, _) = command,
           !notes.commit({ $0.setSentReply(text, to: wait.id, in: task.id); return true }) {
            refusals[asked] = String(localized: "Couldn’t save the message before sending.")
            return false
        }
        let written: NiruxCloud.EntryData
        do {
            written = try await withJournal(task.id, activation: activation, visit: visit, checking: {
                if case .permission = command, !request.permissionOpen(in: self) { return false }
                return self.canAnswer(task, wait: wait, command: command)
            }) {
                try await $0.send(command, to: task.id, key: NiruxCloud.answerKey(task: task.id, wait: wait.id))
            }.data
        } catch {
            let why = reading(error)
            // Why: a refusal says nothing of an earlier send whose receipt was lost.
            if !Self.deliveryUnconfirmed(error) { notes.value.setSentReply(unsettled, to: wait.id, in: task.id) }
            guard isCurrent(activation), visits[task.id] == visit else { return false }
            if case .permission(let id, _) = command, let decision = PermissionConflict.decision(in: error) {
                written = .permissionAnswered(wait: id, allow: decision)
            } else {
                refusals[asked] = visit != nil && Self.deliveryUnconfirmed(error)
                    ? String(localized: "Delivery unconfirmed. Check the original conversation before replying again.")
                    : String(localized: "Answer failed. \(why)")
                return false
            }
        }
        if let visit {
            guard visits[task.id] == visit else { return false }
            switch (command, written) {
            case (.message, .message(.user, _, wait.id?, _)), (.permission, .permissionAnswered(wait.id, _)): break
            default:
                refusals[asked] = String(localized: "The server didn’t confirm this answer.")
                return false
            }
        }
        let earlier = written.answer(otherThan: command)
        if case .message(_, let recorded, _, _) = written { notes.value.replyRecorded(recorded, to: wait.id, in: task.id) }
        guard isCurrent(activation) else { return earlier == nil }
        sent.insert(asked)
        if case .permission(let id, let chosen) = command,
           case .permissionAnswered(id, let recorded) = written, chosen != recorded,
           case .permission(let tool, let summary) = wait.ask {
            permissionConflicts.append(PermissionConflict(
                id: asked, title: task.title, tool: tool, summary: summary, chosen: chosen, recorded: recorded
            ))
        }
        refusals[asked] = earlier.map { String(localized: "Previous answer was \($0).") }
        refresh(after: activation)
        return refusals[asked] == nil
    }

    static func deliveryUnconfirmed(_ error: Error) -> Bool {
        switch error as? NiruxCloudClient.Failure {
        case .answered(let status, _): status == 408 || status >= 500
        case .signInAsked, .refused, .turnedDown, .keyTaken: false
        case .unreadable, .notHTTP, nil: true
        }
    }

    func send(_ command: NiruxCloud.Command, to task: NiruxCloud.TaskSummary, key: UUID) async -> String? {
        guard !task.requiresLeadAccess, notes.value.leadScopes?[task.id] == nil,
              let activation = notes.activation else { return Self.interrupted }
        return await send(command, to: task, key: key, activation: activation)
    }

    private func send(_ command: NiruxCloud.Command, to task: NiruxCloud.TaskSummary, key: UUID, activation: UUID) async -> String? {
        do {
            _ = try await write(activation) { try await $0.send(command, to: task.id, key: key) }
        } catch {
            let why = reading(error)
            guard isCurrent(activation) else { return unpaired ? why : Self.interrupted }
            if case .message(_, nil, _) = command, Self.deliveryUnconfirmed(error) { return String(localized: "Delivery unconfirmed. \(why)") }
            return String(localized: "It didn’t go. \(why)")
        }
        if isCurrent(activation) { refresh(after: activation) }
        return nil
    }

    /// What `error` means; one saying the Mac removed this iPhone unpairs it.
    func reading(_ error: Error) -> String {
        guard !unpaired else { return String(localized: "This iPhone is no longer paired.") }
        if let refusal = error as? NiruxCloudClient.Failure, refusal.saysThePhoneIsGone {
            forget()
            gone(String(localized: "Your Mac removed this iPhone. Pair it again from Settings › Nirux Cloud › Devices."))
            return String(localized: "Your Mac removed this iPhone.")
        }
        return NiruxCloud.phoneDiagnosis(of: error, server: link.phone.server)
    }
}

/// A wait of a task: a wait's id is unique only within its task.
struct Asked: Hashable {
    let task: String
    let wait: String
    let opened: Int

    init(task: String, wait: String, opened: Int) {
        self.opened = opened
        self.task = task
        self.wait = wait
    }

    init(_ task: NiruxCloud.TaskSummary, _ wait: NiruxCloud.Wait) { self.init(task: task.id, wait: wait.id, opened: wait.opened) }
}
