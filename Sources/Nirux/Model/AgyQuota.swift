import Foundation

struct AgyQuota: Equatable, Sendable {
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
            self.fraction = fraction
            self.resetsAt = resetsAt
            self.isDisabled = isDisabled
        }
    }

    let buckets: [Bucket]
    let reportedAt: TimeInterval

    static func parse(_ data: Data, now: TimeInterval) -> Self? {
        guard let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              envelope["status"] as? String == "SUCCESS", envelope["num_turns"] as? Int == 0,
              let command = envelope["command"] as? [String: Any], command["name"] as? String == "usage",
              let payload = command["data"] as? [String: Any], let groups = payload["groups"] as? [[String: Any]] else { return nil }
        let dates = ISO8601DateFormatter()
        let fractionalDates = ISO8601DateFormatter()
        fractionalDates.formatOptions.insert(.withFractionalSeconds)
        let buckets = groups.flatMap { group -> [Bucket] in
            guard let name = group["name"] as? String, !name.isEmpty,
                  let buckets = group["buckets"] as? [[String: Any]] else { return [] }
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
                let isDisabled = item["disabled"] as? Bool == true
                return Bucket(group: name, window: window, fraction: isDisabled ? nil : fraction,
                              resetsAt: reset.flatMap { $0 > 0 ? $0 : nil }, isDisabled: isDisabled)
            }
        }
        return buckets.isEmpty ? nil : Self(buckets: buckets, reportedAt: now)
    }

    static func supportsHeadlessUsage(_ version: String) -> Bool {
        version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil && version.compare("1.1.11", options: .numeric) != .orderedAscending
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
}
