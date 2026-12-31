import XCTest
@testable import Nirux

final class GivenRightsTests: XCTestCase {
    /// A record in memory, as the Keychain's: read and written whole.
    private final class Record {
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
        let first = try XCTUnwrap(record.store.take { ["acme": self.given, "plain": SpaceDefaults()] })
        XCTAssertEqual(first.counted(given, inSpace: "acme"), given)
        XCTAssertEqual(first.counted(given, inSpace: "plain").mergeRights, [])
        let next = try XCTUnwrap(record.store.take { ["acme": self.given, "plain": self.given] })
        XCTAssertEqual(next, first)

        let empty = Record()
        XCTAssertEqual(empty.store.take { [:] }, GivenRights())
        XCTAssertEqual(empty.store.take { ["acme": self.given] }, GivenRights(), "no right yet is a record too")
    }

    /// Neither is a reason to trust the files again.
    func testARecordThatCantBeReadGivesNothing() throws {
        let locked = Record()
        locked.isLocked = true
        XCTAssertNil(locked.store.take { ["acme": self.given] })
        let garbled = Record()
        garbled.data = Data("{".utf8)
        XCTAssertEqual(garbled.store.take { ["acme": self.given] }, GivenRights())
        let full = Record()
        full.takesWrites = false
        XCTAssertNil(full.store.take { ["acme": self.given] }, "trusted at each launch else")
        full.takesWrites = true
        XCTAssertEqual(full.store.take { ["acme": self.given] }?.counted(given, inSpace: "acme"), given, "the update still keeps them")
    }

    func testEachRightIsGivenAndTakenBackByItself() {
        let rights = GivenRights().setting(.leadStartsQueue, to: true, inSpace: "acme").setting(.tasksQueue, to: true, inSpace: "acme")
        XCTAssertEqual(rights.counted(given, inSpace: "acme"), given)
        let left = rights.setting(.leadStartsQueue, to: false, inSpace: "acme")
        XCTAssertEqual(left.counted(given, inSpace: "acme").mergeRights, [.tasksQueue])
        XCTAssertEqual(left.counted(given, inSpace: "other").mergeRights, [])
        XCTAssertEqual(left.forgetting(space: "acme").counted(given, inSpace: "acme").mergeRights, [])
    }
}
