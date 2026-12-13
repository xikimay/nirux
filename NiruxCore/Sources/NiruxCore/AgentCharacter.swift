import Foundation

/// A kept agent's character: a glass pebble and the colour of the light in
/// it, drawn from the agent's name the day it is kept.
public struct AgentCharacter: Codable, Hashable, Sendable {
    public enum Shape: String, Codable, CaseIterable, Sendable {
        case round, squircle, capsule, pill, triangle, hexagon, drop, diamond, dome, egg, shield, pentagon
    }

    public enum Light: String, Codable, CaseIterable, Sendable {
        case coral, sky, lime, cyan, sand, pink, periwinkle, cream, mint, lilac

        public var rgb: UInt32 {
            switch self {
            case .coral: 0xF28B7D
            case .sky: 0x82B8F5
            case .lime: 0xBBD46E
            case .cyan: 0x5EC6D0
            case .sand: 0xE6BC7E
            case .pink: 0xF191BE
            case .periwinkle: 0x9EA0F6
            case .cream: 0xEAE4D6
            case .mint: 0x72D4B2
            case .lilac: 0xC89CF0
            }
        }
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

    /// Another Face: none of `taken`, then neither the shape nor the light of
    /// `shown`, then apart from `taken` as `drawn` is, each while one is
    /// left; of those, the nearest after `shown` in the name's shapes, then
    /// its lights, so each press moves on in both.
    public static func another(than shown: AgentCharacter, from name: String, apartFrom taken: [AgentCharacter]) -> AgentCharacter {
        let (shapes, lights) = orders(from: name)
        func after<T: Equatable>(_ order: [T], _ from: T, _ to: T) -> Int {
            ((order.firstIndex(of: to) ?? 0) - (order.firstIndex(of: from) ?? 0) + order.count) % order.count
        }
        func key(_ character: AgentCharacter) -> [Int] {
            let (isTaken, shapeCrowd, lightCrowd) = character.crowd(taken)
            return [
                isTaken, character.shape == shown.shape ? 1 : 0, character.light == shown.light ? 1 : 0, shapeCrowd, lightCrowd,
                after(shapes, shown.shape, character.shape), after(lights, shown.light, character.light),
            ]
        }
        return draws(from: name).filter { $0 != shown }.min { key($0).lexicographicallyPrecedes(key($1)) } ?? shown
    }

    /// Every character, from the name's own on: the same on every launch,
    /// as a name's character must be.
    private static func draws(from name: String) -> [AgentCharacter] {
        let (shapes, lights) = orders(from: name)
        return shapes.flatMap { shape in lights.map { AgentCharacter(shape: shape, light: $0) } }
    }

    /// The shapes and the lights, each from the name's own on (FNV-1a).
    private static func orders(from name: String) -> (shapes: [Shape], lights: [Light]) {
        let hash = name.utf8.reduce(0xcbf2_9ce4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
        return (
            Shape.allCases.startingAt(hash % UInt64(Shape.allCases.count)),
            Light.allCases.startingAt(hash / UInt64(Shape.allCases.count) % UInt64(Light.allCases.count))
        )
    }

    /// How much it looks like `taken`: one of them, then their shapes, then their lights.
    private func crowd(_ taken: [AgentCharacter]) -> (Int, Int, Int) {
        (taken.contains(self) ? 1 : 0, taken.count { $0.shape == shape }, taken.count { $0.light == light })
    }
}

private extension Array {
    func startingAt(_ offset: UInt64) -> [Element] { Array(self[Int(offset)...] + self[..<Int(offset)]) }
}
