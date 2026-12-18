import Foundation

extension MergeQueue {
    enum Cadence: String, CaseIterable, Codable, Equatable, Sendable {
        case standard, batchPostMerge, expressDisjoint, train

        var toolArgument: String {
            switch self {
            case .standard: "standard"
            case .batchPostMerge: "batch_post_merge"
            case .expressDisjoint: "express_disjoint"
            case .train: "train"
            }
        }

        var title: String {
            switch self {
            case .standard: "Standard"
            case .batchPostMerge: "Batch post-merge"
            case .expressDisjoint: "Express disjoint"
            case .train: "Train"
            }
        }
    }

    /// A pull request's own head as a queue of `cadence` judges it: a
    /// train's rider needs none of the required checks, which the train
    /// runs on its code, only none red.
    static func candidateVerdict(_ checks: CommitChecks, settings: BoardConfig.QueueSettings, cadence: Cadence) -> ChecksVerdict {
        judge(checks, required: cadence == .train ? [] : settings.requiredChecks)
    }

    static func strictCandidateRefusal(
        for candidates: [ConfirmationReading.Candidate], settings: BoardConfig.QueueSettings, cadence: Cadence
    ) -> String? {
        let requireDisjoint = cadence == .expressDisjoint
        if requireDisjoint && candidates.count < 2 { return "Express needs at least two pull requests." }
        var owners: [String: Int] = [:]
        for candidate in candidates {
            let number = candidate.number
            guard let pr = candidate.pullRequest, pr.mergeable == "MERGEABLE" else {
                return "GitHub hasn’t confirmed that #\(number) is mergeable."
            }
            guard let checks = candidate.checks else { return "The checks for #\(number) are unknown." }
            if let reason = candidateVerdict(checks, settings: settings, cadence: cadence).refusal(number: number) { return reason }
            guard let details = candidate.details, details.head == pr.headOid, details.baseBranch == settings.baseBranch else {
                return "The changed files for the confirmed head of #\(number) are unknown."
            }
            guard !details.hasMoreFiles, cadence == .train || details.files.count <= PullRequestDetails.maxFiles else {
                return "#\(number) changes more than \(PullRequestDetails.maxFiles) files."
            }
            guard details.allPathsKnown else { return "GitHub didn’t identify every changed path for #\(number)." }
            var paths = details.paths
            if cadence == .train {
                guard (1...PullRequestDetails.trainLimit).contains(details.files.count), details.changedFiles == details.files.count,
                      details.number == number, pr.number == number, let base = pr.diffBase, details.diffBase == base,
                      let tip = pr.baseTip, details.baseTip == tip, tip == candidates.first?.pullRequest?.baseTip,
                      case .some(.some(let comparison)) = candidate.comparison, comparison.baseCommit == tip else {
                    return "The changed files for the confirmed base of #\(number) are unknown."
                }
                if base != tip {
                    guard let diff = comparison.diff, diff.head == pr.headOid else {
                        return "GitHub didn’t identify every changed path against \(settings.baseBranch) for #\(number)."
                    }
                    paths += diff.paths
                }
            }
            for path in paths {
                let key = path.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                    .precomposedStringWithCanonicalMapping
                if isWorkflow(key) { return "#\(number) changes \(path)." }
                guard requireDisjoint else { continue }
                if let owner = owners[key], owner != number { return "PR #\(owner) and #\(number) both touch \(path)." }
                owners[key] = number
            }
        }
        return nil
    }
}

extension MergeQueue.ChecksVerdict {
    func refusal(number: Int) -> String? {
        if !allRequiredGreen { return "Required checks for #\(number) aren’t all green." }
        if !otherFailures.isEmpty { return "Red checks for #\(number): \(otherFailures.joined(separator: ", "))." }
        return nil
    }
}
