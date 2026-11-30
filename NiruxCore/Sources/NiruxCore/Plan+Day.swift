import Foundation

extension Plan {
    public struct Day: Equatable, Sendable {
        public let yesterday: TimeInterval
        public let start: TimeInterval
        public let end: TimeInterval
        fileprivate let historyCutoff: TimeInterval

        public init(at date: Date, calendar: Calendar = .current) {
            let four = DateComponents(hour: 4, minute: 0, second: 0)
            let next = calendar.nextDate(after: date, matching: four, matchingPolicy: .nextTime)!
            let today = calendar.nextDate(after: next, matching: four, matchingPolicy: .nextTime, direction: .backward)!
            end = next.timeIntervalSince1970
            start = today.timeIntervalSince1970
            historyCutoff = calendar.date(byAdding: .day, value: -30, to: today)!.timeIntervalSince1970
            yesterday = calendar.nextDate(after: today, matching: four, matchingPolicy: .nextTime, direction: .backward)!.timeIntervalSince1970
        }
    }

    public struct DayLine: Codable, Hashable, Sendable {
        public let line: Line
        public let feature: String?

        public var title: String { [line.title, feature].compactMap { $0 }.joined(separator: " · ") }
    }

    public struct DayReading: Equatable, Sendable {
        public let day: Day
        public internal(set) var saved: Plan
        public internal(set) var active: Plan
        public internal(set) var yesterday: [DayLine]
        public internal(set) var reason: String?
        public internal(set) var readsAgain = false

        public func morningLines(limit: Int) -> [String] {
            let open = active.dayLines.filter { !$0.line.isChecked && $0.line.origin.at < day.start }
            func section(_ heading: String, _ lines: [DayLine]) -> [String] {
                guard !lines.isEmpty else { return [] }
                let titles = lines.prefix(limit).compactMap { AgentText.clean($0.title, maxLength: 2 * Plan.maxTitleLength) }
                return [heading] + titles.map { "- " + $0 }
                    + (lines.count > limit ? ["… and \(lines.count - limit) more (read_plan)."] : [])
            }
            return section("Done Yesterday", yesterday) + section("Carried over", open)
        }
    }

    private var dayLines: [DayLine] {
        lines.flatMap { top -> [DayLine] in
            let feature = top.kind == .feature ? top.title : nil
            return ([top] + top.descendants).filter { [.todo, .lead, .session].contains($0.kind) }
                .map { DayLine(line: $0, feature: feature) }
        }
    }

    /// A session made from a step keeps its place in the feature. A referenced completion stays addressable
    /// on disk for the waiting session or proposal, even after the sidebar stops showing it.
    fileprivate func rollover(on day: Day) -> (reading: DayReading, history: [Store.HistoryEntry]) {
        let all = lines.flattened
        let awaited = Set(all.lazy.filter { $0.isPlanned && !$0.isChecked }.compactMap(\.after))
        var references = Set(all.compactMap(\.after))
        for proposal in proposals {
            if case .under(let parent) = proposal.place { references.insert(parent) }
            if let after = proposal.line.after { references.insert(after) }
        }

        var yesterday: [DayLine] = []
        var history: [Store.HistoryEntry] = []
        func partition(_ lines: [Line], feature: String?) -> (saved: [Line], active: [Line]) {
            var saved: [Line] = []
            var active: [Line] = []
            for var line in lines {
                if line.kind == .feature {
                    let children = partition(line.children, feature: line.title)
                    line.children = children.saved
                    saved.append(line)
                    line.children = children.active
                    active.append(line)
                    continue
                }
                guard (line.kind == .todo || line.kind == .lead), let checked = line.checkedAt, checked < day.start,
                      line.children.allSatisfy({ child in
                          child.kind == .session || (child.kind == .step && child.children.isEmpty
                              && (child.isChecked || !awaited.contains(child.id)))
                      })
                else {
                    saved.append(line)
                    active.append(line)
                    continue
                }
                let sessions = line.children.filter { $0.kind == .session }
                line.children.removeAll { $0.kind == .session }
                let archivedAt = line.archivedAt ?? day.start
                line.archivedAt = nil
                let entry = DayLine(line: line, feature: feature)
                if checked >= day.yesterday {
                    yesterday.append(entry)
                    saved.append(line)
                } else {
                    history.append(.init(archivedAt: archivedAt, completed: entry))
                    if references.contains(line.id) || line.children.contains(where: { references.contains($0.id) }) {
                        line.archivedAt = archivedAt
                        saved.append(line)
                    }
                }
                saved += sessions
                active += sessions
            }
            return (saved, active)
        }
        let split = partition(lines, feature: nil)
        var saved = self
        saved.lines = split.saved
        var active = self
        active.lines = split.active
        return (DayReading(day: day, saved: saved, active: active, yesterday: yesterday), history)
    }

    public func reading(on day: Day) -> DayReading {
        rollover(on: day).reading
    }
}

extension Plan.Store {
    fileprivate struct HistoryEntry: Codable, Hashable {
        var archivedAt: TimeInterval
        var completed: Plan.DayLine
    }

    public static let historyFileName = "plan-history.jsonl"
    private var historyURL: URL { fileURL.deletingLastPathComponent().appendingPathComponent(Self.historyFileName) }
    private static let historyLimit = 32 * maxFileBytes

    private func historyEntries() throws -> [HistoryEntry] {
        switch RegularFileRead.read(historyURL, maxBytes: Self.historyLimit) {
        case .missing: return []
        case .data(let data):
            let decoder = JSONDecoder()
            return try data.split(separator: UInt8(ascii: "\n")).map { try decoder.decode(HistoryEntry.self, from: $0) }
        default: throw Plan.Problem("Nirux couldn't read plan-history.jsonl.")
        }
    }

    public func history() throws -> [Plan.DayLine] {
        try historyEntries().reversed().map(\.completed)
    }

    /// Save history first. If saving the plan fails, retrying replaces the same completion in history.
    private func keep(_ lines: [HistoryEntry], on day: Plan.Day) throws {
        let previous = try historyEntries()
        let retained = previous.filter { $0.archivedAt > day.historyCutoff }
        guard !lines.isEmpty || previous.count != retained.count else { return }
        let existing = Set(retained.map(\.completed))
        let additions = lines.filter { $0.archivedAt > day.historyCutoff && !existing.contains($0.completed) }
        guard !additions.isEmpty || retained.count != previous.count else { return }
        // A still-referenced line may have changed since a previous archive attempt.
        let replacements = Dictionary(grouping: additions, by: { $0.completed.line.id })
        var entries = retained.filter { entry in
            replacements[entry.completed.line.id]?.contains { $0.completed.line.checkedAt == entry.completed.line.checkedAt } != true
        }
        entries += additions
        let encoder = JSONEncoder()
        var bytes = Data()
        for entry in entries {
            try bytes.append(encoder.encode(entry))
            bytes.append(UInt8(ascii: "\n"))
        }
        guard bytes.count <= Self.historyLimit else { throw Plan.Problem("The plan history is full.") }
        try PrivateFileWrite.write(bytes, to: historyURL)
    }

    public func read(on day: Plan.Day, trimHistory: Bool) -> Plan.DayReading {
        let loaded = load()
        let rollover = loaded.plan.rollover(on: day)
        var result = rollover.reading
        if loaded.readOnlyReason == nil {
            do {
                if loaded.plan != rollover.reading.saved {
                    try update { current in
                        guard current == loaded.plan else { throw Plan.Problem("The day plan changed during rollover.") }
                        if trimHistory || !rollover.history.isEmpty { try keep(rollover.history, on: day) }
                        current = rollover.reading.saved
                    }
                } else if trimHistory || !rollover.history.isEmpty {
                    try keep(rollover.history, on: day)
                }
                return result
            } catch {
                result.reason = "Couldn't update the plan history. " + String(describing: error)
                result.readsAgain = true
            }
        } else {
            result.reason = loaded.readOnlyReason
            result.readsAgain = loaded.readsAgain
        }
        // The archive didn't commit. Keep every original line reachable.
        result.saved = loaded.plan
        result.active = loaded.plan
        result.yesterday = []
        return result
    }
}
