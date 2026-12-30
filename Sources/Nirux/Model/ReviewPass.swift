import Foundation

/// A review pass the sidebar tracks per workspace (docs/design/review-badges.md).
enum ReviewPass: String, Codable, CaseIterable {
    case codeReview, premortem, codeStyleReview, adversarial

    var badge: String {
        switch self {
        case .codeReview: "CR"
        case .premortem: "PM"
        case .codeStyleReview: "CS"
        case .adversarial: "ADV"
        }
    }

    var displayName: String {
        switch self {
        case .codeReview: "Code review"
        case .premortem: "Premortem"
        case .codeStyleReview: "Code style review"
        case .adversarial: "Adversarial review"
        }
    }

    /// The passes a submitted prompt runs: the `/command` it starts with,
    /// and an adversarial review when it says "advers…" anywhere, however
    /// the rest of the word is spelled. Only the result leaves the hook
    /// receiver, never the prompt.
    static func passes(inPrompt prompt: String) -> [ReviewPass]? {
        var passes: [ReviewPass] = []
        let trimmed = prompt.drop { $0.isWhitespace }
        if trimmed.hasPrefix("/"),
           let pass = command(String(trimmed.dropFirst().prefix { !$0.isWhitespace })) {
            passes.append(pass)
        }
        if mentionsAdversarial(prompt) {
            passes.append(.adversarial)
        }
        return passes.isEmpty ? nil : passes
    }

    /// The passes a skill (Claude's `Skill` tool) runs.
    static func passes(inSkill skill: String) -> [ReviewPass]? {
        if let pass = command(skill) { return [pass] }
        return mentionsAdversarial(skill) ? [.adversarial] : nil
    }

    private static func mentionsAdversarial(_ text: String) -> Bool {
        text.range(of: "advers", options: .caseInsensitive) != nil
    }

    /// By the command's own name, the last `:` segment: a plugin's
    /// `plugin:code-review` counts.
    static func command(_ name: String) -> ReviewPass? {
        switch name.split(separator: ":").last?.lowercased() {
        case "code-review": .codeReview
        case "premortem": .premortem
        case "code-style-review": .codeStyleReview
        default: nil
        }
    }
}

/// A pass running now, in one column (`WorkspaceState.noteReviewPasses`).
struct RunningPass: Equatable {
    let pass: ReviewPass
    let column: UUID
    /// The process that sent its event: once the process table no longer
    /// has it, it exited (crashed or quit; a Ctrl-Z leaves it there).
    var emitter: ProcessInstance?
    /// Its main turn ended while the Stop listed subagents at work (their
    /// ids): it runs until each is gone, by its SubagentStop or a later Stop
    /// there that no longer lists it. Nil while its main turn goes on.
    var waitingOn: Set<String>?
}

/// A pass's latest run in a workspace: its HEAD when the pass started.
struct ReviewRun: Codable, Hashable {
    let head: String
    let at: TimeInterval
    /// The branch it was recorded on, read in the agent's own directory;
    /// nil on a detached HEAD, and for a run recorded before Nirux kept it.
    var branch: String?
    /// The subagents that ran the pass here, this run's or an earlier one's,
    /// each with the head it started on.
    var forks: [String: String]?
    /// The subagents those started in the background, each with its reviewer,
    /// which only waits while one works.
    var helpers: [String: String]?
    /// The heads one of them read to its end, or the Lead's own review did.
    var finishedHeads: Set<String>?

    /// It counts for a pull request whose head branch is `branch`:
    /// recorded on that branch, in whatever workspace it ran (the Lead's
    /// rule, 2026-11-14). It holds through a review before the first
    /// commit, a rebase, an amend, a base not fetched; a branch name reused
    /// after its pull request merged is the one case it misses.
    func counts(onBranch branch: String?) -> Bool {
        branch != nil && self.branch == branch
    }
}

/// What a workspace card shows: each pass's latest run, read against the
/// current HEAD. A run is fresh only on that HEAD.
struct ReviewBadges: Hashable {
    let runs: [ReviewPass: ReviewRun]
    let head: String?
    /// The branch they are read for (the Board's line's): only the runs
    /// recorded on it count (`counted`).
    var branch: String?

    /// The runs that count for `branch` (`ReviewRun.counts(onBranch:)`).
    var counted: [ReviewPass: ReviewRun] {
        runs.filter { $0.value.counts(onBranch: branch) }
    }

    func isFresh(_ pass: ReviewPass) -> Bool {
        guard let head, let run = runs[pass] else { return false }
        return run.head == head
    }
}
