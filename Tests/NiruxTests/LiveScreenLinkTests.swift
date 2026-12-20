import CryptoKit
import NiruxCore
import XCTest
@testable import Nirux

@MainActor
final class LiveScreenLinkTests: XCTestCase {
    func testSubscriptionsAndJournalIntervalsNeverShareAReader() throws {
        let turn = UUID(), first = ScreenReference(), second = ScreenReference()
        var readers = [LiveScreenReader]()
        @MainActor func sample(_ reference: ScreenReference, after: Int? = 0) {
            _ = reference.sample(turn: turn, after: after) { reader in
                readers.append(reader)
                return nil
            }
        }
        sample(first)
        sample(second)
        sample(first)
        XCTAssertTrue(readers[0] === readers[2])
        sample(first, after: nil)
        XCTAssertEqual(readers.count, 3)
        sample(first)
        sample(first, after: 4)
        first.reset()
        sample(first, after: 4)
        XCTAssertEqual(Set(readers.map(ObjectIdentifier.init)).count, 5)
    }

    func testRemovalCancelsJustOneListenerAndLockCancelsTheRestSynchronously() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = LiveScreenAccess.Store(read: { _ in nil }, write: { _, _ in }, removalDirectory: folder)
        let shell = NiruxShellView(frame: .zero, willRestoreState: true, screenStore: store)
        var closed = false
        shell.wireScreenLinks { closed = true }
        let server = URL(string: "https://example.invalid")!
        shell.screenAccess.select(server)
        var jobs = [Task<Void, Never>]()
        for id in ["dev_synthetic1", "dev_synthetic2"] {
            let device = try JSONDecoder().decode(NiruxCloud.Device.self, from: JSONSerialization.data(withJSONObject: [
                "id": id, "state": "approved", "screenKey": P256.Signing.PrivateKey().point.base64URL, "createdAt": "", "expiresAt": ""
            ]))
            let grant = try XCTUnwrap(shell.screenAccess.offer(device, now: Date()))
            try shell.screenAccess.confirm(grant, for: device)
            let listener = ScreenListener(grant: grant, token: .init(clientID: "test", clientSecret: "test"))
            let job = Task {}
            jobs.append(job)
            listener.task = job
            shell.screenListeners[id] = listener
        }
        try shell.screenAccess.remove("dev_synthetic1", on: server)
        XCTAssertTrue(jobs[0].isCancelled)
        XCTAssertFalse(jobs[1].isCancelled)
        XCTAssertEqual(Array(shell.screenListeners.keys), ["dev_synthetic2"])
        XCTAssertFalse(closed)
        shell.noteAway(missing: [.screenUnlocked])
        XCTAssertTrue(closed)
        XCTAssertTrue(shell.screenListeners.isEmpty)
        XCTAssertTrue(jobs.allSatisfy(\.isCancelled))
    }
}
