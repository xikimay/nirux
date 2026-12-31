import NiruxCore
import XCTest
@testable import Nirux

final class AgreementLogTests: XCTestCase {
    private static let lamp = Agreement.PullRequest(repository: "acme/widgets", number: 12)
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-agreements-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func note(at time: TimeInterval) -> Agreement.Line {
        let place = Agreement.Note.Place(workspaceID: "w", agentUUID: "a", isLead: true, pullRequest: nil)
        return .note(Agreement.Note(at: time, message: nil, place: place, question: .unknown))
    }

    private func judge(_ log: AgreementLog, others: [String] = []) -> Agreement.Verdict? {
        let merge = Agreement.Merge(pullRequest: Self.lamp, title: "Lamp", url: "", head: "h1", openedAt: 100, mergedAt: 200)
        return log.judge([merge], read: ["acme/widgets"], isWhole: true, spaceID: "space", others: others, at: 900, stateDirectory: root)
            .judged.first?.verdict
    }

    func testAVerdictIsKeptAndTheNextReadStartsADayBefore() {
        let log = AgreementLog()
        log.begin(spaceIDs: ["space"], at: 50, stateDirectory: root)
        XCTAssertEqual(judge(log), Agreement.Verdict.none)
        let again = AgreementLog().judge([], read: [], isWhole: true, spaceID: "space", others: [], at: 901, stateDirectory: root)
        XCTAssertEqual(again.judged.map(\.verdict), [.none])
        XCTAssertEqual(again.readsMerges(of: "acme/widgets"), 50)
    }

    private static let start = Agreement.Act(
        id: "1", kind: .start, title: "Lamp", names: [], workspaceID: nil, call: .init(at: 249, by: nil, since: 100), at: 250, state: .done
    )

    /// Shown before GitHub's merges are read, one of which took the yes.
    func testAnActsVerdictWaitsForTheMerges() {
        let log = AgreementLog()
        let place = Agreement.Note.Place(workspaceID: "w", agentUUID: "a", isLead: true, pullRequest: nil)
        let yes = Agreement.Note(at: 150, message: "yes", place: place, question: .toMerge([.init(Self.lamp, head: "h1")]))
        log.write([.began(at: 50), .note(yes), .act(Self.start)], spaceID: "space", stateDirectory: root)
        let merge = Agreement.Merge(pullRequest: Self.lamp, title: "Lamp", url: "", head: "h1", openedAt: 100, mergedAt: 200)
        func verdicts(_ merges: [Agreement.Merge], isWhole: Bool) -> [Agreement.Verdict] {
            log.judge(merges, read: [], isWhole: isWhole, spaceID: "space", others: [], at: 900, stateDirectory: root).judged.map(\.verdict)
        }
        XCTAssertEqual(verdicts([], isWhole: false), [.unclear])
        XCTAssertEqual(verdicts([merge], isWhole: true), [.agreed, .reused])
        XCTAssertEqual(verdicts([], isWhole: false), [.agreed, .reused])
    }

    /// One sent from Remote Control is noted some seconds after it was.
    func testAMessageNotedLateCorrectsAFreshVerdict() {
        let log = AgreementLog()
        log.write([.began(at: 50), .act(Self.start)], spaceID: "space", stateDirectory: root)
        func verdicts(at now: TimeInterval) -> [Agreement.Verdict] {
            log.judge([], read: [], isWhole: true, spaceID: "space", others: [], at: now, stateDirectory: root).judged.map(\.verdict)
        }
        XCTAssertEqual(verdicts(at: 251), [.none])
        log.write([note(at: 150)], spaceID: "space", stateDirectory: root)
        XCTAssertEqual(verdicts(at: 400), [.unclear])
    }

    /// A file sits where the space's folder goes: the disk refuses the note.
    func testANoteTheDiskRefusesStillCountsAndIsWrittenLater() throws {
        let log = AgreementLog()
        let projects = root.appendingPathComponent("projects")
        try Data().write(to: projects)
        log.write([note(at: 150)], spaceID: "space", stateDirectory: root)
        XCTAssertEqual(judge(log), .unclear, "never none")

        try FileManager.default.removeItem(at: projects)
        log.flush()
        XCTAssertEqual(log.lines.load(spaceID: "space", stateDirectory: root), [note(at: 150)])
    }

    func testADeletedSpacesRefusedWordsAreNotWrittenLater() throws {
        let log = AgreementLog()
        let projects = root.appendingPathComponent("projects")
        try Data().write(to: projects)
        log.write([note(at: 150)], spaceID: "gone", stateDirectory: root)
        try FileManager.default.removeItem(at: projects)
        log.forget(spaceID: "gone", heir: "space", at: 160, stateDirectory: root)
        log.flush()
        XCTAssertEqual(log.lines.load(spaceID: "gone", stateDirectory: root), [])
        XCTAssertEqual(log.lines.load(spaceID: "space", stateDirectory: root), [.gap(at: 160)])
    }

    /// What it refused may have been lost with the last Nirux.
    func testAFullLogIsNeverNone() {
        let log = AgreementLog(maxFileBytes: 1)
        log.begin(spaceIDs: ["space"], at: 50, stateDirectory: root)
        XCTAssertEqual(judge(log), .unclear)
    }

    func testABusyDiskHoldsNoMessageBack() {
        let log = AgreementLog()
        let busy = DispatchSemaphore(value: 0)
        log.lines.queue.async { busy.wait() }
        log.write([note(at: 150)], spaceID: "space", stateDirectory: root)
        busy.signal()
        XCTAssertEqual(judge(log), .unclear)
    }

    func testAMessageToAnotherSpacesAgentCounts() {
        let log = AgreementLog()
        log.begin(spaceIDs: ["space"], at: 50, stateDirectory: root)
        log.write([note(at: 150)], spaceID: "elsewhere", stateDirectory: root)
        XCTAssertEqual(judge(log, others: ["elsewhere"]), .unclear)
    }

    /// The old lines go; a cut one among those kept still says a message may be missing.
    func testATrimKeepsTheGaps() throws {
        let day: TimeInterval = 86_400
        let log = AgreementLog()
        for line in [Agreement.Line.began(at: 0), note(at: 95 * day)] {
            log.lines.append(line, spaceID: "space", stateDirectory: root, trims: false)
        }
        let file = try XCTUnwrap(log.lines.fileURL(spaceID: "space", stateDirectory: root))
        try (Data(contentsOf: file) + Data("cut\n".utf8)).write(to: file)
        log.begin(spaceIDs: ["space"], at: 100 * day, stateDirectory: root)
        log.flush()
        XCTAssertEqual(log.lines.loadWithGaps(spaceID: "space", stateDirectory: root), [note(at: 95 * day), nil])
    }

    func testALineCutShortSpoilsNoLineAfterIt() throws {
        let log = AgreementLog()
        log.begin(spaceIDs: ["space"], at: 50, stateDirectory: root)
        log.lines.queue.sync {}
        let file = try XCTUnwrap(log.lines.fileURL(spaceID: "space", stateDirectory: root))
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"note":{"_0":{"at":1"#.utf8))
        try handle.close()
        log.write([note(at: 150)], spaceID: "space", stateDirectory: root)
        let lines = log.lines.loadWithGaps(spaceID: "space", stateDirectory: root)
        XCTAssertEqual(lines, [.began(at: 50), nil, note(at: 150)])
    }

    // MARK: GitHub

    private static func page(_ nodes: String, next: String? = nil) -> GitHub.CLI.Output {
        let info = next.map { #"{"hasNextPage":true,"endCursor":"\#($0)"}"# } ?? #"{"hasNextPage":false,"endCursor":null}"#
        let json = #"{"data":{"viewer":{"login":"me"},"repository":{"pullRequests":{"pageInfo":\#(info),"nodes":[\#(nodes)]}}}}"#
        return .init(status: 0, standardOutput: Data(json.utf8), standardError: Data())
    }

    private static func node(
        _ number: Int, day: Int, by login: String = "me", branch: String = "feat/lamp", repository: String = "acme/widgets"
    ) -> String {
        let time = "2026-12-\(day)T10:00:00Z"
        return #"{"number":\#(number),"title":"Lamp","url":"https://github.com/\#(repository)/pull/\#(number)","headRefOid":"H1","#
            + #""headRefName":"\#(branch)","createdAt":"\#(time)","updatedAt":"\#(time)","mergedAt":"\#(time)","mergedBy":{"login":"\#(login)"}}"#
    }

    func testMergesAreReadUntilOlderThanAskedAndOnlyTheUsers() throws {
        let since = try XCTUnwrap(DailyPass.time(fromISO: "2026-12-15T00:00:00Z"))
        let read = Agreement.readMerges(of: "acme/widgets", since: since) { call in
            let second = call.arguments.contains("after=two")
            if call.arguments.contains("after=three") { return .failure(.noAnswer("read too far")) }
            return .success(second ? Self.page(Self.node(3, day: 16) + "," + Self.node(4, day: 14), next: "three")
                : Self.page([
                    Self.node(1, day: 20), Self.node(2, day: 19, by: "someone"), Self.node(5, day: 18, branch: "nirux-train/2026"),
                ].joined(separator: ","), next: "two"))
        }
        XCTAssertEqual(read.merges.map(\.pullRequest.number), [1, 3])
        XCTAssertNil(read.failure)
    }

    func testAPageThatCannotBeReadLosesNoneOfTheOthers() {
        let read = Agreement.readMerges(of: "acme/widgets", since: 0) { call in
            .success(call.arguments.contains("after=two") ? .init(status: 0, standardOutput: Data("{}".utf8), standardError: Data())
                : Self.page(Self.node(1, day: 20), next: "two"))
        }
        XCTAssertEqual(read.merges.map(\.pullRequest.number), [1])
        XCTAssertNotNil(read.failure)
    }

    /// The questions name it as its links do.
    func testARenamedRepositoryHasTheNameOfToday() {
        let read = Agreement.readMerges(of: "acme/old", since: 0) { _ in .success(Self.page(Self.node(1, day: 20))) }
        XCTAssertEqual(read.merges.map(\.pullRequest.repository), ["acme/widgets"])
    }

    // MARK: Words

    func testEachVerdictSaysItInPlainWords() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let place = Agreement.Note.Place(workspaceID: "w", agentUUID: "a", isLead: true, pullRequest: nil)
        let at = now.timeIntervalSince1970 - 60
        let merge = Agreement.Merge(pullRequest: Self.lamp, title: "Lamp", url: "", head: "h1", openedAt: at - 10, mergedAt: at + 1)
        func text(_ notes: [Agreement.Note]) -> String {
            var log = Agreement.Log([.began(at: at - 20)] + notes.map(Agreement.Line.note))
            return log.judge([merge], at: at + 2).first?.text(agent: { _ in "the Lead" }, now: now) ?? ""
        }
        let time = Date(timeIntervalSince1970: at).formatted(date: .omitted, time: .shortened)
        let end = " outside the merge queue"
        func starts(_ text: String, _ words: String, line: UInt = #line) {
            XCTAssertTrue(text.hasPrefix(words + " · merged ") && text.hasSuffix(end), text, line: line)
        }
        func answer(_ message: String, head: String = "h1") -> Agreement.Note {
            Agreement.Note(at: at, message: message, place: place, question: .toMerge([.init(Self.lamp, head: head)]))
        }
        starts(text([answer("yes")]), "You agreed \(time)")
        let later = Agreement.Note(at: at + 0.5, message: nil, place: place, question: .unknown)
        starts(text([answer("yes"), later]), "You agreed \(time), then wrote to the Lead at \(time)")
        starts(text([answer("yes", head: "h0")]), "Changed since your yes at \(time)")
        starts(text([answer("hello there")]), "You wrote to the Lead at \(time)")
        starts(text([answer("no")]), "You said no at \(time)")
        starts(text([]), "Nirux wasn’t asked")
        func click(_ word: Agreement.Word, onCard: Bool = false) -> Agreement.Note {
            Agreement.Note(queueAt: at, word, [.init(Self.lamp, head: "h1")], onCard: onCard)
        }
        starts(text([click(.yes)]), "You agreed \(time) in the merge queue’s sheet")
        starts(text([click(.yes, onCard: true)]), "You agreed \(time) on Nirux’s card")
        starts(text([click(.no, onCard: true)]), "You said no at \(time)")
        starts(text([click(.no)]), "You stopped the merge queue at \(time)")
        let queued = Agreement.Intent(at: at, pullRequest: Self.lamp, heads: ["h1"], isRefused: false, isAskedByTask: true)
        var log = Agreement.Log([.began(at: at - 20), .intent(queued)])
        let line = log.judge([merge], at: at + 2).first?.text(agent: { _ in "the Lead" }, now: now)
        XCTAssertEqual(line?.hasPrefix("No agreement found · queued by its task · merged "), true, line ?? "")
    }

    /// The user's own word reads first; a setting answers for the rest, and nobody is accused of a merge made elsewhere.
    func testAMergeUnderASettingSaysSo() throws {
        let now = 1_790_000_000 as TimeInterval
        let place = Agreement.Note.Place(workspaceID: "w", agentUUID: "a", isLead: true, pullRequest: nil)
        let merge = Agreement.Merge(pullRequest: Self.lamp, title: "Lamp", url: "", head: "h1", openedAt: now - 80, mergedAt: now - 10)
        func row(_ message: String?, isByQueue: Bool = true) throws -> (words: String, symbol: String) {
            let note = message.map {
                Agreement.Line.note(.init(at: now - 60, message: $0, place: place, question: .toMerge([.init(Self.lamp, head: "h1")])))
            }
            let intent = Agreement.Line.intent(.init(at: now - 11, pullRequest: Self.lamp, heads: ["h1"], isRefused: false, isBySetting: true))
            let lines: [Agreement.Line] = [.began(at: now - 99)] + (note.map { [$0] } ?? []) + (isByQueue ? [intent] : [])
            var log = Agreement.Log(lines)
            let judged = try XCTUnwrap(log.judge([merge], at: now).first)
            let words = judged.text(agent: { _ in "the Lead" }, now: Date(timeIntervalSince1970: now)).components(separatedBy: " · ")
            return (try XCTUnwrap(words.first), judged.symbol)
        }
        XCTAssertTrue(try row(nil) == ("Allowed by your setting", "gearshape"))
        XCTAssertTrue(try row("how is it going?") == ("Allowed by your setting", "gearshape"))
        XCTAssertTrue(try row("yes").words.hasPrefix("You agreed "))
        XCTAssertTrue(try row("no").words.hasPrefix("You said no "))
        XCTAssertEqual(try row("no").symbol, "hand.raised")
        XCTAssertEqual(try row(nil, isByQueue: false).words, "Nirux wasn’t asked")
        XCTAssertEqual(try row(nil, isByQueue: false).symbol, "arrow.up.forward.circle")
    }

    func testAnActSaysWhatNiruxDidAndWhoAsked() {
        let day: TimeInterval = 86_400, now = 1_790_000_000 as TimeInterval
        let place = Agreement.Note.Place(workspaceID: "w", agentUUID: "a", isLead: true, pullRequest: nil)
        func row(_ kind: Agreement.Act.Kind, _ state: Agreement.Act.State = .done, _ notes: [Agreement.Note] = []) -> [String?] {
            let act = Agreement.Act(
                id: "1", kind: kind, title: "Lamp", names: [], workspaceID: nil, call: .init(at: now - 2, by: nil, since: now - day), at: now - 1, state: state
            )
            var log = Agreement.Log([.began(at: now - 2 * day)] + notes.map(Agreement.Line.note) + [.act(act)])
            let judged = log.judge([], at: now).first
            return [judged?.title, judged?.text(agent: { _ in "the Lead" }, now: Date(timeIntervalSince1970: now))]
        }
        let time = Date(timeIntervalSince1970: now - 1).formatted(date: .omitted, time: .shortened)
        XCTAssertEqual(row(.start), ["Started “Lamp”", "No word from you in the day before · started \(time)"])
        XCTAssertEqual(row(.cleanup), ["Cleaned up “Lamp”", "No word from you since the task began · cleaned up \(time)"])
        XCTAssertEqual(row(.cleanup, .underway), ["Cleanup of “Lamp”", "No word from you since the task began · Nirux quit during it, at \(time)"])
        let no = Agreement.Note(at: now - 5, message: "no", place: place, question: .toAct(.init(.start, ["lamp"])))
        XCTAssertEqual(row(.start, .done, [no]), ["Started “Lamp”", "You said no at \(time) · started \(time)"])
        XCTAssertEqual(row(.start, .done, [.init(at: now - 5, message: "hello", place: place, question: .unknown)]), [
            "Started “Lamp”", "You wrote to the Lead at \(time) · started \(time)",
        ])
    }
}
