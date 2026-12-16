import CryptoKit
import Foundation
import Testing
@testable import NiruxCore

/// What a ring shows once the phone reads its task, and the answers given from it.
struct NiruxCloudRingTests {
    static let entries = [
        #"{"seq":1,"type":"message","data":{"from":"agent","text":"Which branch?"}}"#,
        #"{"seq":2,"type":"wait.opened","data":{"wait":"w1"}}"#,
        #"{"seq":3,"type":"permission.requested","data":{"requestId":"w2","tool":"Bash","summary":"swift test"}}"#,
        #"{"seq":4,"type":"permission.requested","data":{"requestId":"w3","tool":"Bash","summary":"git push origin main"}}"#,
        #"{"seq":5,"type":"permission.requested","data":{"requestId":"w4","tool":"Write","summary":"notes.md"}}"#,
        #"{"seq":6,"type":"permission.answered","data":{"requestId":"w4","allow":true}}"#
    ]
    static let journal = "[" + entries.joined(separator: ",") + "]"

    @Test func aRingShowsItsWaitAndTheAnswersItTakes() throws {
        let entries = try NiruxCloudDigestTests.entries(Self.journal)
        let task = try JSONDecoder().decode(NiruxCloud.TaskSummary.self, from: Data(#"{"id":"task_1","title":"Fix the tests","owner":"cloud","wanted":"cloud"}"#.utf8))
        #expect(NiruxCloud.ringing(of: "w1", in: task, journal: entries) == .init(title: "Fix the tests", body: "Which branch?", answers: .reply))
        #expect(NiruxCloud.ringing(of: "w2", in: task, journal: entries) == .init(title: "Fix the tests", body: "Asks to use Bash: swift test", answers: .allowOrDeny))
        #expect(NiruxCloud.ringing(of: "w3", in: nil, journal: entries) == .init(title: "A task needs you", body: "Asks to use Bash: git push origin main", answers: .review))
        #expect(NiruxCloud.ringing(of: "w4", in: task, journal: entries) == nil, "an answered wait rings no more")
        #expect(NiruxCloud.ringing(of: "w9", in: task, journal: entries) == nil)
    }

    /// An answer from a ring goes only while its wait waits, and an Allow that pushes only through the app.
    /// `elsewhere` lands before it, as the Mac's answer would while the phone read the journal: the agent takes it.
    @Test(arguments: [
        (NiruxCloud.Command.permission(wait: "w3", allow: false), "w3", #""permission.answered","data":{"requestId":"w3","allow":false}}"#, nil as String?, PhoneLink.RingAnswer.sent),
        (.message("main", answers: "w1"), "w1", #""message","data":{"from":"user","text":"main","answers":"w1"}}"#, nil, .sent),
        (.permission(wait: "w2", allow: false), "w2", #""permission.answered","data":{"requestId":"w2","allow":false}}"#, #""permission.answered","data":{"requestId":"w2","allow":true}}"#, .answeredBefore("Allow")),
        (.permission(wait: "w2", allow: true), "w2", #""permission.answered","data":{"requestId":"w2","allow":true}}"#, #""permission.answered","data":{"requestId":"w2","allow":true}}"#, .sent),
        (.permission(wait: "w3", allow: true), "w3", "", nil, .needsOwner),
        (.permission(wait: "w4", allow: false), "w4", "", nil, .closed)
    ])
    func anAnswerFromARingGoesWhileItsWaitWaits(
        command: NiruxCloud.Command, wait: String, mine: String, elsewhere: String?, outcome: PhoneLink.RingAnswer
    ) async throws {
        let written = #"{"seq":8,"type":"# + mine
        let after = Self.entries + (elsewhere.map { [#"{"seq":7,"type":"# + $0] } ?? []) + [written]
        let server = Script([
            "challenge": [.ok(#"{"challenge":"c1","expiresAt":"x"}"#)], "token": [.ok(NiruxCloudPhoneTests.token)],
            "tasks": [.ok(#"[{"id":"task_0000000001","title":"Test","owner":"cloud","wanted":"cloud"}]"#)],
            "journal": [.ok(Self.journal), .ok("[]"), .ok("[" + after.joined(separator: ",") + "]"), .ok("[]")],
            "commands": [.ok(written)]
        ])
        let link = PhoneLink(
            NiruxCloud.PairedPhone(NiruxCloudPhoneTests.pairing), key: NiruxCloudPhoneTests.key, token: nil, transport: server.answer
        ) { NiruxCloudPhoneTests.tokenNow }
        var pairs = PhonePairings()
        try pairs.add(.init(phone: link.phone, keyData: Data(), key: NiruxCloudPhoneTests.key))
        let ring = try #require(pairs.ring(["taskId": "task_0000000001", "wait": wait]))
        #expect(try await link.answer(command, ring: ring, current: { true }) == outcome)
        #expect(server.asked.contains("commands") == !mine.isEmpty)
    }

    /// Every answer to one wait goes under one key the server takes, and another wait's under another.
    @Test func answersToOneWaitShareAKey() {
        let key = NiruxCloud.answerKey(task: "task_1", wait: "w1")
        #expect(key == NiruxCloud.answerKey(task: "task_1", wait: "w1"))
        #expect(key != NiruxCloud.answerKey(task: "task_1", wait: "w2"))
        #expect(key != NiruxCloud.answerKey(task: "task_2", wait: "w1"))
        #expect(key.uuidString.wholeMatch(of: /[0-9A-F]{8}-[0-9A-F]{4}-8[0-9A-F]{3}-[89AB][0-9A-F]{3}-[0-9A-F]{12}/) != nil)
    }

    /// A ring reads its task from just before its wait opened: one page, not the whole journal.
    @Test func aRingReadsFromWhereItsWaitOpened() async throws {
        let read = Read()
        let client = NiruxCloudClient(server: NiruxCloudDevicesTests.server, token: NiruxCloudDevicesTests.phones, bearer: "t0ken") { request in
            read.keep(request.url!)
            return (Data("[]".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        _ = try await client.journal(of: "task_1", ringOpenedAt: 1234)
        _ = try await client.journal(of: "task_1", ringOpenedAt: 40)
        _ = try await client.journal(of: "task_1", ringOpenedAt: nil)
        #expect(read.afters == ["1134", "0", "0"])
    }

    @Test func aLocalAnswerNoticeReopensTheOriginalPairingWithoutReplayingTheAction() throws {
        var pairs = PhonePairings()
        let key = NiruxCloudPhoneTests.key
        try pairs.add(.init(phone: .init(NiruxCloudPhoneTests.pairing), keyData: key.rawRepresentation, key: key))
        let remote = try #require(pairs.ring(["taskId": "task_0000000001", "wait": "w1", "opened": 2]))
        let local = try #require(pairs.ring(remote.payload))
        #expect(remote.wait == "w1")
        #expect(local.task == remote.task)
        #expect(local.pairing == remote.pairing)
        #expect(local.thread == remote.thread)
        #expect(local.wait == nil && local.opened == nil)
        #expect(remote.payload["pairing"] == remote.pairing)
    }
}

/// The `after` each journal request asked for.
private final class Read: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func keep(_ url: URL) { lock.withLock { urls.append(url) } }
    var afters: [String?] {
        lock.withLock { urls.map { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "after" }?.value } }
    }
}
