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
        // FNV-1a: the same on every launch, as a name's character must be.
        let hash = name.utf8.reduce(0xcbf2_9ce4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
        let shapes = Shape.allCases.startingAt(hash % UInt64(Shape.allCases.count))
        let lights = Light.allCases.startingAt(hash / UInt64(Shape.allCases.count) % UInt64(Light.allCases.count))
        let all = shapes.flatMap { shape in lights.map { AgentCharacter(shape: shape, light: $0) } }
        func crowd(_ character: AgentCharacter) -> (Int, Int, Int) {
            (taken.contains(character) ? 1 : 0, taken.count { $0.shape == character.shape }, taken.count { $0.light == character.light })
        }
        return all.min { crowd($0) < crowd($1) } ?? AgentCharacter(shape: .round, light: .coral)
    }
}

private extension Array {
    func startingAt(_ offset: UInt64) -> [Element] { Array(self[Int(offset)...] + self[..<Int(offset)]) }
}
