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
        /// The facts of the space that fit what an agent gets as it starts.
        var givenAtStart: Set<String> = []
        /// Its last 30 days.
        var tally: KnowledgeTally?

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
        let (loaded, uses, now) = (store.load(), KnowledgeUse.load(in: store), Date().timeIntervalSince1970)
        var session = KnowledgeSession()
        let facts = KnowledgeDelivery.giveFacts(of: .compile(loaded, now: now, macOS: macOS), to: &session, now: now, macOS: macOS)
        return Bricks(
            loaded: loaded,
            reach: KnowledgeUse.reach(uses).mapValues { .init(tasks: $0.tasks, corrections: $0.corrections) },
            serves: SpaceDefaultsStore.defaults(forSpace: spaceID, stateDirectory: stateDirectory).servesKnowledge,
            now: now, macOS: macOS,
            flags: loaded.state.undismissed(KnowledgeFlag.load(in: store)),
            givenAtStart: Set(facts?.ids ?? []), tally: KnowledgeTally(loaded, uses: uses, now: now, macOS: macOS)
        )
    }
}
