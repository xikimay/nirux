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

    @Test func aFullSpaceStillDrawsOne() {
        let names = (0...AgentCharacter.Shape.allCases.count * AgentCharacter.Light.allCases.count).map { "Agent \($0)" }
        #expect(Set(kept(names)).count == names.count - 1)
    }

    @Test func aShapeThisBuildCannotDrawIsNotRead() throws {
        let later = Data(#"{"shape": "comet", "light": "coral"}"#.utf8)
        #expect((try? JSONDecoder().decode(AgentCharacter.self, from: later)) == nil)
        let kept = AgentCharacter(shape: .drop, light: .mint)
        #expect(try JSONDecoder().decode(AgentCharacter.self, from: JSONEncoder().encode(kept)) == kept)
    }
}
