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

    func intersection(_ other: Spans) -> Spans {
        Spans(ranges.flatMap { range in other.ranges.filter(range.overlaps).map(range.clamped) })
    }

    func subtracting(_ other: Spans) -> Spans {
        Spans(ranges.flatMap { range in
            let holes = other.ranges.filter(range.overlaps)
            let starts = [range.lowerBound] + holes.map(\.upperBound)
            let ends = holes.map(\.lowerBound) + [range.upperBound]
            return zip(starts, ends).compactMap { $0 < $1 ? $0..<$1 : nil }
        })
    }
}
