import Foundation
import NiruxCore

/// Where a machine can clone the repositories this Mac offers, as git and their boards last said.
@MainActor
final class StartRepositories {
    struct Place: Hashable, Sendable {
        let space: String
        let folder: String
    }

    static let interval: TimeInterval = 600

    private var found: [Place: NiruxCloud.StartOffer.Repository] = [:]
    private var read: (places: [Place: [SpaceAnchor]], at: Date)?

    subscript(place: Place) -> NiruxCloud.StartOffer.Repository? { found[place] }

    /// `places` with their spaces' anchors.
    func refresh(_ places: [Place: [SpaceAnchor]], now: Date) async {
        if let read, read.places == places, now.timeIntervalSince(read.at) < Self.interval { return }
        let directory = Persistence.stateDirectory
        found = await withCheckedContinuation { continuation in
            NiruxShellView.offMain({
                places.reduce(into: [:]) { $0[$1.key] = Self.repository(at: $1.key, anchors: $1.value, stateDirectory: directory) }
            }, then: { continuation.resume(returning: $0) })
        }
        read = (places, now)
    }

    /// The branch ⌘N would start from.
    private nonisolated static func repository(
        at place: Place, anchors: [SpaceAnchor], stateDirectory: URL
    ) -> NiruxCloud.StartOffer.Repository? {
        guard let url = try? CloudSnapshot.originURL(in: place.folder) else { return nil }
        let base = NiruxShellView.boardBaseBranch(for: place.folder, spaceID: place.space, anchors: anchors, stateDirectory: stateDirectory)
        return NewTask.resolveTarget(folder: place.folder, baseBranch: base)?.remoteBranch.map { .init(url: url, branch: $0) }
    }
}
