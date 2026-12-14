@testable import NiruxCore
import Testing

struct MergeTrainTests {
    private typealias Pair = MergeTrain.Pair

    @Test func candidatesWithoutConflictAllRide() {
        #expect(MergeTrain.riders(of: .init(count: 4)) == [0, 1, 2, 3])
        #expect(MergeTrain.riders(of: .init(count: 0)) == [])
    }

    /// The train of 2026-12-13: a pull request first in the order conflicts
    /// with one that three others are built on.
    @Test func oneCandidateDoesNotKeepFourOthersOut() {
        let stack: [Int: Set<Int>] = [4: [1], 5: [1, 4], 6: [1, 4, 5]]
        let conflicts: Set<Pair> = [Pair(0, 1), Pair(0, 4), Pair(0, 5), Pair(0, 6)]
        #expect(MergeTrain.riders(of: .init(count: 7, conflicts: conflicts, needs: stack)) == [1, 2, 3, 4, 5, 6])
    }

    @Test func aCandidateThatWaitedIsNeverLeftForLaterOnes() {
        let conflicts: Set<Pair> = [Pair(0, 1), Pair(0, 2)]
        #expect(MergeTrain.riders(of: .init(count: 3, conflicts: conflicts)) == [1, 2])
        #expect(MergeTrain.riders(of: .init(count: 3, waited: 1, conflicts: conflicts)) == [0])
        // Two that waited and conflict: the first of them rides.
        #expect(MergeTrain.riders(of: .init(count: 3, waited: 2, conflicts: [Pair(0, 1)])) == [0, 2])
    }

    @Test func aCandidateRidesOnlyWithThoseItNeeds() {
        #expect(MergeTrain.riders(of: .init(count: 3, needs: [2: [1]], barred: [1])) == [0])
        #expect(MergeTrain.riders(of: .init(count: 3, conflicts: [Pair(0, 1)], needs: [2: [1]])) == [1, 2])
        // Among trains of the same size, the earlier candidates.
        #expect(MergeTrain.riders(of: .init(count: 2, conflicts: [Pair(0, 1)])) == [0])
    }

    @Test func pastTheLimitNothingIsSearched() {
        #expect(MergeTrain.riders(of: .init(count: MergeTrain.searchLimit))?.count == MergeTrain.searchLimit)
        #expect(MergeTrain.riders(of: .init(count: MergeTrain.searchLimit + 1)) == nil)
    }

    @Test func ridersMergeAfterThoseTheyNeed() {
        #expect(MergeTrain.mergeOrder([0, 1, 2, 3], needs: [0: [3], 1: [0]]) == [2, 3, 0, 1])
        #expect(MergeTrain.mergeOrder([0, 1], needs: [0: [5]]) == [0, 1], "a need that doesn't ride orders nothing")
        #expect(MergeTrain.mergeOrder([0, 1], needs: [0: [1], 1: [0]]) == [0, 1])
    }
}
