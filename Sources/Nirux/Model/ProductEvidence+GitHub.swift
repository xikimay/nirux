import Foundation
import os

extension ProductEvidence {
    /// All Product views and spaces share this allowance. The queue never waits on it.
    struct GitHubReads: Sendable {
        private enum Request: Hashable, Sendable {
            case pull(String)
            case checks(String, String)
        }

        private struct Budget: Sendable {
            static let hourlyLimit = 1000
            static let reserve = 3000

            var resume = Date.distantPast
            var starts: [Date] = []
            var retry: [Request: Date] = [:]

            mutating func admit(_ request: Request, at date: Date) -> Bool {
                guard date >= resume, date >= retry[request, default: .distantPast] else { return false }
                // Bound Product even when GitHub gives a stale balance.
                if let first = starts.first, date.timeIntervalSince(first) >= 3600 {
                    starts.removeAll { date.timeIntervalSince($0) >= 3600 }
                    retry = retry.filter { $0.value > date }
                }
                guard starts.count < Self.hourlyLimit else { return false }
                starts.append(date)
                return true
            }
        }

        private let budget = OSAllocatedUnfairLock(initialState: Budget())
        private let gh: GitHub.CLI.Runner
        private let now: @Sendable () -> Date

        init(gh: @escaping GitHub.CLI.Runner = GitHub.CLI.installed, now: @escaping @Sendable () -> Date = { Date() }) {
            self.gh = gh
            self.now = now
        }

        private func query<Value>(_ request: Request, _ arguments: [String], parse: (Data, Any?) -> Value?) -> Value? {
            let start = now()
            guard budget.withLock({ $0.admit(request, at: start) }) else { return nil }
            let result = gh(.init(arguments))
            let date = now()
            func pause(until end: Date) {
                budget.withLock { $0.resume = max($0.resume, end) }
            }
            func unavailable() -> Value? {
                budget.withLock { $0.retry[request] = date.addingTimeInterval(15 * 60) }
                return nil
            }
            guard case .success(let output) = result else { return unavailable() }
            let json = try? JSONSerialization.jsonObject(with: output.standardOutput) as? [String: Any]
            let limit = GitHub.dig(json, "data", "rateLimit") as? [String: Any]
            let reset = (limit?["resetAt"] as? String).flatMap { try? Date($0, strategy: .iso8601) }
            let retry = reset.map { max($0, date.addingTimeInterval(60)) } ?? date.addingTimeInterval(3600)
            if let remaining = limit?["remaining"] as? Int, remaining <= Budget.reserve { pause(until: retry) }
            if output.status != 0 || (json?["errors"] as? [Any])?.isEmpty == false {
                switch GitHub.CLI.classify(output) {
                case .rateLimited: pause(until: retry)
                case .secondaryRateLimit: pause(until: date.addingTimeInterval(15 * 60))
                default: return unavailable()
                }
                return nil
            }
            guard let value = parse(output.standardOutput, json) else { return unavailable() }
            return value
        }

        func check(_ url: String, _ head: String) -> Tests? {
            guard let key = SessionPullRequests.Key(url), key.repository.host == GitHub.host,
                  let sha = GitHub.objectID(head) else { return nil }
            let arguments = GitHubCLIQueueClient.checksArguments(repository: key.repository.ownerAndName, sha: sha)
            return query(.checks(url, sha), arguments) { data, _ in
                try? MergeQueue.parseChecks(data, sha: sha).map(tests).get()
            }
        }

        func lookup(_ url: String) -> Result<MergeWait.LookedUp?, MergeWait.LookUpFailure> {
            guard let key = SessionPullRequests.Key(url) else { return .success(nil) }
            guard key.repository.host == GitHub.host else { return MergeWait.lookUp(url) }
            let arguments = GitHub.CLI.graphQL("""
            query($owner: String!, $name: String!, $number: Int!) {
              rateLimit { remaining resetAt }
              repository(owner: $owner, name: $name) {
                pullRequest(number: $number) { number state url mergedAt headRefOid }
              }
            }
            """, strings: GitHub.CLI.repositoryVariables(key.repository.ownerAndName), integers: [("number", key.number)])
            let pull: MergeWait.LookedUp? = query(.pull(url), arguments) { _, json in
                try? MergeWait.parseLookUp(GitHub.dig(json, "data", "repository", "pullRequest")).get()
            }
            // Closed PRs can reopen. Give active PRs the faster cadence.
            if pull?.state == .closed {
                let next = now().addingTimeInterval(MergeWait.lookUpInterval)
                budget.withLock { $0.retry[.pull(url)] = next }
            }
            return .success(pull)
        }
    }
}
