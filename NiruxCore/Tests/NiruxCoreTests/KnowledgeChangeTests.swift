import Foundation
import NiruxCore
import Testing

struct KnowledgeChangeTests {
    typealias Loaded = KnowledgeStore.Loaded

    private func brick(_ number: Int, on base: KnowledgeBrick? = nil) -> KnowledgeBrick {
        KnowledgeLinksTests.brick(number, restsOn: base.map { [$0.id] }, validatedAt: 1)
    }

    /// One brick that stands, one proposed to replace it.
    private func space() -> (loaded: Loaded, old: String, new: String) {
        let old = brick(1)
        var new = KnowledgeLinksTests.brick(2, validatedAt: nil)
        new.replaces = old.id
        var loaded = Loaded(bricks: [old.id: old])
        loaded.state.bricks[old.id] = BrickState()
        loaded.state.proposals = [BrickProposal(brick: new, proposedAt: 2)]
        return (loaded, old.id, new.id)
    }

    private func change(_ loaded: inout Loaded, _ decide: (inout Loaded) -> Bool) -> KnowledgeChange {
        let before = loaded
        let done = decide(&loaded)
        #expect(done)
        return KnowledgeChange(from: before, to: loaded)
    }

    @Test func anUndoneValidationWaitsAgainAndReopensWhatItReplaced() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = KnowledgeStore(spaceFolder: folder)
        let (start, old, new) = space()
        try store.save(start, since: Loaded(), now: 2)
        var loaded = store.load()
        #expect(loaded == start)
        let validation = change(&loaded) { $0.validate(new, now: 3) != nil }
        try store.save(loaded, since: start, now: 3)
        #expect(store.load() == loaded)
        #expect(loaded.state(of: old).closedAt == 3)
        let undone = try #require(loaded.undoing(validation))
        #expect(undone == start)
        try store.save(undone, since: loaded, now: 4)
        #expect(store.load() == start, "its file is gone too")
    }

    @Test func aCheckThatHeldBetweenThemStays() throws {
        var (loaded, old, _) = space()
        _ = loaded.suspect(old, because: "Corrected twice.", now: 3)
        let change = change(&loaded) { $0.reconfirm(old, now: 4, macOS: 26) }
        loaded.record([old: [.holds]], tip: "abc", now: 5)
        let undone = try #require(loaded.undoing(change)).state(of: old)
        #expect(undone.suspectAt == 3)
        #expect(undone.reconfirmedAt == nil)
        #expect(undone.checkedTip == "abc")
    }

    @Test func whatMovedOnSinceIsLeftAlone() {
        var (loaded, old, new) = space()
        let reconfirmed = change(&loaded) { $0.reconfirm(old, now: 3, macOS: 26) }
        let validation = change(&loaded) { $0.validate(new, now: 4) != nil }
        #expect(loaded.undoing(reconfirmed) == nil, "replaced since")
        let above = KnowledgeLinksTests.brick(3, restsOn: [new], validatedAt: 5)
        loaded.bricks[above.id] = above
        #expect(loaded.undoing(validation) == nil, "a brick rests on it")
        loaded.bricks[above.id] = nil
        loaded.record([new: [.fails("gone")]], tip: "a", now: 6)
        #expect(loaded.undoing(validation) == nil, "a proof broke since")
    }

    @Test func onlyWhatADecisionDismissedComesBack() throws {
        var (loaded, _, new) = space()
        _ = loaded.dismissFlag("f-1")
        let flag = change(&loaded) { $0.dismissFlag("f-2") }
        let proposal = change(&loaded) { $0.dismiss(new, now: 3) }
        let listed = try #require(loaded.undoing(flag))
        #expect(listed.state.dismissedFlags == ["f-1"])
        #expect(listed.pending.isEmpty)
        let waiting = try #require(listed.undoing(proposal))
        #expect(waiting.pending.map(\.id) == [new])
        #expect(waiting.undoing(proposal) == nil, "undone already")
    }
}
