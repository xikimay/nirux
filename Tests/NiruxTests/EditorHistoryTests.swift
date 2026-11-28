import XCTest
@testable import Nirux

/// The front editor's history (EditorHistory): a browser's back and forward
/// over the last ten shows, never dropping one with unsaved edits.
@MainActor
class EditorHistoryTests: XCTestCase {
    /// DO NOT MERGE: the revert this class runs with (`zzMutant`), and the
    /// test that catches it.
    nonisolated class var mutant: String? { nil }
    nonisolated class var only: String? { nil }

    nonisolated override func setUpWithError() throws {
        try super.setUpWithError()
        zzMutant = Self.mutant
        if let only = Self.only, !name.contains(only) { throw XCTSkip("not the test of revert \(Self.mutant ?? "")") }
    }
    /// While back, a new show drops the items ahead, but one with unsaved
    /// edits stays where it was.
    func testANewShowDropsTheItemsAheadButNotUnsavedOnes() throws {
        var history = Self.history(["a", "b", "c", "d"])
        _ = try XCTUnwrap(history.go(to: history.items[1].id))
        let dropped = history.show(path: "e", view: .init()) { $0.path == "c" }.dropped
        XCTAssertEqual(dropped.map(\.path), ["d"])
        XCTAssertEqual(history.items.map(\.path), ["a", "b", "c", "e"])
        XCTAssertEqual(history.current?.path, "e")
    }

    /// Past ten, the oldest items go, but not one with unsaved edits.
    func testPastTenTheOldestGoButNotUnsavedOnes() {
        var history = EditorHistory()
        var dropped: [String] = []
        for index in 0..<12 {
            dropped += history.show(path: "f\(index)", view: .init()) { $0.path == "f0" }.dropped.map(\.path)
        }
        XCTAssertEqual(dropped, ["f1", "f2"])
        XCTAssertEqual(history.items.map(\.path), ["f0"] + (3..<12).map { "f\($0)" })
    }

    /// A show still loading trims nothing until it lands, its landing
    /// dropping the items it held back first.
    func testAShowStillLoadingTrimsOnlyOnceItLands() throws {
        var history = Self.history((0..<10).map { "f\($0)" })
        _ = try XCTUnwrap(history.go(to: history.items[2].id))
        let (id, dropped) = history.show(path: "new", view: .init(), landed: false) { _ in false }
        XCTAssertEqual(dropped, [])
        XCTAssertEqual(history.items.count, 11)
        XCTAssertEqual(history.landed(id) { _ in false }.map(\.path), (3..<10).map { "f\($0)" })
        XCTAssertEqual(history.items.map(\.path), ["f0", "f1", "f2", "new"])
    }

    /// A show landing late drops only the items it held back: not the one
    /// now on screen, nor those shown after it.
    func testALateLandingKeepsTheItemOnScreenAndLaterShows() throws {
        var history = Self.history(["a", "b", "c"])
        _ = try XCTUnwrap(history.go(to: history.items[0].id))
        let late = history.show(path: "x", view: .init(), landed: false) { _ in false }.id
        _ = try XCTUnwrap(history.go(to: history.items[2].id))
        XCTAssertEqual(history.landed(late) { _ in false }.map(\.path), ["c"])
        XCTAssertEqual(history.items.map(\.path), ["a", "b", "x"])
        XCTAssertEqual(history.current?.path, "b")

        var later = Self.history(["a"])
        let early = later.show(path: "y", view: .init(), landed: false) { _ in false }.id
        _ = later.show(path: "z", view: .init()) { _ in false }
        _ = try XCTUnwrap(later.go(to: later.items[0].id))
        XCTAssertEqual(later.landed(early) { _ in false }, [])
        XCTAssertEqual(later.items.map(\.path), ["a", "y", "z"])
    }

    /// Items dropped come back where they were shown.
    func testDroppedItemsComeBackInTheOrderShown() {
        var history = Self.history(["a", "b", "c"])
        let back = history.remove { $0.path == "b" }
        history.restore(back)
        XCTAssertEqual(history.items.map(\.path), ["a", "b", "c"])
    }

    /// An item's lines move with what the page says, keeping their id, and
    /// go when it says an edit ended them.
    func testAnItemsLinesFollowThePage() {
        var history = EditorHistory()
        let range = EditorColumn.ShownRange(lines: 10...12, id: 7)
        let id = history.show(path: "a", view: .init(range: range)) { _ in false }.id
        history.setLines(15...17, of: id)
        XCTAssertEqual(history.current?.view.range, EditorColumn.ShownRange(lines: 15...17, id: 7))
        history.setLines(nil, of: id)
        XCTAssertNil(history.current?.view.range)
    }

    /// Past ten, the item on screen stays, even when only it could go.
    func testTheItemOnScreenIsNeverTrimmed() {
        var history = EditorHistory()
        for index in 0..<11 { _ = history.show(path: "f\(index)", view: .init()) { _ in true } }
        let (id, dropped) = history.show(path: "new", view: .init()) { $0.path != "new" }
        XCTAssertEqual(dropped, [])
        XCTAssertEqual(history.currentID, id)
        XCTAssertEqual(history.items.count, 12)
    }

    /// Back and forward stop at either end.
    func testBackAndForwardWalkTheItems() throws {
        var history = Self.history(["a", "b", "c"])
        XCTAssertNil(history.item(.forward))
        let back = try XCTUnwrap(history.item(.back))
        XCTAssertEqual(back.path, "b")
        _ = history.go(to: back.id)
        _ = history.go(to: try XCTUnwrap(history.item(.back)).id)
        XCTAssertEqual(history.current?.path, "a")
        XCTAssertNil(history.item(.back))
        XCTAssertEqual(history.item(.forward)?.path, "b")
    }

    /// The item on screen taken out, the one behind it shows, else the one
    /// ahead.
    func testRemovingTheItemOnScreenShowsTheOneBehindElseAhead() throws {
        var history = Self.history(["a", "b", "c"])
        _ = history.go(to: history.items[1].id)
        history.remove { $0.path == "b" }
        XCTAssertEqual(history.current?.path, "a")
        history.remove { $0.path == "a" }
        XCTAssertEqual(history.current?.path, "c")
        history.remove { _ in true }
        XCTAssertNil(history.current)
    }

    /// A row editor's tabs, in their order, the active one on screen, all
    /// of them; past ten, the next show drops the oldest.
    func testTabsBecomeTheHistoryWithTheActiveOneOnScreen() {
        var history = EditorHistory()
        history.adopt((0..<12).map { (path: "t\($0)", view: EditorHistory.View()) }, active: "t1")
        XCTAssertEqual(history.items.map(\.path), (0..<12).map { "t\($0)" })
        XCTAssertEqual(history.current?.path, "t1")
        _ = history.go(to: history.items[11].id)
        let dropped = history.show(path: "new", view: .init()) { $0.path == "t0" }.dropped
        XCTAssertEqual(dropped.map(\.path), ["t1", "t2", "t3"])
        XCTAssertEqual(history.items.map(\.path), ["t0"] + (4..<12).map { "t\($0)" } + ["new"])
    }

    /// A show still loading keeps the items ahead until it lands, then
    /// drops them, but not unsaved ones, which it comes after.
    func testAShowStillLoadingKeepsTheItemsAheadUntilItLands() throws {
        var history = Self.history(["a", "b", "c"])
        _ = try XCTUnwrap(history.go(to: history.items[0].id))
        let (id, dropped) = history.show(path: "d", view: .init(), landed: false) { _ in false }
        XCTAssertEqual(dropped, [])
        XCTAssertEqual(history.items.map(\.path), ["a", "d", "b", "c"])
        XCTAssertEqual(history.landed(id) { $0.path == "c" }.map(\.path), ["b"])
        XCTAssertEqual(history.items.map(\.path), ["a", "c", "d"])
        XCTAssertNil(history.item(.forward))
    }

    private static func history(_ paths: [String]) -> EditorHistory {
        var history = EditorHistory()
        for path in paths { _ = history.show(path: path, view: .init()) { _ in false } }
        return history
    }
}

// DO NOT MERGE: one class per revert; each must fail, the base classes pass.
final class ZZ_r2d: EditorHistoryTests {
    override nonisolated class var mutant: String? { "r2d" }
    override nonisolated class var only: String? { "testALateLandingKeepsTheItemOnScreenAndLaterShows" }
}
final class ZZ_r2e: EditorHistoryTests {
    override nonisolated class var mutant: String? { "r2e" }
    override nonisolated class var only: String? { "testALateLandingKeepsTheItemOnScreenAndLaterShows" }
}
final class ZZ_r3: EditorHistoryTests {
    override nonisolated class var mutant: String? { "r3" }
    override nonisolated class var only: String? { "testAShowStillLoadingTrimsOnlyOnceItLands" }
}
final class ZZ_rr: EditorHistoryTests {
    override nonisolated class var mutant: String? { "rr" }
    override nonisolated class var only: String? { "testDroppedItemsComeBackInTheOrderShown" }
}
final class ZZ_rs: EditorHistoryTests {
    override nonisolated class var mutant: String? { "rs" }
    override nonisolated class var only: String? { "testAnItemsLinesFollowThePage" }
}
