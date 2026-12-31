import XCTest
@testable import Nirux

private extension GivenRights.Store {
    func take(_ files: [String: SpaceDefaults?], at now: Date = Date()) throws -> GivenRights { try take(load(), given: files, at: now) }
}

extension GivenRights {
    /// `rights`, for good.
    func setting(_ rights: Set<MergeRight>, inSpace id: String) -> GivenRights {
        setting(Dictionary(uniqueKeysWithValues: rights.map { ($0, .distantFuture) }), inSpace: id)
    }

    /// Those that count.
    func counting(inSpace id: String, at now: Date = Date()) -> Set<MergeRight> { Set(given(inSpace: id).filter { $0.value > now }.keys) }
}

final class GivenRightsTests: XCTestCase {
    /// A record in memory, as the Keychain's: read and written whole.
    private final class Record: @unchecked Sendable {
        var data: Data?
        var isLocked = false
        var takesWrites = true

        var store: GivenRights.Store {
            GivenRights.Store(
                read: { if self.isLocked { throw CocoaError(.fileReadNoPermission) }; return self.data },
                write: { if self.isLocked || !self.takesWrites { throw CocoaError(.fileWriteNoPermission) }; self.data = $0 }
            )
        }
    }

    private let given = SpaceDefaults(leadStartsMergeQueue: true, tasksQueuePullRequests: true)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var later: Date { now.addingTimeInterval(3600) }

    /// The update keeps what the files hold. A right that shows in one afterwards isn't the user's.
    func testTheFilesAreTrustedOnceThenNeverAgain() throws {
        let record = Record()
        let first = try record.store.take(["acme": given, "plain": SpaceDefaults()])
        XCTAssertEqual(first.counted(given, inSpace: "acme", at: now), given)
        XCTAssertEqual(first.counted(given, inSpace: "plain", at: now).mergeRights, [])
        let next = try record.store.take(["acme": given, "plain": given])
        XCTAssertEqual(next, first)

        let empty = Record()
        XCTAssertEqual(try empty.store.take([:]), GivenRights())
        XCTAssertEqual(try empty.store.take(["acme": given]), GivenRights(), "no right yet is a record too")
    }

    /// Neither is a reason to trust the files again.
    func testARecordThatCantBeReadGivesNothing() throws {
        let locked = Record()
        locked.isLocked = true
        XCTAssertThrowsError(try locked.store.take(["acme": given]))
        let garbled = Record()
        garbled.data = Data("{".utf8)
        XCTAssertEqual(try garbled.store.take(["acme": given]), GivenRights())
        let full = Record()
        full.takesWrites = false
        XCTAssertThrowsError(try full.store.take(["acme": given]), "trusted at each launch else")
        full.takesWrites = true
        XCTAssertEqual(try full.store.take(["acme": given]).counted(given, inSpace: "acme", at: now), given, "the update still keeps them")
    }

    /// Taken out of the file by hand or by an older Nirux: back in it, it is the file's word.
    func testARightTheFileLostIsGone() throws {
        let record = Record()
        _ = try record.store.take(["acme": given, "away": given, "gone": given])
        let next = try record.store.take(["acme": SpaceDefaults(tasksQueuePullRequests: true), "away": nil])
        XCTAssertEqual(next.counted(given, inSpace: "acme", at: now).mergeRights, [.tasksQueue])
        XCTAssertEqual(next.counted(given, inSpace: "gone", at: now).mergeRights, [])
        XCTAssertEqual(next.counted(given, inSpace: "away", at: now), given, "its file can't be read today")
        XCTAssertEqual(try record.store.load(), next)
    }

    /// The other spaces' rights stay the user's.
    func testWhatCantBeDroppedFromTheRecordTakesNothingElse() throws {
        let record = Record()
        _ = try record.store.take(["acme": given, "plain": given])
        record.takesWrites = false
        let next = try record.store.take(["acme": given, "plain": SpaceDefaults()])
        XCTAssertEqual(next.counting(inSpace: "acme"), given.mergeRights)
        XCTAssertEqual(next.counting(inSpace: "plain"), [])
    }

    /// Unreadable at the update, a space's file is trusted once it reads, and the click that comes first decides in its place.
    func testAFileTheUpdateCouldntReadIsTrustedOnceItCan() throws {
        let record = Record()
        let first = try record.store.take(["acme": nil, "torn": nil, "plain": SpaceDefaults()])
        XCTAssertEqual(first.unread, ["acme", "torn"])
        XCTAssertEqual(first.counted(given, inSpace: "acme", at: now).mergeRights, [])
        try record.store.save(first.setting([.tasksQueue], inSpace: "torn"))
        let next = try record.store.take(["acme": given, "torn": given, "plain": given])
        XCTAssertEqual(next.counting(inSpace: "acme"), given.mergeRights)
        XCTAssertEqual(next.counting(inSpace: "torn"), [.tasksQueue])
        XCTAssertEqual(next.counting(inSpace: "plain"), [])
        XCTAssertEqual(try record.store.take(["acme": SpaceDefaults()]).counting(inSpace: "acme"), [], "once")

        try record.store.save(first)
        _ = try record.store.take(["torn": nil])
        XCTAssertEqual(try record.store.take(["acme": given]).counting(inSpace: "acme"), [], "a space that went away isn't waited for")
    }

    func testEachSpaceHasItsOwn() {
        let rights = GivenRights().setting([.leadStartsQueue, .tasksQueue], inSpace: "acme")
        XCTAssertEqual(rights.counted(given, inSpace: "acme", at: now), given)
        let left = rights.setting([.tasksQueue], inSpace: "acme")
        XCTAssertEqual(left.counted(given, inSpace: "acme", at: now).mergeRights, [.tasksQueue])
        XCTAssertEqual(left.counted(given, inSpace: "other", at: now).mergeRights, [])
        XCTAssertEqual(left.forgetting(space: "acme"), GivenRights())
    }

    // MARK: Until a moment (Specs/Agreements/Rule.tla)

    func testARightStopsCountingAtItsEnd() {
        let rights = GivenRights().setting([.leadStartsQueue: later, .tasksQueue: .distantFuture], inSpace: "acme")
        XCTAssertEqual(rights.counted(given, inSpace: "acme", at: now), given)
        XCTAssertEqual(rights.counted(given, inSpace: "acme", at: later).mergeRights, [.tasksQueue])
        XCTAssertEqual(rights.firstEnd(after: now), later)
        XCTAssertNil(rights.firstEnd(after: later))
    }

    /// What main writes, and reads: it knows no end.
    private struct RecordOfMain: Codable {
        var spaces: [String: Set<String>]
        var unread: Set<String>
    }

    /// Every right given before the ends stays given.
    func testARecordFromBeforeTheEndsReadsWhole() throws {
        let record = Record()
        record.data = try JSONEncoder().encode(RecordOfMain(spaces: ["acme": ["leadStartsMergeQueue", "tasksQueuePullRequests"]], unread: ["torn"]))
        let read = try XCTUnwrap(record.store.load())
        XCTAssertEqual(read.given(inSpace: "acme"), [.leadStartsQueue: .distantFuture, .tasksQueue: .distantFuture])
        XCTAssertEqual(read.unread, ["torn"])
    }

    /// Back and forth: it loses the right, and the file that still has it gives it no more.
    func testAnOlderNiruxNeverKeepsARightWithAnEndForGood() throws {
        let record = Record()
        try record.store.save(GivenRights().setting([.leadStartsQueue: later, .tasksQueue: .distantFuture], inSpace: "acme"))
        let older = try JSONDecoder().decode(RecordOfMain.self, from: XCTUnwrap(record.data))
        XCTAssertEqual(older.spaces, ["acme": ["tasksQueuePullRequests"]])
        record.data = try JSONEncoder().encode(older)
        XCTAssertEqual(try record.store.take(["acme": given], at: now).given(inSpace: "acme"), [.tasksQueue: .distantFuture])
    }

    /// Taken out of the file at its end, as Nirux does: the record still says when that was.
    func testTheRecordKeepsOneThatEnded() throws {
        let record = Record()
        try record.store.save(GivenRights().setting([.leadStartsQueue: now, .tasksQueue: later], inSpace: "acme"))
        XCTAssertEqual(try record.store.take(["acme": SpaceDefaults()], at: now).given(inSpace: "acme"), [.leadStartsQueue: now])
        let back = try record.store.take(["acme": given], at: now)
        XCTAssertEqual(back.counted(given, inSpace: "acme", at: now).mergeRights, [], "back in the file, it is the file's word")
    }

    /// Which of two records may be written second (`NiruxShellView.changeSpaceDefaults`).
    func testOneGivesMoreWhenItLastsLonger() {
        func until(_ end: Date) -> GivenRights { GivenRights().setting([.tasksQueue: end], inSpace: "acme") }
        XCTAssertTrue(until(now).isWithin(until(later)))
        XCTAssertFalse(until(later).isWithin(until(now)))
        XCTAssertTrue(until(later).isWithin(until(.distantFuture)))
        XCTAssertFalse(until(.distantFuture).isWithin(until(later)))
        XCTAssertFalse(until(now).isWithin(GivenRights()))
    }
}
