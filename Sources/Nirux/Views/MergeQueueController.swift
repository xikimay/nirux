import Foundation

/// A project's merge queue on one repository (docs/design/project-board.md,
/// section 3.6): one per project and GitHub repository, owned by the
/// shell, so closing the board doesn't stop it, and a queue never mixes
/// repositories. It
/// runs the queue through a `MergeQueueDriver`, holds the repository's
/// lock while a live queue runs, keeps App Nap from throttling its polls,
/// journals every step and saves the queue after each one. The board's
/// Start opens the confirmation sheet, which starts it.
@MainActor
final class MergeQueueController {
    enum StartRefusal: Error, Equatable {
        case alreadyRunning
        case nothingToQueue
        case invalidEntry(String)
        /// Settings `BoardConfig.problems` refuses: never made by `queueSettings`.
        case invalidSettings([String])
        /// Another project's queue in this Nirux works on the repository.
        case repositoryBusy
        /// Another Nirux runs a queue on the repository.
        case lockedElsewhere
        case noProjectFolder
        /// Settings for another repository than this queue's.
        case otherRepository

        var message: String {
            switch self {
            case .alreadyRunning: return "This space’s merge queue is already running."
            case .nothingToQueue: return "Add pull requests to the queue first."
            case .invalidEntry(let problem): return problem
            case .invalidSettings(let problems): return problems.joined(separator: "\n")
            case .repositoryBusy: return "Another space’s merge queue is running on this repository."
            case .lockedElsewhere:
                return "Another Nirux is running a merge queue on this repository (or its lock can’t be taken)."
            case .noProjectFolder: return "This space has no folder for its queue’s files."
            case .otherRepository: return "These settings are for another repository than this queue’s."
            }
        }
    }

    let projectID: String
    /// The repository every queue of this controller merges into.
    let queueRepository: GitHubRepository
    let client: any MergeQueueGitHub
    /// Nil for a project id that isn't a plain name.
    let files: MergeQueue.Files?
    private let lockFolder: URL
    private var lock: MergeQueueLock?
    private(set) var driver: MergeQueueDriver?
    /// The last queue as saved: this launch's, or one a quit interrupted.
    private(set) var saved: MergeQueue.SavedQueue?
    /// A queue saved as running whose repository another Nirux locks.
    private(set) var runsElsewhere = false
    private var activity: NSObjectProtocol?
    /// A call just sent, journaled after the notes of the step that sent it.
    private var sentLines: [MergeQueue.Journal.Line] = []
    /// The pull requests the next Start proposes, in order: those added
    /// with "Add to Queue", or left over from the last queue. In memory:
    /// a relaunch proposes the saved queue's, which says whose they are.
    /// Numbers of `queueRepository`'s pull requests.
    private(set) var nextList = MergeQueue.NextList()
    var selection: [Int] { nextList.numbers }
    /// The pull requests tasks asked to queue. Nil as `files`.
    let asks: FileBackedValue<[MergeQueue.TaskAsk]>?
    /// What became of one, for its agent.
    var onTaskOutcome: ((MergeQueue.TaskAsk, MergeQueue.TaskAsk.Outcome) -> Void)?
    /// When the saved queue was last read again for `runsElsewhere`.
    private var savedReadAt: TimeInterval?

    var local: MergeQueueLocalAccess
    var clock = MergeQueueClock()
    /// Whether another project's queue in this Nirux runs on a repository.
    var isRepositoryBusy: (GitHubRepository) -> Bool = { _ in false }
    /// While a queue runs, App Nap mustn't throttle its polls; idle sleep
    /// stays the keep-awake setting's business.
    var beginActivity: () -> NSObjectProtocol? = {
        ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "A merge queue is running")
    }
    var endActivity: (NSObjectProtocol) -> Void = { ProcessInfo.processInfo.endActivity($0) }
    /// After every step: the board draws the queue again.
    var onChange: (() -> Void)?
    /// A queue starts, takes or resumes these, before its first step.
    var onQueued: (([MergeVersion]) -> Void)?
    /// Just before GitHub is asked to merge these, all that one call merges:
    /// nil once it may be. Never in a dry run.
    private let gate: ([MergeQueue.MergePart]) -> MergeQueue.Withheld?
    /// GitHub refused to merge these.
    var onMergeRefused: (([MergeQueue.MergePart]) -> Void)?
    /// These merged as the queue had confirmed them. Never in a dry run.
    var onMerged: (([Int]) -> Void)?
    /// What allows each of the queue that runs, since it was queued or resumed.
    private var passes: [Int: MergePass] = [:]

    private(set) var hasJournalFile = false
    private var journalCheckedAt: TimeInterval?

    var isDryRun: Bool { client.isDryRun }
    /// Why this build's queue is a dry run ("not the notarized release
    /// (…)"), when its client says.
    var dryRunReason: String? { (client as? DryRunQueueClient)?.reason }
    var engine: MergeQueue.Engine? { driver?.engine }
    var isRunning: Bool { engine?.phase.isActive == true }
    var repository: GitHubRepository? { engine?.settings.gitHubRepository }

    init(
        projectID: String,
        repository: GitHubRepository,
        client: any MergeQueueGitHub,
        local: MergeQueueLocalAccess,
        stateDirectory: URL = Persistence.stateDirectory,
        lockFolder: URL = MergeQueueLock.defaultFolder,
        gate: @escaping ([MergeQueue.MergePart]) -> MergeQueue.Withheld?
    ) {
        self.gate = gate
        self.projectID = projectID
        queueRepository = repository
        self.client = client
        self.local = local
        self.lockFolder = lockFolder
        files = MergeQueue.Files(
            projectID: projectID, repository: repository, stateDirectory: stateDirectory, dryRun: client.isDryRun
        )
        asks = files.map { files in
            FileBackedValue(url: files.taskAsks, read: MergeQueue.TaskAsk.load, write: MergeQueue.TaskAsk.save)
        }
        restore()
        takeLeftOver(saved)
        // Just read: the first look again waits its interval.
        savedReadAt = clock.now()
    }

    /// A journal may outlive its saved state or appear while another Nirux runs.
    func refreshJournalAvailabilityIfStale() {
        guard engine == nil, saved == nil, let files else { return }
        let now = clock.now()
        if let journalCheckedAt, now - journalCheckedAt < 30 { return }
        journalCheckedAt = now
        Self.fileQueue.async { [weak self] in
            let exists = files.hasJournal
            Task { @MainActor [weak self] in
                guard let self, exists != hasJournalFile else { return }
                hasJournalFile = exists
                onChange?()
            }
        }
    }

    /// Reads the saved queue again, when none runs here: the board asks
    /// whether a queue another Nirux ran is still running.
    func reloadSaved() {
        guard !isRunning else { return }
        runsElsewhere = false
        saved = nil
        restore()
        if selection.isEmpty, !runsElsewhere { takeLeftOver(saved) }
    }

    func refreshSavedForLead() {
        guard !isRunning, !isDryRun else { return }
        Self.waitForFiles()
        guard let latest = loadSaved(), runsElsewhere || !latest.isSame(as: saved) else { return }
        reloadSaved()
    }

    /// While another Nirux runs the queue, the board asks now and then
    /// (`interval` seconds of `clock`) whether it ended.
    func reloadSavedIfStale(interval: TimeInterval = 30) {
        guard runsElsewhere else { return }
        let now = clock.now()
        if let savedReadAt, now - savedReadAt < interval { return }
        savedReadAt = now
        reloadSaved()
        if !runsElsewhere { onChange?() }
    }

    /// The pull requests a stopped queue didn't merge, in its order, for
    /// its repository.
    private func takeLeftOver(_ saved: MergeQueue.SavedQueue?) {
        guard let saved, !saved.isRunning, GitHubRepository(ownerAndName: saved.repository) == queueRepository else { return }
        nextList = MergeQueue.NextList(leftBy: saved)
    }

    // MARK: The next Start's list

    /// The list, if `repository` is this queue's: pull request numbers
    /// mean nothing in another repository.
    func selection(for repository: GitHubRepository?) -> [Int] {
        repository == queueRepository ? selection : []
    }

    /// "Add to Queue": by number, oldest first, until the user reorders.
    /// Another repository's pull request is refused.
    func addToSelection(_ number: Int, repository: GitHubRepository, by author: MergeQueue.NextList.Author = .user) {
        guard !isRunning || takesAdditions, !runsElsewhere, repository == queueRepository, !selection.contains(number),
              number != engine?.train?.number else { return }
        nextList.add(number, by: author)
        if author == .user { claimSelectionForUser() }
        onChange?()
    }

    /// A Lead's proposal (`queue_merge`): this list, in this order. The
    /// user's own, proposed as it is, stays theirs.
    @discardableResult
    func proposeSelection(_ numbers: [Int], repository: GitHubRepository) -> Bool {
        guard !isRunning, !runsElsewhere, repository == queueRepository, !numbers.isEmpty else { return false }
        if numbers != selection { nextList.set(numbers, by: .lead) }
        onChange?()
        return true
    }

    /// The user takes one out: what stays is theirs too.
    func removeFromSelection(_ number: Int) {
        removeSelected(byUser: true) { $0 == number }
    }

    /// The user's no to these at `heads`: out of the queue, running or left to resume, and of the list, but the user's own
    /// keeps what no yes nor queue had. The rest goes on, with what a task asked about since at another head. `agents` know
    /// of it already.
    func takeBack(_ numbers: Set<Int>, agreed: Set<Int>, at heads: Set<String>, heardBy agents: Set<String>) {
        let refused = Set(taskAsks(about: numbers, at: heads).map(\.number))
        let gone = numbers.filter { number in refused.contains(number) || !taskAsks.contains { $0.number == number } }
        dropTaskAsks { gone.contains($0.number) && agents.contains($0.agentUUID) }
        endTaskAsks(gone, .declined)
        let leaving = nextList.isLeads ? gone : gone.filter { agreed.contains($0) || canLeave($0) }
        nextList.remove(where: leaving.contains)
        isRunning ? driver?.send(.takeBack(numbers.filter(canLeave))) : takeBackLeft(numbers)
        onChange?()
    }

    /// In the file: a Resume, and the list after a relaunch, read it there.
    private func takeBackLeft(_ numbers: Set<Int>) {
        guard files != nil, !runsElsewhere, var left = saved, left.takeBack(numbers) else { return }
        Self.waitForFiles()
        let lock = MergeQueueLock.acquire(repository: queueRepository, folder: lockFolder)
        guard isDryRun || lock != nil else { return reloadSaved() }
        left = loadSaved() ?? left
        _ = left.takeBack(numbers)
        saved = left
        let names = MergeQueue.Engine.numbers(numbers.sorted())
        let note = MergeQueue.Note(number: nil, step: "queue", message: "The user said no to \(names)")
        write(lines: [MergeQueue.Journal.line(note, at: clock.date())], saved: left)
        Self.writeOffMain { lock?.release() }
    }

    /// Why the queue here stopped, as its file says it since.
    var stopReason: MergeQueue.StopReason? {
        guard case .stopped(let reason)? = engine?.phase else { return nil }
        return saved?.stopReason ?? reason
    }

    /// The queue has it, running here or left to resume, and no merge that would land it was asked for.
    func canLeave(_ number: Int) -> Bool {
        isRunning ? engine?.canLeave(number) == true : !runsElsewhere && saved?.resumes(number) == true
    }

    /// Another Nirux runs it, and may still merge it.
    func mergesElsewhere(_ number: Int) -> Bool {
        runsElsewhere && saved?.entries.contains { $0.number == number && $0.step != .done && !$0.isTakenBack } == true
    }

    /// It rides the queue that runs here, or landed with it.
    func holds(_ number: Int) -> Bool { isRunning && engine?.holds(number) == true }

    func clearSelection() {
        removeSelected(byUser: true) { _ in true }
    }

    /// The user changed the list, opened the confirmation sheet on it or
    /// stopped its queue: it is theirs, whoever made it, after a relaunch too.
    func claimSelectionForUser() {
        nextList.claimForUser()
        guard let files, saved?.leads != nil else { return }
        saved?.leads = nil
        Self.writeOffMain {
            guard var latest = MergeQueue.SavedQueue.load(from: files.state) else { return }
            latest.leads = nil
            latest.save(to: files.state)
        }
    }

    /// Merged or closed on GitHub: whose the rest is doesn't change.
    func pruneSelection(keepingOpen openNumbers: Set<Int>) {
        removeSelected(byUser: false) { !openNumbers.contains($0) }
    }

    func pruneSelection(closed: Set<Int>) {
        removeSelected(byUser: false, where: closed.contains)
    }

    /// A running queue's own pull requests stay: only what waits to be added leaves the list.
    var removable: [Int] {
        guard !isRunning || takesAdditions, !runsElsewhere else { return [] }
        return selection.filter { !isRunning || !hasEntry($0) }
    }

    private func removeSelected(byUser: Bool, where shouldRemove: (Int) -> Bool) {
        let taken = Set(removable.filter(shouldRemove))
        guard !taken.isEmpty else { return }
        nextList.remove(where: taken.contains)
        if byUser { claimSelectionForUser() }
        endTaskAsks(taken, byUser ? .removed : .closed)
        onChange?()
    }

    // MARK: Pull requests for the train after the one running

    /// A train running here takes pull requests for the train after it.
    var takesAdditions: Bool {
        guard let engine, engine.cadence == .train else { return false }
        return engine.phase == .running || engine.phase.isPaused
    }

    /// The list's pull requests the running train's queue doesn't hold yet.
    var additions: [Int] {
        takesAdditions ? selection.filter { !hasEntry($0) } : []
    }

    /// One the user took back is the queue's no more.
    private func hasEntry(_ number: Int) -> Bool {
        engine?.entries.contains { $0.number == number && !$0.isTakenBack } == true
    }

    /// Adds a confirmed list to the running train's queue, which rides
    /// them in the train after it. Returns why not, if it can't.
    @discardableResult
    func add(_ confirmation: MergeQueue.Confirmation, askedBy asker: MergeQueue.NextList.Author = .user, pass: MergePass) -> StartRefusal? {
        guard confirmation.canStart else { return .invalidSettings(confirmation.refusals) }
        if let reason = confirmation.refusal(for: .train) { return .invalidSettings([reason]) }
        return add(settings: confirmation.settings, entries: confirmation.entries, askedBy: asker, pass: pass)
    }

    /// As `startUnattended`, for a train that runs: the same checks.
    func addUnattended(
        _ reading: MergeQueue.ConfirmationReading, numbers: [Int], by author: MergeQueue.NextList.Author = .lead,
        allowWithoutLocalReview: Bool = false, pass: MergePass
    ) -> StartRefusal? {
        guard client.allowsLeadStart else { return .invalidSettings(["This build requires manual confirmation."]) }
        let confirmation = MergeQueue.confirmation(reading)
        if let reason = reading.leadStartRefusal(
            confirmation: confirmation, numbers: numbers, cadence: .train, allowWithoutLocalReview: allowWithoutLocalReview
        ) {
            return .invalidSettings([reason])
        }
        return add(settings: confirmation.settings, entries: confirmation.entries, askedBy: author, confirmedBy: author, pass: pass)
    }

    /// Why the running train's queue wouldn't take these.
    func refusal(adding entries: [MergeQueue.ConfirmedEntry], settings: BoardConfig.QueueSettings) -> StartRefusal? {
        guard let driver, isRunning else {
            return .invalidEntry("The train ended before these were added: Cancel, then start a queue with them.")
        }
        guard settings == driver.engine.settings else {
            return .invalidSettings(["Board Settings changed since this queue started: add these once it ends."])
        }
        return driver.engine.problem(adding: entries).map { .invalidEntry($0) }
    }

    /// The user may have confirmed what the Lead asked for in its sheet.
    func add(
        settings: BoardConfig.QueueSettings, entries: [MergeQueue.ConfirmedEntry], askedBy asker: MergeQueue.NextList.Author = .user,
        confirmedBy author: MergeQueue.NextList.Author = .user, pass: MergePass
    ) -> StartRefusal? {
        if let refusal = refusal(adding: entries, settings: settings) { return refusal }
        guard let driver else { return nil }
        // New ones go after the queue's own, in the order confirmed; one confirmed again keeps its place.
        let fresh = entries.map(\.number).filter { !hasEntry($0) }
        nextList.append(fresh, by: author)
        queueTaskAsks(entries.map(\.number), by: author)
        entries.forEach { passes[$0.number] = pass }
        onQueued?(entries.map(MergeVersion.init))
        driver.send(.add(entries, by: asker))
        return nil
    }

    /// git's trial of the added batch on the commit of the train that runs:
    /// on this Mac, nothing pushed, noted in the journal. `completion` gets
    /// it when a pull request doesn't merge there. A trial that ends once
    /// its batch or the running train is another says nothing.
    func forecast(then completion: @escaping @MainActor @Sendable (MergeQueue.Forecast?) -> Void) {
        guard let driver, let request = driver.engine.forecastRequest else { return completion(nil) }
        let client = self.client
        let folders = local.folders()
        let settings = driver.engine.settings
        MergeQueueDriver.runOffMain({ client.compose(request, folders: folders, settings: settings) }, then: { [weak self] answer in
            guard let self, self.driver === driver, self.isRunning, driver.engine.forecastRequest == request else {
                return completion(nil)
            }
            let forecast = MergeQueue.Forecast(answer)
            let note = MergeQueue.Note(number: nil, step: "forecast", message: forecast.text)
            self.write(lines: [MergeQueue.Journal.line(note, at: self.clock.date())], saved: nil)
            completion(forecast.left.isEmpty ? nil : forecast)
        })
    }

    /// The saved queue: this repository's file, or the space's older one if
    /// it is about this repository and newer (an older Nirux still writes it).
    private func loadSaved() -> MergeQueue.SavedQueue? {
        guard let files else { return nil }
        let own = MergeQueue.SavedQueue.load(from: files.state)
        guard let legacy = MergeQueue.SavedQueue.load(from: files.legacyState),
              GitHubRepository(ownerAndName: legacy.repository) == queueRepository,
              legacy.savedAt > own?.savedAt ?? .distantPast
        else { return own }
        return legacy
    }

    /// A queue saved as running when Nirux quit never resumes: it reads as
    /// interrupted, unless another Nirux still runs it.
    private func restore() {
        guard files != nil, let saved = loadSaved() else { return }
        guard saved.isRunning, !saved.dryRun, let repository = GitHubRepository(ownerAndName: saved.repository) else {
            return settle(saved)
        }
        // A queue of this Nirux holds the repository: the saved one runs nowhere.
        if isRepositoryBusy(repository) { return settle(saved) }
        // Held while the file is read again and rewritten: a Nirux that
        // ended that queue meanwhile wrote its last state before letting go.
        guard let lock = MergeQueueLock.acquire(repository: repository, folder: lockFolder) else {
            runsElsewhere = true
            self.saved = saved
            return
        }
        settle(loadSaved() ?? saved)
        Self.waitForFiles()
        lock.release()
    }

    /// A saved queue as the board shows it: one saved as running reads,
    /// and is saved, as interrupted.
    private func settle(_ saved: MergeQueue.SavedQueue) {
        guard saved.isRunning else {
            self.saved = saved
            return
        }
        let interrupted = saved.interrupted()
        self.saved = interrupted
        let note = MergeQueue.Note(number: nil, step: "queue", message: interrupted.stopReason?.message ?? "Interrupted")
        write(lines: [MergeQueue.Journal.line(note, at: clock.date())], saved: interrupted)
    }

    // MARK: Start and Stop

    /// Starts the confirmed list with the settings the confirmation showed.
    /// Returns why not, if it can't. `others`: what tasks proposed and it
    /// leaves waiting.
    @discardableResult
    func start(_ confirmation: MergeQueue.Confirmation, leaving others: Set<Int> = [], pass: MergePass) -> StartRefusal? {
        guard confirmation.canStart else { return .invalidSettings(confirmation.refusals) }
        return start(settings: confirmation.settings, entries: confirmation.entries, cadence: confirmation.cadence, leaving: others, pass: pass)
    }

    /// Without a sheet: only what one would show no warning of.
    func startUnattended(
        _ reading: MergeQueue.ConfirmationReading, numbers: [Int], cadence: MergeQueue.Cadence,
        by author: MergeQueue.NextList.Author = .lead, allowWithoutLocalReview: Bool = false, pass: MergePass
    ) -> StartRefusal? {
        guard client.allowsLeadStart else { return .invalidSettings(["This build requires manual confirmation."]) }
        let confirmation = MergeQueue.confirmation(reading)
        if let reason = reading.leadStartRefusal(
            confirmation: confirmation, numbers: numbers, cadence: cadence, allowWithoutLocalReview: allowWithoutLocalReview
        ) {
            return .invalidSettings([reason])
        }
        return start(settings: confirmation.settings, entries: confirmation.entries, cadence: cadence, by: author, pass: pass)
    }

    func start(settings: BoardConfig.QueueSettings, entries: [MergeQueue.ConfirmedEntry], pass: MergePass) -> StartRefusal? {
        start(settings: settings, entries: entries, cadence: .standard, pass: pass)
    }

    func start(settings: BoardConfig.QueueSettings, entries: [MergeQueue.ConfirmedEntry],
               cadence: MergeQueue.Cadence, by author: MergeQueue.NextList.Author = .user, leaving others: Set<Int> = [],
               pass: MergePass) -> StartRefusal? {
        guard !isRunning else { return .alreadyRunning }
        guard settings.gitHubRepository == queueRepository else { return .otherRepository }
        guard files != nil else { return .noProjectFolder }
        guard !entries.isEmpty else { return .nothingToQueue }
        if let problem = MergeQueue.ConfirmedEntry.problem(in: entries) { return .invalidEntry(problem) }
        let settingsProblems = Self.problems(with: settings)
        guard settingsProblems.isEmpty else { return .invalidSettings(settingsProblems) }
        guard !isRepositoryBusy(settings.gitHubRepository) else { return .repositoryBusy }
        // A train left to resume, which this Start takes the place of: nothing closes it.
        let replaced = isDryRun ? nil : (loadSaved() ?? saved)?.resumableTrain
        let launched = launch {
            .success(MergeQueue.Engine(settings: settings, entries: entries, cadence: cadence, startedBy: author,
                                       trainBranch: MergeQueue.trainBranch(at: clock.date()), triagesFlakes: local.isTriageOn(),
                                       waited: (loadSaved() ?? saved)?.waited ?? []))
        }
        guard case .success(let driver) = launched else { return launched.refusal }
        let numbers = entries.map(\.number)
        let leftOut = Set(selection).subtracting(numbers)
        queueTaskAsks(numbers, by: author)
        switch author {
        case .user:
            // The list its sheet confirmed, in its order: what it left out leaves it.
            nextList.set(numbers, by: .user)
            endTaskAsks(leftOut.subtracting(others), .refused(nil))
        case .lead:
            nextList.set(numbers, by: .lead)
            journal("Started by Lead")
        case .task:
            nextList.append(numbers, by: .task)
            journal("Started for the tasks that asked")
        }
        passes = numbers.reduce(into: [:]) { $0[$1] = pass }
        if let left = replaced?.leftBehind { journal("Started in place of \(replaced?.name ?? "a train") left to resume." + left) }
        onQueued?(entries.map(MergeVersion.init))
        driver.start()
        return nil
    }

    /// Takes up the saved train where a stop left it (`SavedQueue.resumableTrain`):
    /// the same pull request, branch and batch, each read again before
    /// anything else. Returns why not, if it can't. Other settings, or a
    /// list its pull requests left, go through a Start again.
    @discardableResult
    func resume(settings: BoardConfig.QueueSettings, pass: MergePass) -> StartRefusal? {
        let byLead = pass != .yes
        guard !isRunning else { return .alreadyRunning }
        guard settings.gitHubRepository == queueRepository else { return .otherRepository }
        guard files != nil else { return .noProjectFolder }
        let none = StartRefusal.invalidEntry("No train waits to be resumed.")
        guard !isDryRun, !runsElsewhere else { return none }
        guard !isRepositoryBusy(settings.gitHubRepository) else { return .repositoryBusy }
        // Read with the lock held: what another Nirux did of this train is written by then.
        let launched = launch {
            guard let saved = loadSaved() ?? saved, let train = saved.resumableTrain else { return .failure(none) }
            guard saved.ran(with: settings) else {
                return .failure(.invalidSettings(["Board Settings changed since \(train.name) was confirmed: start a queue again."]))
            }
            guard Set(saved.riding).isSubset(of: selection) else {
                return .failure(.invalidEntry("The list no longer holds every pull request of \(train.name): start a queue with "
                        + "the list as it is."))
            }
            return MergeQueue.Engine(resuming: saved, settings: settings, selection: selection, byLead: byLead,
                                     triagesFlakes: local.isTriageOn()).map { .success($0) } ?? .failure(none)
        }
        guard case .success(let driver) = launched else { return launched.refusal }
        if byLead { journal("Resumed by Lead") }
        let resumed = driver.engine.entries.filter { !$0.step.isOver }
        queueTaskAsks(resumed.map(\.number), by: nil)
        passes = driver.engine.toMerge.reduce(into: [:]) { $0[$1.number] = pass }
        onQueued?(resumed.map { MergeVersion(number: $0.number, head: $0.confirmedHead) })
        driver.send(.resume)
        return nil
    }

    /// `resumableTrain`, when its queue ran with these settings: a Resume goes on without a confirmation only then.
    func resumableTrain(with settings: BoardConfig.QueueSettings) -> MergeQueue.Train? {
        saved?.ran(with: settings) == true ? resumableTrain : nil
    }

    /// The driver of the engine `make` builds once the repository's lock is
    /// held, ready to be sent its first event; `make`'s refusal lets go of it.
    private func launch(_ make: () -> Result<MergeQueue.Engine, StartRefusal>) -> Result<MergeQueueDriver, StartRefusal> {
        // The project's folders at Start stay checked: a workspace closed or
        // moved away mid-queue must not turn the local checks off.
        var local = self.local
        let startFolders = local.folders()
        let liveFolders = local.folders
        local.folders = { startFolders + liveFolders().filter { !startFolders.contains($0) } }
        if !isDryRun {
            // A queue that just ended here lets go of its lock after its
            // last write.
            Self.waitForFiles()
            guard let lock = MergeQueueLock.acquire(repository: queueRepository, folder: lockFolder) else {
                return .failure(.lockedElsewhere)
            }
            self.lock = lock
        }
        let engine: MergeQueue.Engine
        switch make() {
        case .success(let made): engine = made
        case .failure(let refusal):
            lock?.release()
            lock = nil
            return .failure(refusal)
        }
        runsElsewhere = false
        let driver = MergeQueueDriver(engine: engine, client: client, local: local, clock: clock) { [weak self] in self?.keepBack($0) }
        driver.onUpdate = { [weak self] engine, notes in self?.update(engine, notes: notes) }
        driver.onMutation = { [weak self] mutation, command, result in
            self?.journal(mutation, command: command, result: result)
        }
        self.driver = driver
        activity = beginActivity()
        return .success(driver)
    }

    private func journal(_ message: String) {
        let note = MergeQueue.Note(number: nil, step: "queue", message: message)
        write(lines: [MergeQueue.Journal.line(note, at: clock.date())], saved: nil)
    }

    /// The saved queue's train a Resume would take up, when this queue's list still holds its pull requests.
    var resumableTrain: MergeQueue.Train? {
        guard !isRunning, !isDryRun, !runsElsewhere, let saved, let train = saved.resumableTrain,
              Set(saved.riding).isSubset(of: selection) else { return nil }
        return train
    }

    /// Keep a live Start in another Nirux out until the draft reaches its agent.
    func lockForResolution(of conflict: MergeQueue.Conflict) -> Result<MergeQueueLock, StartRefusal> {
        guard !isRunning, !runsElsewhere, !isRepositoryBusy(queueRepository) else { return .failure(.repositoryBusy) }
        Self.waitForFiles()
        guard let lock = MergeQueueLock.acquire(repository: queueRepository, folder: lockFolder) else { return .failure(.lockedElsewhere) }
        guard MergeQueue.Conflict(saved: loadSaved(), repository: queueRepository, dryRun: isDryRun) == conflict else {
            return .failure(.invalidEntry("The saved queue changed since this conflict. Check its current status before asking an agent."))
        }
        return .success(lock)
    }

    /// Stops before the next command; a call already sent finishes. When
    /// Nirux quits, a train that only waits for its checks is left to resume.
    /// What the user stops, a Lead doesn't start again: the list is theirs.
    /// Quitting says nothing of the list.
    func stop(byLead: Bool = false, quitting: Bool = false) {
        if !byLead, !quitting { claimSelectionForUser() }
        if quitting { driver?.send(.quit) } else { driver?.stop(byLead: byLead) }
    }

    /// `queueSettings` only makes valid settings; this checks them again
    /// where they are used: no required check would make every head green.
    static func problems(with settings: BoardConfig.QueueSettings) -> [String] {
        let config = BoardConfig(
            repository: settings.repository,
            baseBranch: settings.baseBranch,
            requiredChecks: settings.requiredChecks,
            postMergeWorkflow: settings.postMergeWorkflow.map { .workflow($0) } ?? .noWorkflow,
            mergeMethod: settings.mergeMethod,
            checksTimeoutMinutes: settings.checksTimeoutMinutes,
            postMergeTimeoutMinutes: settings.postMergeTimeoutMinutes
        )
        var problems = config.problems
        if config.gitHubRepository != settings.gitHubRepository {
            problems.append("The repository and its GitHub name don’t match.")
        }
        return problems
    }

    // MARK: Steps

    private func update(_ engine: MergeQueue.Engine, notes: [MergeQueue.Note]) {
        let date = clock.date()
        let merged = Set(engine.entries.filter { $0.step == .done }.map(\.number))
        nextList.remove(where: merged.contains)
        let saved = MergeQueue.SavedQueue(engine: engine, leads: nextList.savedLeads, dryRun: isDryRun, savedAt: date)
        // A poll that changed nothing leaves the file as it is.
        let changed = !saved.isSame(as: self.saved)
        let known = self.saved?.entries.filter(\.hasLanded).map(\.number) ?? []
        let landed = engine.entries.filter { $0.hasLanded && !known.contains($0.number) }.map(\.number)
        self.saved = saved
        if !isDryRun, !landed.isEmpty { onMerged?(landed) }
        // The step's notes, then the call it just sent.
        write(lines: notes.map { MergeQueue.Journal.line($0, at: date) } + sentLines, saved: changed ? saved : nil)
        sentLines = []
        settleTaskAsks()
        if !engine.phase.isActive { finish() }
        onChange?()
    }

    private func finish() {
        // Let go after the last write, on the file queue: another Nirux
        // taking the lock then reads the queue as it ended.
        let lock = self.lock
        self.lock = nil
        Self.writeOffMain { lock?.release() }
        if let activity { endActivity(activity) }
        activity = nil
    }

    /// Those the user refused are the queue's no more, and their tasks hear it.
    private func keepBack(_ mutation: MergeQueue.Mutation) -> MergeQueue.Withheld? {
        guard !isDryRun, case .merge(let number, _, _) = mutation, let withheld = gate(parts(mergedWith: number)) else { return nil }
        nextList.remove(where: withheld.refused.contains)
        endTaskAsks(withheld.refused, .declined)
        return withheld
    }

    /// What merging `number` merges: a train's pull requests, or itself.
    private func parts(mergedWith number: Int) -> [MergeQueue.MergePart] {
        let numbers = engine?.train.flatMap { $0.number == number ? $0.parts.map(\.number) : nil } ?? [number]
        let asked = Set(taskAsks.filter { $0.queuedBy == .task }.map(\.number))
        return numbers.map { number in
            let heads = engine?.entries.first { $0.number == number }?.heads ?? []
            return MergeQueue.MergePart(number: number, heads: heads, isAskedByTask: asked.contains(number), pass: passes[number])
        }
    }

    private func journal(_ mutation: MergeQueue.Mutation, command: String, result: MergeQueue.MutationResult?) {
        if !isDryRun, case .merge(let number, _, _) = mutation {
            switch result {
            case .refused, .rateLimited: onMergeRefused?(parts(mergedWith: number))
            case nil, .sent, .uncertain, .dryRun, .withheld: break
            }
        }
        let subject = engine?.subject
        let line = MergeQueue.Journal.line(
            number: subject?.number,
            step: subject?.step ?? "queue",
            command: command,
            result: result.map(MergeQueue.Engine.describe)
                ?? (isDryRun ? "handed to the dry run, which doesn’t send it" : "sent, waiting for the answer"),
            at: clock.date()
        )
        if result == nil {
            sentLines.append(line)
        } else {
            write(lines: [line], saved: nil)
        }
    }

    // MARK: Files

    /// The journal and the state are written in order, off the main thread.
    nonisolated private static let fileQueue = DispatchQueue(label: "MergeQueue.files", qos: .utility)

    func leadStatus(
        openPRs: Set<Int>?, enabled: Bool, allowWithoutLocalReview: Bool = false, settingsProblem: String?, taskHold: String? = nil
    ) async -> String {
        let build = client.allowsLeadStart ? "eligible for Lead auto-start"
            : isDryRun ? "dry run; manual confirmation required" : "live override; manual confirmation required"
        return await MergeQueue.leadStatus(
            repository: queueRepository, saved: saved, runsElsewhere: runsElsewhere, selection: selection,
            openPRs: openPRs, taskAsks: taskAsks, taskHold: taskHold, leadEnabled: enabled, allowWithoutLocalReview: allowWithoutLocalReview,
            build: build, settingsProblem: settingsProblem,
            journal: journalSnapshot(entryLimit: 10)
        )
    }

    func journalSnapshot(entryLimit: Int = 200) async -> MergeQueue.JournalSnapshot {
        let engine = isRunning ? self.engine : nil
        let saved = self.saved
        return await withCheckedContinuation { continuation in
            Self.fileQueue.async { [files, queueRepository, isDryRun] in
                continuation.resume(returning: MergeQueue.JournalSnapshot(
                    repository: queueRepository, dryRun: isDryRun, engine: engine, saved: saved, entries: files?.recentEntries(limit: entryLimit) ?? []
                ))
            }
        }
    }

    private func write(lines: [MergeQueue.Journal.Line], saved: MergeQueue.SavedQueue?) {
        guard let files, !lines.isEmpty || saved != nil else { return }
        let journal = MergeQueue.Journal(url: files.journal)
        let stateURL = files.state
        Self.writeOffMain {
            journal.append(lines)
            saved?.save(to: stateURL)
        }
    }

    nonisolated private static func writeOffMain(_ work: @escaping @Sendable () -> Void) {
        fileQueue.async(execute: work)
    }

    /// Returns once everything asked so far is written (tests).
    nonisolated static func waitForFiles() {
        fileQueue.sync {}
    }
}

private extension Result where Failure == MergeQueueController.StartRefusal {
    var refusal: Failure? {
        if case .failure(let refusal) = self { return refusal }
        return nil
    }
}
