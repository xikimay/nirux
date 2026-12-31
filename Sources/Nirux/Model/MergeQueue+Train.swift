import Foundation

// MARK: - Train: one writer on the base, one CI run per batch

extension MergeQueue {
    /// The batch a Train cadence lands: a branch of Nirux's at the base's
    /// tip, one merge commit per pull request on it, made by git on this Mac
    /// and pushed at once, and the pull request that lands it. The pull
    /// requests' heads never change: each reads merged once the train brings
    /// its head into the base, which the queue checks rather than assumes.
    struct Train: Equatable, Codable, Sendable {
        enum Step: Equatable, Codable, Sendable {
            /// Its branch is on GitHub, its pull request not opened yet.
            case composing
            case opening
            case waitingForChecks
            /// GitHub gave its jobs no runner: they run again once this wait is over.
            case waitingForRunner(retry: Int, minutes: Int)
            case merging
            /// Merged as this commit: each pull request must read merged.
            case verifying(String)
            case waitingForPostMerge(String)
            /// That run never started: it runs again once this wait is over, or (0 minutes) already does.
            case waitingForPostMergeRerun(retry: Int, minutes: Int)
            case done
            /// Its pull request closes for this reason.
            case closing(StopReason)
            /// Its pull request is no longer open, merged by none of the queue's calls.
            case closed
        }

        struct Part: Equatable, Codable, Sendable {
            let number: Int
            /// The train's merge commit of its head.
            let commit: String
        }

        let branch: String
        /// The base's tip it is built on.
        let base: String
        var head: String
        var parts: [Part] = []
        /// Its pull request into the base, once open.
        var number: Int?
        var mergeCommit: String?
        /// The workflow run its one rerun went to.
        var rerunOf: Int?
        /// Reruns sent because GitHub gave its jobs no runner, since it started or was resumed.
        var runnerReruns = 0
        var resumes = 0
        /// Its head's tree: the files its checks run on.
        var tree: String?
        /// The commits it brings to the base, its own merges included: they guard its merge, a resumed train's too.
        var commits: Set<String> = []
        /// More commits than a saved queue keeps: a train that brings more isn't resumed.
        static let maxSavedCommits = 5_000
        var step = Step.composing

        private enum CodingKeys: String, CodingKey {
            case branch, base, head, parts, number, mergeCommit, rerunOf, runnerReruns, resumes, tree, commits, step
        }

        /// Its pull request is open and waits for its checks, nothing sent that could have landed it: a pause or a
        /// quit there loses nothing the queue can't read again.
        var canResume: Bool {
            guard number != nil, mergeCommit == nil, !commits.isEmpty, commits.count <= Self.maxSavedCommits else { return false }
            switch step {
            // Closing for one the user refused since, a stopped train is taken up without it.
            case .waitingForChecks, .waitingForRunner, .closing(.takenBack): return true
            default: return false
            }
        }

        /// As a saved queue keeps it: its file stays small enough to be read back.
        var saved: Train {
            var train = self
            if commits.count > Self.maxSavedCommits { train.commits = [] }
            return train
        }

        /// Its part for this pull request, once the train landed.
        func landedPart(_ number: Int) -> Part? {
            mergeCommit == nil ? nil : parts.first { $0.number == number }
        }

        /// "train #781", or its branch until it has a pull request.
        var name: String { number.map { "train #\($0)" } ?? "the train \(branch)" }

        /// What a stop leaves on GitHub, named so nobody merges it later: its
        /// open pull request, one that may have opened, or its branch.
        var leftBehind: String? {
            guard mergeCommit == nil, step != .closed else { return nil }
            if let number { return " Train #\(number) stays open on GitHub: close it rather than merge it." }
            if step == .composing { return " The train’s branch \(branch) stays on GitHub." }
            return " A pull request of the train may be open from \(branch): close it rather than merge it."
        }

        /// What a stop that leaves it to be resumed says of it.
        var resumeHint: String? {
            number.map {
                " Train #\($0) stays open on GitHub, with its branch: Resume takes it up where it is. Close it if you start another "
                    + "queue instead."
            }
        }

        func stepDescription(workflow: String?) -> String {
            switch step {
            case .composing: "composing \(name)"
            case .opening: "opening the pull request of \(name)"
            case .waitingForChecks: "waiting for the checks of \(name)"
            case .waitingForRunner(let retry, let minutes):
                "waiting \(minutes) minutes to run again the jobs of \(name), which GitHub gave no runner, "
                    + "try \(retry) of \(MergeQueue.Limits.runnerWaits.count)"
            case .merging: "merging \(name)"
            case .verifying: "checking that the pull requests of \(name) read merged"
            case .waitingForPostMerge: "waiting for the \(GitHub.workflowLabel(workflow)) of \(name)"
            case .waitingForPostMergeRerun(let retry, let minutes):
                (minutes == 0 ? "waiting for the rerun of" : "waiting \(minutes) minutes to rerun")
                    + " the \(GitHub.workflowLabel(workflow)) of \(name), which never started, "
                    + "try \(retry) of \(MergeQueue.Limits.runnerWaits.count)"
            case .done: "\(name) merged"
            case .closing(let reason): "closing \(name): \(reason.message)"
            case .closed: "\(name) closed"
            }
        }
    }

    /// `work`'s answer, or `late` once `seconds` pass first; `work` isn't
    /// cancelled, its answer is dropped.
    static func answer<Value: Sendable>(
        within seconds: TimeInterval, or late: Value, _ work: @escaping @Sendable () async -> Value
    ) async -> Value {
        await withTaskGroup(of: Value?.self) { group in
            group.addTask { await work() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? late
        }
    }

    /// `nirux-train/2026-11-23-183400`: a new branch for each Start (UTC).
    static func trainBranch(at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return MergeTrain.branchPrefix + formatter.string(from: date)
    }
}

extension MergeQueue.Train {
    /// A queue saved before trains kept their commits and their reruns for a runner has neither.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        branch = try container.decode(String.self, forKey: .branch)
        base = try container.decode(String.self, forKey: .base)
        head = try container.decode(String.self, forKey: .head)
        parts = try container.decode([Part].self, forKey: .parts)
        number = try container.decodeIfPresent(Int.self, forKey: .number)
        mergeCommit = try container.decodeIfPresent(String.self, forKey: .mergeCommit)
        rerunOf = try container.decodeIfPresent(Int.self, forKey: .rerunOf)
        runnerReruns = try container.decodeIfPresent(Int.self, forKey: .runnerReruns) ?? 0
        resumes = try container.decodeIfPresent(Int.self, forKey: .resumes) ?? 0
        tree = try container.decodeIfPresent(String.self, forKey: .tree)
        commits = try container.decodeIfPresent(Set<String>.self, forKey: .commits) ?? []
        step = try container.decode(Step.self, forKey: .step)
    }

    /// A train git composed, published as `branch`.
    init(_ composition: MergeQueue.Composition, branch: String) {
        self.init(branch: branch, base: composition.base, head: composition.head, parts: composition.parts, tree: composition.tree,
                  commits: composition.commits)
    }
}

extension MergeQueue.Engine {
    /// Why a train request was sent.
    enum TrainPurpose: Equatable, Sendable {
        case preflight
        case base
        case compose(MergeQueue.CompositionRequest)
        case publish(MergeQueue.Composition)
        /// The push got no clear answer: where the branch is then, for the stop.
        case unclearPush(head: String, result: MergeQueue.MutationResult)
        case open
        case opened(MergeQueue.MutationResult)
        case checks(head: String)
        case mergeChecks(head: String)
        case baseRunWait(head: String)
        case land(head: String, baseTip: String)
        case landConfirm(head: String, baseTip: String, result: MergeQueue.MutationResult)
        case landed(commit: String)
        /// `replaced`: the attempt a rerun replaces.
        case postMerge(commit: String, replaced: GitHub.WorkflowRun? = nil)
        /// `waited`: the wait before that attempt's rerun is over.
        case postMergeOutcome(commit: String, run: GitHub.WorkflowRun, waited: Bool = false)
        case postMergeRerun(commit: String, run: GitHub.WorkflowRun)
        case postMergeRerunShows(commit: String, run: GitHub.WorkflowRun, answer: MergeQueue.MutationResult)
        /// The train's pull request closed before the queue stops for this.
        case close(MergeQueue.StopReason)
        /// A red train's pull request closed before its branch goes.
        case redClose(MergeQueue.StopReason)
        /// The train's branch deleted before the next batch rides: after `red`, or once its batch emptied (nil).
        case leave(red: MergeQueue.StopReason?)
        /// The CI triage asked about a failed run: the train is `red` unless it is flaky.
        case triage(head: String, runID: Int, replaced: Set<Int>, red: MergeQueue.StopReason, retried: Bool)
        case rerun(head: String, runID: Int, replaced: Set<Int>)
        case rerunCheck(head: String, replaced: Set<Int>, message: String)
        /// Whether a runner ever took the train's cancelled jobs.
        case runners(head: String)
        case deleteLanded(commit: String)
        /// The train's branch deleted before the queue stops for this.
        case cleanup(MergeQueue.StopReason)
        /// A Stop came while the pull request opened: which one, to name it.
        case openedWhileStopping(message: String)
    }

    /// The branch of the train composed now: the Start's, then `-2`, `-3`…
    var trainBranch: String {
        pastTrains.isEmpty ? firstTrainBranch : "\(firstTrainBranch)-\(pastTrains.count + 1)"
    }

    /// "waiting for the checks of train #781 (#12, #14)".
    var trainStatusText: String {
        let numbers = Self.numbers(riders.map { entries[$0].number })
        guard let train else {
            switch purpose {
            case .train(.compose)?, .train(.publish)?, .train(.unclearPush)?: return "composing a train of \(numbers)"
            default: return "checking \(numbers) for a train"
            }
        }
        if case .train(.baseRunWait)? = purpose {
            return "\(train.name) waiting for the \(GitHub.workflowLabel(settings.postMergeWorkflow)) on "
                + "\(settings.baseBranch) before merging (\(numbers))"
        }
        return train.stepDescription(workflow: settings.postMergeWorkflow) + " (\(numbers))"
    }

    /// A stop leaves no pull request half-way: one stopped on its own sends
    /// the others back to waiting; a stop of the whole train stops them all.
    /// Once the train landed, the others' heads are on the base: landed.
    mutating func settleTrainEntries(after reason: MergeQueue.StopReason) {
        for index in entries.indices where entries[index].step.isActive {
            if let part = train?.landedPart(entries[index].number) {
                entries[index].step = .done
                entries[index].mergeCommit = entries[index].mergeCommit ?? part.commit
            } else {
                entries[index].step = current == nil ? .stopped(reason) : .waiting
            }
        }
    }

    /// The train's branch to delete before the queue stops: on a stop the
    /// train found itself, once its pull request is closed or before it had
    /// one (deleting it would close an open one), never after someone else
    /// pushed to it.
    func trainCleanup(for reason: MergeQueue.StopReason) -> MergeQueue.Mutation? {
        switch purpose {
        case .train(.cleanup)?, .train(.leave)?: return nil
        default: break
        }
        // A push to the train's own branch: its head isn't the queue's any more.
        if reason.kind == .changed, current == nil { return nil }
        guard ![.interrupted, .dryRun, .setup, .github].contains(reason.kind), !leavesTrainToResume(reason), let train else { return nil }
        // A Stop deletes only a branch no pull request was opened from yet.
        if reason.kind == .user { return train.number == nil && train.step == .composing ? .deleteBranch(name: train.branch) : nil }
        guard train.number == nil || train.step == .closed else { return nil }
        return .deleteBranch(name: train.branch)
    }

    /// A train's pull request that a stop leaves open, named so nobody merges it later.
    var trainLeftover: String? {
        switch purpose {
        // The merge may have landed.
        case .train(.land)?: return nil
        case .train(.landConfirm(_, _, let result))? where result == .sent || result.isUncertain: return nil
        default: return train?.leftBehind
        }
    }

    /// The entries of the train: its batch, but those a stop left out.
    var riders: [Int] {
        (groups.first ?? []).filter { index in
            if case .stopped = entries[index].step { return false }
            return true
        }
    }

    /// A pull request that conflicts leaves the train, which goes on without
    /// it; once the train lands, the queue stops on it for its agent.
    mutating func drop(_ index: Int, _ reason: MergeQueue.StopReason) {
        entries[index].step = .stopped(reason.appending(" It left the train."))
        note("#\(entries[index].number) left the train: \(reason.message)")
    }

    /// The train's pull request to close before the queue stops: on a stop
    /// the train found itself, never on Stop, a dry run or GitHub not
    /// answering, nor once the train may have landed.
    func trainToClose(for reason: MergeQueue.StopReason) -> Int? {
        switch purpose {
        case .train(.close)?, .train(.redClose)?: return nil
        default: break
        }
        guard ![.user, .interrupted, .dryRun, .setup, .github].contains(reason.kind), !leavesTrainToResume(reason), trainLeftover != nil
        else { return nil }
        return train?.number
    }

    /// The queue stops on a pull request that left a train, a conflict
    /// first (Ask Agent to Resolve offers it); one stopped after its head
    /// landed (pushed after the last check) only if none left. Those the
    /// trains landed are named.
    private mutating func stopOnLeftOut() {
        let stopped = entries.indices.filter { if case .stopped = entries[$0].step { !entries[$0].isTakenBack } else { false } }
        let landed = (pastTrains + [train].compactMap { $0 }).filter { $0.mergeCommit != nil }
        let landedNumbers = Set(landed.flatMap(\.parts).map(\.number))
        let left = stopped.filter { !landedNumbers.contains(entries[$0].number) }
        let conflict = left.first { if case .stopped(let reason) = entries[$0].step { reason.kind == .conflict } else { false } }
        guard let first = conflict ?? left.first ?? stopped.first, case .stopped(let reason) = entries[first].step else {
            return missingAnswer()
        }
        let others = left.filter { $0 != first }.map { entries[$0].number }
        let too = others.isEmpty ? nil : " \(Self.numbers(others)) left the train too."
        let named = landed.compactMap { train in train.number.map { " Train #\($0) landed \(Self.numbers(train.parts.map(\.number)))." } }
        let allRed = landed.isEmpty && left.count > 1 && left.allSatisfy { index in
            if case .stopped(let reason) = entries[index].step { reason.kind == .checks } else { false }
        }
        let base = settings.baseBranch
        let hint = allRed ? " Each failed alone on \(base): each may have its own failure, or \(base) itself may fail the checks." : nil
        stop(reason.appending(too).appending(named.isEmpty ? nil : named.joined()).appending(hint), on: first)
    }

    /// A stop that is one pull request's own: the others go back to waiting.
    private mutating func stop(_ reason: MergeQueue.StopReason, on index: Int) {
        current = index
        stop(reason)
    }

    func trainUnconfirmedMutation(_ step: TrainPurpose) -> MergeQueue.Mutation? {
        if case .unclearPush(let head, _) = step { return .publishTrain(branch: trainBranch, commit: head) }
        guard let train else { return nil }
        switch step {
        case .opened: return openMutation(train)
        case .landConfirm(let head, _, _): return train.number.map { .merge(number: $0, head: head, method: .merge) }
        case .postMergeRerunShows(_, let run, let answer) where answer == .sent || answer.isUncertain: return .rerun(runID: run.id)
        default: return nil
        }
    }

    // MARK: Preflight: every pull request at once

    mutating func trainStart(now: TimeInterval) {
        clocks.step = now
        trainPreflight()
    }

    /// GitHub's view of each pull request, its checks, its worktrees here.
    private mutating func trainPreflight(after delay: TimeInterval = 0) {
        current = nil
        var reads: [MergeQueue.Read] = []
        for index in riders {
            if entries[index].step == .waiting { entries[index].step = .preflight }
            let entry = entries[index]
            reads += [.pullRequest(entry.number), .checks(entry.confirmedHead), .local(branch: entry.branch, head: entry.confirmedHead)]
        }
        read(reads, after: delay, for: .train(.preflight))
    }

    /// Each pull request must be open on the base, at its confirmed head,
    /// its agents idle and none of its checks red. Its required checks
    /// aren't awaited: the train runs them on its code. Conflicts are git's
    /// to find when it composes the train. A Start stops on a pull request
    /// that fails this, which it was just shown; a train later, that one
    /// leaves its train and the others ride.
    private mutating func trainPreflightRead(_ answers: [MergeQueue.Read: MergeQueue.ReadResult], now: TimeInterval) {
        var locals: [(index: Int, local: MergeQueue.LocalState)] = []
        for index in riders {
            let entry = entries[index]
            guard let pullRequest = answers.pullRequest(entry.number), let checks = answers.checks(entry.confirmedHead),
                  let local = answers.local(branch: entry.branch, head: entry.confirmedHead)
            else { return missingAnswer() }
            let verdict = MergeQueue.candidateVerdict(checks, settings: settings, cadence: cadence)
            let refusal = problem(with: pullRequest)
                ?? (pullRequest.headOid == entry.confirmedHead ? nil : changed(index: index, head: pullRequest.headOid))
                ?? trainRefusal(verdict, entry: entry, url: pullRequest.url)
            guard let refusal else {
                locals.append((index: index, local: local))
                continue
            }
            guard isUnderway else { return stop(refusal, on: index) }
            drop(index, refusal)
        }
        guard !locals.isEmpty else { return batchLeft(now: now) }
        let isHeld = holdForLocal(locals, now: now) { engine in engine.trainPreflight(after: MergeQueue.Limits.pollInterval) }
        guard !isHeld else { return }
        for index in riders { entries[index].step = .inTrain }
        read([.branch(settings.baseBranch), .openHeads, .viewer], for: .train(.base))
    }

    /// Past the Start's first look: a train was made, or a pull request left.
    private var isUnderway: Bool {
        !pastTrains.isEmpty || entries.contains { if case .stopped = $0.step { true } else { false } }
    }

    /// Why a pull request's own checks keep it out of a train.
    private func trainRefusal(_ verdict: MergeQueue.ChecksVerdict, entry: MergeQueue.Entry, url: String) -> MergeQueue.StopReason? {
        guard !verdict.otherFailures.isEmpty else { return nil }
        return MergeQueue.StopReason(kind: .checks, message: "\(verdict.otherFailures.joined(separator: ", ")) failed on "
            + "#\(entry.number) at \(Self.short(entry.confirmedHead)): any red check keeps it out of a train, required or not.", url: url)
    }

    // MARK: Compose: git merges the batch on the base's tip, one push publishes it

    /// The order a train of `batch` is composed in: those that already left
    /// one for a conflict with its riders come first, `waited` of them.
    private func waitedFirst(_ batch: [Int]) -> (order: [Int], waited: Int) {
        let first = waited.compactMap { number in batch.first { entries[$0].number == number } }
        return (first + batch.filter { !first.contains($0) }, first.count)
    }

    /// The base's tip, every open pull request's head and gh's account:
    /// what git composes the train from.
    private mutating func trainBaseRead(_ answers: [MergeQueue.Read: MergeQueue.ReadResult]) {
        guard case .branch(let tip)? = answers[.branch(settings.baseBranch)], let open = answers.openHeads,
              case .viewer(let identity)? = answers[.viewer]
        else { return missingAnswer() }
        guard let tip else {
            return stop(MergeQueue.StopReason(kind: .github, message: "GitHub doesn’t know \(settings.baseBranch)."))
        }
        if let unlisted = riders.map({ entries[$0] }).first(where: { open[$0.number] != $0.confirmedHead }) {
            return stop(MergeQueue.StopReason(kind: .github, message: "GitHub’s list of open pull requests doesn’t show "
                + "#\(unlisted.number) at \(Self.short(unlisted.confirmedHead)), the head just checked: no train is composed from a "
                + "list that may miss others."))
        }
        waited.removeAll { open[$0] == nil }
        let (order, first) = waitedFirst(riders)
        let request = MergeQueue.CompositionRequest(
            base: tip, riders: order.map { rider(entries[$0]) }, waited: first, open: open, identity: identity
        )
        note("Composing a train of \(Self.numbers(order.map { entries[$0].number })) on \(settings.baseBranch) at \(Self.short(tip))")
        read([.composition(request)], for: .train(.compose(request)))
    }

    /// git's train: the pull requests it left out leave the batch, the
    /// others are published as one branch, in the order git merged them.
    private mutating func composed(_ answer: MergeQueue.CompositionAnswer, now: TimeInterval) {
        let composition: MergeQueue.Composition
        switch answer {
        case .composed(let made): composition = made
        case .failed(let message), .notFetched(let message):
            return stop(MergeQueue.StopReason(kind: .train, message: "Nirux couldn’t compose the train: \(message) Nothing was published."))
        }
        for left in composition.leftOut {
            guard let index = riders.first(where: { entries[$0].number == left.number }) else { return missingAnswer() }
            if case .conflicts = left.reason, !waited.contains(left.number) { waited.append(left.number) }
            drop(index, leftOut(left))
        }
        let merged = composition.parts.compactMap { part in riders.first { entries[$0].number == part.number } }
        guard merged.count == composition.parts.count, Set(merged) == Set(riders) else { return missingAnswer() }
        // A red train's halves then follow the order git merged in.
        groups[0] = merged + groups[0].filter { !merged.contains($0) }
        guard !merged.isEmpty else { return batchLeft(now: now) }
        let batch = Self.numbers(merged.map { entries[$0].number })
        let on = "\(settings.baseBranch) at \(Self.short(composition.base))"
        guard composition.head != composition.base else {
            return stop(MergeQueue.StopReason(kind: .train, message: "\(on) already holds the head of \(batch): nothing to land."))
        }
        // Several pull requests split without a run; one alone leaves only on a run of its own.
        if let red = redTrees[composition.tree], merged.count > 1 {
            note("\(batch) on \(on) gives the files of a red train: not run again")
            return ride(after: red.appending(" \(batch) on \(on) gives the same files, so it wasn’t run again."), now: now)
        }
        note("Composed \(batch) on \(on) as \(Self.short(composition.head))")
        mutate(.publishTrain(branch: trainBranch, commit: composition.head), for: .train(.publish(composition)))
    }

    /// Why git left a pull request out. A conflict with the train's other
    /// pull requests is with the base too once the train lands, so its
    /// agent resolves it by merging the base then.
    private func leftOut(_ left: MergeQueue.Composition.LeftOut) -> MergeQueue.StopReason {
        let url = "https://\(settings.gitHubRepository.host)/\(settings.repository)/pull/\(left.number)"
        let base = settings.baseBranch
        let files = { (paths: [String]) in paths.isEmpty ? "" : " in \(WorktreeCleanup.summarized(paths))" }
        switch left.reason {
        case .conflictsWithBase(let paths):
            return MergeQueue.StopReason(kind: .conflict, message: "#\(left.number) conflicts with \(base)\(files(paths)).", url: url)
        case .conflicts(let others, let paths):
            return MergeQueue.StopReason(kind: .conflict, message: "#\(left.number) conflicts with \(Self.numbers(others)), merged in "
                + "this train\(files(paths)): it merges on \(base) alone.", url: url)
        case .needs(let other) where isTakenBack(other):
            return .holdsTakenBack(left.number, other, url: url)
        case .needs(let other):
            return MergeQueue.StopReason(kind: .dependency, message: "#\(left.number) holds the head of #\(other), which isn’t in this "
                + "train: landing it would land #\(other) unchecked. It rides with #\(other), or once #\(other) landed.", url: url)
        }
    }

    /// git reported the branch created: the train's, to open and to delete
    /// on a stop.
    private mutating func published(_ composition: MergeQueue.Composition) {
        train = MergeQueue.Train(composition, branch: trainBranch)
        note("Published the train \(trainBranch) at \(Self.short(composition.head))")
        openTrain()
    }

    private mutating func openTrain() {
        guard let train else { return missingAnswer() }
        self.train?.step = .opening
        mutate(openMutation(train), for: .train(.open))
    }

    private func openMutation(_ train: MergeQueue.Train) -> MergeQueue.Mutation {
        let list = riders.map { "- #\(entries[$0].number) at \(entries[$0].confirmedHead)" }.joined(separator: "\n")
        let body = "Nirux’s merge queue lands these pull requests in one CI run, merged by git in this order on "
            + "\(settings.baseBranch) at \(train.base):\n\n\(list)\n\nTheir heads don’t change: each one reads merged once this "
            + "pull request is merged."
        return .openPullRequest(base: settings.baseBranch, head: train.branch,
                                title: "Merge train: \(Self.numbers(riders.map { entries[$0].number }))", body: body)
    }

    /// Why the train's pull request can't go on; one no longer open is left
    /// as it is. A person's auto-merge on it doesn't stop it.
    private mutating func trainProblem(_ pullRequest: MergeQueue.PullRequestSnapshot) -> MergeQueue.StopReason? {
        if !pullRequest.isOpen { train?.step = .closed }
        return problem(with: pullRequest, allowingAutoMerge: true)
    }

    private func trainMoved(to head: String) -> MergeQueue.StopReason {
        let name = train?.name ?? "the train"
        let expected = train?.head ?? head
        return MergeQueue.StopReason(kind: .changed, message: "Someone pushed to \(name): its head is \(Self.short(head)), not "
            + "\(Self.short(expected)).", url: compareURL(expected, head))
    }

    // MARK: Checks and merge of the train's pull request

    private mutating func waitForTrainChecks(head: String, after delay: TimeInterval = 0, and others: [MergeQueue.Read] = []) {
        guard let number = train?.number else { return missingAnswer() }
        read([.pullRequest(number), .checks(head)] + riders.map { .pullRequest(entries[$0].number) } + others, after: delay,
             for: .train(.checks(head: head)))
    }

    /// Why the train can't land any more, if something else merged into the base since it was composed.
    private func baseMoved(_ comparison: MergeQueue.Comparison, url: String) -> MergeQueue.StopReason? {
        guard let train, comparison.behindBy != 0 else { return nil }
        return MergeQueue.StopReason(kind: .train, message: "\(settings.baseBranch) moved to "
            + "\(Self.short(comparison.baseCommit)) while \(train.name) ran: something else merged into it. A train lands "
            + "only on the tip it was tested on: start again.", url: url)
    }

    private mutating func decideOnTrain(_ checks: MergeQueue.CommitChecks, head: String, now: TimeInterval) {
        guard let train else { return missingAnswer() }
        let verdict = MergeQueue.judge(checks, required: settings.requiredChecks, replaced: clocks.replacedChecks)
        let red = verdict.failed.map { GitHub.qualifiedName(name: $0.name, workflow: $0.workflow) ?? $0.name } + verdict.failedStatuses
        if red.isEmpty { endRunnerWait(now: now) }
        if !red.isEmpty {
            let again = train.rerunOf.map { run in verdict.failed.contains { $0.workflowRunID == run } } ?? false
            let stopRed = MergeQueue.StopReason(kind: .checks, message: "Required check \(red.joined(separator: ", ")) failed on "
                + "\(train.name) at \(Self.short(head))" + (again ? " again after its rerun." : "."),
                url: runURL(verdict.failed.first?.workflowRunID))
            return rerunOrStop(stopRed, verdict: verdict, checks: checks, head: head, now: now)
        }
        if !verdict.notGreen.isEmpty {
            return stop(MergeQueue.StopReason(kind: .checks, message: "Required check \(verdict.notGreen.joined(separator: ", ")) "
                + "isn’t green on \(train.name): neutral and skipped don’t count."))
        }
        guard verdict.pending.isEmpty else {
            guard now - clocks.step < TimeInterval(settings.checksTimeoutMinutes * 60) else {
                let unfinished = MergeQueue.onlyUnfinished(checks, required: settings.requiredChecks, replaced: clocks.replacedChecks)
                if train.canResume, let first = unfinished.first {
                    return stop(MergeQueue.StopReason(kind: .checksUnfinished, message: "The checks of \(train.name) weren’t done after "
                        + "\(settings.checksTimeoutMinutes) minutes: \(verdict.pending.joined(separator: ", ")) on \(Self.short(head)). "
                        + "Nothing failed. Resume needs the same Board Settings: raise the checks timeout once the train landed.",
                        url: runURL(first.workflowRunID)))
                }
                return stop(MergeQueue.StopReason(kind: .checks, message: "The checks of \(train.name) timed out after "
                    + "\(settings.checksTimeoutMinutes) minutes: \(verdict.pending.joined(separator: ", ")) still missing or running "
                    + "on \(Self.short(head)). If runners are busy, raise the checks timeout in Board Settings.", checksTimedOut: true))
            }
            return waitForTrainChecks(head: head, after: MergeQueue.Limits.pollInterval)
        }
        trainMergeChecks(head: head)
    }

    private func runURL(_ runID: Int?) -> String? {
        runID.map { "https://\(settings.gitHubRepository.host)/\(settings.repository)/actions/runs/\($0)" }
    }

    /// The one workflow run a red train's failures all come from: only such failures can be rerun.
    private func failedRun(_ verdict: MergeQueue.ChecksVerdict) -> Int? {
        let runIDs = Set(verdict.failed.compactMap(\.workflowRunID))
        guard verdict.failedStatuses.isEmpty, verdict.failed.allSatisfy({ $0.workflowRunID != nil }), runIDs.count == 1 else { return nil }
        return runIDs.first
    }

    /// Required checks only cancelled are asked whether a runner ever took
    /// them: jobs GitHub gave none run again (`awaitRunner`). Any other
    /// cancellation runs again once, and so do other failures when the CI
    /// triage, on at Start, calls them likely flaky; anything else stops.
    private mutating func rerunOrStop(
        _ red: MergeQueue.StopReason, verdict: MergeQueue.ChecksVerdict, checks: MergeQueue.CommitChecks, head: String, now: TimeInterval
    ) {
        let cancelled = !verdict.failed.isEmpty && verdict.failedStatuses.isEmpty
            && verdict.failed.allSatisfy { $0.conclusion?.uppercased() == "CANCELLED" }
        if cancelled {
            let unasked = verdict.failed.map(\.id).filter { clocks.gotNoRunner[$0] == nil }
            guard unasked.isEmpty else { return read([.jobs(unasked)], for: .train(.runners(head: head))) }
            if verdict.failed.allSatisfy({ clocks.gotNoRunner[$0.id] == true }) {
                return awaitRunner(for: verdict.failed, of: failedRun(verdict), checks: checks, head: head, now: now)
            }
        }
        endRunnerWait(now: now)
        guard let runID = failedRun(verdict), let number = train?.number, train?.rerunOf == nil, cancelled || triagesFlakes else {
            // Cancelled again, and not for want of a runner: no split mends that.
            return cancelled ? stop(red) : redTrain(red)
        }
        if isRunning(runID, in: checks) {
            let since = clocks.redSince ?? now
            clocks.redSince = since
            guard now - since < MergeQueue.Limits.rerunJobsWait, now - clocks.step < TimeInterval(settings.checksTimeoutMinutes * 60) else {
                return redTrain(red.appending(" Its run’s other jobs still ran \(Int(MergeQueue.Limits.rerunJobsWait / 60)) minutes "
                    + "later, so it wasn’t rerun."))
            }
            train?.step = .waitingForChecks
            return waitForTrainChecks(head: head, after: MergeQueue.Limits.pollInterval)
        }
        guard !cancelled else { return rerun(runID, because: "was cancelled", head: head, checks: checks) }
        askTriage(runID: runID, pullRequest: number, checks: checks, head: head, red: red, retried: false)
    }

    /// Jobs GitHub gave no runner run again on the same commit, after the
    /// next wait of `Limits.runnerWaits` and once the rest of their run is
    /// done. With no wait left, or a run that doesn't end, the train pauses:
    /// nothing of it failed, so its pull request, its branch and its batch stay.
    private mutating func awaitRunner(
        for jobs: [MergeQueue.CommitChecks.CheckRun], of run: Int?, checks: MergeQueue.CommitChecks, head: String, now: TimeInterval
    ) {
        guard let train else { return missingAnswer() }
        let waits = MergeQueue.Limits.runnerWaits
        let names = jobs.map { GitHub.qualifiedName(name: $0.name, workflow: $0.workflow) ?? $0.name }.joined(separator: ", ")
        let url = runURL(run)
        let pause = { (why: String) in
            MergeQueue.StopReason(kind: .runner, message: "GitHub gave no runner to \(names) of \(train.name)"
                + (run.map { " (run \($0))" } ?? "") + " at \(Self.short(head)): \(why) Nothing failed.", url: url)
        }
        guard let runID = run else {
            return stop(pause("they come from several workflow runs, which Nirux doesn’t run again by itself. Run them again on GitHub."))
        }
        guard train.runnerReruns < waits.count else { return stop(pause("\(waits.count) reruns got none either.")) }
        let ids = Set(jobs.map(\.id))
        if clocks.runnerWait?.jobs != ids {
            clocks.runnerWait = Clocks.RunnerWait(jobs: ids, since: now)
            let minutes = Int(waits[train.runnerReruns] / 60)
            self.train?.step = .waitingForRunner(retry: train.runnerReruns + 1, minutes: minutes)
            note("GitHub gave no runner to \(names) (run \(runID)): running them again "
                + (minutes == 0 ? "now" : "in \(minutes) minutes") + ", try \(train.runnerReruns + 1) of \(waits.count)")
        }
        let due = (clocks.runnerWait?.since ?? now) + waits[train.runnerReruns]
        guard now >= due, !isRunning(runID, in: checks) else {
            guard now - due < TimeInterval(settings.checksTimeoutMinutes * 60) else {
                return stop(pause("its run’s other jobs still ran \(settings.checksTimeoutMinutes) minutes later."))
            }
            return waitForTrainChecks(head: head, after: max(due - now, MergeQueue.Limits.pollInterval))
        }
        clocks.runnerWait = nil
        self.train?.runnerReruns += 1
        self.train?.step = .waitingForChecks
        let replaced = MergeQueue.runsReplaced(byRerunOf: runID, in: checks, required: settings.requiredChecks)
        mutate(.rerun(runID: runID), for: .train(.rerun(head: head, runID: runID, replaced: replaced)))
    }

    /// The wait for a runner is over without a rerun of the queue's (someone ran the jobs again on GitHub, another
    /// failure shows): what the checks say now has their whole time.
    private mutating func endRunnerWait(now: TimeInterval) {
        guard case .waitingForRunner? = train?.step else { return }
        train?.step = .waitingForChecks
        clocks.runnerWait = nil
        clocks.step = now
    }

    /// A resumed train goes on as any wait for its checks does: its pull
    /// request, its checks and each of its pull requests are read again
    /// before anything else, and the base, which may have moved meanwhile.
    mutating func resumeTrain(now: TimeInterval) {
        guard phase == .idle, let train, train.number != nil else { return }
        phase = .running
        clocks.step = now
        note("Resumed at \(Self.short(train.head)) with \(Self.numbers(riders.map { entries[$0].number }))")
        waitForTrainChecks(head: train.head, and: [.compare(base: settings.baseBranch, head: train.head)])
    }

    private mutating func askTriage(
        runID: Int, pullRequest: Int, checks: MergeQueue.CommitChecks, head: String, red: MergeQueue.StopReason, retried: Bool,
        after delay: TimeInterval = 0
    ) {
        let replaced = MergeQueue.runsReplaced(byRerunOf: runID, in: checks, required: settings.requiredChecks)
        // The triage reads every red job of the run, required or not.
        let redJobs = MergeQueue.latestRuns(checks.runs).filter { $0.workflowRunID == runID && GitHub.isRedCheck($0.conclusion) }
        read([.triage(run: runID, pullRequest: pullRequest, checks: redJobs.map(\.name))], after: delay,
             for: .train(.triage(head: head, runID: runID, replaced: replaced, red: red, retried: retried)))
    }

    /// GitHub reruns a run's failed jobs only once all its jobs are done.
    private func isRunning(_ runID: Int, in checks: MergeQueue.CommitChecks) -> Bool {
        MergeQueue.latestRuns(checks.runs).contains { $0.workflowRunID == runID && $0.status.uppercased() != "COMPLETED" }
    }

    private mutating func rerun(_ runID: Int, because why: String, head: String, checks: MergeQueue.CommitChecks) {
        rerun(runID, because: why, head: head, replaced: MergeQueue.runsReplaced(byRerunOf: runID, in: checks, required: settings.requiredChecks))
    }

    private mutating func rerun(_ runID: Int, because why: String, head: String, replaced: Set<Int>) {
        note("Required check \(why): rerunning the failed jobs of run \(runID), once")
        train?.rerunOf = runID
        train?.step = .waitingForChecks
        mutate(.rerun(runID: runID), for: .train(.rerun(head: head, runID: runID, replaced: replaced)))
    }

    private mutating func rerunStarted(head: String, replaced: Set<Int>, now: TimeInterval) {
        clocks.redSince = nil
        clocks.replacedChecks.formUnion(replaced)
        // The rerun takes the checks' whole time again.
        clocks.step = now
        waitForTrainChecks(head: head, after: MergeQueue.Limits.pollInterval)
    }

    private mutating func trainMergeChecks(head: String, after delay: TimeInterval = 0) {
        guard let number = train?.number else { return missingAnswer() }
        current = nil
        train?.step = .merging
        var reads: [MergeQueue.Read] = [.pullRequest(number), .checks(head), .compare(base: settings.baseBranch, head: head), .openHeads]
        for entry in riders.map({ entries[$0] }) {
            reads += [.pullRequest(entry.number), .local(branch: entry.branch, head: entry.confirmedHead)]
        }
        if settings.postMergeWorkflow != nil { reads.append(.baseRuns) }
        read(reads, after: delay, for: .train(.mergeChecks(head: head)))
    }

    /// Everything again before the merge: the train's pull request, its
    /// checks, the base still at the tip it was built on, each pull request
    /// still open at its confirmed head with its agents idle, and no other
    /// open pull request at a commit the train holds.
    private mutating func trainMergeChecksRead(_ answers: [MergeQueue.Read: MergeQueue.ReadResult], head: String, now: TimeInterval) {
        guard let train, let number = train.number, let pullRequest = answers.pullRequest(number),
              let checks = answers.checks(head), let comparison = answers.comparison(base: settings.baseBranch, head: head),
              let open = answers.openHeads
        else { return missingAnswer() }
        if landedOutside(pullRequest, now: now) { return }
        if let problem = trainProblem(pullRequest) { return stop(problem) }
        guard pullRequest.headOid == head else { return stop(trainMoved(to: pullRequest.headOid)) }
        if pullRequest.mergeable == "CONFLICTING" {
            return stop(MergeQueue.StopReason(kind: .train, message: "GitHub says \(train.name) conflicts with "
                + "\(settings.baseBranch).", url: pullRequest.url))
        }
        guard let comparison else { return cannotCompare(head) }
        if let moved = baseMoved(comparison, url: pullRequest.url) { return stop(moved) }
        let verdict = MergeQueue.judge(checks, required: settings.requiredChecks, replaced: clocks.replacedChecks)
        guard verdict.allRequiredGreen else {
            if verdict.failed.isEmpty, verdict.failedStatuses.isEmpty, verdict.notGreen.isEmpty {
                note("A required check runs again: waiting for it")
                self.train?.step = .waitingForChecks
                clocks.step = now
                return waitForTrainChecks(head: head)
            }
            return decideOnTrain(checks, head: head, now: now)
        }
        guard verdict.otherFailures.isEmpty else {
            return stop(MergeQueue.StopReason(kind: .checks, message: "\(verdict.otherFailures.joined(separator: ", ")) failed on "
                + "\(train.name): any red check blocks the merge, required or not.", url: pullRequest.url))
        }
        var locals: [(index: Int, local: MergeQueue.LocalState)] = []
        for index in riders {
            let entry = entries[index]
            guard let part = answers.pullRequest(entry.number),
                  let local = answers.local(branch: entry.branch, head: entry.confirmedHead)
            else { return missingAnswer() }
            if let problem = problem(with: part) { return stop(problem, on: index) }
            guard part.headOid == entry.confirmedHead else { return stop(changed(index: index, head: part.headOid), on: index) }
            locals.append((index: index, local: local))
        }
        let isHeld = holdForLocal(locals, now: now) { engine in
            engine.trainMergeChecks(head: head, after: MergeQueue.Limits.pollInterval)
        }
        guard !isHeld else { return }
        let riding = Set(riders.map { entries[$0].number } + [number])
        if let other = open.filter({ !riding.contains($0.key) && train.commits.contains($0.value) }).keys.min() {
            return stop(MergeQueue.StopReason(kind: .train, message: "#\(other) is open at a commit \(train.name) holds, and it isn’t "
                + "one of its pull requests: landing the train would mark #\(other) merged unchecked. Queue it with them, or close it.",
                url: "https://\(settings.gitHubRepository.host)/\(settings.repository)/pull/\(other)"))
        }
        guard pullRequest.mergeable == "MERGEABLE", open[number] == head else {
            guard let delay = unknownDelay(now: now) else {
                let why = pullRequest.mergeable == "MERGEABLE" ? "its list of open pull requests doesn’t show it"
                    : "mergeable: \(pullRequest.mergeable)"
                return stop(MergeQueue.StopReason(kind: .merge, message: "GitHub still can’t say whether \(train.name) can merge "
                    + "(\(why)) after 2 minutes."))
            }
            return trainMergeChecks(head: head, after: delay)
        }
        clocks.unknownSince = nil
        clocks.unknownReads = 0
        if settings.postMergeWorkflow != nil {
            guard let runs = answers.runs(.baseRuns) else { return missingAnswer() }
            if waitForTrainBaseRuns(runs, head: head, now: now) { return }
        }
        note("Merging \(Self.short(head)) into \(settings.baseBranch) at \(Self.short(comparison.baseCommit)): "
            + MergeQueue.checksSummary(checks, required: settings.requiredChecks) + "; mergeable, not behind")
        mutate(.merge(number: number, head: head, method: .merge), for: .train(.land(head: head, baseTip: comparison.baseCommit)))
    }

    private mutating func waitForTrainBaseRuns(_ runs: [GitHub.WorkflowRun], head: String, now: TimeInterval) -> Bool {
        waitForBaseRuns(runs, deferring: [], subject: train?.name ?? "the train", poll: .train(.baseRunWait(head: head)), now: now) { engine in
            engine.trainMergeChecks(head: head)
        }
    }

    // MARK: Landed: each pull request must read merged

    /// The train's pull request merged at the train's own head by someone
    /// else, or by GitHub's auto-merge a person armed: checked as the
    /// queue's own merge is, then landed.
    private mutating func landedOutside(_ pullRequest: MergeQueue.PullRequestSnapshot, now: TimeInterval) -> Bool {
        guard let train, pullRequest.state == .merged, pullRequest.headOid == train.head else { return false }
        note("\(train.name) was merged on GitHub at its head")
        self.train?.step = .closed
        clocks.step = now
        confirmLanding(pullRequest, head: train.head, baseTip: train.base, result: .sent, now: now)
        return true
    }

    /// The train lands as a merge commit of its head on the tip it was
    /// tested on. Once its head is merged, on any tip, its pull requests'
    /// heads are in the base; a squash or a rebase leaves them out.
    private mutating func confirmLanding(
        _ pullRequest: MergeQueue.PullRequestSnapshot, head: String, baseTip: String, result: MergeQueue.MutationResult, now: TimeInterval
    ) {
        let mergesHead = pullRequest.mergeCommitParents.count == 2 && pullRequest.mergeCommitParents[1] == head
        if pullRequest.state == .merged, mergesHead { train?.mergeCommit = pullRequest.mergeCommit }
        confirmMerge(pullRequest, head: head, baseTip: baseTip, result: result, now: now,
                     poll: .train(.landConfirm(head: head, baseTip: baseTip, result: result))) { engine, commit in
            guard mergesHead else {
                return engine.stop(MergeQueue.StopReason(kind: .merge, message: "#\(pullRequest.number) was merged as "
                    + "\(Self.short(commit)), which isn’t a merge commit of its head: a squash or a rebase left the heads of its pull "
                    + "requests out of \(engine.settings.baseBranch).", url: pullRequest.url))
            }
            engine.trainLanded(commit, now: now)
        }
    }

    private mutating func trainLanded(_ commit: String, now: TimeInterval) {
        train?.step = .verifying(commit)
        clocks.step = now
        read([.commit(commit)] + riders.map { .pullRequest(entries[$0].number) }, for: .train(.landed(commit: commit)))
    }

    /// The base now holds the files the train's checks ran on, and GitHub
    /// marks a pull request merged once its head reaches the base: one that
    /// doesn't read merged in time stops the queue loudly.
    private mutating func trainLandedRead(_ answers: [MergeQueue.Read: MergeQueue.ReadResult], commit: String, now: TimeInterval) {
        guard let train, let landed = answers.commit(commit) else { return missingAnswer() }
        current = nil
        guard landed.tree == train.tree else {
            return stop(MergeQueue.StopReason(kind: .merge, message: "\(train.name) landed as \(Self.short(commit)), whose files aren’t "
                + "those its checks ran on: check \(settings.baseBranch) before anything else lands.",
                url: "https://\(settings.gitHubRepository.host)/\(settings.repository)/commit/\(commit)"))
        }
        var open: [Int] = []
        for index in entries.indices where entries[index].step == .inTrain {
            let entry = entries[index]
            guard let pullRequest = answers.pullRequest(entry.number) else { return missingAnswer() }
            switch pullRequest.state {
            case .open where pullRequest.headOid != entry.confirmedHead:
                // Pushed after the last check: the train landed the confirmed head only.
                entries[index].step = .stopped(MergeQueue.StopReason(kind: .changed, message: "#\(entry.number) moved to "
                    + "\(Self.short(pullRequest.headOid)) after \(train.name)’s last check: the train landed "
                    + "\(Self.short(entry.confirmedHead)), and #\(entry.number) stays open with the commits after it.",
                    url: compareURL(entry.confirmedHead, pullRequest.headOid)))
            case .merged:
                guard pullRequest.headOid == entry.confirmedHead else {
                    return stop(MergeQueue.StopReason(kind: .merge, message: "#\(entry.number) reads merged at "
                        + "\(Self.short(pullRequest.headOid)), not at \(Self.short(entry.confirmedHead)), the head \(train.name) merged.",
                        url: pullRequest.url), on: index)
                }
                entries[index].mergeCommit = pullRequest.mergeCommit
                entries[index].step = .done
            case .open:
                open.append(entry.number)
            case .closed:
                return stop(MergeQueue.StopReason(kind: .merge, message: "#\(entry.number) was closed instead of reading merged "
                    + "once \(train.name) landed as \(Self.short(commit)).", url: pullRequest.url), on: index)
            }
        }
        guard open.isEmpty else {
            guard now - clocks.step < MergeQueue.Limits.trainMarkedMerged else {
                // Open on GitHub though their heads landed: theirs is the stop, not a merge.
                let reason = notMarkedMerged(open, commit: commit)
                for index in entries.indices where open.contains(entries[index].number) { entries[index].step = .stopped(reason) }
                return stop(reason)
            }
            return read([.commit(commit)] + open.map { .pullRequest($0) }, after: MergeQueue.Limits.mergeConfirmInterval,
                        for: .train(.landed(commit: commit)))
        }
        note("\(Self.numbers(entries.filter { $0.step == .done }.map(\.number))) read merged")
        mutate(.deleteBranch(name: train.branch), for: .train(.deleteLanded(commit: commit)))
    }

    private mutating func trainPostMerge(_ commit: String, now: TimeInterval) {
        guard settings.postMergeWorkflow != nil else { return finishTrain(now: now) }
        train?.step = .waitingForPostMerge(commit)
        clocks.step = now
        read([.pushRuns(commit: commit)], after: MergeQueue.Limits.firstRunPoll, for: .train(.postMerge(commit: commit)))
    }

    /// Its failed jobs run again on the same commit, after the waits the checks have (`Limits.runnerWaits`) and as many times:
    /// the attempt counts them, whoever sent them. Each new attempt is judged as the first was.
    private mutating func rerunPostMerge(
        _ run: GitHub.WorkflowRun, of train: MergeQueue.Train, commit: String, because reason: String, waited: Bool
    ) {
        let waits = MergeQueue.Limits.runnerWaits
        let neverStarted = "The \(GitHub.workflowLabel(settings.postMergeWorkflow)) of \(train.name) never started"
        guard let wait = waits[safe: run.attempt - 1] else {
            return stop(MergeQueue.StopReason(kind: .postMerge, message: neverStarted + ", and neither did its \(run.attempt - 1) reruns. "
                + reason, url: run.url))
        }
        let minutes = waited ? 0 : Int(wait / 60)
        self.train?.step = .waitingForPostMergeRerun(retry: run.attempt, minutes: minutes)
        if !waited {
            note(neverStarted + " (run \(run.id)). \(reason) Running its failed jobs again "
                + (minutes == 0 ? "now" : "in \(minutes) minutes") + ", try \(run.attempt) of \(waits.count)")
        }
        guard minutes == 0 else {
            return read(outcomeReads(of: run, commit: commit), after: wait, for: .train(.postMergeOutcome(commit: commit, run: run, waited: true)))
        }
        mutate(.rerun(runID: run.id), for: .train(.postMergeRerun(commit: commit, run: run)))
    }

    /// Someone reran the run: that attempt has its whole time.
    private mutating func followPostMerge(_ run: GitHub.WorkflowRun, commit: String, attempt: Int, now: TimeInterval) {
        note("Attempt \(attempt) of run \(run.id) was started on GitHub: waiting for it")
        train?.step = .waitingForPostMerge(commit)
        clocks.step = now
        read([.pushRuns(commit: commit)], for: .train(.postMerge(commit: commit, replaced: run)))
    }

    /// Whatever GitHub answered the rerun, the run's attempts say whether it started; one just sent may take a moment to show.
    private mutating func postMergeRerunRead(
        _ runs: [GitHub.WorkflowRun], of run: GitHub.WorkflowRun, train: MergeQueue.Train, commit: String, answer: MergeQueue.MutationResult,
        now: TimeInterval
    ) {
        guard runs.contains(where: { $0.id == run.id && $0.attempt > run.attempt }) else {
            guard answer == .sent || answer.isUncertain, now - clocks.step < MergeQueue.Limits.postMergeRunAppears else {
                return stop(MergeQueue.StopReason(kind: .postMerge, message: "The \(GitHub.workflowLabel(settings.postMergeWorkflow)) of "
                    + "\(train.name) never started, and Nirux couldn’t rerun it: "
                    + (answer == .sent ? "GitHub shows no new attempt after 5 minutes." : Self.describe(answer)), url: run.url))
            }
            return read([.pushRuns(commit: commit)], after: MergeQueue.Limits.firstRunPoll,
                        for: .train(.postMergeRerunShows(commit: commit, run: run, answer: answer)))
        }
        if answer != .sent { note("The rerun started despite the error") }
        clocks.step = now
        read([.pushRuns(commit: commit)], after: MergeQueue.Limits.runPollInterval, for: .train(.postMerge(commit: commit, replaced: run)))
    }

    private func notMarkedMerged(_ numbers: [Int], commit: String) -> MergeQueue.StopReason {
        let list = Self.numbers(numbers)
        let heads = numbers.count == 1 ? "its head is" : "their heads are"
        return MergeQueue.StopReason(kind: .merge, message: "The train landed on \(settings.baseBranch) as \(Self.short(commit)), "
            + "but GitHub still shows \(list) open \(Int(MergeQueue.Limits.trainMarkedMerged / 60)) minutes later, though \(heads) in "
            + "\(settings.baseBranch). A train relies on "
            + "GitHub marking each pull request merged once its head lands, and that didn’t happen: close \(list) by hand, and "
            + "find out why before starting another train.")
    }

    /// Once the post-merge run is read, the next batch rides.
    private mutating func finishTrain(now: TimeInterval) {
        train?.step = .done
        groups.removeFirst()
        nextTrain(now: now)
    }

    // MARK: Red: the batch splits, a pull request alone leaves

    /// A red train of several pull requests splits in two, its first half
    /// riding first; a pull request alone leaves the train, and the batches
    /// after it still ride. A Start's batch of one stops the queue, unless
    /// others were added for the next train.
    private mutating func redTrain(_ red: MergeQueue.StopReason) {
        guard let train, (groups.first?.count ?? 0) > 1 || !pastTrains.isEmpty || !nextBatch.isEmpty else { return stop(red) }
        if let tree = train.tree, redTrees[tree] == nil { redTrees[tree] = red }
        rideAgain(train, after: red)
    }

    /// The train's pull request closes and its branch goes, then its batch rides again.
    private mutating func rideAgain(_ train: MergeQueue.Train, after reason: MergeQueue.StopReason) {
        guard let number = train.number else { return mutate(.deleteBranch(name: train.branch), for: .train(.leave(red: reason))) }
        note("Closing \(train.name): \(reason.message)")
        self.train?.step = .closing(reason)
        mutate(.closePullRequest(number: number), for: .train(.redClose(reason)))
    }

    /// The batch rides without those the user took back: a train that holds one can't land any more.
    mutating func rideWithoutTakenBack(now: TimeInterval) {
        if let train { return rideAgain(train, after: .takenBack) }
        groups[0].removeAll { entries[$0].isTakenBack }
        for index in riders { entries[index].step = .waiting }
        riders.isEmpty ? batchLeft(now: now) : trainStart(now: now)
    }

    /// Once a red train is closed and its branch gone: several pull requests
    /// ride again in two halves, one alone leaves the train. Those that left
    /// it for a conflict with its riders, or for one of them they hold, ride
    /// again too: that rider may not land. After a yes taken back, the rest
    /// rides again together: nothing says it is red.
    private mutating func ride(after red: MergeQueue.StopReason, now: TimeInterval) {
        let batch = riders
        let failedAlone = (train?.parts.count ?? batch.count) == 1
        if failedAlone, let index = batch.first { drop(index, red) }
        let again = (groups.first ?? []).filter { index in
            guard case .stopped = entries[index].step else { return true }
            return waitsForItsTrain(index)
        }
        for index in again { entries[index].step = .waiting }
        let half = (again.count + 1) / 2
        let halves = batch.count > 1 && red != .takenBack ? [Array(again.prefix(half)), Array(again.dropFirst(half))] : [again]
        groups.replaceSubrange(0...0, with: halves.filter { !$0.isEmpty })
        if halves.count == 2 {
            note("Splitting the batch: \(Self.numbers(halves[0].map { entries[$0].number })) first, then "
                + Self.numbers(halves[1].map { entries[$0].number }))
        }
        nextTrain(now: now)
    }

    /// Out of the train for its riders' sake, it rides again if they do.
    func waitsForItsTrain(_ index: Int) -> Bool {
        guard cadence == .train, groups.first?.contains(index) == true, case .stopped(let reason) = entries[index].step else { return false }
        return reason.kind == .conflict || reason.kind == .dependency
    }

    /// What it may still ask GitHub to merge.
    var toMerge: [MergeQueue.Entry] {
        entries.indices.filter { !entries[$0].step.isOver || waitsForItsTrain($0) }.map { entries[$0] }
    }

    /// A batch all of whose pull requests left: the next batch rides, or the
    /// queue stops on those that left.
    private mutating func batchLeft(now: TimeInterval) {
        guard groups.count > 1 || !nextBatch.isEmpty else { return end() }
        guard let train else {
            groups.removeFirst()
            return nextTrain(now: now)
        }
        mutate(.deleteBranch(name: train.branch), for: .train(.leave(red: nil)))
    }

    /// The next batch's train, on the base's tip as it is now; or the end:
    /// the queue stops on a pull request that left a train.
    private mutating func nextTrain(now: TimeInterval) {
        if groups.isEmpty, !nextBatch.isEmpty {
            groups = [nextBatch]
            nextBatch = []
        }
        guard !groups.isEmpty else { return end() }
        // A train that is over guards no merge any more.
        if var train {
            train.commits = []
            pastTrains.append(train)
        }
        train = nil
        clocks.resetForEntry()
        trainStart(now: now)
    }

    private mutating func end() {
        guard entries.allSatisfy({ $0.step == .done || $0.isTakenBack }) else { return stopOnLeftOut() }
        current = nil
        phase = .finished
        note("Finished: \(entries.filter { $0.step == .done }.count) merged")
    }

    // MARK: Pull requests confirmed while a train runs

    /// The entry of a pull request the queue takes again while it runs: it
    /// waits for a train after this one, or it left one.
    private func again(_ number: Int) -> Int? {
        entries.indices.first { index in
            guard entries[index].number == number else { return false }
            if case .stopped = entries[index].step { return true }
            return entries[index].step == .waiting && groups.first?.contains(index) != true
        }
    }

    /// It rides the train that runs, or it landed: not to confirm again.
    func holds(_ number: Int) -> Bool {
        again(number) == nil && entries.contains { $0.number == number }
    }

    /// Taken back, and the train that holds it is being pushed, or isn't closing yet.
    private func isLeavingTrain(_ number: Int) -> Bool {
        guard isTakenBack(number) else { return false }
        guard let train else { return groups.first?.contains { entries[$0].number == number } == true }
        guard train.parts.contains(where: { $0.number == number }) else { return false }
        if case .closing = train.step { return false }
        return true
    }

    /// Those that waited for a train after the one the queue ended at, and
    /// never rode.
    var notRidden: [Int] {
        (groups.dropFirst().joined() + nextBatch).filter { entries[$0].step == .waiting }.map { entries[$0].number }
    }

    /// Why these can't join the queue as it runs, if they can't.
    func problem(adding confirmed: [MergeQueue.ConfirmedEntry]) -> String? {
        guard cadence == .train else { return "Only a train takes pull requests while it runs." }
        guard phase == .running || phase.isPaused, !groups.isEmpty else {
            return "The train ended before these were added: Cancel, then start a queue with them."
        }
        guard !confirmed.isEmpty else { return "No pull request to add." }
        if let own = confirmed.first(where: { $0.branch.hasPrefix(MergeTrain.branchPrefix) }) {
            return "#\(own.number) is a train’s own pull request."
        }
        let held = confirmed.map(\.number).filter(holds)
        guard held.isEmpty else { return "\(Self.numbers(held)) \(held.count == 1 ? "is" : "are") already in this queue." }
        if let leaving = confirmed.map(\.number).first(where: isLeavingTrain) {
            return "#\(leaving) is still leaving its train: add it again in a moment."
        }
        // A conflict or a red run of its own comes back with the same head; a busy agent doesn't.
        let unfixed = confirmed.filter { entry in
            guard let index = again(entry.number), case .stopped(let reason) = entries[index].step else { return false }
            return entries[index].confirmedHead == entry.head && [.conflict, .checks].contains(reason.kind)
        }
        guard unfixed.isEmpty else {
            return "\(Self.numbers(unfixed.map(\.number))) left a train at \(unfixed.count == 1 ? "this head" : "these heads"): "
                + "push a fix, then queue \(unfixed.count == 1 ? "it" : "them") again."
        }
        return MergeQueue.ConfirmedEntry.problem(in: confirmed)
    }

    /// They ride after every batch still to ride, as one batch, on the
    /// base's tip as it is then. One that waits already takes the head just
    /// confirmed; one that left a train rides again. The train and its batch
    /// stay as they are.
    mutating func add(_ confirmed: [MergeQueue.ConfirmedEntry], by author: MergeQueue.NextList.Author) {
        guard problem(adding: confirmed) == nil else { return }
        var added: [Int] = []
        var moved: [Int] = []
        for entry in confirmed {
            guard let index = again(entry.number) else {
                nextBatch.append(entries.count)
                entries.append(MergeQueue.Entry(entry))
                added.append(entry.number)
                continue
            }
            let left = if case .stopped = entries[index].step { true } else { false }
            guard left || entries[index].confirmedHead != entry.head else { continue }
            if left {
                groups = groups.map { $0.filter { $0 != index } }
                nextBatch.append(index)
                added.append(entry.number)
            } else {
                moved.append(entry.number)
            }
            entries[index] = MergeQueue.Entry(entry)
        }
        addedByLead = addedByLead || (author != .user && !(added.isEmpty && moved.isEmpty))
        let who = switch author {
        case .user: ""
        case .lead: ", by Lead"
        case .task: added.count + moved.count == 1 ? ", by its task" : ", by their tasks"
        }
        if !added.isEmpty { note("Added \(Self.numbers(added)) for the train after this one\(who)") }
        if !moved.isEmpty { note("Confirmed \(Self.numbers(moved)) again at \(moved.count == 1 ? "its" : "their") new head\(who)") }
    }

    /// A pull request to merge, under the message GitHub gives its merge.
    private func rider(_ entry: MergeQueue.Entry) -> MergeQueue.CompositionRequest.Rider {
        let owner = settings.repository.prefix { $0 != "/" }
        return .init(number: entry.number, head: entry.confirmedHead,
                     message: "Merge pull request #\(entry.number) from \(owner)/\(entry.branch)")
    }

    /// A trial of the added batch on the commit of the train that runs, in
    /// the order its train is composed in: none before that train is
    /// published, or with nothing added.
    var forecastRequest: MergeQueue.CompositionRequest? {
        guard let head = train?.parts.last?.commit, !nextBatch.isEmpty else { return nil }
        let (order, first) = waitedFirst(nextBatch)
        let next = order.map { entries[$0] }
        return MergeQueue.CompositionRequest(
            base: head, riders: next.map(rider), waited: first,
            open: Dictionary(next.map { ($0.number, $0.confirmedHead) }, uniquingKeysWith: { first, _ in first }),
            identity: MergeQueue.Identity(name: "Nirux forecast", email: "forecast@nirux.invalid"), isForecast: true
        )
    }

    // MARK: Answers

    mutating func trainObserved(_ answers: [MergeQueue.Read: MergeQueue.ReadResult], _ step: TrainPurpose, now: TimeInterval) {
        switch step {
        case .preflight: return trainPreflightRead(answers, now: now)
        case .base: return trainBaseRead(answers)
        case .compose(let request):
            guard case .composition(let answer)? = answers[.composition(request)] else { return missingAnswer() }
            return composed(answer, now: now)
        case .unclearPush(let head, let result):
            guard case .branch(let tip)? = answers[.branch(trainBranch)] else { return missingAnswer() }
            // Where the branch is never says who created it: without git's word, it isn't the train's to open or delete.
            let push = "its push at \(Self.short(head)) answered: \(Self.describe(result))"
            let found: String
            switch tip {
            case head?:
                found = "The train’s branch \(trainBranch) is on GitHub at that commit, but \(push). Nothing says this queue created "
                    + "it, so it is left as it is: delete it if nothing else uses it."
            case let other?:
                found = "The train’s branch \(trainBranch) is at \(Self.short(other)), which this queue didn’t push (\(push)). "
                    + "It is left as it is."
            case nil:
                found = "GitHub doesn’t show the train’s branch \(trainBranch): \(push). If it appears there, nothing uses it: "
                    + "delete it."
            }
            return stop(MergeQueue.StopReason(kind: .train, message: found))
        case .openedWhileStopping(let message):
            guard case .pullRequests(let found)? = answers[.pullRequests(head: trainBranch)] else { return missingAnswer() }
            let base = settings.baseBranch
            guard let opened = found.first(where: { $0.isOpen && $0.baseRefName == base })?.number else {
                // A pull request just opened may take a moment to show.
                guard now - clocks.step >= MergeQueue.Limits.mergeConfirm else {
                    return read([.pullRequests(head: trainBranch)], after: MergeQueue.Limits.mergeConfirmInterval,
                                for: .train(.openedWhileStopping(message: message)))
                }
                return stop(MergeQueue.StopReason(kind: .user, message: message))
            }
            train?.number = opened
            return stop(MergeQueue.StopReason(kind: .user, message: message))
        default: break
        }
        guard let train else { return missingAnswer() }
        switch step {
        case .opened(let result):
            guard case .pullRequests(let found)? = answers[.pullRequests(head: train.branch)] else { return missingAnswer() }
            guard let pullRequest = found.first(where: { $0.isOpen && $0.baseRefName == settings.baseBranch }) else {
                // A pull request just opened may take a moment to show.
                if result == .sent || result.isUncertain, now - clocks.step < MergeQueue.Limits.mergeConfirm {
                    return read([.pullRequests(head: train.branch)], after: MergeQueue.Limits.mergeConfirmInterval,
                                for: .train(.opened(result)))
                }
                return stop(MergeQueue.StopReason(kind: .train, message: "GitHub didn’t open the train’s pull request from "
                    + "\(train.branch): \(Self.describe(result))."))
            }
            self.train?.number = pullRequest.number
            if let problem = trainProblem(pullRequest) { return stop(problem) }
            guard pullRequest.headOid == train.head else { return stop(trainMoved(to: pullRequest.headOid)) }
            self.train?.step = .waitingForChecks
            note("Opened for \(Self.numbers(riders.map { entries[$0].number }))")
            clocks.step = now
            waitForTrainChecks(head: train.head)
        case .checks(let head):
            guard let number = train.number, let pullRequest = answers.pullRequest(number), let checks = answers.checks(head) else {
                return missingAnswer()
            }
            if landedOutside(pullRequest, now: now) { return }
            if let problem = trainProblem(pullRequest) { return stop(problem) }
            guard pullRequest.headOid == head else { return stop(trainMoved(to: pullRequest.headOid)) }
            // A push to a pull request of the batch makes the run moot: stop now, not at the merge.
            for index in riders {
                guard let rider = answers.pullRequest(entries[index].number) else { return missingAnswer() }
                if let problem = problem(with: rider) { return stop(problem, on: index) }
                guard rider.headOid == entries[index].confirmedHead else {
                    return stop(changed(index: index, head: rider.headOid), on: index)
                }
            }
            if let comparison = answers.comparison(base: settings.baseBranch, head: head) {
                guard let comparison else { return cannotCompare(head) }
                if let moved = baseMoved(comparison, url: pullRequest.url) { return stop(moved) }
            }
            decideOnTrain(checks, head: head, now: now)
        case .runners(let head):
            guard let (asked, value) = answers.first, case .jobs(let ids) = asked, case .jobs(let jobs) = value else { return missingAnswer() }
            for id in ids { clocks.gotNoRunner[id] = jobs[id]?.gotNoRunner ?? false }
            waitForTrainChecks(head: head)
        case .mergeChecks(let head):
            trainMergeChecksRead(answers, head: head, now: now)
        case .triage(let head, let runID, let replaced, let red, let retried):
            guard let (asked, value) = answers.first, case .triage(let answer) = value, case .triage(_, let number, let names) = asked
            else { return missingAnswer() }
            switch answer {
            case .verdict(let verdict):
                guard let reason = verdict.flakyReason else {
                    return redTrain(red.appending(verdict == .real ? " The CI triage found a real failure."
                        : " The CI triage read the run and couldn’t tell it from a flake."))
                }
                rerun(runID, because: "is likely flaky (\(reason))", head: head, replaced: replaced)
            case .unread(let why) where !retried:
                note("The CI triage didn’t read run \(runID) (\(why)): asking once more")
                read([.triage(run: runID, pullRequest: number, checks: names)], after: MergeQueue.Limits.pollInterval,
                     for: .train(.triage(head: head, runID: runID, replaced: replaced, red: red, retried: true)))
            case .unread(let why):
                redTrain(red.appending(" The CI triage didn’t read run \(runID) (\(why)), so it wasn’t rerun."))
            case .off:
                redTrain(red.appending(" The CI triage is off, so it wasn’t rerun."))
            }
        case .rerunCheck(let head, let replaced, let message):
            guard let checks = answers.checks(head) else { return missingAnswer() }
            let latest = Set(MergeQueue.latestRuns(checks.runs).map(\.id))
            guard replaced.contains(where: { !latest.contains($0) }) else {
                // Jobs that never got a runner didn't fail: their train stays, to resume.
                let red = MergeQueue.judge(checks, required: settings.requiredChecks, replaced: [])
                let starved = !red.failed.isEmpty && red.failedStatuses.isEmpty && red.failed.allSatisfy { clocks.gotNoRunner[$0.id] == true }
                return stop(MergeQueue.StopReason(kind: starved ? .runner : .checks, message: "Nirux couldn’t rerun the failed checks of "
                    + "\(train.name): \(message)" + (starved ? " Nothing failed." : "")))
            }
            note("The rerun started despite the error")
            rerunStarted(head: head, replaced: replaced, now: now)
        case .baseRunWait(let head):
            guard let runs = answers.runs(.baseRuns) else { return missingAnswer() }
            if !waitForTrainBaseRuns(runs, head: head, now: now) { trainMergeChecks(head: head) }
        case .landConfirm(let head, let baseTip, let result):
            guard let number = train.number, let pullRequest = answers.pullRequest(number) else { return missingAnswer() }
            confirmLanding(pullRequest, head: head, baseTip: baseTip, result: result, now: now)
        case .landed(let commit):
            trainLandedRead(answers, commit: commit, now: now)
        case .postMerge(let commit, let replaced):
            guard let runs = answers.runs(.pushRuns(commit: commit)) else { return missingAnswer() }
            postMergeRead(runs, commit: commit, subject: train.name, replaced: replaced, now: now,
                          poll: .train(.postMerge(commit: commit, replaced: replaced)),
                          outcome: { .train(.postMergeOutcome(commit: commit, run: $0)) }) { engine in engine.finishTrain(now: now) }
        case .postMergeOutcome(let commit, let run, let waited):
            guard let runs = answers.runs(.baseRuns),
                  let comparison = answers.comparison(base: commit, head: settings.baseBranch)
            else { return missingAnswer() }
            if case .neverRan(let latest, let reason)? = answers[.neverRan(run: run.id, attempt: run.attempt)] {
                if latest > run.attempt { return followPostMerge(run, commit: commit, attempt: latest, now: now) }
                // A later run on the base would be cancelled by the rerun, or is what matters now.
                if let reason, !Self.hasMoved(comparison), runs.allSatisfy({ $0.id <= run.id }) {
                    return rerunPostMerge(run, of: train, commit: commit, because: reason, waited: waited)
                }
            }
            postMergeFailed(run, commit: commit, baseRuns: runs, comparison: comparison, subject: train.name)
        case .postMergeRerunShows(let commit, let run, let answer):
            guard let runs = answers.runs(.pushRuns(commit: commit)) else { return missingAnswer() }
            postMergeRerunRead(runs, of: run, train: train, commit: commit, answer: answer, now: now)
        case .preflight, .base, .compose, .publish, .unclearPush, .openedWhileStopping, .open, .land, .close, .redClose, .leave,
             .deleteLanded, .cleanup, .rerun, .postMergeRerun:
            missingAnswer()
        }
    }

    /// Whatever GitHub answered a train's call, a read says what it did.
    mutating func trainMutated(_ result: MergeQueue.MutationResult, _ step: TrainPurpose, now: TimeInterval) {
        if case .publish(let composition) = step {
            clocks.step = now
            switch result {
            case .sent:
                return published(composition)
            case .refused(_, let message):
                // Not this queue's branch: left as it is.
                return stop(MergeQueue.StopReason(kind: .train, message: "git didn’t create the train’s branch \(trainBranch): \(message)."))
            case .uncertain, .rateLimited, .dryRun, .withheld:
                return read([.branch(trainBranch)], for: .train(.unclearPush(head: composition.head, result: result)))
            }
        }
        guard let train else { return missingAnswer() }
        switch step {
        case .cleanup(let reason):
            if result == .sent { self.train?.step = .closed }
            stop(reason.appending(result == .sent ? " Nirux deleted the train’s branch \(train.branch)."
                : " Nirux couldn’t delete the train’s branch \(train.branch): \(Self.describe(result))."))
        case .deleteLanded(let commit):
            if result != .sent { note("Nirux couldn’t delete the train’s branch \(train.branch): \(Self.describe(result))") }
            trainPostMerge(commit, now: now)
        case .open:
            clocks.step = now
            read([.pullRequests(head: train.branch)], for: .train(.opened(result)))
        case .redClose(let red):
            guard result == .sent else {
                let why = red == .takenBack ? MergeQueue.StopReason(kind: .train, message: "The user said no to a pull request "
                    + "\(train.name) holds.") : red
                return stop(why.appending(" Nirux couldn’t close \(train.name): \(Self.describe(result))."))
            }
            self.train?.step = .closed
            mutate(.deleteBranch(name: train.branch), for: .train(.leave(red: red)))
        case .leave(let red):
            if result == .sent {
                self.train?.step = .closed
            } else {
                note("Nirux couldn’t delete the train’s branch \(train.branch): \(Self.describe(result))")
            }
            guard phase != .stopping else { return stop(MergeQueue.StopReason(kind: .user, message: stopMessage)) }
            guard let red else {
                groups.removeFirst()
                return nextTrain(now: now)
            }
            ride(after: red, now: now)
        case .close(let reason):
            guard let number = train.number else { return missingAnswer() }
            if result == .sent { self.train?.step = .closed }
            stop(reason.appending(result == .sent ? " Nirux closed train #\(number)."
                : " Nirux couldn’t close train #\(number): \(Self.describe(result))."))
        case .rerun(let head, _, let replaced):
            guard result == .sent else {
                // It may have started all the same: the checks say.
                return read([.checks(head)], after: result.isUncertain ? MergeQueue.Limits.pollInterval : 0,
                            for: .train(.rerunCheck(head: head, replaced: replaced, message: Self.describe(result))))
            }
            rerunStarted(head: head, replaced: replaced, now: now)
        case .postMergeRerun(let commit, let run):
            clocks.step = now
            read([.pushRuns(commit: commit)], after: result == .sent || result.isUncertain ? MergeQueue.Limits.firstRunPoll : 0,
                 for: .train(.postMergeRerunShows(commit: commit, run: run, answer: result)))
        case .land(let head, let baseTip):
            guard let number = train.number else { return missingAnswer() }
            clocks.step = now
            read([.pullRequest(number)], for: .train(.landConfirm(head: head, baseTip: baseTip, result: result)))
        default:
            missingAnswer()
        }
    }

    /// "#12, #14".
    static func numbers(_ numbers: [Int]) -> String {
        numbers.map { "#\($0)" }.joined(separator: ", ")
    }
}
