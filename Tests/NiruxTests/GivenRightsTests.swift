import XCTest
@testable import Nirux

private extension GivenRights.Store {
    func take(_ files: [String: SpaceDefaults?]) throws -> GivenRights { try take(load(), given: files) }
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

    /// The update keeps what the files hold. A right that shows in one afterwards isn't the user's.
    func testTheFilesAreTrustedOnceThenNeverAgain() throws {
        let record = Record()
        let first = try record.store.take(["acme": given, "plain": SpaceDefaults()])
        XCTAssertEqual(first.counted(given, inSpace: "acme"), given)
        XCTAssertEqual(first.counted(given, inSpace: "plain").mergeRights, [])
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
        XCTAssertEqual(try full.store.take(["acme": given]).counted(given, inSpace: "acme"), given, "the update still keeps them")
    }

    /// Taken out of the file by hand or by an older Nirux: back in it, it is the file's word.
    func testARightTheFileLostIsGone() throws {
        let record = Record()
        _ = try record.store.take(["acme": given, "away": given, "gone": given])
        let next = try record.store.take(["acme": SpaceDefaults(tasksQueuePullRequests: true), "away": nil])
        XCTAssertEqual(next.counted(given, inSpace: "acme").mergeRights, [.tasksQueue])
        XCTAssertEqual(next.counted(given, inSpace: "gone").mergeRights, [])
        XCTAssertEqual(next.counted(given, inSpace: "away"), given, "its file can't be read today")
        XCTAssertEqual(try record.store.load(), next)
    }

    /// The other spaces' rights stay the user's.
    func testWhatCantBeDroppedFromTheRecordTakesNothingElse() throws {
        let record = Record()
        _ = try record.store.take(["acme": given, "plain": given])
        record.takesWrites = false
        let next = try record.store.take(["acme": given, "plain": SpaceDefaults()])
        XCTAssertEqual(next.given(inSpace: "acme"), given.mergeRights)
        XCTAssertEqual(next.given(inSpace: "plain"), [])
    }

    /// Unreadable at the update, a space's file is trusted once it reads, and the click that comes first decides in its place.
    func testAFileTheUpdateCouldntReadIsTrustedOnceItCan() throws {
        let record = Record()
        let first = try record.store.take(["acme": nil, "torn": nil, "plain": SpaceDefaults()])
        XCTAssertEqual(first.unread, ["acme", "torn"])
        XCTAssertEqual(first.counted(given, inSpace: "acme").mergeRights, [])
        try record.store.save(first.setting([.tasksQueue], inSpace: "torn"))
        let next = try record.store.take(["acme": given, "torn": given, "plain": given])
        XCTAssertEqual(next.given(inSpace: "acme"), given.mergeRights)
        XCTAssertEqual(next.given(inSpace: "torn"), [.tasksQueue])
        XCTAssertEqual(next.given(inSpace: "plain"), [])
        XCTAssertEqual(try record.store.take(["acme": SpaceDefaults()]).given(inSpace: "acme"), [], "once")

        try record.store.save(first)
        _ = try record.store.take(["torn": nil])
        XCTAssertEqual(try record.store.take(["acme": given]).given(inSpace: "acme"), [], "a space that went away isn't waited for")
    }

    func testEachSpaceHasItsOwn() {
        let rights = GivenRights().setting([.leadStartsQueue, .tasksQueue], inSpace: "acme")
        XCTAssertEqual(rights.counted(given, inSpace: "acme"), given)
        let left = rights.setting([.tasksQueue], inSpace: "acme")
        XCTAssertEqual(left.counted(given, inSpace: "acme").mergeRights, [.tasksQueue])
        XCTAssertEqual(left.counted(given, inSpace: "other").mergeRights, [])
        XCTAssertEqual(left.forgetting(space: "acme"), GivenRights())
    }
}
