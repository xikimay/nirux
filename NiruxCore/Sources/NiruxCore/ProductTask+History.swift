import Foundation

extension ProductTask.Event {
    /// Nil for what schema 1 kept without a date.
    public var when: Date? { date == ProductTask.undated ? nil : date }

    /// What happened, for the task's history.
    public var story: String {
        let who = [.user: "You", .lead: "The Lead", .agent: "Its agent", .nirux: "Nirux"][by] ?? by.rawValue
        let what = switch change {
        case .created: "created the task"
        case .brief(let title, _, let criteria): "wrote the brief “\(title)”" + (criteria.isEmpty ? "" : ", \(criteria.count) to prove")
        case .priority(let priority): "set the priority to \(priority.rawValue)"
        case .linked(let url): url.isEmpty ? "unlinked the Linear issue" : "linked \(url)"
        case .after(let tasks): tasks.isEmpty ? "removed its prerequisites" : "set \(tasks.count) to deliver first"
        case .taken: "took the brief"
        case .session(_, let title): "linked the session “\(title)”"
        case .requested(let key): "registered the request \(key)"
        case .reserved(let launch): "requested a session (\(launch.key))"
        case .suggested(let session): "suggested linking “\(session.title)”"
        case .declined: "declined a session link"
        case .associated(let sessions): "linked " + sessions.map(\.title).joined(separator: ", ")
        case .revertedLinks: "undid the session links"
        case .revision(let url, let sha, let tests):
            "\(url) · \(sha.prefix(8)) · " + (tests.isEmpty ? "no checks reported" : tests.map { "\($0.name) \($0.result.rawValue)" }.joined(separator: ", "))
        case .nightly(let url, let build): "found \(url) in build \(build)"
        case .checked(let criterion, let passed, let seen):
            ([(passed ? "checked" : "failed") + " “\(criterion)”", seen.note] + [seen.build, seen.device].filter { !$0.isEmpty })
                .joined(separator: " · ")
        case .pullRequest(let number, _, let standing, _, _): "read #\(number): \(standing == .carried ? "in a nightly" : standing.rawValue)"
        case .again(let criterion): "asks “\(criterion)” again: it was checked before the last merge"
        case .headChanged(let criterion): "asks “\(criterion)” again after a new commit"
        case .delivered(let version): "confirmed the delivery in \(version)"
        case .reopened(let why): "reopened it: \(why)"
        case .dropped(let why): "dropped it: \(why)"
        case .note(let text), .learned(_, let text): "noted: \(text)"
        case .identified(_, let key, _): "read its Linear issue, \(key)"
        }
        return "\(who) \(what)"
    }
}
