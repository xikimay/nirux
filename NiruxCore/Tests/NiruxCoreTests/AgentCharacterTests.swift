import Foundation
@testable import NiruxCore
import Testing

struct AgentCharacterTests {
    private func kept(_ names: [String]) -> [AgentCharacter] {
        names.reduce(into: []) { $0.append(AgentCharacter.drawn(from: $1, apartFrom: $0)) }
    }

    @Test func aNameDrawsTheSameCharacterOnEveryLaunch() {
        #expect(AgentCharacter.drawn(from: "Moving", apartFrom: []) == AgentCharacter(shape: .pentagon, light: .cyan))
        #expect(AgentCharacter.drawn(from: "Taxes", apartFrom: []) == AgentCharacter(shape: .capsule, light: .sand))
    }

    @Test func noTwoOfASpaceAreAlike() {
        let names = (1...AgentCharacter.Shape.allCases.count * AgentCharacter.Light.allCases.count).map { "Agent \($0)" }
        let all = kept(names)
        #expect(Set(all).count == all.count)
        #expect(Set(all.prefix(12).map(\.shape)).count == 12, "a shape each while one is left")
        #expect(Set(all.prefix(10).map(\.light)).count == 10, "a light each while one is left")
        // The same name twice: its twin takes the nearest one left.
        let twins = kept(["Moving", "Moving"])
        #expect(twins[0].shape != twins[1].shape && twins[0].light != twins[1].light)
    }

    /// Another Face: none of the space's, a shape and a light other than the
    /// face shown while one is left, never the same twice in a row.
    @Test func anotherFaceIsNoneOfTheSpacesNorTheOneShown() {
        let taken = kept(["Taxes", "Garden"])
        let drawn = AgentCharacter.drawn(from: "Moving", apartFrom: taken)
        var faces = [drawn]
        for _ in 1...6 {
            let next = AgentCharacter.another(than: faces[faces.count - 1], from: "Moving", apartFrom: taken)
            #expect(!taken.contains(next))
            #expect(next.shape != faces[faces.count - 1].shape && next.light != faces[faces.count - 1].light)
            #expect(next.shape != taken[0].shape && next.shape != taken[1].shape, "a shape of its own while one is left")
            faces.append(next)
        }
        #expect(Set(faces).count == faces.count, "pressed again and again, new faces")
        #expect(AgentCharacter.another(than: drawn, from: "Moving", apartFrom: taken) == faces[1], "the same on every launch")
        // Alone in its space, ten presses show the ten lights, and twelve the twelve shapes.
        var alone = [AgentCharacter.drawn(from: "Notes", apartFrom: [])]
        for _ in 1...12 { alone.append(AgentCharacter.another(than: alone[alone.count - 1], from: "Notes", apartFrom: [])) }
        #expect(Set(alone.dropFirst().prefix(10).map(\.light)).count == 10)
        #expect(Set(alone.dropFirst().map(\.shape)).count == 12)
        // Nine lights taken: the next face takes one of theirs rather than the light shown.
        let nine = kept((1...9).map { "Agent \($0)" })
        let shown = AgentCharacter.drawn(from: "Moving", apartFrom: nine)
        let other = AgentCharacter.another(than: shown, from: "Moving", apartFrom: nine)
        #expect(other.shape != shown.shape && other.light != shown.light)
        let full = kept((0..<AgentCharacter.Shape.allCases.count * AgentCharacter.Light.allCases.count - 1).map { "Agent \($0)" })
        let last = AgentCharacter.drawn(from: "Moving", apartFrom: full)
        #expect(AgentCharacter.another(than: last, from: "Moving", apartFrom: full) != last, "one of theirs once none is left")
    }

    @Test func aFullSpaceStillDrawsOne() {
        let names = (0...AgentCharacter.Shape.allCases.count * AgentCharacter.Light.allCases.count).map { "Agent \($0)" }
        #expect(Set(kept(names)).count == names.count - 1)
    }
}
