import Foundation

extension SpaceKnowledge {
    /// A space's bricks as read, with what a reader needs beside them.
    struct Bricks: Equatable, Sendable {
        let loaded: KnowledgeStore.Loaded
        /// Per brick: the tasks it reached, those a correction followed.
        let reach: [String: Reach]
        /// The space's switch.
        let serves: Bool
        let now: TimeInterval
        let macOS: Int
        /// What agents flagged, the user's dismissals left out.
        var flags: [KnowledgeFlag] = []

        struct Reach: Equatable, Sendable {
            var tasks = 0
            var corrections = 0
        }

        func status(of id: String) -> BrickStatus? { loaded.status(of: id, now: now, macOS: macOS) }

        /// The first brick of this space `cites` names that agents don't get
        /// now, and why. An id the space doesn't hold (a shared CLAUDE.md, a
        /// proposal) says nothing.
        func flaggedBase(in cites: [String]) -> (id: String, why: String)? {
            for id in cites {
                guard let status = status(of: id), status != .open else { continue }
                return (id, status.title + (status.reason.map { ": \($0)" } ?? ""))
            }
            return nil
        }
    }

    /// Nil when the space can't keep bricks.
    static func bricks(spaceID: String, stateDirectory: URL = Persistence.stateDirectory) -> Bricks? {
        guard let store = store(spaceID: spaceID, stateDirectory: stateDirectory) else { return nil }
        let loaded = store.load()
        return Bricks(
            loaded: loaded,
            reach: KnowledgeUse.reach(KnowledgeUse.load(in: store)).mapValues { .init(tasks: $0.tasks, corrections: $0.corrections) },
            serves: SpaceDefaultsStore.defaults(forSpace: spaceID, stateDirectory: stateDirectory).servesKnowledge,
            now: Date().timeIntervalSince1970, macOS: macOS,
            flags: loaded.state.undismissed(KnowledgeFlag.load(in: store))
        )
    }
}
