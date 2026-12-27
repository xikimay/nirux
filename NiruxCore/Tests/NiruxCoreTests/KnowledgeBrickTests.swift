import Foundation
import NiruxCore
import Testing

struct KnowledgeBrickTests {
    static let anchor = "git:/repo/.git"

    static func brick(
        _ sentence: String = "AppKit rewrites a view's backing layer: its transform, clip and size.",
        subject: String = "backing layer", paths: [String] = ["Sources/Nirux/Views/**"], proofs: [Proof] = [.pullRequest(582)],
        macOS: Int? = nil, replaces: String? = nil, validatedAt: TimeInterval? = 1_000
    ) -> KnowledgeBrick {
        KnowledgeBrick(
            sentence: sentence, subject: subject, scope: .init(anchor: anchor, name: "nirux", paths: paths), proofs: proofs,
            macOS: macOS, replaces: replaces, proposedBy: "the Lead", validatedAt: validatedAt
        )
    }

    func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("knowledge-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Identity and shape

    @Test func aBrickIsKnownByItsFactNotByWhoProposedItOrWhen() {
        let first = Self.brick()
        var second = first
        second.proposedBy = "another Lead"
        second.validatedAt = 9_999
        #expect(first.id == second.id)
        #expect(first.id.hasPrefix("b-") && first.id.count == 14)
        var other = first
        other.proofs = [.pullRequest(594)]
        #expect(other.id != first.id)
    }

    @Test func aBrickIsOneSentenceOnProofsAboutRelativePaths() {
        #expect(Self.brick().problem == nil)
        #expect(Self.brick("Short.").problem != nil)
        #expect(Self.brick("AppKit owns the backing layer. Never set its transform by hand.").problem?.contains("one sentence") == true)
        #expect(Self.brick("Glass needs a host view, e.g. NSGlassEffectView sizes it to its content.").problem == nil)
        #expect(Self.brick("Since macOS 15. AppKit sizes the glass host itself.").problem == nil)
        #expect(Self.brick("Use one, etc. Then never two.").problem == nil, "etc. is an abbreviation")
        #expect(Self.brick("It is so! Then it stops.").problem?.contains("one sentence") == true)
        #expect(Self.brick(subject: "x").problem != nil)
        #expect(Self.brick(paths: []).problem != nil)
        #expect(Self.brick(paths: ["/Users/me/repo/x.swift"]).problem != nil)
        #expect(Self.brick(paths: ["Sources/../../etc"]).problem != nil)
        #expect(Self.brick(proofs: []).problem != nil)
        #expect(Self.brick(proofs: [.commit("not-a-sha")]).problem != nil)
        #expect(Self.brick(proofs: [.page(url: "http://example.com", quote: "a quote long enough")]).problem != nil)
        #expect(Self.brick(proofs: [.said(quote: "keep it", day: "27/11/2026")]).problem != nil)
        #expect(Self.brick(proofs: [.test(path: "Tests/X.swift", name: "test foo")]).problem != nil)
    }

    @Test func proofsRoundTripThroughTheirKind() throws {
        let proofs: [Proof] = [
            .pullRequest(1), .commit("abc1234"), .file(path: "a.swift"), .text(path: "a.swift", text: "func a("),
            .test(path: "T.swift", name: "testA"), .page(url: "https://example.com/a", quote: "the page says this"),
            .said(quote: "do it", day: "2026-11-27"), .typed(quote: "keep it", day: "2026-11-27"), .written(day: "2026-11-27"),
            .document(name: "box label.png", sha256: String(repeating: "0a", count: 32))
        ]
        #expect(proofs.allSatisfy { Self.brick(proofs: [$0]).problem == nil })
        let data = try JSONEncoder().encode(proofs)
        #expect(try JSONDecoder().decode([Proof].self, from: data) == proofs)
        #expect(String(decoding: data, as: UTF8.self).contains(#""kind":"pullRequest""#))
    }

    // MARK: Status

    @Test func aBrickNoCheckCanContradictExpiresUntilReconfirmed() {
        let brick = Self.brick(proofs: [.pullRequest(582)], validatedAt: 0)
        var state = BrickState()
        #expect(brick.status(state, now: KnowledgeBrick.lifetime - 1, macOS: 27) == .open)
        guard case .expired = brick.status(state, now: KnowledgeBrick.lifetime, macOS: 27) else { Issue.record("not expired"); return }
        state.reconfirmedAt = KnowledgeBrick.lifetime
        #expect(brick.status(state, now: KnowledgeBrick.lifetime + 1, macOS: 27) == .open)
        let checked = Self.brick(proofs: [.pullRequest(582), .file(path: "a.swift")], validatedAt: 0)
        #expect(checked.expiry(BrickState()) == nil)
        #expect(checked.status(BrickState(), now: 10 * KnowledgeBrick.lifetime, macOS: 27) == .open)
    }

    @Test func aBrickTiedToMacOSExpiresOnAnotherMajorUntilReconfirmedThere() {
        let brick = Self.brick(proofs: [.file(path: "a.swift")], macOS: 27)
        var state = BrickState()
        #expect(brick.status(state, now: 2_000, macOS: 27) == .open)
        guard case .expired = brick.status(state, now: 2_000, macOS: 28) else { Issue.record("not expired"); return }
        state.reconfirmedMacOS = 28
        #expect(brick.status(state, now: 2_000, macOS: 28) == .open)
    }

    @Test func confirmingABrickMacOSCantChangeNeverTiesItToAVersion() {
        var loaded = KnowledgeStore.Loaded()
        let brick = Self.brick(proofs: [.file(path: "a.swift")])
        loaded.bricks[brick.id] = brick
        let suspected = loaded.suspect(brick.id, because: "why", now: 1)
        let confirmed = loaded.reconfirm(brick.id, now: 2, macOS: 26)
        #expect(suspected && confirmed)
        #expect(loaded.status(of: brick.id, now: 3, macOS: 27) == .open)
    }

    @Test func validatingStillChecksTheRoomAndWhatItReplaces() {
        var loaded = KnowledgeStore.Loaded()
        for number in 1..<KnowledgeStore.maxBricks {
            let brick = Self.brick(proofs: [.pullRequest(number)])
            loaded.bricks[brick.id] = brick
        }
        let first = Self.brick(proofs: [.pullRequest(100)], validatedAt: nil)
        let second = Self.brick(proofs: [.pullRequest(101)], validatedAt: nil)
        loaded.state.proposals = [BrickProposal(brick: first, proposedAt: 0), BrickProposal(brick: second, proposedAt: 0)]
        #expect(loaded.refusal(of: Self.brick(proofs: [.pullRequest(103)], validatedAt: nil), now: 1, macOS: 27) == .full, "what waits takes room")
        #expect(loaded.refusal(of: first, now: 1, macOS: 27, for: .validation) == nil)
        #expect(loaded.refusal(of: first, now: 1, macOS: 27) == .alreadyPending(since: 0))
        var full = loaded
        #expect(full.validate(first.id, now: 1) != nil)
        #expect(full.refusal(of: second, now: 1, macOS: 27, for: .validation) == .full)
        let orphan = Self.brick(proofs: [.pullRequest(102)], replaces: "b-000000000000", validatedAt: nil)
        loaded.state.proposals.append(BrickProposal(brick: orphan, proposedAt: 0))
        #expect(loaded.refusal(of: orphan, now: 1, macOS: 27, for: .validation) == .replacesUnknown("b-000000000000"))
    }

    @Test func closedOutranksSuspectWhichOutranksExpired() {
        let brick = Self.brick(proofs: [.pullRequest(1)], validatedAt: 0)
        var state = BrickState()
        state.suspectAt = 1
        state.suspectBecause = "why"
        #expect(brick.status(state, now: 10 * KnowledgeBrick.lifetime, macOS: 27) == .suspect("why"))
        state.closedAt = 2
        state.closedBecause = "gone"
        #expect(brick.status(state, now: 0, macOS: 27) == .closed("gone"))
    }

    // MARK: Store

    @Test func theStoreKeepsBricksWrittenOnceAndIgnoresOnesChangedByHand() throws {
        let store = KnowledgeStore(spaceFolder: try folder())
        let brick = Self.brick()
        let id = try store.add(brick)
        #expect(try store.add(brick) == id)
        var state = KnowledgeState()
        state.bricks[id] = BrickState()
        try store.save(state, now: 0)
        #expect(store.load().bricks[id] == brick)
        #expect(store.load().state == state)
        let file = store.folder.appendingPathComponent("bricks/\(id).json")
        var edited = brick
        edited.sentence = "AppKit leaves a view's backing layer alone, whatever is set on it."
        try JSONEncoder().encode(edited).write(to: file)
        #expect(store.load().bricks[id] == nil)
        let attributes = try FileManager.default.attributesOfItem(atPath: store.folder.appendingPathComponent("state.json").path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
    }

    @Test func aNewerStateIsReadButNeverChanged() throws {
        let store = KnowledgeStore(spaceFolder: try folder())
        try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
        try Data(#"{"schemaVersion": 99, "bricks": {}, "proposals": [], "checkedTips": {}}"#.utf8)
            .write(to: store.folder.appendingPathComponent("state.json"))
        let loaded = store.load()
        #expect(loaded.readOnlyReason != nil)
        #expect(loaded.refusal(of: Self.brick(), now: 0, macOS: 27) == .readOnly(loaded.readOnlyReason!))
    }

    @Test func anUnreadableStateIsNeverWrittenOver() throws {
        let store = KnowledgeStore(spaceFolder: try folder())
        try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
        try Data(#"{"schemaVersion": 1, "bricks": {}, "proposals": [{"brick": {"proofs": [{"kind": "ci"}]}}]}"#.utf8)
            .write(to: store.folder.appendingPathComponent("state.json"))
        #expect(store.load().readOnlyReason != nil)
    }

    @Test func savingDropsDecidedProposalsPastTheirLifetime() throws {
        let store = KnowledgeStore(spaceFolder: try folder())
        var state = KnowledgeState()
        var old = BrickProposal(brick: Self.brick(validatedAt: nil), proposedAt: 0)
        old.dismissedAt = 0
        let waiting = BrickProposal(brick: Self.brick(proofs: [.pullRequest(2)], validatedAt: nil), proposedAt: 0)
        state.proposals = [old, waiting]
        try store.save(state, now: KnowledgeStore.decidedLifetime + 1)
        #expect(store.load().state.proposals == [waiting])
    }

    // MARK: Proposing and deciding

    @Test func aProposalIsRefusedWhileTheSameWaitsWasDismissedOrIsABrick() {
        var loaded = KnowledgeStore.Loaded()
        let brick = Self.brick(validatedAt: nil)
        #expect(loaded.refusal(of: brick, now: 0, macOS: 27) == nil)
        loaded.state.proposals = [BrickProposal(brick: brick, proposedAt: 5)]
        #expect(loaded.refusal(of: brick, now: 6, macOS: 27) == .alreadyPending(since: 5))
        loaded.state.proposals[0].dismissedAt = 7
        #expect(loaded.refusal(of: brick, now: 8, macOS: 27) == .dismissed(at: 7))
        loaded.state.proposals = [BrickProposal(brick: brick, proposedAt: 5)]
        let done1 = loaded.validate(brick.id, now: 9)
        #expect(done1 != nil)
        #expect(loaded.refusal(of: brick, now: 10, macOS: 27) == .exists(.open))
        #expect(loaded.refusal(of: Self.brick(replaces: "b-000000000000", validatedAt: nil), now: 10, macOS: 27) == .replacesUnknown("b-000000000000"))
    }

    @Test func pendingProposalsCountAgainstTheSpacesTwentyBricks() {
        var loaded = KnowledgeStore.Loaded()
        for number in 1...KnowledgeStore.maxPending {
            loaded.state.proposals.append(BrickProposal(brick: Self.brick(proofs: [.pullRequest(number)], validatedAt: nil), proposedAt: 0))
        }
        #expect(loaded.refusal(of: Self.brick(proofs: [.pullRequest(100)], validatedAt: nil), now: 0, macOS: 27) == .tooManyPending)
        loaded.state.proposals.removeAll()
        for number in 1...KnowledgeStore.maxBricks {
            let brick = Self.brick(proofs: [.pullRequest(number)])
            loaded.bricks[brick.id] = brick
        }
        let next = Self.brick(proofs: [.pullRequest(100)], validatedAt: nil)
        #expect(loaded.refusal(of: next, now: 0, macOS: 27) == .full)
        let first = Self.brick(proofs: [.pullRequest(1)])
        #expect(loaded.refusal(of: Self.brick(proofs: [.pullRequest(100)], replaces: first.id, validatedAt: nil), now: 0, macOS: 27) == nil)
        let done2 = loaded.close(first.id, because: "gone", now: 1)
        #expect(done2)
        #expect(loaded.refusal(of: next, now: 1, macOS: 27) == nil)
    }

    @Test func validatingAReplacementClosesTheBrickItReplaces() {
        var loaded = KnowledgeStore.Loaded()
        let old = Self.brick()
        loaded.bricks[old.id] = old
        let new = Self.brick("AppKit rewrites a view's backing layer transform and clip at each layout.", replaces: old.id, validatedAt: nil)
        loaded.state.proposals = [BrickProposal(brick: new, proposedAt: 0)]
        let written = loaded.validate(new.id, now: 50)
        #expect(written?.validatedAt == 50)
        #expect(loaded.state(of: old.id).replacedBy == new.id)
        #expect(loaded.status(of: old.id, now: 51, macOS: 27) == .closed("Replaced by a newer brick."))
        #expect(loaded.validate(new.id, now: 52) == nil)
    }

    @Test func reconfirmingClearsSuspicionButNeverReopensAClosedBrick() {
        var loaded = KnowledgeStore.Loaded()
        let brick = Self.brick()
        loaded.bricks[brick.id] = brick
        let done3 = loaded.suspect(brick.id, because: "you wrote about backing layer", now: 2)
        #expect(done3)
        let done4 = loaded.suspect(brick.id, because: "again", now: 3)
        #expect(!done4)
        #expect(loaded.status(of: brick.id, now: 3, macOS: 27) == .suspect("you wrote about backing layer"))
        let done5 = loaded.reconfirm(brick.id, now: 4, macOS: 27)
        #expect(done5)
        #expect(loaded.status(of: brick.id, now: 5, macOS: 27) == .open)
        let done6 = loaded.close(brick.id, because: "Closed by you.", now: 6)
        #expect(done6)
        let done7 = loaded.reconfirm(brick.id, now: 7, macOS: 27)
        #expect(!done7)
    }

    // MARK: Kept at the user's request

    static func fact(_ sentence: String = "The filters are K120/30 B7.", subject: String = "Filters", proofs: [Proof]? = nil, replaces: String? = nil) -> KnowledgeBrick {
        KnowledgeBrick(
            sentence: sentence, subject: subject, scope: .space, proofs: proofs ?? [.typed(quote: "Keep this for the workshop", day: "2026-12-04")], replaces: replaces
        )
    }

    @Test func aFactOfTheSpaceNamesNoFile() {
        #expect(Self.fact().problem == nil)
        var filed = Self.fact()
        filed.scope.paths = ["docs/**"]
        #expect(filed.problem != nil)
    }

    @Test func whatTheUserAskedForStandsAtOnceEvenWhileProposalsWait() {
        var loaded = KnowledgeStore.Loaded()
        loaded.state.proposals = (1...KnowledgeStore.maxPending).map { BrickProposal(brick: Self.brick(proofs: [.pullRequest($0)], validatedAt: nil), proposedAt: 0) }
        let another = Self.brick(proofs: [.pullRequest(9)], validatedAt: nil)
        #expect(loaded.refusal(of: another, now: 1, macOS: 27) == .tooManyPending)
        #expect(loaded.refusal(of: Self.fact(), now: 1, macOS: 27, for: .request) == nil, "asked for: the agents' own don't count")
        #expect(loaded.refusal(of: Self.fact(), now: 1, macOS: 27, for: .keeping) == nil)
        loaded.keep(Self.fact(), now: 5)
        #expect(loaded.status(of: Self.fact().id, now: 6, macOS: 27) == .open)
        #expect(loaded.bricks[Self.fact().id]?.validatedAt == 5)
    }

    @Test func requestsThatWaitHaveTheirOwnLimit() {
        var loaded = KnowledgeStore.Loaded()
        loaded.state.proposals = (1...KnowledgeStore.maxRequested).map {
            BrickProposal(brick: Self.fact(subject: "Fact \($0)"), proposedAt: 0, isRequested: true)
        }
        #expect(loaded.refusal(of: Self.fact(), now: 1, macOS: 27, for: .request) == .tooManyPending)
        #expect(loaded.refusal(of: Self.brick(validatedAt: nil), now: 1, macOS: 27) == nil)
    }

    @Test func aSecondFactOnASubjectReplacesTheFirst() {
        var loaded = KnowledgeStore.Loaded()
        let first = Self.fact()
        loaded.keep(first, now: 1)
        let second = Self.fact("The filters are K140/20 B9.", subject: "filters")
        #expect(loaded.refusal(of: second, now: 2, macOS: 27, for: .keeping) == .alreadyAbout(first.id, sentence: first.sentence, .open))
        guard case .alreadyAbout(first.id, _, .expired)? = loaded.refusal(of: second, now: 91 * 86_400, macOS: 27, for: .keeping) else {
            Issue.record("agents no longer get the first")
            return
        }
        let changed = Self.fact("The filters are K140/20 B9.", subject: "filters", replaces: first.id)
        #expect(loaded.refusal(of: changed, now: 2, macOS: 27, for: .keeping) == nil)
        loaded.keep(changed, now: 2)
        #expect(loaded.state(of: first.id).replacedBy == changed.id)
        #expect(loaded.standing == 1)
        // One that waited meanwhile can't stand beside it.
        loaded.state.proposals = [BrickProposal(brick: second, proposedAt: 1, isRequested: true)]
        #expect(loaded.refusal(of: second, now: 3, macOS: 27, for: .validation) == .alreadyAbout(changed.id, sentence: changed.sentence, .open))
        #expect(ServedKnowledge.compile(loaded, now: 3, macOS: 27).bricks.map(\.id) == [changed.id])
    }

    @Test func aFactRetiredThenAskedForAgainStandsAgain() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = KnowledgeStore(spaceFolder: folder)
        var loaded = KnowledgeStore.Loaded()
        let fact = Self.fact()
        loaded.keep(fact, now: 1)
        try store.save(loaded, since: KnowledgeStore.Loaded(), now: 1)
        _ = loaded.close(fact.id, because: "Retired by you.", now: 2)
        let other = Self.fact("The filters are K140/20 B9.", subject: "air filters", replaces: fact.id)
        #expect(loaded.refusal(of: other, now: 3, macOS: 27, for: .keeping) == .replacesClosed(fact.id, by: nil))
        #expect(loaded.refusal(of: fact, now: 3, macOS: 27, for: .request) == .exists(.closed("Retired by you.")))
        #expect(loaded.refusal(of: fact, now: 3, macOS: 27, for: .keeping) == nil)
        #expect(loaded.refusal(of: fact, now: 3, macOS: 27, for: .keeping, askedAt: 1) == .exists(.closed("Retired by you.")), "asked for before")
        let retired = loaded
        loaded.keep(fact, now: 100 * 86_400)
        try store.save(loaded, since: retired, now: 100 * 86_400)
        #expect(store.load().status(of: fact.id, now: 101 * 86_400, macOS: 27) == .open)
        let change = KnowledgeChange(from: retired, to: loaded)
        #expect(change.added.map(\.id) == [fact.id])
        #expect(try #require(loaded.undoing(change)).status(of: fact.id, now: 4, macOS: 27) == .closed("Retired by you."))
    }

    /// In other words either: the agent may ask again after a compaction.
    @Test func whatTheUserTookBackIsKeptAgainOnlyIfTheyAskAgain() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = KnowledgeStore(spaceFolder: folder)
        let (fact, reworded, other) = (Self.fact(), Self.fact("Our filters are B7.", subject: "B7"), Self.fact("The café opens at 8.", subject: "café"))
        var loaded = KnowledgeStore.Loaded()
        loaded.keep(fact, now: 10, askedAt: 5)
        let undone = try #require(loaded.undoing(KnowledgeChange(from: KnowledgeStore.Loaded(), to: loaded)))
        #expect(undone.bricks.isEmpty)
        try store.save(undone, since: KnowledgeStore.Loaded(), now: 11)
        loaded = store.load()
        for brick in [fact, reworded] {
            for step in [KnowledgeStore.Loaded.Step.keeping, .request] {
                #expect(loaded.refusal(of: brick, now: 12, macOS: 27, for: step, askedAt: 5) == .takenBack)
                #expect(loaded.refusal(of: brick, now: 12, macOS: 27, for: step, askedAt: 11.5) == nil)
            }
        }
        loaded.keep(fact, now: 12, askedAt: 11.5)
        var replaced = loaded
        let newer = Self.fact("The filters are K140/20 B9.", replaces: fact.id)
        replaced.keep(newer, now: 13, askedAt: 12.5)
        #expect(replaced.refusal(of: other, now: 14, macOS: 27, for: .keeping, askedAt: 11.5) == nil, "replaced, not taken back")
        _ = replaced.close(newer.id, because: "Retired by you.", now: 14)
        #expect(replaced.refusal(of: reworded, now: 15, macOS: 27, for: .keeping, askedAt: 11.5) == .takenBack, "nor is the first back")
        _ = loaded.close(fact.id, because: "Retired by you.", now: 13)
        #expect(loaded.refusal(of: reworded, now: 14, macOS: 27, for: .keeping, askedAt: 11.5) == .takenBack)
    }

    /// One that waited for them too, dismissed or validated then retired.
    @Test func whatTheUserDismissedComesBackOnlyIfTheyAskAgain() {
        let (fact, reworded) = (Self.fact(proofs: [.said(quote: "Keep this", day: "2026-12-04")]), Self.fact("Our filters are B7.", subject: "B7"))
        var waiting = KnowledgeStore.Loaded()
        waiting.state.proposals = [BrickProposal(brick: fact, proposedAt: 6, isRequested: true, askedAt: 5)]
        #expect(waiting.refusal(of: reworded, now: 7, macOS: 27, for: .request, askedAt: 5) == nil, "a second fact of the message")
        var dismissed = waiting
        dismissed.dismiss(fact.id, now: 8)
        var retired = waiting
        _ = retired.validate(fact.id, now: 8)
        #expect(retired.refusal(of: reworded, now: 9, macOS: 27, for: .request, askedAt: 5) == nil)
        let waitsAgain = retired.undoing(KnowledgeChange(from: waiting, to: retired))
        #expect(waitsAgain?.refusal(of: reworded, now: 9, macOS: 27, for: .request, askedAt: 5) == nil && waitsAgain?.pending.count == 1)
        var kept = waiting
        kept.keep(fact, now: 8, askedAt: 7)
        let takenBack = kept.undoing(KnowledgeChange(from: waiting, to: kept))
        #expect(takenBack?.refusal(of: reworded, now: 9, macOS: 27, for: .request, askedAt: 7) == .takenBack, "another message, which kept it")
        _ = retired.close(fact.id, because: "Retired by you.", now: 9)
        for loaded in [dismissed, retired] {
            for step in [KnowledgeStore.Loaded.Step.keeping, .request, .proposal] {
                #expect(loaded.refusal(of: reworded, now: 10, macOS: 27, for: step, askedAt: 5) == .takenBack)
                #expect(loaded.refusal(of: reworded, now: 10, macOS: 27, for: step, askedAt: 9.5) == nil)
            }
            #expect(loaded.refusal(of: reworded, now: 10, macOS: 27) == nil, "an agent's own idea")
        }
    }

    @Test func aFactThatCouldNotBeWrittenLeavesNothing() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = KnowledgeStore(spaceFolder: folder)
        let picture = Data([0xFF, 0xD8, 0xFF, 1])
        let proof = try #require(KnowledgeStore.proof(ofDocument: picture, named: "id.jpg"))
        guard case .document(_, let sha256) = proof else { Issue.record("not a document"); return }
        try store.keepDocument(picture)
        #expect(store.document(sha256) != nil)
        let blocker = store.folder.appendingPathComponent("state.json/blocker", isDirectory: true)
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        var loaded = KnowledgeStore.Loaded()
        loaded.keep(Self.fact(proofs: [proof]), now: 1)
        #expect(throws: (any Error).self) { try store.save(loaded, since: KnowledgeStore.Loaded(), now: 1) }
        #expect(store.document(sha256) == nil)
        try FileManager.default.removeItem(at: blocker.deletingLastPathComponent())
        #expect(store.load().bricks.isEmpty)
    }

    @Test func aDismissedRequestTakesItsPictureWithIt() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = KnowledgeStore(spaceFolder: folder)
        let pictures = [Data([0xFF, 0xD8, 0xFF, 1]), Data([0xFF, 0xD8, 0xFF, 2])]
        let proofs = try pictures.map { try #require(KnowledgeStore.proof(ofDocument: $0, named: "id.jpg")) }
        for picture in pictures { try store.keepDocument(picture) }
        let names = proofs.compactMap { if case .document(_, let sha256) = $0 { sha256 } else { nil } }
        var state = KnowledgeState()
        var kept = Self.fact(proofs: [proofs[1]])
        kept.validatedAt = 1
        state.bricks[try store.add(kept)] = BrickState()
        for (index, proof) in proofs.enumerated() {
            var proposal = BrickProposal(brick: Self.fact(subject: "Card \(index)", proofs: [proof]), proposedAt: 1, isRequested: true)
            proposal.dismissedAt = 2
            state.proposals.append(proposal)
        }
        try store.save(state, now: 3)
        #expect(names.allSatisfy { store.document($0) != nil })
        try store.save(state, now: 3 + KnowledgeStore.decidedLifetime)
        #expect(names.map { store.document($0) != nil } == [false, true], "a brick names the second")
    }

    @Test func aPictureLivesAsLongAsABrickNamesIt() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = KnowledgeStore(spaceFolder: folder)
        let picture = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])
        let proof = try #require(KnowledgeStore.proof(ofDocument: picture, named: "box label.png"))
        guard case .document("box label.png", let sha256) = proof else { Issue.record("not a document"); return }
        #expect(KnowledgeStore.proof(ofDocument: Data("password".utf8), named: "notes.png") == nil, "its bytes say what it is")
        try store.keepDocument(picture)
        let copy = try #require(store.document(sha256))
        #expect(try Data(contentsOf: copy) == picture)
        #expect(try FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? Int == 0o600)

        let before = store.load()
        var loaded = before
        loaded.keep(Self.fact(proofs: [proof]), now: 1)
        try store.save(loaded, since: before, now: 1)
        #expect(store.document(sha256) != nil)
        let unread = KnowledgeStore.Loaded()
        try store.save(unread, since: unread, now: 1)
        #expect(store.document(sha256) != nil, "the bricks couldn't be read")
        try store.save(loaded.state, now: 1)
        let undone = try #require(store.load().undoing(KnowledgeChange(from: before, to: loaded)))
        try store.save(undone, since: loaded, now: 2)
        #expect(store.load().bricks.isEmpty)
        #expect(store.document(sha256) == nil)
    }

    @Test func personalDetailsMayBeKeptSecretsMayNot() {
        #expect(KnowledgeText.looksPrivate("Write to jane@acme.org"))
        #expect(!KnowledgeText.looksSecret("Write to jane@acme.org"))
        #expect(KnowledgeText.looksSecret("password: hunter2-hunter2"))
        #expect(KnowledgeText.looksPrivate("password: hunter2-hunter2"))
        for told in ["Remember the wifi password is Tiger2026!", "Retiens que le mot de passe du wifi est Tigre2026", "Merk dir: das Passwort ist Tiger2026",
                     "Remember the API key is a8f3k2m9x1q7", "Retiens le mot de passe du wifi, c'est hunter2", "Retiens que mon code PIN est 4821"] {
            #expect(KnowledgeText.looksSecret(told), "\(told)")
        }
        for told in ["Le mot de passe est dans 1Password", "The password is required at each launch", "The token limit is 2048",
                     "The access token lifetime is 3600 seconds", "The token budget is 3,000-byte wide", "The API key is in config2.json"] {
            #expect(!KnowledgeText.looksSecret(told), "\(told)")
        }
        let quoted = Self.fact(proofs: [.typed(quote: "Keep this password: hunter2-hunter2", day: "2026-12-04")])
        guard case .invalid = KnowledgeStore.Loaded().refusal(of: quoted, now: 1, macOS: 27, for: .keeping) else { Issue.record("kept"); return }
    }
}
