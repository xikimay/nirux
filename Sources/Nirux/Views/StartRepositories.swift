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

    /// Nil until git answers, `.some(nil)` when no machine could clone it.
    subscript(place: Place) -> Repository?? { found[place] }

    /// `places` with their spaces' anchors.
    func refresh(_ places: [Place: [SpaceAnchor]], now: Date, changed: @escaping @MainActor @Sendable () -> Void) {
        if let read, read.places == places, now.timeIntervalSince(read.at) < Self.interval { return }
        read = (places, now)
        let directory = Persistence.stateDirectory
        NiruxShellView.offMain({
            places.compactMap { place, anchors in
                Self.repository(at: place, anchors: anchors, stateDirectory: directory).map { (place, $0) }
            }
        }, then: { [weak self] answers in
            guard let self else { return }
            let before = found
            found.merge(answers) { $1 }
            if found != before { changed() }
        })
    }

    /// The branch ⌘N would start from. Nil when git doesn't answer.
    nonisolated static func repository(at place: Place, anchors: [SpaceAnchor], stateDirectory: URL) -> Repository?? {
        let base = NiruxShellView.boardBaseBranch(for: place.folder, spaceID: place.space, anchors: anchors, stateDirectory: stateDirectory)
        guard let target = NewTask.resolveTarget(folder: place.folder, baseBranch: base) else { return nil }
        // Why: a machine opens the whole repository, never a folder of it.
        guard target.subdirectory == nil, let branch = target.remoteBranch,
              let url = try? CloudSnapshot.originURL(in: place.folder) else { return .some(nil) }
        return Repository(url: url, branch: branch)
    }
}
