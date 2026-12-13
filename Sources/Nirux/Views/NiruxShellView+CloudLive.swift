import AppKit

@MainActor
final class CloudJournalWatch {
    let token: NiruxCloud.ServiceToken
    let ids: Set<String>
    var reader: Task<Void, Never>?
    var checkAgain: Date?

    init(token: NiruxCloud.ServiceToken, ids: Set<String>) {
        self.token = token
        self.ids = ids
    }

    deinit { reader?.cancel() }
}

extension NiruxShellView {
    typealias OnlineJournal = (id: String, server: URL, client: NiruxCloudClient)

    func reconcileCloudWatches(_ running: [OnlineJournal]) {
        let groups = Dictionary(grouping: running, by: \.server)
        cloudWatches = cloudWatches.filter { groups[$0.key] != nil }
        for (server, tasks) in groups {
            guard let client = tasks.first?.client else { continue }
            let ids = Set(tasks.map(\.id).sorted().prefix(NiruxCloudClient.watchLimit))
            let cursors = ids.reduce(into: [String: Int]()) { $0[$1] = cloudJournalRead[$1]?.seq }
            guard !cursors.isEmpty else {
                cloudWatches[server] = nil
                continue
            }
            if let watch = cloudWatches[server], watch.ids == Set(cursors.keys), watch.token == client.token,
               watch.checkAgain.map({ $0 > sideEffects.wallNow() }) ?? true { continue }
            let watch = CloudJournalWatch(token: client.token, ids: Set(cursors.keys))
            cloudWatches[server] = watch
            let connect = sideEffects.cloudLive
            watch.reader = Task { [weak self, weak watch] in
                do {
                    try await client.watchMac(after: cursors, over: connect) { [weak self, weak watch] in
                        guard let self, let watch, self.cloudWatches[server] === watch else { return }
                        self.cloudLivePending = true
                        self.refreshIfCloudChanged()
                    }
                    watch?.checkAgain = self?.sideEffects.wallNow().addingTimeInterval(300)
                } catch {
                    if let watch, self?.cloudWatches[server] === watch { self?.cloudWatches[server] = nil }
                }
            }
        }
    }

    func refreshIfCloudChanged() {
        guard cloudLivePending, !cloudStatusesRefreshing, !cloudNewsReading else { return }
        cloudLivePending = false
        refreshCloudStatuses()
    }
}
