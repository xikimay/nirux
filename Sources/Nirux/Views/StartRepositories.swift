import Foundation
import NiruxCore

/// Where a machine can clone the repositories this Mac offers, as git and their boards last said.
@MainActor
final class StartRepositories {
    typealias Repository = NiruxCloud.StartOffer.Repository

    struct Place: Hashable, Sendable {
        let space: String
        let folder: String
    }

    static let interval: TimeInterval = 600

    private var found: [Place: Repository?] = [:]
    private var read: (places: [Place: [SpaceAnchor]], at: Date)?
    private var isReading = false

    /// Nil until git answers, `.some(nil)` when no machine could clone it.
    subscript(place: Place) -> Repository?? { found[place] }

    /// `places` with their spaces' anchors.
    func refresh(_ places: [Place: [SpaceAnchor]], now: Date, changed: @escaping @MainActor @Sendable () -> Void) {
        let isFresh = read.map { $0.places == places && now.timeIntervalSince($0.at) < Self.interval } == true
        guard !isReading, !isFresh else { return }
        read = (places, now)
        isReading = true
        let directory = Persistence.stateDirectory
        NiruxShellView.offMain({
            places.compactMap { place, anchors in
                Self.repository(at: place, anchors: anchors, stateDirectory: directory).map { (place, $0) }
            }
        }, then: { [weak self] answers in
            guard let self else { return }
            isReading = false
            let before = found
            found.merge(answers) { $1 }
            if found != before { changed() }
        })
    }

    /// The branch ⌘N would start from. Nil when git doesn't answer.
    nonisolated static func repository(at place: Place, anchors: [SpaceAnchor], stateDirectory: URL) -> Repository?? {
        let base = NiruxShellView.boardBaseBranch(for: place.folder, spaceID: place.space, anchors: anchors, stateDirectory: stateDirectory)
        guard let target = NewTask.resolveTarget(folder: place.folder, baseBranch: base),
              let remotes = GitCommand.output(["remote"], cwd: place.folder) else { return nil }
        // Why: a machine opens the whole repository, never a folder of it.
        guard target.subdirectory == nil, remotes.split(separator: "\n").contains("origin"),
              let url = try? CloudSnapshot.originURL(in: place.folder) else { return .some(nil) }
        return target.remoteBranch.map { Repository(url: url, branch: $0) }
    }
}
