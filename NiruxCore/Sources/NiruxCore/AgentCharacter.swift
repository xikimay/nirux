import Foundation

/// A kept agent's character: a glass pebble and the colour of the light in
/// it, drawn from the agent's name the day it is kept.
public struct AgentCharacter: Codable, Hashable, Sendable {
    public enum Shape: String, Codable, CaseIterable, Sendable {
        case round, squircle, capsule, pill, triangle, hexagon, drop, diamond, dome, egg, shield, pentagon
    }

    public enum Light: String, Codable, CaseIterable, Sendable {
        case coral, sky, lime, cyan, sand, pink, periwinkle, cream, mint, lilac
    }

    public var shape: Shape
    public var light: Light

    public init(shape: Shape, light: Light) {
        self.shape = shape
        self.light = light
    }

    /// The name's own character, or the nearest after it that `taken` (its
    /// space's others) leaves apart: never one of theirs while one is left,
    /// a shape of its own while one is left, then a light of its own.
    public static func drawn(from name: String, apartFrom taken: [AgentCharacter]) -> AgentCharacter {
        draws(from: name).min { $0.crowd(taken) < $1.crowd(taken) } ?? AgentCharacter(shape: .round, light: .coral)
    }

    /// Another Face: among the name's draws after `shown`, the first that is
    /// none of `taken`, then has neither the shape nor the light of
    /// `shown`, then stands apart from `taken` as `drawn` does, each while
    /// one is left.
    public static func another(than shown: AgentCharacter, from name: String, apartFrom taken: [AgentCharacter]) -> AgentCharacter {
        let all = draws(from: name)
        let next = all.firstIndex(of: shown).map { all.startingAt(UInt64($0 + 1)) } ?? all
        func key(_ character: AgentCharacter) -> (Int, Int, Int, Int, Int) {
            let (isTaken, shapes, lights) = character.crowd(taken)
            return (isTaken, character.shape == shown.shape ? 1 : 0, character.light == shown.light ? 1 : 0, shapes, lights)
        }
        return next.filter { $0 != shown }.min { key($0) < key($1) } ?? shown
    }

    /// Every character, from the name's own on: the same on every launch,
    /// as a name's character must be (FNV-1a).
    private static func draws(from name: String) -> [AgentCharacter] {
        let hash = name.utf8.reduce(0xcbf2_9ce4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
        let shapes = Shape.allCases.startingAt(hash % UInt64(Shape.allCases.count))
        let lights = Light.allCases.startingAt(hash / UInt64(Shape.allCases.count) % UInt64(Light.allCases.count))
        return shapes.flatMap { shape in lights.map { AgentCharacter(shape: shape, light: $0) } }
    }

    /// How much it looks like `taken`: one of them, then their shapes, then their lights.
    private func crowd(_ taken: [AgentCharacter]) -> (Int, Int, Int) {
        (taken.contains(self) ? 1 : 0, taken.count { $0.shape == shape }, taken.count { $0.light == light })
    }
}

private extension Array {
    func startingAt(_ offset: UInt64) -> [Element] { Array(self[Int(offset)...] + self[..<Int(offset)]) }
}
