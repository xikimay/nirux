import XCTest
@testable import Nirux

/// Each space's session history on disk (see AgentSessionLedger), on a
/// throwaway state directory: what is kept, what is closed, and what a
/// damaged file does. Synchronous setUp and tearDown, and `@MainActor` on
/// each test: CI's Swift 6.1 rejects a main-actor class overriding them.
final class AgentSessionLedgerTests: XCTestCase {
    // The caches directory keeps file permissions through renames; /tmp
    // doesn't (see ProjectStoreTests).
    private let stateDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("nirux-sessions-\(UUID().uuidString)", isDirectory: true)
    private let process = ProcessInstance(pid: 4242, startedAt: 1000)

    override func setUpWithError() throws {
        try super.setUpWithError()
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: stateDirectory)
        super.tearDown()
    }

    @MainActor
    private func makeLedger() -> AgentSessionLedger {
        let directory = stateDirectory
        return AgentSessionLedger(stateDirectory: { directory })
    }

    private func fileURL(_ spaceID: String = "space-1") throws -> URL {
        try XCTUnwrap(AgentSessionLedger.fileURL(spaceID: spaceID, stateDirectory: stateDirectory))
    }

    private func lines(_ spaceID: String = "space-1") throws -> [String] {
        try String(contentsOf: fileURL(spaceID), encoding: .utf8).split(separator: "\n").map(String.init)
    }

    private func appendRaw(_ text: String, _ spaceID: String = "space-1") throws {
        let url = try fileURL(spaceID)
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    private func observation(
        _ event: AgentHookEvent.Name,
        session: String = "s1",
        at timestamp: TimeInterval,
        source: String? = nil,
        column: String = "column-1",
        fromColumnAgent: Bool = true,
        checkout: AgentSessionRecord.Checkout? = nil,
        agent: CodingAgent = .claude
    ) -> AgentSessionObservation {
        AgentSessionObservation(
            agent: agent, sessionID: session, event: event, source: source, timestamp: timestamp,
            agentProcess: fromColumnAgent ? process : nil, name: nil, cwd: "/repo", transcriptPath: nil,
            checkout: checkout, pullRequest: nil, workspaceID: "ws-1", workspaceTitle: "feat/x",
            agentUUID: column, columnIndex: 0
        )
    }

    /// A prompted session, running in `column`.
    @MainActor
    private func startSession(
        _ session: String, in ledger: AgentSessionLedger, space: String = "space-1",
        at timestamp: TimeInterval, column: String = "column-1",
        checkout: AgentSessionRecord.Checkout? = nil
    ) {
        ledger.record(
            observation(.sessionStart, session: session, at: timestamp, source: "startup", column: column, checkout: checkout),
            spaceID: space
        )
        ledger.record(observation(.userPromptSubmit, session: session, at: timestamp + 1, column: column), spaceID: space)
    }

    // MARK: - Files

    @MainActor
    func testSessionsPersistPerSpaceInAPrivateFile() throws {
        // A file left 0644 by hand is made private again.
        try appendRaw("")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fileURL().path)
        let ledger = makeLedger()
        startSession("s1", in: ledger, at: 10)
        startSession("s2", in: ledger, space: "space-2", at: 20, column: "column-2")

        let url = try fileURL()
        XCTAssertEqual(url.path, stateDirectory.appendingPathComponent("projects/space-1/sessions.jsonl").path)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try lines().count, 2, "one line per change")

        let reloaded = makeLedger()
        XCTAssertEqual(reloaded.sessions(inSpace: "space-1").map(\.sessionID), ["s1"])
        XCTAssertEqual(reloaded.sessions(inSpace: "space-2").map(\.sessionID), ["s2"])
        XCTAssertEqual(reloaded.session(agent: .claude, sessionID: "s1")?.status, .working)
    }

    /// A version Foundation reads as a number (`true` is 1) isn't
    /// unreadable: the line stays whole, as a newer build's.
    func testALineWithAnOddVersionStaysWhole() {
        let line = completeLine(["v": "true"])
        let parsed = AgentSessionLedger.parse(Data((line + "\n").utf8))
        XCTAssertEqual(parsed.unreadableLines, 0)
        XCTAssertTrue(parsed.records.isEmpty)
        XCTAssertEqual(Array(parsed.foreignLines.values), [Data(line.utf8)])
    }

    /// A record is read as JSONDecoder reads it, each field given a value of
    /// another type, a number too big, or null.
    func testALineIsReadAsJSONDecoderReadsIt() throws {
        let values = [
            "true", "false", "0", "1", "1.0", "1e0", "1.5", "-1", "9223372036854775807", "9223372036854775808",
            "9007199254740993", "1e400", "null", #""1""#, #""idle""#, "[]", "{}"
        ]
        var lines = [completeLine([:])]
        for key in Self.completeFields.map(\.key) where key != "agent" && key != "sessionID" {
            lines += values.map { completeLine([key: $0]) }
        }
        for key in ["number", "url", "state"] {
            lines += values.map { completeLine(["pullRequest": pullRequest([key: $0])]) }
        }
        for key in ["branch", "worktreeRoot", "head"] {
            lines += values.map { completeLine(["checkout": checkout([key: $0])]) }
        }
        for line in lines {
            let data = Data(line.utf8)
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let parsed = AgentSessionLedger.parse(data)
            guard let version = object?["v"] as? Int, version > 0 else {
                XCTAssertEqual(parsed.unreadableLines, 1, line)
                continue
            }
            let decoded = version <= AgentSessionLedger.schemaVersion
                ? try? JSONDecoder().decode(AgentSessionRecord.self, from: data) : nil
            XCTAssertEqual(parsed.records["claude:s1"], decoded, line)
            XCTAssertEqual(parsed.foreignLines["claude:s1"], decoded == nil ? data : nil, line)
        }
        let biggest = AgentSessionLedger.parse(Data(completeLine([
            "columnIndex": "9223372036854775807", "pullRequest": pullRequest(["number": "9007199254740993"])
        ]).utf8)).records["claude:s1"]
        XCTAssertEqual(biggest?.columnIndex, Int.max)
        XCTAssertEqual(biggest?.pullRequest?.number, 9_007_199_254_740_993)
    }

    private static let completeFields: KeyValuePairs = [
        "v": "1", "agent": #""claude""#, "sessionID": #""s1""#, "agentModel": #""opus""#, "name": #""name""#,
        "cwd": #""/repo""#, "transcriptPath": #""/t.jsonl""#, "checkout": "", "pullRequest": "",
        "startedAt": "1", "lastStartAt": "2", "lastActivityAt": "3.5", "endedAt": "4", "status": #""idle""#,
        "hasConversation": "true", "workspaceID": #""w""#, "workspaceTitle": #""t""#, "agentUUID": #""u""#, "columnIndex": "2"
    ]

    /// A line with every field, as JSON text, `changed` written as given.
    private func completeLine(_ changed: [String: String]) -> String {
        let fields = Self.completeFields.map { key, value in
            let raw = changed[key] ?? (key == "checkout" ? checkout([:]) : key == "pullRequest" ? pullRequest([:]) : value)
            return "\"\(key)\":\(raw)"
        }
        return "{" + fields.joined(separator: ",") + "}"
    }

    private func checkout(_ changed: [String: String]) -> String {
        let fields: KeyValuePairs = [
            "branch": #""b""#, "worktreeRoot": #""/w""#, "mainCheckout": #""/m""#, "repository": #""github.com/o/r""#, "head": #""abc""#
        ]
        return "{" + fields.map { "\"\($0)\":\(changed[$0] ?? $1)" }.joined(separator: ",") + "}"
    }

    private func pullRequest(_ changed: [String: String]) -> String {
        let fields: KeyValuePairs = ["number": "7", "url": #""https://example.test/7""#, "state": #""OPEN""#]
        return "{" + fields.map { "\"\($0)\":\(changed[$0] ?? $1)" }.joined(separator: ",") + "}"
    }

    /// A session's older line, damaged, still counts as unreadable when a
    /// newer one replaces it: the file is rewritten without it.
    func testADamagedOlderLineOfASessionCountsAsUnreadable() {
        let damaged = #"{"agent":"claude","sessionID":"s1","v":1,"name":oops}"#
        let newer = #"{"agent":"claude","sessionID":"s1","v":1}"#
        let parsed = AgentSessionLedger.parse(Data((damaged + "\n" + newer + "\n").utf8))
        XCTAssertEqual(parsed.unreadableLines, 1)
    }

    @MainActor
    func testAnInvalidSpaceIDRecordsNothing() {
        let ledger = makeLedger()
        startSession("s1", in: ledger, space: "../escape", at: 10)
        XCTAssertNil(ledger.session(agent: .claude, sessionID: "s1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateDirectory.appendingPathComponent("escape").path))
    }

    @MainActor
    func testARunningSessionFollowsItsWorkspaceToAnotherSpace() throws {
        let ledger = makeLedger()
        startSession("ended", in: ledger, at: 5, column: "column-2")
        ledger.closeAllSessions(at: 8)
        startSession("s1", in: ledger, at: 10)
        // The workspace moved (Move to Space, or its space was deleted).
        ledger.record(observation(.stop, at: 12), spaceID: "space-2")
        // Another column's event, not the agent's: no move.
        ledger.record(observation(.sessionEnd, session: "ended", at: 13, column: "column-2", fromColumnAgent: false), spaceID: "space-2")

        XCTAssertEqual(ledger.sessions(inSpace: "space-1").map(\.sessionID), ["ended"])
        XCTAssertEqual(ledger.sessions(inSpace: "space-2").map(\.sessionID), ["s1"])
        // The stale line left in space-1's file loses at load.
        let reloaded = makeLedger()
        XCTAssertEqual(reloaded.sessions(inSpace: "space-1").map(\.sessionID), ["ended"])
        XCTAssertEqual(reloaded.sessions(inSpace: "space-2").first?.status, .idle)
    }

    @MainActor
    func testASessionNiruxReopenedTakesItsPlaceWhereItsTaskLives() throws {
        let ledger = makeLedger()
        startSession("s1", in: ledger, at: 100)
        var record = try XCTUnwrap(ledger.session(agent: .claude, sessionID: "s1"))
        (record.lastActivityAt, record.endedAt, record.agentUUID) = (300, 300, "column-2")
        ledger.importSession(record, spaceID: "space-2")
        XCTAssertEqual(ledger.sessions(inSpace: "space-2"), [], "an import leaves what is known")
        ledger.noteReopened(record, spaceID: "space-2")
        for ledger in [ledger, makeLedger()] {
            XCTAssertEqual(ledger.sessions(inSpace: "space-1"), [])
            XCTAssertEqual(ledger.sessions(inSpace: "space-2"), [record])
        }
    }

    /// A kept agent moved to another space: that space lists the sessions
    /// it had before beside its own, newest first; another workspace's
    /// stay in the space they ran in.
    @MainActor
    func testAWorkspacesSessionsInOtherSpacesJoinTheSpaceItLivesIn() throws {
        let ledger = makeLedger()
        startSession("before", in: ledger, at: 10)
        ledger.closeAllSessions(at: 15)
        startSession("now", in: ledger, space: "space-2", at: 20, column: "column-2")
        for (event, source) in [(AgentHookEvent.Name.sessionStart, "startup"), (.userPromptSubmit, nil)] {
            ledger.record(AgentSessionObservation(
                agent: .claude, sessionID: "else", event: event, source: source, timestamp: 30, agentProcess: process, name: nil,
                cwd: "/other", transcriptPath: nil, checkout: nil, pullRequest: nil, workspaceID: "ws-2", workspaceTitle: "other",
                agentUUID: "column-3", columnIndex: 0
            ), spaceID: "space-1")
        }

        XCTAssertEqual(ledger.sessions(inSpace: "space-2").map(\.sessionID), ["now"])
        XCTAssertEqual(ledger.sessions(inSpace: "space-2", orOf: ["ws-1"]).map(\.sessionID), ["now", "before"])
        let ended = AgentSessionLedger.Query(state: .ended)
        XCTAssertEqual(ledger.sessions(inSpace: "space-2", orOf: ["ws-1"], matching: ended).map(\.sessionID), ["before"])
        XCTAssertEqual(ledger.sessions(inSpace: "space-1", orOf: ["ws-2"]).map(\.sessionID), ["else", "before"], "its own space's, once")
        XCTAssertFalse(ledger.hasConversation(inSpace: "space-3"))
        XCTAssertTrue(ledger.hasConversation(of: ["ws-1"], outside: "space-3"))
        XCTAssertFalse(ledger.hasConversation(of: ["ws-2"], outside: "space-1"), "its only session is space-1's own")
        XCTAssertFalse(ledger.hasConversation(of: ["ws-unknown"], outside: "space-3"))
    }

    // MARK: - Open and ended sessions

    @MainActor
    func testASessionLeftOpenIsClosedAtLoadAndReopenedByItsAgent() throws {
        let ledger = makeLedger()
        startSession("s1", in: ledger, at: 10)
        XCTAssertTrue(try XCTUnwrap(ledger.session(agent: .claude, sessionID: "s1")).isActive)

        // Nirux crashed: the agent went with it.
        let relaunched = makeLedger()
        let closed = try XCTUnwrap(relaunched.session(agent: .claude, sessionID: "s1"))
        XCTAssertEqual(closed.endedAt, 11, "closed at its last activity")

        relaunched.record(observation(.sessionStart, at: 100, source: "resume"), spaceID: "space-1")
        let resumed = try XCTUnwrap(relaunched.session(agent: .claude, sessionID: "s1"))
        XCTAssertTrue(resumed.isActive)
        XCTAssertEqual(resumed.startedAt, 10)
    }

    @MainActor
    func testANewSessionInAColumnEndsItsPreviousOne() throws {
        let ledger = makeLedger()
        startSession("s1", in: ledger, at: 10)
        startSession("other-column", in: ledger, at: 12, column: "column-2")
        // `/clear` in column-1.
        startSession("s2", in: ledger, at: 20)

        XCTAssertEqual(ledger.session(agent: .claude, sessionID: "s1")?.endedAt, 20)
        XCTAssertTrue(try XCTUnwrap(ledger.session(agent: .claude, sessionID: "s2")).isActive)
        XCTAssertTrue(try XCTUnwrap(ledger.session(agent: .claude, sessionID: "other-column")).isActive)
    }

    @MainActor
    func testASessionEndsWhenItsAgentNoLongerRunsInItsColumn() throws {
        let ledger = makeLedger()
        startSession("s1", in: ledger, at: 10)
        startSession("s2", in: ledger, at: 10, column: "column-2")
        startSession("s3", in: ledger, at: 10, column: "column-3")

        let replacement = ProcessInstance(pid: 4242, startedAt: 2000)
        // column-1 still runs it; column-2 runs another process now; column-3
        // is gone or back at its shell.
        ledger.closeSessions(notRunningIn: ["column-1": process, "column-2": replacement], at: 50)

        XCTAssertNil(ledger.session(agent: .claude, sessionID: "s1")?.endedAt)
        XCTAssertEqual(ledger.session(agent: .claude, sessionID: "s2")?.endedAt, 50)
        XCTAssertEqual(ledger.session(agent: .claude, sessionID: "s3")?.endedAt, 50)
    }

    @MainActor
    func testQuittingClosesEverySession() throws {
        let ledger = makeLedger()
        startSession("s1", in: ledger, at: 10)
        ledger.closeAllSessions(at: 60)
        XCTAssertEqual(makeLedger().session(agent: .claude, sessionID: "s1")?.endedAt, 60)
    }

    // MARK: - Damaged files

    @MainActor
    func testLinesThatArentSessionsAreDroppedAndTheFileRewritten() throws {
        let ledger = makeLedger()
        startSession("s1", in: ledger, at: 10)
        startSession("s2", in: ledger, at: 20, column: "column-2")
        // Garbage, a line without its session, and a line cut by a crash,
        // next to a rewrite the crash interrupted.
        try appendRaw("not json\n{\"v\":1,\"agent\":\"claude\"}\n{\"v\":1,\"agent\":\"cla")
        try Data("partial".utf8).write(to: fileURL().deletingLastPathComponent().appendingPathComponent(".sessions.jsonl.tmp-1"))

        let reloaded = makeLedger()
        XCTAssertEqual(Set(reloaded.sessions(inSpace: "space-1").map(\.sessionID)), ["s1", "s2"])
        XCTAssertEqual(try lines().count, 2)
        XCTAssertTrue(try String(contentsOf: fileURL(), encoding: .utf8).hasSuffix("\n"))
        let folder = try fileURL().deletingLastPathComponent().path
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), ["sessions.jsonl"])
    }

    @MainActor
    func testAFileMostlyGarbageIsSetAsideBeforeTheRewrite() throws {
        let ledger = makeLedger()
        startSession("s1", in: ledger, at: 10)
        try appendRaw(String(repeating: "garbage\n", count: AgentSessionLedger.maxDroppedLines + 1))

        XCTAssertEqual(makeLedger().sessions(inSpace: "space-1").map(\.sessionID), ["s1"])
        XCTAssertEqual(try lines().count, 1)
        let folder = try fileURL().deletingLastPathComponent().path
        let copies = try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0.hasPrefix("sessions.corrupt.") }
        XCTAssertEqual(copies.count, 1)
    }

    @MainActor
    func testWhatThisBuildCantFullyReadIsKeptAsItIsAndNeverUpdated() throws {
        let ledger = makeLedger()
        startSession("s1", in: ledger, at: 10)
        // From a newer build: a newer format, an agent this one doesn't
        // know, a key it doesn't know.
        let foreign = [
            #"{"agent":"claude","sessionID":"newer","v":2}"#,
            #"{"agent":"gemini","hasConversation":true,"lastActivityAt":1,"lastStartAt":1,"sessionID":"g1","startedAt":1,"status":"idle","v":1}"#,
            #"{"agent":"claude","hasConversation":true,"lastActivityAt":1,"lastStartAt":1,"model":"opus","sessionID":"k1","startedAt":1,"status":"idle","v":1}"#
        ]
        try appendRaw(foreign.joined(separator: "\n") + "\n")

        let reloaded = makeLedger()
        XCTAssertEqual(reloaded.sessions(inSpace: "space-1").map(\.sessionID), ["s1"])
        reloaded.record(observation(.sessionStart, session: "k1", at: 30, source: "resume", column: "column-2"), spaceID: "space-1")
        XCTAssertNil(reloaded.session(agent: .claude, sessionID: "k1"), "never updated here")
        // Rewrites keep them.
        for turn in 0...AgentSessionLedger.minSupersededLines {
            reloaded.record(observation(.stop, at: TimeInterval(40 + turn)), spaceID: "space-1")
        }
        XCTAssertLessThan(try lines().count, 10, "rewritten")
        for line in foreign {
            XCTAssertTrue(try lines().contains(line), line)
        }
    }

    @MainActor
    func testATooLargeFileIsSetAsideAndANewOneStarts() throws {
        let url = try fileURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: AgentSessionLedger.maxFileBytes + 1).write(to: url)

        let ledger = makeLedger()
        startSession("s1", in: ledger, at: 10)
        XCTAssertEqual(try lines().count, 2)
        let entries = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        XCTAssertEqual(entries.filter { $0.hasPrefix("sessions.corrupt.") && $0.hasSuffix(".jsonl") }.count, 1)
    }

    @MainActor
    func testALinkIsNeitherFollowedNorReplaced() throws {
        let url = try fileURL()
        let target = stateDirectory.appendingPathComponent("elsewhere.jsonl")
        try Data().write(to: target)
        let ledger = makeLedger()
        startSession("s1", in: ledger, at: 10)
        // Swapped in after the load.
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        startSession("s2", in: ledger, at: 20, column: "column-2")
        XCTAssertEqual(try Data(contentsOf: target), Data())

        // Found at load.
        makeLedger().record(observation(.stop, at: 30), spaceID: "space-1")
        XCTAssertEqual(try Data(contentsOf: target), Data())
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: url.path), target.path)
    }

    // MARK: - Compaction

    @MainActor
    func testSupersededLinesAreCompactedToOneLinePerSession() throws {
        let ledger = makeLedger()
        startSession("s1", in: ledger, at: 10)
        for turn in 0..<AgentSessionLedger.minSupersededLines {
            let time = TimeInterval(20 + turn * 2)
            ledger.record(observation(.userPromptSubmit, at: time), spaceID: "space-1")
            ledger.record(observation(.stop, at: time + 1), spaceID: "space-1")
        }
        XCTAssertLessThan(try lines().count, AgentSessionLedger.minSupersededLines + 2)
        let last = TimeInterval(20 + (AgentSessionLedger.minSupersededLines - 1) * 2 + 1)
        XCTAssertEqual(makeLedger().session(agent: .claude, sessionID: "s1")?.lastActivityAt, last)
        let folder = try fileURL().deletingLastPathComponent().path
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), ["sessions.jsonl"])
    }

    @MainActor
    func testASpacePastItsLimitKeepsItsMostRecentSessions() throws {
        let ledger = makeLedger()
        // One column: each new session ends the previous one.
        for index in 0...AgentSessionLedger.maxRecordsPerSpace {
            startSession("s\(index)", in: ledger, at: TimeInterval(index * 10))
        }
        // The rewrite, then the last session's prompt.
        XCTAssertEqual(try lines().count, AgentSessionLedger.compactedRecordsPerSpace + 1)
        let kept = makeLedger().sessions(inSpace: "space-1")
        XCTAssertEqual(kept.count, AgentSessionLedger.compactedRecordsPerSpace)
        XCTAssertEqual(kept.first?.sessionID, "s\(AgentSessionLedger.maxRecordsPerSpace)")
    }

    @MainActor
    func testAFileAnotherWriterAppendedToIsNotRewritten() throws {
        let ledger = makeLedger()
        startSession("s1", in: ledger, at: 10)
        // A second Nirux on the same state directory.
        let other = #"{"agent":"claude","hasConversation":true,"lastActivityAt":5,"lastStartAt":5,"sessionID":"other","startedAt":5,"status":"idle","v":1}"#
        try appendRaw(other + "\n")
        for turn in 0...AgentSessionLedger.minSupersededLines {
            ledger.record(observation(.stop, at: TimeInterval(20 + turn)), spaceID: "space-1")
        }
        XCTAssertTrue(try lines().contains(other))
        XCTAssertGreaterThan(try lines().count, AgentSessionLedger.minSupersededLines)
    }

    func testCompactionKeepsOpenSessionsAndTheMostRecentConversations() {
        func record(_ id: String, at time: TimeInterval, open: Bool = false, prompted: Bool = true) -> AgentSessionRecord {
            AgentSessionRecord(
                schemaVersion: 1, agent: .claude, sessionID: id, startedAt: time, lastStartAt: time,
                lastActivityAt: time, endedAt: open ? nil : time, status: .idle, hasConversation: prompted
            )
        }
        let records = [
            record("old", at: 1), record("open-old", at: 2, open: true), record("never-prompted", at: 9, prompted: false),
            record("open-unprompted", at: 3, open: true, prompted: false), record("recent", at: 8), record("middle", at: 5)
        ]
        XCTAssertEqual(
            AgentSessionLedger.compacted(records, limit: 4).map(\.sessionID),
            ["open-old", "open-unprompted", "middle", "recent"]
        )
    }

    // MARK: - Queries

    @MainActor
    func testQueriesFilterAndSortNewestFirst() throws {
        let ledger = makeLedger()
        startSession("ended", in: ledger, at: 10)
        startSession("active", in: ledger, at: 20, column: "column-2")
        startSession("newest", in: ledger, at: 30, column: "column-3")
        ledger.record(observation(.sessionStart, session: "unprompted", at: 40, source: "startup", column: "column-4"), spaceID: "space-1")
        ledger.closeSessions(notRunningIn: ["column-2": process, "column-3": process, "column-4": process], at: 50)
        ledger.record(observation(.turnComplete, session: "codex", at: 25, column: "column-5", agent: .codex), spaceID: "space-1")

        XCTAssertEqual(ledger.sessions(inSpace: "space-1").map(\.sessionID), ["newest", "codex", "active", "ended"])
        var query = AgentSessionLedger.Query()
        query.state = .active
        XCTAssertEqual(ledger.sessions(inSpace: "space-1", matching: query).map(\.sessionID), ["newest", "codex", "active"])
        query.includesUnprompted = true
        XCTAssertEqual(ledger.sessions(inSpace: "space-1", matching: query).first?.sessionID, "unprompted")
        query = AgentSessionLedger.Query(state: .ended)
        XCTAssertEqual(ledger.sessions(inSpace: "space-1", matching: query).map(\.sessionID), ["ended"])
        query = AgentSessionLedger.Query(agent: .codex)
        XCTAssertEqual(ledger.sessions(inSpace: "space-1", matching: query).map(\.sessionID), ["codex"])
        query = AgentSessionLedger.Query(limit: 2)
        XCTAssertEqual(ledger.sessions(inSpace: "space-1", matching: query).count, 2)
    }

    @MainActor
    func testAPullRequestReachesEverySessionOfItsCheckout() throws {
        let ledger = makeLedger()
        let checkout = AgentSessionRecord.Checkout(branch: "feat/x", worktreeRoot: "/wt", mainCheckout: "/repo", repository: nil)
        startSession("ended", in: ledger, at: 10, checkout: checkout)
        startSession("open", in: ledger, at: 20, column: "column-2", checkout: checkout)
        startSession("other-branch", in: ledger, at: 20, column: "column-3", checkout: AgentSessionRecord.Checkout(
            branch: "feat/y", worktreeRoot: "/wt", mainCheckout: "/repo", repository: nil
        ))
        ledger.closeSessions(notRunningIn: ["column-2": process, "column-3": process], at: 30)

        let pullRequest = AgentSessionRecord.PullRequest(number: 7, url: "https://github.com/o/r/pull/7", state: "OPEN")
        ledger.notePullRequest(pullRequest, branch: "feat/x", worktreeRoot: "/wt", spaceID: "space-1", workspaceID: "ws-1")
        XCTAssertEqual(ledger.session(agent: .claude, sessionID: "ended")?.pullRequest, pullRequest)
        XCTAssertEqual(ledger.session(agent: .claude, sessionID: "open")?.pullRequest, pullRequest)
        XCTAssertNil(ledger.session(agent: .claude, sessionID: "other-branch")?.pullRequest)

        var merged = pullRequest
        merged.state = "MERGED"
        ledger.notePullRequest(merged, branch: "feat/x", worktreeRoot: "/wt", spaceID: "space-1", workspaceID: "ws-1")
        // A branch reused for another pull request doesn't rewrite the old one.
        ledger.notePullRequest(AgentSessionRecord.PullRequest(number: 9, url: "u", state: "OPEN"), branch: "feat/x", worktreeRoot: "/wt", spaceID: "space-1", workspaceID: "ws-1")
        XCTAssertEqual(makeLedger().session(agent: .claude, sessionID: "ended")?.pullRequest, merged)

        var query = AgentSessionLedger.Query()
        query.pullRequest = .without
        XCTAssertEqual(ledger.sessions(inSpace: "space-1", matching: query).map(\.sessionID), ["other-branch"])
    }

    @MainActor
    func testTheSameCheckoutInAnotherSpaceAndANamesakePullAreIndependent() {
        let ledger = makeLedger()
        let checkout = AgentSessionRecord.Checkout(branch: "feature", worktreeRoot: "/wt", mainCheckout: "/repo")
        startSession("one", in: ledger, at: 1, checkout: checkout)
        startSession("two", in: ledger, space: "space-2", at: 3, column: "second", checkout: checkout)
        let first = AgentSessionRecord.PullRequest(number: 7, url: "https://github.com/o/r/pull/7", state: "OPEN")
        let other = AgentSessionRecord.PullRequest(number: 7, url: "https://github.com/b/r/pull/7", state: "CLOSED")
        XCTAssertTrue(ledger.pullRequests(inSpace: "space-1").isEmpty)
        for pull in [first, other] {
            ledger.notePullRequest(pull, branch: "feature", worktreeRoot: "/wt", spaceID: "space-1", workspaceID: "ws-1")
        }
        XCTAssertEqual(ledger.pullRequests(inSpace: "space-1")["ws-1"], [first])
        XCTAssertTrue(ledger.pullRequests(inSpace: "space-2").isEmpty)
    }

    @MainActor
    func testFreezeKeepsThePullRequestOfAnUnpromptedSessionOffline() {
        let ledger = makeLedger()
        let checkout = AgentSessionRecord.Checkout(branch: "feat/x", worktreeRoot: "/wt", mainCheckout: "/repo")
        ledger.record(observation(.sessionStart, at: 10, source: "startup", checkout: checkout), spaceID: "previous-space")
        let pr = AgentSessionRecord.PullRequest(number: 7, url: "https://github.com/o/r/pull/7", state: "OPEN")
        ledger.notePullRequest(pr, branch: checkout.branch, worktreeRoot: checkout.worktreeRoot, spaceID: "previous-space", workspaceID: "ws-1")

        let reloaded = makeLedger()
        XCTAssertTrue(reloaded.sessions(inSpace: "previous-space").isEmpty)
        let urls = reloaded.pullRequestURLs(workspaceID: "ws-1")
        XCTAssertEqual(TaskThread.frozen(.init(), closedAt: 20, pullRequests: urls).last?.text, pr.url)
        XCTAssertTrue(reloaded.pullRequestURLs(workspaceID: "ws-2").isEmpty)
    }

    // MARK: - Conversations kept

    /// SpaceConversations: the prompted Claude sessions of each space's file
    /// are copied, one that moved with its workspace in the space it was
    /// last active in.
    @MainActor
    func testConversationsAreCopiedForPromptedSessionsInTheSpaceLastActiveIn() throws {
        let claude = stateDirectory.appendingPathComponent("claude", isDirectory: true)
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        let ledger = makeLedger()
        let (moved, unprompted, stayed) = (UUID().uuidString.lowercased(), UUID().uuidString.lowercased(), UUID().uuidString.lowercased())
        @MainActor
        func observe(_ event: AgentHookEvent.Name, _ session: String, at timestamp: TimeInterval, in space: String) throws {
            let path = claude.appendingPathComponent(session + ".jsonl")
            if !FileManager.default.fileExists(atPath: path.path) {
                try Data(#"{"parentUuid":null,"uuid":"u1","type":"user","message":{"role":"user","content":"hi"}}"#.utf8 + [0x0A]).write(to: path)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: path.path)
            }
            ledger.record(AgentSessionObservation(
                agent: .claude, sessionID: session, event: event, source: "startup", timestamp: timestamp,
                agentProcess: process, name: nil, cwd: "/repo", transcriptPath: path.path, checkout: nil, pullRequest: nil,
                workspaceID: "ws-" + session, workspaceTitle: "feat/x", agentUUID: "column-" + session, columnIndex: 0
            ), spaceID: space)
        }
        for session in [moved, stayed] {
            try observe(.sessionStart, session, at: 1000, in: "space-1")
            try observe(.userPromptSubmit, session, at: 1001, in: "space-1")
        }
        try observe(.sessionStart, unprompted, at: 1000, in: "space-1")
        let retention = ConversationArchive.defaultRetention
        let defaults = try XCTUnwrap(SpaceDefaultsStore(spaceID: "space-1", stateDirectory: stateDirectory))
        _ = try defaults.save(SpaceDefaults(keepsConversations: false)).get()
        XCTAssertEqual(SpaceConversations.keep(stateDirectory: stateDirectory, retention: retention, now: Date())["space-1"]?.copied, [])
        _ = try defaults.save(SpaceDefaults()).get()
        XCTAssertEqual(Set(SpaceConversations.keep(stateDirectory: stateDirectory, retention: retention, now: Date())["space-1"]?.copied ?? []), [moved, stayed])

        try observe(.stop, moved, at: 2000, in: "space-2")
        let passes = SpaceConversations.keep(stateDirectory: stateDirectory, retention: retention, now: Date())

        XCTAssertEqual(passes["space-2"]?.copied, [moved])
        XCTAssertEqual(passes["space-1"]?.deleted, 1)
        let former = try XCTUnwrap(SpaceConversations.archive(spaceID: "space-1", stateDirectory: stateDirectory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(former.copyURL(sessionID: moved)).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(former.copyURL(sessionID: stayed)).path))
    }

    /// Copies never outlive a `cleanupPeriodDays` under Claude's default,
    /// in a settings.json linked from elsewhere too; values Claude rejects
    /// change nothing.
    func testConversationsAreKeptNoLongerThanClaudesCleanupPeriod() throws {
        let home = stateDirectory.appendingPathComponent("home", isDirectory: true).path
        let claude = (home as NSString).appendingPathComponent(".claude")
        try FileManager.default.createDirectory(atPath: claude, withIntermediateDirectories: true)
        let managed = (home as NSString).appendingPathComponent("managed-settings.json")
        XCTAssertEqual(SpaceConversations.retention(home: home, environment: [:], managedSettings: managed), ConversationArchive.defaultRetention)
        let year = ConversationArchive.defaultRetention
        for (days, retention) in [("7", 7 * 86_400.0), ("0", year), ("false", year), ("2.5", year), ("90", year)] {
            try Data(#"{"cleanupPeriodDays": \#(days)}"#.utf8).write(to: URL(fileURLWithPath: claude + "/settings.json"))
            XCTAssertEqual(SpaceConversations.retention(home: home, environment: [:], managedSettings: managed), retention)
        }
        let dotfiles = (home as NSString).appendingPathComponent("dotfiles-settings.json")
        try Data(#"{"cleanupPeriodDays": 7}"#.utf8).write(to: URL(fileURLWithPath: dotfiles))
        try FileManager.default.removeItem(atPath: claude + "/settings.json")
        try FileManager.default.createSymbolicLink(atPath: claude + "/settings.json", withDestinationPath: dotfiles)
        XCTAssertEqual(SpaceConversations.retention(home: home, environment: [:], managedSettings: managed), 7 * 86_400)
        try Data(#"{"cleanupPeriodDays": 3}"#.utf8).write(to: URL(fileURLWithPath: managed))
        XCTAssertEqual(SpaceConversations.retention(home: home, environment: [:], managedSettings: managed), 3 * 86_400)
    }

    // MARK: - Why This Line

    /// A line's card: the session of its repository whose edit wrote it
    /// before its commit was first made, not one whose command only held it
    /// nor one that wrote it again before an amend, with the words said just
    /// before; a line not committed yet, from a recent session of its
    /// checkout.
    @MainActor
    func testALineCardNamesTheSessionWhoseEditWroteIt() throws {
        let repo = stateDirectory.appendingPathComponent("repo", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        let (committed, pending) = (#"let token = Keychain.read(service: "nirux")"#, "let cached = TokenCache(token: token)")
        let (expiry, aside) = ("let expiry = cached.expiry ?? .distantPast", "TokenCache.shared.store(cached)")
        let file = repo + "/Token.swift"
        try Data("import Foundation\n\(committed)\n".utf8).write(to: URL(fileURLWithPath: file))
        let start: TimeInterval = 1_795_000_000
        // Amended later: written at 50, made again at 900.
        let (authored, amended) = ("@\(Int(start) + 50) +0000", "@\(Int(start) + 900) +0000")
        let environment = ["HOME": repo, "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_DATE": authored, "GIT_COMMITTER_DATE": amended]
        for arguments in [["init", "-q", "-b", "main"], ["add", "Token.swift"], ["commit", "-q", "-m", "Read the token (#42)"]] {
            try BranchReviewRepositoryTestCase.git(arguments, at: repo, environment: environment)
        }
        try Data("import Foundation\n\(committed)\n\(pending)\n\(expiry)\n\(aside)\n".utf8).write(to: URL(fileURLWithPath: file))

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func reply(_ uuid: String, at offset: TimeInterval, _ block: [String: Any]) -> [String: Any] {
            ["type": "assistant", "uuid": uuid, "timestamp": formatter.string(from: Date(timeIntervalSince1970: start + offset)),
             "message": ["role": "assistant", "content": [block]]]
        }
        func edit(_ old: String, _ new: String) -> [String: Any] {
            ["type": "tool_use", "id": "t", "name": "Edit", "input": ["file_path": file, "old_string": old, "new_string": old + "\n" + new]]
        }
        let prompt: [String: Any] = ["type": "user", "uuid": "p", "message": ["role": "user", "content": "Read the token"]]
        let (writer, reader) = (UUID().uuidString.lowercased(), UUID().uuidString.lowercased())
        let conversations: [String: [[String: Any]]] = [
            writer: [
                prompt, reply("words", at: 9, ["type": "text", "text": "Reading the token from the Keychain."]),
                reply("w1", at: 10, edit("import Foundation", committed)),
                prompt, reply("later", at: 700, ["type": "text", "text": "Caching it."]),
                reply("w2", at: 701, edit(committed, pending + "\n" + expiry))
            ],
            reader: [
                prompt,
                reply("r1", at: 20, ["type": "tool_use", "id": "t", "name": "Bash", "input": ["command": "grep -n -F '\(committed)' Token.swift"]]),
                prompt, reply("r2", at: 500, edit("import Foundation", committed)),
                prompt, reply("aside", at: 589, ["type": "text", "text": "Storing it."]), reply("r3", at: 590, edit(committed, aside))
            ]
        ]
        let ledger = makeLedger()
        for (session, end) in [(writer, 800.0), (reader, 600.0)] {
            let transcript = stateDirectory.appendingPathComponent(session + ".jsonl")
            try conversations[session, default: []].map { try JSONSerialization.data(withJSONObject: $0) + [0x0A] }
                .reduce(Data(), +).write(to: transcript)
            for (event, offset) in [(AgentHookEvent.Name.sessionStart, 0.0), (.userPromptSubmit, 1), (.sessionEnd, end)] {
                ledger.record(AgentSessionObservation(
                    agent: .claude, sessionID: session, event: event, source: "startup", timestamp: start + offset,
                    agentProcess: process, name: nil, cwd: repo, transcriptPath: transcript.path,
                    checkout: .init(branch: "main", worktreeRoot: repo, mainCheckout: repo, repository: "github.com/o/r", head: nil),
                    pullRequest: nil, workspaceID: "ws-" + session, workspaceTitle: session == writer ? "Token" : "Reader",
                    agentUUID: "column-" + session, columnIndex: 0
                ), spaceID: "space-1")
            }
        }

        let now = Date(timeIntervalSince1970: start + 3600)
        func cards(_ text: String) -> WhyThisLine.Cards {
            WhyThisLine.cards(
                file: file, text: text, spaceID: "space-1", stateDirectory: stateDirectory, now: now, cancellation: BoundedProcess.Cancellation()
            )
        }

        // No conversation is read for the marks.
        XCTAssertEqual(WhyThisLine.marks(
            file: file, spaceID: "space-1", stateDirectory: stateDirectory, now: now, cancellation: BoundedProcess.Cancellation()
        )?.map(\.line), [1, 2, 3, 4, 5])
        // The reader edited it too, after the commit was first made.
        XCTAssertEqual(cards(committed), WhyThisLine.Cards(
            moments: [.init(
                task: "Token", time: start + 10, quote: "Reading the token from the Keychain.", quoteIsThinking: false,
                pullRequest: 42, pullRequestURL: "https://github.com/o/r/pull/42", sessionID: writer, messageID: "w1"
            )],
            lines: [.init(line: 2, text: committed, moment: 0, turns: 1)]
        ))
        XCTAssertEqual(cards(pending), WhyThisLine.Cards(
            moments: [.init(
                task: "Token", time: start + 701, quote: "Caching it.", quoteIsThinking: false,
                pullRequest: nil, pullRequestURL: nil, sessionID: writer, messageID: "w2"
            )],
            lines: [.init(line: 3, text: pending, moment: 0, turns: 1), .init(line: 4, text: expiry, moment: 0, turns: 1)]
        ))
        // Not committed yet: the writer wrote more of those lines, the reader
        // wrote this one.
        XCTAssertEqual(cards(aside), WhyThisLine.Cards(
            moments: [.init(
                task: "Reader", time: start + 590, quote: "Storing it.", quoteIsThinking: false,
                pullRequest: nil, pullRequestURL: nil, sessionID: reader, messageID: "r3"
            )],
            lines: [.init(line: 5, text: aside, moment: 0, turns: 1)]
        ))
        let cancelled = BoundedProcess.Cancellation()
        cancelled.cancel()
        XCTAssertEqual(WhyThisLine.cards(
            file: file, text: committed, spaceID: "space-1", stateDirectory: stateDirectory, now: now, cancellation: cancelled
        ), WhyThisLine.Cards())
        // A blame that fails isn't a file without marks.
        let head = try BranchReviewRepositoryTestCase.git(["rev-parse", "HEAD"], at: repo, environment: environment)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try FileManager.default.removeItem(atPath: repo + "/.git/objects/\(head.prefix(2))/\(head.dropFirst(2))")
        XCTAssertNil(WhyThisLine.marks(
            file: file, spaceID: "space-1", stateDirectory: stateDirectory, now: now, cancellation: BoundedProcess.Cancellation()
        ))
    }

    /// Asking a line's author forks the conversation where it wrote the
    /// line, from Claude's transcript, else from Nirux's copy put back under
    /// a Nirux-named folder for the run and removed after it.
    @MainActor
    func testAskingTheAuthorPutsAGoneConversationBackForTheRunOnly() throws {
        let repo = stateDirectory.appendingPathComponent("repo", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try BranchReviewRepositoryTestCase.git(["init", "-q"], at: repo, environment: ["HOME": repo, "GIT_CONFIG_NOSYSTEM": "1"])
        let home = stateDirectory.appendingPathComponent("home", isDirectory: true).path
        let restored = home + "/.claude/projects/" + LineAuthor.restoredFolderName
        // Starts as `starts` says, and answers whether the conversation was
        // there to resume.
        let claude = stateDirectory.appendingPathComponent("claude").path
        let firstEvent = stateDirectory.appendingPathComponent("init")
        func starts(tools: [String] = ["Glob", "Grep", "Read"], apiKeySource: String = "none") throws {
            let event: [String: Any] = ["type": "system", "subtype": "init", "tools": tools, "mcp_servers": [], "apiKeySource": apiKeySource]
            try (JSONSerialization.data(withJSONObject: event) + [0x0A]).write(to: firstEvent)
        }
        try starts()
        try Data("""
        #!/bin/sh
        [ "$1" = --help ] && { echo "--restricted --permission-prompts --max-budget-usd"; exit 0; }
        cat "\(firstEvent.path)"
        [ -f "\(stateDirectory.path)/slow" ] && { echo $$ > "\(stateDirectory.path)/slow.pid"; exec sleep 30; }
        found=$(ls "$HOME"/.claude/projects/*/"$3".jsonl 2>/dev/null | wc -l | tr -d ' ')
        case "$found" in 1) [ -f "\(restored)/$3.jsonl" ] && found=restored || found=claude ;; esac
        printf '{"type":"result","subtype":"success","is_error":false,"result":"%s","total_cost_usd":0.01}' "$found"
        """.utf8).write(to: URL(fileURLWithPath: claude))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude)

        let sessionID = UUID().uuidString.lowercased()
        let transcript = stateDirectory.appendingPathComponent(sessionID + ".jsonl")
        let usage = ["input_tokens": 10, "cache_read_input_tokens": 90_000]
        let lines: [[String: Any]] = [
            ["type": "user", "uuid": "p", "message": ["role": "user", "content": "Back off"]],
            ["type": "assistant", "uuid": "w1", "message": ["role": "assistant", "model": "claude-haiku-5-5", "usage": usage, "content": []]]
        ]
        try lines.map { try JSONSerialization.data(withJSONObject: $0) + [0x0A] }.reduce(Data(), +).write(to: transcript)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: transcript.path)
        let archive = try XCTUnwrap(SpaceConversations.archive(spaceID: "space-1", stateDirectory: stateDirectory))
        XCTAssertEqual(archive.update([.init(sessionID: sessionID, path: transcript.path)], now: Date()).copied, [sessionID])
        let question = LineAuthor.Question(
            sessionID: sessionID, messageID: "w1", file: repo + "/Backoff.swift", line: 3, text: "let cap = 30.0", question: "Why 30?"
        )
        func ask(isBilledPerCall: Bool = false, cancellation: BoundedProcess.Cancellation = BoundedProcess.Cancellation()) -> LineAuthor.Answer {
            LineAuthor.ask(
                question, isBilledPerCall: isBilledPerCall, spaceID: "space-1", stateDirectory: stateDirectory, cancellation: cancellation,
                home: home, environment: ["HOME": home], locate: { .ready(.init(path: claude)) }
            )
        }

        // What a run cut by a quit left.
        try FileManager.default.createDirectory(atPath: restored, withIntermediateDirectories: true)
        try Data("left".utf8).write(to: URL(fileURLWithPath: restored + "/\(sessionID).jsonl"))
        XCTAssertEqual(ask(), .answered("restored", costUSD: 0.01))
        XCTAssertFalse(FileManager.default.fileExists(atPath: restored), "removed after the run")
        // A link there could lead to a real project's transcripts.
        let project = home + "/.claude/projects/-elsewhere"
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        try Data("theirs".utf8).write(to: URL(fileURLWithPath: project + "/\(UUID().uuidString.lowercased()).jsonl"))
        try FileManager.default.createSymbolicLink(atPath: restored, withDestinationPath: project)
        XCTAssertEqual(ask(), .failed("Nirux can’t ask: \(restored) isn’t a folder of yours, and Nirux leaves it alone."))
        LineAuthor.removeRestored(restored)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: project).count, 1, "neither swept nor written through")
        try FileManager.default.removeItem(atPath: restored)
        // Quitting stops it and waits for its cleanup (applicationWillTerminate).
        let slow = stateDirectory.appendingPathComponent("slow").path
        try Data().write(to: URL(fileURLWithPath: slow))
        let queue = ExplainQueue()
        let state: URL = stateDirectory
        queue.submit({ cancellation in
            LineAuthor.ask(
                question, isBilledPerCall: false, spaceID: "space-1", stateDirectory: state, cancellation: cancellation,
                home: home, environment: ["HOME": home], locate: { .ready(.init(path: claude)) }
            )
        }, completion: { _ in })
        waitUntil("claude asked") { FileManager.default.fileExists(atPath: slow + ".pid") }
        let pid = try XCTUnwrap(Int32(String(contentsOfFile: slow + ".pid", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        queue.cancelAll(waitingUpTo: 2)
        XCTAssertNotEqual(kill(pid, 0), 0, "claude stopped")
        XCTAssertFalse(FileManager.default.fileExists(atPath: restored), "its copy removed")
        try FileManager.default.removeItem(atPath: slow)
        let kept = home + "/.claude/projects/-repo"
        try FileManager.default.createDirectory(atPath: kept, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: transcript.path, toPath: kept + "/\(sessionID).jsonl")
        XCTAssertEqual(ask(), .answered("claude", costUSD: 0.01), "Claude's own, never a second one")
        // Its first event is checked as Explain's.
        try starts(tools: ["Bash", "Glob", "Grep", "Read"])
        XCTAssertEqual(ask(), .failed("Nirux stopped claude: it started with other tools: Bash."))
        try starts(apiKeySource: "ANTHROPIC_API_KEY")
        XCTAssertEqual(ask(), .failed("Nirux stopped claude: it would use an API key (ANTHROPIC_API_KEY) instead of your Claude subscription."))
        XCTAssertEqual(ask(isBilledPerCall: true), .answered("claude", costUSD: 0.01), "the account the card named")
        XCTAssertTrue(LineAuthor.arguments(question, model: "claude-haiku-5-5", contextTokens: 250_000)
            .starts(with: ["-p", "--resume", sessionID, "--resume-session-at", "w1", "--fork-session", "--tools", "Read,Grep,Glob"]))
        XCTAssertTrue(LineAuthor.arguments(question, model: "claude-haiku-5-5", contextTokens: 250_000).contains("claude-haiku-5-5[1m]"))
        // Under 200,000 tokens it may have run without a 1M context.
        XCTAssertTrue(LineAuthor.arguments(question, model: "claude-haiku-5-5", contextTokens: 190_000).contains("claude-haiku-5-5"))
        let stopped = BoundedProcess.Cancellation()
        stopped.cancel()
        XCTAssertEqual(ask(cancellation: stopped), .cancelled, "Stop during the conversation's read")
        // With extra usage on, a rejected limit goes on, billed.
        let success = #"{"type":"result","subtype":"success","is_error":false,"result":"Because.","total_cost_usd":0.5}"#
        let result = try JSONDecoder().decode(JSONValue.self, from: Data(success.utf8)).objectValue
        XCTAssertEqual(LineAuthor.answer(result: result, usageLimited: true, error: Data()), .answered("Because.", costUSD: 0.5))
    }

    /// Once the card says what asking sends, the keyboard is on Cancel: a
    /// second Return can't ask before it is read. Only a click on Ask, or
    /// Return on Ask once tabbed to, asks.
    @MainActor
    func testTheCostOfAskingLeavesTheKeyboardOffAsk() throws {
        try UIFlowHarness.run { harness in
            let code = harness.repo + "/Backoff.swift"
            try "let cap = 30.0\n".write(toFile: code, atomically: true, encoding: .utf8)
            let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
            harness.shell.openInEditorColumn(path: code)
            let editor = try XCTUnwrap(workspace.front?.editorColumn)
            // The card is the test's: no marks read, and the cost step's own
            // answer ("can't ask") comes after the cost and is set aside.
            editor.lineCardsSource = { nil }
            let webView = try UIFlowHarness.loadedPage(of: editor)
            let moment = #"{"task":"Token","time":1,"quote":"Capping it.","quoteIsThinking":false,"sessionID":"s","messageID":"m"}"#
            let path = String(decoding: try JSONSerialization.data(withJSONObject: [code]), as: UTF8.self)
            UIFlowHarness.run("""
            var main = monaco.editor.getEditors().find(function (e) { return e.getContainerDomNode().id === "editor"; });
            var path = \(path)[0];
            niruxBridge.handle({ type: "lineMarks", path: path, lines: [{ line: 1, text: "let cap = 30.0" }] });
            main.setPosition({ lineNumber: 1, column: 1 });
            main.getAction("nirux.whyThisLine").run();
            niruxBridge.handle({ type: "lineCards", path: path, requestID: 1, cards: {
              moments: [\(moment)], lines: [{ line: 1, text: "let cap = 30.0", moment: 0, turns: 1 }] } });
            main.render();
            var input = document.querySelector(".nirux-line-card-input");
            input.focus();
            input.value = "Why 30?";
            input.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
            niruxBridge.handle({ type: "lineAuthor", key: path + "\\nm\\nlet cap = 30.0", phase: "cost",
              account: "claude.ai, Max", billed: false, budgetUSD: 3, tokens: 1000 });
            """, in: webView)
            UIFlowHarness.waitForAnswer(
                "the keyboard on Cancel", to: "document.activeElement.textContent + ' of ' + "
                    + "Array.from(document.querySelectorAll('.nirux-line-card-buttons button')).map(function (b) { return b.textContent; })",
                in: webView
            ) { $0 == "Cancel of Cancel,Ask" }
            // Billed per call, the first request's price, and $3 not as a ceiling.
            UIFlowHarness.run("""
            var main = monaco.editor.getEditors().find(function (e) { return e.getContainerDomNode().id === "editor"; });
            var path = \(path)[0];
            document.activeElement.click();
            main.render();
            var input = document.querySelector(".nirux-line-card-input");
            input.focus();
            input.value = "Why 30?";
            input.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
            niruxBridge.handle({ type: "lineAuthor", key: path + "\\nm\\nlet cap = 30.0", phase: "cost",
              account: "api_key", billed: true, budgetUSD: 3, tokens: 950000, firstRequestUSD: [4.75, 7.6] });
            """, in: webView)
            UIFlowHarness.waitForAnswer(
                "the first request's price", to: "document.querySelector('.nirux-line-card-ask .nirux-line-card-note').textContent", in: webView
            ) { $0.hasSuffix("as api_key. A copy of the agent answers: it can read the code, not change it, and isn’t saved. Billed per call: "
                + "the first request alone, the whole conversation, costs about $4.75 to $7.60 at API prices; "
                + "the answer stops after the request that passes $3.") }
        }
    }

    /// `--max-budget-usd` is checked between requests: an account billed per
    /// call is told what the first one, the whole conversation, costs, and
    /// isn't asked when it alone may pass the budget.
    func testAskingTheAuthorSaysWhatItsFirstRequestCosts() throws {
        let opus = try XCTUnwrap(LineAuthor.firstRequestUSD(contextTokens: 950_000, model: "claude-opus-5-5"))
        XCTAssertEqual(opus.lowerBound, 4.75, accuracy: 0.001, "written to the cache for 5 minutes")
        XCTAssertEqual(opus.upperBound, 7.6, accuracy: 0.001, "for an hour")
        XCTAssertEqual(
            LineAuthor.refusal(contextTokens: 950_000, model: "claude-opus-5-5", isBilledPerCall: true),
            "This account is billed per call: the first request alone, the whole conversation, would cost up to $7.60 "
                + "at API prices, past the $3 an answer may spend."
        )
        XCTAssertNil(LineAuthor.refusal(contextTokens: 950_000, model: "claude-opus-5-5", isBilledPerCall: false), "a plan's usage")
        XCTAssertNil(LineAuthor.refusal(contextTokens: 300_000, model: "claude-opus-5-5", isBilledPerCall: true), "up to $2.40")
        XCTAssertNotNil(LineAuthor.refusal(contextTokens: 300_000, model: "claude-fable-5-2", isBilledPerCall: true), "up to $4.80")
        XCTAssertNotNil(LineAuthor.refusal(contextTokens: nil, model: "claude-opus-5-5", isBilledPerCall: true), "no price, no ask")
    }

    // MARK: - Context from the workspace

    @MainActor
    func testTheCheckoutIsTheWorkspacesOnlyWhenTheAgentWorksInIt() throws {
        let root = stateDirectory.appendingPathComponent("app.feat-x", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        let nested = root.appendingPathComponent(".claude/worktrees/feat", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("gitdir: /elsewhere\n".utf8).write(to: nested.appendingPathComponent(".git"))
        let context = GitContext(
            branch: "feat/x",
            identity: GitIdentity(repositoryRoot: root.path, head: "abc"),
            upstreamRepository: GitHubRepository(owner: "Xikimay", name: "Nirux")
        )

        let checkout = try XCTUnwrap(NiruxShellView.sessionCheckout(context: context, cwd: root.appendingPathComponent("Sources").path))
        XCTAssertEqual(checkout, AgentSessionRecord.Checkout(
            branch: "feat/x", worktreeRoot: root.path, mainCheckout: GitRepositoryLayout.canonicalPath(root.path),
            repository: "github.com/xikimay/nirux", head: "abc"
        ))
        XCTAssertNotNil(NiruxShellView.sessionCheckout(context: context, cwd: nil))
        // A sibling folder sharing the prefix, another repository, a
        // worktree nested inside.
        XCTAssertNil(NiruxShellView.sessionCheckout(context: context, cwd: root.path + "2"))
        XCTAssertNil(NiruxShellView.sessionCheckout(context: context, cwd: "/repos/other"))
        XCTAssertNil(NiruxShellView.sessionCheckout(context: context, cwd: nested.path))
        XCTAssertNil(NiruxShellView.sessionCheckout(context: nil, cwd: root.path))
    }
}
