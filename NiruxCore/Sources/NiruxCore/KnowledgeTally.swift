import Foundation

/// What a space's bricks came to over 30 days, to judge them by
/// (docs/design/knowledge-bricks.md, "Measure").
public struct KnowledgeTally: Equatable, Sendable {
    public static let window: TimeInterval = 30 * 86_400
    /// What the user says of a fact they just asked to keep is no repeat.
    static let news: TimeInterval = 3_600

    /// Bricks agents may get now.
    public let standing: Int
    /// Tasks at least one reached.
    public let tasks: Int
    /// Times the user said again what one says, once per task and brick.
    public let repeats: Int

    init(standing: Int, tasks: Int, repeats: Int) { (self.standing, self.tasks, self.repeats) = (standing, tasks, repeats) }

    public init(_ loaded: KnowledgeStore.Loaded, uses: [KnowledgeUse], now: TimeInterval, macOS: Int) {
        let recent = uses.filter { now - $0.time < Self.window }
        standing = loaded.bricks.keys.filter { loaded.status(of: $0, now: now, macOS: macOS)?.isServed == true }.count
        tasks = Set(recent.filter { $0.kind == .got }.map(\.task)).count
        repeats = Set(recent.filter { use in
            use.kind == .repeated && loaded.bricks[use.brick]?.validatedAt.map { use.time - $0 > Self.news } == true
        }.map { [$0.brick, $0.task] }).count
    }
}
