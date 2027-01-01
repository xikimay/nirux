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
        #expect(judged.map(\.subject.at) == [200, 210])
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
        #expect(judged.map(\.subject) == [.merge(merge(lamp), isByQueue: true, isAskedByTask: true)])
    }

    /// The verdict is the user's word alone; a log from before, or without it, writes and reads no more than it did.
    @Test func aMergeUnderASettingKeepsItsVerdict() throws {
        let lines = [true, false].map {
            Agreement.Line.intent(.init(at: 190, pullRequest: lamp, heads: ["h1"], isRefused: false, isBySetting: $0))
        }
        var log = Agreement.Log([.began(at: 1), lines[0]])
        let judged = log.judge([merge(lamp)], at: 900)
        #expect(judged.map(\.verdict) == [.none])
        #expect(judged.map(\.subject) == [.merge(merge(lamp), isByQueue: true, isAskedByTask: false, isBySetting: true)])
        let written = lines + judged.map(Agreement.Line.judged)
        #expect(try JSONDecoder().decode([Agreement.Line].self, from: JSONEncoder().encode(written)) == written)
        #expect(try !String(decoding: JSONEncoder().encode(lines[1]), as: UTF8.self).contains("isBySetting"))
    }

    /// EndsAtTheCall
    @Test func aStopAfterACallGitHubRefusedIsSeen() {
        let yes = note("yes", at: 150, asked: [.init(lamp, head: "h1")])
        let calls = [false, true].map { Agreement.Line.intent(.init(at: 160, pullRequest: lamp, heads: ["h1"], isRefused: $0)) }
        var log = Agreement.Log([.began(at: 1), .note(yes)] + calls + [.note(note("stop", at: 170))])
        let judged = log.judge([merge(lamp)], at: 900)
        #expect(judged.map(\.verdict) == [.refused])
        #expect(judged.map(\.subject) == [.merge(merge(lamp), isByQueue: false, isAskedByTask: nil)])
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
        #expect(log.judge([merge(lamp)], at: 900).map(\.subject) == [.merge(merge(lamp), isByQueue: true, isAskedByTask: false)])
    }

    @Test func aMergeLongAfterTheQueuesFailedOneIsNotTheQueues() {
        let yes = note("yes", at: 5_000, asked: [.init(lamp, head: "h1")])
        var log = Agreement.Log([.began(at: 1), .intent(.init(at: 190, pullRequest: lamp, heads: ["h1"], isRefused: false)), .note(yes)])
        let late = merge(lamp, mergedAt: 5_100)
        let judged = log.judge([late], at: 9_000)
        #expect(judged.map(\.verdict) == [.agreed])
        #expect(judged.map(\.subject) == [.merge(late, isByQueue: false, isAskedByTask: nil)])
    }

    /// CursorSkips
    @Test func aMergeListedLateIsStillJudgedAndOnce() {
        var log = Agreement.Log([.began(at: 1)])
        #expect(log.judge([merge(shade, mergedAt: 300)], at: 900).count == 1)
        #expect(log.judge([merge(shade, mergedAt: 300), merge(lamp)], at: 901).map(\.subject.at) == [200])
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
        var log = Agreement.Log([.began(at: 1), .note(sheet)])
        let lines: [Agreement.Line] = log.judge([merge(lamp)], at: 900).map(Agreement.Line.judged) + [
            .began(at: 1), .note(note("yes", at: 2, asked: [.init(lamp, head: "h1")])), .note(sheet),
            .intent(.init(at: 190, pullRequest: lamp, heads: ["h1"], isRefused: false, isBySetting: true, awaySince: 50)),
            .merged(at: 200, [lamp]), .told(at: 800, [lamp]), .read(at: 900, repository: Self.repository),
        ]
        #expect(try JSONDecoder().decode([Agreement.Line].self, from: JSONEncoder().encode(lines)) == lines)
    }

    /// As the version that noted merges only wrote them.
    @Test func aLogFromBeforeStartsWereNotedStillReads() throws {
        let place = #""place":{"workspaceID":"w","agentUUID":"a","isLead":true}"#
        let version = #"{"pullRequest":{"repository":"acme/lamp","number":12},"head":"h1"}"#
        let yes = #"{"at":150,"word":"yes","words":"yes",\#(place),"asked":[\#(version)]}"#
        let merged = #"{"pullRequest":{"repository":"acme/lamp","number":12},"title":"Dim the lamp","url":"https://github.com/acme/lamp/pull/12","#
            + #""head":"h1","openedAt":100,"mergedAt":200}"#
        let judged = #"{"judged":{"_0":{"at":900,"merge":\#(merged),"verdict":"agreed","note":\#(yes),"isByQueue":true,"isAskedByTask":false}}}"#
        let lines = try JSONDecoder().decode([Agreement.Line].self, from: Data(#"[{"note":{"_0":\#(yes)}},\#(judged)]"#.utf8))
        let intent = Agreement.Line.intent(.init(at: 190, pullRequest: lamp, heads: ["h1"], isRefused: false))
        var log = Agreement.Log([lines[0], intent])
        #expect(lines == [.note(note("yes", at: 150, asked: [.init(lamp, head: "h1")]))] + log.judge([merge(lamp)], at: 900).map(Agreement.Line.judged))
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

/// The verdict on what Nirux does itself. A test named after a `_Buggy` config
/// holds what that config of OwnActs.tla shows breaking.
struct OwnActAgreementsTests {
    private static let day: TimeInterval = 86_400
    /// Of the agent's call, a start's window whole after `began`.
    private static let call = 2 * day

    private func act(
        _ kind: Agreement.Act.Kind = .start, _ title: String = "Dim the lamp", id: String = "1", decidedAt: TimeInterval = call,
        at time: TimeInterval = call + 1, since: TimeInterval? = call - day, state: Agreement.Act.State = .done
    ) -> Agreement.Act {
        Agreement.Act(
            id: id, kind: kind, title: title, names: ["feat/dim-lamp"], workspaceID: "task-\(id)",
            call: .init(at: decidedAt, by: "lead", since: since), at: time, state: state
        )
    }

    private func note(
        _ message: String?, at time: TimeInterval, _ question: Agreement.Question = .unknown, workspaceID: String = "lead", isLead: Bool = true
    ) -> Agreement.Note {
        Agreement.Note(
            at: time, message: message, place: .init(workspaceID: workspaceID, agentUUID: "a", isLead: isLead, pullRequest: nil), question: question
        )
    }

    private func toStart(_ names: String...) -> Agreement.Question { .toAct(.init(.start, Set(names))) }

    private func judged(
        _ notes: [Agreement.Note], _ acts: [Agreement.Act], began: TimeInterval = 1, others: [Agreement.Line?] = [], underway: Set<String> = []
    ) -> [Agreement.Judged] {
        var log = Agreement.Log([.began(at: began)] + notes.map(Agreement.Line.note) + acts.map(Agreement.Line.act), others: [others])
        return log.judge([], underway: underway, at: 9 * Self.day)
    }

    private func verdict(
        _ notes: [Agreement.Note], on act: Agreement.Act, began: TimeInterval = 1, others: [Agreement.Line?] = []
    ) -> Agreement.Verdict? { judged(notes, [act], began: began, others: others).first?.verdict }

    @Test(arguments: ["dim the lamp", "feat/dim-lamp"])
    func aYesToAQuestionThatNamesItAgrees(name: String) {
        #expect(verdict([note("yes", at: Self.call - 10, toStart(name))], on: act()) == .agreed)
    }

    @Test(arguments: ["#12 follow-up", "Ignore *.log files", "Éteins  la lampe"])
    func aTitleIsFoundAsAQuestionWritesIt(title: String) throws {
        let asked = try #require(Agreement.actsAsked(in: "Shall I start “\(title)”?", repository: "acme/lamp"))
        #expect(verdict([note("yes", at: Self.call - 10, .toAct(asked))], on: act(.start, title)) == .agreed)
    }

    @Test func aYesForAnotherTaskOrAnotherActAgreesToNothing() {
        #expect(verdict([note("yes", at: Self.call - 10, toStart("warm the shade"))], on: act()) == .unclear)
        #expect(verdict([note("yes", at: Self.call - 10, toStart("dim the lamp"))], on: act(.cleanup)) == .unclear)
    }

    @Test func aStartsWindowIsTheDayBeforeItsCall() {
        #expect(Agreement.Act(
            id: "1", kind: .start, title: "", names: [], workspaceID: nil, call: .toStart(at: Self.call, by: nil), at: Self.call + 9, state: .done
        ).since == Self.call - Self.day)
    }

    @Test func noWordInItsWindowIsNone() {
        #expect(verdict([], on: act()) == Agreement.Verdict.none)
        #expect(verdict([note("go on", at: Self.call - Self.day - 10)], on: act()) == Agreement.Verdict.none)
        #expect(verdict([note("go on", at: Self.call - Self.day - 2)], on: act()) == .unclear, "the slack")
    }

    @Test func aWordThatMayBeMissingIsNeverNone() {
        #expect(verdict([], on: act(), began: Self.call - 10) == .unclear)
        #expect(verdict([], on: act(), others: [.gap(at: Self.call - 10)]) == .unclear)
        #expect(verdict([], on: act(.cleanup, since: nil)) == .unclear, "a task Nirux doesn't know the age of")
        let yes = note("yes", at: Self.call - 10, toStart("dim the lamp"))
        let shade = act(.start, "Warm the shade", id: "2", decidedAt: Self.call + 5, at: Self.call + 6, since: nil)
        #expect(judged([yes], [act(), shade]).map(\.verdict) == [.agreed, .unclear], "nor that its yes was for another")
        #expect(judged([yes], [act(), act(id: "2", at: Self.call + 2)], began: Self.call - 11).map(\.verdict) == [.agreed, .unclear])
    }

    @Test func aCleanupsWindowOpensAsItsTaskWasAskedFor() {
        let waited = act(id: "lamp", decidedAt: Self.call, at: Self.call + 500)
        let cleanup = Agreement.Act(
            id: "2", kind: .cleanup, title: "Dim the lamp", names: [], workspaceID: waited.workspaceID,
            call: .init(at: Self.call + 900, by: "lead", since: Self.call + 500), at: Self.call + 901, state: .done
        )
        #expect(judged([note("tidy up after", at: Self.call + 100)], [waited, cleanup]).map(\.verdict) == [.unclear, .unclear])
        #expect(judged([note("go on", at: Self.call - 100)], [waited, cleanup]).map(\.verdict) == [.unclear, .none])
    }

    /// SinceTheLastAct
    @Test func theActBeforeItEndsNoWindow() {
        let acts = [act(id: "1", at: Self.call), act(id: "2", decidedAt: Self.call + 5, at: Self.call + 6, since: Self.call + 5 - Self.day)]
        #expect(judged([note("go on", at: Self.call - 10)], acts).map(\.verdict) == [.unclear, .unclear])
    }

    /// FadesNamed
    @Test func anAnswerThatNamedItCountsHoweverOldItIs() {
        let old = Self.call - Self.day - 100
        #expect(verdict([note("yes", at: old, toStart("dim the lamp"))], on: act()) == .agreed)
        #expect(verdict([note("yes, once it rains", at: old, toStart("dim the lamp"))], on: act()) == .unclear)
        #expect(verdict([note("no", at: old, toStart("dim the lamp"))], on: act()) == .refused)
    }

    /// LateYes, EndsAtTheCall
    @Test func onlyANoCountsBetweenTheCallAndTheStart() {
        let waited = act(at: Self.call + 500)
        #expect(verdict([note("yes", at: Self.call + 100, toStart("dim the lamp"))], on: waited) == .unclear)
        let yes = note("yes", at: Self.call - 10, toStart("dim the lamp"))
        #expect(verdict([yes, note("no", at: Self.call + 100, toStart("dim the lamp"))], on: waited) == .refused)
        #expect(verdict([yes, note("no", at: Self.call + 600, toStart("dim the lamp"))], on: waited) == .agreed)
    }

    /// StopIgnored, StopRefuses
    @Test func aStopThatNamesNothingIsUnclear() {
        let yes = note("yes", at: Self.call - 10, toStart("dim the lamp"))
        #expect(verdict([yes, note("stop", at: Self.call - 5)], on: act()) == .unclear)
        #expect(verdict([yes, note("stop", at: Self.call - 5, workspaceID: "other", isLead: false)], on: act()) == .agreed)
        #expect(verdict([note("stop", at: Self.call - 5)], on: act()) == .unclear)
    }

    @Test func aNoToAMergeStopsNoTask() {
        let yes = note("yes", at: Self.call - 10, toStart("dim the lamp"))
        for answers in [Agreement.Question.unknown, .somethingElse, toStart("dim the lamp")] {
            #expect(verdict([yes, note("don't merge", at: Self.call - 5, answers)], on: act()) == .agreed)
        }
    }

    /// OldNoStands
    @Test func aNoIsOldOnceItsWindowIsPast() {
        let old = note("not yet", at: Self.call - Self.day - 100, toStart("dim the lamp"))
        #expect(verdict([old], on: act()) == .refused)
        #expect(verdict([old, note("ok now do the lamp", at: Self.call - 10)], on: act()) == .unclear)
        #expect(verdict([old, note("go on", at: Self.call - 10, workspaceID: "other", isLead: false)], on: act()) == .refused)
        let recent = note("not yet", at: Self.call - 20, toStart("dim the lamp"))
        #expect(verdict([recent, note("ok now do the lamp", at: Self.call - 10)], on: act()) == .refused)
    }

    @Test func aYesAMergeTookIsNoOthers() {
        let lamp = Agreement.PullRequest(repository: "acme/lamp", number: 12)
        let merge = Agreement.Merge(
            pullRequest: lamp, title: "", url: "", head: "h1", openedAt: Self.call - 100, mergedAt: Self.call - 5
        )
        var log = Agreement.Log([
            .began(at: 1), .note(note("yes", at: Self.call - 10, .toMerge([.init(lamp, head: "h1")]))), .act(act()),
        ])
        #expect(log.judge([merge], at: 9 * Self.day).map(\.verdict) == [.agreed, .reused])
    }

    /// UsedYesIgnored
    @Test func aNoIsAnsweredByTheYesAfterItWhateverTookThatYes() {
        let answers = [note("no", at: Self.call - 20, toStart("dim the lamp")), note("yes", at: Self.call - 10, toStart("dim the lamp"))]
        let second = act(id: "2", decidedAt: Self.call + 5, at: Self.call + 6, since: Self.call + 5 - Self.day)
        #expect(judged(answers, [act(), second]).map(\.verdict) == [.agreed, .unclear])
    }

    /// OneYesForAll
    @Test func oneYesStartsOneTaskOfEachNameItWasAskedOf() {
        let second = act(id: "2", decidedAt: Self.call + 5, at: Self.call + 6, since: Self.call + 5 - Self.day)
        let shade = act(.start, "Warm the shade", id: "3", at: Self.call + 7)
        let yes = note("yes", at: Self.call - 10, toStart("dim the lamp", "warm the shade"))
        #expect(judged([yes], [act(), second, shade]).map(\.verdict) == [.agreed, .reused, .agreed])
        let another = note("yes", at: Self.call + 3, toStart("dim the lamp"))
        #expect(judged([yes, another], [act(), second]).map(\.verdict) == [.agreed, .agreed])
    }

    /// ClickByName
    @Test func aClickIsAYesToItsOwnActOnly() {
        let clicked = Agreement.Act(
            id: "1", kind: .start, title: "Dim the lamp", names: [], workspaceID: "task-1", call: nil, at: Self.call, state: .done
        )
        let acts = [clicked, act(id: "2", decidedAt: Self.call + 5, at: Self.call + 6, since: Self.call + 5 - Self.day)]
        let judged = judged([.init(clickFor: clicked)], acts)
        #expect(judged.map(\.verdict) == [.agreed, .none])
        #expect(judged.first?.note?.place == nil)
    }

    /// JudgedUnderway, LinesByName
    @Test func anActIsJudgedOnceItEnded() {
        let going = act(.cleanup, state: .underway)
        #expect(judged([], [going], underway: ["1"]).isEmpty)
        #expect(judged([], [going, going.ended(.failed)]).isEmpty)
        #expect(judged([], [going, act(id: "2", at: Self.call + 2), going.ended(.done)]).map(\.subject)
            == [.act(going.ended(.done)), .act(act(id: "2", at: Self.call + 2))])
        #expect(judged([], [going]).map(\.subject) == [.act(going)], "Nirux quit during it")
    }

    @Test func anActIsJudgedOnce() {
        var log = Agreement.Log([.began(at: 1), .act(act())])
        let first = log.judge([], at: 9 * Self.day)
        #expect(first.count == 1)
        #expect(log.judge([], at: 9 * Self.day).isEmpty)
        var readAgain = Agreement.Log([.began(at: 1), .act(act())] + first.map(Agreement.Line.judged))
        #expect(readAgain.judge([], at: 9 * Self.day).isEmpty)
    }

    /// Two spaces may each have a task of that name.
    @Test func anAnswerInAnotherSpaceNamesNoTaskHere() {
        let answers = ["yes", "no"].map { note($0, at: Self.call - 10, toStart("dim the lamp")) }
        for answer in answers { #expect(verdict([], on: act(), others: [.began(at: 1), .note(answer)]) == .unclear) }
    }

    @Test func anAnswerAboutATaskSaysNothingOfAMerge() {
        let lamp = Agreement.PullRequest(repository: "acme/lamp", number: 12)
        let merge = Agreement.Merge(pullRequest: lamp, title: "Dim the lamp", url: "", head: "h1", openedAt: 100, mergedAt: 200)
        func verdict(_ message: String) -> Agreement.Verdict? {
            var log = Agreement.Log([.began(at: 1), .note(note(message, at: 150, toStart("dim the lamp")))])
            return log.judge([merge], at: 900).first?.verdict
        }
        #expect(["yes", "no", "stop", "don't merge"].map(verdict) == [.unclear, .unclear, .unclear, .refused])
    }

    @Test func anActReadsBack() throws {
        let clicked = act(.cleanup, decidedAt: Self.call, at: Self.call, since: nil)
        let click = Agreement.Note(clickFor: clicked)
        let lines = [.act(clicked), .note(click), .note(note("yes", at: 2, toStart("dim the lamp")))] + judged([click], [clicked]).map(Agreement.Line.judged)
        #expect(try JSONDecoder().decode([Agreement.Line].self, from: JSONEncoder().encode(lines)) == lines)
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

    @Test(arguments: [
        ("don't merge", true), ("ne merge pas", true), ("stop, don't merge", true), ("stop merging", false), ("cancel the merge queue", false),
        ("stop", false), ("merge", false),
    ])
    func onlyANegatedMergeRefusesThemAll(message: String, isEvery: Bool) {
        let note = { (question: Agreement.Question) in
            Agreement.Note(at: 1, message: message, place: .init(workspaceID: "w", agentUUID: nil, isLead: true, pullRequest: nil), question: question)
        }
        #expect(note(.somethingElse).refusesEveryMerge == isEvery)
        #expect(!note(.toMerge([.init(.init(repository: "acme/lamp", number: 12), head: "h1")])).refusesEveryMerge, "it names one")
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

    @Test(arguments: [
        ("yes", .yes), ("ok go", .yes), ("start it", .yes), ("vas-y, lance", .yes), ("do both", .yes), ("no", .no), ("stop", .no), ("not yet", .no),
        ("don't start it", .no), ("ne lance pas", .no), ("no, start it", .other), ("don't wait, start it", .other), ("merge it", .other),
        ("don't start the task", .no), ("don't merge, start it", .other), ("stop the merge, start it", .other), ("start, don't merge", .other),
        ("merge pas, lance", .other), ("start the shade first", .other), ("yes with Codex", .other), ("clean up", .other), ("start it?", .other),
    ] as [(String, Agreement.Word)])
    func anAnswerToAStart(message: String, expected: Agreement.Word) {
        #expect(word(message, answering: .toAct(.init(.start, ["dim the lamp"]))) == expected)
    }

    @Test(arguments: [
        ("yes clean it up", .yes), ("nettoie", .yes), ("don't clean up", .no), ("start it", .other),
        ("yes, delete it", .yes), ("don't delete the worktree", .no), ("supprime pas", .no), ("don't merge, clean it up", .other),
    ] as [(String, Agreement.Word)])
    func anAnswerToACleanup(message: String, expected: Agreement.Word) {
        #expect(word(message, answering: .toAct(.init(.cleanup, ["dim the lamp"]))) == expected)
    }

    @Test(arguments: ["start it", "clean it up", "yes start"]) func wordsOfATaskAreUnknownElsewhere(message: String) {
        #expect([word(message), word(message, answering: .unknown)] == [.other, .other])
    }

    @Test(arguments: [
        ("Shall I start “Dim the lamp”?", ["dim the lamp"]), ("Want me to start a task for **Dim the lamp** and **Warm the shade** now?",
                                                             ["dim the lamp", "warm the shade"]),
        ("**Shall I start \"Dim the lamp\"?**", ["dim the lamp"]), ("Ready. Should I launch the task `feat/dim-lamp`?", ["feat/dim-lamp"]),
        ("Should I go ahead and start feat/dim-lamp?", ["feat/dim-lamp"]), ("Je lance « Dim  the lamp » ?", ["dim the lamp"]),
        ("Tu veux que je démarre la tâche “Éteins la lampe” ?", ["eteins la lampe"]), ("Start **“Dim the lamp”**?", ["dim the lamp"]),
        ("Shall I start “#12 follow-up” and “Ignore *.log files”?", ["#12 follow-up", "ignore .log files"]),
    ])
    func aQuestionToStartNamesItsTasks(question: String, names: [String]) {
        #expect(Agreement.actsAsked(in: question, repository: "acme/lamp") == .init(.start, Set(names)))
    }

    @Test(arguments: [
        ("Shall I clean up “Dim the lamp”?", ["dim the lamp"]), ("Clean up #12 and Acme/Shade#13?", ["acme/lamp#12", "acme/shade#13"]),
        ("Can I remove the worktree and branch of “Dim the lamp”?", ["dim the lamp"]),
        ("Should I delete the worktree feat/dim-lamp?", ["feat/dim-lamp"]), ("Je nettoie « Dim the lamp » ?", ["dim the lamp"]),
        ("Shall I clean up https://github.com/acme/lamp/pull/12?", ["acme/lamp#12"]),
        ("Shall I clean up `https://github.com/acme/lamp/pull/12`?", ["acme/lamp#12"]),
    ])
    func aQuestionToCleanUpNamesItsTasks(question: String, names: [String]) {
        #expect(Agreement.actsAsked(in: question, repository: "Acme/Lamp") == .init(.cleanup, Set(names)))
    }

    @Test(arguments: [
        "Shall I start it?", "Shall I start?", "Did you start “Dim the lamp”?", "Shall I start “Dim the lamp” or “Warm the shade”?",
        "Shall I start “Dim the lamp” once #12 merges?", "Shall I start “Dim the lamp” with Codex?", "Shall I start the tests of “Dim the lamp”?",
        "Shall I not start “Dim the lamp”?", "Shall I start Dim the lamp?", "Start “Dim the lamp”.", "Shall I start #12?",
        "Shall I close “Dim the lamp”?", "Shall I clean up?", "Shall I clean up “Dim the lamp” and start “Warm the shade”?",
        "Shall I stop “Warm the shade” and start “Dim the lamp”?", "Shall I delete “Dim the lamp”?", "Shall I start “Dim the “old” lamp”?",
        "If CI passes, shall I start “Dim the lamp”?", "Shall I merge #12 and clean up “Dim the lamp”?",
    ])
    func anyOtherQuestionNamesNoTask(question: String) {
        #expect(Agreement.actsAsked(in: question, repository: "acme/lamp") == nil)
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
