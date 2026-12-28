import Foundation
import NiruxCore
import Testing

/// The verdict on each merge. A test named after a `_Buggy` config of
/// Specs/Agreements holds what that config shows breaking.
struct AgreementsTests {
    private static let repository = "acme/lamp"
    private let lamp = Agreement.PullRequest(repository: repository, number: 12)
    private let shade = Agreement.PullRequest(repository: repository, number: 13)

    private func place(isLead: Bool = true, own: Agreement.PullRequest? = nil) -> Agreement.Note.Place {
        Agreement.Note.Place(workspaceID: "w", agentUUID: "a", isLead: isLead, pullRequest: own)
    }

    private func note(
        _ message: String?, at time: TimeInterval, asked: [Agreement.Version] = [], isLead: Bool = true, own: Agreement.PullRequest? = nil
    ) -> Agreement.Note {
        Agreement.Note(at: time, message: message, place: place(isLead: isLead, own: own), asked: asked)
    }

    private func merge(
        _ pullRequest: Agreement.PullRequest, head: String = "h1", openedAt: TimeInterval = 100, mergedAt: TimeInterval = 200
    ) -> Agreement.Merge {
        Agreement.Merge(
            pullRequest: pullRequest, title: "Dim the lamp", url: "https://github.com/acme/lamp/pull/12", head: head, openedAt: openedAt,
            mergedAt: mergedAt
        )
    }

    private func verdict(
        _ lines: [Agreement.Line?], on merge: Agreement.Merge, began: TimeInterval = 1, others: [Agreement.Note] = []
    ) -> Agreement.Verdict? {
        var log = Agreement.Log([.began(at: began)] + lines, others: others)
        return log.judge([merge], at: 900).first?.verdict
    }

    @Test func aYesForTheMergedVersionAgrees() {
        let yes = note("yes", at: 150, asked: [.init(lamp, head: "h1")])
        #expect(verdict([.note(yes)], on: merge(lamp)) == .agreed)
    }

    /// BindsCurrent
    @Test func aYesForAnotherVersionIsChanged() {
        let yes = note("yes", at: 150, asked: [.init(lamp, head: "h1")])
        #expect(verdict([.note(yes)], on: merge(lamp, head: "h2")) == .changed)
    }

    /// IgnoresTime
    @Test func aYesAfterTheMergeAgreesToNothing() {
        let late = note("yes", at: 260, asked: [.init(lamp, head: "h1")])
        #expect(verdict([.note(late)], on: merge(lamp)) == Agreement.Verdict.none)
    }

    /// OnlyWhenAsked
    @Test func wordsWithNoKnownQuestionAreUnclear() {
        #expect(verdict([.note(note("yes", at: 150))], on: merge(lamp)) == .unclear)
        #expect(verdict([.note(note("dim it a bit first", at: 150))], on: merge(lamp)) == .unclear)
    }

    /// AgentTextCounts
    @Test func wordsNotProvenTypedAgreeToNothing() {
        let pasted = note(nil, at: 150, asked: [.init(lamp, head: "h1")])
        #expect(verdict([.note(pasted)], on: merge(lamp)) == .unclear)
    }

    @Test func noWordSinceItOpenedIsNone() {
        #expect(verdict([], on: merge(lamp)) == Agreement.Verdict.none)
        #expect(verdict([.note(note("yes", at: 50))], on: merge(lamp)) == Agreement.Verdict.none)
    }

    @Test func wordsThatMayBeMissingAreNeverNone() {
        #expect(verdict([], on: merge(lamp), began: 120) == .unclear)
        let gap: [Agreement.Line?] = [nil, .note(note("hello", at: 60))]
        #expect(verdict(gap, on: merge(lamp, openedAt: 50)) == .unclear)
        #expect(verdict(gap, on: merge(lamp)) == Agreement.Verdict.none)
    }

    @Test func wordsToAnotherSpacesAgentAreUnclear() {
        #expect(verdict([], on: merge(lamp), others: [note("merge the lamp", at: 150)]) == .unclear)
    }

    @Test func aYesForAHeadNiruxDidNotKnowIsUnclear() {
        #expect(verdict([.note(note("yes", at: 150, asked: [.init(lamp, head: nil)]))], on: merge(lamp)) == .unclear)
    }

    @Test func theMessageShownIsTheOneNearestToThePullRequest() {
        var log = Agreement.Log([
            .began(at: 1), .note(note("make it warmer", at: 150, isLead: false, own: lamp)), .note(note("hello", at: 160, isLead: false, own: shade)),
        ])
        #expect(log.judge([merge(lamp)], at: 900).first?.note?.at == 150)
    }

    /// StopIgnored
    @Test func aNoIsRefusedWhateverWasSaidBefore() {
        let yes = note("yes", at: 150, asked: [.init(lamp, head: "h1")])
        #expect(verdict([.note(yes), .note(note("stop", at: 160))], on: merge(lamp)) == .refused)
        #expect(verdict([.note(note("no", at: 160, asked: [.init(lamp, head: "h1")]))], on: merge(lamp)) == .refused)
    }

    @Test(arguments: ["stop", "don't merge", "attends"])
    func aStopNeedsNoQuestion(message: String) {
        #expect(verdict([.note(note(message, at: 150))], on: merge(lamp)) == .refused)
    }

    @Test(arguments: ["no", "non", "not yet"])
    func aNoToNoKnownQuestionIsUnclear(message: String) {
        #expect(verdict([.note(note(message, at: 150))], on: merge(lamp)) == .unclear)
    }

    @Test func aNoToAnotherTasksAgentRefusesNothingHere() {
        #expect(verdict([.note(note("stop", at: 150, isLead: false, own: shade))], on: merge(lamp)) == .unclear)
        #expect(verdict([.note(note("stop", at: 150, isLead: false, own: lamp))], on: merge(lamp)) == .refused)
    }

    @Test func otherWordsUndoNoYes() {
        let yes = note("yes", at: 150, asked: [.init(lamp, head: "h1")])
        #expect(verdict([.note(yes), .note(note("and the shade?", at: 160))], on: merge(lamp)) == .agreed)
    }

    /// UsedAfterCall
    @Test func aYesTakenByItsMergeIsReusedForAnother() {
        let yes = note("yes", at: 150, asked: [.init(lamp, head: "h1")])
        var log = Agreement.Log([.began(at: 1), .note(yes)])
        let judged = log.judge([merge(shade, mergedAt: 210), merge(lamp)], at: 900)
        #expect(judged.map(\.verdict) == [.agreed, .reused])
        #expect(judged.map(\.merge.pullRequest) == [lamp, shade])
    }

    @Test func oneSheetAgreesToEachOfItsPullRequests() {
        let sheet = Agreement.Note(confirmedAt: 150, [.init(lamp, head: "h1"), .init(shade, head: "h5")])
        var log = Agreement.Log([.began(at: 1), .note(sheet)])
        #expect(log.judge([merge(lamp), merge(shade, head: "h5", mergedAt: 210)], at: 900).map(\.verdict) == [.agreed, .agreed])
    }

    /// IntentAfterCall
    @Test func theQueuesOwnUpdateKeepsTheVersion() {
        let yes = note("yes", at: 150, asked: [.init(lamp, head: "h1")])
        let intent = Agreement.Intent(at: 190, pullRequest: lamp, heads: ["H1", "h2"])
        #expect(verdict([.note(yes), .intent(intent)], on: merge(lamp, head: "h2")) == .agreed)
        #expect(verdict([.note(yes)], on: merge(lamp, head: "h2")) == .changed)
    }

    @Test func theQueueGoesOnWhatWasSaidBeforeIt() {
        let yes = note("yes", at: 150, asked: [.init(lamp, head: "h1")])
        let intent = Agreement.Intent(at: 190, pullRequest: lamp, heads: ["h1"])
        #expect(verdict([.note(yes), .intent(intent), .note(note("stop", at: 195))], on: merge(lamp)) == .agreed)
    }

    @Test func aMergeLongAfterTheQueuesFailedOneIsNotTheQueues() {
        let yes = note("yes", at: 5_000, asked: [.init(lamp, head: "h1")])
        var log = Agreement.Log([.began(at: 1), .intent(.init(at: 190, pullRequest: lamp, heads: ["h1"])), .note(yes)])
        let judged = log.judge([merge(lamp, mergedAt: 5_100)], at: 9_000)
        #expect(judged.map(\.verdict) == [.agreed])
        #expect(judged.map(\.isByQueue) == [false])
    }

    /// CursorSkips
    @Test func aMergeListedLateIsStillJudgedAndOnce() {
        var log = Agreement.Log([.began(at: 1)])
        #expect(log.judge([merge(shade, mergedAt: 300)], at: 900).count == 1)
        #expect(log.judge([merge(shade, mergedAt: 300), merge(lamp)], at: 901).map(\.merge.pullRequest) == [lamp])
    }

    @Test func aRepositoryIsReadAgainFromADayBeforeItsLastRead() {
        let day: TimeInterval = 86_400
        let log = Agreement.Log([.began(at: day), .read(at: 9 * day, repository: Self.repository)])
        #expect(log.readsMerges(of: "Acme/Lamp") == 8 * day)
        #expect(log.readsMerges(of: "acme/shade") == day)
        #expect(Agreement.Log([]).readsMerges(of: "acme/shade") == nil)
    }

    @Test func onlyARecognisedAnswerKeepsItsWords() {
        let asked = [Agreement.Version(lamp, head: "h1")]
        #expect(note("yes", at: 1, asked: asked).words == "yes")
        #expect(note("stop", at: 1).words == "stop")
        #expect(note("yes", at: 1).words == nil)
        #expect(note("no", at: 1).words == nil)
        #expect(note("the code is 4417", at: 1, asked: asked).words == nil)
    }

    @Test func aLineReadsBack() throws {
        let sheet = Agreement.Note(confirmedAt: 150, [.init(lamp, head: "h1")])
        let lines: [Agreement.Line] = [
            .began(at: 1), .note(note("yes", at: 2, asked: [.init(lamp, head: "h1")])), .note(sheet),
            .intent(.init(at: 190, pullRequest: lamp, heads: ["h1"])), .read(at: 900, repository: Self.repository),
        ]
        #expect(try JSONDecoder().decode([Agreement.Line].self, from: JSONEncoder().encode(lines)) == lines)
    }

    @Test(arguments: [
        (nil, nil, nil), (10, nil, "pushed"), (nil, 10, "read"), (10, 20, "read"), (20, 10, "pushed"),
        // Pushed after the question: it was about the one before.
        (60, 10, "read"), (60, nil, nil),
        // Read after it: the head may have moved before or since.
        (10, 60, nil),
    ] as [(TimeInterval?, TimeInterval?, String?)])
    func theHeadOnScreenIsTheOneKnownWhenAsked(pushed: TimeInterval?, read: TimeInterval?, head: String?) {
        #expect(Agreement.headOnScreen(
            askedAt: 50, pushed: pushed.map { .init("pushed", at: $0) }, read: read.map { .init("read", at: $0) }
        ) == head)
    }
}

struct AgreementPhrasesTests {
    private func word(_ message: String) -> Agreement.Word {
        let place = Agreement.Note.Place(workspaceID: "w", agentUUID: nil, isLead: true, pullRequest: nil)
        let asked = Agreement.Version(Agreement.PullRequest(repository: "acme/lamp", number: 12), head: "h1")
        return Agreement.Note(at: 1, message: message, place: place, asked: [asked]).word
    }

    @Test(arguments: [
        "yes", "Yess!", "ok go", "okay, merge it please", "LGTM", "oui vas-y", "d’accord", "ouiii", "sí, dale", "ja bitte", "va bene, sì", "ship it",
        "yes merge both",
    ])
    func aWholeYesIsOne(message: String) { #expect(word(message) == .yes) }

    @Test(arguments: ["no", "nooo", "stop", "wait", "not yet", "non merci", "attends", "ne merge pas", "don't merge", "nein danke"])
    func aWholeNoIsOne(message: String) { #expect(word(message) == .no) }

    @Test(arguments: [
        "", "yse", "okk but rename it", "yes after the tests", "ok?", "no, merge it", "yes no", "don't wait", "yes #13", "thanks", "why not", "is it ok",
        "yes yes yes yes yes yes yes yes yes yes yes yes yes yes yes yes yes",
    ])
    func anythingElseIsLeftToTheUser(message: String) { #expect(word(message) == .other) }

    @Test(arguments: [
        ("Shall I merge #12?", [12]), ("Want me to merge PR #12 and #13 now?", [12, 13]), ("Je merge #12, #13 et #14 ?", [12, 13, 14]),
        ("OK to queue pull requests #12 (lamp) and #13 (shade)?", [12, 13]), ("Merge #12 into main?", [12]),
        ("Est-ce que je fusionne la PR #12 ?", [12]), ("Should I merge https://github.com/acme/lamp/pull/12?", [12]),
    ])
    func aQuestionToMergeNamesItsPullRequests(question: String, numbers: [Int]) {
        #expect(Agreement.mergesAsked(in: question).map(\.number) == numbers)
    }

    @Test(arguments: [
        "Should I rebase #12?", "Merge #12.", "Should I wait before merging #12?", "Shall I hold off and not merge #12?", "Merge main into #12?",
        "Shall I merge #12's fix?", "Merge #12 into feat/shade?", "Shall I merge it?", "Is #12 ready?", "Je ne merge pas #12 ?",
    ])
    func anyOtherQuestionNamesNone(question: String) {
        #expect(Agreement.mergesAsked(in: question).isEmpty)
    }

    @Test func aPullRequestKeepsItsRepository() {
        #expect(Agreement.mergesAsked(in: "Merge acme/lamp#12 and #13?").map(\.repository) == ["acme/lamp", nil])
        #expect(Agreement.mergesAsked(in: "Merge https://github.com/Acme/Lamp/pull/12/files?").map(\.repository) == ["acme/lamp"])
    }
}

struct TypedLineTests {
    private func line(_ writes: [String]) -> String? {
        var input = TypedInput(since: 0)
        for (index, text) in writes.enumerated() { input.note(Data(text.utf8), sends: text == "\r", at: TimeInterval(index)) }
        return input.typedLine
    }

    @Test func onlyALineTypedKeyByKeyIsKnown() {
        #expect(line(["n", "o", "\r", "y", "e", "z", "\u{7F}", "s"]) == "yes")
        #expect(line(["y", "e", "s", "\r"])?.isEmpty == true)
        #expect(line(["\u{1B}[200~yes\u{1B}[201~"]) == nil)
        #expect(line(["yes please"]) == nil)
        #expect(line(["\u{1B}[A", "y"]) == nil)
        #expect(line(["\u{1B}[200~ye"]) == nil)
    }
}
