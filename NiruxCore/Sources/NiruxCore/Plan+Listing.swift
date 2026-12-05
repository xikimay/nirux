import Foundation

extension Plan {
    /// How the sidebar lists a space's tasks with its plan: the plan's lines in its own order (each feature with its
    /// lines, the to-dos, Lead lines, planned sessions and tasks outside any feature), and the tasks it doesn't hold. The
    /// sidebar lists the tasks outside any feature with those, first.
    public struct Listing: Hashable, Sendable {
        public enum Entry: Hashable, Sendable {
            /// Its lines follow unless it is folded.
            case feature(Line, isFolded: Bool)
            /// A task's row, and its sub-tasks' after it.
            case task(workspaceID: String, inFeature: Bool)
            /// A to-do, a Lead line or a planned session.
            case line(Line, inFeature: Bool)
        }

        /// The plan, in its order.
        public var entries: [Entry] = []
        /// The tasks with no line in the plan, in their own order.
        public var otherTasks: [String] = []
        /// Lead lines outside any feature, for under the Lead's row.
        public var leadLines: [Line] = []
    }

    /// `tasks`: the space's open tasks in the sidebar's order, sub-tasks left out; `shown`: those a folded feature
    /// still lists; `leadLinesApart`: the Lead's lines outside any feature go under its row instead of in their place.
    /// A task with a line takes the line's place, folded or not, so a planned session in a feature lights up where it was
    /// planned (the sidebar lists one outside any with the tasks it doesn't hold); a line whose task isn't listed
    /// (archived, closed) shows nowhere. Lines under a line list after it.
    public func listing(tasks: [String], folded: Set<String>, shown: Set<String> = [], leadLinesApart: Bool = true) -> Listing {
        let listed = Set(tasks)
        var listing = Listing()
        var inPlan = Set<String>()
        for top in lines {
            let inFeature = top.kind == .feature
            let isFolded = inFeature && folded.contains(top.id)
            if inFeature { listing.entries.append(.feature(top, isFolded: isFolded)) }
            for line in (inFeature ? top.descendants : [top] + top.descendants) where Self.listedKinds.contains(line.kind) {
                if let workspaceID = line.workspaceID {
                    guard listed.contains(workspaceID) else { continue }
                    inPlan.insert(workspaceID)
                    if !isFolded || shown.contains(workspaceID) { listing.entries.append(.task(workspaceID: workspaceID, inFeature: inFeature)) }
                } else if leadLinesApart, !inFeature, line.kind == .lead {
                    listing.leadLines.append(line)
                } else if !isFolded {
                    listing.entries.append(.line(line, inFeature: inFeature))
                }
            }
        }
        listing.otherTasks = tasks.filter { !inPlan.contains($0) }
        return listing
    }

    private static let listedKinds: Set<Line.Kind> = [.todo, .lead, .session]
}
