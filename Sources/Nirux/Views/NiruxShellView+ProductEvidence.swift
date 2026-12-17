import Foundation

extension NiruxShellView {
    func productHistory(in space: String) -> [String: [AgentSessionRecord.PullRequest]] {
        let records = sessionLedger.sessions(inSpace: space, matching: .init(pullRequest: .with, includesUnprompted: true))
        return Dictionary(grouping: records.filter { $0.workspaceID != nil }) { $0.workspaceID ?? "" }
            .mapValues { $0.compactMap(\.pullRequest) }
    }

    func readProductEvidence(
        _ tasks: [ProductTask], snapshot: ProductEvidence,
        completion: @escaping @MainActor @Sendable (ProductEvidence.News) -> Void
    ) {
        if let changelogStore, tasks.contains(where: { task in
            task.pullRequests.contains { $0.isMerged && $0.build == nil && changelogStore.carries(pullRequestAt: $0.url) != nil }
        }) { changelogStore.refresh() }
        Self.offMain({ [lookup = mergeWaitLookUp, check = productCheck] in
            snapshot.read(tasks, lookup: lookup, check: check)
        }, then: completion)
    }

    private func productLive(in space: String) -> [String: PRInfo] {
        var live: [String: PRInfo] = [:]
        for workspace in workspaces where workspace.profileID == space && !workspace.isClosing && !workspace.isInactive {
            live[workspace.id] = workspace.prInfo
        }
        return live
    }

    func refreshProductEvidence(at now: Date = Date()) {
        guard now >= nextProductRead, sideEffects.appIsActive() else { return }
        nextProductRead = now.addingTimeInterval(ProductRegisterView.LookUps.interval)
        for profile in profiles where profile.id != productRegister?.space.id {
            let space = profile.id
            guard let store = ProductRegister.Store(spaceID: space), let saved = try? store.load() else { continue }
            let tasks = saved.items.filter { !$0.isClosed && !$0.sessions.isEmpty }
            guard !tasks.isEmpty, productReads.insert(space).inserted else { continue }
            let snapshot = ProductEvidence(live: productLive(in: space), past: productHistory(in: space))
            readProductEvidence(tasks, snapshot: snapshot) { [weak self] news in
                guard let self else { return }
                productReads.remove(space)
                guard productRegister?.space.id != space, profiles.contains(where: { $0.id == space }) else { return }
                let current = ProductEvidence(live: productLive(in: space), past: snapshot.past)
                do {
                    try store.update { register in
                        for task in tasks where task == register.item(task.id) {
                            let reads = current.pulls(task, changelog: changelogStore, news: news)
                            try register.settle(task.id, reads, at: Date())
                        }
                    }
                } catch { NiruxDebugLog.log("Product: \(error.localizedDescription)") }
            }
        }
    }
}
