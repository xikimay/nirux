import Foundation
import NiruxCore

// MARK: - What lets a merge through (docs/design/agreements.md, "The gate"; Specs/Agreements/Gate.tla)

extension NiruxShellView {
    /// Every merge Nirux asks GitHub for passes here, all those of one call or none. What allows each is found, used and
    /// written in this one step: no word of the user's comes in between.
    func passMerges(_ parts: [MergeQueue.MergePart], in key: MergeQueueKey) -> MergeQueue.Withheld? {
        let rights = mergeRights(inSpace: key.projectID)
        var withheld = MergeQueue.Withheld(), bySetting: Set<Int> = [], problems: [String] = []
        for part in parts {
            let refusal = Result { try mergeRefusedAt(part.number, in: key) }
            if let agreedAt = mergeAsks.yeses.agreedAt(part, in: key), (try? refusal.get()) ?? 0 <= agreedAt { continue }
            switch (refusal, part.pass) {
            case (.success(.some), _): withheld.refused.insert(part.number)
            case (.failure(let problem), .rights): problems.append(Self.unreadRefusals(problem))
            case (_, .rights(let needed)) where needed.isSubset(of: rights): bySetting.insert(part.number)
            case (_, .rights(let needed)): problems += offRights(needed.subtracting(rights), inSpace: key.projectID)
            case (_, .yes), (_, nil): problems.append("Your yes to #\(part.number) doesn’t hold any more.")
            }
        }
        if !problems.isEmpty {
            let said = problems.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            withheld.stop = .withheld("Nothing more merges: " + said.joined(separator: " "))
        }
        guard withheld == MergeQueue.Withheld() else {
            tellWithheld(withheld.refused, in: key)
            return withheld
        }
        mergeAsks.yeses.use(parts.map { ($0.number, $0.heads) }, isRefused: false, in: key)
        Self.noteMerges(
            parts, bySetting: bySetting, isRefused: false, awaySince: absenceToTell(), in: key.repository, spaceID: key.projectID
        )
        return nil
    }

    /// GitHub said no: a yes stands again.
    func giveBackMerges(_ parts: [MergeQueue.MergePart], in key: MergeQueueKey) {
        Self.noteMerges(parts, bySetting: [], isRefused: true, in: key.repository, spaceID: key.projectID)
        mergeAsks.yeses.use(parts.map { ($0.number, $0.heads) }, isRefused: true, in: key)
    }

    /// The Lead whose queue it is hears of a stop as of any other (`MergeQueue.leadEndNotice`), and a task of its own.
    private func tellWithheld(_ refused: Set<Int>, in key: MergeQueueKey) {
        guard !refused.isEmpty else { return }
        let names = refused.sorted().map { "#\($0)" }.joined(separator: ", "), them = refused.count == 1 ? "it" : "them"
        showToast("The merge queue leaves out \(names): you said no to \(them)")
        guard let lead = leadMissionParent(inSpace: key.projectID) else { return }
        tellProposer(lead, "The merge queue of \(key.repository.ownerAndName) leaves out \(names): the user said no to \(them). Queue \(them) "
            + "again only if they bring \(them) up, with ask_again: true.")
    }

    static func unreadRefusals(_ problem: any Error) -> String {
        "Nirux can’t tell what you said no to in this space: "
            + ((problem as? AskStore.Problem)?.text ?? problem.localizedDescription) + "."
    }

    private func offRights(_ rights: Set<MergeRight>, inSpace spaceID: String) -> [String] {
        let ended = endedRights(inSpace: spaceID).filter { rights.contains($0.key) }
        let names = MergeRight.allCases.filter { rights.contains($0) && ended[$0] == nil }.map { "“\($0.title)”" }
        let off = names.isEmpty ? [] : [names.joined(separator: " and ") + (names.count == 1 ? " doesn’t count" : " don’t count")
            + " any more in Space Settings › Lead."]
        return off + MergeRight.allCases.compactMap { right in ended[right].map { "“\(right.title)” ended on \(MergeRule.time($0))." } }
    }

    // MARK: The user's no to a pull request

    /// When the user said no to merging it, at any head and in any space, if that is their last word on it. Throws when
    /// this space's asks can't be read.
    func mergeRefusedAt(_ number: Int, in key: MergeQueueKey) throws -> TimeInterval? {
        let others = profiles.map(\.id).filter { $0 != key.projectID }.compactMap { try? askBook(ofSpace: $0) }
        let subject = Self.mergeSubject(key.repository), now = Date().timeIntervalSince1970
        let last = try ([askBook(ofSpace: key.projectID)] + others).compactMap { book in
            book.lastWord(in: subject, at: now) { MergeVersion(line: $0)?.number == number }
        }.max { $0.at < $1.at }
        return last?.isNo == true ? last?.at : nil
    }

    func isMergeRefused(_ number: Int, in key: MergeQueueKey) -> Bool { ((try? mergeRefusedAt(number, in: key)) ?? nil) != nil }

    /// The user agreed to these on no card: no earlier no holds, whatever head it was to.
    func forgetMergeRefusals(of numbers: Set<Int>, in repository: GitHubRepository) {
        let subject = Self.mergeSubject(repository)
        for space in profiles.map(\.id) {
            let lines = (try? askBook(ofSpace: space))?.asks.filter { $0.subject == subject }.flatMap { $0.no ?? [] }
                .filter { line in MergeVersion(line: line).map { numbers.contains($0.number) } == true } ?? []
            if !lines.isEmpty { forgetRefusals(of: lines, in: subject, inSpace: space) }
        }
    }

    /// The user's to answer, and a card can ask: where the space keeps the Start for them, or once they said no.
    func asksUser(about number: Int, in key: MergeQueueKey) -> Bool {
        asksAboutProposals(inSpace: key.projectID) || isMergeRefused(number, in: key)
    }

    // MARK: Resume

    /// A Resume goes on without what the user refused since elsewhere than in this queue.
    func leaveOutRefused(_ controller: MergeQueueController) {
        let entries = controller.saved?.entries.filter { controller.canLeave($0.number) && isMergeRefused($0.number, in: controller.key) } ?? []
        guard !controller.isRunning, !entries.isEmpty else { return }
        controller.takeBack(Set(entries.map(\.number)), agreed: [], at: Set(entries.flatMap(\.heads)), heardBy: [])
    }

    /// The user's Resume is their yes to each pull request it goes on with, as a Start is.
    func agreeToResumed(_ controller: MergeQueueController) {
        let key = controller.key, entries = controller.engine?.toMerge ?? []
        mergeAsks.yeses.note(
            entries.filter { !isAgreed($0, in: key) }.map { MergeVersion(number: $0.number, head: $0.confirmedHead) }, on: nil, by: nil,
            answer: UUID().uuidString, at: Date().timeIntervalSince1970, as: .lent, in: key
        )
        forgetMergeRefusals(of: Set(entries.map(\.number)), in: key.repository)
    }

    private func isAgreed(_ entry: MergeQueue.Entry, in key: MergeQueueKey) -> Bool {
        mergeAsks.yeses.agreedAt(.init(number: entry.number, heads: entry.heads, isAskedByTask: false, pass: .yes), in: key) != nil
    }

    /// Whether the merges of a Resume by `pass` would go through now: a quit forgot the yeses its Start went by.
    func covers(_ pass: MergePass, resuming controller: MergeQueueController) -> Bool {
        guard case .rights(let needed) = pass, !needed.isSubset(of: mergeRights(inSpace: controller.projectID)) else { return true }
        return controller.saved?.entries.allSatisfy { !controller.canLeave($0.number) || isAgreed($0, in: controller.key) } == true
    }

    /// What the Lead's Start or Resume of these goes by, whatever of it counts now.
    static func leadPass(lacksReview: Bool) -> MergePass { .rights(lacksReview ? [.leadStartsQueue, .leadSkipsLocalReview] : [.leadStartsQueue]) }

    func leadResumePass(_ controller: MergeQueueController) -> MergePass {
        let tasks = controller.local.reviewTasks(), required = BoardStages.Rules().requiredReviews
        return Self.leadPass(lacksReview: controller.saved?.entries.contains { entry in
            controller.canLeave(entry.number) && !MergeQueue.missingReviews(branch: entry.branch, tasks: tasks, required: required).isEmpty
        } == true)
    }
}
