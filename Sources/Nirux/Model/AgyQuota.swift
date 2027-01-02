import CryptoKit
import Foundation

struct AgyQuota: Equatable, Sendable {
    enum GroupCapacity: Equatable, Sendable {
        case ready
        case out(resetsAt: TimeInterval?)
        case stale
        case resetNeedsRecheck
        case unknownGroup
        case disabled
    }

    struct Bucket: Equatable, Sendable {
        let group: String
        let window: String
        /// nil: no share could be read, or the window is disabled.
        let fraction: Double?
        let resetsAt: TimeInterval?
        /// Turned off in the plan: it says nothing of its group.
        let isDisabled: Bool

        init(group: String, window: String, fraction: Double?, resetsAt: TimeInterval?, isDisabled: Bool = false) {
            self.group = group
            self.window = window
            self.fraction = isDisabled ? nil : fraction
            self.resetsAt = resetsAt
            self.isDisabled = isDisabled
        }
    }

    let buckets: [Bucket]
    let reportedAt: TimeInterval
    /// Model slugs explicitly listed under each group name, when reported by `agy`.
    var modelsByGroup: [String: [String]] = [:]
    /// Opaque SHA-256 fingerprint of the account string, when reported by `agy`.
    var accountHash: String? = nil

    static func parse(_ data: Data, now: TimeInterval) -> Self? {
        guard let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              envelope["status"] as? String == "SUCCESS", envelope["num_turns"] as? Int == 0,
              let command = envelope["command"] as? [String: Any], command["name"] as? String == "usage",
              let payload = command["data"] as? [String: Any], let groups = payload["groups"] as? [[String: Any]] else { return nil }
        let dates = ISO8601DateFormatter()
        let fractionalDates = ISO8601DateFormatter()
        fractionalDates.formatOptions.insert(.withFractionalSeconds)
        var modelsByGroup: [String: [String]] = [:]
        let buckets = groups.flatMap { group -> [Bucket] in
            guard let name = group["name"] as? String, !name.isEmpty,
                  let buckets = group["buckets"] as? [[String: Any]] else { return [] }
            if let models = group["models"] as? [String] {
                let cleaned = models.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                if !cleaned.isEmpty { modelsByGroup[name] = cleaned }
            }
            return buckets.compactMap { item in
                guard let window = item["window"] as? String, !window.isEmpty else { return nil }
                let reset = (item["reset_time"] as? String).flatMap {
                    (dates.date(from: $0) ?? fractionalDates.date(from: $0))?.timeIntervalSince1970
                }
                let number = item["remaining_fraction"] as? NSNumber
                let fraction = number.flatMap { value -> Double? in
                    guard CFGetTypeID(value) != CFBooleanGetTypeID(), (0...1).contains(value.doubleValue) else { return nil }
                    return value.doubleValue
                }
                return Bucket(group: name, window: window, fraction: fraction, resetsAt: reset.flatMap { $0 > 0 ? $0 : nil },
                              isDisabled: item["disabled"] as? Bool == true)
            }
        }
        let rawAccount = (payload["account"] as? String) ?? (payload["email"] as? String)
            ?? ((payload["account"] as? [String: Any])?["email"] as? String)
        let normalizedAccount = rawAccount?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let accountHash = normalizedAccount.flatMap { value -> String? in
            value.isEmpty ? nil : SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        return buckets.isEmpty ? nil : Self(buckets: buckets, reportedAt: now, modelsByGroup: modelsByGroup, accountHash: accountHash)
    }

    /// Resolves the exact quota group name for a configured destination, failing closed if unverified.
    func verifiedGroup(forModel model: String?, configuredGroup: String?) -> String? {
        let model = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let groupNames = Array(Set(buckets.map(\.group)))
        if let configured = configuredGroup?.trimmingCharacters(in: .whitespacesAndNewlines), !configured.isEmpty {
            guard let exact = groupNames.first(where: { $0.caseInsensitiveCompare(configured) == .orderedSame }) else { return nil }
            if let model, !model.isEmpty, !modelsByGroup.isEmpty {
                // If `agy` explicitly reports model-to-group membership, require it to agree.
                guard let listed = modelsByGroup[exact],
                      listed.contains(where: { $0.caseInsensitiveCompare(model) == .orderedSame }) else { return nil }
            } else if model == nil || model?.isEmpty == true {
                // Require an explicit model identity for Antigravity handoffs.
                return nil
            }
            return exact
        }
        guard let model, !model.isEmpty else { return nil }
        let matches = modelsByGroup.filter { _, models in
            models.contains { $0.caseInsensitiveCompare(model) == .orderedSame }
        }.map(\.key)
        return matches.count == 1 ? matches[0] : nil
    }

    /// Evaluates fresh capacity strictly for `groupName`; another open group never satisfies it.
    func groupCapacity(_ groupName: String, now: TimeInterval) -> GroupCapacity {
        let groupBuckets = buckets.filter { $0.group.caseInsensitiveCompare(groupName) == .orderedSame }
        guard !groupBuckets.isEmpty else { return .unknownGroup }
        guard reportedAt <= now, now - reportedAt <= 2 * AgyQuotaMonitor.interval else { return .stale }
        let active = groupBuckets.filter { !$0.isDisabled }
        guard !active.isEmpty else { return .disabled }
        var hasUnknown = false
        var hasExpired = false
        for bucket in active {
            if let reset = bucket.resetsAt, reset <= now {
                hasExpired = true
                continue
            }
            guard let fraction = bucket.fraction else {
                hasUnknown = true
                continue
            }
            let remainingPercent = fraction * 100
            if remainingPercent <= 0 {
                return .out(resetsAt: bucket.resetsAt)
            }
            if remainingPercent <= Double(100 - ClaudeUsageLimits.nearLimitPercent) {
                return .out(resetsAt: bucket.resetsAt)
            }
        }
        if hasExpired { return .resetNeedsRecheck }
        return hasUnknown ? .stale : .ready
    }

    static func supportsHeadlessUsage(_ version: String) -> Bool {
        version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil && version.compare("1.1.11", options: .numeric) != .orderedAscending
    }

    static func supportsRootConversationHooks(_ version: String) -> Bool {
        version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil && version.compare("1.6.0", options: .numeric) != .orderedAscending
    }

    static func read() -> Self? {
        guard let path = AgentCLILocator.locate().agyPath else { return nil }
        func run(_ arguments: [String]) -> Data? {
            let result = BoundedProcess.run(executableURL: URL(fileURLWithPath: path), arguments: arguments,
                                            currentDirectoryURL: FileManager.default.temporaryDirectory,
                                            environment: ["AGY_CLI_DISABLE_AUTO_UPDATE": "1"], standardInput: Data(),
                                            timeout: 15, maxStandardOutputBytes: 256 << 10)
            return result?.terminationStatus == 0 ? result?.standardOutput : nil
        }
        // Earlier versions could send /usage to a model as a prompt.
        guard let version = run(["--version"]),
              supportsHeadlessUsage(String(decoding: version, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
              let data = run(["-p", "/usage", "--output-format", "json"]) else { return nil }
        return parse(data, now: Date().timeIntervalSince1970)
    }
}

@MainActor
final class AgyQuotaMonitor {
    nonisolated static let interval: TimeInterval = 5 * 60
    private let read: @Sendable () -> AgyQuota?
    private var nextRead: TimeInterval?
    private var reading = false
    private var isEnabled = false
    var onUpdate: ((AgyQuota?) -> Void)?

    init(read: @escaping @Sendable () -> AgyQuota? = AgyQuota.read) { self.read = read }

    /// Driven by the title bar's existing refresh timer.
    func refresh(enabled: Bool, now: TimeInterval) {
        isEnabled = enabled
        guard enabled else {
            nextRead = nil
            return
        }
        guard !reading, now >= (nextRead ?? 0) else { return }
        nextRead = now + Self.interval
        reading = true
        Task { [read] in
            let result = await Task.detached(priority: .utility, operation: read).value
            reading = false
            guard isEnabled else { return }
            if nextRead == nil {
                refresh(enabled: true, now: Date().timeIntervalSince1970)
            } else {
                onUpdate?(result)
            }
        }
    }

    /// Triggers an immediate re-read when enabled (e.g. after a reset time or user Recheck).
    func forceRefresh(now: TimeInterval) {
        guard isEnabled else { return }
        nextRead = nil
        refresh(enabled: true, now: now)
    }
}
