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
        return .note(Agreement.Note(at: time, message: nil, place: place, asked: []))
    }

    private func judge(_ log: AgreementLog, others: [String] = []) -> Agreement.Verdict? {
        let merge = Agreement.Merge(pullRequest: Self.lamp, title: "Lamp", url: "", head: "h1", openedAt: 100, mergedAt: 200)
        return log.judge([merge], read: ["acme/widgets"], spaceID: "space", others: others, at: 900, stateDirectory: root)
            .judged.first?.verdict
    }

    func testAVerdictIsKeptAndTheNextReadStartsADayBefore() {
        let log = AgreementLog()
        log.begin(spaceIDs: ["space"], at: 50, stateDirectory: root)
        XCTAssertEqual(judge(log), Agreement.Verdict.none)
        let again = AgreementLog().read(spaceID: "space", others: [], stateDirectory: root)
        XCTAssertEqual(again.judged.map(\.verdict), [.none])
        XCTAssertEqual(again.readsMerges(of: "acme/widgets"), 50)
    }

    /// A file sits where the space's folder goes: the disk refuses the note.
    func testANoteTheDiskRefusesStillCountsAndIsWrittenLater() throws {
        let log = AgreementLog()
        let projects = root.appendingPathComponent("projects")
        try Data().write(to: projects)
        log.write(note(at: 150), spaceID: "space", stateDirectory: root)
        XCTAssertEqual(judge(log), .unclear, "never none")

        try FileManager.default.removeItem(at: projects)
        log.retry()
        XCTAssertEqual(judge(log), .unclear)
        XCTAssertEqual(judge(AgreementLog()), .unclear, "on disk now")
    }

    func testABusyDiskHoldsNoMessageBack() {
        let log = AgreementLog()
        let busy = DispatchSemaphore(value: 0)
        log.lines.queue.async { busy.wait() }
        log.write(note(at: 150), spaceID: "space", stateDirectory: root)
        busy.signal()
        XCTAssertEqual(judge(log), .unclear)
    }

    func testAMessageToAnotherSpacesAgentCounts() {
        let log = AgreementLog()
        log.begin(spaceIDs: ["space"], at: 50, stateDirectory: root)
        log.write(note(at: 150), spaceID: "elsewhere", stateDirectory: root)
        XCTAssertEqual(judge(log, others: ["elsewhere"]), .unclear)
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
        log.write(note(at: 150), spaceID: "space", stateDirectory: root)
        let lines = log.lines.loadWithGaps(spaceID: "space", stateDirectory: root)
        XCTAssertEqual(lines, [.began(at: 50), nil, note(at: 150)])
    }

    // MARK: GitHub

    private static func page(_ nodes: String, next: String? = nil) -> GitHub.CLI.Output {
        let info = next.map { #"{"hasNextPage":true,"endCursor":"\#($0)"}"# } ?? #"{"hasNextPage":false,"endCursor":null}"#
        let json = #"{"data":{"viewer":{"login":"me"},"repository":{"pullRequests":{"pageInfo":\#(info),"nodes":[\#(nodes)]}}}}"#
        return .init(status: 0, standardOutput: Data(json.utf8), standardError: Data())
    }

    private static func node(_ number: Int, day: Int, by login: String = "me", branch: String = "feat/lamp") -> String {
        let time = "2026-12-\(day)T10:00:00Z"
        return #"{"number":\#(number),"title":"Lamp","url":"u","headRefOid":"H1","headRefName":"\#(branch)","createdAt":"\#(time)","#
            + #""updatedAt":"\#(time)","mergedAt":"\#(time)","mergedBy":{"login":"\#(login)"}}"#
    }

    func testMergesAreReadUntilOlderThanAskedAndOnlyTheUsers() throws {
        let since = try XCTUnwrap(DailyPass.time(fromISO: "2026-12-15T00:00:00Z"))
        let result = Agreement.readMerges(of: "acme/widgets", since: since) { call in
            let second = call.arguments.contains("after=two")
            if call.arguments.contains("after=three") { return .failure(.noAnswer("read too far")) }
            return .success(second ? Self.page(Self.node(3, day: 16) + "," + Self.node(4, day: 14), next: "three")
                : Self.page([
                    Self.node(1, day: 20), Self.node(2, day: 19, by: "someone"), Self.node(5, day: 18, branch: "nirux-train/2026"),
                ].joined(separator: ","), next: "two"))
        }
        XCTAssertEqual(try result.get().map(\.pullRequest.number), [1, 3])
    }

    func testAPageThatCannotBeReadIsAFailure() {
        let result = Agreement.readMerges(of: "acme/widgets", since: 0) { _ in
            .success(.init(status: 0, standardOutput: Data("{}".utf8), standardError: Data()))
        }
        XCTAssertThrowsError(try result.get())
    }

    // MARK: Words

    func testEachVerdictSaysItInPlainWords() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let place = Agreement.Note.Place(workspaceID: "w", agentUUID: "a", isLead: true, pullRequest: nil)
        let at = now.timeIntervalSince1970 - 60
        let merge = Agreement.Merge(pullRequest: Self.lamp, title: "Lamp", url: "", head: "h1", openedAt: at - 10, mergedAt: at + 1)
        func text(_ notes: [Agreement.Note]) -> String {
            var log = Agreement.Log([.began(at: at - 20)] + notes.map(Agreement.Line.note))
            return log.judge([merge], at: at + 2).first?.text(agent: "the Lead", now: now) ?? ""
        }
        let time = Date(timeIntervalSince1970: at).formatted(date: .omitted, time: .shortened)
        let end = " outside the merge queue"
        func starts(_ text: String, _ words: String, line: UInt = #line) {
            XCTAssertTrue(text.hasPrefix(words + " · merged ") && text.hasSuffix(end), text, line: line)
        }
        func answer(_ message: String, head: String = "h1") -> Agreement.Note {
            Agreement.Note(at: at, message: message, place: place, asked: [.init(Self.lamp, head: head)])
        }
        starts(text([answer("yes")]), "You agreed \(time)")
        starts(text([answer("yes", head: "h0")]), "Changed since your yes at \(time)")
        starts(text([answer("hello there")]), "You wrote to the Lead at \(time)")
        starts(text([answer("no")]), "You said no at \(time)")
        starts(text([]), "No agreement found")
        starts(text([Agreement.Note(confirmedAt: at, [.init(Self.lamp, head: "h1")])]), "You agreed \(time) in the merge queue’s sheet")
    }
}
