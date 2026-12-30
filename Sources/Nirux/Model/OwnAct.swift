import Foundation
import NiruxCore

/// A task Nirux starts or cleans up, for "What You Agreed To…" (docs/design/agreements.md).
struct OwnAct: Sendable {
    let kind: Agreement.Act.Kind
    let title: String
    /// What else a question may call it.
    let names: [String]
    let workspaceID: String?
    let spaceID: String
    var url: String?
    /// Nil: the user's click.
    let call: Agreement.Call?

    /// Written before the task opens: nothing stops it from here.
    func note() { write(act(.done)) }

    /// Notes it around `work`, which does it, and drops it when `isDone` says
    /// that failed. Off the main thread.
    func noting<Result>(_ work: () -> Result, isDone: (Result) -> Bool) -> Result {
        let begun = act(.underway)
        write(begun)
        let result = work()
        AgreementLog.shared.write([.act(begun.ended(isDone(result) ? .done : .failed))], spaceID: spaceID)
        return result
    }

    private func act(_ state: Agreement.Act.State) -> Agreement.Act {
        Agreement.Act(
            id: UUID().uuidString, kind: kind, title: title, names: names, workspaceID: workspaceID, call: call, url: url,
            at: Date().timeIntervalSince1970, state: state
        )
    }

    private func write(_ act: Agreement.Act) {
        AgreementLog.shared.write((call == nil ? [.note(.init(clickFor: act))] : []) + [.act(act)], spaceID: spaceID)
    }
}

extension OwnAct {
    /// The cleanup of `plan`'s worktree and branch.
    init(cleaningUp plan: WorktreeCleanup.Plan, title: String?, workspaceID: String?, spaceID: String, call: Agreement.Call?) {
        let pullRequest = GitHubRepository(pullRequestURL: plan.pullRequest.url).map { "\($0.ownerAndName)#\(plan.pullRequest.number)" }
        self.init(
            kind: .cleanup, title: title ?? plan.branch, names: [plan.branch] + [pullRequest].compactMap { $0 }, workspaceID: workspaceID,
            spaceID: spaceID, url: plan.pullRequest.url, call: call
        )
    }
}
