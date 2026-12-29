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
        Agreement.Note(at: time, message: message, place: place(isLead: isLead, own: own), question: asked.isEmpty ? .unknown : .toMerge(asked))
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
        _ lines: [Agreement.Line?], on merge: Agreement.Merge, began: TimeInterval = 1, others: [Agreement.Line?] = []
    ) -> Agreement.Verdict? {
        var log = Agreement.Log([.began(at: began)] + lines, others: [others])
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
        #expect(verdict([], on: merge(lamp), others: [.note(note("merge the lamp", at: 150))]) == .unclear)
    }

    /// A space created since is no gap; a line missing in any space is one.
    @Test func aGapInAnotherSpaceIsNeverNone() {
        let later = Agreement.Line.note(note("hello", at: 260))
        #expect(verdict([], on: merge(lamp), others: [.began(at: 150)]) == Agreement.Verdict.none)
        #expect(verdict([], on: merge(lamp), others: [.began(at: 1), nil, later]) == .unclear)
        #expect(verdict([], on: merge(lamp), others: [.gap(at: 150)]) == .unclear)
        #expect(verdict([], on: merge(lamp), others: [nil]) == .unclear)
    }

    @Test func aStopToAnotherSpacesLeadRefusesNothingHere() {
        #expect(verdict([], on: merge(lamp), others: [.note(note("stop", at: 150))]) == .unclear)
    }

    /// GitHub's clock is another.
    @Test(arguments: [97, 202]) func aWordWithinAFewSecondsOfTheTimesIsUnclear(time: TimeInterval) {
        #expect(verdict([.note(note("stop", at: time))], on: merge(lamp)) == .unclear)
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
        let sheet = Agreement.Note(queueAt: 150, .yes, [.init(lamp, head: "h1"), .init(shade, head: "h5")])
        var log = Agreement.Log([.began(at: 1), .note(sheet)])
        #expect(log.judge([merge(lamp), merge(shade, head: "h5", mergedAt: 210)], at: 900).map(\.verdict) == [.agreed, .agreed])
    }

    /// IntentAfterCall
    @Test func theQueuesOwnUpdateKeepsTheVersion() {
        let yes = note("yes", at: 150, asked: [.init(lamp, head: "h1")])
        let intent = Agreement.Line.intent(.init(at: 190, pullRequest: lamp, heads: ["H1", "h2"], isRefused: false))
        #expect(verdict([.note(yes), intent], on: merge(lamp, head: "h2")) == .agreed)
        #expect(verdict([.note(yes)], on: merge(lamp, head: "h2"), others: [.began(at: 1), intent]) == .agreed)
        #expect(verdict([.note(yes)], on: merge(lamp, head: "h2")) == .changed)
    }

    @Test func aTaskThatQueuesItsPullRequestSaysNothingForTheUser() {
        let intent = Agreement.Line.intent(.init(at: 190, pullRequest: lamp, heads: ["h1"], isRefused: false, isAskedByTask: true))
        var log = Agreement.Log([.began(at: 1), intent])
        let judged = log.judge([merge(lamp)], at: 900)
        #expect(judged.map(\.verdict) == [.none])
        #expect(judged.map(\.isAskedByTask) == [true])
    }

    /// EndsAtTheCall
    @Test func aStopAfterACallGitHubRefusedIsSeen() {
        let yes = note("yes", at: 150, asked: [.init(lamp, head: "h1")])
        let calls = [false, true].map { Agreement.Line.intent(.init(at: 160, pullRequest: lamp, heads: ["h1"], isRefused: $0)) }
        var log = Agreement.Log([.began(at: 1), .note(yes)] + calls + [.note(note("stop", at: 170))])
        let judged = log.judge([merge(lamp)], at: 900)
        #expect(judged.map(\.verdict) == [.refused])
        #expect(judged.map(\.isByQueue) == [false])
    }

    @Test func stoppingTheQueueTakesItsYesBack() {
        let clicks = [Agreement.Word.yes, .no].enumerated().map { index, word in
            Agreement.Line.note(.init(queueAt: 150 + TimeInterval(index), word, [.init(lamp, head: "h1")]))
        }
        #expect(verdict(clicks, on: merge(lamp)) == .refused)
        #expect(verdict(clicks, on: merge(shade)) == Agreement.Verdict.none, "no word to an agent")
    }

    /// The first call's answer never came: it may be the one that merged.
    @Test func aRefusalIsOfTheLastCallOnly() {
        let calls = [false, false, true].enumerated().map { index, isRefused in
            Agreement.Line.intent(.init(at: 160 + TimeInterval(index), pullRequest: lamp, heads: ["h1"], isRefused: isRefused))
        }
        var log = Agreement.Log([.began(at: 1)] + calls)
        #expect(log.judge([merge(lamp)], at: 900).map(\.isByQueue) == [true])
    }

    @Test func aMergeLongAfterTheQueuesFailedOneIsNotTheQueues() {
        let yes = note("yes", at: 5_000, asked: [.init(lamp, head: "h1")])
        var log = Agreement.Log([.began(at: 1), .intent(.init(at: 190, pullRequest: lamp, heads: ["h1"], isRefused: false)), .note(yes)])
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
        let sheet = Agreement.Note(queueAt: 150, .yes, [.init(lamp, head: "h1")])
        let lines: [Agreement.Line] = [
            .began(at: 1), .note(note("yes", at: 2, asked: [.init(lamp, head: "h1")])), .note(sheet),
            .intent(.init(at: 190, pullRequest: lamp, heads: ["h1"], isRefused: false)), .read(at: 900, repository: Self.repository),
        ]
        #expect(try JSONDecoder().decode([Agreement.Line].self, from: JSONEncoder().encode(lines)) == lines)
    }

    @Test(arguments: [
        (nil, nil, nil), (10, nil, "pushed"), (nil, 10, "read"), (10, 20, "read"), (20, 10, "pushed"),
        // Learned after the question: the head may have moved before it.
        (60, 10, nil), (60, nil, nil), (10, 60, nil),
    ] as [(TimeInterval?, TimeInterval?, String?)])
    func theHeadOnScreenIsTheOneKnownWhenAsked(pushed: TimeInterval?, read: TimeInterval?, head: String?) {
        #expect(Agreement.headOnScreen(
            askedAt: 50, pushed: pushed.map { .init("pushed", at: $0) }, read: read.map { .init("read", at: $0) }
        ) == head)
    }
}

struct AgreementPhrasesTests {
    private func word(_ message: String, answering question: Agreement.Question? = nil) -> Agreement.Word {
        let place = Agreement.Note.Place(workspaceID: "w", agentUUID: nil, isLead: true, pullRequest: nil)
        let asked = Agreement.Version(Agreement.PullRequest(repository: "acme/lamp", number: 12), head: "h1")
        return Agreement.Note(at: 1, message: message, place: place, question: question ?? .toMerge([asked])).word
    }

    @Test(arguments: [
        "yes", "Yess!", "ok go", "okay, merge it please", "LGTM", "oui vas-y", "d’accord", "ouiii", "sí, dale", "ja bitte", "va bene, sì",
        "ship it", "yes merge both", "do it", "all pass, merge it", "ok 👍", "ok 👍🏽", "✅ yes",
    ])
    func aWholeYesIsOne(message: String) { #expect(word(message) == .yes) }

    @Test(arguments: ["no", "nooo", "stop", "wait", "not yet", "non merci", "attends", "nein danke", "don't do it"])
    func aWholeNoIsOne(message: String) { #expect(word(message) == .no) }

    @Test(arguments: [
        "ne merge pas", "don't merge", "stop, don't merge", "ok don't merge yet", "stop the merge", "cancel the merge queue", "stop merging",
        "don't merge 👎",
    ])
    func aNoToTheMergeIsOneWhateverWasAsked(message: String) {
        #expect([word(message), word(message, answering: .somethingElse), word(message, answering: .unknown)] == [.no, .no, .no])
    }

    @Test func otherAnswersNeedTheirQuestion() {
        #expect(["yes", "no", "stop", "do it"].map { word($0, answering: .somethingElse) } == [.other, .other, .other, .other])
        #expect(["yes", "no", "stop", "don't do that"].map { word($0, answering: .unknown) } == [.other, .other, .no, .other])
    }

    @Test(arguments: [
        "", "yse", "okk but rename it", "yes after the tests", "ok?", "no, merge it", "no, do it", "don't queue it, merge it",
        "yes no", "don't wait", "yes #13", "/ship", "!ok", "yes 👎", "don't merge ❓", "stop merging？",
        "thanks", "why not", "is it ok",
        "yes yes yes yes yes yes yes yes yes yes yes yes yes yes yes yes yes",
    ])
    func anythingElseIsLeftToTheUser(message: String) { #expect(word(message) == .other) }

    @Test(arguments: [
        ("Shall I merge #12?", [12]), ("Want me to merge PR #12 and #13 now?", [12, 13]), ("Je merge #12, #13 et #14 ?", [12, 13, 14]),
        ("OK to queue pull requests #12 and #13?", [12, 13]), ("Merge #12 into main?", [12]),
        ("Done. CI is green. Shall I merge #12?", [12]), ("**Shall I merge `#12`?**", [12]),
        ("Shall I merge [#12](https://github.com/acme/lamp/pull/12)?", [12]),
        ("Est-ce que je fusionne la PR #12 ?", [12]), ("Should I merge https://github.com/acme/lamp/pull/12?", [12]),
        ("Ready to merge PR #12?", [12]), ("The tests of #11 pass. Shall I start the merge train with #12 and #13?", [12, 13]),
        ("Tu veux que je merge #12 maintenant ?", [12]), ("¿Quieres que fusione #12?", [12]), ("Can I go ahead and merge #12?", [12]),
    ])
    func aQuestionToMergeNamesItsPullRequests(question: String, numbers: [Int]) {
        #expect(Agreement.mergesAsked(in: question).map(\.number) == numbers)
    }

    @Test(arguments: [
        "Should I rebase #12?", "Merge #12.", "Should I wait before merging #12?", "Shall I hold off and not merge #12?", "Merge main into #12?",
        "Shall I merge #12's fix?", "Merge #12 into feat/shade?", "Shall I merge it?", "Is #12 ready?", "Je ne merge pas #12 ?",
        "Shall I merge #12 or #13?", "Shall I merge #12 or wait for the tests?", "Should I merge #12 once CI is green?",
        "Shall I merge #12 (pending your review)?", "Once CI is green:\nmerge #12?", "If CI passes, shall I merge #12?",
        "Shall I queue #12 for review?", "Did you merge #12?",
        "After CI, the review, etc. shall I merge #12?", "After CI etc.  shall I merge #12?", "He asked. \"Shall I merge #12?\"",
        "Should I delay merging #12?", "Should I drop the plan to merge #12?", "Should I check whether merging #12 breaks main?",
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

    /// "only once CI is green\", Enter, "ok", Enter.
    @Test func aLineThatGoesOnIsNotTheWholeMessage() {
        #expect(line(["y", "e", "s", "\\"]) == nil)
        #expect(line(["n", "o", "\\", "\r", "o", "k"]) == nil)
        #expect(line(["n", "o", "\\", "\r", "o", "k", "\r", "y"]) == "y")
    }

    @Test(arguments: [(["1"], true), (["\r"], true), (["\u{1B}[B", "\r"], true), (["n", "o", "\r"], false)])
    func aDialogsKeysLeaveTheDraftInThePrompt(keys: [String], areKnown: Bool) {
        func line(after draft: String, _ rest: String) -> String? {
            var input = TypedInput(since: 0)
            for letter in draft { input.note(Data(String(letter).utf8), sends: false, at: 0) }
            for key in keys { input.noteInDialog(Data(key.utf8), sends: key == "\r", isAnswer: ["1", "\r"].contains(key), at: 1) }
            for letter in rest { input.note(Data(String(letter).utf8), sends: false, at: 2) }
            return input.typedLine
        }
        #expect(line(after: "", "yes") == (areKnown ? "yes" : nil))
        #expect(line(after: "after CI, ", "ok") == (areKnown ? "after CI, ok" : nil))
    }

    @Test func aPasteNiruxSentIsNoPartOfTheNextLine() {
        var input = TypedInput(since: 0)
        input.note(Data("\u{1B}[200~[Nirux Mission] done\u{1B}[201~".utf8), sends: false, at: 0)
        input.noteEnterByNirux()
        for letter in "yes" { input.note(Data(String(letter).utf8), sends: false, at: 1) }
        #expect(input.typedLine == "yes")
    }
}
