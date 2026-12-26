import Foundation

/// Stretches of time, in order, the ones that overlap merged.
struct Spans {
    let ranges: [Range<TimeInterval>]

    init(_ ranges: [Range<TimeInterval>]) {
        self.ranges = ranges.filter { !$0.isEmpty }.sorted { $0.lowerBound < $1.lowerBound }.reduce(into: []) { merged, range in
            guard let last = merged.last, range.lowerBound <= last.upperBound else { return merged.append(range) }
            merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
        }
    }

    var length: TimeInterval { ranges.reduce(0) { $0 + $1.upperBound - $1.lowerBound } }

    func overlap(_ other: Spans) -> TimeInterval {
        ranges.reduce(0) { total, range in
            other.ranges.reduce(total) { $0 + max(0, min(range.upperBound, $1.upperBound) - max(range.lowerBound, $1.lowerBound)) }
        }
    }
}
