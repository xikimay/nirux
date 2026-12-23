import Foundation
import NiruxCore
import Testing

struct KnowledgePilesTests {
    /// Bricks in the order of their validation.
    private func loaded(_ bricks: [KnowledgeBrick]) -> KnowledgeStore.Loaded {
        KnowledgeStore.Loaded(bricks: Dictionary(uniqueKeysWithValues: bricks.map { ($0.id, $0) }))
    }

    private func brick(_ number: Int, on bases: [KnowledgeBrick] = []) -> KnowledgeBrick {
        KnowledgeLinksTests.brick(number, restsOn: bases.isEmpty ? nil : bases.map(\.id), validatedAt: Double(number))
    }

    private func pile(_ brick: KnowledgeBrick, _ standing: BrickStanding = .stands, _ above: [KnowledgePile] = []) -> KnowledgePile {
        KnowledgePile(id: brick.id, standing: standing, above: above)
    }

    @Test func eachBrickIsOnceOnTheFirstItRestsOn() {
        let first = brick(1), second = brick(2)
        let onFirst = brick(3, on: [first]), onBoth = brick(4, on: [second, first]), onTop = brick(5, on: [onFirst])
        let piles = loaded([onTop, onBoth, onFirst, second, first]).piles(now: 10, macOS: 26)
        #expect(piles == [pile(first, .stands, [pile(onFirst, .stands, [pile(onTop)])]), pile(second, .stands, [pile(onBoth)])])
    }

    @Test func onlyABrokenProofMovesAPile() {
        let quiet = brick(1), held = brick(2), base = brick(3), broken = brick(4, on: [base]), last = brick(5)
        var space = loaded([quiet, held, base, broken, last])
        _ = space.suspect(held.id, because: "You said it was wrong.", now: 6)
        #expect(space.piles(now: 10, macOS: 26).map(\.id) == [quiet.id, held.id, base.id, last.id])
        space.record([broken.id: [.fails("f4.swift is gone.")]], tip: "a", now: 7)
        #expect(space.piles(now: 10, macOS: 26) == [
            pile(base, .stands, [pile(broken, .proofBroke)]), pile(quiet), pile(held, .onHold), pile(last)
        ])
    }

    @Test func aClosedBrickLeavesWhatRestedOnItOnHold() {
        let base = brick(1), other = brick(2), above = brick(3, on: [base]), onBoth = brick(4, on: [base, other])
        var space = loaded([base, other, above, onBoth])
        _ = space.close(base.id, because: "Closed by you.", now: 5)
        #expect(space.piles(now: 10, macOS: 26) == [pile(other, .stands, [pile(onBoth, .onHold)]), pile(above, .onHold)])
    }

    @Test func aFailureNamesItsProofsUntilACheckHolds() {
        let fact = brick(1)
        var space = loaded([fact])
        space.record([fact.id: [.holds, .fails("gone"), .unknown("git"), .fails("moved")]], tip: "a", now: 5)
        #expect(space.state(of: fact.id).failedProofs == [1, 3])
        space.record([fact.id: [.holds, .holds, .skipped, .holds]], tip: "b", now: 6)
        #expect(space.state(of: fact.id).failedProofs == [1, 3], "a page waits for the daily check")
        space.record([fact.id: [.holds, .holds, .holds, .holds]], tip: "b", now: 7)
        #expect(space.state(of: fact.id).failedProofs == nil)
        space.record([fact.id: [.fails("gone")]], tip: "c", now: 8)
        _ = space.reconfirm(fact.id, now: 9, macOS: 26)
        #expect(space.state(of: fact.id).failedProofs == nil)
    }
}
