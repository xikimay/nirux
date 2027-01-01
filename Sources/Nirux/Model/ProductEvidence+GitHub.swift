import Foundation
import os

extension ProductEvidence {
    /// All Product views and spaces share this allowance. The queue never waits on it.
    struct GitHubReads: Sendable {
        private struct Budget: Sendable {
            static let hourlyLimit = 1000
            static let reserve = 3000

            var resume = Date.distantPast
            var starts: [Date] = []

            mutating func admit(at date: Date) -> Bool {
                guard date >= resume else { return false }
                // Bound Product even when GitHub gives a stale balance.
                if let first = starts.first, date.timeIntervalSince(first) >= 3600 {
                    starts.removeAll { date.timeIntervalSince($0) >= 3600 }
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

        private func query(_ arguments: [String]) -> Data? {
            let start = now()
            guard budget.withLock({ $0.admit(at: start) }),
                  case .success(let output) = gh(.init(arguments)) else { return nil }
            let json = try? JSONSerialization.jsonObject(with: output.standardOutput) as? [String: Any]
            let limit = GitHub.dig(json, "data", "rateLimit") as? [String: Any]
            let reset = (limit?["resetAt"] as? String).flatMap { try? Date($0, strategy: .iso8601) }
            let date = now()
            func pause(until end: Date) {
                budget.withLock { $0.resume = max($0.resume, end) }
            }
            let retry = reset.flatMap { $0 > date ? $0 : nil } ?? date.addingTimeInterval(3600)
            if let remaining = limit?["remaining"] as? Int, remaining <= Budget.reserve { pause(until: retry) }
            if output.status != 0 || (json?["errors"] as? [Any])?.isEmpty == false {
                switch GitHub.CLI.classify(output) {
                case .rateLimited: pause(until: retry)
                case .secondaryRateLimit: pause(until: date.addingTimeInterval(15 * 60))
                default: break
                }
                return nil
            }
            return output.standardOutput
        }

        func check(_ url: String, _ head: String) -> Tests? {
            guard let key = SessionPullRequests.Key(url), key.repository.host == GitHub.host,
                  let sha = GitHub.objectID(head),
                  let data = query(GitHubCLIQueueClient.checksArguments(repository: key.repository.ownerAndName, sha: sha)),
                  let checks = try? MergeQueue.parseChecks(data, sha: sha).get() else { return nil }
            return tests(checks)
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
            guard let data = query(arguments), let json = try? JSONSerialization.jsonObject(with: data) else { return .success(nil) }
            return MergeWait.parseLookUp(GitHub.dig(json, "data", "repository", "pullRequest"))
        }
    }
}
