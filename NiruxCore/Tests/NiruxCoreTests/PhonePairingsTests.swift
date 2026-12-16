import CryptoKit
import Foundation
import Testing
@testable import NiruxCore

struct PhonePairingsTests {
    private func entry(_ server: String, device: String = "dev_0000000001", seed: UInt8 = 1) throws -> PhonePairings.Saved {
        let phone = NiruxCloud.PairedPhone(.init(
            server: try #require(URL(string: server)), device: device, secret: "unused", token: .init(clientID: "test", clientSecret: "test")
        ))
        let data = Data(repeating: seed, count: 32)
        return try PhonePairings.Saved(phone: phone, keyData: data, key: P256.Signing.PrivateKey(rawRepresentation: data))
    }

    private func reload(_ pairings: PhonePairings) throws -> PhonePairings {
        try PhonePairings(reading: JSONEncoder().encode(pairings), restore: P256.Signing.PrivateKey.init(rawRepresentation:))
    }

    @Test func aNewOfferOnAnotherMacOfTheSameServiceDoesNotReplaceTheKey() throws {
        let first = try entry("https://work.example.com")
        var pairs = PhonePairings()
        try pairs.add(first)
        for url in ["https://work.example.com", "https://WORK.example.com.:443/"] {
            let other = try entry(url, device: "dev_0000000002", seed: 2)
            #expect(pairs.existing(other.phone.server)?.id == first.id)
            #expect(throws: CocoaError.self) { try pairs.add(other) }
            #expect(pairs.selected == first.id)
            #expect(pairs.saved.map(\.keyData) == [first.keyData])
        }
    }

    @Test func distinctServicesCanHaveTheSameDeviceIDAndName() throws {
        let first = try entry("https://work.example.com")
        let second = try entry("https://home.example.com", seed: 2)
        var pairs = PhonePairings()
        for item in [first, second] {
            try pairs.add(item)
            pairs.rename(item.id, to: " Studio ")
        }
        pairs = try reload(pairs)
        #expect(pairs.selected == second.id)
        #expect(pairs.saved.map(\.name) == ["Studio", "Studio"])
        #expect(pairs.saved.map(\.address) == ["work.example.com", "home.example.com"])
        pairs.select(first.id)
        #expect(try reload(pairs).selected == first.id)
        pairs.remove(second.id)
        #expect(try reload(pairs).saved.map(\.id) == [first.id])
        pairs.remove(first.id)
        #expect(try reload(pairs).selected == nil)
    }
    @Test func legacyPushNeverBecomesUnambiguousAgain() throws {
        let first = try entry("https://a.example.com")
        let second = try entry("https://b.example.com", seed: 2)
        let legacy = ["taskId": "task_0000000001", "wait": "w"]
        var pairs = PhonePairings()
        try pairs.add(first)
        let old = try #require(pairs.ring(legacy))
        #expect(old.pairing == first.id)
        var removed = pairs
        removed.remove(first.id)
        removed = try reload(removed)
        try removed.add(second)
        #expect(removed.ring(legacy) == nil)
        for invalid in [NSNull(), 1, "", "unknown", first.id + "="] as [Any] {
            #expect(pairs.ring(["pairing": invalid, "taskId": old.task]) == nil)
        }
        try pairs.add(second)
        let ringA = try #require(pairs.ring(["pairing": first.id, "taskId": old.task]))
        let ringB = try #require(pairs.ring(["pairing": second.id, "taskId": old.task]))
        #expect(ringA.thread != ringB.thread)
        #expect(pairs.ring(ringA.payload) == ringA)
        #expect(pairs.ring(legacy) == nil)
        #expect(pairs.destination(for: old) == nil)
        pairs.remove(second.id)
        pairs = try reload(pairs)
        #expect(pairs.ring(legacy) == nil)
        #expect(pairs.destination(for: ringB) == nil)
        #expect(pairs.destination(for: ringA)?.id == first.id)
    }

    @Test func publicP256GeneratorMatchesCloudVector() throws {
        let key = try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0, count: 31) + Data([1]))
        #expect(key.point.base64URL == "BGsX0fLhLEJH-Lzm5WOkQPJ3A32BLeszoPShOUXYmMKWT-NC4v4af5uO5-tKfA-eFivOM1drMV7Oy7ZAaDe_UfU")
        let pairing = "aYvqY9xEo0RmP_FCmuoQhC3ye2uZHvJYZrLGwCzcxb4"
        let saved = PhonePairings.Saved(phone: .init(NiruxCloudPhoneTests.pairing), keyData: key.rawRepresentation, key: key)
        #expect(saved.id == pairing)
        var pairs = PhonePairings()
        try pairs.add(saved)
        let ring = try #require(pairs.ring(["pairing": pairing, "taskId": "task_abcdefghijk"]))
        #expect(ring.thread == "snRHhH_JTX5qp_tVE5BsgqOFMEyz0U5JihA-4XCWbFM")
    }

    @Test func previewsAndActionsRevalidateAfterReadingTheJournalAndNeverReadAnotherPairingOrALead() async throws {
        let first = try entry("https://a.example.com")
        let second = try entry("https://b.example.com", seed: 2)
        let task = "task_0000000001"
        var pairs = PhonePairings()
        try pairs.add(first)
        try pairs.add(second)
        let a = try #require(pairs.ring(["pairing": first.id, "taskId": task, "wait": "w1", "opened": 2]))
        let b = try #require(pairs.ring(["pairing": second.id, "taskId": task, "wait": "w1", "opened": 2]))
        let visible = #"[{"id":"task_0000000001","title":"Shared","owner":"mac","wanted":"mac"}]"#
        let lead = #"[{"id":"task_0000000001","title":"Private","owner":"mac","wanted":"mac","role":{"kind":"lead"}}]"#
        let server = Script([
            "tasks": [.ok(lead), .ok(visible), .ok(visible), .ok(visible)],
            "journal": Array(repeating: [.ok(NiruxCloudRingTests.journal), .ok("[]")] as [Script.Answer], count: 3).flatMap { $0 }
        ])
        let key = try first.restore(using: P256.Signing.PrivateKey.init(rawRepresentation:))
        let token = try JSONDecoder().decode(NiruxCloud.DeviceToken.self, from: Data(NiruxCloudPhoneTests.token.utf8))
        let link = PhoneLink(first.phone, key: key, token: token, transport: server.answer) { NiruxCloudPhoneTests.tokenNow }
        #expect(try await link.preview(b, current: { true }) == nil)
        #expect(server.asked.isEmpty)
        #expect(try await link.preview(a, current: { true }) == nil)
        #expect(server.asked == ["tasks"])
        let preview = try await link.preview(a, current: { true })
        #expect(preview?.title == "Shared")
        #expect(preview?.answers == .reply)
        let beforePreview = server.asked.count
        #expect(try await link.preview(a, current: { !server.asked.dropFirst(beforePreview).contains("journal") }) == nil)
        let beforeAnswer = server.asked.count
        let answer = try await link.answer(.message("yes", answers: "w1"), ring: a) {
            !server.asked.dropFirst(beforeAnswer).contains("journal")
        }
        #expect(answer == .closed)
        #expect(!server.asked.contains("commands"))
    }
}
