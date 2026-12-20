import CryptoKit
import NiruxCore
import XCTest
@testable import Nirux

@MainActor
final class LiveScreenAccessTests: XCTestCase {
    private let server = URL(string: "https://example.invalid")!

    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    private func device(_ id: String) throws -> NiruxCloud.Device {
        let point = P256.Signing.PrivateKey().point
        return try JSONDecoder().decode(NiruxCloud.Device.self, from: JSONSerialization.data(withJSONObject: [
            "id": id, "screenKey": point.base64URL, "state": "approved", "createdAt": "", "expiresAt": ""
        ]))
    }

    func testEachApprovalIsExplicitScopedAndRevocable() throws {
        var vault: [URL: Data] = [:]
        let store = LiveScreenAccess.Store(read: { vault[$0] }, write: { vault[$0] = $1 }, removalDirectory: directory)
        let access = LiveScreenAccess(store: store)
        let first = try device("dev_synthetic1")
        let second = try device("dev_synthetic2")
        XCTAssertNil(access.offer(first, now: Date()))
        access.select(server)
        let installation = try XCTUnwrap(access.installation)
        let grant = try XCTUnwrap(access.offer(first, now: Date()))
        XCTAssertTrue(access.grants.isEmpty)
        XCTAssertThrowsError(try access.confirm(grant, for: second))
        XCTAssertThrowsError(try access.confirm(grant, for: device(first.id)))
        try access.confirm(grant, for: first)
        let other = try XCTUnwrap(access.offer(second, now: Date()))
        try access.confirm(other, for: second)
        let replacement = try XCTUnwrap(access.offer(first, now: Date()))
        try access.confirm(replacement, for: first)
        XCTAssertEqual(access.grants[first.id]?.channel, replacement.channel)
        XCTAssertNotEqual(replacement.channel, grant.channel)
        XCTAssertEqual(access.grants[second.id]?.channel, other.channel)
        try access.remove(first.id, on: server)
        let next = LiveScreenAccess(store: store)
        next.select(server)
        XCTAssertEqual(next.installation, installation)
        XCTAssertNil(next.grants[first.id])
        XCTAssertEqual(next.grants[second.id]?.channel, other.channel)
        next.select(URL(string: "https://other.invalid"))
        XCTAssertTrue(next.grants.isEmpty)
        XCTAssertNotEqual(next.installation, installation)
        XCTAssertThrowsError(try next.confirm(grant, for: first))
    }

    func testFailedApprovalKeepsThePreviousGrantAndFailedRemovalStopsItLocally() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var blocked = false
        let access = LiveScreenAccess(store: .init(read: { _ in nil }, write: { _, _ in
            if blocked { throw CocoaError(.fileWriteNoPermission) }
        }, removalDirectory: directory))
        access.select(server)
        let phone = try device("dev_synthetic1")
        let grant = try XCTUnwrap(access.offer(phone, now: Date()))
        try access.confirm(grant, for: phone)
        let next = try XCTUnwrap(access.offer(phone, now: Date()))
        blocked = true
        XCTAssertThrowsError(try access.confirm(next, for: phone))
        XCTAssertEqual(access.grants[phone.id]?.channel, grant.channel)
        XCTAssertThrowsError(try access.remove(phone.id, on: server))
        XCTAssertNil(access.grants[phone.id])
    }

    func testFailedRemovalStaysRevokedUntilRetryAndAcrossLaunches() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var vault: [URL: Data] = [:]
        var blocked = false
        let store = LiveScreenAccess.Store(read: { vault[$0] }, write: { server, data in
            if blocked { throw CocoaError(.fileWriteNoPermission) }
            vault[server] = data
        }, removalDirectory: directory)
        let access = LiveScreenAccess(store: store)
        access.select(server)
        let first = try device("dev_synthetic1"), second = try device("dev_synthetic2")
        for phone in [first, second] {
            try access.confirm(XCTUnwrap(access.offer(phone, now: Date())), for: phone)
        }
        let other = try XCTUnwrap(access.grants[second.id]?.channel)
        blocked = true
        XCTAssertThrowsError(try access.remove(first.id, on: server))
        XCTAssertTrue(access.removalPending)
        access.select(nil)
        access.select(server)
        XCTAssertNil(access.grants[first.id])
        let retry = LiveScreenAccess(store: store)
        retry.select(server)
        XCTAssertNil(retry.grants[first.id])
        XCTAssertTrue(retry.removalPending)
        XCTAssertEqual(retry.grants[second.id]?.channel, other)
        blocked = false
        try retry.remove(first.id, on: server)
        XCTAssertFalse(retry.removalPending)
        let next = LiveScreenAccess(store: store)
        next.select(server)
        XCTAssertFalse(next.removalPending)
        XCTAssertNil(next.grants[first.id])
        XCTAssertEqual(next.grants[second.id]?.channel, other)
    }
}
