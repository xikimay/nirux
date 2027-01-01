import Foundation

// A person writes the promise, checks it and confirms its delivery; the Lead proposes a brief until the user takes
// it; an agent only says what its session learned; Nirux notes the pull requests it reads and asks a check again once
// newer code merged. Nothing else moves a task.
extension ProductTask {
    /// Adds a change to the journal when it is its author's to make and fits the task; one that changes nothing
    /// adds nothing. A refused change leaves the task as it was.
    mutating func record(_ change: Change, by author: Author, at date: Date) throws {
        let change = change.trimmed
        if let refusal = author.refusal(of: change) { throw Problem(refusal) }
        switch change {
        case .created: throw Problem("This task already exists.")
        case .note: break
        case .declined(let session):
            guard suggestions.contains(where: { $0.id == session }) else { return }
            try requireOpen()
        case .learned(let session, _):
            guard sessions.contains(where: { $0.id == session }) else { throw Problem("This session isn’t linked to \(reference).") }
        case .reopened:
            guard isDropped || delivery != nil else { throw Problem("Only a delivered or a dropped task reopens.") }
        default:
            try requireOpen()
            guard author == .user || !isEngaged else { throw Problem("This brief is active. Add a note instead.") }
        }
        switch change {
        case .session, .checked, .delivered: try requireTaken()
        default: break
        }
        switch change {
        case .brief(let title, let detail, let criteria) where (brief.title, brief.detail) == (title, detail) && brief.criteria == criteria: return
        case .priority(brief.priority), .linked(brief.linearURL), .after(prerequisites): return
        case .taken where isTaken: return
        case .session(let id, _) where sessions.contains { $0.id == id }: return
        case .checked(let criterion, _, let seen):
            guard attestations.contains(where: { $0.text == criterion }) else { throw Problem("Add a delivery criterion first.") }
            guard !seen.note.isEmpty else { throw Problem("Record what you observed.") }
        case .delivered(let version):
            guard isProven else { throw Problem("Verify the current brief before delivery.") }
            guard !version.isEmpty else { throw Problem("Enter the release or destination.") }
        case .reopened(let why), .dropped(let why):
            guard !why.isEmpty else { throw Problem("Say why.") }
        case .note(let text), .learned(_, let text):
            guard !text.isEmpty else { throw Problem("Write the note.") }
        default: break
        }
        add(change, by: author, at: date)
    }

    public func requireTaken() throws {
        guard isEngaged else { throw Problem("Take \(reference) first: the Lead proposed it.") }
    }

    func requireOpen() throws {
        guard delivery == nil else { throw Problem("This task has already been delivered.") }
        guard !isDropped else { throw Problem("This task was dropped. Reopen it first.") }
    }

    /// Notes what is read of its sessions' pull requests. Once what Nirux reads for itself holds, a check no later
    /// than the last merge is asked again: it speaks for the code before.
    public mutating func settle(_ found: [Evidence.PullRequest], at date: Date) {
        for read in found {
            let prior = pullRequests.first { $0.url == read.url }
            if prior?.isMerged == true && !read.state.isMerged { continue }
            let known = prior?.sources ?? []
            let track = canUndoLinks && (prior == nil || !known.isEmpty)
            let sources = track ? read.sources.subtracting(known) : []
            if !sources.isEmpty || (prior?.takes(read.state.standing) ?? true) {
                let standing = prior?.standing == .carried ? .carried : read.state.standing
                add(.pullRequest(number: read.number, url: read.url, standing: standing, mergedAt: read.mergedAt,
                                 sources: sources.isEmpty ? nil : sources), by: .nirux, at: date)
            }
            if let sha = read.head, prior?.head != sha || (read.tests != nil && prior?.tests != read.tests) {
                if let head = prior?.head, head != sha, !isClosed {
                    for criterion in attestations where verdict(on: criterion) != nil {
                        add(.headChanged(criterion: criterion.text), by: .nirux, at: date)
                    }
                }
                add(.revision(url: read.url, sha: sha, checks: read.tests ?? []), by: .nirux, at: date)
            }
            if read.head != nil, read.tests != nil, let checked = read.checkedAt,
               read.state.isMerged || read.state == .closed || checkDates[read.url] == nil {
                checkDates[read.url] = checked
            }
            if let build = read.build, read.state == .carried, prior?.build != build {
                add(.nightly(url: read.url, build: build), by: .nirux, at: date)
            }
        }
        guard delivery == nil, !isDropped, isMerged, let lastMerge,
              brief.criteria.allSatisfy({ $0.means == .attestation || holds($0) }) else { return }
        for criterion in attestations where verdicts[criterion.text].map({ $0.date <= lastMerge }) == true {
            add(.again(criterion: criterion.text), by: .nirux, at: date)
        }
    }

    /// Notes the issue its link names, and again when its key changed. A new title changes the address too, and the
    /// old one still opens it.
    mutating func identify(_ issue: LinearIssue, at date: Date) {
        guard LinearLink(issue.url) != nil, self.issue?.id != issue.id || self.issue?.key != issue.identifier else { return }
        add(.identified(id: issue.id, key: issue.identifier, url: issue.url), by: .nirux, at: date)
    }

    var lastMerge: Date? { pullRequests.compactMap(\.mergedAt).max() }
}

extension ProductTask.Author {
    /// Why a change isn't this author's to make.
    fileprivate func refusal(of change: ProductTask.Change) -> String? {
        switch change {
        case .created, .brief, .priority, .linked:
            self == .user || self == .lead ? nil : "An agent proposes a brief through the Lead."
        case .note: self == .user || self == .lead ? nil : "An agent says what its session learned."
        case .learned: self == .agent ? nil : "Only a session’s agent says what it learned."
        case .pullRequest, .again, .headChanged, .identified, .revision, .nightly: "Nirux notes what it reads itself."
        case .suggested, .reserved, .associated, .revertedLinks, .requested: "Use the Product launch or session tools."
        case .checked: self == .user ? nil : "Only a person checks a delivery criterion."
        case .delivered: self == .user ? nil : "Only a person confirms a delivery."
        case .after, .taken, .session, .reopened, .dropped, .declined: self == .user ? nil : "Only the user changes this."
        }
    }
}

extension ProductTask.Change {
    /// What a person or an agent typed, without the blanks around it.
    fileprivate var trimmed: Self {
        func trim(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return switch self {
        case .checked(let criterion, let passed, let seen):
            .checked(criterion: criterion, passed: passed, seen: .init(note: trim(seen.note), build: trim(seen.build), device: trim(seen.device)))
        case .delivered(let version): .delivered(version: trim(version))
        case .reopened(let why): .reopened(why: trim(why))
        case .dropped(let why): .dropped(why: trim(why))
        case .note(let text): .note(text: trim(text))
        case .learned(let session, let text): .learned(session: session, text: trim(text))
        default: self
        }
    }
}
